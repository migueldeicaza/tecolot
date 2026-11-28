//
// ProgramResumeParser.swift
// TecolotSessionHost
//
// Strict OSC 7577 (Program Resume Protocol, draft rev 0.5) parser and MAC
// verifier. Implements exact evaluation order:
//   1. Reserved `?` body -> ignored
//   2. Payload cap (8192 bytes, >= 2048 spec floor) -> ignored
//   3. MAC verification FIRST over raw received bytes -> ignored on mismatch
//   4. `pid`, `time` (+/-60s skew, monotonic per PID) & ownership -> ignored
//   5. Full grammar / `need` / unknown-key / Base64 / UTF-8 / C0+DEL+C1 / path
//      validation -> rejected(pid:) on failure (MUST clear all records for pid)
//

import Foundation
import TecolotSessionDirectory

public enum ProgramResumeParseResult: Equatable, Sendable {
    /// Failed `?`, size cap, MAC, `time`, or ownership checks. MUST NOT change state.
    case ignored
    /// Passed MAC, `time`, and ownership checks, then failed validation.
    /// Caller MUST remove all existing records for `pid`.
    case rejected(pid: Int32)
    /// Authenticated `clear=1` for `pid`.
    case clear(pid: Int32, time: Int64)
    /// Authenticated report for `pid`.
    case report(pid: Int32, time: Int64, argv: [String], cwd: String?)
}

public enum ProgramResumeParser {
    /// Hard parser cap (spec requires accepting at least 2048 bytes).
    public static let maximumPayloadBytes = 8_192
    /// Hard element count cap (spec requires accepting at least 64 elements).
    public static let maximumArgvCount = 256
    /// Recommended replay clock window in seconds.
    public static let clockSkewSeconds: Int64 = 60

    private static let supportedKeys: Set<String> = [
        "pid", "time", "argv", "cwd", "clear", "need", "mac"
    ]
    private static let macDelimiter: [UInt8] = Array(":mac=".utf8)

    /// Parses and verifies one OSC 7577 payload.
    ///
    /// - Parameters:
    ///   - payload: Raw bytes after `7577;` and before `ST`.
    ///   - token: The pane's secret `OSC7577_TOKEN`.
    ///   - nowUnixSeconds: Current local Unix timestamp in seconds.
    ///   - isOwnedPID: Returns true when `pid` is owned by this PTY / user
    ///     (or already tracked during a `clear=1`).
    ///   - lastAcceptedTime: Returns the last accepted `time` for `pid`, if any,
    ///     so backward timestamps are ignored.
    public static func parse(
        payload: [UInt8],
        token: String,
        nowUnixSeconds: Int64 = Int64(Date().timeIntervalSince1970),
        isOwnedPID: (Int32, _ isClearHint: Bool) -> Bool,
        lastAcceptedTime: (Int32) -> Int64?
    ) -> ProgramResumeParseResult {
        // 1. Reserved `?` body MUST be ignored.
        if payload.count == 1 && payload[0] == 0x3F {
            return .ignored
        }
        // 2. Hard size cap (well above 2048-byte spec floor).
        guard !payload.isEmpty, payload.count <= maximumPayloadBytes, !token.isEmpty else {
            return .ignored
        }

        // 3. MAC FIRST over exact received bytes before decoding any other key.
        guard let split = splitTrailingMAC(payload) else {
            return .ignored
        }
        guard let providedMAC = ProgramResumeToken.decodeLowercaseHex32(split.macHex) else {
            return .ignored
        }
        let expectedMAC = ProgramResumeToken.computeMAC(signedPrefix: split.signedPrefix, token: token)
        guard ProgramResumeToken.constantTimeEqual(providedMAC, expectedMAC) else {
            return .ignored
        }

        // 4. Pre-validation extraction of `pid` and `time` + ownership + replay checks.
        // Failures here are IGNORED (must not alter existing records).
        let rawSegments = split.signedPrefix.split(separator: 0x3A, omittingEmptySubsequences: false)
        var pidValues: [ArraySlice<UInt8>] = []
        var timeValues: [ArraySlice<UInt8>] = []
        var hasClearKey = false
        for segment in rawSegments {
            guard let eq = segment.firstIndex(of: 0x3D) else {
                continue
            }
            let key = segment[..<eq]
            let val = segment[segment.index(after: eq)...]
            if key.elementsEqual("pid".utf8) {
                pidValues.append(val)
            } else if key.elementsEqual("time".utf8) {
                timeValues.append(val)
            } else if key.elementsEqual("clear".utf8) {
                hasClearKey = true
            }
        }

        guard pidValues.count == 1,
              let pid64 = parseStrictPositiveInt64(pidValues[0]),
              pid64 <= Int64(Int32.max) else {
            return .ignored
        }
        let pid = Int32(pid64)

        guard timeValues.count == 1,
              let timestamp = parseStrictPositiveInt64(timeValues[0]) else {
            return .ignored
        }

        // Replay window check (+/- 60 seconds, overflow-safe).
        let diff = timestamp >= nowUnixSeconds
            ? timestamp.subtractingReportingOverflow(nowUnixSeconds)
            : nowUnixSeconds.subtractingReportingOverflow(timestamp)
        guard !diff.overflow, diff.partialValue <= clockSkewSeconds else {
            return .ignored
        }

        // Process ownership check before modifying any state.
        guard isOwnedPID(pid, hasClearKey) else {
            return .ignored
        }

        // Monotonic time check per PID: backward timestamps MUST be ignored.
        if let previousTime = lastAcceptedTime(pid), timestamp < previousTime {
            return .ignored
        }

        // 5. Full validation. From this point onward, MAC + time + ownership passed,
        // so ANY failure MUST REJECT and clear all records for `pid`.
        var seenKeys = Set<String>()
        var argvRaw: ArraySlice<UInt8>?
        var cwdRaw: ArraySlice<UInt8>?
        var clearRaw: ArraySlice<UInt8>?
        var needRaw: ArraySlice<UInt8>?

        for segment in rawSegments {
            guard !segment.isEmpty, let eq = segment.firstIndex(of: 0x3D) else {
                return .rejected(pid: pid)
            }
            let keySlice = segment[..<eq]
            let valSlice = segment[segment.index(after: eq)...]
            guard !keySlice.isEmpty, isValidKeyName(keySlice),
                  let key = String(bytes: keySlice, encoding: .utf8) else {
                return .rejected(pid: pid)
            }
            // Reject duplicate keys (and any embedded `mac` key before the final `:mac=`).
            guard key != "mac", seenKeys.insert(key).inserted else {
                return .rejected(pid: pid)
            }
            switch key {
            case "pid", "time":
                break // already validated
            case "argv":
                argvRaw = valSlice
            case "cwd":
                cwdRaw = valSlice
            case "clear":
                clearRaw = valSlice
            case "need":
                needRaw = valSlice
            default:
                // Unknown keys MUST be ignored unless listed in `need`.
                break
            }
        }

        // Check `need` key: every required extension key must be supported.
        if let needRaw {
            guard !needRaw.isEmpty else {
                return .rejected(pid: pid)
            }
            let needed = needRaw.split(separator: 0x2C, omittingEmptySubsequences: false)
            for item in needed {
                guard !item.isEmpty, isValidKeyName(item),
                      let name = String(bytes: item, encoding: .utf8),
                      supportedKeys.contains(name) else {
                    return .rejected(pid: pid)
                }
            }
        }

        // Exactly one of `argv` or `clear` must be present.
        switch (argvRaw, clearRaw) {
        case (nil, let clearSlice?):
            guard clearSlice.elementsEqual("1".utf8), cwdRaw == nil else {
                return .rejected(pid: pid)
            }
            return .clear(pid: pid, time: timestamp)

        case (let argvSlice?, nil):
            guard let argv = decodeAndValidateArgv(argvSlice) else {
                return .rejected(pid: pid)
            }
            var cwd: String?
            if let cwdSlice = cwdRaw {
                guard let decodedCwd = decodeAndValidateCwd(cwdSlice) else {
                    return .rejected(pid: pid)
                }
                cwd = decodedCwd
            }
            return .report(pid: pid, time: timestamp, argv: argv, cwd: cwd)

        default:
            return .rejected(pid: pid)
        }
    }

    // MARK: - Helpers

    private static func splitTrailingMAC(
        _ payload: [UInt8]
    ) -> (signedPrefix: ArraySlice<UInt8>, macHex: ArraySlice<UInt8>)? {
        let delimCount = macDelimiter.count
        // Need at least 1 byte before `:mac=` and 64 hex bytes after.
        guard payload.count >= 1 + delimCount + 64 else {
            return nil
        }
        let delimStart = payload.count - 64 - delimCount
        let candidate = payload[delimStart..<(delimStart + delimCount)]
        guard candidate.elementsEqual(macDelimiter) else {
            return nil
        }
        let prefix = payload[0..<delimStart]
        let macHex = payload[(delimStart + delimCount)..<payload.count]
        return (prefix, macHex)
    }

    /// Parses strict `[1-9][0-9]*` with no leading zeros and no `Int64` overflow.
    static func parseStrictPositiveInt64(_ bytes: ArraySlice<UInt8>) -> Int64? {
        guard let first = bytes.first, first >= 0x31 && first <= 0x39 else {
            return nil // must start with '1'...'9' (rejects empty and leading '0')
        }
        var value: Int64 = 0
        for b in bytes {
            guard b >= 0x30 && b <= 0x39 else {
                return nil
            }
            let mul = value.multipliedReportingOverflow(by: 10)
            if mul.overflow { return nil }
            let add = mul.partialValue.addingReportingOverflow(Int64(b - 0x30))
            if add.overflow { return nil }
            value = add.partialValue
        }
        return value
    }

    private static func isValidKeyName(_ bytes: ArraySlice<UInt8>) -> Bool {
        bytes.allSatisfy { b in
            (b >= 0x61 && b <= 0x7A) // a-z
                || (b >= 0x41 && b <= 0x5A) // A-Z
                || (b >= 0x30 && b <= 0x39) // 0-9
                || b == 0x5F // _
                || b == 0x2D // -
        }
    }

    private static func decodeAndValidateArgv(_ raw: ArraySlice<UInt8>) -> [String]? {
        // `argv=` with empty value is rejected.
        guard !raw.isEmpty else {
            return nil
        }
        let parts = raw.split(separator: 0x2C, omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= maximumArgvCount else {
            return nil
        }
        var argv: [String] = []
        argv.reserveCapacity(parts.count)
        for (index, part) in parts.enumerated() {
            if part.isEmpty {
                // Empty element is rejected for argv[0], allowed for positions 1...
                guard index > 0 else {
                    return nil
                }
                argv.append("")
                continue
            }
            guard let decoded = decodeStrictBase64UTF8(part),
                  !ProgramResumeHandoff.containsForbiddenControlCharacter(decoded) else {
                return nil
            }
            argv.append(decoded)
        }
        guard let first = argv.first, isValidArgv0(first) else {
            return nil
        }
        return argv
    }

    private static func isValidArgv0(_ value: String) -> Bool {
        guard !value.isEmpty else {
            return false
        }
        if value.hasPrefix("/") {
            // Absolute path: must not end with `/`.
            return !value.hasSuffix("/")
        }
        // Bare command name: no `/`, must not start with `-`, not `.` or `..`.
        guard !value.contains("/"),
              !value.hasPrefix("-"),
              value != ".",
              value != ".." else {
            return false
        }
        return true
    }

    private static func decodeAndValidateCwd(_ raw: ArraySlice<UInt8>) -> String? {
        guard !raw.isEmpty,
              let decoded = decodeStrictBase64UTF8(raw),
              !decoded.isEmpty,
              decoded.hasPrefix("/"),
              !ProgramResumeHandoff.containsForbiddenControlCharacter(decoded) else {
            return nil
        }
        return decoded
    }

    /// Strict standard Base64 (`A-Za-z0-9+/`) with optional padding (`=`).
    /// If padding is present, it MUST be canonical (length % 4 == 0, `=` only at end),
    /// and unused trailing bits MUST be zero. Decodes as strict UTF-8.
    static func decodeStrictBase64UTF8(_ input: ArraySlice<UInt8>) -> String? {
        guard let bytes = decodeStrictBase64(input) else {
            return nil
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    static func decodeStrictBase64(_ input: ArraySlice<UInt8>) -> [UInt8]? {
        let count = input.count
        guard count > 0 else {
            return []
        }

        // Check whether any '=' appears.
        let hasPadding = input.contains(0x3D)
        let dataSlice: ArraySlice<UInt8>
        if hasPadding {
            // Padding present -> length MUST be a multiple of 4.
            guard count % 4 == 0 else {
                return nil
            }
            var padCount = 0
            var idx = input.endIndex
            while idx > input.startIndex {
                let prev = input.index(before: idx)
                if input[prev] == 0x3D {
                    padCount += 1
                    idx = prev
                } else {
                    break
                }
            }
            guard padCount == 1 || padCount == 2 else {
                return nil
            }
            dataSlice = input[input.startIndex..<idx]
            // No '=' allowed before the trailing padding.
            if dataSlice.contains(0x3D) {
                return nil
            }
        } else {
            // Unpadded length mod 4 cannot be 1.
            guard count % 4 != 1 else {
                return nil
            }
            dataSlice = input
        }

        var output = [UInt8]()
        output.reserveCapacity((dataSlice.count * 3) / 4)

        var accumulator: UInt32 = 0
        var bitsCollected = 0
        for byte in dataSlice {
            guard let sextet = base64Value(byte) else {
                return nil
            }
            accumulator = (accumulator << 6) | UInt32(sextet)
            bitsCollected += 6
            if bitsCollected >= 8 {
                bitsCollected -= 8
                output.append(UInt8(truncatingIfNeeded: accumulator >> bitsCollected))
                accumulator &= (1 << bitsCollected) - 1
            }
        }
        // Remaining bits (< 8) MUST all be zero (canonical Base64).
        guard accumulator == 0 else {
            return nil
        }
        return output
    }

    @inline(__always)
    private static func base64Value(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x41...0x5A: return byte - 0x41 // 'A'...'Z' -> 0...25
        case 0x61...0x7A: return byte - 0x61 + 26 // 'a'...'z' -> 26...51
        case 0x30...0x39: return byte - 0x30 + 52 // '0'...'9' -> 52...61
        case 0x2B: return 62 // '+'
        case 0x2F: return 63 // '/'
        default: return nil
        }
    }
}
