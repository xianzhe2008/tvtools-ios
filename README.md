# TV 桌面工具（iOS 核心版）

用 iPhone 通过 ADB 无线调试（TCP 5555）管理同一 Wi-Fi 下的安卓电视。
这是安卓版「TV桌面工具」的核心功能重构，不是完整复刻：没有机型档案库、云端应用库、守护回滚、一键接管。

## 功能

- 输入电视 IP，ADB 无线连接（CNXN/AUTH RSA 认证，私钥存 iOS Keychain）
- 执行 shell 命令并显示输出
- 列出电视已装包名（`pm list packages`），可搜索
- 对选中包停用（`pm disable-user --user 0`）/ 卸载（`pm uninstall --user 0`），操作前二次确认
- 文件选择器选 APK，用 ADB sync 协议推送到 `/data/local/tmp/` 后 `pm install -r` 安装

## 使用前提

- iPhone 和电视连同一个 Wi-Fi（路由器不要开设备隔离/访客网络）
- 电视已打开「网络调试 / ADB 调试」，且是 5555 明文端口（只有无线调试 TLS 随机端口的机型连不了）
- 首次连接电视会弹「是否允许 USB 调试」，用遥控器点允许并勾选「一律允许」

## 云端打包 IPA（不需要 Mac）

1. 注册 GitHub 账号，新建一个仓库（私有即可）
2. 把本工程全部文件上传到仓库（网页上传或 git push 均可，注意 `.github/workflows/build-ipa.yml` 路径不要丢）
3. 打开仓库的 Actions 页，选「Build Unsigned IPA」，点 Run workflow
4. 等几分钟，构建成功后到仓库 Releases 页下载最新一版的 `TVTools-unsigned.ipa`（手机可直接下，不用解压）；Actions 运行页底部也有同名 artifact 备份

本地有 Mac 的话：`brew install xcodegen && xcodegen generate` 后用 Xcode 打开 TVTools.xcodeproj 即可。

## 签名安装到 iPhone（SideStore）

未签名 IPA 不能直接装，需要用自己的 Apple ID 签名侧载：

1. iPhone 安装 SideStore（按其官网指引，需要一次电脑辅助或按最新免电脑流程，以官网为准）
2. 在 SideStore 里用 Apple ID 登录（建议用小号，侧载有账号风险）
3. 导入 `TVTools-unsigned.ipa` 安装
4. 首次打开若提示不受信任，到 设置 → 通用 → VPN与设备管理 里信任开发者

## 7 天续签

免费 Apple ID 签名有效期 7 天，过期 App 打不开。到期前在同一 Wi-Fi 下打开 SideStore 点 Refresh 续签即可，不用重装。付费开发者账号（99 美元/年）可签 1 年。

## 风险（重要）

- **删/停原厂桌面会黑屏**：如果原厂桌面是电视里唯一能接主页键的应用，停用或卸载后屏幕会黑、反复闪，严重时只能恢复出厂设置或刷机。小米等机型尤其不要动原厂桌面。正确顺序：先装好替代桌面并设为默认，再考虑动原厂的。
- **ADB 权限很高**：能装卸系统应用。只对自己的电视操作，命令看不懂就不要执行。
- **用完关 ADB**：操作完在电视设置里关掉网络调试/ADB，否则同一 Wi-Fi 下任何人都能连你的电视。
- 侧载签名用 Apple ID 有被苹果限制的风险，建议用小号。
- 本工程在 Linux 环境编写、未在 Xcode 实机编译验证，云端构建若报错，把 Actions 日志发回再修。

## 工程结构

- `TVTools/TVToolsApp.swift` — App 入口
- `TVTools/ContentView.swift` — SwiftUI 界面与 ViewModel
- `TVTools/ADBClient.swift` — ADB 协议（CNXN/AUTH/OPEN/OKAY/WRTE/CLSE、shell、sync 推送）
- `TVTools/ADBKey.swift` — RSA 2048 密钥、SHA1 PKCS#1 v1.5 签名、Android 公钥格式编码
- `project.yml` — XcodeGen 工程描述（iOS 16+，含本地网络权限说明）
- `.github/workflows/build-ipa.yml` — GitHub Actions 云端打包未签名 IPA
