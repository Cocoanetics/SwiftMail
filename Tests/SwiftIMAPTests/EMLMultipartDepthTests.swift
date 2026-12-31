// EMLMultipartDepthTests.swift
// How deep an EML file's multipart bodies are split.

import Foundation
import Testing
@testable import SwiftMail

@Suite("EML Multipart Depth Tests", .serialized, .tags(.mime), .timeLimit(.minutes(1)))
struct EMLMultipartDepthTests {

    /// An email whose text stands inside `depth` multipart bodies.
    /// `bodies[n]` is the body of level n, outermost first.
    private static func nested(depth: Int) -> (eml: Data, bodies: [String]) {
        var bodies: [String] = [], inner = "Content-Type: text/plain\r\n\r\nhi"
        for level in (0..<depth).reversed() {
            let body = "--b\(level).\r\n\(inner)\r\n--b\(level).--\r\n"
            bodies.insert(body, at: 0)
            inner = "Content-Type: multipart/mixed; boundary=\"b\(level).\"\r\n\r\n\(body)"
        }
        return (Data("From: sender@example.com\r\n\(inner)".utf8), bodies)
    }

    @Test("Multipart bodies inside one another are split up to the deepest level read",
          arguments: [1, 3, 10, EMLParser.maximumMultipartDepth])
    func testNestedMultipartWithinDepth(depth: Int) throws {
        let message = try Message(emlData: Self.nested(depth: depth).eml)

        try #require(message.parts.count == 1)
        #expect(message.parts[0].contentType == "text/plain")
        #expect(message.parts[0].textContent == "hi")
        #expect(message.parts[0].section == Section(Array(repeating: 1, count: depth)))
        #expect(message.parts[0].enclosingMultiparts.count == depth)
    }

    @Test("A multipart body deeper than that is kept whole as one part")
    func testNestedMultipartBeyondDepth() throws {
        let limit = EMLParser.maximumMultipartDepth
        let (eml, bodies) = Self.nested(depth: limit + 1)

        let message = try Message(emlData: eml)

        try #require(message.parts.count == 1)
        #expect(message.parts[0].contentType == "multipart/mixed")
        #expect(message.parts[0].section == Section(Array(repeating: 1, count: limit)))
        // The line break before the enclosing delimiter belongs to that delimiter.
        #expect(message.parts[0].data == Data(bodies[limit].utf8))
    }
}
