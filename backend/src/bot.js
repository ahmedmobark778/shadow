// بوت تليجرام (long polling بدون مكتبات). Node 18+
const T = process.env.TELEGRAM_BOT_TOKEN;
// اسم البوت بيتعرف من getMe بعد الإقلاع. قبل كده لينك t.me بيفضل ناقص، فبنرجّعه فاضي والسيرفر يستنى.
let USERNAME = (process.env.TELEGRAM_BOT_USERNAME || '').trim();
const botUsername = () => USERNAME;
const PUB = (process.env.PUBLIC_URL || process.env.RENDER_EXTERNAL_URL || '').replace(/\/+$/, '');
const api = (m, b) => fetch(`https://api.telegram.org/bot${T}/${m}`, {
  method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(b),
  signal: AbortSignal.timeout(45000) })   // من غير مهلة الطلب ممكن يعلّق الـ loop للأبد
  .then(r => r.json());

function startBot(pending, persist = () => {}) {
  if (!T || T.startsWith('put_') || T === 'change_me') return console.log('[bot] TELEGRAM_BOT_TOKEN مش متحط، البوت متوقف');
  let offset = 0, lastErr = '';
  api('getMe', {}).then(r => {
    if (r.ok) { USERNAME = r.result.username; process.env.TELEGRAM_BOT_USERNAME = USERNAME; console.log('[bot] @' + USERNAME); }
    else console.log('[bot] التوكن غلط:', r.description);
  }).catch(e => console.log('[bot] مقدرتش أجيب بيانات البوت:', e.message));
  const loop = async () => {
    try {
      const r = await api('getUpdates', { offset, timeout: 30, allowed_updates: ['message', 'callback_query'] });
      if (!r.ok) {
        const m = r.error_code === 409 ? 'في نسخة تانية من السيرفر شغالة بنفس التوكن (Render أو Termux تاني). أوقف واحدة.' : (r.description || 'unknown');
        if (m !== lastErr) { lastErr = m; console.log('[bot] خطأ:', m); }
        await new Promise(x => setTimeout(x, 4000));
      } else {
        lastErr = '';
        for (const u of r.result || []) { offset = u.update_id + 1; await handle(u); }
      }
    } catch (e) {
      if (String(e.message) !== lastErr) { lastErr = String(e.message); console.log('[bot] مشكلة اتصال بتليجرام:', e.message); }
      await new Promise(x => setTimeout(x, 3000));
    }
    setImmediate(loop);
  };
  const handle = async (u) => {
    if (u.message?.text?.startsWith('/start')) {
      const code = u.message.text.split(' ')[1];
      const p = pending[code];
      console.log('[bot] /start من', u.message.from.id, p ? '(كود صحيح)' : '(كود غير صالح أو منتهي)');
      if (!p || p.exp < Date.now()) return api('sendMessage', { chat_id: u.message.chat.id, text: 'الكود منتهي. افتح التطبيق وابدأ من جديد.' });
      const a = 1 + Math.floor(Math.random() * 9), b = 1 + Math.floor(Math.random() * 9);
      p.answer = a + b; persist();
      const opts = new Set([a + b]); while (opts.size < 4) opts.add(2 + Math.floor(Math.random() * 17));
      const kb = [...opts].sort(() => Math.random() - 0.5).map(v => ({ text: String(v), callback_data: `a:${code}:${v}` }));
      return api('sendMessage', { chat_id: u.message.chat.id, text: `تحقق إنك شخص حقيقي 👤\nكام ${a} + ${b} ؟`, reply_markup: { inline_keyboard: [kb] } });
    }
    const cq = u.callback_query;
    if (cq?.data?.startsWith('a:')) {
      const [, code, val] = cq.data.split(':');
      const p = pending[code];
      if (!p || p.exp < Date.now()) return api('answerCallbackQuery', { callback_query_id: cq.id, text: 'منتهي' });
      if (Number(val) !== p.answer) return api('answerCallbackQuery', { callback_query_id: cq.id, text: 'إجابة غلط ❌', show_alert: true });
      p.verified = true; p.tgId = String(cq.from.id); p.name = cq.from.first_name || cq.from.username || 'user';
      // كود الدخول: بيتبعت هنا في الشات بس، فمحدش يقدر يكمّل دخول بحسابك من غير ما يشوف الشات
      p.confirm = String(Math.floor(100000 + Math.random() * 900000));
      persist(); console.log('[bot] تم التحقق للـ ID', p.tgId);
      await api('answerCallbackQuery', { callback_query_id: cq.id, text: 'تم ✅' });
      await api('editMessageText', { chat_id: cq.message.chat.id, message_id: cq.message.message_id, text: '✅ تم التحقق.\n\nكود الدخول: ' + p.confirm + '\n\nاكتبه في التطبيق عشان تكمّل.', reply_markup: PUB ? { inline_keyboard: [[{ text: 'رجوع للتطبيق', url: PUB + '/return' }]] } : undefined });
    }
  };
  console.log('[bot] شغال'); loop();
}
module.exports = { startBot, botUsername };
