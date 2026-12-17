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
        const val EXTRA_MTU = "mtu"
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
        // طريقة DNS: tcp = DNS-over-TCP على 53 (الافتراضي، زي final8)، doh = DNS-over-HTTPS على 443
        // final9 خلّى DoH هو الافتراضي، والاتصال وحّش عند المستخدم، فرجعنا لـ TCP كافتراضي.
        // DoH لسه موجود كاختيار من الإعدادات، وميكانيزم final9 كله (القنوات المجمّعة والحجز) زي ما هو.
        @Volatile var dnsMode = "tcp"
        // حجم الـ MTU للنفق (افتراضي 1400: 1500 + هيدرات SSH بتتجزّأ والشبكات المحمولة بترمي الأجزاء)
        @Volatile var mtu = 1400
        // وقت آخر رفض لكل سيرفر (host:port): بيمنع إعادة المحاولة عليه فوراً بعد ما يرفض
        private val rejectTimes = java.util.concurrent.ConcurrentHashMap<String, Long>()
        private const val REJECT_BACKOFF_MS = 30_000L
        // «اتصل دلوقتي»: التطبيق بيطلب إعادة المحاولة فوراً بدل ما يستنى الـ 30 ثانية
        @Volatile var forceRetry = false
        // العدّاد اللي الشاشة بتعرضه: آخر سيرفر اترفض ووقت انتهاء الانتظار
        @Volatile var backoffKey: String = ""
        @Volatile var backoffUntil: Long = 0L
        // الفحص (الإصلاح الذاتي) بيمرّر سوكيتاته من protect، فما يعدّيش من النفق وهو شغال
        @Volatile var protectHook: ((java.net.Socket) -> Boolean)? = null

        // الثواني الباقية من الانتظار (0 = مفيش انتظار). الشاشة بتعدّها كل ثانية.
        fun backoffLeft(): Int {
            val left = backoffUntil - System.currentTimeMillis()
            return if (left <= 0L) 0 else ((left + 999L) / 1000L).toInt()
        }

        // بينهي الانتظار: لما المستخدم يدوس «اتصل دلوقتي» أو السيرفر ينجح
        fun clearBackoff(key: String? = null) {
            if (key == null || key == backoffKey) { backoffKey = ""; backoffUntil = 0L }
        }

        // ---------- تصنيف الأخطاء ----------
        // السيرفر اللي بيقفل الاتصال أثناء التفاوض مش مشكلة شبكة: إعادة المحاولة على نفس السيرفر
        // (وبنفس الـ SNI/البايلود) مش هتنجح. بنصنّف السبب ونوقف السلم على طول لو السبب مش في الشبكة.
        enum class FailKind { AUTH, REJECTED, TIMEOUT, NETWORK, PAYLOAD, CONFIG, UNKNOWN }
        data class Fail(val kind: FailKind, val line: String, val fatal: Boolean)

        // الوضع والبورت اللي الاتصال بيهم. SSL والـ Payload مسارين مختلفين وكل واحد بيفشل بشكل مختلف،
        // فالسطر بيقول أنهي واحد فيهم اللي وقع بدل رسالة عامة.
        fun modeOf(link: String): Pair<String, Int> {
            val u = try { Uri.parse(link) } catch (_: Throwable) { null }
            val m = (u?.getQueryParameter("mode") ?: "").lowercase()
            val port = if ((u?.port ?: 0) > 0) u!!.port else 22
            return m to port
        }

        fun modeLabel(link: String): String {
            val (m, port) = modeOf(link)
            val name = when (m) {
                "ssl" -> "SSL"
                "payload" -> "Payload بدون SSL"
                "ssl_payload" -> "SSL + Payload"
                "direct" -> "مباشر بدون SSL"
                else -> if (m.isBlank()) "مباشر بدون SSL" else m
            }
            return "$name على $port"
        }

        // سبب مختص بالوضع: SSL بيرفض في TLS/SNI، والـ Payload بيرفض برد HTTP، والمباشر بيرفض بالبورت.
        fun modeCause(link: String): String {
            val (m, port) = modeOf(link)
            return when (m) {
                "ssl" -> "الـ SNI مش مطابق للشهادة اللي السيرفر بيرد بيها على $port، أو السيرفر مش بيفتح TLS على البورت ده"
                "ssl_payload" -> "الـ SNI أو الـ Payload مش مطابق للسيرفر على $port"
                "payload" -> "رد السيرفر على الـ Payload على $port مش هو المتوقع"
                "direct" -> "الاتصال المباشر على $port مقفول أو السيرفر بيرفضه"
                else -> "إعدادات الوضع على $port مش مطابقة للسيرفر"
            }
        }

        fun classify(e: Throwable, link: String = ""): Fail {
            val raw = ((e.message ?: "") + " " + (e.cause?.message ?: "")).trim()
            val m = raw.lowercase()
            fun has(vararg k: String) = k.any { m.contains(it) }
            val kind = when {
                has("auth fail", "auth cancel", "userauth fail", "no supported authentication", "permission denied (" ) -> FailKind.AUTH
                has("رد السيرفر على الـ payload", "http/1.1 4", "http/1.1 5", "http/1.0 4", "http/1.0 5") -> FailKind.PAYLOAD
                e is javax.net.ssl.SSLException -> FailKind.REJECTED
                has("closed by foreign host", "socket closed", "connection reset", "broken pipe", "end of io stream", "eof", "connection is closed") -> FailKind.REJECTED
                has("timed out", "timeout", "مهلة") -> FailKind.TIMEOUT
                e is java.net.UnknownHostException || e is java.net.ConnectException ||
                    has("network is unreachable", "no route to host", "unable to resolve host", "failed to connect") -> FailKind.NETWORK
                e is IllegalStateException || e is IllegalArgumentException -> FailKind.CONFIG
                else -> FailKind.UNKNOWN
            }
            val fatal = kind == FailKind.AUTH || kind == FailKind.REJECTED || kind == FailKind.PAYLOAD || kind == FailKind.CONFIG
            // المرحلة اللي وقف عندها (لو SshEngine قالها): بتخلي السبب واضح (TLS؟ Payload؟ SSH؟)
            val stage = Regex("مرحلة: ([^|]+)").find(raw)?.groupValues?.get(1)?.trim().orEmpty()
            val where = if (stage.isEmpty()) "" else " (وقفت عند: $stage)"
            val tag = if (link.isBlank()) "" else "[${modeLabel(link)}] "
            val why = if (link.isBlank()) "" else modeCause(link)
            // كل رسالة بتحافظ على الشكل التلاتي: الخطأ، السبب، الحل — ومعاها الوضع اللي فشل
            val line = when (kind) {
                FailKind.AUTH -> "⛔ ${tag}فشل تسجيل الدخول للسيرفر$where — السبب: اليوزر أو الباسورد غلط. الحل: صحّح اليوزر والباسورد من شاشة السيرفرات."
                FailKind.REJECTED -> "⛔ ${tag}السيرفر قفل الاتصال أثناء التفاوض$where — السبب: $why، أو الحساب منتهي/محظور. الحل: جرّب وضع تاني أو بدّل السيرفر؛ إعادة المحاولة بنفس الإعدادات مش هتنجح."
                FailKind.TIMEOUT -> "⛔ ${tag}انتهت مهلة الاتصال بالسيرفر$where — السبب: الشبكة بطيئة أو السيرفر مش بيرد على البورت ده. الحل: جرّب شبكة تانية (واي فاي/داتا)، أو بورت تاني، أو سيرفر تاني."
                FailKind.NETWORK -> "⛔ ${tag}مفيش وصول للسيرفر$where — السبب: الشبكة قافلة أو العنوان مش موجود. الحل: اتأكد من النت وجرّب شبكة تانية."
                FailKind.PAYLOAD -> if (raw.contains("السبب:")) "⛔ ${tag}$raw" else "⛔ ${tag}رد غير متوقع على الـ Payload: $raw — السبب: $why. الحل: صحّح الـ Payload والـ SNI والحالة المتوقعة من شاشة السيرفرات."
                FailKind.CONFIG -> "⛔ ${tag}إعدادات السيرفر فيها مشكلة$where — السبب: $raw. الحل: راجع العنوان والبورت واليوزر والـ Payload من شاشة السيرفرات."
                FailKind.UNKNOWN -> "⛔ ${tag}فشل الاتصال: $raw — السبب: رد غير معروف من السيرفر أو من الشبكة. الحل: جرّب تاني، ولو اتكرر بدّل السيرفر أو الوضع."
            }
            return Fail(kind, line, fatal)
        }
    }

    private var tun: ParcelFileDescriptor? = null
    private var core: CoreController? = null
    private var ssh: SshEngine? = null
    @Volatile private var sshLink = ""
    @Volatile private var fatalMsg: String? = null     // خطأ مفيش فايدة من إعادة المحاولة بعده (باسورد غلط...)
    @Volatile private var lastAttempt = ""
    @Volatile private var forceReconnect = false
    @Volatile private var fastOk = true     // بعد أول فشل بنرجع للشفرات الافتراضية
    @Volatile private var lastKind: FailKind? = null   // تصنيف آخر فشل (بيحدد لو السلم يكمل ولا يقف)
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
                mtuPref = intent.getIntExtra(EXTRA_MTU, 1400).coerceIn(1200, 1500)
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

    // السيرفر اللي رفض: بنمنع إعادة المحاولة عليه فوراً بدل ما نضرب عليه كل شوية
    private fun endpointKey(link: String): String = try {
        val u = Uri.parse(link)
        "${u.host}:${if (u.port > 0) u.port else 22}"
    } catch (_: Throwable) { link.take(40) }

    // ---------- إصلاح ذاتي للاتصال ----------
    // لما الاتصال يفشل، بدل ما نقول "فشل" وخلاص: بنحدد السبب من نوع الاستثناء، وبنجرّب بدائل
    // منطقية بالترتيب (من غير الطلب التمهيدي -> بايلود WebSocket -> SSL/بدون SSL على البورت التاني).
    private data class Attempt(val label: String, val link: String)

    private fun payloadReqs(p: String): List<String> =
        p.split(Regex("(?i)\\[crlf\\]\\s*\\[crlf\\]")).map { it.trim() }.filter { it.isNotEmpty() }

    private fun mkLink(u: Uri, mode: String, payload: String, port: Int): String {
        val sb = StringBuilder("ssh://")
        if (!u.encodedUserInfo.isNullOrEmpty()) sb.append(u.encodedUserInfo).append('@')
        sb.append(u.host).append(':').append(port)
        sb.append("?mode=").append(Uri.encode(mode))
        val sni = u.getQueryParameter("sni") ?: ""
        if (sni.isNotBlank()) sb.append("&sni=").append(Uri.encode(sni))
        if (payload.isNotBlank()) sb.append("&payload=").append(Uri.encode(payload))
        val proxy = u.getQueryParameter("proxy") ?: ""
        if (proxy.contains(":")) sb.append("&proxy=").append(Uri.encode(proxy))
        // الحالة المتوقعة من رد الـ Payload (من شاشة السيرفرات) لازم تفضل مع المحاولات البديلة
        val expect = u.getQueryParameter("expect") ?: ""
        if (expect.isNotBlank()) sb.append("&expect=").append(Uri.encode(expect))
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
        if (gi > 0) { val g = out.removeAt(gi); out.add(0, g) }
        return out
    }

    private fun rememberGood(label: String) {
        try { getSharedPreferences("shadow", MODE_PRIVATE).edit().putString("good_plan", label).apply() } catch (_: Throwable) {}
    }

    // بيربط بـ SSH عن طريق خطة المحاولات. بيرجّع true لو النفق قام.
    // بيربط بـ SSH عن طريق خطة المحاولات. بيرجّع true لو النفق قام.
    // كل محاولة بتتسجّل بخطئها، فالرسالة النهائية بتوريك فين المشكلة بالظبط مش آخر خطأ بس.
    private fun connectWithPlan(link: String): Boolean {
        val key = endpointKey(link)
        // «اتصل دلوقتي» من الشاشة: بنلغي الانتظار ونحاول فوراً بدل ما نستنى الـ 30 ثانية
        if (forceRetry) {
            forceRetry = false
            rejectTimes.remove(key)
            clearBackoff()
        }
        // السيرفر رفض قبل كده بشوية: مش بنضرب عليه تاني فوراً (كان بيعمل 4 محاولات كل ثانيتين)
        val lastReject = rejectTimes[key] ?: 0L
        val since = System.currentTimeMillis() - lastReject
        if (lastReject > 0L && since in 0 until REJECT_BACKOFF_MS) {
            val left = ((REJECT_BACKOFF_MS - since) / 1000) + 1
            backoffKey = key
            backoffUntil = lastReject + REJECT_BACKOFF_MS
            fatalMsg = "⛔ السيرفر ده رفض الاتصال قبل شوية (\u202A$key\u202C) — السبب: الحساب منتهي/محظور أو الـ SNI/الـ Payload مرفوض. " +
                "الحل: بدّل السيرفر أو جدّد الحساب، أو اضغط «اتصل دلوقتي» لو جدّدت (الباقي $left ثانية)."
            lastAttempt = fatalMsg!!
            return false
        }
        val plan = buildAttempts(link)
        val tried = ArrayList<String>()
        for ((i, at) in plan.withIndex()) {
            stage = if (i == 0) "جاري الاتصال بالسيرفر..." else "محاولة تانية: ${at.label}..."
            if (trySsh(at.link)) {
                rememberGood(at.label)
                rejectTimes.remove(key)
                clearBackoff()
                if (i > 0) { lastError = null; stage = "متصل (بعد: ${at.label})" }
                return true
            }
            tried.add(at.label + ": " + (lastAttempt.lineSequence().firstOrNull() ?: "فشل").take(140))
            // سبب مش في الشبكة (حساب/SNI/باسورد): السلم بيقف هنا، مفيش فايدة من الطرق التانية
            if (fatalMsg != null) {
                if (lastKind == FailKind.REJECTED) {
                    rejectTimes[key] = System.currentTimeMillis()
                    backoffKey = key
                    backoffUntil = System.currentTimeMillis() + REJECT_BACKOFF_MS
                }
                break
            }
            if (i < plan.size - 1) { try { Thread.sleep(900) } catch (_: InterruptedException) {} }
        }
        // الرسالة بتفضل سطر واحد واضح لما السبب معروف؛ قايمة "جرّبت بالترتيب" بتبان بس
        // لما كل المحاولات تفشل لأسباب شبكة (ساعتها الترتيب نفسه هو المعلومة المفيدة)
        if (tried.size > 1 && fatalMsg == null) {
            lastAttempt = "جرّبت بالترتيب:\n" + tried.mapIndexed { i, s -> "${i + 1}) $s" }.joinToString("\n")
        }
        return false
    }

    @Volatile private var allowedApps: Array<String>? = null
    @Volatile private var dnsPref: String? = null
    @Volatile private var mtuPref: Int = 1400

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
                    // بدل 3 محاولات متطابقة: بنجرّب الأصل + بدائل الإصلاح الذاتي (بدون الطلب التمهيدي،
                    // WebSocket، SSL/بدون SSL على بورت تاني) وبعدها بس بنقول السبب واللي اتجرّب.
                    ok = connectWithPlan(link)
                    // مع إعادة الاتصال التلقائي: لو فشلت كل البدائل (مش لسبب نهائي) نكمّل ونعيد في الخلفية
                    if (!ok && (!autoReconnect || fatalMsg != null)) {
                        throw IllegalStateException(fatalMsg ?: "$lastAttempt\nكل البدائل فشلت. غالباً الباقة خلصت أو الحساب مانع التمرير.")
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
            val mtu = mtuPref.coerceIn(1200, 1500)
            val b = Builder().setSession("Shadow Tunnel Plus").setMtu(mtu)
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
            // الفحص بيستخدم protect بتاع الخدمة، فسوكيتاته تطلع على الشبكة الحقيقية مش من جوه النفق
            protectHook = { sk -> try { protect(sk) } catch (_: Throwable) { false } }

            val cfg = File(filesDir, "tun.yml")
            val yml = StringBuilder("tunnel:\n  mtu: $mtu\n  ipv4: 198.18.0.1\nsocks5:\n  port: ${LinkParser.SOCKS_PORT}\n  address: 127.0.0.1\n")
            // mapdns بيرد على استعلامات DNS للعناوين اللي جوه الـ range اللي تحته بس.
            // الـ range كان 100.64.0.0/10 والجهاز مأخد 198.18.0.2 كـ DNS، يعني الاستعلام كان بيعدّي
            // من النفق ومحدش بيرد عليه (النت يفتح بالـ IP ويفشل بالأسماء).
            if (isSsh) yml.append("mapdns:\n  address: 198.18.0.2\n  port: 53\n  network: 198.18.0.0\n  netmask: 255.255.0.0\n  cache-size: 10000\n")
            else yml.append("  udp: 'udp'\n")
            // ضبط hev: بافر TCP أكبر ومهل معقولة = سرعة تنزيل أعلى وثبات أحسن
            // tcp-read-write-timeout كان 120 ثانية: أي اتصال ساكت دقيقتين (تاب مفتوح، websocket، لعبة) كان بيتقفل.
            // بقى 10 دقايق، والبافر والكونكت تايموت اتوسّعوا عشان الشبكة البطيئة. الـ MTU بقى 1400 فوق وتحت
            // لأن 1500 + هيدرات SSH/TCP بتعمل تجزئة، والشبكات المحمولة بترمي الأجزاء دي فيقف التحميل.
            yml.append("misc:\n  tcp-buffer-size: 262144\n  connect-timeout: 15000\n  tcp-read-write-timeout: 600000\n  log-level: warn\n")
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
        lastKind = null
        val eng = SshEngine(link, { stage = it }, { sk -> protect(sk) }, fastOk, compress && fastOk, dnsPref ?: "1.1.1.1", tunnelDns, dnsMode)
        try { eng.start() } catch (e: Throwable) {
            fastOk = false
            try { eng.stop() } catch (_: Throwable) {}
            val f = classify(e, link)
            lastAttempt = f.line
            lastKind = f.kind
            // باسورد غلط، أو السيرفر قفل أثناء التفاوض، أو رد HTTP على الـ Payload: الإعادة على
            // نفس السيرفر مش هتغيّر حاجة، فبنوقف على طول برسالة واحدة فيها الخطأ والسبب والحل.
            if (f.fatal) fatalMsg = f.line
            return false
        }
        ssh = eng
        stage = "فحص النفق..."
        if (eng.selfTestBlocking()) {
            // فحص DNS حقيقي بعد ما النفق يقوم: بيظهر في التشخيص بنتيجة صريحة (نجح/فشل + المزوّد + الزمن)
            try { eng.dnsProbe() } catch (_: Throwable) {}
            return true
        }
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
                if (connectWithPlan(sshLink)) { stage = "متصل"; backoff = 2000L; continue }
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
        protectHook = null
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

