package com.privycs.vpn.util

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MtuOverrideTest {

    @Test
    fun `valid values survive normalization`() {
        val out = MtuOverride.normalize(mapOf("wireguard" to 1380, "openvpn" to 1400))
        assertEquals(mapOf("wireguard" to 1380, "openvpn" to 1400), out)
    }

    @Test
    fun `zero means cleared and is dropped`() {
        val out = MtuOverride.normalize(mapOf("wireguard" to 1380, "ipsec" to 0))
        assertEquals(mapOf("wireguard" to 1380), out)
    }

    @Test
    fun `below the IPv6 floor is dropped not clamped`() {
        // 1279 would break IPv6 outright (RFC 8200 minimum link MTU is
        // 1280). Clamping would hide the typo; we refuse instead.
        assertEquals(emptyMap<String, Int>(), MtuOverride.normalize(mapOf("wireguard" to 1279)))
    }

    @Test
    fun `above the ethernet payload is dropped`() {
        assertEquals(emptyMap<String, Int>(), MtuOverride.normalize(mapOf("wireguard" to 1501)))
    }

    @Test
    fun `exact bounds are inclusive`() {
        val out = MtuOverride.normalize(mapOf("wireguard" to 1280, "openvpn" to 1500))
        assertEquals(mapOf("wireguard" to 1280, "openvpn" to 1500), out)
    }

    @Test
    fun `unknown protocol keys cannot smuggle in`() {
        val out = MtuOverride.normalize(mapOf("wireguard" to 1380, "sslvpn" to 1400, "" to 1400))
        assertEquals(mapOf("wireguard" to 1380), out)
    }

    @Test
    fun `keys are case and whitespace insensitive`() {
        assertEquals(mapOf("wireguard" to 1380), MtuOverride.normalize(mapOf(" WireGuard " to 1380)))
    }

    @Test
    fun `all four protocols are addressable`() {
        val m = mapOf("wireguard" to 1380, "amneziawg" to 1320, "openvpn" to 1400, "ipsec" to 1360)
        assertEquals(m, MtuOverride.normalize(m))
    }

    @Test
    fun `isValid rejects zero and out of range`() {
        for (v in listOf(0, -1, 1279, 1501, 9000)) assertFalse("$v", MtuOverride.isValid(v))
        for (v in listOf(1280, 1380, 1500)) assertTrue("$v", MtuOverride.isValid(v))
    }

    @Test
    fun `wireguard patch replaces an existing MTU line in place`() {
        val input = """
            [Interface]
            PrivateKey = abc=
            Address = 10.0.0.2/32
            MTU = 1420
            DNS = 1.1.1.1

            [Peer]
            PublicKey = def=
            AllowedIPs = 0.0.0.0/0
        """.trimIndent()
        val out = MtuOverride.patchWireGuard(input, 1380)
        assertFalse("old value survived", out.contains("MTU = 1420"))
        assertEquals(1, Regex("MTU = 1380").findAll(out).count())
        // Must land inside [Interface], not in the peer section.
        val iface = out.substring(out.indexOf("[Interface]"), out.indexOf("[Peer]"))
        assertTrue("landed outside [Interface]", iface.contains("MTU = 1380"))
        assertTrue("peer section damaged", out.contains("AllowedIPs = 0.0.0.0/0"))
    }

    @Test
    fun `wireguard patch inserts when absent`() {
        val input = "[Interface]\nAddress = 10.0.0.2/32\n\n[Peer]\nPublicKey = def=\n"
        val out = MtuOverride.patchWireGuard(input, 1400)
        val iface = out.substring(out.indexOf("[Interface]"), out.indexOf("[Peer]"))
        assertTrue(iface.contains("MTU = 1400"))
        assertTrue(out.contains("PublicKey = def="))
    }

    @Test
    fun `wireguard patch matches the whole key only`() {
        // "MTUFoo" is not "MTU" and must survive untouched.
        val out = MtuOverride.patchWireGuard("[Interface]\nMTUFoo = 9\nAddress = 10.0.0.2/32\n", 1380)
        assertTrue("unrelated key overwritten", out.contains("MTUFoo = 9"))
        assertTrue(out.contains("MTU = 1380"))
    }

    @Test
    fun `wireguard patch leaves a config without an Interface section alone`() {
        val input = "[Peer]\nPublicKey = def=\n"
        assertEquals(input, MtuOverride.patchWireGuard(input, 1380))
    }

    @Test
    fun `wireguard patch is a no-op for an invalid value`() {
        val input = "[Interface]\nAddress = 10.0.0.2/32\n"
        assertEquals(input, MtuOverride.patchWireGuard(input, 0))
        assertEquals(input, MtuOverride.patchWireGuard(input, 9000))
    }

    @Test
    fun `openvpn patch strips existing mtu directives and pins ours`() {
        val input = """
            client
            dev tun
            remote vpn.example.com 1194
            tun-mtu 1500
            link-mtu 1570
            cipher AES-256-GCM
        """.trimIndent()
        val out = MtuOverride.patchOpenVpn(input, 1400)
        // OpenVPN takes the LAST occurrence, so a surviving tun-mtu
        // further down the file would beat ours.
        assertFalse("pre-existing tun-mtu survived", out.contains("tun-mtu 1500"))
        assertFalse("link-mtu survived", out.contains("link-mtu"))
        assertEquals(1, Regex("tun-mtu 1400").findAll(out).count())
        assertTrue("pull-filter missing", out.contains("""pull-filter ignore "tun-mtu""""))
        // mssfix is deliberately not emitted: version-dependent
        // semantics, and a client does not forward traffic.
        assertFalse("mssfix must not be emitted", out.contains("mssfix"))
        for (keep in listOf("client", "dev tun", "remote vpn.example.com 1194", "cipher AES-256-GCM")) {
            assertTrue("lost $keep", out.contains(keep))
        }
    }

    @Test
    fun `openvpn patch strips the double dash form too`() {
        val out = MtuOverride.patchOpenVpn("client\n--tun-mtu 1500\n", 1380)
        assertFalse(out.contains("1500"))
    }
}
