# Caffeinate 开发路线图

**提案。** 按用户能观察到的结果安排交付。M0–M5 是验证顺序，未指定日历日期或发布版本。P1–P9 对应[产品需求](PRD.md)。当前实现边界见[架构](ARCHITECTURE.md)。

## 交付顺序

| 阶段 | 范围 | 进入下一阶段要看到的证据 |
| --- | --- | --- |
| M0 · 工程基线 | 两个 App、共享包、局域网配对与状态回传 | 可从源文件生成工程，双端编译，Swift 单测与真实 TCP 环回测试通过。记录真机权限与配对结果 |
| M1 · 首个可用版本 | P1–P3，P7 的局域网部分 | 下方核心场景有结果。对未证明有效的机型，界面和文档只报告实测状态。退出和电池恢复失败可检测、可处理 |
| M2 · 外部工具与自动化 | P6，统一配置、命令、状态解释与生命周期 | GUI 与外部工具写入同一配置，修改可预览、可撤销，重启不会延长定时或重复执行指令。异常输入和电池事件通过测试 |
| M3 · 专业工作站 | P4、P5、P9，扩展 P7 的显示器管理 | 分开验证工作虚拟屏与保活屏的生命周期。布局编辑可撤销，状态模块可独立关闭，iPhone 能识别能力缺失与数据过期 |
| M4 · 私有网络与自托管 | P8，跨网直连与 Go 中继 | 首次直连配对后，关闭直连也能通过自托管服务连接。切网重新认证，未确认的锁屏不自动补发，停掉中继后局域网控制与本机策略仍可用 |
| M5 · 可选托管 | P8，第二个中继实现、心跳、通知 | 同一客户端和同一组互操作用例通过两个实现。验证超时去重、断网恢复、元数据范围及运行成本。发布自托管说明 |

## M0 工程基线

**2026-12-31 验证结果。** 使用 Xcode 27.3、Swift 6.4.4 和 XcodeGen 2.48.0。macOS arm64 和 iOS Simulator 的 Debug 构建均通过。两端未使用 App Intents，构建工具会提示跳过该项元数据提取。

| 检查 | 结果 |
| --- | --- |
| [工程生成](../project.yml) | 连续生成工程后，工程文件、两端 Info.plist 和 Mac entitlements 的校验值保持一致。两个产物都有应用图标、Bonjour、局域网说明，Mac 保留菜单栏声明，iOS 保留相机说明 |
| [语言资源](../SharedUI/Resources/) | 应用和共享包的文案均有英语、简体中文、繁体中文。独立程序加载 Mac 构建资源验证了 `en-US`、`zh-CN`、`zh-TW` 和 `zh-HK` 的语言匹配，以及仅有法语偏好时回退到英语 |
| [共享包测试](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/) | 截至 2027-01-01，共享包共 53 项。默认运行 46 项，其余按需启用本机中继或公网测试。真实 TCP 环回测试覆盖内置线路同步、旧版兼容、配对、立即重连、回执中断后无重发、撤销配对、工作屏控制和监控摘要开关。命令使用模拟 Mac 状态 |
| [无宿主测试](../Tests/CaffeinateMacTests/) | 截至 2027-01-01，256 项通过（含主动启用的公网切换测试）。覆盖配对和局域网发现去重、多设备和多条中继、双屏断开、供电与退出、虚拟屏、授权延迟、离线摘要、诊断报告、多语言资源以及 [iPhone 日志](../Tests/CaffeinateMacTests/PhoneDiagnosticsTests.swift)的保留期限、清空、隐私和错误分类 |
| [iOS 界面测试](../Tests/CaffeinateiOSUITests/CaffeinateiOSUITests.swift) | iOS 27.3 的 iPhone 15 Pro 浅色和 iPhone SE（第 3 代）深色模拟器各运行七项 XCUITest。覆盖四页导航、性能实时推送与停止共享、多工作站配对与切换、中继排序、内置线路自动开通与停用、三种语言、配对输入、相机不可用、加密回环配对、定时、模拟锁屏、回前台不重复指令、断线只读摘要和日志导出。仅 Debug 模拟器在测试标记生效时使用临时身份并跳过 Bonjour 浏览。 |
| [日志导出](../scripts/test-ios.sh) | 在临时模拟器制造配对错误，重启后核对原因分类及敏感输入是否已排除，保存到系统「文件」，打开分享面板并验证清空。删除模拟器前逐字节比较保存的 JSON 和应用内预览。 |
| [主屏图标](../Tests/CaffeinateiOSUITests/HomePreview.swift) | 在独立的 iPhone 15 Pro 模拟器切换默认、深色、透明和色调外观。每种外观保存主屏与图标截图。 |

## M1 当前进展

已接入独立常亮开关、按同一份遥测作决策、挂载后核实在线状态、有限重试、授权期间拔电或退出后的补偿恢复，以及按新快照确认远程锁屏。逻辑测试不触发系统锁屏、创建真实显示器或执行管理员命令。

**自动回放。** [双屏与诊断测试](../Tests/CaffeinateMacTests/PowerDiagnosticsTests.swift) 在锁屏策略与常驻策略下依次移除两台实体外屏，再逐台恢复。保活屏只创建一次。分别模拟先断电、先断屏和同时断开，检查电池保护、仅限接电的断言与重新接电后的状态。另有[恢复测试](../Tests/CaffeinateMacTests/SleepRecoveryTests.swift)覆盖授权晚到、取消补偿、外部工具改动和未完成恢复。

**实机只读检查。** 2026-12-31 在合盖接电的 Mac 上用生产监控器连续读取两次，均检测到两台外屏，未新增断开计数。此时 `SleepDisabled` 为关闭。使用模拟状态离屏渲染了三种语言的菜单栏面板和诊断区。未触发真实锁屏、断电、虚拟屏挂载、系统设置变更或网络配对。

**下一步。** 在受控设备上按 T1、T2、T5–T9 分别记录系统事件与硬件结果，再单独验证 T3、T4 的合盖行为。[模拟器界面测试](../README.md#iphone-模拟器测试)和真机验收分别记录。

### M1 验收清单

下表的真机验收均待执行。使用模拟器验证界面，用 Mac 真机记录电源和显示器行为。以下电池测试均开启自动恢复。操作会影响本机时，在可恢复的受控环境里单独验证，保留本地操作入口。

| 编号 | 场景 | 通过条件 |
| --- | --- | --- |
| T1 | 接电，分别使用系统快捷键、菜单栏和已配对 iPhone 锁屏，再解锁 | 锁屏策略只挂载一块保活屏。系统回报锁屏后才显示已锁屏。解锁后释放，重复通知无额外创建。锁屏失败时撤回不再需要的预挂载 |
| T2 | 分别选择允许息屏、保持常亮，运行同一个有进度记录的本地任务 | 单独切换显示器断言不改变系统唤醒请求。允许息屏时不主动保持亮屏，记录实际屏幕和任务状态 |
| T3 | 合盖、锁屏、保持外接供电，模拟两台外屏先后掉线和重连 | 单独记录物理屏、保活屏、系统休眠原因和任务连续性。外屏断开不是卸载保活屏的条件。不能仅凭挂载成功判通过 |
| T4 | 接电且常驻保活，逐步移除实体外屏，随后恢复 | 单独验证零实体屏时能否保持唤醒、远程查询及重新接屏。与 T3 分开出结论，记录机型和系统限制 |
| T5 | 锁屏时同时失去外屏与外接电源，交换两种事件的到达顺序，再接电 | 安全策略优先，保活屏释放，撤销仅限 AC 的请求，其他断言与目标策略一致。本应用启用的禁休眠恢复为 0。重新接电时按最新锁屏状态重算 |
| T6 | 依次验证标准、关闭、到期、关闭窗口、完全退出和异常终止 | 关闭窗口保留服务。标准及关闭模式清除虚拟屏。完全退出释放断言、屏幕和服务，恢复本应用改动。异常终止后可识别残留并处理 |
| T7 | 模拟原有禁休眠、授权取消、读取失败和授权期间拔电或退出 | 不覆盖其他工具原有设置。迟到的授权结果不能留在禁休眠状态。若未确认恢复，记录异常并提供可操作提示 |
| T8 | 模拟虚拟屏创建失败、意外终止和旧实例迟到的终止通知 | 不误报已挂载。仍需要时有限重试。旧通知不释放新实例。失败后不静默启用系统级禁休眠 |
| T9 | 真机扫码配对、返回前台、远程锁屏时断开、重连、撤销配对 | 区分已发送、已确认和结果未知。重连先读状态，不自动重放。断线显示最后同步时间。撤销后旧连接不能继续控制 |

**诊断报告。** 在 Mac 控制台的「合盖护盾与诊断」中点击「保存报告…」。内存记录随进程退出清空。报告中的 `timestamp` 为 Unix 毫秒，`elapsedMilliseconds` 表示从首条记录开始的连续时钟偏移，`omittedEntries` 为超出容量而移除的条数。屏幕数量缺失表示枚举失败，值为零才表示成功读到零台。系统准备睡眠、系统唤醒、显示器息屏和亮屏分别记录。采样中断至少 5 秒时另记 `observationGapMilliseconds`，它也可能来自主线程繁忙。报告无法单独证明休眠原因、睡眠持续时长或外部任务连续性。

**T3/T4 记录方式。** 对照[历史故障](CLAMSHELL_DIAGNOSIS.md)分别记录标准模式、仅虚拟屏策略的结果。检查系统级禁休眠是否原本已启用，避免把其他策略的效果归给虚拟屏。尽量将显示链路断开与供电、网络变化分离。单独保存系统电源事件和本地任务时间戳，远程失联本身无法证明睡眠。未能重现时写「未复现」，附观察时长和尝试次数。

```text
用例 / 日期 / 代码版本 / 尝试次数与观察时长
机型与系统版本 / 扩展坞与固件 / 屏幕连接方式 / 供电与网络路径
初始模式与断言 / SleepDisabled 初值和归属 / 触发动作和时间
各屏上下线时间 / 锁屏、供电与实际休眠记录 / 本地任务进度 / 远程状态
清理后断言、虚拟屏和 SleepDisabled / 结果 / 脱敏证据位置
```

## M2 当前进展

已接入单文件 JSONC、版本校验、迁移、热加载、修改预览、回滚和应用内打包的 caff。运行时命令由主应用或内嵌用户级服务执行。命令列表见[配置规范](CONFIGURATION.md)。

[集成测试](../Tests/CaffeinateMacTests/ConfigurationIntegrationTests.swift)在临时目录中运行真实 caff 可执行文件，以模拟的电源、显示器和锁屏执行器验证状态与临时操作。覆盖原地写入、替换文件、损坏输入、旧版本写入冲突、替换备份、跨重启截止时间、回滚时电池保护和 CLI 停用。文件持久化成功与实际系统行为分别验收。

**2027-01-01 追加验证。** 已接入可视化规则、两个预设、逐项优先级、默认关闭的 stdio MCP 和[外部 Skill](../skills/caffeinate-control/SKILL.md)。[规则测试](../Tests/CaffeinateMacTests/AutomationPolicyTests.swift)覆盖手动覆盖、定时结束与取消、供电变化、未知读数、禁用与回滚、管理员策略和退出恢复失败。三个语言版本的自动化和设置页面均使用模拟数据离屏渲染。

[MCP 子进程测试](../Tests/CaffeinateMacTests/MCPServerTests.swift)覆盖初始化、消息边界、九个工具、写入限制、实时解释和撤销接口。另用 TypeScript MCP SDK 1.32.1 连接应用内的 caff，在临时目录验证工具发现、预览、提交、旧修订拒绝和回读。外部 Skill 已通过格式检查和单独试用。独立 JSON Schema 2020-12 校验器和 caff 对 8 个有效样例、23 个无效样例给出相同结果。caff 另行拒绝重复规则 ID 和同级冲突。真实锁屏与供电行为仍需按上方清单验证。

## M3 当前进展

**2027-01-01。** Mac 端已接入多个工作虚拟屏、排列图、预设与本次会话的排列操作。Mini Panel 和总览分别支持布局预设和自行编辑。已配对的 iPhone 可以发出单屏挂载与卸载请求。配置及本机命令见[接入说明](CONFIGURATION.md)，手机控制见[协议说明](E2EE_PROTOCOL.md)。

| 验证 | 结果 |
| --- | --- |
| [工作屏生命周期](../Tests/CaffeinateMacTests/WorkDisplayTests.swift) | 模拟两块工作屏与一块保活屏并存。验证离线、超时、重试、迟到回调、保活接替失败、批量释放、实时排列拒绝、旧修订、配置移除和安全清理 |
| [配置](../Tests/CaffeinateMacTests/WorkDisplayConfigurationTests.swift)和[显示器排列](../Tests/CaffeinateMacTests/WorkDisplayDriverTests.swift) | 验证旧版 v1 兼容、引号和注释、工作屏与规则独立编辑、重复 ID、分辨率和序列号限制、错位桌面的边缘计算 |
| [iPhone 状态](../Tests/CaffeinateMacTests/RemoteWorkDisplayTests.swift)和[环回传输](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/LANIntegrationTests.swift) | 验证能力缺失、过期、失联、刷新、切换设备、旧修订拒绝及挂载卸载回执。传输使用真实本机 TCP，目标屏幕使用模拟状态 |
| [布局](../Tests/CaffeinateMacTests/WorkspaceLayoutsTests.swift) | 检查三个预设、窄窗口、隐藏设备模块、取消和保存，不改变电源断言、计时、保活屏、配对和连接 |
| 构建与界面 | macOS 和 iOS Simulator SDK 构建通过。编译器提取 561 项应用与工具文案、91 项共享包文案，三种语言键集合一致。在模拟硬件下离屏查看工作屏、设置编辑器、面板和宽窄总览。打包后的 caff 在隔离环境中完成工作屏查询、卸载、旧修订拒绝、再次挂载 |

**M3 监控与任务验收。** 本机性能计数器已进行两轮只读采样。测试时未读取进程、任务目录或网络内容。Mac 三种语言下离屏渲染了性能图表、任务、时间线、面板与选项，预览使用模拟数据。测试使用临时配置和模拟通知发送端，未请求系统授权。

| 验证 | 结果 |
| --- | --- |
| [采样](../Tests/CaffeinateMacTests/PerformanceMonitorTests.swift) | 首样、计数回绕、零流量、接口变化、损坏记录、睡眠空白、内存口径、容量与重置 |
| [外部报告](../Tests/CaffeinateMacTests/AgentTaskStoreTests.swift)和[CLI](../Tests/CaffeinateMacTests/MonitoringCLITests.swift) | 参数及 IPC 校验、来源隔离、到期与恢复、禁用和重启清空、任务内容不进入普通状态输出。打包 caff 也已在隔离应用中完成上报、列表、摘要与移除 |
| [告警与时间线](../Tests/CaffeinateMacTests/ActivityMonitorTests.swift) | 双屏重叠掉线、不同 ID 替代、未知枚举、主动确认、任务进度跨事件、告警去重与权限拒绝 |
| [共享边界](../Tests/CaffeinateMacTests/MonitoringPrivacyTests.swift)和[手机状态](../Tests/CaffeinateMacTests/RemoteMonitoringTests.swift) | 默认不分享、开启后仅传统计、取消分享、过期降级、断线和前台刷新。真实本机 TCP 环回验证摘要增删 |

**真机验收待执行。** 没有改动真实显示器、锁屏或电源策略。除 M1 的 T1–T9 外还需核对以下场景。

1. 逐台挂载工作屏。对照系统设置记录各屏实际像素、逻辑桌面、刷新率、旋转和镜像源。验证左右上下排列、最大可用屏数、同时使用保活屏、意外断开和重新挂载。
2. 在可恢复的受控环境中合盖并仅留一块工作屏。检查手机拒绝操作、本机取消和常驻保活接替。断电或退出时安全清理无需等待确认。重新接电后检查工作屏没有自动重建。
3. 用真机 iPhone 验证新旧版本、前后台和中断重连。分别用键鼠与辅助功能检查布局拖放、按钮排序、取消及宽窄屏重排。另用用户实际选用的工具验证上报，在真机核对授权通知到达、睡眠期间数据空白与手机摘要失效。

## M4 私有网络与自托管

已实现固定直连端口、逐台 Mac 的线路选择、双端 Keychain 配置和[自托管 Go 中继](../Services/relay/README.md)。首次配对走直连。默认使用局域网，内置中继随配对自动开通，私有地址和自托管中继需先配置。服务地址与凭据不写入 JSONC。连接失败时仅尝试用户允许的线路，认证失败时停止自动尝试。协议和可见元数据见[中继协议](RELAY_PROTOCOL.md)。

| 检查 | 本机验证结果 |
| --- | --- |
| [线路选择](../Tests/CaffeinateMacTests/RemoteRouteTests.swift) | 自动顺序、地址去重、单选时保留其他设置、拒绝身份变化和错误配置、更换地址必须重填凭据 |
| [iPhone 连接状态](../Tests/CaffeinateMacTests/RemoteStoreTests.swift) | 在 Mac 上运行 iPhone 的连接逻辑。旧端口失效时转到指定地址，认证被拒时停止。等本次状态回执到达后才开放控制，进入后台断开并清除实时状态 |
| [Mac 线路](../Tests/CaffeinateMacTests/RelayProfileTests.swift)与[配置加载](../Tests/CaffeinateMacTests/ConfigurationIntegrationTests.swift) | 凭据绑定和撤销、端口校验、CLI 预览与热加载、回滚、启用中继不同时启用 TCP 或更改电源策略 |
| [封装与传输](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/RelayLinkTests.swift) | 生产配置仅接受 WSS，封装包括握手，按方向和通道验证序号与帧边界 |
| [Go 服务](../Services/relay/relay_test.go) | 8 项测试、竞态检查和 go vet 通过。另用本机临时证书验证独立服务的 TLS WebSocket 握手，以及 Swift 客户端拒绝不受系统信任的证书 |
| [Swift 与 Go 互通](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/LANIntegrationTests.swift) | 四项本机跨进程测试通过。覆盖同一手机并行登记两条线路、两台手机、独立停用直连、撤销配对、中继重启与重新认证。已执行但丢失回执的模拟锁屏未重发，停用线路时仍在排队的模拟锁屏未执行 |

**多设备和多中继。** 两端均支持按配对分别配置多条线路，兼容旧版单条记录。已用临时身份验证同名 Mac 互不串用、两部手机各自保存线路、顺序和启用状态独立、失联提醒不随排序迁移，以及首选中继不可用时连接 `caff.o.ke`、局域网恢复时返回直连、直连断开后重新经托管中继读回状态。切换过程中只主动读取状态。

**重连回归。** 对已固定身份的多个真实 TCP 候选分别挂起状态回执，验证先到的有效回复接手，后到的回复不能改变当前状态或最近地址。切换设备、断开、后台、错误身份和重复网络通知均有覆盖。设置 `TEST_RUNNER_CAFFEINATE_TEST_PUBLIC_ISSUE=1 make test-mac` 还会让局域网状态读取持续等待，同时使用临时设备连接公网中继。测试在本机模拟蜂窝路径，不代表真机 5G 时延。

**待真机验证。** Swift 与 Go 的跨进程测试使用专用的本机回环 WS 和模拟 Mac 状态。另需在 iPhone 和 Mac 上配置设备信任的 WSS 证书，经实际私有网络、Wi-Fi 和蜂窝网依次验证自动与指定线路、后台恢复、证书与令牌更新、中继停机后恢复直连。单独检查 Mac 状态、任务进度和命令执行次数。

## M5 可选 Cloudflare 中继与失联提醒

本地已完成 [Worker 和部署说明](../Services/relay-cloudflare/README.md)。内置中继随配对自动开通，可逐台停用。可独立运行 Go 版或无推送密钥的 Worker。带提醒的 Worker 需要 Apple 推送配置。构建 6 起，内置的 `caff.o.ke` 按设备对自动签发一小时有效的令牌。已用临时身份通过回环 TCP 配对，关闭直连后分别通过自动签发和旧版令牌连接公网中继并读回模拟状态。运行 `TEST_RUNNER_CAFFEINATE_TEST_PUBLIC_ISSUE=1 make test-mac` 可复验双端应用的自动开通、切换与撤销。构建 4 起，两端可在内置线路上主动启用失联提醒。服务端通过 `hosted-alerts` 配置 APNs 生产环境，无需重新配对。

Mac 的「网络与中继」管理手机线路并链接到仓库内的[自托管指南](../Services/README.md)。客户端不打包部署源码。Release 检查会阻止中继源码归档和部署工具进入应用，并检查三个可执行文件的调试符号已分离。[Worker 部署入口](../Services/relay-cloudflare/scripts/deploy.mjs)支持终端交互或 CI，发布前先执行本地预检。[部署流程测试](../Services/relay-cloudflare/test/deploy.test.mjs)使用模拟命令，未发布线上服务。

| 检查 | 已验证的结果 |
| --- | --- |
| [同组互通](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/LANIntegrationTests.swift) | Go 和本机 workerd 均通过四项测试，包括同一部手机同时登记两条线路、单独替换和撤销全部线路。另测 HTTPS 协议的回环版本，覆盖订阅、逐台隔离、首次心跳、推送令牌刷新和取消后迟到消息 |
| [对象休眠](../Services/relay-cloudflare/scripts/hibernate.mjs) | 在等待加入、已连接的两个方向分别强制休眠，恢复后沿用原 socket。显式关闭同一实例后两端均断开 |
| [超时](../Services/relay-cloudflare/test/watch.worker.test.ts)和[推送](../Services/relay-cloudflare/test/apns.test.ts) | 用本机实际闹钟处理逻辑、模拟时刻和推送响应，检查重复触发、心跳恢复后再次失联、服务令牌轮换、无订阅、失效令牌和到期清理 |
| [Mac 心跳](../Tests/CaffeinateMacTests/HeartbeatMonitorTests.swift)和[iPhone 订阅](../Tests/CaffeinateMacTests/ContactAlertsTests.swift) | 默认关闭、授权被拒、延迟回调、线路切换、离线停止、令牌刷新和重启后仅恢复原订阅 |
| 构建 | 已完成自托管、内置中继及各自提醒模式的 cf 本地部署预检。运行 `make test-cloudflare` 复验，不发布线上版本 |

**待实测。** 核对推送签名环境与网关，分别在前台、后台及锁屏手机上测试。中断网络超过三分钟，记录每次失联的提醒次数，再恢复网络、确认心跳并再次中断。对照关闭提醒、切换线路、离线撤销和退出 Mac 应用的结果。检查日志和实际账单，核对[用量估算](../Services/relay-cloudflare/README.md#估算用量)。网络失联本身不能证明睡眠或任务失败。

## 发布前检查

**2027-01-01 本地结果。** Mac 默认由主应用管理会话，现已打包可选的用户级 LaunchAgent。特权 Helper 仍为提案。临时 launchd 任务使用随机标识，检查后移除。没有注册正式后台项，也没有修改登录项、通知权限、锁屏或系统电源策略。

| 检查 | 验证结果 |
| --- | --- |
| [XPC 传输](../Tests/CaffeinateMacTests/SessionTransportTests.swift) | 匿名端点验证双向签名要求、拒绝错误身份、超时、消息上限、连接中断与退出回执 |
| [跨进程 XPC](../scripts/check-session-transport.sh) | 临时签名应用启动两个私有 XPC 进程。确认第一个模拟界面已退出，重新发现相同 PID 的服务，检查连续计数、随机偏好域双向读写和停止应答。仅测试进程通过独立连接确认应答已送达，再检查服务退出。未注册正式 LaunchAgent |
| [服务与精简控制台](../Tests/CaffeinateMacTests/ServiceSessionTests.swift) | 使用临时配置、内存配对记录、模拟电源和显示器。界面断开后定时与 caff 继续运行，转电池释放虚拟屏。通过本机 TCP 加密回环连接模拟手机，切换模式、请求锁屏、确认状态并重新连接界面。退出恢复失败时禁止取消注册。另验证过期请求、关闭 CLI、钥匙串数据损坏与回执丢失 |
| [临时 LaunchAgent](../scripts/check-launch-agent.sh) | `make test-agent` 在当前 Aqua 会话按需启动独立签名的测试进程。复用正式 AppKit 服务宿主、XPC、配置和会话逻辑，使用模拟电源、显示器及锁屏，固定临时配置和内存身份。核对 UI 进程退出后同一 PID 和定时截止时间、随包 CLI、SIGTERM 正常退出、强制中断后恢复原定时、只读重连与空闲退出。由 launchctl 加载临时描述，未经过 SMAppService 审批 |
| [身份与配对存储](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/TrustStoreTests.swift) | 记录不可读或消失时禁止覆盖，保存失败不确认新配对，撤销写入失败时立即阻止原设备并可跨进程重试。[独立钥匙串](../Tests/SessionTrustProbe/Probe.swift)验证同一临时签名程序的两个进程读回相同身份和配对，仅操作临时文件钥匙串 |
| [发布包预检](../scripts/check-service-bundle.sh) | 检查包相对路径、版本、架构、Mach 服务、签名、资源一致性。Release 还核对三个组件的授权白名单、签名类型、架构和实际最低系统版本，要求加固运行时并拒绝调试授权、私有虚拟屏类强链接和锁屏框架直接依赖。`make check-distribution APP="/path/to/Caffeinate.app"` 另查 Developer ID Application 与安全时间戳。临时签名包不能通过此项。预检不提交公证，也不验证 Gatekeeper 放行 |
| [会话生命周期](../Tests/CaffeinateMacTests/SessionRuntimeTests.swift) | 多次启动或退出请求只处理一次。模拟退出恢复失败期间拔电和修改配置，恢复后应用最新读数和接口开关。按唤醒时的供电处理已过期定时，避免短暂误挂屏幕 |
| [进程互斥](../Tests/SessionLeaseProbe/main.swift) | 在临时目录由子进程独占会话。第二份无法接管。终止测试子进程后可重新取得锁并识别中断，正常结束后再次启动不误报 |
| [登录与图标](../Tests/CaffeinateMacTests/StartupSettingsTests.swift)和[通知](../Tests/CaffeinateMacTests/MonitorNotificationsTests.swift) | 注入系统状态，覆盖待批准、拒绝、外部更改、请求乱序、关闭与退出期间的迟到授权。用模拟数据检查英、简中、繁中浅深色设置页 |
| [系统休眠恢复](../Tests/CaffeinateMacTests/SleepRecoveryTests.swift) | 兼容旧布尔标记，处理跨重启待确认写入、授权撤销、恢复期间重新接电和同步退出兜底。[监护测试](../Tests/CaffeinateMacTests/SystemSleepGuardTests.swift) 仅执行替换过的测试副本，检查异常退出、心跳、供电和恢复重试。错误不回显原始管理员脚本输出 |
| [手机读数](../Tests/CaffeinateMacTests/RemoteObservationTests.swift) | 兼容旧版快照。锁屏、上盖或电源读数不明时显示未知，不以未知锁屏状态确认请求 |
| [Mac 界面](UI_DESIGN.md#mac-界面复验) | `make preview-mac` 用隔离配置生成英语、简体中文和繁体中文截图。检查浅深色、八个侧栏页面、最小窗口、面板尺寸、工具栏、断线和未知读数 |
| [本地归档](MAC_RELEASE.md) | `make package-mac` 生成临时签名 ZIP 及校验文件，重新解压核对程序、内嵌服务与 CLI。使用 `make test-packaging` 复验离线打包与公证状态处理 |
| [Release 检查](../scripts/check-release.sh) | `make check-release` 通过。Mac arm64 临时签名和 iPhoneOS arm64 未签名产物已构建。已核对 Bonjour、隐私声明、APNs 权限输入、Mac 签名、内嵌服务与启动描述、caff、Schema 和三种语言资源。临时配置初始化、校验与预览未改用户配置 |

**分发验证。** Mac 1.0.0 的第 4 次构建已完成 [Developer ID 签名、Apple 公证和票据装订](MAC_RELEASE.md)，最终归档解压后通过 Gatekeeper 检查。iOS 内部测试构建 4 的分发签名已验证。上传前须检查导出 IPA 中应用的实际签名含有 `aps-environment = production`，仅核对工程设置或描述文件无法发现导出时遗漏的权限。

**2027-01-02 登录项回归。** 在 macOS 27.3.1 上，使用随机标识的临时应用和实际的 `StartupSettings` 验证了首次查询返回 `notFound`、注册后返回 `enabled`、取消后返回 `notRegistered`。未修改正式应用的登录项。另有测试覆盖等待批准、失败后重试和独立后台服务不可用时的登录开关。

**仍需实机验收。** 使用实际签名和安装位置，检查私有接口兼容性、登录项批准、系统侧撤销、重新登录、隐藏图标后从访达重开、通知送达、快速切换用户与注销。按 T1–T9 记录虚拟屏、断电和授权恢复。模拟持有者退出、心跳超时、租约撤回、授权迟到、恢复失败和中断后重试均已覆盖。管理员授权面板与实际系统设置的联动仍需在受控设备实测。外部工具同时写入全局设置时无法仅凭读数判定归属。

### 用户级服务实机验收

1. 完整控制台配对 iPhone，再启用独立后台服务。测试批准、拒绝和系统撤销。核对当前会话不中断、下次启动按系统状态选择模式。分别测试开启和关闭登录自启。
2. 确认 `caff status --json` 的 `status.owner` 为 `service`。检查已有配对身份、局域网权限、通知送达和定时截止时间。选择「仅关闭界面」后确认主应用进程已退出，服务进程仍在。用 iPhone 直连与中继分别读取状态，再用 caff 改变定时，重开应用核对一致性。
3. 界面关闭时按 T1–T9 核对真实锁屏、保活屏、工作屏、供电和系统休眠设置恢复。另测注销、切换用户、后台项被禁用、异常终止及升级。保留未知或未确认的结果。
4. 完全退出后核对服务停止、定时已清除、系统设置已恢复，旧连接和本机命令均不能重启保护。拒绝恢复授权时应保留错误与重试入口。停用服务并重开后 `owner` 应为 `application`。

## 后续阶段的依赖关系

- **M2** 后续处理多文件迁移，并完成上方用户级服务实机验收。需要系统级禁休眠时先解决归属和恢复，提权助手为可选方案。
- **M3** 按[交互规范](UI_DESIGN.md)验收日常、监控、AI 开发布局。测试隐藏设备模块后连接仍在，切换布局不改变电源策略。工作屏需要独立标识，分别记录 HiDPI、刷新率、镜像和多屏能力。核对监控读数、任务报告与工具实际状态。
- **M4–M5** 先保证[现有协议](E2EE_PROTOCOL.md)的身份校验与链路切换语义，再执行[中继互操作验收](RELAY_PROTOCOL.md)。自托管必须可独立运行。可选托管服务关闭时，不得继续发送心跳或静默切换其他服务商。

**待验证的扩展。** Widget、控制中心、Live Activities、快捷指令、远程唤醒、Apple Watch、自动化脚本等按平台可行性和用户需求单独排期。开源许可见 [LICENSE](../LICENSE)。正式发行前还需确认第三方依赖、签名分发及私有 API 兼容范围。

## 开发检查

按[项目约定](../AGENTS.md)从项目根目录执行。以下命令不启动正式桌面应用。独立的 `make test-agent` 需要已登录的普通用户会话，使用临时进程与临时偏好域。

```sh
make test
make test-mac
make test-ios  # 需要已安装的 iOS 模拟器运行时，结束时删除临时设备
make preview-ios-icons  # 在临时模拟器上截取四种主屏图标外观
make preview-mac  # 需要 Aqua 会话，使用模拟数据
make test-packaging  # 离线归档与公证流程测试
make check-hardware  # 先运行 make build-mac，仅读取状态，输出 JSON
make check-release  # 使用本机构建工具，无需分发签名或付费账号
make test-agent  # 可选，使用真实 launchd 启停当前测试任务
make test-relay  # 需要 Go 1.23+，运行本机互通和竞态检查
make test-cloudflare  # 可选，需 Node.js 和 npm，不使用线上账号
make deploy-worker-dry-run  # 只预检 Cloudflare Worker，不发布
make generate && make build-mac && make build-ios
```

修改文档时核对内部链接、配置样例与 Schema、术语和版本边界。完成新能力后，同一变更内更新对应规范的「现状」与未通过项目，并在变更说明中附上验证结果。禁止将真实配对码、密钥、设备标识或未脱敏日志作为测试材料提交。
