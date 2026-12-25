// SMTPServer+Capabilities.swift
// EHLO capability parsing and SIZE/8BITMIME helpers for SMTPServer.

import Foundation

extension SMTPServer {
    /**
     Fetch server capabilities using EHLO command

     This method sends the EHLO command to the server and processes its response
     to determine the server's supported features. It's called automatically during
     connection and after STARTTLS, but can be called manually if needed.

     - Returns: Array of capability strings reported by the server
     - Throws:
       - `SMTPError.unexpectedResponse` if the server refuses EHLO
       - `SMTPError.connectionFailed` if not connected
     - Note: Updates the internal capabilities array with the server's response
     */
    @discardableResult
    public func fetchCapabilities() async throws -> [String] {
        let permit = try await operationGate.acquire()
        defer { operationGate.release(permit) }
        return try await fetchCapabilities(holding: permit)
    }

    @discardableResult
    func fetchCapabilities(holding permit: SMTPOperationGate.Permit) async throws -> [String] {
        let command = EHLOCommand(clientIdentity: clientIdentity)

        do {
            let response = try await executeCommand(
                command,
                holding: permit,
                responseTimeout: connectionTimeouts.ehloResponse,
                timeoutReason: "EHLO timeout"
            )

            // Parse the capabilities from the raw response
            let capabilities = parseCapabilities(from: response)

            // Store capabilities for later use
            self.capabilities = capabilities

            return capabilities
        } catch {
            throw error
        }
    }

    /**
     Parse server capabilities from EHLO response
     - Parameter response: The EHLO response message
     - Returns: Array of server capabilities
     */
    func parseCapabilities(from response: String) -> [String] {
        // Create a new array for capabilities
        var parsedCapabilities = [String]()

        // Split the response into lines
        let lines = response.split(separator: "\n")

        // Process each line (skip the first line which is the greeting)
        for line in lines.dropFirst() {
            // Extract the capability (remove the response code prefix if present)
            let capabilityLine = line.trimmingCharacters(in: .whitespacesAndNewlines)

            // For EHLO responses, each line starts with a response code (e.g., "250-AUTH LOGIN PLAIN")
            let prefix = capabilityLine.prefix(4)
            if capabilityLine.count > 4 && (prefix.hasPrefix("250-") || prefix.hasPrefix("250 ")) {
                // Extract the capability (after the response code). EHLO keywords
                // must be recognized in any case (RFC 5321 section 4.1.1.1), so the
                // keyword is kept in upper case; its parameters stay as sent.
                let rawCapability = capabilityLine.dropFirst(4).trimmingCharacters(in: .whitespaces)
                let keywordEnd = rawCapability.firstIndex(of: " ") ?? rawCapability.endIndex
                let capabilityPart = rawCapability[..<keywordEnd].uppercased() + rawCapability[keywordEnd...]

                // Special handling for AUTH capability which may list multiple methods
                if capabilityPart.hasPrefix("AUTH ") {
                    // Add the base AUTH capability
                    parsedCapabilities.append("AUTH")

                    // Extract and add each individual auth method
                    let authMethods = capabilityPart.dropFirst(5).split(separator: " ")

                    for method in authMethods {
                        // SASL mechanism names are upper case by definition (RFC 4422
                        // section 3.1), so a lower-case spelling names the same mechanism.
                        let authMethod = "AUTH \(method.uppercased())"
                        parsedCapabilities.append(authMethod)
                    }
                } else {
                    // For other capabilities, add them as-is
                    parsedCapabilities.append(capabilityPart)
                }
            }
        }

        return parsedCapabilities
    }

    static func maximumMessageSizeOctets(from capabilities: [String]) -> Int? {
        for capability in capabilities {
            guard capability.hasPrefix("SIZE ") else { continue }
            let value = capability.dropFirst("SIZE ".count).trimmingCharacters(in: .whitespaces)
            guard let octets = Int(value), octets > 0 else { continue }
            return octets
        }
        return nil
    }
}
