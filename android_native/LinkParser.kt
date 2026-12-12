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

    private fun stream(net: String, tls: Boolean, sni: String, host: String, path: String, headerType: String = "none"): JSONObject =
        JSONObject().apply {
            put("network", net)
            put("security", if (tls) "tls" else "none")
            if (tls) put("tlsSettings", JSONObject().put("serverName", sni).put("allowInsecure", false))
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
        val tls = (u.getQueryParameter("security") ?: if (proto == "trojan") "tls" else "none") == "tls"
        val sni = u.getQueryParameter("sni") ?: u.getQueryParameter("host") ?: addr
        val host = u.getQueryParameter("host") ?: sni
        val path = u.getQueryParameter("path") ?: "/"
        val settings = if (proto == "vless")
            JSONObject().put("vnext", JSONArray().put(JSONObject().put("address", addr).put("port", port)
                .put("users", JSONArray().put(JSONObject().put("id", id).put("encryption", "none")))))
        else
            JSONObject().put("servers", JSONArray().put(JSONObject().put("address", addr).put("port", port).put("password", id)))
        return JSONObject().put("protocol", proto).put("settings", settings)
            .put("streamSettings", stream(net, tls, sni, host, path, u.getQueryParameter("headerType") ?: "none"))
    }

    private fun vmess(link: String): JSONObject {
        val j = JSONObject(String(Base64.decode(link.removePrefix("vmess://"), Base64.DEFAULT)))
        val addr = j.getString("add"); val port = j.optString("port", "443").toInt()
        val sni = j.optString("sni").ifEmpty { j.optString("host").ifEmpty { addr } }
        val settings = JSONObject().put("vnext", JSONArray().put(JSONObject().put("address", addr).put("port", port)
            .put("users", JSONArray().put(JSONObject().put("id", j.getString("id")).put("alterId", j.optInt("aid", 0)).put("security", "auto")))))
        return JSONObject().put("protocol", "vmess").put("settings", settings).put("streamSettings",
            stream(j.optString("net", "tcp"), j.optString("tls") == "tls", sni, j.optString("host").ifEmpty { sni }, j.optString("path", "/"), j.optString("type", "none")))
    }
}
