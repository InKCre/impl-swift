# InKCre Mac Peer

使用中文与人沟通。未明确要求时不提交或推送。若存在 `AGENTS.local.md`，在本文件之后读取。

从 [README](README.md) 进入用户、SDK 和分发文档。开发、验收和构建使用[开发说明](docs/development.md)，共享边界由 [Hub 的 Unit Topology](https://github.com/InKCre/docs/blob/main/20-product-tdd/unit-topology.md) 和该页链接的合同维护。

本仓库拥有以原生 PostgreSQL 协议加入信息库的 macOS Peer。应用宿主拥有普通窗口、菜单和扩展设置。本地文件扩展负责目录的授权、提取、监视和对账。原件保留在磁盘。

`Packages/PeerCore` 可独立消费，由调用方创建并关闭数据库实例。应用保留现有 Bundle ID、命名连接和 Keychain 凭据。第三方引用必须保留许可证、固定来源、修改说明和署名。打包须包含完整依赖许可。

按[默认检查](docs/development.md#默认检查)验证 Host、PeerCore 和 first-party 扩展。涉及打包时运行 `bash scripts/build-app.sh`。涉及连接凭据与目录授权时用签名应用验证。签名和公证使用显式提供的输入。
