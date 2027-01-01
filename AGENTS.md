# AGENTS.md — Caffeinate 项目接手指南

本文件用于让后续在 `Caffeinate` 项目中开启的新会话快速掌握背景、架构、约束和验证命令，避免重复探索。

先读 [产品需求](docs/PRD.md) 确认目标，再按 [开发路线图](docs/ROADMAP.md) 选择验收用例。[架构文档](docs/ARCHITECTURE.md) 说明默认单进程与可选的用户级服务。交互、配置、局域网和中继分别见 [UI](docs/UI_DESIGN.md)、[配置规范](docs/CONFIGURATION.md)、[E2EE](docs/E2EE_PROTOCOL.md) 和 [中继协议](docs/RELAY_PROTOCOL.md)。

产品以外部 Agent 管理为目标。用户可选择自己的工具，通过配置文件和受支持的程序化接口操作。不在 Caffeinate 中内置 AI 对话、模型凭证管理或 Agent 配置审批页。文档中的提案与示例不表示接口已发布。

## 1. 背景与目标

本项目源于一次真实排查（详见 [docs/CLAMSHELL_DIAGNOSIS.md](docs/CLAMSHELL_DIAGNOSIS.md)）：
- 在接电合盖的 MacBook Pro 上，通过扩展坞接入两台外接显示器。
- 问题：即使开启 `caffeinate -di`，外接屏 DP 隧道偶发 0.6~3.3 秒瞬断重连时，`powerd` 判定 `DesktopMode = 0` 并立即进入 `Clamshell Sleep`，`caffeinate -di` 无法阻止。
- 解法：原生 **macOS（SwiftUI + AppKit）+ iOS（SwiftUI）** 应用 `Caffeinate`，结合：
  1. `IOPMAssertion`（标准防休眠）
  2. `CGVirtualDisplay`（默认**锁屏挂载、解锁卸载**，仅靠虚拟屏能否维持桌面模式须按机型实测）与可选 `pmset -a disablesleep 1`（切换电池与退出时的恢复要求见下文）
  3. 原生一键锁屏（`SACLockScreenImmediate`）
  4. 局域网 **Bonjour + CryptoKit E2EE** 协议供 iOS 端实时监控状态、切换防休眠模式与一键锁屏。

## 2. 工程布局与模块边界

- `project.yml`：XcodeGen 唯一真源（`Caffeinate.xcodeproj` 由 `make generate` 生成，不要手改 `.pbxproj`）。
- `Packages/CaffeinateCore/`：纯 Swift 6 共享包（macOS 14+ / iOS 17+，仅依赖 `Foundation` / `CryptoKit` / `Network` / `Security`）。
  - `Models/`：`PowerModels.swift`, `ProtocolMessages.swift`（禁止引入 AppKit/UIKit）
  - `Crypto/`：`IdentityKeyStore.swift`, `E2EESession.swift`, `WireFraming.swift`
  - `Transport/`：`LANConstants.swift`, `CaffeinateServer.swift`, `CaffeinateClient.swift`, `FrameLink.swift`, `RelayLink.swift`, `RelayConfiguration.swift`
  - `Tests/`：`E2EESessionTests.swift`, `LANIntegrationTests.swift`
- [`Services/relay/`](Services/relay/README.md) 提供 Go 自托管中继。可选的 [Cloudflare Worker](Services/relay-cloudflare/README.md) 使用本目录内锁定的 cf CLI，支持同一套互通测试及双端主动启用的 APNs 失联提醒。首次配对走直连。中继线路只接受已固定身份的设备。配置文件仅保存中继开关，设备上的凭据保存在 Keychain。
- `SharedMac/` 与 `Apps/caff/` 管理 Mac 本地 JSONC 和同用户命令，测试显式传入临时目录。语法、字段和热加载约定见[配置规范](docs/CONFIGURATION.md)。
- `SharedUI/DesignTokens.swift`：跨平台语义色与格式化辅助。
- `Apps/CaffeinateMac/`：macOS 菜单栏 + 仪表盘应用（AppKit `NSStatusItem`/`NSPopover`/`NSWindowController` + SwiftUI Views）。
  - `Bridge/CGVirtualDisplayPrivate.h`：声明 CoreGraphics 虚拟屏私有 Objective-C 类（已在 macOS 27.3.1 验证全部 selector）。
  - `System/`：底层系统桥接（`PowerAssertionManager`, `VirtualDisplayKeeper`, `SystemSleepController`, `SystemMonitor`, `ScreenLocker`）。
  - `App/`：`AppState`, `StatusBarController`, `MainWindowController`, `CaffeinateMacApp`。
- `Apps/CaffeinateService/`：可选的用户级 LaunchAgent。默认模式与服务共用 `SessionRuntime`、`AppState` 和会话锁。服务模式的界面由 `ServiceInterface` 通过 XPC 访问会话。仅关闭界面时保持资源，完全退出先恢复再停止。测试使用匿名端点与临时签名应用。
- `Apps/CaffeinateiOS/`：iOS SwiftUI 伴侣应用（`RemoteStore`, `RootView`, `MacControlView`, `PairingView` 含原生相机扫码, `PairedDevicesView`）。

## 3. 必须遵守的不变量（Invariants）

1. **安全与 E2EE 不变量**（详见 [docs/E2EE_PROTOCOL.md](docs/E2EE_PROTOCOL.md)）：
   - 握手完成前严禁接受 `.encryptedApp` 帧；握手完成后严禁接受 `.handshake` 帧。
   - 服务端与客户端均必须验证对端固定（pinned）的 Ed25519 身份公钥；任何公钥不一致立即断开。
   - 禁止在未认证状态下执行任何 `RemoteCommand`（尤其是 `.lockScreen` 和 `.setAwake`）。
   - 每条加密帧使用严格单调递增 64-bit 序号 + ChaCha20-Poly1305 AEAD，任何重放或篡改必须立即断连。
2. **macOS 防过热安全保险丝**：
   - 只要本 App 启用过 `pmset -a disablesleep 1`，**切换至电池供电（`autoRevertOnBattery == true`）** 与 **App 退出（`applicationWillTerminate`）** 时必须自动恢复 `disablesleep 0`。
   - 虚拟屏（`CGVirtualDisplay`）在切换为 `.off`/`.standard`、解锁（在 `.virtualDisplayOnLock` 模式下）或退出时必须释放引用，避免残留幽灵显示器。
3. **Swift 6 并发与编译清洁**：
   - 修改 `CaffeinateCore` 后务必运行 `make test` 确保 Swift 6 并发与全部 E2EE / 环回测试通过。
   - 修改 `project.yml` 或增删文件后运行 `make generate && make build-mac && make build-ios`。

## 4. 验证命令

[工程基线](docs/ROADMAP.md) 通过 `INFOPLIST_FILE` 和 `CODE_SIGN_ENTITLEMENTS` 引用现有文件。语言资源按 `en`、`zh-Hans`、`zh-Hant` 分别存放在 SharedUI、共享包及各应用的 Resources 下。共享包使用 `Bundle.module`。

```bash
make test        # Swift Package 单元测试 + 真实 loopback TCP E2EE 集成测试
make test-mac    # 无宿主的电源、远程状态和语言资源测试
make test-relay  # 可选，Go 1.23+ 竞态检查和 Swift 与 Go 回环互通
make test-cloudflare # 可选，Node.js 本机 Worker、闹钟、休眠、Swift 互通和部署预检
make check-release # 跨进程互斥与 XPC、临时钥匙串、Release 打包、签名、三语资源和内嵌 CLI
make test-agent  # 可选，在 Aqua 会话加载并移除随机标识的临时 launchd 任务，使用模拟电源与显示器
make check-distribution APP="/path/to/Caffeinate.app"  # 只读检查导出的 Developer ID 签名包
make generate    # 通过 xcodegen 重新生成 Caffeinate.xcodeproj
make build-mac   # 编译 CaffeinateMac（arm64 macOS，ad-hoc 签名）
make build-ios   # 编译 CaffeinateiOS（iOS Simulator SDK）
make run-mac     # 启动构建出的 macOS .app
```

## 5. 后续可扩展方向（Roadmap / Backlog）

- [ ] **SMAppService 提权 Helper（可选）**：当前 `pmset -a disablesleep 1/0` 通过 `osascript` 请求管理员授权。可选特权 XPC Helper 只暴露受限的电源操作。
- [ ] **iOS Widget / Control Center 控制中心小组件**：通过 App Group 共享已配对 Mac 信息，实现锁屏/控制中心一键锁 Mac（需处理后台短连接握手）。
- [x] 登录自启已接入 `SMAppService.mainApp`，默认关闭。仍需使用签名版本验证登录项批准和撤销。
- [ ] **Tailscale / 远程唤醒（Wake-on-LAN）**：在 iOS 端记录 Mac 的以太网 MAC 地址，离线时支持发送局域网 Magic Packet。
- [ ] **自动化 UI 截图与真机实测**：配置 Apple Developer Team 后在真机 iPhone 上验证 Bonjour 发现、相机扫码与锁屏后断连重连表现。
