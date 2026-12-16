package PKG

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.util.Log
import com.v2ray.ang.service.TProxyService
import go.Seq
import libv2ray.CoreCallbackHandler
import libv2ray.CoreController
import libv2ray.Libv2ray
import java.io.File

/**
 * Xray (libv2ray.aar) يشغل SOCKS على 127.0.0.1:10808
 * + hev-socks5-tunnel يحوّل TUN لـ SOCKS.
 * ⚠️ لو نسخة الـ AAR عندك مختلفة في أسماء/باراميترات (initCoreEnv / newCoreController / startLoop)
 * عدّل الأسطر المعلّمة [AAR] بس.
 */
class ShadowVpnService : VpnService() {
    companion object {
        const val ACTION_START = "shadow.START"
        const val ACTION_STOP = "shadow.STOP"
        const val EXTRA_LINK = "link"
        const val EXTRA_APPS = "apps"
        const val EXTRA_DNS = "dns"
        @Volatile var running = false
        @Volatile var starting = false
        @Volatile var lastError: String? = null
        @Volatile var stage: String = ""
        @Volatile var diag: String = ""
        // إعادة الاتصال تلقائياً لو النفق وقع أو الشبكة اتقطعت (بيتغيّر من الزرار في التطبيق)
        @Volatile var autoReconnect = true
        // ضغط البيانات داخل نفق SSH (بيسرّع التصفح)
        @Volatile var compress = true
        // حل الأسماء عند العميل من خلال النفق (زي NetMod)
        @Volatile var tunnelDns = true
    }

    private var tun: ParcelFileDescriptor? = null
    private var core: CoreController? = null
    private var ssh: SshEngine? = null
    @Volatile private var sshLink = ""
    @Volatile private var fatalMsg: String? = null     // خطأ مفيش فايدة من إعادة المحاولة بعده (باسورد غلط...)
    @Volatile private var lastAttempt = ""
    @Volatile private var forceReconnect = false
    @Volatile private var fastOk = true     // بعد أول فشل بنرجع للشفرات الافتراضية
    private var netCb: ConnectivityManager.NetworkCallback? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> { stopAll(); return START_NOT_STICKY }
            ACTION_START -> {
                startFg()
                val link = intent.getStringExtra(EXTRA_LINK) ?: run { stopAll(); return START_NOT_STICKY }
                if (starting || running) return START_NOT_STICKY   // اتصال شغال بالفعل: منبدأش واحد تاني فوقه
                starting = true; lastError = null; stage = "جاري التحضير..."
                allowedApps = intent.getStringArrayExtra(EXTRA_APPS)
                dnsPref = intent.getStringExtra(EXTRA_DNS)?.takeIf { it.isNotBlank() }
                Thread { start(link) }.start()
            }
        }
        return START_NOT_STICKY
    }

    // فيه شبكة فعلية (واي فاي / داتا) غير نفق الـ VPN نفسه؟
    private fun hasUnderlyingNetwork(): Boolean = try {
        val cm = getSystemService(ConnectivityManager::class.java)
        cm.allNetworks.any { n ->
            val c = cm.getNetworkCapabilities(n)
            c != null && c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) && !c.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
        }
    } catch (_: Throwable) { true } // لو الفحص نفسه فشل ما نمنعش الاتصال

    // رسالة خطأ مفهومة بدل نص الاستثناء الخام
    private fun friendly(e: Throwable): String {
        val m = e.message ?: ""
        // رسايلنا إحنا (IllegalStateException) بتتعرض زي ما هي من غير اسم الكلاس
        if (e is IllegalStateException && m.isNotBlank()) return m
        return when {
            (e is UnsatisfiedLinkError || e is NoClassDefFoundError || e is ExceptionInInitializerError) ->
                "مكتبة النفق (hev) مش متوافقة مع التطبيق.\n[${e.javaClass.simpleName}] $m" +
                (e.cause?.let { "\nالسبب: ${it.javaClass.simpleName}: ${it.message}" } ?: "")
            e is java.net.UnknownHostException -> "مش قادر يوصل لعنوان السيرفر (DNS). اتأكد من النت أو من العنوان."
            e is java.net.SocketTimeoutException || m.contains("timed out", true) || m.contains("timeout", true) ->
                "انتهت مهلة الاتصال بالسيرفر. اتأكد إن بيانات الموبايل شغالة، وإن الـ Host/SNI/Payload صح."
            e is java.net.ConnectException || m.contains("refused", true) -> "السيرفر رفض الاتصال. اتأكد من البورت والعنوان."
            m.contains("Auth fail", true) || m.contains("Auth cancel", true) -> "اسم المستخدم أو الباسورد غلط (فشل مصادقة SSH)."
            m.contains("Algorithm negotiation", true) -> "السيرفر بيستخدم خوارزميات تشفير مش مدعومة."
            m.contains("closed by foreign host", true) ->
                "السيرفر قفل الاتصال أثناء التفاوض. الـ Payload أو الـ SNI مش مقبول، أو الحساب منتهي/محظور مؤقتاً (جرّب بعد شوية)." +
                    (if (m.contains(" | ")) "\nتفاصيل: " + m.substringAfter(" | ") else "")
            m.contains("Connection reset", true) || m.contains("EOF", true) || m.contains("eof") ->
                "السيرفر قفل الاتصال. غالباً الـ Payload أو الـ SNI مش مقبول عند الشبكة."
            e is javax.net.ssl.SSLException -> "فشل TLS (الـ SNI أو البورت مش مناسب): $m"
            else -> "${e.javaClass.simpleName}: ${if (m.isBlank()) "-" else m}"
        }
    }

    @Volatile private var allowedApps: Array<String>? = null
    @Volatile private var dnsPref: String? = null

    private fun start(link: String) {
        try {
            val isSsh = link.startsWith("ssh://")
            sshLink = link
            fastOk = true
            if (isSsh) {
                var ok = false
                if (!hasUnderlyingNetwork()) {
                    if (!autoReconnect) throw IllegalStateException("مفيش شبكة. شغّل بيانات الموبايل أو الواي فاي، أو فعّل إعادة الاتصال التلقائي عشان يوصّل أول ما الشبكة ترجع.")
                    stage = "مفيش شبكة دلوقتي، هيتوصّل أول ما ترجع"
                } else {
                    val maxTry = 3
                    var attempt = 0
                    while (!ok && attempt < maxTry) {
                        attempt++
                        stage = if (attempt == 1) "جاري الاتصال بالسيرفر..." else "إعادة المحاولة $attempt/$maxTry..."
                        ok = trySsh(link)
                        if (ok || fatalMsg != null) break
                        if (attempt < maxTry) Thread.sleep(attempt * 2000L)   // استنى شوية عشان السيرفر ما يحظرناش لو الاتصالات سريعة ورا بعض
                    }
                    // مع إعادة الاتصال التلقائي: لو المحاولة الأولى فشلت (مش لسبب نهائي) نكمّل ونعيد المحاولة في الخلفية
                    if (!ok && (!autoReconnect || fatalMsg != null)) {
                        throw IllegalStateException(fatalMsg ?: "$lastAttempt بعد $maxTry محاولات. غالباً الباقة خلصت أو الحساب مانع التمرير، أو الـ Payload/SNI مش مقبول.")
                    }
                }
            } else {
                stage = "تشغيل نواة Xray..."
                val config = LinkParser.toXrayConfig(link, dnsPref ?: "1.1.1.1")
                Seq.setContext(applicationContext)
                Libv2ray.initCoreEnv(filesDir.absolutePath, "shadow-key")                       // [AAR]
                core = Libv2ray.newCoreController(object : CoreCallbackHandler {                // [AAR]
                    override fun startup(): Long = 0
                    override fun shutdown(): Long = 0
                    override fun onEmitStatus(l: Long, s: String?): Long { Log.d("Xray", "$l $s"); return 0 }
                })
                core!!.startLoop(config, 0)                                                      // [AAR]
                Thread.sleep(600)
            }

            stage = "إنشاء النفق..."
            // SSH ما بيدعمش UDP، فالـ DNS بيتحوّل لأسماء عن طريق mapdns في hev
            val dns = if (isSsh) "198.18.0.2" else (dnsPref ?: "1.1.1.1")
            val b = Builder().setSession("Shadow Tunnel Plus").setMtu(1500)
                .addAddress("198.18.0.1", 32).addRoute("0.0.0.0", 0)
                .addDnsServer(dns)
            if (!isSsh) b.addDnsServer(if (dns == "8.8.8.8") "1.1.1.1" else "8.8.8.8")
            // SSH: سوكيت النفق بس هو المحمي (protect)، فباقي ترافيك التطبيق (الدردشة والتحديثات) بيعدّي من النفق زي NetMod.
            // Xray: سوكتاته جوه النواة ومينفعش نحميها، فالتطبيق كله بره النفق لمنع الحلقة.
            val picked = allowedApps?.filter { it != packageName }.orEmpty()
            if (picked.isNotEmpty()) {
                // تسريع الألعاب: التطبيقات المختارة بس هي اللي بتعدّي من النفق، والباقي (والتطبيق نفسه) مباشر
                var added = 0
                for (a in picked) try { b.addAllowedApplication(a); added++ } catch (_: Exception) {}
                if (added == 0) throw IllegalStateException("مفيش ولا لعبة من اللي اخترتها مثبّتة على الجهاز")
            } else if (!isSsh) b.addDisallowedApplication(packageName)
            tun = b.establish() ?: throw IllegalStateException("فشل إنشاء النفق (الإذن؟)")

            val cfg = File(filesDir, "tun.yml")
            val yml = StringBuilder("tunnel:\n  mtu: 1500\n  ipv4: 198.18.0.1\nsocks5:\n  port: ${LinkParser.SOCKS_PORT}\n  address: 127.0.0.1\n")
            // mapdns بيرد على استعلامات DNS للعناوين اللي جوه الـ range اللي تحته بس.
            // الـ range كان 100.64.0.0/10 والجهاز مأخد 198.18.0.2 كـ DNS، يعني الاستعلام كان بيعدّي
            // من النفق ومحدش بيرد عليه (النت يفتح بالـ IP ويفشل بالأسماء).
            if (isSsh) yml.append("mapdns:\n  address: 198.18.0.2\n  port: 53\n  network: 198.18.0.0\n  netmask: 255.255.0.0\n  cache-size: 10000\n")
            else yml.append("  udp: 'udp'\n")
            // ضبط hev: بافر TCP أكبر ومهل معقولة = سرعة تنزيل أعلى وثبات أحسن
            yml.append("misc:\n  tcp-buffer-size: 65536\n  connect-timeout: 8000\n  tcp-read-write-timeout: 120000\n  log-level: warn\n")
            cfg.writeText(yml.toString())
            TProxyService.TProxyStartService(cfg.absolutePath, tun!!.fd)
            stage = "متصل"
            running = true
            starting = false
            if (isSsh) supervisor()
        } catch (e: Throwable) {
            Log.e("ShadowVpn", "start failed", e)
            lastError = friendly(e)
            stopAll()
        }
    }

    // محاولة اتصال SSH كاملة (اتصال + مصادقة + فحص تمرير). بترجّع true لو النفق شغّال فعلاً.
    private fun trySsh(link: String): Boolean {
        fatalMsg = null
        val eng = SshEngine(link, { stage = it }, { sk -> protect(sk) }, fastOk, compress && fastOk, dnsPref ?: "1.1.1.1", tunnelDns)
        try { eng.start() } catch (e: Throwable) {
            fastOk = false
            try { eng.stop() } catch (_: Throwable) {}
            val m = e.message ?: ""
            lastAttempt = friendly(e)
            // باسورد غلط أو السيرفر رد HTTP على الـ Payload (400/403...): الإعادة مش هتغيّر حاجة،
            // فبنوقف على طول بدل 3 محاولات عبثية و6 ثواني انتظار.
            if (m.contains("Auth", true) || e is IllegalArgumentException || e is IllegalStateException) fatalMsg = lastAttempt
            return false
        }
        ssh = eng
        stage = "فحص النفق..."
        if (eng.selfTestBlocking()) return true
        fastOk = false
        lastAttempt = "السيرفر اتصل بس مش بيمرّر الترافيك (${eng.selfTestText})"
        try { eng.stop() } catch (_: Throwable) {}
        ssh = null
        return false
    }

    private fun registerNetCb() {
        try {
            val cm = getSystemService(ConnectivityManager::class.java)
            val cb = object : ConnectivityManager.NetworkCallback() {
                // شبكة اتفصلت (مثلاً قفلت الداتا): نجبر إعادة اتصال بدل ما نستنى مهلة SSH
                override fun onLost(network: android.net.Network) { if (running) forceReconnect = true }
            }
            cm.registerNetworkCallback(NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN).build(), cb)
            netCb = cb
        } catch (_: Throwable) {}
    }

    private fun unregisterNetCb() {
        try { netCb?.let { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(it) } } catch (_: Throwable) {}
        netCb = null
    }

    // بيراقب نفق SSH: لو وقع أو الشبكة اتقطعت بيعيد الاتصال لوحده (من غير ما يقفل الـ VPN) لحد ما يرجع
    private fun supervisor() {
        registerNetCb()
        Thread {
            var backoff = 2000L
            while (running) {
                try { Thread.sleep(2000) } catch (_: InterruptedException) { break }
                val s = ssh
                if (s != null && s.isAlive() && !forceReconnect) { diag = s.diag(); backoff = 2000L; continue }
                if (!autoReconnect) {
                    lastError = "انقطع نفق SSH (الشبكة أو السيرفر). اضغط Connect تاني."
                    stopAll(); return@Thread
                }
                forceReconnect = false
                try { s?.stop() } catch (_: Throwable) {}
                ssh = null
                if (!hasUnderlyingNetwork()) { stage = "مفيش شبكة، مستنّي رجوعها..."; diag = stage; continue }
                stage = "انقطع النفق، بيعيد الاتصال..."; diag = stage
                if (trySsh(sshLink)) { stage = "متصل"; backoff = 2000L; continue }
                val fm = fatalMsg
                if (fm != null) { lastError = fm; stopAll(); return@Thread }
                diag = "فشلت إعادة الاتصال: $lastAttempt\nمحاولة تانية بعد ${backoff / 1000} ثانية..."
                try { Thread.sleep(backoff) } catch (_: InterruptedException) { break }
                backoff = minOf(backoff * 2, 20000L)
            }
        }.start()
    }

    private fun stopAll() {
        running = false
        starting = false
        diag = ""
        if (lastError == null) stage = ""   // الخطأ بيفضل ظاهر للتطبيق لحد ما يقراه
        try { TProxyService.TProxyStopService() } catch (_: Throwable) {}
        try { core?.stopLoop() } catch (_: Throwable) {}
        core = null
        unregisterNetCb()
        try { ssh?.stop() } catch (_: Throwable) {}
        ssh = null
        try { tun?.close() } catch (_: Throwable) {}
        tun = null
        stopForeground(true)
        stopSelf()
    }

    override fun onRevoke() { stopAll() }
    override fun onDestroy() { stopAll(); super.onDestroy() }

    private fun startFg() {
        val ch = "shadow_vpn"
        // Notification.Builder(ctx, channelId) موجود من أندرويد 8 بس، و minSdk هنا 24.
        // على أندرويد 7 كانت بترمي NoSuchMethodError والتطبيق يقفل أول ما تدوس Connect.
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java)
                .createNotificationChannel(NotificationChannel(ch, "VPN", NotificationManager.IMPORTANCE_LOW))
            Notification.Builder(this, ch)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val pi = PendingIntent.getActivity(this, 0, packageManager.getLaunchIntentForPackage(packageName),
            PendingIntent.FLAG_IMMUTABLE)
        val n = builder.setContentTitle("Shadow Tunnel Plus")
            .setContentText("متصل").setSmallIcon(android.R.drawable.ic_lock_lock).setContentIntent(pi).build()
        if (Build.VERSION.SDK_INT >= 34) startForeground(1, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        else startForeground(1, n)
    }
}
