package dev.flick.codepush

import android.util.Base64
import java.security.KeyFactory
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import org.json.JSONObject

data class PatchManifest(
    val appId: String,
    val arch: String,
    val releaseVersion: String,
    val patchNumber: Int,
    val artifactType: String,
    val artifactSize: Long,
    val artifactSha256: String,
    val baseSha256: String,
    val resultSha256: String,
    val engineRevision: String
) {
    val isDelta: Boolean get() = artifactType == "delta"

    companion object {
        fun parse(json: String): PatchManifest {
            val o = JSONObject(json)
            return PatchManifest(
                appId = o.getString("appId"),
                arch = o.getString("arch"),
                releaseVersion = o.getString("releaseVersion"),
                patchNumber = o.getInt("patchNumber"),
                artifactType = o.getString("artifactType"),
                artifactSize = o.getLong("artifactSize"),
                artifactSha256 = o.getString("artifactSha256"),
                baseSha256 = o.getString("baseSha256"),
                resultSha256 = o.getString("resultSha256"),
                engineRevision = o.optString("engineRevision", "")
            )
        }
    }
}

/**
 * Verifies the detached signature over the raw manifest bytes.
 *
 * ECDSA P-256 / SHA-256 is used precisely because it needs nothing but the
 * platform JCA — no crypto library is bundled into the app. The manifest is
 * verified as the exact bytes the server sent, so no canonical-JSON agreement
 * between signer and verifier is required.
 */
object ManifestVerifier {

    fun verify(publicKeySpkiBase64: String, manifestJson: String, signatureBase64: String): Boolean {
        return try {
            val keySpec = X509EncodedKeySpec(Base64.decode(publicKeySpkiBase64, Base64.DEFAULT))
            val publicKey = KeyFactory.getInstance("EC").generatePublic(keySpec)
            Signature.getInstance("SHA256withECDSA").run {
                initVerify(publicKey)
                update(manifestJson.toByteArray(Charsets.UTF_8))
                verify(Base64.decode(signatureBase64, Base64.DEFAULT))
            }
        } catch (e: Exception) {
            // A malformed key, malformed signature and a forged signature are all
            // the same outcome here: do not install.
            false
        }
    }
}
