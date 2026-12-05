import Foundation

/// RFC 8784 Postquantum Preshared Key material carried by a `.sswan`
/// profile whose source gateway interface has `pq_safe = true`.
///
/// The gateway emits two fields in the profile's `local` block:
///
/// - `ppk_id`  — an identifier, currently of the form `ppk-<24 hex>`.
/// - `ppk_psk` — a 256-bit secret, hex-encoded, with or without a
///               leading `0x` (the agent adds the prefix when it is
///               missing, so both spellings occur in the wild).
///
/// The agent also writes `ppk_required = yes` into both the local and
/// the remote auth block of the server's swanctl config. That makes the
/// PPK **mandatory**: a client that cannot present the matching key is
/// rejected during IKE_AUTH. There is therefore no such thing as
/// "connect anyway without the PPK" — dropping it silently only turns a
/// clear error into a confusing one.
///
/// This type is deliberately free of Security.framework and of
/// NetworkExtension: it is the parse-and-validate step, unit-tested on
/// Linux. Turning it into something Apple's IKEv2 stack accepts is
/// `PPKKeychainStore`'s job.
public struct PPKMaterial: Equatable, Sendable {
    /// The PPK identifier, sent on the wire in the PPK_IDENTITY
    /// notify. Not a secret — safe to log.
    public let identifier: String

    /// The raw PPK octets. RFC 8784 treats the PPK as an octet string,
    /// and strongSwan's `secret = 0x<hex>` is binary, so this holds the
    /// DECODED bytes, not the hex text. **Never log this.**
    public let secret: Data

    public init(identifier: String, secret: Data) {
        self.identifier = identifier
        self.secret = secret
    }

    /// Parse the profile's PPK fields.
    ///
    /// Returns `nil` when the profile carries no PPK at all — the
    /// ordinary case for a non-`pq_safe` interface. Throws when it
    /// carries PPK material that cannot be used: a half-filled pair, or
    /// a secret that is not valid hex. Both are server-data faults that
    /// would otherwise surface as an opaque IKE_AUTH rejection, so they
    /// are reported here rather than dropped.
    public static func parse(identifier: String?, hexSecret: String?) throws -> PPKMaterial? {
        let id = (identifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = (hexSecret ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if id.isEmpty && hex.isEmpty { return nil }
        if id.isEmpty { throw PPKError.missingIdentifier }
        if hex.isEmpty { throw PPKError.missingSecret }

        guard let secret = decodeHex(hex) else {
            throw PPKError.invalidSecretEncoding
        }
        return PPKMaterial(identifier: id, secret: secret)
    }

    /// Strict hex decoder. Accepts an optional `0x` / `0X` prefix and
    /// nothing else: no whitespace inside, no sign characters, no odd
    /// length, no empty result.
    ///
    /// Written against ASCII bytes on purpose. `Character.isHexDigit`
    /// is Unicode-aware and also answers true for fullwidth digits,
    /// and `UInt8(_:radix:)` accepts a leading `+`, so either of those
    /// would let a malformed secret through as a *different* key —
    /// which fails at IKE_AUTH with no hint as to why.
    static func decodeHex(_ raw: String) -> Data? {
        var bytes = Array(raw.utf8)
        if bytes.count >= 2 && bytes[0] == UInt8(ascii: "0")
            && (bytes[1] == UInt8(ascii: "x") || bytes[1] == UInt8(ascii: "X")) {
            bytes.removeFirst(2)
        }
        guard !bytes.isEmpty, bytes.count % 2 == 0 else { return nil }

        var out = Data(capacity: bytes.count / 2)
        var index = 0
        while index < bytes.count {
            guard let high = nibble(bytes[index]), let low = nibble(bytes[index + 1]) else {
                return nil
            }
            out.append(high << 4 | low)
            index += 2
        }
        return out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

/// Faults in the PPK material itself. These describe bad *profile
/// data*, not an unsupported OS — the latter is a UI-facing, localized
/// condition and lives in the app layer.
public enum PPKError: LocalizedError, Equatable {
    case missingIdentifier
    case missingSecret
    case invalidSecretEncoding

    public var errorDescription: String? {
        switch self {
        case .missingIdentifier:
            return "IPSec profile carries a post-quantum key (PPK) but no ppk_id"
        case .missingSecret:
            return "IPSec profile carries a post-quantum key identifier (ppk_id) but no ppk_psk"
        case .invalidSecretEncoding:
            return "IPSec profile's post-quantum key (ppk_psk) is not valid hex"
        }
    }
}
