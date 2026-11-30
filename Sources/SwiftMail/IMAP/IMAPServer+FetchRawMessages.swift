import Foundation

// MARK: - Raw Message Fetch

extension IMAPServer {
    /**
     Fetches a validated byte range of the complete raw message without setting `\\Seen`.

     The wire request is `BODY.PEEK[]<offset.count>`. The response must echo the
     section `[]` and the requested offset and contain at most `count` bytes. A result
     shorter than `count`, or empty, means the end of the message has been reached.
     Joining consecutive ranges gives the same bytes as
     ``fetchRawMessage(identifier:timeoutSeconds:)``, so a large message can be read
     with progress after each range and a deadline per range.

     - Parameters:
       - identifier: The identifier of the message
       - offset: The first byte to fetch, counted from the start of the message
       - count: The most bytes to fetch
       - timeoutSeconds: The deadline in seconds for this range; 10 when `nil`
     - Returns: Up to `count` bytes of the raw message starting at `offset`
     - Throws: `PartialFetchError.invalidRange` before sending anything for a negative
       offset, a count of zero or less, or a range beyond `UInt32`;
       `PartialFetchError.invalidResponse` if the answer does not match the request;
       `IMAPError.timeout` if the range does not arrive in time;
       `IMAPError.invalidArgument` for a timeout of zero or less
     */
    public func fetchRawMessage<T: MessageIdentifier>(
        identifier: T,
        offset: Int,
        count: Int,
        timeoutSeconds: Int? = nil
    ) async throws -> Data {
        let range = try PartialFetchRequest.byteRange(offset: offset, count: count)
        let command = FetchRawMessageCommand(identifier: identifier, timeoutSeconds: timeoutSeconds, range: range)
        return try await executeCommand(command)
    }

    /**
     Fetches the complete raw RFC 822 messages for a set of messages as a stream, without setting `\\Seen`.

     The wire request is a `FETCH`/`UID FETCH` of `BODY.PEEK[]`, one per chunk of at most
     `chunkSize` messages, which saves a round trip per message. Each message is yielded as soon
     as its FETCH response ends, as its exact bytes, so only one message at a time is held
     by this method. The stream itself buffers without limit, as
     ``fetchMessageInfos(using:options:headerFields:chunkSize:)`` does:
     a consumer slower than the network lets yielded messages pile up.

     A message the server does not answer is not yielded. Cancelling the consuming task
     cancels the producer and its current command, closing this connection if the command
     is executing and preventing later chunks. Cancellation while queued leaves the
     executing command alone. Explicit ``abort()`` finishes the stream with
     ``IMAPConnectionAbortedError``; messages already yielded remain valid.

     ```swift
     for try await (uid, data) in server.fetchRawMessages(using: UIDSet(uidRange)) {
         try data.write(to: url(for: uid))
     }
     ```

     - Parameters:
       - identifierSet: The messages to fetch. A `UIDSet` keys each element by UID,
         a `SequenceNumberSet` by sequence number. A set that ends in `*` is sent
         in one command.
       - chunkSize: The most messages one command asks for; 25 when `nil`. Zero or
         less sends the whole set in one command.
       - timeoutSeconds: The deadline for each command's complete answer; 60 seconds
         when `nil`. Raw bodies have no size bound: size it from the chunk's total `RFC822.SIZE`,
         as for ``fetchRawMessage(identifier:timeoutSeconds:)``.
     - Returns: A stream of `(identifier, data)` pairs. It finishes by throwing
       `IMAPError.emptyIdentifierSet`; `IMAPError.invalidArgument` for a timeout below one
       second; `IMAPError.timeout`; or `IMAPError.fetchFailed` if the server rejects the fetch or
       sends invalid data (in a UID fetch, a body without its message's UID). Messages yielded
       before the failure remain valid. A repeated body for an identifier already
       yielded in the same command is ignored.
     */
    public nonisolated func fetchRawMessages<T: MessageIdentifier>(
        using identifierSet: MessageIdentifierSet<T>,
        chunkSize: Int? = nil,
        timeoutSeconds: Int? = nil
    ) -> AsyncThrowingStream<(identifier: T, data: Data), Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let commands = try FetchRawMessagesCommand.chunks(
                        identifierSet: identifierSet, chunkSize: chunkSize, timeoutSeconds: timeoutSeconds,
                        sink: { continuation.yield((identifier: $0, data: $1)) }
                    )
                    for command in commands {
                        try Task.checkCancellation()
                        try await executeCommand(command)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }
}
