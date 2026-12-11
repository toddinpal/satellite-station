package net.satellitestation.satellite_station

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal class PairingStore(context: Context) {
    private val preferences = context.getSharedPreferences("station_pairing", Context.MODE_PRIVATE)
    private val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private val alias = "birddial_station_pairing"

    fun read(): String? {
        val stored = preferences.getString("pairing", null) ?: return null
        val key = keyStore.getKey(alias, null) as? SecretKey ?: return null
        val data = Base64.decode(stored, Base64.NO_WRAP)
        require(data.size > 12)
        return Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, data, 0, 12))
            doFinal(data, 12, data.size - 12).toString(Charsets.UTF_8)
        }
    }

    fun save(value: String) {
        require(value.length in 1..1000)
        val key = keyStore.getKey(alias, null) as? SecretKey
            ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
                init(KeyGenParameterSpec.Builder(
                    alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
                ).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .build())
                generateKey()
            }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        check(cipher.iv.size == 12)
        val encoded = Base64.encodeToString(
            cipher.iv + cipher.doFinal(value.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP
        )
        check(preferences.edit().putString("pairing", encoded).commit())
    }

    fun clear() {
        check(preferences.edit().remove("pairing").commit())
        keyStore.deleteEntry(alias)
    }
}
