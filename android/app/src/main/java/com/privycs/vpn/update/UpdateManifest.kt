package com.privycs.vpn.update

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import org.bouncycastle.crypto.params.Ed25519PublicKeyParameters
import org.bouncycastle.crypto.signers.Ed25519Signer
import java.net.URI
import java.util.Base64

/**
 * The signed list of current versions at www.privycs.com. Written by
 * publish-updates.sh, format in desktop/internal/update/update.go. The app
 * only learns from it that the Play Store has a newer version. Free of Android
 * imports so it can be tested on the JVM.
 */
class UpdateManifest private constructor(private val platforms: Map<String, Release>) {

    @Serializable
    data class Release(val version: String, val url: String)

    @Serializable
    private data class Envelope(val payload: String, val signature: String)

    @Serializable
    private data class Payload(val schema: Int, val platforms: Map<String, Release>)

    /** The release for Android if it is newer than [current] and leads to the Play Store. */
    fun newer(current: String): Release? {
        val release = platforms["android"] ?: return null
        val offered = numbers(release.version) ?: return null
        val own = numbers(current) ?: return null
        val first = offered.indices.firstOrNull { offered[it] != own[it] } ?: return null
        val uri = runCatching { URI(release.url) }.getOrNull()
        return release.takeIf {
            offered[first] > own[first] && uri?.scheme == "https" && uri.host == "play.google.com"
        }
    }

    companion object {
        const val ADDRESS = "https://www.privycs.com/updates/manifest.json"
        const val MAX_BYTES = 64 * 1024

        /** Same key as desktop/update_key.go. Not secret. */
        const val PUBLIC_KEY_HEX = "0418b8706b7117bad087bc90ee6d3e33bf8f3c6cb110cd13b70f9ab2086a2a7e"

        private const val CONTEXT = "privycs-vpn-update-v1\n"
        private val json = Json { ignoreUnknownKeys = true }

        /** Null unless the signature is ours. */
        fun parse(raw: String, publicKeyHex: String = PUBLIC_KEY_HEX): UpdateManifest? = runCatching {
            val envelope = json.decodeFromString<Envelope>(raw)
            val payload = Base64.getDecoder().decode(envelope.payload)
            val message = CONTEXT.toByteArray() + payload
            val signer = Ed25519Signer()
            val key = publicKeyHex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
            signer.init(false, Ed25519PublicKeyParameters(key, 0))
            signer.update(message, 0, message.size)
            if (!signer.verifySignature(Base64.getDecoder().decode(envelope.signature))) return null
            json.decodeFromString<Payload>(payload.decodeToString())
                .takeIf { it.schema == 1 }
                ?.let { UpdateManifest(it.platforms) }
        }.getOrNull()

        /** "1.1.7" and "1.1.7.0" are the same version. */
        private fun numbers(version: String): List<Int>? {
            val parts = version.split(".").map { it.toIntOrNull()?.takeIf { n -> n >= 0 } ?: return null }
            return parts.takeIf { it.size in 2..6 }?.let { it + List(6 - it.size) { 0 } }
        }
    }
}
