package com.privycs.vpn.backup

import com.privycs.vpn.data.models.AppSettings
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * Reads backups of the desktop app (`desktop/backup.go`). They use other field
 * names in the envelope, 600k PBKDF2 rounds and a payload that differs from
 * [CloudBackupManager.BackupPayload] in a few places.
 */
internal object DesktopBackup {
    // Keeps a crafted file from blocking the app for minutes.
    private const val MAX_ROUNDS = 5_000_000

    fun isDesktop(envelope: JsonObject): Boolean =
        "nonce" in envelope && "ciphertext" in envelope && "kdf" in envelope

    /** Version of the envelope, for the same "too new" check as our own files. */
    fun version(envelope: JsonObject): Int =
        envelope["version"]?.jsonPrimitive?.intOrNull ?: 0

    /** Throws [IllegalArgumentException] for a wrong password or an unknown cipher. */
    fun decrypt(envelope: JsonObject, password: String): String {
        fun field(name: String) = envelope[name]?.jsonPrimitive?.contentOrNull.orEmpty()
        val kdf = field("kdf").split("/")
        val rounds = kdf.getOrNull(1)?.toIntOrNull() ?: 0
        require(kdf.size == 2 && kdf[0] == "pbkdf2-sha256" && rounds in 1..MAX_ROUNDS &&
            field("cipher") == "aes-256-gcm") { "This backup uses an unknown encryption." }
        val decoder = Base64.getDecoder()
        val key = SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256")
            .generateSecret(PBEKeySpec(password.toCharArray(), decoder.decode(field("salt")), rounds, 256))
            .encoded
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"),
            GCMParameterSpec(128, decoder.decode(field("nonce"))))
        val plain = try {
            cipher.doFinal(decoder.decode(field("ciphertext")))
        } catch (e: Exception) {
            throw IllegalArgumentException("Decryption failed. Wrong password or corrupted backup.", e)
        }
        return String(plain, Charsets.UTF_8)
    }

    /**
     * Brings the payload into our shape. Go writes empty lists as null, an unset
     * time as year 1 and can leave `active_protocol` empty; pool members carry a
     * config without an id. Settings are laid over [current], so options the
     * desktop does not have keep their value.
     */
    fun normalize(json: Json, plaintext: String, current: AppSettings): String {
        val root = dropNulls(json.parseToJsonElement(plaintext)).jsonObject.toMutableMap()
        root.remove("network_rules")?.let { root["networkRules"] = it }
        root["connections"] = (root["connections"] as? JsonObject).orEmptyObject()
            .mapList("connections") { conn ->
                val protocols = (conn["protocols"] as? JsonArray).orEmpty()
                val out = conn.toMutableMap()
                if (conn.text("active_protocol").isEmpty()) {
                    out["active_protocol"] = protocols.firstOrNull()?.jsonObject?.get("protocol")
                        ?: JsonPrimitive("wireguard")
                }
                if (conn.text("last_connected").startsWith("0001-")) out.remove("last_connected")
                JsonObject(out)
            }
        (root["pools"] as? JsonObject)?.let { file ->
            root["pools"] = file.mapList("pools") { pool ->
                pool.mapList("members") { member ->
                    val config = member["config"] as? JsonObject
                    if (config == null || config.text("id").isNotEmpty()) member
                    else JsonObject(member + ("config" to
                        JsonObject(config + ("id" to JsonPrimitive(member.text("id"))))))
                }
            }
        }
        val desktop = (root["settings"] as? JsonObject).orEmptyObject()
        // Same name, different feature: the desktop's kill switch stays there.
        val taken = desktop.filterKeys { it != "kill_switch_enabled" }
            .filterNot { (k, v) -> k in setOf("theme", "active_protocol") && (v as? JsonPrimitive)?.content == "" }
        // Left out by the desktop when off, while our default is on.
        val rulesOff = mapOf("network_rules_enabled" to JsonPrimitive(false))
        root["settings"] = JsonObject(
            json.encodeToJsonElement(AppSettings.serializer(), current).jsonObject + rulesOff + taken)
        return JsonObject(root).toString()
    }

    private fun dropNulls(e: JsonElement): JsonElement = when (e) {
        is JsonObject -> JsonObject(e.filterValues { it !is JsonNull }.mapValues { dropNulls(it.value) })
        is JsonArray -> JsonArray(e.filter { it !is JsonNull }.map(::dropNulls))
        else -> e
    }

    private fun JsonObject?.orEmptyObject() = this ?: JsonObject(emptyMap())
    private fun JsonObject.text(key: String) = (this[key] as? JsonPrimitive)?.contentOrNull.orEmpty()
    private fun JsonObject.mapList(key: String, change: (JsonObject) -> JsonObject): JsonObject {
        val list = this[key] ?: return this
        return JsonObject(this + (key to JsonArray(list.jsonArray.map { change(it.jsonObject) })))
    }
}
