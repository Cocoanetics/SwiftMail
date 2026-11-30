import Foundation

extension IMAPNamedConnection {
    /// Fetch message structure for a single message identifier.
    ///
    /// Named parts get their filename checked against their MIME header, as
    /// in ``IMAPServer/fetchStructure(_:)``.
    /// `CancellationError` and ``IMAPConnectionAbortedError`` propagate even when
    /// the optional MIME-header fetch fails.
    public func fetchStructure<T: MessageIdentifier>(_ identifier: T) async throws -> [MessagePart] {
        let parts = try await executeCommand(FetchStructureCommand(identifier: identifier))
        let sections = parts.sectionsForFilenameCheck
        guard !sections.isEmpty else { return parts }
        do {
            let headers = try await executeCommand(FetchMIMEHeadersCommand(identifier: identifier, sections: sections))
            return parts.restoringFilenames(fromMIMEHeaders: headers)
        } catch let error where error is CancellationError || error is IMAPConnectionAbortedError {
            throw error
        } catch {
            return parts
        }
    }

    /// Fetch a specific body section for a message.
    public func fetchPart<T: MessageIdentifier>(section: Section, of identifier: T) async throws -> Data {
        let command = FetchMessagePartCommand(identifier: identifier, section: section)
        return try await executeCommand(command)
    }

    /// Fetch a validated byte range of a message part without setting `\Seen`
    /// (`BODY.PEEK[section]<offset.count>`), as in
    /// ``IMAPServer/fetchPart(section:of:offset:count:)``.
    /// Returned bytes remain transfer-encoded; callers should join chunks before decoding.
    public func fetchPart<T: MessageIdentifier>(
        section: Section,
        of identifier: T,
        offset: Int,
        count: Int
    ) async throws -> Data {
        let range = try PartialFetchRequest.byteRange(offset: offset, count: count)
        return try await executeCommand(FetchMessagePartCommand(identifier: identifier, section: section, range: range))
    }

    /// Fetch multiple body parts in a pipelined burst (RFC 3501 §5.5).
    /// Sends all FETCH commands without awaiting individual responses.
    /// Significantly faster than sequential fetchPart calls (~3-5x for body fetching).
    /// - Parameter parts: Array of (uid, section) pairs to fetch.
    /// - Parameter timeoutSeconds: Timeout for the entire batch. Defaults to a value
    ///   scaled with the batch size (60s for one part, +30s per additional part,
    ///   capped at 300s) so large batches keep parity with serial per-part timeouts.
    /// - Returns: Dictionary mapping UID to array of (section, data) results.
    /// - Throws: If the connection is unavailable, response routing cannot be
    ///   verified, a parser limit is violated, or every command in the batch fails.
    public func fetchPartsPipelined(
        parts: [(uid: UID, section: Section)],
        timeoutSeconds: Int? = nil
    ) async throws -> [UID: [(section: Section, data: Data)]] {
        try await withAuthenticatedOperation { [self] in
            let results = try await connection.executePipelinedFetchParts(
                requests: parts,
                timeoutSeconds: timeoutSeconds
            )
            try recordActivity()
            var grouped: [UID: [(section: Section, data: Data)]] = [:]
            for result in results {
                grouped[result.uid, default: []].append((section: result.section, data: result.data))
            }
            return grouped
        }
    }

    /// Fetch a full raw RFC822 message, as in
    /// ``IMAPServer/fetchRawMessage(identifier:timeoutSeconds:)``: the whole message has to
    /// arrive within `timeoutSeconds` (10 when `nil`).
    public func fetchRawMessage<T: MessageIdentifier>(identifier: T, timeoutSeconds: Int? = nil) async throws -> Data {
        let command = FetchRawMessageCommand(identifier: identifier, timeoutSeconds: timeoutSeconds)
        return try await executeCommand(command)
    }

    /// Fetch a validated byte range of the complete raw message without setting `\Seen`
    /// (`BODY.PEEK[]<offset.count>`), as in
    /// ``IMAPServer/fetchRawMessage(identifier:offset:count:timeoutSeconds:)``: the range has to
    /// arrive within `timeoutSeconds` (10 when `nil`). A result shorter than `count`, or empty,
    /// means the end of the message has been reached.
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

    /// Fetch the raw header lines of the named fields for a set of messages
    /// (`BODY.PEEK[HEADER.FIELDS (...)]`), keyed by identifier, as in
    /// ``IMAPServer/fetchHeaderFields(_:using:chunkSize:timeoutSeconds:)``: one command
    /// per chunk of at most `chunkSize` messages (200 when `nil`), each with a deadline
    /// of `timeoutSeconds` (30 when `nil`).
    public func fetchHeaderFields<T: MessageIdentifier>(
        _ fields: [String],
        using identifierSet: MessageIdentifierSet<T>,
        chunkSize: Int? = nil,
        timeoutSeconds: Int? = nil
    ) async throws -> [T: Data] {
        let commands = try FetchHeaderFieldsCommand.chunks(
            fields: fields, identifierSet: identifierSet, chunkSize: chunkSize, timeoutSeconds: timeoutSeconds
        )
        var blocks: [T: Data] = [:]
        for command in commands {
            try Task.checkCancellation()
            blocks.merge(try await executeCommand(command)) { _, latest in latest }
        }
        return blocks
    }

    /// Fetch the complete raw messages for a set of messages as a stream
    /// (`BODY.PEEK[]`), as in
    /// ``IMAPServer/fetchRawMessages(using:chunkSize:timeoutSeconds:)``: one command per chunk
    /// of at most `chunkSize` messages (25 when `nil`), each with a deadline of
    /// `timeoutSeconds` (60 when `nil`).
    /// Cancelling the consuming task cancels the producer and its current command,
    /// closing this connection if the command is executing and preventing later chunks.
    /// Cancellation while queued leaves the executing command alone. Explicit ``abort()``
    /// finishes the stream with ``IMAPConnectionAbortedError``; yielded values remain valid.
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

    /// Fetch message metadata for one identifier.
    /// - Parameters:
    ///   - identifier: The message identifier to fetch.
    ///   - options: Which attributes to request. Defaults to `.default`.
    ///   - headerFields: Optional named header fields to request via `BODY.PEEK[HEADER.FIELDS (...)]`.
    ///   - limits: Receive limits for this call; see ``FetchReceiveLimits``.
    public func fetchMessageInfo<T: MessageIdentifier>(
        for identifier: T,
        options: FetchMessageInfoOptions = .default,
        headerFields: [String]? = nil,
        limits: FetchReceiveLimits = .unlimited
    ) async throws -> MessageInfo? {
        try await fetchMessageInfosBulk(
            using: MessageIdentifierSet<T>(identifier), options: options, headerFields: headerFields, limits: limits
        ).first
    }

    /// Fetch message metadata in a single FETCH/UID FETCH command.
    /// - Parameters:
    ///   - identifierSet: The identifiers to fetch.
    ///   - options: Which attributes to request. Defaults to `.default`.
    ///   - headerFields: Optional named header fields. See `FetchMessageInfoOptions.newsletterHeaderFields`.
    ///   - limits: Receive limits for this call; see ``FetchReceiveLimits``.
    public func fetchMessageInfosBulk<T: MessageIdentifier>(
        using identifierSet: MessageIdentifierSet<T>,
        options: FetchMessageInfoOptions = .default,
        headerFields: [String]? = nil,
        limits: FetchReceiveLimits = .unlimited
    ) async throws -> [MessageInfo] {
        let command = FetchMessageInfoCommand(
            identifierSet: identifierSet, options: options, headerFields: headerFields,
            budget: try FetchReceiveBudget.make(for: limits)
        )
        return try await executeCommand(command)
    }

    /// Fetch message metadata for a UID range in a single command.
    public func fetchMessageInfos(
        uidRange: PartialRangeFrom<UID>,
        options: FetchMessageInfoOptions = .default,
        headerFields: [String]? = nil,
        limits: FetchReceiveLimits = .unlimited
    ) async throws -> [MessageInfo] {
        try await fetchMessageInfosBulk(using: UIDSet(uidRange), options: options,
                                        headerFields: headerFields, limits: limits)
    }

    /// Fetch message metadata for a UID range in a single command.
    public func fetchMessageInfos(
        uidRange: ClosedRange<UID>,
        options: FetchMessageInfoOptions = .default,
        headerFields: [String]? = nil,
        limits: FetchReceiveLimits = .unlimited
    ) async throws -> [MessageInfo] {
        try await fetchMessageInfosBulk(using: UIDSet(uidRange), options: options,
                                        headerFields: headerFields, limits: limits)
    }

    /// Fetch message metadata for a sequence-number range in a single command.
    public func fetchMessageInfos(
        sequenceRange: PartialRangeFrom<SequenceNumber>,
        options: FetchMessageInfoOptions = .default,
        headerFields: [String]? = nil,
        limits: FetchReceiveLimits = .unlimited
    ) async throws -> [MessageInfo] {
        try await fetchMessageInfosBulk(using: SequenceNumberSet(sequenceRange), options: options,
                                        headerFields: headerFields, limits: limits)
    }

    /// Fetch message metadata for a sequence-number range in a single command.
    public func fetchMessageInfos(
        sequenceRange: ClosedRange<SequenceNumber>,
        options: FetchMessageInfoOptions = .default,
        headerFields: [String]? = nil,
        limits: FetchReceiveLimits = .unlimited
    ) async throws -> [MessageInfo] {
        try await fetchMessageInfosBulk(using: SequenceNumberSet(sequenceRange), options: options,
                                        headerFields: headerFields, limits: limits)
    }

    /// Stream message metadata for a set of identifiers, auto-chunking large sets.
    ///
    /// Chunk size defaults to `options.suggestedChunkSize` — lighter per-message payloads
    /// (e.g. `.uidFlagsOnly`, `.slim`) take larger chunks so the same total fetch needs
    /// fewer round trips. Pass `chunkSize` to override.
    /// Cancelling the consuming task cancels the producer and its current command,
    /// closing this connection if the command is executing and preventing later chunks.
    /// Cancellation while queued leaves the executing command alone. Explicit ``abort()``
    /// finishes the stream with ``IMAPConnectionAbortedError``; yielded values remain valid.
    ///
    /// - Parameters:
    ///   - identifierSet: The identifiers to fetch.
    ///   - options: Which attributes to request. Defaults to `.default`.
    ///   - headerFields: Optional named header fields.
    ///   - chunkSize: Override for the auto-derived chunk size.
    ///   - limits: Receive limits shared by every chunk; see ``FetchReceiveLimits``.
    /// - Returns: An `AsyncThrowingStream` yielding `MessageInfo` one at a time.
    public nonisolated func fetchMessageInfos<T: MessageIdentifier>(
        using identifierSet: MessageIdentifierSet<T>,
        options: FetchMessageInfoOptions = .default,
        headerFields: [String]? = nil,
        chunkSize: Int? = nil,
        limits: FetchReceiveLimits = .unlimited
    ) -> AsyncThrowingStream<MessageInfo, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard !identifierSet.isEmpty else {
                        throw IMAPError.emptyIdentifierSet
                    }

                    let budget = try FetchReceiveBudget.make(for: limits)
                    let chunks = identifierSet.chunked(size: chunkSize ?? options.suggestedChunkSize)

                    for chunk in chunks {
                        try Task.checkCancellation()
                        let command = FetchMessageInfoCommand(
                            identifierSet: chunk, options: options, headerFields: headerFields, budget: budget
                        )
                        let result = try await executeCommand(command)
                        for header in result {
                            continuation.yield(header)
                        }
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
