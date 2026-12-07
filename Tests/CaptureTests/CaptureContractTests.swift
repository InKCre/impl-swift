import Foundation
import PeerCore
import Testing

@testable import Capture

@Test func sharedMaterialFingerprintMatchesCrossDistributionFixtures() throws {
    struct Fixture: Decodable {
        let payload: CapturePayload
        let digest: String
    }
    let url = try #require(
        Bundle.module.url(
            forResource: "capture-v1", withExtension: "json", subdirectory: "Fixtures"))
    let fixtures = try CaptureJSON.decode([Fixture].self, from: Data(contentsOf: url))
    for fixture in fixtures {
        #expect(try fixture.payload.canonicalDigest() == fixture.digest)
        var changed = fixture.payload
        changed.annotation = "不同的意图"
        #expect(try changed.canonicalDigest() != fixture.digest)
    }
}

@Test func nativeGraphSeparatesOriginalsImageSourceAndAnnotation() throws {
    struct Fixture: Decodable {
        let payload: CapturePayload
        let digest: String
    }
    let url = try #require(
        Bundle.module.url(
            forResource: "capture-v1", withExtension: "json", subdirectory: "Fixtures"))
    let fixture = try CaptureJSON.decode([Fixture].self, from: Data(contentsOf: url))[1]
    let command = try LegacyCaptureCommit(fixture.payload)
    let graph = command.graph
    #expect(command.payload_digest == fixture.digest)
    #expect(graph.blocks.map(\.id) == [-1, -2, -3, -4, -5])
    #expect(
        graph.blocks.map(\.resolver) == [
            "extensions.capture.capture.v1", "core.text.v1",
            "extensions.capture.attachment.v1", "core.image.v1", "core.text.v1",
        ])
    let root = try #require(
        JSONSerialization.jsonObject(with: Data(graph.blocks[0].content.utf8)) as? [String: Any])
    #expect(
        root["submission_id"] as? String == fixture.payload.submissionID.uuidString.lowercased())
    #expect(root["payload_digest"] as? String == fixture.digest)
    #expect(graph.blocks[1].content == fixture.payload.materials[0].text)
    #expect(graph.blocks[4].content == fixture.payload.annotation)
    #expect(
        graph.relations.map(\.content) == ["material:0", "content", "material:1", "annotation"])
    #expect(graph.blobs.count == 1 && graph.blobs[-4] == fixture.payload.materials[1].data)
}

@Test func directGraphKeepsEachMaterialAndOnlyItsRealRelationships() throws {
    struct Fixture: Decodable { let payload: CapturePayload }
    let url = try #require(
        Bundle.module.url(
            forResource: "capture-v1", withExtension: "json", subdirectory: "Fixtures"))
    var payload = try CaptureJSON.decode([Fixture].self, from: Data(contentsOf: url))[1].payload
    payload.origin = CaptureOrigin(url: "https://example.test/page?q=A%20B&sort=asc#selection")
    let graph = CaptureGraph(materials: payload)
    #expect(
        graph.blocks.map(\.resolver) == [
            "core.text.v1", "core.image.v1", "core.text.v1", "core.markdown.v1",
        ])
    #expect(graph.blocks[0].content == payload.materials[0].text)
    #expect(graph.blobs[-2] == payload.materials[1].data)
    #expect(graph.blocks[2].content == payload.annotation)
    #expect(graph.blocks[3].content == "<https://example.test/page?q=A%20B&sort=asc#selection>")
    #expect(
        graph.relations.map { "\($0.from_) \($0.to_) \($0.content)" } == [
            "-1 -3 annotation", "-2 -3 annotation", "-1 -4 origin", "-2 -4 origin",
        ])

    let note = CaptureGraph(materials: CapturePayload(annotation: "自己的想法"))
    #expect(note.blocks.map(\.content) == ["自己的想法"])
    #expect(note.relations.isEmpty)
    let screenshot = CaptureGraph(materials: CapturePayload(materials: [payload.materials[1]]))
    #expect(screenshot.blocks.map(\.resolver) == ["core.image.v1"])
    #expect(screenshot.relations.isEmpty)

    for source in [nil, "javascript:alert(1)", "https://", "https://secret@example.test"] {
        let original = CaptureGraph(
            materials: CapturePayload(
                origin: CaptureOrigin(applicationID: "test", title: "标题", url: source),
                materials: [Material(text: "原文")]))
        #expect(original.blocks.map(\.content) == ["原文"])
        #expect(original.relations.isEmpty)
    }
}

@Test func nativeValidationRejectsMismatchedImagesAndCountsUTF8Bytes() throws {
    struct Fixture: Decodable { let payload: CapturePayload }
    let url = try #require(
        Bundle.module.url(
            forResource: "capture-v1", withExtension: "json", subdirectory: "Fixtures"))
    let image = try #require(
        CaptureJSON.decode([Fixture].self, from: Data(contentsOf: url))[1].payload.materials[1].data
    )
    #expect(throws: PeerError.self) {
        try CapturePayload(materials: [Material(image: image, mimeType: "image/jpeg")]).validate()
    }
    #expect(throws: PeerError.self) {
        try CapturePayload(materials: [Material(image: Data("broken".utf8), mimeType: "image/png")])
            .validate()
    }
    let text = String(repeating: "x", count: 32 * 1024 * 1024 - 3)
    try CapturePayload(materials: [Material(text: text)], annotation: "中").validate()
    #expect(throws: PeerError.self) {
        try CapturePayload(materials: [Material(text: text)], annotation: "中文").validate()
    }
}
