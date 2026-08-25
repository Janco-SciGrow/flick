package dev.flick.codepush

import android.content.Context
import android.util.Log
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterJNI
import java.util.concurrent.Executors
import java.util.concurrent.ThreadFactory
import java.util.concurrent.atomic.AtomicBoolean

data class FlickConfig(
    val appId: String,
    val serverUrl: String,

    /** Base64 SPKI public key printed by `flick keygen`. */
    val publicKey: String,
    val channel: String = "stable",

    /** Check for a patch automatically shortly after launch. */
    val autoCheck: Boolean = true,

    /**
     * How many launches that could render a frame a freshly installed patch may
     * consume before it is considered to be crashing the app and rolled back. 2
     * gives one retry for a launch interrupted by something unrelated (low
     * memory, the user backing out).
     *
     * Launches that never attach to an Activity — a broadcast, a background
     * service — do not count, because they can never render and so could never
     * confirm.
     */
    val maxBootAttempts: Int = 2
)

/**
 * Entry point for self-hosted code push.
 *
 * Normally you never call this directly: [FlickInitProvider] reads the
 * `dev.flick.*` manifest meta-data and installs before `Application.onCreate`.
 * Call [install] yourself only if you want to configure in code, and then only
 * from `attachBaseContext`/`onCreate` — the patched snapshot has to be chosen
 * before the engine initialises, and the only supported way to do that is a
 * shell argument passed at load time.
 */
object FlickCodePush {
    internal const val TAG = "Flick"

    @Volatile
    private var config: FlickConfig? = null

    @Volatile
    private var manager: FlickManager? = null

    private val executor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "flick-updater").apply { isDaemon = true; priority = Thread.MIN_PRIORITY }
    }

    val isInstalled: Boolean get() = config != null

    fun install(context: Context, config: FlickConfig) {
        if (this.config != null) return
        this.config = config
        this.manager = FlickManager(context.applicationContext, config)

        try {
            // Every dependency is supplied explicitly, mirroring what
            // FlutterInjector.Builder.fillDefaults() would have built. This is
            // not tidiness: the convenience constructors FlutterLoader() and
            // FlutterLoader(FlutterJNI) both call FlutterInjector.instance(),
            // which latches `accessed = true` and makes the setInstance below
            // throw. Only the two-argument form leaves the injector untouched.
            // Not a plain FlutterJNI.Factory: this one attaches a first-frame
            // listener to every engine, which is what confirms patch health
            // without the app calling anything.
            val jniFactory = FlickJniFactory()
            val executorService = Executors.newCachedThreadPool(FlutterWorkerFactory())
            FlutterInjector.setInstance(
                FlutterInjector.Builder()
                    .setFlutterJNIFactory(jniFactory)
                    .setExecutorService(executorService)
                    .setFlutterLoader(
                        FlickFlutterLoader(jniFactory.provideFlutterJNI(), executorService)
                    )
                    .build()
            )
        } catch (e: IllegalStateException) {
            // Something already read the injector — almost always because install()
            // was called too late. Patching cannot work in that case, so say so
            // loudly rather than silently serving the store build forever.
            Log.e(
                TAG,
                "FlickCodePush.install() was called after Flutter was initialised. " +
                    "Move it to the top of Application.onCreate(). Code push is disabled.",
                e
            )
            this.config = null
            this.manager = null
        }
    }

    /**
     * Called by [FlickFlutterLoader] on the main thread, before the engine starts.
     *
     * Resolved at most once per process. `ensureInitializationComplete` is called
     * more than once in a normal launch, and its own `initialized` guard lives
     * inside `super` — i.e. after this method has already run. Without this latch
     * a single launch would consume two probation attempts, halving the crash
     * budget and rolling back healthy patches after one interrupted start.
     */
    internal fun injectAotArg(context: Context, args: Array<String>?): Array<String>? {
        val m = manager ?: return args

        if (bootResolved.compareAndSet(false, true)) {
            resolvedBootPath = try {
                m.selectSnapshotForBoot()
            } catch (e: Exception) {
                Log.e(TAG, "failed to select a patch; falling back to the bundled snapshot", e)
                null
            }
            resolvedBootPath?.let { Log.i(TAG, "booting from patched snapshot: $it") }
        }

        val path = resolvedBootPath ?: return args
        val arg = "--aot-shared-library-name=$path"
        return if (args == null) arrayOf(arg) else args + arg
    }

    /**
     * Marks the running patch as good.
     *
     * Called automatically by [FlickJniFactory] when the engine reports its first
     * rendered frame, so apps normally never invoke this. Exposed for apps whose
     * definition of healthy is stricter than "it drew something" — confirming
     * after sign-in, say, so a patch that renders but breaks networking still
     * rolls back.
     */
    fun markBootSuccessful() {
        val m = manager ?: return
        executor.execute {
            try {
                m.markBootSuccessful()
            } catch (e: Exception) {
                Log.w(TAG, "markBootSuccessful failed", e)
            }
        }
    }

    /**
     * Checks for, downloads and installs a patch. The result takes effect on the
     * next cold start — the running process has already mapped its snapshot and
     * cannot swap it safely.
     */
    fun checkForUpdate(onResult: (UpdateResult) -> Unit) {
        val m = manager
        if (m == null) {
            onResult(UpdateResult.Disabled)
            return
        }
        executor.execute {
            val result = try {
                m.checkAndInstall()
            } catch (e: Exception) {
                Log.w(TAG, "update check failed", e)
                UpdateResult.Failed(e.message ?: e.javaClass.simpleName)
            }
            onResult(result)
        }
    }

    fun currentPatchNumber(): Int = manager?.currentPatchNumber() ?: 0

    /**
     * Consumes one probation attempt, once per process.
     *
     * Called from the plugin when the engine attaches to an Activity, which is
     * the earliest reliable "this launch can render" signal — it precedes Dart
     * execution, so the count survives a patch that crashes instantly.
     *
     * Runs synchronously rather than on the updater thread: the whole point is
     * that the write lands before the crash it is meant to catch.
     */
    internal fun noteUiLaunch() {
        val m = manager ?: return
        if (!uiLaunchNoted.compareAndSet(false, true)) return
        try {
            m.noteUiLaunch()
        } catch (e: Exception) {
            Log.w(TAG, "could not record the UI launch", e)
        }
    }

    /**
     * Runs one background update check per process, if enabled.
     *
     * Called when the plugin attaches to an engine, which is a better trigger
     * than process start: it means the app is genuinely running rather than
     * being spun up for a broadcast or a content provider query. The delay keeps
     * the updater's first act — hashing a ~20 MB baseline — from competing with
     * startup I/O.
     */
    internal fun autoCheckIfEnabled() {
        val c = config ?: return
        if (!c.autoCheck) return
        if (!autoCheckStarted.compareAndSet(false, true)) return
        executor.execute {
            try {
                Thread.sleep(AUTO_CHECK_DELAY_MS)
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
                return@execute
            }
            val result = try {
                manager?.checkAndInstall() ?: UpdateResult.Disabled
            } catch (e: Exception) {
                Log.w(TAG, "auto update check failed", e)
                UpdateResult.Failed(e.message ?: e.javaClass.simpleName)
            }
            Log.i(TAG, "auto check: $result")
        }
    }

    private val autoCheckStarted = AtomicBoolean(false)

    private val bootResolved = AtomicBoolean(false)

    private val uiLaunchNoted = AtomicBoolean(false)

    @Volatile
    private var resolvedBootPath: String? = null

    private const val AUTO_CHECK_DELAY_MS = 3_000L
}

/** Mirrors the engine's own default worker naming, for legible stack traces. */
private class FlutterWorkerFactory : ThreadFactory {
    private var threadId = 0

    override fun newThread(command: Runnable): Thread =
        Thread(command).apply { name = "flutter-worker-${threadId++}" }
}

sealed class UpdateResult {
    /** [FlickCodePush.install] was never called, or was called too late. */
    object Disabled : UpdateResult()

    object UpToDate : UpdateResult()

    /** Installed and waiting for the next cold start. */
    data class Installed(val patchNumber: Int) : UpdateResult()

    data class Failed(val reason: String) : UpdateResult()

    override fun toString(): String = when (this) {
        is Disabled -> "disabled"
        is UpToDate -> "up to date"
        is Installed -> "patch $patchNumber installed, restart to apply"
        is Failed -> "failed: $reason"
    }
}
