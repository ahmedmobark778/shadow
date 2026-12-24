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
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.PowerManager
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
        // سبب آخر انقطاع (وقت ما كان شغال، وسكوت قد إيه) — بيتعرض في التشخيص وبيتبعت في السجل
        @Volatile var lastDrop: String = ""
        // عدد مرات الانقطاع في الجلسة الحالية (بيتعرض في التشخيص)
        @Volatile var drops: Int = 0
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
    private var wakeLock: PowerManager.WakeLock? = null
    // وقت ما النفق قام فعلاً (نعرف بيه إذا كان وقع بسرعة)، وآخر خطة نجحت
    @Volatile private var connectedAt = 0L
    @Volatile private var goodLabel = ""
    // خطة وقعت في أقل من دقيقتين: منبدأش بيها المرة الجاية
    @Volatile private var avoidPlan = ""

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> { stopAll(); return START_NOT_STICKY }
            ACTION_START -> {
                startFg()
                lastDrop = ""   // محاولة جديدة = سطر انقطاع فاضي (كان بيفضل من المحاولة اللي قبلها)
                val link = intent.getStringExtra(EXTRA_LINK) ?: run { stopAll(); return START_NOT_STICKY }
                if (starting) return START_NOT_STICKY   // محاولة شغالة بالفعل: منبدأش واحدة فوقها
                if (running) {
                    // نفق قديم لسه شغال (التطبيق اتقفل أو اتقتل قبل ما يقفله). قبل كده كنا
                    // بنرفض الأمر بصمت، والتطبيق كان يفتكر إنه اتصل وهو لسه على النفق الميت
                    // القديم — وده اللي كان بيخلي أي محاولة جديدة "مش بتشتغل خالص".
                    Log.w("ShadowVpn", "stale tunnel still running — clearing it before the new attempt")
                    lastDrop = "كان فيه نفق قديم شغال — قفلته قبل المحاولة الجديدة"
                    try { stopAll(stopSelfToo = false) } catch (_: Throwable) {}
                    try { Thread.sleep(400) } catch (_: InterruptedException) {}
                }
                starting = true; lastError = null; stage = "جاري التحضير..."
                allowedApps = intent.getStringArrayExtra(EXTRA_APPS)
                dnsPref = intent.getStringExtra(EXTRA_DNS)?.takeIf { it.isNotBlank() }
                Thread { start(link) }.start()
            }
        }
        return START_NOT_STICKY
    }

    // عنوان السيرفر الحقيقي: بيتحل من الشبكة الحقيقية (مش من النفق) وبيتكاش.
    // التطبيق نفسه جوه النفق، فمحلّل النظام بيرجّع عنوان وهمي من 198.18.0.0/15،
    // وأي إعادة اتصال كانت بتفشل على «عنوان السيرفر: 198.18.0.22» وتقعد ٩٠ ثانية على الفاضي.
    private val resolvedIps = java.util.concurrent.ConcurrentHashMap<String, String>()

    private fun resolveRealAddress(host: String): String? {
        resolvedIps[host]?.let { return it }
        return try {
            val cm = getSystemService(ConnectivityManager::class.java)
            var found: String? = null
            for (n in cm.allNetworks) {
                val caps = cm.getNetworkCapabilities(n) ?: continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
                try {
                    val a = n.getAllByName(host).firstOrNull { it is java.net.Inet4Address }
                    if (a != null) { found = a.hostAddress; break }
                } catch (_: Throwable) {}
            }
            if (found != null) resolvedIps[host] = found!!
            found
        } catch (_: Throwable) { null }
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
        // رد الـ Payload مرفوض (400/403/5xx من السيرفر أو البروكسي): مؤقت، والتطبيق بيعيد لوحده
        if (e is SshEngine.PayloadRejected)
            return "السيرفر أو البروكسي رفض طلب الـ Payload.\n👉 ده رد مؤقت — التطبيق بيعيد المحاولة لوحده. لو فضل كده: جرّب بايلود تاني، أو اتصال من غير بروكسي.\n" + m.take(300)
        return when {
            (e is UnsatisfiedLinkError || e is NoClassDefFoundError || e is ExceptionInInitializerError) ->
                "مكتبة النفق (hev) مش متوافقة مع التطبيق.\n[${e.javaClass.simpleName}] $m" +
                (e.cause?.let { "\nالسبب: ${it.javaClass.simpleName}: ${it.message}" } ?: "")
            e is java.net.UnknownHostException ->
                "مش قادر يوصل لعنوان السيرفر (DNS).\n👉 اتأكد إن فيه نت، وإن اسم السيرفر مكتوب صح، أو جرّب تغيّر الـ DNS من الإعدادات."
            e is java.net.SocketTimeoutException || m.contains("timed out", true) || m.contains("timeout", true) ->
                "انتهت مهلة الاتصال بالسيرفر.\n👉 الشبكة بطيئة أو السيرفر مش بيرد: جرّب بورت تاني (22 أو 443) أو من غير SSL."
            e is java.net.ConnectException || m.contains("refused", true) ->
                "السيرفر رفض الاتصال على البورت ده.\n👉 البورت مقفول: جرّب 22 أو 443، واتأكد إن العنوان مكتوب صح."
            m.contains("Auth fail", true) || m.contains("Auth cancel", true) ->
                "اسم المستخدم أو الباسورد غلط (فشل مصادقة SSH).\n👉 صحّح اليوزر والباسورد في الكونفج من لوحة الأدمن."
            m.contains("Algorithm negotiation", true) ->
                "السيرفر بيستخدم خوارزميات تشفير مش مدعومة.\n👉 كلّم صاحب السيرفر يفعّل ssh-rsa / group14-sha1، أو جرّب سيرفر تاني."
            m.contains("closed by foreign host", true) ->
                "السيرفر قفل الاتصال أثناء التفاوض. الـ Payload أو الـ SNI مش مقبول، أو الحساب منتهي/محظور مؤقتاً.\n👉 جرّب بايلود تاني، أو غيّر الـ SNI، أو استنى شوية لو الحساب عليه حد." +
                    (if (m.contains(" | ")) "\nتفاصيل: " + m.substringAfter(" | ") else "")
            m.contains("Connection reset", true) || m.contains("EOF", true) || m.contains("eof") ->
                "السيرفر قفل الاتصال. غالباً الـ Payload أو الـ SNI مش مقبول عند الشبكة.\n👉 جرّب وضع SSL، أو بايلود WebSocket، أو بورت تاني."
            e is javax.net.ssl.SSLException ->
                "فشل TLS (الـ SNI أو البورت مش مناسب): $m\n👉 جرّب SNI تاني، أو وضع Payload بدون SSL."
            else -> "${e.javaClass.simpleName}: ${if (m.isBlank()) "-" else m}\n👉 جرّب تشغيل الاتصال تاني؛ لو اتكرر ابعت الرسالة دي زي ما هي."
        }
    }

    // ---------- إصلاح ذاتي للاتصال ----------
    // لما الاتصال يفشل، بدل ما نقول "فشل" وخلاص: بنحدد السبب من نوع الاستثناء، وبنجرّب بدائل
    // منطقية بالترتيب (من غير الطلب التمهيدي -> بايلود WebSocket -> SSL/بدون SSL على البورت التاني).
    private data class Attempt(val label: String, val link: String)

    private fun payloadReqs(p: String): List<String> =
        p.split(Regex("(?i)\\[crlf\\]\\s*\\[crlf\\]")).map { it.trim() }.filter { it.isNotEmpty() }

    // [withProxy=false] = اتصال مباشر بالسيرفر من غير نفق البروكسي (التبديل التلقائي)
    private fun mkLink(u: Uri, mode: String, payload: String, port: Int, withProxy: Boolean = true): String {
        val sb = StringBuilder("ssh://")
        if (!u.encodedUserInfo.isNullOrEmpty()) sb.append(u.encodedUserInfo).append('@')
        sb.append(u.host).append(':').append(port)
        sb.append("?mode=").append(Uri.encode(mode))
        val sni = u.getQueryParameter("sni") ?: ""
        if (sni.isNotBlank()) sb.append("&sni=").append(Uri.encode(sni))
        if (payload.isNotBlank()) sb.append("&payload=").append(Uri.encode(payload))
        val proxy = u.getQueryParameter("proxy") ?: ""
        if (withProxy && proxy.contains(":")) sb.append("&proxy=").append(Uri.encode(proxy))
        return sb.toString()
    }

    private fun buildAttempts(link: String): List<Attempt> {
        val u = Uri.parse(link)
        val host = u.host ?: return listOf(Attempt("الاتصال الأصلي", link))
        val mode = u.getQueryParameter("mode") ?: "ssl"
        val payload = u.getQueryParameter("payload") ?: ""
        val port = if (u.port > 0) u.port else 22
        val reqs = payloadReqs(payload)
        val out = ArrayList<Attempt>()
        out.add(Attempt("الاتصال الأصلي", link))
        val keep = payload.ifBlank { reqs.lastOrNull() ?: "" }
        val plainMode = if (keep.isBlank()) "direct" else "payload"
        val sslMode = if (keep.isBlank()) "ssl" else "ssl_payload"
        val isSsl = mode.contains("ssl")
        fun add(label: String, l: String) { if (out.none { it.link == l }) out.add(Attempt(label, l)) }
        // 0) التبديل التلقائي من غير بروكسي: كتير من السيرفرات بتقبل اتصال مباشر على نفس البورت،
        //    ونفق البروكسي ساعتها بيكون هو سبب البطء أو الفشل. بنجرّب المباشر الأول قبل أي بديل تاني.
        val hasProxy = (u.getQueryParameter("proxy") ?: "").contains(":")
        if (hasProxy) {
            add("من غير بروكسي (مباشر على $port)", mkLink(u, if (isSsl) "ssl" else "direct", "", port, withProxy = false))
            add("من غير بروكسي + بايلود", mkLink(u, if (isSsl) "ssl_payload" else "payload", keep, port, withProxy = false))
        }
        // 1) من غير الطلب التمهيدي: آخر طلب بس (طلب النفق) — نفس البورت ونفس الوضع
        if (reqs.size >= 2) add("بدون الطلب التمهيدي", mkLink(u, mode, reqs.last(), port))
        // 2) نفس البورت بالوضع التاني — بس لو البورت ينفع للوضع ده فعلاً
        //    (SSL على بورت 80 محاولة مضمونة الفشل، والعكس صحيح)
        val tlsPorts = setOf(443, 8443, 2053, 2083, 2087, 2096)
        val plainPorts = setOf(80, 8080)
        if (isSsl) {
            if (port !in plainPorts) add("بدون SSL على $port", mkLink(u, plainMode, keep, port))
        } else {
            if (port in tlsPorts) add("SSL على $port", mkLink(u, sslMode, keep, port))
        }
        // 3) البورت التاني بالوضع المناسب له
        if (isSsl) add("بدون SSL على 80", mkLink(u, plainMode, keep, 80))
        else add("SSL على 443", mkLink(u, sslMode, keep, 443))
        // 4) بايلود WebSocket على نفس البورت
        if (!payload.contains("websocket", true)) {
            val ws = "GET / HTTP/1.1[crlf]Host: [host][crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf]User-Agent: [ua][crlf][crlf]"
            add("بايلود WebSocket", mkLink(u, if (isSsl) "ssl_payload" else "payload", ws, port))
        }
        // لو تركيبة نجحت قبل كده، نبدأ بيها المرة الجاية
        val good = try { getSharedPreferences("shadow", MODE_PRIVATE).getString("good_plan", "") ?: "" } catch (_: Throwable) { "" }
        val gi = out.indexOfFirst { it.label == good }
        if (gi > 0) {
            val g = out.removeAt(gi)
            // خطة وقعت بسرعة المرة اللي فاتت: بتتأخر لآخر القايمة بدل ما نبدأ بيها تاني
            if (good.isNotEmpty() && good == avoidPlan) out.add(g) else out.add(0, g)
        }
        return out
    }

    private fun rememberGood(label: String) {
        goodLabel = label
        try { getSharedPreferences("shadow", MODE_PRIVATE).edit().putString("good_plan", label).apply() } catch (_: Throwable) {}
    }

    // بيربط بـ SSH عن طريق خطة المحاولات. بيرجّع true لو النفق قام.
    // كل محاولة بتتسجّل بخطئها، فالرسالة النهائية بتوريك فين المشكلة بالظبط مش آخر خطأ بس.
    private fun connectWithPlan(link: String): Boolean {
        val plan = buildAttempts(link)
        val tried = ArrayList<String>()
        val started = System.currentTimeMillis()
        for ((i, at) in plan.withIndex()) {
            stage = if (i == 0) "جاري الاتصال بالسيرفر..." else "محاولة تانية: ${at.label}..."
            if (trySsh(at.link)) {
                rememberGood(at.label)
                connectedAt = System.currentTimeMillis()
                if (i > 0) { lastError = null; stage = "متصل (بعد: ${at.label})" }
                return true
            }
            tried.add(at.label + ": " + (lastAttempt.lineSequence().firstOrNull() ?: "فشل").take(140))
            if (fatalMsg != null) break
            // ميزانية كلية للخطة: بدل ما التطبيق يفضل دقيقة وهو بيجرّب، بنقف ونقول الحقيقة
            if (System.currentTimeMillis() - started > 75_000) break
            // 900 مللي كانت بتضيّع ~4 ثواني في الخطة كلها. الثلاث محاولات بتفشل بسرعة أصلاً
            // (كل واحدة ليها مهلة TCP/TLS/SSH خاصة بيها)، فالتأخير بينهم ماله لازمة.
            if (i < plan.size - 1) { try { Thread.sleep(250) } catch (_: InterruptedException) {} }
        }
        if (tried.size > 1) {
            val block = "جرّبت بالترتيب:\n" + tried.mapIndexed { i, s -> "${i + 1}) $s" }.joinToString("\n")
            if (fatalMsg != null) fatalMsg = fatalMsg + "\n\n" + block else lastAttempt = block
        }
        return false
    }

    @Volatile private var allowedApps: Array<String>? = null
    @Volatile private var dnsPref: String? = null

    private fun start(link: String) {
        try {
            val isSsh = link.startsWith("ssh://")
            sshLink = link
            fastOk = true
            if (isSsh) {
                // قاعدة الاتصال الأول: التطبيق مش بيقول "متصل" غير لما جلسة SSH تكون قايمة فعلاً.
                // قبل كده كان بيطلع الـ TUN حتى لو كل المحاولات فشلت (طول ما autoReconnect شغال)،
                // فيبقى شكله متصل ومفيش أي حاجة بتوصّل الترافيك = "متصل ومفيش نت".
                // 90 ثانية + أطول خطة (75 ثانية) = أقل من مهلة MainActivity (180 ثانية)،
                // فالمستخدم بيشوف سبب حقيقي بدل "انتهت المهلة".
                val deadline = System.currentTimeMillis() + 90_000L
                var round = 0
                while (true) {
                    if (!hasUnderlyingNetwork()) {
                        stage = "مفيش شبكة، مستنّي رجوعها..."
                        if (!autoReconnect || System.currentTimeMillis() > deadline)
                            throw IllegalStateException("مفيش شبكة. شغّل الواي فاي أو الداتا، أو فعّل إعادة الاتصال التلقائي عشان يوصّل أول ما الشبكة ترجع.")
                        Thread.sleep(2000); continue
                    }
                    if (round > 0 && System.currentTimeMillis() > deadline)
                        throw IllegalStateException((if (lastAttempt.isBlank()) "السيرفر مش بيرد." else lastAttempt) +
                            "\n\nمقدرتش أفتح النفق في دقيقة ونص. جرّب سيرفر تاني أو شبكة تانية.")
                    round++
                    stage = if (round == 1) "جاري الاتصال بالسيرفر..." else "السيرفر ما ردّش، بحاول تاني ($round)..."
                    if (connectWithPlan(link)) break
                    if (fatalMsg != null) throw IllegalStateException(fatalMsg)
                    Thread.sleep(1500)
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
            val b = Builder().setSession("Shadow Tunnel Plus").setMtu(1400)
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
            // المشاركة على نقطة الاتصال: لما تكون مفتوحة، البروكسي بيسمع على كل الواجهات
            // بدل 127.0.0.1 عشان الأجهزة اللي على النقطة تقدر توصله. مقفولة افتراضياً.
            val shareOn = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
                .getString("flutter.pref:share", "0") == "1"
            val bindAddr = if (shareOn) "0.0.0.0" else "127.0.0.1"
            val yml = StringBuilder("tunnel:\n  mtu: 1400\n  ipv4: 198.18.0.1\nsocks5:\n  port: ${LinkParser.SOCKS_PORT}\n  address: $bindAddr\n")
            // mapdns بيرد على استعلامات DNS للعناوين اللي جوه الـ range اللي تحته بس.
            // الـ range كان 100.64.0.0/10 والجهاز مأخد 198.18.0.2 كـ DNS، يعني الاستعلام كان بيعدّي
            // من النفق ومحدش بيرد عليه (النت يفتح بالـ IP ويفشل بالأسماء).
            if (isSsh) yml.append("mapdns:\n  address: 198.18.0.2\n  port: 53\n  network: 198.18.0.0\n  netmask: 255.255.0.0\n  cache-size: 10000\n")
            else yml.append("  udp: 'udp'\n")
            // ضبط hev: بافر TCP أكبر ومهل معقولة = سرعة تنزيل أعلى وثبات أحسن
            // tcp-read-write-timeout كان 120 ثانية: أي اتصال ساكت دقيقتين (تاب مفتوح، websocket، لعبة) كان بيتقفل.
            // بقى 10 دقايق، والبافر والكونكت تايموت اتوسّعوا عشان الشبكة البطيئة. الـ MTU بقى 1400 فوق وتحت
            // لأن 1500 + هيدرات SSH/TCP بتعمل تجزئة، والشبكات المحمولة بترمي الأجزاء دي فيقف التحميل.
            // بافر أكبر بكتير: على شبكة بخطوة 300-600ms البافر الصغير هو اللي بيحدد السرعة، مش البروتوكول.
            // البافر بيتحدد على حسب رام الجهاز: 128 ميجا على الأجهزة الكبيرة، وأقل على الصغيرة
            // عشان مايحصلش OOM على موبايلات 32-بت برام 2 جيجا.
            val ramGb = try {
                val mi = android.app.ActivityManager.MemoryInfo()
                (getSystemService(android.content.Context.ACTIVITY_SERVICE) as android.app.ActivityManager).getMemoryInfo(mi)
                mi.totalMem / (1024L * 1024L * 1024L)
            } catch (_: Throwable) { 4L }
            // البافر بيتحدد من رام الجهاز بس — مفيش مفتاح للمستخدم يغيّره.
            // القيم دي هي نفسها اللي كانت بتدي السرعة الأحسن على SSH.
            val tcpBuf = when {
                ramGb >= 6L -> 134217728   // 128 MB
                ramGb >= 4L -> 100663296   // 96 MB
                ramGb >= 3L -> 67108864    // 64 MB
                else -> 33554432           // 32 MB
            }
            yml.append("misc:\n  tcp-buffer-size: $tcpBuf\n  connect-timeout: 15000\n  tcp-read-write-timeout: 600000\n  log-level: warn\n")
            cfg.writeText(yml.toString())
            TProxyService.TProxyStartService(cfg.absolutePath, tun!!.fd)
            // الترتيب مهم: الحالة الأول، وبعدها كلمة "متصل" — عشان الواجهة ما تقولش
            // "متصل" وإحنا لسه في نص المصادقة
            running = true
            stage = "متصل"
            holdWake()
            starting = false
            if (isSsh) supervisor()
        } catch (e: Throwable) {
            Log.e("ShadowVpn", "start failed", e)
            // المرحلة اللي وقف عندها: أهم سطر في تشخيص البايلود
            val at = stage.takeIf { it.isNotBlank() && it != "متصل" }?.let { "وقف عند مرحلة: «$it»\n" } ?: ""
            lastError = at + friendly(e)
            stopAll()
        }
    }

    // محاولة اتصال SSH كاملة (اتصال + مصادقة + فحص تمرير). بترجّع true لو النفق شغّال فعلاً.
    private fun trySsh(link: String): Boolean {
        fatalMsg = null
        val eng = SshEngine(link, { stage = it }, { sk -> protect(sk) }, fastOk, compress && fastOk, dnsPref ?: "1.1.1.1", tunnelDns, ::resolveRealAddress)
        // مهلة صارمة للمحاولة الواحدة: سيرفر بيقبل TCP وبيسكت في نص المصادقة كان
        // بيسيب المحاولة معلّقة للأبد والواجهة على "جاري الاتصال" لحد ما يقفل التطبيق.
        // بنشغّل المحاولة في ثريد، ولو عدّت المهلة بنقفل السوكيت ونعتبرها فاشلة ونكمّل للي بعدها.
        val finished = java.util.concurrent.atomic.AtomicBoolean(false)
        var failure: Throwable? = null
        Thread {
            try { eng.start() } catch (e: Throwable) { failure = e } finally { finished.set(true) }
        }.apply { isDaemon = true }.start()
        val deadline = System.currentTimeMillis() + 45_000L
        while (!finished.get() && System.currentTimeMillis() < deadline) {
            try { Thread.sleep(100) } catch (_: InterruptedException) { break }
        }
        if (!finished.get()) {
            fastOk = false
            try { eng.stop() } catch (_: Throwable) {}   // بيقفل السوكيت وبيوقف المحاولة
            lastAttempt = "مهلة: السيرفر ما خلّصش مصادقة SSH في 45 ثانية"
            return false
        }
        val e = failure
        if (e != null) {
            fastOk = false
            try { eng.stop() } catch (_: Throwable) {}
            val m = e.message ?: ""
            // المرحلة + تفاصيل المحرك (الطلب اللي اتبعت، رد السيرفر، التوكنات المجهولة).
            // من غيرهم «البايلود مش بيتصل» بيفضل لغز؛ بيهم بنعرف هو وقع فين بالظبط.
            val at = stage.takeIf { it.isNotBlank() && it != "متصل" }?.let { "وقف عند مرحلة: «$it»\n" } ?: ""
            val det = try { eng.diag() } catch (_: Throwable) { "" }
            lastAttempt = at + friendly(e) + (if (det.isBlank()) "" else "\n" + det.take(600))
            // نهائي بس: مصادقة/باسورد غلط، أو إعداد غلط (بايلود ناقص، لينك ناقص).
            // رد الـ Payload المرفوض بقى PayloadRejected (مؤقت)، فإعادة الاتصال بتعيد المحاولة
            // بباك أوف بدل ما النفق يقفل ويستنى المستخدم يدوس Connect.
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

    // wake lock: من غير كده الأندرويد بينيم الجهاز والنفق بيموت في الخلفية (دوز/سكرين مقفول)
    private fun holdWake() {
        try {
            if (wakeLock?.isHeld == true) return
            val pm = getSystemService(PowerManager::class.java)
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "shadow:tunnel").apply { setReferenceCounted(false) }
            wakeLock?.acquire()
        } catch (_: Throwable) {}
    }

    private fun dropWake() {
        try { if (wakeLock?.isHeld == true) wakeLock?.release() } catch (_: Throwable) {}
        wakeLock = null
    }

    private fun registerNetCb() {
        try {
            val cm = getSystemService(ConnectivityManager::class.java)
            val cb = object : ConnectivityManager.NetworkCallback() {
                // شبكة اتفصلت (مثلاً قفلت الداتا): نجبر إعادة اتصال بدل ما نستنى مهلة SSH
                override fun onLost(network: android.net.Network) { if (running) forceReconnect = true }
                // شبكة رجعت والنفق مش قايم: منستناش، بنحاول على طول
                override fun onAvailable(network: android.net.Network) { if (running && ssh == null) forceReconnect = true }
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

    // بيراقب نفق SSH: لو وقع أو الشبكة اتقطعت بيعيد الاتصال لوحده (من غير ما يقفل الـ VPN).
    // إعادة الاتصال بباك أوف وليها سقف: السبب المؤقت (بروكسي رفض، شبكة بتتنقل) بيترجع منه،
    // والسبب النهائي (باسورد غلط / بايلود ناقص) بيوقف على طول.
    private fun supervisor() {
        registerNetCb()
        Thread {
            var backoff = 2000L
            var rounds = 0        // محاولات إعادة اتصال فاشلة ورا بعض
            var probeFails = 0    // فحوصات حياة فاشلة ورا بعض
            var lastProbe = 0L
            // انقطاع سببه فحصنا إحنا مش السيرفر: مش بنحسبه على السيرفر
            var probeDrop = false
            while (running) {
                try { Thread.sleep(2000) } catch (_: InterruptedException) { break }
                val s = ssh
                if (s != null && s.isAlive() && !forceReconnect) {
                    diag = s.diag() + (if (lastDrop.isBlank()) "" else "\nآخر انقطاع: " + lastDrop); backoff = 2000L; rounds = 0
                    val now = System.currentTimeMillis()
                    if (connectedAt > 0 && now - connectedAt > 120_000) avoidPlan = ""
                    // نفق ساكت: بنتأكد إنه فعلاً عايش. من غير الفحص ده الجلسة الميتة
                    // (شبكة قطعت من غير إشارة) تفضل شكلها متصلة والترافيك كله بيروح في الأرض.
                    // الفحص بياخد ١٢ ثانية بدل ٥: على خط بزمن وصول ~١.٢ ثانية
                    // الـ٥ ثواني كانت بتحكم على نفق سليم إنه ميت. وبنستنى ٤ فحوصات
                    // فاشلة ورا بعض (حوالي ٤٥ ثانية سكوت) قبل ما نقرر نفصل.
                    // ٣ دقايق سكوت بدل دقيقة، ومهلة فحص ٢٥ ثانية بدل ١٢، و٦ فحوصات فاشلة
                    // بدل ٤ قبل ما نقرر إن النفق مات. على سيرفر بطيء (فتح القناة ٣.٧ ثانية،
                    // زمن وصول ١.٢ ثانية) الأرقام القديمة كانت بتقتل نفق سليم وهو شغال،
                    // وده اللي كان بيخلي الاتصال يفصل كل شوية من غير سبب من السيرفر.
                    if (s.idleMs() > 180_000 && now - lastProbe > 15_000) {
                        lastProbe = now
                        if (s.probeAlive(25000)) probeFails = 0
                        else if (++probeFails >= 6) {
                            diag = "النفق ساكت ومش بيرد، بيعيد الاتصال..."
                            probeDrop = true
                            // بنسجّل السبب هنا بالظبط: ده انقطاع سببه فحصنا إحنا،
                            // والرقم ده هو اللي بيقول لنا إن الشبكة كانت بطيئة مش السيرفر
                            drops++
                            val upNow = if (connectedAt > 0) (System.currentTimeMillis() - connectedAt) / 1000 else 0
                            lastDrop = "انقطاع #$drops بعد ${upNow}ث • ساكت ${s.idleMs() / 1000}ث • فحص الحياة فشل ٦ مرات"
                            Log.w("ShadowVpn", "probe drop: $lastDrop")
                            try { s.stop() } catch (_: Throwable) {}
                            ssh = null; probeFails = 0
                            continue
                        }
                    }
                    continue
                }
                if (!autoReconnect) {
                    lastError = "انقطع نفق SSH (الشبكة أو السيرفر). اضغط Connect تاني."
                    stopAll(); return@Thread
                }
                forceReconnect = false
                if (s != null) {
                    val up = if (connectedAt > 0) (System.currentTimeMillis() - connectedAt) / 1000 else 0
                    drops++
                    lastDrop = "انقطاع #$drops بعد ${up}ث • ساكت ${s.idleMs() / 1000}ث • " +
                        s.diag().lineSequence().take(2).joinToString(" • ")
                    Log.w("ShadowVpn", "drop: $lastDrop")
                }
                // اتصال وقع في أقل من دقيقتين = الطريق ده مش ثابت، المرة الجاية بندور على غيره.
                // إلا لو اللي فصله فحصنا إحنا (شبكة بطيئة) — ساعتها السيرفر مالوش ذنب،
                // وإحنا مش عايزين نلف على سيرفرات تانية كل شوية.
                if (!probeDrop && s != null && connectedAt > 0 && System.currentTimeMillis() - connectedAt < 120_000 && goodLabel.isNotEmpty())
                    avoidPlan = goodLabel
                probeDrop = false
                try { s?.stop() } catch (_: Throwable) {}
                ssh = null
                connectedAt = 0L
                probeFails = 0
                if (!hasUnderlyingNetwork()) { stage = "مفيش شبكة، مستنّي رجوعها..."; diag = stage; continue }
                stage = "انقطع النفق، بيعيد الاتصال..."
                diag = stage
                if (connectWithPlan(sshLink)) { stage = "متصل"; backoff = 2000L; rounds = 0; continue }
                val fm = fatalMsg
                if (fm != null) { lastError = fm; stopAll(); return@Thread }
                rounds++
                if (rounds > 6) {
                    lastError = "مش قادر يرجع الاتصال بعد " + rounds + " محاولات.\nآخر خطأ: " + lastAttempt +
                        (if (lastDrop.isBlank()) "" else "\nالانقطاع: " + lastDrop) + "\n👉 جرّب سيرفر تاني، أو اضغط Connect لما الشبكة تتحسن."
                    stopAll(); return@Thread
                }
                diag = "فشلت إعادة الاتصال: " + lastAttempt + "\nمحاولة تانية بعد " + (backoff / 1000) + " ثانية..."
                try { Thread.sleep(backoff) } catch (_: InterruptedException) { break }
                backoff = minOf(backoff * 2, 60000L)
            }
        }.start()
    }

    private fun stopAll(stopSelfToo: Boolean = true) {
        running = false
        starting = false
        diag = ""
        if (lastError == null) stage = ""   // الخطأ بيفضل ظاهر للتطبيق لحد ما يقراه
        dropWake()
        try { TProxyService.TProxyStopService() } catch (_: Throwable) {}
        try { core?.stopLoop() } catch (_: Throwable) {}
        core = null
        unregisterNetCb()
        try { ssh?.stop() } catch (_: Throwable) {}
        ssh = null
        try { tun?.close() } catch (_: Throwable) {}
        tun = null
        stopForeground(true)
        if (stopSelfToo) stopSelf()
    }

    override fun onRevoke() { stopAll() }

    // قفل التطبيق (سحبه من قايمة التطبيقات) = قفل النفق. قبل كده الـ VPN كان بيفضل شغال
    // في الخلفية بعد القفل، وأول ما يفتح التطبيق تاني الخدمة القديمة بترفض الاتصال الجديد
    // (فيه واحد شغال بالفعل)، فيفضل لازم يقتل العملية بإيده قبل ما أي حاجة تشتغل.
    override fun onTaskRemoved(rootIntent: Intent?) {
        try { stopAll() } catch (_: Throwable) {}
        super.onTaskRemoved(rootIntent)
    }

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
            .setContentText("النفق شغال في الخلفية").setSmallIcon(android.R.drawable.ic_lock_lock)
            .setContentIntent(pi).setOngoing(true).build()
        if (Build.VERSION.SDK_INT >= 34) startForeground(1, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        else startForeground(1, n)
    }
}


