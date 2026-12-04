package PKG

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ServiceInfo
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
        @Volatile var running = false
        @Volatile var lastError: String? = null
    }

    private var tun: ParcelFileDescriptor? = null
    private var core: CoreController? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> { stopAll(); return START_NOT_STICKY }
            ACTION_START -> {
                startFg()
                val link = intent.getStringExtra(EXTRA_LINK) ?: run { stopAll(); return START_NOT_STICKY }
                Thread { start(link) }.start()
            }
        }
        return START_NOT_STICKY
    }

    private fun start(link: String) {
        try {
            lastError = null
            val config = LinkParser.toXrayConfig(link)
            Seq.setContext(applicationContext)
            Libv2ray.initCoreEnv(filesDir.absolutePath, "shadow-key")                       // [AAR]
            core = Libv2ray.newCoreController(object : CoreCallbackHandler {                // [AAR]
                override fun startup(): Long = 0
                override fun shutdown(): Long = 0
                override fun onEmitStatus(l: Long, s: String?): Long { Log.d("Xray", "$l $s"); return 0 }
            })
            core!!.startLoop(config, 0)                                                         // [AAR] (بعض النسخ: startLoop(config, 0))
            Thread.sleep(600)

            val b = Builder().setSession("Shadow Terminal Plus").setMtu(1500)
                .addAddress("198.18.0.1", 32).addRoute("0.0.0.0", 0)
                .addDnsServer("1.1.1.1").addDnsServer("8.8.8.8")
            // يمنع حلقة: كل ترافيك التطبيق نفسه (ومنه Xray) بره النفق
            b.addDisallowedApplication(packageName)
            tun = b.establish() ?: throw IllegalStateException("فشل إنشاء النفق (الإذن؟)")

            val cfg = File(filesDir, "tun.yml")
            cfg.writeText("""
                tunnel:
                  mtu: 1500
                  ipv4: 198.18.0.1
                socks5:
                  port: ${LinkParser.SOCKS_PORT}
                  address: 127.0.0.1
                  udp: 'udp'
            """.trimIndent())
            TProxyService.TProxyStartService(cfg.absolutePath, tun!!.fd)
            running = true
        } catch (e: Throwable) {
            Log.e("ShadowVpn", "start failed", e)
            lastError = e.message ?: e.toString()
            stopAll()
        }
    }

    private fun stopAll() {
        running = false
        try { TProxyService.TProxyStopService() } catch (_: Throwable) {}
        try { core?.stopLoop() } catch (_: Throwable) {}
        core = null
        try { tun?.close() } catch (_: Throwable) {}
        tun = null
        stopForeground(true)
        stopSelf()
    }

    override fun onRevoke() { stopAll() }
    override fun onDestroy() { stopAll(); super.onDestroy() }

    private fun startFg() {
        val ch = "shadow_vpn"
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) nm.createNotificationChannel(NotificationChannel(ch, "VPN", NotificationManager.IMPORTANCE_LOW))
        val pi = PendingIntent.getActivity(this, 0, packageManager.getLaunchIntentForPackage(packageName),
            PendingIntent.FLAG_IMMUTABLE)
        val n = Notification.Builder(this, ch).setContentTitle("Shadow Terminal Plus")
            .setContentText("متصل").setSmallIcon(android.R.drawable.ic_lock_lock).setContentIntent(pi).build()
        if (Build.VERSION.SDK_INT >= 34) startForeground(1, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        else startForeground(1, n)
    }
}
