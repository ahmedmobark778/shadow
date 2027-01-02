package PKG

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder

/**
 * خدمة أمامية رفيعة بتخلّي سكريبت بايثون اللي شغال ما يتقتلش لما المستخدم يطلع من التطبيق.
 * من غيرها أندرويد بيقدر يقتل العملية في الخلفية والسكريبت يقف من غير ما حد يوقفه —
 * وده اللي اتقال صريح: «مش أول ما أطلع من التطبيق يفضل شغال، إلا لما أنا أوقفه بنفسي».
 */
class PyKeepAlive : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // مفيش سكريبت شغال = الخدمة تقفل نفسها. وSTART_NOT_STICKY عشان أندرويد ما
        // يرجّعهاش لوحدها بعد ما تقتل العملية: كان بيرجّع الإشعار و«سكريبت شغال»
        // بيتكتب ومفيش سكريبت أصلاً.
        if (PyBridge.activeCount() <= 0) {
            stopSelf()
            return START_NOT_STICKY
        }
        startFg()
        return START_NOT_STICKY
    }

    private fun startFg() {
        val ch = "shadow_py"
        if (Build.VERSION.SDK_INT >= 26) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (nm.getNotificationChannel(ch) == null) {
                nm.createNotificationChannel(NotificationChannel(ch, "سكريبت بايثون", NotificationManager.IMPORTANCE_LOW))
            }
        }
        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, ch) else @Suppress("DEPRECATION") Notification.Builder(this)
        val n = b.setContentTitle("سكريبت بايثون شغال")
            .setContentText("بيفضل شغال لحد ما توقفه من التطبيق")
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setOngoing(true)
            .build()
        startForeground(0x5A0D, n)
    }

    companion object {
        fun on(ctx: Context) {
            try { ctx.startForegroundService(Intent(ctx, PyKeepAlive::class.java)) } catch (_: Throwable) {
                try { ctx.startService(Intent(ctx, PyKeepAlive::class.java)) } catch (_: Throwable) {}
            }
        }
        fun off(ctx: Context) {
            try { ctx.stopService(Intent(ctx, PyKeepAlive::class.java)) } catch (_: Throwable) {}
        }
    }
}
