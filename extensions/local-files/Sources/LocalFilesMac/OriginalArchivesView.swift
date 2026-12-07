import AppKit
import LocalFiles
import PeerCore
import SwiftUI

struct OriginalArchivesView: View {
    @ObservedObject var model: LocalFilesModel
    let record: FileRecord
    let source: DirectorySource
    let target: ConnectionTarget

    @State private var expanded = false
    @State private var versions: [OriginalArchive] = []
    @State private var options: [WebDAVBinaryStorage.Option] = []
    @State private var selectedStorage: Int?
    @State private var loading = false
    @State private var loaded = false
    @State private var error: String?
    @State private var task: Task<Void, Never>?
    @State private var savePanel: NSSavePanel?

    var body: some View {
        DisclosureGroup("原件归档", isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if loaded {
                        if versions.isEmpty {
                            Text("尚无归档版本").foregroundStyle(.secondary)
                        }
                        ForEach(versions) { version in
                            HStack {
                                Text(version.metadata.filename).lineLimit(1)
                                Text(version.metadata.archivedAt, format: .dateTime)
                                    .foregroundStyle(.secondary)
                                Text(
                                    Int64(version.metadata.bytes), format: .byteCount(style: .file)
                                )
                                .foregroundStyle(.secondary)
                                Spacer()
                                Button("另存为…") { chooseDestination(for: version) }
                                    .disabled(loading)
                            }
                        }
                        if record.metadata.available && model.hasAccess(source) {
                            if options.isEmpty {
                                Text("请先在当前信息库配置 WebDAV 归档存储。")
                                    .foregroundStyle(.secondary)
                            } else {
                                HStack {
                                    Picker("存储", selection: $selectedStorage) {
                                        Text("选择归档存储").tag(nil as Int?)
                                        ForEach(options) { option in
                                            Text(option.nickname).tag(Optional(option.id))
                                        }
                                    }
                                    Button("归档原件") { archive() }
                                        .disabled(selectedStorage == nil)
                                }
                                .disabled(loading)
                            }
                        }
                    }
                    if loading { ProgressView().controlSize(.small) }
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                        if !loaded {
                            Button("重新读取", action: load)
                        }
                    }
                }
                .padding(.top, 6)
                .onAppear(perform: load)
                .onDisappear {
                    savePanel?.cancel(nil)
                    task?.cancel()
                }
            }
        }
    }

    private func load() {
        run { repository in
            versions = try await repository.archives(for: record)
            if record.metadata.available && model.hasAccess(source) {
                options = try await repository.archiveStorageOptions()
            }
            loaded = true
        }
    }

    private func archive() {
        guard let storageID = selectedStorage else { return }
        run { repository in
            let directory = try model.archiveDirectory(for: source, target: target)
            _ = try await repository.archiveOriginal(
                record, source: source, directory: directory, storageID: storageID)
            versions = try await repository.archives(for: record)
        }
    }

    private func chooseDestination(for version: OriginalArchive) {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue =
            URL(fileURLWithPath: version.metadata.filename).lastPathComponent
        savePanel = panel
        panel.beginSheetModal(for: window) { response in
            savePanel = nil
            guard response == .OK, let destination = panel.url else { return }
            run { repository in
                let original = URL(fileURLWithPath: record.path).resolvingSymlinksInPath()
                guard destination.resolvingSymlinksInPath().path != original.path else {
                    throw PeerError.needsAction("请选择另一个位置保存归档副本。")
                }
                try await repository.saveArchive(version, for: record, to: destination)
            }
        }
    }

    private func run(
        _ operation: @escaping @MainActor (LocalFilesRepository) async throws -> Void
    ) {
        guard task == nil else { return }
        loading = true
        error = nil
        task = Task {
            defer {
                loading = false
                task = nil
            }
            do {
                try await operation(model.archiveRepository(for: target))
            } catch {
                if !Task.isCancelled {
                    self.error = PeerDatabase.failure(error).localizedDescription
                }
            }
        }
    }
}
