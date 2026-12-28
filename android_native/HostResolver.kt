package PKG

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import java.net.Inet4Address
import java.util.concurrent.ConcurrentHashMap

/**
 * المكان الوحيد في التطبيق اللي بيجاوب على سؤال: «السيرفر ده فين؟»
 *
 * ليه ملف لوحده: التطبيق نفسه بيعدّي من نفق الـ VPN بتاعه في وضع SSH (مش مستثنى منه)،
 * فمحلّل أسماء النظام بيرجّع عناوين وهمية من 198.18.0.0/15 — دي عناوين mapdns بتاع
 * hev-socks5-tunnel. الاتصال بعنوان وهمي على سوكيت محمي (protect) بيفضل معلّق للأبد،
 * وده اللي كان بيخلّي كل محاولات إعادة الاتصال تفشل على «عنوان السيرفر: 198.18.0.22»
 * وتقعد ٩٠ ثانية على الفاضي.
 *
 * القاعدة: الحل من شبكة غير النفق بس، ورفض أي عنوان وهمي، وكاش عشان إعادة الاتصال
 * ما تحتاجش DNS أصلاً لما الشبكة تكون بتتنقل.
 *
 * أي كود تاني في التطبيق ممنوع يحل اسم سيرفر بنفسه — بيستخدم ده.
 */
class HostResolver(private val ctx: Context) {

    companion object {
        /** عناوين مش سيرفرات حقيقية: مدى benchmark، و CGNAT، و loopback/unspecified. */
        fun isFake(ip: String): Boolean {
            val p = ip.split('.')
            if (p.size != 4) return false
            val a = p[0].toIntOrNull() ?: return false
            val b = p[1].toIntOrNull() ?: return false
            if (a == 198 && (b == 18 || b == 19)) return true   // 198.18.0.0/15 (مدى قديم)
            if (a == 10 && b == 111 && p[2].toIntOrNull() == 222) return true   // مدى mapdns الحالي
            if (a == 100 && b in 64..127) return true            // 100.64.0.0/10
            if (a == 0 || a == 127) return true
            return false
        }

        fun isIpLiteral(h: String): Boolean =
            Regex("^\\d{1,3}(\\.\\d{1,3}){3}$").matches(h) || h.contains(':')
    }

    private val cache = ConcurrentHashMap<String, String>()

    /** العنوان الحقيقي للسيرفر، أو null لو مفيش شبكة حقيقية قدرت تحلّه. */
    fun resolve(host: String): String? {
        if (isIpLiteral(host)) return host
        cache[host]?.let { return it }
        val cm = ctx.getSystemService(ConnectivityManager::class.java) ?: return null
        for (n in cm.allNetworks) {
            val caps = cm.getNetworkCapabilities(n) ?: continue
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
            val a = try {
                n.getAllByName(host).firstOrNull { it is Inet4Address }
            } catch (_: Throwable) { null } ?: continue
            val ip = a.hostAddress ?: continue
            if (isFake(ip)) continue
            cache[host] = ip
            return ip
        }
        return null
    }

    /** آخر عنوان معروف — لإعادة الاتصال بعد ما الشبكة تقطع. */
    fun cached(host: String): String? = if (isIpLiteral(host)) host else cache[host]

    fun forget(host: String) { cache.remove(host) }

    fun clear() = cache.clear()
}
