# 更新日志

## 1.0.2

- 修复 LiveContainer（含 SideStore + LiveContainer）签名时仅分配单个 App Group 的问题，现同时分配 `SideStore` 与 `AltStore` 双 App Group（#1）
- 清理仓库中未使用的 `app-repo.json` 及旧更新工作流，精简构建触发规则

⚠️ 注意：此前用 PPSign 签过独立版 LiveContainer 的用户，本次升级后覆盖重签会切换 App Group，原组中的设置和数据无法自动保留（且可能会被系统回收），重签前请先记录好现有设置，重签后重新配置。

## 1.0.1

- **直连安装**：导入经典配对文件后可直连本机 lockdownd 安装，无需回环 VPN（需连接 Wi-Fi，或本机开个人热点）
- 下载的 ZIP 自动解包里面的 IPA
- 配对文件改存 Application Support，不进备份

## 1.0.0

- **支持 Apple ID 和证书签名**：多账号、双重认证、团队选择，免费账号 7 天刷新
- **签名安全**：签名时扫描逃逸漏洞，并阻止沙盒逃逸
- **合并权利**：保留应用自带钥匙串组，重签后钥匙串读写正常
- **GitHub 仓库当软件源**：贴仓库链接自动识别发行版并检测更新
