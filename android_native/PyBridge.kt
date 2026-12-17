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

    fun start(ctx: Context, name: String, code: String, req: String): String =
        mod(ctx).callAttr("start", name, code, req).toString()

    fun poll(ctx: Context, id: String, since: Int): String =
        mod(ctx).callAttr("poll", id, since).toString()

    fun send(ctx: Context, id: String, text: String): Boolean =
        mod(ctx).callAttr("send", id, text).toBoolean()

    fun stop(ctx: Context, id: String): Boolean =
        mod(ctx).callAttr("stop", id).toBoolean()
}

