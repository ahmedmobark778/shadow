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

// ---------- بوابة الاشتراك في القنوات ----------
const TG_CHANNEL = String(process.env.TG_CHANNEL_USERNAME || 'SE_EH0').replace(/^@/, '');
const WA_URL = String(process.env.WA_CHANNEL_URL || 'https://whatsapp.com/channel/0029Vb7Tdre8qJ01I3DioT01');
const SUBSCRIBED = new Set(['creator', 'administrator', 'member']);
let gateWarned = '';
// بيرجّع { ok, status, is_member, error } للفحص، ومن غير ما يقرر حاجة
async function gateProbe(userId) {
  if (!T || T.startsWith('put_') || T === 'change_me') return { ok: false, error: 'no_bot_token' };
  try {
    let chat = null;
    try { const c = await api('getChat', { chat_id: '@' + TG_CHANNEL }); chat = c && c.ok ? { title: c.result.title || c.result.username, type: c.result.type } : { error: (c && c.description) || 'unknown' }; } catch (e) { chat = { error: e.message }; }
    const r = await api('getChatMember', { chat_id: '@' + TG_CHANNEL, user_id: Number(userId) });
    if (r && r.ok) return { ok: true, status: r.result && r.result.status, is_member: !!(r.result && r.result.is_member), chat };
    return { ok: false, error: (r && r.description) || 'unknown', chat };
  } catch (e) { return { ok: false, error: e.message }; }
}
// مشترك ولا لأ. لو الفحص نفسه فشل (البوت مش أدمن في القناة مثلاً) بنسمح بالدخول
// ونكتب السبب مرة واحدة، عشان منقفلش الدخول على كل الناس بسبب إعداد ناقص.
async function isSubscribed(userId) {
  const r = await gateProbe(userId);
  if (!r.ok) {
    const why = String(r.error || 'unknown');
    if (why !== gateWarned) { gateWarned = why; console.log('[gate] الفحص فشل، هسمح بالدخول:', why); }
    return true;
  }
  return SUBSCRIBED.has(r.status) || (r.status === 'restricted' && r.is_member === true);
}
const gateText = () => `قبل ما نكمل التحقق، اشترك في القناتين:\n\n📣 تليجرام: https://t.me/${TG_CHANNEL}\n💬 واتساب: ${WA_URL}\n\nبعد ما تشترك في الاتنين، دوس "تحققت ✅".`;
const gateKeyboard = (code) => ({ inline_keyboard: [
  [{ text: 'اشترك في قناة تليجرام 📣', url: 'https://t.me/' + TG_CHANNEL }],
  [{ text: 'قناة واتساب 💬', url: WA_URL }],
  [{ text: 'تحققت ✅', callback_data: 'chk:' + code }],
] });
async function askQuestion(chatId, code, p, persist, messageId) {
  const a = 1 + Math.floor(Math.random() * 9), b = 1 + Math.floor(Math.random() * 9);
  p.answer = a + b; persist();
  const opts = new Set([a + b]); while (opts.size < 4) opts.add(2 + Math.floor(Math.random() * 17));
  const kb = [...opts].sort(() => Math.random() - 0.5).map(v => ({ text: String(v), callback_data: `a:${code}:${v}` }));
  const text = `تحقق إنك شخص حقيقي 👤\nكام ${a} + ${b} ؟`;
  if (messageId) return api('editMessageText', { chat_id: chatId, message_id: messageId, text, reply_markup: { inline_keyboard: [kb] } });
  return api('sendMessage', { chat_id: chatId, text, reply_markup: { inline_keyboard: [kb] } });
}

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
  const handle = (u) => handleUpdate(u, pending, persist);
  const _unusedHandle = async (u) => {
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
      persist(); console.log('[bot] تم التحقق للـ ID', p.tgId);
      await api('answerCallbackQuery', { callback_query_id: cq.id, text: 'تم ✅' });
      await api('editMessageText', { chat_id: cq.message.chat.id, message_id: cq.message.message_id, text: '✅ تم التحقق، ارجع للتطبيق.', reply_markup: PUB ? { inline_keyboard: [[{ text: 'رجوع للتطبيق', url: PUB + '/return' }]] } : undefined });
    }
  };
  console.log('[bot] شغال'); loop();
}
// ---------- وضع الـ webhook (Vercel وأي استضافة serverless) ----------
// نفس منطق handle بالظبط، بس بره startBot عشان يتنادى من راوت HTTP.
async function handleUpdate(u, pending, persist = () => {}) {
  if (!u || typeof u !== 'object') return;
  if (u.message && u.message.text && u.message.text.startsWith('/start')) {
    const code = u.message.text.split(' ')[1];
    const p = pending[code];
    const uid = u.message.from && u.message.from.id;
    console.log('[bot] /start من', uid, p ? '(كود صحيح)' : '(كود غير صالح أو منتهي)');
    if (!p || p.exp < Date.now()) return api('sendMessage', { chat_id: u.message.chat.id, text: 'الكود منتهي. افتح التطبيق وابدأ من جديد.' });
    if (!(await isSubscribed(uid))) {
      console.log('[gate] مش مشترك، بعتله بوابة الاشتراك:', uid);
      const gr = await api('sendMessage', { chat_id: u.message.chat.id, text: gateText(), reply_markup: gateKeyboard(code) });
      console.log('[gate] نتيجة إرسال البوابة:', gr && (gr.ok ? 'ok' : gr.description));
      return gr;
    }
    return askQuestion(u.message.chat.id, code, p, persist);
  }
  const cq = u.callback_query;
  if (cq && cq.data && cq.data.startsWith('chk:')) {
    const code = cq.data.split(':')[1];
    const p = pending[code];
    if (!p || p.exp < Date.now()) return api('answerCallbackQuery', { callback_query_id: cq.id, text: 'الكود منتهي، افتح التطبيق وابدأ من جديد', show_alert: true });
    if (!(await isSubscribed(cq.from && cq.from.id))) {
      console.log('[gate] دوس تحققت ولسه مش مشترك:', cq.from && cq.from.id);
      return api('answerCallbackQuery', { callback_query_id: cq.id, text: 'لسه مش لاقي اشتراكك في قناة تليجرام 📣 اشترك فيها وبعدين دوس "تحققت ✅"', show_alert: true });
    }
    console.log('[gate] الاشتراك تمام، هكمّل التحقق:', cq.from && cq.from.id);
    await api('answerCallbackQuery', { callback_query_id: cq.id, text: 'تمام ✅' });
    return askQuestion(cq.message.chat.id, code, p, persist, cq.message.message_id);
  }
  if (cq && cq.data && cq.data.startsWith('a:')) {
    const parts = cq.data.split(':');
    const code = parts[1], val = parts[2];
    const p = pending[code];
    if (!p || p.exp < Date.now()) return api('answerCallbackQuery', { callback_query_id: cq.id, text: 'منتهي' });
    if (Number(val) !== p.answer) return api('answerCallbackQuery', { callback_query_id: cq.id, text: 'إجابة غلط ❌', show_alert: true });
    p.verified = true; p.tgId = String(cq.from.id); p.name = cq.from.first_name || cq.from.username || 'user';
    persist(); console.log('[bot] تم التحقق للـ ID', p.tgId);
    await api('answerCallbackQuery', { callback_query_id: cq.id, text: 'تم ✅' });
    await api('editMessageText', { chat_id: cq.message.chat.id, message_id: cq.message.message_id, text: '✅ تم التحقق، ارجع للتطبيق.', reply_markup: PUB ? { inline_keyboard: [[{ text: 'رجوع للتطبيق', url: PUB + '/return' }]] } : undefined });
  }
}

// بيجيب اسم البوت من getMe من غير ما يلمس الـ webhook (محتاجينه للينك t.me)
async function fetchBotUsername() {
  if (!T || T.startsWith('put_') || T === 'change_me') return '';
  if (USERNAME) return USERNAME;
  try {
    const me = await api('getMe', {});
    if (me.ok) { USERNAME = me.result.username; process.env.TELEGRAM_BOT_USERNAME = USERNAME; }
  } catch (e) { console.log('[bot] getMe فشل:', e.message); }
  return USERNAME;
}

// بيربط البوت على راوت الـ webhook، وبياخد اسم البوت من getMe عشان لينك t.me يبقى كامل.
async function useWebhook(publicUrl) {
  if (!T || T.startsWith('put_') || T === 'change_me') return console.log('[bot] TELEGRAM_BOT_TOKEN مش متحط، الـ webhook متوقف');
  const base = String(publicUrl || PUB || '').replace(/\/+$/, '');
  if (!base) return console.log('[bot] مفيش عنوان عام للـ webhook');
  try {
    const me = await api('getMe', {});
    if (me.ok) { USERNAME = me.result.username; process.env.TELEGRAM_BOT_USERNAME = USERNAME; console.log('[bot] @' + USERNAME); }
  } catch (e) { console.log('[bot] getMe فشل:', e.message); }
  const url = base + '/api/telegram/webhook';
  try {
    await api('deleteWebhook', { drop_pending_updates: false });
    const body = { url, allowed_updates: ['message', 'callback_query'], max_connections: 1 };
    const sec = String(process.env.TELEGRAM_WEBHOOK_SECRET || '');
    if (sec) body.secret_token = sec;
    const r = await api('setWebhook', body);
    console.log('[bot] webhook:', r.ok ? url : (r.description || 'failed'));
  } catch (e) { console.log('[bot] setWebhook فشل:', e.message); }
}

module.exports = { startBot, botUsername, handleUpdate, useWebhook, fetchBotUsername, gateProbe, TG_CHANNEL };
