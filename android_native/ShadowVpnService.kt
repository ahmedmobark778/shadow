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
import android.system.OsConstants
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
        // اسم واجهة الـ TUN (tun0/tun1...) — بنلاقيه من العنوان 198.18.0.1
        // عشان نقرا عدّاد النظام للواجهة ونقارنه بعدّاد SSH (كشف إعادة الإرسال).
        @Volatile var tunIface: String? = null
        // وضع الاتصال الحالي ولحظة بدايته — بيتحطوا في سبب القطع عشان نعرف
        // السيرفر هو اللي قفل ولا التطبيق، والوضع (ssl/payload) وبعد كام ثانية.
        @Volatile var liveMode: String = ""
        @Volatile var liveSince: Long = 0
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
        // --- دي إضافات صغيرة عشان باقي الكود الحالي يكمبايل ---
        // (MainActivity بيسأل عن رقم المحاولة وحالة الفحص، وSshEngine بيقرا عدّاد المحرك،
        //  وDiagnose بياخد هوكس الحماية/حل الأسماء). مفيش أي حاجة منها في مسار الاتصال.
        @Volatile var startSeq: Int = 0
        @Volatile var lastDiag: String = ""
        @Volatile var tunOk: Boolean? = null
        @Volatile var tunProbe: String = ""
        @Volatile var protectHook: ((java.net.Socket) -> Boolean)? = null
        @Volatile var resolveHook: ((String) -> String?)? = null
        fun hevStats(): LongArray = try { TProxyService.TProxyGetStats() ?: LongArray(0) } catch (_: Throwable) { LongArray(0) }
        // نتيجة تشغيل المحرك زي ما هو رجّعها، وحالته بعد لحظة. الاتنين بيظهروا في التشخيص
        // عشان نعرف هل hev رفض الإعداد (بدأ=لأ) ولا قام ومش بيقرا (بدأ=نعم وشغال=نعم).
        @Volatile var engineStartOk: Boolean? = null
        @Volatile var engineRunningNow: Boolean = false
    }

    private var tun: ParcelFileDescriptor? = null
    private var core: CoreController? = null
    private var ssh: SshEngine? = null
    @Volatile private var sshLink = ""
    @Volatile private var fatalMsg: String? = null     // خطأ مفيش فايدة من إعادة المحاولة بعده (باسورد غلط...)
    @Volatile private var lastAttempt = ""
    @Volatile private var sup: TunnelSupervisor? = null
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
                startSeq++      // MainActivity بيستنى الرقم ده يتغيّر عشان يعرف إن المحاولة بدأت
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
    // مدى عناوين Cloudflare (IPv4). الهوست اللي بيرجع منها SSH على 80 مش بيشتغل.
    private val cfNets: List<Pair<Long, Int>> by lazy {
        listOf(
            "103.21.244.0/22", "103.22.200.0/22", "103.31.4.0/22", "104.16.0.0/13",
            "104.24.0.0/14", "108.162.192.0/18", "131.0.72.0/22", "141.101.64.0/18",
            "162.158.0.0/15", "172.64.0.0/13", "173.245.48.0/20", "188.114.96.0/20",
            "190.93.240.0/20", "197.234.240.0/22", "198.41.128.0/17"
        ).map { c ->
            val (a, m) = c.split('/')
            val o = a.split('.').map { it.toInt() }
            val base = ((o[0].toLong() shl 24) or (o[1].toLong() shl 16) or (o[2].toLong() shl 8) or o[3].toLong())
            base to m.toInt()
        }
    }

    private fun isCloudflareHost(host: String): Boolean = try {
        val ip = resolveRealAddress(host) ?: host
        val o = ip.split('.').mapNotNull { it.toIntOrNull() }
        if (o.size != 4) false else {
            val n = (o[0].toLong() shl 24) or (o[1].toLong() shl 16) or (o[2].toLong() shl 8) or o[3].toLong()
            cfNets.any { (base, bits) ->
                val mask = if (bits == 0) 0L else (-1L shl (32 - bits))
                (n and mask) == (base and mask)
            }
        }
    } catch (_: Throwable) { false }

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
        // قاعدة صاحب التطبيق: البايلود مايتحوّلش لـ SSL ولا مباشر لوحده. قبل كده كنا بنجرّب
        // «نفس البورت بالوضع التاني» و«SSL على 443» — يعني الاتصال اللي بيبان payload كان
        // بيخلص على مسار تاني خالص، والمستخدم مش عارف. دلوقتي وضع البايلود بيفضل بايلود.
        if (mode.contains("payload")) {
            // هوست ورا Cloudflare على بورت 80: SSH مش بيعدّي من وراهم، والمحاولة مضمونة
            // الفشل وبتاكل وقت المستخدم. البايلود بيفضل بايلود (قاعدة صاحب التطبيق) — بنغيّر
            // البورت لـ 443 بس، وهو الشغّال فعلاً على الهوستات دي.
            if ((port == 80 || port == 8080) && isCloudflareHost(host)) {
                out.clear()
                out.add(Attempt("بايلود على 443 (الهوست ورا Cloudflare)", mkLink(u, mode, payload, 443)))
                if (reqs.size >= 2) out.add(Attempt("بدون الطلب التمهيدي على 443", mkLink(u, mode, reqs.last(), 443)))
                return out
            }
            if (reqs.size >= 2) out.add(Attempt("بدون الطلب التمهيدي", mkLink(u, mode, reqs.last(), port)))
            return out
        }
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
        // وضعين لكل سيرفر، وبعدها التطبيق يروح لسيرفر تاني. قبل كده خمس أوضاع على نفس
        // السيرفر الميت كانت تاكل ٩٠ ثانية (شوف سجله 16:24) والسيرفر اللي بعده ما يتجرّبش خالص.
        return out.take(2)
    }

    private fun rememberGood(label: String) {
        goodLabel = label
        try { getSharedPreferences("shadow", MODE_PRIVATE).edit().putString("good_plan", label).apply() } catch (_: Throwable) {}
    }

    // بيربط بـ SSH عن طريق خطة المحاولات. بيرجّع true لو النفق قام.
    // كل محاولة بتتسجّل بخطئها، فالرسالة النهائية بتوريك فين المشكلة بالظبط مش آخر خطأ بس.
    // فشل سريع من نوع «الاتصال اتقفل من برّه» — يستاهل إعادة محاولة واحدة على نفس الإعداد
    private fun quickDrop(msg: String): Boolean {
        val m = msg.lowercase()
        return m.contains("closed by foreign host") || m.contains("end of io stream") ||
            m.contains("connection reset") || m.contains("قفل الاتصال قبل") ||
            m.contains("socket closed") || m.contains("broken pipe")
    }

    private fun connectWithPlan(link: String): Boolean {
        val plan = buildAttempts(link)
        val tried = ArrayList<String>()
        val started = System.currentTimeMillis()
        for ((i, at) in plan.withIndex()) {
            stage = if (i == 0) "جاري الاتصال بالسيرفر..." else "محاولة تانية: ${at.label}..."
            var ok = trySsh(at.link)
            // زي تطبيقات المرجع (NetMod: «Reconnect SSH on first failure»): لو السيرفر قفل
            // الاتصال في أول لحظة — شبكة بتقطع، أو جبهة CDN بترمي أول اتصال — بنعيد نفس
            // المحاولة مرة واحدة قبل ما نغيّر الخطة. مش تبديل وضع: نفس الوضع ونفس البايلود.
            if (!ok && fatalMsg == null && quickDrop(lastAttempt)) {
                stage = "السيرفر قفل في أول لحظة — بحاول تاني على نفس الإعداد..."
                try { Thread.sleep(600) } catch (_: InterruptedException) {}
                ok = trySsh(at.link)
            }
            if (ok) {
                rememberGood(at.label)
                connectedAt = System.currentTimeMillis()
                if (i > 0) { lastError = null; stage = "متصل (بعد: ${at.label})" }
                return true
            }
            tried.add(at.label + ": " + (lastAttempt.lineSequence().firstOrNull() ?: "فشل").take(140))
            if (fatalMsg != null) break
            // ميزانية كلية للخطة: بدل ما التطبيق يفضل دقيقة وهو بيجرّب، بنقف ونقول الحقيقة
            if (System.currentTimeMillis() - started > 40_000) break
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
                // ٤٥ ثانية بدل ٩٠: سيرفر ميت كان بياكل الميزانية كلها في أوضاعه،
                // والمستخدم يستنى دقيقة ونص على سيرفر واحد.
                val deadline = System.currentTimeMillis() + 45_000L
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
                            "\n\nمقدرتش أفتح النفق في ٤٥ ثانية. جرّب سيرفر تاني أو شبكة تانية.")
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
            val b = Builder().setSession("Shadow Tunnel Plus").setMtu(1300)
                .addAddress("198.18.0.1", 32).addRoute("0.0.0.0", 0)
                .addDnsServer(dns)
            if (!isSsh) b.addDnsServer(if (dns == "8.8.8.8") "1.1.1.1" else "8.8.8.8")
            // IPv6 مقفول على النفق: إعداد hev فيه ipv4 بس (مفيش ipv6)، فأي حزمة IPv6
            // تدخل الـ tun تضيع جواه والموقع يبان «مش بيفتح». الإعلان إن النفق IPv4 فقط
            // بيخلّي النظام يوجّه IPv6 بره النفق من الأول بدل ما يضيع جواه.
            try { b.allowFamily(OsConstants.AF_INET) } catch (_: Throwable) {}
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
            liveSince = System.currentTimeMillis()
            liveMode = if (isSsh) {
                val m = Regex("mode=([a-z_]+)").find(link)?.groupValues?.get(1).orEmpty()
                "ssh/" + (if (m.isEmpty()) "ssl" else m)
            } else "xray"
            tunIface = try {
                java.net.NetworkInterface.getNetworkInterfaces().toList()
                    .firstOrNull { ni -> ni.inetAddresses.toList().any { it.hostAddress == "198.18.0.1" } }?.name
            } catch (_: Throwable) { null }

            val cfg = File(filesDir, "tun.yml")
            // المشاركة على نقطة الاتصال: لما تكون مفتوحة، البروكسي بيسمع على كل الواجهات
            // بدل 127.0.0.1 عشان الأجهزة اللي على النقطة تقدر توصله. مقفولة افتراضياً.
            val shareOn = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
                .getString("flutter.pref:share", "0") == "1"
            val bindAddr = if (shareOn) "0.0.0.0" else "127.0.0.1"
            val yml = StringBuilder("tunnel:\n  mtu: 1300\n  ipv4: 198.18.0.1\nsocks5:\n  port: ${LinkParser.SOCKS_PORT}\n  address: $bindAddr\n")
            // mapdns بيرد على استعلامات DNS للعناوين اللي جوه الـ range اللي تحته بس.
            // الـ range كان 100.64.0.0/10 والجهاز مأخد 198.18.0.2 كـ DNS، يعني الاستعلام كان بيعدّي
            // من النفق ومحدش بيرد عليه (النت يفتح بالـ IP ويفشل بالأسماء).
            if (isSsh) yml.append("mapdns:\n  address: 198.18.0.2\n  port: 53\n  network: 198.18.0.0\n  netmask: 255.255.0.0\n  cache-size: 10000\n")
            else yml.append("  udp: 'udp'\n")
            // ضبط hev: بافر TCP أكبر ومهل معقولة = سرعة تنزيل أعلى وثبات أحسن
            // tcp-read-write-timeout كان 120 ثانية: أي اتصال ساكت دقيقتين (تاب مفتوح، websocket، لعبة) كان بيتقفل.
            // بقى 10 دقايق، والبافر والكونكت تايموت اتوسّعوا عشان الشبكة البطيئة. الـ MTU بقى 1400 فوق وتحت
            // لأن 1500 + هيدرات SSH/TCP بتعمل تجزئة، والشبكات المحمولة بترمي الأجزاء دي فيقف التحميل.
            // ونزل من 1400 لـ 1300: جوه SSH فيه TLS وSSH وTCP فوق بعض، فالـ 1400 كان بيتقطّع
            // على الشبكة والجزء الضايع بيتبعت تاني — وده بياكل داتا من غير ما يبان في السرعة.
            // 1300 بيسيب هامش آمن، والفرق بيبان في سطر «داتا الـ TUN / SSH» في التشخيص.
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
            // محرك من جلسة سابقة (التطبيق اتقفل من غير stop) بيمسك نفس البورت وبيرمي
            // بدء المحرك الجديد من غير سبب واضح — بنوقفه الأول.
            try { if (TProxyService.TProxyIsRunning()) TProxyService.TProxyStopService() } catch (_: Throwable) {}
            engineStartOk = try { TProxyService.TProxyStartService(cfg.absolutePath, tun!!.fd) } catch (e: Throwable) {
                lastError = "محرك النفق رفض يبدأ: ${e.javaClass.simpleName} ${e.message}"
                false
            }
            // TProxyStartService بيرجّع قبل ما يقرا الإعداد ويفتح الـ tun، فقيمته لوحدها
            // مش دليل إن المحرك شغال. بنسأل TProxyIsRunning لحد ٨ ثواني، ولو ماقامش
            // الاتصال بيفشل بسبب واضح بدل ما الشاشة تقول «متصل» والترافيك ضايع.
            var up = false
            val t0 = System.currentTimeMillis()
            while (System.currentTimeMillis() - t0 < 8000) {
                up = try { TProxyService.TProxyIsRunning() } catch (_: Throwable) { false }
                if (up) break
                try { Thread.sleep(100) } catch (_: InterruptedException) { break }
            }
            engineRunningNow = up
            if (engineStartOk != true || !up) {
                val why = lastError ?: if (engineStartOk != true)
                    "محرك النفق رفض الإعداد (tun.yml) — الملف: ${cfg.absolutePath}"
                else "المحرك بدأ بس ماقامش في ٨ ثواني (TProxyIsRunning=false)"
                // المحرك الأول، وبعدها الـ tun — الترتيب مهم عشان مفيش fd يتقفل تحت محرك شغال
                try { TProxyService.TProxyStopService() } catch (_: Throwable) {}
                try { tun?.close() } catch (_: Throwable) {}
                tun = null
                throw IllegalStateException(why)
            }
            // الترتيب مهم: الحالة الأول، وبعدها كلمة "متصل" — عشان الواجهة ما تقولش
            // "متصل" وإحنا لسه في نص المصادقة
            running = true
            stage = "متصل"
            holdWake()
            starting = false
            if (isSsh) startSupervisor()
            // الحالة «متصل» لوحدها مش دليل إن الترافيك بيعدّي. بنقرا عدّاد المحرك
            // (hev) كل ٣ ثواني، وأول ما البايتات تزيد فعلاً بنعلن tunOk = true فالشاشة
            // تخضر لوحدها. السكوت مش فشل: لو مفيش زيادة بنسيب الحالة «مش متأكد» مش «مفيش ترافيك».
            if (isSsh) startTunWatch()
        } catch (e: Throwable) {
            Log.e("ShadowVpn", "start failed", e)
            // المرحلة اللي وقف عندها: أهم سطر في تشخيص البايلود
            val at = stage.takeIf { it.isNotBlank() && it != "متصل" }?.let { "وقف عند مرحلة: «$it»\n" } ?: ""
            lastError = at + friendly(e)
            stopAll()
        }
    }

    @Volatile private var tunWatchOn = false

    /// مراقب عدّاد المحرك: tunOk = true أول ما البايتات تزيد بين قراءتين.
    private fun startTunWatch() {
        tunWatchOn = true
        tunOk = null
        tunProbe = ""
        Thread {
            var lastTx = -1L
            var lastRx = -1L
            var reads = 0
            while (tunWatchOn && running) {
                val st = hevStats()
                val tx = st.getOrElse(1) { -1L }   // tx_bytes
                val rx = st.getOrElse(3) { -1L }   // rx_bytes
                if (tx >= 0 && rx >= 0) {
                    if (lastTx >= 0 && (tx > lastTx || rx > lastRx)) {
                        tunOk = true
                        tunProbe = "المحرك بيمرّر بايتات: طالع ${tx / 1024} كيلو • نازل ${rx / 1024} كيلو"
                    } else if (tunOk == null && reads >= 4) {
                        tunProbe = "المحرك شغال — لسه مفيش بايتات عدّت من الجهاز"
                    }
                    lastTx = tx; lastRx = rx
                }
                reads++
                try { Thread.sleep(3000) } catch (_: InterruptedException) { break }
            }
        }.apply { isDaemon = true }.start()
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
                // الاسترجاع بقى بيلاحظ الشبكة بنفسه كل لفتين؛ الكولباك هنا مش محتاج يقرر حاجة
                override fun onLost(network: android.net.Network) { }
                // شبكة رجعت والنفق مش قايم: منستناش، بنحاول على طول
                override fun onAvailable(network: android.net.Network) { }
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

    // المراقبة كلها بقت في TunnelSupervisor: آلة حالة واحدة بتقرر إمتى تعيد الاتصال،
    // وبتحسب السكوت والفحص والباك أوف، وبتسجّل السبب. هنا بنوصلها بالمحرك بس.
    private fun startSupervisor() {
        sup?.stop()
        sup = TunnelSupervisor(
            onStage = { stage = it },
            onDrop = { msg ->
                // سبب القطع + الوضع + المدة: «السيرفر قفل الجلسة • الوضع ssh/payload • بعد 17 ثانية»
                val secs = if (liveSince > 0) ((System.currentTimeMillis() - liveSince) / 1000) else -1
                val extra = (if (liveMode.isEmpty()) "" else " • الوضع $liveMode") +
                    (if (secs >= 0) " • بعد $secs ثانية من الاتصال" else "")
                lastDrop = msg + extra
                drops++; Log.w("ShadowVpn", lastDrop)
            },
            onState = { st ->
                if (st == TunnelSupervisor.State.DOWN) {
                    // مفيش استرجاع ممكن: بنقفل الخدمة بنفسها بدل ما تسيب النفق معلّق
                    try { stopAll() } catch (_: Throwable) {}
                }
            },
            hasNetwork = { hasUnderlyingNetwork() },
            // قبل كده ده مكانش بيتبعت، والافتراضي كان «عايش دايماً» — فجلسة ماتت
            // والمشرف مش واخد باله والتطبيق بيفضل يقول «متصل».
            isAlive = {
                val a = ssh?.isAlive() ?: false
                if (!a) JschLog.add("APP: isAlive=false " + (ssh?.aliveParts() ?: "ssh=null"))
                a
            },
            connectOnce = { connectWithPlan(sshLink) },
            healthCheck = { budget -> ssh?.probeAlive(budget.toInt()) ?: false },
            teardown = {
                // نسجّل إن الإغلاق ده جاي من عندنا مش من السيرفر — من غير السطر ده
                // «الجلسة اتقفلت» في التشخيص مش بتفرّق بين الاتنين.
                JschLog.add("APP: إغلاق من التطبيق (supervisor teardown)")
                try { ssh?.stop() } catch (_: Throwable) {}
                ssh = null
                connectedAt = 0L
            },
            idleMs = { ssh?.idleMs() ?: Long.MAX_VALUE },
            onTick = { diag = try { ssh?.diag() ?: diag } catch (_: Throwable) { diag } },
            reasonText = {
                try { ssh?.diag()?.lineSequence()?.take(2)?.joinToString(" • ") ?: "" } catch (_: Throwable) { "" }
            }
        ).also { it.attach() }
    }

    private fun stopAll(stopSelfToo: Boolean = true) {
        tunIface = null
        tunWatchOn = false
        tunOk = null
        tunProbe = ""
        try { sup?.stop() } catch (_: Throwable) {}
        sup = null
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


