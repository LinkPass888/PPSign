<p align="center">
  <picture><source media="(prefers-color-scheme: dark)" srcset=".github/images/icon-rounded-dark.svg"><source media="(prefers-color-scheme: light)" srcset=".github/images/icon-rounded-light.svg"><img src=".github/images/icon-rounded-light.svg" width="128" alt="PPSign"></picture>
</p>

<h1 align="center">PPSign</h1>

<p align="center">
  <b>Sign and install iOS apps on device</b><br>
  with your own certificate or your Apple ID
</p>

<p align="center">
  <a href="https://github.com/LinkPass888/PPSign/releases"><img src="https://img.shields.io/badge/iOS-16%2B-2070C0" alt="Release"></a>
  <a href="https://github.com/LinkPass888/PPSign/releases"><img src="https://img.shields.io/badge/Swift-6-70C0C0" alt="Downloads"></a>
  <a href="./LICENSE"><img src="https://img.shields.io/github/license/LinkPass888/PPSign?label=license&color=D090D0" alt="License"></a>
</p>

<p align="center">
  <b>English</b> · <a href="./README.zh-CN.md">简体中文</a>
</p>

<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/images/Image-dark.png"><source media="(prefers-color-scheme: light)" srcset=".github/images/Image-light.png"><img alt="PPSign" src=".github/images/Image-light.png"></picture></p>

PPSign is derived from [Feather](https://github.com/claration/Feather) by [claration](https://github.com/claration) and [RyukSign](https://github.com/faroukbmiled/RyukSign) by [faroukbmiled](https://github.com/faroukbmiled), with a Tweak Manager, a file transfer server, a better download manager and curated repositories added on top. Upstream attribution is kept, see [Acknowledgements](#-acknowledgements).

## ✨ Features

### Added on top of Feather

| | |
|---|---|
| 🧩 **Tweak Manager** | Import, organize and inject `.dylib`, `.deb`, `.framework`, `.bundle` and `.appex` files, with per-file settings and a dependency inspector |
| ⬇️ **Downloads** | Background downloads with Live Activities, Dynamic Island and an in-app overlay |
| 📡 **File Transfer** | Upload IPAs and tweaks from a browser or mount over WebDAV, with optional password |
| 🔄 **Updates** | See which Library apps have a newer version in your sources, pick or pin the source, or ignore an app |
| 📚 **Sources** | Offline copies that open instantly, favorites, sorting and combined news |
| 🍎 **Apple ID signing** | Sign in with your Apple ID (2FA and team selection included) and sign apps with a free developer account, refreshed every 7 days; GitHub repositories work as sources too |
| 🎛️ **Customization** | Curated repositories and a configurable tab bar |

### From Feather

- Sign and install apps with a `.p12` and `.mobileprovision` pair (Zsign)
- [AltStore](https://faq.altstore.io/distribute-your-apps/make-a-source#apps) repository support
- Detailed app and certificate info
- Signing options for appearance, Files app support, compatibility patching and Liquid Glass
- No tracking or analytics

## ⚙️ How it works

Apps are signed on device with Zsign using your certificate pair, then installed one of two ways.

**Local server.** PPSign hosts the IPA on a local HTTPS server (certificates from [backloop.dev](https://backloop.dev/)) and opens `itms-services://?action=download-manifest&url=<PLIST_URL>`. On iOS 18 this needs the `Associated Domains`, `Custom Network Protocol`, `MDM Managed Associated Domains` and `Network Extensions` entitlements. Without them, the manifest can be served by an external server such as [plistserver](https://github.com/nekohaxx/plistserver) while the IPA stays local.

**Pairing.** With a [pairing file](https://github.com/jkcoxson/idevice_pair) and a VPN, PPSign connects to `10.7.0.1` over AFC, uploads the IPA to `/PublicStaging/` and installs it directly, like `ideviceinstaller` but on device. A computer is needed once to create the pairing file.

## 📥 Download

Get the latest `.ipa` from [Releases](https://github.com/LinkPass888/PPSign/releases).

## 🔨 Building

Requires Xcode 27 and Rust (`rustup target add aarch64-apple-ios`). See [CONTRIBUTING.md](.github/CONTRIBUTING.md) for details.

```bash
git clone --recursive https://github.com/LinkPass888/PPSign.git
cd PPSign
make deps
make rust
open PPSign.xcworkspace
```

`make deps` fetches the SSL pack for the local install server. Set your own team in Xcode to sign.

## 🤝 Contributing

Read the [contribution guide](.github/CONTRIBUTING.md).

## 🙏 Acknowledgements

- [claration](https://github.com/claration), author of [Feather](https://github.com/claration/Feather)
- [faroukbmiled](https://github.com/faroukbmiled), author of [RyukSign](https://github.com/faroukbmiled/RyukSign)
- [SideInstaller by FrizzleM](https://github.com/FrizzleM/SideInstaller), whose Rust core (`RustCore/`, see its README and license) powers Apple ID sign-in, provisioning, signing, pairing and installation
- [idevice](https://github.com/jkcoxson/idevice), used to talk to `installd`
- [isideload](https://github.com/nab138/isideload), Apple ID authentication and developer-portal signing
- [backloop.dev](https://backloop.dev/), localhost with a public SSL certificate
- [Vapor](https://github.com/vapor/vapor), HTTP server
- [Zsign](https://github.com/zhlynn/zsign), on-device signing
- [ElleKit](https://github.com/tealbathingsuit/ellekit), tweak injection
- [LiveContainer](https://github.com/LiveContainer/LiveContainer), fixes and help
- [Nuke](https://github.com/kean/Nuke), image caching
- [Asspp](https://github.com/Lakr233/Asspp), HTTP server reference
- [plistserver](https://github.com/nekohaxx/plistserver), hosted at https://api.palera.in

## 📄 License

[GPL-3.0](./LICENSE), the same license as Feather. The full source for every release is this repository. Contributions are licensed under GPL-3.0. `RustCore/` is incorporated from SideInstaller by FrizzleM under its own license (`RustCore/LICENSE-SideInstaller.md`): source distribution with attribution, no commercial use.

> **Disclaimer:** PPSign is only distributed on this GitHub page. Copies hosted elsewhere may be malicious.
