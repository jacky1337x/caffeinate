# Caffeinate

[![CI](https://github.com/jacky1337x/caffeinate/actions/workflows/ci.yml/badge.svg)](https://github.com/jacky1337x/caffeinate/actions/workflows/ci.yml) · [下载 Release](https://github.com/jacky1337x/caffeinate/releases/latest) · [快速开始](#快速开始) · [自托管中继](Services/README.md) · [GPL-3.0](LICENSE)

Caffeinate 是面向 Mac 工作站的原生防休眠工具。Mac 端用 AppKit 和 SwiftUI 提供菜单栏与控制台，iPhone 端通过局域网、私有网络或指定中继建立端到端加密连接，查看状态、调整防休眠模式和请求锁屏。

项目从 **MacBook 合盖接电、外接双屏在锁屏期间瞬断** 的问题出发。自动保活屏和按需挂载的工作虚拟屏由不同的管理器持有。仅有虚拟屏时能否阻止合盖休眠，仍需在目标机型和系统上验证。

## 项目文档

| 想了解的内容 | 入口 |
| --- | --- |
| 产品定位、已选方向、首版边界 | [产品需求](docs/PRD.md) |
| 当前代码、用户后台服务与资源清理 | [技术架构](docs/ARCHITECTURE.md) |
| Mini Panel、Dashboard、虚拟屏和 iPhone | [交互规范](docs/UI_DESIGN.md) |
| GUI 与外部 Agent 如何共享配置 | [配置规范](docs/CONFIGURATION.md) · [JSONC 示例](docs/examples/config.jsonc) · [示例 Schema](docs/examples/config.schema.json) |
| 设备配对、通信与可选托管 | [设备 E2EE 协议](docs/E2EE_PROTOCOL.md) · [中继协议](docs/RELAY_PROTOCOL.md) · [Go 部署](Services/relay/README.md) · [Cloudflare 部署与提醒](Services/relay-cloudflare/README.md) |
| 版本、安装与分发 | [GitHub 无签名版本](docs/RELEASES.md) · [Mac 打包、签名与公证](docs/MAC_RELEASE.md) |
| 原始故障、下一项工作、验收方法 | [合盖故障记录](docs/CLAMSHELL_DIAGNOSIS.md) · [开发路线图](docs/ROADMAP.md) · [工程约定](AGENTS.md) |

文档用 **现状、目标、提案、待验证** 区分实现进度。Mac 默认单进程运行，可选独立的用户级后台服务。应用支持 JSONC、本机命令、自动化规则、可选 MCP 接口、多块工作虚拟屏与布局编辑。可以部署 Go 中继或在自己的 Cloudflare 账号上运行 Worker，后者可选配 iPhone 失联提醒。内置中继 `caff.o.ke` 随直连配对自动开通，可按设备关闭。

---

## 为什么要做这个项目？

常规 `caffeinate -di` 只创建 `PreventUserIdleDisplaySleep` 和 `PreventUserIdleSystemSleep` 断言，**仅能阻止空闲休眠（Idle Sleep）**。

在记录的两次故障中，连接到同一扩展坞的两台外接屏先后断开。第一台断开后约 0.48 秒，系统开始为合盖休眠关闭显示器。主屏在约 0.66–0.70 秒时才发出重连信号，此时 `WindowServer` 已不能处理该事件。约 5.5 秒时，系统正式进入 `Clamshell Sleep`，后台工作中断。

详见[匿名化故障时间线](docs/CLAMSHELL_DIAGNOSIS.md)。

---

## 当前代码中的功能

**语言。** Mac 和 iPhone 分别按各自的系统首选语言列表匹配英语、简体中文和繁体中文。没有可用匹配时使用英语。界面、权限说明、连接提示和事件记录都按本机语言显示。切换语言无需重新配对。

### macOS

默认模式下，菜单栏支持快速切换模式、定时、锁屏和打开控制台。控制台的总览按实际排列绘制显示器，点按屏幕可查看详情。下方集中显示供电、上盖、锁屏、模式和定时。侧栏还可管理虚拟屏、合盖诊断、监控、自动化、设备与偏好设置。启用[独立后台服务](#登录后台运行与退出)后使用精简控制台。

| 模式 | 行为 |
| --- | --- |
| 未开启 | 释放本应用的防休眠请求 |
| 标准防休眠 | 请求阻止系统空闲休眠，接电时另申请 `PreventSystemSleep`。独立的「显示器常亮」默认关闭 |
| 合盖护盾 | 保留标准断言，并应用下列合盖策略之一 |

合盖护盾的四种策略有不同的授权与清理要求。

- **锁屏虚拟屏（默认）** 通过 `CGVirtualDisplay` 按锁屏状态挂载或释放 1280 × 720 保活屏。不同锁屏入口的时序仍需验证。
- **常驻虚拟屏** 在供电策略允许时保留虚拟屏，包括解锁期间。
- **系统禁休眠** 仅在确认外接电源且系统原先允许休眠时启用。一次管理员授权同时启动独立恢复进程，退出、断电或失去应用心跳后由该进程恢复并核对系统设置。
- **双重护盾** 同时使用锁屏虚拟屏和系统级禁休眠。

诊断信息包括合盖、供电、键鼠空闲时间、锁屏和系统禁休眠状态。应用按断开的实体外接屏台次计数。锁屏操作尝试调用 `SACLockScreenImmediate()`，符号不可用时提示手动锁屏。Mac 回报会话已锁定后才确认成功。

**排查合盖休眠。** 在控制台打开「合盖护盾与诊断」→「睡眠诊断」。这里分别显示外屏断开台次、macOS 准备睡眠通知和采样中断次数。显示器列表读取失败会显示未知。外屏断开、显示器息屏或采样中断本身都无法证明 Mac 已睡眠。

发生问题后，在退出 Caffeinate 前点击「保存报告…」。报告保留本次运行最近 256 条变化和通知，包含时间、Mac 型号、系统版本、电源和显示器状态。只有手动保存才会生成 JSON 文件。报告不包含设备名称、显示器名称、地址、设备 ID、指纹或配对凭证。如何核对时间线见[验收清单](docs/ROADMAP.md)。

### 登录、后台运行与退出

**只想登录 Mac 后自动运行，开启「登录时自动启动」即可。** 入口在控制台的「偏好设置」→「通用」→「登录与后台运行」。默认模式下，关闭窗口或隐藏菜单栏图标后，已开启的防休眠和定时继续生效，已配对的 iPhone 也能继续遥控。

**想在退出界面程序后继续防休眠，可以开启「使用独立后台服务」。** 切换后，点击菜单栏图标会直接打开精简控制台。选择「仅关闭界面」后，服务仍会维持防休眠、定时和 iPhone 连接。配对新设备、配置中继或编辑规则和布局需切回完整控制台。

两个开关默认都关闭，启用独立服务不会自动开启登录自启。若显示等待批准，点「登录项…」在系统设置中允许 Caffeinate，再回到应用确认状态。

**切换到独立服务**前，如需配对或配置中继，建议先完成这些设置。开启服务后，选择「退出 Caffeinate」并重新打开才会切换。退出会结束当前定时并断开连接，请等任务允许中断时再操作。

| 操作 | 结果 |
| --- | --- |
| 关闭窗口或隐藏菜单栏图标 | 两种模式下都保持运行。可从访达或聚焦搜索重新打开 Caffeinate |
| 仅关闭界面 | 仅独立服务模式提供。界面程序退出，菜单栏图标消失。重新打开 Caffeinate 可查看仍在运行的定时和连接 |
| 退出 Caffeinate | 两种模式下都会停止保护、结束定时、断开连接并释放虚拟屏，保留服务注册。若系统休眠设置恢复失败，取消退出、暂停策略并提供重试 |
| 停用后台服务… | 确认后停止保护、结束定时、断开连接并取消服务注册。重新打开应用即可回到完整控制台 |
| 上次异常中断后重新打开 | 检查待恢复设置，按原截止时间处理未完成定时。不会重放锁屏或重新挂载工作屏 |

精简控制台支持切换模式、定时、显示器常亮、两种虚拟屏策略、挂载已保存的工作屏和锁屏。[独立服务](Apps/CaffeinateService/ServiceMain.swift)以登录用户身份运行，没有额外管理员权限。需管理员授权的策略只能在完整控制台中选择。完整控制台的「权限与访问」列出通知授权、监听端口、中继登记、监控共享、本机接口和系统休眠恢复状态。

若界面失联，点「重新连接」只检查现有会话。未找到会话时，点「启动服务」才会重新应用已保存的设置。退出时若找不到服务，界面须先取得会话锁，才能检查待恢复的系统设置并清除定时。恢复失败会保留重试入口。

已用临时任务验证 launchd 按需启动、界面重连、正常终止和崩溃恢复。**待实机验证**的项目包括正式后台项审批、正式签名下的钥匙串访问、真实锁屏、虚拟屏、供电切换和系统休眠恢复，详见[发布验收](docs/ROADMAP.md#发布前检查)。

### 工作屏与布局

在「虚拟显示器」中选择远程桌面、竖屏阅读或演示预设，填写输出像素、HiDPI、刷新率、旋转和排列方式。点「保存」后再点「挂载」。控制台分别显示目标值与系统读数。已连接时可在更多菜单选择「仅调整本次排列」，下次挂载仍使用已保存的设置。

- 可以保存 16 份配置。实际可同时连接的数量及显示模式取决于 Mac 与系统版本。工作屏在线无法证明合盖保护有效。
- 「全部卸载」仅移除工作屏。合盖且无法确认还有其他屏幕时，远程卸载会被拒绝。此时可在 Mac 上取消操作，或在条件允许时先切换到常驻保活并核实屏幕已上线。
- 切到关闭或标准防休眠、锁屏虚拟屏策略下解锁、开启电池保护后失去外接电源、完全退出时，工作屏会释放。保存的配置仍在，重新接电和重启不会自动挂载。移除屏幕可能使窗口移动。

点击菜单栏面板右下角的编辑按钮或控制台总览的「编辑布局」，可切换日常、监控、AI 开发预设，拖动或用按钮调整模块顺序。控制台支持全宽和半宽。保存后仅影响该界面，电源模式和设备连接保持不变。

### 监控与告警

在 Mac 控制台打开「监控」→「选项」。性能采样、外部任务上报、手机摘要共享和 macOS 通知分别开启，默认都关闭。

- **性能**显示最近约两分钟的 CPU、内存估算和网络收发速率。首个样本无法计算速率，暂停采样期间的值留空。
- **外部任务**只显示工具通过 `caff tasks report` 主动提供的数据。过期的报告单独标记，等待输入时请回到原工具。开启本机命令和上报后，同一用户的进程都可读写报告。具体用法见[任务与监控命令](docs/CONFIGURATION.md)。
- **活动记录**可按来源和告警筛选。两台外屏先后断开、都断开过一段时间再恢复，会记作两台次、一次中断。主动拔屏时可确认当前排列。采样中断与系统睡眠通知分别记录。
- 告警显示在菜单栏和控制台。macOS 通知只在手动开启并授权后发送，同类通知一分钟内最多一次。任务信息及活动历史只在本次运行期间保留。

### iPhone

连接 Mac 后，iPhone 用底部标签栏切换页面，iPad 使用系统顶部标签栏。

| 页面 | 可以做什么 |
| --- | --- |
| 控制 | 查看锁屏状态和连接线路，锁屏、切换防休眠模式或定时。点线路进入连接设置，点「Mac 状态」查看供电、上盖和配对身份 |
| 性能 | 查看 CPU、已用内存和网络上下行速率。沿曲线拖动，对照同一时间的读数 |
| 显示器 | 查看在线屏幕，挂载或卸载 Mac 已保存的工作屏 |
| 活动记录 | 查看最近事件，以及 Mac 主动共享的任务数、外屏中断和告警摘要 |

在 Mac「监控」→「选项」打开「采集本机性能数据」和「与已配对设备共享监控摘要」即可同步。手机每约 2 秒接收一个样本，最多保留本次连接最近 2 分钟的数据。首次连接从新样本开始绘图，停止共享或断线会清空曲线。手机不保存离线性能历史。

**出问题时导出日志。** 在 Caffeinate 首页或 Mac 控制页点右上角的文档放大镜，打开「诊断日志」。无需连接 Mac。先看最近事件，或点「预览 JSON」核对完整内容，再选「分享日志」或「存储到“文件”」。把生成的 `Caffeinate-Diagnostics-*.json` 附在问题描述中即可。说明大致发生时间和当时点了什么，有助于定位对应的记录。

手机只在本地保留最近 7 天内最多 250 条应用事件。导出包含版本、时间、操作类型、线路类型、重连成功耗时（毫秒）和错误分类，排除设备名称、地址、配对码、密钥、推送令牌及消息正文。不会自动上传。下拉可刷新，右上角垃圾桶可清空本机日志，已经另存或分享的副本需另行管理。

- 在 Mac 上允许分享后可查看性能、任务数、外屏中断和告警摘要。任务名称、ID、进度及本地时间线不发给手机。监控数据满 15 秒降为未知，断线后移除摘要。
- 通过 Bonjour（`_caffeinate._tcp`）发现同局域网的 Mac，配对时也可指定可达的主机和端口。
- 扫描 Mac 显示的二维码或粘贴配对码，保存对端身份。每次连接重新建立加密会话。帧格式、认证和回执见[局域网协议](docs/E2EE_PROTOCOL.md)。
- 查看 Mac 的防休眠模式、锁屏状态与时长、合盖、显示器、供电和电量。可切换模式、设置定时或请求锁屏。可挂载和卸载 Mac 已保存的工作屏，15 秒未收到新状态时先刷新再操作。断线时显示最后同步时间及只读摘要，尚未确认的锁屏显示结果未知。重连或回到前台后，先取得新状态再开放控制，不自动重发操作。

---

## 目录结构

```text
Caffeinate/
├── project.yml                  # XcodeGen 工程定义
├── Makefile                     # 一键生成工程 / 编译 / 测试 / 运行
├── AGENTS.md                    # 交接与开发约定（供后续会话直接接手）
├── docs/                        # 产品、工程、协议、配置示例与验收方法
├── Packages/
│   └── CaffeinateCore/          # macOS & iOS 共享 Swift Package（模型、CryptoKit E2EE、Network.framework 传输、单元与环回集成测试）
├── Services/relay/              # Go WebSocket 中继
├── Services/relay-cloudflare/   # Cloudflare Worker、Durable Objects 与可选 APNs 提醒
├── SharedMac/                   # Mac 与 caff 共用的配置和本机通信
├── skills/caffeinate-control/   # 外部 Agent 使用说明，可通过 CLI 或 MCP 接入
├── SharedUI/
│   └── DesignTokens.swift       # macOS / iOS 共享视觉语义 token 与格式化工具
└── Apps/
    ├── caff/                    # 随 Mac 应用打包的命令行工具与 MCP 服务
    ├── CaffeinateMac/           # macOS AppKit + SwiftUI 原生应用
    ├── CaffeinateService/       # Mac 应用内嵌的可选用户级 LaunchAgent
    └── CaffeinateiOS/           # iOS SwiftUI 配套遥控应用
```

---

## 快速开始

> **构建状态**　macOS 和 iOS Simulator 的 Debug 构建、Mac 临时签名与 iPhone 设备未签名的 Release 构建均通过。XcodeGen 直接引用已有权限文件。自动化测试范围与待验证的硬件行为见[工程基线](docs/ROADMAP.md)。

### 环境要求

* Mac 端部署目标为 macOS 14+，iOS 端部署目标为 iOS 17+。私有接口需单独验证兼容性。
* 支持 Swift 6 的完整 Xcode、iOS Simulator SDK 和可从命令行调用的 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

### 持续集成

[GitHub Actions](.github/workflows/ci.yml) 在向 `main` 推送、提交拉取请求、推送版本标签和手动触发时运行。第一组任务检查共享包、Mac 逻辑、双端构建和无签名打包。第二组运行 Go 和 Cloudflare 中继测试及 Swift 回环互通。两组测试均使用只读仓库权限。CI 不使用个人证书、推送密钥或线上中继凭据，也不执行部署、公证或 TestFlight 上传。

仅推送与 [project.yml](project.yml) 一致的 `vX.Y.Z` 标签并通过两组检查后，独立发布任务才可写入 [GitHub Releases](https://github.com/jacky1337x/caffeinate/releases)。**下载的 Mac ZIP 和 iOS IPA 均无签名**，安装前请查看[校验、本机签名和版本管理说明](docs/RELEASES.md)。

### 常用命令

```bash
# 1. 运行核心 E2EE 加密与局域网环回集成测试
make test

# 运行不启动 App 的电源、诊断、远程状态与语言资源测试
make test-mac

# 用模拟状态离屏预览 Mac 界面，三语截图写入 build/Previews/Mac/
make preview-mac

# 本地 Release 包、签名、语言资源、临时钥匙串、配置与跨进程检查
make check-release

# 本地开发用 ZIP 和 SHA-256 校验文件，包含前面的 Release 检查
make package-mac

# 可选。在已登录的 Mac 桌面会话中测试临时 LaunchAgent，结束后移除
make test-agent

# 检查用 Developer ID 签名的导出包，不上传或提交公证
make check-distribution APP="/path/to/Caffeinate.app"

# 可选，需要 Go 1.23+。运行 Go 检查和 Swift 与 Go 的本机互通测试
make test-relay

# 可选，使用 Node.js 22.19+（22.x）、24.11+（24.x）或 26+
# 本机运行 Worker、推送模拟、休眠与互通测试和部署预检
make test-cloudflare

# 2. 用 XcodeGen 重新生成 Caffeinate.xcodeproj
make generate

# 3. 编译 macOS 应用（本地 ad-hoc 签名）
make build-mac

# 4. 启动刚编译的 macOS 应用
make run-mac

# 5. 编译 iOS 应用（Simulator SDK 验证编译）
make build-ios

# 6. 在临时 iPhone 模拟器中启动应用并执行界面测试
make test-ios

# 7. 在临时 iPhone 主屏切换四种图标外观，保存实际截图
make preview-ios-icons
```

### JSONC 与本机命令

Mac 应用首次启动会根据旧偏好创建 `~/.config/caffeinate/config.jsonc`。手工保存后自动校验并加载，配置错误时保留上次有效版本。控制台的「偏好设置」可定位文件、回滚和复制 `caff` 路径。文件不包含配对数据和管理员授权。系统禁休眠与双重护盾只在本次运行期间生效。

```sh
CAFF="$PWD/build/DerivedData/Build/Products/Debug/Caffeinate.app/Contents/MacOS/caff"
"$CAFF" config validate docs/examples/config.jsonc --json
# Mac 主应用或独立服务管理会话时，可查询当前实际状态
"$CAFF" explain --json
"$CAFF" displays list --json
"$CAFF" monitor --json
```

默认允许当前 macOS 用户的本地进程查询状态、定时和锁屏，可以在设置中关闭。计时到期或手动取消后，按当时命中的规则和最新偏好重算。

### 自动化和外部 Agent

在 Mac 控制台打开「自动化」，可以从「接电且锁屏时启用合盖护盾」或「电池供电时关闭防休眠」开始，也可以自定义供电、锁屏、合盖和外屏条件。每项设置独立选择优先级最高的匹配规则。「自动化」页的勾标出由该规则决定的项。用 `caff explain --json` 可核对命中规则、定时、保护措施与实际资源状态。

外部 Agent 可以加载仓库中的 [caffeinate-control Skill](skills/caffeinate-control/SKILL.md)，直接调用 `caff`。使用 MCP 客户端时，在偏好设置中开启默认关闭的 MCP，将复制出的 `caff` 路径用作启动命令，参数为 `mcp`。实时查询、定时和锁屏还需要允许本机命令并保持 Mac 主应用或独立服务运行。[配置与接入说明](docs/CONFIGURATION.md)列出了九个工具、可写字段、客户端配置和隔离测试方法。

### iPhone 模拟器测试

`make build-ios` 只编译。`make test-ios` 需要 Xcode 已安装 iOS 模拟器运行时，可先用 `xcrun simctl list runtimes available` 检查。缺少运行时时，在 Xcode 的 Settings → Components 中安装，或运行 `xcodebuild -downloadPlatform iOS`。

[模拟器脚本](scripts/test-ios.sh)默认创建临时 iPhone 15 Pro。每次测试使用独立的构建目录，结束后删除临时设备和编译缓存，保留 `build/SimulatorTests/<设备 UUID>/` 中的报告和截图。可用 `make test-ios IOS_DEVICE="iPhone SE (3rd generation)" IOS_APPEARANCE=dark` 验证小屏深色界面。

`IOS_APPEARANCE` 控制系统界面外观。要复验主屏图标，请用 `make preview-ios-icons`。[预览测试](Tests/CaffeinateiOSUITests/HomePreview.swift)在新建的 iPhone 15 Pro 主屏依次选择默认、深色、透明和色调，并调整色调和亮度。每种外观保留整屏和图标两张截图，输出到 `build/Previews/iOS/Icons/`。此流程在 iOS 27.3 验证，依赖系统主屏的菜单和控件布局。

[界面测试](Tests/CaffeinateiOSUITests/CaffeinateiOSUITests.swift)从配对页输入一次性测试码，通过本机回环 TCP 连接[模拟 Mac](Tests/CaffeinateiOSUITests/SimulatedMac.swift)。仅在 Debug 模拟器的测试启动参数生效时，应用使用内存中的临时身份和线路，跳过 Bonjour 浏览。测试服务只回报模拟状态，不会对实际 Mac 执行锁屏或电源操作。相机扫码、局域网权限、跨设备发现、钥匙串跨启动恢复与推送送达仍需另行验证。

日志测试通过系统「文件」面板将 JSON 存到临时模拟器，脚本在删除设备前逐字节比较文件与应用内预览，打开系统分享面板但不选择接收方。测试数据仅使用合成错误和临时身份。

### 真机安装 iOS 应用

**TestFlight 内部测试。** 收到测试邀请后，在 iPhone 上安装 [TestFlight](https://apps.apple.com/app/testflight/id899247664)，打开邀请并安装 Caffeinate。管理员可在 App Store Connect 的 TestFlight → iOS →「构建上传」查看处理状态。处理完成后，如果内部测试组仍显示「构建版本 (0)」，在组内[添加构建版本](https://developer.apple.com/cn/help/app-store-connect/test-a-beta-version/add-internal-testers/)，填写测试内容并确认。

**通过 Xcode 本地安装**

1. 运行 `open Caffeinate.xcodeproj` 在 Xcode 中打开工程。
2. 在 `CaffeinateiOS` → **Signing & Capabilities** 选择 Apple Developer Team，按需调整 iOS Bundle Identifier。若也为 Mac 签名，请一起配置 `CaffeinateMac` 和 `CaffeinateService`。独立服务依赖主应用的偏好设置域及双方签名校验，请保留项目中的 Mac 标识符。
3. 连接 iPhone 到 Mac，选择 `CaffeinateiOS` scheme 编译安装到手机。

**首次配对。** 将两台设备接入同一局域网。在 Mac 的完整控制台中选择 **配对 iOS 设备** → **生成配对二维码**。在 iPhone 打开 Caffeinate，允许局域网访问，扫码或粘贴配对码完成配对。测试步骤见[路线图](docs/ROADMAP.md)。

### 跨网络连接

Mac 完整控制台的「网络与中继」用于管理已配对设备的线路。自建服务请看 [GitHub 上的部署指南](https://github.com/jacky1337x/caffeinate/tree/main/Services)，服务端源码和部署工具单独存放在仓库中。使用局域网或内置中继均无需部署。

**管理多台设备。** 一部 iPhone 可以配对多台 Mac，每台 Mac 也可以配对多部 iPhone 或 iPad。手机已有多个配对时，启动后从「已配对的 Mac」选择要控制的工作站。点名称旁的设置按钮可单独配置该 Mac。设备重名时可用指纹区分。一次只控制当前选择的 Mac，失联时仅重连这一台。

**内置中继。** 从 1.0.2 起，两端只需在同一局域网配对一次。Mac 和 iPhone 会通过已认证的加密直连同步专属线路，自动向 `caff.o.ke` 领取和续期一小时有效的访问令牌。没有互联网也能完成配对。Mac 在联网后自动登记。两端无须填写令牌或再扫一次码。

- **已有配对**保持不变。两端更新后，在同一局域网打开 iPhone App 连接一次即可补齐默认线路。原有托管线路、自建中继、手动选择的连接方式和已停用线路会保留。
- **只用直连**时，可在 Mac「网络与中继」关闭「允许中继连接」。也可以单独停用某部手机的线路。iPhone「连接设置」中可以停用这条线路或只选局域网。关闭手机端线路后，若也希望停止 Mac 在服务端登记，请在 Mac 上停用对应线路。
- **多条中继并存**时，Mac 同时登记所有启用的线路。Mac 上的排序只调整显示，手机端通过每行的「…」上下移动线路，决定尝试顺序。默认新加的自托管线路优先，手动调整后以你的顺序为准。

**部署 Worker。** 从仓库进入 `Services/relay-cloudflare`，双击 `Deploy.command` 或运行 `npm run deploy`。在仓库根目录可直接用 `make deploy-worker`。只想检查构建时运行 `make deploy-worker-dry-run`。发布需要 Cloudflare Account ID 和具有相应权限的 API Token，已有 `cf` 登录时可留空令牌。输入令牌时终端不回显。确认后会发布到选定账号，可能产生费用。默认部署只转发中继，失联推送需另配 APNs。具体步骤见[部署说明](Services/relay-cloudflare/README.md)。

**可选连接方式。** 在 iPhone 上打开对应 Mac 的「连接设置」。

- 使用**私有网络**时，先确认两端可以互访。在 Mac 设置固定 TCP 端口（1024–65535），在 iPhone 填入可达的主机名或 IP 和该端口。保留 Mac 的局域网服务开关。应用不会创建 VPN 或配置端口转发。
- 使用**自托管中继**时，先部署 [Go 服务](Services/relay/README.md)或 [Cloudflare Worker](Services/relay-cloudflare/README.md)。在 Mac 为每台手机单独设置 WSS 网址和服务令牌，保存前将新生成的路由密钥私下传给对应手机。两端填写相同的三项信息，再启用 Mac 的中继开关。完成后可以单独关闭直连监听。
- iPhone 从 1.0.3 起，在**自动选择**模式下按优先级错峰连接局域网、已配置的私有地址和启用的中继。蜂窝网络下未发现附近 Mac 时，直连与首选中继同时启动。最先通过身份和状态验证的线路接管。使用中继时，内网恢复并通过验证后自动切回直连。也可以指定只走其中一条，其他设置会保留。身份或认证失败时停止尝试。网络变化时先检查已有连接，避免因重复通知丢掉已同步的状态。重连不自动补发锁屏或切换模式指令。

中继服务能观察登记与连接时间、来源、路由标识和流量大小，设备握手与业务内容由两端加密。详见[协议与使用边界](docs/RELAY_PROTOCOL.md)。

### iPhone 失联提醒

使用内置的 `caff.o.ke` 或[带提醒功能的自托管 Cloudflare 中继](Services/relay-cloudflare/README.md)，并安装有推送权限的 iPhone 版本。内置中继使用 APNs 生产环境，适用于 TestFlight。保存线路后，重新进入 iPhone 的「连接设置」，选择「开启失联提醒」。新订阅使用第一条已启用的中继线路。若该线路只提供转发，先调整顺序并保存。每对设备同时只使用一条提醒线路，重新排序不会转移已有订阅。在 24 小时内到 Mac 的「网络与中继」中为这台手机开启「发送心跳以启用失联提醒」。两个开关默认都关闭。

Mac 每分钟向同一服务发一次心跳。连续三分钟没收到心跳，服务会尝试推送一次「暂时无法联系 Mac」。收到新心跳后才会重新计时。退出应用、断网和休眠都可能导致失联，提醒无法判断任务是否继续运行。要停用提醒，请先在任一端关闭并确认取消。

---

## 休眠保护与兼容性

**电池保护。** 「系统禁休眠」和「双重护盾」强制开启电池保护，只能从 Mac 完整控制台选择。授权取消、供电未知或原设置不可读时不会启用。切回普通策略后沿用用户原有的电池偏好。仅关闭窗口不结束会话。

**恢复。** 若看到恢复未确认的提示，请在「合盖护盾与诊断」选择「恢复系统休眠」并核对实际状态。恢复进程会重试并保留未完成记录，下次启动优先恢复。设备突然断电、监护进程也被强制结束或其他工具并发修改全局设置时，仍可能需要手动确认。详见[监护机制与验证边界](docs/ARCHITECTURE.md#系统模块)。

**Mac 直发版。** 完整版面向 macOS 14 及以上的 Apple 芯片 Mac，采用 [Developer ID 直发](https://developer.apple.com/macos/distribution/)、加固运行时和公证。为保留系统级电源操作、用户级服务和本机命令，完整版未启用 App Sandbox。[GitHub 下载包](docs/RELEASES.md)独立提供无签名构建。

**系统接口。** 在「权限与访问」中可查看当前系统是否提供虚拟屏和锁屏接口。缺少虚拟屏接口或方法签名不兼容时不挂载，普通防休眠仍可使用。锁屏接口缺失时提示手动锁屏。接口可用不代表所有机型都能保持合盖运行。
