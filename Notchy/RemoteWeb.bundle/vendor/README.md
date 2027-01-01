# Vendored libraries

Copied unmodified from the npm tarballs (`npm pack`), except that the trailing
`//# sourceMappingURL=` comment was removed from the two `.js` files because the
source maps aren't shipped.

| File | Package | Version | Source file in the package | License |
|---|---|---|---|---|
| `xterm.js` | `@xterm/xterm` | 6.0.0 | `lib/xterm.js` (UMD, sets `globalThis.Terminal`) | MIT, `LICENSE-xterm` |
| `xterm.css` | `@xterm/xterm` | 6.0.0 | `css/xterm.css` | MIT, `LICENSE-xterm` |
| `addon-fit.js` | `@xterm/addon-fit` | 0.11.0 | `lib/addon-fit.js` (UMD, sets `globalThis.FitAddon` to `{FitAddon}`) | MIT, `LICENSE-addon-fit` |

Neither file uses `eval` or `new Function`, so they run under the page's CSP
(`script-src 'self'`). `terminal.js` reads one private field that the fit addon
also uses (`_core._renderService.dimensions`); check it after an update.

To update: `npm pack @xterm/xterm @xterm/addon-fit` in an empty folder, extract
with `tar`, copy the files above, and update this table.
