package dev.flick.codepush

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class FlickCodePushPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {

    private lateinit var channel: MethodChannel
    private val main = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "dev.flick/code_push")
        channel.setMethodCallHandler(this)

        // The app is really starting, so this is the moment to look for a patch.
        FlickCodePush.autoCheckIfEnabled()
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isEnabled" -> result.success(FlickCodePush.isInstalled)

            "currentPatchNumber" -> result.success(FlickCodePush.currentPatchNumber())

            "markBootSuccessful" -> {
                FlickCodePush.markBootSuccessful()
                result.success(null)
            }

            "checkForUpdate" -> FlickCodePush.checkForUpdate { update ->
                // The updater runs on its own thread; MethodChannel replies must
                // come back on the platform thread.
                main.post {
                    result.success(
                        when (update) {
                            is UpdateResult.Disabled ->
                                mapOf("status" to "disabled")
                            is UpdateResult.UpToDate ->
                                mapOf("status" to "upToDate")
                            is UpdateResult.Installed ->
                                mapOf("status" to "installed", "patchNumber" to update.patchNumber)
                            is UpdateResult.Failed ->
                                mapOf("status" to "failed", "reason" to update.reason)
                        }
                    )
                }
            }

            else -> result.notImplemented()
        }
    }
}
