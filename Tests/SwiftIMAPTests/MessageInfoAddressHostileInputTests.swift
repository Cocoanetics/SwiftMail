// MessageInfoAddressHostileInputTests.swift
// Address data a server or a caller got wrong: nested groups, incomplete group members and
// control characters are kept as invalid, never reshaped into an address the source didn't name.

import Foundation
import NIO
import NIOIMAPCore
import Testing
@testable import SwiftMail

// MARK: - Hostile sources

private func envelopeAddress(
    _ name: String?, _ mailbox: String, host: String = "example.com"
) -> NIOIMAPCore.EmailAddress {
    NIOIMAPCore.EmailAddress(
        personName: name.map { ByteBuffer(string: $0) }, sourceRoot: nil,
        mailbox: ByteBuffer(string: mailbox), host: ByteBuffer(string: host)
    )
}

extension MessageInfoAddressTests {
    @Test("A group nested in another names only the addresses the server sent, never its markers")
    func nestedEnvelopeGroups() async throws {
        // `Team: x, Sub: y, z;, w;` as ENVELOPE group markers. swift-nio-imap never nests
        // groups: the outer start marker it can't close comes through as a plain address
        // without a host, and the stray end marker after `w` carries nothing.
        let envelope = "(NIL \"Hi\" ((\"Anna\" NIL \"anna\" \"example.com\")) NIL NIL "
            + "((NIL NIL \"Team\" NIL)(NIL NIL \"x\" \"example.com\")"
            + "(NIL NIL \"Sub\" NIL)(NIL NIL \"y\" \"example.com\")(NIL NIL \"z\" \"example.com\")(NIL NIL NIL NIL)"
            + "(NIL NIL \"w\" \"example.com\")(NIL NIL NIL NIL)) NIL NIL NIL \"<m@example.com>\")"
        let infos = try await AddressFieldIntegrationTests.executeFetch([
            "* 1 FETCH (UID 1 ENVELOPE \(envelope))\r\n",
            "A001 OK FETCH completed\r\n"
        ])
        let entries = try #require(infos.first).toAddresses
        #expect(entries == [
            .invalid("Team@"),
            .mailbox(.init(address: "x@example.com")),
            .group(name: "Sub", members: [.init(address: "y@example.com"), .init(address: "z@example.com")]),
            .mailbox(.init(address: "w@example.com"))
        ])
        #expect(entries.mailboxes.map(\.address) == [
            "x@example.com", "y@example.com", "z@example.com", "w@example.com"
        ])
    }

    @Test("A group holding an address the server couldn't complete is kept whole as invalid text")
    func envelopeGroupWithIncompleteMember() {
        let team = EmailAddressGroup(groupName: ByteBuffer(string: "Team"), sourceRoot: nil, children: [
            envelopeAddress(nil, "x"), envelopeAddress("Broken", "y", host: "not a host")
        ])
        let entries = [AddressListEntry].entries(fromEnvelope: [.group(team)])
        #expect(entries == [.invalid("Team: x@example.com, Broken <y@not a host>;")])
        #expect(entries.mailboxes.isEmpty)
        // Written out and read back, the text still names no address.
        #expect(AddressParser.parseAddressList(entries.map(\.description).joined(separator: ", ")).mailboxes.isEmpty)
    }

    @Test("An ENVELOPE mailbox with a control character stays invalid everywhere it is written")
    func envelopeControlStaysInvalid() throws {
        let entries = [AddressListEntry].entries(fromEnvelope: [
            .singleAddress(envelopeAddress("Victim", "victim\u{0007}")), .singleAddress(envelopeAddress(nil, "bob"))
        ])
        #expect(entries.first == .invalid("Victim <victim\u{0007}@example.com>"))

        var header = MessageInfo(sequenceNumber: SequenceNumber(1))
        header.fromAddresses = [.mailbox(Self.alice)]
        header.toAddresses = entries
        // The text older decoders read, and an EML round trip, never promote it to a mailbox.
        #expect(header.to.flatMap(AddressParser.parseAddressList).mailboxes.map(\.address) == ["bob@example.com"])
        let reparsed = try Message(emlData: Message(header: header, parts: []).emlData()).header
        #expect(reparsed.toAddresses.mailboxes.map(\.address) == ["bob@example.com"])
        #expect(reparsed.toAddresses.first?.isInvalid == true)
    }

    @Test("A caller-built mailbox whose address holds a control never serializes as a different address")
    func structuredControlAddressIsNotPromoted() throws {
        var header = MessageInfo(sequenceNumber: SequenceNumber(1))
        header.fromAddresses = [.mailbox(Self.alice)]
        header.toAddresses = [.mailbox(.init(address: "victim\u{0007}@example.com")), .mailbox(Self.bob)]

        let reparsed = try Message(emlData: Message(header: header, parts: []).emlData()).header
        #expect(reparsed.toAddresses.mailboxes == [Self.bob])
        #expect(reparsed.toAddresses.first?.isInvalid == true)
    }

    @Test("An MSG address with a control character stays invalid; a name-addr in the address property is read")
    func msgAddressText() throws {
        func recipient(_ index: Int, _ name: String, _ address: String) -> CFBNode {
            let children = mapiNodes([
                .int32(.recipientType, 1), .unicode(.displayName, name), .unicode(.smtpAddress, address)
            ], isTopLevel: false)
            return .storage(name: "__recip_version1.0_#0000000\(index)", children: children)
        }
        let recipients = [
            recipient(0, "Victim", "victim\u{0007}@example.com"),
            recipient(1, "Bob", "Robert <bob@example.com>")
        ]
        let msg = CompoundFileBuilder.build(
            root: mapiNodes([.unicode(.subject, "Hallo")], isTopLevel: true, extra: recipients)
        )

        let header = try MSGParser.parse(msg).header
        #expect(header.toAddresses == [.invalid("Victim <victim\u{0007}@example.com>"), .mailbox(Self.bob)])
        #expect(header.to.flatMap(AddressParser.parseAddressList).mailboxes == [Self.bob])
    }

    @Test("MSG text that names no valid address stays invalid through the strings and EML, however it looks")
    func msgInvalidTextStaysInvalid() throws {
        // A trailing line break is no part of the address, and a display name that
        // looks like an address is still only a name.
        let recipient = CFBNode.storage(name: "__recip_version1.0_#00000000", children: mapiNodes([
            .int32(.recipientType, 1), .unicode(.displayName, "Victim"), .unicode(.smtpAddress, "victim@example.com\n")
        ], isTopLevel: false))
        let msg = CompoundFileBuilder.build(root: mapiNodes([
            .unicode(.subject, "Hallo"),
            .unicode(.displayCc, "victim@example.com; Bob <bob@example.com>")
        ], isTopLevel: true, extra: [recipient]))

        let header = try MSGParser.parse(msg).header
        #expect(header.toAddresses == [.invalid("Victim <victim@example.com\n>")])
        #expect(header.ccAddresses == [.invalid("victim@example.com"), .invalid("Bob <bob@example.com>")])
        #expect(header.cc == ["\"victim@example.com\"", "\"Bob <bob@example.com>\""])

        // Read back from the legacy strings or from EML, every entry is the same invalid text.
        #expect(header.to.flatMap(AddressParser.parseAddressList) == header.toAddresses)
        #expect(header.cc.flatMap(AddressParser.parseAddressList) == header.ccAddresses)
        let reparsed = try Message(emlData: Message(header: header, parts: []).emlData()).header
        #expect(reparsed.toAddresses == header.toAddresses)
        #expect(reparsed.ccAddresses == header.ccAddresses)
    }
}
