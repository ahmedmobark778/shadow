// إرسال كود تحقق SMS. بيشتغل مع Twilio أو أي بوابة عندها رابط HTTP.
// لو مفيش إعدادات، بيرجّع false والتسجيل بيفتح من غير تحقق.
const PROVIDER = (process.env.SMS_PROVIDER || '').trim().toLowerCase();
const TW_SID = (process.env.TWILIO_SID || '').trim();
const TW_TOKEN = (process.env.TWILIO_TOKEN || '').trim();
const TW_FROM = (process.env.TWILIO_FROM || '').trim();
const URL_TPL = (process.env.SMS_URL || '').trim();
const URL_TOKEN = (process.env.SMS_TOKEN || '').trim();

const enabled = () => {
  if (PROVIDER === 'twilio') return !!(TW_SID && TW_TOKEN && TW_FROM);
  if (URL_TPL) return true;
  return false;
};

// 01xxxxxxxxx → +201xxxxxxxxx (مصر)، وأي رقم دولي بيتساب زي ما هو
function normalize(phone) {
  let p = String(phone || '').replace(/[^\d+]/g, '');
  if (p.startsWith('00')) p = '+' + p.slice(2);
  if (!p.startsWith('+')) {
    if (p.startsWith('0') && p.length === 11) p = '+20' + p.slice(1);
    else if (p.length === 10) p = '+20' + p;
    else p = '+' + p;
  }
  return p;
}

async function send(to, text) {
  if (!enabled()) throw new Error('sms_not_configured');
  const phone = normalize(to);
  if (PROVIDER === 'twilio') {
    const body = new URLSearchParams({ To: phone, From: TW_FROM, Body: text });
    const r = await fetch(`https://api.twilio.com/2010-04-01/Accounts/${TW_SID}/Messages.json`, {
      method: 'POST',
      headers: {
        Authorization: 'Basic ' + Buffer.from(`${TW_SID}:${TW_TOKEN}`).toString('base64'),
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      body,
    });
    if (!r.ok) throw new Error('twilio_' + r.status + ':' + (await r.text()).slice(0, 200));
    return true;
  }
  const url = URL_TPL
    .replace('{to}', encodeURIComponent(phone))
    .replace('{text}', encodeURIComponent(text))
    .replace('{token}', encodeURIComponent(URL_TOKEN));
  const r = await fetch(url);
  if (!r.ok) throw new Error('sms_gateway_' + r.status);
  return true;
}

module.exports = { enabled, send, normalize };
