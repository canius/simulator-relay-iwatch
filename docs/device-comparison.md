# 真机对照测试

状态：未做，需要一台 iPhone、一块配对的 Apple Watch 和人工配合。

目的是确认 relay 的行为与真机上的 `WCSession` 一致。建立基线时做一次；系统大版本更新或修改投递规则后重做。

## 已经在模拟器上对照过的

26.5 模拟器的系统 `WCSession` 能正常收发时，用 `Scripts/e2e-system.sh` 和单独的运动测试对照过：

- 双向消息、回复、`Data` 和 context。
- 大小上限和非法类型的错误码。
- 手表进入后台和运动保活时的可达性变化。

模拟器的 `WCSession` 不投递 `transferUserInfo` 和 `transferFile`（见 [Apple 文档](https://developer.apple.com/documentation/watchconnectivity/wcsession/transferuserinfo(_:))和 [Apple 工程师的回复](https://developer.apple.com/forums/thread/127460)），所以这两项的接收端只能在真机上确认。

## 怎么做

1. 用自己的开发者团队签名，把 `Demo` 装到真机。真机构建自动使用系统 `WCSession`。
2. 点 Demo 里的按钮执行用例。结果显示在界面的"记录"一栏，并写入 App 的 `Documents/demo.log`。
3. 把结果填进下表。与 relay 不一致时，以真机为准修改 relay，并更新 [design.md](design.md)。

现有脚本通过 `simctl` 发送命令，不能直接用于真机。标有"需补"的用例，Demo 里还没有对应的按钮。

## 用例

| 用例 | relay 的当前行为 | 真机结果 |
|---|---|---|
| 各类消息和 context 的大小上限 | 超限报 7009，规则见 [design.md](design.md#载荷大小上限) | |
| 文件 `metadata` 的大小上限（需补） | 65,536，超限报 7009 | |
| 非法类型 | 报 7010 | |
| 双端 `isReachable`：前台、后台、未运行 | 见 [design.md](design.md#可达性) | |
| 手表运动期间进入后台（需补） | 保持可达；运动结束后约 2.5 秒变为不可达 | |
| 手机发消息，手表不在线 | 立即报 7007 | |
| 等待回复时对端离线 | 约 2 秒后报 7011 | |
| 对端收到但不回复 | 60 秒后报 7012 | |
| 无回复消息中途断线 | 报 7014 | |
| 重复设置相同的 context（需补） | 对端每次都回调 | |
| `userInfo` 的接收与顺序 | 按发送顺序，每条回调一次 | |
| 文件接收，以及回调返回后文件是否删除 | 内容一致，回调返回后删除 | |
| 离线期间积压的内容，激活后的补发顺序 | `userInfo` 和文件各自按发送顺序，两类之间不保证先后 | |
| 代理回调所在的线程 | 同一个非主线程串行队列 | |
| 手机 App 被上滑关闭后，手表发消息 | 不唤醒 | |
| 手机 App 在后台或被系统终止后，手表发消息 | 在后台唤醒并送达 | |

时限类数值（2 秒 ACK、60 秒回复、10 秒唤醒）目前是初始值，按真机结果校准。
