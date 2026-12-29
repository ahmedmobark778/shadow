package PKG

import android.content.Context
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform

// جسر بين Flutter ومحرك بايثون المدمج (shadow_runner.py)
object PyBridge {
    const val available = true

    private fun mod(ctx: Context): com.chaquo.python.PyObject {
        if (!Python.isStarted()) Python.start(AndroidPlatform(ctx.applicationContext))
        val m = Python.getInstance().getModule("shadow_runner")
        m.callAttr("init", ctx.filesDir.absolutePath)
        return m
    }

    // عدد السكريبتات الشغالة: أول واحد بيفتح الخدمة الأمامية، وآخر واحد بيقفلها
    @Volatile private var active = 0
    // اللي خلص خلاص: بيمنع العدّ التنازلي مرتين (مرة من poll ومرة من stop)
    private val done = java.util.Collections.synchronizedSet(HashSet<String>())

    fun activeCount(): Int = active

    @Synchronized
    fun start(ctx: Context, name: String, code: String, req: String): String {
        val id = mod(ctx).callAttr("start", name, code, req).toString()
        done.remove(id)
        active++
        PyKeepAlive.on(ctx)
        return id
    }

    fun poll(ctx: Context, id: String, since: Int): String {
        val r = mod(ctx).callAttr("poll", id, since).toString()
        // السكريبت اللي بيخلص لوحده لازم ينزل من العدّاد. قبل كده العدّاد كان بينقص
        // في `stop` بس، فسكريبت خلص بنفسه كان يسيب الخدمة الأمامية وإشعار «سكريبت
        // شغال» شغالين للأبد ومفيش سكريبت أصلاً.
        if (r.contains("\"done\":true") || r.contains("\"done\": true")) release(ctx, id)
        return r
    }

    fun send(ctx: Context, id: String, text: String): Boolean =
        mod(ctx).callAttr("send", id, text).toBoolean()

    @Synchronized
    fun stop(ctx: Context, id: String): Boolean {
        val ok = mod(ctx).callAttr("stop", id).toBoolean()
        release(ctx, id)
        return ok
    }

    @Synchronized
    private fun release(ctx: Context, id: String) {
        if (!done.add(id)) return   // اتحسب قبل كده
        active = if (active > 0) active - 1 else 0
        if (active == 0) PyKeepAlive.off(ctx)
    }
}
