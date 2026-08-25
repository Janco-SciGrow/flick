package dev.flick.codepush

import android.content.Context
import android.content.pm.PackageInfo

import android.os.Build
import android.util.Log
import java.io.File
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/**
 * A patch that has been downloaded, verified and written to internal storage.
 *
 * [trying] is the crash-rollback flag: a patch stays "trying" until the Dart
 * side reports that the app reached its first frame.
 */
data class InstalledPatch(
    val number: Int,
    val resultSha256: String,
    val trying: Boolean,
    val bootAttempts: Int
) {
    fun toJson(): JSONObject = JSONObject()
        .put("number", number)
        .put("resultSha256", resultSha256)
        .put("trying", trying)
        .put("bootAttempts", bootAttempts)

    companion object {
        fun fromJson(o: JSONObject) = InstalledPatch(
            number = o.getInt("number"),
            resultSha256 = o.getString("resultSha256"),
            trying = o.optBoolean("trying", true),
            bootAttempts = o.optInt("bootAttempts", 0)
        )
    }
}

/**
 * Durable updater state, stored next to the patches it describes.
 *
 * Everything here is scoped by [installFingerprint]. When the user installs a new
 * build from the store that fingerprint changes, and every patch is discarded —
 * a snapshot built against the old baseline would not just misbehave, it would
 * fail to load.
 */
class FlickState private constructor(
    private val file: File,
    var installFingerprint: String,
    var deviceId: String,
    var releaseVersion: String,
    var baseSha256: String,
    var current: InstalledPatch?,
    var previousGood: InstalledPatch?,
    val badPatches: MutableSet<Int>
) {

    fun save() {
        val json = JSONObject()
            .put("installFingerprint", installFingerprint)
            .put("deviceId", deviceId)
            .put("releaseVersion", releaseVersion)
            .put("baseSha256", baseSha256)
            .put("current", current?.toJson() ?: JSONObject.NULL)
            .put("previousGood", previousGood?.toJson() ?: JSONObject.NULL)
            .put("badPatches", JSONArray(badPatches.toList()))

        // Temp file + rename: a process death midway through must never leave a
        // half-written state file, because that would strand the updater.
        val tmp = File(file.parentFile, "${file.name}.tmp")
        tmp.writeText(json.toString())
        if (!tmp.renameTo(file)) {
            tmp.copyTo(file, overwrite = true)
            tmp.delete()
        }
    }

    companion object {
        private const val TAG = "Flick"

        fun load(context: Context, dir: File): FlickState {
            val file = File(dir, "state.json")
            val fingerprint = installFingerprint(context)

            val state = try {
                if (file.exists()) parse(file, fingerprint) else null
            } catch (e: Exception) {
                Log.w(TAG, "state.json unreadable, starting clean", e)
                null
            } ?: FlickState(
                file = file,
                installFingerprint = fingerprint,
                deviceId = UUID.randomUUID().toString(),
                releaseVersion = "",
                baseSha256 = "",
                current = null,
                previousGood = null,
                badPatches = mutableSetOf()
            )

            if (state.installFingerprint != fingerprint) {
                Log.i(TAG, "app was updated through the store; discarding all patches")
                state.installFingerprint = fingerprint
                state.current = null
                state.previousGood = null
                state.baseSha256 = ""
                state.badPatches.clear()
                File(dir, "patches").deleteRecursively()
                state.save()
            }
            return state
        }

        private fun parse(file: File, fingerprint: String): FlickState {
            val o = JSONObject(file.readText())
            val bad = mutableSetOf<Int>()
            val arr = o.optJSONArray("badPatches")
            if (arr != null) for (i in 0 until arr.length()) bad.add(arr.getInt(i))
            return FlickState(
                file = file,
                installFingerprint = o.optString("installFingerprint", fingerprint),
                deviceId = o.optString("deviceId", UUID.randomUUID().toString()),
                releaseVersion = o.optString("releaseVersion", ""),
                baseSha256 = o.optString("baseSha256", ""),
                current = o.optJSONObject("current")?.let { InstalledPatch.fromJson(it) },
                previousGood = o.optJSONObject("previousGood")?.let { InstalledPatch.fromJson(it) },
                badPatches = bad
            )
        }

        /**
         * Identifies the exact installed store build. versionCode alone is not
         * enough — a sideloaded rebuild keeps the version but replaces the
         * snapshot, so the install timestamp is mixed in.
         */
        fun installFingerprint(context: Context): String {
            val pi = packageInfo(context)
            val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                pi.longVersionCode
            } else {
                @Suppress("DEPRECATION")
                pi.versionCode.toLong()
            }
            return "$code:${pi.lastUpdateTime}"
        }

        /** `versionName+versionCode`, matching what the CLI reads from pubspec. */
        fun releaseVersion(context: Context): String {
            val pi = packageInfo(context)
            val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                pi.longVersionCode
            } else {
                @Suppress("DEPRECATION")
                pi.versionCode.toLong()
            }
            return "${pi.versionName}+$code"
        }

        private fun packageInfo(context: Context): PackageInfo =
            context.packageManager.getPackageInfo(context.packageName, 0)
                ?: throw IllegalStateException("cannot read own package info")
    }
}
