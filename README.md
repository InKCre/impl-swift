# InKCre for Mac

Bring files from your Mac into your [InKCre personal knowledge base](https://github.com/InKCre).
The native macOS app watches folders you choose and collects text from supported files. You can also archive individual originals to WebDAV.

[Connect your Mac](docs/mac-app.md#连接信息库) · [Set up InKCre](https://inkcre.dev/self-hosted/) · [Swift library](Packages/PeerCore/README.md)

## 把本地文件用于下一次工作

写一份新方案时，你还记得上次访谈里的一句话，却想不起文件名。先把访谈记录所在的目录加入[本地文件扫描](docs/mac-app.md#本地文件扫描)。正文进入索引后，在连接同一信息库的 [Web 应用](https://github.com/InKCre/impl-ts)里搜索那句话。你可以核对文件位置，也可以到同一处查当时收集的相关邮件。

**以后还要打开原件？** 目录监视保存正文和位置。要长期保留原文件，请在它仍能打开时，在文件详情里选择可写的 WebDAV 存储，点[「归档原件」](docs/mac-app.md#本地文件原件归档)。原件移走后，可以从已归档版本另存一份。

[Mac 使用范围](docs/mac-app.md) · [维护与验收](docs/development.md) · [独立库消费者](Packages/PeerCore/README.md) · [第三方许可](THIRD_PARTY_NOTICES.md)
