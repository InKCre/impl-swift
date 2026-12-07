import Foundation
import PeerCore

/// Capture owns this graph; the Host supplies transaction and storage mechanics.
struct CaptureGraph: Sendable {
    var blocks: [GraphBlock] = []
    var relations: [GraphRelation] = []
    var blobs: [Int: Data] = [:]

    init() {}

    init(materials payload: CapturePayload) {
        for material in payload.materials {
            let id = -(blocks.count + 1)
            if let bytes = material.data {
                blocks.append(GraphBlock(id: id, resolver: "core.image.v1", content: ""))
                blobs[id] = bytes
            } else if let text = material.text {
                blocks.append(GraphBlock(id: id, resolver: "core.text.v1", content: text))
            }
        }
        let materialIDs = blocks.map(\.id)
        if let annotation = payload.annotation, !annotation.isEmpty {
            let id = -(blocks.count + 1)
            blocks.append(GraphBlock(id: id, resolver: "core.text.v1", content: annotation))
            relations += materialIDs.map {
                GraphRelation(from_: $0, to_: id, content: "annotation")
            }
        }
        if !materialIDs.isEmpty, let rawURL = payload.origin?.url,
            let url = URL(string: rawURL, encodingInvalidCharacters: false),
            let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
            let host = url.host(), !host.isEmpty, url.user() == nil, url.password() == nil,
            !rawURL.contains(where: { $0.isWhitespace || "<>\\".contains($0) })
        {
            let id = -(blocks.count + 1)
            blocks.append(
                GraphBlock(id: id, resolver: "core.markdown.v1", content: "<\(url.absoluteString)>")
            )
            relations += materialIDs.map { GraphRelation(from_: $0, to_: id, content: "origin") }
        }
    }

    static func materialCount(for payload: CapturePayload) -> Int {
        max(payload.materials.count, 1)
    }
}

// Capture 的序列化字段遵循跨端图协议。
// swift-format-ignore: AlwaysUseLowerCamelCase
struct LegacyCaptureCommit: Sendable {
    let payload_digest: String
    let graph: CaptureGraph

    init(_ payload: CapturePayload) throws {
        try payload.validate()
        let digest = try payload.canonicalDigest()
        struct Metadata: Encodable {
            let submission_id: String
            let payload_digest: String
            let captured_at: Date
            let entry: CaptureEntry
            let origin: CaptureOrigin?
        }
        struct Attachment: Encodable {
            let mime_type: String
            let filename: String?
        }
        func json<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try CaptureJSON.encode(value), as: UTF8.self)
        }
        var graph = CaptureGraph()
        graph.blocks.append(
            GraphBlock(
                id: -1, resolver: "extensions.capture.capture.v1",
                content: try json(
                    Metadata(
                        submission_id: payload.submissionID.uuidString.lowercased(),
                        payload_digest: digest,
                        captured_at: payload.capturedAt, entry: payload.entry,
                        origin: payload.origin))
            )
        )
        for (index, material) in payload.materials.enumerated() {
            let id = -(graph.blocks.count + 1)
            switch material.kind {
            case .text:
                guard let text = material.text else { throw PeerError.invalid("文字材料格式不正确。") }
                graph.blocks.append(GraphBlock(id: id, resolver: "core.text.v1", content: text))
            case .image:
                guard let bytes = material.data, let mime = material.mimeType else {
                    throw PeerError.invalid("图片材料格式不正确。")
                }
                graph.blocks.append(
                    GraphBlock(
                        id: id, resolver: "extensions.capture.attachment.v1",
                        content: try json(Attachment(mime_type: mime, filename: material.filename))
                    ))
                graph.blocks.append(GraphBlock(id: id - 1, resolver: "core.image.v1", content: ""))
                graph.blobs[id - 1] = bytes
                graph.relations.append(GraphRelation(from_: id, to_: id - 1, content: "content"))
            }
            graph.relations.append(GraphRelation(from_: -1, to_: id, content: "material:\(index)"))
        }
        if let annotation = payload.annotation, !annotation.isEmpty {
            let id = -(graph.blocks.count + 1)
            graph.blocks.append(GraphBlock(id: id, resolver: "core.text.v1", content: annotation))
            graph.relations.append(GraphRelation(from_: -1, to_: id, content: "annotation"))
        }
        payload_digest = digest
        self.graph = graph
    }
}
