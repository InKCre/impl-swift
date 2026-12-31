# ![InKCre for Mac](.github/banner.svg)

[English](README.md) · **简体中文**　 [![GitHub Actions](https://github.com/InKCre/impl-swift/actions/workflows/ci.yml/badge.svg)](https://github.com/InKCre/impl-swift/actions/workflows/ci.yml)

**InKCre 的 Mac 应用**可以监视你选定的文件夹，把支持的文件正文收进[个人知识库](https://github.com/InKCre)。忘了文件名，还能凭一句原话找回访谈记录。

[构建 Mac 应用](docs/development.md#发布打包) · [连接信息库](docs/mac-app.md#连接信息库) · [Swift Core SDK](Packages/PeerCore/README.md) · [参与开发](docs/development.md)

先[自行部署](https://inkcre.dev/self-hosted/)，或连接一个你有权访问的实例。

## 把本地文件用于下一次工作

写一份新方案时，你还记得上次访谈里的一句话，却想不起文件名。先把访谈记录所在的目录加入[本地文件扫描](docs/mac-app.md#本地文件扫描)。正文进入索引后，在连接同一信息库的 [Web 应用](https://github.com/InKCre/impl-ts)里搜索那句话。你可以核对文件位置，也可以到同一处查当时收集的相关邮件。

**以后还要打开原件？** 目录监视保存正文和位置。要长期保留原文件，请在它仍能打开时，在文件详情里选择可写的 WebDAV 存储，点[「归档原件」](docs/mac-app.md#本地文件原件归档)。原件移走后，可以从已归档版本另存一份。

## Swift 开发

InKCre 的 Swift 实现包括 [Core SDK](Packages/PeerCore)（`PeerCore`）和基于它构建的 [macOS 应用](Sources/InKCreApp)。要在自己的 Swift 项目里使用 SDK，可以参考[独立接入示例](Examples/CoreConsumer)。

参与开发时，运行 `bash scripts/check.sh` 检查格式并执行 SwiftPM 测试。真实数据库验收另用独立、可丢弃的开发环境。

[Mac 使用范围](docs/mac-app.md) · [维护与验收](docs/development.md) · [第三方许可](THIRD_PARTY_NOTICES.md)
