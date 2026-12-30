# 设计说明

本文说明 relay 现在怎样工作，以及为什么这样设计。使用方法见 [README](../README.md)，还没有做的真机对照见 [device-comparison.md](device-comparison.md)。

除特别注明外，文中的实测数据来自 Xcode 27.3 的 iOS 27.3 / watchOS 27.3 模拟器。

## 背景与目标

模拟器上的 WatchConnectivity 经常不通，而且基本不报错。常见现象是只坏一个方向：手表请求手机正常，手机推手表不通，手机端报 `WCSession counterpart app not installed`。自动化测试因此容易把环境问题当成业务 bug，或把没送达的消息当成测试通过。

- **绕开系统故障**：Debug 模拟器上，手机和手表通过 Mac 本机的 relay 通信。
- **生产隔离**：真机和 Release 构建不含 relay 代码，仍使用系统 `WCSession`。
- **语义对齐真机**：消息成败、`isReachable`、类型和大小校验尽量与 `WCSession` 一致，不掩盖真机上的问题。
- **可以无人值守**：命令行能区分"环境异常"和"通信失败"，AI Agent 可以自己跑完联动测试。

## 结构

```
手机 App  <-- TCP -->  relay  <-- TCP -->  手表 App
                         ^
                         | HTTP（同一端口）
          命令行 / 网页控制页 / 后台唤醒请求
```

依赖方向（箭头指向被依赖的一方）：

```
SimulatorWatchRelay → WatchSessionKit
SimulatorWatchRelay → SimRelayWire
SimRelayCLI → SimRelayWeb → SimRelayCore → SimRelayWire
```

- `WatchSessionKit` 不引用 relay。系统的 `WCSessionFile`、`WCSessionFileTransfer`、`WCSessionUserInfoTransfer` 没有公开的构造方式，relay 无法返回它们，所以这里定义了对应的类型。
- `SimulatorWatchRelay` 的源码全部包在 `DEBUG && targetEnvironment(simulator)` 条件内，`SimRelayWire` 只在 macOS 和 Debug 模拟器下编译。

## 传输

- App 与 relay 之间是一条 `NWConnection` TCP 长连接，地址为 `localhost:47831`（可用环境变量 `SIM_RELAY_PORT` 修改）。
- 双方先互发 `SIMRELAY\n`，之后收发帧。帧由头长度、内容长度（各 4 字节大端）、JSON 头和内容组成。relay 根据连接开头的字节区分 TCP 帧和 HTTP。
- 帧头只含类型、消息 ID、截止时间、大小、路由标识等元数据。字典用 Binary Plist 编码，`Data` 原样传输。文件按 256 KB 分块。

**为什么用 TCP，不用 HTTP 长轮询**：App 退出时 TCP 立即断开，relay 马上知道对方离线；长轮询要等到下次写响应才发现。watchOS 对底层网络的限制[不影响模拟器](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)，实测双端约 2~5 毫秒连上。

**为什么不用 WebSocket**：两端都是自己的代码，它省不掉 ACK、去重和在线判断，relay 端却要多实现一层协议或引入第三方依赖。

**为什么不需要 ATS 配置**：实测双端不加配置就能连 `localhost`。

### 载荷大小上限

| 载荷 | 上限（字节，含） |
|---|---|
| `sendMessage`、`sendMessageData`、`transferUserInfo`、`transferFile` 的 `metadata` | 65,536 |
| `updateApplicationContext` | 262,144 |

- 数值来自 26.5 系统框架的反汇编和 `WCSession` 日志，不是苹果公开的文档。
- **字典比较的是 LZ4 压缩后的大小**，`Data` 消息比较原始大小。内容重复较多的大字典因此可以发送。`Scripts/e2e.sh` 和 `Scripts/e2e-system.sh` 用同一组边界用例检查两条通道。
- 超限报 `payloadTooLarge`（7009），`NSNull` 等非法类型报 `payloadUnsupportedTypes`（7010）。

## 选择通道

两端必须走同一条通道，否则会变成"只坏一个方向"。原则是**只有确定本机没有 relay 时才回退到系统 `WCSession`，其他异常一律报错**。

| `activate()` 时的探测结果 | 处理 |
|---|---|
| 端口没有监听（`ECONNREFUSED`） | 回退系统通道 |
| 有响应，但不是 relay | 回退系统通道 |
| 握手成功 | 使用 relay |
| 协议版本不一致 | 激活报错，`status` 和 `check` 返回 2 |
| 握手超时（单次 1.5 秒） | 退避重试，30 秒仍失败则激活报错 |

- `NWConnection` 遇到没有监听的端口时进入 `.waiting`，不是 `.failed`，两种状态都要检查 `ECONNREFUSED`。
- 选定通道后，本次运行内不再切换。relay 中途断开时只重连，间隔从 0.1 秒翻倍，最长 5 秒，避免消息重复或丢失。
- 选定之前 `activationState` 保持 `notActivated`，发送消息报 `sessionNotActivated`。
- 握手响应带回配对状态、对端可达状态和两份 context，激活回调触发时这些属性已经可读。
- 模拟器没有有效配对时仍使用 relay，`isPaired` 为 `false`。
- `.appex` 扩展进程不安装 relay，避免抢占主 App 的连接。

## 会话域

消息、队列、`mark` 游标、`reset` 和 `simulate` 都按 `(配对 ID, 手机 App 的 bundle ID)` 隔离。多对模拟器、同一对上的多个 App 可以同时测试，互不影响。

- App 每次启动生成新的 `instanceId`。同一端有新进程接入时踢掉旧连接，避免 Xcode 重跑时旧进程抢走消息。
- App 每次安装生成新的 `installId`。发现重装时，清空会话域内排队的传输和该端的 context。

### 识别配对

- 直接读取 `~/Library/Developer/CoreSimulator/Devices/device_set.plist`，比 `simctl` 快，在 Xcode 高负载时也不受影响。这是私有格式，读取失败时改用 `simctl list pairs -j`，`status` 会显示来源。
- 只使用 `active` 为真的配对，忽略不可靠的 `connected` / `disconnected` 状态。
- 监听的是**目录**而不是文件：CoreSimulator 用"写临时文件再重命名"的方式更新，监听文件会在第一次更新后失效。
- **Xcode 并行测试的克隆**在独立的设备集 `~/Library/Developer/XCTestDevices`，操作时要用 `simctl --set testing`。Xcode 27.3 会同时克隆配对的手表，但不会开机，需要自行启动。测试结束后对应的会话域自动清除。

## 可达性

| 观察端 | `isReachable` 为 `true` 的条件 |
|---|---|
| 手机看手表 | 手表 App 在线 |
| 手表看手机 | 手机 App 在线，**或**自动唤醒已开启且还有唤醒请求 |

两端不对称是有意的：真机上手表发消息会在后台唤醒手机。如果手机在后台时手表端显示不可达，先检查 `isReachable` 的业务代码就不会发出这条消息。

### 在线判断

App 进入后台后很快被冻结，但 **TCP 连接不会断，写入也会成功**，所以不能用连接状态判断在线：

- App 在前台时持续在线。
- App 在后台仍能运行时，每秒上报一次有效期 2.5 秒的在线租约，冻结后自动失效。
- **手机**进入后台时立即上报离线；被唤醒后恢复租约。
- **手表**进入后台时先上报 0.5 秒的短租约，每 0.2 秒续期。没有运动保活时，App 被冻结后约半秒离线；有运动保活时不出现短暂离线，与系统 `WCSession` 一致（26.5 实测）。
- 后台运行中断过的，要连续运行满 3 秒才恢复在线，避免假在线。

## 投递规则

| 方式 | 对方不在线时 |
|---|---|
| 消息，手机 → 手表 | 立即失败（7007） |
| 消息，手表 → 手机 | 可以唤醒时先唤醒再投递，否则失败 |
| `transferUserInfo` | 排队，按顺序补发 |
| `updateApplicationContext` | 只保留最新一份 |
| `transferFile` | 排队，文件暂存在 relay |

消息不排队是有意的：如果暂存后补发，模拟器能收到而真机会丢失，测试结果就不可信。

### ACK、超时与去重

- **写入成功不算送达**，必须收到客户端的 ACK。消息和 context 在 SDK 收到后 ACK；`userInfo` 和文件在代理回调返回后 ACK。

| 情况 | 时限 | 结果 |
|---|---|---|
| 对端没有 ACK | 2 秒 | 手机可唤醒时唤醒后重发，否则报 7014 |
| 已 ACK，没有回复 | 60 秒 | 报 7012 |
| 等待回复时对端离线 | 约 2 秒 | 报 7011 |
| 唤醒手机后没有接入 | 10 秒 | 报 7014 |
| 排队的传输没有送达 | 6 小时 | 报 7017 |

- **过期消息必须丢弃**：实时消息带绝对截止时间。App 恢复运行后收到过期消息时丢弃，否则会出现"发送端已报失败，接收端却收到了"。
- **丢弃后要回报**：客户端丢弃过期消息时带上消息 ID 上报状态，relay 据此立即处理这条消息。否则长时间停留后，对端会一直显示不可达。
- ACK 丢失会引起重发，客户端按消息 ID 去重。`userInfo` 和文件的已处理 ID 会落盘，重启后仍有效；进程恰好在回调完成、ID 落盘之前崩溃时，可能重复一次。

### 断点调试

停在断点时整个进程不响应，会被误判为离线。relay 在每次发送时按进程号检查对端是否附着了调试器，附着时把 ACK 时限放宽到 60 秒。每次都检查，是因为调试器可能在 App 启动后才附着。

### 其他对齐的行为

- 代理回调都在同一个非主线程的串行队列上执行。切到主线程会掩盖宿主的线程问题。
- 同时传入回复和错误回调时，只触发其中一个，且只触发一次。
- 未运行期间到达的内容和传输完成结果，在下次激活后补发。
- 接收到的文件在代理回调返回后删除。

## 唤醒

### 手表 → 手机

手机 App 用后台 `URLSession` 向 relay 发出下载请求，relay 挂住不响应。需要唤醒时，relay 完成其中一个请求，系统随即在后台恢复或启动 App，不会切到前台。

静默推送不可行：`simctl push` 拒绝纯静默推送；带可见内容并授权通知后，仍不能唤醒 App。

以下做法都来自实测，**简化其中任何一条都可能使唤醒失效**：

| 做法 | 原因 |
|---|---|
| 预挂 8 个请求 | App 在后台时新建的请求会被系统推迟约 60 秒，无法即用即补 |
| 每个请求使用独立的 session，每个 session 只有一个请求 | 同一 session 内的请求全部完成后，系统才会唤醒 App |
| 每 20 秒发送一次 `102 Processing` | 没有任何响应的请求约 65 秒后被掐断；缓慢发送响应体又会在约 4 分钟后因低速被取消 |
| 请求带创建时间，同一编号只保留最新的 | 重装 App 或改变签名方式后遗留的请求会占用编号，触发后唤不醒 App |
| App 回到前台时只补缺少的请求 | 全部重建时，系统补齐有时要十几秒，期间无法唤醒 |
| 连接断开时立即移除请求 | 否则会触发到失效的连接 |

唤醒后，App 持续 2.5 秒没有新消息和未完成的工作时才通知系统处理完成，总时长不超过 25 秒，这样可以完成连续多轮往返。

| 手机 App 状态 | 结果 |
|---|---|
| 后台挂起 | 唤醒，约 9~18 毫秒 |
| 被 `simctl terminate` 终止 | 唤醒，约 220 毫秒 |
| 模拟器重启后没有打开过（之前运行过） | 唤醒，约 250 毫秒 |
| 被用户上滑关闭 | 不唤醒 |
| 安装后从未打开 | 不唤醒，因为没有挂起的请求 |

relay 重启后，后台 App 的唤醒请求由系统重连，实测约 11~24 秒，期间手机按离线处理。

### 手机 → 手表

普通消息不唤醒手表。真机上由系统接口拉起手表 App 的场景（如 HealthKit 的 `startWatchApp`），可以用 `SimulatorWatchRelay.launchWatchApp()` 代替，它通过 `simctl launch` 把手表 App 打开到前台。

## 后台服务

- **launchd 持有监听端口**：relay 崩溃或更新期间端口仍在监听，新连接排队等待。否则 App 会把"正在重启"误判为"没有安装"，并回退到系统通道。
- `install` 会找到带 `simctl` 的 Xcode，把 `DEVELOPER_DIR` 写进 LaunchAgent，确保后台环境能调用 `simctl`。
- 队列、context、游标和自动唤醒开关保存在 `~/Library/Application Support/sim-relay/state`，relay 重启后恢复。事件记录只在内存中，最多约 5000 条。
- 事件记录、命令行和网页都不显示消息内容。排队的内容会暂存到磁盘，送达、过期或 `reset` 后删除。

### 本机端口的访问控制

- 只监听 `127.0.0.1` 和 `::1`，并校验 `Host`。
- 除控制页首页外，请求必须带自定义请求头，或带控制页的令牌。令牌在 relay 每次启动时重新生成。
- 带 `Origin` 的请求只接受控制页自身来源，并且必须带令牌。其他网页因此无法操作本机的 relay。

## 命令行约定

- 每个事件有单调递增的序号。`wait` 默认从最近一次 `reset` 或 `mark` 之后匹配，消息在 `wait` 执行前就已完成也不会漏掉。多个脚本共用一个会话域时，用 `--after-seq` 指定起点。
- `wait` 匹配到失败的消息时立即返回 1。宿主会自己重试时，用 `--allow-retry` 继续等待。
- App 在运行却没有接入 relay 时，`check` 返回 2 并提示重启该 App。
- `reset` 清空队列、未完成的请求和两端的 context，恢复默认的模拟设置和自动唤醒，并更新游标。它不触发代理回调，也不清理宿主自己保存的状态。
- `delete` 清空会话域并移除它的记录，不改动模拟器配对。任一端仍连接，或手机还有挂起的唤醒请求时拒绝执行：App 会立即重连并重建会话域；丢弃唤醒请求又会让系统在后台拉起手机 App，结果相同。

## 局限

- 测不到真实的蓝牙 / Wi-Fi 链路、系统 `wcd` 进程和后台配额，发版前仍需真机回归。
- 只在 27.3 和 26.5 模拟器上验证过。
- 唤醒次数受预挂请求数限制，用完后要等手机 App 回到前台才能可靠补满。
- 不能在后台静默唤醒手表，只能打开到前台。
- 不模拟手表切换，`sessionDidBecomeInactive` 和 `sessionDidDeactivate` 不会触发。`watchDirectoryURL` 返回 `nil`。`transferCurrentComplicationUserInfo` 按普通 `transferUserInfo` 发送。后两者会打印警告。
- 与 relay 断线期间新提交的 `transferUserInfo` 和文件只在 App 内存中，重连后补交；此时 App 退出会丢失。
- 配对信息依赖 CoreSimulator 的私有文件格式，Xcode 更新后可能需要适配。
- Release 产物未剥离调试信息时，会残留 relay 源文件的路径记录，不含代码与符号。
