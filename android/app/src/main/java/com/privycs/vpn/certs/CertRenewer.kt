package com.privycs.vpn.certs

import com.privycs.vpn.data.models.ProtocolConfig
import com.privycs.vpn.data.models.VpnProtocol
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

/**
 * Renews client certificates in profiles that came from the gateway.
 *
 * The gateway issues a new certificate 30 days before the old one ends and
 * keeps the old one valid until then. This only changes the stored profile
 * text; the connect path reads it the next time, so a running tunnel is not
 * touched. Free of Android imports so the rules can be tested on the JVM.
 */
class CertRenewer(
    private val saved: () -> List<Saved>,
    private val pools: () -> List<Pair<String, List<ProtocolConfig>>>,
    /** Swaps the text only if it is still `expected`; false when not stored. */
    private val replace: (connectionId: String, configId: String, expected: String, content: String) -> Boolean,
    private val fetch: suspend (protocol: String, id: Int) -> String,
    /** Changes with gateway and API key; empty when fetching is not possible. */
    private val access: () -> String,
    private val loadState: () -> String,
    private val saveState: (String) -> Unit,
    private val log: (String) -> Unit,
    private val now: () -> Long = System::currentTimeMillis,
) {
    data class Saved(val connectionId: String, val connectionName: String, val config: ProtocolConfig)

    /** The gateway answered with an error status. */
    class HttpStatus(val code: Int) : Exception("HTTP $code")

    enum class Kind { EXPIRING, EXPIRED, AUTH_FAILED, ACCESS_DENIED, NOT_FOUND }

    data class Notice(val kind: Kind, val name: String, val protocol: VpnProtocol, val expiresAt: Long)

    @Serializable
    private data class Attempt(val next: Long, val problem: Kind? = null)

    private data class Stored(val saved: Saved, val gatewayId: Int?, val expiresAt: Long)

    private val _notices = MutableStateFlow<List<Notice>>(emptyList())
    val notices: StateFlow<List<Notice>> = _notices.asStateFlow()

    private val running = Mutex()
    private var attempts: MutableMap<String, Attempt> = try {
        Json.decodeFromString<Map<String, Attempt>>(loadState()).toMutableMap()
    } catch (_: Exception) {
        mutableMapOf()
    }
    private val forced = mutableMapOf<String, Long>()
    private var offlineUntil = 0L
    private var lastAccess: String? = null

    @Volatile
    private var lastCheck = 0L

    /** App start, return to the foreground and the background worker. */
    suspend fun checkIfDue() {
        val since = now() - lastCheck
        if (since in 0 until CHECK_EVERY && access() == lastAccess) return
        check()
    }

    /** The gateway may only be reachable through the tunnel that just came up. */
    suspend fun checkAfterConnect() {
        running.withLock { offlineUntil = 0 }
        check()
    }

    /** [force] ignores the once-a-day limit: a connection depends on the result. */
    suspend fun check(connectionId: String? = null, force: Boolean = false) = running.withLock {
        val currentAccess = access()
        if (lastAccess != null && lastAccess != currentAccess) {
            // Other key or gateway: what the old one answered no longer counts.
            attempts.clear()
            offlineUntil = 0
            persist()
        }
        lastAccess = currentAccess
        if (connectionId == null) lastCheck = now()

        if (currentAccess.isNotEmpty()) {
            val due = stored(connectionId)
                .filter { it.gatewayId != null && it.expiresAt - now() <= RENEW_BEFORE }
                .groupBy { it.saved.config.id } // the same id can be saved in several connections
            for ((id, copies) in due) {
                if (mayTry(id, force) && !renew(id, copies)) break // offline: the others would fail too
            }
        }
        updateNotices()
    }

    /** A profile was imported, replaced or deleted: do not wait for the next check. */
    suspend fun refreshNotices() = running.withLock { updateNotices() }

    /** End of the certificate if it is over, else null. */
    fun expiredSince(protocol: VpnProtocol, content: String): Long? =
        CertProfile.clientCertOrNull(protocol, content)?.notAfter?.time?.takeIf { it < now() }

    private fun stored(connectionId: String?): List<Stored> = saved()
        .filter { connectionId == null || it.connectionId == connectionId }
        .mapNotNull { s ->
            val cert = CertProfile.clientCertOrNull(s.config.protocol, s.config.configContent)
                ?: return@mapNotNull null
            Stored(s, CertProfile.gatewayId(s.config.id, s.config.protocol), cert.notAfter.time)
        }

    private fun mayTry(id: String, force: Boolean): Boolean {
        val now = now()
        if (force) {
            if (now - (forced[id] ?: Long.MIN_VALUE / 2) in 0 until FORCE_PAUSE) return false
            forced[id] = now
            return true
        }
        val wait = (attempts[id]?.next ?: 0) - now
        // Further ahead than one pause means the clock was wrong back then.
        return wait !in 1..ASK_AGAIN && now >= offlineUntil
    }

    /** False when the gateway could not be reached. */
    private suspend fun renew(id: String, copies: List<Stored>): Boolean {
        val first = copies.first()
        val fetched = try {
            fetch(first.saved.config.protocol.name.lowercase(), first.gatewayId!!)
        } catch (e: HttpStatus) {
            log("$id not renewed, gateway answered HTTP ${e.code}")
            remember(id, when (e.code) {
                401 -> Kind.AUTH_FAILED
                403 -> Kind.ACCESS_DENIED
                404 -> Kind.NOT_FOUND
                else -> null
            })
            return true
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            log("$id not renewed, gateway not reachable")
            offlineUntil = now() + OFFLINE_RETRY
            return false
        }
        for (copy in copies) {
            val config = copy.saved.config
            try {
                val merged = CertProfile.renewed(config.protocol, config.configContent, fetched)
                if (replace(copy.saved.connectionId, id, config.configContent, merged)) {
                    log("$id renewed; used from the next connect")
                } else {
                    log("$id kept as it is: not stored")
                }
            } catch (e: CertProfile.NotUsable) {
                log("$id kept as it is: ${e.message}")
            }
        }
        remember(id, null)
        return true
    }

    private fun remember(id: String, problem: Kind?) {
        attempts[id] = Attempt(now() + ASK_AGAIN, problem)
        persist()
    }

    private fun persist() = saveState(Json.encodeToString(attempts.toMap()))

    private fun updateNotices() {
        fun kind(expiresAt: Long, problem: Kind?): Kind? {
            val left = expiresAt - now()
            return when {
                problem != null && left <= RENEW_BEFORE -> problem
                left <= 0 -> Kind.EXPIRED
                left <= WARN_BEFORE -> Kind.EXPIRING
                else -> null
            }
        }
        val perProtocol = saved().groupingBy { it.connectionId to it.config.protocol }.eachCount()
        fun name(s: Saved): String { // with several of a kind, say which one
            val label = s.config.nickname.ifBlank { s.config.filename }
            val several = (perProtocol[s.connectionId to s.config.protocol] ?: 0) > 1
            return if (several && label.isNotBlank()) "${s.connectionName} – $label" else s.connectionName
        }
        val connections = stored(null).mapNotNull { s ->
            kind(s.expiresAt, attempts[s.saved.config.id]?.problem.takeIf { s.gatewayId != null })
                ?.let { Notice(it, name(s.saved), s.saved.config.protocol, s.expiresAt) }
        }
        // Pool members come from files, so they are only watched. One notice per
        // pool and protocol, with the date that comes first.
        val members = pools().flatMap { (name, configs) ->
            configs.groupBy { it.protocol }.mapNotNull { (protocol, list) ->
                list.mapNotNull { CertProfile.clientCertOrNull(protocol, it.configContent)?.notAfter?.time }
                    .minOrNull()
                    ?.let { end -> kind(end, null)?.let { Notice(it, name, protocol, end) } }
            }
        }
        _notices.value = (connections + members).sortedBy { it.expiresAt }
    }

    private companion object {
        const val HOUR = 3_600_000L
        const val DAY = 24 * HOUR
        const val RENEW_BEFORE = 30 * DAY
        const val WARN_BEFORE = 7 * DAY
        const val ASK_AGAIN = DAY
        const val OFFLINE_RETRY = HOUR
        const val CHECK_EVERY = HOUR
        const val FORCE_PAUSE = 60_000L
    }
}
