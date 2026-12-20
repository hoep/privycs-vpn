package com.privycs.vpn.util

import com.privycs.vpn.BuildConfig
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The redaction pipeline is the only thing standing between a crash
 * report and the network. It had no test at all until a real Bugsink
 * report showed `app.version` arriving as "<redacted-ipv4>": the IPv4
 * regex matches any four dot-separated 1-3 digit groups, which is
 * exactly the shape of a Privycs version name.
 *
 * So these tests pull in both directions on purpose — the version must
 * survive, and every genuine PII surface must still be scrubbed. A fix
 * that loosened the IP rule to let versions through would pass the
 * first half and fail the second.
 */
class CrashReporterRedactionTest {

    private fun redact(s: String) = CrashReporter.redactStringForTest(s)

    // --- the defect this test file exists for ----------------------

    @Test
    fun `our own version name survives redaction`() {
        val v = BuildConfig.VERSION_NAME
        assertEquals(
            "BuildConfig.VERSION_NAME must not be mistaken for an IP address",
            v,
            redact(v),
        )
    }

    @Test
    fun `version name survives inside free text`() {
        // Not only the tag: log lines and soft-error messages carry it
        // too, and those go through captureMessage.
        val msg = "migrating settings written by ${BuildConfig.VERSION_NAME}"
        assertTrue(redact(msg).contains(BuildConfig.VERSION_NAME))
    }

    @Test
    fun `app version tag is exempt from the tag scrub`() {
        assertTrue(CrashReporter.isAppControlledTagForTest("app.version"))
        assertTrue(CrashReporter.isAppControlledTagForTest("surface"))
        assertTrue(CrashReporter.isAppControlledTagForTest("os.family"))
    }

    @Test
    fun `tags we do not own are still scrubbed`() {
        // Narrowness matters: the exemption must not become "skip tags".
        assertFalse(CrashReporter.isAppControlledTagForTest("installerStore"))
        assertFalse(CrashReporter.isAppControlledTagForTest("isSideLoaded"))
        assertFalse(CrashReporter.isAppControlledTagForTest("server_name"))
    }

    // --- the other direction: PII must still go ---------------------

    @Test
    fun `public IPv4 is still redacted`() {
        // A gateway address is the whole reason the IP rule exists.
        val out = redact("connect failed to 203.0.113.45")
        assertFalse("public address leaked: $out", out.contains("203.0.113.45"))
        assertTrue(out.contains("<redacted-ipv4>"))
    }

    @Test
    fun `a public address that merely resembles a version is redacted`() {
        // 8.8.4.4 has the same shape as a version string. The exemption
        // is an exact match against OUR version, not a shape heuristic,
        // so this must still go.
        val out = redact("resolver 8.8.4.4 unreachable")
        assertFalse("shape-based exemption would leak this: $out", out.contains("8.8.4.4"))
    }

    @Test
    fun `private IPv4 is kept`() {
        // Deliberate pre-existing behaviour: RFC1918 addresses are the
        // tunnel's own inner IPs and are needed to read a report.
        assertTrue(redact("tun addr 10.100.113.6/32").contains("10.100.113.6"))
        assertTrue(redact("lan 192.168.1.1").contains("192.168.1.1"))
    }

    @Test
    fun `SSID value is redacted`() {
        val out = redact("joined SSID=MyHomeNetwork now")
        assertFalse("SSID leaked: $out", out.contains("MyHomeNetwork"))
        assertTrue(out.contains("<redacted-ssid>"))
    }

    @Test
    fun `long token-shaped string is redacted`() {
        val key = "A".repeat(40)
        assertFalse(redact("Bearer $key").contains(key))
    }

    @Test
    fun `app-private data path is generalised`() {
        val out = redact("/data/data/com.privycs.vpn/files/wg0.conf")
        assertFalse(out.contains("com.privycs.vpn/files"))
        assertTrue(out.contains("/data/<app>"))
    }

    @Test
    fun `short strings pass through untouched`() {
        // redactString short-circuits below 7 chars; pin it so the
        // cutoff is not silently raised past a meaningful value.
        assertEquals("up", redact("up"))
    }
}
