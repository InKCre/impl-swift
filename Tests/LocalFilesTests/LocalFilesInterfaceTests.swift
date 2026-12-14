import AppKit
import Foundation
import LocalFiles
import PeerCore
import SwiftUI
import Testing
import WebKit

@testable import LocalFilesMac

@Suite(.serialized) @MainActor
struct LocalFilesInterfaceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["INKCRE_FILES_TEST_DATABASE"] != nil))
    func monitorRestartPauseAndFileReadingInHiddenWindow() async throws {
        _ = NSApplication.shared
        let env = ProcessInfo.processInfo.environment
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let context = PeerHostContext(
            identity: "dev.inkcre.files-tests.\(UUID())",
            directory: root.appendingPathComponent("host"))
        let target = ConnectionTarget(
            host: "127.0.0.1", port: Int(env["INKCRE_FILES_TEST_PORT"] ?? "55483")!,
            database: try #require(env["INKCRE_FILES_TEST_DATABASE"]), username: "inkcre_core",
            tls: .disable)
        let pool = try await context.database.authorize(
            target, password: try #require(env["INKCRE_FILES_TEST_PASSWORD"]))
        try await context.connections.save(target)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("documents")
        try fileFixtures(folder)
        let model = LocalFilesModel(context: context)
        defer {
            print(
                "Local files final state: sources=\(model.sources.count), records=\(model.records.count), issue=\(model.issue ?? "none"), status=\(model.source.map(model.status) ?? "none")"
            )
        }
        try model.start()
        defer { Task { await model.stop() } }
        await model.refresh()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 570, height: 600),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.contentViewController = NSHostingController(rootView: LocalFilesView(model: model))
        window.setContentSize(NSSize(width: 570, height: 600))
        defer { window.orderOut(nil) }
        try await until { !model.loading && model.target != nil }
        try await snapshot(window, name: "files-empty")
        await model.addDirectory(folder, target: target)
        #expect(model.issue == nil)
        try await until { model.records.count == 6 && model.source.map(model.isScanning) == false }
        let file = try #require(model.records.first { $0.name == "note.md" })
        model.selectedFile = model.records.first { $0.name == "note.pdf" }?.id
        model.selectedFile = file.id
        #expect(model.selectedContent == nil && model.loadingContent)
        try await until {
            model.selectedContent == "# 标题\n\n第一段。\n\n- 列表\n" && !model.loadingContent
        }
        try await until {
            guard let view = window.contentView, let reader = self.webReader(in: view),
                !reader.isLoading
            else { return false }
            return
                (try? await reader.evaluateJavaScript("document.querySelector('h1')?.textContent"))
                as? String == "标题"
        }
        #expect(!window.isVisible)
        let catalogVersion = try await pool.query(
            "SELECT xmin::text FROM inkcre.sources_types WHERE id=\(LocalFilesContract.sourceType)"
        )
        .decode(String.self).first { @Sendable _ in true }
        for _ in 0..<3 { await model.refresh() }
        let afterRefresh = try await pool.query(
            "SELECT xmin::text FROM inkcre.sources_types WHERE id=\(LocalFilesContract.sourceType)"
        )
        .decode(String.self).first { @Sendable _ in true }
        #expect(catalogVersion == afterRefresh)
        #expect(model.selectedContent != nil && !model.loadingContent)
        try await snapshot(window, name: "files-body")
        model.selectedFile = model.records.first { $0.name == "note.html" }?.id
        try await until {
            guard model.file?.bodyResolver == "core.html.v1", !model.loadingContent,
                let view = window.contentView, let reader = self.webReader(in: view),
                !reader.isLoading
            else { return false }
            return
                (try? await reader.evaluateJavaScript("document.querySelector('td')?.textContent"))
                as? String == "A"
        }
        let reader = try #require(window.contentView.flatMap(webReader))
        let code = try await reader.evaluateJavaScript("document.querySelector('pre')?.textContent")
        #expect((code as? String)?.contains("<node>& value\n  indented") == true)
        #expect(
            try await reader.evaluateJavaScript("typeof window.not_body") as? String == "undefined")
        #expect(
            try await reader.evaluateJavaScript(
                "document.querySelectorAll('video,track,[src]').length") as? Int == 0)
        #expect(
            try await reader.evaluateJavaScript(
                "!!document.querySelector('a[href=\"https://example.org/captions.vtt\"]')") as? Bool
                == true)
        try await snapshot(window, name: "files-html")
        if let path = env["INKCRE_LAYOUT_EVIDENCE_DIR"] {
            let image = try await reader.takeSnapshot(configuration: nil)
            let data = try #require(image.tiffRepresentation)
            try #require(NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]))
                .write(
                    to: URL(fileURLWithPath: path).appendingPathComponent("files-html-content.png"))
        }
        model.selectedFile = file.id
        try await until { model.selectedContent == "# 标题\n\n第一段。\n\n- 列表\n" }
        let url = folder.appendingPathComponent("note.md")
        try Data("# 自动监视后的正文".utf8).write(to: url, options: .atomic)
        try await until { model.selectedContent == "# 自动监视后的正文" }
        let source = try #require(model.source)
        model.toggle(source)
        try await until { model.source?.config.enabled == false && !model.working }
        try Data("# 暂停时修改".utf8).write(to: url, options: .atomic)
        try await Task.sleep(for: .seconds(2))
        #expect(model.selectedContent == "# 自动监视后的正文")
        try await snapshot(window, name: "files-paused")
        model.toggle(try #require(model.source))
        try await until { model.selectedContent == "# 暂停时修改" && !model.working }
        await model.stop()
        try Data("# 停机时修改".utf8).write(to: url, options: .atomic)
        try model.start()
        try await until { model.selectedContent == "# 停机时修改" }
        try FileManager.default.removeItem(at: url)
        try await until { model.file?.metadata.available == false }
        #expect(model.selectedContent == "# 停机时修改")
        try await snapshot(window, name: "files-original-missing")
        try Data("not a pdf".utf8).write(
            to: folder.appendingPathComponent("note.pdf"), options: .atomic)
        try await until {
            model.records.contains { $0.name == "note.pdf" && $0.metadata.issue != nil }
        }
        model.selectedFile = model.records.first { $0.name == "note.pdf" }?.id
        try await until { model.selectedContent != nil && !model.loadingContent }
        try await snapshot(window, name: "files-failure")
        let restoredSource = try #require(model.source)
        let repository = LocalFilesRepository(
            target: target, password: try #require(env["INKCRE_FILES_TEST_PASSWORD"]),
            database: context.database)
        model.remove(restoredSource)
        try await until { model.sources.isEmpty && !model.working }
        #expect(try await repository.records(source: restoredSource).count == 6)
        #expect(!window.isVisible)
        await model.stop()
        await context.database.shutdown()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["INKCRE_FILES_TEST_DATABASE"] != nil))
    func scanRequestsStayIndependent() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("documents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<20 {
            try Data("test".utf8).write(to: folder.appendingPathComponent("\(index).txt"))
        }
        let context = PeerHostContext(identity: "dev.inkcre.scan-test.\(UUID())", directory: root)
        let target = ConnectionTarget(
            host: "127.0.0.1", port: Int(env["INKCRE_FILES_TEST_PORT"] ?? "55483")!,
            database: try #require(env["INKCRE_FILES_TEST_DATABASE"]), username: "inkcre_core",
            tls: .disable)
        let password = try #require(env["INKCRE_FILES_TEST_PASSWORD"])
        let pool = try await context.database.authorize(target, password: password)
        let repository = LocalFilesRepository(
            target: target, password: password, database: context.database)
        try await context.connections.save(target)
        let model = LocalFilesModel(context: context)
        model.startWatcher = { _, _ in throw PeerError.needsAction("监听注册失败。") }
        try model.start()
        defer { Task { await model.stop() } }
        await model.refresh()
        await model.addDirectory(folder, target: target)
        let source = try #require(model.source)
        try await until { model.records.count == 20 && !model.isScanning(source) }
        #expect(model.status(source).contains("监听注册失败"))
        let file = folder.appendingPathComponent("manual.txt")
        try Data("manual".utf8).write(to: file)
        let job = try await repository.submitScan(source)
        await model.refresh()
        try await until { !model.isScanning(source) && model.records.count == 21 }
        let result = try await pool.query("SELECT status::text FROM inkcre.jobs WHERE id=\(job)")
        #expect(try await result.decode(String.self).first { @Sendable _ in true } == "finished")
        #expect(model.status(source).contains("监听注册失败"))

        func cancelScan(onClaim: () throws -> Void = {}) async throws {
            let id = try await repository.submitScan(source)
            await model.refresh()
            while model.isScanning(source) {
                let rows = try await pool.query(
                    "UPDATE inkcre.jobs SET abort_requested=true WHERE id=\(id) AND status='running' RETURNING id"
                )
                if try await rows.decode(Int.self).first(where: { @Sendable _ in true }) == id {
                    try onClaim()
                    break
                }
                await Task.yield()
            }
            try await until { !model.isScanning(source) }
            let rows = try await pool.query("SELECT status::text FROM inkcre.jobs WHERE id=\(id)")
            #expect(try await rows.decode(String.self).first { @Sendable _ in true } == "aborted")
        }

        try await cancelScan()
        try Data("unobserved".utf8).write(to: folder.appendingPathComponent("offline.txt"))
        await model.refresh()
        #expect(!model.isScanning(source))
        #expect(try await repository.records(source: source).count == 21)

        var notify: (() -> Void)?
        model.startWatcher = { path, changed in
            notify = changed
            return try DirectoryWatcher(path: path, changed: changed)
        }
        await model.refresh()
        try await until { !model.isScanning(source) && model.records.count == 22 }
        #expect(model.status(source) == "正在监视")
        try await cancelScan {
            try Data("during scan".utf8).write(to: folder.appendingPathComponent("changed.txt"))
            notify?()
        }
        await model.refresh()
        try await until { !model.isScanning(source) && model.records.count == 23 }
        await model.stop()
        await context.database.shutdown()
    }

    private func until(_ condition: @escaping @MainActor () async -> Bool) async throws {
        for _ in 0..<150 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(await condition(), "等待本地文件主流程状态超时")
        throw PeerError.needsAction("测试等待状态超时。")
    }

    private func webReader(in view: NSView) -> WKWebView? {
        if let reader = view as? WKWebView { return reader }
        for child in view.subviews { if let reader = webReader(in: child) { return reader } }
        return nil
    }

    private func snapshot(_ window: NSWindow, name: String) async throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            let view = try #require(window.contentView?.superview)
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            #expect(bitmap.pixelsWide >= 570 && bitmap.pixelsHigh >= 600)
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if let path = ProcessInfo.processInfo.environment["INKCRE_LAYOUT_EVIDENCE_DIR"] {
                try #require(bitmap.representation(using: .png, properties: [:])).write(
                    to: URL(fileURLWithPath: path).appendingPathComponent(
                        "\(name)-\(appearance.rawValue).png"))
            }
        }
    }
}

@Test func safeFileReadingKeepsStructureAndBlocksSourceCode() throws {
    let source = """
        # 标题

        | Item | Value |
        | --- | --- |
        | A | 12 |

        - [x] 完成
        - [ ] 待办

        ```html
        <node>& value
          indented
        ```

        ~~删除~~ https://example.org

        <a href="#part">文内目录</a><h2 id="part">章节</h2>

        <script>window.executed = true</script><iframe src="https://invalid.test/frame"></iframe>
        <img src="https://example.org/image.png" alt="图片说明"><a href="javascript:alert(1)">bad</a>
        <video src="https://example.org/video.mp4"><track src="https://example.org/captions.vtt" label="English"><p>已有文字稿 <a href="https://example.org/transcript">完整文字稿</a></p></video>
        """
    let html = try readingDocument(source, resolver: "core.markdown.v1")
    #expect(html.contains("<table>") && html.contains("<del>删除</del>"))
    #expect(html.contains("&lt;node&gt;&amp; value\n  indented"))
    #expect(html.contains("checked") && html.contains("disabled"))
    #expect(html.contains("https://example.org/image.png") && html.contains("图片说明"))
    #expect(
        !html.contains("window.executed") && !html.contains("<iframe")
            && !html.contains("javascript:"))
    #expect(
        html.contains("https://example.org/video.mp4")
            && html.contains("https://example.org/captions.vtt"))
    #expect(!html.contains("<video") && !html.contains("<track"))
    #expect(html.contains("已有文字稿") && html.contains("https://example.org/transcript"))
    #expect(html.contains("default-src 'none'"))
    #expect(html.contains("href=\"#part\"") && html.contains("id=\"part\""))
}
