# ![InKCre for Mac](.github/banner.svg)

**English** · [简体中文](README.zh-CN.md)　 [![GitHub Actions](https://github.com/InKCre/impl-swift/actions/workflows/ci.yml/badge.svg)](https://github.com/InKCre/impl-swift/actions/workflows/ci.yml)

**InKCre for Mac** watches folders you choose and adds text from supported files to your [personal knowledge base](https://github.com/InKCre). Find an interview by a line you remember, even if you've forgotten the filename.

[Build the Mac app](docs/development.md#发布打包) · [Connect your Mac](docs/mac-app.md#连接信息库) · [Swift Core SDK](Packages/PeerCore/README.md) · [Contribute](docs/development.md)

## Find a file by what it says

1. [Set up InKCre](https://inkcre.dev/self-hosted/) or use a deployment you have permission to access. Connect the Mac app and [choose a folder](docs/mac-app.md#本地文件扫描) with a few text files.
2. Once indexing finishes, search for a phrase from one file in the [web app](https://github.com/InKCre/impl-ts) connected to the same knowledge base. Check its location and look up related email alongside it.
3. **Need to keep the original?** Folder monitoring records text and location. While the file is still available, select writable WebDAV storage in its details and choose [Archive original](docs/mac-app.md#本地文件原件归档). You can save another copy from that archive later.

## Build with Swift

The [Mac app](Sources/InKCreApp) uses the [Swift Core SDK](Packages/PeerCore). Open the [standalone example](Examples/CoreConsumer) to see how another Swift project imports `PeerCore` without running the app.

To contribute, check the [development guide](docs/development.md) and run `bash scripts/check.sh` for formatting and SwiftPM tests. Database acceptance uses a separate, disposable environment.

[Mac app guide](docs/mac-app.md) · [Third-party notices](THIRD_PARTY_NOTICES.md)
