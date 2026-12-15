// TaggedCommand+StringTag.swift
// Bridges SwiftMail's string command tags to swift-nio-imap's validated Command.Tag

import NIOIMAPCore

extension Command.Tag {
    /// Creates a tag from one SwiftMail generated itself.
    ///
    /// SwiftMail keeps command tags as strings (`A001` from `generateCommandTag()`), while
    /// swift-nio-imap 0.5.0 validates them as `Command.Tag`. A tag SwiftMail produces is always
    /// valid, so an invalid one is a programming error rather than something to handle.
    init(generated tag: String) {
        guard let validTag = Command.Tag(tag) else {
            preconditionFailure("Invalid IMAP command tag: \(String(reflecting: tag))")
        }
        self = validTag
    }
}

extension TaggedCommand {
    /// Creates a tagged command from a tag SwiftMail generated itself.
    init(tag: String, command: Command) {
        self.init(tag: Command.Tag(generated: tag), command: command)
    }
}
