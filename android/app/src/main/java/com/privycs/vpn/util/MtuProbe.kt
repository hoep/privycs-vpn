package com.privycs.vpn.util

import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructPollfd
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.FileDescriptor
import java.net.InetAddress
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * "Detect MTU": finds the largest packet that survives the live
 * tunnel, by binary search with the Don't-Fragment bit set.
 *
 * This is the part that makes the MTU field usable by someone who
 * does not know that WireGuard costs 60 to 80 bytes. The user
 * connects, taps one button, and gets a number they can keep.
 *
 * Why Don't-Fragment is the whole trick: without it, an inner packet
 * larger than the tunnel can carry simply gets fragmented and still
 * arrives, so every size would "work" and the measurement would be
 * meaningless. With DF set, a packet that does not fit is dropped,
 * and the absence of a reply is the signal we are looking for.
 *
 * Why we build the ICMP packet by hand instead of calling `ping`:
 * Android ships toybox ping, which has no `-M do` option, so the DF
 * bit cannot be requested from the command line at all. The desktop
 * client can and does shell out to the system ping; here we need the
 * socket. Unprivileged ICMP is available because Android opens
 * net.ipv4.ping_group_range to app UIDs, so SOCK_DGRAM/IPPROTO_ICMP
 * needs no root and no CAP_NET_RAW.
 *
 * Routing caveat worth knowing: the socket is deliberately NOT
 * protect()ed, so it travels through the tunnel like any other app
 * traffic — which is the point. If the user has a per-app rule that
 * excludes this app from the VPN, the measurement describes the
 * physical link instead. That is a rare configuration and not worth
 * a guard that would itself need explaining.
 */
object MtuProbe {

    private const val TAG = "MtuProbe"

    /**
     * ICMP echo overhead: 20 bytes of IPv4 header plus 8 bytes of
     * ICMP header precede the payload we control, so the on-the-wire
     * packet size — which is what the MTU limits — is payload + 28.
     */
    private const val ICMP_V4_OVERHEAD = 28

    /** Per-packet wait. Two packets per step give a dropped-packet retry. */
    private const val PACKET_TIMEOUT_MS = 1000L
    private const val PACKETS_PER_STEP = 2
    private const val TOTAL_BUDGET_MS = 90_000L

    // Socket option numbers that android.system.OsConstants does not
    // expose. These are the stable Linux ABI values from
    // <linux/in.h> and are not going to change.
    private const val IPPROTO_IP = 0
    private const val IP_MTU_DISCOVER = 10
    private const val IP_PMTUDISC_DO = 2

    private const val ICMP_ECHO_REQUEST: Byte = 8
    private const val ICMP_ECHO_REPLY: Byte = 0

    /**
     * Result of a measurement. [reason] carries a stable key, never a
     * sentence — the UI translates it, matching the service-layer
     * convention that user-visible text resolves through
     * context.getString.
     */
    data class Result(
        val success: Boolean,
        /** Largest working value, ready to write into the override field. */
        val mtu: Int = 0,
        /** The protocol this measurement applies to. */
        val protocol: String = "",
        val target: String = "",
        /**
         * True when the search hit the tunnel interface's own MTU
         * rather than a limit of the path. The honest reading is then
         * "this value works, and the path may well carry more" — to
         * find the real ceiling the user has to raise the MTU first
         * and measure again. Worth saying out loud rather than
         * presenting a floor as a maximum.
         */
        val limitedByInterface: Boolean = false,
        val probes: Int = 0,
        val reason: String = "",
    )

    /**
     * Measures the usable MTU towards [target] and reports it as
     * belonging to [protocolKey].
     *
     * Requires a tunnel to be up; the caller checks that, because
     * only it knows. With no tunnel the echo would travel over the
     * physical link and return a number that has nothing to do with
     * the VPN.
     */
    suspend fun probe(target: String, protocolKey: String): Result =
        withContext(Dispatchers.IO) {
            val addr = try {
                InetAddress.getByName(target)
            } catch (e: Exception) {
                PrivycsLogger.w(TAG, "target $target did not resolve: ${e.message}")
                return@withContext Result(false, reason = "mtu_probe_target_not_ip", target = target)
            }
            // A hostname would make us measure DNS as well as MTU, and
            // a resolver failure would read as "no response".
            if (addr.hostAddress != target.trim()) {
                return@withContext Result(false, reason = "mtu_probe_target_not_ip", target = target)
            }

            var fd: FileDescriptor? = null
            try {
                fd = Os.socket(OsConstants.AF_INET, OsConstants.SOCK_DGRAM, OsConstants.IPPROTO_ICMP)
                // The whole measurement rests on this line: prohibit
                // fragmentation so an oversized packet is refused
                // instead of silently chopped up.
                Os.setsockoptInt(fd, IPPROTO_IP, IP_MTU_DISCOVER, IP_PMTUDISC_DO)
                // No SO_RCVTIMEO here: Os.setsockoptTimeval and
                // StructTimeval.fromMillis both arrived in API 29,
                // and minSdk is 26. On Android 8.0 to 9 those calls
                // do not exist, so the probe threw NoSuchMethodError
                // — an Error, not an Exception, so it sailed past the
                // catch blocks below and took the app with it. The
                // per-packet wait is done with Os.poll (API 21)
                // instead, in awaitReply.

                val deadline = System.currentTimeMillis() + TOTAL_BUDGET_MS
                val loPayload = MtuOverride.MIN - ICMP_V4_OVERHEAD
                val hiPayload = MtuOverride.MAX - ICMP_V4_OVERHEAD
                var probes = 0

                // Floor check first. If the smallest packet IPv6 even
                // permits does not come back, there is nothing to
                // bisect — the target is unreachable, ICMP is
                // filtered, or the tunnel is not passing traffic.
                // Saying so is far more useful than returning 1280
                // and letting the user pin a value we never verified.
                val floor = ping(fd, addr, loPayload, probes)
                probes++
                if (!floor.delivered) {
                    val reason = if (floor.tooBigLocally) "mtu_probe_below_interface_mtu"
                    else "mtu_probe_no_response"
                    PrivycsLogger.i(TAG, "floor ${MtuOverride.MIN} failed ($reason)")
                    return@withContext Result(
                        false, protocol = protocolKey, target = target,
                        probes = probes, reason = reason,
                    )
                }

                var best = loPayload
                var localCeilingHit = false
                var lo = loPayload + 1
                var hi = hiPayload
                while (lo <= hi) {
                    if (System.currentTimeMillis() > deadline) {
                        PrivycsLogger.w(TAG, "budget exhausted after $probes probes, reporting verified ${best + ICMP_V4_OVERHEAD}")
                        break
                    }
                    val mid = lo + (hi - lo) / 2
                    val r = ping(fd, addr, mid, probes)
                    probes++
                    if (r.delivered) {
                        best = mid
                        lo = mid + 1
                    } else {
                        if (r.tooBigLocally) localCeilingHit = true
                        hi = mid - 1
                    }
                }

                val mtu = best + ICMP_V4_OVERHEAD
                // EMSGSIZE from the local stack means the payload
                // exceeded the outgoing interface's MTU, i.e. we
                // measured the tunnel device and not the path beyond
                // it. Android gives us this cleanly as an errno,
                // which is a nicer signal than the string matching
                // the desktop has to do on ping's output.
                val limited = localCeilingHit || mtu >= MtuOverride.MAX
                PrivycsLogger.i(
                    TAG,
                    "protocol=$protocolKey target=$target result=$mtu probes=$probes limited-by-interface=$localCeilingHit"
                )
                Result(
                    success = true,
                    mtu = mtu,
                    protocol = protocolKey,
                    target = target,
                    limitedByInterface = localCeilingHit,
                    probes = probes,
                    reason = if (localCeilingHit) "mtu_probe_limited_by_interface" else "mtu_probe_ok",
                )
            } catch (e: ErrnoException) {
                PrivycsLogger.w(TAG, "socket setup failed: ${OsConstants.errnoName(e.errno)}")
                Result(false, protocol = protocolKey, target = target, reason = "mtu_probe_failed")
            } catch (e: Exception) {
                PrivycsLogger.w(TAG, "probe failed: ${e.message}")
                Result(false, protocol = protocolKey, target = target, reason = "mtu_probe_failed")
            } finally {
                try { fd?.let { Os.close(it) } } catch (_: Exception) { }
            }
        }

    private data class PingOutcome(
        val delivered: Boolean,
        /** The local stack refused to emit the packet (EMSGSIZE). */
        val tooBigLocally: Boolean,
    )

    /**
     * Sends up to [PACKETS_PER_STEP] echo requests of [payload] bytes
     * and reports whether any reply came back. More than one packet
     * because a single lost echo would read as "too big" and silently
     * drag the whole result down.
     */
    private fun ping(
        fd: FileDescriptor,
        addr: InetAddress,
        payload: Int,
        seqBase: Int,
    ): PingOutcome {
        var tooBig = false
        for (attempt in 0 until PACKETS_PER_STEP) {
            val seq = (seqBase * PACKETS_PER_STEP + attempt) and 0xFFFF
            val packet = buildEchoRequest(payload, seq)
            try {
                Os.sendto(fd, packet, 0, packet.size, 0, addr, 0)
            } catch (e: ErrnoException) {
                if (e.errno == OsConstants.EMSGSIZE) {
                    // Payload exceeds the outgoing interface MTU: no
                    // point retrying the same size.
                    return PingOutcome(delivered = false, tooBigLocally = true)
                }
                // EACCES / ENETUNREACH and friends: treat as not
                // delivered and let the search continue downwards.
                continue
            } catch (e: Exception) {
                continue
            }

            when (awaitReply(fd, seq, PACKET_TIMEOUT_MS)) {
                Reply.MATCHED -> return PingOutcome(delivered = true, tooBigLocally = false)
                Reply.TOO_BIG -> tooBig = true
                Reply.TIMEOUT -> { /* try the next attempt */ }
            }
        }
        return PingOutcome(delivered = false, tooBigLocally = tooBig)
    }

    private enum class Reply { MATCHED, TIMEOUT, TOO_BIG }

    /**
     * Waits up to [timeoutMs] for the echo reply that belongs to
     * [expectSeq].
     *
     * Two reasons this is a loop around Os.poll rather than a single
     * blocking read:
     *
     *  * Os.poll exists since API 21. The SO_RCVTIMEO route needs
     *    API 29, which is above this app's minSdk of 26.
     *
     *  * The sequence number is checked, and a reply that does not
     *    match is dropped rather than counted. A reply to an earlier,
     *    SMALLER probe that arrives a little late would otherwise
     *    vouch for the current, larger size and push the measured
     *    MTU above what the path actually carries. The kernel
     *    rewrites the identifier on a SOCK_DGRAM ICMP socket but
     *    echoes our sequence number back untouched, so it is the
     *    field to match on.
     */
    private fun awaitReply(fd: FileDescriptor, expectSeq: Int, timeoutMs: Long): Reply {
        val deadline = System.currentTimeMillis() + timeoutMs
        val buf = ByteArray(2048)
        while (true) {
            val remaining = deadline - System.currentTimeMillis()
            if (remaining <= 0) return Reply.TIMEOUT
            val pfd = StructPollfd()
            pfd.fd = fd
            pfd.events = OsConstants.POLLIN.toShort()
            val ready = try {
                Os.poll(arrayOf(pfd), remaining.toInt())
            } catch (e: ErrnoException) {
                // A signal interrupted the wait; the deadline above
                // still bounds the loop.
                if (e.errno == OsConstants.EINTR) continue else return Reply.TIMEOUT
            } catch (e: Exception) {
                return Reply.TIMEOUT
            }
            if (ready <= 0) return Reply.TIMEOUT

            val n = try {
                Os.read(fd, buf, 0, buf.size)
            } catch (e: ErrnoException) {
                // EMSGSIZE surfaces here when the local stack refused
                // the datagram we tried to send: the payload exceeded
                // the outgoing interface MTU, so we are measuring the
                // tunnel device rather than the path beyond it.
                return if (e.errno == OsConstants.EMSGSIZE) Reply.TOO_BIG else Reply.TIMEOUT
            } catch (e: Exception) {
                return Reply.TIMEOUT
            }
            // On a SOCK_DGRAM ICMP socket Linux strips the IPv4
            // header, so byte 0 is the ICMP type. (Darwin does NOT —
            // that difference is what broke the Apple probe in
            // v1.1.5.124. Android is Linux; this is correct here.)
            if (n >= 8 && buf[0] == ICMP_ECHO_REPLY) {
                val seq = ((buf[6].toInt() and 0xFF) shl 8) or (buf[7].toInt() and 0xFF)
                if (seq == expectSeq) return Reply.MATCHED
            }
        }
    }

    /**
     * Builds an ICMP echo request with [payload] bytes of body.
     *
     * On a SOCK_DGRAM ICMP socket the kernel rewrites the identifier
     * to the socket's own port and recomputes the checksum, so both
     * are left zero here. We still compute a checksum, because doing
     * so costs nothing and keeps the packet valid if this code is
     * ever moved to a raw socket.
     */
    private fun buildEchoRequest(payload: Int, seq: Int): ByteArray {
        val packet = ByteArray(8 + payload)
        val bb = ByteBuffer.wrap(packet).order(ByteOrder.BIG_ENDIAN)
        bb.put(ICMP_ECHO_REQUEST)   // type
        bb.put(0)                   // code
        bb.putShort(0)              // checksum placeholder
        bb.putShort(0)              // identifier (kernel overwrites)
        bb.putShort(seq.toShort())  // sequence
        // A recognisable, non-compressible body. Content is
        // irrelevant to the measurement; only the length matters.
        for (i in 0 until payload) {
            packet[8 + i] = ((i % 251) and 0xFF).toByte()
        }
        val sum = checksum(packet)
        packet[2] = ((sum shr 8) and 0xFF).toByte()
        packet[3] = (sum and 0xFF).toByte()
        return packet
    }

    /** Standard one's-complement Internet checksum (RFC 1071). */
    private fun checksum(data: ByteArray): Int {
        var sum = 0L
        var i = 0
        while (i + 1 < data.size) {
            sum += ((data[i].toInt() and 0xFF) shl 8) or (data[i + 1].toInt() and 0xFF)
            i += 2
        }
        if (i < data.size) {
            sum += (data[i].toInt() and 0xFF) shl 8
        }
        while (sum shr 16 != 0L) {
            sum = (sum and 0xFFFF) + (sum shr 16)
        }
        return (sum.inv() and 0xFFFF).toInt()
    }
}
