# 4.0.0 回归验证与发布清单

## 本次交付状态

- 以原 GitHub 仓库完整源码为基线；原图标、赞赏图、ADBClient、ADBKey、CrashLog 以及旧审计文档保留。
- 版本号主动更新为 4.0.0 / 24（项目原来为 3.5.0 / 23），Bundle ID 保持原值。
- 设计来源：zzusec/tv-desktop，固定发布 v2.5-tv.1；校验值来自该发布的 GitHub asset digest 与发布说明，未在本环境下载 APK。
- GitHub App 创建分支时返回 403 Resource not accessible by integration，未修改远端仓库，未发布 Release。
- Python fake ADB fixture/ADB 包序列化测试通过；YAML 可解析；Swift 测试和 Xcode 构建需在 macOS 的 CI 执行。

## 建议的验证顺序

1. 解压源码，执行 README 中的 XcodeGen、Swift 测试、Python 测试、Xcode 编译。
2. 在 iOS 18 和 iOS 26：检查启动、五页导航、确认弹窗、应用网格、搜索和状态显示。
3. 在自己的电视：扫描、连接、RSA 授权、断开/重新连接；核对 Android SDK、品牌和 HOME 信息。
4. 在原厂桌面可正常返回的前提下，装一个不关键的测试 APK；检查下载、取消、传输、电视确认、安装成功及失败状态。
5. 测试 ADB 遥控方向/确认/返回/Home/音量/信号源、截图、文字以及网络设置。对不支持的功能记录固件型号与回复。
6. 在桌面页查询 HOME 候选、默认解析、单个候选预览、官方 TV Desktop 预览。确认未自动改变默认值、未停用任何桌面。
7. 比对官方 APK 的 SHA-256，模拟校验失败时应阻止 APK 传输；已安装 TV Desktop 但独立回退不可确认时应阻止官方升级。
8. 使用电视手动选择主页应用，再运行主页键测试。保留原厂桌面，确保不依赖 iPhone/ADB 也能独立恢复。
9. 对一个明确非关键应用执行停用、启用、列表刷新；确认 HOME 候选和受保护包不允许停用/卸载。未知 HOME 固件应拒绝破坏操作。
10. 测试手机快捷入口星标、隐藏、恢复，不应改电视的包启用状态。

## 合入 GitHub

建议建立 `rewrite/tvdesktop-v4` 分支、对照当前 main，然后开 PR；评审并通过 CI 后才合并 main。不要覆盖远端仓库历史或提交 ADB 私钥、设备备份、签名证书。原审计文档的旧版内容只作历史参考。
