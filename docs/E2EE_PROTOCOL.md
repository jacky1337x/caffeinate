# 设备端到端加密协议规范（Caffeinate E2EE v1）

Mac 与 iPhone 在局域网和私有网络上使用 TCP 直连。已配对设备也可通过[内置或自托管 WSS 中继](RELAY_PROTOCOL.md)转发完整的加密封装帧。各条线路共用 [ProtocolMessages.swift](../Packages/CaffeinateCore/Sources/CaffeinateCore/Models/ProtocolMessages.swift) 中的消息和 [E2EESession.swift](../Packages/CaffeinateCore/Sources/CaffeinateCore/Crypto/E2EESession.swift) 中的设备会话。

## 1. 安全目标与威胁模型

假设网络和转发服务均不可信。设计覆盖下列情形。

- 被动窃听者（嗅探 TCP 流量获取 Mac 锁屏状态或控制指令）
- 主动中间人（ARP 欺骗 / 伪造 Bonjour 服务冒充 Mac 或 iPhone）
- 未配对同网段设备尝试发送恶意锁屏或防休眠指令
- 报文重放、乱序注入或篡改攻击

协议使用 Apple 平台的 CryptoKit。

- **长期身份密钥**：`Ed25519`（`Curve25519.Signing`），持久保存于各自设备的 Apple Keychain（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）。
- **会话密钥协商**：每次设备握手生成全新临时 `X25519` 密钥对（`Curve25519.KeyAgreement`），为应用消息提供**前向保密（Forward Secrecy）**。
- **密钥派生**：`HKDF-SHA256`，分别为 `Client -> Server` 和 `Server -> Client` 派生两把独立的 256-bit 对称密钥。
- **对称认证加密**：`ChaCha20-Poly1305` AEAD。每个方向分别维护 64 位序号，认证数据和 nonce 见第 4 节。

**强制边界。** 双端均校验对端固定的身份公钥。已信任设备的公钥不一致时立即断开。握手完成前拒绝应用帧，完成后拒绝明文握手帧。任何远程命令都只能在认证成功后执行。身份固定、握手和消息序号等要求不能因选择另一条传输路径而放宽。

---

## 2. 局域网服务发现（Bonjour）

- 服务类型：`_caffeinate._tcp`，域：`local.`
- TXT Record 包括四个字段。
  - `id`：Mac 的持久 `UUID`
  - `fp`：Mac Ed25519 公钥指纹（`SHA256(pubKey)` 前 8 字节格式化为 `XXXX-XXXX-XXXX-XXXX`）
  - `v`：协议版本（`"1"`）
  - `name`：Mac 主机显示名

服务发现仅用于定位。名称、地址、TXT 指纹都不能替代设备身份校验。默认端口由系统分配，也可在 Mac 指定 1024–65535 的固定直连端口。Bonjour 广播与 TCP 明文握手会暴露部分标识。中继不转发 Bonjour，设备在交给中继前已封装加密整个握手。

---

## 3. 带外配对（QR Code / Pairing URI）

首次配对仅允许 TCP 直连。Mac 端开启配对模式时，生成有效期 5 分钟的一次性 32 字节随机配对密钥 `pairingSecret`，并将配对载荷编码为 URI。

```text
caffeinate://pair?v=1&p=<Base64URL(JSON(PairingPayload))>
```

`PairingPayload` 携带以下字段。

- `version`: `1`
- `serverId`: Mac UUID
- `serverName`: Mac 名称
- `serverIdentityPublicKey`: Mac 的 32 字节 Ed25519 公钥，由用户从目标 Mac 获取，供首次身份固定使用
- `pairingSecret`: 32 字节一次性 CSPRNG 配对凭证
- `hostHint` / `portHint`: 局域网 IPv4 与监听端口提示（用于 mDNS 受限或跨网段直连兜底）
- `expiresAt`: 过期时间戳（Unix 秒）

首次配对时，Mac 保存手机记录后才确认并清除当前配对会话。手机保存 Mac 记录后才将连接标为已认证。两端各自确认写入，某一端失败时另一端可能已保存记录。已配对设备再次连接时按已固定身份认证，无需重复扫码。取消或过期后应重新生成配对码。配对 URI 含一次性凭证，禁止将其写入日志、配置、工单或截图样例。

---

### Mac 身份恢复与撤销

主应用和用户服务在取得会话锁后读取同一份[身份与配对记录](../Packages/CaffeinateCore/Sources/CaffeinateCore/Crypto/IdentityKeyStore.swift)。主应用首次使用时可以创建身份，后台服务只恢复已有身份。若曾成功读取的记录消失、数据损坏或访问被拒，暂停远程连接并提示检查钥匙串，本地电源管理保持可用。旧安装若在首次记录存在标记前已同时丢失身份、设备记录与偏好，无法据此找回配对。

Mac 撤销信任时立即移出内存允许列表并断开对应连接。若钥匙串写入失败，暂存待撤销设备的 UUID，下次启动时先过滤再尝试写回。可在控制台重试，写入成功后清除标记。已认证设备的最近连接时间属于可选信息，更新失败不改变已固定的身份。

## 4. 帧格式（Wire Framing）

[传输适配器](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/FrameLink.swift)在两种传输上使用相同的二进制帧。TCP 直接发送带长度前缀的帧。中继路径将每个完整帧封装成一条 WebSocket 二进制消息。外层序号从握手开始，与下文应用序号独立。

```text
+------------------+---------------+-------------------------+
| Length (4B BE)   | Type (1B)     | Payload (Length - 1 B)  |
+------------------+---------------+-------------------------+
```

- [WireFraming](../Packages/CaffeinateCore/Sources/CaffeinateCore/Crypto/WireFraming.swift) 的 4 字节大端长度值为 `1 + payload.count`。帧体含类型字节，范围为 1 到 1,048,576 字节，长度前缀另计。
- `Type = 0x01`（`handshake`）为 UTF-8 JSON 编码的 `HandshakeMessage`，仅允许在握手完成前收发。认证完成后收到该类型立即断连。
- `Type = 0x02`（`encryptedApp`）为加密应用记录，仅允许在握手完成后收发。解密后按 `WireMessage` 解码。帧内 JSON 的日期采用 Unix 毫秒，配对 URI 的 `expiresAt` 采用 Unix 秒。

```text
+------------------+-------------------------------+--------------------+
| Seq (8B BE)      | Ciphertext (N bytes)          | Poly1305 Tag (16B) |
+------------------+-------------------------------+--------------------+
```

- **Nonce**（12 字节）：`0x00000000 || Seq (8B BE)`
- **AAD**：`Seq (8B BE) || TranscriptDigest (32B)`
- **严格防重放**：接收端维护 `expectedReceiveSequence`（初始 0），要求每帧 `Seq == expectedReceiveSequence`，验证 AEAD 通过后递增。任何不匹配或校验失败立即断开连接。

---

## 5. 四步双向认证握手流程

下图描述设备端交换的内层帧。经中继连接时，Mac 只接受指定手机的已固定 ID 和公钥，拒绝含 `pairingProof` 的握手。即使 Mac 同时开放直连配对，中继通道也无法消费配对码。[并发选路](RELAY_PROTOCOL.md#已配对设备的并发选路)时，每个候选独立执行完整握手，使用各自的临时密钥和消息序号。

```mermaid
sequenceDiagram
    participant C as iOS Client
    participant S as macOS Server

    Note over C: 生成临时 X25519 (cEph) 与 32B cNonce
    C->>S: [0x01] ClientHello(clientId, cIdPub, cEphPub, cNonce, optional pairingProof)
    Note over S: 检查 clientId 在信任列表(且 cIdPub 匹配)<br/>或验证 pairingProof == HMAC-SHA256(pairingSecret, ...)
    Note over S: 生成临时 X25519 (sEph) 与 32B sNonce<br/>Transcript = SHA256("Caffeinate-Handshake-v1|" || ...)
    S->>C: [0x01] ServerHello(serverId, sIdPub, sEphPub, sNonce, Sign_sId(Transcript))
    Note over C: 校验 sIdPub == 本地 Pinned 公钥<br/>校验 ServerSignature<br/>计算 ECDH + HKDF 双向密钥
    C->>S: [0x01] ClientAuth(Sign_cId(SHA256(Transcript || "|client-auth-v1")))
    Note over S: 校验 ClientSignature<br/>若为新配对则保存客户端公钥并清除配对会话
    S->>C: [0x01] ServerReady(pairedNow)
    S-->>C: [0x02] Encrypted(WireMessage.statusUpdate(MacPowerSnapshot))
    C->>S: [0x02] Encrypted(WireMessage.command(syncId, .getStatus))
    S-->>C: [0x02] Encrypted(WireMessage.commandResult(syncId, ok, snapshot))
    Note over C: 核对回执、目标设备与固定公钥，仅在选中的会话开放控制
    C->>S: [0x02] Encrypted(WireMessage.command(reqId, .lockScreen))
    S-->>C: [0x02] Encrypted(WireMessage.commandResult(reqId, ok, snapshot))
```

**重连候选的权限。** [客户端](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/CaffeinateClient.swift)在握手后只允许候选发送 `getStatus`。初始快照和主动推送都不能替代本连接上请求 ID 匹配、`ok` 为真且设备 ID 正确的回执。接管时 `acceptReconnect()` 确认连接仍处于认证状态，并在[信任存储](../Packages/CaffeinateCore/Sources/CaffeinateCore/Crypto/IdentityKeyStore.swift)内复核固定公钥。只有选中的连接可更新最近连接记录、发送控制命令或在直连上请求内置中继配置。撤销配对后，在途候选不能恢复信任。

### 密钥派生细节
- `sharedSecret = X25519(localEphemeralPriv, peerEphemeralPub)`
- `salt = SHA256(clientNonce || serverNonce)`
- `clientToServerKey = HKDF-SHA256(ikm: sharedSecret, salt: salt, info: "Caffeinate-v1-C2S|" || Transcript, L: 32)`
- `serverToClientKey = HKDF-SHA256(ikm: sharedSecret, salt: salt, info: "Caffeinate-v1-S2C|" || Transcript, L: 32)`

## 6. 现状 · 应用消息、回执与时间

[服务端](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/CaffeinateServer.swift) 在认证后推送初始状态。此后的主动更新使用 `statusUpdate`，不需要对应的命令。普通命令以 UUID 类型的 `requestId` 关联结果，响应携带 `ok`、可选消息及 `MacPowerSnapshot`。消息模型由 Swift Codable 类型定义，上图是逻辑顺序示意。

| 命令 | 现有响应及含义 |
| --- | --- |
| `getStatus` | 刷新并返回 Mac 快照。时间戳标记快照生成时刻 |
| `setAwake` | 请求切换模式，可带持续时间及策略。涉及管理员授权时，返回结果可能早于系统设置生效 |
| `lockScreen` | Mac 按策略预挂载保活屏并尝试调用锁屏，调用入口不可用时返回失败。已锁屏或正在处理时不重复提交。成功回执仍需结合目标 Mac 的新快照确认 `isScreenLocked` |
| `setAutoRevertOnBattery` | 更新电池保护偏好。远程入口必须遵守与本地相同的清理要求 |
| `setWorkDisplay(id: UUID, mounted: Bool, revision: UUID)` | 请求挂载或卸载一块工作虚拟屏。Mac 核对修订号和当前条件，回执附带快照。挂载后以 `state == "online"` 确认在线 |
| `ping` | 传输层单独处理，返回携带 nonce 与服务端时间的 `pong`。它不产生普通的 `commandResult` |

[客户端](../Packages/CaffeinateCore/Sources/CaffeinateCore/Transport/CaffeinateClient.swift) 的普通 `sendCommand` 默认等待 8 秒。请求超时只能说明未收到匹配结果。客户端每个候选的建连与握手共用 10 秒超时，服务端握手超时也为 10 秒。握手后的状态查询单独计时。

**锁屏反馈。** 发送时提示正在提交。收到成功回执且仍未锁定时，iPhone 最多再等 6 秒。确认前断线或等待超时，显示结果未知。Mac 在 4 秒内没有观测到锁定时重新采样，仍未锁定则撤回预挂载。重连后等待新的状态快照，不自动重发命令。离线界面见[交互规范](UI_DESIGN.md)。

**连接生命周期。** 立即重连时，旧连接的异步回调只属于原连接。iOS 切换设备时清空上台 Mac 的摘要。进入后台会断开连接并取消候选，返回前台重新连接时须再次认证并查询状态。前台网络变化时先在原会话上检查状态，只有新连接需要重新握手。撤销信任与服务端握手在同一队列处理，并关闭对应连接。Mac 在主线程执行已排队的命令前会再次核对服务实例和设备信任。

**未知读数。** `MacPowerSnapshot` 的可选字段 `lockStateKnown`、`lidStateKnown`、`powerSourceKnown` 分别说明锁屏、上盖与供电是否已知。字段显式为 `false` 时忽略对应旧布尔值，不能由未知读数确认锁屏、推断开盖、电池或保活成功。缺失时按旧版数据解释。新客户端计算的虚拟屏状态可为 `unknown`，不改变握手或帧版本。

**语言与兼容性。** 已有命令和枚举的编码值保持不变。iPhone 根据命令结果和本机语言显示操作反馈。`MacPowerSnapshot.systemSleepStateKnown` 为可选字段，显式为 `false` 时显示未知。可选的 `displayListKnown` 显式为 `false` 时表示读取失败，不据此推断零外屏。可选的 `virtualDisplayConnecting` 和 `virtualDisplayFailed` 分别表示保活屏挂载中和失败。旧快照缺少这些字段仍可解码。诊断报告与系统睡眠通知只留在本机。事件的可选 `context` 携带电量、显示器数量、操作类型等数据。新客户端用这些数据在本机生成文案，旧事件缺乏细节时按事件类型显示概要。保留原有 `title`、`detail` 供旧客户端使用。

### 6.1 工作虚拟屏的能力与快照

[MacPowerSnapshot](../Packages/CaffeinateCore/Sources/CaffeinateCore/Models/PowerModels.swift) 增加两个可选字段。只有当前已认证 Mac 的快照同时携带 `workDisplays`（`[WorkDisplayStatus]`）与 `workDisplayRevision`（UUID），iPhone 才提供工作屏控制。空数组表示当前没有可列出的工作屏。任一字段缺失时显示功能不可用，不向旧版 Mac 发送它无法解码的新命令。旧版 iPhone 可忽略新增字段，保留原有控制。握手和 Bonjour 协议版本仍为 1。

| 每条 `WorkDisplayStatus` 的字段 | 含义 |
| --- | --- |
| `id`、`name` | 工作屏配置的稳定 UUID 和显示名称。操作使用 UUID，名称仅用于展示 |
| `width`、`height`、`refreshRate`、`hiDPI` | 旋转后的目标输出像素、目标刷新率（Hz）和 HiDPI 请求。实际显示模式需在 Mac 核对 |
| `state` | `saved` 已保存、`connecting` 等待上线、`online` 已确认在线、`failed` 挂载失败或意外断开 |
| `displayID` | 可选的临时 UInt32 标识，仅在线时提供。iPhone 用它将名称对应到 `displays` 中的虚拟屏 |
| `canMount`、`canUnmount` | 布尔值，分别提示当前是否可申请挂载或卸载。执行时 Mac 仍会重新检查 |

[工作屏管理器](../Apps/CaffeinateMac/System/WorkDisplayManager.swift)为整组工作屏维护一个运行时修订号，配置或挂载状态等发生变化时生成新的 UUID。它与命令的 `requestId`、JSONC 文件修订号分别使用。已挂载工作屏继续报告挂载时的配置，外部编辑或删除配置后仍可识别并卸载原屏。自动保活屏由合盖策略单独管理，`virtualDisplayActive` 只报告保活屏状态。

### 6.2 工作屏操作与确认

1. [iPhone](../Apps/CaffeinateiOS/App/RemoteStatus.swift)按本机收到最近有效快照的时间计算新鲜度。满 15 秒没有新快照时，工作屏状态显示未知并停用操作。可用 `getStatus` 刷新。仅 `saved` 或 `failed` 且 `canMount` 为真时可申请挂载。仅 `online`、有 `displayID` 且 `canUnmount` 为真时可申请卸载，发送前需用户确认。
2. [发送端](../Apps/CaffeinateiOS/App/RemoteStore.swift)核对当前连接、目标 Mac、固定身份、快照与操作有效性。命令带上工作屏 `id`、期望的 `mounted`（挂载为 `true`，卸载为 `false`）和所见的 `workDisplayRevision` 作为 `revision`。此命令不能创建、编辑、删除配置或操作保活屏。
3. [Mac](../Apps/CaffeinateMac/App/AppState.swift)刷新遥测与工作屏状态，检查修订号、配置有效性和磁盘版本。挂载须符合供电保护、容量和配置要求。合盖或盖板状态未知时，若无法确认卸载后还有实体外屏、在线保活屏或其他在线工作屏，Mac 拒绝远程卸载。iPhone 的确认不能代替 Mac 本地的风险确认。
4. `ok == true` 表示 Mac 接受请求。工作屏仍可能处于 `connecting`，后续通过状态推送或查询确认。Mac 刷新时若挂载已等待至少 5 秒仍未上线，按失败处理。卸载会释放实例，保留仍在配置文件中的条目。拒绝时根据新快照重新判断可用操作，不自动重试。
5. 回执前超时、断线或进入后台时，iPhone 标记操作结果未知，已发出的命令仍可能在 Mac 上执行。对同一台 Mac，须取得新一轮 `getStatus` 的匹配回执才能恢复工作屏操作。重连、刷新和切换设备会使旧页面上尚未发送的请求失效，客户端不自动补发。

### 6.3 只读监控摘要

Mac 上明确开启分享后，已认证设备收到的 `MacPowerSnapshot` 可含 `monitoring`。旧版 Mac 或未分享时省略该字段，旧版客户端可以忽略它。[监控摘要](../Packages/CaffeinateCore/Sources/CaffeinateCore/Models/MonitoringSummary.swift)沿用现有状态推送与回执，没有新增远程命令。摘要只传汇总值，不携带任务 ID、来源、标题、消息、网络接口名或本地活动记录。

| 字段 | 含义 |
| --- | --- |
| `sampledAt` | Mac 端采样时间，Unix 毫秒 |
| `cpuPercent`、`usedMemoryBytes`、`totalMemoryBytes` | CPU 占用率（0–100）、估算已用内存和总内存字节数 |
| `receivedBytesPerSecond`、`sentBytesPerSecond` | 两次采样之间的接收和发送速率，单位为字节每秒。无法计算时省略 |
| `runningTasks`、`waitingTasks`、`failedTasks`、`staleTasks` | 外部工具明确上报的运行、等待处理、失败和报告过期数量。未开启任务上报时整组省略。没有新报告不能推定任务成功、失败或停止 |
| `displayInterruptions` | 本次运行中观测到的外屏中断区间数。同一段时间内多台屏幕缺失可计为一次。与外屏断开台次 `displayDropoutCount` 分开记录 |
| `disconnectedDisplays` | 当前仍未恢复的外屏数量。无法枚举时省略，不能据此认定已恢复 |
| `activeAlerts` | 当前告警代码数组。包括 `displayLoss`、`shieldFailure`、`sleepRestore`、`assertionFailure`、`taskWaiting`、`taskFailed`、`taskStale` 和 `observationGap`。新代码统一提示在 Mac 上查看，不直接展示未知字符串 |

[手机监控区域](../Apps/CaffeinateiOS/Views/MonitoringSection.swift)按 iPhone 本地时间显示最近收到有效快照的时刻。新鲜度采用 Mac 快照生成与采样之间的间隔，加上手机收包后的经过时间，避免直接相减两台设备的时钟。合计满 15 秒或任一间隔为负时，读数及告警都降为未知。断线、切换 Mac、回到前台等待刷新或后续快照撤销分享时，停止展示此前的监控摘要。离线摘要不保留这些读数。

### 6.4 直连时自动配置内置中继

首次配对和已配对设备再次直连时都可执行以下交换。它只使用当前 TCP 会话上的加密应用帧，不修改配对码、握手或 Bonjour 版本，也不依赖互联网。

1. iPhone 发送 `getStatus`。Mac 只在直连成功回执中附加可选的 `commandResult.hostedRelayVersion: 1`。旧版 iPhone 忽略它。字段缺失、版本不支持、请求 ID 或快照设备 ID 不符、查询失败或经中继连接时，新版 iPhone 不发起配置。每次重连重新协商。
2. [iPhone](../Apps/CaffeinateiOS/App/RemoteStore.swift) 接管连接后，若这台 Mac 没有已保存的线路设置，则发送 `hostedRelayRequest(requestId)`。Mac 只接受已协商此能力、仍受信任的直连请求。初始快照、状态广播和普通命令回执均不含线路凭据。
3. [Mac](../Apps/CaffeinateMac/System/RelayProfiles.swift) 先将这台手机的专属配置写入钥匙串，再用相同的 UUID 单独回复 `hostedRelayResult(requestId, configuration)`。重复请求复用已启用的自动配置。开关关闭、无法保存或只有手动线路时，回复中不含配置。旧版共享令牌和自托管凭据不参与交换。
4. iPhone 核对当前连接、请求 ID 和固定身份，仅接受固定内置地址、互不相同的 32 字节登记密钥 `enrollment` 与路由加密密钥 `secret`。配置不能同时携带 `token`。只在本机尚无设置时插入钥匙串，不覆盖用户刚保存的选择。断线、切换设备或撤销配对后，迟到的回复失效。

请求等待 8 秒。未取得配置不影响已认证的直连控制，下次符合条件的直连可以重试。设备各自经 HTTPS 申请临时准入令牌，只有登记密钥交给签发服务。详见[中继协议](RELAY_PROTOCOL.md)。

## 7. 验证范围

`make test-relay` 单独构建 Go 中继，运行竞态检查及 Swift 与 Go 的回环互通测试。覆盖多手机并发、服务重启、经中继不能协商自动配置和切回直连时的重新认证。`make test-cloudflare` 在本机 workerd 运行同组互通用例，检查离线配对后两端分别领令牌、关闭直连后重新认证和对象休眠恢复。可选的 HTTPS 订阅和心跳独立于设备会话。元数据与真机验收见[中继协议](RELAY_PROTOCOL.md)。

`make test` 运行[会话测试](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/E2EESessionTests.swift)和[环回与快照兼容测试](../Packages/CaffeinateCore/Tests/CaffeinateCoreTests/LANIntegrationTests.swift)。环回使用本地 TCP、内存信任存储和模拟的 Mac 命令处理器，关闭 Bonjour 广播。覆盖立即重连、锁屏已执行但回执中断后查询状态、撤销信任后关闭活动连接、工作屏挂载与卸载、拒绝旧修订。另核对监控摘要启停、字段白名单、未知与零值的区分，并用旧字段集检查快照解码兼容性。

`make test-mac` 中的 [iPhone 工作屏状态测试](../Tests/CaffeinateMacTests/RemoteWorkDisplayTests.swift)覆盖能力缺失、权限限制、过期快照、回执中断、前台刷新与设备切换。[手机监控状态测试](../Tests/CaffeinateMacTests/RemoteMonitoringTests.swift)验证不同设备时钟下的过期判断、旧采样重复推送、撤销分享、断线和刷新。相机、Keychain、局域网发现、系统锁屏与真实虚拟屏仍需按[路线图](ROADMAP.md)进行跨设备验证。
