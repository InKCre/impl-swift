# 本地文件 Swift 分发

`LocalFiles` 拥有位置 URI、提取、Source 配置、对账和图更新；`LocalFilesMac` 拥有书签、FSEvents、监视生命周期及原生界面。Host 静态组合此扩展与 Capture。跨端正文与位置语义见[本地文件合同](https://github.com/InKCre/docs/blob/main/20-product-tdd/local-files-contract.md)。用户入口和可读取格式见[Mac 本地文件说明](../../docs/mac-app.md#本地文件)。

Source 配置在 info-base，书签及原连接绑定见 [LocalFilesModel](Sources/LocalFilesMac/LocalFilesModel.swift)。先监视再扫描；通知合并为待核对状态，不保存事件日志。每 30 秒核对共享配置、待执行 Job 和失败扫描，正常监视不会每 30 秒重新读取所有文件。每轮使用 Host 的同一数据库会话，仅在尚无会话时从原连接的 Keychain 取密。停止等待当前文件事务和提取结束，再释放监视与目录访问。

列表与扫描只读取文件元数据和正文 ID；选中文件才读取该文件正文，修订变化后更新当前正文。未变化文件不进入逐文件写事务，完整扫描仍复核来源状态并处理失效文件。

读取端解释 `extensions.local_files.file.v1`／`file.v2` 与 `body`，不要注册不能执行的 Source 占位类。重连扫描当前目录。原件归档由文件详情的显式操作执行，写入时通过 PeerCore 的 WebDAV 文件传输发布对象，并在单次数据库事务内关联副本。

默认检查覆盖 URI 与文件提取。真实事务、FSEvents、暂停与重启、删除保留和隐藏窗口流程见[真实 PostgreSQL 验收](../../docs/development.md#真实-postgresql)。

本分发写入 file.v2：HTML 保存提取后的结构，Markdown 保存原文，PDF／DOCX／Org／纯文沿原有文字范围。读取按正文的精确 resolver 选择纯文、HTML 或 GFM；WebKit 禁止来源脚本，净化及 CSP 阻止资源自动加载，已知资源保留说明和链接。没有可信网页地址时不把机器路径当 base。

成功重新提取才在原事务内升级旧根和正文的格式，保持 ID 与其他关系；失败／原件缺失保留旧成功内容和修订。`mac-native-content.v2` 触发原件未变时的必要重提取，分发版本选择沿用 Host 的既有保护。

[`DirectoryScanner`](Sources/LocalFiles/DirectoryScanner.swift) 在文件边界检查本地取消、截止时间与远端取消，并在结束前再次确认。停用后，未确认的共享 Job 终态由其截止时间收束。
