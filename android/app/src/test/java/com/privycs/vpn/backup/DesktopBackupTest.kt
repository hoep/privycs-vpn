package com.privycs.vpn.backup

import com.privycs.vpn.data.models.AppSettings
import com.privycs.vpn.data.models.VpnProtocol
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class DesktopBackupTest {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }

    /** Written by the desktop app's own export code, with made-up content. */
    private val envelope = json.parseToJsonElement("""{"version": 4, "kdf": "pbkdf2-sha256/600000", "cipher": "aes-256-gcm", "salt": "0nBVFOzKaoiraaRhg5mVsw==", "nonce": "HD6zhD8fx42dllks", "ciphertext": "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"}""").jsonObject

    private fun restore(current: AppSettings): CloudBackupManager.BackupPayload {
        val plain = DesktopBackup.decrypt(envelope, "korrekt-Pferd-ü")
        return json.decodeFromString(
            CloudBackupManager.BackupPayload.serializer(), DesktopBackup.normalize(json, plain, current))
    }

    @Test
    fun restoresEverything() {
        assertTrue(DesktopBackup.isDesktop(envelope))
        assertEquals(4, DesktopBackup.version(envelope))
        val p = restore(AppSettings(firstLaunchCompleted = true, keepMonitorAlive = true))
        assertEquals(listOf("Büro", "Leer"), p.connections.connections.map { it.name })
        assertEquals(2, p.connections.connections[0].protocols.size)
        assertEquals("vpn.example.com:51820", p.connections.connections[0].protocols[0].serverAddress)
        assertEquals("", p.connections.connections[1].lastConnected)
        assertEquals(VpnProtocol.WIREGUARD, p.connections.connections[1].activeProtocol)
        assertEquals("m1", p.pools!!.pools[0].members[0].config.id)
        assertEquals("pool1", p.networkRules[0].targetId)
        assertEquals("9.9.9.9", p.settings.dnsOverride)
        assertTrue(p.settings.networkRulesEnabled)
        // Not in a desktop backup, so this device's values stay.
        assertTrue(p.settings.firstLaunchCompleted)
        assertTrue(p.settings.keepMonitorAlive)
    }

    @Test
    fun keepsThisDevicesKillSwitch() {
        // The desktop file has it on.
        assertFalse(restore(AppSettings(killSwitchEnabled = false)).settings.killSwitchEnabled)
    }

    @Test
    fun rulesStayOffWhenTheDesktopLeavesTheFieldOut() {
        val out = DesktopBackup.normalize(json,
            """{"connections":{"connections":null},"settings":{"theme":"","connect_on_demand":{"ssid_list":null}}}""",
            AppSettings(networkRulesEnabled = true))
        val p = json.decodeFromString(CloudBackupManager.BackupPayload.serializer(), out)
        assertFalse(p.settings.networkRulesEnabled)
        assertTrue(p.connections.connections.isEmpty())
    }

    @Test
    fun wrongPasswordFails() {
        assertThrows(IllegalArgumentException::class.java) { DesktopBackup.decrypt(envelope, "falsch") }
    }
}
