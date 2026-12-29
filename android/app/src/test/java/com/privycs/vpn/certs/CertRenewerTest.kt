package com.privycs.vpn.certs

import com.privycs.vpn.data.models.ProtocolConfig
import com.privycs.vpn.data.models.VpnProtocol
import com.privycs.vpn.data.models.VpnProtocol.IPSEC
import com.privycs.vpn.data.models.VpnProtocol.OPENVPN
import kotlinx.coroutines.runBlocking
import org.junit.AfterClass
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.BeforeClass
import org.junit.Test
import java.io.File
import java.io.IOException
import java.util.Base64

/** Certificates are minted by openssl at test time; no key enters the repo. */
class CertRenewerTest {

    companion object {
        private lateinit var dir: File
        private const val DAY = 86_400_000L

        private lateinit var old: String // ends in 20 days
        private lateinit var fresh: String // ends in 900 days
        private lateinit var oldIpsec: String
        private lateinit var freshIpsec: String

        @BeforeClass
        @JvmStatic
        fun mint() {
            dir = File(System.getProperty("java.io.tmpdir"), "certrenewer-${System.nanoTime()}")
            check(dir.mkdirs())
            File(dir, "ext").writeText("authorityKeyIdentifier=keyid\n")
            for (ca in listOf("ca", "other")) { // same name, different key
                openssl("req", "-x509", "-newkey", "rsa:2048", "-keyout", "$ca.key", "-out", "$ca.crt", "-days", "5000", "-nodes", "-subj", "/CN=Test CA")
            }
            leaf("old", 20); leaf("fresh", 900); leaf("foreign", 900, ca = "other")
            leaf("ec", 900, "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256")
            openssl("rsa", "-in", "fresh.key", "-traditional", "-out", "fresh-pkcs1.key")
            openssl("ec", "-in", "ec.key", "-out", "ec-sec1.key")
            old = ovpn("old", "old", "tun-mtu 1300\n")
            fresh = ovpn("fresh", "fresh", "verb 3\n")
            oldIpsec = sswan("old", "a", ",\"ppk_id\":\"id1\",\"ppk_psk\":\"0xabcd\"")
            freshIpsec = sswan("fresh", "b", "")
        }

        @AfterClass
        @JvmStatic
        fun cleanUp() {
            dir.deleteRecursively()
        }

        private fun leaf(name: String, days: Int, vararg key: String = arrayOf("-newkey", "rsa:2048"), ca: String = "ca") {
            openssl("req", *key, "-keyout", "$name.key", "-out", "$name.csr", "-nodes", "-subj", "/CN=device")
            openssl("x509", "-req", "-in", "$name.csr", "-CA", "$ca.crt", "-CAkey", "$ca.key", "-CAcreateserial", "-days", "$days", "-extfile", "ext", "-out", "$name.crt")
        }

        private fun ovpn(cert: String, key: String, extra: String) =
            "client\nremote vpn.example.com 1194\n$extra<ca>\nCA\n</ca>\n<cert>\n${text("$cert.crt")}</cert>\n<key>\n${text("$key.key")}</key>\n<tls-crypt>\nTC\n</tls-crypt>\n"

        private fun sswan(name: String, password: String, local: String): String {
            openssl("pkcs12", "-export", "-inkey", "$name.key", "-in", "$name.crt", "-certfile", "ca.crt", "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1", "-out", "$name.p12", "-passout", "pass:$password")
            val p12 = Base64.getEncoder().encodeToString(File(dir, "$name.p12").readBytes())
            return """{"uuid":"u","remote":{"addr":"vpn.example.com"},"local":{"p12":"$p12","p12-password":"$password"$local},"mtu":1320,"unknown":1.50}"""
        }

        private fun text(name: String) = File(dir, name).readText()

        private fun openssl(vararg args: String) {
            val p = ProcessBuilder("openssl", *args).directory(dir).redirectErrorStream(true).start()
            val out = p.inputStream.bufferedReader().readText()
            check(p.waitFor() == 0) { "openssl ${args[0]} failed: $out" }
        }
    }

    private fun refused(protocol: VpnProtocol, current: String, fetched: String) = try {
        CertProfile.renewed(protocol, current, fetched)
        false
    } catch (e: CertProfile.NotUsable) {
        true
    }

    @Test
    fun `only certificate and key change in an OpenVPN profile`() {
        val merged = CertProfile.renewed(OPENVPN, old, fresh)
        assertEquals(ovpn("fresh", "fresh", "tun-mtu 1300\n"), merged)
    }

    @Test
    fun `PPK, MTU and unknown fields of an IPSec profile survive`() {
        val merged = CertProfile.renewed(IPSEC, oldIpsec, freshIpsec)
        for (part in listOf("\"id1\"", "\"0xabcd\"", "1320", "\"unknown\": 1.5", "\"p12-password\": \"b\"")) assertTrue(part, part in merged)
        assertEquals(CertProfile.clientCert(IPSEC, freshIpsec), CertProfile.clientCert(IPSEC, merged))
    }

    @Test
    fun `older key formats are read`() {
        assertNotNull(CertProfile.clientCertOrNull(OPENVPN, ovpn("fresh", "fresh-pkcs1", "")))
        assertTrue("BEGIN RSA PRIVATE KEY" in text("fresh-pkcs1.key"))
        assertNotNull(CertProfile.clientCertOrNull(OPENVPN, ovpn("ec", "ec", "")))
        assertNotNull(CertProfile.clientCertOrNull(OPENVPN, ovpn("ec", "ec-sec1", "")))
        assertTrue("BEGIN EC PRIVATE KEY" in text("ec-sec1.key"))
    }

    @Test
    fun `unusable profiles are refused`() {
        for ((name, fetched) in mapOf(
            "same" to old, "earlier end" to "", "key of another certificate" to ovpn("fresh", "old", ""),
            "cut off" to fresh.take(fresh.length / 2), "error page" to "<html>502</html>",
            "other authority" to ovpn("foreign", "foreign", ""),
        )) assertTrue(name, refused(OPENVPN, old, fetched))
        assertTrue("older one", refused(OPENVPN, fresh, old))
        assertTrue("same p12", refused(IPSEC, oldIpsec, oldIpsec))
        assertTrue("wrong password", refused(IPSEC, oldIpsec, freshIpsec.replace("\"p12-password\":\"b\"", "\"p12-password\":\"x\"")))
        assertTrue("broken p12", refused(IPSEC, oldIpsec, freshIpsec.replace("\"p12\":\"MII", "\"p12\":\"AAA")))
    }

    @Test
    fun `errors never quote the profile`() {
        try {
            CertProfile.clientCert(IPSEC, "{\"local\": {\"p12-password\": \"geheim\" kaputt")
            fail()
        } catch (e: CertProfile.NotUsable) {
            assertFalse("geheim" in e.stackTraceToString())
        }
    }

    @Test
    fun `the number alone is no identity`() {
        assertEquals(2, CertProfile.gatewayId("gw-openvpn-2", OPENVPN))
        assertNull(CertProfile.gatewayId("gw-openvpn-2", IPSEC))
        for (id in listOf("gw-openvpn-", "gw-openvpn-02", "gw-openvpn-2x", "2")) assertNull(id, CertProfile.gatewayId(id, OPENVPN))
    }

    private inner class World(vararg configs: Pair<String, ProtocolConfig>) {
        val store = configs.toMap(LinkedHashMap())
        val calls = mutableListOf<String>()
        var answers = mapOf<String, Any>()
        var clock = System.currentTimeMillis()
        var access = "gw key"
        var writeWorks = true
        var state = ""
        var pools = listOf<Pair<String, List<ProtocolConfig>>>()
        val renewer = newRenewer()

        fun newRenewer() = CertRenewer(
            saved = { store.map { (conn, config) -> CertRenewer.Saved(conn.substringBefore('/'), "My $conn", config) } },
            pools = { pools },
            replace = { conn, id, expected, content ->
                val entry = store.entries.first { it.key.substringBefore('/') == conn && it.value.id == id }
                (writeWorks && entry.value.configContent == expected).also { if (it) entry.setValue(entry.value.copy(configContent = content)) }
            },
            fetch = { protocol, id ->
                calls += "$protocol-$id"
                when (val a = answers["$protocol-$id"]) {
                    is String -> a
                    is Int -> throw CertRenewer.HttpStatus(a)
                    else -> throw IOException("offline")
                }
            },
            access = { access }, loadState = { state }, saveState = { state = it }, log = {}, now = { clock },
        )
        fun check(conn: String? = null, force: Boolean = false) = runBlocking { renewer.check(conn, force) }
        fun kinds() = renewer.notices.value.map { "${it.name}:${it.kind}" }
    }

    private fun config(id: String, protocol: VpnProtocol, content: String) =
        ProtocolConfig(protocol, content, "f", id, nickname = "nick", localAddress = "10.0.0.2", addedAt = "then")

    @Test
    fun `renews every copy in place and nothing else`() {
        val w = World(
            "a/1" to config("gw-openvpn-2", OPENVPN, old), "a/2" to config("gw-ipsec-2", IPSEC, oldIpsec),
            "b" to config("gw-openvpn-2", OPENVPN, old), "c" to config("hand", OPENVPN, old),
            "d" to config("gw-openvpn-3", OPENVPN, fresh),
        )
        w.answers = mapOf("openvpn-2" to fresh, "ipsec-2" to freshIpsec)
        w.check()
        assertEquals(listOf("openvpn-2", "ipsec-2"), w.calls)
        val merged = CertProfile.renewed(OPENVPN, old, fresh)
        assertEquals(config("gw-openvpn-2", OPENVPN, merged), w.store["a/1"])
        assertEquals(merged, w.store["b"]!!.configContent)
        assertEquals(CertProfile.renewed(IPSEC, oldIpsec, freshIpsec), w.store["a/2"]!!.configContent)
        assertEquals(old, w.store["c"]!!.configContent)
        w.clock += 2 * DAY
        w.check()
        assertEquals("nothing is due any more", 2, w.calls.size)
    }

    @Test
    fun `gateway answers never cost the profile`() {
        for ((answer, kind) in listOf(401 to "AUTH_FAILED", 403 to "ACCESS_DENIED", 404 to "NOT_FOUND", 500 to null, old to null, "garbage" to null, IOException() to null)) {
            val w = World("a" to config("gw-openvpn-1", OPENVPN, old))
            w.answers = mapOf("openvpn-1" to answer)
            w.check(); w.check()
            assertEquals("$answer", 1, w.calls.size)
            assertEquals("$answer", old, w.store["a"]!!.configContent)
            assertEquals("$answer", listOfNotNull(kind?.let { "My a:$it" }), w.kinds())
            w.check("a", force = true); w.check("a", force = true)
            assertEquals("a failed connect asks once more", 2, w.calls.size)
            w.clock += DAY + 1
            w.check()
            assertEquals("next day", 3, w.calls.size)
        }
    }

    @Test
    fun `the daily limit survives a restart, a new API key lifts it`() {
        val w = World("a" to config("gw-openvpn-1", OPENVPN, old))
        w.answers = mapOf("openvpn-1" to 401)
        w.check()
        runBlocking { w.newRenewer().check() }
        assertEquals(1, w.calls.size)
        w.access = "gw other"
        w.answers = mapOf("openvpn-1" to fresh)
        runBlocking { w.renewer.checkIfDue() }
        assertEquals(2, w.calls.size)
        assertEquals(emptyList<String>(), w.kinds())
    }

    @Test
    fun `offline is retried after an hour or through the tunnel`() {
        val w = World("a" to config("gw-openvpn-1", OPENVPN, old), "b" to config("gw-openvpn-9", OPENVPN, old))
        w.check(); w.check()
        assertEquals("one request says it for all", 1, w.calls.size)
        runBlocking { w.renewer.checkAfterConnect() }
        assertEquals(2, w.calls.size)
        w.clock += 3_600_001
        w.check()
        assertEquals(3, w.calls.size)
    }

    @Test
    fun `failed write keeps the old profile`() {
        val w = World("a" to config("gw-openvpn-1", OPENVPN, old))
        w.answers = mapOf("openvpn-1" to fresh)
        w.writeWorks = false
        w.check()
        assertEquals(old, w.store["a"]!!.configContent)
    }

    @Test
    fun `without Pro or gateway only the warning remains`() {
        val w = World("hand" to config("x", OPENVPN, old), "gw" to config("gw-ipsec-1", IPSEC, oldIpsec))
        w.pools = listOf("P" to listOf(config("m1", OPENVPN, fresh), config("m2", OPENVPN, old)))
        w.access = ""
        w.check()
        assertEquals(emptyList<String>(), w.kinds())
        w.clock += 14 * DAY
        w.check()
        assertEquals(setOf("My hand:EXPIRING", "My gw:EXPIRING", "P:EXPIRING"), w.kinds().toSet())
        assertNull(w.renewer.expiredSince(OPENVPN, old))
        w.clock += 7 * DAY
        w.check()
        assertEquals(setOf("My hand:EXPIRED", "My gw:EXPIRED", "P:EXPIRED"), w.kinds().toSet())
        assertNotNull(w.renewer.expiredSince(OPENVPN, old))
        assertEquals(0, w.calls.size)
    }

    @Test
    fun `a notice goes when its profile is replaced`() {
        val w = World("a/1" to config("x", OPENVPN, fresh), "a/2" to config("y", OPENVPN, old))
        w.clock += 21 * DAY
        w.check()
        assertEquals(listOf("My a/2 – nick:EXPIRED"), w.kinds())
        w.store["a/2"] = config("y", OPENVPN, fresh)
        runBlocking { w.renewer.refreshNotices() }
        assertEquals(emptyList<String>(), w.kinds())
    }
}
