package dev.flick.codepush

import java.io.File
import java.security.MessageDigest

fun main(args: Array<String>) {
    val dir = File(args[0])
    val base = File(dir, "base.bin").readBytes()
    val target = File(dir, "target.bin").readBytes()
    val delta = File(dir, "delta.bin").readBytes()
    val fullGz = File(dir, "full.gz").readBytes()
    val expected = MessageDigest.getInstance("SHA-256").digest(target).toHex()

    val outDelta = File(dir, "out-delta.bin")
    val gotDelta = DeltaApplier.apply(base, delta, outDelta)
    check(gotDelta == expected) { "delta digest $gotDelta != $expected" }
    check(outDelta.readBytes().contentEquals(target)) { "delta bytes differ" }
    println("PASS delta   -> $gotDelta")

    val outFull = File(dir, "out-full.bin")
    val gotFull = DeltaApplier.inflateFull(fullGz, outFull)
    check(gotFull == expected) { "full digest $gotFull != $expected" }
    check(outFull.readBytes().contentEquals(target)) { "full bytes differ" }
    println("PASS full    -> $gotFull")

    // A delta must refuse to apply to the wrong base.
    val wrongBase = base.copyOf().also { it[0] = (it[0] + 1).toByte() }
    val rejected = try {
        DeltaApplier.apply(wrongBase, delta, File(dir, "out-bad.bin")); false
    } catch (e: Exception) { true }
    check(rejected) { "wrong base was accepted" }
    println("PASS rejects wrong base")

    // A corrupted delta must not silently produce a bad snapshot.
    val corrupt = delta.copyOf().also { it[it.size - 5] = (it[it.size - 5].toInt() xor 0xff).toByte() }
    val caught = try {
        DeltaApplier.apply(base, corrupt, File(dir, "out-corrupt.bin")); false
    } catch (e: Exception) { true }
    check(caught) { "corrupt delta was accepted" }
    println("PASS rejects corrupt delta")
}
