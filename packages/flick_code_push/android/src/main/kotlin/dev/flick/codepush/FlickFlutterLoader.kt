package dev.flick.codepush

import android.content.Context
import io.flutter.embedding.engine.FlutterJNI
import io.flutter.embedding.engine.loader.FlutterLoader
import java.util.concurrent.ExecutorService

/**
 * A [FlutterLoader] that adds `--aot-shared-library-name=<patched libapp.so>` to
 * the engine's shell arguments.
 *
 * This is the whole trick, and it is a supported one. The engine validates the
 * path before using it — it must resolve inside the app's internal storage and
 * end in `.so` — and then gives it precedence over the snapshot bundled in the
 * APK, keeping the bundled one as a fallback. A path that fails validation, or a
 * file that fails to load, silently falls back to the store build.
 *
 * Both the sync and async initialisation paths funnel through this override.
 *
 * The constructor takes its dependencies explicitly on purpose: `FlutterLoader()`
 * and `FlutterLoader(FlutterJNI)` both call `FlutterInjector.instance()`
 * internally, which permanently marks the injector as read and makes the
 * subsequent `setInstance` throw. Only this two-argument form leaves the
 * injector untouched.
 */
class FlickFlutterLoader(
    flutterJNI: FlutterJNI,
    executorService: ExecutorService
) : FlutterLoader(flutterJNI, executorService) {

    override fun ensureInitializationComplete(
        applicationContext: Context,
        args: Array<String>?
    ) {
        super.ensureInitializationComplete(
            applicationContext,
            FlickCodePush.injectAotArg(applicationContext, args)
        )
    }
}
