import NIOIMAPCore

final class EnableHandler: BaseIMAPCommandHandler<[Capability]>, IMAPCommandHandler, @unchecked Sendable {
    private var enabledCapabilities: [Capability] = []
    private var seenCapabilities: Set<Capability> = []

    override func handleTaggedOKResponse(_ response: TaggedResponse) {
        super.handleTaggedOKResponse(response)
        succeedWithResult(lock.withLock { enabledCapabilities })
    }

    override func handleUntaggedResponse(_ response: Response) -> Bool {
        if case .untagged(.enableData(let capabilities)) = response {
            lock.withLock {
                for capability in capabilities {
                    // Uppercasing an ASCII atom keeps it an atom, so the fallback never applies.
                    let capability = Capability(String(capability).uppercased()) ?? capability
                    guard seenCapabilities.insert(capability).inserted else { continue }
                    enabledCapabilities.append(capability)
                }
            }
            return false
        }
        return super.handleUntaggedResponse(response)
    }
}
