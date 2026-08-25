package dev.flick.codepush

import android.content.Context
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import org.json.JSONObject

/**
 * Owns the on-disk patch state and performs the check/download/apply cycle.
 *
 * Two threads touch this: the main thread calls [selectSnapshotForBoot] while
 * the engine is still starting, and the updater thread does everything else.
 * All public methods are synchronised on the instance.
 */
internal class FlickManager(
    private val context: Context,
    private val config: FlickConfig
) {
    private val dir = File(context.filesDir, "flick")
    private val patches = File(dir, "patches")
    private var cached: FlickState? = null

    /**
     * A patch that just exhausted its boot attempts. Reported on the next
     * successful launch, because the launch that actually failed never got far
     * enough to report anything.
     */
    @Volatile
    private var pendingFailureReport: Int? = null

    /**
     * The patch this process actually booted from, or 0 for the bundled snapshot.
     *
     * Recorded at boot and compared before confirming health. Without it,
     * [markBootSuccessful] would confirm whatever happens to be current when the
     * first frame renders — and since an update check can stage a new patch
     * during that same session, a patch that has never executed a single
     * instruction could be marked good. That would silently disable crash
     * rollback for exactly the patch that needs it.
     */
    @Volatile
    private var bootedPatchNumber: Int = 0

    private fun state(): FlickState {
        cached?.let { return it }
        dir.mkdirs()
        return FlickState.load(context, dir).also { cached = it }
    }

    private fun patchFile(number: Int) = File(File(patches, number.toString()), "libapp.so")

    @Synchronized
    fun currentPatchNumber(): Int = state().current?.number ?: 0

    /**
     * Picks the snapshot this launch should run, and consumes one boot attempt if
     * the current patch is still on probation.
     *
     * Returns null to mean "use the snapshot bundled in the APK", which is also
     * what happens automatically if the returned path is ever rejected by the
     * engine's own validation.
     */
    @Synchronized
    fun selectSnapshotForBoot(): String? {
        val s = state()
        bootedPatchNumber = 0
        while (true) {
            val cur = s.current ?: return null

            if (!patchFile(cur.number).isFile) {
                rollback(s, cur, "patch ${cur.number} is missing from disk")
                continue
            }
            if (cur.trying && cur.bootAttempts >= config.maxBootAttempts) {
                rollback(s, cur, "patch ${cur.number} failed to boot")
                continue
            }

            // Deliberately does NOT consume a probation attempt. The snapshot has
            // to be chosen before anyone knows whether this process will show a
            // UI, and a process woken headlessly (a broadcast, a background
            // service, a content provider query) can never render a frame and so
            // could never confirm. Counting those would roll back a healthy patch
            // on an app that gets woken in the background twice. See [noteUiLaunch].
            bootedPatchNumber = cur.number
            return patchFile(cur.number).absolutePath
        }
    }

    /**
     * Records that a launch which can actually render has begun.
     *
     * Called when the engine attaches to an Activity — before Dart starts, so the
     * count is already durable if the patch crashes immediately. Writes
     * synchronously for that reason: a background write could lose the race with
     * the very crash it exists to detect.
     */
    @Synchronized
    fun noteUiLaunch() {
        val s = state()
        val cur = s.current ?: return
        if (cur.number != bootedPatchNumber) return
        if (!cur.trying) return

        val attempts = cur.bootAttempts + 1
        s.current = cur.copy(bootAttempts = attempts)
        s.save()
        Log.i(
            TAG,
            "patch ${cur.number} on probation: UI launch $attempts of " +
                "${config.maxBootAttempts}"
        )
    }

    private fun rollback(s: FlickState, cur: InstalledPatch, reason: String) {
        Log.w(TAG, "rolling back: $reason")
        s.badPatches.add(cur.number)
        pendingFailureReport = cur.number
        File(patches, cur.number.toString()).deleteRecursively()
        s.current = s.previousGood
        s.previousGood = null
        s.save()
    }

    @Synchronized
    fun markBootSuccessful() {
        val s = state()
        val cur = s.current ?: return

        // Only ever confirm the patch that actually ran. If an update check
        // staged a newer one during this session, that one has not executed yet
        // and must earn its own confirmation on the next cold start.
        if (cur.number != bootedPatchNumber) {
            Log.i(
                TAG,
                "first frame rendered under patch $bootedPatchNumber, but patch " +
                    "${cur.number} is now staged; leaving it on probation"
            )
            return
        }
        if (!cur.trying) return
        s.current = cur.copy(trying = false, bootAttempts = 0)
        s.save()
        Log.i(TAG, "patch ${cur.number} confirmed good")
        reportEvent("bootSucceeded", cur.number, s.releaseVersion)
    }

    @Synchronized
    fun checkAndInstall(): UpdateResult {
        val s = state()

        if (s.releaseVersion.isEmpty()) {
            s.releaseVersion = FlickState.releaseVersion(context)
            s.save()
        }

        pendingFailureReport?.let {
            reportEvent("bootFailed", it, s.releaseVersion)
            pendingFailureReport = null
        }

        // Hashing the baseline costs ~20 MB of I/O, so do it once per install and
        // remember it; the fingerprint check already invalidates it on upgrade.
        if (s.baseSha256.isEmpty()) {
            s.baseSha256 = BaseSnapshot.sha256(BaseSnapshot.read(context))
            s.save()
        }

        val arch = BaseSnapshot.abi(context)
        val request = JSONObject()
            .put("appId", config.appId)
            .put("arch", arch)
            .put("releaseVersion", s.releaseVersion)
            .put("currentPatchNumber", s.current?.number ?: 0)
            .put("channel", config.channel)
            .put("deviceId", s.deviceId)
            .put("baseSha256", s.baseSha256)
            .put("engineRevision", "")

        val response = postJson("${config.serverUrl.trimEnd('/')}/v1/check", request)
            ?: return UpdateResult.Failed("no response from update server")

        if (!response.optBoolean("patchAvailable", false)) {
            return UpdateResult.UpToDate
        }

        val manifestJson = response.optString("manifest", "")
        val signature = response.optString("signature", "")
        val artifactUrl = response.optString("artifactUrl", "")
        if (manifestJson.isEmpty() || signature.isEmpty() || artifactUrl.isEmpty()) {
            return UpdateResult.Failed("incomplete patch response")
        }

        // Everything below this line treats the server as untrusted.
        if (!ManifestVerifier.verify(config.publicKey, manifestJson, signature)) {
            Log.e(TAG, "manifest signature did not verify; refusing the patch")
            return UpdateResult.Failed("bad signature")
        }

        val manifest = PatchManifest.parse(manifestJson)
        val rejection = validate(manifest, s, arch)
        if (rejection != null) {
            Log.e(TAG, "rejecting patch ${manifest.patchNumber}: $rejection")
            return UpdateResult.Failed(rejection)
        }

        val artifact = download(artifactUrl, manifest.artifactSize)
            ?: run {
                reportEvent("downloadFailed", manifest.patchNumber, s.releaseVersion)
                return UpdateResult.Failed("download failed")
            }

        if (sha256Hex(artifact) != manifest.artifactSha256) {
            reportEvent("downloadFailed", manifest.patchNumber, s.releaseVersion)
            return UpdateResult.Failed("artifact digest mismatch")
        }

        val staging = File(dir, "staging.so")
        staging.delete()
        val resultHash = try {
            if (manifest.isDelta) {
                DeltaApplier.apply(BaseSnapshot.read(context), artifact, staging)
            } else {
                DeltaApplier.inflateFull(artifact, staging)
            }
        } catch (e: Exception) {
            staging.delete()
            Log.e(TAG, "failed to apply patch ${manifest.patchNumber}", e)
            reportEvent("applyFailed", manifest.patchNumber, s.releaseVersion)
            return UpdateResult.Failed("apply failed: ${e.message}")
        }

        if (resultHash != manifest.resultSha256) {
            staging.delete()
            reportEvent("applyFailed", manifest.patchNumber, s.releaseVersion)
            return UpdateResult.Failed("result digest mismatch")
        }

        val target = patchFile(manifest.patchNumber)
        target.parentFile?.mkdirs()
        target.delete()
        if (!staging.renameTo(target)) {
            staging.copyTo(target, overwrite = true)
            staging.delete()
        }

        val previous = s.current
        s.previousGood = if (previous != null && !previous.trying) previous else s.previousGood
        s.current = InstalledPatch(
            number = manifest.patchNumber,
            resultSha256 = manifest.resultSha256,
            trying = true,
            bootAttempts = 0
        )
        s.save()
        prune(s)

        Log.i(TAG, "installed patch ${manifest.patchNumber}; active on next cold start")
        reportEvent("installed", manifest.patchNumber, s.releaseVersion)
        return UpdateResult.Installed(manifest.patchNumber)
    }

    /**
     * Rejects anything that does not match this exact device and install.
     *
     * The baseline digest is the important one: it proves the patch was diffed
     * against the very snapshot in this APK, which in turn guarantees the Dart
     * VM that loads it is the one it was compiled for.
     */
    private fun validate(m: PatchManifest, s: FlickState, arch: String): String? = when {
        m.appId != config.appId -> "manifest is for ${m.appId}"
        m.arch != arch -> "manifest is for ${m.arch}, this install is $arch"
        m.releaseVersion != s.releaseVersion ->
            "manifest targets ${m.releaseVersion}, installed build is ${s.releaseVersion}"
        m.patchNumber in s.badPatches -> "patch ${m.patchNumber} already failed on this device"
        m.patchNumber <= (s.current?.number ?: 0) -> "patch ${m.patchNumber} is not newer"
        m.baseSha256 != s.baseSha256 -> "patch was built against a different baseline"
        else -> null
    }

    /** Keeps only the active and fallback patches on disk. */
    private fun prune(s: FlickState) {
        val keep = setOfNotNull(s.current?.number, s.previousGood?.number)
        patches.listFiles()?.forEach { child ->
            val n = child.name.toIntOrNull()
            if (n != null && n !in keep) child.deleteRecursively()
        }
    }

    // --- network ---

    private fun postJson(url: String, body: JSONObject): JSONObject? {
        return try {
            val conn = (URL(url).openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = 10_000
                readTimeout = 15_000
                doOutput = true
                setRequestProperty("Content-Type", "application/json; charset=utf-8")
                setRequestProperty("Accept", "application/json")
            }
            conn.outputStream.use { it.write(body.toString().toByteArray(Charsets.UTF_8)) }
            val code = conn.responseCode
            val text = (if (code in 200..299) conn.inputStream else conn.errorStream)
                ?.use { it.readBytes().toString(Charsets.UTF_8) } ?: ""
            conn.disconnect()
            if (code !in 200..299) {
                Log.w(TAG, "check failed: HTTP $code $text")
                null
            } else {
                JSONObject(text)
            }
        } catch (e: Exception) {
            Log.w(TAG, "check request failed", e)
            null
        }
    }

    /** Downloads at most [expectedSize] bytes; a server that sends more is lying. */
    private fun download(url: String, expectedSize: Long): ByteArray? {
        if (expectedSize <= 0 || expectedSize > MAX_ARTIFACT_BYTES) {
            Log.w(TAG, "refusing artifact of size $expectedSize")
            return null
        }
        return try {
            val conn = (URL(url).openConnection() as HttpURLConnection).apply {
                connectTimeout = 10_000
                readTimeout = 60_000
            }
            if (conn.responseCode !in 200..299) {
                Log.w(TAG, "artifact download failed: HTTP ${conn.responseCode}")
                conn.disconnect()
                return null
            }
            val out = ByteArrayOutputStream(expectedSize.toInt())
            conn.inputStream.use { input ->
                val buf = ByteArray(64 * 1024)
                var total = 0L
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    total += n
                    if (total > expectedSize) throw IOException("artifact larger than advertised")
                    out.write(buf, 0, n)
                }
                if (total != expectedSize) throw IOException("artifact truncated")
            }
            conn.disconnect()
            out.toByteArray()
        } catch (e: Exception) {
            Log.w(TAG, "artifact download failed", e)
            null
        }
    }

    private fun reportEvent(event: String, patchNumber: Int, releaseVersion: String) {
        if (patchNumber <= 0) return
        val body = JSONObject()
            .put("appId", config.appId)
            .put("releaseVersion", releaseVersion)
            .put("patchNumber", patchNumber)
            .put("arch", BaseSnapshot.abi(context))
            .put("event", event)
        // Fire and forget: telemetry must never affect whether the app works.
        postJson("${config.serverUrl.trimEnd('/')}/v1/events", body)
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).toHex()

    companion object {
        private const val TAG = FlickCodePush.TAG
        private const val MAX_ARTIFACT_BYTES = 200L * 1024 * 1024
    }
}
