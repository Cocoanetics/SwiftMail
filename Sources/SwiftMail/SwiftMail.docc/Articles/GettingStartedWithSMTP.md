# Getting Started with SMTP

Learn how to use SwiftMail's SMTP functionality to send emails.

## Overview

The `SMTPServer` class provides a Swift-native interface for sending emails via SMTP servers. This guide will walk you through the basic steps of connecting to an SMTP server and sending emails.

## Creating an SMTP Server Instance

First, create an instance of `SMTPServer` with your server details:

```swift
import SwiftMail

let smtpServer = SMTPServer(host: "smtp.example.com", port: 587)
```

Common SMTP ports:
- 587: STARTTLS (recommended)
- 465: SSL/TLS
- 25: Unencrypted (not recommended)

## Configuring the EHLO Client Identity

SMTP begins a session by sending a client identity with `EHLO`. SwiftMail
defaults to the RFC 5321 address literal `[127.0.0.1]`, which requires no
hostname, Bonjour, DNS, or local-network lookup and does not disclose the
device's name.

If your SMTP provider expects a stable, fully-qualified domain name, configure
one explicitly:

```swift
let smtpServer = SMTPServer(
    host: "smtp.example.com",
    port: 587,
    clientIdentity: "mail.example.com"
)
```

SwiftMail uses the configured value for the initial `EHLO` and again after a
STARTTLS upgrade. Because the initial command can be sent before encryption,
do not put private device or user information in this value. The identity must
be a single printable ASCII domain or address literal as defined by
[RFC 5321](https://www.rfc-editor.org/rfc/rfc5321.html#section-4.1.1.1).

## Configuring Connection Timeouts

``SMTPServer/connect()`` waits for the server's greeting, the `EHLO` reply and,
when it upgrades the connection, the `STARTTLS` reply. The greeting wait defaults
to the five minutes recommended in [RFC 5321 section 4.5.3.2.1](https://www.rfc-editor.org/rfc/rfc5321.html#section-4.5.3.2.1),
because some servers hold back their greeting while they check a new connection.
You can shorten or lengthen each wait:

```swift
let timeouts = SMTPConnectionTimeouts(greeting: 30)
let smtpServer = SMTPServer(
    host: "smtp.example.com",
    port: 587,
    connectionTimeouts: timeouts
)
```

When a wait expires, the error names the step: `Greeting timeout`,
`EHLO timeout` or `STARTTLS timeout`. Before the upgrade it is reported as
``SMTPError/connectionFailed(_:)``; during the STARTTLS upgrade, including the
`EHLO` that follows it, it is reported as ``SMTPError/tlsFailed(_:)``.

When the server refuses at one of these steps, for example with a `554` greeting,
the error is ``SMTPError/unexpectedResponse(_:)`` with the server's reply, so you
can tell a refusal from a server that asks you to come back later.

## Configuring Submission Timeouts

SwiftMail uses separate timeout budgets for the SMTP command replies, message
content upload, and final acceptance reply. The defaults follow the client
recommendations in [RFC 5321 section 4.5.3.2](https://www.rfc-editor.org/rfc/rfc5321.html#section-4.5.3.2).
You can customize them for a server or network with different requirements:

```swift
let timeouts = SMTPSubmissionTimeouts(
    contentUpload: 5 * 60,
    contentResponse: 15 * 60
)
let smtpServer = SMTPServer(
    host: "smtp.example.com",
    port: 587,
    submissionTimeouts: timeouts
)
```

The content-upload value is a per-buffer budget: SwiftMail transmits message
content in bounded buffers and resets that budget after every successful flush.
The final-response budget starts only after the message content and terminating
dot have been flushed, so a slow but progressing upload cannot consume the
server-processing allowance.

## Connecting and Authentication

Connect to the server and authenticate with your credentials:

```swift
try await smtpServer.connect()
try await smtpServer.login(username: "user@example.com", password: "password")
```

## Creating and Sending Emails

Create an email message and send it:

```swift
// Create a new email
let message = Email()
message.from = "sender@example.com"
message.to = ["recipient@example.com"]
message.subject = "Hello from SwiftMail"
message.text = "This is a test email sent using SwiftMail."

// Send the email
try await smtpServer.send(message)
```

## Adding Attachments

You can add attachments to your emails:

```swift
let attachment = Attachment(
    filename: "document.pdf",
    mimeType: "application/pdf",
    data: fileData
)
message.attachments.append(attachment)
```

## Error Handling

SwiftMail uses Swift's error handling system. Failures before the SMTP mail
transaction starts — connectivity problems, authentication failures, invalid
addresses, oversized messages — surface as ``SMTPError`` and can follow your
normal retry policy.

Once the transaction has started, ``SMTPServer/sendEmail(_:)`` and
``SMTPServer/sendRawMessage(_:from:to:)`` throw ``SMTPSendError``, which
classifies the outcome so a durable outbox can make safe retry decisions
without parsing error strings:

```swift
do {
    let result = try await smtpServer.sendEmail(email)
    print("Accepted: \(result.response.code) \(result.response.message)")
} catch let error as SMTPSendError {
    switch error.retryDisposition {
    case .retryable:
        // The server provably did not accept the message — requeue it.
        break
    case .permanent:
        // Explicitly rejected with a permanent error — do not retry.
        break
    case .unsafeToRetry:
        // The message content was transmitted but no clear final reply
        // arrived. The server may have accepted it; retrying automatically
        // could deliver the email twice. Reconcile out of band first.
        break
    }
} catch {
    // Failed before the dialogue started — normal retry policy applies.
    print("SMTP error: \(error)")
}
```

An ``SMTPSendError`` also reports the ``SMTPSendError/phase-swift.property``
the dialogue reached, what is known about the server's
``SMTPSendError/acceptance-swift.property`` of the message, the explicit
server ``SMTPSendError/response`` when one was received, and the
``SMTPSendError/rejectedRecipient`` when a `RCPT TO` was refused.
When the reason is `.timedOut`, ``SMTPSendError/timeoutStage`` distinguishes a
stalled SMTP command write, a command-response wait, a message-content upload
buffer, and the final response after the DATA terminator. This lets diagnostics
identify which configurable timeout budget expired without parsing description
strings while preserving the payload-free reason case from SwiftMail 1.10.

## Next Steps

- Learn more about SMTP operations in <doc:SendingEmailsWithSMTP>
- Explore the ``SMTPServer`` API documentation
- Check out the demo apps in the repository

## Topics

- ``SMTPServer``
- ``SMTPConnectionTimeouts``
- ``SMTPSubmissionTimeouts``
