import java.io.File
import java.security.KeyFactory
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import java.util.Base64

// Mirrors ManifestVerifier.kt exactly, but with java.util.Base64 in place of
// android.util.Base64 so it can run off-device.
fun verify(pubB64: String, manifest: String, sigB64: String): Boolean = try {
    val spec = X509EncodedKeySpec(Base64.getDecoder().decode(pubB64))
    val key = KeyFactory.getInstance("EC").generatePublic(spec)
    Signature.getInstance("SHA256withECDSA").run {
        initVerify(key)
        update(manifest.toByteArray(Charsets.UTF_8))
        verify(Base64.getDecoder().decode(sigB64))
    }
} catch (e: Exception) {
    false
}

fun main(args: Array<String>) {
    val dir = File(args[0])
    val manifest = File(dir, "manifest.json").readText()
    val sig = File(dir, "signature.b64").readText().trim()
    val pub = File(dir, "pubkey.b64").readText().trim()
    val wrong = File(dir, "wrongkey.b64").readText().trim()

    check(verify(pub, manifest, sig)) { "genuine signature failed to verify" }
    println("PASS Dart-signed manifest verifies with the platform JCA")

    val tampered = manifest.replace("\"patchNumber\":7", "\"patchNumber\":8")
    check(!verify(pub, tampered, sig)) { "tampered manifest verified" }
    println("PASS tampered manifest rejected")

    check(!verify(wrong, manifest, sig)) { "wrong key verified" }
    println("PASS manifest signed by another key rejected")

    check(!verify(pub, manifest, Base64.getEncoder().encodeToString(ByteArray(70)))) {
        "garbage signature verified"
    }
    println("PASS garbage signature rejected")
}
