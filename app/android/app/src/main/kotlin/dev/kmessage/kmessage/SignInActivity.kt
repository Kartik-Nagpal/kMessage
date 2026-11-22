package dev.kmessage.kmessage

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.WindowInsets
import android.webkit.CookieManager
import android.webkit.WebView
import android.webkit.WebViewClient

/**
 * Google sign-in for pairing: shows Google's sign-in page in a WebView and,
 * once messages.google.com has loaded, returns the Google cookies (including
 * HttpOnly ones, which only the native cookie store can read) as a Cookie
 * header string. The WebView's cookies are wiped before and after, so no
 * Google session is left behind; session.json stays the only credential.
 */
class SignInActivity : Activity() {
    private lateinit var web: WebView
    private var done = false

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val cookies = CookieManager.getInstance()
        cookies.removeAllCookies(null)
        cookies.flush()

        web = WebView(this)
        web.settings.javaScriptEnabled = true
        web.settings.domStorageEnabled = true
        // Google refuses sign-in in WebViews it recognises as such; present
        // the plain Chrome user agent (without the "; wv" / "Version/x" marks).
        web.settings.userAgentString = web.settings.userAgentString
            .replace("; wv", "")
            .replace(Regex("Version/\\d+(\\.\\d+)* "), "")
        cookies.setAcceptThirdPartyCookies(web, true)
        web.webViewClient = object : WebViewClient() {
            override fun onPageFinished(view: WebView, url: String) {
                if (done || Uri.parse(url).host != "messages.google.com") return
                val header = cookies.getCookie("https://messages.google.com") ?: return
                if (!header.contains("SAPISID=")) return
                done = true
                setResult(RESULT_OK, Intent().putExtra(COOKIES, header))
                finish()
            }
        }
        // Edge-to-edge (Android 15+): keep the page clear of the system bars.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            web.setOnApplyWindowInsetsListener { v, insets ->
                val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime())
                v.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                insets
            }
        }
        setContentView(web)
        web.loadUrl(SIGN_IN_URL)
    }

    override fun onDestroy() {
        val cookies = CookieManager.getInstance()
        cookies.removeAllCookies(null)
        cookies.flush()
        web.destroy()
        super.onDestroy()
    }

    companion object {
        const val COOKIES = "cookies"
        private const val SIGN_IN_URL =
            "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fmessages.google.com%2Fweb%2Fconfig"
    }
}
