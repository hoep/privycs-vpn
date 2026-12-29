package com.privycs.vpn.certs

import com.privycs.vpn.data.models.VpnProtocol
import com.privycs.vpn.service.P12Identity
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import java.security.KeyFactory
import java.security.PrivateKey
import java.security.PublicKey
import java.security.Signature
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.PKCS8EncodedKeySpec
import java.util.Base64

/**
 * Reading and replacing the client certificate inside a stored profile.
 *
 * Pure functions over the profile text: no Android imports, no network, no
 * logging. Exceptions never carry profile content. Same rules as
 * desktop/cert_identity.go and iOS' CertProfile.swift.
 */
object CertProfile {

    class NotUsable(message: String) : Exception(message)

    private val json = Json { prettyPrint = true }

    /** The client certificate, or null when there is none that can be read. */
    fun clientCertOrNull(protocol: VpnProtocol, content: String): X509Certificate? =
        try {
            clientCert(protocol, content)
        } catch (_: Exception) {
            null
        }

    /** The client certificate, after checking that its private key belongs to it. */
    fun clientCert(protocol: VpnProtocol, content: String): X509Certificate = when (protocol) {
        VpnProtocol.OPENVPN -> ovpnCert(content)
        VpnProtocol.IPSEC -> sswanCert(content)
        else -> throw NotUsable("protocol has no certificate")
    }

    /**
     * Puts certificate and key of [fetched] into [current] and leaves
     * everything else as it is. Throws unless the new certificate is complete,
     * ends later and has the same issuer. A profile only stores
     * "gw-<protocol>-<id>", so after switching to another gateway the same id
     * can belong to a different device; the issuer tells them apart.
     */
    fun renewed(protocol: VpnProtocol, current: String, fetched: String): String {
        val old = clientCert(protocol, current)
        val new = clientCert(protocol, fetched)
        if (old.issuerX500Principal != new.issuerX500Principal ||
            !old.getExtensionValue(AUTHORITY_KEY_ID).contentEquals(new.getExtensionValue(AUTHORITY_KEY_ID))
        ) {
            throw NotUsable("the certificate comes from another certificate authority")
        }
        if (!new.notAfter.after(old.notAfter)) {
            throw NotUsable("the gateway still has the current certificate")
        }
        val merged = if (protocol == VpnProtocol.OPENVPN) {
            listOf("cert", "key").fold(current) { text, tag ->
                text.replaceRange(blockRange(text, tag)!!, fetched.substring(blockRange(fetched, tag)!!))
            }
        } else {
            mergeSswan(current, fetched)
        }
        if (clientCert(protocol, merged) != new) throw NotUsable("merged profile is not usable")
        return merged
    }

    /** The number in "gw-<protocol>-<id>". It is NOT unique across protocols. */
    fun gatewayId(configId: String, protocol: VpnProtocol): Int? {
        val prefix = "gw-${protocol.name.lowercase()}-"
        if (!configId.startsWith(prefix)) return null
        val rest = configId.removePrefix(prefix)
        return rest.toIntOrNull()?.takeIf { it > 0 && it.toString() == rest }
    }

    private fun ovpnCert(content: String): X509Certificate {
        val certRange = blockRange(content, "cert") ?: throw NotUsable("no inline certificate")
        val keyRange = blockRange(content, "key") ?: throw NotUsable("no inline key")
        val (_, certDer) = pem(content.substring(certRange)) { it == "CERTIFICATE" }
        val cert = try {
            CertificateFactory.getInstance("X.509").generateCertificate(certDer.inputStream()) as X509Certificate
        } catch (_: Exception) {
            throw NotUsable("certificate not readable")
        }
        val (type, keyDer) = pem(content.substring(keyRange)) { it.endsWith("PRIVATE KEY") }
        requirePair(cert, privateKey(type, keyDer, cert.publicKey))
        return cert
    }

    private fun sswanCert(content: String): X509Certificate {
        val top = parse(content)
        if ((top["remote"] as? JsonObject)?.text("addr").isNullOrEmpty()) throw NotUsable("no server address")
        val local = top["local"] as? JsonObject ?: throw NotUsable("no local section")
        val identity = try {
            P12Identity.parse(local.text("p12").orEmpty(), local.text("p12-password").orEmpty())
        } catch (e: P12Identity.P12Exception) {
            throw NotUsable("PKCS#12: ${e.reason}")
        }
        requirePair(identity.leaf, identity.privateKey)
        return identity.leaf
    }

    private fun JsonObject.text(key: String): String? = (this[key] as? JsonPrimitive)?.contentOrNull

    // Not e.message: the serializer quotes the input in it.
    private fun parse(content: String): JsonObject = try {
        json.parseToJsonElement(content) as JsonObject
    } catch (_: Exception) {
        throw NotUsable("not valid .sswan JSON")
    }

    /** JsonObject keeps fields this client does not know, their order and numbers. */
    private fun mergeSswan(current: String, fetched: String): String {
        val top = parse(current)
        val newTop = parse(fetched)
        val merged = LinkedHashMap<String, JsonElement>(top)
        val local = LinkedHashMap<String, JsonElement>(top["local"] as JsonObject)
        val newLocal = newTop["local"] as JsonObject
        for (key in listOf("p12", "p12-password")) take(local, newLocal, key)
        merged["local"] = JsonObject(local)
        // Embeds the same client certificate a second time.
        if ("macos_signed_profile" in top) take(merged, newTop, "macos_signed_profile")
        return json.encodeToString(JsonElement.serializer(), JsonObject(merged))
    }

    private fun take(into: MutableMap<String, JsonElement>, from: JsonObject, key: String) {
        val value = from[key]
        if (value != null) into[key] = value else into.remove(key)
    }

    private fun blockRange(content: String, tag: String): IntRange? =
        Regex("(?ms)^[ \\t]*<$tag>[ \\t]*\\r?\\n(.*?)^[ \\t]*</$tag>")
            .findAll(content).toList().singleOrNull()?.groups?.get(1)?.range

    private fun pem(text: String, wanted: (String) -> Boolean): Pair<String, ByteArray> {
        for (m in Regex("-----BEGIN ([A-Z0-9 ]+)-----([^-]*)-----END \\1-----").findAll(text)) {
            if (!wanted(m.groupValues[1])) continue
            val body = m.groupValues[2].filterNot { it.isWhitespace() }
            try {
                return m.groupValues[1] to Base64.getDecoder().decode(body)
            } catch (_: IllegalArgumentException) {
                break
            }
        }
        throw NotUsable("PEM block missing or damaged")
    }

    private fun privateKey(type: String, der: ByteArray, publicKey: PublicKey): PrivateKey {
        val pkcs8 = when (type) {
            "PRIVATE KEY" -> der
            // The older formats lack the algorithm; it is the one in the certificate.
            "RSA PRIVATE KEY", "EC PRIVATE KEY" -> derItem(
                0x30, byteArrayOf(2, 1, 0) + algorithmId(publicKey) + derItem(0x04, der),
            )
            else -> throw NotUsable("unsupported private key format")
        }
        return try {
            KeyFactory.getInstance(publicKey.algorithm).generatePrivate(PKCS8EncodedKeySpec(pkcs8))
        } catch (_: Exception) {
            throw NotUsable("private key not readable")
        }
    }

    /** First element of SubjectPublicKeyInfo ::= SEQUENCE { algorithm, key }. */
    private fun algorithmId(key: PublicKey): ByteArray {
        val spki = key.encoded
        val start = headerLength(spki, 0)
        val length = headerLength(spki, start) + contentLength(spki, start)
        return spki.copyOfRange(start, start + length)
    }

    private fun lengthBytes(der: ByteArray, at: Int): Int = (der[at + 1].toInt() and 0xff).let { if (it < 0x80) 0 else it and 0x7f }

    private fun headerLength(der: ByteArray, at: Int): Int = 2 + lengthBytes(der, at)

    private fun contentLength(der: ByteArray, at: Int): Int {
        val n = lengthBytes(der, at)
        if (n == 0) return der[at + 1].toInt()
        return (0 until n).fold(0) { sum, i -> (sum shl 8) or (der[at + 2 + i].toInt() and 0xff) }
    }

    private fun derItem(tag: Int, content: ByteArray): ByteArray {
        val n = content.size
        val length = when {
            n < 0x80 -> byteArrayOf(n.toByte())
            n < 0x100 -> byteArrayOf(0x81.toByte(), n.toByte())
            else -> byteArrayOf(0x82.toByte(), (n shr 8).toByte(), n.toByte())
        }
        return byteArrayOf(tag.toByte()) + length + content
    }

    /** Signs with the key and checks with the certificate. */
    private fun requirePair(cert: X509Certificate, key: PrivateKey) {
        val algorithm = when (cert.publicKey.algorithm) {
            "RSA" -> "SHA256withRSA"
            "EC" -> "SHA256withECDSA"
            else -> "Ed25519"
        }
        val probe = "privycs".toByteArray()
        val fits = try {
            val signature = Signature.getInstance(algorithm).run { initSign(key); update(probe); sign() }
            Signature.getInstance(algorithm).run { initVerify(cert.publicKey); update(probe); verify(signature) }
        } catch (_: Exception) {
            false
        }
        if (!fits) throw NotUsable("certificate and key do not form a pair")
    }

    private const val AUTHORITY_KEY_ID = "2.5.29.35"
}
