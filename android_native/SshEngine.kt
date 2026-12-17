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
    // طريقة حل الأسماء عبر النفق: tcp (افتراضي، زي final8) = DNS-over-TCP على 53، doh = DNS-over-HTTPS على 443
    private val dnsMode: String = "tcp",
    // فحص بس (الإصلاح الذاتي): بيعمل نفس الاتصال الحقيقي وبيقف، من غير ما يفتح SOCKS ولا يلمس النفق الشغال
    private val probeOnly: Boolean = false,
    // مهلة الفحص بالمللي (0 = المهل العادية). الفحص بيستخدم مهلة أقصر عشان يقيس كذا سيرفر بسرعة
    private val timeoutMs: Int = 0
) {
    companion object { const val SOCKS_PORT = 10808 }

    private var session: Session? = null
    private var server: ServerSocket? = null
    @Volatile private var running = false
    // آخر مرحلة وصلناها (TLS / Payload / SSH): بتتحط في رسالة الخطأ لما السيرفر يقفل الاتصال،
    // عشان نعرف السبب الحقيقي بدل "السيرفر قفل الاتصال" المبهم.
    @Volatile private var stageNow = ""
    private fun stage(s: String) { stageNow = s; onStage(s) }

    fun start() {
        val u = Uri.parse(link)
        val host = u.host ?: throw IllegalArgumentException("عنوان السيرفر ناقص")
        val port = if (u.port > 0) u.port else 22
        val enc = u.encodedUserInfo ?: ""
        val user = Uri.decode(enc.substringBefore(':'))
        val pass = Uri.decode(enc.substringAfter(':', ""))
        val mode = u.getQueryParameter("mode") ?: "ssl"
        val sni = (u.getQueryParameter("sni") ?: "").ifBlank { host }
        // بايلودات NetMod / HTTP Custom بتتكتب بـ + بدل المسافات (زي GET+/cdn-cgi/trace+HTTP/1.1).
        // لو بعتناها زي ما هي، أول سطر بيطلع مش طلب HTTP صحيح والسيرفر بيرد 400 غامض.
        val payload = normalizePayload(u.getQueryParameter("payload") ?: "")
        // الحالة المتوقعة من رد السيرفر على الـ Payload (من شاشة السيرفرات). 0 = مش متحقق.
        val expect = (u.getQueryParameter("expect") ?: "").trim().toIntOrNull() ?: 0
        // بايلود اتقصّ وهو بيتلصق: نقول السبب بالعربي بدل ما نبعت طلب مكسور
        payloadProblem(payload)?.let { throw IllegalStateException(it) }
        val useSsl = mode == "ssl" || mode == "ssl_payload"
        val usePayload = (mode == "payload" || mode == "ssl_payload") && payload.isNotBlank()
        // نفق البروكسي بتاع Payload بس: وضع SSL لا بيستخدمه ولا بيتأثر بيه
        val proxy = if (mode == "payload" || mode == "ssl_payload") u.getQueryParameter("proxy")?.takeIf { it.contains(":") } else null

        // 1) TCP: مباشر أو عن طريق بروكسي (الـ payload هو اللي بيطلب من البروكسي يوصّل للسيرفر)
        val tHost = proxy?.substringBeforeLast(':') ?: host
        val tPort = proxy?.substringAfterLast(':')?.toIntOrNull() ?: port
        var sock = Socket()
        try {
            sock.bind(null)   // بيعمل الـ fd فعلياً، لازم قبل protect
            if (!protect(sock)) throw java.io.IOException("فشل استثناء سوكيت SSH من النفق (protect)")
            stage("جاري الاتصال بـ $tHost:$tPort ...")
            sock.tcpNoDelay = true
            sock.keepAlive = true
            try { sock.receiveBufferSize = 512 * 1024; sock.sendBufferSize = 512 * 1024 } catch (_: Throwable) {}
            sock.connect(InetSocketAddress(tHost, tPort), if (timeoutMs > 0) timeoutMs else 15000)

            // 2) TLS بالـ SNI المطلوب
            if (useSsl) { stage("مصافحة TLS (SNI: $sni) ..."); sock = tls(sock, sni, tPort) }

            // 3) payload
            var ins: InputStream = sock.getInputStream()
            val outs: OutputStream = sock.getOutputStream()
            if (usePayload) { stage("إرسال الـ Payload ..."); ins = sendPayload(sock, ins, outs, payload, host, port, sni, expect) }

            // 4) SSH فوق السوكيت الجاهز
            stage("مصادقة SSH ...")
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
            s.setServerAliveInterval(if (usePayload) 10000 else 25000)
            s.setServerAliveCountMax(4)
            s.connect(if (timeoutMs > 0) timeoutMs else 25000)
            session = s
        } catch (e: Throwable) {
            try { sock.close() } catch (_: Throwable) {}   // ما نسيبش سوكيت مفتوح لما الاتصال يفشل
            // السيرفر قفل الاتصال (أو الشبكة قطعته) أثناء التفاوض: بنرمي رسالة فيها المرحلة اللي وقفنا
            // عندها، ورد السيرفر لو كان فيه. كلمة "closed by foreign host" بتخلّي الخدمة تصنّفه
            // "السيرفر رفض" بدل "مشكلة شبكة"، فتوقف السلم بدل ما تجرب الأربع طرق على حساب ميت.
            val m0 = e.message ?: ""
            val closed = m0.contains("closed", true) || m0.contains("reset", true) || m0.contains("eof", true)
            if (closed) {
                val extra = if (payloadReply.isNotEmpty() || payloadPeek.isNotEmpty())
                    "HTTP: ${payloadReply.ifEmpty { "-" }} | الرد: ${payloadPeek.ifEmpty { "-" }}" else m0.take(160)
                throw java.io.IOException("connection is closed by foreign host | مرحلة: ${stageNow.ifBlank { "بداية الاتصال" }} | $extra")
            }
            throw e
        }

        running = true
        // فحص بس: مش بنفتح SOCKS ولا بنبدأ حلقة القنوات — اللي بيفحص بيقفل الاتصال على طول
        if (probeOnly) return
        val ss = ServerSocket()
        ss.reuseAddress = true
        ss.bind(InetSocketAddress("127.0.0.1", SOCKS_PORT))
        server = ss
        val live = session!!
        Thread { acceptLoop(ss, live) }.start()
    }

    // ---- تشخيص: كام طلب SOCKS وصل، كام نجح، وآخر سبب فشل ----
    @Volatile private var reqCount = 0
    @Volatile private var okCount = 0
    @Volatile private var failCount = 0
    @Volatile private var lastFail = ""
    @Volatile private var selfTest = ""
    @Volatile private var payloadReply = ""
    @Volatile private var payloadPeek = ""
    @Volatile private var payloadSent = ""
    @Volatile private var payloadUnknown = ""
    @Volatile private var payloadFix = ""
    @Volatile private var dnsOk = 0
    @Volatile private var dnsFail = 0
    @Volatile private var dnsHit = 0
    private val dnsCache = ConcurrentHashMap<String, Pair<String, Long>>()
    private val dnsLocks = ConcurrentHashMap<String, Any>()
    // بيمنع إغراق السيرفر بعشرات طلبات فتح القنوات في نفس اللحظة
    private val openGate = Semaphore(32)
    private val killer = java.util.concurrent.Executors.newSingleThreadScheduledExecutor { r -> Thread(r).apply { isDaemon = true } }
    private val pending = AtomicInteger(0)
    @Volatile private var openMsTotal = 0L
    @Volatile private var openCount = 0

    private fun why(code: Int): String = when (code) {
        -1 -> "مهلة: السيرفر ما ردّش على طلب فتح القناة"
        1 -> "السيرفر رفض: التمرير ممنوع على الحساب ده"
        2 -> "السيرفر ما قدرش يتصل بالوجهة"
        3 -> "السيرفر مش بيدعم نوع القناة"
        4 -> "السيرفر مشغول (موارد)"
        else -> "رد السيرفر بكود $code"
    }

    fun diag(): String =
        "اختبار النفق: ${selfTest.ifEmpty { "..." }}\nطلبات: $reqCount • نجح: $okCount • فشل: $failCount" +
            "\nقنوات معلّقة: ${pending.get()} • متوسط فتح القناة: ${if (openCount > 0) openMsTotal / openCount else 0} ms" +
            (if (tunnelDns) "\nDNS: نجح $dnsOk • فشل $dnsFail • كاش $dnsHit • المزوّد: ${if (dnsUsed.isEmpty()) "${if (dnsMode.lowercase() == "tcp") "TCP" else "DoH"} $dnsServer (لسه مفيش نجاح)" else dnsUsed}" else "\nDNS: مقفول (السيرفر بيحل الأسماء)") +
            (if (dnsLastOkMs > 0) " • آخر استعلام: $dnsLastOkMs ms" else "") +
            (if (tunnelDns && dnsLastWhy.isNotEmpty()) "\nآخر فشل DNS${if (dnsLastFailName.isNotEmpty()) " ($dnsLastFailName)" else ""}: $dnsLastWhy" +
                "\n👉 الحل: الإعدادات ← طريقة DNS ← جرّب TCP، أو غيّر سيرفر DNS" else "") +
            (if (dnsProbeText.isNotEmpty()) "\nفحص DNS: $dnsProbeText" else "") +
            (if (payloadSent.isNotEmpty()) "\nالطلب اللي اتبعت: $payloadSent" else "") +
            (if (payloadFix.isNotEmpty()) "\n$payloadFix" else "") +
            (if (payloadUnknown.isNotEmpty()) "\nتوكنات مش مدعومة: $payloadUnknown" else "") +
            (if (payloadReply.isNotEmpty()) "\nرد الـ Payload: $payloadReply" else "") +
            (if (payloadPeek.isNotEmpty()) "\nرد السيرفر: $payloadPeek" else "") +
            (if (lastFail.isNotEmpty()) "\nآخر خطأ: $lastFail" else "")

    // بعد ما SSH يتصل: نفتح قناة direct-tcpip فعلية ونبعت طلب HTTP صغير. بيكشف لو السيرفر مانع التمرير أو مفيش نت خارجه.
    private fun runSelfTest(s: Session) {
        Thread {
            var chRef: ChannelDirectTCPIP? = null
            try {
                val ch = s.openChannel("direct-tcpip") as ChannelDirectTCPIP
                chRef = ch
                ch.setHost("connectivitycheck.gstatic.com"); ch.setPort(80)
                val rin = ch.inputStream; val rout = ch.outputStream
                ch.connect(10000)
                rout.write("GET /generate_204 HTTP/1.1\r\nHost: connectivitycheck.gstatic.com\r\nConnection: close\r\n\r\n".toByteArray()); rout.flush()
                val buf = ByteArray(64); val n = rin.read(buf)
                val line = if (n > 0) String(buf, 0, n, Charsets.ISO_8859_1).lineSequence().first().trim() else "لا رد"
                selfTest = if (line.contains("204")) "ناجح (السيرفر بيمرّر الترافيك)" else "اتصل بس الرد: $line"
                try { ch.disconnect() } catch (_: Throwable) {}
            } catch (e: Throwable) {
                val code = try { chRef?.exitStatus ?: -1 } catch (_: Throwable) { -1 }
                selfTest = "فشل: ${why(code)}"
            }
        }.start()
    }

    val selfTestText: String get() = selfTest

    /**
     * بيجرّب يفتح قناة تمرير حقيقية لوجهات معروفة. نجاح فتح القناة بيثبت إن السيرفر بيمرّر ويتصل بره.
     * بيرجّع false لو السيرفر ما ردّش أو رفض (والسبب بيتسجّل في selfTest).
     */
    fun selfTestBlocking(): Boolean {
        val s = session ?: return false
        val targets = listOf("1.1.1.1" to 443, "connectivitycheck.gstatic.com" to 80, "8.8.8.8" to 443)
        var lastWhy = ""
        for ((h, p) in targets) {
            var ch: ChannelDirectTCPIP? = null
            try {
                ch = s.openChannel("direct-tcpip") as ChannelDirectTCPIP
                ch.setHost(h); ch.setPort(p)
                ch.connect(7000)
                selfTest = "ناجح (فتح قناة إلى $h:$p)"
                try { ch.disconnect() } catch (_: Throwable) {}
                return true
            } catch (e: Throwable) {
                val code = try { ch?.exitStatus ?: -1 } catch (_: Throwable) { -1 }
                lastWhy = why(code)
                try { ch?.disconnect() } catch (_: Throwable) {}
                if (code == 1) break   // السيرفر مانع التمرير: مفيش داعي نكمّل
            }
        }
        selfTest = "فشل: $lastWhy"
        return false
    }

    /** النفق لسه شغال؟ (جلسة SSH متصلة وسوكيت الـ SOCKS المحلي مفتوح) */
    fun isAlive(): Boolean = running && (session?.isConnected == true) && (server?.isClosed == false)

    fun stop() {
        running = false
        // قنوات DNS المفتوحة بتتقفل مع الجلسة، بس بنقفلها صريح عشان ما تتسابش معلّقة
        try {
            while (true) { val c = dnsIdle.poll() ?: break; closeConn(c) }
        } catch (_: Throwable) {}
        try { killer.shutdownNow() } catch (_: Throwable) {}
        try { server?.close() } catch (_: Throwable) {}
        try { session?.disconnect() } catch (_: Throwable) {}
        server = null; session = null
    }

    // ---------- TLS (بدون التحقق من الشهادة: SNI الوهمي بيبوّظ التحقق، وأمان الاتصال من SSH نفسه) ----------
    @SuppressLint("TrustAllX509TrustManager", "CustomX509TrustManager")
    private fun tls(raw: Socket, sni: String, port: Int): Socket {
        val trustAll = arrayOf<TrustManager>(object : X509TrustManager {
            override fun checkClientTrusted(c: Array<X509Certificate>?, a: String?) {}
            override fun checkServerTrusted(c: Array<X509Certificate>?, a: String?) {}
            override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
        })
        val ctx = SSLContext.getInstance("TLS")
        ctx.init(null, trustAll, SecureRandom())
        val s = ctx.socketFactory.createSocket(raw, sni, port, true) as SSLSocket
        // SNIHostName بيرفض عناوين الـ IP ويرمي IllegalArgumentException، فبنستخدمه مع الأسماء بس
        if (Build.VERSION.SDK_INT >= 24 && !isIpLiteral(sni)) {
            try {
                val p = s.sslParameters
                p.serverNames = listOf(SNIHostName(sni))
                s.sslParameters = p
            } catch (_: Throwable) {}
        }
        s.startHandshake()
        return s
    }

    private fun isIpLiteral(h: String): Boolean =
        Regex("^\\d{1,3}(\\.\\d{1,3}){3}$").matches(h) || h.contains(':')

    // ---------- Payload ----------
    // ---------- مساعدات الـ Payload ----------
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
    // الدوال بتتحل مرة واحدة وتتفضل محفوظة: getDeclaredMethod لكل قناة كان بيكلف وقت على كل اتصال
    private val windowMethods: List<Pair<java.lang.reflect.Method, Int>> by lazy {
        val out = ArrayList<Pair<java.lang.reflect.Method, Int>>()
        try {
            val cls = Class.forName("com.jcraft.jsch.Channel")
            val pairs = listOf("setLocalWindowSizeMax" to 1024 * 1024, "setLocalWindowSize" to 1024 * 1024, "setLocalPacketSize" to 32 * 1024)
            for ((name, value) in pairs) {
                try {
                    val m = cls.getDeclaredMethod(name, Int::class.javaPrimitiveType)
                    m.isAccessible = true
                    out.add(m to value)
                } catch (_: Throwable) {}
            }
        } catch (_: Throwable) {}
        out
    }

    private fun tuneChannelWindow(ch: Any) {
        try {
            for ((m, value) in windowMethods) {
                try { m.invoke(ch, value) } catch (_: Throwable) {}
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
            sock.soTimeout = 350
            val ring = ByteArray(5)
            var cnt = 0
            var guard = 0
            while (guard++ < 20000) {
                val b = try { pin.read() } catch (_: java.net.SocketTimeoutException) { return }
                if (b < 0) return
                if (cnt < 5) { ring[cnt++] = b.toByte() } else { System.arraycopy(ring, 1, ring, 0, 4); ring[4] = b.toByte() }
                if (cnt == 5) {
                    val w = String(ring, Charsets.ISO_8859_1)
                    if (w == "HTTP/" || w == "SSH-") { pin.unread(ring, 0, 5); return }
                }
            }
        } catch (_: Throwable) {}
    }

    private fun sendPayload(sock: Socket, ins0: InputStream, outs: OutputStream, payload: String, host: String, port: Int, sni: String, expect: Int = 0): InputStream {
        // [ws] = طلب WebSocket Upgrade جاهز (زي NPV / HTTP Custom): بيشتغل مع Cloudflare و CDN اللي بترفض CONNECT
        val wsKey = android.util.Base64.encodeToString(ByteArray(16).also { SecureRandom().nextBytes(it) }, android.util.Base64.NO_WRAP)
        // [random-ua] قبل [ua]، و [random] قبل [rand] (عشان [rand] جزء من الاسم)
        val ua = UA_POOL.random()
        val p = payload
            .replace("[ws]", "GET / HTTP/1.1[crlf]Host: [host][crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf]Sec-WebSocket-Key: $wsKey[crlf]Sec-WebSocket-Version: 13[crlf][crlf]")
            .replace("[crlf]", "\r\n").replace("[cr]", "\r").replace("[lf]", "\n")
            .replace("[host_port]", "$host:$port").replace("[netData]", "$host:$port").replace("[ssh]", "$host:$port")
            .replace("[host]", host).replace("[port]", port.toString())
            // [sni] = الدومين اللي بنعمل عليه TLS. لما السيرفر ورا CDN (Cloudflare) الهيدر Host
            // لازم يكون نفس الدومين ده، وإلا الـ CDN بيرد 400.
            .replace("[sni]", sni)
            .replace("[protocol]", "HTTP/1.1").replace("[method]", "CONNECT")
            .replace("[random-ua]", ua).replace("[ua]", ua)
            .replace("[random]", randomToken(12)).replace("[rand]", randomToken(6))
            .replace("[timestamp]", (System.currentTimeMillis() / 1000).toString())
            // [split] = نبعت اللي قبله ونستنى نص ثانية، [delay_split] = ثانية ونص، [instant_split] = من غير انتظار (زي HTTP Custom / NetMod)
            .replace("[instant_split]", "\u0001I").replace("[delay_split]", "\u0001D").replace("[split]", "\u0001S")
        payloadSent = p.substringBefore("\r\n").take(200)
        // توكنات مش معروفة: بنسميها بدل ما رد الـ 400 يبقى غامض
        val unknown = Regex("\\[[A-Za-z][A-Za-z0-9_-]{0,20}\\]").findAll(p).map { it.value }.distinct().toList()
        payloadUnknown = unknown.joinToString(" ")
        val pin = PushbackInputStream(ins0, 1024)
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
                    sock.soTimeout = 6000
                    val head = try { readHeaders(pin) } catch (_: java.net.SocketTimeoutException) { "" }
                    val code = Regex("HTTP/\\d(?:\\.\\d)?\\s+(\\d{3})").find(head)?.groupValues?.get(1)?.toIntOrNull() ?: 0
                    payloadReply = "طلب ${i + 1}: " + head.take(90)
                    if (code >= 300) throw IllegalStateException(httpFailMsg(code, head) + unknownNote(unknown))
                    skipHttpBody(pin, sock, head)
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

        // لو الرد بيبدأ بـ HTTP/ (200 أو 101) نستهلك الهيدر، ولو بيبدأ بـ SSH- نرجّعه للـ SSH
        sock.soTimeout = 8000
        try {
            var rounds = 0
            while (rounds < 4) {
                val head = ByteArray(5)
                var n = 0
                while (n < 5) { val r = pin.read(head, n, 5 - n); if (r < 0) break; n += r }
                if (n > 0) pin.unread(head, 0, n)
                if (n < 5 || String(head, Charsets.ISO_8859_1) != "HTTP/") {
                    if (rounds == 0) payloadReply = "بدون رد HTTP (الرد بدأ بـ ${String(head, 0, n, Charsets.ISO_8859_1).take(5)})"
                    if (n >= 4 && String(head, 0, 4, Charsets.ISO_8859_1) != "SSH-") capturePeek(sock, pin)
                    break
                }
                val line = readHeaders(pin)
                payloadReply = if (payloadReply.isEmpty() || rounds == 0) line else "$payloadReply ← $line"
                // رد HTTP فيه خطأ (400/403/407/5xx): نوقف برسالة واضحة بدل ما نكمل SSH ونطلع بخطأ "closed by foreign host" غامض
                val code = Regex("HTTP/\\d(?:\\.\\d)?\\s+(\\d{3})").find(line)?.groupValues?.get(1)?.toIntOrNull() ?: 0
                if (code >= 300) throw IllegalStateException(httpFailMsg(code, line) + unknownNote(unknown))
                // الحالة المتوقعة (لو محددة في السيرفر): بتوضح إن الإعدادات مش مطابقة بدل ما تكمل وتفشل بعدين
                if (expect > 0 && code != expect) throw IllegalStateException(expectMsg(expect, code, line))
                rounds++
                sock.soTimeout = 700   // بعد رد HTTP: لو السيرفر عنده SSH banner هيبعته على طول، مفيش داعي نستنى 3 ثواني (بعض البروكسيات بتقفل لو اتأخرنا)
            }
        } catch (_: java.net.SocketTimeoutException) {
            // مفيش رد إضافي: نكمل على SSH
        }
        sock.soTimeout = 0
        return pin
    }

    // "الحالة المتوقعة" في السيرفر مش مطابقة لرد السيرفر: رسالة بتلاتة أجزاء (الخطأ/السبب/الحل)
    private fun expectMsg(expect: Int, code: Int, line: String): String =
        "رد السيرفر على الـ Payload: $line\n" +
            "السبب: متوقع $expect والسيرفر رد $code، يعني الـ Payload أو الـ SNI مش مطابق للسيرفر.\n" +
            "الحل: صحّح الـ Payload/الـ SNI من شاشة السيرفرات، أو سيب «الحالة المتوقعة» فاضية."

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
        if ((r[3].toInt() and 0x0f) != 0) return null          // RCODE لازم 0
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
        return null
    }

    // بيحل الاسم لـ IPv4 من خلال النفق. null = فشل (وساعتها بنسيب السيرفر يحله زي الأول)
    private fun resolveViaTunnel(s: Session, name: String): String? {
        dnsCache[name]?.let { if (it.second > System.currentTimeMillis()) { dnsHit++; return it.first } }
        val lock = dnsLocks.computeIfAbsent(name) { Any() }
        synchronized(lock) {
            dnsCache[name]?.let { if (it.second > System.currentTimeMillis()) { dnsHit++; return it.first } }
            val q = buildDnsQuery(name) ?: return null
            val order = resolverOrder()
            if (order.isEmpty()) return null
            val t0 = System.currentTimeMillis()
            val deadline = t0 + 8000
            for (key in order) {
                val left = deadline - System.currentTimeMillis()
                if (left < 400) break
                val r = queryOnce(s, key, q, left)
                val ip = if (r != null) parseDnsA(r) else null
                if (ip != null) {
                    if (dnsCache.size > 2000) dnsCache.clear()   // الكاش كان بيكبر بلا سقف
                    dnsCache[name] = ip to (System.currentTimeMillis() + 300_000L)
                    dnsOk++
                    dnsUsed = keyName(key)
                    dnsLastOkMs = System.currentTimeMillis() - t0
                    return ip
                }
            }
            dnsFail++
            dnsLastFailName = name
            dnsFailMs = System.currentTimeMillis() - t0
            return null
        }
    }

    // ---------- طبقة DNS عبر النفق ----------
    // SSH ما بيمرّرش UDP، فالاستعلام لازم يطلع TCP جوه قناة SSH.
    // طريقتين: DoH على 443 (أغلب سيرفرات SSH بتسمح بـ 443 وبتحجب/بتباطأ 53)، و DNS-over-TCP على 53.
    // الاتصال بيتعاد استخدامه: قناة واحدة لكل مزوّد بتفضل مفتوحة، فبدل ما كل استعلام يفتح قناة
    // (وسطياً 864 مللي في القياس بتاعك) الاستعلام بياخد زمن دورة واحدة بس.

    private class DnsConn(
        val key: String,
        val ch: ChannelDirectTCPIP,
        val ins: InputStream,
        val outs: OutputStream,
        var used: Long = System.currentTimeMillis()
    ) { @Volatile var closed = false }

    private val dnsIdle = java.util.concurrent.ConcurrentLinkedQueue<DnsConn>()
    private val dnsGate = Semaphore(4)                              // 4 استعلامات في نفس اللحظة
    private val dnsDownUntil = ConcurrentHashMap<String, Long>()     // المزوّد اللي فشل: بنستبعده دقيقة
    @Volatile private var dnsUsed = ""                               // آخر مزوّد نجح (بيتعرض في التشخيص)
    @Volatile private var dnsLastWhy = ""                            // سبب آخر فشل (للرسالة)
    @Volatile private var dnsLastFailName = ""
    @Volatile private var dnsLastOkMs = 0L
    @Volatile private var dnsFailMs = 0L
    @Volatile private var dnsProbeText = ""

    private fun keyName(key: String): String =
        when (key.substringBefore(':')) {
            "doh" -> "DoH ${key.substringAfter(':')}"
            "tcp" -> "TCP ${key.substringAfter(':')}"
            else -> key
        }

    // اسم الدومين اللي بنعمل عليه TLS في DoH: شهادة المزوّد بتغطيه، والسيرفر بيتصل بالـ IP.
    private fun dohHostName(srv: String): String = when (srv) {
        "8.8.8.8" -> "dns.google"
        "9.9.9.9" -> "dns.quad9.net"
        "94.140.14.14" -> "dns.adguard-dns.com"
        else -> "cloudflare-dns.com"
    }

    // ترتيب المزوّدين: DoH الأول، وبعده TCP، وبعدهم المزوّد التاني.
    // اللي فشل قريب بنستبعده 60 ثانية عشان ما نستناش مهلة كاملة في كل استعلام.
    private fun resolverOrder(): List<String> {
        if (!tunnelDns) return emptyList()
        val primary = dnsServer.ifBlank { "1.1.1.1" }
        val secondary = if (primary == "8.8.8.8") "1.1.1.1" else "8.8.8.8"
        val mode = dnsMode.lowercase()
        if (mode == "off") return emptyList()
        val all = ArrayList<String>()
        if (mode != "tcp") all.add("doh:$primary")
        all.add("tcp:$primary")
        if (mode != "tcp") all.add("doh:$secondary")
        all.add("tcp:$secondary")
        val now = System.currentTimeMillis()
        val alive = all.filter { (dnsDownUntil[it] ?: 0L) < now }
        return if (alive.isNotEmpty()) alive else listOf(all.first())
    }

    private fun noteDown(key: String, why: String) {
        dnsLastWhy = "$why (${keyName(key)})"
        dnsDownUntil[key] = System.currentTimeMillis() + 60_000L
    }

    private fun closeConn(c: DnsConn) {
        c.closed = true
        try { c.ins.close() } catch (_: Throwable) {}
        try { c.outs.close() } catch (_: Throwable) {}
        try { c.ch.disconnect() } catch (_: Throwable) {}
    }

    private fun scheduleKill(ch: ChannelDirectTCPIP, seconds: Long): java.util.concurrent.ScheduledFuture<*>? =
        try { killer.schedule(Runnable { try { ch.disconnect() } catch (_: Throwable) {} }, seconds, TimeUnit.SECONDS) } catch (_: Throwable) { null }

    private fun openDnsConn(s: Session, key: String): DnsConn {
        val mode = key.substringBefore(':')
        val host = key.substringAfter(':')
        val ch = s.openChannel("direct-tcpip") as ChannelDirectTCPIP
        ch.setHost(host)
        ch.setPort(if (mode == "doh") 443 else 53)
        val rawIn = ch.inputStream
        val rawOut = ch.outputStream
        try {
            ch.connect(6000)
        } catch (e: Throwable) {
            try { ch.disconnect() } catch (_: Throwable) {}
            throw java.io.IOException("فتح قناة DNS فشل: ${e.message ?: e.javaClass.simpleName}")
        }
        var ins: InputStream = rawIn
        var outs: OutputStream = rawOut
        if (mode == "doh") {
            // TLS جوه القناة: بنلف الـ streams في Socket بسيط، وبعدها SSL عادي بشهادة حقيقية
            val base = ChannelSocket(rawIn, rawOut, host, 443)
            val ctx = try { javax.net.ssl.SSLContext.getInstance("TLS").apply { init(null, null, null) } }
            catch (_: Throwable) { javax.net.ssl.SSLContext.getDefault() }
            val tls = ctx.socketFactory.createSocket(base, dohHostName(host), 443, true) as SSLSocket
            tls.soTimeout = 0
            try {
                tls.startHandshake()
            } catch (e: Throwable) {
                try { ch.disconnect() } catch (_: Throwable) {}   // ما نسيبش القناة معلّقة لو المصافحة فشلت
                throw e
            }
            ins = tls.inputStream
            outs = tls.outputStream
        }
        return DnsConn(key, ch, ins, outs)
    }

    // Socket بسيط حوالين streams قناة SSH، عشان SSLSocket يقدر يشتغل فوقها
    private class ChannelSocket(
        private val cin: InputStream,
        private val cout: OutputStream,
        private val peerHost: String,
        private val peerPort: Int
    ) : Socket() {
        @Volatile private var isClosedFlag = false
        @Volatile private var timeoutMs = 0
        override fun getInputStream(): InputStream = cin
        override fun getOutputStream(): OutputStream = cout
        override fun isConnected(): Boolean = true
        override fun isBound(): Boolean = true
        override fun isClosed(): Boolean = isClosedFlag
        override fun getInetAddress(): InetAddress? = try { InetAddress.getByName(peerHost) } catch (_: Throwable) { null }
        override fun getPort(): Int = peerPort
        override fun getLocalAddress(): InetAddress = InetAddress.getByName("127.0.0.1")
        override fun getLocalPort(): Int = 0
        override fun setSoTimeout(t: Int) { timeoutMs = t }
        override fun getSoTimeout(): Int = timeoutMs
        override fun setTcpNoDelay(b: Boolean) {}
        override fun setKeepAlive(b: Boolean) {}
        override fun setSoLinger(b: Boolean, l: Int) {}
        override fun getSoLinger(): Int = -1
        override fun setReceiveBufferSize(s: Int) {}
        override fun getReceiveBufferSize(): Int = 0
        override fun setSendBufferSize(s: Int) {}
        override fun getSendBufferSize(): Int = 0
        override fun shutdownInput() {}
        override fun shutdownOutput() {}
        override fun close() { isClosedFlag = true }
    }

    private fun takeDnsConn(s: Session, key: String): DnsConn {
        val now = System.currentTimeMillis()
        while (true) {
            val c = dnsIdle.poll() ?: break
            if (c.key == key && !c.closed && now - c.used < 45_000L) return c
            closeConn(c)
        }
        return openDnsConn(s, key)
    }

    private fun giveBack(c: DnsConn) {
        c.used = System.currentTimeMillis()
        if (c.closed || dnsIdle.size >= 4) closeConn(c) else dnsIdle.offer(c)
    }

    // استعلام واحد عبر مزوّد واحد. بيرجّع رد DNS الخام (أو null مع تسجيل السبب).
    private fun queryOnce(s: Session, key: String, q: ByteArray, budgetMs: Long = 5000L): ByteArray? {
        var conn: DnsConn? = null
        var kill: java.util.concurrent.ScheduledFuture<*>? = null
        try {
            if (!dnsGate.tryAcquire(minOf(2000L, budgetMs / 2), TimeUnit.MILLISECONDS)) { noteDown(key, "زحمة استعلامات"); return null }
            try {
                conn = takeDnsConn(s, key)
                kill = scheduleKill(conn.ch, minOf(budgetMs, 5000L))
                val resp = if (key.startsWith("doh:")) dohExchange(conn, q) else tcpExchange(conn, q)
                if (resp != null) { dnsDownUntil.remove(key); giveBack(conn); conn = null; return resp }
                noteDown(key, dnsLastWhy.ifBlank { "مفيش رد" })
                return null
            } finally { dnsGate.release() }
        } catch (e: Throwable) {
            noteDown(key, e.message ?: e.javaClass.simpleName)
            return null
        } finally {
            try { kill?.cancel(false) } catch (_: Throwable) {}
            conn?.let { closeConn(it) }
        }
    }

    // DNS-over-TCP: طول الرسالة (2 بايت) + الرسالة
    private fun tcpExchange(c: DnsConn, q: ByteArray): ByteArray? {
        val framed = ByteArray(q.size + 2)
        framed[0] = (q.size shr 8).toByte(); framed[1] = (q.size and 0xff).toByte()
        System.arraycopy(q, 0, framed, 2, q.size)
        c.outs.write(framed); c.outs.flush()
        val lb = readN(c.ins, 2)
        val len = ((lb[0].toInt() and 0xff) shl 8) or (lb[1].toInt() and 0xff)
        if (len <= 0 || len > 4096) { dnsLastWhy = "طول رد غير منطقي ($len)"; return null }
        return readN(c.ins, len)
    }

    // DNS-over-HTTPS: POST /dns-query بجسم application/dns-message
    private fun dohExchange(c: DnsConn, q: ByteArray): ByteArray? {
        val srv = c.key.substringAfter(':')
        val hostName = dohHostName(srv)
        val head = "POST /dns-query HTTP/1.1\r\nHost: $hostName\r\n" +
            "Content-Type: application/dns-message\r\nAccept: application/dns-message\r\n" +
            "Content-Length: ${q.size}\r\nConnection: keep-alive\r\n\r\n"
        c.outs.write(head.toByteArray(Charsets.ISO_8859_1))
        c.outs.write(q)
        c.outs.flush()
        val resp = readHttpHead(c.ins) ?: run { dnsLastWhy = "مفيش رد HTTP من مزوّد DoH"; return null }
        val code = Regex("HTTP/\\d(?:\\.\\d)?\\s+(\\d{3})").find(resp)?.groupValues?.get(1)?.toIntOrNull() ?: 0
        if (code != 200) { dnsLastWhy = "مزوّد DoH رد $code"; return null }
        val cl = Regex("(?i)content-length:\\s*(\\d+)").find(resp)?.groupValues?.get(1)?.toIntOrNull()
        val chunked = Regex("(?i)transfer-encoding:\\s*chunked").containsMatchIn(resp)
        val body: ByteArray? = when {
            cl != null && cl in 12..4096 -> readN(c.ins, cl)
            chunked -> readChunked(c.ins)
            else -> null
        }
        if (body == null) { dnsLastWhy = "رد DoH من غير جسم مفهوم"; return null }
        return body
    }

    // بيقرا هيدر HTTP لحد السطر الفاضي ويرجّعه كنص
    private fun readHttpHead(i: InputStream): String? {
        val sb = StringBuilder()
        var state = 0
        var guard = 0
        while (guard++ < 8192) {
            val b = i.read()
            if (b < 0) return if (sb.isEmpty()) null else sb.toString()
            sb.append(b.toChar())
            state = when {
                b == '\r'.code && (state == 0 || state == 2) -> state + 1
                b == '\n'.code && (state == 1 || state == 3) -> state + 1
                else -> 0
            }
            if (state == 4) return sb.toString()
        }
        return null
    }

    private fun readChunked(i: InputStream): ByteArray? {
        val out = java.io.ByteArrayOutputStream()
        var guard = 0
        while (guard++ < 64) {
            val line = StringBuilder()
            while (true) {
                val b = i.read()
                if (b < 0) return if (out.size() > 0) out.toByteArray() else null
                if (b == '\n'.code) break
                if (b != '\r'.code) line.append(b.toChar())
            }
            val size = line.toString().trim().substringBefore(';').toIntOrNull(16) ?: return null
            if (size == 0) break
            if (out.size() + size > 8192) return null
            out.write(readN(i, size))
            i.read(); i.read()   // CRLF بعد كل جزء
        }
        return if (out.size() > 0) out.toByteArray() else null
    }

    // فحص DNS حقيقي وقت التشغيل: بيحل اسم معروف من خلال المسار الحالي ويسجّل النتيجة في التشخيص
    fun dnsProbe(): String {
        val s = session ?: return "مفيش جلسة SSH"
        if (!tunnelDns) { dnsProbeText = "مقفول من الإعدادات (السيرفر هو اللي بيحل الأسماء)"; return dnsProbeText }
        val q = buildDnsQuery("example.com") ?: return "فشل بناء الاستعلام"
        val order = resolverOrder()
        if (order.isEmpty()) { dnsProbeText = "مقفول من الإعدادات"; return dnsProbeText }
        val t0 = System.currentTimeMillis()
        val deadline = t0 + 10000
        for (key in order) {
            val left = deadline - System.currentTimeMillis()
            if (left < 400) break
            val r = queryOnce(s, key, q, left)
            if (r != null && parseDnsA(r) != null) {
                dnsProbeText = "نجح في ${System.currentTimeMillis() - t0} ms عبر ${keyName(key)}"
                dnsUsed = keyName(key)
                return dnsProbeText
            }
        }
        dnsProbeText = "فشل بعد ${System.currentTimeMillis() - t0} ms — ${dnsLastWhy.ifBlank { "مفيش رد من أي مزوّد" }}"
        return dnsProbeText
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
                failCount++; lastFail = "$host:$port ← زحمة: طلبات كتير مستنية السيرفر"
                reply(co, 5); c.close(); return
            }
            try { ch.connect(12000) } catch (e: Throwable) {
                pending.decrementAndGet()
                val code = try { ch.exitStatus } catch (_: Throwable) { -1 }
                failCount++; lastFail = "$host:$port ← ${why(code)}"
                reply(co, 5); c.close(); return
            } finally { openGate.release() }
            pending.decrementAndGet()
            openMsTotal += System.currentTimeMillis() - t0; openCount++
            okCount++
            reply(co, 0)
            c.soTimeout = 0   // بعد ما الاتصال اتفتح مفيش مهلة، عشان الاتصالات الساكتة ما تتقفلش

            // اتجاه التطبيق ← السيرفر: لازم flush بعد كل قطعة. OutputStream بتاع JSch بيجمّع البيانات في حزمة ومبيبعتهاش إلا بالـ flush،
            // وبدونه الطلبات الصغيرة (TLS ClientHello / HTTP GET) بتفضل واقفة ومفيش رد بيرجع.
            val t = Thread {
                try {
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = ci.read(buf)
                        if (n < 0) break
                        rout.write(buf, 0, n); rout.flush()
                    }
                    // التطبيق خلّص إرسال: نبعت EOF للسيرفر ونسيب قناة الرد مفتوحة لحد ما السيرفر يقفلها
                    try { rout.flush(); rout.close() } catch (_: Throwable) {}
                } catch (_: Throwable) {
                    try { ch.disconnect() } catch (_: Throwable) {}
                }
            }
            t.start()
            // اتجاه السيرفر ← التطبيق
            try {
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = rin.read(buf)
                    if (n < 0) break
                    co.write(buf, 0, n); co.flush()
                }
            } catch (_: Throwable) {}
            try { c.close() } catch (_: Throwable) {}
            try { ch.disconnect() } catch (_: Throwable) {}
        } catch (_: Throwable) {
            try { c.close() } catch (_: Throwable) {}
        }
    }
}

