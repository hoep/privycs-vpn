package com.privycs.vpn.util

import com.privycs.vpn.data.models.VpnProtocol

/**
 * Per-protocol MTU override: validation, and the config-text patches
 * that carry the value into each protocol backend.
 *
 * Why the unit of override is (scope, protocol) rather than one
 * number per connection: MTU is a property of path AND encapsulation.
 * WireGuard costs roughly 60-80 bytes, OpenVPN 69 and up, IPSec
 * anywhere from 73 to well past 100 depending on the negotiated
 * cipher. One number per connection would therefore be wrong for
 * three of the four protocols; one per config would mean maintaining
 * the same value four times for four endpoints of the same gateway.
 *
 * Deliberately mirrors the desktop's mtu_override.go and iOS's
 * MtuOverride.swift — same bounds, same resolution chain
 * (pool > connection > global), same patch strategy. If you change
 * one, look at the other two.
 */
object MtuOverride {

    /**
     * Accepted bounds.
     *
     * The lower bound is not a matter of taste: 1280 is the minimum
     * link MTU IPv6 mandates (RFC 8200 section 5). Below it IPv6 does
     * not degrade, it stops working. The upper bound is the Ethernet
     * payload — a tunnel MTU above the underlying link can only
     * produce fragmentation or a blackhole, and every value above
     * 1500 we have ever seen in a support log was a typo.
     */
    const val MIN = 1280
    const val MAX = 1500

    /** Protocol keys an override map may carry, in display order. */
    val PROTOCOLS = listOf("amneziawg", "wireguard", "openvpn", "ipsec")

    /**
     * Whether a value is one we are willing to pin. Zero is NOT
     * valid — it is the sentinel for "inherit / don't touch" and must
     * never reach a patch function.
     */
    fun isValid(v: Int): Boolean = v in MIN..MAX

    /**
     * Cleans a map: unknown protocol keys dropped, zero and
     * out-of-range values dropped. Out-of-range values are dropped
     * rather than clamped, because clamping hides typos and a
     * silently altered number is the last thing you want in a field
     * people use to debug.
     *
     * Applied on the way in from the UI AND on load, because a
     * cross-platform backup restore (or an older build, or a hand
     * edit) reaches the same storage without passing our input
     * validation.
     */
    fun normalize(m: Map<String, Int>?): Map<String, Int> {
        if (m.isNullOrEmpty()) return emptyMap()
        val out = LinkedHashMap<String, Int>(m.size)
        for ((rawKey, v) in m) {
            val key = rawKey.trim().lowercase()
            if (key !in PROTOCOLS) continue
            if (!isValid(v)) continue
            out[key] = v
        }
        return out
    }

    /** Protocol key as used in the map, for a VpnProtocol enum value. */
    fun keyFor(protocol: VpnProtocol): String = when (protocol) {
        VpnProtocol.AMNEZIAWG -> "amneziawg"
        VpnProtocol.WIREGUARD -> "wireguard"
        VpnProtocol.OPENVPN -> "openvpn"
        VpnProtocol.IPSEC -> "ipsec"
    }

    /**
     * Replaces (or inserts) the MTU line in a WireGuard /AmneziaWG
     * config's [Interface] section. Honoured by the amneziawg-android
     * backend, which maps it onto VpnService.Builder.setMtu.
     *
     * Returns the config unchanged when mtu is not a pinnable value or
     * the config has no [Interface] section.
     */
    fun patchWireGuard(configContent: String, mtu: Int): String {
        if (!isValid(mtu)) return configContent
        val newLine = "MTU = $mtu"
        val lines = configContent.lines().toMutableList()
        var interfaceStart = -1
        var interfaceEnd = lines.size
        for (i in lines.indices) {
            val trimmed = lines[i].trim()
            if (trimmed.equals("[Interface]", ignoreCase = true)) {
                interfaceStart = i
            } else if (interfaceStart >= 0 && trimmed.startsWith("[")) {
                interfaceEnd = i
                break
            }
        }
        if (interfaceStart < 0) return configContent

        // Match the whole key, not a prefix: "MTUFoo = 9" is not an
        // MTU line and must survive untouched.
        for (i in (interfaceStart + 1) until interfaceEnd) {
            val trimmed = lines[i].trim()
            if (!trimmed.contains("=")) continue
            val key = trimmed.substringBefore('=').trim()
            if (key.equals("MTU", ignoreCase = true)) {
                lines[i] = newLine
                return lines.joinToString("\n")
            }
        }
        lines.add(interfaceEnd, newLine)
        return lines.joinToString("\n")
    }

    /**
     * Pins the tunnel MTU in an OpenVPN profile.
     *
     * Three things have to happen, and leaving any one out makes the
     * override look like it "sometimes works":
     *
     *  1. Strip tun-mtu / link-mtu the profile already carries.
     *     OpenVPN takes the LAST occurrence of most options, so
     *     merely prepending ours would lose to a tun-mtu further
     *     down the file.
     *  2. pull-filter ignore "tun-mtu", so a server that pushes
     *     tun-mtu cannot override the local value at connect time.
     *     Same mechanism the DNS override already relies on.
     *  3. Emit our tun-mtu, which ics-openvpn's ConfigParser maps
     *     onto VpnProfile.mTunMtu and from there onto
     *     VpnService.Builder.setMtu.
     *
     * Deliberately NO mssfix. Its argument changed meaning across
     * OpenVPN versions (plain `mssfix N` is link-MTU based; the
     * `mssfix N mtu` form that means tun-MTU only exists in 2.6+), so
     * emitting it would either be wrong on old clients or a hard
     * parse error on them. And it is unnecessary here: mssfix clamps
     * MSS for FORWARDED traffic, while a VPN client originates its
     * own connections, and for those the local TCP stack derives MSS
     * from the tun interface MTU we just set.
     */
    fun patchOpenVpn(configContent: String, mtu: Int): String {
        if (!isValid(mtu)) return configContent
        val kept = configContent.lines().filter { line ->
            val first = line.trim().split(Regex("\\s+")).firstOrNull()?.removePrefix("--")?.lowercase()
            first != "tun-mtu" && first != "link-mtu"
        }
        return buildString {
            append("pull-filter ignore \"tun-mtu\"\n")
            append("tun-mtu $mtu\n")
            append(kept.joinToString("\n"))
        }
    }
}
