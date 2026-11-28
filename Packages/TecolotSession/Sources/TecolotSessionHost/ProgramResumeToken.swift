//
// ProgramResumeToken.swift
// TecolotSessionHost
//
// Generates a random OSC7577_TOKEN for each PTY and computes constant-time
// SHA-256 MAC values on Darwin and Linux.
//

import Foundation
#if canImport(CryptoKit)
    import CryptoKit
#endif
#if canImport(Security)
    import Security
#endif
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

public enum ProgramResumeToken {
    /// Generates a 256-bit (32-byte) cryptographically random token encoded as
    /// unpadded base64url: 43 characters in `[A-Za-z0-9_-]`.
    public static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        fillRandomBytes(&bytes)
        return base64URLEncode(bytes)
    }

    /// Computes raw 32-byte SHA-256 digest of `bytesBeforeColonMac + ":" + token`.
    public static func computeMAC(signedPrefix: ArraySlice<UInt8>, token: String) -> [UInt8] {
        var input = [UInt8]()
        input.reserveCapacity(signedPrefix.count + 1 + token.utf8.count)
        input.append(contentsOf: signedPrefix)
        input.append(0x3A) // ":"
        input.append(contentsOf: token.utf8)
        return sha256(input)
    }

    /// Computes lowercase 64-character hex MAC for testing and verification.
    public static func computeMACHex(signedPrefix: String, token: String) -> String {
        let bytes = Array(signedPrefix.utf8)
        let digest = computeMAC(signedPrefix: bytes[...], token: token)
        return lowercaseHex(digest)
    }

    /// Constant-time comparison of two equal-length byte buffers.
    public static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else {
            return false
        }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    /// Parses exactly 64 lowercase ASCII hex digits `[0-9a-f]{64}` into 32 bytes.
    /// Explicitly rejects uppercase `A-F` per OSC 7577 rev 0.5.
    public static func decodeLowercaseHex32(_ bytes: ArraySlice<UInt8>) -> [UInt8]? {
        guard bytes.count == 64 else {
            return nil
        }
        var result = [UInt8]()
        result.reserveCapacity(32)
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let next = bytes.index(after: index)
            guard let hi = lowercaseHexNibble(bytes[index]),
                  let lo = lowercaseHexNibble(bytes[next]) else {
                return nil
            }
            result.append((hi << 4) | lo)
            index = bytes.index(after: next)
        }
        return result
    }

    private static func lowercaseHexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30 // '0'...'9'
        case 0x61...0x66: return byte - 0x61 + 10 // 'a'...'f'
        default: return nil
        }
    }

    static func lowercaseHex(_ bytes: [UInt8]) -> String {
        let table = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            out.append(table[Int(b >> 4)])
            out.append(table[Int(b & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func fillRandomBytes(_ bytes: inout [UInt8]) {
        #if canImport(Security)
            let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
                guard let base = buffer.baseAddress else { return errSecParam }
                return SecRandomCopyBytes(kSecRandomDefault, buffer.count, base)
            }
            if status == errSecSuccess {
                return
            }
        #endif
        #if canImport(Darwin)
            bytes.withUnsafeMutableBytes { buffer in
                if let base = buffer.baseAddress {
                    arc4random_buf(base, buffer.count)
                }
            }
        #else
            var offset = 0
            let fd = open("/dev/urandom", O_RDONLY)
            if fd >= 0 {
                defer { close(fd) }
                bytes.withUnsafeMutableBytes { buffer in
                    guard let base = buffer.baseAddress else { return }
                    while offset < buffer.count {
                        let n = read(fd, base + offset, buffer.count - offset)
                        if n > 0 {
                            offset += n
                        } else if n < 0 && errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                }
            }
            if offset < bytes.count {
                var rng = SystemRandomNumberGenerator()
                for i in offset..<bytes.count {
                    bytes[i] = UInt8.random(in: 0...255, using: &rng)
                }
            }
        #endif
    }

    private static func base64URLEncode(_ bytes: [UInt8]) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
        var out = [UInt8]()
        out.reserveCapacity(((bytes.count + 2) / 3) * 4)
        var i = 0
        while i < bytes.count {
            let b0 = UInt32(bytes[i])
            let b1 = (i + 1 < bytes.count) ? UInt32(bytes[i + 1]) : 0
            let b2 = (i + 2 < bytes.count) ? UInt32(bytes[i + 2]) : 0
            let triple = (b0 << 16) | (b1 << 8) | b2
            out.append(alphabet[Int((triple >> 18) & 0x3F)])
            out.append(alphabet[Int((triple >> 12) & 0x3F)])
            if i + 1 < bytes.count {
                out.append(alphabet[Int((triple >> 6) & 0x3F)])
            }
            if i + 2 < bytes.count {
                out.append(alphabet[Int(triple & 0x3F)])
            }
            i += 3
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func sha256(_ data: [UInt8]) -> [UInt8] {
        #if canImport(CryptoKit)
            return Array(SHA256.hash(data: data))
        #else
            return PureSHA256.hash(data)
        #endif
    }
}

/// Self-contained FIPS 180-4 SHA-256 used on Linux where CryptoKit is unavailable.
enum PureSHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func hash(_ message: [UInt8]) -> [UInt8] {
        var h0: UInt32 = 0x6a09e667
        var h1: UInt32 = 0xbb67ae85
        var h2: UInt32 = 0x3c6ef372
        var h3: UInt32 = 0xa54ff53a
        var h4: UInt32 = 0x510e527f
        var h5: UInt32 = 0x9b05688c
        var h6: UInt32 = 0x1f83d9ab
        var h7: UInt32 = 0x5be0cd19

        let bitLength = UInt64(message.count) &* 8
        var padded = message
        padded.append(0x80)
        while padded.count % 64 != 56 {
            padded.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            padded.append(UInt8(truncatingIfNeeded: bitLength >> shift))
        }

        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: padded.count, by: 64) {
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = (UInt32(padded[j]) << 24)
                    | (UInt32(padded[j + 1]) << 16)
                    | (UInt32(padded[j + 2]) << 8)
                    | UInt32(padded[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h0, b = h1, c = h2, d = h3
            var e = h4, f = h5, g = h6, h = h7

            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj

                h = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }

            h0 &+= a; h1 &+= b; h2 &+= c; h3 &+= d
            h4 &+= e; h5 &+= f; h6 &+= g; h7 &+= h
        }

        var out = [UInt8]()
        out.reserveCapacity(32)
        for v in [h0, h1, h2, h3, h4, h5, h6, h7] {
            out.append(UInt8(truncatingIfNeeded: v >> 24))
            out.append(UInt8(truncatingIfNeeded: v >> 16))
            out.append(UInt8(truncatingIfNeeded: v >> 8))
            out.append(UInt8(truncatingIfNeeded: v))
        }
        return out
    }

    @inline(__always)
    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x >> n) | (x << (32 - n))
    }
}
