# 合盖锁屏休眠问题排查记录

本文保留两次合盖休眠的相对时间线和关键系统事件，省略个人设备信息和具体使用时间。

## 1. 故障环境

一台 MacBook Pro 接电合盖，通过同一扩展坞连接两台外接显示器。系统自带的 `caffeinate -di` 一直在运行，同时持有 `PreventUserIdleSystemSleep` 与 `PreventUserIdleDisplaySleep` 断言。

## 2. 排查结论

1. **`caffeinate -di` 本身完全正常**，`loginwindow` 日志每 30 秒检查锁屏息屏超时时明确打印：
   ```text
   PMDisplaySleepIsBlocked | intValue for preventIdleDisplaySleep = 1
   PMDisplaySleepIsBlocked | PMDisplaySleepIsBlocked IS blocked
   ```
   锁屏并未主动息屏或触发空闲休眠。
2. **真正触发休眠的是 `Clamshell Sleep`（合盖休眠）**：两台经由扩展坞连接的显示器在锁屏期间同时发生了持续 **0.6~3.3 秒**的 DP 瞬断重连。
3. **系统在主屏发出重连信号前就开始了合盖休眠流程。** 以第一台屏断开为零点，`powerd` 在 174–192 ms 时记录 `DesktopMode = 0`，在 483–485 ms 时开始为合盖休眠关闭显示器。主屏的重连信号随后才到达。此时 `WindowServer` 已进入 `non-wake state`，无法处理重连。

---

## 3. 两次事件的相对时间线

以第一台外屏断开为零点。两次事件中，系统都在主屏重连之前开始关闭显示器。

| 事件 A | 事件 B | 关键系统事件 |
| --- | --- | --- |
| 0 ms | 0 ms | 副屏断开 |
| 117 ms | 136 ms | 主屏断开 |
| 192 ms | 174 ms | `powerd` 记录 `DesktopMode = 0` 并评估合盖状态 |
| 458 ms | 438 ms | 系统检查电源和桌面模式 |
| 483 ms | 485 ms | 开始为合盖休眠关闭显示器 |
| 698 ms | 664 ms | 主屏重连，`WindowServer` 记录 `Deferred hotplugs cannot be processed in a non-wake state` |
| 3.253 s | 3.268 s | 副屏重连，系统仍未处理热插拔 |
| 5.521 s | 5.526 s | `powerd` 记录 `Entering Sleep state due to 'Clamshell Sleep'`，空闲防休眠断言仍在 |

同一扩展坞的以太网和 USB 音频设备在此期间未断连，记录支持显示链路单独发生重协商的判断。

## 4. 证据边界与待验证方案

这两次事件发生在运行系统自带的 `caffeinate -di` 期间。下面的方案来自对日志的推断，日志本身没有记录启用 Caffeinate 虚拟屏后的对照结果。

1. **常规空闲休眠。** 使用 `IOPMAssertionCreateWithName` 请求阻止用户空闲导致的休眠。上面的日志表明，即使空闲断言仍在，系统依旧可能因合盖而休眠。
2. **虚拟屏保活（待验证）。** 默认策略是在锁屏时预先挂载轻量 `CGVirtualDisplay`，解锁时卸载。需要确认在只有虚拟屏在线时，目标机型与系统是否维持桌面模式，以及任务是否连续运行。故障时间线说明，等外接屏全部断开后再挂载可能太晚。
3. **系统禁休眠（可选）。** `pmset -a disablesleep 1` 改变系统设置，会干扰对虚拟屏效果的判断。必须单独验证切换电池和退出时对本应用所做修改的恢复，不能只记录命令已发出。

复现实验与记录格式见[路线图中的 T3、T4 和 T5](ROADMAP.md)。请保留上面的历史时间线，将新实测结果另行记录。
