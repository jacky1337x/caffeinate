# Mac 打包与公证

面向 macOS 14 及以上的 Apple 芯片 Mac。主应用内含用户级后台服务与 `caff`。完整版采用 [Developer ID 直接分发](https://developer.apple.com/macos/distribution/)，不启用 App Sandbox。发布时校验三个组件的权限、加固运行时、签名身份、平台与最低系统版本。虚拟屏及锁屏使用运行时可用性检查，公证不保证私有接口始终可用。[打包脚本](../scripts/mac_release.py)使用系统 Python 3.9 和 Xcode 命令行工具。以下命令在项目根目录执行。

**1.0.0 的第 3 次构建** 的主程序、后台服务与 CLI 使用 `MacRelease` 设置，在保留独立 dSYM 的同时移除本地调试符号。Mac 和 iOS 的发布包检查会拒绝中继部署资源。GitHub Actions 只使用临时签名或关闭签名，以下 Developer ID 和公证步骤由发布者在本地执行。

**2027-01-01 · 1.0.0 的第 2 次构建** 已通过 Apple 公证。此次使用 Xcode 登录账号和 Developer ID 直接分发流程，保留原始签名包。Xcode 在导出时重新签名，Apple 返回 `Accepted`，没有警告或错误。已核对上传摘要和票据中每个组件的签名哈希。最终 ZIP 解压后通过 `stapler validate`、`syspolicy_check distribution` 和 Gatekeeper 检查。分发请使用 `dist/macOS/notarized/Caffeinate-1.0.0-2-macOS-arm64-notarized.zip`，回执保存在 `build/TestFlight/Build-2/macOS/notarization-log.json`。

| 目标 | 产物与外部操作 |
| --- | --- |
| `make package-mac` | 本地临时签名 ZIP。仅供开发和测试，不联系公证服务 |
| `make check-archive ZIP="路径.zip"` | 验证校验文件、归档结构和解压后的应用，接受本地临时签名 |
| `make check-signing` | 查询可用的 Developer ID Application 签名身份。不会执行签名或测试私钥权限 |
| `make sign-mac` | 对副本正式签名并请求安全时间戳，输出待公证 ZIP |
| `make notarize-mac` | **向 Apple 上传指定 ZIP**，等待结果，成功后装订票据、重新打包并检查 |
| `make resume-notarization` | 向 Apple 查询已提交任务，继续后续步骤，不重复上传 |
| `make test-packaging` | 使用临时目录和假回执测试流程，不访问真实账户、签名身份或公证服务 |

## 1. 本地构建

```sh
make package-mac
```

此命令先运行 `make check-release`，再进行归档和解压检查。打包输入固定为 `build/ReleaseCheck/Build/Products/Release/Caffeinate.app`。打包前确认构建来自待发布的源代码。原应用始终保持不变。每个 ZIP 只含一个顶层 `Caffeinate.app` 及归档所需的元数据，附带同名 `.zip.sha256` 校验文件。下表以 1.0.0、构建号 1 为例。

| 阶段 | 示例路径 |
| --- | --- |
| 本地测试 | `dist/macOS/local/Caffeinate-1.0.0-1-macOS-arm64-local.zip` |
| 已签名，等待公证 | `dist/macOS/signed/Caffeinate-1.0.0-1-macOS-arm64-signed.zip` |
| 已公证并装订 | `dist/macOS/notarized/Caffeinate-1.0.0-1-macOS-arm64-notarized.zip` |

版本来自构建产物中的 `CFBundleShortVersionString` 和 `CFBundleVersion`，由 [project.yml](../project.yml) 管理。若同名 ZIP 或校验文件已存在，命令会停止。新构建应更新构建号。重做本地测试时可先把旧文件成对移至其他目录。公证期间请保留原始签名 ZIP、校验文件及 `dist/macOS/.notary/` 下的任务记录。

## 2. 正式签名

需要有效的 Developer ID Application 证书及其私钥。若只有一个可用身份，脚本自动选择。存在多个身份时，用 `security find-identity -v -p codesigning` 在本机确认对应证书的 40 位十六进制指纹，并向签名相关命令传入 `DEVELOPER_ID`。该值是公开证书指纹，不能填写私钥或密码。

```sh
make check-signing
make sign-mac
```

脚本先检查临时副本，再按 `caff`、`CaffeinateService.app`、主应用的顺序签名。三个可执行项均使用同一身份、加固运行时和安全时间戳。仅主应用使用 [Mac 权限文件](../Apps/CaffeinateMac/CaffeinateMac.entitlements)。XPC 互相核对应用标识和签名。若改变内嵌代码布局、标识或权限，需要同步更新脚本和[发布包预检](../Tests/ServiceBundleProbe/Probe.swift)。参考 Apple 的[签名说明](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac)。

## 3. 经授权提交公证

需要已经配置好的 `notarytool` 钥匙串凭据。本流程只接收现有配置的名称，不保存密码、私钥或 API 密钥。配置方法见 Apple 的[公证工作流](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)。确认可以将签名 ZIP 发送给 Apple 后，再运行提交命令。

```sh
archive="dist/macOS/signed/Caffeinate-1.0.0-1-macOS-arm64-signed.zip"
profile="你的钥匙串配置名称"
make notarize-mac ZIP="$archive" NOTARY_PROFILE="$profile"
```

上传前先检查原始 ZIP 的独立副本与校验文件，解压并验证签名、团队、版本、架构、启动描述和语言资源。脚本按原 ZIP 的 SHA-256 在本机单独保存上传尝试记录和 Apple 返回的任务 ID。等待上限为 30 分钟。超时不代表 Apple 已取消处理。

只有 Apple 的状态与日志都确认 `Accepted`、任务 ID 一致且日志中的 `sha256` 匹配已提交的 ZIP，脚本才会给从该 ZIP 解出的主应用装订票据。随后重新生成 ZIP，在解压后的应用上验证票据和系统分发策略。装订及 `stapler validate` 需要联网。最终 ZIP 和签名 ZIP 的校验值不同。手动复查时可使用以下命令。

```sh
./scripts/check-mac-archive.sh --distribution "$archive"
./scripts/check-mac-archive.sh --stapled "dist/macOS/notarized/Caffeinate-1.0.0-1-macOS-arm64-notarized.zip"
```

## 4. 中断与恢复

超时、暂时断网或票据尚不可用时，用相同 ZIP 和配置名称恢复。

```sh
make resume-notarization ZIP="$archive" NOTARY_PROFILE="$profile"
```

- 若上传后未收到回执，先执行 `xcrun notarytool history --keychain-profile "$profile"`。核对任务后，给恢复命令追加 `SUBMISSION_ID="<Apple 返回的 UUID>"`。若与已保存 ID 冲突，脚本会停止。没有匹配的任务时先确认 Apple 是否收到文件，避免重复提交。
- 若结果为 `Invalid` 或 `Rejected`，查看命令输出中列出的本地 `log.json`。也可用 `xcrun notarytool log "<任务 ID>" --keychain-profile "$profile"` 查询。修复后重新构建并签名。保留旧任务记录，不复用旧回执。
- 若无法确认校验值、签名或票据，候选 ZIP 不会进入最终输出目录。最终 ZIP 通过检查后还需检查公证日志中的警告，并按[实机验收清单](ROADMAP.md#用户级服务实机验收)核对首次运行、后台项授权、设备配对和电源恢复。脚本不会发布文件或注册后台项。
