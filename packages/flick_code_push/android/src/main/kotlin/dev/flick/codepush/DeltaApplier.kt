package dev.flick.codepush

import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.security.DigestOutputStream
import java.security.MessageDigest
import java.util.zip.GZIPInputStream

/**
 * Decoder for the `FLKD` delta format produced by `flick patch`.
 *
 * This is the exact mirror of `createDelta`/`applyDelta` in the Dart
 * `flick_protocol` package. Any change to the format must land in both, or
 * already-shipped apps will fail to decode new patches.
 */
object DeltaApplier {

    private val MAGIC = byteArrayOf(0x46, 0x4c, 0x4b, 0x44) // "FLKD"
    private const val FORMAT_VERSION = 1
    private const val FLAG_LITERALS_GZIPPED = 0x01
    private const val OP_COPY = 0
    private const val OP_LITERAL = 1

    /**
     * Applies [delta] to [base] and writes the result to [out].
     *
     * @return the hex sha256 of the reconstructed file.
     */
    @Throws(IOException::class)
    fun apply(base: ByteArray, delta: ByteArray, out: File): String {
        val r = Reader(delta)

        for (i in 0 until 4) {
            if (r.u8() != (MAGIC[i].toInt() and 0xff)) throw IOException("not a Flick delta")
        }
        val version = r.u8()
        if (version != FORMAT_VERSION) throw IOException("unsupported delta version $version")
        val flags = r.u8()
        r.varint() // blockSize, not needed to apply
        val targetSize = r.varintInt()
        val baseDigest = r.bytes(32)
        val targetDigest = r.bytes(32)

        val actualBase = MessageDigest.getInstance("SHA-256").digest(base)
        if (!actualBase.contentEquals(baseDigest)) {
            throw IOException("delta does not apply to this base snapshot")
        }

        val opCount = r.varintInt()
        val kinds = IntArray(opCount)
        val lengths = IntArray(opCount)
        val offsets = IntArray(opCount)
        for (n in 0 until opCount) {
            val tag = r.varint()
            kinds[n] = (tag and 1L).toInt()
            lengths[n] = (tag ushr 1).toInt()
            if (kinds[n] == OP_COPY) offsets[n] = r.varintInt()
        }

        val wireLiteralLen = r.varintInt()
        val wireLiterals = r.bytes(wireLiteralLen)
        val literals = if (flags and FLAG_LITERALS_GZIPPED != 0) {
            GZIPInputStream(ByteArrayInputStream(wireLiterals)).use { it.readBytes() }
        } else {
            wireLiterals
        }

        val digest = MessageDigest.getInstance("SHA-256")
        var written = 0L
        var literalPos = 0

        out.parentFile?.mkdirs()
        DigestOutputStream(out.outputStream().buffered(1 shl 16), digest).use { sink ->
            for (n in 0 until opCount) {
                val len = lengths[n]
                if (written + len > targetSize) throw IOException("delta overruns target size")
                if (kinds[n] == OP_COPY) {
                    val off = offsets[n]
                    if (off < 0 || off + len > base.size) throw IOException("copy reads past base")
                    sink.write(base, off, len)
                } else {
                    if (literalPos + len > literals.size) throw IOException("literal blob exhausted")
                    sink.write(literals, literalPos, len)
                    literalPos += len
                }
                written += len
            }
        }
        if (written != targetSize.toLong()) throw IOException("delta produced wrong length")

        val result = digest.digest()
        if (!result.contentEquals(targetDigest)) {
            throw IOException("delta result digest mismatch")
        }
        return result.toHex()
    }

    /** Inflates a whole-snapshot artifact and returns its hex sha256. */
    @Throws(IOException::class)
    fun inflateFull(gzipped: ByteArray, out: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        out.parentFile?.mkdirs()
        DigestOutputStream(out.outputStream().buffered(1 shl 16), digest).use { sink ->
            GZIPInputStream(ByteArrayInputStream(gzipped)).use { it.copyTo(sink) }
        }
        return digest.digest().toHex()
    }

    private class Reader(private val data: ByteArray) {
        private var pos = 0

        fun u8(): Int {
            if (pos >= data.size) throw IOException("unexpected end of delta")
            return data[pos++].toInt() and 0xff
        }

        fun bytes(n: Int): ByteArray {
            if (n < 0 || pos + n > data.size) throw IOException("unexpected end of delta")
            val out = data.copyOfRange(pos, pos + n)
            pos += n
            return out
        }

        fun varint(): Long {
            var result = 0L
            var shift = 0
            while (true) {
                val b = u8()
                result = result or ((b and 0x7f).toLong() shl shift)
                if (b and 0x80 == 0) return result
                shift += 7
                if (shift > 63) throw IOException("varint overflows 64 bits")
            }
        }

        fun varintInt(): Int {
            val v = varint()
            if (v < 0 || v > Int.MAX_VALUE) throw IOException("value $v out of range")
            return v.toInt()
        }
    }
}
