# Caffeinate 技术架构

Mac 默认在主应用进程内管理用户会话。用户也可以启用随包分发的 [CaffeinateService](../Apps/CaffeinateService/ServiceMain.swift)，让图形界面退出后，电源、显示器、配置、监控和远程连接继续由用户级 LaunchAgent 管理。两条路径共用同一套运行逻辑，同时只能有一方取得会话锁。[工程](../project.yml)还包含 iOS、caff 和无宿主测试，双端使用[共享包](../Packages/CaffeinateCore/Package.swift)。[Go 中继](../Services/relay/README.md)和 [Cloudflare 中继](../Services/relay-cloudflare/README.md)可分别独立部署。

相关文档包括[产品需求](PRD.md)、[交互规范](UI_DESIGN.md)和[实施与验收顺序](ROADMAP.md)。

## 1. 现状 · 调用关系

```mermaid
flowchart LR
    subgraph iOS["CaffeinateiOS (SwiftUI)"]
        UI_iOS["MacControlView / PairingView"]
        Store_iOS["RemoteStore (@Observable)"]
        Client["CaffeinateClient + CaffeinateBrowser"]
    end

    subgraph Core["CaffeinateCore · 两端各自链接"]
        Crypto["E2EE 会话与帧"]
        Models["MacPowerSnapshot / RemoteCommand / WireMessage"]
    end

    StatusUI["默认模式 · 菜单栏与完整控制台"]
    ServiceUI["独立服务模式 · ServiceInterface"]
    ServiceUI <-->|"签名校验 · XPC"| Session["ServiceSession"]
    Session <--> AppState
    subgraph Mac["Mac 会话 · 主应用或用户级服务"]
        Server["CaffeinateServer (TCP / RelayLink)"]
        AppState["AppState (@MainActor @Observable)"]
        Power["PowerAssertionManager (IOKit)"]
        VDisp["VirtualDisplayKeeper (CGVirtualDisplay)"]
        Work["WorkDisplayManager / WorkDisplayDriver"]
        Layout["WorkspaceLayouts (UserDefaults)"]
        Observations["PerformanceMonitor / AgentTaskStore / ActivityMonitor"]
        Notices["MonitorNotifications"]
        SysSleep["SystemSleepController (pmset + IOPMrootDomain)"]
        Monitor["SystemMonitor (IORegistry + IOPS + CGDisplay + Lock)"]
        Locker["ScreenLocker (SACLockScreenImmediate)"]
    end

    Agent["外部 Agent"] -->|stdio| Caff["caff CLI / MCP"]
    Caff <-->|用户私有 Unix 域套接字| AppState
    Caff <--> Config["config.jsonc"]
    Config <--> AppState
    AppState <--> Rules["AutomationPolicy"]
    UI_iOS --> Store_iOS --> Client
    Client <-->|"Bonjour 或私有地址 / TCP 加密会话"| Server
    Client <-->|"WSS"| Relay["Go 或 Cloudflare 中继"]
    Server <-->|"出站 WSS"| Relay
    Store_iOS -->|"可选订阅"| Watch["Cloudflare Watch"]
    AppState -->|"独立 HTTPS 心跳"| Watch
    Watch -->|"失联提醒"| APNs["APNs"]
    APNs --> UI_iOS
    Client -.-> Crypto
    Server -.-> Crypto
    Server -.-> Models
    Client -.-> Models
    Server <--> AppState
    StatusUI <-->|默认模式| AppState
    AppState --> Power
    AppState --> VDisp
    AppState --> Work
    AppState <--> Observations
    Observations --> Notices
    StatusUI <--> Layout
    AppState --> SysSleep
    Monitor --> AppState
    AppState --> Locker
```

---

## 2. 现状 · 模块职责

### 2.1 `CaffeinateCore`（共享 Swift Package）

- 无第三方包依赖。共享模型不引入 AppKit 或 UIKit。协议使用 Foundation、CryptoKit、Network 和 Security，局域网地址枚举还使用 [Darwin](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/LANConstants.swift)。
- 统一定义两端协议模型（`AwakeMode`、`ClamshellStrategy`、`MacPowerSnapshot`、`RemoteCommand`、`WireMessage`、`PairingPayload`）。
- 完整封装 E2EE 握手状态机（`ClientHandshakeMachine`、`ServerHandshakeMachine`）、加密记录层（`E2EERecordCipher`）、Keychain 信任存储（`TrustStore`）以及服务端与客户端。
- [FrameLink](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/FrameLink.swift) 将 Network.framework TCP 和 [URLSession WebSocket](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/RelayLink.swift) 接入同一设备会话。Mac 以配对设备 ID 和线路 ID 为索引，为同一台手机并行登记多条中继。停用、替换或重试一条线路保留其他会话，撤销信任则关闭该设备的全部连接。中继只接受已配对的指定手机，握手和应用帧一起封装加密。[Go 服务](../Services/relay/relay.go)只维护内存中的活动连接，断开时不缓存指令。[Worker](../Services/relay-cloudflare/src/index.ts)在升级前校验准入令牌。[Relay](../Services/relay-cloudflare/src/relay.ts)按自动登记的设备对或旧版准入令牌划分命名空间，使用 WebSocket 附件恢复休眠期间仍存活的连接。
- [ContactWatch](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/ContactWatch.swift) 独立访问同一服务的 HTTPS 端点。手机上的 [ContactAlerts](../Apps/CaffeinateiOS/App/ContactAlerts.swift) 管理推送令牌更新和订阅。[HeartbeatMonitor](../Apps/CaffeinateMac/System/HeartbeatMonitor.swift) 只向 Mac 已确认的订阅发送心跳。每对设备有一个独立的 [Watch](../Services/relay-cloudflare/src/watch.ts) 保存到期信息，在发送 APNs 前写入失联标记。设备状态和操作不走这条路径。
- [Mac 中继配置](../Apps/CaffeinateMac/System/RelayProfiles.swift)和 [iPhone 线路](../Apps/CaffeinateiOS/App/RemoteRoutes.swift)按设备 ID 保存有序线路列表，并核对固定公钥。双方通过已验证的直连同步独立的登记密钥与线路密钥。[中继准入](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/HostedRelayAdmission.swift)负责短期令牌的申请和缓存，签发服务不接收线路密钥。iPhone 同一时刻只向当前选中的 Mac 发送控制操作。直连监听与中继开关独立。断开会话时取消尚在排队的操作，Mac 处理命令前再次核对取消标志、服务实例和配对身份。

### 2.2 `CaffeinateMac`（macOS AppKit + SwiftUI 混合架构）

- 默认模式下，`NSStatusItem`、`NSPopover` 和右键 `NSMenu` 提供菜单栏控制。[应用代理](../Apps/CaffeinateMac/App/CaffeinateMacApp.swift)持有独立于窗口的 [SessionRuntime](../Apps/CaffeinateMac/System/SessionRuntime.swift)，由它持有 [AppState](../Apps/CaffeinateMac/App/AppState.swift) 并接收系统睡眠与唤醒事件。有待完成的管理员操作或待恢复设置时，`applicationShouldTerminate` 延迟退出，等待系统恢复。未能确认恢复时留在应用中提供重试。`applicationWillTerminate` 调用 `shutdown()` 停止计时器、网络和监控，释放资源并兜底恢复。
- 独立服务模式下，[界面代理](../Apps/CaffeinateMac/App/ServiceInterface.swift)只管理菜单栏、窗口、系统注册偏好与 XPC 客户端，连接失败时也不在界面进程中创建 AppState。
- `NSWindowController` 承载完整仪表盘（`NavigationSplitView`），并在关闭主窗口时自动隐藏 Dock 图标保持轻量常驻，打开仪表盘时临时切回 `.regular` 激活策略以便 `Cmd+Tab` 切换。

#### 系统模块

1. **`PowerAssertionManager`**：封装 IOKit `IOPMAssertionCreateWithName` / `IOPMAssertionRelease`，在开启模式下持有 `PreventUserIdleSystemSleep`，接电时另申请 `PreventSystemSleep`。仅打开常亮开关时申请 `PreventUserIdleDisplaySleep`。
2. **`VirtualDisplayKeeper`**：使用 Objective-C 协议声明所需消息。运行时按名称查找四个显示器类并核对方法类型编码，成功后才创建或销毁轻量级 `1280×720@60Hz` 虚拟屏（命名 `Caffeinate Keep-Alive`，vendor `0xCAFE`）。
   - `virtualDisplayOnLock` 以锁屏状态决定是否挂载。通过本应用主动锁屏时还会尝试预挂载。系统通知顺序与异常终止处理见下文。
   - 暴露当前虚拟屏的 `CGDirectDisplayID`，供 `SystemMonitor` 在显示列表中将其标记为 `isVirtual = true`。
3. **`SystemSleepController`** 管理系统禁休眠。
   - 读取 `IOPMrootDomain` 的 `SleepDisabled` 属性。
   - 仅完整控制台可选管理员策略。电池保护强制生效，未知供电视为不可用。偏好文件、自动化、后台服务界面和手机均不能发起新的系统级禁休眠。旧版布尔或整数标记仍按原语义恢复。
   - [SystemSleepGuard](../Apps/CaffeinateMac/System/SystemSleepGuard.swift) 为每次启用生成新的 UUID。应用先持久化标识，用独占文件记录心跳，每 2 秒续期。通过系统授权启动一次独立监护，不安装常驻特权服务。监护只执行应用内固定的操作，使用系统工具的绝对路径，不加载用户目录中的脚本，也不读取心跳文件内容。
   - 监护使用机器级互斥锁，在授权后再次检查持有进程、心跳文件的所有者和 inode、外接供电、系统原值。确认原值允许休眠后才建立本次系统恢复记录，安装退出处理，再执行 `pmset -a disablesleep 1` 并回读。原值已禁用或未知时不接管。
   - 持有者退出、撤回请求、心跳超过 12 秒、供电中断或状态不明时停止监护并恢复。恢复最多尝试 5 次，回读确认后才删除系统记录。正常停用无需再次授权。若独立监护也异常结束，应用持有的 UUID 与系统记录共同标识未完成恢复，下次启动先等待旧进程收尾，必要时重新请求恢复授权。未确认恢复前不允许重新启用。
4. **`SystemMonitor`** 汇总系统遥测。
   - **锁屏状态**：监听 `DistributedNotificationCenter` 的 `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`，并用 `CGSessionCopyCurrentDictionary()` 的 `CGSSessionScreenIsLocked` 与 `CGSSessionScreenLockedTime` 初始化与校正。
   - **合盖与系统禁休眠状态**：直接从 `IOPMrootDomain` 读取 `AppleClamshellState` 与 `SleepDisabled`。
   - **空闲时间**：直接从 `IOHIDSystem` 读取 `HIDIdleTime`（纳秒转秒）。
   - **电源与电量**：`IOPSCopyPowerSourcesInfo` + `IOPSNotificationCreateRunLoopSource` 实时捕获 AC/Battery 切换（低延迟触发电池保险丝）。
   - **显示器热插拔监测**：在重配置回调后比较物理外接屏 ID 集合。`displayDropoutCount` 每次增加被移除的屏幕数量。主动拔线也会计入，不能据此推算故障次数或精确中断时长。枚举失败时保留最近成功读取的对照集合，列表显示未知。下次成功读取时才计算差异。
5. **`ScreenLocker`**：动态查找私有符号 `SACLockScreenImmediate`。找不到时返回失败并提示手动锁屏。成功提交后仍需用会话状态确认。

6. **[PowerDiagnostics](../Apps/CaffeinateMac/System/PowerDiagnostics.swift)** 记录应用运行中观察到的状态变化、系统及屏幕睡眠和唤醒通知，并使用连续时钟标记至少 5 秒的观察空白。保留最近 256 条记录，单独累计睡眠通知和采样中断次数。导出使用独立的字段清单，不序列化原始遥测、对端记录或局域网快照。

### 2.3 `CaffeinateiOS`（iOS SwiftUI 伴侣应用）

- [RemoteStore](../Apps/CaffeinateiOS/App/RemoteStore.swift) 管理 Bonjour 发现、Keychain 配对记录和[并发选路](RELAY_PROTOCOL.md#已配对设备的并发选路)。重连时最多并发尝试 4 条线路。每个候选使用独立的 [CaffeinateClient](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/CaffeinateClient.swift)，完成握手后只能查询状态。最先取得有效 `getStatus` 回执并通过固定身份复核的连接接管，其余候选取消。只有当前会话可以控制 Mac。
- 网络类型或可用性改变时，先在现有会话上检查状态，期间保留快照和控制入口。自动模式可在原连接可用时探测更优先的直连地址，控制操作及其确认期间不切换。进入后台时停止浏览并断开所有连接，返回前台重连后须重新认证并查询状态。
- [RemoteStatus](../Apps/CaffeinateiOS/App/RemoteStatus.swift) 过滤旧快照和非目标设备的状态，断线后移除控制入口，内存中仅保留来源 Mac、上次同步时间、模式和锁屏及保活屏状态。切换设备或解除配对时清除摘要。
- **视图职责**
  - `RootView`：已连接时直达 `MacControlView` 控制面板。未连接时展示已配对 Mac 快捷连接卡片 + 局域网发现列表 + 首次扫码配对引导。
  - `MacControlView` 的「控制」「性能」「显示器」「活动记录」共用当前会话。切换标签不重连，切换 Mac 时回到「控制」。[显示器页](../Apps/CaffeinateiOS/Views/WorkDisplaySection.swift)管理 Mac 已保存的工作屏，缺少能力、快照过期或回执未知时禁用操作。
  - [性能和活动记录](../Apps/CaffeinateiOS/Views/MonitoringSection.swift)使用快照中可选的监控摘要。手机仅在内存保留当前连接最近两分钟内的最多 60 个性能样本，停止共享、停止采集或断线时清除。曲线不写入诊断日志。
  - `PairingView`：原生 `AVCaptureSession` 二维码扫描器 + 手动粘贴配对码（方便模拟器或无摄像头调试）+ 局域网 IP:Port 直连覆盖。
  - `PairedDevicesView`：查看已配对 Mac 公钥指纹、最后连接地址、线路设置和解除配对。

### 2.4 配置、自动化和本机命令

[SharedMac](../SharedMac/) 编入 Mac 主应用、独立服务、命令行工具和无宿主测试，iOS 不包含文件或本机控制接口。XcodeGen 将 [caff](../Apps/caff/Caff.swift) 复制到应用的 `Contents/MacOS/`。文件操作可以独立运行。实时命令通过用户私有的 Unix 域套接字交给同一个 AppState，所有电源操作都由当前会话持有者负责。

[配置会话](../Apps/CaffeinateMac/System/ConfigurationSession.swift) 持有最后有效文档并合并文件变动。定时请求在 UserDefaults 中单独记录截止时间和临时模式。过期与取消都重新评估当前配置和规则，定时不延长，锁屏不重发。

[规则校验](../SharedMac/Configuration/AutomationRule.swift)检查 ID、条件、动作和可能重叠的同级冲突。[AutomationPolicy](../Apps/CaffeinateMac/System/AutomationPolicy.swift)按当前快照分别选出模式、常亮和虚拟屏策略的来源。指定的条件未知时不匹配。手动选择仅覆盖当前决定该项的规则，定时只覆盖模式。AppState 先求出目标值，再由 PowerPolicy 计算电池保护等约束下的资源请求。规则不写入用户默认偏好，也不能申请管理员策略。若退出时恢复系统休眠失败，自动化和默认唤醒保持暂停，重新加载文件也不会恢复唤醒。

[MCP 服务](../Apps/caff/MCPServer.swift)由外部客户端启动，按行收发 JSON-RPC。启动和每次工具操作均检查 `interfaces.mcp`。文件工具只可修改四项电源与虚拟屏偏好。实时命令由应用再次核对配置与两个接口开关。工具不会另起电源管理进程。[配置规范](CONFIGURATION.md)列出冲突、兼容和恢复语义。

### 2.5 工作屏与自定义布局

[工作屏配置](../SharedMac/Configuration/WorkDisplayProfile.swift)以 UUID 标识，使用独立的硬件序列号。每次挂载由[工作屏管理器](../Apps/CaffeinateMac/System/WorkDisplayManager.swift)保留对应的配置快照、实例令牌和 CoreGraphics 对象。配置更新只影响下一次挂载。删除了仍在使用的配置时，运行中的实例继续可见，直到卸载或系统清理。

[显示驱动](../Apps/CaffeinateMac/System/WorkDisplayDriver.swift)与保活屏使用不同的产品编号。只有系统报告屏幕在线且厂商、产品和序列号相符后才设置排列。等待 5 秒仍未上线或收到当前实例的终止回调时，释放该实例并报告失败。旧实例的回调无法释放新屏。排列使用当前会话的 CoreGraphics 配置，只对所选工作屏发起更改。系统可能调整显示模式，实际读数与目标值分别展示。

GUI、CLI 与已认证的手机共用 AppState。工作屏集合变化时刷新运行时修订号，命令再次核对所见修订和当前屏幕集合。批量移除按整个目标集合评估风险。合盖或盖板状态未知时，只有确认有其他屏幕才允许无提示移除。仅本机界面可以确认风险或先切换为常驻保活。工作屏不计入合盖保护成功条件。诊断报告中的 `workDisplayCount` 只记录在线数量。详细规则见[配置规范](CONFIGURATION.md)与[设备协议](E2EE_PROTOCOL.md)。

[WorkspaceLayouts](../Apps/CaffeinateMac/System/WorkspaceLayouts.swift)按界面以两个带版本的用户偏好键分别存储模块顺序与宽度。编辑时操作值类型副本，点保存才写入。布局对象不持有屏幕、网络或电源资源。损坏的布局只重置对应界面。

### 2.6 监控数据与隐私边界

[性能采样器](../Apps/CaffeinateMac/System/PerformanceMonitor.swift)复用应用计时器，采集 Mach 的 CPU 和 VM 统计及活跃网络接口的累计字节数。用连续时钟计算差分，回绕、接口变化、首样或采样空白时不插值。暂停或唤醒后重建基线。

[任务存储](../Apps/CaffeinateMac/System/AgentTaskStore.swift)只接收本机同用户命令。CLI 和套接字入口都校验[报告](../SharedMac/Control/AgentTask.swift)。来源是工具填写的标签，不是经过单独认证的身份。接收方设置时间戳，按来源和 ID 保留最近一次完整报告。最多保存 64 项。过期只说明缺少更新。进度、状态和告警不会触发电源、锁屏或任务控制。

[活动记录](../Apps/CaffeinateMac/System/ActivityMonitor.swift)使用成功枚举的外屏 ID 集合，跟踪仍未返回的屏幕。从首次缺失到所有缺失 ID 恢复，视为一次连续中断。无法枚举时当前数量未知，保留原比较基准。手动接受新排列会结束跟踪，另记用户操作。该区间描述观察到的变化，无法判定扩展坞故障或实际休眠原因。诊断报告只增加次数和缺失数量，不写入原始事件或任务信息。

时间线在内存保留最近 256 条记录。告警按类型汇总，只有进入异常状态才触发可选的[本机通知](../Apps/CaffeinateMac/System/MonitorNotifications.swift)，同类通知间隔至少 60 秒。通知和手机分享均由 Mac 用户单独开启，配置文件不能代为授权。通过[现有加密会话](E2EE_PROTOCOL.md)发往手机的摘要只含聚合值和告警类型。CLI 的任务报告、监控命令与 MCP 工具分别限制，原有 MCP 工具集合保持不变。

## 3. 目标 · 由 Mac 统一判断和执行

配置描述用户意图，监控提供当前事实，运行状态报告实际效果。每次变化都用完整的新快照做一次决策。GUI、CLI 和 iPhone 负责提交请求与展示结果，不能各自持有一套会互相覆盖的断言或虚拟屏。

```mermaid
flowchart TB
    GUI["菜单栏 / Dashboard"] -->|"本机请求"| Owner
    External["外部 Agent"] --> Files["JSONC + Schema"]
    External --> Tools["CLI / MCP"]
    Files -->|"校验并加载"| Owner
    Tools -->|"本机请求"| Owner
    Phone["iPhone"] <-->|"已认证会话 · 直连或中继"| Owner
    Monitor["供电 / 锁屏 / 显示器 / 到期事件"] --> Owner
    subgraph Session["登录用户会话 · 目标"]
        Owner["策略判断与命令执行"]
        Owner --> Effects["电源断言 / 虚拟屏 / 锁屏"]
        Effects --> Observed["核对操作结果"]
        Observed --> Snapshot["状态、原因和事件"]
    end
    Owner -->|"仅限受支持的系统电源操作"| Helper["可选特权 Helper"]
    Helper --> Observed
    Snapshot --> GUI
    Snapshot --> Tools
```

当锁屏和外接屏断开几乎同时发生时，先记录最新供电、锁屏和显示器集合，再应用[配置优先级](CONFIGURATION.md)。锁屏策略只维护一块保活屏。若此时已切到电池且保护开启，就撤销合盖保护。后到的「双屏断开」事件不能把保活屏挂回去。接电时按当时状态重新判断，不能直接恢复过期的临时请求。

| 环节 | 目标约束 |
| --- | --- |
| 接收 | 区分持久配置、只读查询和临时操作。外部 Agent 使用同一批接口。远程指令必须通过[认证和授权](E2EE_PROTOCOL.md)。 |
| 决策 | 先更新系统事实，再计算期望状态。显式区分需要保持系统唤醒、阻止显示器息屏、保活屏和特权禁休眠。布局只影响展示。 |
| 执行 | 重复事件不重复申请资源。异步授权结束后重新检查当前意图、供电和退出状态，过时的成功结果也必须清理。 |
| 核对 | 分开记录已接收、操作返回和系统观察结果。保活屏记录创建结果、显示器 ID 和在线状态。系统是否因合盖而休眠由独立观测验证。 |
| 解释 | 对同一时间点，客户端展示一致的策略来源、剩余时间、暂停或失败原因。日志不得记录配对材料、私钥或完整配置内容。 |

### 资源归属与生命周期

**现状。** [会话锁](../Apps/CaffeinateMac/System/SessionLease.swift)在创建应用状态、打开钥匙串和处理定时之前取得，覆盖同一 macOS 用户启动的不同副本，禁用 CLI 时也有效。进程结束时内核释放互斥锁。文件仅记录一字节的未完成退出标记，不能由它推断电源设置归属。只有独立的系统休眠恢复标记可触发恢复。

[启动设置](../Apps/CaffeinateMac/System/StartupSettings.swift)使用 [SMAppService.mainApp](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp) 配置主应用登录项。首次启用、撤销和外部更改都从系统重新读取结果。正常登录启动时不需要创建窗口。控制台按需创建，关闭后释放。允许隐藏菜单栏图标，重开应用时回到控制台。默认模式关闭窗口不停止会话，退出主应用会结束会话。

正常退出和收到 SIGTERM 时走同一 AppKit 清理路径。[SessionTermination](../Apps/CaffeinateMac/System/SessionRuntime.swift) 把退出请求放到主运行循环执行。若直接在主队列的信号处理器内调用 `NSApp.terminate`，AppKit 等待延迟退出回执时会阻塞同一队列上的异步恢复。延迟退出期间停止执行新命令，重复退出请求共享一次异步恢复结果。若恢复失败，保持关闭模式、暂停规则，重新读取已接受的配置、接口开关与完整系统采样。恢复期间禁止新管理员策略覆盖恢复请求。唤醒时按最新供电和已到期定时一起计算资源需求。

### 可选的用户级 LaunchAgent

[注册偏好](../Apps/CaffeinateMac/System/ServiceRegistration.swift)单独使用 [SMAppService.agent(plistName:)](https://developer.apple.com/documentation/servicemanagement/smappservice/agent(plistname:))。XcodeGen 将[任务描述](../Apps/CaffeinateService/com.caffeinate.mac.session.plist)放进 `Contents/Library/LaunchAgents`，`BundleProgram` 指向 `Contents/Helpers/CaffeinateService.app` 内的可执行文件。服务限于 Aqua 会话，按 Mach 服务名 `com.caffeinate.mac.session` 请求启动，关闭了 `RunAtLoad` 和 `KeepAlive`。主应用的登录项可单独开启。

1. 用户在完整控制台启用服务。系统批准且本机已保存选择后，下次启动才选择精简界面。未启用或批准未完成时沿用单进程路径。切换不移交活动资源，先正常退出，结束当前定时。
2. [XPC 传输](../Apps/CaffeinateMac/System/SessionTransport.swift)在两端核对同一用户，并从包内预期的对端读取签名，检查标识、团队与签名有效性，以代码目录哈希约束实际连接。客户端先发送不含业务内容的探测，再检查对端用户。请求上限 8 KiB，回复上限 1 MiB。临时签名只用于本地验证。替换应用版本前先完全退出旧会话。
3. 只有打开应用或明确选择「启动服务」发送的 `attach` 请求可在空闲服务中启动 [ServiceSession](../Apps/CaffeinateMac/System/ServiceSession.swift)。服务取得会话锁并从主应用偏好域核对本机选择标识，之后才标记会话开始、打开 Keychain 和加载配置。读不到偏好域时拒绝接管。读取既有身份或配对记录失败时保留本机控制，暂停远程访问，不覆盖记录。初始 15 秒未接管会话时退出。
4. 状态、操作和退出必须匹配当前会话 ID。界面可操作模式、定时、显示器常亮、虚拟屏策略、已保存工作屏、锁屏、配置重载及系统休眠恢复。XPC 不接受任意命令、凭据或启用系统禁休眠的请求。配对、线路设置、规则编辑和高级策略保留在完整控制台。`caff` 和 MCP 复用原有私有套接字及开关，`status.owner` 报告 `application` 或 `service`。
5. [客户端](../Apps/CaffeinateMac/System/ServiceClient.swift)只轮询已有会话。断线或超时后将最后一次快照降级为只读，等待手动重连。`resume` 仅查询原注册是否有活动会话。它可能唤起空闲的 Mach 监听进程，但不会创建 AppState、恢复定时或重新申请断言。丢失回执的操作结果未知，不补发。仅关闭界面会断开 XPC，保留会话及定时。
6. 完全退出先阻止新操作，恢复失败时取消退出并保留同一服务供重试。清理完成后释放锁并发送停止应答，等发送完成再退出。客户端中途消失时服务在清理完成后自行结束。停用还需要界面进程取得会话锁并持有至取消注册完成，避免系统在资源仍被占用时停止服务。失联后主动退出或停用同样先尝试取得会话锁。拿不到锁时保留错误。取得锁后只按独立的归属标记恢复系统休眠，确认完成后清除定时并标记干净退出。系统未能确认注销时保留原选择。

**待验证。** 用实际签名和安装位置确认 launchd 按需启动、两进程偏好域、原配对记录、本机网络与通知权限、虚拟屏、锁屏、注销和快速切换用户。服务具有登录用户权限。需要管理员授权的设置仍由现有受限操作处理，单独的特权 Helper 保留为提案。强制结束进程时无法立刻恢复，需由下一次退出、停用或启动检查归属标记。

| 操作 | 目标行为 |
| --- | --- |
| 关闭主窗口、隐藏图标 | 不修改当前策略。提供可重新打开的入口 |
| 仅关闭界面 | 只有用户明确启用独立后台服务后才允许。服务继续运行，界面不得把此操作标为「退出 Caffeinate」 |
| 切换为 `.off` 或 `.standard` | 释放虚拟屏并撤销本应用启用的系统禁休眠。标准模式仍按策略持有普通断言 |
| 解锁 | 在 `.virtualDisplayOnLock` 下释放保活屏与本次挂载的工作屏。双重护盾分别核对虚拟屏与系统设置 |
| 转为电池或供电未知 | 管理员策略强制暂停，恢复本应用启用的系统禁休眠。其他策略按电池保护偏好处理，均不等待网络 |
| 完全退出、注销 | 停止接收操作，撤销定时与自动化，释放断言和虚拟屏，恢复本应用启用的系统禁休眠，检查结果并停止服务。完全退出后不因重连请求自行恢复 |

### 显示器与电源边界

- **保活屏**由策略管理。系统锁屏、菜单栏锁屏和远程锁屏都要验证。预挂载后若锁屏未发生，应按实际状态清理。意外终止后重新判断是否仍需保活，限制重试并报告失败。
- **工作虚拟屏**可按需挂载。每块屏有独立配置标识与本次挂载的运行时 ID。批量卸载工作屏只影响该组。合盖时，主动移除最后一块在线屏需告知后果。若用户选择先挂载保活屏，确认在线后才继续。该提示不得阻塞电池或退出清理。
- **系统级禁休眠**只恢复 Caffeinate 自己启用的改动。开启前先读取原值并记录待完成操作，完成后读取实际值。恢复失败或读不到结果时保留待恢复状态并报告。重启后先核对归属和未完成恢复。不能将未知状态当成已恢复，也不能覆盖其他工具原有设置。

## 4. 现状 · 已知差距与验证入口

| 现有行为 | 风险与拟验证的结果 |
| --- | --- |
| [SystemMonitor](../Apps/CaffeinateMac/System/SystemMonitor.swift) 先更新完整采样，[AppState](../Apps/CaffeinateMac/App/AppState.swift) 再按新值统一计算策略 | 系统快捷键、菜单栏和手机锁屏均需验证通知实际顺序 |
| [VirtualDisplayKeeper](../Apps/CaffeinateMac/System/VirtualDisplayKeeper.swift) 按显示器 ID 检查是否在线。忽略旧实例回调，连续失败最多尝试三次 | 在线状态无法证明 `DesktopMode` 或任务连续性。必须独立验证合盖和零实体屏 |
| [PowerAssertionManager](../Apps/CaffeinateMac/System/PowerAssertionManager.swift) 独立控制系统、显示器和接电断言 | 实测息屏后本地任务是否继续、拔电后系统断言是否释放 |
| [SystemSleepController](../Apps/CaffeinateMac/System/SystemSleepController.swift) 区分未知、开启和关闭，重新读取系统值核对变更 | 独立进程恢复已覆盖模拟故障。整机断电、监护同时被强制结束、系统拒绝恢复或第三方并发写入需要现场核对 |
| iPhone 依据新快照确认锁屏，超时或失联时标记结果未知 | 跨设备核对消息时序、权限、重连和撤销配对。参见[远程交互](UI_DESIGN.md) |
| 事件在内存中保留最近 60 条，快照携带至多 25 条 | 诊断报告可手动导出。事件流没有自动持久化。不能把诊断文档中的历史日志当成客户端自动采集结果 |

## 5. 提案 · 仓库演进

保持单仓库。下表是按需求增长的模块边界，不要求现在创建空目录。工程目标由 [project.yml](../project.yml) 生成，禁止直接编辑生成的工程文件。

| 路径 | 现状与扩展条件 |
| --- | --- |
| `Apps/` | 已有 Mac、内嵌用户服务、caff 和 iOS。特权 Helper 和移动组件可单独建 target |
| `Packages/`、`SharedUI/` | 保持核心包无 AppKit/UIKit。先用内部接口拆出策略、配置、显示、监控和传输。有独立消费者或独立测试需求后再拆包 |
| `Apps/caff/`、`SharedMac/`、[外部 Skill](../skills/caffeinate-control/SKILL.md) | 复用同一配置解析与本机命令接口。新增工具须明确可操作字段与副作用 |
| `Config/`、`Protocol/` | 后续容纳发布用 Schema、预设、协议版本和互操作样本。[当前样例](examples/config.jsonc)与[随应用分发的 Schema](examples/config.schema.json)放在文档目录中 |
| `Services/` | 已提供 [Go 服务](../Services/relay/README.md)和 [Cloudflare 服务](../Services/relay-cloudflare/README.md)。[内置线路](RELAY_PROTOCOL.md#内置服务签发与续期)支持公网转发和双端自愿开启的失联提醒。APNs 真机送达仍待实测 |
| `Tests/`、`Scripts/` | Mac 无宿主测试覆盖应用逻辑与 caff 子进程。共享包单测与环回测试保留在包内 |

优先在目标硬件上验证资源和状态时序。跨平台模块的拆分不能改变配对信任、断言清理或已有用户配置的含义。交付条件见[路线图](ROADMAP.md)。
