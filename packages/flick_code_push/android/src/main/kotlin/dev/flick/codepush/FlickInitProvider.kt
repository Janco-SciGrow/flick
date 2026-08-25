package dev.flick.codepush

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.database.Cursor
import android.net.Uri
import android.util.Log

/**
 * Installs code push before anything else in the process runs.
 *
 * Content providers declared by the app are created after
 * `Application.attachBaseContext` but *before* `Application.onCreate`, which
 * makes this the earliest hook available without forcing every host app to
 * write a custom Application class. Configuration comes from manifest
 * `meta-data`, so integrating the plugin takes no Kotlin at all.
 *
 * Apps that would rather configure in code can skip this by omitting the
 * meta-data and calling [FlickCodePush.install] from `attachBaseContext`.
 */
class FlickInitProvider : ContentProvider() {

    override fun onCreate(): Boolean {
        val ctx = context ?: return false
        val config = readConfig(ctx)
        if (config == null) {
            Log.i(
                FlickCodePush.TAG,
                "no dev.flick.* meta-data found; code push is not configured"
            )
            return true
        }
        FlickCodePush.install(ctx, config)
        return true
    }

    private fun readConfig(context: Context): FlickConfig? {
        val meta = try {
            context.packageManager
                .getApplicationInfo(context.packageName, PackageManager.GET_META_DATA)
                .metaData
        } catch (e: Exception) {
            Log.w(FlickCodePush.TAG, "could not read application meta-data", e)
            null
        } ?: return null

        val appId = meta.getString(KEY_APP_ID) ?: return null
        val serverUrl = meta.getString(KEY_SERVER_URL) ?: return null
        val publicKey = meta.getString(KEY_PUBLIC_KEY) ?: return null

        if (serverUrl.startsWith("http://")) {
            // Not fatal — a plain-HTTP host is normal for a local dev server —
            // but the signature is the only thing protecting users at that point.
            Log.w(
                FlickCodePush.TAG,
                "update server is plain HTTP. Patches are still signature-verified, " +
                    "but use HTTPS in production."
            )
        }

        return FlickConfig(
            appId = appId,
            serverUrl = serverUrl,
            publicKey = publicKey,
            channel = meta.getString(KEY_CHANNEL) ?: "stable",
            autoCheck = meta.getBoolean(KEY_AUTO_CHECK, true),
            maxBootAttempts = meta.getInt(KEY_MAX_BOOT_ATTEMPTS, 2)
        )
    }

    // A provider only exists here for its startup callback; it stores nothing.
    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?
    ): Cursor? = null

    override fun getType(uri: Uri): String? = null

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0

    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?
    ): Int = 0

    private companion object {
        const val KEY_APP_ID = "dev.flick.appId"
        const val KEY_SERVER_URL = "dev.flick.serverUrl"
        const val KEY_PUBLIC_KEY = "dev.flick.publicKey"
        const val KEY_CHANNEL = "dev.flick.channel"
        const val KEY_AUTO_CHECK = "dev.flick.autoCheck"
        const val KEY_MAX_BOOT_ATTEMPTS = "dev.flick.maxBootAttempts"
    }
}
