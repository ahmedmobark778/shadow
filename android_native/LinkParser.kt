package PKG

import android.net.Uri
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject

/** يحوّل لينك vless/vmess/trojan لكونفج Xray JSON (SOCKS محلي على 10808) */
object LinkParser {
    const val SOCKS_PORT = 10808

    fun toXrayConfig(link: String, dns: String = "1.1.1.1"): String {
        val outbound = when {
            link.startsWith("ss://") -> shadowsocks(link)
            link.startsWith("vmess://") -> vmess(link)
            link.startsWith("vless://") -> uriBased(link, "vless")
            link.startsWith("trojan://") -> uriBased(link, "trojan")
            else -> throw IllegalArgumentException("بروتوكول مش مدعوم")
        }
        return JSONObject().apply {
            put("log", JSONObject().put("loglevel", "warning"))
            put("dns", JSONObject().put("servers", JSONArray().put(dns).put(if (dns == "8.8.8.8") "1.1.1.1" else "8.8.8.8")))
            put("inbounds", JSONArray().put(JSONObject().apply {
                put("tag", "socks-in"); put("port", SOCKS_PORT); put("listen", "127.0.0.1"); put("protocol", "socks")
                put("settings", JSONObject().put("auth", "noauth").put("udp", true))
                put("sniffing", JSONObject().put("enabled", true).put("destOverride", JSONArray().put("http").put("tls")))
            }))
            put("outbounds", JSONArray().put(outbound.put("tag", "proxy"))
                .put(JSONObject().put("tag", "direct").put("protocol", "freedom")))
        }.toString()
    }

    private fun stream(net: String, tls: Boolean, sni: String, host: String, path: String, headerType: String = "none", reality: JSONObject? = null): JSONObject =
        JSONObject().apply {
            put("network", net)
            put("security", when { reality != null -> "reality"; tls -> "tls"; else -> "none" })
            if (reality != null) put("realitySettings", reality)
            else if (tls) put("tlsSettings", JSONObject().put("serverName", sni).put("allowInsecure", false))
            when (net) {
                "ws" -> put("wsSettings", JSONObject().put("path", path).put("headers", JSONObject().put("Host", host)))
                "grpc" -> put("grpcSettings", JSONObject().put("serviceName", path.trim('/')))
                "tcp" -> if (headerType == "http") put("tcpSettings", JSONObject().put("header", JSONObject().put("type", "http")
                    .put("request", JSONObject().put("path", JSONArray().put(path)).put("headers", JSONObject().put("Host", JSONArray().put(host))))))
                "httpupgrade" -> put("httpupgradeSettings", JSONObject().put("path", path).put("host", host))
            }
        }

    private fun uriBased(link: String, proto: String): JSONObject {
        val u = Uri.parse(link)
        val id = u.userInfo ?: throw IllegalArgumentException("UUID ناقص")
        val addr = u.host ?: throw IllegalArgumentException("العنوان ناقص")
        val port = if (u.port > 0) u.port else 443
        val net = u.getQueryParameter("type") ?: "tcp"
        // security: tls / reality / xtls / none. قبل كده أي حاجة غير tls كانت بتتعامل كأنها بدون تشفير،
        // فسيرفرات Reality كانت بتفشل في المصافحة.
        val sec = (u.getQueryParameter("security") ?: if (proto == "trojan") "tls" else "none").lowercase()
        val tls = sec == "tls" || sec == "xtls" || sec == "reality"
        val sni = u.getQueryParameter("sni") ?: u.getQueryParameter("host") ?: addr
        val host = u.getQueryParameter("host") ?: sni
        val path = u.getQueryParameter("path") ?: "/"
        val reality = if (sec == "reality") JSONObject().apply {
            put("serverName", sni)
            put("fingerprint", u.getQueryParameter("fp") ?: "chrome")
            u.getQueryParameter("pbk")?.let { if (it.isNotEmpty()) put("publicKey", it) }
            u.getQueryParameter("sid")?.let { if (it.isNotEmpty()) put("shortId", it) }
            u.getQueryParameter("spx")?.let { if (it.isNotEmpty()) put("spiderX", it) }
        } else null
        val flow = (u.getQueryParameter("flow") ?: "").trim()
        val settings = if (proto == "vless") {
            val user = JSONObject().put("id", id).put("encryption", "none")
            if (flow.isNotEmpty()) user.put("flow", flow)
            JSONObject().put("vnext", JSONArray().put(JSONObject().put("address", addr).put("port", port)
                .put("users", JSONArray().put(user))))
        } else
            JSONObject().put("servers", JSONArray().put(JSONObject().put("address", addr).put("port", port).put("password", id)))
        return JSONObject().put("protocol", proto).put("settings", settings)
            .put("streamSettings", stream(net, tls, sni, host, path, u.getQueryParameter("headerType") ?: "none", reality))
    }

    // لينكات vmess كتير بتبقى base64 من غير padding أو بحروف URL-safe (- و _)،
    // والـ decode العادي كان بيرمي IllegalArgumentException على اللينكات دي.
    private fun b64decode(s: String): String {
        var t = s.trim().replace('-', '+').replace('_', '/')
        if (t.length % 4 != 0) t += "=".repeat(4 - t.length % 4)
        return String(Base64.decode(t, Base64.DEFAULT), Charsets.UTF_8)
    }

    // Shadowsocks: Xray بيدعمها أصلاً، الناقص كان قراءة اللينك بس.
    // الشكلين المدعومين:
    //   ss://BASE64(method:password)@host:port#tag      (SIP002)
    //   ss://BASE64(method:password@host:port)#tag      (القديم)
    private fun shadowsocks(link: String): JSONObject {
        val body = link.removePrefix("ss://")
        val core = body.substringBefore('#').substringBefore('?')
        var method = ""; var pass = ""; var host = ""; var port = "8388"
        val at = core.lastIndexOf('@')
        if (at > 0) {
            val ui = b64decode(core.substring(0, at))
            method = ui.substringBefore(':')
            pass = ui.substringAfter(':', "")
            val hp = core.substring(at + 1)
            host = hp.substringBeforeLast(':', hp)
            port = hp.substringAfterLast(':', "8388")
        } else {
            val dec = b64decode(core)
            method = dec.substringBefore(':')
            pass = dec.substringAfter(':', "").substringBefore('@')
            val hp = dec.substringAfter('@', "")
            host = hp.substringBeforeLast(':', hp)
            port = hp.substringAfterLast(':', "8388")
        }
        if (host.isBlank() || method.isBlank()) throw IllegalArgumentException("لينك Shadowsocks ناقص — لازم يكون فيه النوع والباسورد والسيرفر")
        val settings = JSONObject().put("servers", JSONArray().put(JSONObject()
            .put("address", host)
            .put("port", port.filter { it.isDigit() }.toIntOrNull() ?: 8388)
            .put("method", method)
            .put("password", pass)))
        return JSONObject().put("protocol", "shadowsocks").put("settings", settings)
    }

    private fun vmess(link: String): JSONObject {
        val j = JSONObject(b64decode(link.removePrefix("vmess://").substringBefore('#')))
        val addr = j.getString("add")
        val port = j.optString("port", "443").filter { it.isDigit() }.toIntOrNull() ?: 443
        val sni = j.optString("sni").ifEmpty { j.optString("host").ifEmpty { addr } }
        val settings = JSONObject().put("vnext", JSONArray().put(JSONObject().put("address", addr).put("port", port)
            .put("users", JSONArray().put(JSONObject().put("id", j.getString("id")).put("alterId", j.optInt("aid", 0)).put("security", "auto")))))
        return JSONObject().put("protocol", "vmess").put("settings", settings).put("streamSettings",
            stream(j.optString("net", "tcp"), j.optString("tls") == "tls", sni, j.optString("host").ifEmpty { sni }, j.optString("path", "/"), j.optString("type", "none")))
    }
}

