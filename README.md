# simulator-relay-iwatch

**让 iPhone 和 Apple Watch 模拟器稳定地互相通信，并补上模拟器自带 `WCSession` 收不到的 `transferUserInfo` 和 `transferFile`。**

模拟器上的 WatchConnectivity 经常只通一个方向，而且基本不报错。本工具在 Mac 本机运行一个中转服务（relay），两端 App 通过它收发消息。接口与 `WCSession` 对齐，接入时以替换类型为主。只在 Debug 模拟器中生效，真机和 Release 仍使用系统 `WCSession`，不包含 relay 代码。

| 功能 | 模拟器自带的 `WCSession` | 使用本工具 |
|---|---|---|
| `transferUserInfo` | **对方收不到**（[Apple 文档注明](https://developer.apple.com/documentation/watchconnectivity/wcsession/transferuserinfo(_:))） | 支持，对方离线时排队，按顺序补发 |
| `transferFile` | **对方收不到**（[Apple 工程师说明](https://developer.apple.com/forums/thread/127460)） | 支持双向传输、进度、取消和离线排队 |
| 消息、回复、`applicationContext` | 能用，但经常单向失灵 | 双向可用，类型和大小限制与 `WCSession` 一致 |
| 查看消息是否送达 | 只能靠 App 自己记录 | 命令行和网页显示每条消息的方向、大小、耗时和结果 |
| 模拟断线和延迟 | 没有 | 一条命令切换 |
| 自动化测试 | 环境故障和业务 bug 难以区分 | 可等待指定消息送达，用退出码区分通信失败和环境异常 |

此外还支持：

- 手表发消息时，在后台唤醒已挂起或已终止的手机 App。
- 多对模拟器、同一对上的多个 App 和 Xcode 并行测试同时运行，互不串消息。

它不能代替真机测试，见[已知局限](#已知局限)。

文档：

- [docs/design.md](docs/design.md)：设计说明，包括投递规则、可达性、唤醒机制和取舍原因。修改 relay 或 SDK 前先读。
- [docs/device-comparison.md](docs/device-comparison.md)：真机对照用例，还没有做。

## 模块

| 模块 | 作用 |
|---|---|
| `WatchSessionKit` | 与 `WCSession` 对齐的协议，以及系统适配器。进入所有构建 |
| `SimulatorWatchRelay` | relay 客户端。只在 Debug 模拟器下有内容 |
| `SimRelayWire` | 两端共用的帧格式 |
| `SimRelayCore` | relay 核心：配对、投递、排队、唤醒、HTTP 接口 |
| `SimRelayWeb` | 本机网页控制页 |
| `SimRelayCLI` | 命令行 `sim-relay` |
| `Demo` | 最小手机与手表 App |

## 运行 relay

前台运行：

```bash
swift run sim-relay serve
```

安装为登录后自动启动的后台服务：

```bash
swift build -c release --product sim-relay && .build/release/sim-relay install
```

安装后的程序位于 `~/Library/Application Support/sim-relay/bin/sim-relay`，用 `sim-relay uninstall` 卸载。

链接到 PATH 目录后可直接输入 `sim-relay`（`~/.local/bin` 需已在 PATH 中）：

```bash
ln -s "$HOME/Library/Application Support/sim-relay/bin/sim-relay" ~/.local/bin/sim-relay
```

重新执行 `install` 更新后链接仍然有效；`uninstall` 不会删除它，需手动删除。

先启动 relay，再启动 App。App 启动时若发现端口没有监听，会使用系统 `WCSession`，本次运行内不再切换。

## 接入宿主 App

1. 添加本仓库为 Swift Package 依赖，手机和手表 Target 都链接 `WatchSessionKit` 与 `SimulatorWatchRelay`。
2. 在两端 App 启动的最早时机安装 relay，然后照常设置代理并激活：

   ```swift
   import WatchSessionKit
   #if DEBUG && targetEnvironment(simulator)
   import SimulatorWatchRelay
   #endif

   #if DEBUG && targetEnvironment(simulator)
   SimulatorWatchRelay.install { $0["path"] as? String }
   #endif
   WatchSession.default.delegate = self
   WatchSession.default.activate()
   ```

   闭包用于提取路由标识，供 `sim-relay wait --path` 使用，可以省略。
3. 手机 App 转发后台 URLSession 回调，用于手表唤醒手机：

   ```swift
   func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                    completionHandler: @escaping () -> Void) {
       #if DEBUG && targetEnvironment(simulator)
       if SimulatorWatchRelay.handleBackgroundURLSession(identifier, completionHandler: completionHandler) { return }
       #endif
       completionHandler()
   }
   ```

4. 真机上由系统接口拉起手表 App 的地方（如 HealthKit 的 `startWatchApp`），模拟器中可改为调用：

   ```swift
   #if DEBUG && targetEnvironment(simulator)
   SimulatorWatchRelay.launchWatchApp()
   #endif
   ```

   只能在手机 App 中调用，手表 App 会打开到前台。

检查清单：

- [ ] `SimulatorWatchRelay.install` 在第一次使用 `WatchSession.default` 之前调用，否则 App 会直接崩溃并提示原因。
- [ ] `WCSession.default` 全部改为 `WatchSession.default`，包括只读取 `isPaired`、`isWatchAppInstalled` 的界面。
- [ ] `WCSessionDelegate` 改为 `WatchSessionDelegate`；`WCSessionFile`、`WCSessionFileTransfer`、`WCSessionUserInfoTransfer` 改为 `WatchFile`、`WatchFileTransfer`、`WatchUserInfoTransfer`。
- [ ] 会话在 `didFinishLaunching` 中激活。只在界面出现时激活，会导致后台唤醒后收不到消息。
- [ ] 使用自定义构建配置名时，确认 Swift Package 编译也定义了 `DEBUG`。
- [ ] 接收文件时，在回调返回前移走文件。
- [ ] 模拟器构建不要使用 `CODE_SIGNING_ALLOWED=NO`。未签名时系统按进程名而不是 bundle ID 登记后台请求，手表可能无法唤醒手机 App。

设置环境变量 `SIM_RELAY_DISABLE=1` 可强制使用系统 `WCSession`，两端要同时设置。

## 测试流程

```bash
sim-relay reset
```

启动两端 App 后：

```bash
sim-relay check --require phone,watch
```

```bash
sim-relay mark
```

执行界面操作，然后等待消息完成：

```bash
sim-relay wait --path /counter --direction phone-to-watch
```

退出码：`0` 成功，`1` 超时或投递失败，`2` 环境异常，`64` 参数错误。返回 `2` 时应停止测试并报告环境问题。全部命令支持 `--json`，完整列表见 `sim-relay help`。

## 控制页与故障模拟

打开网页控制页，查看两端状态和最近的消息（不显示消息内容），也可以重置、唤醒和模拟故障：

```bash
sim-relay web
```

命令行模拟断线，`online` 恢复正常，`delay 1000` 延迟 1 秒：

```bash
sim-relay simulate offline
```

关闭手表对手机的自动唤醒，`on` 重新开启：

```bash
sim-relay auto-wake off
```

`sim-relay reset` 会取消以上设置，恢复正常并重新开启自动唤醒。

删除不再使用的会话（网页上对应“删除”按钮）。任一端 App 仍在连接，或手机还挂着唤醒请求时会拒绝删除，先关闭两端模拟器即可。模拟器本身的配对不受影响，App 再次启动时会重新接入：

```bash
sim-relay delete
```

同时运行多对模拟器或多个 App 时，用 `--device <UDID>` 和 `--bundle-id <手机 App 的 bundle ID>` 指定目标。

## 已知局限

- 不能代替真机测试：测不到真实的蓝牙 / Wi-Fi 链路和系统后台配额。
- 手机 App 被上滑关闭，或安装后从未打开过时，手表无法唤醒它。
- 手表 App 不会被普通消息唤醒，这与真机一致。
- 不模拟手表切换和 `watchDirectoryURL`；`transferCurrentComplicationUserInfo` 按普通 `transferUserInfo` 发送。
- 只在 27.3 和 26.5 模拟器上验证过。

完整说明见[设计说明的局限一节](docs/design.md#局限)。

## 开发

单元测试：

```bash
swift test
```

端到端测试需要一对已启动的模拟器、已安装的 Demo App 和正在运行的 relay：

```bash
Scripts/e2e.sh <手机 UDID> <手表 UDID>
Scripts/e2e-pairs.sh <手机 A> <手表 A> <手机 B> <手表 B>
Scripts/e2e-apps.sh <手机 UDID> <手表 UDID>
Scripts/e2e-system.sh <手机 UDID> <手表 UDID>
```

`e2e-system.sh` 不经过 relay，用系统 `WCSession` 跑同一个 Demo，用于对照。

`e2e-apps.sh` 需要在同一对模拟器上再装一份 bundle ID 不同的 Demo，构建时覆盖 `DEMO_BUNDLE_ID` 即可：

```bash
xcodebuild -project Demo/SimRelayDemo.xcodeproj -scheme SimRelayDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/demo2 DEMO_BUNDLE_ID=dev.simrelay.demo2 "DEMO_NAME=Relay Demo 2" build
```
