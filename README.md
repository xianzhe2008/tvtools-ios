# TV 桌面工具 iOS 4.4.4 · 贤哲

以 xianzhe2008/tvtools-ios 的既有 SwiftUI / ADB 工程为基础重构。原有应用标识、图标、赞赏图和底层 ADB 协议（RSA 授权、Shell、Sync、流式安装、截图、按键队列）保留。iOS 18+，使用 Xcode 26 SDK 构建，iOS 26 使用原生标签栏，旧版使用已有兼容标签栏。

## 4.3.1 安装兼容性

小米、Redmi 和 SDK 未知的设备优先传完整 APK，核对远端长度后再提交一次。其他支持新安装协议的机型可在内置下载项选择「兼容安装」。检测到安装限制时只请求系统确认，未弹窗可尝试打开电视下载管理器或手动打开 Download 中的 APK。固件可能不提供下载管理器或安装入口。

安装请求后断线时自动重连原地址核对已知目标包。不会重发安装或改动默认主页。重连失败可手动复核。切换电视或主动断开会清除记录。相同地址和设备标识不能唯一证明是同一台电视。

## 免费声明与版权归属

© 2026 贤哲。本软件免费提供，赞赏完全自愿。本软件原创代码、界面设计及文案的权利归贤哲所有。未经授权，禁止倒卖、捆绑收费或冒用作者名义发布。第三方软件及开源组件保留原有权利与许可。请通过 [项目仓库](https://github.com/xianzhe2008/tvtools-ios) 核对来源。

## 仅用 iPhone 部署 Aerial

连接已授权的电视后，选择「桌面 → Aerial」。已经启用时先试用，核对守护版标记及 HOME 候选。安装标准版和更换主页是两步。系统不允许更换时可在电视应用菜单打开，不能承诺消除固件开机广告。
「直接安装到电视」按固件选择 Android 安装会话、流式安装或旧机文件安装。x32a0 不再强制只传文件。已知策略禁止静默安装时，只请求电视界面确认。直接安装收到拒绝时停止，不自动重试。「在电视上确认安装」请求一次系统安装界面。「仅传文件」不会触发安装，之后可手动点按钮请求安装。安装界面是否出现由电视决定。
内置 4 项桌面选择及 5 款电视软件，目录离线可见。APK 从各项目的 GitHub Release 按需获取，校验文件长度和 SHA-256。Aerial 来自 [pengchujin/aerial-tv](https://github.com/pengchujin/aerial-tv/releases/tag/v2.33)。安装包不随 IPA 分发。

## 功能

- **连接**：局域网扫描、手动填写 IP、ADB TCP 5555 授权、品牌/型号/系统/存储识别。
- **应用**：包列表、搜索、中文包名、启动、停用/启用、用户级卸载/恢复、批量清理、导出、本地 APK 传输；新增手机端常用应用快捷网格，隐藏/恢复仅影响手机快捷入口。
- **桌面**：集成 [zzusec/tv-desktop](https://github.com/zzusec/tv-desktop) 的固定发布包；下载、长度与 SHA-256 校验；HOME 候选、默认解析、前台预览、主页键实测和原厂桌面恢复指引。原云端桌面/应用/游戏厅清单继续提供，标注其来源且没有发布方校验值。
- **遥控**：单屏方向键或滑动触控板、左右手返回键、长按方向和音量、确认、返回、主页、菜单、电源、音量、输入源、设置、网络设置、截图、文字/链接推送、亮度、睡眠定时。具体指令是否支持由电视固件决定。
- **更多**：Shell 命令、收藏、存储、缓存清理、设备设置、日志。高级 Shell 是显式用户输入，不受普通应用管理的桌面保护规则约束。

## 桌面安装及回退

1. 在自己的 Android TV 上开启网络 ADB 调试并授权手机；在连接页确认设备。
2. 桌面页刷新 HOME 候选，确认原厂桌面可用。不要删除原厂桌面。
3. 在「更多桌面」中选择 TV Desktop，确认下载。固定下载版本为上游 `v2.5-tv.1`、包名 `com.gathin.tvhome`、APK 内版本 2.5 / versionCode 6。
4. 校验文件的官方 SHA-256 和大小（436858 字节）后才传输。APK 使用上游调试证书；签名冲突时不能覆盖安装，不要为此卸载唯一可用桌面。
5. 点击预览；老固件不支持 HOME 查询时，可使用上游 README 记录的专项启动入口（已安装且启用才启动），并观察电视。预览不会改变默认 HOME。
6. 在电视的设置 → 应用/默认应用 → 主页应用中手动选择，按主页键实测。各品牌菜单不同、部分电视不支持第三方 HOME。
7. 恢复原厂桌面：通过电视设置选择原厂主页应用；若已停用，核实原厂包身份后在应用页点启用。不能判断 HOME 时，普通应用页停用、卸载、清除与批量操作会保守拒绝。不要绕过这些限制批量操作系统应用。
8. 用完关闭电视网络调试。

TV Desktop 声明 Android 4.4/API 19 编译兼容，上游在 Sony BRAVIA 4K 2015 / Android 7 做过实测；本 iOS 整合版本并未逐台验证。Tizen、webOS、仅支持 ADB TLS 配对的设备不支持原 TCP ADB 流程。TCL 等明确禁止静默安装时停止 PM 安装命令，不修改任何系统策略，交由电视系统确认。

## 构建

需要 macOS、Xcode 26、XcodeGen（`brew install xcodegen`）。

```bash
xcodegen generate
bash Tools/test-desktop-core.sh
python3 -m unittest discover -s Tests -p 'test_*.py' -v
xcodebuild -project TVTools.xcodeproj -scheme TVTools \
  -configuration Release -sdk iphoneos -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

XcodeGen 从 `project.yml` 生成 `TVTools.xcodeproj` 和 `TVTools/Info.plist`。使用 Xcode 打开工程，在 Signing & Capabilities 设置自己的 Apple 开发者签名后可安装真机。如果无签名，GitHub Actions 会打包 unsigned IPA，需用户自行签名。

GitHub Actions 在 PR、main push 或手动运行时执行桌面 Swift 单元测试、Python 假 ADB 测试、模拟器自测和无签名 IPA 构建。只有 main 上的非 PR 运行且测试成功才发布 Release。

## 源码结构

```
TVTools/
  ADBClient.swift, ADBKey.swift   # ADB 协议、单次请求与密钥
  ContentView.swift             # 五页导航、确认弹窗
  Models/
    DesktopCore.swift           # 纯 Foundation：HOME 组件、解析、查询、发布元数据
    TVViewModel.swift           # 共享状态、连接、扫描
    TVViewModel+Apps.swift      # 包管理与保护
    TVViewModel+Desktop.swift   # HOME 预览、验证、手动还原
    TVViewModel+Install.swift   # 下载、校验、传输、安装兼容
    TVViewModel+Remote.swift    # 遥控、截图
    TVViewModel+Maintenance.swift
    LogStore.swift
  Services/APKDownloader.swift
  UI/                           # 分页 SwiftUI 与共享组件
Tests/                          # 纯 Swift 解析测试与 Python 假 ADB 测试
Tools/                          # CI 仿真与测试脚本
```

## 来源及许可

上游 [TV Desktop](https://github.com/zzusec/tv-desktop) 基于 [Gathin23/CleanYourTV](https://github.com/Gathin23/cleanyourtv)，MIT；字体采用独立 SIL OFL。本工程只参考简洁网格、快捷入口和安全预览设计，并从上游 Release 直接下载经固定 SHA-256 验证的 APK，不包含上游 APK、Android 源码、图标、字体或截图。上游 [发布说明](https://github.com/zzusec/tv-desktop/releases/tag/v2.5-tv.1) 含签名与兼容性注意事项。

## 验证边界

本次代码交付环境为 Linux，无 Swift 编译器、Xcode、模拟器或实际电视。Python 测试及结构检查可以本地完成；Swift 测试、iOS 编译与真机 ADB/install/HOME/遥控仍须按 CI 与 `VALIDATION.md` 验证。本源码不宣称已产生可安装 IPA。

### 4.4.0 云端更新与电视设置

「更多 → 云端更新」从 https://xianzhe2008.github.io/tv/updates.json 获取版本与规则。默认开启，可关闭或手动检查。仅请求同一份静态文件，不附带电视地址、型号或应用列表。网络失败保留缓存和内置清单。IPA 仍需用户自己签名。更新下载页时把文件名、版本和构建号、字节数、SHA-256 与清单同步，每次递增 revision。fileFirstBrands 只能指定预设品牌改用先传后装，不能放开权限。releases 只允许替换内置项目同仓库的版本和校验信息，具体字段见 UpdateFeed.swift。云端不能下发 shell 命令。
「桌面 → 电视安装设置」请求打开系统页面。只对可信来源确认安装。AOD 和通电保持唤醒位于「更多」，用户主动设置后读回。部分电视不支持，配置写入不代表真实屏幕状态。

桌面页新增「一键部署 Aerial」。先传完整文件、核对长度后申请安装。已知系统限制直接安装时交给用户在电视上确认，明确收到静默安装禁用回执时会为手动确认准备 Download 中的文件。仅在安装器可解析且文件匹配时使用媒体库只读 URI。断线后不重发安装。返回前台时检查本次连接并尝试恢复，主动断开或结束进程后不会自动重连。

### 4.4.1 传输后核对

传完文件后优先读 ADB sync STAT。无法读取时分别检查 stat 和 wc，仍无有效数字时可回读不超过 32 MiB 的 APK 核对 SHA-256。两次读取之间留出短暂写入时间。一键部署在临时目录无法核实时可再传一次到下载目录，请用户在电视确认。明确的大小或内容不符会停止。电视仍可能限制安装及主页选择。

### 4.4.2 电视能接收文件，但安装器打不开路径

在支持安装会话的 TCL 上，一键部署优先把字节写入系统分配的会话。校验写入回复后才提交，连接中断不会自动重放提交。其他机型若明确报告无法打开本次 APK，支持会话时可切换一次。系统禁止直接安装时仍使用电视确认界面。系统报告成功后还会核对目标包。

### 4.4.3 离线部署与广告组件核对

发布构建在复制 .app 后执行 bash Tools/embed-aerial.sh Payload/TVTools.app。脚本只接受上游 v2.33 的标准版、Lite 原件，逐个核对 SHA-256、长度和压缩包结构。第三方声明见 TVTools/AerialNotices.txt。应用运行时再次核对文件。未运行此脚本的本地构建仍可联网下载。云清单指定不同摘要时不会拿旧文件冒充新版。

内置清单中其他应用保留下载，连接失败可查询同一仓库的发布接口。只缓存有摘要和大小且不大于 128 MiB 的包，总缓存限制为 200 MiB，iOS 可回收。两个入口均依赖 GitHub，无法保证所有网络下首次下载可用。

参考 https://github.com/Gathin23/cleanyourtv 的可恢复清理思路，原生实现固定包名核对。仅处理已知广告系统包。每次先查看、确认并读取 user 0 原有启用状态，核实变更后允许本次连接内恢复。未使用外部脚本或远端停用清单。不会自动停用原厂桌面。
