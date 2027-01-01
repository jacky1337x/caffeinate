# Caffeinate 远程连接、中继与失联提醒 v1

Mac 与 iPhone 可经局域网、指定的私有网络地址、[Go 中继](../Services/relay/README.md)或 [Cloudflare Worker](../Services/relay-cloudflare/README.md)连接。所有线路都使用[设备端 E2EE v1](E2EE_PROTOCOL.md)。首次配对必须直连。默认配置下，配对后自动准备内置中继，自动模式优先尝试直连。无需账号、手填令牌或再次扫码。Mac 在本机执行电源策略，手机断线或中继停机不会取消这些策略。

## 1. 选择线路

先在 Mac 开启直连，用 iPhone 扫码配对。即使没有互联网，两端也能在加密直连中保存这对设备的内置线路。Mac 联网后会主动向 `caff.o.ke` 登记，即使 iPhone 仍在局域网也可能建立出站连接。要只用直连，可在 Mac 的[「网络与中继」](../Apps/CaffeinateMac/Views/RelaySettingsView.swift)中关闭中继总开关。在 [iPhone 的连接设置](../Apps/CaffeinateiOS/Views/ConnectionSettingsView.swift)中停用一条线路，不会关闭 Mac 的出站登记。失联提醒另行启用，停用订阅所用线路时会尝试取消提醒。

| iPhone 选择 | 候选线路与优先级 |
| --- | --- |
| 自动（默认） | 按 Bonjour 端点、最近直连地址、私有地址、已启用中继的顺序排列。跳过缺失和重复的地址 |
| 局域网 | 仅尝试 Bonjour 和已保存的直连地址。旧端口可能已失效 |
| 私有网络 | 仅尝试指定主机与端口。用户负责建立可达的网络，例如 Tailscale。Mac 需启用直连监听 |
| 中继 | 按列表顺序启动此 Mac 已启用的 WSS 连接，跳过所有直连地址。Mac 主动出站登记，已配对手机可以在 Mac 关闭直连监听后经中继连接 |

同一部手机可配对多台 Mac，同一台 Mac 也可配对多部手机。iPhone 冷启动时若配对了多台 Mac，由用户选定目标。断线和重试不会切换设备。每个配对在两端各自保存线路 ID、地址、凭据和启用状态。线路 ID 仅用于本机管理，双方使用同一条线路的路由密钥，自动配置的内置线路允许两端各自领取临时令牌。Mac 并行登记各条已启用线路，按设备去重显示在线人数。iPhone 的列表顺序决定连接优先级，Mac 排序只影响显示。未手动排序时，自托管线路排在托管线路之前。

Mac 直连端口留空时由系统分配。需要固定地址时指定 1024–65535 的可用端口，应用设置后重新监听并取消旧配对码。固定端口不会创建 VPN，也不会将监听限制在特定网卡。直连和中继开关相互独立。iPhone 指定单一线路后仍保留其他已保存的设置。在手机上停用内置线路会保留凭据。移除全部连接设置会清除手机上保存的线路，保留用户选择直连的记录。

### 已配对设备的并发选路

[iPhone](../Apps/CaffeinateiOS/App/RemoteStore.swift) 只尝试[当前配置](../Apps/CaffeinateiOS/App/RemoteRoutes.swift)允许的线路，同时最多有 4 个候选。优先级决定启动顺序，最先完成身份和状态验证的连接接管，其余候选立即取消。

- 自动模式下，若使用蜂窝网络且本轮开始时未通过 Bonjour 发现目标 Mac，直连与首选中继同时启动，无须等上次保存的局域网地址超时。选路中途切到蜂窝网络也可提前启动首选中继。
- 其他情况下先启动最高优先级的候选。直连启动约 200 毫秒后可启动下一条，相邻中继间隔约 600 毫秒。遇到临时失败可提前尝试下一条。
- 每个候选独立完成[设备握手](E2EE_PROTOCOL.md#5-四步双向认证握手流程)，只发送 `getStatus`。收到本连接上匹配的成功回执、核对设备 ID 并复核固定公钥后，才能接管并开放控制。未确认的锁屏、模式变更等操作不会自动补发。

网络错误、连接关闭、超时、中继不可达、忙碌或未登记时可继续尝试。所有候选均暂时不可用时，前台重试间隔从 1 秒开始翻倍，最长 60 秒。网络恢复或发现目标 Mac 的新地址可提前重试。若 Bonjour 在选路开始后才发现目标，允许局域网的模式可以在同一轮加入该地址。选路期间遇到身份不符、认证失败、不可恢复的准入拒绝、配置不可读、协议错误或帧校验失败，会停止本轮并取消其余候选，不自动重试。

### 网络变化和切回直连

蜂窝网络下只有一个配对且已允许自动使用中继时，前台启动无需等待 Bonjour 即可连接。网络类型和可用性未变时，iPhone 忽略重复通知。发生变化时保留当前连接、快照和控制入口，约 300 毫秒后在原会话上查询状态。这次查询在局域网等待 2 秒，在私有网络或中继等待 6 秒。有控制操作或正在等待确认时跳过检查。检查期间若已更换连接或发起操作，旧检查失败不会再触发重连。检查遇到临时故障且网络可用时立即重新选路，否则按上述错误分类处理。

自动模式经中继或私有网络连接时，前台约每 30 秒检查一次更优先的直连地址。发现目标 Mac 的新 Bonjour 地址或切到可用的非蜂窝网络后，约 150 毫秒即可提前检查。原连接在检查期间继续工作。只有新连接通过验证、快照不早于当前快照且没有正在执行或等待确认的操作时才切换。探测遇到非临时错误时停止本次探测，保留原连接。

### 其他平台

客户端依赖本协议，服务端可以采用不同的部署方式。在腾讯云轻量应用服务器或 CVM 上可运行同一个 Go 单实例中继。Cloudflare 实现依赖 Durable Objects 的会话、存储和定时闹钟，不能把 Worker 项目直接上传到其他函数平台。

[腾讯云 SCF Web 函数支持 WSS](https://cloud.tencent.com/document/product/583/63406)，但尚未提供 SCF 适配。开启[单实例多并发](https://cloud.tencent.com/document/product/583/123892)后，冷启动仍可能让两端落在不同实例。可评估跨实例消息转发，或验证[内测的会话路由](https://cloud.tencent.com/document/product/583/123889)。共享令牌模式在 WebSocket 升级后的首条消息中发送路由标识，无法在握手时按它分流。需另外验证 256 KB 默认包限制、超时重连与心跳存储。不能将路由密钥传给平台作为分流标识。

## 2. 配置与凭据

可按 [Go 部署说明](../Services/relay/README.md)运行单实例服务，或在自己的 Cloudflare 账号上部署 [Worker](../Services/relay-cloudflare/README.md)。客户端只接受 `wss://主机[:端口]/v1/relay`，使用系统 TLS 信任校验，禁止 URL 用户信息、查询串、片段和重定向。Swift 互通测试有专用回环入口，持久化配置不接受 `ws://`。

| 材料 | 生成、保存与用途 |
| --- | --- |
| 自动配置的登记密钥 | Mac 为每对设备随机生成 32 字节 `enrollment`，用加密直连交给对应手机。两端分别用它向内置服务领取短期 Bearer 令牌，令牌仅在内存中缓存 |
| 自托管和旧版内置线路的共享令牌 | 运维者通过 `CAFFEINATE_RELAY_TOKEN` 注入服务，双方使用同一令牌。格式为 32–128 个 ASCII 字母、数字、下划线或连字符 |
| 每条线路的路由密钥 | Mac 为每台已配对手机的每条线路独立生成 32 字节 `secret`。内置线路通过加密直连同步，自托管线路需私下传给手机。此密钥只供设备封装转发数据，不交给服务 |
| 固定身份 | 直连配对时双方固定 Ed25519 公钥。即使持有服务令牌和路由密钥，仍须通过目标设备的身份认证 |

客户端将中继配置保存在 Keychain 并绑定对端身份。旧版单条线路在原钥匙串条目中读取，首次修改时写为列表。同一配对不能重复使用同一 WSS 端点，主机名大小写和默认端口 443 视为等价。不同配对可使用相同服务，各自使用独立路由密钥。Mac 的 JSONC 通过 `network.relay.enabled` 控制总开关。不要把登记密钥、令牌、路由密钥或配对 URI 放入配置文件、日志、URL 或截图。更改 iPhone 上的自托管地址须重新输入两项凭据。

停用单条中继保留凭据。停用 Mac 中继总开关会关闭全部中继通道，保留线路配置。若要取消控制权，应在 Mac 撤销配对，关闭该手机的设备会话并清除对应线路。内置服务不维护配对名单，撤销配对不会使已泄露的登记密钥在签发服务上失效。两端均移除原配对和线路后，重新配对会生成新的密钥。若泄露了自托管共享令牌，应轮换令牌并更新其余设备。

### 自动配置与旧版兼容

[直连协商](E2EE_PROTOCOL.md#64-直连时自动配置内置中继)在设备认证和 `getStatus` 成功后进行。两端首次保存都使用钥匙串的新增操作。响应丢失时，Mac 在下次请求时返回同一条已启用的自动线路。配置失败不影响直连控制。

- iPhone 只在这台 Mac 没有连接设置记录时请求。显式保存空列表也会保留记录，防止下次直连重新添加。撤销配对才重置这一选择。
- Mac 仅在中继总开关开启时提供配置。已有自托管、旧版手动配置或已停用的线路不会被自动替换。钥匙串读取失败时不会创建替代记录。
- 新建 Mac 配置时，中继初值跟随直连开关，之后独立设置。旧版将未设置与主动关闭都保存成 `false`。升级只检查一次，只有仍带原模板注释和旧版默认网络块、所有已配对手机均无已存线路时才自动开启。若用户曾手动改回完全相同的内容，应用无法区分这两种情况。

### 内置服务签发与续期

固定端点为 `wss://caff.o.ke/v1/relay`。两端的[准入客户端](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/HostedRelayAdmission.swift)在建立 WSS 或调用提醒服务前，按需向同一主机发送空正文的 HTTPS `POST /v1/issue`，携带 `Authorization: Enrollment <登记密钥的 64 位小写十六进制>`。禁止重定向。自托管模式不启用该接口。

[签发服务](../Services/relay-cloudflare/src/admission.ts)按来源 IP 限流，配置为每 60 秒 30 次，超限返回 429 和 `Retry-After: 60`。成功响应为 `{"version":1,"token":"…","expiresIn":3600}`，响应头带 `Cache-Control: no-store`。令牌仅可用于该路由及对应的提醒。签发不要求用户账号，也不核验设备配对。设备控制权仍由端到端会话认证决定。

令牌格式为 `a1_<路由标识>_<到期 Unix 秒>_<认证码>`。Worker 用独立的 32 字节签发密钥 `CAFFEINATE_ISSUER_KEY` 对前三段及其间的下划线做 HMAC-SHA256，认证码采用无填充的 Base64URL 编码。服务拒绝已到期或剩余有效期超过一小时的令牌。

客户端在到期前 60 秒停止复用缓存，下次请求时重新领取。已建立的 WebSocket 不因令牌过期断开。自动线路的 WSS 或提醒请求收到 401 后丢弃该令牌，后续重试重新签发。客户端不持有服务端的签发密钥。

## 3. 连接与转发

```mermaid
sequenceDiagram
    participant M as Mac
    participant R as 中继
    participant I as iPhone
    M->>R: WSS + Bearer，发送 host 和 route
    R-->>M: registered
    I->>R: WSS + Bearer，发送 join 和相同的 route
    R-->>M: ready 和 channel
    R-->>I: ready 和相同的 channel
    I<<->>M: 经中继转发加密封装的四步设备握手
    M-->>I: 经中继推送已认证会话的初始快照
    I->>M: 经中继请求 getStatus
    M-->>I: 返回匹配的回执与最新快照
```

图中的设备间消息始终经所选中继转发。`registered` 只表示路由已登记，`ready` 只表示可以转发。每个路由最多有一个登记端和一个加入端。两台手机需要两条独立路由。

### 控制消息

[Go 服务](../Services/relay/relay.go)和 [Worker](../Services/relay-cloudflare/src/index.ts)接收 `GET /v1/relay` 的 WebSocket Upgrade，检查 `Authorization: Bearer <token>`，拒绝带 Origin 的请求。准入失败返回 HTTP 401，连接名额已满返回 503。升级后须在 5 秒内发送一条不超过 1024 字节的 UTF-8 JSON 文本消息。

```json
{"version":1,"role":"host","route":"<64 位小写十六进制>"}
```

手机使用 `"role":"join"`。首条消息只允许上述三个字段，每个字段出现一次。中继版本与设备协议版本独立。控制回复为 JSON 文本，均带 `"version":1`。

| 回复字段 | 含义 |
| --- | --- |
| `"type":"registered"` | 仅给 Mac，等待手机加入 |
| `"type":"ready","channel":"…"` | 双方收到相同的随机 16 字节通道标识，编码为 32 位小写十六进制。此后只转发二进制数据消息 |
| `"type":"error","code":"…"` | `offline` 表示路由未登记，`busy` 表示角色已被占用，`capacity` 表示达到路由上限，`version` 或 `invalid` 表示版本或格式不支持。出错后关闭连接 |

### 数据消息

[配置实现](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/RelayConfiguration.swift)和[WebSocket 适配器](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/RelayLink.swift)使用以下编码。字符串均按 UTF-8 编码，密钥和通道标识先从十六进制解码为原始字节。

- 自动线路的路由标识为 `SHA256(登记密钥字节)`。共享令牌线路沿用 `SHA256("caffeinate/relay/v1/route" || 路由密钥字节)`。两者均编码为 64 位小写十六进制。
- 双方用 HKDF-SHA256 分别派生两把 32 字节外层密钥。输入为路由密钥，盐为通道标识。Mac 发往手机的 info 为 `caffeinate/relay/v1/host-to-join`，反向为 `caffeinate/relay/v1/join-to-host`。
- 每条二进制消息承载一帧，使用 AES-GCM 封装完整的[内层帧](E2EE_PROTOCOL.md#4-帧格式wire-framing)，包括 4 字节长度、类型和载荷。握手也从第一帧开始封装。消息依次包含随机 nonce（12 字节）、密文和标签（16 字节），总长 33–1,048,608 字节。
- 两个方向各自从 0 开始计数。外层 AAD 为该方向的隐式 UInt64 大端序号，不随消息发送。成功处理一帧后递增，禁止回绕。认证、顺序、长度、帧类型或会话阶段不符即关闭。内层应用帧仍由端点会话单独认证和加密。

### 断线、保活与可见信息

Go 服务按方向顺序转发，写入超过 8 秒或任一端断开就释放整条路由。Swift 每条通道最多同时保留 8 条待发消息，含当前写入的一条。积压超限时关闭通道。服务没有离线队列，不保存业务历史。服务重启会清空内存中的全部路由。

[Mac 端](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/CaffeinateServer.swift)在连接结束后重新登记，重试间隔最长 30 秒。自动线路在 WebSocket 握手时收到 401 会重新领令牌。其他准入拒绝、证书校验失败、配置错误或协议不匹配时停止自动登记，修复后可手动重试。Go 服务每 20 秒发送 WebSocket Ping，60 秒未收到 Pong 时断开。保活只说明连接状态，无法确认 Mac 是否休眠或任务是否继续。

内置服务签发时可见登记密钥。中继可观察服务令牌、来源地址、稳定的路由标识、角色、通道、连接时间、消息长度和频率，能关联同一路由的多次连接。设备名称、固定 ID、公钥所在的握手以及业务内容均封装在密文中。Go 服务不写访问日志。反向代理、托管平台及运维日志的留存和删除由部署者管理。

## 4. Cloudflare 线路与可选失联提醒

内置 Worker `caffeinate-hosted` 使用 `CAFFEINATE_HOSTED_DOMAIN` 指定域名。`hosted` 提供签发和转发，`hosted-alerts` 另支持失联提醒。自托管的 `production` 和 `alerts` 使用独立的 `caffeinate-relay`。

[Relay](../Services/relay-cloudflare/src/relay.ts) 对自动线路按签发密钥版本和路由标识分配对象，每个对象最多 4 个 socket。首条消息中的路由必须与令牌授权一致，否则返回 `invalid`。共享令牌线路沿用原有分区，同一令牌最多 64 条路由和 144 个 socket。等待首帧的连接附有到期时间和适用的路由限制，已登记的连接附有角色、路由和通道标识。对象通过 [WebSocket Hibernation](https://developers.cloudflare.com/durable-objects/best-practices/websockets/) 恢复存活的连接，不能把上一代通道残留的一端接到新通道上。缺失一端时清理另一端。中继不持有设备身份密钥或路由密钥。

自动配置线路时不会同时订阅提醒。启用提醒的版本需要单独配置 [APNs](../Services/relay-cloudflare/README.md)。当且仅当用户在 iPhone 订阅并在 Mac 为这台手机启用心跳，服务才开始超时计时。两端使用[同一客户端](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/ContactWatch.swift)，通过与 WSS 相同的主机和端口访问 HTTPS，不允许重定向。这条管理路径由 TLS 保护，提醒服务需要读取订阅和心跳信息。设备会话的端到端加密不覆盖这些元数据。

### 请求与回执

`POST /v1/watch` 使用所选线路的 Bearer 令牌。请求为不超过 2 KiB 的 UTF-8 JSON 对象，固定包含 `version: 1`、`action` 和 `watch`。自动线路的 `watch` 为 `SHA256("caffeinate/watch/auto/v1" || 路由标识的 UTF-8 文本)`，服务可将它与转发路由关联，标识不匹配时返回 403。共享令牌线路沿用 `SHA256("caffeinate/watch/v1" || 路由密钥字节)`。两者均编码为小写十六进制。每次新订阅由手机生成随机 UUID，去掉连字符并转成小写作为 `id`。不接收用户名、主机名、任务数据或其他扩展字段。

| action | 其余字段 | 效果 |
| --- | --- | --- |
| `inspect` | 无 | 检查服务能力和当前订阅。Mac 启用前核对这台手机的订阅 |
| `subscribe` | `id`、`deviceToken` | 手机在用户授权后提交十六进制 APNs 设备令牌。新 ID 等待 Mac 确认，24 小时内未收到首次心跳就删除 |
| `refresh` | `id`、`deviceToken` | 仅更新原订阅的设备令牌，不恢复已取消的订阅，也不延长心跳期限 |
| `beat` | `id` | 仅接受当前订阅。首次心跳激活提醒，后续心跳清除本次失联标记，重新计算期限 |
| `cancel` | `id` | 删除对应订阅和闹钟。旧 ID 请求不会删除新订阅 |

成功响应为 `{"version":1,"subscription":null}` 或包含 `{"id":"…","active":true}` 的 `subscription` 对象。等待首次心跳时 `active` 为 `false`，激活后它只表示已启用计时。没有匹配的订阅返回 `null`。服务不回显推送令牌。未配置提醒时普通请求返回 501，仍允许取消。Go 服务只提供转发，客户端检查能力失败后不会提交推送令牌。

### 计时、送达与撤销

每对设备可有一条提醒订阅。新订阅绑定第一条已启用的中继线路（内置或自托管）。该线路不支持提醒时直接提示，不能将设备令牌转交给下一条线路。用户调整排序后，已有订阅沿用原地址和凭据，停用或替换订阅所用线路不会自动把通知令牌转交给其他服务。每条订阅有一个独立的 [Watch](../Services/relay-cloudflare/src/watch.ts) 保存签发密钥或共享令牌的摘要、订阅标识、设备推送令牌、最后心跳、期限和当前失联事件标识。Mac 每次成功发送后等待约 60 秒再发送，网络暂不可用时一分钟后重试。服务按收到心跳的时刻计算，连续 180 秒未收到后通过 [Alarm](https://developers.cloudflare.com/durable-objects/api/alarms/) 再次核对最新状态。先持久化失联标记再尝试推送，重复闹钟不会重复发送。同一次失联最多尝试一次，推送失败或异常中断时可能漏报。收到新心跳后才重新启用提醒。连续 7 天没有心跳后清理。短期令牌续期不改变订阅。签发密钥或对应的共享令牌轮换、关闭签发或关闭提醒后，受影响的旧闹钟执行时清理记录并跳过推送。

退出 Mac 应用会停止发心跳并保留订阅，可能触发失联提醒。主动停用、撤销配对、替换线路时停止本机计时并尝试取消原订阅。iPhone 单选直连并保存也会尝试取消。无法确认远端清理时仍可能收到一次提醒。取消后下一次心跳无法续订，必须重新在两端启用。

## 5. 验收与后续范围

- `make test` 检查[配置和封装](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/RelayLinkTests.swift)，包括握手封装、方向与顺序校验、帧大小及 WSS 限制。
- `make test-mac` 包含[iPhone 选路测试](../Tests/CaffeinateMacTests/RemoteRouteTests.swift)和[多工作站切换](../Tests/CaffeinateMacTests/RemoteStoreTests.swift)。如需验证真实托管线路，设置 `TEST_RUNNER_CAFFEINATE_HOSTED_TEST_FILE` 为仅本人可读的中继令牌文件路径，再运行该命令。测试在本机首选中继不可达时改走托管线路，恢复直连后切回，再关闭直连验证重连。
- `make test-relay` 运行 [Go 测试](../Services/relay/relay_test.go)、竞态检查和 [Swift 与 Go 回环互通](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/LANIntegrationTests.swift)。覆盖两台手机独立连接、直连停用后中继仍可用、停用线路取消未执行的命令、撤销信任、锁屏回执中断后恢复直连且只执行一次、拒绝错误令牌和中继重启后重新登记。Swift 回环使用模拟 Mac 与本机临时端口。
- `make test-cloudflare` 在本机 workerd 运行同组中继测试和订阅生命周期测试，同时检查自动签发、路由隔离、对象休眠、闹钟、APNs 模拟响应和构建预检。`make test-worker-interop` 的自动配置用例先经直连交换配置，关闭直连后让两端分别领令牌，重新认证、查询状态并验证订阅、心跳和取消。
- 公网测试需显式开启。对已启用签发和提醒的内置服务，运行 `CAFFEINATE_TEST_PUBLIC_ISSUE=1 swift test --package-path Packages/CaffeinateCore --filter LANIntegrationTests.testAutomaticHostedRelayAfterOfflinePairing` 使用临时身份和随机线路，查询模拟状态及订阅状态，不提交 APNs 设备令牌。旧版共享令牌互通测试 `LANIntegrationTests.testHostedRelayStatusAfterDirectPairing` 仍通过 `CAFFEINATE_HOSTED_TEST_FILE` 指定私有令牌文件。
- 真机验收需使用设备信任的 WSS 证书，依次验证局域网、私有网络、中继和返回直连。停掉中继后检查 Mac 本地策略和可达的直连路径。分别记录线路、状态与失败原因，避免记录凭据。

**定位 CI 超时。** [工作流](../.github/workflows/ci.yml) 将 Go 竞态测试、Worker 预检和两组 Swift 互通分开执行。可用 `make test-go-interop` 单独复现 Swift 与 Go 互通，或先运行 `make test-worker` 再用 `make test-worker-interop` 复现 Worker 互通。两组互通在 CI 中分别限时 4 分钟和 3 分钟，日志实时显示 XCTest 用例。测试进程只使用临时凭据和本机回环地址。

[测试辅助程序](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/RelayFixtureTests.swift) 最多等待 5 秒取得完整的监听地址。停止时先发 SIGTERM，3 秒内仍未退出才向该测试子进程发 SIGKILL，并最多等待 2 秒回收。需要强制停止时用例会失败，日志包含出错阶段和经过脱敏的子进程输出。运行 `swift test --package-path Packages/CaffeinateCore --filter RelayFixtureTests` 可单独验证启动、取消和超时清理。
