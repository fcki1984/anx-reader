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

    var launchLibraryScope: String? = null
        private set

    var isolatedWebViewScope: String? = null
        private set

    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(base)
        val prefs = base.getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
        val target = (prefs.all["flutter.__anxLibrary.next"] as? String)
            ?.takeIf { it.matches(Regex("[0-9a-f]{64}")) }
        launchLibraryScope = target
        isolatedProfilesAvailable = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                if (target != null) WebView.setDataDirectorySuffix("anx_online_$target")
                true
            } else if (WebViewFeature.isStartupFeatureSupported(
                    base, WebViewFeature.STARTUP_FEATURE_SET_DATA_DIRECTORY_SUFFIX)) {
                if (target != null) ProcessGlobalConfig.apply(
                    ProcessGlobalConfig().setDataDirectorySuffix(base, "anx_online_$target"))
                true
            } else false
        } catch (_: RuntimeException) {
            false
        }
        if (isolatedProfilesAvailable) isolatedWebViewScope = target
        // A cloud launch must remain a cloud launch if the provider is
        // missing. Flutter blocks the view and offers an explicit return
        // to the local library instead of importing a launch intent there.
    }
}
