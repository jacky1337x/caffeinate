# Caffeinate Relay

Caffeinate 的跨网络中继服务。Mac 和 iPhone 首次配对后，可通过中继建立端到端加密会话。Mac 主动连接中继，无需开放工作站的公网入站端口。只在同一局域网使用时无需搭建服务。

**[部署与接入指南](Services/README.md)** · [Cloudflare Worker](Services/relay-cloudflare/README.md) · [Go 服务](Services/relay/README.md)

## 选择部署方式

| 服务 | 运行环境 | 适合场景 |
| --- | --- | --- |
| [Cloudflare Worker](Services/relay-cloudflare/) | Node.js、npm、Cloudflare Workers 和 Durable Objects | 可在自己的账号中部署，支持可选的 APNs 失联提醒 |
| [Go 中继](Services/relay/) | Go 1.23+、一台常驻服务器、TLS 证书或同机反向代理 | 在 VPS、云服务器或 NAS 上独立运行 |

## 本地检查

从仓库根目录选择一条命令。以下检查不会向云端发布服务。

```sh
(cd Services/relay-cloudflare && npm run deploy -- --dry-run)
(cd Services/relay && go test ./...)
```

部署后，请按[设备接入步骤](Services/README.md#将一条线路接入设备)为已配对的设备配置线路。可同时配置多个中继，自动模式优先走局域网。服务准入令牌、Cloudflare API Token 和 APNs 密钥请保存在仓库外。每条线路的路由密钥仅在对应的两台设备间传递。

[许可证](LICENSE)
