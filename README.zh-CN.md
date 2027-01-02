<p align="center">
  <picture><source media="(prefers-color-scheme: dark)" srcset=".github/images/icon-rounded-dark.svg"><source media="(prefers-color-scheme: light)" srcset=".github/images/icon-rounded-light.svg"><img src=".github/images/icon-rounded-light.svg" width="128" alt="PPSign"></picture>
</p>

<h1 align="center">PPSign</h1>

<p align="center">
  <b>在设备上签名并安装 iOS 应用</b><br>
  使用你自己的证书或 Apple ID
</p>

<p align="center">
  <a href="https://github.com/LinkPass888/PPSign/releases"><img src="https://img.shields.io/badge/iOS-16%2B-2070C0" alt="iOS 16+"></a>
  <a href="https://github.com/LinkPass888/PPSign/releases"><img src="https://img.shields.io/badge/Swift-6-70C0C0" alt="Swift 6"></a>
  <a href="./LICENSE"><img src="https://img.shields.io/github/license/LinkPass888/PPSign?label=license&color=D090D0" alt="License"></a>
</p>

<p align="center">
  <a href="./README.md">English</a> · <b>简体中文</b>
</p>

<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/images/Image-dark.png"><source media="(prefers-color-scheme: light)" srcset=".github/images/Image-light.png"><img alt="PPSign" src=".github/images/Image-light.png"></picture></p>

PPSign 衍生自 [claration](https://github.com/claration) 的 [Feather](https://github.com/claration/Feather) 与 [faroukbmiled](https://github.com/faroukbmiled) 的 [RyukSign](https://github.com/faroukbmiled/RyukSign)，在此基础上增加了插件管理器、文件传输服务器、更完善的下载管理器与精选软件源。上游署名完整保留，见[致谢](#-致谢)。

## ✨ 功能

### 在 Feather 基础上新增

| | |
|---|---|
| 🧩 **插件管理器** | 导入、整理并注入 `.dylib`、`.deb`、`.framework`、`.bundle` 与 `.appex` 文件，支持逐文件设置与依赖检查 |
| ⬇️ **下载** | 后台下载，支持实时活动、灵动岛与应用内悬浮显示 |
| 📡 **文件传输** | 通过浏览器上传 IPA 与插件，或以 WebDAV 挂载，可选密码保护 |
| 🔄 **更新** | 查看资料库中哪些应用在软件源里有新版本，可选择或固定来源，也可忽略某个应用 |
| 📚 **软件源** | 离线副本即开即用，支持收藏、排序与聚合资讯 |
| 🍎 **Apple ID 签名** | 登录 Apple ID（支持双重认证与团队选择），用免费开发者账号签名应用，每 7 天刷新；GitHub 仓库也可作为软件源 |
| 🎛️ **自定义** | 精选软件源与可配置的标签栏 |

### 来自 Feather

- 使用 `.p12` 与 `.mobileprovision` 证书对签名并安装应用（Zsign）
- 支持 [AltStore](https://faq.altstore.io/distribute-your-apps/make-a-source#apps) 软件源
- 详细的应用与证书信息
- 外观、文件 App 支持、兼容性修补与液态玻璃等签名选项
- 无追踪、无分析

## ⚙️ 工作原理

应用在设备上使用 Zsign 与你的证书对完成签名，然后通过以下两种方式之一安装。

**本地服务器。** PPSign 在本地 HTTPS 服务器上托管 IPA（证书来自 [backloop.dev](https://backloop.dev/)），并打开 `itms-services://?action=download-manifest&url=<PLIST_URL>`。在 iOS 18 上这需要 `Associated Domains`、`Custom Network Protocol`、`MDM Managed Associated Domains` 与 `Network Extensions` 权限。没有这些权限时，清单文件可由 [plistserver](https://github.com/nekohaxx/plistserver) 等外部服务器提供，IPA 仍留在本地。

**配对。** 借助[配对文件](https://github.com/jkcoxson/idevice_pair)与 VPN，PPSign 通过 AFC 连接到 `10.7.0.1`，将 IPA 上传到 `/PublicStaging/` 并直接安装，相当于在设备上运行 `ideviceinstaller`。配对文件需要用电脑创建一次。

## 📥 下载

从 [Releases](https://github.com/LinkPass888/PPSign/releases) 获取最新 `.ipa`。

## 🔨 构建

需要 Xcode 27 与 Rust（`rustup target add aarch64-apple-ios`）。详见 [CONTRIBUTING.md](.github/CONTRIBUTING.md)。

```bash
git clone --recursive https://github.com/LinkPass888/PPSign.git
cd PPSign
make deps
make rust
open PPSign.xcworkspace
```

`make deps` 会拉取本地安装服务器所需的 SSL 包。在 Xcode 中设置你自己的团队进行签名。

## 🤝 参与贡献

请阅读[贡献指南](.github/CONTRIBUTING.md)。

## 🙏 致谢

- [claration](https://github.com/claration)，[Feather](https://github.com/claration/Feather) 作者
- [faroukbmiled](https://github.com/faroukbmiled)，[RyukSign](https://github.com/faroukbmiled/RyukSign) 作者
- [FrizzleM 的 SideInstaller](https://github.com/FrizzleM/SideInstaller)，其 Rust 核心（`RustCore/`，见其 README 与许可证）提供 Apple ID 登录、描述文件、签名、配对与安装能力
- [idevice](https://github.com/jkcoxson/idevice)，用于与 `installd` 通信
- [isideload](https://github.com/nab138/isideload)，Apple ID 认证与开发者门户签名
- [backloop.dev](https://backloop.dev/)，带公开 SSL 证书的 localhost
- [Vapor](https://github.com/vapor/vapor)，HTTP 服务器
- [Zsign](https://github.com/zhlynn/zsign)，设备上签名
- [ElleKit](https://github.com/tealbathingsuit/ellekit)，插件注入
- [LiveContainer](https://github.com/LiveContainer/LiveContainer)，修复与帮助
- [Nuke](https://github.com/kean/Nuke)，图片缓存
- [Asspp](https://github.com/Lakr233/Asspp)，HTTP 服务器参考
- [plistserver](https://github.com/nekohaxx/plistserver)，托管于 https://api.palera.in

## 📄 许可证

[GPL-3.0](./LICENSE)，与 Feather 相同。每个发布版本的完整源码即本仓库。贡献以 GPL-3.0 授权。`RustCore/` 引入自 FrizzleM 的 SideInstaller，遵循其自身许可证（`RustCore/LICENSE-SideInstaller.md`）：源码分发需署名，不得商用。

> **免责声明：** PPSign 仅在本 GitHub 页面分发。其他渠道的副本可能含有恶意内容。
