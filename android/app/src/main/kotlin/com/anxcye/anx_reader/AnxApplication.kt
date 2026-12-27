package com.anxcye.anx_reader

import android.app.Application
import android.content.Context
import android.os.Build
import android.webkit.WebView
import androidx.webkit.ProcessGlobalConfig
import androidx.webkit.WebViewFeature

/** Select before providers, Flutter plugins or a background service load WebView.
 * The legacy shared_preferences Android backend prefixes Dart keys with flutter.
 * Never switch profiles in a live process.
 */
class AnxApplication : Application() {
    var isolatedProfilesAvailable = false
        private set

    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(base)
        val prefs = base.getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
        val target = prefs.getString("flutter.__anxLibrary.next", null)
            ?.takeIf { it.matches(Regex("[0-9a-f]{64}")) }
        isolatedProfilesAvailable = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                if (target != null) WebView.setDataDirectorySuffix("anx_$target")
                true
            } else if (WebViewFeature.isStartupFeatureSupported(
                    base, WebViewFeature.STARTUP_FEATURE_SET_DATA_DIRECTORY_SUFFIX)) {
                if (target != null) ProcessGlobalConfig.apply(
                    ProcessGlobalConfig().setDataDirectorySuffix(base, "anx_$target"))
                true
            } else false
        } catch (_: RuntimeException) {
            false
        }
        // Keep the cloud replica on disk if the WebView provider disappeared
        // or was downgraded. Never open it in the default (local) profile.
        if (!isolatedProfilesAvailable && target != null) {
            check(prefs.edit().remove("flutter.__anxLibrary.next").commit())
        }
    }
}
