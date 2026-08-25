package dev.flick.codepush

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterJNI
import io.flutter.embedding.engine.renderer.FlutterUiDisplayListener

/**
 * Supplies the engine's [FlutterJNI] instances and attaches a first-frame
 * listener to each one.
 *
 * This is what makes patch health automatic. The engine calls
 * `onFlutterUiDisplayed()` when Flutter has actually painted pixels to the
 * surface — a stronger signal than a Dart post-frame callback, because it
 * cannot be reached by an app that threw during startup, failed to build its
 * widget tree, or never got a surface at all.
 *
 * Every `FlutterEngine` asks the injected factory for its JNI instance, and
 * [FlickCodePush.install] injects this one, so no app code is involved.
 */
internal class FlickJniFactory : FlutterJNI.Factory() {

    override fun provideFlutterJNI(): FlutterJNI {
        val jni = super.provideFlutterJNI()
        onMainThread { jni.addIsDisplayingFlutterUiListener(FirstFrameListener()) }
        return jni
    }

    /**
     * `addIsDisplayingFlutterUiListener` is annotated `@UiThread` and asserts it.
     * Engine construction is normally on the main thread already, but posting
     * when it is not keeps a background-created engine from crashing the app.
     */
    private fun onMainThread(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            Handler(Looper.getMainLooper()).post(block)
        }
    }

    private class FirstFrameListener : FlutterUiDisplayListener {
        override fun onFlutterUiDisplayed() {
            // Idempotent: a no-op once the running patch is already confirmed,
            // and it only ever confirms the patch this process actually booted.
            FlickCodePush.markBootSuccessful()
        }

        override fun onFlutterUiNoLongerDisplayed() = Unit
    }
}
