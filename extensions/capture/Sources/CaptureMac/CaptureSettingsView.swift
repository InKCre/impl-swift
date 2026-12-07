import AppKit
@preconcurrency import ApplicationServices
import PeerCore
import SwiftUI

struct CaptureSettingsView: View {
    @ObservedObject var model: CaptureModel
    @State private var selectionAllowed = AXIsProcessTrusted()
    @State private var screenAllowed = CGPreflightScreenCaptureAccess()

    @State private var loadedStorageFor: UUID?
    @State private var storageOptions: [BinaryStorageTarget.Option] = []
    @State private var loadingStorage = false
    @State private var storageIssue: String?

    var body: some View {
        Form {
            Section("快捷键") {
                ShortcutSettingsView(shortcuts: model.shortcuts)
            }
            Section("附件") {
                if let target = model.connection {
                    let stored = model.imageStorage(for: target)
                    let options = loadedStorageFor == target.id ? storageOptions : []
                    let missing =
                        stored != BinaryStorageTarget.defaultID
                        && !options.contains(where: { $0.id == stored })
                    Picker(
                        "图片存储",
                        selection: Binding(
                            get: { model.imageStorage(for: target) },
                            set: { model.selectImageStorage($0, for: target) }
                        )
                    ) {
                        Text("PostgreSQL（默认）").tag(BinaryStorageTarget.defaultID)
                        ForEach(options) { option in
                            Text("\(option.nickname) (#\(option.id))").tag(option.id)
                        }
                        if missing {
                            Text("存储 #\(stored)").tag(stored)
                        }
                    }
                    if loadingStorage {
                        ProgressView("正在读取存储…").controlSize(.small)
                    } else if let storageIssue {
                        Text(storageIssue).font(.caption).foregroundStyle(.secondary)
                    } else if missing, loadedStorageFor == target.id {
                        Text("当前图片存储不可用。请为新采集选择可用存储。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("连接信息库后可选择图片存储。").foregroundStyle(.secondary)
                }
            }
            Section("系统权限") {
                LabeledContent("读取选区", value: selectionAllowed ? "已允许" : "尚未允许")
                if !selectionAllowed {
                    Button("允许读取选区（辅助功能）") {
                        let options =
                            [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                            as CFDictionary
                        _ = AXIsProcessTrustedWithOptions(options)
                    }
                }
                LabeledContent("屏幕录制", value: screenAllowed ? "已允许" : "尚未允许")
                if !screenAllowed {
                    Button("请求屏幕录制权限") {
                        model.requestScreenRecordingAccess()
                        refreshPermissions()
                    }
                }
                Button("打开屏幕录制权限设置") { model.openScreenRecordingSettings() }
                Text("选区与截图分别需要系统授权；输入和明确粘贴不需要这两项权限。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task(id: model.connection?.id) { await loadStorageOptions() }
        .onDisappear { model.shortcuts.cancelRecording() }
        .onAppear { refreshPermissions() }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ) { _ in refreshPermissions() }
    }

    private func loadStorageOptions() async {
        loadedStorageFor = nil
        storageOptions = []
        storageIssue = nil
        loadingStorage = false
        guard let target = model.connection else { return }
        loadingStorage = true
        do {
            let options = try await model.imageStorageOptions(for: target)
            guard !Task.isCancelled else { return }
            loadedStorageFor = target.id
            storageOptions = options
        } catch {
            guard !Task.isCancelled else { return }
            storageIssue = error.localizedDescription
        }
        loadingStorage = false
    }

    private func refreshPermissions() {
        selectionAllowed = AXIsProcessTrusted()
        screenAllowed = CGPreflightScreenCaptureAccess()
    }
}
