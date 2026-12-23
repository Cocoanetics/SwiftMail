// FetchHeadersHandler.swift
// A specialized handler for IMAP fetch headers operations

import Foundation
@preconcurrency import NIOIMAP
import NIOIMAPCore
import NIO
import NIOConcurrencyHelpers

/// Handler for IMAP FETCH HEADERS command
final class FetchMessageInfoHandler: BaseIMAPCommandHandler<[MessageInfo]>, IMAPCommandHandler, @unchecked Sendable {
    /// Collected email headers
    private var messageInfos: [MessageInfo] = []
    private var currentSequenceNumber: SequenceNumber?
    private var currentHeaderLiteral = Data()
    private var collectingThreadingHeaders = false

    /// Shared with the call's other FETCH commands; see ``FetchReceiveBudget``.
    private let budget: FetchReceiveBudget?

    /// Set once the budget is exhausted: nothing read afterwards is kept or passed on.
    private var exceededBudget = false

    init(commandTag: String, promise: EventLoopPromise<[MessageInfo]>, budget: FetchReceiveBudget?) {
        self.budget = budget
        super.init(commandTag: commandTag, promise: promise)
    }

    override init(commandTag: String, promise: EventLoopPromise<[MessageInfo]>) {
        self.budget = nil
        super.init(commandTag: commandTag, promise: promise)
    }

    override func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Responses the same network read already decoded keep arriving until the close lands.
        guard !exceededBudget else { return }
        if let budget, case .fetch(let fetchResponse) = unwrapInboundIn(data) {
            do {
                if case .streamingBegin(_, let byteCount) = fetchResponse {
                    try budget.consumePayload(declaredByteCount: byteCount)
                } else if case .start = fetchResponse {
                    try budget.consumeReply()
                } else if case .startUID = fetchResponse {
                    try budget.consumeReply()
                }
            } catch {
                return failClosed(context: context, error: error)
            }
        }
        super.channelRead(context: context, data: data)
    }

    /// Fails the call rather than return part of it, and closes the connection: a server that
    /// sends more than allowed is not read from any further.
    private func failClosed(context: ChannelHandlerContext, error: Error) {
        exceededBudget = true
        lock.withLock { messageInfos.removeAll() }
        currentHeaderLiteral = Data()
        logger.warning("FETCH receive limit exceeded, closing connection: \(error)")
        failWithError(error)
        context.close(promise: nil)
    }

    /// Handle a tagged OK response by succeeding the promise with the mailbox info
    /// - Parameter response: The tagged response
    override func handleTaggedOKResponse(_ response: TaggedResponse) {
        // Call super to handle CLIENTBUG warnings
        super.handleTaggedOKResponse(response)

        // Succeed with the collected headers
        let collectedInfos = lock.withLock { self.messageInfos }
        succeedWithResult(collectedInfos)
    }

    /// Handle a tagged error response
    /// - Parameter response: The tagged response
    override func handleTaggedErrorResponse(_ response: TaggedResponse) {
        failWithError(IMAPError.fetchFailed(String(describing: response.state)))
    }

    /// Process an incoming response
    /// - Parameter response: The response to process
    /// - Returns: Whether the response was handled by this handler
    override func processResponse(_ response: Response) -> Bool {
        // Call the base class implementation to buffer the response
        let handled = super.processResponse(response)

        // Process fetch responses
        if case .fetch(let fetchResponse) = response {
            processFetchResponse(fetchResponse)
        }

        // Return the result from the base class
        return handled
    }

    /// Process a fetch response
    /// - Parameter fetchResponse: The fetch response to process
    private func processFetchResponse(_ fetchResponse: FetchResponse) {
        switch fetchResponse {
            case .simpleAttribute(let attribute):
                // Process simple attributes (no sequence number)
                processMessageAttribute(attribute, sequenceNumber: nil)

            case .start(let sequenceNumber):
                // Create a new header for this sequence number
                currentSequenceNumber = SequenceNumber(sequenceNumber.rawValue)
                currentHeaderLiteral.removeAll(keepingCapacity: true)
                collectingThreadingHeaders = false
                let messageInfo = MessageInfo(sequenceNumber: SequenceNumber(sequenceNumber.rawValue))
                lock.withLock {
                    self.messageInfos.append(messageInfo)
                }

            case .streamingBegin(let kind, _):
                collectingThreadingHeaders = Self.shouldCollectThreadingHeaders(for: kind)
                if collectingThreadingHeaders {
                    currentHeaderLiteral.removeAll(keepingCapacity: true)
                }

            case .streamingBytes(let data):
                guard collectingThreadingHeaders else { break }
                currentHeaderLiteral.append(contentsOf: data.readableBytesView)

            case .streamingEnd:
                guard collectingThreadingHeaders else { break }
                applyCollectedThreadingHeaders()
                collectingThreadingHeaders = false
                currentHeaderLiteral.removeAll(keepingCapacity: true)

            case .finish:
                currentSequenceNumber = nil
                collectingThreadingHeaders = false
                currentHeaderLiteral.removeAll(keepingCapacity: true)

            default:
                break
        }
    }

    private func applyCollectedThreadingHeaders() {
        // Legacy messages may contain raw 8-bit header bytes. Decode each line
        // independently with the same total UTF-8/Latin-1 policy used by the
        // EML parser so one malformed field cannot discard the entire literal.
        let headerBlock = EMLParser.decodeHeaderBlock(currentHeaderLiteral)

        // Parse once in lossless order; derive the legacy dict from the ordered result
        // so repeated fields never require two passes.
        let orderedHeaders = EMLParser.parseAllHeaders(headerBlock)
        let allHeaders = Dictionary(orderedHeaders.map { ($0.key, $0.value) },
                                    uniquingKeysWith: { _, last in last })

        // Headers already exposed via ENVELOPE or stored in dedicated fields
        let envelopeKeys: Set<String> = [
            "from",
            "to",
            "cc",
            "bcc",
            "subject",
            "date",
            "message-id",
            "in-reply-to",
            "references",
            "reply-to"
        ]

        let referencesValue = allHeaders["references"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let additionalHeaders = allHeaders.filter { !envelopeKeys.contains($0.key) }
        let additionalHeaderFields = orderedHeaders
            .filter { !envelopeKeys.contains($0.key) }
            .map { HeaderField(name: $0.key, value: $0.value) }

        lock.withLock {
            guard let index = currentMessageIndex() else { return }
            var header = self.messageInfos[index]

            Self.applyMissingStandardHeaders(allHeaders, ordered: orderedHeaders, to: &header)

            if let references = referencesValue, !references.isEmpty {
                let parsed = Self.parseMessageIDs(from: references)
                header.references = parsed.isEmpty ? nil : parsed
            }

            header.additionalFields = additionalHeaders.isEmpty ? nil : additionalHeaders
            header.additionalHeaderFields = additionalHeaderFields.isEmpty ? nil : additionalHeaderFields
            self.messageInfos[index] = header
        }
    }

    /// Populate standard message fields from a requested header literal when
    /// ENVELOPE was omitted or left a field nil. ENVELOPE values stay
    /// authoritative when both representations are present, whichever of the
    /// two the server sends first: ENVELOPE only sets an address field it has
    /// (an empty group counts), and the header only fills one still empty.
    /// A repeated address field gives the addresses of all its lines in order,
    /// as servers list them in ENVELOPE; each line is parsed on its own, so a
    /// malformed one cannot swallow the next. For From the first line that is not
    /// empty decides, as in ENVELOPE: when it has no address, it is the whole value.
    private static func applyMissingStandardHeaders(
        _ fields: [String: String],
        ordered: [(key: String, value: String)],
        to header: inout MessageInfo
    ) {
        let parsed = EMLParser.buildMessageInfo(from: fields)
        func lines(_ field: String) -> [[AddressListEntry]] {
            ordered.filter { $0.key == field }.map { AddressParser.parseAddressList($0.value) }.filter { !$0.isEmpty }
        }
        func addresses(_ field: String) -> [AddressListEntry] { lines(field).flatMap { $0 } }
        if header.subject == nil { header.subject = parsed.subject }
        if header.fromAddresses.isEmpty {
            let from = lines("from")
            header.fromAddresses = from.first.map { $0.mailboxes.isEmpty ? $0 : from.flatMap { $0 } } ?? []
        }
        if header.replyToAddresses.isEmpty { header.replyToAddresses = addresses("reply-to") }
        if header.toAddresses.isEmpty { header.toAddresses = addresses("to") }
        if header.ccAddresses.isEmpty { header.ccAddresses = addresses("cc") }
        if header.bccAddresses.isEmpty { header.bccAddresses = addresses("bcc") }
        if header.date == nil, let rawDate = fields["date"] {
            header.date = parseEnvelopeDate(rawDate)
        }
        if header.messageId == nil { header.messageId = parsed.messageId }
        if header.inReplyTo == nil, let rawInReplyTo = fields["in-reply-to"] {
            header.inReplyTo = MessageID(rawInReplyTo)
        }
    }

    private func currentMessageIndex() -> Int? {
        if let currentSequenceNumber,
           let index = messageInfos.firstIndex(where: { $0.sequenceNumber == currentSequenceNumber }) {
            return index
        }

        return messageInfos.indices.last
    }

    /// Process a message attribute and update the corresponding email header
    /// - Parameters:
    ///   - attribute: The message attribute to process
    ///   - sequenceNumber: The sequence number of the message (if known)
    private func processMessageAttribute(_ attribute: MessageAttribute, sequenceNumber: SequenceNumber?) {
        // If we don't have a sequence number, we can't update a header
        guard let sequenceNumber = sequenceNumber else {
            // For attributes that come without a sequence number, we assume they belong to the last header
            lock.withLock {
                if let lastIndex = self.messageInfos.indices.last {
                    var header = self.messageInfos[lastIndex]
                    updateHeader(&header, with: attribute)
                    self.messageInfos[lastIndex] = header
                }
            }
            return
        }

        // Find or create a header for this sequence number
        let seqNum = SequenceNumber(sequenceNumber.value)
        lock.withLock {
            if let index = self.messageInfos.firstIndex(where: { $0.sequenceNumber == seqNum }) {
                var header = self.messageInfos[index]
                updateHeader(&header, with: attribute)
                self.messageInfos[index] = header
            } else {
                var header = MessageInfo(sequenceNumber: seqNum)
                updateHeader(&header, with: attribute)
                self.messageInfos.append(header)
            }
        }
    }

    /// Update an email header with information from a message attribute.
    /// - Parameters:
    ///   - header: The header to update
    ///   - attribute: The attribute containing the information
    private func updateHeader(_ header: inout MessageInfo, with attribute: MessageAttribute) {
        switch attribute {
            case .envelope(let envelope):
                applyEnvelope(envelope, to: &header)
            case .uid(let uid):
                header.uid = UID(nio: uid)
            case .internalDate(let serverDate):
                header.internalDate = Self.date(from: serverDate)
            case .flags(let flags):
                header.flags = flags.map(self.convertFlag)
            case .body(.valid(let structure), _):
                header.parts = [MessagePart](structure)
            case .rfc822Size(let size):
                header.size = size
            default:
                break
        }
    }

    /// Pull envelope fields (subject, addresses, date, ids) onto a header in one
    /// shot so the top-level switch stays shallow.
    private func applyEnvelope(_ envelope: Envelope, to header: inout MessageInfo) {
        if let subject = envelope.subject?.stringValue {
            header.subject = subject.decodeMIMEHeader()
        }
        // A NIL list leaves what a header literal may already have supplied.
        if !envelope.from.isEmpty { header.fromAddresses = .entries(fromEnvelope: envelope.from) }
        if !envelope.reply.isEmpty { header.replyToAddresses = .entries(fromEnvelope: envelope.reply) }
        if !envelope.to.isEmpty { header.toAddresses = .entries(fromEnvelope: envelope.to) }
        if !envelope.cc.isEmpty { header.ccAddresses = .entries(fromEnvelope: envelope.cc) }
        if !envelope.bcc.isEmpty { header.bccAddresses = .entries(fromEnvelope: envelope.bcc) }
        if let date = envelope.date, let parsed = Self.parseEnvelopeDate(String(date)) {
            header.date = parsed
            // If parsing fails we silently fall through. Callers can use `internalDate`
            // (the server's receipt timestamp) as a stable fallback. We don't log here:
            // a large mailbox with many unparsable dates would flood stderr.
        }
        if let messageID = envelope.messageID {
            header.messageId = MessageID(String(messageID))
        }
        if let inReplyTo = envelope.inReplyTo {
            header.inReplyTo = MessageID(String(inReplyTo))
        }
    }

    /// Build a Foundation `Date` from the server's typed `ServerMessageDate`.
    private static func date(from serverDate: ServerMessageDate) -> Date? {
        let components = serverDate.components
        var dateComponents = DateComponents()
        dateComponents.year = components.year
        dateComponents.month = components.month
        dateComponents.day = components.day
        dateComponents.hour = components.hour
        dateComponents.minute = components.minute
        dateComponents.second = components.second
        dateComponents.timeZone = Foundation.TimeZone(secondsFromGMT: components.zoneMinutes * 60)
        return Calendar(identifier: .gregorian).date(from: dateComponents)
    }

    /// Convert a NIOIMAPCore.Flag to our MessageFlag type
    private func convertFlag(_ flag: NIOIMAPCore.Flag) -> Flag {
        let flagString = String(flag)

        switch flagString.uppercased() {
            case "\\SEEN":
                return .seen
            case "\\ANSWERED":
                return .answered
            case "\\FLAGGED":
                return .flagged
            case "\\DELETED":
                return .deleted
            case "\\DRAFT":
                return .draft
            default:
                // For any other flag, treat it as a custom flag
                return .custom(flagString)
        }
    }
}
