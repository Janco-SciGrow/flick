package dev.flick.codepush

import android.content.Context
import android.os.Build
import android.util.Log
import java.io.File
import java.io.IOException
import java.security.MessageDigest
import java.util.zip.ZipFile

/**
 * Locates and reads the `libapp.so` that shipped inside the installed APK.
 *
 * This is the baseline every delta is applied to, so it has to be byte-identical
 * to what the CLI diffed against on the build machine.
 */
object BaseSnapshot {
    private const val TAG = "Flick"
    private const val LIB_NAME = "libapp.so"

    /**
     * The ABI this install actually runs as.
     *
     * Derived from `nativeLibraryDir` rather than `Build.SUPPORTED_ABIS`, because
     * the package manager may have installed the 32-bit split on a 64-bit device;
     * the directory reflects what was really chosen.
     */
    fun abi(context: Context): String {
        val dirName = File(context.applicationInfo.nativeLibraryDir).name
        val fromDir = when (dirName) {
            "arm64" -> "arm64-v8a"
            "arm" -> "armeabi-v7a"
            "x86_64" -> "x86_64"
            "x86" -> "x86"
            else -> null
        }
        if (fromDir != null) return fromDir
        return Build.SUPPORTED_ABIS.firstOrNull() ?: "arm64-v8a"
    }

    /**
     * Reads the bundled snapshot.
     *
     * With the modern default of `extractNativeLibs=false` there is no file on
     * disk at all — the library is mapped straight out of the (uncompressed) APK
     * entry, so it has to be read back out of the zip. Split APKs mean the entry
     * may live in a config split rather than the base APK.
     */
    @Throws(IOException::class)
    fun read(context: Context): ByteArray {
        val extracted = File(context.applicationInfo.nativeLibraryDir, LIB_NAME)
        if (extracted.isFile) {
            return extracted.readBytes()
        }

        val abi = abi(context)
        val entryName = "lib/$abi/$LIB_NAME"
        val apks = buildList {
            add(context.applicationInfo.sourceDir)
            context.applicationInfo.splitSourceDirs?.let { addAll(it) }
        }

        for (apk in apks) {
            try {
                ZipFile(apk).use { zip ->
                    val entry = zip.getEntry(entryName) ?: return@use
                    zip.getInputStream(entry).use { return it.readBytes() }
                }
            } catch (e: IOException) {
                Log.w(TAG, "could not read $entryName from $apk", e)
            }
        }
        throw IOException("no $entryName in any installed APK (abi=$abi)")
    }

    fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).toHex()
}

fun ByteArray.toHex(): String {
    val out = StringBuilder(size * 2)
    for (b in this) {
        val v = b.toInt() and 0xff
        out.append("0123456789abcdef"[v ushr 4])
        out.append("0123456789abcdef"[v and 0x0f])
    }
    return out.toString()
}
