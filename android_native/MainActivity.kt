package PKG

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import com.v2ray.ang.service.TProxyService
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket

class MainActivity : FlutterActivity() {
    private var pendingLink: String? = null
    private var pendingApps: Array<String>? = null
    private var pendingDns: String? = null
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
                "status" -> result.success(mapOf("running" to ShadowVpnService.running, "error" to ShadowVpnService.lastError, "stage" to ShadowVpnService.stage, "diag" to ShadowVpnService.diag, "fix" to ShadowVpnService.fixReport))
                "stats" -> result.success(readStats())
                "setReconnect" -> { ShadowVpnService.autoReconnect = call.argument<Boolean>("value") ?: true; result.success(true) }
                // تشغيل سكريبت بايثون في Termux (بيفتح جلسة ترمينال ويشغّله)
                "runScript" -> runScript(call.argument<String>("name") ?: "script", call.argument<String>("code") ?: "", call.argument<String>("req") ?: "", result)
                // بايثون مدمج: تشغيل السكريبت جوه التطبيق نفسه
                "pyAvailable" -> result.success(PyBridge.available)
                "pyStart" -> pyCall(result) { PyBridge.start(this, call.argument<String>("name") ?: "script", call.argument<String>("code") ?: "", call.argument<String>("req") ?: "") }
                "pyPoll" -> pyCall(result) { PyBridge.poll(this, call.argument<String>("id") ?: "", call.argument<Int>("since") ?: 0) }
                "pySend" -> pyCall(result) { PyBridge.send(this, call.argument<String>("id") ?: "", call.argument<String>("text") ?: "") }
                "pyStop" -> pyCall(result) { PyBridge.stop(this, call.argument<String>("id") ?: "") }
                "openApp" -> {
                    val i = packageManager.getLaunchIntentForPackage(call.argument<String>("pkg") ?: "")
                    if (i != null) { i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK); startActivity(i); result.success(true) } else result.success(false)
                }
                // طلب تجاهل توفير البطارية عشان النفق يفضل شغال في الخلفية
                "batteryOpt" -> {
                    try {
                        val pm = getSystemService(android.os.PowerManager::class.java)
                        if (pm.isIgnoringBatteryOptimizations(packageName)) result.success(true)
                        else {
                            startActivity(Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                                .setData(android.net.Uri.parse("package:$packageName")))
                            result.success(false)
                        }
                    } catch (e: Throwable) { result.success(false) }
                }
                "ping" -> Thread {
                    val ms = socksPing()
                    runOnUiThread { result.success(ms) }
                }.start()
                else -> result.notImplemented()
            }
        }
        if (Build.VERSION.SDK_INT >= 33)
            requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 7)
    }

    private fun pyCall(result: MethodChannel.Result, f: () -> Any?) {
        try { result.success(f()) }
        catch (e: UnsupportedOperationException) { result.error("PY_UNAVAILABLE", "بايثون المدمج مش متاح في النسخة دي", null) }
        catch (e: Throwable) { result.error("PY_ERROR", e.message ?: e.toString(), null) }
    }

    private fun connect(call: MethodCall, result: MethodChannel.Result) {
        val link = call.argument<String>("link")
        if (link.isNullOrEmpty()) return result.error("NO_LINK", "مفيش لينك للكونفج", null)
        // تسريع الألعاب: لو فيه قايمة تطبيقات، النفق بيمرّر ترافيكها بس
        val apps = call.argument<List<String>>("apps")?.filter { it.isNotBlank() }?.toTypedArray()
        val dns = call.argument<String>("dns")
        ShadowVpnService.autoReconnect = call.argument<Boolean>("reconnect") ?: true
        ShadowVpnService.compress = call.argument<Boolean>("compress") ?: true
        ShadowVpnService.tunnelDns = call.argument<Boolean>("tdns") ?: true
        val prep = VpnService.prepare(this)
        if (prep != null) {
            pendingLink = link; pendingApps = apps; pendingDns = dns; pendingResult = result
            startActivityForResult(prep, 100)
        } else begin(link, apps, dns, result)
    }

    private fun runScript(name: String, code: String, req: String, result: MethodChannel.Result) {
        val safe = name.replace(Regex("[^A-Za-z0-9_-]"), "_").take(40).ifEmpty { "script" }
        val b64 = android.util.Base64.encodeToString(code.toByteArray(Charsets.UTF_8), android.util.Base64.NO_WRAP)
        val pip = req.trim().split(Regex("\\s+")).filter { it.matches(Regex("[A-Za-z0-9_.\\-=<>!\\[\\]]+")) }.joinToString(" ")
        val cmd = "mkdir -p ~/shadow_scripts && echo '$b64' | base64 -d > ~/shadow_scripts/$safe.py && " +
            "echo '$AUTODEPS_B64' | base64 -d > ~/shadow_scripts/.autodeps.py && " +
            "(command -v python >/dev/null 2>&1 || pkg install -y python) && " +
            (if (pip.isNotEmpty()) "pip install -q --disable-pip-version-check $pip; " else "") +
            // بيكتشف المكتبات من الـ import وبيثبّت الناقص تلقائياً قبل التشغيل
            "python ~/shadow_scripts/.autodeps.py ~/shadow_scripts/$safe.py; " +
            "python ~/shadow_scripts/$safe.py; echo; echo '[انتهى التنفيذ]'; exec bash"
        val reply = { status: String -> result.success(mapOf("status" to status, "cmd" to cmd)) }
        try {
            packageManager.getPackageInfo("com.termux", 0)
        } catch (_: Throwable) { reply("no_termux"); return }
        if (checkSelfPermission("com.termux.permission.RUN_COMMAND") != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf("com.termux.permission.RUN_COMMAND"), 77)
            reply("need_permission"); return
        }
        try {
            val i = Intent().setClassName("com.termux", "com.termux.app.RunCommandService").setAction("com.termux.RUN_COMMAND")
                .putExtra("com.termux.RUN_COMMAND_PATH", "/data/data/com.termux/files/usr/bin/bash")
                .putExtra("com.termux.RUN_COMMAND_ARGUMENTS", arrayOf("-c", cmd))
                .putExtra("com.termux.RUN_COMMAND_WORKDIR", "/data/data/com.termux/files/home")
                .putExtra("com.termux.RUN_COMMAND_BACKGROUND", false)
                .putExtra("com.termux.RUN_COMMAND_SESSION_ACTION", "0")
            if (Build.VERSION.SDK_INT >= 26) startForegroundService(i) else startService(i)
            reply("started")
        } catch (e: SecurityException) { reply("no_permission") }
        catch (e: Throwable) { reply("error: ${e.message}") }
    }

    private fun begin(link: String, apps: Array<String>?, dns: String?, result: MethodChannel.Result) {
        // لازم نصفّر الخطأ القديم هنا، وإلا الانتظار تحت بيقرأ خطأ المحاولة السابقة ويفشل فوراً
        ShadowVpnService.lastError = null
        ShadowVpnService.stage = ""
        val i = Intent(this, ShadowVpnService::class.java).setAction(ShadowVpnService.ACTION_START)
            .putExtra(ShadowVpnService.EXTRA_LINK, link)
            .putExtra(ShadowVpnService.EXTRA_APPS, apps)
            .putExtra(ShadowVpnService.EXTRA_DNS, dns)
        if (Build.VERSION.SDK_INT >= 26) startForegroundService(i) else startService(i)
        // SSH ممكن ياخد لحد ~50 ثانية للمحاولة الواحدة، ومعاه إعادة محاولة تلقائية لحد 3 مرات، فالمهلة 180 ثانية
        Thread {
            var t = 0
            while (t < 1800 && !ShadowVpnService.running && ShadowVpnService.lastError == null) { Thread.sleep(100); t++ }
            runOnUiThread {
                if (ShadowVpnService.running) result.success(true)
                else {
                    val err = ShadowVpnService.lastError ?: "انتهت المهلة. السيرفر مش بيرد."
                    if (ShadowVpnService.lastError == null) startService(Intent(this, ShadowVpnService::class.java).setAction(ShadowVpnService.ACTION_STOP))
                    result.error("VPN_FAIL", err, null)
                }
            }
        }.start()
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 100) {
            val r = pendingResult; val l = pendingLink; val ap = pendingApps; val dn = pendingDns; pendingResult = null; pendingLink = null; pendingApps = null; pendingDns = null
            if (resultCode == Activity.RESULT_OK && r != null && l != null) begin(l, ap, dn, r)
            else r?.error("DENIED", "رفضت إذن VPN", null)
        }
    }

    // عداد البيانات من نفق hev: [tx_packets, tx_bytes, rx_packets, rx_bytes]
    private fun readStats(): Map<String, Long>? {
        if (!ShadowVpnService.running) return null
        return try {
            val st = TProxyService.TProxyGetStats()
            if (st.size >= 4) mapOf("tx" to st[1], "rx" to st[3]) else null
        } catch (_: Throwable) { null }
    }

    private fun readFully(i: InputStream, b: ByteArray) {
        var o = 0
        while (o < b.size) {
            val r = i.read(b, o, b.size - o)
            if (r < 0) throw java.io.IOException("eof")
            o += r
        }
    }

    // قوة الإشارة: زمن طلب HTTP صغير بيعدّي من جوه النفق نفسه (عن طريق SOCKS المحلي)، بالميلي ثانية. -1 = مفيش إشارة
    private fun socksPing(): Int {
        if (!ShadowVpnService.running) return -1
        return try {
            val t0 = System.nanoTime()
            Socket().use { s ->
                s.connect(InetSocketAddress("127.0.0.1", LinkParser.SOCKS_PORT), 2000)
                s.soTimeout = 6000
                val o = s.getOutputStream(); val i = s.getInputStream()
                o.write(byteArrayOf(5, 1, 0)); o.flush()
                readFully(i, ByteArray(2))
                val host = "connectivitycheck.gstatic.com".toByteArray()
                val req = ByteArray(7 + host.size)
                req[0] = 5; req[1] = 1; req[2] = 0; req[3] = 3; req[4] = host.size.toByte()
                System.arraycopy(host, 0, req, 5, host.size)
                req[5 + host.size] = 0; req[6 + host.size] = 80
                o.write(req); o.flush()
                val h = ByteArray(4); readFully(i, h)
                if (h[1].toInt() != 0) return@use -1
                when (h[3].toInt()) {
                    1 -> readFully(i, ByteArray(6))
                    3 -> { val n = i.read(); readFully(i, ByteArray(n + 2)) }
                    4 -> readFully(i, ByteArray(18))
                }
                o.write("GET /generate_204 HTTP/1.1\r\nHost: connectivitycheck.gstatic.com\r\nConnection: close\r\n\r\n".toByteArray()); o.flush()
                val st = ByteArray(12); readFully(i, st)
                if (!String(st).startsWith("HTTP/1.")) return@use -1
                ((System.nanoTime() - t0) / 1_000_000).toInt()
            }
        } catch (_: Throwable) { -1 }
    }

    private val AUTODEPS_B64 = "aW1wb3J0IGFzdCwgc3lzLCBpbXBvcnRsaWIudXRpbCwgc3VicHJvY2Vzcwp0cnk6CiAgICBzcmMgPSBvcGVuKHN5cy5hcmd2WzFdLCBlbmNvZGluZz0idXRmLTgiLCBlcnJvcnM9InJlcGxhY2UiKS5yZWFkKCkKICAgIHRyZWUgPSBhc3QucGFyc2Uoc3JjKQpleGNlcHQgU3ludGF4RXJyb3IgYXMgZToKICAgIHByaW50KCJb2KrZhtio2YrZh10g2YHZiiDYrti32KMg2YHZiiDZg9mI2K8g2KfZhNmF2YTZgToiLCBlKQogICAgc3lzLmV4aXQoMCkKbW9kcyA9IHNldCgpCmZvciBuIGluIGFzdC53YWxrKHRyZWUpOgogICAgaWYgaXNpbnN0YW5jZShuLCBhc3QuSW1wb3J0KToKICAgICAgICBmb3IgYSBpbiBuLm5hbWVzOgogICAgICAgICAgICBtb2RzLmFkZChhLm5hbWUuc3BsaXQoIi4iKVswXSkKICAgIGVsaWYgaXNpbnN0YW5jZShuLCBhc3QuSW1wb3J0RnJvbSkgYW5kIG4ubGV2ZWwgPT0gMCBhbmQgbi5tb2R1bGU6CiAgICAgICAgbW9kcy5hZGQobi5tb2R1bGUuc3BsaXQoIi4iKVswXSkKc3RkID0gc2V0KGdldGF0dHIoc3lzLCAic3RkbGliX21vZHVsZV9uYW1lcyIsICgpKSkgfCBzZXQoc3lzLmJ1aWx0aW5fbW9kdWxlX25hbWVzKQpQSVAgPSB7ImJzNCI6ICJiZWF1dGlmdWxzb3VwNCIsICJQSUwiOiAicGlsbG93IiwgInlhbWwiOiAicHl5YW1sIiwgImN2MiI6ICJvcGVuY3YtcHl0aG9uIiwgIkNyeXB0byI6ICJweWNyeXB0b2RvbWUiLAogICAgICAgInRlbGVib3QiOiAicHlUZWxlZ3JhbUJvdEFQSSIsICJ0ZWxlZ3JhbSI6ICJweXRob24tdGVsZWdyYW0tYm90IiwgImRvdGVudiI6ICJweXRob24tZG90ZW52IiwgInNrbGVhcm4iOiAic2Npa2l0LWxlYXJuIiwKICAgICAgICJzb2NrcyI6ICJQeVNvY2tzIiwgInNlcmlhbCI6ICJweXNlcmlhbCIsICJkbnMiOiAiZG5zcHl0aG9uIiwgIk9wZW5TU0wiOiAicHlPcGVuU1NMIiwgImp3dCI6ICJQeUpXVCIsICJtYWdpYyI6ICJweXRob24tbWFnaWMiLAogICAgICAgImF0dHIiOiAiYXR0cnMiLCAicGV4cGVjdCI6ICJwZXhwZWN0IiwgInBhcmFtaWtvIjogInBhcmFtaWtvIiwgInNjYXB5IjogInNjYXB5IiwgInRxZG0iOiAidHFkbSIsICJjb2xvcmFtYSI6ICJjb2xvcmFtYSJ9ClRFUk1VWCA9IHsibnVtcHkiOiAicHl0aG9uLW51bXB5IiwgInNjaXB5IjogInB5dGhvbi1zY2lweSIsICJjcnlwdG9ncmFwaHkiOiAicHl0aG9uLWNyeXB0b2dyYXBoeSIsICJseG1sIjogInB5dGhvbi1seG1sIn0KbmVlZCA9IFtdCmZvciBtIGluIHNvcnRlZChtb2RzKToKICAgIGlmIG0gaW4gc3RkOgogICAgICAgIGNvbnRpbnVlCiAgICB0cnk6CiAgICAgICAgaWYgaW1wb3J0bGliLnV0aWwuZmluZF9zcGVjKG0pIGlzIG5vdCBOb25lOgogICAgICAgICAgICBjb250aW51ZQogICAgZXhjZXB0IEV4Y2VwdGlvbjoKICAgICAgICBwYXNzCiAgICBuZWVkLmFwcGVuZChtKQppZiBuZWVkOgogICAgcHJpbnQoIlvYqtir2KjZitiqINin2YTZhdmD2KrYqNin2Kog2KrZhNmC2KfYptmK2KfZi10iLCAiLCAiLmpvaW4obmVlZCkpCiAgICBmb3IgbSBpbiBuZWVkOgogICAgICAgIGlmIG0gaW4gVEVSTVVYOgogICAgICAgICAgICBzdWJwcm9jZXNzLmNhbGwoWyJwa2ciLCAiaW5zdGFsbCIsICIteSIsIFRFUk1VWFttXV0pCiAgICAgICAgZWxzZToKICAgICAgICAgICAgc3VicHJvY2Vzcy5jYWxsKFtzeXMuZXhlY3V0YWJsZSwgIi1tIiwgInBpcCIsICJpbnN0YWxsIiwgIi1xIiwgIi0tZGlzYWJsZS1waXAtdmVyc2lvbi1jaGVjayIsIFBJUC5nZXQobSwgbSldKQo="
}
