package PKG

import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.system.OsConstants
import android.util.Log
import com.v2ray.ang.service.TProxyService
import java.io.File

/**
 * طبقة الاتصال: من الـ TUN لحد محرك hev.
 *
 * الملف ده بديل نظيف للجزء اللي كان متكتّل جوه ShadowVpnService. كل حاجة بين
 * "الجهاز بيدفع بايتات في الـ tun" و"hev بيقراها ويوديها للسوكس" بقت هنا، وبقى
 * كل خطوة بتتحقق من نفسها وبترجّع سبب واضح لو فشلت — بدل ما الخدمة تقول
 * "متصل" ومحدش عارف المحرك قام ولا لأ.
 *
 * الحقائق اللي الملف مبني عليها:
 *  - hev بياخد fd الـ tun جوّه TProxyStartService، وبعد كده هو المسؤول عنه.
 *    لازم نديله fd مش متكرر ومش مقفول، ونسيبه هو اللي يقفله عند TProxyStopService.
 *  - hev مابيقراش IPv6 من غير عنوان ipv6 في الكونفيج، وإحنا مش بنديله واحد،
 *    فلو الجهاز بعت IPv6 جوه النفق بيضيع. الحل: نقفل IPv6 على النفق نفسه
 *    (allowFamily AF_INET) عشان التطبيقات تتفضّل IPv4 وكل حاجة تعدّي من hev
 *    بدل ما تتسرّب برّه النفق من غير ما حد يحس.
 *  - مفاتيح الكونفيج اللي hev بيفهمها: tunnel{mtu,ipv4,ipv6} socks5{port,address,udp}
 *    mapdns{address,port,network,netmask,cache-size} misc{task-stack-size,
 *    connect-timeout,read-write-timeout,log-level,tcp-buffer-size,limit-nofile}.
 *    أي مفتاح تاني مالوش لازمة، و"tcp-read-write-timeout" مش من المفاتيح دي.
 *  - عدّاد TProxyGetStats مش مضمون: لو رجّع أصفار والترافيك ماشي، يبقى العدّاد
 *    هو اللي مش شغال مش النفق. عشان كده بنقيس الاتنين: عدّاد المحرك وعدّاد
 *    واجهة الـ tun من النظام، وبنقول أي واحد فيهم بيتحرك.
 */
class TunBridge(private val svc: VpnService) {

    companion object {
        private const val TAG = "TunBridge"
        // إعدادات hev. الأرقام دي متطابقة مع افتراضيات المكتبة في اللي مش فارق،
        // ومقصودة في اللي فارق (البافر ٦٤ كيلو لكل جلسة).
        const val MTU = 1300
        const val TCP_BUFFER = 65536
        const val CONNECT_TIMEOUT_MS = 15000
        const val RW_TIMEOUT_MS = 600000
        const val TASK_STACK = 20480
    }

    /** آخر سبب فشل بصيغة تتحط على الشاشة مباشرة. */
    @Volatile var lastError: String? = null
        private set

    /** هل المحرك رد إنه شغال فعلاً (TProxyIsRunning)، مش مجرد إننا نادينا start. */
    @Volatile var engineRunning: Boolean = false
        private set

    /** مسار ملف الإعداد اللي اتكتب — بيتعرض في التشخيص عشان يبقى قابل للمراجعة. */
    @Volatile var configPath: String = ""
        private set

    /** آخر إعداد اتكتب بالكامل — يظهر في التشخيص لو حصل خلاف. */
    @Volatile var configText: String = ""
        private set

    private var pfd: ParcelFileDescriptor? = null
    private var fd: Int = -1
    private var stopped = false

    /**
     * يجهّز الـ TUN: العنوان، الراوت، الـ DNS، والعائلات المسموحة.
     *
     * IPv4 بس: كل الترافيك اللي بيدخل النفق لازم يكون IPv4 عشان hev يقراه.
     * لو سبنا IPv6 مفتوح من غير عنوان ipv6 في الكونفيج، أي اتصال IPv6 بيتوه
     * جوه النفق (أو يتسرّب برّه) — وده بالظبط شكل «متصل» و«مفيش داتا».
     */
    fun buildTun(
        b: VpnService.Builder,
        tunIp: String,
        tunDns: String,
        excludeSelf: Boolean,
        allowApps: Array<String>? = null,
        extraDns: String? = null
    ): ParcelFileDescriptor {
        lastError = null
        b.setSession("Shadow Tunnel Plus")
        b.setMtu(MTU)
        b.addAddress(tunIp, 32)
        b.addRoute("0.0.0.0", 0)
        b.addDnsServer(tunDns)
        if (extraDns != null) b.addDnsServer(extraDns)
        // IPv6 مقفول على النفق: مفيش عنوان ipv6 في إعداد hev، فأي حزمة IPv6
        // هتدخل الـ tun وتضيع. الأفضل نمنعها من الأصل.
        try {
            if (Build.VERSION.SDK_INT >= 21) b.allowFamily(OsConstants.AF_INET)
        } catch (_: Throwable) {}
        if (allowApps != null && allowApps.isNotEmpty()) {
            var added = 0
            for (a in allowApps) try { b.addAllowedApplication(a); added++ } catch (_: Throwable) {}
            if (added == 0) {
                lastError = "مفيش ولا تطبيق من اللي اخترته مثبّت على الجهاز"
                throw IllegalStateException(lastError)
            }
        } else if (excludeSelf) {
            try { b.addDisallowedApplication(svc.packageName) } catch (_: Throwable) {}
        }
        val p = b.establish() ?: run {
            lastError = "فشل إنشاء النفق (الإذن؟)"
            throw IllegalStateException(lastError!!)
        }
        pfd = p
        // fd بنفسه: بنسيب الـ ParcelFileDescriptor حيّ عندنا عشان نقدر نقفله،
        // وبندي hev نفس الـ fd من غير detach — لو عملنا detach مش هنعرف نقفله
        // لو المحرك فشل في القيام، والـ fd يفضل مفتوح على تون ميت.
        fd = p.fd
        return p
    }

    /**
     * يكتب إعداد hev ويقوم المحرك ويتحقق إنه قام.
     * بيرجّع false ومعاه lastError لو أي خطوة فشلت — والمتصل لازم يوقف،
     * مش يعرض "متصل".
     */
    fun startEngine(
        isSsh: Boolean,
        tunIp: String,
        tunDns: String,
        socksPort: Int,
        bindAddr: String,
        mapdnsNetwork: String,
        mapdnsMask: Int,
        cacheSize: Int = 10000
    ): Boolean {
        lastError = null
        if (fd <= 0) { lastError = "الـ tun مش مفتوح (fd=$fd)"; return false }

        val yml = StringBuilder()
        yml.append("tunnel:\n")
        yml.append("  mtu: $MTU\n")
        yml.append("  ipv4: $tunIp\n")
        yml.append("socks5:\n")
        yml.append("  port: $socksPort\n")
        yml.append("  address: $bindAddr\n")
        if (!isSsh) yml.append("  udp: 'udp'\n")
        if (isSsh) {
            // DNS جوه النفق: mapdns بيجاوب على أسماء بمدى عناوين وهمية، والمدى ده
            // لازم يكون بعيد عن عنوان الـ tun وعنوان الـ DNS نفسه.
            yml.append("mapdns:\n")
            yml.append("  address: $tunDns\n")
            yml.append("  port: 53\n")
            yml.append("  network: $mapdnsNetwork\n")
            yml.append("  netmask: $mapdnsMask\n")
            yml.append("  cache-size: $cacheSize\n")
        }
        yml.append("misc:\n")
        yml.append("  task-stack-size: $TASK_STACK\n")
        yml.append("  tcp-buffer-size: $TCP_BUFFER\n")
        yml.append("  connect-timeout: $CONNECT_TIMEOUT_MS\n")
        yml.append("  read-write-timeout: $RW_TIMEOUT_MS\n")
        yml.append("  log-level: warn\n")
        configText = yml.toString()

        val cfg = File(svc.filesDir, "tun.yml")
        try {
            cfg.writeText(configText)
        } catch (e: Throwable) {
            lastError = "مش قادر أكتب إعداد المحرك: ${e.message}"
            return false
        }
        configPath = cfg.absolutePath

        // وقف أي محرك قديم الأول — محرك شغال من جلسة سابقة بيمسك نفس المنفذ
        // وبيرمي start الجديد من غير سبب واضح.
        try { if (TProxyService.TProxyIsRunning()) TProxyService.TProxyStopService() } catch (_: Throwable) {}

        val ok = try {
            TProxyService.TProxyStartService(cfg.absolutePath, fd)
        } catch (e: Throwable) {
            lastError = "المحرك رفض يبدأ: ${e.message}"
            Log.e(TAG, "TProxyStartService threw", e)
            false
        }
        if (!ok) {
            lastError = "محرك النفق (hev) رفض الإعداد — الملف: $configPath"
            return false
        }

        // مش بنصدّق return لوحده: بنسأل المحرك نفسه بعد لحظة.
        var running = false
        for (i in 0 until 10) {
            try { Thread.sleep(60) } catch (_: InterruptedException) {}
            running = try { TProxyService.TProxyIsRunning() } catch (_: Throwable) { false }
            if (running) break
        }
        engineRunning = running
        if (!running) {
            lastError = "المحرك بدأ ورجّع نجاح لكن TProxyIsRunning لسه false — مفيش قراية من الـ tun"
            return false
        }
        return true
    }

    /** عدّاد المحرك: [txPackets, txBytes, rxPackets, rxBytes] أو مصفوفة فاضية. */
    fun stats(): LongArray = try {
        TProxyService.TProxyGetStats() ?: LongArray(0)
    } catch (_: Throwable) { LongArray(0) }

    fun isEngineRunning(): Boolean = try {
        TProxyService.TProxyIsRunning()
    } catch (_: Throwable) { false }

    /** وقف المحرك وقفل الـ tun. آمن لو اتنده أكتر من مرة. */
    fun stop() {
        if (stopped) return
        stopped = true
        try { TProxyService.TProxyStopService() } catch (_: Throwable) {}
        engineRunning = false
        try { pfd?.close() } catch (_: Throwable) {}
        pfd = null
        fd = -1
    }
}
