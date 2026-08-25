package dev.flick.codepush

// Copy of the helper that normally lives in BaseSnapshot.kt, which cannot be
// compiled off-device because it imports android.*.
fun ByteArray.toHex(): String {
    val out = StringBuilder(size * 2)
    for (b in this) {
        val v = b.toInt() and 0xff
        out.append("0123456789abcdef"[v ushr 4])
        out.append("0123456789abcdef"[v and 0x0f])
    }
    return out.toString()
}
