package com.anxcye.anx_reader

import android.app.ActivityManager
import android.content.pm.PackageManager
import android.media.session.PlaybackState
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.StatFs
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsAnimation
import androidx.webkit.WebViewFeature
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : AudioServiceActivity() {
    private var detachKeyboard: (() -> Unit)? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val messenger = flutterEngine?.dartExecutor?.binaryMessenger ?: return
            val content = findViewById<View>(android.R.id.content) ?: return
            // FlutterView owns the per-frame IME callback. Observe its parent only.
            val channel = MethodChannel(messenger, "com.anxcye.anx_reader/keyboard")
            val bounds = KeyboardBounds(content, channel)
            content.setWindowInsetsAnimationCallback(bounds)
            detachKeyboard = {
                content.setWindowInsetsAnimationCallback(null)
                bounds.detach()
            }
        }
    }

    override fun onDestroy() {
        detachKeyboard?.invoke()
        detachKeyboard = null
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // Ensure the latest intent is stored so plugins relying on Activity#getIntent can read it.
        setIntent(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.anxcye.anx_reader/reader_bars"
        ).setMethodCallHandler { call, result ->
            if (call.method == "visibleBars") {
                val insets = ViewCompat.getRootWindowInsets(window.decorView)
                result.success(insets?.let {
                    mapOf(
                        "status" to it.isVisible(WindowInsetsCompat.Type.statusBars()),
                        "navigation" to it.isVisible(WindowInsetsCompat.Type.navigationBars())
                    )
                })
                return@setMethodCallHandler
            }
            if (call.method != "setStatusHidden") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            // Keep the paper edge-to-edge even on older Android versions.
            // Back remains available on the very first swipe, also in a drawer.
            WindowCompat.setDecorFitsSystemWindows(window, false)
            val bars = WindowCompat.getInsetsController(window, window.decorView)
            bars.show(WindowInsetsCompat.Type.navigationBars())
            val status = WindowInsetsCompat.Type.statusBars()
            if (call.arguments == true) bars.hide(status) else bars.show(status)
            result.success(null)
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.anxcye.anx_reader/library"
        ).setMethodCallHandler { call, result ->
            if (call.method == "supportsIsolatedWebView") {
                result.success((application as AnxApplication).isolatedProfilesAvailable &&
                    runCatching { WebViewFeature.isFeatureSupported(WebViewFeature.GET_COOKIE_INFO) }
                        .getOrDefault(false))
            } else if (call.method == "finishLibrarySwitch") {
                // Activity.finish() may leave the old engine and the old
                // WebView directory alive. Only the explicit quit button
                // after a persisted library switch can reach this branch.
                result.success(null)
                finishAndRemoveTask()
                android.os.Handler(mainLooper).postDelayed({
                    android.os.Process.killProcess(android.os.Process.myPid())
                }, 100)
            } else if (call.method == "launchLibraryScope") {
                result.success((application as AnxApplication).launchLibraryScope)
            } else if (call.method == "isolatedWebViewScope") {
                result.success((application as AnxApplication).isolatedWebViewScope)
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.anxcye.anx_reader/narration"
        ).setMethodCallHandler { call, result ->
            if (call.method == "isPlaying") {
                val controller = mediaController
                result.success(
                    controller != null && controller.packageName == packageName &&
                        controller.playbackState?.state == PlaybackState.STATE_PLAYING &&
                        narrationForeground()
                )
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.anxcye.anx_reader/book_storage"
        ).setMethodCallHandler { call, result ->
            if (call.method == "availableBytes") {
                val path = call.arguments as? String
                result.success(path?.let {
                    try {
                        StatFs(it).availableBytes
                    } catch (_: RuntimeException) {
                        null
                    }
                })
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            INSTALL_INFO_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getInstallInfo" -> {
                    try {
                        val packageInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            packageManager.getPackageInfo(
                                packageName,
                                PackageManager.PackageInfoFlags.of(0),
                            )
                        } else {
                            @Suppress("DEPRECATION")
                            packageManager.getPackageInfo(packageName, 0)
                        }
                        result.success(
                            hashMapOf(
                                "firstInstallTime" to packageInfo.firstInstallTime,
                                "lastUpdateTime" to packageInfo.lastUpdateTime,
                            ),
                        )
                    } catch (e: Exception) {
                        result.error("PACKAGE_INFO_ERROR", e.message, null)
                    }
                }

                else -> result.notImplemented()
            }
        }
    }

    // Since Android O getRunningServices is restricted to our own services.
    // Some devices hide even these. In that case rely on the media controller.
    @Suppress("DEPRECATION")
    private fun narrationForeground(): Boolean {
        val manager = getSystemService(ACTIVITY_SERVICE) as ActivityManager
        return try {
            manager.getRunningServices(Int.MAX_VALUE).firstOrNull {
                it.service.packageName == packageName &&
                    it.service.className == "com.ryanheise.audioservice.AudioService"
            }?.foreground ?: true
        } catch (_: SecurityException) {
            true
        }
    }

    companion object {
        private const val INSTALL_INFO_CHANNEL = "com.anxcye.anx_reader/install_info"
    }
}

@android.annotation.TargetApi(Build.VERSION_CODES.R)
private class KeyboardBounds(private val content: View, private val channel: MethodChannel) :
    WindowInsetsAnimation.Callback(DISPATCH_MODE_CONTINUE_ON_SUBTREE) {
    private var current: WindowInsetsAnimation? = null
    private var lastVisible: Boolean? = null

    // AudioServiceActivity can attach a second Activity to the same engine
    // before the previous Activity is destroyed. Never retain the view here.
    private val owner = Any()
    companion object { private var activeOwner: Any? = null }

    init {
        activeOwner = owner
        channel.invokeMethod("reset", null)
    }

    fun detach() {
        current = null
        if (activeOwner === owner) {
            activeOwner = null
            channel.invokeMethod("reset", null)
        }
    }

    @Suppress("DEPRECATION")
    override fun onStart(
        animation: WindowInsetsAnimation,
        bounds: WindowInsetsAnimation.Bounds
    ): WindowInsetsAnimation.Bounds {
        if (activeOwner === owner && animation.typeMask and WindowInsets.Type.ime() != 0) {
            current = animation
            lastVisible = null
            // Match Flutter's ImeSyncDeferringInsetsCallback on pre-15 devices.
            val flags = content.rootView.systemUiVisibility
            val excludeNav = Build.VERSION.SDK_INT < 35 &&
                flags and (View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
                    View.SYSTEM_UI_FLAG_HIDE_NAVIGATION) == 0
            val nav = if (excludeNav) {
                content.rootWindowInsets?.getInsets(WindowInsets.Type.navigationBars())?.bottom ?: 0
            } else 0
            channel.invokeMethod("start", (bounds.upperBound.bottom - nav).coerceAtLeast(0))
        }
        return bounds
    }

    override fun onProgress(
        insets: WindowInsets,
        runningAnimations: MutableList<WindowInsetsAnimation>
    ): WindowInsets {
        if (current != null) lastVisible = insets.isVisible(WindowInsets.Type.ime())
        return insets
    }

    override fun onEnd(animation: WindowInsetsAnimation) {
        if (activeOwner === owner && animation === current) {
            current = null
            val visible = content.rootWindowInsets?.isVisible(WindowInsets.Type.ime()) ?: lastVisible
            if (visible == null) channel.invokeMethod("reset", null)
            else channel.invokeMethod("end", visible)
        }
    }
}
