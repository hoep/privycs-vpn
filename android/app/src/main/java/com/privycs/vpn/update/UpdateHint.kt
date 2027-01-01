package com.privycs.vpn.update

import android.content.Context
import com.privycs.vpn.BuildConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.net.HttpURLConnection
import java.net.URL

/**
 * Looks once a day, while the app is open, whether the Play Store has a newer
 * version. Sends nothing but the request itself.
 */
object UpdateHint {
    private const val DAY_MS = 24 * 60 * 60 * 1000L
    private val mutex = Mutex()
    private val _release = MutableStateFlow<UpdateManifest.Release?>(null)
    private val _postponed = MutableStateFlow("")

    val release = _release.asStateFlow()

    /** "Later" hides one version; the next one is announced again. */
    val postponed = _postponed.asStateFlow()

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences("update_hint", Context.MODE_PRIVATE)

    fun isEnabled(context: Context) = !prefs(context).getBoolean("disabled", false)

    fun setEnabled(context: Context, enabled: Boolean) =
        prefs(context).edit().putBoolean("disabled", !enabled).apply()

    fun postpone(context: Context) {
        val version = _release.value?.version ?: return
        _postponed.value = version
        prefs(context).edit().putString("postponed", version).apply()
    }

    suspend fun checkIfDue(context: Context) = mutex.withLock {
        withContext(Dispatchers.IO) {
            val prefs = prefs(context)
            _postponed.value = prefs.getString("postponed", "").orEmpty()
            if (!isEnabled(context)) {
                _release.value = null
                return@withContext
            }
            prefs.getString("manifest", null)?.let(::apply)
            val sinceLast = System.currentTimeMillis() - prefs.getLong("checked_at", 0L)
            if (sinceLast in 0 until DAY_MS) return@withContext
            val raw = runCatching { fetch() }.getOrNull() ?: return@withContext
            if (UpdateManifest.parse(raw) == null) return@withContext
            prefs.edit().putString("manifest", raw).putLong("checked_at", System.currentTimeMillis()).apply()
            apply(raw)
        }
    }

    private fun apply(raw: String) {
        _release.value = UpdateManifest.parse(raw)?.newer(BuildConfig.VERSION_NAME)
    }

    private fun fetch(): String? {
        val conn = URL(UpdateManifest.ADDRESS).openConnection() as HttpURLConnection
        return try {
            conn.connectTimeout = 10_000
            conn.readTimeout = 10_000
            // The default would name the Android version and the device model.
            conn.setRequestProperty("User-Agent", "PrivycsVPN")
            if (conn.responseCode != HttpURLConnection.HTTP_OK) return null
            conn.inputStream.use { input ->
                val buffer = ByteArray(UpdateManifest.MAX_BYTES + 1)
                var size = 0
                while (size < buffer.size) {
                    val n = input.read(buffer, size, buffer.size - size)
                    if (n < 0) break
                    size += n
                }
                if (size > UpdateManifest.MAX_BYTES) null else String(buffer, 0, size)
            }
        } finally {
            conn.disconnect()
        }
    }
}
