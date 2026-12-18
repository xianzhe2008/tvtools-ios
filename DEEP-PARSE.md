# TV桌面工具（com.yingxiao.tvtools）深度静态解析报告

> 对象：`~/workspace/user/files/base.apk.1`（573KB，只读静态解析，未运行 APK）。
> 方法：本机无 Java，未能跑 jadx；改用 Python venv + androguard 4.1.4 解析 AndroidManifest（AXML）、classes.dex 类/方法/const-string、assets；云端仅 GET 拉取 JSON（catalog/version/version-test/desktop/apps/gamehall），未调用任何写接口、未 POST `/e` 遥测。
> 配套数据：[parse-data.json](parse-data.json)（机型档案摘要、371 条预装包中文名/可删建议、云端桌面/应用/游戏厅清单）。
> iOS 标注口径：**可复刻**=iOS 端用 ADB 协议/HTTP/本地数据即可做；**部分可复刻**=能做核心但受 iOS 沙盒/侧载/无后台等限制降级；**不可复刻**=依赖安卓端组件（守护 APK、无障碍、桌面本体）或 iOS 系统能力缺失。注意：电视端被装的东西（Aerial/Halo/home-guard）与手机系统无关，iOS 只要能推送安装就等效——这类标「可复刻（靠电视端组件）」。

## 1. 包体总览

| 项 | 值（证据） |
|---|---|
| 包名/版本 | `com.yingxiao.tvtools`，versionCode 268，versionName 11.99.101，应用名「TV桌面工具」 |
| SDK | minSdk 21（Android 5.0），target/compile 34；AGP 8.5.2 |
| 签名 | CN=YingXiao TV Tools, O=YingXiao, L=Beijing, C=CN；启动自检硬编码证书 SHA-256 指纹（`MainActivity.onCreate` 中常量，校验失败弹「这个 APK 的签名不是官方原版…」并退出） |
| 结构 | 单 dex `classes.dex` 690KB，共 295 类；自有类只有 2 个：`MainActivity`（129 方法、~100 字段，全部主功能单体）+ `AerialActivity`（29 方法）；其余为混淆包 `G/*`、`F/*`（lambda/工具类，方法名 a/b/c…）+ androidx/kotlin/ZXing 二维码库。界面无布局 XML，全部代码拼 LinearLayout/Button |
| Activity | 仅 2 个：`MainActivity`（LAUNCHER）、`AerialActivity`（exported=false）；无 Service/Receiver；1 个 FileProvider（`com.yingxiao.tvtools.updatefiles`，自更新装包用） |
| 权限 | INTERNET、ACCESS_NETWORK_STATE、ACCESS_WIFI_STATE、CHANGE_WIFI_MULTICAST_STATE、READ_EXTERNAL_STORAGE(≤32)、MANAGE_EXTERNAL_STORAGE、REQUEST_INSTALL_PACKAGES、VIBRATE、蓝牙全家桶（BLUETOOTH/ADMIN≤30、CONNECT、ADVERTISE、SCAN）+ uses-feature bluetooth_le(required=false) |
| 明文流量 | `usesCleartextTraffic=true`（电视局域网 HTTP/Aerial API 需要） |
| assets | `device_profiles.json` 697KB、`home-guard.apk` 16KB、`remote-server.dex` 3KB |
| 本地存储 | SharedPreferences `tvtools`：`last_host/last_ip`、`adb_priv_key/adb_pub_key`（自生成 ADB RSA 密钥）、`catalog_json/catalog_at`（云端清单缓存）、`aerial_snap`（桌面快照）、`skin_id`（皮肤）、`welcome_shown`、`last_crash`（崩溃堆栈，下次启动弹窗请用户反馈）、`tvtrack-queue.txt`（遥测离线队列） |

**iOS 可复刻**：包体形态与 iOS 无关；密钥存 Keychain（现有 iOS 版已做）。

## 2. 全部界面/功能清单

主界面（`MainActivity.onCreate` 字符串证据）：标题「TV桌面工具 / 清理预装 · 换桌面 · 装应用 / 免 ROOT 电视管家」，连接区（自动查找、电视 IP 输入框「随机端口就填 IP:端口」、连接按钮、状态点），下方 6 个功能卡 + 桌面管理 + 执行日志区（每步打日志，含 `$ pm …` 原始命令）：

1. **① 安装 TV 桌面**「一键自动装，或挑选其它桌面、本地安装包」→ 子菜单：Aerial（推荐，自动体检选版本）/ Halo / Quiet TV / GenTV 一键装；「其他桌面」云端桌面库挑；「本地桌面安装」挑手机 APK 装完自动接管。
2. **② 电视应用卸载**「识别预装应用，勾选即删」→ 扫描电视包列表，按识别库分级（建议删除/能删·会少个功能/不可卸载/用途不明），勾选批量用户级卸载；未知包可「全部识别」回传云端识别（见 §9）。
3. **③ 恢复已卸载应用**「删错了用这个，一键装回」→ 列出已卸载可恢复包，逐个/批量装回。
4. **④ 电视应用安装**「云端应用库直接选，下载后自动装到电视」→ 云端 apps 清单，可「下载至本机」或「安装至电视」。
5. **⑤ 本地 APK 包安装至电视** → 扫手机存储全部 APK 列表（需 MANAGE_EXTERNAL_STORAGE）或文件选择器手动挑，点一个就装。
6. **⑥ 童年游戏厅安装** → 游戏大厅 APK + 街机 zip 资源包推送到电视 Download 目录并自动打开游戏厅导入。
7. **桌面管理**「黑屏/桌面丢了才用：停用原厂桌面、一键还原」→ 桌面候选列表、停用/启用/卸载原厂桌面、一键还原全部桌面。
8. **遥控器**（连接后可用，长按切换皮肤 `skin_id`）：方向/确认/返回/主页/菜单/音量/静音/电源（长按）等键，底层 remote-server.dex 注入（§7）。
9. **Aerial 桌面 · 手机端管理**（`AerialActivity`，独立页）：①连接 Aerial（自动打开电视个性化面板+截屏扫码取口令）②桌面整理（排序上移/下移、隐藏/恢复显示、改名、换图标：图标库/应用原图/上传自定义/恢复默认）③快照与回滚 ④壁纸与屏保（手机照片当壁纸、壁纸列表点选、屏保航拍/时钟/照片/视频、天气城市/自动定位、动态壁纸开关）⑤维护（从手机装 APK 到电视）。
10. **辅助**：分品牌 ADB 入口速查（小米/Redmi、TCL/雷鸟、海信/Vidda、创维/酷开、华为、索尼、三星、长虹、康佳、极米、峰米、当贝、乐视、夏普、松下、东芝等，含工厂菜单路径原文）；新手引导（「它能帮你做六件事」「开始前需要这四样东西」）；自更新检查（version.json，弹窗「立即更新/暂不更新」，下载后自动安装）；日志区语录（quotes.txt 云端可关，`quotes-off.txt`）；多套皮肤文案（糖果频道/工棚挖掘机/赛博神经链路等，日志话术随皮肤变）。

| 功能 | iOS | 原因 |
|---|---|---|
| 连接/自动查找/日志 | 可复刻 | ADB TCP + 局域网扫描，iOS 需本地网络权限；现有版已有连接，扫描可加（NWConnection 并发敲 5555，iOS 无原始 ICMP，用 TCP connect 探活） |
| ①③④⑤⑥ 安装/恢复/游戏厅 | 可复刻 | 下载 APK（URLSession）+ ADB sync/exec 推送 + pm install；选本地文件用 document picker（沙盒，不能扫全盘 APK 列表——此子项部分可复刻） |
| ② 卸载分级 | 可复刻 | 内置 parse-data.json 对照表 + pm uninstall --user 0 |
| 桌面管理/一键还原 | 可复刻 | 全是 ADB shell 命令（§3、§8） |
| 遥控器 | 可复刻 | 推送 remote-server.dex 同款逻辑或直接 `input keyevent`（慢）；dex 是电视端跑的，与手机系统无关 |
| Aerial 手机端管理 | 可复刻 | 纯 HTTP 调电视上 Aerial 的 api/*（§8.5）；扫码环节 iOS 需自己解 QR（Vision 框架可解截屏图） |
| 自更新 | 不可复刻 | iOS 侧载不能自更新装 IPA，只能提示去 SideStore 续签/重装；可做「查新版+提示」部分 |
| 皮肤/语录/引导文案 | 可复刻 | 纯 UI 文案 |
| 蓝牙相关 | 部分可复刻 | 权限声明了 BLE 广播/扫描，但 dex 字符串未见明确蓝牙业务流程（疑为预留/遥控配对辅助）；iOS CoreBluetooth 可做扫描，广播受限 |

## 3. ADB 实现与命令全集

### 3.1 协议层（自研，非 adb 二进制）

- 明文 ADB over TCP（默认 5555，可填 IP:端口；5555 没人再敲 5556~5560；自动查找扫同网段 1~254 的 5555）。**不支持无线调试 TLS 配对**：字符串多处明说「这台电视开的是『无线调试』（TLS 加密），本工具暂连不了」，引导用户用电脑 USB 跑 `adb tcpip 5555` 转明文，或找「网络调试/ADB 调试」开关。
- 握手 CNXN/AUTH：自生成 RSA 密钥对存 prefs（`adb_priv_key/adb_pub_key`），签名 `RSA/ECB/NoPadding`；连接成功后把公钥固化进电视 `/data/misc/adb/adb_keys`（查 `HAS` 标记），防 MIUI 清授权后反复弹「允许 USB 调试」。
- 通道：`shell:`、`exec:`、`sync:`（SEND/DATA/DONE/FAIL/OKAY/STAT/LIST/RECV）、`reverse:forward:tcp:8765;tcp:8765` + `reverse:killforward:tcp:8765`（反向隧道，电视经 127.0.0.1:8765 拉手机 HTTP 服务的 APK）、`host::`。
- **七条文件传输通道**（「通道体检|七条通道」，连接自检约一分钟，逐条测可用性后选路）：①sync 推送 ②exec 直传（`exec:cat > 文件`）③PTY 直传（shell 伪终端 raw 模式，`stty size` 探活）④base64 通道（探 `echo aGk= | base64/toybox base64/busybox base64/openssl base64 -d` 哪条通）⑤八进制通道（printf 八进制转义，慢速保底，大包跳过）⑥电视自取（手机起 HTTP 服务 `http://手机IP:端口/f.apk`，电视用 curl/wget/toybox wget/busybox wget 下载；或 nc：`toybox nc/nc/busybox nc … -w 20 > 文件`）⑦ADB 反向隧道（reverse forward 8765 + `http://127.0.0.1:8765/aerial.apk`，电视不需要能连手机）。另有 TCL 专项通道（多屏互动推送，见 §8.2）。
- 流式安装：`shell:pm install-write -S <size> <session> -` 会话安装（install-create/install-write/install-commit/install-abandon），「装完不留痕」，不可用时降级普通推送+`pm install -r`。
- 断线自愈：自动重连、命令被踢跳下一级通道、日志话术区分失败类型（正则匹配 Failure[]、INSTALL_FAILED_*、SecurityException 等）。

**iOS：可复刻**（现有版已有 CNXN/AUTH/shell/sync；补 exec/reverse/流式安装/base64 通道均为协议层工作，无系统障碍）。TLS 无线调试原包也不支持，iOS 同样不做不算缺口。

### 3.2 Shell 命令全集（dex const-string 逐条提取，`<pkg>` 等为拼接参数）

**设备信息/探活**
```
echo #S;getprop ro.build.version.sdk;echo #B;getprop ro.product.brand;echo #M;getprop ro.product.model;echo #V;getprop ro.build.version.release
getprop ro.product.model; getprop ro.product.brand; getprop ro.product.device; getprop ro.build.version.release; getprop ro.build.version.sdk; getprop ro.product.manufacturer
getprop ro.miui.ui.version.name
getprop service.adb.tcp.port
df /data 2>/dev/null | tail -1        # 电视剩余空间
ls /storage 2>/dev/null; ls /mnt/external_sd 2>/dev/null
ping -c 1 -W 2 <手机IP>               # 电视 ping 手机判连通/设备隔离
cmd -l 2>/dev/null | head -2          # cmd 命令可用性探活
pm list packages | grep -c '\.tcl\.'  # 品牌特征计数（另有 com\.mitv\.）
```

**包查询**
```
pm list packages [2>/dev/null] / -s(系统) / -d(已停用) / -u(含已卸载) / -f(含路径) / <过滤串>
pm path <pkg>
dumpsys package <pkg> > /data/local/tmp/_ra.txt 2>&1; grep -m2 -E 'codePath=|resourcePath=' …
dumpsys package <pkg> > /data/local/tmp/_rh.txt; grep -m1 'User 0:' …   # enabled= 状态
dumpsys package 2>/dev/null | grep -c 'android.intent.category.HOME'
dumpsys package preferred-activities 2>/dev/null | grep -m1 -i home
cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME
cmd package query-activities -a …HOME 2>/dev/null | grep -o 'packageName=[A-Za-z0-9_.]*' | sort -u | wc -l
cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME [<pkg>]
cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER <pkg>
pm resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME   # 老系统
cmd package query-services --brief -a android.media.tv.TvInputService   # 信号源组件识别
for d in /system/app /system/priv-app /system/vendor/app /system/data-app /system_ext/app /vendor/app /product/app /data/app; do [ -d $d ] && find $d -maxdepth 2 -name '*.apk' 2>/dev/null; done   # 翻原安装包
ls -l <path> ; ls <dir>/base.apk
```

**安装/卸载/停用/恢复（多级降级链，逐级试、查状态核实、假成功识别）**
```
pm install -r /data/local/tmp/aerial_app.apk        # 桌面（另有 _tvtools_user.apk / homeguard.apk / _rh_<pkg>.apk / _bk_ 备份）
pm install -r -s /data/local/tmp/aerial_app.apk     # 装到外置存储卡
pm install -r --user 0 <apk> / pm install -r <apk> / pm install <apk>
pm install-create -r -S <size> ; shell:pm install-write -S <size> … ; pm install-commit <session> ; pm install-abandon <session>
cmd package install …                                # cmd 版安装
pm uninstall --user 0 <pkg>                          # 用户级卸载（主路径）
pm disable-user --user 0 <pkg> / pm disable-user <pkg> / pm disable <pkg>
pm hide --user 0 <pkg> / pm hide <pkg>               # hide 降级
pm block <pkg>                                       # TCL block 降级
pm enable --user 0 <pkg> / pm enable <pkg>
cmd package set-enabled-setting --user 0 <pkg> enabled|default
pm unhide --user 0 <pkg> / pm unhide <pkg>
pm install-existing --user 0 <pkg> / pm install-existing <pkg>
cmd package install-existing --user 0 <pkg> / cmd package install-existing <pkg>
pm disable-user --user 0 com.android.packageinstaller   # 临时停系统安装器防拦截，装完 pm enable 恢复
am force-stop com.android.packageinstaller
pm trim-caches 1024M                                 # 一键清理/空间不足时清缓存
cmd package compile -m speed -f app.orchard.tv       # Aerial 预编译提速（老电视几十秒）
```

**桌面接管/启动**
```
cmd package set-home-activity --user 0 <component> / cmd package set-home-activity <component>
pm set-home-activity <component>
cmd role add-role-holder --user 0 android.app.role.HOME <pkg>
am start -a android.intent.action.MAIN -c android.intent.category.HOME
am start -n <component>                              # 如 app.orchard.tv/.MainActivity、org.childhood.arcade/.MainActivity、com.yingxiao.homeguard/.MainActivity
am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p <pkg>
monkey -p <pkg> …                                    # 问不到启动入口时兜底拉起
am start -a android.settings.HOME_SETTINGS / SETTINGS / ACCESSIBILITY_SETTINGS
am start -a android.intent.action.VIEW -d file://<apk> -t application/vnd.android.package-archive   # 电视自带安装器
input keyevent 66                                    # 代按安装器「继续安装」(ENTER)，轮询约12秒
input keyevent 3 / input keyevent KEYCODE_HOME       # 主页键实测
input keyevent <code> ; input tap <x> <y>            # 弹窗守望自动点「同意/继续安装」
dumpsys activity activities | grep -E "mResumedActivity|mFocusedActivity|topResumedActivity" | head -1   # 前台实测
dumpsys window | grep -E "mCurrentFocus|mFocusedApp" | head -1
uiautomator dump /sdcard/tc.xml >/dev/null 2>&1; cat /sdcard/tc.xml   # 读弹窗控件找「同意」按钮坐标
screencap -p /sdcard/_tvtools_qr.png                 # 截屏识别 Aerial 二维码（后 rm -f）
```

**守护/保活/放行**
```
settings get/put secure enabled_accessibility_services <列表>   # 写无障碍守护（保留他人服务，跨包校验）
settings put secure accessibility_enabled 1
dumpsys accessibility
settings get/put secure enabled_notification_listeners
cmd notification allow_listener <component>
appops set <pkg> <op> allow    # op ∈ GET_USAGE_STATS / BOOT_COMPLETED / RUN_ANY_IN_BACKGROUND / RUN_IN_BACKGROUND / SYSTEM_ALERT_WINDOW / ACCESS_RESTRICTED_SETTINGS / APP_AUTO_START / AUTO_START / APP_ASSOC_START / ASSOC_START / START_FOREGROUND
cmd deviceidle whitelist +<pkg> ; dumpsys deviceidle whitelist +<pkg>
am set-standby-bucket com.yingxiao.homeguard active
am broadcast --include-stopped-packages -n com.yingxiao.homeguard/.ConfigReceiver -a com.yingxiao.homeguard.SET --es pkg <目标桌面>
am start-foreground-service -n com.yingxiao.homeguard/.HomeWatchService --es pkg <目标桌面>
am broadcast -a app.orchard.tv.CONFIG -n app.orchard.tv/.guard.ConfigReceiver --ez <keep_adb/guard_off_in_standby/own_screensaver 等> <bool>
dumpsys activity services com.yingxiao.homeguard     # 查 isForeground/usageAccess 绑定状态
pm grant org.childhood.arcade <权限>                  # 游戏厅授权
```

**系统设置/安装限制（装前松绑、装后恢复原状）**
```
settings get global adb_enabled / adb_wifi_enabled / install_non_market_apps
settings get secure install_non_market_apps / default_input_method
settings put global adb_enabled 1 / development_settings_enabled 1 / install_non_market_apps 1 / verifier_verify_adb_installs 0
settings put secure install_non_market_apps 1 ; settings put system install_non_market_apps 1
settings put global <k> <v> ; settings delete global <k> ; settings get global <k>
setprop service.adb.tcp.port <port>                  # ADB 常开/改端口（新固件封了会写不进）
content query --uri content://com.tcl.providers.config/InstallConfig --projection config_content
content update --uri content://com.tcl.providers.config/InstallConfig --bind config_content:s:'{"enable":"true","strategies":[{"name":"safeStrategy","enable":"true","priority":"0"},{"name":"blackListStrategy","enable":"true","packages":[],"priority":"1"}]}'   # TCL 安装黑名单清空
content update … --bind config_content:s:false       # 恢复
```

**文件/传输/杂项**
```
cp "<原apk>" /data/local/tmp/_rh_<pkg>.apk 2>&1 && chmod 644 … && echo CPOK   # 卸载前备份原包到电视临时区
chmod 644 <file> ; rm -f /data/local/tmp/{aerial_app,homeguard,_tvtools_user}.apk
exec:cat > /data/local/tmp/yingxiao-remote.dex ; exec:wc -c < … ; exec:dd if=…   # 推遥控 dex 并校验大小
exec:app_process -Djava.class.path=/data/local/tmp/yingxiao-remote.dex /system/bin RemoteServer
curl -s -f --connect-timeout 8 --speed-limit 2048 --speed-time 30 --max-time 280 -o "%1$s" "%2$s"   # 电视下载（wget/toybox/busybox 变体同形）
wc -c < <file> ; stat -c %s <file>（busybox/toybox 变体，@ 为占位）
am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file://<path>
reboot
' /data/misc/adb/adb_keys 2>/dev/null && echo HAS || echo '   # 查授权密钥是否已固化（拼接片段）
```

## 4. assets/device_profiles.json（机型档案库）

结构：`{v:4, protected:{包名:1|2}, profiles:[488 条]}`，697KB。云端 catalog.json 内嵌同一份 profiles/protected（逐字相等，已比对），即离线内置 + 云端可更新。

- **protected（133 包）**：`2`=116 个绝对保护（`android`、`com.android.systemui/settings/shell/packageinstaller/permissioncontroller`、各品牌设置/信号源/输入法/Google TV 桌面 `com.google.android.tvlauncher`、`com.google.android.apps.tv.launcherx` 等，锁死不可动）；`1`=17 个桌面类保护（`com.mitv.tvhome`、`com.xgimi.home`、`com.amazon.tv.launcher`、`com.pptv.launcher`、`com.jamdeo.tv.vod`、`com.tianci.movieplatform` 等，只能去「桌面管理」动并实测主页键）。
- **profiles 每条**：`id` 机型 id（如 `xiaomi-mi-box-s`、`tcl-32s5400a`、`sony-bravia-4k-vh2`）；`m:{b:[品牌别名], d:[device 代号], a:[SDK 版本]}` 匹配键（178 条有 device 代号，SDK 分布 30:157、34:83、28:81、31:19、29:17、26:16…）；`p:[[包名, 中文标注, flag],…]` 该机型实测可删清单（每条 1~100 项，均值 22.5，总计 10999 条、去重 1806 包；flag=1 共 470 条，语义为需谨慎/桌面相关类，flag=0 为 10529 条）；`h` 原厂桌面包名（279/488 条有，去重 27 个，Top：`com.google.android.tvlauncher` 151、`com.google.android.apps.tv.launcherx` 88、`com.mitv.tvhome` 6、`com.tcl.cyberui` 4）。
- **品牌覆盖**：152 个品牌别名，Top：tcl 88、sony 53、xiaomi 46、philips 24、skyworth 17、hisense 17、sharp 11、amazon 9、xgimi 9、panasonic 8、haier 7；国产含 redmi 3、ffalcon 3、coocaa 2、vidda 2（id 含 mitv 的 37 条）。
- **标注词频**：786 种标注，Top「社区机型实测可删」3310、「桌面推荐位/推广内容」725、「Google 反馈上报」334、「自动内容识别(采集收视数据)」289、「Play 游戏服务」287、「系统关键组件，删除前务必确认」264。来源自述（catalog `src`）：「assets/device_profiles.json (CleanYourTV 488 机型)」，后续情报源 Gathin23/cleanyourtv 等。
- **用法**：连上电视后按 brand/model/device/SDK 匹配档案 → 该机型 p 清单与电视实际包列表取交集标「本机型档案实测可删」；无档案时用 catalog pkgs 通用库 + 包名正则启发式（dex 内大量正则：广告 `advert|promo|waterfall|partnercustomizer…`、遥控 `remotecontroller|irblaster|rcservice…` 锁定、桌面 `(launcher|tvhome|cyberui|homeshell…)` 锁定、信号源/输入法/设置锁定等）+「看不准的包默认当『不可卸载』处理」。

**iOS：可复刻**。697KB JSON 直接内置（或只内置摘要+云端拉全量）；匹配逻辑纯本地。parse-data.json 已含摘要与 Top300 常见预装包聚合（包名/最常见标注/出现机型数/flag1 数）。

## 5. 云端接口（GET 实测 2026-12-19，base=`https://tvdesktop-tools.app.workbuddy.host/`，统一 `?sharecode=AYDOJGBW5N`）

| 接口 | 实测 | 结构/条目 |
|---|---|---|
| `catalog.json` | 200，732KB | `{v:2, updated:"2026-12-01", src:[来源说明], pkgs:{371 包}, protected:{133}, profiles:[488]}`。pkgs 每条 `{n:中文名, d:说明, r:风险级}`，r 分布 0:131（建议删除）/1:144（能删·会少个功能）/2:96（不可卸载）。例：`com.miui.systemAdSolution` 系统广告服务 r0、`com.mitv.tvhome` PatchWall 官方桌面 r1、`com.xiaomi.mitv.settings` 小米电视设置 r2。手机端缓存 prefs `catalog_json/catalog_at`，拉不到用内置库（「云端清单暂不可达，使用内置识别清单」） |
| `version.json` | 200，473B | `{versionCode:268, versionName:"11.99.101", apkUrl:"tvtools-latest.apk", notes:更新说明, size:586182}`，与本包同版 |
| `version-test.json` | 200，424B | 同构 + `test:true`，versionCode 232 / 11.99.65（旧于正式版；代码里长按/测试通道才查，弹窗带） |
| `desktop/apps.json` | 200，3.2KB，updated 2026-12-18 | `{updated, apps:[10]}`，字段 `id/name/ver/pkg/tag/size/apk/desc`（icon 可选）。清单见下 |
| `apps/apps.json` | 200，4.3KB，updated 2026-12-16 | 云端应用库 9 条，同字段 + `icon:icons/<id>.png|webp` |
| `gamehall/apps.json` | 200，7.7KB，updated 2026-12-13 | 童年游戏厅 22 条（1 大厅 apk + 21 街机 zip） |
| `apps.json`（根） | 200，6.2KB，updated 2026-11-30 | 旧版游戏厅清单（大厅 2.1.0、路径 `hall/…`、`games/…`），疑遗留 |
| `e?sharecode=…` | 未调用（POST 遥测） | 代码证据：`LG/v1` POST JSON；事件字段 `{ev,dev,app,pkg,ver,lib,code,sdk,model,tvm,tvs,tv}`，离线队列 `tvtrack-queue.txt`；事件名含 `home_active/install_ok/guard_ok/guard_fail/takeover_fail/setup_ex` 等。iOS 版不应照抄上报 |

清单读取代码 `LG/F.c(channel)`：channel ∈ desktop/apps/gamehall，拼 `{base}{channel}/apps.json?sharecode=…`；支持可选字段 `gatedApps/minVc/gated`（按工具版本门控部分应用，当前线上清单未出现）。**下载地址规律**：`{base}{channel}/{apk}?sharecode=AYDOJGBW5N`，图标 `{base}{channel}/{icon}`，自更新 `{base}{apkUrl}`。

**桌面库 10 条**（名称/包名/版本/大小/apk 文件名）：
Aerial TV 桌面 `app.orchard.tv` 2.33 3.27MB `aerial-standard.apk`；Aerial 守护版 同包名 2.33 `aerial-guard.apk`；Aerial Lite `app.orchard.tv.lite` 2.33 1.02MB `aerial-lite.apk`（Android 4.0+）；Halo TV 桌面 `app.halotv.launcher` 5.0 6.59MB `HaloTV-5.0-standard.apk`；Halo 守护版 同包名 `HaloTV-5.0-guard.apk`；Halo TV Lite `app.halotv.launcher.lite` 5.0 `HaloTV-5.0-lite.apk`；欢喜桌面 `com.huanxi.tvhome` v1.2.7 7.17MB；Quiet TV 桌面 `home.quiet.tv` 2.3.1 4.74MB（Android 5.0+）；Quiet TV 老系统版 同包名 6.03MB（4.0-4.4）；GenTV 桌面 `com.gentv.tv` 3.7.29 6.19MB（4.2+，无守护）。注：dex 内置兜底版本号较旧（Aerial 完整版 1.99 / Lite 1.31、Halo 桌面完整版等），云端为准。

**云端应用库 9 条**：千寻TV `com.tv.qx`、超级直播 `com.hd.zhibo`、TVBox `com.github.tvbox.osc`、网飞猫 `com.mcat.tv1`、HGTV 短剧 TV `com.hgtv.star`、Marco Movie `com.pilipala.marcomovie`、ZL-Music `cn.toside.music.mobile`、CatTV `com.cattv.mobile`（arm64）、麦动KTV `com.local.ktv`。

**游戏厅 22 条**：大厅 `org.childhood.arcade` 2.3.0 119MB `childhood-arcade-2.3.0-arm32.apk`（内置 147 款红白机）；街机 zip 21 个（三国战纪/侍魂Ⅱ/合金弹头×3/名将/吞食天地Ⅱ/圆桌骑士/异形大战铁血战士/忍者神龟×2/快打旋风/恐龙快打/惩罚者/黄金斧/拳皇97/98/落日骑士/街头霸王Ⅱ/西游释厄传/辛普森一家），pkg 为空、type=zip，推送到 Download 后在游戏厅内导入。

**iOS：可复刻**（URLSession GET + 缓存；注意 sharecode 是原作者的渠道码，iOS 版若公开分发应换自有源或只做本地清单，避免蹭流量/被封）。遥测 POST 不建议复刻。

## 6. assets/home-guard.apk（桌面守护助手）

独立小 APK：`com.yingxiao.homeguard` v1.4（code 5），minSdk 21 / target 28，16KB，未混淆（类名可读）。组件：`MainActivity`（状态页：守护目标/服务运行/使用记录权限）、`HomeWatchService`（前台服务）、`BootReceiver`（BOOT_COMPLETED/LOCKED_BOOT_COMPLETED/QUICKBOOT_POWERON/MY_PACKAGE_REPLACED）、`ConfigReceiver`（exported，action `com.yingxiao.homeguard.SET`，extra `pkg`=目标桌面）、`ReviveReceiver`（`…REVIVE`，闹钟自复活）；权限 RECEIVE_BOOT_COMPLETED/FOREGROUND_SERVICE/SCHEDULE_EXACT_ALARM/WAKE_LOCK。目标存 prefs `guard/target`。

逻辑（字节码证据）：`tick()` 每 1.2s 轮询（息屏时 3s 慢轮询，查 `PowerManager.isInteractive`）；用 UsageStatsManager `queryEvents`（近 6s，MOVE_TO_FOREGROUND 事件）/ `queryUsageStats` 取前台包；若前台是原厂桌面（`isHome()` 查 MAIN+HOME 候选集，60s 缓存）且不是目标桌面 → `pull()` 用 `getLaunchIntentForPackage` + NEW_TASK|RESET_TASK_IF_NEEDED 拉回目标，日志「原厂桌面露头：X → 拉回 Y」；SCREEN_ON 广播触发立即检查；AlarmManager 每 60s 精确闹钟发 REVIVE 防被杀；无使用记录权限时降级「仅开机拉起」。

手机端部署（`LG/N.o/b`）：assets 读出 → 流式安装或推送 `/data/local/tmp/homeguard.apk` + `pm install -r` → 写无障碍列表（把守护服务写进 `enabled_accessibility_services`，旧桌面守护让位防拉扯；注：guard APK 本身 manifest 无无障碍服务声明，此步针对 Aerial/Halo guard 版内置的 `HomeGuardService/RevivalListener`）→ appops 放行 GET_USAGE_STATS/BOOT_COMPLETED → deviceidle 白名单 → standby bucket active → 广播 SET 下发目标，失败降级直接 `am start-foreground-service`，再失败打开一次 MainActivity 点火 → `dumpsys activity services` 核查 isForeground/usageAccess。

**iOS：可复刻（靠电视端组件）**——home-guard.apk 是装电视上的，iOS 只需推送安装+发同样命令；但注意这是原作者的守护包，iOS 版分发时内嵌他人 APK 有版权/信任问题，建议自研等效小包或只对 Aerial/Halo 自带守护做配置。

## 7. assets/remote-server.dex（遥控注入服务）

单类 `RemoteServer`（RemoteServer.java，min-api 23），2,980B。部署：`exec:cat > /data/local/tmp/yingxiao-remote.dex` 推送 → `exec:wc -c` 校验 → `exec:app_process -Djava.class.path=/data/local/tmp/yingxiao-remote.dex /system/bin RemoteServer` 以 shell 身份常驻（ADB exec 通道保持连接，线程名 remote-reader/writer/arm/preheat/rearm）。

协议（字节码逐行确认）：启动反射 `InputManager.getInstance()` + `injectInputEvent(InputEvent,int)`，stdout 打 `RDY`；stdin 逐行读命令：`D<code>` 按下（action 0）、`U<code>` 抬起（action 1）、裸 `<code>` 先注入 KEYCODE_WAKEUP(224) 按下/抬起唤醒、睡 60ms、再注入该键按下/抬起（down/up 共用同一 uptimeMillis 时间戳）；`send()` 构造 `KeyEvent(downTime,eventTime,action,code,0)` 反射注入，异常吞掉。长按=手机端发 D 后延迟发 U（电源键「要按住不放」）。通道中断自动 rearm 重推重起；无 dex 时降级 `input keyevent <code>`。

**iOS：可复刻（靠电视端组件）**，协议极简，iOS 端发同样的行协议即可；dex 本体建议自研重写（几十行 Java）避免内嵌原包。

## 8. 核心机制逐项

### 8.1 桌面接管
流程：体检（SDK/品牌/剩余空间/现有桌面候选）→ 按机型选版本（Android 4.x→Lite，TCL 固件只放行 guard 版，小米 HOME 锁死靠守护）→ 下载桌面 APK → 多通道推送/流式安装（装前临时关 verifier、清 TCL 安装黑名单、停系统安装器，装后恢复）→ 设默认多级尝试（`cmd role add-role-holder` → `cmd package set-home-activity --user 0` → `pm set-home-activity` → 打开 HOME_SETTINGS 让用户手动选「始终」等 20s）→ 启动新桌面 → `input keyevent 3` 主页键实测 + dumpsys 前台核查 → 开守护（§6）+ 后台放行（appops/deviceidle）→ 预编译。guard 版无 HOME 声明，靠守护顶前台，原厂桌面留着不动。
**iOS：可复刻**（全 ADB 命令链；工程量在降级分支与状态核实，不在平台）。

### 8.2 TCL 专项通道
TCL/雷鸟固件拦截普通安装：用多屏互动（`com.tcl.magiconnect` 系）推送——手机起 HTTP 服务 + 反向隧道 8765，电视端下载 `aerial.apk` 后静默安装，协议字符串含 `INSTALL/PROGRESS/confirm_pending/denied` 状态机、stage 2 下载失败/stage 4 校验拒绝；配合 `content update` 清 InstallConfig 黑名单。**iOS：部分可复刻**（HTTP 服务+隧道可做；多屏互动私有协议细节在混淆代码里，未完全逆清，属最难一块）。

### 8.3 守护/回滚/快照
- 守护：§6（home-guard + Aerial/Halo 内置 guard 双保险：无障碍点火 + 使用记录轮询 + 开机拉起 + 闹钟复活）。**iOS 可复刻（电视端组件）**。
- 一键还原全部桌面：枚举所有桌面候选（含已停用/已卸载）逐个启用/装回（`LG/N.J/K/H`：enable 链 → install-existing 链 → 手机备份 APK → 电视临时区预存副本 `_rh_` → 翻系统分区找原包 → 云端桌面库救回 Aerial/Halo），总耗时计时，逐个核查状态。**iOS 可复刻**。
- Aerial 快照/回滚：快照存手机 prefs `aerial_snap`，内容 `{ts, layout:{home:[{key,label,kind}],hidden:[…]}, names, selected(壁纸), screensaver, screensaverClock, showWeather, wallpaperAlwaysMoves}`；改动前自动存一份；回滚逐项调 api/layout、api/app/name、api/wallpaper、api/screensaver 恢复。**iOS 可复刻**（本地 JSON 存储）。

### 8.4 应用卸载/恢复
- 分级：r0 建议删除（默认勾选）、r1 能删会少功能、r2/protected 锁定（桌面类/信号源/遥控/设置/输入法单独锁并说明删了后果）、第三方自装（删了要重装）、用途不明。批量卸载前备份：系统包先 `cp` 原 APK 到电视 `/data/local/tmp/_rh_<pkg>.apk` 并回传手机 `apkbackup/`（大包跳过并警告），再 `pm uninstall --user 0`（用户级，不写系统分区）；停用与卸载严格区分，停用被拒绝不自动改卸载。
- 恢复链（§8.3 同款）：install-existing → 预存副本 → 手机备份 → 系统分区翻包 → 云端救回（仅 Aerial/Halo）→ 都不行明说「需要刷官方固件」/第三方包「只能重新下载 APK」。
**iOS：可复刻**（备份回传走 sync RECV/exec 读取，40KB/s 级慢速通道提示照抄即可）。

### 8.5 Aerial 本地 API（壁纸/图标/整理）
连接：ADB 打开电视 Aerial 个性化面板 → `screencap` 截屏回传 → ZXing 解二维码得 `http://<电视IP>:<端口>/<口令>` 类地址（字符串证据：拼 `http://`+`/`+`layout` 校验，口令失效提示「口令可能已失效，请重新连接」；端口/口令格式在二维码内，未实测电视无法确认具体值）→ HTTP 调 api，form-urlencoded POST（`LG/N.A`）/multipart 上传（`LG/N.S`，boundary `----tvtools`）：
`api/state`（全状态）、`api/layout`（op/key/target：move/hide/unhide）、`api/app/name`（app/name 改名，留空恢复默认）、`api/icon/pick`（app/pick 图标库选）、`api/icon`（上传自定义图标，失败降级 base64）、`api/icon/reset`、`api/wallpaper`（selected 点选）、`api/upload`（手机照片传壁纸）、`api/screensaver`（mode=aerial/clock/photos/videos）、`api/setting`（key/on：screensaverClock/showWeather/wallpaperAlwaysMoves 等）、`api/weather/city`、`api/weather/auto`。另有 `am broadcast app.orchard.tv.CONFIG --ez keep_adb/guard_off_in_standby/own_screensaver` 配置守护行为。
**iOS：可复刻**（URLSession + Vision 解 QR；需一台装 Aerial 的电视实测端口/口令格式才能落地）。

### 8.6 游戏厅
大厅 APK 正常安装+`pm grant` 授权+自动打开；zip 资源包推送到 `/sdcard/Download/` 后引导游戏厅内「设置→游戏资源→从U盘导入→重新扫描→检查并导入」，工具自动 `am start -n org.childhood.arcade/.MainActivity`。**iOS：可复刻**（大包 119MB 推送速度/断点是体验问题，非平台问题）。

### 8.7 未知包识别
用途不明包可「全部识别」：把包 APK 回传手机（约 40KB/s，大包拒绝「太大不适合回传识别」）→ 上传云端识别（`identify.apk` 字符串；具体上传接口未在字符串中明文出现，疑拼在 base 后，未实测）→ 结果回填分级。**iOS：部分可复刻**（回传可做；云端识别服务是原作者的，iOS 版需自建或改本地启发式）。

### 8.8 维护/清理
一键清理=`pm trim-caches 1024M` + 清缓存后重试安装；空间不足引导删大应用/恢复出厂；ADB 常开=`setprop service.adb.tcp.port` + settings 写 adb_enabled（新固件封死则明说下次手动开）。**iOS：可复刻**。

## 9. 风险警告原文要点（照录关键句）

- 唯一桌面：「它要是系统里唯一能当桌面的应用，动完主页键就没地方去了，屏幕会黑、还会反复闪。」「点了『继续』就会真的动手，不会再替你拦下来、也不会自动装回去。唯一的退路是本页底部『一键还原全部桌面』——前提是那时候手机还连得上电视。」
- 小米：「⚠ 小米这类机器千万别卸/停用原厂桌面（com.mitv.tvhome）：卸了开机黑屏（User unlocked but no home），只能刷机」「小米把 HOME 键锁在原厂桌面（白名单里没有第三方），设默认多半不成，靠自带守护顶前台」。
- guard 版：「guard 版 Aerial 只做屏保和开机自启，manifest 里没有主页声明，替不了原厂桌面」「guard 版会覆盖掉 standard 版的『桌面身份』」。
- 停用≠卸载：「停用被 ROM 拒绝时，不会偷偷替你改成卸载 —— 停用是开关，卸载是真把桌面摘掉。」
- 卸载恢复边界：「用『用户级卸载』，不 root，不会写系统分区。删错了可以在『恢复已卸载应用』里装回来」；但第三方包「卸载时安装包被一起删掉了…只能重新下载它的 APK」；系统包找不到原包「需要刷官方固件才能重装」。
- 工厂菜单：「只改这一项，别动其他选项，尤其别选工厂复位」；海信路径「反复改可能要重置电视」；「实测机型 adb reboot 会直接关机」。
- 锁定类：「开机点亮桌面、遥控器、信号源、设置这些必需的组件，删了可能开不了机，直接锁住」「看不准的包默认当『不可卸载』处理」。
- 连接：「路由器若开了『设备隔离 / 访客网络』，电视永远连不到手机 —— 换 U 盘安装」；无线调试 TLS「本工具暂连不了」，需电脑 `adb tcpip 5555`。

## 10. iOS 复刻总表（对照现有核心版）

现有 iOS 版已有：ADB 连接（CNXN/AUTH/Keychain）、shell、包列表、停用/卸载、sync 推 APK 安装。缺口按可复刻性排序：

| 优先级 | 项 | iOS | 说明 |
|---|---|---|---|
| P0 | 机型档案+分级卸载/恢复 | 可复刻 | parse-data.json 已备数据；补 install-existing/备份回传/一键还原命令链 |
| P0 | 云端桌面/应用/游戏厅清单+下载安装 | 可复刻 | 三个 apps.json 同构；换自有源或本地清单 |
| P0 | 桌面接管命令链（设默认多级+主页实测） | 可复刻 | §3.2/§8.1 |
| P1 | 自动查找扫描、七通道传输、流式安装 | 可复刻 | 协议层工作量 |
| P1 | 遥控器（remote dex 行协议） | 可复刻 | dex 自研重写 |
| P1 | Aerial 管理（整理/壁纸/图标/快照） | 可复刻 | 需真机实测 QR 口令格式 |
| P2 | home-guard 守护部署 | 可复刻（电视端） | 守护包自研等效版 |
| P2 | TCL 多屏互动专项通道 | 部分可复刻 | 私有协议未逆清 |
| P2 | 未知包云端识别 | 部分可复刻 | 需自建服务或本地启发式 |
| — | 手机全盘 APK 扫描列表 | 部分可复刻 | iOS 沙盒只能 document picker 逐个选 |
| — | 自更新安装 | 不可复刻 | 侧载限制，只能提示 |
| — | 蓝牙广播类 | 部分可复刻 | 原包用途未明，不必做 |

## 11. 未能确认项（如实标注）

- 未跑 jadx（无 Java），混淆类 `G/*` 内部逻辑靠 const-string + 字节码抽查，分支顺序/超时参数为字符串推断，未逐行反编译。
- Aerial 二维码内端口/口令格式、TCL 多屏互动协议细节、未知包识别上传接口：字符串证据不足，需真机/抓包确认。
- 蓝牙权限的实际用途：dex 内无明确业务字符串，疑预留。
- 云端数据为 2026-12-19 GET 快照，清单会变；`gatedApps/minVc` 门控字段线上未出现，语义为代码字符串推断。
- flag=1（机型清单）与 protected=1 的确切语义为结合 UI 文案的推断（谨慎/桌面类），原包无注释。

## 12. 参考项目 pengchujin/aerial-tv 与结合方式

- 定位：参照 tvOS 设计的开源 Android TV 桌面，面向小米/TCL 等国产电视，无广告、开机接管；MIT 许可证，公开仓库，含完整版与老系统 Lite 版。
- 与原 APK 关系：原包云端桌面清单第一位即 Aerial（包名 app.orchard.tv，standard/guard/lite 三版），原包 Aerial 管理页通过电视本地 api/* 接口做整理/壁纸/快照。也就是说原包是“安装与管理工具”，Aerial 是被它安装的桌面本体，两者是工具与桌面关系。
- 桌面实现思路（借鉴不复制代码）：玻璃底板常用 App 排、应用网格、文件夹/隐藏、控制中心、航拍屏保与壁纸、无障碍守护把原厂桌面露头时切回、通知监听复活、手机扫码整理。
- v2 结合方式：桌面页把 Aerial 列为首选推荐（经原云端清单下载推送安装，标注来源）；一键流程为下载 APK→推送安装→授权（WRITE_SECURE_SETTINGS、通知监听、悬浮窗 appops）→启动→设为默认桌面（cmd package set-home-activity，失败则提示电视上选始终）；iOS 界面借鉴玻璃底板/圆角磁贴视觉语言做液态玻璃 UI。未复制其代码，许可证合规。
- 注意：其仓库页面在本次抓取时未通过安全检查，v2 未直接引用页面里的下载脚本/命令原文，安装命令按原 APK 深挖的通用 ADB 链与公开包名自行实现。
