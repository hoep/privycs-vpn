import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// "Detect MTU": finds the largest packet that survives the live
/// tunnel, by binary search with the Don't-Fragment bit set.
///
/// This is the part that makes the MTU field usable by someone who
/// does not know that WireGuard costs 60 to 80 bytes. The user
/// connects, taps one button, and gets a number they can keep.
///
/// Why Don't-Fragment is the whole trick: without it, an inner packet
/// larger than the tunnel can carry simply gets fragmented and still
/// arrives, so every size would "work" and the measurement would be
/// meaningless. With DF set, a packet that does not fit is dropped,
/// and the absence of a reply is the signal we are looking for.
///
/// The socket is deliberately unprivileged: `SOCK_DGRAM` with
/// `IPPROTO_ICMP` is the same "ping socket" Apple's own SimplePing
/// sample uses, so no entitlement and no raw socket are needed. The
/// kernel rewrites the identifier and the checksum on such a socket.
///
/// Runs in the APP, not in the packet-tunnel extension: while a
/// tunnel with default routes is up, the app's own traffic travels
/// through it, which is exactly what we want to measure.
///
/// Mirrors the desktop's `mtu_probe.go` and Android's `MtuProbe.kt`.
/// The desktop shells out to the system `ping` because its `ping`
/// accepts `-M do` / `-D` / `-f`; Android and Apple need the socket,
/// Android because toybox `ping` has no DF option at all.
public enum MtuProbe {

    /// ICMP echo overhead: 20 bytes of IPv4 header plus 8 bytes of
    /// ICMP header precede the payload we control, so the on-the-wire
    /// packet size — which is what the MTU limits — is payload + 28.
    private static let icmpV4Overhead = 28

    /// Per-packet wait. Two packets per step give a dropped-packet
    /// Payload for the control probe that proves DF is in force —
    /// above any standard jumbo frame, so no real path answers it
    /// unfragmented. See the call site for why this is not optional.
    private static let dfControlPayload = 9200 - icmpV4Overhead

    /// retry; a single lost echo would otherwise read as "too big" and
    /// silently drag the result down.
    private static let packetTimeout: TimeInterval = 1
    private static let packetsPerStep = 2
    private static let totalBudget: TimeInterval = 90

    /// `IP_DONTFRAG` on Darwin. Spelled as a literal rather than
    /// taken from the Darwin module so this file also compiles on
    /// Linux for unit tests; the value is fixed ABI
    /// (`netinet/in.h`) and cannot change.
    private static let ipDontFrag: Int32 = 28
    private static let ipMtuDiscover: Int32 = 10   // Linux IP_MTU_DISCOVER
    private static let ipPmtudiscDo: Int32 = 2     // Linux IP_PMTUDISC_DO

    private static let icmpEchoRequest: UInt8 = 8
    private static let icmpEchoReply: UInt8 = 0

    /// Result of a measurement. `reason` carries a stable key, never a
    /// sentence — the UI localises it, matching the rule that every
    /// user-visible string goes through the locale tables.
    public struct Result: Sendable, Equatable {
        public let success: Bool
        /// Largest working value, ready to write into the override field.
        public let mtu: Int
        /// The protocol this measurement applies to — an MTU is only
        /// meaningful together with the encapsulation it was measured
        /// through.
        public let protocolKey: String
        public let target: String
        /// True when the search hit the tunnel interface's own MTU
        /// rather than a limit of the path. The honest reading is then
        /// "this value works, and the path may well carry more" — to
        /// find the real ceiling the user has to raise the MTU first
        /// and measure again. Worth saying out loud rather than
        /// presenting a floor as a maximum.
        public let limitedByInterface: Bool
        public let probes: Int
        public let reason: String

        public init(success: Bool, mtu: Int = 0, protocolKey: String = "",
                    target: String = "", limitedByInterface: Bool = false,
                    probes: Int = 0, reason: String = "") {
            self.success = success
            self.mtu = mtu
            self.protocolKey = protocolKey
            self.target = target
            self.limitedByInterface = limitedByInterface
            self.probes = probes
            self.reason = reason
        }
    }

    /// Measures the usable MTU towards `target` and reports it as
    /// belonging to `protocolKey`.
    ///
    /// Requires a tunnel to be up; the caller checks that, because
    /// only it knows. With no tunnel the echo would travel over the
    /// physical link and return a number that has nothing to do with
    /// the VPN.
    public static func probe(target: String, protocolKey: String) async -> Result {
        await withCheckedContinuation { (cont: CheckedContinuation<Result, Never>) in
            // getaddrinfo-free: the target must be a literal, so there
            // is nothing to resolve and nothing that can block.
            Thread.detachNewThread {
                cont.resume(returning: runProbe(target: target, protocolKey: protocolKey))
            }
        }
    }

    // MARK: - implementation

    private static func runProbe(target: String, protocolKey: String) -> Result {
        // A hostname would make us measure DNS as well as MTU, and a
        // resolver failure would read as "no response".
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        guard inet_pton(AF_INET, target, &addr.sin_addr) == 1 else {
            return Result(success: false, protocolKey: protocolKey, target: target,
                          reason: "mtu_probe_target_not_ip")
        }
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif

        // Glibc types SOCK_DGRAM as __socket_type and the IPPROTO_*
        // constants as Int; Darwin types both as Int32. Same wrinkle
        // PoolProbe already works around for SOCK_STREAM.
        #if canImport(Darwin)
        let sockDgram = SOCK_DGRAM
        let protoICMP = IPPROTO_ICMP
        let protoIP = IPPROTO_IP
        #else
        let sockDgram = Int32(SOCK_DGRAM.rawValue)
        let protoICMP = Int32(IPPROTO_ICMP)
        let protoIP = Int32(IPPROTO_IP)
        #endif

        let fd = socket(AF_INET, sockDgram, protoICMP)
        guard fd >= 0 else {
            return Result(success: false, protocolKey: protocolKey, target: target,
                          reason: "mtu_probe_failed")
        }
        defer { close(fd) }

        // The whole measurement rests on this: prohibit fragmentation
        // so an oversized packet is refused instead of being silently
        // chopped up. Darwin and Linux spell it differently.
        var on: Int32 = 1
        #if canImport(Darwin)
        let dfOK = setsockopt(fd, protoIP, ipDontFrag, &on,
                              socklen_t(MemoryLayout<Int32>.size)) == 0
        #else
        var mode = ipPmtudiscDo
        let dfOK = setsockopt(fd, protoIP, ipMtuDiscover, &mode,
                              socklen_t(MemoryLayout<Int32>.size)) == 0
        _ = on
        #endif
        guard dfOK else {
            // Without DF every size would appear to work, so a result
            // would be worse than no result.
            return Result(success: false, protocolKey: protocolKey, target: target,
                          reason: "mtu_probe_failed")
        }

        var tv = timeval(tv_sec: Int(packetTimeout), tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let deadline = Date().addingTimeInterval(totalBudget)
        let loPayload = MtuOverride.min - icmpV4Overhead
        let hiPayload = MtuOverride.max - icmpV4Overhead
        var probes = 0

        // Floor check first. If the smallest packet IPv6 even permits
        // does not come back, there is nothing to bisect — the target
        // is unreachable, ICMP is filtered, or the tunnel is not
        // passing traffic. Saying so is far more useful than returning
        // 1280 and letting the user pin a value we never verified.
        let floor = ping(fd: fd, addr: addr, payload: loPayload, seq: probes)
        probes += 1
        if !floor.delivered {
            return Result(
                success: false, protocolKey: protocolKey, target: target, probes: probes,
                reason: floor.tooBigLocally ? "mtu_probe_below_interface_mtu"
                                            : "mtu_probe_no_response")
        }

        // Control probe — this one MUST fail, and if it does not, the
        // measurement is worthless.
        //
        // setsockopt(IP_DONTFRAG) returning 0 does not prove the bit is
        // on the wire. An Apple engineer on the developer forums put it
        // as "it's possible that IP_DONTFRAG is simply not implemented
        // with ICMP sockets", and a developer there observed the DF bit
        // unset on a SOCK_DGRAM socket despite a successful setsockopt.
        // If DF is silently ignored, the stack fragments instead of
        // refusing, every size "works", and the bisection would report
        // the top of the range as the answer — a fabricated number the
        // user would then pin. So: send one packet far larger than any
        // real path carries unfragmented. A reply to THAT can only mean
        // fragmentation happened, i.e. DF is not in force.
        //
        // 9200 bytes sits above the largest standard jumbo frame
        // (9000), so no legitimate path can answer it unfragmented. The
        // healthy outcome is either a local EMSGSIZE or silence; both
        // read as "not delivered", which is what we want.
        let control = ping(fd: fd, addr: addr, payload: dfControlPayload, seq: probes)
        probes += 1
        if control.delivered {
            PrivycsLog.log("MTU probe: DF not honoured — \(dfControlPayload + icmpV4Overhead) bytes came back, so the stack is fragmenting; refusing to report a number")
            return Result(success: false, protocolKey: protocolKey, target: target,
                          probes: probes, reason: "mtu_probe_df_unsupported")
        }

        var best = loPayload
        var localCeilingHit = false
        var lo = loPayload + 1
        var hi = hiPayload
        while lo <= hi {
            if Date() > deadline {
                // Budget exhausted. We still hold a verified value, so
                // report it rather than nothing — it is a true lower
                // bound, just possibly not the maximum.
                PrivycsLog.log("MTU probe: budget exhausted after \(probes) probes")
                break
            }
            let mid = lo + (hi - lo) / 2
            let r = ping(fd: fd, addr: addr, payload: mid, seq: probes)
            probes += 1
            if r.delivered {
                best = mid
                lo = mid + 1
            } else {
                if r.tooBigLocally { localCeilingHit = true }
                hi = mid - 1
            }
        }

        let mtu = best + icmpV4Overhead
        PrivycsLog.log("MTU probe: protocol=\(protocolKey) result=\(mtu) probes=\(probes) limited-by-interface=\(localCeilingHit)")
        return Result(
            success: true, mtu: mtu, protocolKey: protocolKey, target: target,
            limitedByInterface: localCeilingHit, probes: probes,
            reason: localCeilingHit ? "mtu_probe_limited_by_interface" : "mtu_probe_ok")
    }

    private struct PingOutcome {
        let delivered: Bool
        /// The local stack refused to emit the packet (EMSGSIZE), i.e.
        /// the payload exceeded the OUTGOING interface's MTU. That
        /// tells us we measured the tunnel device rather than the path
        /// beyond it.
        let tooBigLocally: Bool
    }

    private static func ping(fd: Int32, addr: sockaddr_in, payload: Int, seq: Int) -> PingOutcome {
        for attempt in 0..<packetsPerStep {
            let packet = echoRequest(payload: payload, seq: (seq * packetsPerStep + attempt) & 0xFFFF)
            var dest = addr
            let sent = withUnsafePointer(to: &dest) { ptr -> Int in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    packet.withUnsafeBytes { buf in
                        sendto(fd, buf.baseAddress, packet.count, 0, sa,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent < 0 {
                if errno == EMSGSIZE {
                    // No point retrying the same size.
                    return PingOutcome(delivered: false, tooBigLocally: true)
                }
                continue
            }

            var buf = [UInt8](repeating: 0, count: 2048)
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0, echoReplyOffset(buf, count: n) != nil {
                return PingOutcome(delivered: true, tooBigLocally: false)
            }
            // n < 0 with EAGAIN/EWOULDBLOCK is the receive timeout
            // expiring, i.e. no reply — the normal "too big" signal.
        }
        // Reaching here means no reply arrived within the timeout for
        // any attempt. EMSGSIZE — the local "too big" case — returns
        // directly above, so it is never a timeout.
        return PingOutcome(delivered: false, tooBigLocally: false)
    }

    /// Offset of the ICMP header inside a datagram read from an ICMP
    /// socket, or nil when this is not an echo reply.
    ///
    /// **Darwin and Linux hand back different things, and getting this
    /// wrong looks exactly like a dead network.** Linux strips the
    /// IPv4 header from a `SOCK_DGRAM` ICMP socket, so byte 0 is
    /// already the ICMP type. Darwin does not: Apple's own SimplePing
    /// sample states that "the kernel returns us a buffer that
    /// includes the IPv4 header" and skips it before parsing. v1.1.5.123
    /// checked `buf[0] == 0` — correct on Android, never true on iOS,
    /// where byte 0 is 0x45. Every valid reply was discarded, so the
    /// probe reported "no reply" at every size including the floor.
    ///
    /// Rather than trust a platform `#if`, sniff the layout: an IPv4
    /// header begins with version 4 in the high nibble and carries its
    /// own length in the low one, while an echo reply begins with type
    /// 0 — the two cannot be confused.
    static func echoReplyOffset(_ buf: [UInt8], count n: Int) -> Int? {
        guard n >= 8 else { return nil }
        // Header already stripped (Linux ping socket).
        if buf[0] == icmpEchoReply { return 0 }
        // Otherwise it must look like an IPv4 header (Darwin).
        guard buf[0] >> 4 == 4 else { return nil }
        let ihl = Int(buf[0] & 0x0F) * 4
        guard ihl >= 20, n >= ihl + 8 else { return nil }
        guard buf[9] == 1 else { return nil }   // IPPROTO_ICMP
        guard buf[ihl] == icmpEchoReply else { return nil }
        return ihl
    }

    /// Builds an ICMP echo request with `payload` bytes of body.
    ///
    /// On a `SOCK_DGRAM` ICMP socket the kernel rewrites the
    /// identifier to the socket's own port and recomputes the
    /// checksum. We still compute one, because it costs nothing and
    /// keeps the packet valid if this ever moves to a raw socket.
    static func echoRequest(payload: Int, seq: Int) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 8 + payload)
        p[0] = icmpEchoRequest
        p[1] = 0
        p[2] = 0 // checksum hi
        p[3] = 0 // checksum lo
        p[4] = 0 // identifier (kernel overwrites)
        p[5] = 0
        p[6] = UInt8((seq >> 8) & 0xFF)
        p[7] = UInt8(seq & 0xFF)
        // A recognisable body. Content is irrelevant to the
        // measurement; only the length matters.
        for i in 0..<payload {
            p[8 + i] = UInt8(i % 251)
        }
        let sum = checksum(p)
        p[2] = UInt8((sum >> 8) & 0xFF)
        p[3] = UInt8(sum & 0xFF)
        return p
    }

    /// Standard one's-complement Internet checksum (RFC 1071).
    static func checksum(_ data: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < data.count {
            sum += (UInt32(data[i]) << 8) | UInt32(data[i + 1])
            i += 2
        }
        if i < data.count {
            sum += UInt32(data[i]) << 8
        }
        while sum >> 16 != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return UInt16(truncatingIfNeeded: ~sum)
    }
}
