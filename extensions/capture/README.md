# Capture Swift 分发

`inkcre/capture` 的 first-party 原生分发，独立 Swift Package。`Capture` 拥有材料、图、SQLite 待办、事务编排与恢复；`CaptureMac` 提供 macOS 选区／剪贴板／截图和原生采集界面。各平台遵守[共享 Capture 合同](https://github.com/InKCre/docs/blob/main/20-product-tdd/capture-contract.md)。快捷键、系统权限与待办操作见[Mac 使用说明](../../docs/mac-app.md#采集与系统权限)。

Host 提供 PeerCore 的数据库、标准图／Storage、持久目录、凭据和扩展生命周期。分发身份由 [extension.json](Sources/Capture/Resources/extension.json) 声明。分发随签名 App 交付，原生 PostgreSQL 写入由本 Peer 执行。

在[默认检查](../../docs/development.md#默认检查)中运行此分发测试。数据库提交和恢复用例另需[一次性 PostgreSQL](../../docs/development.md#真实-postgresql)。Cida 与 BetterShot 的固定来源、改编范围与许可见[开源许可与来源](../../THIRD_PARTY_NOTICES.md)。冻结帧只在截图会话内存中存在，确认后裁剪原图 PNG；停用关闭选区并丢弃会话，不调用系统截图工具栏。原创代码见 LICENSE。

[`CaptureQueue`](Sources/Capture/CaptureQueue.swift) 按信息库隔离待办，在同一信息库内按原顺序处理。首次发送前准备认证；发送过的待办先通过 [CaptureWriter](Sources/Capture/CaptureWriter.swift) 查共享根和材料摘要，再决定是否复用原 UUID、材料与目标重试。事务明确成功或恢复核对相符后，才清理本机材料。
