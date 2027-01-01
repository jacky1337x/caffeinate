# GitHub Release 与版本管理

[最新版本](https://github.com/jacky1337x/caffeinate/releases/latest)同时提供 Apple 芯片 Mac 和 iOS 真机的 Release 构建。两份下载均无签名。希望直接在手机上安装时，请使用已获邀请的 TestFlight 版本。

## 下载和验证

将同一版本的三个文件放入空目录，进入该目录执行 `shasum -a 256 -c SHA256SUMS`。两行都显示 `OK` 后再解包。

| 文件 | 用途 |
| --- | --- |
| `Caffeinate-版本-构建号-macOS-arm64-unsigned.zip` | macOS 14 或以上，包含主应用、用户级后台服务和 `caff` |
| `Caffeinate-版本-构建号-iOS-arm64-unsigned.ipa` | iOS 17 或以上，供有签名能力的开发者使用 |
| `SHA256SUMS` | 两个归档的 SHA-256 摘要 |

GitHub 自动提供的源码归档包含两种中继的源码和部署说明。安装包不含部署工具、服务器密钥或个人签名。

### 在 Mac 上本地使用

只对信任来源且已核对校验值的新副本操作。先解压 ZIP，再在包含 `Caffeinate.app` 的目录中依次给命令行工具、后台服务和主应用添加本机临时签名。

```sh
app="$PWD/Caffeinate.app"
codesign --sign - --options runtime --identifier com.caffeinate.cli "$app/Contents/MacOS/caff"
codesign --sign - --options runtime "$app/Contents/Helpers/CaffeinateService.app"
codesign --sign - --options runtime "$app"
codesign --verify --deep --strict "$app"
```

临时签名不提供 Developer ID 身份或 Apple 公证。系统仍可能阻止打开下载的应用。需要可分发的正式签名包时，参见 [Mac 签名与公证](MAC_RELEASE.md)。替换旧版前请完全退出旧版及其后台服务。不同签名身份可能影响钥匙串访问和后台运行授权。

### 在 iPhone 上使用

无签名 IPA 不能直接安装。可使用自己的 Apple 开发团队和匹配的描述文件重新签名，或按[真机安装说明](../README.md#真机安装-ios-应用)从源码构建。推送要求描述文件和最终签名都包含正确的 APNs 权限。自行更换团队或应用标识后，需在自托管中继上配置对应的推送密钥及主题。

## 维护版本

[project.yml](../project.yml) 的 `MARKETING_VERSION` 和 `CURRENT_PROJECT_VERSION` 分别控制发行版本与构建号，Mac、内嵌服务和 iPhone 共用。运行 `make version` 查看发行版本。内部构建号通过 `python3 -IB scripts/version.py --build` 单独读取，保留在包元数据、归档文件名和 CI 输出中。使用以下命令之一更新，提交前检查差异。

| 命令 | 从 1.0.0 升级后的版本 | 用途 |
| --- | --- | --- |
| `make bump-build` | `1.0.0` | 仅更新内测构建 |
| `make bump-patch` | `1.0.1` | 兼容性修复 |
| `make bump-minor` | `1.1.0` | 新增兼容功能 |
| `make bump-major` | `2.0.0` | 不兼容变更 |

构建号跨版本递增。运行 `make package-unsigned` 复验打包，输出到 `dist/github/`。该目录必须为空或尚未创建，避免误用旧包。需要保留历史输出时先将旧目录移到别处。

## 发版

在已同步的 `main` 上提交版本变更，确认当前提交已推送。以下命令从工程读取版本，最后一步会触发公开发布。

```sh
git fetch origin --tags
tag=$(python3 -IB scripts/version.py --tag)
python3 -IB scripts/version.py --check-tag "$tag" &&
  git tag "$tag" &&
  git push origin "refs/tags/$tag"
```

[CI](../.github/workflows/ci.yml) 检查标签对应的提交已经进入 `main`、标签与工程版本一致、版本与构建号均高于之前的正式标签。Mac 测试使用的临时签名只存在于测试产物。打包脚本在副本上移除签名，解包复核平台、版本、文件和签名状态。两组测试通过后，仅发布任务获得仓库内容写权限。它复核标签指向和两个文件的摘要，拒绝替换已有 Release。

网络中断时可重新运行原标签的失败任务。已经发布的版本保持不变，代码修复使用新版本与新标签。普通分支提交、拉取请求和手动运行不会发布。
