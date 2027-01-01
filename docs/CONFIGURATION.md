# 配置与外部 Agent 接口

Mac 控制台、[caff](../Apps/caff/Caff.swift) 和 [MCP 工具](../Apps/caff/MCPServer.swift) 共同使用本机的一份 JSONC 配置。Caffeinate 会话默认由 Mac 主应用管理，也可由[独立后台服务](../Apps/CaffeinateMac/System/ServiceSession.swift)管理。同一用户只有一个进程加载规则、控制电源、管理连接并响应实时命令。外部 Agent 退出后规则继续生效。

外部 Agent 可加载仓库中的 [caffeinate-control Skill](../skills/caffeinate-control/SKILL.md)。应用不内置聊天、模型或 Agent 审批页面。没有外部 Agent 时，用户仍可从完整控制台管理本地策略。

## 运行方式

[独立服务注册](../Apps/CaffeinateMac/System/ServiceRegistration.swift)与登录自启由用户分别选择，默认都关闭。JSONC、CLI 和 MCP 不能注册或启动后台服务。首次切换需在完整控制台手动启用，按系统提示批准后退出并重开应用。这次退出会结束定时。如需通过图形界面配对、设置中继、编辑规则和工作屏配置，请[切回完整控制台](UI_DESIGN.md#独立后台服务)。

服务模式下，[精简界面](../Apps/CaffeinateMac/System/ServiceClient.swift)通过 XPC 获取状态并提交操作。关闭 CLI 不影响该连接。选择「仅关闭界面」后，服务继续执行规则、热加载配置并响应已开启的本机命令。选择「退出 Caffeinate」会结束会话，之后文件操作仍可用。服务使用登录用户的权限，不能通过 XPC 选择系统禁休眠或双重护盾。

## 快速验证

在仓库根目录执行。下面的命令只检查打包结果和项目示例，不会开启保活或修改个人配置。

```sh
make build-mac
CAFF="$PWD/build/DerivedData/Build/Products/Debug/Caffeinate.app/Contents/MacOS/caff"
"$CAFF" --help
"$CAFF" config validate docs/examples/config.jsonc --json
"$CAFF" --config docs/examples/config.jsonc config get rules --json
"$CAFF" --config docs/examples/config.jsonc config get workDisplays --json
"$CAFF" --config docs/examples/config.jsonc config get monitoring.tasks --json
```

Mac 完整控制台 → 偏好设置 → 配置与命令行可以定位文件、重新加载、预览并恢复上一版、复制已安装应用里的命令路径。应用不会修改 shell 配置或安装全局命令。

## 选择操作类型

| 用户意图 | 入口 | 生效范围 |
| --- | --- | --- |
| 「以后锁屏都挂载保活屏」 | GUI 偏好、JSONC 或配置写入接口 | 校验后持久化，下次启动继续适用 |
| 「为什么现在还醒着」 | 状态快照与策略解释 | 只读，包含采样时间、来源、实际结果和无法确认的项 |
| 「这次保持唤醒两小时」「现在锁屏」 | 受支持的临时操作 | 只对本次请求生效。定时有明确到期时间，锁屏只执行一次，均不改默认值 |
| 「保存一块 4K 工作屏」「现在挂载 Studio」 | 在 Mac 控制台或 JSONC 保存参数。用控制台、CLI 或已配对的 iPhone 挂载 | 配置跨重启保存。挂载只对本次运行有效，保存和回滚都不会自动挂载 |
| 「构建进度如何」「有任务需要处理吗」 | 本机用 `caff monitor` 查看摘要，用 `caff tasks list` 核对上报时间与明细 | 只反映工具主动上报的状态。需要输入或取消任务时回到原工具 |

配对身份、设备信任、令牌与密钥由平台凭证存储管理。JSONC、示例、日志、回滚副本和命令行输出都不应包含凭证。可移植的偏好不包含本机授权，复制文件不能获得管理员权限或信任一台新设备。

## 文件与版本

首次启动从旧偏好生成 `~/.config/caffeinate/config.jsonc`，在同目录为编辑器提供 `config.schema.json`。保留已有文件和旧偏好。全新安装默认开启防休眠、锁屏虚拟屏、电池保护、局域网和本机命令，允许显示器自动息屏。MCP 默认关闭，规则和工作屏列表均为空。旧配置里的系统级禁休眠、双重护盾不会写入可移植文件。这两项需要在完整控制台明确选择，授权仅适用于本次运行。

| 文件 | 内容 |
| --- | --- |
| `config.jsonc` | 版本 1 的电源、合盖、工作虚拟屏、局域网、命令接口、监控开关和自动化规则 |
| `config.jsonc.last-good` | 最近通过校验并接受的文件，包括注释 |
| `config.jsonc.backup` | 上一个内容不同且有效的文件 |
| `.config.jsonc.lock` | GUI 和 CLI 写入时使用的协作锁 |

定时截止时间、临时模式和待恢复的系统休眠标记由 UserDefaults 管理。正常结束会话会清除定时，异常终止后只恢复尚未到期的剩余时间。菜单栏图标偏好和后台服务选择留在本机，复制 JSONC 不会注册登录项或获得系统通知权限。`~/Library/Application Support/Caffeinate/session.lock` 只用于进程互斥与上次退出标记，独立于配置文件和 CLI 开关，请勿在运行中移除。配对身份、密钥和设备记录保留在 Keychain。Mac 偏好域只另记是否曾有身份和配对记录，以及尚未持久化撤销的设备 UUID，写入成功后清除待办 UUID。不要在 JSONC 注释中存放秘密，备份会保留原始注释。

可直接一起查看 [config.jsonc](examples/config.jsonc) 与 [config.schema.json](examples/config.schema.json)。两者放在同一目录，示例用相对路径关联。应用打包使用同一份 Schema，解析器独立校验 v1 支持的字段。每个文件最多 1 MiB。配置文件和配置所在目录请使用普通文件和目录，避免符号链接。

- 采用 UTF-8。允许行注释和块注释。拒绝尾逗号和重复键。按 JSONC 语法解析，不能用简单文本替换删除注释。
- `version` 表示配置格式版本，与 LAN 和 Relay 的协议版本分别管理。`$schema` 用于编辑器关联。若提供该字段，只接受 `./config.schema.json`。应用不从网络下载 Schema。旧 Schema 与已知的旧版内置文件完全一致时才自动更新，保留自行修改过的版本。
- `power.keepAwake` 控制系统空闲断言。`power.keepDisplayAwake` 表示额外阻止显示器空闲息屏。关闭常亮只解除对应请求。关闭防休眠时释放断言和虚拟屏，保留偏好供下次启用。
- `clamshell.enabled` 与所选策略分开。示例中的 `keep-alive` 代表内置轻量保活屏。只有当前模式、供电和锁屏条件允许时才挂载。设置成功与挂载成功分别报告。
- `network.lan.enabled` 控制 Bonjour 和 TCP 直连监听，包括私有地址直连和首次配对。固定端口保存在本机 UserDefaults。留空由系统分配，指定端口的范围为 1024–65535。
- `network.relay.enabled` 是独立的布尔开关。新安装默认允许中继，首次生成配置时沿用局域网的初始开关。1.0.2 会一次性迁移旧版生成且网络段仍为默认值的配置，仅在所有已配对设备都没有线路时启用。手动关闭会保留。开启后会并行登记本机已为配对设备保存并逐条启用的[Go 或 Cloudflare 中继线路](RELAY_PROTOCOL.md)。没有已配置的手机时不会发起中继连接。关闭后断开中继并保留设置。两项网络开关均关闭时，本机操作仍可用。
- 每个配对的中继列表、启用状态、顺序、内置线路登记密钥、自托管服务令牌和各条线路的路由密钥由客户端在 Keychain 保存。自动签发的短期令牌仅在内存中缓存。JSONC 不接受这些字段。`caff config set network.relay.enabled true --dry-run --json` 可预览变更，`plannedSettings.relayEnabled` 只说明开关的目标值。线路是否登记、手机是否已认证应查看 Mac 界面。
- `interfaces.cli` 和 `interfaces.mcp` 分别控制本机运行时命令和 MCP 服务，可独立开关。MCP 的可写字段不包含网络开关。
- 心跳和失联提醒均默认关闭。只有 iPhone 订阅、Mac 逐台确认后才发送。两端将订阅关联保存在钥匙串，JSONC 和 MCP 不能创建订阅。退出后再次启动时，只有仍启用中继且已确认的线路会尝试恢复对应订阅。运行中关闭中继会终止本机心跳并尝试取消订阅。若离线取消未确认，中继仍可能通知一次。详见[部署与停用](../Services/relay-cloudflare/README.md)。

## 性能监控与外部任务

主文件可省略顶层 `monitoring`，默认关闭性能采样和外部任务上报。添加此对象时须同时提供两个布尔字段。旧版配置用 `caff config set monitoring.tasks true` 或 `caff config set monitoring.performance true` 首次开启其中一项时，会自动补齐另一项为 `false`。可先用 `--dry-run` 预览，再按下文的修订号流程提交。

```json
{
  "monitoring": { "performance": false, "tasks": false }
}
```

### 查看本机摘要

Caffeinate 会话运行且 `interfaces.cli` 开启时，`caff monitor --json` 返回 [`monitoring` 摘要](../Packages/CaffeinateCore/Sources/CaffeinateCore/Models/MonitoringSummary.swift)。命令不会启用采样。缺失字段表示未启用或读数不可用。时间为 ISO 8601。

- 开启 `monitoring.performance` 后，[采样器](../Apps/CaffeinateMac/System/PerformanceMonitor.swift)约每 2 秒采样一次，内存中最多保留 60 个样本。`cpuPercent` 为全机 CPU 忙碌时间占比。`usedMemoryBytes` 估算不可清除的匿名页、有线页与压缩器实际占用，`totalMemoryBytes` 为物理内存。`receivedBytesPerSecond`、`sentBytesPerSecond` 汇总运行中的 `en` 加数字接口，排除回环和点对点接口。首样或计数回绕时缺少相应差分值，接口集合变化也会暂停一次速率计算。性能读数满 5 秒即从摘要中省略。关闭采样、睡眠或唤醒时清空历史。
- 开启 `monitoring.tasks` 后，`runningTasks`、`waitingTasks`、`failedTasks` 分别统计正在运行、等待输入和报告失败的任务。过期记录单列在 `staleTasks`，不再计入运行或等待数量。
- `activeAlerts` 列出当前告警代码。`displayInterruptions` 统计本次运行观察到的外屏中断次数，多块外屏缺失时段重叠会合并。`disconnectedDisplays` 表示当前缺失的外屏数量，枚举失败时省略。外屏断开、监控采样中断和任务停止上报都不能独立证明 Mac 休眠或任务失败。

### 从外部工具上报进度

用户自行选择上报工具。所有 `tasks` 命令都需要有效主文件、运行中的 Caffeinate 会话、`interfaces.cli: true` 和 `monitoring.tasks: true`。下面的命令演示同一构建的不同时间点。仅在上报工具实际观测到相应状态时执行对应行。示例使用快速验证中定义的 `CAFF` 路径，会更新本机任务列表。

```sh
"$CAFF" tasks report builder build-42 running --title "Build" --progress 35 --ttl 120 --json
"$CAFF" tasks list --json
"$CAFF" monitor --json
"$CAFF" tasks report builder build-42 succeeded --progress 100 --json
"$CAFF" tasks remove builder build-42 --json
```

[报告格式](../SharedMac/Control/AgentTask.swift)为 `tasks report SOURCE ID STATE [--progress N] [--title TEXT] [--ttl SECONDS]`。每次上报完整替换同一 `SOURCE` 与 `ID` 的记录，由 Mac 写入 `updatedAt`。省略标题和进度会清除旧值，省略有效期恢复默认值。

| 参数 | 约束 |
| --- | --- |
| `SOURCE`、`ID` | 各 1–64 个 ASCII 字母、数字、点、连字符或下划线，以字母或数字开头。不同来源可使用相同 ID |
| `STATE` | `running`、`waiting`、`succeeded`、`failed` 或 `cancelled`。等待输入时请回原工具处理。只有原工具已确认取消才上报 `cancelled` |
| `--progress` | 0–100 的整数。没有实测进度时省略，100 也不会自动改变状态 |
| `--title` | 非空单行文本，最多 240 个 UTF-8 字节，不含控制字符 |
| `--ttl` | 15–86400 的整数秒，默认 300 秒。对运行和等待状态生效 |

`tasks list --json` 的 `tasks` 数组按最近上报在前排列。先查 `stale` 再读 `report.state`。达到有效期或系统时钟倒退到上报时间之前，旧状态与进度仅供回看。收到新报告后恢复有效。完成、失败和已取消的记录不会因超时自动消失。

[任务列表](../Apps/CaffeinateMac/System/AgentTaskStore.swift)最多保留 64 条。新增时优先淘汰最早更新的终态记录，其次是过期记录。全部活跃时返回 `taskCapacity`。移除不存在的记录返回 `taskNotFound`。关闭任务开关后任务命令返回 `tasksDisabled`。移除仅清理该条报告和关联的本机活动，不会终止原进程。停用任务上报或完全退出应用会清空记录，重新启用或重启后等待工具重新上报。

### 共享与通知

以当前 macOS 用户身份运行的任何进程都可以通过已启用的本机接口读取、替换或移除报告。`SOURCE` 是工具自报的标识。请勿在命令参数中放入凭证、原始提示词、私有路径或日志。报告不会写入 JSONC 和配置备份。

向已配对 iPhone 共享监控摘要和启用 Mac 系统通知是两个单独的本机选项，默认关闭，只能在 Mac 界面开启，选择保存在 UserDefaults。共享的摘要仅含时间、聚合指标、计数和告警代码，不含任务来源、ID、标题、单项进度、日志或网络接口名称。手机把满 15 秒的摘要视为过期。系统通知需要 macOS 授权，仅显示告警类型，不含任务明细。同类告警持续存在时不会反复推送，重新出现时至少间隔 60 秒才会再次通知。

## 工作虚拟屏

主文件的可选数组 `workDisplays` 最多保存 16 份[工作屏配置](../SharedMac/Configuration/WorkDisplayProfile.swift)。省略时等同于空数组。保活屏由合盖策略单独管理，不占工作屏名额。下面是[完整示例](examples/config.jsonc)中的一个数组元素，目标输出为 3840 × 2160 像素，HiDPI 逻辑桌面为 1920 × 1080 点。

```json
{
  "id": "ac9a283e-cfa3-45fd-87ae-209d390287ec",
  "serial": 1001,
  "name": "Studio",
  "width": 3840,
  "height": 2160,
  "refreshRate": 60,
  "hiDPI": true,
  "rotation": 0,
  "placement": "right"
}
```

每个对象必须包含以下全部字段。复制为新屏时同时更换 `id` 和 `serial`，编辑已有配置时保留这两个标识。

| 字段 | 限制与含义 |
| --- | --- |
| `id`、`serial` | 非全零 UUID 字符串、2–4294967295 的整数。两者在数组中各自唯一。序列号 1 留给保活屏 |
| `name` | 非空名称，最多 120 个 UTF-8 字节，无首尾空白或控制字符。名称可以重复，操作时用 `id` 区分 |
| `width`、`height` | 旋转前的输出像素，均为 480–8192 的整数，乘积不超过 33,554,432 |
| `refreshRate` | Hz 整数值，支持填写 30、50、60、75、90、120 或 144 |
| `hiDPI` | 布尔值。为 `true` 时宽高均须为偶数，目标逻辑宽高各减半 |
| `rotation` | 0、90、180 或 270 度。90 和 270 度时输出宽高互换 |
| `placement` | `automatic` 自动扩展，`left`、`right`、`above`、`below` 沿已有桌面的相应边缘扩展，`mirrorMain` 请求镜像主屏 |

用 `caff config validate` 检查完整文件。应用会额外校验跨条目标识、名称字节数、总像素和 HiDPI 尺寸。配置通过校验后，实际可挂载数量、显示模式和排列仍取决于硬件与 macOS。控制台「虚拟显示器」分列目标和实际读数，系统可能接受挂载但拒绝排列或镜像。

**保存与挂载。** [工作屏管理器](../Apps/CaffeinateMac/System/WorkDisplayManager.swift)保留每块屏挂载时的参数。仅修改已挂载屏的配置时，变更在下次挂载生效。控制台要求先卸载再删除。若外部编辑器从文件删除该条目，当前实例仍在运行时列表中，卸载后才消失。实例占用的序列号在释放前无法再次挂载。卸载全部工作屏会保留文件中的配置和保活偏好。在线工作屏的「仅调整本次排列」通过系统会话更改位置或镜像来源，保留原配置和实例。窗口位置和模式最终以系统实际读数为准。

**移除前检查。** 合盖或合盖状态未知时，如果无法确认移除后还有实体外屏、在线保活屏或其他在线工作屏，CLI 和 iPhone 都会拒绝卸载。请在 Mac 本机查看提示。可以取消，或在条件允许时明确选择切换到常驻保活后卸载。后者会保存合盖护盾和常驻策略，确认保活屏在线且出现在显示器列表后才移除原屏。未能确认时保留原屏，已保存的策略可能仍然生效。

**自动清理。** [Mac 应用](../Apps/CaffeinateMac/App/AppState.swift)在有效模式切换到关闭或标准防休眠、使用锁屏虚拟屏策略时解锁、完全退出时释放工作屏。电池保护开启且失去外接供电时，也会释放工作屏并暂停挂载。安全清理不会等待移除确认。重新接电后需要手动挂载工作屏。单独挂载工作屏不会开启防休眠或改变保活策略。

## 自动化规则

打开 Mac 控制台 → 自动化，选择「接电且锁屏时启用合盖护盾」「电池供电时关闭防休眠」预设，或点「新建规则」。保存后可逐条停用、编辑和删除。[完整示例](examples/config.jsonc)包含两个预设，均已停用。旧版 v1 文件可以省略顶层 `rules`，等同于空数组。

`rules` 最多容纳 32 条[规则](../SharedMac/Configuration/AutomationRule.swift)。每条都必须包含 `id`、`enabled`、`priority`、`when` 和 `set`。`id` 全局唯一，使用 1–48 个 ASCII 字母、数字、下划线或连字符。`enabled` 为布尔值。`priority` 取 0–1000 的整数，数字越大优先级越高。`when` 和 `set` 各至少填一项。

| 条件或动作 | 取值与行为 |
| --- | --- |
| `when.power` | `ac` 外接供电，`battery` 电池供电 |
| `when.locked`、`when.lidClosed` | 布尔值，分别表示是否锁屏、是否合盖 |
| `when.externalDisplays` | `connected` 至少一台外屏，`none` 没有外屏。排除内建屏与识别为虚拟的屏幕 |
| `set.mode` | `off` 关闭防休眠，`standard` 标准防休眠，`clamshellShield` 启用合盖护盾 |
| `set.keepDisplayAwake` | 布尔值。仅防休眠开启时，`true` 才会额外请求显示器常亮 |
| `set.strategy` | `virtualDisplayOnLock` 锁屏挂载，`virtualDisplayAlways` 常驻。仅合盖护盾模式使用 |

所有列出的条件必须同时成立。未指定的条件不限，指定条件的采样值未知时不匹配。例如，屏幕枚举失败时不能命中 `none`。规则只在命中期间改变目标值，不写回默认偏好。规则不能执行脚本、发起锁屏、修改电池保护或请求系统级禁休眠。

### 哪项设置会生效

1. **默认值**来自主文件。`power.keepAwake` 关闭时，默认模式为 `off`。开启时，按 `clamshell.enabled` 选择合盖护盾或标准模式。
2. **规则**分别决定模式、常亮和合盖策略。对每一项，在给出该项设置的匹配规则中选取优先级最高的一条。两条已启用的同级规则若可能同时匹配，且对同一项给出不同值，应用和 `caff config validate` 都会拒绝整份配置。请调整优先级或条件。若值相同，按 ID 升序确定来源。数组顺序不影响结果。ID 唯一性和跨规则冲突需用应用或 caff 校验，单靠 Schema 无法覆盖。
3. **手动选择**在保存默认偏好时会覆盖当前控制该项的规则，其他项仍独立计算。例如，在控制台手动允许息屏后，当前亮屏规则会暂时让位。该规则不再匹配、内容改变、被其他规则取代或应用重启后，重新按规则判断。通过 JSONC、CLI 或 MCP 修改默认偏好不会产生手动覆盖。
4. **定时**只覆盖模式，常亮和合盖策略仍会重新计算。取消或到期会按当时的规则、手动选择与最新默认值重算。要到点停止防休眠，请将默认模式设为关闭，并检查届时可能命中的规则。
5. **安全约束**最终决定资源请求。系统禁休眠与双重护盾强制开启电池保护，`power.autoRevertOnBattery` 不会放宽这一条件。供电未知或转为电池时释放保活屏并恢复本应用启用的系统禁休眠。切回普通虚拟屏策略后按原偏好执行。普通空闲断言和常亮请求可继续生效。若希望电池供电时连普通防休眠也关闭，可启用电池预设，并留意仍在运行的定时。

无定时时，控制台和配对手机的模式选择会更新主文件。定时期间切换唤醒模式沿用原截止时间，选择「持续」会把当前模式保存为默认值，选择「关闭」会取消计时并关闭默认防休眠。另开定时会替换原定时。如果退出时无法恢复本应用启用的系统禁休眠，自动化保持暂停。确认恢复成功后，手动选择唤醒模式可以恢复自动化。修改主文件、重启或回滚都不会延长计时或重新发起锁屏。首次迁移旧版未结束的定时会保留截止时间，并以关闭为到期默认值。

「自动化」页用勾标明每条规则正在控制的项。`caff explain --json` 中，`status.matchedRuleIDs` 列出匹配的规则，`status.ruleSources` 只列出由规则决定的项。例如，正在计时的 Mac 切至电池时，电池预设可能已匹配，但 `mode` 仍由计时控制。对照 `status.configuredMode`、`status.mode`、`status.explanation` 及 `status.resources` 中的 `requested`、`active` 和 `reason`，分别核对默认值、当前目标和实际结果。读不到锁屏、供电、合盖或外屏状态时，响应会省略对应的 `locked`、`acPower`、`lidClosed` 或 `externalDisplays` 字段。请将缺失的观测值视为未知。保活屏已挂载不能证明合盖后任务仍在运行。

## 写入、热加载与故障恢复

1. [应用](../Apps/CaffeinateMac/System/ConfigurationSession.swift)监听主文件及父目录，约 180 毫秒内的连续保存合并处理。支持原地写入和编辑器原子替换。文件有误时保留最后有效设置，并在界面显示字段路径及行列位置。首次加载没有可用历史且文件无效时，关闭防休眠、网络和本机命令，保留原文件。
2. [解析器](../SharedMac/Configuration/ConfigDocument.swift)按 UTF-8 字节范围替换目标值，保留无关的注释、换行、缩进、转义和字段顺序。重命名或删除规则会替换或移除整个规则对象，包括其中的注释。版本号、必需字段、值类型和支持的策略在每次写入前校验。未知字段和未来版本会被拒绝。
3. [文件存储](../SharedMac/Configuration/ConfigFile.swift)用完整文件的 SHA-256 作为修订号，连注释改动也参与比较。取得协作锁后检查修订号，先准备临时文件，再对照磁盘原文，依次原子替换备份、主文件和最近有效文件。每个文件独立原子替换，外部编辑器不受协作锁约束。遇到冲突须重新读取并预览。
4. 当前文件损坏时，显式回滚优先恢复最近有效版本。当前文件已被接受时，恢复上一个不同的有效版本。备份仍须通过当前校验。GUI 预览后如果主文件或候选备份已改变，将拒绝恢复。系统调用结果以实际状态为准，文件保存成功不保证显示器已挂载。

## caff 命令

`caff status --json` 和 `caff explain --json` 的 `status.owner` 表示当前资源持有者，主应用为 `application`，独立服务为 `service`。`status.trustUnavailable` 表示身份或配对记录未能安全加载。`status.revocationPending` 表示已在本机阻止设备，但撤销记录仍需写入钥匙串。两项均不含设备识别信息。旧版本缺少字段时按未知处理。`status.previousExitInterrupted` 说明上次会话未记录正常结束，不能用于判定崩溃原因。`status.sleepRestorePending` 表示仍需核实或恢复系统休眠设置。两者相互独立。结合 `sleepChangePending`、`sleepChangeFailed` 和 `systemSleepDisabled` 判断状态。恢复未确认时先在 Mac 处理，避免反复发送操作。旧版返回缺少新字段时视为未知。

以下一次性命令可加 `--json`。成功返回 0，操作失败返回 1，参数错误返回 2。错误响应可包含 `file`、`field`、`line`、`column` 和 `reason`。程序应按字段和退出状态处理，提示文字会随语言切换。使用 `--config PATH` 可选用独立配置文件，也会选择对应的本机通信地址。正式 Mac 应用使用默认路径。

| 文件操作，应用关闭时也可用 | 行为 |
| --- | --- |
| `caff config path`、`caff config init` | 查看位置或在文件缺失时初始化，保留已有配置 |
| `caff config validate [PATH]` | 只读校验指定文件或主文件，返回修订号 |
| `caff config get [KEY]` | 读取一个点路径或所有设置。用 `config get rules` 或 `config get workDisplays` 单独列出规则或保存的工作屏，不返回注释 |
| `caff config diff [CANDIDATE]` | 比较主文件和候选文件，省略候选时比较最近接受版本与主文件。规则与工作屏差异按 `rules.ID` 和 `workDisplays.UUID` 列出 |
| `caff config set KEY VALUE` | 校验并更新标量字段，支持补齐旧版配置缺少的监控开关。布尔值写成 `true` 或 `false`。规则与工作屏数组请在控制台或 JSONC 中编辑 |
| `caff config rollback` | 恢复有效历史版本 |

`set` 和 `rollback` 支持 `--dry-run` 预览，返回 `changes`、`plannedSettings`、`revision` 和 `candidateRevision`。提交时用 `--revision` 传入预览的当前修订号，避免覆盖此后的主文件修改。`plannedSettings` 只描述候选文件的默认设置和启用规则数，不预测运行中的匹配结果。下例只写入临时目录。

```sh
work="$(mktemp -d)"
file="$work/config.jsonc"
"$CAFF" --config "$file" config init
"$CAFF" --config "$file" config set power.keepDisplayAwake true --dry-run --json > "$work/preview.json"
revision="$(plutil -extract revision raw "$work/preview.json")"
"$CAFF" --config "$file" config set power.keepDisplayAwake true --revision "$revision"
"$CAFF" --config "$file" config rollback --dry-run --json > "$work/restore.json"
revision="$(plutil -extract revision raw "$work/restore.json")"
"$CAFF" --config "$file" config rollback --revision "$revision"
```

| 运行时操作，需要 Caffeinate 会话运行且 `interfaces.cli` 开启 | 行为 |
| --- | --- |
| `caff status --json` | 当前模式、默认模式、采样时间、修订号、配置是否滞后、资源请求和实际状态 |
| `caff explain --json` | 额外返回模式与策略来源、供电和电池保护优先级 |
| `caff monitor --json` | 查询本机监控摘要、外屏中断与告警 |
| `caff tasks report SOURCE ID STATE [选项]` | 外部工具主动上报一条任务记录。所有任务命令都须另开 `monitoring.tasks` |
| `caff tasks list --json` | 查看当前会话的任务报告、更新时间和过期标记 |
| `caff tasks remove SOURCE ID` | 移除本机报告，原任务继续由原工具管理 |
| `caff config reload` | 立即重新校验并加载当前主文件 |
| `caff awake --duration 30m`、`caff awake --duration 2h` | 设置临时请求，时长使用正整数分钟或小时 |
| `caff awake --cancel` | 取消临时请求并按最新配置重算 |
| `caff lock` | 一次锁屏请求。`lockPending` 表示等待确认，后续查询 `status.locked` 核对 |
| `caff displays list --json` | 查询运行时的 `workDisplays` 和 `workDisplayRevision`。返回目标尺寸、状态、临时显示器 ID 和操作条件 |
| `caff displays mount PROFILE_UUID --revision DISPLAY_REVISION --json` | 对 `canMount` 为真的指定工作屏发出一次挂载请求 |
| `caff displays unmount PROFILE_UUID --revision DISPLAY_REVISION --json` | 对 `canUnmount` 为真的在线工作屏发出一次卸载请求 |

[caff 实时命令](../SharedMac/Control/LocalControl.swift)在两种模式下都使用当前用户的 Unix 域套接字，双方核对 UID。启用后任一同用户进程都能调用这些运行时操作。单次请求或响应最大 256 KiB，超时 3 秒，包含系统睡眠的时间。取消计时也会重新核对当前配置和 CLI 权限。失联时结果可能未知，禁止自动补发锁屏或挂载、卸载请求。关闭 CLI 会撤销套接字入口，文件访问仍按操作系统权限处理。

### 工作屏命令的两个 UUID

先执行 `caff displays list --json`。把目标条目的 `id` 作为 `PROFILE_UUID`，把同一次查询返回的顶层 `workDisplayRevision` 作为 `DISPLAY_REVISION`。其中 `displayID` 只用于关联当前在线屏幕。每次操作前重新查询，工作屏配置、挂载状态或实际读数变化都可能使旧修订失效。文件操作的 `--revision` 使用 `config validate` 或写入预览给出的 SHA-256 字符串，不能与运行时 UUID 互换。

提交后再查询 `displays list`。挂载返回 `connecting` 表示仍在等待，只在状态为 `online` 时确认上线。已保存且卸载的屏为 `saved`，失败为 `failed`。若返回 `reviewOnMac`，请在 Mac 上评估移除风险。`displayFailed` 表示创建失败，`displayUnavailable` 表示修订过期或当前操作不可用。具体字段与[局域网工作屏快照](E2EE_PROTOCOL.md)一致。

## MCP 与外部 Agent

### 连接本机客户端

1. 在 Mac 完整控制台 → 偏好设置 → 配置与命令行开启「为外部助手启用 MCP」，或自行将有效主文件的 `interfaces.mcp` 设为 `true`。此项默认关闭。MCP 工具不能自行初始化配置、开启接口或修复损坏的文件。
2. 在同一面板点「复制 caff 路径」。在可信客户端中添加本机 stdio 服务，将 `caff mcp` 设为启动命令。下面示例适用于使用 `mcpServers` 格式的客户端，按实际安装位置替换 `command`。应用不会自动注册服务。
3. 客户端连接后先调用 `caffeinate_config_get` 检查配置。要读取实时状态、设置定时或锁屏，还需保持 Caffeinate 会话运行并开启「允许使用 caff 本机控制」（`interfaces.cli`）。两项开关均开启后再调用 `caffeinate_explain` 核实。

```json
{
  "mcpServers": {
    "caffeinate": {
      "command": "/Applications/Caffeinate.app/Contents/MacOS/caff",
      "args": ["mcp"]
    }
  }
}
```

测试时可将 `args` 改为 `["--config", "/absolute/path/config.jsonc", "mcp"]`，指向已启用 MCP 的独立配置。服务仅使用启动时选定的文件和对应的本机通信地址。临时路径不会连到使用默认配置的 Mac 应用。

`caff mcp` 通过标准输入输出交换每行一条的 UTF-8 JSON-RPC 消息，不监听网络端口。单条消息上限 256 KiB。客户端先发送 `initialize`，收到响应后发送 `notifications/initialized`，再用 `tools/list` 和 `tools/call` 访问工具。请求 ID 在同一会话内不得复用。每次列出或调用工具都会重新检查配置，若文件无效或 MCP 已关闭则拒绝操作并结束会话。修复后需要重新连接。

### 可用工具

| 工具 | 参数及结果 |
| --- | --- |
| `caffeinate_config_get` | 无参数。返回四项受支持的偏好及修订号 |
| `caffeinate_config_validate` | 无参数。检查当前文件并返回修订号 |
| `caffeinate_config_preview` | `key` 和 `value`。预览单项修改，取得当前 `revision` |
| `caffeinate_config_apply` | 同一组 `key`、`value` 加当前 `revision`。文件改变后拒绝旧修订 |
| `caffeinate_status`、`caffeinate_explain` | 无参数。查询运行中的 Mac，后者附策略来源 |
| `caffeinate_awake` | `minutes` 为正整数。开始或替换定时 |
| `caffeinate_cancel_timer` | 无参数。撤销定时，重新计算模式 |
| `caffeinate_lock` | 无参数。只请求一次锁屏，随后用 `caffeinate_status` 核对 `status.locked`。失联时不自动重发 |

前四个文件工具只要求 MCP 开启和文件有效。其余五个运行时工具需要两个开关和运行中的 Caffeinate 会话。只将接口交给可信客户端。关闭 CLI 会阻止运行时命令，已启用的 MCP 仍能读写允许的持久偏好。MCP 不提供监控摘要、监控开关、任务或工作屏操作。MCP 的 `clamshell.strategy` 只用于合盖护盾。

例如向 `caffeinate_config_preview` 传入 `{"key":"power.keepDisplayAwake","value":true}`，核对 `changes` 后将预览返回的 `revision` 加入原参数再调用 `caffeinate_config_apply`。不要使用 `candidateRevision`。冲突后重新读取并预览。保存成功后再核对运行时修订号和实际断言。会话未运行时，只能确认文件已保存。

可读写的四项是 `power.keepAwake`、`power.keepDisplayAwake`、`clamshell.enabled`（JSON 布尔值）和 `clamshell.strategy`（`virtualDisplayOnLock` 或 `virtualDisplayAlways`）。工具不能传入文件路径、执行任意命令、读取原文与凭证、编辑规则、关闭电池保护、变更网络或接口、回滚或提权。运行时状态会包含命中规则的 ID，请避免在 ID 中使用敏感信息。

### 使用外部 Skill

将仓库中的 [caffeinate-control 目录](../skills/caffeinate-control/) 按外部 Agent 的加载方式加入其技能目录，保留 [SKILL.md](../skills/caffeinate-control/SKILL.md)。它可使用已连接的 MCP 服务，也可以直接调用 `caff`，只用 CLI 时可以保持 MCP 关闭。可先要求「查明这台 Mac 为什么仍保持唤醒，只读状态，不修改设置」。Skill 没有独立后台进程，不代管凭证，也不自动启用任何接口。

## 后续范围

当前版本的工作屏、规则与网络开关均由主文件管理。多文件原子提交仍待开发。

**后续拆分提案。** 未来的布局、自动化与网络文件将按功能拆分，每个字段只由一处负责。

| 相对位置 | 负责内容 |
| --- | --- |
| `config.jsonc` | 通用偏好、电源、合盖策略、模块与接口开关 |
| `displays.jsonc`、`layouts.jsonc` | 工作虚拟屏、Mini Panel 与 Dashboard 布局 |
| `automation.jsonc`、`profiles/` | 条件规则与有稳定标识的场景。布局切换不触发场景切换 |
| `network.jsonc` | 将来拆出的网络设置。迁移后主文件不再保留第二份网络配置 |
| `schemas/`、`backups/` | 与应用版本匹配的本地 Schema 和最后一次通过验证的配置集 |

## 验收

- 示例通过配套 Schema。改变版本、拼错策略、把布尔值改为字符串或启用示例不支持的 Relay 都应失败。
- GUI 修改一处偏好后，另一处的注释和键顺序保持不变。外部工具并发写同一字段时，旧修订的写入被明确拒绝。
- 未完成写入、失效引用和不兼容升级均不破坏上一次生效状态。恢复旧修订后，重新核对电池、锁屏和到期条件。
- MCP 默认关闭，启用后只提供九个固定工具。保持 MCP 开启并关闭本机命令时，文件工具可用，实时状态、定时及锁屏操作不可用。
- 重复的规则 ID 或可能同时命中且互相冲突的同级规则应被拒绝。无法枚举外屏时不匹配「没有外屏」。
- 监控开关各自独立。任务过期后仅计入过期数量，摘要不含任务明细。删除报告不终止外部任务，重启不会恢复旧报告。
- 旧版主文件可省略 `workDisplays`。重复 UUID、重复序列号或奇数 HiDPI 尺寸应被拒绝。保存、重载和回滚不自动挂载。使用旧工作屏修订号或远程尝试移除可能的最后一块屏时应拒绝操作。
- 外部 Agent 退出后，已加载规则继续在本机执行。临时请求取消或到期时只撤销对应效果。手动操作、GUI 和外部工具均能解释最终状态。
