# 开发、验收与打包 InKCre for Mac

从仓库根目录运行以下命令。应用和 [PeerCore](../Packages/PeerCore/README.md) 的最低运行版本由各自的 SwiftPM manifest 声明。

## 工具链

使用 Xcode 26.2 和 Swift 6.2。运行 `xcodebuild -version` 和 `swift --version` 核对当前工具链。若装有多个 Xcode，通过 `DEVELOPER_DIR` 为本次命令选择实际的 Xcode 开发者目录。CI 使用的 Xcode 和检查命令见 [ci.yml](../.github/workflows/ci.yml)，本机安装目录可能与 runner 不同。

[Package.swift](../Package.swift) 组合 App、Core 和 first-party 扩展，[Package.resolved](../Package.resolved) 锁定此应用的依赖修订。

## 默认检查

```sh
bash scripts/check.sh
bash scripts/check-core.sh
```

- [`check.sh`](../scripts/check.sh) 检查脚本语法、打包许可收集器及 Swift 格式，并按锁文件执行根 Swift Package 的测试。固定来源的 Capture Vendor 代码沿用上游格式。
- [`check-core.sh`](../scripts/check-core.sh) 用同一锁文件构建并运行独立 [CoreConsumer](../Examples/CoreConsumer/Package.swift)。它验证消费者能只链接 PeerCore 并完成无连接生命周期。
- 默认检查中的真实 PostgreSQL 用例按下文的变量启用。未设置时，测试报告应显示这些用例为跳过。项目的证据要求见[组织测试政策](https://github.com/InKCre/.github/blob/main/TESTING.md)。

### 真实 PostgreSQL

为每次验收准备仅供测试的 PostgreSQL 实例或数据库，用 impl-py 的 `db init --profile development` 初始化后，再将运行角色的连接信息传给 Swift 测试。部署顺序见[数据库运行合同](https://github.com/InKCre/docs/blob/main/20-product-tdd/peer-database-runtime-contract.md)。测试会写入共享图、Peer、扩展参与和 Job 等状态，请仅指定可弃置数据库。两组用例按当前实现均连接 `127.0.0.1`，运行角色为 `inkcre_core`。

| 验收对象 | 同时提供的变量 | 证据入口 |
| --- | --- | --- |
| Capture | `INKCRE_CAPTURE_TEST_DATABASE`、`INKCRE_CAPTURE_TEST_PASSWORD`、`INKCRE_CAPTURE_TEST_PORT`（省略时为 `5432`） | [原生写入与恢复](../Tests/CaptureTests/LivePeerTests.swift) |
| 本地文件 | `INKCRE_FILES_TEST_DATABASE`、`INKCRE_FILES_TEST_PASSWORD`、`INKCRE_FILES_TEST_PORT`（省略时为 `55483`） | [收入与对账](../Tests/LocalFilesTests/LocalFilesTests.swift)、[隐藏窗口流程与 FSEvents](../Tests/LocalFilesTests/LocalFilesInterfaceTests.swift) |

验证本地文件归档时，在本地文件测试变量之外指定专用的可写 WebDAV 目录。使用 `INKCRE_FILES_TEST_WEBDAV_ENDPOINT`、`INKCRE_FILES_TEST_WEBDAV_USERNAME` 和 `INKCRE_FILES_TEST_WEBDAV_PASSWORD`。[归档用例](../Tests/LocalFilesTests/OriginalArchiveTests.swift) 写入合成对象，比较原件移除后的版本字节。验收后弃置测试库和 WebDAV 目录。

设置所需变量后运行 `bash scripts/check.sh`，从结果确认目标用例实际执行。需要检查布局时，可设置 `INKCRE_LAYOUT_EVIDENCE_DIR` 保存测试渲染的窗口图片。隐藏 AppKit 窗口用于检查布局。系统权限、前台焦点、真实选区和多屏交互须在签名应用中用合成材料验收。

使用可弃置的 WebDAV 集合验证 Capture 外部存储时，同时设置 `INKCRE_CAPTURE_TEST_WEBDAV_ENDPOINT`、`INKCRE_CAPTURE_TEST_WEBDAV_USERNAME` 和 `INKCRE_CAPTURE_TEST_WEBDAV_PASSWORD`。测试需要数据库目录中的 `webdav` 和 `writable_pool` 类型，使用上述 Capture 数据库变量，会创建测试存储、写入图片并从实际地址读回原图。见[外部存储测试](../Tests/CaptureTests/LiveStorageTests.swift)。

验证开发库重置后的 Capture 恢复时，另设 `INKCRE_CAPTURE_RESET_TEST_DATABASE` 指向专用可弃置数据库，并用 `INKCRE_CAPTURE_RESET_TEST_OWNER` 和 `INKCRE_CAPTURE_RESET_TEST_OWNER_PASSWORD` 提供该库的迁移角色。用例会清空该库的 Block 及依赖数据，然后验证同一 ID 被复用时待办仍保留原材料。

### Keychain 验收

[CredentialStoreTests](../Tests/CaptureTests/CredentialStoreTests.swift) 自行创建并清理临时文件型 Keychain，无需人提供密码或解锁日用 Keychain。它覆盖后台拒绝未授权条目、会话复用和显式重新授权。测试中的 `security add-generic-password -T` 用来构造未授权的反例。

验收已签名 App 的正常取密路径时，由该 App 的连接表单保存测试密码，再观察后台连接。外部预置的条目无法证明该 App 的 Keychain 访问授权。已建立会话遇到 Keychain 锁定、删项或外部换密时的实际行为见 [PeerCore](../Packages/PeerCore/README.md) 和[应用连接说明](mac-app.md#连接信息库)。

## 开发签名

`bash scripts/build-app.sh` 生成 arm64 和 x86_64 的 `dist/InKCre.app` 与 `dist/InKCre-<应用版本>-universal.dmg`。开发 bundle ID 默认由[打包脚本](../scripts/build-app.sh)指定。未提供开发身份时，脚本使用 ad-hoc 签名，代码变化后先前的隐私授权可能失效。

反复验证选区、截图或 Keychain 时，先选定稳定的本机放置路径，并使用明确提供的 Apple Development 身份。可设置 `DEVELOPMENT_SIGNING_IDENTITY`，或在仓库根的忽略文件 `.local-development-signing-identity` 保存一行证书名称或 SHA-1。脚本从文本读取身份，环境变量优先于当前 checkout 的本机文件，linked worktree 不会自动取得该文件。固定路径和 bundle ID 仍需配合稳定的代码签名身份。见[Apple 代码签名要求](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)。

重新安装签名的开发包后，可从“设置 → 采集”检查辅助功能和屏幕录制的实际状态。新授予屏幕录制后按系统提示完全退出再打开。具体验收以新的应用进程能采集合成材料为准。

## 本地数据

[AppMain](../Sources/InKCreApp/AppMain.swift) 用应用 bundle ID 选择 `~/Library/Application Support/<bundle ID>/`。开发包默认是 `dev.inkcre.capture`。本地状态分布在以下位置。

- [`connection.json`](../Packages/PeerCore/Sources/PeerCore/ConnectionSettings.swift) 保存命名连接和当前选择，连接密码保存在 macOS Keychain。
- [`extensions/inkcre-capture/capture.sqlite`](../extensions/capture/Sources/CaptureMac/CaptureModel.swift) 保存草稿、待办与确认记录。确认后清理本机材料并保留共享引用。SQLite WAL 和空闲页无法保证安全擦除。
- [`extensions/inkcre-local-files/directories.json`](../extensions/local-files/Sources/LocalFilesMac/LocalFilesModel.swift) 保存授权书签和目录的原连接绑定。文件原件仍在原目录。

无法读取旧开发格式时，应用保留原数据文件。冻结待办按原信息库和原提交身份恢复，操作步骤见[待收入记录与恢复](mac-app.md#待收入记录与恢复)。

## 发布打包

组织的发布步骤见[发布说明](https://github.com/InKCre/.github/blob/main/RELEASING.md)。提供经确认的稳定 `BUNDLE_ID` 和 `SIGNING_IDENTITY`。需要对 DMG 公证并附加票据时，再提供已配置的 `NOTARY_PROFILE`。脚本要求发布 bundle ID 位于 `dev.*` 之外，发布后保持 bundle ID 与签名团队稳定，以延续权限、Keychain 和待办身份。

```sh
BUNDLE_ID=你的稳定BundleID SIGNING_IDENTITY='Developer ID Application: …' \
  NOTARY_PROFILE=你的Profile bash scripts/build-app.sh
```

应用版本与 build 编号由[打包脚本](../scripts/build-app.sh)写入 `Info.plist`。交付时从候选包读取 `CFBundleShortVersionString` 和 `CFBundleVersion`，用“应用版本（build 编号）”表述。首版前的开发构建通常只递增 build，如需变更应用版本只变更 patch。

```sh
plutil -extract CFBundleShortVersionString raw dist/InKCre.app/Contents/Info.plist
plutil -extract CFBundleVersion raw dist/InKCre.app/Contents/Info.plist
```

打包脚本嵌入[品牌资源](../extensions/capture/Sources/CaptureMac/Resources/Brand/README.md)和[完整依赖许可](../THIRD_PARTY_NOTICES.md)，并验证 App 签名。Universal 构建与签名验证提供打包证据，Intel 实机运行、公证安装及实际系统授权需在对应环境核验。
