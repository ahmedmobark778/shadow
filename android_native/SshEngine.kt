package PKG

import android.annotation.SuppressLint
import android.net.Uri
import android.os.Build
import com.jcraft.jsch.ChannelDirectTCPIP
import com.jcraft.jsch.JSch
import com.jcraft.jsch.Session
import com.jcraft.jsch.SocketFactory
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.io.InputStream


import java.io.OutputStream
import java.io.PushbackInputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import java.security.cert.X509Certificate
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

/**
 * سجل JSch: المكتبة نفسها بتكتب سبب القطع (session is down، channel closed،
 * connection reset…). من غير السجل ده إحنا بنشوف «الجلسة اتقفلت» بس ومش عارفين مين
 * قفلها ولا ليه. بنحتفظ بآخر ٦ سطور ونعرضهم في التشخيص.
 */
object JschLog {
    private val lines = ArrayDeque<String>()
    @Volatile var installed = false
    fun install() {
        if (installed) return
        installed = true
        try {
            com.jcraft.jsch.JSch.setLogger(object : com.jcraft.jsch.Logger {
                override fun isEnabled(level: Int): Boolean = level >= com.jcraft.jsch.Logger.WARN
                override fun log(level: Int, message: String) {
                    val lvl = when (level) {
                        com.jcraft.jsch.Logger.ERROR, com.jcraft.jsch.Logger.FATAL -> "ERR"
                        com.jcraft.jsch.Logger.WARN -> "WARN"
                        else -> "INFO"
                    }
                    add("$lvl $message")
                }
            })
        } catch (_: Throwable) {}
    }
    @Synchronized fun add(m: String) {
        if (lines.size > 6) lines.removeFirst()
        val t = java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.US).format(java.util.Date())
        lines.addLast("$t $m")
    }
    @Synchronized fun tail(n: Int = 3): String = lines.toList().takeLast(n).joinToString(" • ")
    @Synchronized fun clear() = lines.clear()
}

/**
 * نفق SSH: [TCP أو بروكسي] -> [TLS بـ SNI] -> [payload] -> SSH -> SOCKS5 محلي على 127.0.0.1:10808
 * mode: ssl | payload | ssl_payload | direct
 * رابط الكونفج: ssh://user:pass@host:port?mode=..&sni=..&payload=..&proxy=host:port
 */
class SshEngine(
    private val link: String,
    private val onStage: (String) -> Unit = {},
    // بيستثني سوكيت SSH بس من النفق (VpnService.protect)، وباقي ترافيك التطبيق (الدردشة وغيره) بيعدّي من النفق
    private val protect: (Socket) -> Boolean = { true },
    // تسريع: شفرات GCM وضغط البيانات (لو السيرفر مدعومهم). لو فشل الاتصال بيرجع للافتراضي تلقائياً
    private val fast: Boolean = true,
    private val compress: Boolean = true,
    // حل الأسماء عند العميل من خلال النفق (زي NetMod) بدل ما السيرفر يحلها بـ DNS بتاعه البطيء
    private val dnsServer: String = "1.1.1.1",
    private val tunnelDns: Boolean = true,
    // حل الاسم من الشبكة الحقيقية (مش من النفق). التطبيق نفسه جوه النفق، فمحلّل النظام
    // بيرجّع عنوان وهمي من 198.18.0.0/15، والاتصال بعنوان وهمي بيفضل معلّق.
    private val resolveReal: ((String) -> String?)? = null,
    // عنوان الباك-إند بتاعنا: الوجهة دي عمرها ما تتركن. ركن الباك-إند بعد فشلين كان
    // بيعمل انقطاع من صنع التطبيق: الدردشة والدخول ورفع اللوج بيقعوا ٥ دقايق.
    private val ownHost: String = "shadow-backend-ten.vercel.app"
) {
    companion object {
        const val SOCKS_PORT = 10808
        // مهل ثابتة: من غيرها سيرفر بيفتح TCP وبيسكت كان بيخلّي المصافحة (TLS/SSH) معلّقة للأبد
        private const val CONNECT_TIMEOUT_MS = 12000
        // ١٢ ثانية كانت على الحد: سيرفر ألمانيا قاس ١١.٥ ثانية في اختبار conn_check،
        // وأي رفّة بسيطة كانت بتخليه يفشل عند TLS. ١٨ بتسيب هامش من غير ما الاتصال الميت يطول.
        private const val HANDSHAKE_TIMEOUT_MS = 18000
        // فشلين كانوا قليلين: أي تعتيم شبكة لحظي كان بيركن وجهة شغالة ٥ دقايق. بقى ٤ فشول
        // وباك-أوف (٢ ← ٤ ← ٨ ← ١٠ دقايق كحد أقصى) بدل حيطة ثابتة.
        private const val PARK_AFTER = 4
        private fun parkMs(fails: Int): Long =
            minOf(120_000L shl (fails - PARK_AFTER).coerceIn(0, 3), 600_000L)
        // سياق TLS واحد: إعادة استخدامه بتخلي الجلسة تتعاد (session resumption) بدل مصافحة كاملة كل محاولة
        private val sslCtx: SSLContext by lazy {
            val trustAll = arrayOf<TrustManager>(object : X509TrustManager {
                override fun checkClientTrusted(c: Array<X509Certificate>?, a: String?) {}
                override fun checkServerTrusted(c: Array<X509Certificate>?, a: String?) {}
                override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
            })
            SSLContext.getInstance("TLS").apply { init(null, trustAll, SecureRandom()) }
        }
    }

    /**
     * السيرفر أو البروكسي رفض طلب الـ Payload (400/403/404/5xx) أو قفل الاتصال بعده.
     * ده رد مؤقت: البروكسي بيرفض شوية وبعدين يقبل، فالمحاولة الجاية ممكن تنجح.
     * عشان كده مش سبب نهائي (البايلود الغلط/الناقص بيفضل IllegalStateException).
     */
    class PayloadRejected(message: String) : java.io.IOException(message)

    private var session: Session? = null
    // السوكيت الخام: لازم نقدر نقفله من ثريد تاني عشان نفكّ مصادقة معلّقة
    @Volatile private var rawSock: Socket? = null
    private var server: ServerSocket? = null
    @Volatile private var running = false
    // المحاولة اتلغت (مهلة/قطع): لو المصادقة خلصت بعد كده منسيبش الجلسة تقوم
    @Volatile private var aborted = false
    // آخر مرة عدّت بايتات فعلية من النفق (أي اتجاه) — الفحص الدوري بيعتمد عليها
    @Volatile private var lastData = System.currentTimeMillis()

    fun start() {
        val u = Uri.parse(link)
        val host = u.host ?: throw IllegalArgumentException("عنوان السيرفر ناقص")
        val port = if (u.port > 0) u.port else 22
        val enc = u.encodedUserInfo ?: ""
        val user = Uri.decode(enc.substringBefore(':'))
        val pass = Uri.decode(enc.substringAfter(':', ""))
        // مفيش تخمين للوضع من البورت: الوضع بييجي من اللينك بالحرف. لو مش موجود،
        // الافتراضي مباشر — مش SSL. (التخمين من البورت كان بيخلّي كونفج على ٤٤٣
        // يتعامل كـ SSL من غير ما حد يقول كده.)
        val mode = u.getQueryParameter("mode") ?: "direct"
        val sni = (u.getQueryParameter("sni") ?: "").ifBlank { host }
        // بايلودات NetMod / HTTP Custom بتتكتب بـ + بدل المسافات (زي GET+/cdn-cgi/trace+HTTP/1.1).
        // لو بعتناها زي ما هي، أول سطر بيطلع مش طلب HTTP صحيح والسيرفر بيرد 400 غامض.
        val payload = normalizePayload(u.getQueryParameter("payload") ?: "")
        // بايلود اتقصّ وهو بيتلصق: نقول السبب بالعربي بدل ما نبعت طلب مكسور
        payloadProblem(payload)?.let { throw IllegalStateException(it) }
        val useSsl = mode == "ssl" || mode == "ssl_payload"
        val usePayload = (mode == "payload" || mode == "ssl_payload") && payload.isNotBlank()
        // نفق البروكسي بتاع Payload بس: وضع SSL لا بيستخدمه ولا بيتأثر بيه
        val proxy = if (mode == "payload" || mode == "ssl_payload") u.getQueryParameter("proxy")?.takeIf { it.contains(":") } else null

        // 1) TCP: مباشر أو عن طريق بروكسي (الـ payload هو اللي بيطلب من البروكسي يوصّل للسيرفر)
        val tHost = proxy?.substringBeforeLast(':') ?: host
        val tPort = proxy?.substringAfterLast(':')?.toIntOrNull() ?: port
        // الاتصال + المصافحة. لو الـ SNI المستعار (اسم موقع تاني بيتخبى وراه الاتصال) فشل،
        // بنعيد المحاولة مرة واحدة باسم السيرفر نفسه قبل ما نحسب المحاولة فاشلة:
        // «ekb.eg» مثلاً موقع بنك، وممكن يكون محجوب على شبكات مصرية، فكل محاولة SSL تفشل
        // من غير ما يكون السيرفر نفسه فيه حاجة.
        fun openConn(useSni: String): Socket {
            val s = Socket()
            s.bind(null)   // بيعمل الـ fd فعلياً، لازم قبل protect
            if (!protect(s)) throw java.io.IOException("فشل استثناء سوكيت SSH من النفق (protect)")
            onStage("جاري الاتصال بـ $tHost:$tPort ...")
            s.tcpNoDelay = true
            s.keepAlive = true
            try { s.receiveBufferSize = 8 * 1024 * 1024; s.sendBufferSize = 8 * 1024 * 1024 } catch (_: Throwable) {}
            val tIp = resolveHost(tHost)
            if (tIp != tHost) onStage("عنوان السيرفر: $tIp")
            s.connect(InetSocketAddress(tIp, tPort), CONNECT_TIMEOUT_MS)
            if (!useSsl) return s
            onStage("مصافحة TLS (SNI: $useSni) ...")
            return tls(s, useSni, tPort)
        }
        val sniLadder = if (useSsl && sni != host) listOf(sni, host) else listOf(sni)
        var usedSni = sniLadder.first()
        var sock: Socket = try {
            openConn(usedSni)
        } catch (e: Throwable) {
            if (sniLadder.size < 2) throw e
            onStage("المصافحة فشلت بالـ SNI المستعار — بحاول باسم السيرفر نفسه...")
            usedSni = sniLadder[1]
            openConn(usedSni)
        }
        try {

            // 3) payload
            var ins: InputStream = sock.getInputStream()
            val outs: OutputStream = sock.getOutputStream()
            if (usePayload) { onStage("إرسال الـ Payload ..."); ins = sendPayload(sock, ins, outs, payload, host, port, usedSni) }

            // 4) SSH فوق السوكيت الجاهز
            onStage("مصادقة SSH ...")
            val finalIn = ins
            val finalSock = sock
            val jsch = JSch()
            val s = jsch.getSession(user, host, port)
            s.setSocketFactory(object : SocketFactory {
                override fun createSocket(h: String?, p: Int): Socket = finalSock
                override fun getInputStream(so: Socket?): InputStream = finalIn
                override fun getOutputStream(so: Socket?): OutputStream = outs
            })
            s.setPassword(pass)
            s.setConfig("StrictHostKeyChecking", "no")
            s.setConfig("PreferredAuthentications", "password,keyboard-interactive")
            // سيرفرات SSH القديمة (شائعة في حسابات النت المجاني)
            s.setConfig("server_host_key", JSch.getConfig("server_host_key") + ",ssh-rsa,ssh-dss")
            s.setConfig("kex", JSch.getConfig("kex") + ",diffie-hellman-group14-sha1,diffie-hellman-group1-sha1")
            if (fast) {
                val ciphers = "aes128-gcm@openssh.com,aes256-gcm@openssh.com,aes128-ctr,aes192-ctr,aes256-ctr"
                s.setConfig("cipher.s2c", ciphers); s.setConfig("cipher.c2s", ciphers)
            }
            if (compress) {
                s.setConfig("compression.s2c", "zlib@openssh.com,zlib,none")
                s.setConfig("compression.c2s", "zlib@openssh.com,zlib,none")
                s.setConfig("compression_level", "6")
            }
            // 10 ثواني في البايلود و25 في SSL: ده إيقاع رسالة الحياة.
            // JSch بيعدّ رسائل الحياة اللي مردّش عليها السيرفر، وأول ما العدّاد يوصل للحد
            // بيقفل الجلسة بنفسه — وسيرفرات SSH المجانية كتير منها مش بترد على
            // keepalive@jcraft.com أصلاً، فالعدّاد بيوصل للحد ويقطع اتصال سليم تماماً.
            // ده كان سبب الانقطاع المنتظم (كل 40 ثانية على 4، وكل ~4 دقايق على 8).
            // العدّاد بقى مفتوح: الجلسة الميتة بتتكشف من الفحص الحقيقي في supervisor،
            // مش من عدّاد رسايل محدش بيرد عليها.
            JschLog.install()
            JschLog.clear()
            s.setServerAliveInterval(if (usePayload) 10000 else 25000)
            s.setServerAliveCountMax(Int.MAX_VALUE)
            rawSock = sock
            s.connect(25000)
            if (aborted) { try { s.disconnect() } catch (_: Throwable) {}; throw java.io.IOException("اتلغت المحاولة") }
            session = s
        } catch (e: Throwable) {
            try { sock.close() } catch (_: Throwable) {}   // ما نسيبش سوكيت مفتوح لما الاتصال يفشل
            // السيرفر قفل بعد الـ Payload: نرفق اللي رد بيه عشان نعرف السبب (صفحة ويب؟ رسالة حظر؟)
            // TLS اشتغل والسيرفر قفل قبل أي بايت SSH: البورت ده مش SSH على السيرفر،
            // وده اللي بيخلي وضع SSL يفشل على بورتات 443 عند مزودين كتير.
            val m0 = e.message ?: ""
            if (useSsl && !usePayload && payloadPeek.isEmpty() && payloadReply.isEmpty() &&
                (m0.contains("closed by foreign host", true) || m0.contains("EOF", true) || m0.contains("End of IO Stream", true))) {
                throw java.io.IOException(
                    "TLS اشتغل، وبعدها السيرفر قفل الاتصال قبل ما يبعت SSH — البورت $port مش SSH على السيرفر ده.\n" +
                    "👉 استخدم بورت 22 (مباشر) مع السيرفر ده، أو خلّي صاحب السيرفر يفتح SSH على 443."
                )
            }
            if (m0.contains("closed by foreign host", true) && (payloadReply.isNotEmpty() || payloadPeek.isNotEmpty())) {
                throw java.io.IOException("connection is closed by foreign host | HTTP: ${payloadReply.ifEmpty { "-" }} | الرد: ${payloadPeek.ifEmpty { "-" }}")
            }
            throw e
        }

        running = true
        // نبضة SSH_MSG_IGNORE كل 20 ثانية: مفيش رد عليها ومش محتاجة رد، بس بتخلّي السيرفر
        // والراوتر على الطريق شايفين ترافيك فميقفلوش الاتصال بسبب السكوت.
        Thread {
            while (running) {
                try { Thread.sleep(20_000) } catch (_: InterruptedException) { break }
                if (!running) break
                try { session?.sendIgnore() } catch (_: Throwable) {}
            }
        }.apply { isDaemon = true }.start()
        val ss = ServerSocket()
        ss.reuseAddress = true
        ss.bind(InetSocketAddress("127.0.0.1", SOCKS_PORT))
        server = ss
        val live = session!!
        Thread { acceptLoop(ss, live) }.start()
        // فحص التمرير الحقيقي في الخلفية: بيغذّي شاشة التشخيص من غير ما يأخّر الاتصال
        // (زمن فتح القناة على سيرفر مشترك ~800 مللي — كان بيتدفع قبل ما الزرار يقول متصل)
        Thread { runSelfTest(live) }.start()
    }

    // ---- تشخيص: كام طلب SOCKS وصل، كام نجح، وآخر سبب فشل ----
    @Volatile private var reqCount = 0
    @Volatile private var okCount = 0
    @Volatile private var failCount = 0
    // «مركون» و«زحمة» مش فشل: كانوا بيتحسبوا مع الفشل فالرقم اللي المستخدم بيحكم بيه غلط
    @Volatile private var parkedCount = 0
    @Volatile private var busyCount = 0
    private var ownIps: Set<String>? = null
    @Volatile private var lastFail = ""
    // أسباب الفشل مجمّعة: «١١ نجح و٩ فشل» لوحدها مش بتقول السبب، والسبب هو اللي يفرق
    // بين فشل مهم (السيرفر رافض وجهة) وفشل عادي (موقع مش موجود أو IPv6).
    private val failWhy = java.util.concurrent.ConcurrentHashMap<String, Int>()
    // آخر كام طلب سوكس: الوجهة والبورت والنتيجة. الشاشة كانت بتقول «طلبات: ١ نجح ٠»
    // وسيبانها كده معناه إننا بنخمّن. بالقايمة دي الشاشة نفسها بتقول الترافيك بيوصل ولا لأ.
    private val reqLog = java.util.concurrent.ConcurrentLinkedDeque<String>()
    private fun logReq(e: String) {
        try { reqLog.addLast(e); while (reqLog.size > 4) reqLog.pollFirst() } catch (_: Throwable) {}
    }
    // هوست فشل مرتين: بنركّنه ٥ دقايق بدل ما كل طلب جديد يستنى ١٢ ثانية على قناة مش هتفتح.
    private val parkedHosts = java.util.concurrent.ConcurrentHashMap<String, Long>()
    private val hostFails = java.util.concurrent.ConcurrentHashMap<String, Int>()
    @Volatile private var selfTest = ""
    @Volatile private var payloadReply = ""
    @Volatile private var payloadPeek = ""
    @Volatile private var payloadSent = ""
    @Volatile private var payloadUnknown = ""
    @Volatile private var payloadFix = ""
    @Volatile private var dnsOk = 0
    @Volatile private var dnsFail = 0
    @Volatile private var dnsHit = 0
    // اسم اترد عليه من غير عنوان A (NXDOMAIN أو مفيش سجل): ده رد سليم مش فشل قناة،
    // وكان بيتحسب «فشل» فالسطر اللي المستخدم بيشوفه يقول ٦١ فشل من ٩٤ وهو مش فشل أصلاً.
    @Volatile private var dnsNoAnswer = 0
    // عدّادات الداتا الحقيقية اللي عدّت من النفق: بنقارنها بعدّاد hev (اللي شايفه التطبيق)
    // وبعدّاد الشبكة عند المستخدم. لو الاتنين متساويين والشركة بتقول الضعف، الزيادة برّه التطبيق.
    // أساس عدّاد واجهة الـ TUN لحظة بدء الجلسة (SshEngine بيتعمل لكل اتصال جديد)،
    // عشان المقارنة تبقى على نفس المدة بدل ما تقسم عدّاد النظام على عدّاد الجلسة.
    private var tunBaseRx = -1L
    private var tunBaseTx = -1L
    init {
        val n = ShadowVpnService.tunIface
        if (n != null) {
            val r = android.net.TrafficStats.getRxBytes(n)
            val x = android.net.TrafficStats.getTxBytes(n)
            if (r >= 0 && x >= 0) { tunBaseRx = r; tunBaseTx = x }
        }
    }

    @Volatile var bytesUp = 0L
        private set
    @Volatile var bytesDown = 0L
        private set
    private val dnsCache = ConcurrentHashMap<String, Pair<String, Long>>()
    private val dnsLocks = ConcurrentHashMap<String, Any>()
    // فشل حديث لاسم معيّن: منضيّعش وقت في إعادة المحاولة كل صفحة
    private val dnsNeg = ConcurrentHashMap<String, Long>()
    // قنوات DNS بتفضل مفتوحة (قناتين لكل مزوّد): بدل فتح قناة SSH جديدة لكل استعلام
    private val dnsPools = ConcurrentHashMap<String, Array<DnsConn>>()
    private val dnsRR = AtomicInteger(0)
    // بيمنع إغراق السيرفر بعشرات طلبات فتح القنوات في نفس اللحظة
    private val openGate = Semaphore(32)
    private val killer = java.util.concurrent.Executors.newSingleThreadScheduledExecutor { r -> Thread(r).apply { isDaemon = true } }
    private val pending = AtomicInteger(0)
    @Volatile private var openMsTotal = 0L
    @Volatile private var openCount = 0

    /// السيرفر/الجبهة قفلت الاتصال قبل أي بانر أو رد HTTP: ده عطل عابر على جبهات 443
    /// (بترفض اتصال وتقبل اللي بعده)، مش دليل إن السيرفر ميت.
    private fun isPrematureClose(msg: String): Boolean {
        val m = msg.lowercase()
        return m.contains("closed by foreign host") || m.contains("eof") ||
            m.contains("end of io stream") || m.contains("connection reset")
    }

    private fun why(code: Int): String = when (code) {
        -1 -> "مهلة: السيرفر ما ردّش على طلب فتح القناة"
        1 -> "السيرفر رفض: التمرير ممنوع على الحساب ده"
        2 -> "السيرفر ما قدرش يتصل بالوجهة"
        3 -> "السيرفر مش بيدعم نوع القناة"
        4 -> "السيرفر مشغول (موارد)"
        else -> "رد السيرفر بكود $code"
    }

    /// الوجهة دي بتاعتنا؟ الباك-إند عمره ما يتركن: ركنه بيقطع الدردشة والدخول ورفع
    /// اللوج، والشاشة بتقول «فشل» على حاجة إحنا رفضناها.
    private fun isOwnTarget(host: String, target: String): Boolean {
        val h = host.lowercase()
        if (h == ownHost.lowercase() || h.endsWith(".vercel.app")) return true
        val ips = ownIps ?: try {
            java.net.InetAddress.getAllByName(ownHost).map { it.hostAddress ?: "" }.toSet()
        } catch (_: Throwable) { emptySet<String>() }.also { ownIps = it }
        return target in ips
    }

    fun diag(): String =
        "اختبار النفق: ${selfTest.ifEmpty { "..." }}\nطلبات: $reqCount • نجح: $okCount • فشل: $failCount • مركون: $parkedCount • زحمة: $busyCount" +
            // عدّاد رسايل الحياة عند JSch: لازم يبقى مفتوح (Int.MAX_VALUE) عشان ميقفلش جلسة سليمة
            "\nعدّاد حياة الجلسة: ${session?.getServerAliveCountMax()?.let { if (it >= Int.MAX_VALUE) "مفتوح (مقصود)" else "$it" } ?: "-"} • نبضة كل 20ث" +
            "\nسجل SSH: ${JschLog.tail().ifBlank { "-" }}" +
            "\nقنوات معلّقة: ${pending.get()} • متوسط فتح القناة: ${if (openCount > 0) openMsTotal / openCount else 0} ms" +
            "\nداتا النفق: طالع ${bytesUp / 1024} كيلو • نازل ${bytesDown / 1024} كيلو" +
            // مقارنة عدّاد SSH بعدّاد واجهة الـ TUN: لو TUN أكبر بكتير يبقى في إعادة إرسال
            // جوه النفق (تجزئة/MTU) — وده اللي بياكل داتا من غير ما يبان في السرعة.
            tunCompare() +
            (if (tunnelDns) "\nDNS عبر النفق ($dnsServer): نجح $dnsOk • كاش $dnsHit • بدون عنوان $dnsNoAnswer • فشل $dnsFail" else "") +
            (if (payloadSent.isNotEmpty()) "\nالطلب اللي اتبعت: $payloadSent" else "") +
            (if (payloadFix.isNotEmpty()) "\n$payloadFix" else "") +
            (if (payloadUnknown.isNotEmpty()) "\nتوكنات مش مدعومة: $payloadUnknown" else "") +
            (if (payloadReply.isNotEmpty()) "\nرد الـ Payload: $payloadReply" else "") +
            (if (payloadPeek.isNotEmpty()) "\nرد السيرفر: $payloadPeek" else "") +
            hevLine() +
            (if (reqLog.isNotEmpty()) "\nآخر الطلبات: ${reqLog.joinToString(" • ")}" else "") +
            (if (lastFail.isNotEmpty()) "\nآخر خطأ: $lastFail" else "") +
            (if (failWhy.isNotEmpty()) "\nأسباب الفشل: " + failWhy.entries.sortedByDescending { it.value }.take(3).joinToString(" • ") { "${it.key} ×${it.value}" } else "")

    /**
     * عدّاد محرك النفق (hev) جنب عدّاد SSH.
     * السطر ده بيقول بالظبط مين اللي واقف: الجهاز مش بيبعت، ولا hev مش بيقرا،
     * ولا القراية شغالة والقناة هي اللي مقفولة.
     */
    private fun hevLine(): String {
        val st = ShadowVpnService.hevStats()
        if (st.isEmpty()) return ""
        // hev بيرجّع [tx_packets, tx_bytes, rx_packets, rx_bytes] — قبل كده كنا بنقرا
        // [0] و[1] ونسميهم «طالع/نازل»، يعني كنا بنعرض عدد الباكتات كأنه بايتات
        // وبنعرض الطالع بس. ده اللي خلّى الرقم يبان صفر وهو مش صفر.
        val tx = st.getOrElse(1) { 0L }
        val rx = st.getOrElse(3) { 0L }
        val verdict = when {
            tx == 0L && rx == 0L && bytesUp + bytesDown > 0 -> " ← محرك النفق ماسكش ولا بايت"
            tx == 0L && rx == 0L -> " ← لسه مفيش ترافيك من الجهاز"
            else -> ""
        }
        val eng = "\nالمحرك: بدأ=${if (ShadowVpnService.engineStartOk == true) "نعم" else "لأ"} • شغال=${if (ShadowVpnService.engineRunningNow) "نعم" else "لأ"}"
        return "\nمحرك النفق (hev): طالع ${tx / 1024} كيلو • نازل ${rx / 1024} كيلو$verdict" + eng
    }

    /// سطر مقارنة: اللي عدّى على واجهة الـ TUN مقابل اللي عدّى على SSH.
    /// النسبة ١.٠ = مفيش زيادة. ٢.٠ = التطبيق بيستهلك الضعف (إعادة إرسال).
    private fun tunCompare(): String {
        val name = ShadowVpnService.tunIface ?: return ""
        val nowRx = android.net.TrafficStats.getRxBytes(name)
        val nowTx = android.net.TrafficStats.getTxBytes(name)
        if (nowRx < 0 || nowTx < 0) return ""
        // عدّاد النظام بيعدّ من أول ما التليفون قام، وعدّاد SSH بيبدأ مع الجلسة دي.
        // قسمة الاتنين على بعض كانت بتطلع ٢٢٨٩٨ (رقم مالوش معنى). بنطرح أساس الجلسة
        // اللي اتاخد لحظة بدء الاتصال، فالطرفين بيقيسوا نفس المدة.
        if (tunBaseRx < 0 || tunBaseTx < 0) return ""
        val rx = nowRx - tunBaseRx
        val tx = nowTx - tunBaseTx
        if (rx < 0 || tx < 0) return ""
        val down = if (bytesDown > 0) rx.toDouble() / bytesDown.toDouble() else 0.0
        val up = if (bytesUp > 0) tx.toDouble() / bytesUp.toDouble() else 0.0
        fun f(x: Double) = if (x <= 0) "-" else String.format(java.util.Locale.US, "%.2f", x)
        return "\nداتا الـ TUN: طالع ${tx / 1024} كيلو • نازل ${rx / 1024} كيلو • TUN/SSH نازل ${f(down)} • طالع ${f(up)}" +
            "\n/proc/net/dev: ${procTun()}"
    }

    // بعد ما SSH يتصل: نفتح قناة direct-tcpip فعلية ونبعت طلب HTTP صغير. بيكشف لو السيرفر مانع التمرير أو مفيش نت خارجه.
    private fun runSelfTest(s: Session) {
        Thread {
            var chRef: ChannelDirectTCPIP? = null
            try {
                val ch = s.openChannel("direct-tcpip") as ChannelDirectTCPIP
                chRef = ch
                // ٤٤٣ + مصافحة TLS كاملة جوه القناة: ٨٠ محجوب على سيرفرات كتير (09vpn
                // وغيرها) فكان بيدّي «فشل» والمسار سليم. المصافحة معناها بايتات رايحة
                // وجاية فعلاً، مش قناة اتفتحت وخلاص.
                val h = "www.google.com"; val p = 443
                ch.setHost(h); ch.setPort(p)
                val ci = ch.inputStream; val co = ch.outputStream
                ch.connect(10000)
                val ss = javax.net.ssl.SSLContext.getDefault().socketFactory
                    .createSocket(ChanSocket(ci, co), h, p, true) as javax.net.ssl.SSLSocket
                ss.soTimeout = 8000
                ss.startHandshake()
                try { ss.close() } catch (_: Throwable) {}
                selfTest = "ناجح (TLS كامل عدّى من قناة SSH)"
                try { ch.disconnect() } catch (_: Throwable) {}
            } catch (e: Throwable) {
                val code = try { chRef?.exitStatus ?: -1 } catch (_: Throwable) { -1 }
                selfTest = "فشل: ${why(code)}"
            }
        }.start()
    }

    // الحكم على النفق لازم يطابق الأرقام: قبل كده كان بيقول «ناجح» على قناة واحدة
    // فتحت، وساعتها الطلبات 1920 ونجح 57 — يعني ٣٪. النسبة هي الحكم.
    val selfTestText: String get() {
        val r = reqCount; val ok = okCount
        if (r >= 20) {
            val pct = (ok * 100) / r
            if (pct < 50) return "ضعيف: نجح $ok من $r طلب ($pct٪) — السيرفر مش بيفتح قنوات بسرعة"
            if (pct < 85) return "مقبول: نجح $ok من $r طلب ($pct٪)"
            return "ناجح: نجح $ok من $r طلب ($pct٪)"
        }
        return selfTest
    }

    /**
     * فحص تمرير حقيقي: بيفتح قناة `direct-tcpip` لوجهتين معروفين، وأول قناة تفتح = السيرفر بيمرّر.
     *
     * الباج اللي كان هنا: الشرط كان `code != 1`، والـ `exitStatus` مش بيتحط أصلاً على قناة
     * `direct-tcpip` (بييجي من رسالة exit-status بتاعة قنوات الجلسة)، فبيرجع -1 في كل الحالات —
     * والمهلة كذلك. يعني الفحص كان بيرجّع true مهما حصل، حتى للسيرفر اللي بيسلّم SSH ومش بيمرّر
     * ولا بايت. ده كان بيخلي التطبيق يقول «متصل» وهو مش موصّل حاجة. دلوقتي أي استثناء = فشل.
     */
    /**
     * سوكيت وهمي فوق قناة SSH، عشان TLS الحقيقي يشتغل جوه القناة.
     * بدونه أقوى فحص عندنا كان «القناة اتفتحت» — وسيرفر بيقبل القناة ويرفض يمرّر
     * (بورت محجوب أو payload مش شغال) كان بيطلع «ناجح» والترافيك صفر.
     */
    private class ChanSocket(private val ci: InputStream, private val co: OutputStream) : java.net.Socket() {
        override fun getInputStream(): InputStream = ci
        override fun getOutputStream(): OutputStream = co
        override fun isConnected(): Boolean = true
        override fun isClosed(): Boolean = false
        override fun setSoTimeout(t: Int) {}
        override fun setTcpNoDelay(b: Boolean) {}
        override fun close() {
            try { co.close() } catch (_: Throwable) {}
            try { ci.close() } catch (_: Throwable) {}
        }
    }

    /**
     * فحص حقيقي: مصافحة TLS كاملة على ٤٤٣ جوه قناة SSH.
     * النجاح = بايتات رايحة وجاية، مش قناة اتفتحت وخلاص.
     * و٤٤٣ الأول لأن سيرفرات 09vpn بتحجب ٨٠، فالفحص القديم كان بيقول «فشل» والمسار سليم.
     */
    fun selfTestBlocking(budgetMs: Int = 9000): Boolean {
        val s = session ?: return false
        var reason = "مفيش رد من السيرفر"
        for ((h, p) in listOf("www.google.com" to 443, "connectivitycheck.gstatic.com" to 443)) {
            var ch: ChannelDirectTCPIP? = null
            try {
                ch = s.openChannel("direct-tcpip") as ChannelDirectTCPIP
                ch.setHost(h); ch.setPort(p)
                val ci = ch.inputStream; val co = ch.outputStream
                ch.connect(budgetMs)
                if (p == 443) {
                    val ss = javax.net.ssl.SSLContext.getDefault().socketFactory
                        .createSocket(ChanSocket(ci, co), h, p, true) as javax.net.ssl.SSLSocket
                    ss.soTimeout = 5000
                    ss.startHandshake()
                    try { ss.close() } catch (_: Throwable) {}
                    selfTest = "ناجح (TLS كامل جوه النفق)"
                } else {
                    co.write("GET /generate_204 HTTP/1.0\r\nHost: $h\r\n\r\n".toByteArray()); co.flush()
                    val got = java.util.concurrent.atomic.AtomicInteger(0)
                    val t = Thread { try { val n = ci.read(ByteArray(32)); if (n > 0) got.set(n) } catch (_: Throwable) {} }
                    t.isDaemon = true; t.start(); t.join(5000)
                    if (got.get() <= 0) { reason = "القناة فتحت بس مفيش بيانات رجعت ($p)"; continue }
                    selfTest = "ناجح (بيانات رجعت من السيرفر)"
                }
                lastData = System.currentTimeMillis()
                return true
            } catch (e: Throwable) {
                val code = try { ch?.exitStatus ?: -1 } catch (_: Throwable) { -1 }
                reason = why(code)
            } finally {
                try { ch?.disconnect() } catch (_: Throwable) {}
            }
        }
        selfTest = "فشل: $reason"
        return false
    }

    /** النفق لسه شغال؟ (جلسة SSH متصلة وسوكيت الـ SOCKS المحلي مفتوح) */
    fun isAlive(): Boolean = running && (session?.isConnected == true) && (server?.isClosed == false)

    /** تشريح isAlive: أي شرط من التلاتة اللي وقع — بيتسجل وقت القطع. */
    /** عدّاد واجهة الـ tun من /proc/net/dev — مصدر تاني غير TrafficStats.
     *  لو الاتنين صفر يبقى مفيش حزمة دخلت الواجهة أصلاً؛ لو /proc بيتحرك
     *  وعدّاد المحرك لأ، يبقى الحزم بتوصل والمحرك هو اللي مش قاري. */
    fun procTun(): String {
        val name = ShadowVpnService.tunIface ?: return "الواجهة مش معروفة"
        return try {
            java.io.File("/proc/net/dev").readLines().forEach { l ->
                val i = l.indexOf(':')
                if (i > 0 && l.substring(0, i).trim() == name) {
                    val f = l.substring(i + 1).trim().split(Regex("\\s+"))
                    if (f.size >= 9) return "${f[0].toLong() / 1024} كيلو نازل • ${f[8].toLong() / 1024} كيلو طالع"
                }
            }
            "الواجهة $name مش في /proc/net/dev"
        } catch (e: Throwable) { "مقدرتش أقرا /proc/net/dev: ${e.javaClass.simpleName}" }
    }

    fun aliveParts(): String =
        "running=$running session=${session?.isConnected == true} serverOpen=${server?.isClosed == false}"

    /** كام مللي من آخر بايت عدّى من النفق */
    fun idleMs(): Long = System.currentTimeMillis() - lastData

    /**
     * فحص حياة حقيقي: بيفتح قناة SSH فعلية على وجهة معروفة ويقفلها.
     * بيكشف الجلسة الميتة اللي JSch لسه شايفها "متصلة" — لما الشبكة تقطع من غير أي إشارة،
     * الكلاينت بيفضل مستني للأبد ومفيش حاجة بتقول إن النفق بقى صندوق مقفول.
     */
    fun probeAlive(budgetMs: Int = 5000): Boolean {
        val s = session ?: return false
        if (!s.isConnected) return false
        var ch: ChannelDirectTCPIP? = null
        val t0 = System.currentTimeMillis()
        return try {
            ch = s.openChannel("direct-tcpip") as ChannelDirectTCPIP
            ch.setHost("www.google.com"); ch.setPort(443)
            ch.connect(budgetMs)
            lastData = System.currentTimeMillis()
            true
        } catch (_: Throwable) {
            // رد سريع (السيرفر رفض التمرير أو الوجهة مش متاحة منه) = الجلسة عايشة.
            // سكوت لحد آخر المهلة = مفيش حد بيرد، يعني الجلسة ميتة حتى لو JSch لسه شايفها متصلة.
            System.currentTimeMillis() - t0 < budgetMs * 3 / 4
        } finally {
            try { ch?.disconnect() } catch (_: Throwable) {}
        }
    }

    fun stop() {
        aborted = true
        running = false
        try { killer.shutdownNow() } catch (_: Throwable) {}
        // قنوات DNS المفتوحة بتتقفل مع الجلسة، وإلا السيرفر بيفضل شايفها معلّقة
        try { dnsPools.values.forEach { pool -> pool.forEach { it.close() } } } catch (_: Throwable) {}
        dnsPools.clear()
        try { server?.close() } catch (_: Throwable) {}
        try { session?.disconnect() } catch (_: Throwable) {}
        // قفل السوكيت الخام بيفكّ أي قراءة معلّقة (مصادقة معلّقة مثلاً)
        try { rawSock?.close() } catch (_: Throwable) {}
        rawSock = null
        server = null; session = null
    }

    // ---------- TLS (بدون التحقق من الشهادة: SNI الوهمي بيبوّظ التحقق، وأمان الاتصال من SSH نفسه) ----------
    @SuppressLint("TrustAllX509TrustManager", "CustomX509TrustManager")
    private fun tls(raw: Socket, sni: String, port: Int): Socket {
        val s = sslCtx.socketFactory.createSocket(raw, sni, port, true) as SSLSocket
        // SNIHostName بيرفض عناوين الـ IP ويرمي IllegalArgumentException، فبنستخدمه مع الأسماء بس
        if (Build.VERSION.SDK_INT >= 24 && !isIpLiteral(sni)) {
            try {
                val p = s.sslParameters
                p.serverNames = listOf(SNIHostName(sni))
                // ALPN: بعض الـ CDN (Cloudflare وغيره) بترد 400 أو تقفل الاتصال لو مفيش بروتوكول معلن
                try { p.applicationProtocols = arrayOf("http/1.1") } catch (_: Throwable) {}
                s.sslParameters = p
            } catch (_: Throwable) {}
        }
        // من غير مهلة قراءة، سيرفر بيفتح TCP وبيسكت كان بيخلّي المصافحة معلّقة للأبد (التطبيق يفضل "بيتصل")
        raw.soTimeout = HANDSHAKE_TIMEOUT_MS
        s.startHandshake()
        raw.soTimeout = 0
        return s
    }

    private fun isIpLiteral(h: String): Boolean =
        Regex("^\\d{1,3}(\\.\\d{1,3}){3}$").matches(h) || h.contains(':')

    // ---------- Payload ----------
    // ---------- مساعدات الـ Payload ----------
    // [ua] بيرجع UA بتاع لابتوب/ديسكتوب: الطلب بيبان جاي من كمبيوتر ويندوز مش من
    // موبايل أندرويد، وده اللي المستخدم طلبه (التطبيق يتصرف كإنه PC). [random-ua]
    // لسه بياخد واحد عشوائي من البول عشان مسارات بتدور على تنويع.
    private val UA_DESKTOP = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36"
    private val UA_POOL = listOf(
        "Mozilla/5.0 (Linux; Android 13; SM-G991B) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36",
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36",
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.2 Mobile/15E148 Safari/604.1"
    )

    private fun randomToken(n: Int): String {
        val abc = "abcdefghijklmnopqrstuvwxyz0123456789"
        val sb = StringBuilder(n)
        repeat(n) { sb.append(abc[SecureRandom().nextInt(abc.length)]) }
        return sb.toString()
    }

    private fun unknownNote(unknown: List<String>): String =
        if (unknown.isEmpty()) "" else "\nتوكنات في الـ Payload مش مدعومة عندنا: " + unknown.joinToString(" ")

    // NetMod / HTTP Custom بيكتبوا البايلود بـ + بدل المسافة. لو شكله كده بنحوّل الـ + لمسافات،
    // و %2B بتفضل علامة + حقيقية. لو البايلود مكتوب بمسافات عادية بنسيبه زي ما هو.
    // نافذة قناة SSH: 1MB نافذة + 32KB باكيت بيدّوا سرعة أعلى بكتير على نفس الخط.
    // setLocalWindowSizeMax / setLocalWindowSize / setLocalPacketSize في JSch 0.2.18 package-private،
    // فمينفعش نناديها مباشرة من Kotlin — بنناديها reflection ولو فشلت بنسيب الافتراضي (64KB) وبنكمل.
    private fun tuneChannelWindow(ch: Any) {
        try {
            val cls = Class.forName("com.jcraft.jsch.Channel")
            // ٢ ميجا مش ٦٤: JSch بيحجز بافر بحجم النافذة **لكل قناة**، و٦٤ ميجا × عشرات
            // القنوات = انفجار رام بيقتل الجلسات قبل ما تنقل داتا. ٢ ميجا عند ١٠٠ مللي
            // خطوة = ٢٠ ميجا/ثانية نظرياً، أكتر من أي خط موبايل.
            val pairs = listOf("setLocalWindowSizeMax" to 2 * 1024 * 1024, "setLocalWindowSize" to 2 * 1024 * 1024, "setLocalPacketSize" to 32 * 1024)
            for ((name, value) in pairs) {
                try {
                    val m = cls.getDeclaredMethod(name, Int::class.javaPrimitiveType)
                    m.isAccessible = true
                    m.invoke(ch, value)
                } catch (_: Throwable) {}
            }
        } catch (_: Throwable) {}
    }

    private fun normalizePayload(src: String): String {
        var t = src
        if (t.contains('+')) {
            val plusSpaced = Regex("(?i)^\\s*(CONNECT|GET|POST|PUT|PATCH|HEAD|OPTIONS|DELETE)\\+").containsMatchIn(t) ||
                Regex("(?i)\\+HTTP/1\\.[01]").containsMatchIn(t)
            if (plusSpaced) {
                payloadFix = "الـ + في البايلود اتحوّلت لمسافات (زي ما نت مود بيكتبها)"
                t = t.replace("%2B", "\uE000", true).replace("+", " ").replace("\uE000", "+")
            }
        }
        // مسافة زيادة قبل نهاية السطر بتخلّي قيمة الهيدر مش نضيفة (زي "Host: [host] [crlf]")
        return t.replace(Regex(" +(?=\\[crlf\\]|\\[cr\\]|\\[lf\\]|\\[split\\]|\\[instant_split\\]|\\[delay_split\\]|$)", RegexOption.IGNORE_CASE), "")
    }

    // بايلود HTTP ناقص (اتقصّ في النص) -> رسالة واضحة بدل ما نبعته ونجيب 400 من غير سبب مفهوم
    // ---------------- حل اسم السيرفر قبل الاتصال ----------------
    // المشكلة اللي كانت بتوقف البيلود والـ SSL مع بعض: التطبيق بيربط الـ TUN الأول،
    // وساعتها الـ DNS بتاع الجهاز بيبقى جوه نفق لسه مش شغال، فاسم السيرفر مبيتحلّش
    // وكل المحاولات تفشل بـ "مش قادر يوصل لعنوان السيرفر (DNS)".
    // الحل: نسأل سيرفر DNS معروف على سوكيت مستثنى من النفق (protect) قبل أي اتصال.
    private fun dnsOverTcp(host: String, server: String): String? {
        val q = buildDnsQuery(host) ?: return null
        val s = Socket()
        return try {
            s.bind(null)
            if (!protect(s)) { s.close(); return null }
            s.tcpNoDelay = true
            s.connect(InetSocketAddress(server, 53), 5000)
            s.soTimeout = 5000
            val o = s.getOutputStream()
            o.write(byteArrayOf((q.size shr 8).toByte(), q.size.toByte()))
            o.write(q); o.flush()
            val i = s.getInputStream()
            val hi = i.read(); val lo = i.read()
            if (hi < 0 || lo < 0) return null
            val n = (hi shl 8) or lo
            if (n <= 0 || n > 4096) return null
            val b = ByteArray(n); var off = 0
            while (off < n) { val r = i.read(b, off, n - off); if (r < 0) break; off += r }
            parseDnsA(b)
        } catch (_: Throwable) {
            null
        } finally {
            try { s.close() } catch (_: Throwable) {}
        }
    }

    private fun resolveHost(h: String): String {
        if (isIpLiteral(h)) return h
        // ١) الشبكة الحقيقية (bind على غير النفق): العنوان الحقيقي الوحيد الموثوق
        resolveReal?.invoke(h)?.takeIf { it.isNotBlank() && !isFakeIp(it) }?.let { return it }
        // ٢) DNS مباشر على سوكيت محمي (مش جوه النفق)
        for (sv in listOf(dnsServer.ifBlank { "1.1.1.1" }, "1.1.1.1", "8.8.8.8").distinct()) {
            dnsOverTcp(h, sv)?.takeIf { !isFakeIp(it) }?.let { return it }
        }
        // ٣) محلل النظام — بس مش لو رجّع عنوان وهمي
        val sys = try { InetAddress.getByName(h).hostAddress } catch (_: Throwable) { null }
        if (sys != null && !isFakeIp(sys)) return sys
        return h
    }

    /// عناوين 198.18.0.0/15 (مدى الـ benchmark) و100.64.0.0/10 مش عناوين سيرفرات حقيقية:
    /// دي عناوين وهمية بيرجّعها mapdns بتاع hev جوه النفق. الاتصال بيها بيفضل معلّق للأبد،
    /// وده اللي كان بيخلي كل محاولات إعادة الاتصال تفشل على «عنوان السيرفر: 198.18.0.22».
    private fun isFakeIp(ip: String): Boolean {
        val p = ip.split('.')
        if (p.size != 4) return false
        val a = p[0].toIntOrNull() ?: return false
        val b = p[1].toIntOrNull() ?: return false
        // 198.18/15 و100.64/10 مدى mapdns القديم، و10.111.222/24 الحالي
        return (a == 198 && (b == 18 || b == 19)) || (a == 100 && b in 64..127) ||
            (a == 10 && b == 111 && p[2].toIntOrNull() == 222)
    }

    private fun payloadProblem(src: String): String? {
        val t = src.trim()
        if (t.isEmpty()) return null
        val isHttp = Regex("(?i)^\\s*(CONNECT|GET|POST|PUT|PATCH|HEAD|OPTIONS|DELETE)\\s").containsMatchIn(t)
        if (!isHttp) return null
        if (t.count { it == '[' } != t.count { it == ']' })
            return "البايلود ناقص: فيه [ من غير ] ما اتقفلش. آخر جزء فيه: \"${t.takeLast(30)}\""
        val lines = Regex("(?i)\\[crlf\\]|\\r\\n|\\n").split(t).map { it.trim() }
        val first = lines.firstOrNull { it.isNotEmpty() } ?: ""
        if (!Regex("(?i)^[A-Z]+\\s+\\S+\\s+HTTP/1\\.[01]$").matches(first))
            return "البايلود مش طلب HTTP سليم.\nأول سطر لازم يكون زي: GET / HTTP/1.1\nواللي عندك بيبدأ بـ: \"${first.take(60)}\""
        val last = lines.lastOrNull { it.isNotEmpty() } ?: ""
        if (Regex("^[A-Za-z-]+:\\s*\\S*-$").matches(last))
            return "البايلود ناقص: آخر سطر \"$last\" مش مكتمل، غالباً اتقصّ وهو بيتلصق.\nالزق البايلود كامل لحد آخر [crlf][crlf]، ومتسيبش آخر طلب ناقص."
        return null
    }

    // بيقسّم الـ Payload لطلبات HTTP منفصلة (سطر فاضي بين كل طلب والتاني زي NetMod / HTTP Custom).
    // لو مش HTTP بيرجّعه زي ما هو.
    private fun splitRequests(src: String): List<String> {
        val t = src.trim('\r', '\n')
        if (t.isEmpty()) return emptyList()
        if (!t.contains("HTTP/1.")) return listOf(t)
        return t.split(Regex("(?:\\r\\n){2,}")).map { it.trim('\r', '\n') }.filter { it.isNotEmpty() }
    }

    // طلب HTTP لازم ينتهي بسطر فاضي، وغير كده بنبعته زي ما هو
    private fun httpBody(req: String): ByteArray {
        val isHttp = Regex("^[A-Za-z][A-Za-z0-9-]*\\s+\\S+\\s+HTTP/1\\.[01]").containsMatchIn(req)
        return (if (isHttp) req + "\r\n\r\n" else req).toByteArray(Charsets.ISO_8859_1)
    }

    // بيرمي بودي رد الطلب التحضيري. لو فيه Content-Length بنقرا قدّه، وإلا بنقرا لحد سكوت قصير
    // ونسيب أول "HTTP/" أو "SSH-" اللي بييجي بعده في الـ stream عشان مصافحة SSH تلاقيه.
    private fun skipHttpBody(pin: PushbackInputStream, sock: Socket, head: String) {
        val cl = Regex("(?i)content-length:\\s*(\\d+)").find(head)?.groupValues?.get(1)?.toIntOrNull()
        try {
            if (cl != null && cl > 0) {
                var left = minOf(cl, 262144)
                val buf = ByteArray(4096)
                while (left > 0) {
                    val r = pin.read(buf, 0, minOf(buf.size, left))
                    if (r < 0) return
                    left -= r
                }
                return
            }
            // الانتظار بقى «سكوت» مش «مهلة واحدة»: بنستنى طول ما البايتات بتيجي، وبنستسلم
            // بعد ~2.5 ثانية سكوت متواصل. قبل كده كان أول 350 مللي سكوت بيخلّينا نرجع —
            // وجبهة 443 بطيئة (بانرها بيوصل بعد ~2.1 ثانية) كانت بتتحسب سيرفر ميت وهي شغالة.
            sock.soTimeout = 350
            var silent = 0
            val ring = ByteArray(5)
            var cnt = 0
            var guard = 0
            while (guard++ < 20000) {
                val b = try { silent = 0; pin.read() } catch (_: java.net.SocketTimeoutException) {
                    silent++
                    if (silent >= 7) return   // ~2.5 ثانية سكوت متواصل
                    continue
                }
                if (b < 0) return
                if (cnt < 5) { ring[cnt++] = b.toByte() } else { System.arraycopy(ring, 1, ring, 0, 4); ring[4] = b.toByte() }
                if (cnt == 5) {
                    val w = String(ring, Charsets.ISO_8859_1)
                    if (w == "HTTP/" || w == "SSH-") { pin.unread(ring, 0, 5); return }
                }
            }
        } catch (_: Throwable) {}
    }

    // ===== قراءة رد الـ HTTP كامل، من غير ما نضيّع ولا بايت =====
    // الكود القديم كان بيقرا 5 بايت ولو القراءة خلص وقتها في النص كان بيرجع من غير
    // ما يرجّع اللي اتقرا (الـ unread كان بعد الحلقة) — فمصافحة SSH كانت بتستقبل
    // "SH-2.0-..." بدل "SSH-2.0-..."، والنتيجة مصافحة تفشل أو تعيد المحاولة وتقطع
    // بعد شوية. وكمان أي رد ليه body (صفحة من CDN) كان الـ body بتاعه بيدخل في SSH.
    // هنا: بنقرا بايت بايت لحد آخر الهيدر، وبنرجّع كل اللي اتقرا لو طلع مش HTTP،
    // وبنستهلك الـ body بالظبط (Content-Length أو chunked) قبل التسليم.
    // preRequest = طلب تحضيري: أي رد ليه body لازم يتاكل بالكامل ويتشال، و101 معناه إن النفق
    // نفسه اتحوّل من الطلب التحضيري، فمينفعش نبعت اللي بعده.
    private fun readHttpReply(pin: PushbackInputStream, sock: Socket, tag: String, unknown: List<String>, preRequest: Boolean = false): Int {
        sock.soTimeout = 8000
        val head = StringBuilder()
        try {
            while (head.length < 32 * 1024) {
                val b = pin.read()
                if (b < 0) break
                head.append(b.toChar())
                if (head.length == 5 && !head.startsWith("HTTP/")) break
                if (head.length >= 4 && head.endsWith("\r\n\r\n")) break
            }
        } catch (_: java.net.SocketTimeoutException) {
            // مفيش رد HTTP في الوقت المتوقع
        }
        val text = head.toString()
        if (text.isEmpty()) return 0
        if (!text.startsWith("HTTP/")) {
            // مش رد HTTP — بنرجّع كل اللي اتقرا للـ SSH زي ما هو
            val raw = text.toByteArray(Charsets.ISO_8859_1)
            pin.unread(raw, 0, raw.size)
            return 0
        }
        val lines = text.split("\r\n")
        val first = lines.firstOrNull() ?: ""
        val status = Regex("HTTP/\\d(?:\\.\\d)?\\s+(\\d{3})").find(first)?.groupValues?.get(1)?.toIntOrNull() ?: 0
        val hdr = HashMap<String, String>()
        for (l in lines.drop(1)) {
            val i = l.indexOf(':')
            if (i > 0) hdr[l.substring(0, i).trim().lowercase()] = l.substring(i + 1).trim()
        }
        payloadReply = if (payloadReply.isEmpty()) (tag + first).take(240) else payloadReply
        // الطلب التحضيري بيرجّع 3xx عادي (تحويل لمكان تاني) وده مش رفض للـ payload،
        // فبنعتبر الفشل من 400 وطالع بس. طلب النفق زي ما هو: أي 3xx عليه فشل.
        if (status >= (if (preRequest) 400 else 300)) throw PayloadRejected(httpFailMsg(status, first) + unknownNote(unknown))
        val chunked = hdr["transfer-encoding"]?.contains("chunked", true) == true
        val len = hdr["content-length"]?.toLongOrNull() ?: -1L
        // 101 = الـ tunnel اتحوّل، و200 من غير body = CONNECT ناجح. الحالتين الـ stream فيهم SSH خام.
        val tunnel = !preRequest && (status == 101 || (status == 200 && !chunked && len <= 0L))
        if (tunnel) return status
        if (chunked) skipChunkedBody(pin, sock)
        else if (len > 0L) {
            var left = len
            val buf = ByteArray(8192)
            while (left > 0) {
                val r = try { pin.read(buf, 0, minOf(buf.size.toLong(), left).toInt()) } catch (_: java.net.SocketTimeoutException) { -1 }
                if (r < 0) break
                left -= r
            }
        } else if (status != 101) {
            // مفيش Content-Length ومفيش chunked: البودي بيتقفل بالسكوت. بنقراه لحد سكوت قصير
            // وبنسيب أول "HTTP/" أو "SSH-" اللي بعده في الـ stream. من غير ده بودي الطلب
            // التحضيري (زي /cdn-cgi/trace) كان بيدخل في مصافحة SSH ويبوّظها.
            skipHttpBody(pin, sock, "")
        }
        return status
    }

    private fun skipChunkedBody(pin: PushbackInputStream, sock: Socket) {
        sock.soTimeout = 8000
        fun line(): String {
            val sb = StringBuilder()
            while (sb.length < 256) {
                val b = try { pin.read() } catch (_: java.net.SocketTimeoutException) { -1 }
                if (b < 0) return sb.toString()
                sb.append(b.toChar())
                if (sb.endsWith("\r\n")) break
            }
            return sb.toString()
        }
        try {
            while (true) {
                val n = line().trim().substringBefore(';').toIntOrNull(16) ?: return
                if (n == 0) { line(); return }   // آخر chunk + trailer
                var left = n
                val buf = ByteArray(8192)
                while (left > 0) {
                    val r = pin.read(buf, 0, minOf(buf.size, left))
                    if (r < 0) return
                    left -= r
                }
                line()   // CRLF بعد الـ chunk
            }
        } catch (_: Throwable) {}
    }

    private fun sendPayload(sock: Socket, ins0: InputStream, outs: OutputStream, payload: String, host: String, port: Int, sni: String): InputStream {
        // [ws] = طلب WebSocket Upgrade جاهز (زي NPV / HTTP Custom): بيشتغل مع Cloudflare و CDN اللي بترفض CONNECT
        val wsKey = android.util.Base64.encodeToString(ByteArray(16).also { SecureRandom().nextBytes(it) }, android.util.Base64.NO_WRAP)
        // [random-ua] قبل [ua]، و [random] قبل [rand] (عشان [rand] جزء من الاسم)
        val ua = UA_POOL.random()
        val p = payload
            .replace("[ws]", "GET / HTTP/1.1[crlf]Host: [host][crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf]Sec-WebSocket-Key: $wsKey[crlf]Sec-WebSocket-Version: 13[crlf][crlf]")
            .replace("[crlf]", "\r\n").replace("[cr]", "\r").replace("[lf]", "\n")
            .replace("[host_port]", "$host:$port").replace("[netData]", "$host:$port").replace("[ssh]", "$host:$port")
            .replace("[host]", host).replace("[port]", port.toString())
            // أسماء بديلة شائعة في نفس أماكن [host] / [sni] — من غيرها بتتبعت حرفياً ويرد السيرفر 400
            .replace("[hostname]", host).replace("[server]", host)
            .replace("[host_header]", if (sni.isNotBlank()) sni else host)
            // [sni] = الدومين اللي بنعمل عليه TLS. لما السيرفر ورا CDN (Cloudflare) الهيدر Host
            // لازم يكون نفس الدومين ده، وإلا الـ CDN بيرد 400.
            .replace("[sni]", sni)
            .replace("[protocol]", "HTTP/1.1").replace("[method]", "CONNECT")
            .replace("[random-ua]", ua).replace("[ua]", UA_DESKTOP)
            .replace("[random]", randomToken(12)).replace("[rand]", randomToken(6))
            .replace("[timestamp]", (System.currentTimeMillis() / 1000).toString())
            // [split] = نبعت اللي قبله ونستنى نص ثانية، [delay_split] = ثانية ونص، [instant_split] = من غير انتظار (زي HTTP Custom / NetMod)
            .replace("[instant_split]", "\u0001I").replace("[delay_split]", "\u0001D").replace("[split]", "\u0001S")
        payloadSent = p.substringBefore("\r\n").take(200)
        // توكنات مش معروفة: بنسميها بدل ما رد الـ 400 يبقى غامض
        val unknown = Regex("\\[[A-Za-z][A-Za-z0-9_-]{0,20}\\]").findAll(p).map { it.value }.distinct().toList()
        payloadUnknown = unknown.joinToString(" ")
        // مخزن الرجوع لازم يستوعب أطول هيدر ممكن نقراه، وإلا البايتات الزيادة تضيع
        val pin = PushbackInputStream(ins0, 65536)
        // أكتر من طلب HTTP في نفس الـ Payload = نمط NetMod / HTTP Custom (pre_request + طلب النفق).
        // لازم نقرا رد كل طلب تحضيري ونرميه قبل ما نسلّم الـ stream لـ SSH.
        // عدد سطور الطلبات: 2 أو أكتر = نمط pre_request. طلب واحد (حتى لو فيه [split]) بيفضل على الطريق القديم
        // عشان وقفات [split] تفضل زي ما هي.
        val reqLines = Regex("(?:^|\\r\\n)[A-Za-z][A-Za-z0-9-]* \\S+ HTTP/1\\.[01]").findAll(p).count()
        val multi = reqLines >= 2
        if (multi) {
            val reqs = splitRequests(p.replace(Regex("\u0001[ISD]"), ""))
            for ((i, req) in reqs.withIndex()) {
                val last = i == reqs.lastIndex
                onStage(if (last) "إرسال الطلب..." else "إرسال طلب تحضيري ${i + 1} من ${reqs.size - 1}...")
                outs.write(httpBody(req)); outs.flush()
                if (!last) {
                    // لازم نقرا رد الطلب التحضيري كله ونرميه، وإلا بودي الرد (زي /cdn-cgi/trace)
                    // بيدخل في مصافحة SSH وبيبوّظها.
                    val code = readHttpReply(pin, sock, "طلب ${i + 1}: ", unknown, preRequest = true)
                    if (code == 101) {
                        // النفق اتحوّل من الطلب التحضيري نفسه — أي طلب تاني بعده بيروح جوه النفق
                        sock.soTimeout = 0
                        return pin
                    }
                }
            }
        } else {
            // طلب واحد (مع [split] اللي بيقسّمه لأجزاء): زي الأول بالظبط، من غير أي قراءة
            val parts = Regex("\u0001([ISD])").split(p)
            val marks = Regex("\u0001([ISD])").findAll(p).map { it.groupValues[1] }.toList()
            for ((idx, part) in parts.withIndex()) {
                if (part.isNotEmpty()) { outs.write(part.toByteArray(Charsets.ISO_8859_1)); outs.flush() }
                if (idx < marks.size) when (marks[idx]) { "S" -> Thread.sleep(500); "D" -> Thread.sleep(1500) }
            }
        }

        // الرد على الـ Payload: بنقراه كامل (الحالة + الهيدرز + أي body) قبل ما نسيب
        // SSH يشتغل على الـ stream. لو مش رد HTTP (يعني SSH banner) بيرجع زي ما هو.
        // قراءة واحدة بس: بعد رد الـ HTTP بنسلّم الـ stream لـ SSH على طول.
        // محاولة قراءة رد تاني كانت بتستنى لحد ٨ ثواني قبل ما JSch يبدأ،
        // والوسطاء (CDN) بيقفلوا النفق الهادي في الفترة دي — فالاتصال كان بيفصل
        // بعد ثواني من إنشائه. أي رد زيادة بيدخل مصافحة SSH وبتفشل لوحدها.
        readHttpReply(pin, sock, "", unknown)
        sock.soTimeout = 0
        return pin
    }

    private fun httpFailMsg(code: Int, line: String): String = "رد السيرفر على الـ Payload: $line\n" + when (code) {
        400 -> "السيرفر أو الـ CDN رفض شكل الطلب (400 Bad Request).\n" +
            "لو الدومين على Cloudflare: خلي الـ Payload = [ws]، والوضع SSL+Payload، والـ Host جوه الطلب = نفس دومين الـ SNI (اكتب [sni] مكان الدومين لو العنوان IP).\n" +
            "ولو الـ Payload فيه [method] يبقى بيتبعت CONNECT — وده بيشتغل بس مع بروكسي HTTP عادي، ومش مع Cloudflare."
        403 -> "الوصول ممنوع (403): الـ Host/SNI مش مسموح أو الـ IP محظور."
        407 -> "البروكسي طالب مصادقة (407)."
        404 -> "المسار مش موجود (404): غيّر مسار الـ GET في الـ Payload."
        in 500..599 -> "السيرفر أو البروكسي واقع دلوقتي ($code). جرّب بعد شوية."
        else -> "الـ Payload مش مقبول (HTTP $code)."
    }

    // بيلتقط أول 300 بايت من الرد (لو مش SSH) عشان نعرضها لو السيرفر قفل الاتصال
    private fun capturePeek(sock: Socket, pin: PushbackInputStream) {
        try {
            sock.soTimeout = 600
            val buf = ByteArray(300); var total = 0
            try {
                while (total < buf.size) { val r = pin.read(buf, total, buf.size - total); if (r <= 0) break; total += r }
            } catch (_: java.net.SocketTimeoutException) {}
            if (total > 0) {
                pin.unread(buf, 0, total)
                payloadPeek = String(buf, 0, total, Charsets.ISO_8859_1)
                    .replace(Regex("[^\\x20-\\x7E\\r\\n]"), ".").replace("\r\n", " / ").replace("\n", " / ").trim().take(200)
            }
        } catch (_: Throwable) {}
    }

    private fun readHeaders(i: InputStream): String {
        var state = 0
        val first = StringBuilder(); var inFirst = true
        while (true) {
            val b = i.read()
            if (b < 0) return first.toString()
            if (inFirst) { if (b == '\r'.code || b == '\n'.code) inFirst = false else if (first.length < 80) first.append(b.toChar()) }
            state = when {
                b == '\r'.code && (state == 0 || state == 2) -> state + 1
                b == '\n'.code && (state == 1 || state == 3) -> state + 1
                else -> 0
            }
            if (state == 4) return first.toString()
        }
    }

    // ---------- SOCKS5 محلي فوق قنوات SSH (TCP بس) ----------
    private fun acceptLoop(ss: ServerSocket, s: Session) {
        while (running) {
            val c = try { ss.accept() } catch (_: Throwable) { break }
            // الألعاب بتبعت باكيتات صغيرة كتير: من غير NoDelay الكيرنل بيلمّهم ويستنى،
            // وده بيزوّد البينج بدرجة ملحوظة جوه اللعبة نفسها.
            try { c.tcpNoDelay = true; c.keepAlive = true } catch (_: Throwable) {}
            Thread { handle(c, s) }.start()
        }
    }

    private fun readN(i: InputStream, n: Int): ByteArray {
        val b = ByteArray(n); var off = 0
        while (off < n) { val r = i.read(b, off, n - off); if (r < 0) throw java.io.IOException("eof"); off += r }
        return b
    }

    private fun reply(o: OutputStream, code: Int) {
        o.write(byteArrayOf(5, code.toByte(), 0, 1, 0, 0, 0, 0, 0, 0)); o.flush()
    }

    // ---------------- DNS عبر النفق (DNS-over-TCP جوه قناة SSH) ----------------
    private fun buildDnsQuery(name: String): ByteArray? {
        val out = java.io.ByteArrayOutputStream()
        val id = (Math.random() * 65535).toInt()
        out.write(id shr 8); out.write(id and 0xff)
        out.write(0x01); out.write(0x00)                       // flags: recursion desired
        out.write(0); out.write(1)                             // QDCOUNT = 1
        for (i in 0 until 6) out.write(0)                      // AN/NS/AR = 0
        for (label in name.trimEnd('.').split('.')) {
            val b = label.toByteArray(Charsets.ISO_8859_1)
            if (b.isEmpty() || b.size > 63) return null
            out.write(b.size); out.write(b)
        }
        out.write(0)
        out.write(0); out.write(1)                             // QTYPE = A
        out.write(0); out.write(1)                             // QCLASS = IN
        return out.toByteArray()
    }

    private fun parseDnsA(r: ByteArray): String? {
        if (r.size < 12) return null
        // RCODE مش صفر (NXDOMAIN مثلاً) = السيرفر رد رد سليم إن الاسم مش موجود.
        // ده مش فشل قناة، وبنرجّع "" عشان اللي برّه يفرّق بين الحالتين.
        if ((r[3].toInt() and 0x0f) != 0) return ""
        val qd = ((r[4].toInt() and 0xff) shl 8) or (r[5].toInt() and 0xff)
        val an = ((r[6].toInt() and 0xff) shl 8) or (r[7].toInt() and 0xff)
        var p = 12
        fun skipName(): Boolean {
            while (p < r.size) {
                val l = r[p].toInt() and 0xff
                if (l == 0) { p++; return true }
                if ((l and 0xc0) == 0xc0) { p += 2; return true }
                p += l + 1
            }
            return false
        }
        for (i in 0 until qd) { if (!skipName()) return null; p += 4 }
        for (i in 0 until an) {
            if (!skipName()) return null
            if (p + 10 > r.size) return null
            val type = ((r[p].toInt() and 0xff) shl 8) or (r[p + 1].toInt() and 0xff)
            val rdlen = ((r[p + 8].toInt() and 0xff) shl 8) or (r[p + 9].toInt() and 0xff)
            p += 10
            if (type == 1 && rdlen == 4 && p + 4 <= r.size) {
                return "${r[p].toInt() and 0xff}.${r[p + 1].toInt() and 0xff}.${r[p + 2].toInt() and 0xff}.${r[p + 3].toInt() and 0xff}"
            }
            p += rdlen
        }
        // رد سليم من غير سجل A (مثلاً CNAME بس، أو الاسم ليه AAAA بس)
        return ""
    }

    /**
     * قناة DNS واحدة بتفضل مفتوحة.
     *
     * قبل كده كل استعلام كان بيفتح قناة SSH جديدة (~800 مللي على سيرفر مشترك) ويقفلها، يعني كل اسم
     * موقع بيدفع زمن دورة كامل قبل ما يبدأ أي تحميل. القناتين دول بيتعاد استخدامهم، فبعد أول استعلام
     * الزمن بيبقى زمن دورة واحد على قناة مفتوحة.
     */
    private inner class DnsConn(private val s: Session, private val srv: String) {
        private var ch: ChannelDirectTCPIP? = null
        private var rin: InputStream? = null
        private var rout: OutputStream? = null
        private val lock = Any()

        private fun open() {
            close()
            val c = s.openChannel("direct-tcpip") as ChannelDirectTCPIP
            c.setHost(srv); c.setPort(53)
            val i = c.inputStream
            val o = c.outputStream
            c.connect(4000)
            ch = c; rin = i; rout = o
        }

        fun close() {
            try { ch?.disconnect() } catch (_: Throwable) {}
            ch = null; rin = null; rout = null
        }

        // الاستعلامات على نفس القناة بتتسلسل (TCP/DNS مفيش فيه pipelining مضمون على كل السيرفرات)
        fun query(q: ByteArray): String? = synchronized(lock) {
            var watchdog: java.util.Timer? = null
            try {
                if (ch?.isConnected != true) open()
                val o = rout ?: return null
                val i = rin ?: return null
                val framed = ByteArray(q.size + 2)
                framed[0] = (q.size shr 8).toByte(); framed[1] = (q.size and 0xff).toByte()
                System.arraycopy(q, 0, framed, 2, q.size)
                o.write(framed); o.flush()
                // مهلة قراءة: قناة مفتوحة والسيرفر ساكت كانت بتخلّي الاستعلام يعلّق للأبد
                // (JSch ملهاش read timeout). القناة الواحدة المعلّقة كانت بتقفل نص الـ DNS،
                // فالتطبيقات تشوف "متصل ومفيش نت". بعد ٤ ثواني بنقفل القناة، القراءة تفك، ونجرّب تاني.
                watchdog = java.util.Timer(true).apply {
                    schedule(object : java.util.TimerTask() {
                        override fun run() { try { close() } catch (_: Throwable) {} }
                    }, 6000)
                }
                val lb = readN(i, 2)
                watchdog.cancel()
                val len = ((lb[0].toInt() and 0xff) shl 8) or (lb[1].toInt() and 0xff)
                if (len <= 0 || len > 4096) { watchdog.cancel(); close(); return null }
                val body = readN(i, len)
                watchdog.cancel()
                return parseDnsA(body)
            } catch (_: Throwable) {
                try { watchdog?.cancel() } catch (_: Throwable) {}
                close()   // القناة اتقطعت (أو عدّت المهلة): المرة الجاية بتتفتح من جديد
                return null
            }
        }
    }

    private fun poolFor(s: Session, srv: String): Array<DnsConn> =
        // ٤ قنوات مش ٢: كل قناة بتسلسل استعلاماتها، ولما قناة تعلّق (السيرفر ساكت)
        // كانت التانية لوحدها بتحمل كل الـ DNS. ٤ بتقلل الاصطفاف من غير ما نفتح قنوات كتير.
        dnsPools.getOrPut(srv) { Array(4) { DnsConn(s, srv) } }

    // بيحل الاسم لـ IPv4 من خلال النفق. null = فشل (وساعتها بنسيب السيرفر يحله زي الأول)
    private fun resolveViaTunnel(s: Session, name: String): String? {
        dnsCache[name]?.let { if (it.second > System.currentTimeMillis()) { dnsHit++; return it.first } }
        // فشل قريب لنفس الاسم: منستناش مهلة كاملة تاني
        val neg = dnsNeg[name]
        // اسم في الكاش السالب: مفيش استعلام جديد أصلاً، فمينفعش يتحسب فشل جديد.
        // قبل كده كل إعادة محاولة لنفس الاسم كانت بتزوّد العدّاد، فاسم ميت واحد
        // بيتحسب عشرات المرات ويطلع للمستخدم «٦١ فشل» وهو اسم أو اتنين.
        if (neg != null && neg > System.currentTimeMillis()) return null
        val lock = dnsLocks.computeIfAbsent(name) { Any() }
        synchronized(lock) {
            dnsCache[name]?.let { if (it.second > System.currentTimeMillis()) { dnsHit++; return it.first } }
            val q = buildDnsQuery(name) ?: return null
            val servers = listOf(dnsServer, if (dnsServer == "8.8.8.8") "1.1.1.1" else "8.8.8.8")
            for ((idx, srv) in servers.withIndex()) {
                val pool = poolFor(s, srv)
                // توزيع على القناتين عشان استعلامين في نفس اللحظة ما يستنّوش بعض
                val pick = if (idx == 0) dnsRR.getAndIncrement() and 3 else 0   // ٤ قنوات: القناع لازم يغطيها كلها
                val ip = pool[pick].query(q)
                if (ip != null && ip.isEmpty()) {
                    // السيرفر رد إن الاسم مش موجود أو مفيش ليه A — مش فشل قناة.
                    dnsNoAnswer++
                    if (dnsNeg.size > 2000) dnsNeg.clear()
                    dnsNeg[name] = System.currentTimeMillis() + 30_000L
                    return null
                }
                if (ip != null) {
                    if (dnsCache.size > 2000) dnsCache.clear()   // الكاش كان بيتمسح كله عند 500
                    dnsCache[name] = ip to (System.currentTimeMillis() + 300_000L)
                    dnsNeg.remove(name)
                    dnsOk++
                    lastData = System.currentTimeMillis()
                    return ip
                }
            }
            if (dnsNeg.size > 2000) dnsNeg.clear()
            // ٨ ثواني مش ٣٠: فشل واحد كان بيقفل الاسم نص دقيقة كاملة، فموقع بيبان
            // "مش بيفتح" حتى بعد ما الـ DNS رجع. ٨ كفاية عشان ما نزنّش على سيرفر تعبان.
            dnsNeg[name] = System.currentTimeMillis() + 8_000L
            dnsFail++
            return null
        }
    }

    private fun handle(c: Socket, s: Session) {
        try {
            c.tcpNoDelay = true
            c.keepAlive = true
            c.soTimeout = 60000   // مصافحة SOCKS: لو التطبيق بعت نص كلام ووقف، منسيبش ثريد معلّق للأبد
            val ci = c.getInputStream(); val co = c.getOutputStream()
            if (ci.read() != 5) { c.close(); return }
            // ci.read() بيرجّع -1 لو التطبيق قفل السوكيت، و ByteArray(-1) كان بيرمي استثناء
            val nMethods = ci.read()
            if (nMethods <= 0) { c.close(); return }
            readN(ci, nMethods)
            co.write(byteArrayOf(5, 0)); co.flush()
            val hdr = readN(ci, 4)
            val cmd = hdr[1].toInt()
            val atyp = hdr[3].toInt()
            val host = when (atyp) {
                1 -> InetAddress.getByAddress(readN(ci, 4)).hostAddress
                3 -> {
                    val len = ci.read()
                    if (len <= 0) { reply(co, 1); c.close(); return }
                    String(readN(ci, len), Charsets.ISO_8859_1)
                }
                4 -> InetAddress.getByAddress(readN(ci, 16)).hostAddress
                else -> { reply(co, 8); c.close(); return }
            }
            val pb = readN(ci, 2)
            val port = ((pb[0].toInt() and 0xff) shl 8) or (pb[1].toInt() and 0xff)
            if (cmd != 1) { reply(co, 7); c.close(); return } // UDP غير مدعوم عبر SSH
            reqCount++

            // اسم موقع؟ نحله من خلال النفق بـ DNS اللي اخترته، ونطلب الـ IP (لو فشل بنبعت الاسم والسيرفر يحله)
            var target = host
            if (tunnelDns && atyp == 3) resolveViaTunnel(s, host)?.let { target = it }

            val parkKey = "$target:$port"
            val ownTarget = isOwnTarget(host, target)
            if (!ownTarget) {
                val parkedAt = parkedHosts[parkKey] ?: 0L
                if (parkedAt > 0L) {
                    if (System.currentTimeMillis() - parkedAt < parkMs(hostFails[parkKey] ?: PARK_AFTER)) {
                        // ده مش فشل نفق: إحنا اللي رفضنا نحاول. عدّاده لوحده ومش بيرفع رقم الفشل.
                        parkedCount++
                        lastFail = "$parkKey ← مركون (مش فشل) — هيرجع لوحده"
                        logReq("$parkKey مركون")
                        reply(co, 5); c.close(); return
                    }
                    parkedHosts.remove(parkKey); hostFails.remove(parkKey)
                }
            }
            val ch = s.openChannel("direct-tcpip") as ChannelDirectTCPIP
            ch.setHost(target); ch.setPort(port)
            // نافذة قناة SSH الافتراضية 64KB، ودي بتسقّف السرعة على أي خط فيه latency (الموبايل).
            // الدوال بتاعة النافذة package-private في JSch (مش public)، فبنناديها بالـ reflection،
            // ولو فشلت بأي سبب بنكمل بالإعداد الافتراضي من غير ما نكسر الاتصال.
            tuneChannelWindow(ch)
            val rin = ch.inputStream; val rout = ch.outputStream
            val t0 = System.currentTimeMillis()
            pending.incrementAndGet()
            if (!openGate.tryAcquire(20, TimeUnit.SECONDS)) {
                pending.decrementAndGet()
                busyCount++; lastFail = "$host:$port ← زحمة: طلبات كتير مستنية السيرفر (مش فشل)"
                logReq("$host:$port زحمة")
                reply(co, 5); c.close(); return
            }
            try { ch.connect(12000) } catch (e: Throwable) {
                pending.decrementAndGet()
                val code = try { ch.exitStatus } catch (_: Throwable) { -1 }
                val reason = why(code)
                failCount++; lastFail = "$host:$port ← $reason"
                failWhy[reason] = (failWhy[reason] ?: 0) + 1
                logReq("$host:$port فشل")
                val _n = (hostFails[parkKey] ?: 0) + 1
                hostFails[parkKey] = _n
                if (!ownTarget && _n >= PARK_AFTER) parkedHosts[parkKey] = System.currentTimeMillis()
                reply(co, 5); c.close(); return
            } finally { openGate.release() }
            pending.decrementAndGet()
            openMsTotal += System.currentTimeMillis() - t0; openCount++
            okCount++
            hostFails.remove(parkKey)
            reply(co, 0)
            c.soTimeout = 0   // بعد ما الاتصال اتفتح مفيش مهلة، عشان الاتصالات الساكتة ما تتقفلش

            // اتجاه التطبيق ← السيرفر: لازم flush بعد كل قطعة. OutputStream بتاع JSch بيجمّع البيانات في حزمة ومبيبعتهاش إلا بالـ flush،
            // وبدونه الطلبات الصغيرة (TLS ClientHello / HTTP GET) بتفضل واقفة ومفيش رد بيرجع.
            val t = Thread {
                try {
                    val buf = ByteArray(128 * 1024)
                    while (true) {
                        val n = ci.read(buf)
                        if (n < 0) break
                        lastData = System.currentTimeMillis()
                        rout.write(buf, 0, n); rout.flush()
                        bytesUp += n.toLong()
                    }
                    // التطبيق خلّص إرسال: نبعت EOF للسيرفر ونسيب قناة الرد مفتوحة لحد ما السيرفر يقفلها
                    try { rout.flush(); rout.close() } catch (_: Throwable) {}
                } catch (_: Throwable) {
                    try { ch.disconnect() } catch (_: Throwable) {}
                }
            }
            t.start()
            // اتجاه السيرفر ← التطبيق
            var gotDown = 0L
            try {
                val buf = ByteArray(128 * 1024)
                while (true) {
                    val n = rin.read(buf)
                    if (n < 0) break
                    lastData = System.currentTimeMillis()
                    co.write(buf, 0, n); co.flush()
                    bytesDown += n.toLong()
                    // أول بايت راجع = المسار بيمرّر فعلاً. بنسجله مرة واحدة للطلب.
                    if (gotDown == 0L) logReq("$host:$port ✓")
                    gotDown += n
                }
            } catch (_: Throwable) {}
            // القناة قفلت من غير أي بايت راجع: ده اللي الشاشة بتسميه «متصل بس مش بيعدّي»
            if (gotDown == 0L) logReq("$host:$port اتصل/صفر بايت")
            try { c.close() } catch (_: Throwable) {}
            try { ch.disconnect() } catch (_: Throwable) {}
        } catch (_: Throwable) {
            try { c.close() } catch (_: Throwable) {}
        }
    }
}


