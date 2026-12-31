package com.privycs.vpn.config

import com.privycs.vpn.data.models.VpnProtocol.OPENVPN
import com.privycs.vpn.service.OvpnLogin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OvpnCredentialsTest {
    private val profile = "client\r\nremote vpn.example.com 1194\r\n# auth-user-pass in a comment\r\n" +
        "auth-user-pass\r\n<ca>\r\nauth-user-pass\r\n</ca>\r\n"

    @Test
    fun `credentials survive and leave the profile unchanged`() {
        val bare = OvpnCredentials.split(profile).first
        for (pass in listOf("secret", "", " sp ace \"q\" \\ #;ü ")) {
            val saved = OvpnCredentials.with(profile, "user@example.com", pass)
            val (without, auth) = OvpnCredentials.split(saved)
            assertEquals("user@example.com", auth.user)
            assertEquals(pass, auth.pass)
            assertFalse(auth.missing)
            assertEquals(bare, without)
            val again = OvpnCredentials.with(saved, "other", "x")
            assertFalse(again.contains("user@example.com"))
            assertEquals(bare, OvpnCredentials.with(saved, "", ""))
        }
        assertTrue(OvpnCredentials.split(profile).second.missing)
        assertTrue(OvpnCredentials.split("client\nauth-user-pass login.txt\n").second.missing)
    }

    @Test
    fun `certificate profiles are left alone`() {
        val cert = "client\n<ca>\nauth-user-pass\n</ca>\n#auth-user-pass\nauth-user-pass-verify x\n"
        assertEquals(cert, OvpnCredentials.split(cert).first)
        assertFalse(OvpnCredentials.split(cert).second.needed)
        assertEquals(cert, OvpnCredentials.with(cert, "u", "p"))
    }

    @Test
    fun `a new version of the profile keeps them`() {
        val saved = OvpnCredentials.with(profile, "u", "p")
        assertTrue(OvpnCredentials.same(saved, profile))
        assertFalse(OvpnCredentials.same(saved, profile + "verb 3\n"))
        assertEquals("p", OvpnCredentials.split(OvpnCredentials.keep(saved, profile + "verb 3\n")).second.pass)
        assertEquals("client\n", OvpnCredentials.keep(saved, "client\n"))
    }

    @Test
    fun `automatic connects neither repeat a rejected login nor reopen the dialog`() {
        val login = OvpnLogin()
        val request = OvpnLogin.Request(null, "c", "p", "Home")
        val wrong = OvpnCredentials.with(profile, "u", "wrong")
        assertEquals(false, login.problem("p", OPENVPN, profile, automatic = false))
        assertNull(login.problem("p", OPENVPN, wrong, automatic = true))
        login.rejected("p", OvpnCredentials.split(wrong).second)
        assertEquals(true, login.problem("p", OPENVPN, wrong, automatic = true))
        assertNull(login.problem("p", OPENVPN, wrong, automatic = false))
        assertNull(login.problem("p", OPENVPN, OvpnCredentials.with(profile, "u", "right"), automatic = true))

        login.ask(request, automatic = true)
        assertNotNull(login.request.value)
        login.dismiss()
        login.ask(request, automatic = true)
        assertNull(login.request.value)
        login.ask(request, automatic = false)
        assertNotNull(login.request.value)

        login.answer(request, "u", "session", save = false)
        assertNull(login.request.value)
        assertEquals("session", OvpnCredentials.split(login.fill("p", OPENVPN, profile)).second.pass)
        login.answer(request, "u", "saved", save = true)
        assertEquals(profile, login.fill("p", OPENVPN, profile))
    }
}
