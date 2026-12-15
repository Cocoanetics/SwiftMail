import Foundation
import NIO
import NIOIMAP
import NIOIMAPCore

/// Command that issues an ESEARCH-style search when the server advertises the
/// ESEARCH capability (RFC 4731), and gracefully falls back to a plain SEARCH
/// otherwise.
///
/// The generic parameter ``T`` selects sequence numbers vs. UIDs, mirroring
/// ``SearchCommand``.
struct ExtendedSearchCommand<T: MessageIdentifier>: IMAPTaggedCommand, Sendable {
    typealias ResultType = ExtendedSearchResult<T>
    typealias HandlerType = ExtendedSearchHandler<T>

    /// Optional set of messages to limit the search scope.
    let identifierSet: MessageIdentifierSet<T>?
    /// Criteria that all messages must satisfy.
    let criteria: [SearchCriteria]
    /// Optional server-side sort criteria.
    let sortCriteria: [SortCriterion]
    /// Charset used when emitting `SORT`.
    let sortCharset: String
    /// Calendar used for date-to-day conversions.
    let calendar: Calendar
    /// Whether to issue SORT/UID SORT instead of SEARCH/UID SEARCH.
    let useSort: Bool
    /// Whether the server supports ESEARCH (determines which command is sent).
    let useEsearch: Bool
    /// Optional window for paged (PARTIAL) results. Only used when `useEsearch` is true.
    /// When non-nil, `PARTIAL` is requested instead of `ALL`.
    let partialRange: NIOIMAPCore.PartialRange?
    /// Whether ESEARCH asks for `ALL` when there is no `partialRange`. `false` requests only
    /// `COUNT MIN MAX`, which keeps the reply one short line however many messages match.
    let returnsAll: Bool

    var timeoutSeconds: Int { return 60 }

    init(
        identifierSet: MessageIdentifierSet<T>? = nil,
        criteria: [SearchCriteria],
        sortCriteria: [SortCriterion] = [],
        sortCharset: String = "UTF-8",
        calendar: Calendar = Calendar(identifier: .gregorian),
        useSort: Bool = false,
        useEsearch: Bool,
        partialRange: NIOIMAPCore.PartialRange? = nil,
        returnsAll: Bool = true
    ) {
        self.identifierSet = identifierSet
        self.criteria = criteria
        self.sortCriteria = sortCriteria
        self.sortCharset = sortCharset
        self.calendar = calendar
        self.useSort = useSort
        self.useEsearch = useEsearch
        self.partialRange = partialRange
        self.returnsAll = returnsAll
    }

    func validate() throws {
        guard !criteria.isEmpty else {
            throw IMAPError.invalidArgument("Search criteria cannot be empty")
        }
        guard !useSort || !sortCriteria.isEmpty else {
            throw IMAPError.invalidArgument("Sort criteria cannot be empty when SORT is enabled")
        }
        guard !useSort || CharacterSetName(sortCharset) != nil else {
            throw IMAPError.invalidArgument(
                "Sort charset \(String(reflecting: sortCharset)) is not a valid IMAP charset"
            )
        }
        for criterion in criteria { try criterion.validate() }
    }

    func makeHandler(
        commandTag: String,
        promise: EventLoopPromise<ExtendedSearchResult<T>>
    ) -> ExtendedSearchHandler<T> {
        let handler = ExtendedSearchHandler<T>(commandTag: commandTag, promise: promise)
        handler.requestedOptions = returnOptions
        handler.expectsSort = useSort
        return handler
    }

    /// The ESEARCH return options this command sends; empty for a plain SEARCH or SORT.
    var returnOptions: [SearchReturnOption] {
        guard useEsearch else { return [] }
        if let range = partialRange {
            // PARTIAL and ALL are mutually exclusive; use PARTIAL for paged results.
            return [.count, .min, .max, .partial(range)]
        }
        return returnsAll ? [.count, .min, .max, .all] : [.count, .min, .max]
    }

    func toTaggedCommand(tag: String) -> TaggedCommand {
        var nioCriteria = criteria.map { $0.toNIO(calendar: calendar) }

        // Prepend identifier set scope as a search key so the search is
        // limited to the caller-provided message set (RFC 3501 §6.4.4).
        if let identifierSet {
            let scopeKey: SearchKey = T.self == UID.self
                ? .uid(.set(identifierSet.toNIOSet()))
                : .sequenceNumbers(.set(identifierSet.toNIOSet()))
            nioCriteria.insert(scopeKey, at: 0)
        }

        let key = SearchKey.and(nioCriteria)
        let charset = SearchCriteria.searchCharset(for: criteria)

        let returnOptions = self.returnOptions

        if useSort {
            // Only SORT sends the charset; validate() has rejected an invalid one by now.
            guard let sortCharset = CharacterSetName(self.sortCharset) else {
                preconditionFailure("validate() rejects a sortCharset that is not a valid IMAP charset")
            }
            if T.self == UID.self {
                return TaggedCommand(
                    tag: tag,
                    command: .uidSort(
                        criteria: sortCriteria,
                        charset: sortCharset,
                        key: key,
                        returnOptions: returnOptions
                    )
                )
            } else {
                return TaggedCommand(
                    tag: tag,
                    command: .sort(criteria: sortCriteria, charset: sortCharset, key: key, returnOptions: returnOptions)
                )
            }
        } else if T.self == UID.self {
            return TaggedCommand(
                tag: tag,
                command: .uidSearch(key: key, charset: charset, returnOptions: returnOptions)
            )
        } else {
            return TaggedCommand(
                tag: tag,
                command: .search(key: key, charset: charset, returnOptions: returnOptions)
            )
        }
    }
}
