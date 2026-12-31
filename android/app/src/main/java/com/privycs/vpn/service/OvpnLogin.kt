package com.privycs.vpn.service

import com.privycs.vpn.config.OvpnAuth
import com.privycs.vpn.config.OvpnCredentials
import com.privycs.vpn.data.models.VpnProtocol
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** The message is translated and complete; the UI shows it as it is. */
class CredentialsException(message: String) : Exception(message)

/**
 * Asks for OpenVPN credentials and keeps the ones the user did not want saved,
 * in memory only, until the app ends. [key] is the id of the profile, or of
 * the pool: all servers of a pool share one login.
 */
class OvpnLogin {
    data class Request(
        val poolId: String?,
        val connectionId: String,
        val configId: String,
        val name: String,
        val username: String = "",
        val rejected: Boolean = false,
        /** Connect once answered; false when the user only edits. */
        val connect: Boolean = true,
    ) {
        val key get() = poolId ?: configId
    }

    private val _request = MutableStateFlow<Request?>(null)

    /** Shown as a dialog while set. */
    val request: StateFlow<Request?> = _request

    private val session = mutableMapOf<String, Pair<String, String>>()
    private val refused = mutableMapOf<String, Pair<String, String>>()
    private val dismissed = mutableSetOf<String>()

    /** Adds credentials entered for this session only. */
    @Synchronized
    fun fill(key: String, protocol: VpnProtocol, content: String): String {
        val login = session[key]
        if (protocol != VpnProtocol.OPENVPN || login == null) return content
        return OvpnCredentials.with(content, login.first, login.second)
    }

    /**
     * Null if [content] can be connected, else whether its credentials were
     * rejected (true) or are missing (false). An [automatic] connect must not
     * repeat a login the server has rejected, or it would lock the account.
     */
    @Synchronized
    fun problem(key: String, protocol: VpnProtocol, content: String, automatic: Boolean): Boolean? {
        if (protocol != VpnProtocol.OPENVPN) return null
        val auth = OvpnCredentials.split(content).second
        return when {
            auth.missing -> false
            auth.needed && automatic && refused[key] == auth.user to auth.pass -> true
            else -> null
        }
    }

    /** An [automatic] connect does not reopen a dialog the user has closed. */
    @Synchronized
    fun ask(request: Request, automatic: Boolean) {
        if (automatic && request.key in dismissed) return
        _request.value = request
    }

    @Synchronized
    fun rejected(key: String, auth: OvpnAuth) {
        refused[key] = auth.user to auth.pass
    }

    @Synchronized
    fun dismiss() {
        _request.value?.let { dismissed += it.key }
        _request.value = null
    }

    /** After the stored profiles have been rewritten. */
    @Synchronized
    fun answer(request: Request, user: String, pass: String, save: Boolean) {
        if (save) session -= request.key else session[request.key] = user to pass
        dismissed -= request.key
        _request.value = null
    }
}
