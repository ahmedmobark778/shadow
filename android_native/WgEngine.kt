package PKG

import android.content.Context
import android.net.VpnService
import com.wireguard.android.backend.Backend
import com.wireguard.android.backend.BackendException
import com.wireguard.android.backend.GoBackend
import com.wireguard.android.backend.Statistics
import com.wireguard.android.backend.Tunnel
import com.wireguard.config.BadConfigException
import com.wireguard.config.Config
import java.io.BufferedReader
import java.io.StringReader

/**
 * نفق WireGuard جوه التطبيق، بمكتبة WireGuard الرسمية للأندرويد (wireguard-go).
 *
 * ليه ده مهم: SSL و Payload و V2Ray كلهم فوق TCP. أي حزمة ضايعة على الخط بتستنى
 * إعادة إرسال، واللاج في اللعبة بيتراكم. WireGuard شغال UDP بمفاتيح من أول لحظة،
 * فمفيش تراكم TCP على طول الطريق — ده الفرق الحقيقي في اللاج.
 *
 * النفق ده مستقل تماماً عن ShadowVpnService: أندرويد بيسمح بنفق VPN واحد شغال،
 * فقبل ما نفتح WireGuard بنقفل نفق SSH (وبالعكس) في MainActivity.
 */
object WgEngine {
    @Volatile var running = false
        private set
    @Volatile var lastError: String? = null
    @Volatile var stage = ""

    private var backend: Backend? = null
    private var tunnel: TunnelImpl? = null
    // محاولة واحدة في المرة: السوبرفايزر والواجهة الاتنين بينادوا connect،
    // وكل محاولة بقت بتاخد لحد ٢٨ ثانية (مصافحة + بورت بديل)، فلو اتنين اشتغلوا
    // مع بعض التطبيق بيعلّق والاتصال بيتلخبط.
    private val connecting = java.util.concurrent.atomic.AtomicBoolean(false)

    private class TunnelImpl(private val n: String) : Tunnel {
        override fun getName(): String = n
        override fun onStateChange(newState: Tunnel.State) {
            running = newState == Tunnel.State.UP
        }
    }

    fun version(): String = try { backend?.getVersion() ?: "" } catch (_: Throwable) { "" }

    /** null = اتصل. غير كده نص الخطأ بالعربي للمستخدم. */
    @Synchronized
    fun connect(ctx: Context, conf: String, label: String): String? {
        lastError = null
        if (!connecting.compareAndSet(false, true)) return "محاولة اتصال شغالة بالفعل — استنى ثانية."
        try {
            // ملفات WARP الجاهزة كلها بمفتاح واحد، ولو اتقفل النفق بيسكت تماماً على أي شبكة.
            // بنسجّل جهاز WARP للجهاز ده بمفتاح طازه، والملف الأصلي بيفضل شبكة أمان لو التسجيل فشل.
            var text = conf
            if (WarpRegistrar.isWarp(conf)) {
                stage = "WireGuard: بجهّز مفتاح WARP..."
                WarpRegistrar.config(ctx)?.let { text = it }
            }
            stage = "WireGuard: بقرا الملف..."
            val cfg: Config = try {
                Config.parse(BufferedReader(StringReader(text)))
            } catch (e: BadConfigException) {
                lastError = "ملف WireGuard مرفوض: ${e.message ?: "الصيغة غلط"}"
                stage = ""
                return lastError
            }
            stage = "WireGuard: بفتح النفق..."
            val be = backend ?: GoBackend(ctx.applicationContext).also { backend = it }
            // اسم النفق: المكتبة بترفض أي حاجة غير حروف إنجليزي وأرقام و - و _
            val nm = label.replace(Regex("[^A-Za-z0-9_-]"), "").take(12).ifEmpty { "wg0" }
            val t = TunnelImpl(nm)
            // cfg كان بيتحل وميتلغيش: المكتبة كانت بتاخد null فتقع بـ TUNNEL_MISSING_CONFIG
            // («الملف مفيهوش إعداد كامل») على أي ملف، حتى الملفات الجاهزة اللي جوه التطبيق.
            be.setState(t, Tunnel.State.UP, cfg)
            tunnel = t
            running = be.getState(t) == Tunnel.State.UP
            stage = "WireGuard: بستنى المصافحة..."
            if (!running) {
                lastError = "النفق مفتحش — المكتبة رجعت مقفول. جرّب ملف تاني."
                return lastError
            }
            // المكتبة بترجّع UP بمجرد ما الواجهة تتظبط محلياً، حتى لو المصافحة مع السيرفر
            // ما اكتملتش. من غير الفحص ده التطبيق كان بيقول «متصل» والنفق مش بيرجّع ولا بايت:
            // في سجله الحقيقي ٥٩٢ بايت طالعين و٠ نازلين على WARP، ومعناها إن السيرفر مردّش خالص.
            val peerKey = cfg.peers.firstOrNull()?.publicKey
            var handshake = 0L
            val until = System.currentTimeMillis() + 12_000L
            while (System.currentTimeMillis() < until) {
                handshake = try {
                    if (peerKey == null) 0L else (be.getStatistics(t).peer(peerKey)?.latestHandshakeEpochMillis ?: 0L)
                } catch (_: Throwable) { 0L }
                if (handshake > 0L) break
                try { Thread.sleep(500) } catch (_: InterruptedException) { break }
            }
            // بورت بديل: ناس كتير على شبكات بتمنع ٢٤٠٨، وWARP نفسه بيسمع على ٥٠٠ و١٧٠١.
            // قبل ما نقول للمستخدم «فشل» بنجرّبهم — نفس المفتاح، نفس السيرفر، بورت تاني.
            if (handshake <= 0L) {
                for (port in listOf(500, 1701)) {
                    val alt = withPort(text, port) ?: break
                    val c2 = try {
                        Config.parse(BufferedReader(StringReader(alt)))
                    } catch (_: Throwable) { null } ?: break
                    stage = "WireGuard: بجرّب البورت $port..."
                    try { be.setState(t, Tunnel.State.UP, c2) } catch (_: Throwable) { break }
                    val k2 = c2.peers.firstOrNull()?.publicKey
                    val until2 = System.currentTimeMillis() + 8_000L
                    while (System.currentTimeMillis() < until2) {
                        handshake = try {
                            if (k2 == null) 0L else (be.getStatistics(t).peer(k2)?.latestHandshakeEpochMillis ?: 0L)
                        } catch (_: Throwable) { 0L }
                        if (handshake > 0L) break
                        try { Thread.sleep(500) } catch (_: InterruptedException) { break }
                    }
                    if (handshake > 0L) break
                }
            }
            if (handshake <= 0L) {
                // الأرقام دي أهم من أي رسالة: طالع > ٠ ونازل ٠ معناها إن إحنا بنبعت والسيرفر
                // ساكت خالص (مفتاح مش مسجّل، أو UDP متمنوع). نازل > ٠ معناها السيرفر بيرد
                // والمشكلة في حاجة تانية. عشان كده بنقراها قبل ما نقفل النفق.
                val st = try { be.getStatistics(t) } catch (_: Throwable) { null }
                val tx = try { st?.totalTx() ?: 0L } catch (_: Throwable) { 0L }
                val rx = try { st?.totalRx() ?: 0L } catch (_: Throwable) { 0L }
                try { be.setState(t, Tunnel.State.DOWN, null) } catch (_: Throwable) {}
                running = false
                tunnel = null
                stage = ""
                lastError = "المصافحة ما اكتملتش: السيرفر مردّش على WireGuard (طلع $tx بايت، نزل $rx بايت).\n" +
                    "الأسباب المعتادة: المفتاح اللي في الملف مش مسجّل عند مزوّد السيرفر (ملف جاهز قديم)، " +
                    "أو الشبكة بتمنع UDP على البورت ده.\n" +
                    "👉 جرّب «بورت بديل»، أو ملف WARP جديد، أو شبكة تانية."
                return lastError
            }
            stage = ""
            return null
        } catch (e: BackendException) {
            stage = ""
            lastError = when (e.reason) {
                BackendException.Reason.VPN_NOT_AUTHORIZED -> "مفيش إذن VPN — لازم توافق على طلب النظام، وإلا النفق مش هيفتح."
                BackendException.Reason.TUN_CREATION_ERROR -> "النظام رفض إنشاء النفق — اقفل أي VPN تاني شغال وجرّب."
                BackendException.Reason.UNABLE_TO_START_VPN -> "النظام مش قادر يبدأ VPN — جرّب تقفل التطبيق وتفتحه تاني."
                BackendException.Reason.DNS_RESOLUTION_FAILURE -> "اسم السيرفر في الملف مش بيتحل — اكتب IP في الـ Endpoint."
                BackendException.Reason.TUNNEL_MISSING_CONFIG -> "الملف مفيهوش إعداد كامل."
                else -> "فشل WireGuard: ${e.message ?: e.reason.toString()}"
            }
            return lastError
        } catch (e: Throwable) {
            stage = ""
            lastError = "فشل WireGuard: ${e.message ?: e.toString()}"
            return lastError
        } finally {
            connecting.set(false)
        }
    }

    /** نفس الملف ببورت تاني في الـ Endpoint. null = مفيش Endpoint مقروء. */
    private fun withPort(conf: String, port: Int): String? {
        val re = Regex("(?m)^(\\s*Endpoint\\s*=\\s*)(\\[[0-9a-fA-F:]+\\]|[^\\s:]+)(?::\\d+)?\\s*$")
        if (!re.containsMatchIn(conf)) return null
        return re.replace(conf) { m -> m.groupValues[1] + m.groupValues[2] + ":" + port }
    }

    @Synchronized
    fun disconnect() {
        try {
            val t = tunnel
            val be = backend
            if (t != null && be != null) be.setState(t, Tunnel.State.DOWN, null)
        } catch (_: Throwable) {
        }
        running = false
        tunnel = null
        stage = ""
    }

    /** (رفع, تنزيل) بالبايت من عدادات المكتبة نفسها. null = مش شغال. */
    fun stats(): Pair<Long, Long>? {
        val t = tunnel ?: return null
        val be = backend ?: return null
        return try {
            val st: Statistics = be.getStatistics(t)
            Pair(st.totalTx(), st.totalRx())
        } catch (_: Throwable) {
            null
        }
    }

    /**
     * زمن الاتصال TCP لهدف على الإنترنت، من جوه النفق نفسه.
     * عنوان IP مش اسم، عشان ما نعتمدش على DNS اللي جوه الملف.
     */
    fun ping(): Int {
        if (!running) return -1
        for (p in listOf("1.1.1.1" to 443, "9.9.9.9" to 443, "8.8.8.8" to 53)) {
            try {
                val t0 = System.nanoTime()
                java.net.Socket().use { s -> s.connect(java.net.InetSocketAddress(p.first, p.second), 3000) }
                return ((System.nanoTime() - t0) / 1_000_000).toInt()
            } catch (_: Throwable) {
            }
        }
        return -1
    }

    /** إذن VPN: null = مأخوذ. غير كده Intent لازم المستخدم يوافق عليه. */
    fun permission(ctx: Context): android.content.Intent? = VpnService.prepare(ctx)
}
