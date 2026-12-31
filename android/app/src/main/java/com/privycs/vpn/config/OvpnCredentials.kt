package com.privycs.vpn.config

/**
 * User name and password for OpenVPN profiles with `auth-user-pass`.
 *
 * Saved credentials live inside the profile text as a standard
 * <auth-user-pass> block, so they share its encryption, backup and deletion.
 * They are taken out again before the OpenVPN library sees the profile,
 * because it writes profiles to disk unencrypted. Desktop
 * (openvpn_credentials.go) and iOS (OvpnCredentials.swift) read and write the
 * same block.
 */
class OvpnAuth(val needed: Boolean, val user: String = "", val pass: String = "") {
    /** The user has to be asked before connecting. */
    val missing get() = needed && user.isEmpty()
}

object OvpnCredentials {
    private const val TAG = "auth-user-pass"

    /**
     * The profile with a bare directive in place of whatever it says about the
     * login, and what it said.
     */
    fun split(content: String): Pair<String, OvpnAuth> {
        val out = mutableListOf<String>()
        val inline = mutableListOf<String>()
        var needed = false
        var block = ""
        for (raw in content.split("\n")) {
            val line = raw.trim()
            val login = block == TAG || block.isEmpty() &&
                (line == "<$TAG>" || line.split(' ', '\t').first() == TAG)
            when {
                block.isNotEmpty() -> {
                    val closed = line == "</$block>"
                    if (block == TAG && !closed) inline += raw.removeSuffix("\r")
                    if (closed) block = ""
                }
                line.startsWith("<") && !line.startsWith("</") && line.endsWith(">") ->
                    block = line.substring(1, line.length - 1)
            }
            if (!login) {
                out += raw
            } else if (!needed) {
                needed = true
                out += TAG
            }
        }
        val saved = inline.size >= 2 && inline[0].isNotEmpty()
        return out.joinToString("\n") to
            if (saved) OvpnAuth(needed, inline[0], inline[1]) else OvpnAuth(needed)
    }

    /** Puts credentials into a profile that asks for them; an empty user removes them. */
    fun with(content: String, user: String, pass: String): String {
        val (bare, auth) = split(content)
        if (!auth.needed || user.isEmpty()) return bare
        val lines = bare.split("\n").toMutableList()
        lines[lines.indexOf(TAG)] = "<$TAG>\n$user\n$pass\n</$TAG>"
        return lines.joinToString("\n")
    }

    /**
     * Carries saved credentials over to a new version of a profile that still
     * asks for them and brings none.
     */
    fun keep(old: String, updated: String): String {
        val before = split(old).second
        val now = split(updated).second
        return if (before.user.isNotEmpty() && now.missing) with(updated, before.user, before.pass) else updated
    }

    /** Compares profiles regardless of saved credentials. */
    fun same(a: String, b: String): Boolean {
        if (a == b) return true
        val (bareA, authA) = split(a)
        val (bareB, authB) = split(b)
        return authA.needed && authB.needed && bareA == bareB
    }

    fun valid(user: String, pass: String) =
        user.isNotEmpty() && (user + pass).none { it == '\n' || it == '\r' || it == '\u0000' }
}
