# InKCre Mac Peer

使用中文与人沟通。未明确要求时不提交或推送。若存在 `AGENTS.local.md`，在本文件之后读取。

从 [README](README.md) 进入用户、SDK 和分发文档。开发、验收和构建使用[开发说明](docs/development.md)，共享边界由 [Hub 的 Unit Topology](https://github.com/InKCre/docs/blob/main/20-product-tdd/unit-topology.md) 和该页链接的合同维护。

本仓库拥有原生 macOS 采集 Peer。共享状态属于 info-base；Mac 自己校验材料、构图并通过共享数据库协议原子写入，不依赖其他 Peer 执行采集。Mac 承载随签名应用交付的原生扩展，不启动 Python 子进程，不把本机 SQLite 当成共享知识权威。

本体是 regular Mac 应用，拥有 Dock 图标、普通主窗口和应用菜单。快捷采集 NSPanel 是辅助入口；不得再把应用整体收窄为 accessory/LSUIElement 菜单栏工具。主窗口导航与快捷采集编辑位置分开，草稿和队列只有一个所有者。

`Packages/PeerCore` 的 PeerCore product 可独立消费，PeerMacUI product 拥有连接表单与宿主界面协作。数据库实例由调用方创建并关闭，不使用进程默认实例。PeerCore 拥有通用 PostgreSQL 原生连接、事务、图／Storage、Source Job、凭据、Host 配置和原生扩展生命周期。`extensions/capture` 拥有材料、系统采集、界面、SQLite 草稿／待办、构图与收入恢复；`extensions/local-files` 拥有目录来源、文件提取、监视、持续对账及界面，原件留在磁盘。`Sources/InKCreApp` 拥有应用 Host、普通主窗口、导航、菜单及设置，不能由某一个扩展控制主窗口生命周期。跨平台业务合同归各 first-party extension，数据库 schema／迁移由 impl-py 交付。

Capture 和此次 Mac 分发尚未发布，保留现有 v1 共享图、确认记录及已冻结待办的读法。旧草稿在首次冻结时使用当前采集协议。保持其他开发数据文件原样，不自动导入或清空。第三方引用必须保留许可证、固定来源、修改说明和署名；打包必须包含完整依赖许可。

同次提交沿用冻结的 UUID、材料和信息库。新待办先在 SQLite 保存由目标信息库分配的 Block ID，再原子写入图；恢复按这些 ID 检查原信息库。已冻结的 v1 待办按旧根及材料摘要恢复。事务明确成功或在原信息库核对到提交结果后才清理本机材料。草稿、待办和确认结果由本机 SQLite 保存。选区失败不能读旧剪贴板充数；截图只持久化明确选择的区域。

按[默认检查](docs/development.md#默认检查)验证 Host、PeerCore 和 first-party 扩展。涉及打包时运行 `bash scripts/build-app.sh`。涉及系统权限、真实选区、焦点或多屏时，用签名应用及合成材料验收并记录实际结果。签名和公证使用显式提供的输入。
