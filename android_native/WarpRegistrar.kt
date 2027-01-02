package PKG

import android.content.Context
import com.wireguard.crypto.KeyPair
import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * ملفات WARP الجاهزة اللي جوه التطبيق كلها بنفس المفتاح الواحد. المفتاح ده بيتقفل
 * أو بيتحدّد لشبكة معينة، وساعتها الواير جارد بيفضل يبعت وملوش رد من أي مكان
 * (اللي حصل في السجل: ٧٤ بايت طالعين، ٠ نازلين). الحل الصح إن كل جهاز يعمل
 * تسجيله بنفسه: بنولّد مفتاح جديد على الجهاز، ونسجّل بيه جهاز WARP مجاني،
 * ونبني الملف من رد السيرفر — فالمفتاح بيبقى طازة ومش مربوط بشبكة ولا بلد.
 *
 * لو التسجيل فشل (شبكة مقفولة، السيرفر رفض) بنرجع للملف اللي جوه التطبيق،
 * مش بنقعد من غير حاجة.
 */
object WarpRegistrar {
    private const val API = "https://api.cloudflareclient.com/v0a2158/reg"
    private const val PREF = "shadow_warp"
    private const val K_CONF = "conf"
    private const val K_AT = "at"
    private const val TTL_MS = 20L * 24 * 60 * 60 * 1000

    /** المفتاح العام بتاع WARP — بيه بنعرف إن الملف اللي رايح ده ملف WARP. */
    const val WARP_PEER = "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="

    fun isWarp(conf: String): Boolean = conf.contains(WARP_PEER)

    /** ملف WARP مسجّل للجهاز ده. null = مفيش ولا واحد اتسجل (بنرجع للملف الأصلي). */
    fun config(ctx: Context, force: Boolean = false): String? {
        val sp = ctx.getSharedPreferences(PREF, Context.MODE_PRIVATE)
        val cached = sp.getString(K_CONF, null)
        val at = sp.getLong(K_AT, 0L)
        if (!force && cached != null && System.currentTimeMillis() - at < TTL_MS) return cached
        val made = register() ?: return cached
        sp.edit().putString(K_CONF, made).putLong(K_AT, System.currentTimeMillis()).apply()
        return made
    }

    private fun register(): String? = try {
        val kp = KeyPair() // المنشئ نفسه بيولّد زوج مفاتيح جديد
        val priv = kp.privateKey.toBase64()
        val pub = kp.publicKey.toBase64()
        val tos = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
            .apply { timeZone = TimeZone.getTimeZone("UTC") }.format(Date())
        val body = JSONObject().apply {
            put("key", pub)
            put("install_id", "")
            put("fcm_token", "")
            put("tos", tos)
            put("model", "PC")
            put("type", "Android")
            put("locale", "en_US")
        }.toString()
        val c = (URL(API).openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            connectTimeout = 15_000
            readTimeout = 15_000
            doOutput = true
            setRequestProperty("Content-Type", "application/json; charset=UTF-8")
            setRequestProperty("User-Agent", "okhttp/3.12.1")
            setRequestProperty("CF-Client-Version", "a-6.30-2158")
            setRequestProperty("Accept", "application/json")
        }
        OutputStreamWriter(c.outputStream, "UTF-8").use { it.write(body) }
        if (c.responseCode !in 200..299) return null
        val txt = BufferedReader(InputStreamReader(c.inputStream, "UTF-8")).use { it.readText() }
        val cfg = JSONObject(txt).getJSONObject("config")
        val peer = cfg.getJSONArray("peers").getJSONObject(0)
        val addr = cfg.getJSONObject("interface").getJSONObject("addresses")
        val v4 = addr.optString("v4", "")
        val v6 = addr.optString("v6", "")
        val host = peer.getJSONObject("endpoint").optString("host", "engage.cloudflareclient.com:2408")
        val peerKey = peer.getString("public_key")
        buildString {
            appendLine("[Interface]")
            appendLine("PrivateKey = $priv")
            when {
                v4.isNotEmpty() && v6.isNotEmpty() -> appendLine("Address = $v4/32, $v6/128")
                v4.isNotEmpty() -> appendLine("Address = $v4/32")
                v6.isNotEmpty() -> appendLine("Address = $v6/128")
            }
            appendLine("DNS = 1.1.1.1, 1.0.0.1")
            appendLine("MTU = 1280")
            appendLine()
            appendLine("[Peer]")
            appendLine("PublicKey = $peerKey")
            appendLine("AllowedIPs = 0.0.0.0/0, ::/0")
            appendLine("Endpoint = $host")
        }
    } catch (_: Throwable) {
        null
    }
}
