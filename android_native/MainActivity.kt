package PKG

import android.app.Activity
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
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
    // طلب إذن VPN لوضع WireGuard (مختلف عن طلب نفق SSH)
    private var pendingWgConf: String? = null
    private var pendingWgName: String? = null
    private var pendingWgResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "shadow/vpn").setMethodCallHandler { call, result ->
            when (call.method) {
                "connect" -> connect(call, result)
                // وضع WireGuard: نفق مستقل بمكتبة WireGuard الرسمية
                "wgConnect" -> wgConnect(call, result)
                "wgStatus" -> result.success(mapOf("running" to WgEngine.running, "error" to WgEngine.lastError, "stage" to WgEngine.stage, "version" to WgEngine.version()))
                "wgDisconnect" -> { WgEngine.disconnect(); result.success(true) }
                // الإصلاح الذاتي: فحص مراحل لسيرفر واحد (DNS ← TCP ← TLS ← Payload ← SSH).
                // الفحص بيفتح اتصال حقيقي في وضع probeOnly وبيرجّع زمن كل مرحلة.
                "diagnose" -> {
                    val link = call.argument<String>("link") ?: ""
                    Thread {
                        val r = try {
                            Diagnose.run(link)
                        } catch (e: Throwable) {
                            mapOf(
                                "ok" to false,
                                "stages" to emptyList<Map<String, Any>>(),
                                "line" to "⛔ الفحص وقع: ${e.message ?: e.toString()}",
                                "ms" to 0L,
                                "stage" to ""
                            )
                        }
                        runOnUiThread { result.success(r) }
                    }.start()
                }
                "disconnect" -> {
                    WgEngine.disconnect()
                    startService(Intent(this, ShadowVpnService::class.java).setAction(ShadowVpnService.ACTION_STOP))
                    result.success(true)
                }
                // الحالة واحدة للمستخدم: أي نفق شغال (SSH أو WireGuard) = متصل
                "status" -> {
                    val wg = WgEngine.running
                    val ssh = ShadowVpnService.running
                    result.success(mapOf(
                        "running" to (ssh || wg),
                        "wg" to wg,
                        "error" to (if (wg) WgEngine.lastError else ShadowVpnService.lastError),
                        "stage" to (if (wg) WgEngine.stage else ShadowVpnService.stage),
                        "diag" to (if (wg) "WireGuard ${WgEngine.version()}".trim() else ShadowVpnService.diag),
                        "lastDrop" to (if (wg) "" else ShadowVpnService.lastDrop),
                        // آخر تشخيص قبل القطع: الخدمة بتحفظه في stopAll قبل ما تفضي diag،
                        // فسطر «انقطع الاتصال» بيطلع بعدّاداته بدل فاضي
                        "lastDiag" to (if (wg) "" else ShadowVpnService.lastDiag),
                        // نتيجة الفحص الحقيقي من جوّه النفق. null = مش معروف (وضع مش بيسمح
                        // بالفحص) — والفرق بينها وبين true مهم للشاشة.
                        "tunOk" to (if (wg) null else ShadowVpnService.tunOk),
                        "tunProbe" to (if (wg) "" else ShadowVpnService.tunProbe)))
                }
                // حالة الشبكة الحقيقية للشريط اللي فوق: مفيش تخمين، كلها من ConnectivityManager
                "netInfo" -> result.success(netInfo())
                "stats" -> result.success(readStats())
                "setReconnect" -> { ShadowVpnService.autoReconnect = call.argument<Boolean>("value") ?: true; result.success(true) }
                // بايثون مدمج: تشغيل السكريبت جوه التطبيق نفسه
                // إشعار نظام لما تنزل نسخة جديدة (غير الإشعار اللي جوه التطبيق)
                "notify" -> {
                    postNotification(call.argument<String>("title") ?: "Shadow", call.argument<String>("body") ?: "")
                    result.success(true)
                }
                "pyAvailable" -> result.success(PyBridge.available)
                "pyStart" -> pyCall(result) { PyBridge.start(this, call.argument<String>("name") ?: "script", call.argument<String>("code") ?: "", call.argument<String>("req") ?: "") }
                "pyPoll" -> pyCall(result) { PyBridge.poll(this, call.argument<String>("id") ?: "", call.argument<Int>("since") ?: 0) }
                "pySend" -> pyCall(result) { PyBridge.send(this, call.argument<String>("id") ?: "", call.argument<String>("text") ?: "") }
                "pyStop" -> pyCall(result) { PyBridge.stop(this, call.argument<String>("id") ?: "") }
                // نقطة الاتصال: فتح شاشتها + عنوان الموبايل على الشبكة المحلية
                "openHotspot" -> {
                    val tries = listOf(
                        "android.settings.TETHER_SETTINGS",
                        "com.android.settings.TetherSettings",
                        android.provider.Settings.ACTION_WIRELESS_SETTINGS
                    )
                    var ok = false
                    for (a in tries) {
                        try {
                            startActivity(Intent(a).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                            ok = true; break
                        } catch (_: Throwable) {}
                    }
                    result.success(ok)
                }
                "hotspotIp" -> {
                    var ip = ""
                    try {
                        for (n in java.net.NetworkInterface.getNetworkInterfaces()) {
                            if (!n.isUp || n.isLoopback) continue
                            val name = n.name ?: ""
                            if (!(name.startsWith("ap") || name.startsWith("swlan") || name.startsWith("wlan1") || name.startsWith("softap"))) continue
                            for (a in n.inetAddresses) {
                                val h = a.hostAddress ?: ""
                                if (h.contains(".") && !a.isLoopbackAddress) { ip = h; break }
                            }
                            if (ip.isNotEmpty()) break
                        }
                    } catch (_: Throwable) {}
                    result.success(ip)
                }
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
                    val ms = if (WgEngine.running) WgEngine.ping() else socksPing()
                    runOnUiThread { result.success(ms) }
                }.start()
                else -> result.notImplemented()
            }
        }
        if (Build.VERSION.SDK_INT >= 33)
            requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 7)
    }

    // ---------- حالة الشبكة الحقيقية ----------
    private fun netInfo(): Map<String, Any?> {
        val out = HashMap<String, Any?>()
        var has = false; var validated = false; var metered = false
        val transports = ArrayList<String>()
        try {
            val cm = getSystemService(ConnectivityManager::class.java)
            for (n in cm.allNetworks) {
                val c = cm.getNetworkCapabilities(n) ?: continue
                if (c.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
                if (!c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) continue
                has = true
                if (c.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) validated = true
                if (!c.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)) metered = true
                if (c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) && !transports.contains("واي فاي")) transports.add("واي فاي")
                if (c.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) && !transports.contains("داتا")) transports.add("داتا")
                if (c.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) && !transports.contains("إيثرنت")) transports.add("إيثرنت")
            }
        } catch (_: Throwable) {}
        out["hasNetwork"] = has
        out["validated"] = validated
        out["metered"] = metered
        out["transports"] = transports
        out["localIp"] = localIp()
        return out
    }

    // عنوان الشبكة اللي الجهاز متصل بيها فعلاً — مش عنوان الموبايل الداخلي.
    // على الداتا بيبقى العنوان اللي المشغّل ماسكه (10.x عند فودافون)، وعلى الواي فاي
    // عنوان الشبكة. قبل كده كنا بنستثني rmnet فالسطر كان بيطلع فاضي على الداتا.
    // شبكة الـ VPN نفسها مستثناة، وعنوان النفق الداخلي (10.111.222.x) كمان.
    private fun localIp(): String {
        try {
            val cm = getSystemService(ConnectivityManager::class.java)
            var best = ""
            var bestScore = 0
            for (n in cm.allNetworks) {
                val c = cm.getNetworkCapabilities(n) ?: continue
                if (c.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
                if (!c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) continue
                val score = when {
                    c.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> 4
                    c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> 3
                    c.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> 2
                    else -> 1
                }
                val lp = cm.getLinkProperties(n) ?: continue
                for (a in lp.linkAddresses) {
                    val h = a.address?.hostAddress ?: continue
                    if (!h.contains(".")) continue
                    if (h.startsWith("198.18.") || h.startsWith("10.111.222.")) continue
                    if (score > bestScore) { best = h; bestScore = score }
                }
            }
            if (best.isNotEmpty()) return best
        } catch (_: Throwable) {}
        try {
            for (n in java.net.NetworkInterface.getNetworkInterfaces()) {
                if (!n.isUp || n.isLoopback) continue
                val name = n.name ?: ""
                if (name.startsWith("tun") || name.startsWith("ppp")) continue
                for (a in n.inetAddresses) {
                    val h = a.hostAddress ?: ""
                    if (!a.isLoopbackAddress && h.contains(".") && !h.startsWith("198.18.") && !h.startsWith("10.111.222.")) return h
                }
            }
        } catch (_: Throwable) {}
        return ""
    }

    private fun pyCall(result: MethodChannel.Result, f: () -> Any?) {
        try { result.success(f()) }
        catch (e: UnsupportedOperationException) { result.error("PY_UNAVAILABLE", "بايثون المدمج مش متاح في النسخة دي", null) }
        catch (e: Throwable) { result.error("PY_ERROR", e.message ?: e.toString(), null) }
    }

    private fun wgConnect(call: MethodCall, result: MethodChannel.Result) {
        val conf = call.argument<String>("conf")
        if (conf.isNullOrBlank()) return result.error("NO_CONF", "مفيش ملف WireGuard", null)
        val name = call.argument<String>("name") ?: "wg0"
        val prep = VpnService.prepare(this)
        if (prep != null) {
            pendingWgConf = conf; pendingWgName = name; pendingWgResult = result
            startActivityForResult(prep, 101)
            return
        }
        wgBegin(conf, name, result)
    }

    private fun wgBegin(conf: String, name: String, result: MethodChannel.Result) {
        Thread {
            // أندرويد بيسمح بنفق VPN واحد شغال: نقفل نفق SSH الأول ونستنى يقفل فعلاً
            if (ShadowVpnService.running || ShadowVpnService.starting) {
                try {
                    startService(Intent(this, ShadowVpnService::class.java).setAction(ShadowVpnService.ACTION_STOP))
                } catch (_: Throwable) {}
                var w = 0
                while ((ShadowVpnService.running || ShadowVpnService.starting) && w < 80) { Thread.sleep(100); w++ }
            }
            val err = WgEngine.connect(this, conf, name)
            runOnUiThread {
                if (err == null) result.success(true) else result.error("WG_FAIL", err, null)
            }
        }.start()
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

    /// الخلفية: من غير إذن الإشعارات (أندرويد 13+) إشعار النفق ما بيظهرش،
    /// وده اللي بيخلّي المستخدم حاسس إن مفيش حاجة شغالة في الخلفية.
    /// ومن غير استثناء البطارية، الشركات (شاومي/سامسونج/أوبو) بتقتل النفق لما الشاشة تقفل.
    /// بنسأل مرة واحدة بس، ولو رفض ما بنزنّش عليه كل مرة.
    private fun ensureBackgroundPermissions() {
        try {
            if (Build.VERSION.SDK_INT >= 33 &&
                checkSelfPermission("android.permission.POST_NOTIFICATIONS") != android.content.pm.PackageManager.PERMISSION_GRANTED) {
                requestPermissions(arrayOf("android.permission.POST_NOTIFICATIONS"), 200)
            }
        } catch (_: Throwable) {}
        try {
            val prefs = getSharedPreferences("shadow", MODE_PRIVATE)
            if (Build.VERSION.SDK_INT >= 23 && !prefs.getBoolean("asked_battery", false)) {
                val pm = getSystemService(android.os.PowerManager::class.java)
                if (pm != null && !pm.isIgnoringBatteryOptimizations(packageName)) {
                    prefs.edit().putBoolean("asked_battery", true).apply()
                    startActivity(Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        android.net.Uri.parse("package:$packageName")))
                }
            }
        } catch (_: Throwable) {}
    }

    private fun begin(link: String, apps: Array<String>?, dns: String?, result: MethodChannel.Result) {
        // قبل ما نشغّل النفق: إذن الإشعارات واستثناء البطارية، وإلا الاتصال بيموت في الخلفية
        ensureBackgroundPermissions()
        // نفق VPN واحد بس في نفس الوقت: لو WireGuard شغال بنقفله قبل نفق SSH
        if (WgEngine.running) WgEngine.disconnect()
        // محاولة تانية وإحنا لسه بنحاول: منبدأش واحدة تانية في ضهره.
        // بنرجّع خطأ فوراً بدل ما نستنى ١٨٠ ثانية وبعدها نبعت STOP يقتل المحاولة الأصلية.
        if (ShadowVpnService.starting && !ShadowVpnService.running) {
            result.error("BUSY", "في محاولة اتصال شغالة بالفعل. استنى تخلص أو الغيها الأول.", null)
            return
        }
        // لازم نصفّر الخطأ القديم هنا، وإلا الانتظار تحت بيقرأ خطأ المحاولة السابقة ويفشل فوراً
        ShadowVpnService.lastError = null
        ShadowVpnService.stage = ""
        val i = Intent(this, ShadowVpnService::class.java).setAction(ShadowVpnService.ACTION_START)
            .putExtra(ShadowVpnService.EXTRA_LINK, link)
            .putExtra(ShadowVpnService.EXTRA_APPS, apps)
            .putExtra(ShadowVpnService.EXTRA_DNS, dns)
        val seq = ShadowVpnService.startSeq   // رقم المحاولة اللي إحنا طالبينها
        if (Build.VERSION.SDK_INT >= 26) startForegroundService(i) else startService(i)
        // SSH ممكن ياخد لحد ~50 ثانية للمحاولة الواحدة، ومعاه إعادة محاولة تلقائية لحد 3 مرات، فالمهلة 180 ثانية
        Thread {
            var t = 0
            // استنى لحد ما المحاولة الجديدة تبدأ فعلاً. قبل كده الشرط كان بيخرج على طول
            // لو فيه نفق قديم شغال (`running`)، فمحاولة سحب حساب وإحنا متصلين كانت "تنجح"
            // فوراً من غير ما تبدأ، وبعدها الاتصال يقع من غير سبب ظاهر.
            while (t < 100 && ShadowVpnService.startSeq == seq && ShadowVpnService.lastError == null) { Thread.sleep(100); t++ }
            if (ShadowVpnService.startSeq == seq && ShadowVpnService.lastError == null) {
                runOnUiThread { result.error("VPN_FAIL", "الخدمة ما بدأتش. جرّب تاني.", null) }
                return@Thread
            }
            // بعدين استنى لحد ما المحاولة تخلص: نجحت (running) أو فشلت (lastError) أو اتلغت (starting رجعت false)
            t = 0
            while (t < 1800 && !ShadowVpnService.running && ShadowVpnService.lastError == null && ShadowVpnService.starting) { Thread.sleep(100); t++ }
            runOnUiThread {
                if (ShadowVpnService.running) result.success(true)
                else if (ShadowVpnService.lastError == null && !ShadowVpnService.starting) {
                    // اتلغت بأمره: مش فشل، ومفيش STOP يتقتل حاجة
                    result.error("CANCELLED", "اتلغى الاتصال بأمرك", null)
                } else {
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
        if (requestCode == 101) {
            val r = pendingWgResult; val c = pendingWgConf; val n = pendingWgName
            pendingWgResult = null; pendingWgConf = null; pendingWgName = null
            if (resultCode == Activity.RESULT_OK && r != null && c != null) wgBegin(c, n ?: "wg0", r)
            else r?.error("DENIED", "رفضت إذن VPN", null)
            return
        }
        if (requestCode == 100) {
            val r = pendingResult; val l = pendingLink; val ap = pendingApps; val dn = pendingDns; pendingResult = null; pendingLink = null; pendingApps = null; pendingDns = null
            if (resultCode == Activity.RESULT_OK && r != null && l != null) begin(l, ap, dn, r)
            else r?.error("DENIED", "رفضت إذن VPN", null)
        }
    }

    // عداد البيانات من نفق hev: [tx_packets, tx_bytes, rx_packets, rx_bytes]
    private fun readStats(): Map<String, Long>? {
        // عدادات WireGuard من المكتبة نفسها (tx = اللي رفعناه، rx = اللي نزّلناه)
        if (WgEngine.running) {
            val s = WgEngine.stats() ?: return null
            return mapOf("tx" to s.first, "rx" to s.second)
        }
        if (!ShadowVpnService.running) return null
        return try {
            val st = TProxyService.TProxyGetStats()
            if (st.size >= 4) mapOf("tx" to st[1], "rx" to st[3]) else null
        } catch (_: Throwable) { null }
    }

    private fun postNotification(title: String, body: String) {
        try {
            // أندرويد 13+: من غير الصلاحية الإشعار بيتبلع في صمت (الـ catch تحت مش بيشوفه).
            // بنطلبها هنا، والفحص الجاي (كل ١٠ دقايق) بيبلّغ فعلاً.
            if (Build.VERSION.SDK_INT >= 33 &&
                checkSelfPermission("android.permission.POST_NOTIFICATIONS") != android.content.pm.PackageManager.PERMISSION_GRANTED) {
                requestPermissions(arrayOf("android.permission.POST_NOTIFICATIONS"), 202)
                return
            }
            val nm = getSystemService(android.content.Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
            val chId = "shadow_update"
            if (Build.VERSION.SDK_INT >= 26) {
                if (nm.getNotificationChannel(chId) == null) {
                    nm.createNotificationChannel(android.app.NotificationChannel(chId, "تحديثات التطبيق", android.app.NotificationManager.IMPORTANCE_DEFAULT))
                }
            }
            val intent = packageManager.getLaunchIntentForPackage(packageName)
            val pi = android.app.PendingIntent.getActivity(this, 0, intent, android.app.PendingIntent.FLAG_UPDATE_CURRENT or android.app.PendingIntent.FLAG_IMMUTABLE)
            val b = if (Build.VERSION.SDK_INT >= 26) android.app.Notification.Builder(this, chId)
                    else @Suppress("DEPRECATION") android.app.Notification.Builder(this)
            nm.notify(0x5A0E, b.setContentTitle(title).setContentText(body)
                .setSmallIcon(android.R.drawable.stat_sys_download_done)
                .setContentIntent(pi).setAutoCancel(true).build())
        } catch (_: Throwable) {}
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

}


