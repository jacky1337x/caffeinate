# Caffeinate 自托管中继

这是单实例 Go 服务，供已经直连配对的 Mac 和 iPhone 跨网络使用。Mac 为每台手机的每条已启用线路保持一条出站连接，iPhone 按需接入。服务只在内存中维护活动路由，重启会断开全部通道。Mac 会重新登记，手机重新连接后需要再次认证。无需官方账号、数据库或云端注册。

## 云服务器和函数平台

在腾讯云轻量应用服务器、CVM 或其他可长期运行 Go 进程的服务器上，可按下文部署单个实例。将同一路由的 Mac 和 iPhone 指向该实例，并提供设备信任的 WSS 地址。此实现只转发加密会话，不提供失联推送。

腾讯云 SCF 暂无可直接上传的适配包。[Web 函数支持 WSS](https://cloud.tencent.com/document/product/583/63406)，但[多并发调度](https://cloud.tencent.com/document/product/583/123892)可能把两端连接分散到不同实例。单实例内存中的路由表无法跨实例转发。另需处理默认 256 KB 包限制与定时断连。不要直接把这个单进程服务作为可自动扩缩容的云函数使用。

## 构建与运行

按[中继总览](../README.md)获取源码。需要 Go 1.23 或更新版本。在仓库根目录执行下列命令，后续步骤均在 `Services/relay` 目录中进行。`-race` 检查需要支持竞态检测的平台、启用 cgo 和可用的 C 编译器。

```sh
cd Services/relay
go mod download
go test ./...
mkdir -p ./build
go build -trimpath -o ./build/caffeinate-relay .
go test -race ./...
go vet ./...
```

用密码管理器生成随机的服务准入令牌，例如 32 个随机字节编码成 64 位十六进制字符串。服务接受 32–128 个 ASCII 字母、数字、下划线或连字符。通过服务管理器注入环境变量 `CAFFEINATE_RELAY_TOKEN`，同一实例的客户端共用该令牌。不要把值放入命令行参数、配置仓库、URL 或日志。

如需在终端试运行，可以用 OpenSSL 在仓库外生成令牌。下列命令仅用于首次初始化，若文件已存在则停止写入。请将此文件放在受保护的目录中，保留一份安全备份。

```sh
mkdir -p "$HOME/.config/caffeinate"
(umask 077; set -C; openssl rand -hex 32 > "$HOME/.config/caffeinate/relay.token")
```

从文件读取令牌，按下面两种方式之一启动服务。长期运行时建议使用独立服务用户，由服务管理器按需读取凭据并负责重启。

```sh
export CAFFEINATE_RELAY_TOKEN="$(cat "$HOME/.config/caffeinate/relay.token")"
```

**直接提供 WSS** 时，使用与服务器域名匹配、设备信任的证书链和对应的 PEM 私钥。以下命令假设已注入令牌。

```sh
./build/caffeinate-relay -listen :8787 \
  -cert /etc/caffeinate/fullchain.pem -key /etc/caffeinate/privkey.pem
```

客户端地址示例为 `wss://relay.example.com:8787/v1/relay`。更新证书或令牌后重启服务。令牌更换后也要同步更新设备配置。

**同机反向代理终止 TLS** 时，直接运行 `./build/caffeinate-relay`，默认监听 `127.0.0.1:8787`。无证书时只接受数字形式的回环监听地址。代理对外提供 WSS，将 `/v1/relay` 原样转发到本机，支持 HTTP/1.1 WebSocket Upgrade，保留 Authorization，关闭敏感请求头记录，空闲超时应超过 60 秒。不要添加重定向、查询参数或 Origin 请求头。客户端只接受 WSS，默认 443 端口可省略。

## 连接设备

按[设备接入步骤](../README.md#将一条线路接入设备)完成直连配对、配置自托管线路和状态验证。直连 TLS 示例使用端口 8787，同机代理使用代理对外提供的域名和端口。若有多个中继，Mac 并行登记，iPhone 按已启用列表的顺序尝试。服务不会同步线路或授予设备控制权限。

## 运行边界

- 每个路由可有一个登记端和一个加入端。默认最多 64 条路由，可用 `-max-routes` 在 1–1024 间调整。每 20 秒发送 WebSocket Ping，60 秒未收到 Pong 则关闭连接。保活只反映网络连通性。
- 首条消息限 1 KiB，须在 5 秒内发送。配对通道建立后，每条二进制消息承载一个完整的加密帧，上限为 1,048,608 字节。写入超时为 8 秒。异常帧、断线或写入超时都会关闭对应的两端，服务不保存或重发指令。
- HTTP 401 表示准入失败，503 表示连接名额已满。控制消息中的 `offline` 表示路由尚未登记，`busy` 表示已有连接占用，`capacity` 表示达到路由上限，`version` 和 `invalid` 表示版本或格式不支持。
- 中继能观察来源、时间、流量大小和由密钥派生的稳定路由标识。服务不写访问日志，不保存业务内容。代理和部署环境的日志由运营者管理。
