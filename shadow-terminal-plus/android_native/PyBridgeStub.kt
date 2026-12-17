package PKG

import android.content.Context

// نسخة بديلة لما البناء يتم من غير بايثون مدمج (Chaquopy مش متوافق)
object PyBridge {
    const val available = false
    fun start(ctx: Context, name: String, code: String, req: String): String = throw UnsupportedOperationException("python_unavailable")
    fun poll(ctx: Context, id: String, since: Int): String = throw UnsupportedOperationException("python_unavailable")
    fun send(ctx: Context, id: String, text: String): Boolean = false
    fun stop(ctx: Context, id: String): Boolean = false
}

