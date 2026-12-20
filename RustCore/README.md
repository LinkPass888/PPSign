# RustCore

PPSign's unified Rust engine: Apple ID sign-in (2FA, team selection),
developer-portal provisioning, on-device IPA signing, pairing, RSD tunnel,
installation, and sideloaded-app enumeration, exposed to Swift through the
C FFI in `include/` (`sideinstaller.h` for the `si_*` surface, `idevice.h`
for the idevice FFI).

This code is incorporated from **SideInstaller by FrizzleM**
(https://github.com/FrizzleM/SideInstaller), `rust-core/` at commit
`c4681c8`, under its license in `LICENSE-SideInstaller.md`: source
distribution with attribution, no commercial use. Changes made for PPSign
are recorded in git history.

Vendored forks under `vendor/` (see `vendor/forks.txt`):

- `idevice` and `idevice-ffi` — MIT, from jkcoxson/idevice
- `isideload` — MIT, from nab138/isideload
- `apple-codesign-quick` — from Dadoum/apple-crates

## Building

`scripts/build-rust.sh` builds the device static library with cargo
(`aarch64-apple-ios`, deployment target 16.0 to match the app) and packages
`RustCore/SideInstallerFFI.xcframework`, which the Xcode project links.
The xcframework is a build product and is not committed. CI caches the
cargo registry and `RustCore/target`.
