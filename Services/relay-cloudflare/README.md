# Caffeinate Cloudflare 中继与失联提醒

这个可选服务在自己的 Cloudflare 账号中运行。默认只转发已配对设备的加密会话。需要 iPhone 失联提醒时，可在同一个 Worker 上启用 `alerts` 模式。客户端继续使用中继协议 v1，也可以独立运行 Go 中继。Mac 可并行登记多条线路，iPhone 按已启用的列表优先级尝试。

## 快速部署

按[中继总览](../README.md)获取源码。在仓库根目录执行 `cd Services/relay-cloudflare`，本页其余命令均在该目录运行。需要 Node.js 22.19+（22.x）、24.11+（24.x）或 26+ 及 npm。建议先运行 `npm run deploy -- --dry-run`。准备发布时可在 macOS 上双击 [Deploy.command](Deploy.command)，或执行下方命令。

```sh
npm run deploy
```

1. [部署脚本](scripts/deploy.mjs)首次运行会用 `npm ci` 安装锁定的依赖。它先构建项目，用本地 `cf` 预检同一份构建产物。仅需预检时运行 `npm run deploy -- --dry-run`，无需账号。
2. 按提示输入 32 位 Cloudflare Account ID。在隐藏输入框中输入有权查看和发布目标账号 Worker 的 API Token，或留空复用已有的 `cf` 登录。可先运行 `./node_modules/.bin/cf auth login` 登录。请将令牌的权限限制在目标账号，授予 Workers Scripts 编辑权限并确保账号支持 SQLite Durable Objects。脚本还需[查询现有 Worker](https://developers.cloudflare.com/api/resources/workers/subresources/scripts/methods/search/)。[cf 认证说明](https://developers.cloudflare.com/cf/get-started/)指出 Global API Key 不受支持。部署脚本不保存输入的 Cloudflare 令牌。
3. 查看目标账号、Worker 名称和模式，确认无误再输入 `y`。发布将目标 Worker 的流量全部切到新版本。默认回车取消。发布可能产生费用。首次发布会检查同名 Worker，遇到已有服务就停止。若发布结果不明确，请先检查 Cloudflare 控制台，避免重复发布。
4. 默认只部署中继。首次发布时会在项目外生成独立的中继准入令牌，保存在 `~/.config/caffeinate/relay/<账号 ID>/production.json`，文件权限为 `0600`。终端只显示文件位置。保管好该文件，后续更新需要使用同一令牌。如有自己的 JSON 文件，设置 `RELAY_SECRETS_FILE` 指向它，字段要求见下文。
5. 使用发布结果确认的 WSS 地址和文件中的 `CAFFEINATE_RELAY_TOKEN` 配置设备。若没有返回地址，到 Cloudflare 控制台确认有效域名后填入 `wss://域名/v1/relay`。不要把 Cloudflare API Token 填入 Mac 或手机的中继设置。

**更新与提醒。** 更新已有 Worker 用 `npm run deploy -- --update`。请确认流量分配和原令牌，普通模式更新会关闭已有的提醒功能。需要提醒时，准备下文的六项配置，设置 `RELAY_SECRETS_FILE`，首次部署用 `npm run deploy -- --alerts`，更新用 `npm run deploy -- --update --alerts`。脚本只接受对应模式所需的 JSON 字段。请勿将服务令牌、推送密钥或账号令牌放入项目。

**自动化。** 通过 CI 的密钥管理功能注入 `CLOUDFLARE_ACCOUNT_ID` 和 `CLOUDFLARE_API_TOKEN`，并配置持久保存的中继密钥文件路径。显式传入 `--yes` 可跳过交互确认，仍须单独指定 `--update` 才能更新已有目标。不要在命令行参数或构建日志中写入令牌。参见 [cf 持续部署](https://developers.cloudflare.com/cf/ci/)。

## 本机验证

以下命令使用项目锁定的 `cf` 和 Vite+，无需 Cloudflare 账号或 Apple 推送密钥。部署流程测试使用临时目录和模拟的 `cf` 命令。

```sh
npm ci
npm run check
npm test
npm run build
./node_modules/.bin/cf deploy --dry-run --prebuilt --mode production
npm run test:hibernate
npm run deploy -- --dry-run --alerts
```

休眠测试会先在本机构建 Worker。两种预检都不上传版本。推送测试使用临时签名密钥和模拟响应，公网连接和实际 APNs 送达需在部署后另行验证。

## 域名和设备接入

可使用部署后确认生效的 `workers.dev` 地址，也可绑定自有域名。要绑定自有域名，在目标账号选择已激活的域名区域和未占用的主机名。打开目标 Worker 的 **Settings → Domains & Routes → Add → Custom Domain**，输入主机名并核对 DNS 变更。不要覆盖现有服务。已有 CNAME 的主机名不适用。等证书签发并生效后，再在设备上配置新地址。详见 [Cloudflare 自定义域名](https://developers.cloudflare.com/workers/configuration/routing/custom-domains/)。

托管服务运营方使用独立的 `caffeinate-hosted` Worker，关闭 `workers.dev`，并显式设置 `CAFFEINATE_HOSTED_DOMAIN` 为自己管理的完整主机名。`hosted` 和 `hosted-alerts` 均支持配对后的自动签发，后者另支持失联提醒。上面的自托管部署脚本只支持 `production` 和 `alerts`，不会使用这个域名，也不开放签发接口。

设备端填写 `wss://relay.example.com/v1/relay`，将示例域名换成实际域名。支持提醒时还要允许同一域名的 `POST /v1/watch`。中间代理需保留 WebSocket Upgrade 和 Authorization，避免登录页、重定向和敏感请求记录。更新后核对域名绑定与路由。

按[设备接入步骤](../README.md#将一条线路接入设备)先直连配对，再为每台手机配置自托管线路。部署不会自动授权或同步凭据。

## 手动配置与 APNs

[cloudflare.config.ts](cloudflare.config.ts) 声明一个名为 `caffeinate-relay` 的 Worker，以及使用 SQLite 的 `Relay` 和 `Watch` 两个 Durable Object 类。部署前核对账号、现有同名 Worker 和流量分配。快速部署只支持预设名称。自行更名时同步修改两处绑定的 `worker` 值并使用下方手动发布命令。**两种模式指向同一服务**，切换模式会更新原来的 Worker。

用密码管理器生成强随机准入令牌，例如将 32 个随机字节编码为 64 位十六进制。一个部署的所有客户端共用 `CAFFEINATE_RELAY_TOKEN`，允许 32–128 个 ASCII 字母、数字、下划线或连字符。只向可信设备分发。每台手机的路由密钥由 Mac 另行生成，不能交给服务端。

在仓库外准备仅部署用户可读的 JSON 文件，使用顶层对象，每项都是下表中的键和对应的字符串值。将环境变量 `RELAY_SECRETS_FILE` 设为该文件的绝对路径。快速部署要求普通文件、权限 `0600`、大小不超过 16 KiB。只放本次部署需要的字段。不要把值写入命令行、应用 JSONC、URL、仓库或日志。参见 [cf 部署与密钥文件](https://developers.cloudflare.com/cf/projects/)。

| 键 | 用途 |
| --- | --- |
| `CAFFEINATE_RELAY_TOKEN` | 两种模式都需要的服务准入令牌，独立于部署所用的 Cloudflare 账号凭据 |
| `APNS_ENVIRONMENT` | 仅提醒模式需要。按 iOS 签名与推送环境选择 `sandbox` 或 `production`，每个部署只支持一种 |
| `APNS_TOPIC` | iOS 应用实际签名使用的 Bundle ID |
| `APNS_TEAM_ID`、`APNS_KEY_ID` | Apple 开发者团队标识和推送签名密钥标识，各 10 个大写字母或数字 |
| `APNS_PRIVATE_KEY` | Apple 推送签名密钥文件的完整 PKCS#8 PEM 文本，保留首尾标记，JSON 字符串中用 `\n` 表示换行 |

提醒模式需在 Apple 开发者账号中为相应 App ID 开通 Push Notifications，使用匹配的描述文件和[令牌签名密钥](https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns)。设备推送令牌由 iPhone 在用户订阅时提供，不放入部署文件。

开发签名通常使用 `sandbox`，TestFlight 和正式分发使用 `production`，以实际应用签名的 `aps-environment` 为准。请确保密钥对应正确的环境和应用主题。只有具备该应用推送授权的团队才能提供匹配的签名密钥。没有这项权限时，请部署普通中继。

## 手动发布

以下命令在本目录执行。先通过 `./node_modules/.bin/cf auth login` 登录指定账号。没有 `--dry-run` 的发布命令会更新线上服务，可能创建资源并产生费用。

**只转发加密会话**时，文件中只放 `CAFFEINATE_RELAY_TOKEN`。

```sh
./node_modules/.bin/cf deploy --mode production --secrets-file "$RELAY_SECRETS_FILE"
```

**同时支持失联提醒**时，文件中需要全部六项。先检查提醒模式的构建，核对通过后再发布。

```sh
npm run build -- --mode alerts
./node_modules/.bin/cf deploy --dry-run --prebuilt --mode alerts
./node_modules/.bin/cf deploy --prebuilt --mode alerts --secrets-file "$RELAY_SECRETS_FILE"
```

### 更新托管服务的自动签发与提醒配置

以下命令仅供托管服务运营方使用。先核对域名、Worker 和流量分配。保留 `CAFFEINATE_RELAY_TOKEN` 以兼容原有手动线路。在私有部署文件中增加独立的 `CAFFEINATE_ISSUER_KEY`，使用密码学安全随机源生成 32 字节并编码为 64 个小写十六进制字符。切勿复用旧令牌或将签发密钥分发给客户端。普通更新应保留此密钥。

`hosted` 需要以上两项。使用 `hosted-alerts` 时还需上表五项 APNs 设置，共七项。TestFlight 选 `production`，主题为实际签名的 iOS Bundle ID。建议在 [Apple Developer](https://developer.apple.com/help/account/keys/create-a-private-key/) 创建仅授权该主题的生产密钥。

```sh
export CAFFEINATE_HOSTED_DOMAIN=relay.example.com
npm run build -- --mode hosted-alerts
./node_modules/.bin/cf deploy --dry-run --prebuilt --mode hosted-alerts
./node_modules/.bin/cf deploy --prebuilt --mode hosted-alerts --durable-objects-code-update-mode deferred --secrets-file "$RELAY_SECRETS_FILE"
```

发布后用独立测试线路验证自动签发、续期、加密转发、`inspect`、订阅、首次心跳和取消。实际送达还需在允许通知的 iPhone 上测试。切回 `hosted` 前先取消已有订阅并核对线上密钥，避免无故中断提醒。

### 自动签发的范围

使用内置线路时，客户端在配对后自动获取准入令牌，无需填写运营方令牌。两端共享每对设备独有的随机登记种子。此种子与会话的路由加密密钥分开，服务只会收到前者。客户端通过 HTTPS 向 `/v1/issue` 发送空的 POST 请求，在 `Authorization` 请求头使用 `Enrollment` 方案和 64 位小写十六进制种子。不得记录这个头或完整响应。服务返回不可缓存的 JSON，含 `version`（1）、`token` 和 `expiresIn`（3600 秒）。

- 服务对原始 32 字节种子取 SHA-256 得到唯一允许的路由。提醒标识为 UTF-8 文本 `caffeinate/watch/auto/v1` 拼接小写十六进制路由后取 SHA-256。两项摘要均用小写十六进制传输。服务能够关联这对设备的中继和提醒活动。
- [签发与校验](src/admission.ts)使用 HMAC-SHA256。每次 WebSocket 升级及提醒请求检查有效期。续期沿用同一中继对象和订阅，已建立的会话不会因跨过有效期而主动断开。签发密钥轮换会使旧短期令牌无法再次准入，新请求使用新的分区，旧订阅在闹钟触发时清理。服务令牌轮换仅影响旧式手动线路。
- 签发接口允许匿名提交随机种子，不验证设备来源。设备配对、固定身份核对与端到端加密仍由客户端负责。服务不保存种子或逐对撤销名单。若种子外泄，持有者可持续为原线路续期。应停用旧线路，撤销受影响的配对并使用新种子。
- `ISSUE_LIMIT` 使用 [Cloudflare Rate Limiting](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/)，按来源 IP 每 60 秒 30 次，各节点独立近似计数。部署前确认命名空间 `879201` 未与账号内其他限流策略共用。超限返回 429 并建议等待 60 秒，来源地址、签发密钥或限流服务不可用时返回 503。自托管的两个模式均返回 404。

## 启用和停止提醒

1. 在 iPhone 将具备提醒能力的内置或自托管 Worker 排在已启用的中继首位，保存后重新进入该 Mac 的「连接设置」，点「开启失联提醒」并允许系统通知。应用先检查同域名的 `POST /v1/watch` 支持情况。只转发模式下订阅会返回 501。
2. 已有订阅不会随线路排序自动迁移。换线前先关闭旧线路上的提醒，再在新线路上订阅。在 24 小时内到 Mac 的「控制台」→「网络与中继」中，为这台 iPhone 打开「发送心跳以启用失联提醒」。Mac 确认订阅后立即发送首次心跳，此后正常联网时约每 60 秒发送一次。心跳独立于 WebSocket 会话，手机无需一直保持连接。未收到首次心跳的订阅到期后清理，不触发通知。
3. 最后一次有效心跳后至少 180 秒仍未收到新心跳时，服务先记录本次失联，再尝试发送一次通知。恢复心跳后才允许下一次失联提醒。告警调度和 [APNs 送达](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns)都可能延迟，推送设置 120 秒有效期。本次发送失败不会反复补发。连续 7 天没有心跳，订阅到期。

**提醒只表示暂时无法联系 Mac。** 退出 Mac 应用、休眠、断网或服务异常都可能造成心跳中断。通知无法判定 Mac 的电源状态或任务结果。服务本身失效也可能导致没有通知。

停用前可在 iPhone 取消订阅，或在 Mac 关闭该手机的心跳。iPhone 更换中继或改为仅直连并保存时，会尝试取消原订阅。关闭 Mac 中继、移除线路或撤销信任也会停止相应的本机心跳并尝试取消订阅。退出 Mac 应用会保留订阅，下次启动时尝试恢复。离线时若无法确认取消，旧订阅仍可能发出一次提醒，应在另一端核对。重新订阅后，需要在 Mac 再次启用心跳。

轮换服务令牌或更换服务前，先通过旧地址取消提醒，再更新服务和两端的配置。服务令牌参与 Durable Object 分区，换令牌后新请求无法访问旧订阅。旧闹钟触发时会核对当前令牌摘要，发现不匹配会清理并跳过发送。切回只转发模式前也应先取消订阅，单独核对并清理线上不再使用的推送密钥。

## 排查与数据范围

- 手动令牌对应一个 `Relay`，最多登记 64 条路由，同时最多 144 条连接。自动签发的每对设备限一条路由、四条连接（含正在握手的连接）。每条路由允许一台 Mac 与一台手机。首条消息限 1 KiB 和 5 秒，二进制消息上限为 1,048,608 字节。休眠后从仍然存活的 WebSocket 附件恢复路由，实际断线后必须重新认证。服务不保存或重放业务帧。
- 401 时检查服务令牌，503 时检查连接数与服务状态。`offline` 表示 Mac 尚未登记，`busy` 表示该角色已被占用，`capacity` 表示路由已满。提醒未送达时核对双方开关、首次心跳、iOS 授权、签名环境、Bundle ID 和推送密钥。
- 服务可观察来源地址、时间、流量大小、角色和稳定路由标识。提醒功能另用独立标识访问每对设备的 `Watch`，保存服务准入令牌或签发密钥的摘要、订阅 ID、APNs 设备令牌、上次心跳、到期时间及当前失联事件 ID。通知内容只有固定标题、本地化文案键和提示音，不含主机名、设备状态、任务或命令。当前配置关闭 Worker Observability，域名代理、平台和运维日志仍需由部署者检查。

## 估算用量

一对设备全天正常发送心跳，按每分钟一次估算，每天约 1,440 次 Worker 请求和 1,440 次 `Watch` RPC。每次更新一条订阅并调用一次 `setAlarm()`，按两行写入估算，每天约 2,880 行。30 天约为 43,200 次心跳、86,400 行写入。多对设备按启用心跳的对数相乘。未启用提醒时没有这部分周期用量。

还要另计订阅、重连、告警触发、数据读写及计算用量。WebSocket 升级计入 Worker 请求。Durable Object 的入站 WebSocket 消息按 20 条折算一次计费请求，发送到设备的消息不计该项。例如每天收到 20,000 条消息约折算 1,000 次请求。空闲且满足休眠条件时可节省运行时长费用。

按当前 [Workers 计价](https://developers.cloudflare.com/workers/platform/pricing/)和 [Durable Objects 计价](https://developers.cloudflare.com/durable-objects/platform/pricing/)，免费方案的 Worker 请求、Durable Object 请求及 SQLite 写入行数各有每天 100,000 的额度，另有 CPU、时长、读取和存储限制。按上述估算，35 对设备全天发送心跳仅这一项就约写入 100,800 行。以账号下全部服务的实际用量核算，超出免费额度可能中断连接或提醒。上线前查看最新价格，并在控制台跟踪实际消耗。
