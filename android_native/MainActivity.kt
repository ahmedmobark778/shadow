package PKG

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pendingLink: String? = null
    private var pendingResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "shadow/vpn").setMethodCallHandler { call, result ->
            when (call.method) {
                "connect" -> connect(call, result)
                "disconnect" -> {
                    startService(Intent(this, ShadowVpnService::class.java).setAction(ShadowVpnService.ACTION_STOP))
                    result.success(true)
                }
                "status" -> result.success(mapOf("running" to ShadowVpnService.running, "error" to ShadowVpnService.lastError))
                else -> result.notImplemented()
            }
        }
        if (Build.VERSION.SDK_INT >= 33)
            requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 7)
    }

    private fun connect(call: MethodCall, result: MethodChannel.Result) {
        val link = call.argument<String>("link")
        if (link.isNullOrEmpty()) return result.error("NO_LINK", "مفيش لينك للكونفج", null)
        val prep = VpnService.prepare(this)
        if (prep != null) {
            pendingLink = link; pendingResult = result
            startActivityForResult(prep, 100)
        } else begin(link, result)
    }

    private fun begin(link: String, result: MethodChannel.Result) {
        val i = Intent(this, ShadowVpnService::class.java).setAction(ShadowVpnService.ACTION_START)
            .putExtra(ShadowVpnService.EXTRA_LINK, link)
        if (Build.VERSION.SDK_INT >= 26) startForegroundService(i) else startService(i)
        // انتظر قليلاً لحد ما الخدمة تبدأ أو تفشل
        Thread {
            var t = 0
            while (t < 100 && !ShadowVpnService.running && ShadowVpnService.lastError == null) { Thread.sleep(100); t++ }
            runOnUiThread {
                if (ShadowVpnService.running) result.success(true)
                else result.error("VPN_FAIL", ShadowVpnService.lastError ?: "انتهت المهلة", null)
            }
        }.start()
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 100) {
            val r = pendingResult; val l = pendingLink; pendingResult = null; pendingLink = null
            if (resultCode == Activity.RESULT_OK && r != null && l != null) begin(l, r)
            else r?.error("DENIED", "رفضت إذن VPN", null)
        }
    }
}
