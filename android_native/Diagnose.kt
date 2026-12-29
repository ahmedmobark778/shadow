package PKG

import android.net.Uri
import java.net.InetAddress

/**
 * الإصلاح الذاتي: فحص على مراحل. بيقف عند أول فشل، وبيقيس زمن كل مرحلة بالمللي.
 *
 * المراحل بالترتيب: DNS ← TCP ← TLS (لو الوضع فيه SSL) ← Payload (لو الوضع فيه Payload) ← تسجيل الدخول SSH.
 *
 * الاتصال نفسه بيتعمل بـ SshEngine في وضع الفحص (probeOnly): نفس مسار TLS والـ Payload والـ SSH الحقيقي،
 * من غير نسخة تانية من الكود تفرق عنه مع الوقت. السوكيت بيعدّي من protect بتاع الخدمة لو النفق شغال،
 * فالقياس بيبقى على الشبكة الحقيقية مش من جوه النفق.
 *
 * DNS هنا بيتقاس بمحلّل النظام، مش بمحلّل النفق: محلّل النفق (DoH/TCP جوه قناة SSH) محتاج جلسة SSH
 * شغالة أصلاً، يعني مستحيل يتقاس قبل المرحلة الأخيرة. ده مذكور في FIXES.md مش متخفي.
 */
object Diagnose {
    // مفيش مهلة خاصة بالفحص: SshEngine بيقفل الاتصال بنفسه (12 ثانية للمصافحة)،
    // فالفحص بيمشي على نفس المهلة الحقيقية اللي المستخدم بيشوفها، مش مهلة أسرع بتدّي نتيجة كدابة.

    private fun isIp(h: String): Boolean {
        if (h.contains(':')) return true          // IPv6
        val parts = h.split('.')
        if (parts.size != 4) return false
        return parts.all { p -> p.isNotEmpty() && p.length <= 3 && p.all { it.isDigit() } && p.toInt() in 0..255 }
    }

    private fun st(name: String, ok: Boolean, ms: Long, note: String): Map<String, Any> =
        mapOf("name" to name, "ok" to ok, "ms" to ms, "note" to note)

    private fun fail(stages: List<Map<String, Any>>, name: String, ms: Long, line: String, t0: Long): Map<String, Any> =
        mapOf(
            "ok" to false,
            "stages" to (stages + st(name, false, if (ms < 0) 0L else ms, "")),
            "line" to line,
            "ms" to (System.currentTimeMillis() - t0),
            "stage" to name
        )

    fun run(link: String): Map<String, Any> {
        val t0 = System.currentTimeMillis()
        val u = try { Uri.parse(link) } catch (_: Throwable) { null }
        val host = (u?.host ?: "").trim()
        if (host.isEmpty()) return fail(emptyList(), "العنوان", 0L,
            "⛔ مفيش عنوان سيرفر — السبب: اللينك ناقص host. الحل: اكتبه من شاشة السيرفرات بالشكل host:port@user:pass.", t0)
        val port = if ((u?.port ?: 0) > 0) u!!.port else 22
        val mode = (u?.getQueryParameter("mode") ?: "ssl").lowercase()
        val sni = (u?.getQueryParameter("sni") ?: "").ifBlank { host }
        val expect = (u?.getQueryParameter("expect") ?: "").trim().toIntOrNull() ?: 0
        val useSsl = mode == "ssl" || mode == "ssl_payload"
        val usePayload = (mode == "payload" || mode == "ssl_payload") && (u?.getQueryParameter("payload") ?: "").isNotBlank()
        val payloadNote = if (expect > 0) "رد $expect زي المتوقع" else "الـ Payload اتبعت والسيرفر كمّل"
        val stages = ArrayList<Map<String, Any>>()

        // 1) DNS
        if (isIp(host)) {
            stages.add(st("DNS", true, 0L, "عنوان IP، مش محتاج DNS"))
        } else {
            val d = System.currentTimeMillis()
            val ip = try { InetAddress.getByName(host).hostAddress } catch (_: Throwable) { null }
            val ms = System.currentTimeMillis() - d
            if (ip == null) return fail(stages, "DNS", ms,
                "⛔ فشل حل اسم السيرفر ($host) — السبب: مفيش نت، أو الاسم غلط، أو DNS الشبكة واقع. الحل: جرّب شبكة تانية، أو اكتب IP السيرفر بدل الاسم.", t0)
            stages.add(st("DNS", true, ms, "$host ← $ip"))
        }

        // 2..5) TCP / TLS / Payload / تسجيل الدخول — بنداء SshEngine نفسه في وضع الفحص
        var tTcp = 0L
        var tTls = 0L
        var tPl = 0L
        var tAuth = 0L
        var tcpDone = false
        var tlsDone = false
        var plDone = false
        var authSeen = false
        val eng = SshEngine(
            link = link,
            onStage = { s ->
                val now = System.currentTimeMillis()
                when {
                    s.startsWith("جاري الاتصال") -> tTcp = now
                    s.startsWith("مصافحة TLS") -> {
                        if (!tcpDone && tTcp > 0L) { stages.add(st("TCP", true, now - tTcp, "$host:$port")); tcpDone = true }
                        tTls = now
                    }
                    s.startsWith("إرسال الـ Payload") -> {
                        if (!tcpDone && tTcp > 0L) { stages.add(st("TCP", true, now - tTcp, "$host:$port")); tcpDone = true }
                        if (useSsl && !tlsDone && tTls > 0L) { stages.add(st("TLS", true, now - tTls, "SNI: $sni")); tlsDone = true }
                        tPl = now
                    }
                    s.startsWith("مصادقة SSH") -> {
                        if (!tcpDone && tTcp > 0L) { stages.add(st("TCP", true, now - tTcp, "$host:$port")); tcpDone = true }
                        if (useSsl && !tlsDone && tTls > 0L) { stages.add(st("TLS", true, now - tTls, "SNI: $sni")); tlsDone = true }
                        if (usePayload && !plDone && tPl > 0L) { stages.add(st("Payload", true, now - tPl, payloadNote)); plDone = true }
                        tAuth = now
                        authSeen = true
                    }
                }
            },
            protect = { sk -> ShadowVpnService.protectHook?.invoke(sk) ?: true },
            fast = true,
            compress = true,
            dnsServer = "1.1.1.1",
            tunnelDns = false,
            resolveReal = { h -> ShadowVpnService.resolveHook?.invoke(h) }
        )
        try {
            eng.start()
            val now = System.currentTimeMillis()
            if (!tcpDone && tTcp > 0L) stages.add(st("TCP", true, now - tTcp, "$host:$port"))
            if (useSsl && !tlsDone && tTls > 0L) stages.add(st("TLS", true, now - tTls, "SNI: $sni"))
            if (usePayload && !plDone && tPl > 0L) stages.add(st("Payload", true, now - tPl, payloadNote))
            stages.add(st("SSH", true, if (authSeen && tAuth > 0L) now - tAuth else 0L, "تسجيل الدخول نجح"))
            return mapOf("ok" to true, "stages" to stages, "line" to "", "ms" to (now - t0), "stage" to "SSH")
        } catch (e: Throwable) {
            val why = (e.message ?: e.toString()).trim().ifEmpty { "فشل غير معروف" }
            val name = when {
                !tcpDone -> "TCP"
                useSsl && !tlsDone -> "TLS"
                usePayload && !plDone -> "Payload"
                else -> "SSH"
            }
            val start = when (name) {
                "TCP" -> tTcp
                "TLS" -> tTls
                "Payload" -> tPl
                else -> if (authSeen) tAuth else tPl
            }
            val ms = if (start > 0L) System.currentTimeMillis() - start else 0L
            return fail(stages, name, ms, "⛔ فشل في مرحلة $name. السبب: $why", t0)
        } finally {
            try { eng.stop() } catch (_: Throwable) {}
        }
    }
}
