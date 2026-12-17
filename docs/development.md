# 开发、验收与打包

维护流程遵循[组织验证政策](https://github.com/InKCre/.github/blob/main/TESTING.md)。变更共享库时，用独立 Swift 进程验证实际消费。影响原生业务入口时覆盖宿主和目标扩展的使用路径。

## 真实 PostgreSQL

使用当次任务独占、可弃置的开发数据库。先按[数据库运行纪律](https://github.com/InKCre/docs/blob/main/20-product-tdd/peer-database-runtime-contract.md)确认协议及运行角色。配置应和日常数据隔离，由测试入口读取。验收记录明确目标用例实际执行。

`bash scripts/check.sh` 执行格式检查和默认 SwiftPM 测试，结束时会提示真实验收未运行。运行 `bash scripts/check-archive.sh` 执行[本地文件归档验收](../Tests/LocalFilesTests/OriginalArchiveTests.swift)时，通过 `INKCRE_FILES_TEST_DATABASE`、`INKCRE_FILES_TEST_PASSWORD`、`INKCRE_FILES_TEST_PORT`（默认 `55483`）连接测试数据库，另用 `INKCRE_FILES_TEST_WEBDAV_ENDPOINT`、`INKCRE_FILES_TEST_WEBDAV_USERNAME` 和 `INKCRE_FILES_TEST_WEBDAV_PASSWORD` 指定当次测试独占的可写 WebDAV 目录。必填配置缺失会立即报错。验收写入合成对象，检查原件移除后仍可逐字节取回各版本，并要求结果中恰有一个实际通过的用例。验收使用的数据库和 WebDAV 目录应在任务结束后清理。

## 开发签名

反复验证系统权限时固定签名身份与安装位置。使用测试应用及合成材料核对原生目录授权、焦点和 Keychain 读写。Keychain 访问验证由实际候选应用写入测试凭据后回读。静态检查或预置凭据只能证明各自覆盖的边界。

## 发布打包

`bash scripts/build-app.sh` 构建应用和 DMG，输出从实际应用读取的版本、架构和签名信息。提交公证时须配置 `SIGNING_IDENTITY`、稳定的 `BUNDLE_ID` 与 `NOTARY_PROFILE`。入口验证 DMG 已附上有效公证票据后报告通过。默认构建报告未请求公证。

发布后保留稳定的包身份和签名团队，使用户既有权限继续有效。保留[第三方许可和出处](../THIRD_PARTY_NOTICES.md)。安装与各架构实机运行各自记录实际结果。[组织发布纪律](https://github.com/InKCre/.github/blob/main/RELEASING.md)
