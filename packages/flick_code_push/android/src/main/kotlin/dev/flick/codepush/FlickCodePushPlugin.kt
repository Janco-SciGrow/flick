package dev.flick.codepush

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class FlickCodePushPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {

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

    // --- ActivityAware ---
    //
    // Attaching to an Activity is the earliest reliable signal that this launch
    // can actually render, which is what makes it the right moment to consume a
    // probation attempt. It fires before Dart runs, so the count is durable even
    // if the patch crashes instantly; and a process woken headlessly — a
    // broadcast, a background service — never gets here, so it never burns an
    // attempt it could not possibly have confirmed.
    //
    // Ordering is safe either way: the engine attaches to the Activity before
    // plugins are registered, and FlutterEngineConnectionRegistry.add() replays
    // onAttachedToActivity to any ActivityAware plugin registered afterwards.

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        FlickCodePush.noteUiLaunch()
    }

    // Only the first attach of a process matters, and noteUiLaunch() latches, so
    // configuration changes and re-attaches are deliberately no-ops.
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = Unit

    override fun onDetachedFromActivityForConfigChanges() = Unit

    override fun onDetachedFromActivity() = Unit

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
