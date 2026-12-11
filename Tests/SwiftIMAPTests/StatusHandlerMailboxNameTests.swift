import Foundation
import NIO
import NIOEmbedded
@preconcurrency import NIOIMAP
@preconcurrency import NIOIMAPCore
import Testing
@testable import SwiftMail

/// A STATUS reply's untagged lines carry no tag, so the handler must take the
/// line that names the mailbox the command asked about, and nothing else.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct StatusHandlerMailboxNameTests {

    /// Sends `STATUS <mailbox>` through the command's own handler (or, with
    /// `nameBlind`, a handler built through the generic initializer, which knows no
    /// mailbox), feeds `lines` and a tagged OK, and returns the handler's result.
    /// The channel is closed whether the command succeeds or fails.
    private func status(
        asking mailbox: String, replyLines lines: [String], nameBlind: Bool = false
    ) async throws -> NIOIMAPCore.MailboxStatus {
        let channel = try await NIOAsyncTestingChannel.withIMAPClientHandler()
        do {
            let result = try await status(on: channel, asking: mailbox, replyLines: lines, nameBlind: nameBlind)
            try await channel.close()
            return result
        } catch {
            try? await channel.close()
            throw error
        }
    }

    private func status(
        on channel: NIOAsyncTestingChannel, asking mailbox: String, replyLines lines: [String], nameBlind: Bool
    ) async throws -> NIOIMAPCore.MailboxStatus {
        let command = StatusCommand(mailboxName: mailbox, attributes: [.messageCount, .uidNext, .uidValidity])
        let promise = channel.eventLoop.makePromise(of: NIOIMAPCore.MailboxStatus.self)
        let handler = nameBlind
            ? StatusHandler(commandTag: "A001", promise: promise)
            : protocolHandler(for: command, tag: "A001", promise: promise)
        try await channel.pipeline.addHandler(handler)

        let wrapped = IMAPClientHandler.OutboundIn.part(.tagged(command.toTaggedCommand(tag: "A001")))
        try await channel.writeAndFlush(wrapped)
        _ = try await channel.readOutbound(as: ByteBuffer.self)

        for line in lines + ["A001 OK STATUS completed"] {
            var buffer = channel.allocator.buffer(capacity: 64)
            buffer.writeString(line + "\r\n")
            try await channel.writeInbound(buffer)
        }
        return try await promise.futureResult.get()
    }

    /// Builds the handler through the `IMAPCommand` requirement, as the command
    /// executor does, so a `makeHandler` that stopped matching the requirement
    /// (and left the default, name-blind handler in use) fails these tests.
    private func protocolHandler<C: IMAPCommand>(
        for command: C, tag: String, promise: EventLoopPromise<C.ResultType>
    ) -> C.HandlerType {
        command.makeHandler(commandTag: tag, promise: promise)
    }

    @Test
    func takesTheLineForTheAskedMailbox() async throws {
        let result = try await status(
            asking: "Archive", replyLines: ["* STATUS Archive (MESSAGES 7 UIDNEXT 40 UIDVALIDITY 900)"])
        #expect(result.messageCount == 7)
        #expect(result.nextUID == 40)
        #expect(result.uidValidity == 900)
    }

    /// The defect: the last line won, so another mailbox's line after the asked
    /// one replaced its values.
    @Test(arguments: [true, false])
    func anotherMailboxsLineNeverReplacesTheAskedOne(otherFirst: Bool) async throws {
        let asked = "* STATUS Archive (MESSAGES 7 UIDNEXT 40 UIDVALIDITY 900)"
        let other = "* STATUS Sent (MESSAGES 3 UIDNEXT 12 UIDVALIDITY 555)"
        let result = try await status(asking: "Archive", replyLines: otherFirst ? [other, asked] : [asked, other])
        #expect(result.messageCount == 7)
        #expect(result.nextUID == 40)
        #expect(result.uidValidity == 900)
    }

    /// A reply with only another mailbox's line, or no line, is not a status of
    /// the asked mailbox: the command fails instead of returning one.
    @Test(arguments: [
        ["* STATUS Sent (MESSAGES 3 UIDNEXT 12 UIDVALIDITY 555)"],
        [String]()
    ])
    func aReplyWithNoLineForTheAskedMailboxFails(lines: [String]) async throws {
        await #expect(throws: IMAPError.self) {
            _ = try await status(asking: "Archive", replyLines: lines)
        }
    }

    /// INBOX is case-insensitive (RFC 3501 section 5.1): a server may name it
    /// in another case than the command did.
    @Test
    func inboxMatchesInAnyCase() async throws {
        let result = try await status(
            asking: "inbox", replyLines: ["* STATUS INBOX (MESSAGES 2 UIDNEXT 9 UIDVALIDITY 77)"])
        #expect(result.messageCount == 2)
        #expect(result.uidValidity == 77)
    }

    /// A handler built through the generic initializer knows no mailbox: it takes
    /// any line, and a reply with none still succeeds with an empty status.
    @Test
    func aHandlerWithNoMailboxKeepsTheEmptyStatus() async throws {
        let empty = try await status(asking: "Archive", replyLines: [], nameBlind: true)
        #expect(empty == NIOIMAPCore.MailboxStatus())
        let any = try await status(
            asking: "Archive", replyLines: ["* STATUS Sent (MESSAGES 3 UIDNEXT 12 UIDVALIDITY 555)"], nameBlind: true)
        #expect(any.messageCount == 3)
    }

    /// Other names are compared exactly: a nested folder's line is not its parent's.
    @Test
    func aNestedFolderIsNotItsParent() async throws {
        await #expect(throws: IMAPError.self) {
            _ = try await status(
                asking: "Work", replyLines: ["* STATUS Work/Sub (MESSAGES 5 UIDNEXT 20 UIDVALIDITY 31)"])
        }
    }
}
