package PKG

import java.util.concurrent.atomic.AtomicBoolean

/**
 * مالك دورة حياة النفق: حالة واحدة واضحة، ومكان واحد لقرار «نعيد الاتصال إمتى».
 *
 * ليه ده بدل اللي كان: قبل كده إعادة الاتصال كانت متفرقة على forceReconnect،
 * probeFails، avoidPlan، rounds، drops، وconnectedAt جوه ShadowVpnService،
 * وقرار تاني في Dart. النتيجة إن نفق سليم كان بيتقفل من فحص، ونفق ميت كان بيفضل
 * شكله متصل، ومحاولة واحدة على سيرفر ميت كانت تاكل ٩٠ ثانية.
 *
 * القواعد:
 *  1. حالة واحدة: IDLE / CONNECTING / UP / RECOVERING / DOWN.
 *  2. الفحص مش بيبدأ غير بعد سكوت حقيقي، وميزانيته أكبر من زمن فتح القناة المقاس،
 *     ومحتاج عدد فشل ورا بعض قبل ما نقرر إن النفق مات.
 *  3. فقدان الشبكة بيعمل استرجاع فوري، مش استنّاء.
 *  4. كل انقطاع بيسجّل سبب واحد مفهوم.
 *  5. مفيش نهاية من غير نص: إما UP أو DOWN + سبب.
 *
 * الكلاس ما بيعرفش حاجة عن SSH ولا WireGuard ولا VpnService: بياخد دوال
 * (اتصال، فحص، قفل، سكوت) وبيشتغل. عشان كده الاتنين بيستخدموه بنفس المنطق.
 */
class TunnelSupervisor(
    /** نص المرحلة اللي بيتعرض للمستخدم. */
    private val onStage: (String) -> Unit,
    /** سبب الانقطاع، بيتسجّل في السجل وفي شاشة التشخيص. */
    private val onDrop: (String) -> Unit,
    /** تغيّر الحالة. */
    private val onState: (State) -> Unit,
    /** فيه شبكة حقيقية دلوقتي؟ (مش نفق الـ VPN نفسه) */
    private val hasNetwork: () -> Boolean,
    /** محاولة اتصال واحدة كاملة بالخطة المرتبة. true = النفق قام. */
    private val connectOnce: () -> Boolean,
    /** فحص حياة حقيقي بميزانية بالملي. true = النفق بيرد. */
    private val healthCheck: (Long) -> Boolean,
    /** قفل المحرك الحالي قبل أي محاولة جديدة. */
    private val teardown: () -> Unit,
    /** كام مللي من آخر حركة حقيقية على النفق. */
    private val idleMs: () -> Long,
    /** بيتنادى كل لفتين (تحديث التشخيص مثلًا). */
    private val onTick: () -> Unit = {},
    /** ملخص تشخيصي قصير يتضاف لسبب الانقطاع (اختياري). */
    private val reasonText: () -> String = { "" },
    /** سكوت قبل ما نبدأ نسأل «إنت عايش؟» */
    private val silenceMs: Long = DEFAULT_SILENCE_MS,
    /** ميزانية فحص الحياة: لازم تكون أكبر من زمن فتح القناة على أسوأ سيرفر. */
    private val probeBudgetMs: Long = DEFAULT_PROBE_BUDGET_MS,
    /** فشل فحص ورا بعض قبل ما نقرر إن النفق مات. */
    private val failLimit: Int = DEFAULT_FAIL_LIMIT,
    /** قراءات «مفيش شبكة» ورا بعض قبل ما نعتبر الشبكة راحت فعلًا. */
    private val netFailLimit: Int = DEFAULT_NET_FAIL_LIMIT,
    /** أقصى محاولات استرجاع ورا بعض قبل ما نعلن DOWN. */
    private val maxRecovery: Int = DEFAULT_MAX_RECOVERY,
    /** المحرك لسه عايش؟ لو الجلسة نفسها اتقفلت بنقولها فورًا بدل ما نستنى السكوت. */
    private val isAlive: () -> Boolean = { false }   // فاشل-مقفول: من غير فحص حقيقي منعتبرهاش عايشة
) {

    enum class State { IDLE, CONNECTING, UP, RECOVERING, DOWN, STOPPING }

    companion object {
        const val DEFAULT_SILENCE_MS = 180_000L
        const val DEFAULT_PROBE_BUDGET_MS = 25_000L
        const val DEFAULT_FAIL_LIMIT = 6
        const val DEFAULT_MAX_RECOVERY = 8
        // قراءة واحدة «مفيش شبكة» مش دليل: أندرويد بيعمل false لحظة أثناء تبديل
        // واي فاي/داتا أو فحص إنترنت مؤقت. ٣ قراءات (كل لفتين ثانية) = ~٦ ثواني
        // قبل ما نقرر إن الشبكة راحت — بدل ما نقطع نفق سليم على رفّة واحدة.
        const val DEFAULT_NET_FAIL_LIMIT = 3
    }

    @Volatile var state: State = State.IDLE
        private set

    @Volatile var drops: Int = 0
        private set

    @Volatile var lastDrop: String = ""
        private set

    private val alive = AtomicBoolean(false)
    private var worker: Thread? = null

    /** بيتنادى بعد ما أول اتصال ينجح: من هنا المراقبة بتبدأ. */
    fun attach() {
        if (alive.getAndSet(true)) return
        setState(State.UP)
        worker = Thread {
            var recoveries = 0
            var fails = 0
            var netFails = 0
            var backoff = 2_000L
            while (alive.get()) {
                try { Thread.sleep(2_000) } catch (_: InterruptedException) { break }
                if (!alive.get()) break
                try { onTick() } catch (_: Throwable) {}

                if (state == State.RECOVERING) {
                    if (!hasNetwork()) { onStage("مفيش شبكة — بستنى رجوعها..."); continue }
                    if (recoveries > maxRecovery) {
                        note("مش قادر أرجع الاتصال بعد $maxRecovery محاولات")
                        onStage("انقطع الاتصال — مش قادر أرجع. اضغط Connect تاني.")
                        setState(State.DOWN)
                        alive.set(false)
                        break
                    }
                    onStage("انقطع النفق — بحاول أرجع ($recoveries)...")
                    val ok = try { connectOnce() } catch (_: Throwable) { false }
                    if (ok) {
                        setState(State.UP)
                        onStage("متصل")
                        recoveries = 0; fails = 0; backoff = 2_000L
                    } else {
                        recoveries++
                        try { Thread.sleep(backoff) } catch (_: InterruptedException) { break }
                        backoff = minOf(backoff * 2, 30_000L)
                    }
                    continue
                }

                // النفق شغال: الشبكة، وبعدها السكوت، وبعدها فحص حقيقي
                if (!hasNetwork()) {
                    // قراءة واحدة مش كفاية: بنستنى netFailLimit قراءات ورا بعض.
                    if (++netFails < netFailLimit) { onStage("بستنى الشبكة..."); continue }
                    note("الشبكة قطعت — بستنى رجوعها")
                    enterRecovery()
                    recoveries = 1
                    netFails = 0
                    continue
                }
                netFails = 0
                // الجلسة اتقفلت من برّه (السيرفر قفلها أو الشبكة): ده مش «سكوت».
                // لو استنينا مهلة السكوت كان السبب بيضيع والنفق بيبان كأنه معلّق.
                if (!isAlive()) {
                    val why = reasonText()
                    note("جلسة SSH اتقفلت من برّه" + (if (why.isBlank()) "" else " • $why"))
                    enterRecovery(); recoveries = 1; continue
                }
                if (idleMs() < silenceMs) { fails = 0; continue }
                if (healthCheck(probeBudgetMs)) { fails = 0; continue }
                if (++fails < failLimit) continue
                fails = 0
                val why = reasonText()
                note("النفق ساكت ومش بيرد ($failLimit فحوصات فاشلة)" + if (why.isBlank()) "" else " • $why")
                enterRecovery()
                recoveries = 1
            }
            if (state != State.STOPPING && state != State.DOWN) setState(State.IDLE)
        }.apply { isDaemon = true; name = "tunnel-supervisor" }
        worker?.start()
    }

    private fun enterRecovery() {
        setState(State.RECOVERING)
        try { teardown() } catch (_: Throwable) {}
    }

    private fun note(why: String) {
        // نسجّل الفرع اللي قرر القطع — «انقطاع» لوحدها مش بتقول مين قرر ولا ليه.
        JschLog.add("SUP: $why")
        drops++
        lastDrop = "انقطاع #$drops: $why"
        try { onDrop(lastDrop) } catch (_: Throwable) {}
    }

    private fun setState(s: State) {
        state = s
        try { onState(s) } catch (_: Throwable) {}
    }

    /** المستخدم ضغط Connect: بقت «بنتصل»، والمراقبة لسه ما بدأتش. */
    fun connecting() { setState(State.CONNECTING) }

    /** النفق اتقفل بأمر المستخدم. */
    fun stop() {
        alive.set(false)
        setState(State.STOPPING)
        try { worker?.interrupt() } catch (_: Throwable) {}
        worker = null
    }
}
