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
    private var ssh: SshEngine? = null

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
            val isSsh = link.startsWith("ssh://")
            if (isSsh) {
                ssh = SshEngine(link).also { it.start() }
            } else {
                val config = LinkParser.toXrayConfig(link)
                Seq.setContext(applicationContext)
                Libv2ray.initCoreEnv(filesDir.absolutePath, "shadow-key")                       // [AAR]
                core = Libv2ray.newCoreController(object : CoreCallbackHandler {                // [AAR]
                    override fun startup(): Long = 0
                    override fun shutdown(): Long = 0
                    override fun onEmitStatus(l: Long, s: String?): Long { Log.d("Xray", "$l $s"); return 0 }
                })
                core!!.startLoop(config, 0)                                                      // [AAR]
                Thread.sleep(600)
            }

            // SSH ما بيدعمش UDP، فالـ DNS بيتحوّل لأسماء عن طريق mapdns في hev
            val dns = if (isSsh) "198.18.0.2" else "1.1.1.1"
            val b = Builder().setSession("Shadow Terminal Plus").setMtu(1500)
                .addAddress("198.18.0.1", 32).addRoute("0.0.0.0", 0)
                .addDnsServer(dns)
            if (!isSsh) b.addDnsServer("8.8.8.8")
            // يمنع حلقة: كل ترافيك التطبيق نفسه (ومنه Xray / SSH) بره النفق
            b.addDisallowedApplication(packageName)
            tun = b.establish() ?: throw IllegalStateException("فشل إنشاء النفق (الإذن؟)")

            val cfg = File(filesDir, "tun.yml")
            val yml = StringBuilder("tunnel:\n  mtu: 1500\n  ipv4: 198.18.0.1\nsocks5:\n  port: ${LinkParser.SOCKS_PORT}\n  address: 127.0.0.1\n")
            if (isSsh) yml.append("mapdns:\n  address: 198.18.0.2\n  port: 53\n  network: 240.0.0.0\n  netmask: 240.0.0.0\n  cache-size: 10000\n")
            else yml.append("  udp: 'udp'\n")
            cfg.writeText(yml.toString())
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
        try { ssh?.stop() } catch (_: Throwable) {}
        ssh = null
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
