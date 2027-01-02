package wtf.openstrap.openstrap_edge

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivityLaunchConfigs.BackgroundMode
import io.flutter.embedding.android.FlutterFragment
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.android.RenderMode
import io.flutter.embedding.android.TransparencyMode
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel

/**
 * Attaches to the single long-lived engine owned by [EdgeApplication] (created lazily
 * via ensureEngine(), then cached) rather than spinning
 * up its own, and refuses to destroy that engine when the Activity is finished. Combined
 * with the EdgeTracking foreground service keeping the process alive, this lets the Dart
 * side (BLE connection + notification relay) keep running after the app is swiped from
 * recents — instead of Android tearing the engine down (onDetachedFromEngine).
 *
 * Platform channels are registered on the engine in EdgeApplication (NativeChannels), not
 * here, so they exist even while no Activity is attached (headless channel calls work).
 * The one exception is CompanionDeviceManager association, which must launch a system
 * dialog — [CompanionBridge] borrows this Activity for that (registered in onCreate,
 * result forwarded from onActivityResult).
 *
 * FlutterFragmentActivity (not FlutterActivity) is required by the `health` plugin — its
 * Health Connect permission flow uses the AndroidX activity-result APIs, which need a
 * FragmentActivity host. The cached-engine overrides work the same on either base.
 */
class MainActivity : FlutterFragmentActivity() {
    companion object {
        @Volatile
        var activityAttached: Boolean = false

        /** Dart side: lib/platform/activity_relaunch.dart. */
        private const val ACTIVITY_CHANNEL = "openstrap/activity"

        /** The action flutter_local_notifications puts on a notification tap. */
        private const val SELECT_NOTIFICATION = "SELECT_NOTIFICATION"
    }

    override fun getCachedEngineId(): String = EdgeApplication.ENGINE_ID
    override fun shouldDestroyEngineWithHost(): Boolean = false

    /** What the base class builds, with [BackSwipeFragment] in place of its own. */
    override fun createFlutterFragment(): FlutterFragment {
        val surface = renderMode == RenderMode.surface
        val opaque = backgroundMode == BackgroundMode.opaque
        return FlutterFragment.CachedEngineFragmentBuilder(
            BackSwipeFragment::class.java, cachedEngineId)
            .renderMode(renderMode)
            .transparencyMode(if (opaque) TransparencyMode.opaque else TransparencyMode.transparent)
            .handleDeeplinking(shouldHandleDeeplinking())
            .shouldAttachEngineToActivity(shouldAttachEngineToActivity())
            .destroyEngineWithFragment(shouldDestroyEngineWithHost())
            .shouldDelayFirstAndroidViewDraw(surface)
            .shouldAutomaticallyHandleOnBackPressed(true)
            .build()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // Read BEFORE ensureEngine: true means this Activity attaches to a Dart side
        // that outlived the previous one, screens and all (see the class doc).
        val engineOutlivedActivity =
            FlutterEngineCache.getInstance().get(EdgeApplication.ENGINE_ID) != null
        // The shared engine is created lazily now (EdgeApplication.ensureEngine).
        // getCachedEngineId() is consulted during super.onCreate, so the cache
        // entry must exist before it runs.
        val engine = EdgeApplication.ensureEngine(applicationContext)
        activityAttached = true
        clearPendingHeadlessBoot()
        super.onCreate(savedInstanceState)
        // Opened again from the launcher after the app was closed: the retained engine
        // still has whatever screen was on top (issue #650), where iOS — whose process
        // ends — would start fresh on the saved tab. Ask Dart to close those screens.
        // Not on a restore (savedInstanceState: Android recreated us and expects the
        // screen back), and not for notification/widget taps, which open their own
        // screen. Rotation and dark mode never get here (configChanges in the manifest).
        if (engineOutlivedActivity && savedInstanceState == null &&
            intent?.action == Intent.ACTION_MAIN &&
            intent?.hasCategory(Intent.CATEGORY_LAUNCHER) == true
        ) {
            MethodChannel(engine.dartExecutor.binaryMessenger, ACTIVITY_CHANNEL)
                .invokeMethod("relaunched", null)
        }
        // A notification tap that needed a new Activity: the plugin only reports taps
        // through onNewIntent, and Dart read the launch route when the engine started.
        // Posted, because the plugin holds this Activity only once onStart has run.
        if (engineOutlivedActivity && savedInstanceState == null &&
            intent?.action == SELECT_NOTIFICATION
        ) {
            Handler(Looper.getMainLooper()).post {
                MethodChannel(engine.dartExecutor.binaryMessenger, ACTIVITY_CHANNEL)
                    .invokeMethod("notificationTap", null)
            }
        }
        CompanionBridge.currentActivity = this
        if (CompanionBridge.keepScreenOn) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
        // Re-arm CDM device-presence observation for an already-associated band
        // (idempotent; no-op below API 31 or when nothing is associated).
        CompanionBridge.ensureObserving(applicationContext)
    }

    override fun onStart() {
        super.onStart()
        activityAttached = true
        clearPendingHeadlessBoot()
    }

    override fun onStop() {
        activityAttached = false
        super.onStop()
    }

    override fun onDestroy() {
        if (isFinishing) BackupFolderBridge.cancelPicker()
        if (CompanionBridge.currentActivity === this) {
            CompanionBridge.currentActivity = null
        }
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        // ACTIVITY_RECOGNITION for the phone step counter — same borrow-the-Activity
        // pattern as the CDM dialog below. Only OUR request code is consumed here;
        // everything else still reaches the plugins.
        if (PhoneStepCounter.handlePermissionResult(applicationContext, requestCode, grantResults)) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    @Deprecated("Deprecated in AndroidX; Flutter still routes plugin results through it")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (BackupFolderBridge.handleActivityResult(applicationContext, requestCode, resultCode, data)) {
            return
        }
        // CDM association dialog result → CompanionBridge (consumed there).
        if (CompanionBridge.handleActivityResult(applicationContext, requestCode, resultCode)) {
            return
        }
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun clearPendingHeadlessBoot() {
        val prefs = applicationContext.getSharedPreferences(
            "openstrap_runtime",
            Context.MODE_PRIVATE
        )
        if (prefs.getBoolean("pending_headless_boot", false)) {
            prefs.edit().putBoolean("pending_headless_boot", false).apply()
        }
    }
}
