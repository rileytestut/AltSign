//
//  ALTSecurityKey.swift
//  AltSign
//
//  Sign-in support for Apple Accounts protected with security keys (FIDO).
//
//  Apple never sends six-digit verification codes to these accounts. Instead, its /auth endpoint returns an
//  "fsaChallenge" (a WebAuthn assertion request), which must be signed by one of the account's security keys
//  and posted to /auth/verify/security/key. This file talks to USB security keys directly over HID, using
//  CTAP2 (FIDO2) with a fallback to CTAP1 (U2F), so no extra software is needed.
//

import Foundation
import CryptoKit

public extension Notification.Name
{
    /// Posted on the main queue when AltSign is waiting for the user to plug in and touch a security key.
    /// userInfo["keyNames"] holds the names of the account's registered keys ([String]).
    static let ALTSecurityKeyTouchRequired = Notification.Name("ALTSecurityKeyTouchRequired")
}

struct SecurityKeyError: LocalizedError
{
    var errorDescription: String?

    init(_ message: String)
    {
        self.errorDescription = message
    }
}

struct SecurityKeyChallenge
{
    static let origin = "https://gsa.apple.com"

    var challenge: Data
    var rpID: String
    var credentialIDs: [Data]
    var keyNames: [String]

    /// Parses the JSON returned by GET https://gsa.apple.com/auth. Returns nil if the account doesn't use security keys.
    init?(authInfo: [String: Any])
    {
        let nested = (authInfo["fsaVerification"] as? [String: Any])?["fsaChallenge"] as? [String: Any]
        guard let fsa = (authInfo["fsaChallenge"] as? [String: Any]) ?? nested,
              let encodedChallenge = fsa["challenge"] as? String,
              let challenge = Data(flexibleBase64: encodedChallenge), challenge.count >= 16
        else { return nil }

        // Only ever sign for Apple.
        let rpID = (fsa["rpId"] as? String) ?? "apple.com"
        guard rpID == "apple.com" || rpID == "gsa.apple.com" else { return nil }

        var credentialIDs = ((fsa["keyHandles"] as? [String]) ?? []).compactMap { Data(flexibleBase64: $0) }
        if credentialIDs.isEmpty, let allowedCredentials = fsa["allowedCredentials"] as? String
        {
            credentialIDs = allowedCredentials.split(separator: ",").compactMap { Data(flexibleBase64: String($0)) }
        }
        guard !credentialIDs.isEmpty else { return nil }

        self.challenge = challenge
        self.rpID = rpID
        self.credentialIDs = credentialIDs
        self.keyNames = (authInfo["keyNames"] as? [String]) ?? []
    }
}

struct SecurityKeyAssertion
{
    var credentialID: Data
    var clientDataJSON: Data
    var authenticatorData: Data
    var signature: Data
    var userHandle: Data?

    /// The JSON body Apple expects at /auth/verify/security/key.
    func payload(for challenge: SecurityKeyChallenge) -> [String: Any]
    {
        return [
            "challenge": challenge.challenge.base64EncodedStringWithoutPadding,
            "clientData": self.clientDataJSON.base64EncodedString(),
            "signatureData": self.signature.base64EncodedString(),
            "authenticatorData": self.authenticatorData.base64EncodedString(),
            "userHandle": (self.userHandle ?? Data()).base64EncodedStringWithoutPadding,
            "credentialID": self.credentialID.base64EncodedStringWithoutPadding,
            "rpId": challenge.rpID,
        ]
    }
}

extension Data
{
    /// Decodes standard or URL-safe base64, with or without padding.
    init?(flexibleBase64 string: String)
    {
        var normalized = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "="))
        normalized += String(repeating: "=", count: (4 - normalized.count % 4) % 4)
        self.init(base64Encoded: normalized)
    }

    var base64EncodedStringWithoutPadding: String {
        return self.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    var base64URLEncodedStringWithoutPadding: String {
        return self.base64EncodedStringWithoutPadding.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }

    var sha256: Data {
        return Data(SHA256.hash(data: self))
    }
}

// MARK: - Signing -

enum SecurityKeySigner
{
    /// Signs `challenge` with whichever connected security key holds one of the account's credentials.
    /// Blocks until the key is touched or `timeout` passes, so never call this on the main thread.
    static func sign(_ challenge: SecurityKeyChallenge, timeout: TimeInterval = 90, touchRequired: @escaping () -> Void) throws -> SecurityKeyAssertion
    {
        #if os(macOS)
        let clientDataJSON = Data(#"{"type":"webauthn.get","challenge":"\#(challenge.challenge.base64URLEncodedStringWithoutPadding)","origin":"\#(SecurityKeyChallenge.origin)","crossOrigin":false}"#.utf8)
        let clientDataHash = clientDataJSON.sha256
        let rpIDHash = Data(challenge.rpID.utf8).sha256

        let keyNames = challenge.keyNames.isEmpty ? "" : " (" + challenge.keyNames.joined(separator: ", ") + ")"
        let deadline = Date().addingTimeInterval(timeout)

        var didNotify = false
        func notifyOnce()
        {
            guard !didNotify else { return }
            didNotify = true
            touchRequired()
        }

        // 1. Wait for a security key to be plugged in.
        var devices = FIDOHIDDevice.connectedDevices()
        while devices.isEmpty && Date() < deadline
        {
            notifyOnce()
            Thread.sleep(forTimeInterval: 0.5)
            devices = FIDOHIDDevice.connectedDevices()
        }
        guard !devices.isEmpty else { throw SecurityKeyError("No security key was found. Plug in one of your Apple Account's security keys\(keyNames) and try again.") }
        defer { devices.forEach { $0.close() } }

        // 2. Find the key that holds one of the account's credentials, without requiring a touch.
        var matches: [(device: FIDOHIDDevice, credentialIDs: [Data])] = []
        var unknown: [FIDOHIDDevice] = []
        var lastError: Error?

        for device in devices
        {
            do
            {
                try device.open()
                try device.initialize(busyDeadline: deadline)

                if device.supportsCBOR
                {
                    do
                    {
                        let response = try device.getAssertion(rpID: challenge.rpID, clientDataHash: clientDataHash, credentialIDs: challenge.credentialIDs, userPresence: false, deadline: Date().addingTimeInterval(5), busyDeadline: deadline)
                        let credentialID = response.mapValue?[intKey: 1]?.mapValue?[textKey: "id"]?.bytesValue
                        matches.append((device, credentialID.map { [$0] } ?? challenge.credentialIDs))
                    }
                    catch let error as CTAPStatusError where error.status == 0x2E // CTAP2_ERR_NO_CREDENTIALS
                    {
                        continue
                    }
                    catch let error as CTAPHIDBusyError
                    {
                        lastError = error
                    }
                    catch
                    {
                        unknown.append(device) // Can't tell silently (e.g. "up": false unsupported), so try it for real later.
                    }
                }
                else
                {
                    let validCredentialIDs = challenge.credentialIDs.filter { credentialID in
                        guard credentialID.count <= 255, let status = try? device.u2fAuthenticate(control: 0x07, clientDataHash: clientDataHash, appParameter: rpIDHash, keyHandle: credentialID).status else { return false }
                        return status == 0x6985 // "Test of user presence required" = this key handle belongs to this key.
                    }
                    if !validCredentialIDs.isEmpty { matches.append((device, validCredentialIDs)) }
                }
            }
            catch
            {
                lastError = error
            }
        }

        let candidates: [(device: FIDOHIDDevice, credentialIDs: [Data])] = matches + unknown.map { (device: $0, credentialIDs: challenge.credentialIDs) }
        guard !candidates.isEmpty else {
            if let lastError = lastError { throw lastError }
            throw SecurityKeyError("None of the connected security keys is registered with this Apple Account. Plug in one of your account's keys\(keyNames) and try again.")
        }

        // 3. Ask for a touch.
        notifyOnce()

        for (device, credentialIDs) in candidates
        {
            do
            {
                if device.supportsCBOR
                {
                    while true
                    {
                        do
                        {
                            let response = try device.getAssertion(rpID: challenge.rpID, clientDataHash: clientDataHash, credentialIDs: credentialIDs, userPresence: true, deadline: deadline)
                            guard let map = response.mapValue,
                                  let authenticatorData = map[intKey: 2]?.bytesValue,
                                  let signature = map[intKey: 3]?.bytesValue,
                                  let credentialID = map[intKey: 1]?.mapValue?[textKey: "id"]?.bytesValue ?? (credentialIDs.count == 1 ? credentialIDs[0] : nil)
                            else { throw SecurityKeyError("The security key returned an invalid response.") }

                            let userHandle = map[intKey: 4]?.mapValue?[textKey: "id"]?.bytesValue
                            return SecurityKeyAssertion(credentialID: credentialID, clientDataJSON: clientDataJSON, authenticatorData: authenticatorData, signature: signature, userHandle: userHandle)
                        }
                        catch let error as CTAPStatusError where error.status == 0x2F && Date() < deadline // CTAP2_ERR_USER_ACTION_TIMEOUT: ask again.
                        {
                            continue
                        }
                    }
                }
                else
                {
                    for credentialID in credentialIDs where credentialID.count <= 255
                    {
                        while Date() < deadline
                        {
                            let (status, data) = try device.u2fAuthenticate(control: 0x03, clientDataHash: clientDataHash, appParameter: rpIDHash, keyHandle: credentialID)
                            if status == 0x9000, data.count > 5
                            {
                                // U2F signs SHA256(appID) || flags || counter || clientDataHash, the same bytes as a WebAuthn assertion.
                                let authenticatorData = rpIDHash + Data(data[0..<5])
                                return SecurityKeyAssertion(credentialID: credentialID, clientDataJSON: clientDataJSON, authenticatorData: authenticatorData, signature: Data(data[5...]), userHandle: nil)
                            }
                            guard status == 0x6985 else { break } // Wrong key handle; try the next one.
                            Thread.sleep(forTimeInterval: 0.25) // Waiting for touch.
                        }
                    }
                }
            }
            catch
            {
                lastError = error
            }
        }

        if let error = lastError as? CTAPStatusError
        {
            switch error.status
            {
            case 0x2F: throw SecurityKeyError("The security key wasn't touched in time. Try again, and touch the key when it blinks.")
            case 0x27: throw SecurityKeyError("The security key request was declined.")
            case 0x36: throw SecurityKeyError("The security key requires its PIN, which AltServer doesn't support yet.")
            default: break
            }
        }
        throw lastError ?? SecurityKeyError("The security key wasn't touched in time. Try again, and touch the key when it blinks.")
        #else
        throw SecurityKeyError("Security keys are only supported by AltServer on macOS.")
        #endif
    }
}

// MARK: - CBOR (just enough for CTAP2) -

indirect enum CBOR
{
    case unsigned(UInt64)
    case negative(UInt64)
    case bytes(Data)
    case text(String)
    case array([CBOR])
    case map([(CBOR, CBOR)])
    case bool(Bool)
    case null

    var bytesValue: Data? { if case .bytes(let value) = self { return value }; return nil }
    var mapValue: [(CBOR, CBOR)]? { if case .map(let value) = self { return value }; return nil }

    func encoded() -> [UInt8]
    {
        switch self
        {
        case .unsigned(let value): return CBOR.header(0, value)
        case .negative(let value): return CBOR.header(1, value)
        case .bytes(let value): return CBOR.header(2, UInt64(value.count)) + [UInt8](value)
        case .text(let value):
            let utf8 = [UInt8](value.utf8)
            return CBOR.header(3, UInt64(utf8.count)) + utf8
        case .array(let values): return CBOR.header(4, UInt64(values.count)) + values.flatMap { $0.encoded() }
        case .map(let pairs): return CBOR.header(5, UInt64(pairs.count)) + pairs.flatMap { $0.0.encoded() + $0.1.encoded() }
        case .bool(let value): return [value ? 0xF5 : 0xF4]
        case .null: return [0xF6]
        }
    }

    private static func header(_ major: UInt8, _ value: UInt64) -> [UInt8]
    {
        let type = major << 5
        switch value
        {
        case 0 ..< 24: return [type | UInt8(value)]
        case 24 ..< 0x100: return [type | 24, UInt8(value)]
        case 0x100 ..< 0x10000: return [type | 25] + bigEndian(value, count: 2)
        case 0x10000 ..< 0x1_0000_0000: return [type | 26] + bigEndian(value, count: 4)
        default: return [type | 27] + bigEndian(value, count: 8)
        }
    }

    private static func bigEndian(_ value: UInt64, count: Int) -> [UInt8]
    {
        return (0 ..< count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
    }

    static func decode(_ bytes: [UInt8]) throws -> CBOR
    {
        var index = 0
        return try decodeItem(bytes, &index, depth: 0)
    }

    private static func decodeItem(_ bytes: [UInt8], _ index: inout Int, depth: Int) throws -> CBOR
    {
        guard depth < 16 else { throw SecurityKeyError("Invalid response from security key.") }

        func read(_ count: Int) throws -> [UInt8]
        {
            guard count >= 0, index + count <= bytes.count else { throw SecurityKeyError("Invalid response from security key.") }
            defer { index += count }
            return Array(bytes[index ..< index + count])
        }

        func readArgument(_ info: UInt8) throws -> UInt64
        {
            switch info
            {
            case 0 ..< 24: return UInt64(info)
            case 24: return try read(1).reduce(0) { ($0 << 8) | UInt64($1) }
            case 25: return try read(2).reduce(0) { ($0 << 8) | UInt64($1) }
            case 26: return try read(4).reduce(0) { ($0 << 8) | UInt64($1) }
            case 27: return try read(8).reduce(0) { ($0 << 8) | UInt64($1) }
            default: throw SecurityKeyError("Invalid response from security key.")
            }
        }

        func readLength(_ info: UInt8) throws -> Int
        {
            let length = try readArgument(info)
            guard length <= UInt64(bytes.count) else { throw SecurityKeyError("Invalid response from security key.") }
            return Int(length)
        }

        let initial = try read(1)[0]
        let major = initial >> 5
        let info = initial & 0x1F

        switch major
        {
        case 0: return .unsigned(try readArgument(info))
        case 1: return .negative(try readArgument(info))
        case 2: return .bytes(Data(try read(try readLength(info))))
        case 3: return .text(String(decoding: try read(try readLength(info)), as: UTF8.self))
        case 4:
            let count = try readLength(info)
            var values: [CBOR] = []
            for _ in 0 ..< count { values.append(try decodeItem(bytes, &index, depth: depth + 1)) }
            return .array(values)
        case 5:
            let count = try readLength(info)
            var pairs: [(CBOR, CBOR)] = []
            for _ in 0 ..< count
            {
                let key = try decodeItem(bytes, &index, depth: depth + 1)
                let value = try decodeItem(bytes, &index, depth: depth + 1)
                pairs.append((key, value))
            }
            return .map(pairs)
        case 6:
            _ = try readArgument(info) // Tag; ignore it and return the tagged item.
            return try decodeItem(bytes, &index, depth: depth + 1)
        default:
            switch info
            {
            case 20: return .bool(false)
            case 21: return .bool(true)
            case 25: _ = try read(2); return .null
            case 26: _ = try read(4); return .null
            case 27: _ = try read(8); return .null
            default: return .null
            }
        }
    }
}

extension Array where Element == (CBOR, CBOR)
{
    subscript(intKey key: UInt64) -> CBOR? {
        return self.first(where: { if case .unsigned(key) = $0.0 { return true }; return false })?.1
    }

    subscript(textKey key: String) -> CBOR? {
        return self.first(where: { if case .text(key) = $0.0 { return true }; return false })?.1
    }
}

/// CTAPHID_ERR_CHANNEL_BUSY: another app (e.g. a browser waiting for a security key) is using the key.
struct CTAPHIDBusyError: LocalizedError
{
    var errorDescription: String? {
        return NSLocalizedString("The security key is being used by another app, such as a browser asking for it. Finish or cancel that, then try again.", comment: "")
    }
}

struct CTAPStatusError: LocalizedError
{
    var status: UInt8

    var errorDescription: String? {
        return String(format: NSLocalizedString("The security key returned an error (CTAP 0x%02X).", comment: ""), self.status)
    }
}

// MARK: - USB HID transport (CTAPHID) -

#if os(macOS)
import IOKit
import IOKit.hid

private let fidoInputReportCallback: IOHIDReportCallback = { context, result, sender, type, reportID, report, reportLength in
    guard let context = context, reportLength > 0 else { return }
    let device = Unmanaged<FIDOHIDDevice>.fromOpaque(context).takeUnretainedValue()
    device.receive(Array(UnsafeBufferPointer(start: report, count: reportLength)))
}

final class FIDOHIDDevice
{
    private static let packetSize = 64

    private static let commandMessage: UInt8 = 0x03 // CTAPHID_MSG (U2F)
    private static let commandInit: UInt8 = 0x06    // CTAPHID_INIT
    private static let commandCBOR: UInt8 = 0x10    // CTAPHID_CBOR (CTAP2)
    private static let commandKeepAlive: UInt8 = 0x3B
    private static let commandError: UInt8 = 0x3F

    let device: IOHIDDevice
    let name: String

    private(set) var supportsCBOR = false

    private let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: FIDOHIDDevice.packetSize)
    private let condition = NSCondition()
    private var pendingReports: [[UInt8]] = []
    private var isRunning = false
    private var isOpen = false
    private var channelID: UInt32 = 0xFFFF_FFFF
    private let runLoopFinished = DispatchSemaphore(value: 0)

    static func connectedDevices() -> [FIDOHIDDevice]
    {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [kIOHIDDeviceUsagePageKey: 0xF1D0, kIOHIDDeviceUsageKey: 0x01] // FIDO Alliance usage page.
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)

        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return [] }
        return devices.map { FIDOHIDDevice(device: $0) }
    }

    init(device: IOHIDDevice)
    {
        self.device = device
        self.name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "Security key"
    }

    deinit
    {
        self.close()
        self.reportBuffer.deallocate()
    }

    func open() throws
    {
        guard !self.isOpen else { return }

        let result = IOHIDDeviceOpen(self.device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else { throw SecurityKeyError("Could not open \(self.name) (error \(result)).") }

        self.isOpen = true
        self.isRunning = true

        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            // CFRunLoopGetCurrent() is optional in some SDKs and not in others.
            let currentRunLoop: CFRunLoop? = CFRunLoopGetCurrent()
            guard let runLoop = currentRunLoop else {
                self.isRunning = false
                ready.signal()
                self.runLoopFinished.signal()
                return
            }
            IOHIDDeviceScheduleWithRunLoop(self.device, runLoop, CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceRegisterInputReportCallback(self.device, self.reportBuffer, FIDOHIDDevice.packetSize, fidoInputReportCallback, Unmanaged.passUnretained(self).toOpaque())
            ready.signal()

            while self.running
            {
                let result = CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.1, false)
                if result == .finished { Thread.sleep(forTimeInterval: 0.05) }
            }

            IOHIDDeviceRegisterInputReportCallback(self.device, self.reportBuffer, FIDOHIDDevice.packetSize, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(self.device, runLoop, CFRunLoopMode.defaultMode.rawValue)
            self.runLoopFinished.signal()
        }
        thread.name = "AltSign Security Key"
        thread.start()
        ready.wait()
    }

    func close()
    {
        guard self.isOpen else { return }
        self.isOpen = false

        self.condition.lock()
        self.isRunning = false
        self.condition.unlock()

        _ = self.runLoopFinished.wait(timeout: .now() + 2)
        IOHIDDeviceClose(self.device, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    private var running: Bool {
        self.condition.lock()
        defer { self.condition.unlock() }
        return self.isRunning
    }

    fileprivate func receive(_ report: [UInt8])
    {
        self.condition.lock()
        self.pendingReports.append(report)
        self.condition.signal()
        self.condition.unlock()
    }

    private func readPacket(deadline: Date) throws -> [UInt8]
    {
        self.condition.lock()
        defer { self.condition.unlock() }

        while self.pendingReports.isEmpty
        {
            guard self.condition.wait(until: deadline) || !self.pendingReports.isEmpty else { throw CTAPStatusError(status: 0x2F) }
        }
        return self.pendingReports.removeFirst()
    }

    private func writePacket(_ bytes: [UInt8]) throws
    {
        var packet = [UInt8](repeating: 0, count: FIDOHIDDevice.packetSize)
        packet.replaceSubrange(0 ..< bytes.count, with: bytes)

        let result = IOHIDDeviceSetReport(self.device, kIOHIDReportTypeOutput, 0, packet, packet.count)
        guard result == kIOReturnSuccess else { throw SecurityKeyError("Could not send data to \(self.name) (error \(result)).") }
    }

    /// Sends a CTAPHID request. While another app holds the key (CHANNEL_BUSY), keeps retrying until `busyDeadline`.
    private func transact(_ command: UInt8, _ payload: [UInt8], deadline: Date, busyDeadline: Date? = nil) throws -> [UInt8]
    {
        let busyDeadline = busyDeadline ?? deadline
        while true
        {
            do
            {
                return try self.transactOnce(command, payload, deadline: max(deadline, Date().addingTimeInterval(1)))
            }
            catch is CTAPHIDBusyError where Date() < busyDeadline
            {
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
    }
    
    private func transactOnce(_ command: UInt8, _ payload: [UInt8], deadline: Date) throws -> [UInt8]
    {
        self.condition.lock()
        self.pendingReports.removeAll()
        self.condition.unlock()

        let cid = self.channelID
        let cidBytes: [UInt8] = [UInt8(truncatingIfNeeded: cid >> 24), UInt8(truncatingIfNeeded: cid >> 16), UInt8(truncatingIfNeeded: cid >> 8), UInt8(truncatingIfNeeded: cid)]

        // Initialization packet, then continuation packets.
        var offset = min(payload.count, FIDOHIDDevice.packetSize - 7)
        try self.writePacket(cidBytes + [0x80 | command, UInt8(truncatingIfNeeded: payload.count >> 8), UInt8(truncatingIfNeeded: payload.count)] + payload[0 ..< offset])

        var sequence: UInt8 = 0
        while offset < payload.count
        {
            let end = min(offset + FIDOHIDDevice.packetSize - 5, payload.count)
            try self.writePacket(cidBytes + [sequence] + payload[offset ..< end])
            offset = end
            sequence += 1
        }

        while true
        {
            let packet = try self.readPacket(deadline: deadline)
            guard packet.count >= 7, Array(packet[0 ..< 4]) == cidBytes else { continue }

            let responseCommand = packet[4]
            if responseCommand == 0x80 | FIDOHIDDevice.commandKeepAlive { continue } // Still processing, or waiting for a touch.
            guard responseCommand & 0x80 != 0 else { continue }

            let length = Int(packet[5]) << 8 | Int(packet[6])
            var data = Array(packet[7 ..< min(packet.count, 7 + length)])

            var expectedSequence: UInt8 = 0
            while data.count < length
            {
                let continuation = try self.readPacket(deadline: deadline)
                guard continuation.count >= 5, Array(continuation[0 ..< 4]) == cidBytes, continuation[4] == expectedSequence else {
                    throw SecurityKeyError("Unexpected data from \(self.name).")
                }
                data += continuation[5 ..< min(continuation.count, 5 + (length - data.count))]
                expectedSequence += 1
            }

            if responseCommand == 0x80 | FIDOHIDDevice.commandError
            {
                if data.first == 0x06 { throw CTAPHIDBusyError() } // CTAPHID_ERR_CHANNEL_BUSY
                throw SecurityKeyError("\(self.name) reported a transport error (\(data.first ?? 0)).")
            }
            guard responseCommand == 0x80 | command else { throw SecurityKeyError("Unexpected response from \(self.name).") }
            return data
        }
    }

    func initialize(busyDeadline: Date) throws
    {
        self.channelID = 0xFFFF_FFFF

        let nonce = (0 ..< 8).map { _ in UInt8.random(in: 0 ... 255) }
        let response = try self.transact(FIDOHIDDevice.commandInit, nonce, deadline: Date().addingTimeInterval(3), busyDeadline: busyDeadline)
        guard response.count >= 17, Array(response[0 ..< 8]) == nonce else { throw SecurityKeyError("\(self.name) didn't respond correctly.") }

        self.channelID = UInt32(response[8]) << 24 | UInt32(response[9]) << 16 | UInt32(response[10]) << 8 | UInt32(response[11])
        self.supportsCBOR = response[16] & 0x04 != 0 // CAPABILITY_CBOR
    }

    /// CTAP2 authenticatorGetAssertion.
    func getAssertion(rpID: String, clientDataHash: Data, credentialIDs: [Data], userPresence: Bool, deadline: Date, busyDeadline: Date? = nil) throws -> CBOR
    {
        let allowList = CBOR.array(credentialIDs.map { CBOR.map([(.text("id"), .bytes($0)), (.text("type"), .text("public-key"))]) })
        let request = CBOR.map([
            (.unsigned(1), .text(rpID)),
            (.unsigned(2), .bytes(clientDataHash)),
            (.unsigned(3), allowList),
            (.unsigned(5), .map([(.text("up"), .bool(userPresence))])),
        ])

        let response = try self.transact(FIDOHIDDevice.commandCBOR, [0x02] + request.encoded(), deadline: deadline, busyDeadline: busyDeadline)
        guard let status = response.first else { throw SecurityKeyError("Empty response from \(self.name).") }
        guard status == 0 else { throw CTAPStatusError(status: status) }

        return try CBOR.decode(Array(response.dropFirst()))
    }

    /// CTAP1/U2F authenticate. Returns the status word and response data.
    func u2fAuthenticate(control: UInt8, clientDataHash: Data, appParameter: Data, keyHandle: Data) throws -> (status: UInt16, data: [UInt8])
    {
        let data = [UInt8](clientDataHash) + [UInt8](appParameter) + [UInt8(keyHandle.count)] + [UInt8](keyHandle)
        let apdu: [UInt8] = [0x00, 0x02, control, 0x00, 0x00, UInt8(truncatingIfNeeded: data.count >> 8), UInt8(truncatingIfNeeded: data.count)] + data + [0x00, 0x00]

        let response = try self.transact(FIDOHIDDevice.commandMessage, apdu, deadline: Date().addingTimeInterval(5), busyDeadline: Date().addingTimeInterval(30))
        guard response.count >= 2 else { throw SecurityKeyError("Invalid response from \(self.name).") }

        let status = UInt16(response[response.count - 2]) << 8 | UInt16(response[response.count - 1])
        return (status, Array(response.dropLast(2)))
    }
}
#endif
