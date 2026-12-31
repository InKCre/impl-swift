# InKCre for Mac

**English** · [简体中文](README.zh-CN.md)

**Make the files on your Mac searchable alongside everything else you've saved.**

Choose the folders you want to include. The app reads the PDFs, Word documents, Markdown, Org, HTML and plain text files in them, adds their text to your [InKCre](https://github.com/InKCre) library, and keeps up as files change. The extracted text stays searchable even after you delete a file.

You can also save something without leaving what you are doing: selected text, a pasted snippet, a quick note or a screenshot. If you are offline, it is sent later.

## Before you start

- You need macOS 15 or later and an InKCre server. You can [start one with Docker](https://github.com/InKCre/impl-py#try-it-with-docker).
- The app connects straight to the server's PostgreSQL database. If that is on another machine, the connection must use TLS.
- There is no download yet, so you have to [build the app from source](docs/development.md).
- Scanned PDFs and images are not turned into text.
- Searching happens in the [web app](https://app.inkcre.dev) or through an AI assistant, not in this app.

[Using the Mac app](docs/mac-app.md) · [Development](docs/development.md) · [PeerCore Swift library](Packages/PeerCore/README.md) · [MIT License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
