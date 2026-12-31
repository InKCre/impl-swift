# InKCre Mac 应用

[English](README.md) · **简体中文**

**让 Mac 上的文件和你存过的其他东西一起被搜到。**

选好要收录的文件夹，应用会读取其中的 PDF、Word、Markdown、Org、HTML 和纯文本文件，把文字存进你的 [InKCre](https://github.com/InKCre) 资料库，文件有变化时也会跟着更新。即使后来删了文件，已经存下的文字仍然能搜到。

你也可以不离开手头的事，随手存下选中的文字、粘贴的片段、临时想法或截图。没有网络时会先留在本机，联网后再发送。

## 使用前要知道

- 需要 macOS 15 或更高版本，以及一个 InKCre 服务端，可以[用 Docker 启动](https://github.com/InKCre/impl-py/blob/main/README.zh-CN.md#用-docker-试一试)。
- 应用直接连接服务端的 PostgreSQL 数据库。数据库在另一台机器上时，必须使用 TLS 连接。
- 目前没有安装包，需要[从源码构建](docs/development.md)。
- 扫描版 PDF 和图片里的文字不会被识别。
- 搜索要在[网页应用](https://app.inkcre.dev)里进行，或者交给 AI 助手，这个应用本身不带搜索。

[使用说明](docs/mac-app.md) · [开发](docs/development.md) · [PeerCore Swift 库](Packages/PeerCore/README.md) · [MIT 许可证](LICENSE) · [第三方许可](THIRD_PARTY_NOTICES.md)
