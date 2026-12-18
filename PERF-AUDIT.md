# TVTools 性能与功能审计报告

- 审计对象：`TVTools/ContentView.swift`（1959 行）、`ADBClient.swift`（1183 行）、`ADBKey.swift`（245 行）、`PackageInfo.swift`（407 行）、`CrashLog.swift`（74 行）、`TVToolsApp.swift`（14 行）、`project.yml`
- 方式：只读静态审计，未改代码、未真机跑 Instruments。行号以当前工作区版本为准（关于页写 3.3.5，`project.yml` MARKETING_VERSION 3.3.6，两处不一致，见 F-52）。
- 背景：用户反馈"软件有点卡"。注意代码里已经做过一轮优化（日志 0.15s 合并刷新 L44-63、极光改静态 L800、卡片去 glassEffect L831、只渲染当前页 L1178-1183、应用列表 LazyVStack L1352、进度 2% 节流 L457-464、按键批量合并 L374-393），所以现在的卡不是那些老问题，而是下面这些残留项叠加。

---

## 结论先行：卡顿主因排序

| # | 主因 | 证据 | 体感 |
|---|------|------|------|
| 1 | **单 ObservableObject 全量失效**：24 个 `@Published` 全在一个 `TVViewModel`，`ContentView` 一个 `@StateObject` 观察它。任何一个属性变化（打字、拖滑杆、日志刷、进度、isBusy）都让整个 `ContentView.body` 重算：header + 当前页 + 标签栏 + 全部弹窗修饰符 | ContentView.swift:5-34, 1099, 1108-1170 | 全局性卡：打字、拖滑杆、滚动时后台刷日志都掉帧 |
| 2 | **日志渲染**：单个 `Text(vm.log)` 最多 2.4 万字等宽字体整段重排版 + 每次 flush 强制 `scrollTo`；flush 每 0.15s 一次（约 6.6 次/秒），且日志卡不在当前页时（应用页/桌面页）照样触发整页重算 | L56-61, 1843-1856 | 安装/批量停用/连接期间持续卡 |
| 3 | **每行日志在主线程同步 fsync 落盘**：`appendLog` 先 `CrashLog.write`，内部 `write + fsync`；ADB 每条日志还单独起一个 `Task { @MainActor }` | L44-45, 72-74；CrashLog.swift:39-50 | 日志密集时主线程被磁盘同步写反复打断 |
| 4 | **输入框/滑杆直绑 ViewModel**：IP、搜索、推送文字/链接、Shell 命令、亮度、音量全绑 `vm.xxx`，每敲一字/拖一格 = 一次全页重算；搜索还叠加全表过滤 | L15, 23-26, 1230, 1348, 1603-1625, 1696 | 打字跟手差、滑杆拖动卡、搜索输入卡 |
| 5 | **主线程同步大文件 IO**：ViewModel 是 `@MainActor`，其 `Task {}` 继承主 actor；选 APK 后 `copyItem`、云端下载后 `data.write`、截图 PNG 提取/解码都在主线程同步跑 | L5, 439-454, 610-626, 396-438 | 选大 APK / 下载完成 / 截图回来瞬间冻住 |
| 6 | **进度回调 Task 洪水**：ADB 每 16KB 回调一次进度，回调里先无条件起 `Task { @MainActor }`，节流判断在主线程里面才做。50MB APK ≈ 3200 个主线程 Task；流式安装最多试 3 路 + 落盘推送 3 通道，倍增 | L500, 510, 457-464；ADBClient.swift:455-460, 847-853 | 安装期间 UI 被唤醒洪水挤占 |
| 7 | **滚动绘制成本**：全屏 MeshGradient + 两层 RadialGradient 打底，所有卡片半透明渐变填充叠在上面滚动混合；每行应用卡 = 渐变面板+描边+图标渐变+阴影+5 个胶囊按钮（每个带 LiquidPress 的渐变/描边/clipShape/弹簧）；全文 18 处 `.shadow`，无 `drawingGroup` 栅格化；桌面页目录列表还不是 Lazy 的 | L799-826, 828-842, 846-871, 1365-1423, 1438-1451 | 应用页/桌面页滚动掉帧 |
| 8 | **常驻动画**：`BreathingDot` repeatForever 永不停（header 一颗、连接页 hero 一颗），扫描时 RadarView 同理；标签栏真 glassEffect 实时折射 + 大阴影；切页整页销毁重建 | L1922-1939, 1941-1959, 1079-1095, 1178-1183 | 待机也耗 GPU/电；切页有顿挫、滚动位置丢失 |
| 9 | **遥控"迟钝感"不是帧率问题**：方向键是普通 `Button`，松手才触发；无长按连发；按键还要排队等 ADB opMutex，前面的长操作（安装/截图）能堵几分钟且无提示 | L1665-1688, 374-393；ADBClient.swift:714-733 | 按遥控觉得慢半拍、连按跟不上 |

一句话：**先拆状态（或迁 `@Observable`）+ 日志独立/降频 + 输入滑杆改本地 State**，这三件做完，体感卡顿预计去掉大半；再处理主线程 IO 和绘制成本。

---

## 一、性能审计（逐项）

### P-1 [P0] 单 ViewModel 全量失效（架构级）
- 证据：`TVViewModel: ObservableObject`，24 个 `@Published`（L7-34）；`ContentView` 仅 `@StateObject vm`（L1099），五页+header+标签栏全是它的计算属性（L1112-1122, 1185-1860）。
- 机制：`ObservableObject` 的 `objectWillChange` 不区分属性。`vm.log` 每 0.15s 变一次，正在看的应用页 LazyVStack 可见行全部重算（每行还要跑 `PackageInfo.meta` 查表、`DS.hueGradient` 分配 10 组调色板数组 L788-796、`disabledPackages.contains` 线性查找 L1367）；`vm.progress` 变，桌面页全部目录卡重算；打字、拖滑杆同理。
- 修复（任选，推荐 a）：
  a. 迁 `@Observable`（部署目标 iOS 18，`project.yml:5`，可用）：视图只订阅实际读到的属性，日志变化不再惊动应用页。改动面：删 `@Published`、`@StateObject`→`@State`、绑定用 `@Bindable`。
  b. 不迁则拆分：`LogStore`、`InputState`（搜索/推送/命令/滑杆改视图本地 `@State`，提交时才传给 VM）、连接状态与业务数据分开。
- 附带：`deviceInfo/storageRows` 是元组数组 `[(String,String)]`（L16, 27），不可 Equatable，每次赋值必刷新；改结构体 + Equatable 可让 SwiftUI 跳过无变化更新。

### P-2 [P0] 日志整段 Text 重排版 + 强制滚底
- 证据：L1846-1855 单 `Text(vm.log)`，上限 24000 字、截尾 16000（L60）；`onChange(of: vm.log)` 无条件 `scrollTo`（L1852-1854）。
- 机制：SwiftUI 对单个 Text 做整段 shaping/布局，1.6 万字等宽小字在每次 flush（6.6 次/秒）全量重排；用户手动上翻看日志也会被拽回底部。日志卡出现在连接/桌面/遥控/更多四页（L1288, 1462, 1632, 1815 `logCard`），唯独应用页没有——但失效是全页级的（见 P-1），在应用页时日志照样刷。
- 修复：日志只保留尾部 3000-4000 字渲染；或按行拆 `LazyVStack` + 只 append 新行；flush 间隔放宽到 0.3-0.5s；仅当用户已在底部附近时才自动滚底；日志页不可见时不刷 UI（只攒 buffer，切到含日志页再刷）。
- 附带：清空按钮只清 `vm.log`（L1840），不清 `pendingLog`，下一 flush 残留日志会"复活"；也清不了 crash.log 文件。

### P-3 [P0] 每行日志主线程 fsync
- 证据：`appendLog` 第一行 `CrashLog.write(text)`（L45），VM 是 `@MainActor`（L5）；`CrashLog.write` 持锁做 `formatter.string` + `Darwin.write` + `fsync(fd)`（CrashLog.swift:39-50）。ADB 日志回调每行起一个主线程 Task（L72-74），状态回调同理（L77-89）。
- 机制：fsync 是同步磁盘落盘，单次可达数 ms 到数十 ms；连接/安装/批量停用时日志成串，主线程被反复阻塞，且与 P-2 的重排版叠在同一帧。锁还会被 ADB 接收队列、ADBKey 的 `CrashLog.write` 竞争（ADBClient.swift:1136，ADBKey.swift 多处）。
- 修复：日志落盘改后台串行队列异步批量写（攒 0.5s 或 8KB），fsync 只在关键节点（连接开始、崩溃前面包屑）或降为每秒一次；普通 UI 日志不落盘或只写不 fsync。崩溃定位需求保留"关键步骤同步写"，其余异步。

### P-4 [P0] 输入框与滑杆直绑 VM
- 证据：IP `L1230`、搜索 `L1348`、推送文字/链接 `L1603/1610`、Shell 命令 `L1696`、亮度/音量滑杆 `L1619/1624` 全部 `$vm.xxx`。
- 机制：每敲一字全页重算（P-1）；搜索每字再跑 `filteredPackages`：对每个包 `localizedCaseInsensitiveContains`（带 locale 的贵操作）+ `PackageInfo.meta` 查表（L38-41），无防抖；滑杆拖动每步进一格发布一次，遥控页含方向盘大阴影+日志卡，整页陪跑。
- 修复：输入类改视图本地 `@State`，点按钮时传参；搜索加 200-300ms 防抖 + 预计算小写包名/中文名缓存数组，过滤结果存 `@State` 而非计算属性现算；滑杆本地 State，松手才写回 VM 并发送（发送时机现在已是松手 L1619，差的只是绑定）。

### P-5 [P1] 主线程同步大 IO / 大计算
VM 的所有 `Task {}` 继承 `@MainActor`（L5），以下同步段全在主线程：
- `installAPK`：`copyItem` 整个 APK（L449-450）。文件来自 Files/iCloud 时可能边下载边拷，主线程冻数秒；APFS 同卷克隆快，但不能指望。
- `installCatalogApp`：`URLSession.data` 整包进内存（L616），`data.write(to:)` 同步写盘（L618），随后 ADB 层再 `Data(contentsOf:)` 读回（ADBClient.swift:782, 395）。大 APK 三份拷贝（内存 data + 临时文件 + ADB data），峰值内存 2-3 倍包体积。
- `takeScreenshot`：`extractPNG` 把整图转 `[UInt8]` 拷贝（L433），逐字节 `Array(bytes[i..<i+8])` 分配比较（L435-437）：签名在开头时便宜，混入报错文本或无签名时是数百万次小分配；再 `Data(bytes[i...])` 拷贝一份，`UIImage(data:)` 全分辨率解码（L404, 420），显示时 `scaledToFit` 无降采样（L1587）。
- `loadCatalog` JSON 解析在主线程（L596-605，清单小，可忽略）；`makeExport`/`loadPackages` 解析/`loadDeviceInfo` getprop 解析量级小，不是问题。
- `CrashLog.install()` 在 App init 主线程整文件读上次日志（CrashLog.swift:22-24，TVToolsApp.swift:5-7），文件无上限轮转，日志攒大后冷启动先卡一下；`previousLog` 整串常驻内存（CrashLog.swift:12），界面只用尾部 6000 字（L68）。
- 修复：文件拷贝/写盘/PNG 提取/图片解码全部 `Task.detached` 或非隔离 async 函数里做，结果回主线程赋值；截图用 `CGImageSource` 降采样到显示尺寸；云端下载改 `URLSession.download` 落盘 + 进度回调，不整包进内存；crash.log 加大小上限（如 512KB 轮转），启动只读尾部。

### P-6 [P1] 进度与日志的 Task 洪水
- 证据：进度闭包 L500/L510 先起主线程 Task，`updateProgress` 的 2% 节流在 Task 内部（L457-464）；ADB 层每 16KB 回调（ADBClient.swift:460, 853, 591-595）。
- 机制：50MB 包单路 ≈ 3200 个主线程 Task 排队唤醒；流式安装失败还会依次试 pm/cmd/会话式三路全量重传（ADBClient.swift:783-813），再叠落盘推送 sync/exec/base64 三通道（L400-418），Task 数数倍。每个 Task 还与日志 flush、用户触摸抢主线程。
- 修复：节流前移到回调源头（非隔离的原子计数/时间戳判断，变化 ≥2% 或间隔 ≥100ms 才派发主线程）；或进度改 `AsyncStream` + 视图侧 `task` 消费。

### P-7 [P1] 绘制成本：背景、阴影、按钮层数
- 背景：全屏 `MeshGradient`（iOS 18 分支恒真，else 死代码）+ 2 层 `RadialGradient`（L799-826）。静态不重绘，但所有半透明卡片滚动时要与之逐像素混合，GPU 带宽持续占用；`AuroraBackground` 还在赞赏页重复一份（L1869）。
- 卡片：`GlassPanel` 每卡 1 层渐变填充 + 1 层渐变描边（L834-840），已比 glassEffect 轻，但应用行再叠图标渐变+描边+阴影（L1370-1376）、5 个 miniAction 胶囊（渐变底+描边+LiquidPress 的渐变高亮层+描边+clipShape+brightness，L846-871, 1411-1423）。一行约 30+ 图层，LazyVStack 不复用单元格（SwiftUI 语义，滚出即销毁、滚入重建），快速滚动时行构建+图层创建跟不上。
- 阴影：全文 18 处 `.shadow`，半径最大 24（hero L1330、方向盘 L1647、赞赏图 L1894），均无 `shadowPath`/栅格化；阴影在滚动中是最贵的离屏渲染之一。`LiquidPress` 的 `clipShape` 还可能裁掉按钮自身阴影，白付成本（L862）。
- 标签栏：iOS 26 真 `glassEffect(.regular.interactive())` 实时折射（L1083）+ 阴影半径 18，悬浮在滚动内容之上，每帧都要采样背景；拖动时 4 组弹簧动画（pillCenter/stretch/active/pressed L1011-1032）+ `DragGesture(minimumDistance:0)` 每移动一像素改 4 个 `@State` 重算 GeometryReader（L1036-1052）。
- 修复：应用行/目录卡减层（图标去阴影或合并渐变、miniAction 去描边层）；大阴影改小半径或预渲染；背景考虑降为静态图片/单层渐变，MeshGradient 只在连接页 hero 用；标签栏 glass 保留但拖动时降低弹簧数量；`hueGradient` 调色板提为静态常量（L789-794 现在每次调用分配）。

### P-8 [P1] 桌面目录列表非 Lazy + 切页全量重建
- 证据：桌面页 `ScrollView + VStack + ForEach(vm.catalog)`（L1438-1451），目录几十上百条时一次性构建全部卡片；连接页/更多页同样整页 VStack 非 Lazy（L1221, 1692），更多页 8 个 panel + 日志卡一次建完。
- 切页：`page()` 只渲染当前页（L1178-1183），好处是省常驻成本，代价是每次切页整页销毁重建：滚动位置丢失、日志 `onAppear` 滚底（L1855）、BreathingDot/Radar 动画重启、应用页 LazyVStack 重新布局、截图 Image 重新走解码缓存。切到应用页/更多页的顿挫主要来自这里 + P-1。
- 修复：目录改 `LazyVStack`；切页保留已访问页（`opacity`+`allowsHitTesting` 或 ZStack 保活）但配合 P-1 拆状态，避免保活后后台页陪跑失效；或至少对应用页/桌面页保活。

### P-9 [P2] 常驻动画与触感分配
- `BreathingDot`：`repeatForever` 永不停（L1935-1937），断开时圆圈不渲染但动画状态机仍在；连接时 header+hero 两颗同跑（L1200, 1321），带阴影缩放，显示链路永不空闲。修复：断开不启动动画、只保留 header 一颗、或改静态点+连接时一次性动画。
- `RadarView` 扫描期间 repeatForever（L1957），扫描最长约 1 秒量级，可接受；但与 253 个并发探测（见 F-9）叠加时雪上加霜。
- 触感：`LiquidPress.onChange` 每次新建 `UIImpactFeedbackGenerator` 且不 `prepare()`（L867-869），标签栏同理（L1040, 1047）。单次成本小，高频连按时有延迟感；修复：静态复用 generator 并 prepare。
- 全局 `.buttonStyle(LiquidPress())`（L1124）与各按钮显式 `.buttonStyle(LiquidPress())` 并存（15 处），显式覆盖全局不叠加，但维护时易误判；键盘工具栏、`.scrollDismissesKeyboard(.interactively)`（L1125）挂在根视图，每页滚动都参与手势仲裁，成本小。

### P-10 [P2] ADB 层吞吐与拷贝（不卡 UI，但拖慢安装/截图体感）
- `sendMessage` 每包 `payload.reduce` 逐字节算 CRC（ADBClient.swift:1022）+ 整包拷贝拼 packet（L1016-1030）；16KB 分片下 50MB ≈ 5000 万次闭包迭代，在后台队列跑，不卡 UI 但耗电发热、拖慢推送。
- `pushViaSync` 预先把整个文件切成 packets 数组（L575-586），注释写"不整包拼内存"与实现不符，内存里同时有 data + packets 两份。
- 接收缓冲 `buffer = Data(buffer.dropFirst(count))` 每次读消息拷贝剩余缓冲（L1090, 1166）；截图/拉取时缓冲可达 256KB、消息 16KB 级，拷贝量放大十余倍。改环形缓冲或 `Data` 切片+定期压实。
- `pushViaBase64` 整包 base64 字符串（1.33 倍）+ 逐片 shell（L520-532），大包时成千上万次 shell 往返，是兜底通道的固有慢，日志已提示，可接受；但进度回调同样走 P-6 洪水。
- `extractPNG` 见 P-5；`pullFileRaw` 逐帧 `stream = Data(stream.dropFirst(...))` 同类拷贝（L951）。

### P-11 [P2] 扫描的并发爆发
- 证据：`scanLAN` 一次起 253 个 probe Task（L263-270），每个建 `NWConnection` 并在 global 队列挂 0.45s 超时（L294-316）。
- 机制：253 条 TCP 连接瞬间爆发，网络栈与本地网络权限检查集中处理，扫描那一秒 UI 可能顿一下；结果攒齐才一次性显示（L271-273），用户感知是"点了没反应约 1 秒"。
- 修复：限并发（如 32 路信号量分批）、扫到即增量插入列表、超时降到 0.3s。

---

## 二、功能逐项审查

严重度：高=可能误操作/状态说谎/数据损坏；中=功能失败或误导；低=体验/文案。

### 连接 / 扫描
- **F-1 [高] 切电视不清旧状态**：断开/重连/换 IP 时不清理 `packages/disabledPackages/deviceInfo/screenshot/storageRows/catalog/sdkInt/brandKind/writableDir`（`disconnect` L157-160 只改两个标志）。换一台电视后，应用页还是上一台的包列表，点停用/卸载就作用到新电视同名包上；`sdkInt` 残留会影响音量命令选择（L661）；`writableDir` 缓存是 VM 生命周期级（L466, 468），换电视后推送目录可能是错的且永不失效重探。
  修复：连接目标变化或断开时清业务状态；`writableDir/sdkInt/brandKind` 绑到当前 host，失败时失效。
- **F-2 [中] 连接状态会说谎**：状态回调在 `isBusy` 时忽略断开事件（L83-86），长操作期间电视掉线，顶部仍显示"已连接"，操作结束后也没有再同步的机会（不会有下一个状态事件），直到下次命令自动重连。修复：busy 时也记录待同步状态，busy 结束时以 `client.isConnected` 校准一次。
- **F-3 [中] 半开连接等满 30 秒**：电视待机/Wi-Fi 切换后 socket 半开，`connectedFlag` 仍 true，第一条 shell 等满 30s 超时（ADBClient.swift:343），而超时不在可重试集合（L156-162 只认 notConnected/connectionFailed），不自动重连，用户干等 30 秒后手动再点才行。修复：超时也触发一次重连重试（注意 F-20 的非幂等命令问题，需区分命令类型）；或加 NWConnection viability 监听。
- **F-4 [中] `connect()` 不走 opMutex**：公开 `connect`（ADBClient.swift:171）不持锁，靠 VM 的 `isBusy` 守卫（L129）；但 isBusy 本身有竞态（F-30），且扫描/拉目录也占用 isBusy 导致点连接报"正在连接中"误导文案（L129）。并发 connect 会 `disconnect` 掐掉在飞操作。修复：connect 也进 mutex（ensureConnected 内部调用需拆无锁版）。
- **F-5 [低] IP 输入无校验**：粘贴带端口 `192.168.1.10:5555`、带空格换行、主机名都会走到网络层才报含糊错误；`connect` 只 trim `.whitespaces` 不含换行（L130），ADB 层才 trim 全集。修复：输入时解析 host[:port] 并即时提示。
- **F-6 [中] 握手可挂 12 分钟**：发过公钥后每轮等 60s（ADBClient.swift:210），电视反复回 TOKEN 时每轮重发公钥，最多 12 轮（L209-241）；无取消入口（见 F-31）。修复：公钥只发一次，之后再回 TOKEN 直接判授权未通过；连接过程可取消。
- **F-7 [低] 设备信息静默失败且覆盖**：`loadDeviceInfo` 三条 shell 全 `try?`（L168, 188, 194），失败时 `deviceInfo` 被空数组覆盖（L199），`sdkInt/brandKind` 保留旧值与新 rows 不一致；刷新按钮无 busy 守卫可连点（L1263）。`getprop` 解析对值里含 `]: [` 的属性会截断，量级小。
- **F-8 [低] 扫描范围与误报**：只扫 en0 的 /24（L258-260, 274-292），跨网段/访客网络/有线转接/IPv6 扫不到且提示只怪电视；任何开 5555 的设备（盒子、模拟器、其他 ADB 设备）都标"开着 ADB 的电视"（L1242）；结果字符串排序（.100 在 .20 前 L271）；本地网络权限被拒时全部探测失败，提示误导。`localIP` 多个 en0 地址取最后一个、`getnameinfo` 返回值未查（L284-287）。
- **F-9 [低] 扫描不可取消、与连接并发**：扫描中连接按钮可用、连接中扫描按钮可用（L1233-1234 只禁 scanning），扫到列表在连接后仍可点切换目标。

### 应用列表 / 停用 / 卸载 / 批量 / 导出
- **F-10 [高] 批量停用启发式误伤**：`PackageInfo.meta` 兜底规则 `lower.contains("ad")` 判"可删"（PackageInfo.swift:396-398），子串匹配会命中 reader/download/shadow/adapter/broadcast 等正常应用；且该判断排在 `com.android.` 系统包判断之前（L399-401），未知系统包名带 ad 也判可删。批量停用直接吃这个结果（L714-716）。修复：ad 规则改词边界匹配（`.ad.`/`ads`/`advert` 等）且系统包判断前置；批量前二次确认已列名单（L1152-1154 只列前 15 个，超过的看不见）。
- **F-11 [中] 应用行按钮无状态守卫**：打开/停用/启用/卸载/恢复五个 miniAction 不看 `isConnected/isBusy`（L1401-1405），断开或忙碌时可连点，命令在 opMutex 后排队，恢复连接后逐个执行过期意图。修复：统一 disabled 条件。
- **F-12 [中] 操作成败不判读**：`packageAction` 只把输出打日志，失败（如 SecurityException）也照常刷新列表（L359-367），用户不看日志不知道没生效；确认弹窗里动作名是英文原样 `disable com.xxx`（L1146）。修复：判读输出关键字给明确结果提示；动作名中文化。
- **F-13 [中] "恢复"基本用不上**：`pm list packages` 不含已卸载（--user 0）的系统包，列表里根本找不到被卸载的包来点恢复（L338）；恢复入口形同虚设。修复：加 `pm list packages -u` 并标注"已卸载可恢复"分组。
- **F-14 [低] 打开应用不可靠且无反馈**：`monkey -p ... LAUNCHER`（L354）对无 LAUNCHER 入口的 TV 应用（LEANBACK_LAUNCHER）失败，日志只显示 monkey 输出。修复：优先 `cmd package resolve-activity` 解析后 `am start -n`，或 `monkey` 加 leanback category 兜底。
- **F-15 [低] 导出清单会过期**：`exportText` 生成后不随包列表/换电视失效（L753-760, 1747-1752），分享出去可能是旧电视清单；日志不可选中复制（L1846 Text 无 textSelection），排查问题只能截图。

### 桌面安装 / 云端目录
- **F-16 [高] 目录标题与内容可错位**：`loadCatalog` 先改 `catalogTitle` 再拉取（L589），失败时旧目录保留、新标题生效；卡片安装是否设为桌面由 `catalogTitle == "云端桌面"` 决定（L1545），错位时应用会被当桌面装或反之。快速连点两个分类，响应乱序到达时最后到者胜出而非最后点者（无请求序号/取消，L592-608；分类按钮忙碌时不禁用 L1507）。修复：成功才切换标题+内容（原子赋值），加请求代次校验。
- **F-17 [中] 云端下载无校验无上限**：不查 HTTP 状态码（L595, 616 丢弃 response），404 的 HTML 也会当 APK 往下走；APK 整包进内存无大小上限、无完整性校验（哈希/签名）、无下载进度、无取消；`app.package` 直接拼临时文件名（L617），含 `/` 或为空时路径异常；`app.url` 由远端 `apk` 字段拼（L602），含空格/中文未编码会拼出坏 URL。修复：查状态码、download 落盘带进度、校验包名合法性、URL 编码。
- **F-18 [中] 安装成功判读靠子串**：全链路以输出 `contains("Success")` 为准（L505, 524, 532, 556）；路 3 轮询 `pm path`（L542-551），包本来就装着（升级场景）时用户还没在电视上点确认就判成功。本地 APK 安装无 expectedPackage，连 `pm path` 验证都不做（L560）。修复：升级前记录旧版本/时间戳，轮询比对变化；本地包解析包名后同样验证。
- **F-19 [中] 设桌面假设 `.MainActivity`**：`setupDesktop` 写死组件名（L576-577），非 Aerial 的桌面包入口不同则 set-home/am start 静默失败（全 `try?` L581），最后只打一段提示，无成败判读、无 resolve-activity 复核。`pm grant WRITE_SECURE_SETTINGS` 对普通应用大概率失败也不提示。修复：resolve-activity 查真实 HOME 入口再设，逐步判读输出。
- **F-20 [中] 非幂等命令自动重放**：shell 断线重试（ADBClient.swift:321-331）与遥控降级重发（L720-732）不区分幂等性：命令已在电视执行但回执丢失时，`input text`、息屏定时、重启、按键会执行两次（方向键连跳两格即此因之一）。修复：重试白名单（查询类/幂等类），输入类不重放。
- **F-21 [中] 还原原厂桌面副作用**：清空全部无障碍服务 `enabled_accessibility_services ''`（L738），误伤其他无障碍应用；只停用 orchard 两包（L736），其他第三方桌面不管；启用"名字含桌面"的已停用包含启发式误判（L743-746，meta 兜底名"桌面/启动器"）；不设默认桌面、不清 preferred，只按主页键（L748），可能仍进第三方或弹选择器；包列表没拉过时（packages 空）直接跳过停用却照样报完成（L737）；`isBusy=false` 在 `loadDeviceInfo` 之前（L750-751），刷新期间可并发操作。
- **F-22 [低] 安装预处理永久改电视设置**：关 verifier、开非市场安装、清 TCL 黑名单（L491-494）装完不恢复，电视长期处于放宽状态，无提示。至少日志/文案告知。
- **F-23 [低] 死参数与临时文件**：`pushAndInstall(remotePath:)` 参数全程未用（L490，实际用探测目录 L506）；本地 APK 拷贝与云端下载的临时文件从不清理（L448, 617），tmp 靠系统回收；文件选择器放行任意类型（L1138 `.data`），选错文件要到安装阶段才失败；`installAPK(setHomePackage:)` 的设桌面能力 UI 没入口。

### 遥控 / 截图 / 亮度 / 音量
- **F-24 [中] 按键松手触发、无连发、队列无上限**：方向键/确认/功能键全是 Button（L1655-1688），按下到松手才发，体感慢；长按不连发，翻长列表要连点；`pendingKeys` 无上限（L372-393），opMutex 被长操作占住时按键攒队，解锁后过期按键一串全发。修复：按下即发（DragGesture minimumDistance 0 或 onPress 样式）、长按定时连发、队列设上限并丢弃过期批次、遥控通道与长操作分优先级（至少给用户"正忙"提示）。
- **F-25 [中] 亮度/音量初值是假的**：滑杆初值写死 160/10（L25-26），从不回读电视实际值；第一次拖动会把电视音量/亮度跳到滑杆附近。`setVolume` 无回读验证（注释说回读 L657，实际没有），成功判读靠输出不含 error（L666-676）；`service call audio 3` 事务号随 Android 版本/厂商变化，可能调错方法（L672）；音量流固定 stream 3，部分电视走其他流。修复：连接后回读 `settings get screen_brightness` 与音量并同步滑杆；service call 兜底加版本判断与回读确认。
- **F-26 [低] 滑杆连发不合并**：每次松手起一个 Task（L655-678），快速多次调节在 mutex 后逐个执行旧值，音量一步步追赶；亮度 `shellLogged(busy:false)`（L652）与 busy 体系脱节。修复：只保留最新值（合并/取消旧任务）。
- **F-27 [低] 截图无保存/分享、旧图冒充新图**：截图只展示（L1586-1594），不能存相册/分享；失败时旧截图仍在屏上无时间标记，易误判为当前画面；`extractPNG` 不验 IEND 完整性，截断图也可能显示半张（L430-438）；两次直流尝试+落盘拉回最长可等数分钟（每步 60s 超时 ADBClient.swift:685），期间 isBusy 锁死其他功能且不可取消。
- **F-28 [低] 电源键语义**：电源 26 是 toggle（L1580），电视待机断网时 ADB 已断、按不了唤醒；息屏 223/亮屏 224 与电源混用，用户预期易错。文案可注明。

### 推送文字 / 链接 / 快捷命令 / 存储 / 维护
- **F-29 [中] 中文推送可能双发**：中文走 ADBKeyboard 广播 + `input text` 兜底同发（L637-640），新系统 `input text` 能上中文时与广播各一份，文字重复；英文只转空格为 %s（L633），含 %、特殊符号时 input text 解析异常；长文本整条进 shell 命令有长度上限；成败只看 shell 不抛错，label 直接写"已发送"（L634, 640），电视没焦点/没装输入法也报成功。链接同理：不校验格式、电视无浏览器时 am start 报错仍显示"已在电视打开链接"（L643-648）。修复：广播与 input text 二选一（先探测输入法），判读 am 输出 Error 关键字，label 改中性表述。
- **F-30 [高] isBusy 竞态（全局）**：单一 Bool 被所有操作共用、无引用计数。典型：`packageAction` 里调 `loadPackages()`（内部置 busy=true 后立即返回）后外层立刻 `isBusy=false`（L363-367），列表刷新期间 busy 为假；`pushAndInstall` 末尾 `loadPackages()` 后调用方置 false（L585, 453, 624）同理；`batchDisable` 顺序恰好相反才没事（L730-731）。后果：按钮提前解锁、connect 守卫被绕（F-4）、状态回调误判（F-2）。修复：busy 改计数器或操作令牌，只有持有者能清；loadPackages 改 async 并 await。
- **F-31 [中] 无任何取消机制**：全 VM 不保存 Task 句柄，扫描/下载/安装三路重试/截图/批量停用都不可取消；安装最坏路径（流式 3 路全量重传 + 落盘 3 通道 + 5 路径×2 安装命令 + 60s 轮询）可达十几分钟，期间只能杀 App。修复：关键长操作保存 Task 并提供取消按钮，ADB 层支持中断当前流。
- **F-32 [低] 存储解析与重复分区**：`df -k` token 扫描找第一组数字序列（L692-704），异常输出可能误配；/system、/cache 在新机型可能不存在或与 /data 同分区重复显示；读失败行直接消失只留日志；清理缓存后不自动刷新存储（L1714-1733）。`pm trim-caches 1024M`（L774）效果无回读。
- **F-33 [低] 重启电视无确认**：维护区"重启电视"一键直发（L1710, 775），误触即重启；且 shell 因重启断线会报"失败"，实际已成功。修复：加确认弹窗，reboot 类命令断线视为预期。
- **F-34 [低] 息屏定时不可管理**：`sleepTimer` 每次叠加一个 nohup（L679-682），无取消、无剩余时间显示、重复设定多个定时器先后触发；电视重启失效已注明，可接受但应可取消（pkill 对应 sleep）。
- **F-35 [低] 快捷命令收藏**：执行按钮只禁未连接不禁 busy（L1775），与 F-11 同类；删除无确认（L1777-1779）；收藏命令与 Shell 输入共用 `vm.command` 绑定（打字全页失效，P-4）。
- **F-36 [低] "查看桌面候选"名不副实**：`restoreAllDesktops` 只把 query-activities 输出打日志（L369-371），无列表 UI、无一键切换，用户要在日志里自己读包名。

### 赞赏页 / 关于 / 其他
- **F-37 [中] 保存赞赏码假成功**：`UIImageWriteToSavedPhotosAlbum` 传 nil 回调，立刻置 `saved=true` 并震动（L1898-1902）；相册权限被拒/保存失败也显示"已保存到相册"。修复：用 completion 回调判 error 再更新状态。权限文案已配（project.yml:30），这点没问题。
- **F-38 [低] 赞赏图每次重解码**：`Image("Appreciation")` 与保存时 `UIImage(named:)` 各走一遍（L1888, 1898），图 71KB 影响小；全屏 cover 重建 AuroraBackground（L1869）见 P-7。
- **F-39 [低] 版本号不一致**：关于页 3.3.5（L1808） vs project.yml 3.3.6，用户报 bug 时对不上版本。改从 Bundle 读。
- **F-40 [低] 私钥明文文件**：ADB 私钥存 Documents 明文文件（ADBKey.swift:218-228），保护级别 `completeFileProtectionUntilFirstUserAuthentication`；注释说明了不用 Keychain 的重签原因，可接受，但应知悉：拿到文件即可冒充本机连电视。至少可加 `NSFileProtectionComplete`（解锁后可用性需验证）或注明风险。
- **F-41 [低] 信号处理不安全**：CrashLog 信号处理里分配 Array、fsync（CrashLog.swift:58-72），非 async-signal-safe，极端情况下二次崩溃丢日志；异常处理覆盖全局 handler（L54）。量级低，记录备查。
- **F-42 [低] 自测钩子留在发布版**：`-tvtools-selftest` 参数处理在 VM init（L95-125），正常用户触发不了，但属于发布包冗余代码，建议 DEBUG 条件编译。

---

## 三、修复顺序建议

**第一批（体感立竿见影，改动小）**
1. 输入框/滑杆/搜索改本地 `@State` + 搜索防抖（P-4）
2. 日志渲染截尾 4000 字、flush 0.4s、非日志页不刷、手动上翻不拽底（P-2）；清空连 pending 一起清
3. 日志落盘异步化，fsync 只留关键节点（P-3）
4. 进度节流前移到回调源头（P-6）
5. 目录列表改 LazyVStack（P-8）；hueGradient 调色板静态化（P-7）
6. 遥控按下即发 + 长按连发（F-24）——这条对"卡"的体感贡献可能不亚于帧率

**第二批（架构）**
7. 迁 `@Observable` 或拆分 LogStore/连接状态（P-1）
8. 主线程 IO 外移：APK 拷贝、下载落盘、PNG 提取、截图降采样（P-5）
9. isBusy 改计数/令牌 + 长操作可取消（F-30, F-31）
10. 切电视清状态、writableDir/sdkInt 绑 host（F-1）；busy 结束校准连接状态（F-2）

**第三批（功能正确性）**
11. 批量停用启发式收紧（F-10）；应用行按钮守卫（F-11）；成败判读与中文化（F-12）
12. 目录标题/内容原子切换 + 请求代次（F-16）；下载状态码/大小/包名校验（F-17）
13. 亮度音量回读同步（F-25）；中文推送二选一（F-29）；赞赏保存回调（F-37）；重启确认（F-33）
14. 非幂等命令不重放（F-20）；超时重连（F-3）；connect 进 mutex（F-4）

**验证方法**：改前改后各录一遍——①应用页快速滚动 ②搜索连打 10 字 ③拖音量滑杆 ④安装一个 50MB 包期间切页/滚动 ⑤连按方向键 20 次。用 Xcode Instruments 的 SwiftUI / Time Profiler 看 body 重算次数与主线程 fsync 占比；无电脑时至少用系统"设置→开发者"帧率或录屏逐帧对比。静态审计无法替代真机数据，P-1/P-2 的实际占比以 Instruments 为准。

---

## 附：已确认做得对的（不用动）
- 日志合并刷新、极光静态化、卡片去 glassEffect、只渲染当前页、应用列表 Lazy、进度节流意图、按键批量合并、opMutex 串行化 ADB 操作、continuation 一次性守卫、消息 arg1 流过滤防串位、接收缓冲上限、sync FAIL 解析、品牌识别与多路安装兜底的日志可观测性。
- 本地网络/相册权限文案齐全（project.yml:29-30）；shellQuote 转义一致（L628），推送文字/链接/路径未见命令注入面（Shell 命令页本身是设计功能）。
