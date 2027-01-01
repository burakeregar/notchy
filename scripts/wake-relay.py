#!/usr/bin/env python3
"""Wake-on-LAN relay for Notchy remote access.

A sleeping Mac is off the tailnet, so nothing reaching it over Tailscale can wake it.
Run this on an always-on device on the same home network as the Mac (a Raspberry Pi,
a NAS, an old laptop) that is also on your tailnet. The Notchy iPhone app's "Wake Mac"
button calls it, and it sends a magic packet to the Mac.

    NOTCHY_WAKE_SECRET='a long random string' \\
      python3 wake-relay.py --mac aa:bb:cc:dd:ee:ff [--listen 0.0.0.0] [--port 8787]

Put the same secret and http://<device>.<tailnet>.ts.net:8787 in the app's wake settings.
The request is POST /wake with {"ts": <unix seconds>, "sig": hex(HMAC-SHA256(secret, "wake\\n<ts>"))}.
Requests more than 60 seconds old or reusing a timestamp are refused, and at most one
packet goes out every 5 seconds. Python standard library only.

Waking a MacBook over Wi-Fi is unreliable (it works best on the charger with
"Wake for network access" on). Treat this as a backup to Remote Ready, not a replacement.
"""

import argparse
import hashlib
import hmac
import json
import os
import re
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_SKEW = 60
MIN_INTERVAL = 5


def magic_packet(mac: str) -> bytes:
    raw = bytes.fromhex(re.sub(r"[^0-9a-fA-F]", "", mac))
    if len(raw) != 6:
        raise ValueError(f"not a MAC address: {mac}")
    return b"\xff" * 6 + raw * 16


def send_packet(packet: bytes, broadcast: str) -> None:
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        for port in (9, 7):
            s.sendto(packet, (broadcast, port))


class State:
    lock = threading.Lock()
    used = {}  # ts -> time seen
    last_sent = 0.0


def make_handler(secret: bytes, packet: bytes, broadcast: str):
    class Handler(BaseHTTPRequestHandler):
        server_version = "notchy-wake-relay"

        def reply(self, status: int, text: str) -> None:
            body = text.encode()
            self.send_response(status)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path == "/healthz":
                self.reply(200, "ok")
            else:
                self.reply(404, "not found")

        def do_POST(self):
            if self.path != "/wake":
                return self.reply(404, "not found")
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if length <= 0 or length > 1024:
                    return self.reply(400, "bad request")
                data = json.loads(self.rfile.read(length))
                ts = int(data["ts"])
                sig = str(data["sig"])
            except Exception:
                return self.reply(400, "bad request")
            expected = hmac.new(secret, f"wake\n{ts}".encode(), hashlib.sha256).hexdigest()
            if not hmac.compare_digest(expected, sig.lower()):
                self.log_message("refused: bad signature")
                return self.reply(403, "bad signature")
            now = time.time()
            if abs(now - ts) > MAX_SKEW:
                return self.reply(403, "request too old; check the phone's clock")
            with State.lock:
                for old in [t for t, seen in State.used.items() if now - seen > 2 * MAX_SKEW]:
                    del State.used[old]
                if ts in State.used:
                    return self.reply(403, "request already used")
                State.used[ts] = now
                if now - State.last_sent < MIN_INTERVAL:
                    return self.reply(429, "just sent one; wait a few seconds")
                State.last_sent = now
            try:
                send_packet(packet, broadcast)
            except OSError as error:
                return self.reply(500, f"couldn't send the packet: {error}")
            self.log_message("magic packet sent")
            self.reply(200, "Wake packet sent. Give the Mac a minute to rejoin the tailnet.")

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--mac", required=True, help="the Mac's Wi-Fi or Ethernet MAC address")
    parser.add_argument("--listen", default="0.0.0.0", help="address to listen on (default 0.0.0.0; use the device's Tailscale IP to limit it to the tailnet)")
    parser.add_argument("--port", type=int, default=8787)
    parser.add_argument("--broadcast", default="255.255.255.255", help="broadcast address of the home network")
    parser.add_argument("--test", action="store_true", help="send one packet now and exit")
    args = parser.parse_args()

    packet = magic_packet(args.mac)
    if args.test:
        send_packet(packet, args.broadcast)
        print("sent")
        return 0
    secret = os.environ.get("NOTCHY_WAKE_SECRET", "")
    if len(secret) < 16:
        print("Set NOTCHY_WAKE_SECRET to a random string of at least 16 characters.", file=sys.stderr)
        return 2
    server = ThreadingHTTPServer((args.listen, args.port), make_handler(secret.encode(), packet, args.broadcast))
    print(f"wake relay on {args.listen}:{args.port} for {args.mac}")
    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
