#if os(macOS)
    import Foundation
    import NIO
    @preconcurrency import NIOIMAP
    import Testing
    @testable import SwiftMail

    /// A command cancelled while its answer still arrives: the connection looks for a BYE among the
    /// replies so far, and asks whether the handler has completed, while the event loop goes on
    /// receiving the rest. If the replies aren't guarded, the second test crashes in most ordinary
    /// runs; the thread sanitizer (`swift test --sanitize=thread`) reports either unguarded field.
    @Suite("Cancel while replies arrive", .serialized, .timeLimit(.minutes(5)))
    struct CancelWhileRepliesArriveTests {
        /// Command 5 on a fresh connection: greeting 0, CAPABILITY 1, LOGIN 2, CAPABILITY 3, NAMESPACE 4.
        private static let fetchOccurrence = 5

        @Test("a listing cancelled while its rows arrive ends as cancelled")
        func listingCancelledWhileItsRowsArrive() async throws {
            let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let maildir = tempRoot.appendingPathComponent("Maildir")
            for folder in ["cur", "new"] {
                try FileManager.default.createDirectory(
                    at: maildir.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            // Rows without a pause, and never a completion.
            let rows = Data((1...2_000).map { "* \($0) FETCH (UID \($0) FLAGS (\\Seen))\r\n" }.joined().utf8)
            let testServer = try IMAPTestServer(
                scripts: [.init(
                    connectionNumber: 1, occurrence: Self.fetchOccurrence,
                    actions: Array(repeating: .send(rows, acknowledgement: "rows"), count: 2_000))],
                maildirURL: maildir)
            try testServer.start()
            try await testServer.run {
                let server = IMAPServer(host: "127.0.0.1", port: testServer.port, transportSecurity: .plainText)
                try await server.connect()
                try await server.login(username: "testuser", password: "testpass")
                let listing = Task {
                    try await server.fetchMessageInfos(
                        uidRange: SwiftMail.UID(1)...SwiftMail.UID(2_000), options: [.flags])
                }
                _ = try await testServer.waitForEvent(.fragmentSent, run: testServer.runID, detail: "rows")
                listing.cancel()
                await #expect(throws: CancellationError.self) { try await listing.value }
                #expect(testServer.commandLog.last?.contains("UID FETCH") == true, "\(testServer.commandLog)")
                try? await server.disconnect()
            }
        }

        @Test("a handler's replies and its completion can be read while the event loop writes them")
        func handlerIsReadWhileTheEventLoopWrites() async throws {
            let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
            for _ in 0..<50 {
                let handler = FetchMessageInfoHandler(
                    commandTag: "A001", promise: group.next().makePromise(of: [MessageInfo].self))
                group.next().execute {
                    for _ in 0..<1_000 {
                        _ = handler.handleUntaggedResponse(.untagged(.conditionalState(.ok(.init(text: "row")))))
                    }
                    handler.succeedWithResult([])
                }
                while !handler.isCompleted { #expect(handler.untaggedResponses.count <= 1_000) }
                #expect(handler.untaggedResponses.count == 1_000)
            }
            try await group.shutdownGracefully()
        }
    }
#endif
