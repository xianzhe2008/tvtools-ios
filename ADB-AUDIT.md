# ADBClient.swift 只读代码审计

审计对象：`TVTools/ADBClient.swift`（1183 行，未改任何代码）
背景设备：TCL 安卓 9 电视，TCP 5555 明文 ADB。已知现象：sync 推 `/sdcard` 成功；`pm install <落盘路径>` 被 SELinux `avc denied` 拒读；`shell:pm install -S` 流式安装失败且无成功日志；VIEW intent 电视闪一下。
对照基准：AOSP `packages/modules/adb` 的 `protocol.txt`、`daemon/shell_service.cpp`、`client/adb_install.cpp`，及 `PackageManagerShellCommand` 的 install-write 参数定义。

---

## 0. 结论先行

流式安装无成功日志，代码里有两个**确定性**原因，不需要怀疑 TCL 固件：

| # | 级别 | 问题 | 位置 |
|---|------|------|------|
| P0-1 | 致命 | 喂完字节后主动发 `CLSE` 再等结果。ADB 流**没有半关闭**，`CLSE` 是整流拆除，adbd 关掉子进程管道并给子进程发 SIGHUP，`Success/Failure` 输出随之丢失，安装还可能在提交中途被打断。`-S <size>` 的存在意义正是让 pm 数满字节自行结束、客户端**不发** EOF 只等对端 `CLSE`。官方 `adb install` 流式路径（`exec:cmd package install -S`）就是写完直接读状态行、全程不关流。 | `streamWriteCollect` L874–875；错误注释 L772–775 |
| P0-2 | 致命 | 会话式 `install-write` 少一个参数。AOSP 语法是 `pm install-write -S <bytes> <session> <name> <path\|->`，代码写的是 `... <session> -`，`-` 被当成 split name、path 缺失，pm 直接报错（错误文本又被 P0-1 的 CLSE 吞掉，所以看起来"无输出"）。 | `sessionInstall` L826 |
| P1-1 | 高 | `waitSyncOpen` 不知道自己流的 localID，拿任何一条流的 OKAY 当 sync 的 remoteID、拿任何流的 CLSE 当 sync 被拒。遥控长连接或上一条流的残留消息能让 sync 往错的 remoteID 发包。 | `waitSyncOpen` L967–979，调用点 L558、L906 |
| P1-2 | 高 | 任何 `readMessage` 超时/协议错误后都不拆连接。超时可能发生在"头已读、载荷未读完"之间，缓冲区里剩半条消息，下一条操作把载荷当消息头解析 → magic 校验失败 → 之后每条操作都失败，连接进入永久中毒状态且 `connectedFlag` 仍为 true，不会自动重连。 | `readMessage` L1043–1075；`isRetryable` L151–157 |
| P1-3 | 高 | `connect()`/`disconnect()` 不走 `opMutex`，UI 点连接可与正在执行的 shell/推送/安装并发互拆；`ensureConnected` 的"查状态→重连"只在持锁路径里才原子。 | `connect` L171、`disconnect` L286 |
| P1-4 | 高 | 重连目标会被自己清掉：`connect` 失败走 `disconnect()`（默认 `clearTarget: true`），把 `lastHost` 清空，之后所有自动重连直接报未连接。 | L251、L286–303 |
| P2 | 中 | 对端 CNXN 的 version/maxdata/features 全部丢弃；本端不声明任何 feature。后果：无 shell_v2（无退出码、stderr 与 stdout 混排）、`cmd` 路由不做能力判断、chunk 大小与对端 maxdata 脱钩（16KB 虽安全但慢）。 | L202–204、L214–222 |
| P2 | 中 | OPEN 被拒（对端回 `CLSE(0, localID)`）在 `shellRaw`/`execCollect` 里被当成"空输出成功"返回，服务被拒与命令无输出不可区分。 | `shellRaw` L361–363、`execCollect` L701–703 |

现象映射：

- **sync 推 /sdcard 成功**：与代码一致，sync v1 实现基本正确（见 §1.5），这条链路没问题。
- **落盘 install avc denied**：SELinux 域问题（system_server 读 sdcardfs 文件），不是 ADB 协议问题，流式安装绕开落盘的方向是对的。
- **流式 -S 无成功日志**：P0-1 + P0-2 完全解释。先修这两处再测，不要再换 shell:/exec: 前缀试——两者在 adbd 里走同一套子进程管道，CLSE 语义相同，注释 L772–775 的"shell: 只关 stdin"不成立。
- **VIEW intent 闪一下**：本文件里没有 VIEW intent 代码（应在调用方）。与本文件相关的只有一点：`shellRaw` 无退出码（无 shell_v2），`am start` 的 `Error: ...` 文本若调用方不打日志就会"闪一下没下文"。建议调用方把 `am start` 完整输出打进日志，并核对 TCL 安装器确认框/未知来源开关——闪一下更像 PackageInstaller activity 拉起后因权限或解析失败自关，不是 ADB 流问题。

---

## 1. ADB 协议逐项核对

### 1.1 消息头（`sendMessage` L1004–1041 / `readMessage` L1043–1075）

- 24 字节头、6 个小端 u32（command/arg0/arg1/data_length/data_check/magic）、magic = `command ^ 0xffffffff`：**正确**。
- 发送端 data_check = 载荷字节和（L1016）：正确。本端声明协议版本 `0x01000000`（L204），该版本要求校验和，必须发对——发对了。若改声明 `0x01000001` 可免校验和（AOSP 2017 年加入），但没必要。
- 接收端校验 magic、命令白名单、length ≤ 1MB：正确且防崩。但 **data_check 字段（头偏移 16..<20）从未读取校验**：容忍性好，代价是载荷损坏时静默接受。TCP 本身有校验，可接受，记为已知取舍。
- 命令白名单缺 `STLS (0x534c5453)`：安卓 11+ 无线配对/TLS 场景会报协议错误；安卓 9 电视 TCP 5555 不受影响。若以后支持新电视需补。
- 接收 length 上限 1MB（`maxPayload` L119）而本端声明 maxdata 256KB：对端守规矩就不会超 256KB，放宽容忍固件差异可以，但这等于自愿放弃流控保护，配合 16MB 缓冲上限（L121）兜底，可接受。

### 1.2 CNXN / AUTH（`connect` L171–254）

- CNXN：arg0=version `0x01000000`、arg1=maxdata 256KB、载荷 `host::\0`（L202–204）：格式正确，但**不带 features**（标准形如 `host::features=shell_v2,cmd,stat_v2,sendrecv_v2,delayed_ack`）。adbd 按双方 feature 交集决定能力，不声明就等于全关。
- 对端 CNXN 的 arg0（version）、arg1（maxdata）、载荷 banner 里的 `features=` 全部丢弃，只存 banner 文本（L214–222）。后果：
  - 不知道对端 maxdata，发送 chunk 只能拍脑袋取 16KB（见 §2）；
  - `streamInstall` 第二路 `cmd package install`（L784）不判断对端是否支持 `cmd` feature，安卓 9 一般支持，但失败时无法归因；
  - 无从判断 shell_v2/stat_v2/sendrecv_v2 是否可用，代码只能全程走 v1——当前实现确实全程 v1，自洽。
- AUTH 状态机（L223–242）：TOKEN(1, 20 字节) → 先 SIGNATURE(2)，被拒后 adbd 发新 TOKEN → 再 RSAPUBLICKEY(3) 等弹窗：**顺序正确**，与 AOSP 一致。两个小毛病：
  - token 长度异常时直接发公钥（L232–238），且之后每轮新 TOKEN 都**重复发公钥**，12 轮上限内可能反复触发授权弹窗刷新。应加 `sentPublicKey` 守卫，发过就只等 CNXN/超时。
  - AUTH arg0 非 1 直接抛协议错误（L240–241）：AOSP adbd 只会发 TOKEN，这样处理可接受。
- 握手等待：发公钥后 60 秒、其余 10 秒（L211），合理。12 轮上限合理。
- 公钥载荷格式在 `ADBKey`（不在本文件），未审计；注意 AOSP 要求 RSAPUBLICKEY 载荷为 Android 公钥结构 base64 + 空格 + 注释 + `\0`，建议单独核对该文件。
- TCP 建立 8 秒超时（`waitReady` L276）、`.waiting` 只打日志：合理。但 `stateUpdateHandler` 在 ready 后不摘除，后续 `.failed/.cancelled` 因 OnceGuard 已 claim 而被吞，连接死亡只能靠接收循环发现（见 §4）。

### 1.3 OPEN / OKAY / WRTE / CLSE 与流控窗口

ID 方向总体正确：OPEN(localID, 0, service\0)、OKAY(localID, remoteID)、WRTE(localID, remoteID)、CLSE(localID, remoteID)。流控语义：未协商 `delayed_ack` 时，**一条流同时只能有一个未确认的 WRTE**，必须等对端 OKAY 才能发下一包。代码在 `pushViaExec`（L448+）、`pushViaSync`（L553+）、`streamWriteCollect`（L840+）、`sendKeysViaStream`（L735+）都逐包等 OKAY：**符合协议**，代价是吞吐 = chunk/RTT，16KB × 局域网 RTT 约 2–5ms → 约 3–8MB/s，大 APK 要等很久（见 §2 优化项）。

逐处问题：

1. **`openStream`（L426–446）**：按 arg1 过滤本流，正确。但本流 WRTE 若在 OKAY 之前到达（adbd 正常不会，但残留消息会），落入 L444"忽略意外命令"分支：**载荷被丢弃且不回 OKAY**，对端流控信用被吃掉，该流后续数据可能永久停发。应改为：本流 WRTE 先回 OKAY 并缓冲/记录，而不是丢弃。
2. **`waitSyncOpen`（L967–979）**：P1-1，见上。它甚至不接收 localID 参数：L975 接受任何 arg1 ≠ 遥控 localID 的 OKAY，L976 任何 CLSE 都判 sync 被拒。遥控长连接的提示符 WRTE、上一条 shell 的迟到 OKAY/CLSE 都能冒充。修法：签名加 localID，与 `openStream` 同款过滤；其实 sync 完全可以复用 `openStream(service: "sync:")`，删掉这个函数。
3. **`shellRaw`（L333–368）**：OPEN 后不区分"等 OKAY"与"收输出"，CLSE 一律返回已收输出（L361–363）。OPEN 被拒时对端回 `CLSE(0, localID)`，此时 remoteID 仍为 0，函数返回空字符串当成功，还回发 `CLSE(localID, 0)`——arg1=0 是非法 remoteID（协议规定 local/remote id 均不得为 0）。应：remoteID==0 时收到 CLSE 抛"服务被拒"。
4. **`execCollect`（L681–708）**：同上，OPEN 被拒返回空 Data（L701–703）。`pullViaExec` 靠判空兜底（L666–668），但 `execBinary` 调用方拿到空数据无从区分被拒与真空。
5. **其他流消息的处理**（各循环的 `msg.arg1 != localID` 分支）：WRTE 回 OKAY 后丢弃——对遥控长连接的提示符/回显是对的；但其他流的 **CLSE/OKAY 被静默丢弃**：遥控流若在别的命令执行期间被电视关掉，`keyLocalID/keyRemoteID` 不清零，下次按键往死流写、等满 3 秒超时才降级（见 §3）。应至少识别 `msg.arg1 == keyLocalID && command == clse` 时清零遥控流 ID。
6. **入站 OPEN**（reverse forward 方向）：白名单里有 OPEN，但各循环要么抛协议错误（`shellRaw` L362 等）、要么忽略。协议要求不支持就回 `CLSE(0, 对端localID)`。当前抛错还会毒化连接（P1-2）。电视不会主动 OPEN，所以平时不触发，但属于协议不完整。
7. **CLSE 回复时机**：`shellRaw`/`execCollect`/`handleSyncResponse` 在对端 CLSE 后回发 CLSE 并立即返回，不等对端再确认——这符合 AOSP 习惯（CLSE 是单向通知，回发只是礼貌），没问题，前提是 remoteID 非 0（见第 3 点）。

### 1.4 shell_v2 帧

**未实现，且未请求**：所有 shell 服务都是裸 `shell:<cmd>`（L337、L784、L826、L737），CNXN 也不声明 `shell_v2` feature，所以对端不会发 v2 帧，当前解析不会被帧头污染——自洽，但代价明确：

- 无退出码：`pm install` 成败只能靠输出里找 `Success`（L792、L806、L829）；`am start`、按键、`input` 等命令的失败只能靠文本猜。
- stdout/stderr 混排：其实对 pm 反而是好事（Failure 文本能收到），但无法区分。
- 无 `kIdCloseStdin (4)` 帧：shell_v2 的 stdin 关闭帧是协议内唯一的"半关闭"手段；不用 v2，就更不能指望 CLSE 关 stdin（P0-1）。

若将来要上 shell_v2：CNXN 声明 `features=shell_v2,cmd`，服务名改 `shell,v2,raw:<cmd>`，WRTE 载荷按 `1 字节 ID + 4 字节小端长度 + 载荷` 解析（ID：0=stdin、1=stdout、2=stderr、3=exit、4=close-stdin、5=窗口变化），喂字节时每片要包 stdin 帧头。安卓 9 adbd 支持 shell_v2。建议作为第二阶段改造，不要和 P0 修复混在一起。

### 1.5 sync 协议（`pushViaSync` L553–633、`pullFileRaw` L900–965、`handleSyncResponse` L981–1000）

- SEND：`SEND` + 小端长度 + `"<path>,33206"`（L568）。33206 十进制 = `0100666` 八进制（普通文件 + 0666），格式正确。
- DATA：每帧 ≤64KB（L569，`SYNC_DATA_MAX`），再切 16KB WRTE 逐包等 OKAY：正确。
- DONE：`DONE` + mtime 小端 u32（L576–579）：正确。
- RECV：`RECV` + 路径（L909–914）；回包 DATA/DONE/FAIL 增量解析（L933–956）：基本正确。DONE 帧只看 ID 就返回、不消费其长度字段，随即发 CLSE 关流，可接受。
- FAIL 解析（L942–946、L981–1000）：正确。
- **STAT 未实现**：全文件无 STAT/STA2。推送后校验靠 shell `wc -c`（`verifyRemoteSize` L543–551）。能用，但：文件不存在时 wc 的报错文本解析成 -1，报"大小不一致（电视-1/本地N）"，归因误导；且多一次 shell 往返。安卓 9 支持 stat_v2，可后补。
- **QUIT 未发**：`handleSyncResponse` 收到 OKAY/FAIL 后直接 CLSE（L982–983），不发 sync `QUIT`。官方客户端发 QUIT 再关流；直接 CLSE 实机能工作（sync 推送已验证成功），但 adbd sync 线程是被掐断而非正常退出，个别固件可能在下一次 sync 时残留状态。建议补 QUIT。
- **`handleSyncResponse` 假设 OKAY/FAIL 帧完整落在一个 WRTE 载荷里**（L984–999）：FAIL 原因串短，实际几乎总是一包；但协议上 sync 帧可以跨 WRTE 切分，`pullFileRaw` 做了增量解析而这里没做，不一致。低概率，记为隐患。
- **内存**：`pushViaSync` 先把整个文件切成 `[Data]` packets 数组（L568–579）再逐个发，注释写"流式分片，不整包拼内存"与实现相反：本地 `data` + packets 副本 ≈ 2 倍文件大小。`pushFileOnce` 上限 512MB（L397），真推大文件会在 iPhone 上被系统杀。`streamInstall`（L782）、`pushViaBase64`（L519 整串 base64）同类问题。应改边读边发（FileHandle 分片读）。

### 1.6 reverse forward

**未实现**：无 `reverse:` 服务请求、无监听、无入站 OPEN 处理（见 §1.3 第 6 点）。当前功能（shell/sync/遥控/安装）不需要它；电视也不会主动连回来。结论：缺失但无害，仅入站 OPEN 的处理方式需改（回 CLSE 而非抛错毒化连接）。

---

## 2. 流式安装喂字节逻辑（`streamInstall` L777–813 / `sessionInstall` L815–837 / `streamWriteCollect` L840–898）

逐项核对：

- **分片大小 16KB**（L844）：小于任何合理 maxdata（对端安卓 9 adbd 一般 256KB），不会超限。缺点是慢：逐包等 OKAY，见 §1.3。修 P0 时可顺带把 chunk 提到 `min(对端maxdata, 256KB)`，前提是先把 CNXN arg1 存下来（§1.2）。
- **等 OKAY**（L854–871）：每片发完等 OKAY，期间的 WRTE（pm 输出）收下并回 OKAY，CLSE 置 `earlyClose`：流控逻辑本身正确。
- **进度回调**（L851）：offset 在等 OKAY 之前就累加，进度显示的是"已发出"而非"已确认"，差一片，无伤大雅。
- **CLSE 时机（P0-1）**：L874–875 喂完立刻发 CLSE，然后 L876–896 等 WRTE/CLSE 收结果。ADB 无半关闭，这发 CLSE 等于告诉 adbd"整流不要了"：adbd 关闭本地 socket、子进程管道断开并收到 SIGHUP。pm 此时可能刚数满 `-S` 字节、正在提交安装或正要打印 Success——输出通道已拆，所以**三路（pm/cmd/session）全都"无成功日志"**，与实机现象吻合。注释 L772–775 的推理（shell: 只关 stdin）不成立：`shell:<cmd>` 与 `exec:<cmd>` 在 adbd 里都是 raw 子进程、同一对 socketpair 管道，区别仅在空 `shell:` 是 PTY。正确做法：**喂完最后一片、等到它的 OKAY 后什么都不发**，直接进入读循环等对端 WRTE（Success/Failure）与对端 CLSE，再回 CLSE。`-S` 保证 pm 不等 EOF。
- **`earlyClose` 处理**（L846、L867、L873）：对端提前关流时返回已收输出，不抛错。`streamInstall` 拿到无 Success 的输出就换下一路整包重喂（L783–798），三路全喂一遍才罢休。若第一路其实已装成功只是 Success 被 P0-1 吞掉，后面两路是重复安装（`-r` 覆盖，浪费时间但不致命）；若电视弹安装确认框，第一路 pm 还挂着等确认，第二、三路再叠新会话，会出现多个确认框/会话冲突——"电视闪一下"也可能与此叠加。建议：任一路输出含 `Failure [` 就直接返回该失败，不再换路重试；只有输出为空/连接级错误才换路。
- **读响应超时 120 秒**（L879）：安装提交给足时间合理。但超时抛错后**不关流、不拆连接**，pm 可能还在电视上挂着（等确认框），下一路 `openStream` 会收到上一路的残留 WRTE/CLSE（靠 arg1 过滤勉强能挡），而电视上两个 pm 并发。超时应至少发 CLSE 放弃该流（此时关流是对的，目的是杀掉挂起的 pm）。
- **`sessionInstall` 参数（P0-2）**：L826 缺 split name，应为 `pm install-write -S <size> <session> base.apk -`。`install-create -S <total>`（L816）与 `install-commit`（L836）无误；会话号解析（L820–823）取最后一对中括号，正确；write 失败时 `install-abandon` 清理（L833）正确，但 abandon 本身走 `shellRaw`，若连接已毒化（P1-2）会静默失败、会话残留到过期。
- **成功判定**：`contains("Success")`（L792、L806、L829）。install-write 的回复是 `Success: streamed N bytes`，能命中。风险：输出里混入含 Success 的其他文本时误判，概率低；上 shell_v2 后应改退出码 + 文本双判。
- **整包载入内存**：L782 `Data(contentsOf:)`，同 §1.5 内存问题。

同类 CLSE 用法对照（为什么别处没事）：

- `pushViaExec`（L448–512）：`exec:cat > file` 没有 `-S`，cat 必须靠 EOF 结束，这里发 CLSE（L486）是**唯一**能给 EOF 的办法，且 cat 无输出要收，所以能工作。但有个竞态：最后一片的 OKAY 只代表 adbd 已把数据写入子进程管道，不代表 cat 已落盘；CLSE 随即触发 SIGHUP，cat 可能没排空管道就被杀 → 文件截断。`verifyRemoteSize`（L543）能发现截断并报错，但没有自动重试该通道。sync 通道正常时走不到这里，风险可控；若要加固，可在 CLSE 前等一小段时间或改用 `exec:dd of=file bs=... count=...` 按字节数结束。
- `pushViaBase64`（L514–541）：走 shellRaw 逐片 printf，无 CLSE 问题；12k 字符一片、每片一条 shell 命令，大文件极慢但只是兜底。chunk 直接拼进单引号（L526），base64 字符集不含单引号，安全。
- `execCollect`/`shellRaw`：只读不等 stdin，CLSE 由对端先发，正确。

---

## 3. shell 执行与遥控长连接隐患

### `shellRaw`（L333–368）

- **30 秒是"每条消息"超时不是总超时**（L345）：命令持续吐输出就永远不超时；命令静默超过 30 秒（如 `pm install-commit` 慢、电视卡顿）就抛 timeout。抛错后不关流，命令还在电视上跑，下一条操作的循环会把它的残留 WRTE 回 OKAY 丢弃、CLSE 丢弃——能自愈，但若调用方因 timeout 重试同一条非幂等命令（如 install、rm、按键），会执行两遍。
- 无 stdin、无退出码、二进制输出按 UTF-8 有损解码（L360）：定位是文本命令通道，可接受，但调用方必须知道。
- 输出上限 8MB（L353）后抛错且不关流，同上残留问题。
- 命令拼接注入：本函数不做转义，靠调用方；`shellQuoted`（L421–423）实现正确（单引号转义）。凡是把文件名/路径拼进 shell 的调用点都应过 `shellQuoted`，建议全局 grep 核对调用方。

### 遥控长连接（`sendKeys` L714–733 / `sendKeysViaStream` L735–766）

- `openStream(service: "shell:")`（L737）开的是**交互式 PTY shell**：有回显、提示符、`\n`→`\r\n` 行规程。代码把回显/提示符 WRTE 回 OKAY 丢弃（L757–759），能用，但 PTY 会缓冲/改字节，且 shell 退出（exit、被杀）后流可能还开着，写入被 PTY 吞掉无反馈。更稳的是 `shell,v2,raw:` 或 `exec:sh`。安卓 9 的 `input keyevent` 是否支持一行动多键码（L745 拼一行）需实机确认，老版本只认第一个键码时多键会静默丢。
- **返回时机**：等到 OKAY 就 return（L755–756），OKAY 只代表 adbd 把字节写进 PTY，不代表按键已执行。连续快速按键时靠 PTY 缓冲排队，一般没事；但"已发送"≠"已生效"，UI 若据此刷新状态会抢跑。
- **重复按键风险**：长连接写成功但 OKAY 3 秒没回来（L751）→ 抛错 → `sendKeys` 降级一次性 shell **重发同一组键**（L723–726）。音量/电源类键会双触发。降级重发前无法确认第一发是否生效，这是设计取舍，至少电源键应排除在自动重发之外。
- **死流不清零**：见 §1.3 第 5 点。`disconnect` 会清零（L292–293），但电视单方面关遥控流时不清零，要等下次按键超时 3 秒才发现。修 §1.3 第 5 点可一并解决。
- 键码未校验（L714）：负数/超大值直接拼进命令，`input` 报错文本被 PTY 回显丢弃，调用方无感知。

---

## 4. 并发 / 超时 / 重连

- **串行模型**：单 waiter 槽（L111–116）+ `AsyncMutex`（L52–70）把所有公开操作串行化，方向正确，FIFO 公平。问题在锁外入口：`connect`/`disconnect` 不持锁（P1-3）。UI 点"连接"与后台 shell 并发时，`disconnect` 会 resume 掉正在等的 waiter（L300），被打断的操作若判为可重试还会 `ensureConnected` 再发起一次 connect，与 UI 的 connect 互相 generation 覆盖。修法：`connect`/`disconnect` 也走 opMutex（注意 `ensureConnected` 已在持锁路径内调用 connect，需拆内部版避免死锁）。
- **取消不传播**：Swift Task 取消后，`readExact`/`sendMessage` 的 continuation 照样等到超时，mutex 也一直被占；`AsyncMutex.acquire` 的等待者取消后仍排队，轮到时照常执行一条没人要的操作。长安装（120 秒）期间用户切走/取消，后续所有操作排队陪等。应给 acquire/readExact 接 `withTaskCancellationHandler`。
- **超时毒化连接（P1-2）**：`readMessage` 头、载荷两次 `readExact` 非原子（L1044、L1070–1072）。载荷阶段超时 → 头已消费、载荷残留在 buffer → 下一条消息从载荷中间开始解析 → magic 失败抛协议错误 → 连接不拆、`connectedFlag` 不清 → 后续每条命令重复失败，且 `isRetryable` 只认 notConnected/connectionFailed（L151–157），timeout/protocolError 不触发重连，用户只能手动断开重连。**修法一句话：任何 timeout/protocolError 都 `disconnect(clearTarget: false)` 后再抛**，让下一条命令走自动重连。`sendMessage` 15 秒超时（L1034–1040）同理：NWConnection 的 send 不可取消，超时后包可能迟到送达，调用方重试会造成 WRTE 重复片（APK 流多 16KB 直接损坏）；超时即拆连接可避免迟到包污染新流。
- **重连目标自清（P1-4）**：L251。`connect` 失败应 `disconnect(clearTarget: false)`，只有用户主动断开才清目标。同类：接收缓冲溢出走 `disconnect()`（L1145）也清目标，应保留。
- **连接死亡感知**：接收循环 complete/error 时只清 `connectedFlag` 并 fail waiter（L1150–1157），不关 connection 对象、不清遥控流 ID、不清 buffer。之后 `sendMessage` 仍可能拿到这个死 connection 发送（靠发送失败/超时兜底）。建议该路径统一走 `disconnect(clearTarget: false)`。
- **重试的幂等性**：`shellWithReconnect`（L321–331）、`sendKeys` 降级（L726–731）对"命令可能已执行、只是响应丢了"的场景整条重发。shell 命令无幂等保证，电源键/install/rm 类应由调用方标记不可重试，或默认不重试、只重连后报错让用户决定。`pushFileWithReconnect` 整包重推是幂等的（sync 覆盖、base64 先 rm），没问题。
- **buffer 性能**：`readExact`/`drainWaiter`/`pullFileRaw` 大量 `Data(buffer.dropFirst(n))` 拷贝（L1093、L1166、L955），大流量下 O(n²)。接收上限 256KB/次、buffer 上限 16MB，实际影响有限；`pullFileRaw` 拉大文件时 stream 反复拷贝更明显。可换环形缓冲或 offset 游标，后置优化。
- **无 TCP 选项**：`NWConnection` 默认参数（L185 附近），未开 `noDelay`/keepalive。16KB 逐包等 OKAY 的模式下 Nagle 延迟会放大 RTT，遥控按键的小包也受影响。建议 `NWProtocolTCP.Options` 设 `noDelay = true`、`enableKeepalive = true`。
- **localID 分配**（L305–311）：单调递增、回绕跳过 0、重连不重置——正确，避免与残留消息撞 ID。回绕撞上遥控流 ID 需 42 亿次操作，忽略。
- **generation 守卫**（L1125–1128）：过期连接回调直接丢弃，正确，是这份代码的亮点之一。OnceGuard（L73–84）防重复 resume，正确。

---

## 5. 修复优先级清单（只给建议，未改代码）

1. **P0-1** `streamWriteCollect` L874–875：删掉喂完后的 CLSE 发送，喂完直接进读循环等对端 CLSE；同时修正 L772–775 注释。读循环超时则发 CLSE 放弃该流再抛错。
2. **P0-2** `sessionInstall` L826：`pm install-write -S <size> <session> base.apk -`。
3. **P1-1** `waitSyncOpen` 加 localID 过滤，或直接复用 `openStream("sync:")` 删除该函数。
4. **P1-2** 所有 timeout/protocolError 出口统一 `disconnect(clearTarget: false)` 后再抛；`isRetryable` 把 timeout 纳入"重连后由调用方决定是否重试"。
5. **P1-4** L251、L1145 改 `disconnect(clearTarget: false)`。
6. **P1-3** `connect`/`disconnect` 纳入 opMutex（拆内部无锁版供 `ensureConnected` 用）。
7. **P2** 存对端 CNXN 的 maxdata/features；chunk = min(maxdata, 256KB)；`cmd` 路由前查 feature；OPEN 被拒抛错而非空成功（`shellRaw`/`execCollect`）；其他流 CLSE 时清遥控流 ID；入站 OPEN 回 CLSE(0, id)。
8. **P2** `streamInstall` 输出含 `Failure [` 直接返回不再换路；三路全试的策略改为"空输出/连接错误才换路"。
9. 后置：shell_v2（退出码/stderr/close-stdin）、stat_v2 替代 `wc -c`、sync QUIT、文件边读边发替代整包载入、TCP noDelay/keepalive、取消传播。

验证建议（修完 P0 后实机）：先只留一路 `shell:pm install -r -t -S` 测一个小 APK，日志应看到喂完后收到 WRTE `Success` 再收到对端 CLSE；再测会话式 write 回复 `Success: streamed N bytes`。两路都通后再恢复三路策略。若仍失败，日志里 pm 的 Failure 原文会直接给出原因（确认框、签名、降级等），不再是无输出黑盒。
