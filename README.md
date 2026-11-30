# InKCre for Mac

原生 macOS App，也是可直接连接共享信息库的 Peer。它从当前选区、剪贴板、单屏截图或手写想法采集材料，也可监视经授权的本地目录。应用可在离线时保存采集草稿，联网后通过原生 PostgreSQL 收入共享信息库。

- 使用应用时，从[配置连接、采集和恢复待办](docs/mac-app.md)开始。
- 开发、验收或打包时，从[工具链与检查入口](docs/development.md)开始。
- 修改扩展时，查看 [Capture](extensions/capture/README.md) 或[本地文件](extensions/local-files/README.md)的 Swift 分发说明。
- 接入独立 Swift 库时，查看 [PeerCore](Packages/PeerCore/README.md) 和[最小消费者](Examples/CoreConsumer/Package.swift)。
- 查阅资源与授权时，查看 [Mac 标识资源](extensions/capture/Sources/CaptureMac/Resources/Brand/README.md)与[开源许可及来源](THIRD_PARTY_NOTICES.md)。

## 构建与打开

在 macOS 15 或更新版本上，按[开发工具链](docs/development.md#工具链)选定 Xcode。需要反复验证辅助功能或屏幕录制时，先按[开发签名说明](docs/development.md#开发签名)确定签名与放置位置。

从仓库根目录运行以下命令。

```sh
bash scripts/build-app.sh
open dist/InKCre.app
```

## 连接信息库

在应用的“连接”页添加已获准访问的 PostgreSQL 运行角色。配置、重新授权及切换连接见[连接信息库](docs/mac-app.md#连接信息库)。

## 本地文件

从应用侧栏的“本地文件”选择经授权的目录，见[本地文件使用说明](docs/mac-app.md#本地文件)。

## 本地数据与发布

[本地数据位置与恢复边界](docs/development.md#本地数据)和[签名、公证与版本](docs/development.md#发布打包)均见开发说明。

## 独立 Core 消费

[PeerCore](Packages/PeerCore/README.md) 提供数据库、图、存储、Source Job 和原生扩展生命周期。[独立 SwiftPM 检查](docs/development.md#默认检查)展示如何验证独立消费者。
