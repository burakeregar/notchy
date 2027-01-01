import AVFoundation
import SwiftUI

/// Pair with a Mac: scan the QR code Notchy shows, or type its address and code.
struct PairingView: View {
    /// Set when pairing again after a revocation: keeps that pairing's id and settings.
    var replacing: Pairing?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var address = ""
    @State private var code = ""
    @State private var isScanning = false
    @State private var isPairing = false
    @State private var error: String?
    @State private var scanHint: String?
    @State private var cameraDenied = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if isScanning {
                        QRScannerView { scanned($0) }
                            .frame(height: 300)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .listRowInsets(EdgeInsets())
                        if let scanHint {
                            Text(scanHint)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                        Button("Stop Scanning") { isScanning = false }
                    } else {
                        Button {
                            startScanning()
                        } label: {
                            Label("Scan Pairing Code", systemImage: "qrcode.viewfinder")
                        }
                        if cameraDenied {
                            Button("Allow Camera Access in Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                            }
                            .font(.footnote)
                        }
                    }
                } footer: {
                    Text("In Notchy on your Mac: Remote settings → Pair a Device. Over SSH: `notchy pair`.")
                }

                Section("Or Enter It") {
                    TextField("mac.tail1234.ts.net:8443", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.URL)
                        .font(.body.monospaced())
                        .onChange(of: address) { _, value in
                            // A pasted pairing link fills in both fields.
                            if value.contains("#"), let target = Pairing.parseTarget(value), let scannedCode = target.code {
                                address = target.baseURL.absoluteString.replacingOccurrences(of: "https://", with: "")
                                code = RemoteProtocol.formatPairingCode(scannedCode)
                            }
                        }
                    TextField("Pairing code (XXXXX-XXXXX)", text: $code)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                }

                Section {
                    Button {
                        pair()
                    } label: {
                        HStack {
                            Text(replacing == nil ? "Pair" : "Pair Again")
                            Spacer()
                            if isPairing { ProgressView() }
                        }
                    }
                    .disabled(!canPair || isPairing)
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(.red)
                    } else {
                        Text("This iPhone gets its own key, kept in the Secure Enclave and unlocked with Face ID. Tailscale must be connected.")
                    }
                }
            }
            .navigationTitle(replacing == nil ? "Add Mac" : "Pair \(replacing?.macName ?? "Mac") Again")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                if let replacing, address.isEmpty {
                    address = replacing.hostHeader
                }
            }
            .interactiveDismissDisabled(isPairing)
        }
    }

    private var canPair: Bool {
        Pairing.parseTarget(address) != nil && RemoteProtocol.normalizePairingCode(code).count == 10
    }

    private func startScanning() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            isScanning = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    if granted { isScanning = true } else { cameraDenied = true }
                }
            }
        default:
            cameraDenied = true
        }
    }

    private func scanned(_ value: String) {
        guard let target = Pairing.parseTarget(value), let scannedCode = target.code,
              value.lowercased().hasPrefix("https://"), scannedCode.count == 10
        else {
            scanHint = "That isn't a Notchy pairing code."
            return
        }
        scanHint = nil
        isScanning = false
        address = target.baseURL.absoluteString.replacingOccurrences(of: "https://", with: "")
        code = RemoteProtocol.formatPairingCode(scannedCode)
        pair()
    }

    private func pair() {
        guard let target = Pairing.parseTarget(address) else {
            error = "That address doesn't look right. It's like mac.tail1234.ts.net:8443."
            return
        }
        error = nil
        isPairing = true
        Task {
            do {
                let pairing = try await PairingClient.pair(target: target.baseURL, code: code, replacing: replacing)
                ConnectionManager.shared.add(pairing)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            isPairing = false
        }
    }
}
