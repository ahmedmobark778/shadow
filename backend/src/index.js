const _p = require('path'), _fs = require('fs');
// بيدوّر على .env في: مجلد السيرفر (استضافة Pterodactyl/Spaceify) ثم جذر المشروع. ومتغيرات لوحة الاستضافة ليها الأولوية.
for (const f of [_p.join(__dirname, '..', '.env'), _p.join(__dirname, '..', '..', '.env')]) {
  if (_fs.existsSync(f)) { require('dotenv').config({ path: f }); break; }
}
const express = require('express'), cors = require('cors'), jwt = require('jsonwebtoken');
const fs = require('fs'), path = require('path'), crypto = require('crypto');
const { startBot, botUsername } = require('./bot');
const { PORT = 3000, ADMIN_TELEGRAM_IDS = '' } = process.env;
// سر التوقيع: لو مش مضبوط أو ضعيف (dev / change_me) نولّد واحد عشوائي قوي ونحفظه، بدل ما أي حد يقدر يزوّر توكن أدمن
const JWT_SECRET = (() => {
  const v = process.env.JWT_SECRET || '';
  if (v.length >= 24 && !['change_me', 'dev'].includes(v)) return v;
  const f = require('path').join(__dirname, '..', '.jwt_secret');
  try { const x = require('fs').readFileSync(f, 'utf8').trim(); if (x.length >= 32) return x; } catch (_) {}
  const x = require('crypto').randomBytes(48).toString('hex');
  try { require('fs').writeFileSync(f, x, { mode: 0o600 }); } catch (_) {}
  console.log('[security] JWT_SECRET ضعيف/ناقص: اتولّد سر قوي تلقائياً. الأفضل تحط JWT_SECRET طويل في .env');
  return x;
})();
const ADMINS = ADMIN_TELEGRAM_IDS.split(',').map(s => s.trim()).filter(Boolean);

const FILE = path.join(__dirname, '..', 'data.json');
const { UPSTASH_REDIS_REST_URL: UURL, UPSTASH_REDIS_REST_TOKEN: UTOK } = process.env;
const DEFAULT_DB = { users: [], configs: [], hosts: [], servers: [], messages: [], notices: [], scripts: [], settings: { logo: '', chatModerator: '', announcement: '', chatOpen: true }, adminIds: [] };
let db = JSON.parse(JSON.stringify(DEFAULT_DB));
// بنقرا النسخة المحلية الأول دايماً (لو موجودة) كشبكة أمان، وبعدها Upstash بيغطي عليها لو رد
if (fs.existsSync(FILE)) {
  try { db = { ...db, ...JSON.parse(fs.readFileSync(FILE, 'utf8')) }; }
  catch (e) { console.log('[db] data.json تالف، هبدأ بنسخة فاضية وأحتفظ بالقديم:', e.message); try { fs.copyFileSync(FILE, FILE + '.bad'); } catch {} }
}

// تخزين دائم مجاني على Upstash Redis (لو متوفر)، وإلا ملف data.json
const redis = cmd => fetch(UURL, { method: 'POST', headers: { Authorization: 'Bearer ' + UTOK, 'Content-Type': 'application/json' }, body: JSON.stringify(cmd) }).then(r => r.json());
// مفيش كتابة قبل ما نقرا البيانات: لو السيرفر بدأ بذاكرة فاضية كان بيمسح كل حاجة على Upstash
let dbLoaded = false;
const flush = () => {
  if (!dbLoaded) return console.log('[save] مفيش بيانات محمّلة، مش هكتب فوق اللي على السيرفر');
  return UURL
    ? redis(['SET', 'shadow_db', JSON.stringify(db)]).catch(e => console.log('[save] خطأ:', e.message))
    : fs.writeFileSync(FILE, JSON.stringify(db, null, 2));
};
let saveTimer = null;
const save = () => { clearTimeout(saveTimer); saveTimer = setTimeout(flush, 800); };
let retryTimer = null;
function retryRemote() {
  if (retryTimer) return;
  retryTimer = setInterval(async () => {
    try {
      await loadRemote();
      clearInterval(retryTimer); retryTimer = null;
      console.log('[db] اتصلت بقاعدة البيانات، البيانات اتحملت والكتابة رجعت شغالة');
    } catch (_) {}
  }, 30e3);
  try { retryTimer.unref(); } catch (_) {}
}
async function loadRemote() {
  if (!UURL) { dbLoaded = true; return console.log('[db] ملف محلي data.json'); }
  let lastErr;
  for (let i = 0; i < 3; i++) {
    try {
      const r = await redis(['GET', 'shadow_db']);
      if (r.result) db = { ...db, ...JSON.parse(r.result) };
      dbLoaded = true;
      console.log('[db] Upstash Redis ✔ (مستخدمين: ' + db.users.length + ')');
      return;
    } catch (e) {
      lastErr = e;
      console.log('[db] محاولة ' + (i + 1) + '/3 فشلت:', e.message);
      await new Promise(x => setTimeout(x, 1500 * (i + 1)));
    }
  }
  throw new Error(lastErr ? lastErr.message : 'unknown');
}
process.on('SIGTERM', () => { clearTimeout(saveTimer); Promise.resolve(flush()).finally(() => process.exit(0)); });
const uid = () => crypto.randomUUID();
const pending = {};
// تنظيف أكواد الدخول المنتهية أول بأول، مش بس لما حد يبدأ تسجيل دخول جديد
setInterval(() => { const n = Date.now(); for (const k of Object.keys(pending)) if (!pending[k] || !pending[k].exp || pending[k].exp < n) delete pending[k]; }, 60e3).unref();
// الاستضافات اللي على Pterodactyl بتدّي البورت في SERVER_PORT
const LISTEN_PORT = Number(process.env.SERVER_PORT || process.env.PORT || 3000);

const BACKEND_VERSION = '2026-12-16.2';   // بتظهر في الكونسول وفي /api/health عشان تتأكد إن السيرفر اتحدّث
const app = express(); app.disable('x-powered-by'); app.use(cors()); app.use(express.json({ limit: '1mb' }));
// رؤوس أمان + تحديد معدل الطلبات (حماية من التخمين والإغراق)
app.use((req, res, next) => {
  res.setHeader('X-Content-Type-Options', 'nosniff'); res.setHeader('X-Frame-Options', 'DENY');
  res.setHeader('Referrer-Policy', 'no-referrer'); res.setHeader('Cache-Control', 'no-store');
  if (req.secure || req.headers['x-forwarded-proto'] === 'https') res.setHeader('Strict-Transport-Security', 'max-age=31536000');
  next();
});
const _hits = new Map();
// X-Forwarded-For بيبعته العميل نفسه، فأي حد كان بيغيّره ويعدّي الـ rate limit.
// بنستخدمه بس لو إحنا ورا بروكسي بنثق فيه (TRUST_PROXY=1 على Spaceify/Nginx/Cloudflare).
const clientIp = req => {
  if (process.env.TRUST_PROXY === '1') {
    const xf = String(req.headers['x-forwarded-for'] || '').split(',')[0].trim();
    if (xf) return xf;
  }
  return req.socket.remoteAddress || req.ip || 'unknown';
};
const limiter = (max, windowMs) => (req, res, next) => {
  const k = req.path + '|' + clientIp(req), n = Date.now(), e = _hits.get(k);
  if (!e || n > e.t) { _hits.set(k, { t: n + windowMs, c: 1 }); return next(); }
  if (++e.c > max) return res.status(429).json({ error: 'too_many_requests' });
  next();
};
setInterval(() => { const n = Date.now(); for (const [k, v] of _hits) if (n > v.t) _hits.delete(k); }, 60e3).unref();
app.use('/api/auth', limiter(20, 60e3));
app.use('/api', limiter(600, 60e3));
app.get('/', (req, res) => res.send('Shadow Tunnel Plus API OK'));
app.get('/api/health', (req, res) => res.json({ ok: true, v: BACKEND_VERSION, features: ['notices', 'chatLock', 'scripts', 'scriptRun', 'apk', 'appVersion'] }));
// ---------- صفحة تحميل التطبيق + رابط مباشر للـ APK ----------
// الرابط اللي تبعته لأي حد:  <عنوان السيرفر>/get
// المصدر الرسمي بقى: ملف بترفعه من لوحة الأدمن (POST /api/admin/apk) — السيرفر بيقرا منه رقم الإصدار
// الحقيقي (versionCode/versionName) من جوه الـ APK نفسه، ويخزّنه ويخدمه على /download فوراً.
// البديل: السحب من GitHub Releases، بس لو مفيش ملف مرفوع و GH_REPO/GH_TOKEN مضبوطين.
const { Readable } = require('stream');
const { readApkInfo } = require('./apk');
const PUB_DIR = _p.join(__dirname, '..', 'public');
const APK_FILE = _p.join(PUB_DIR, 'shadow-tunnel.apk');
const APK_META = _p.join(PUB_DIR, 'apk.meta.json');
const APP_PACKAGE = process.env.APP_PACKAGE || 'com.shadow.shadow_terminal_plus';
const MAX_APK = 200 * 1024 * 1024;
const readMeta = () => { try { return JSON.parse(_fs.readFileSync(APK_META, 'utf8')) || {}; } catch { return {}; } };
const writeMeta = m => { _fs.mkdirSync(PUB_DIR, { recursive: true }); _fs.writeFileSync(APK_META, JSON.stringify(m)); };

// ---------- جيت هاب: الريلز الحالية + تنزيل مباشر للعميل ----------
// الـ workflow بيمسح الريلز ويعيد إنشاءها مع كل build، فالـ asset id اللي في الكاش
// بيبقى مش موجود والتنزيل يرد 502 لحد ما الكاش يخلص. الكاش دلوقتي مربوط بالـ release
// نفسه (id + updated_at) والـ asset (id + size)، وأي فشل في التنزيل = cache miss
// بنسأل بعده جيت هاب من الأول، مش عطل.
const GH_TTL = 5 * 60e3;
let ghCheck = { at: 0, asset: null, releaseId: 0, releaseUpdated: '', build: 0, status: 0, error: '' }, ghBusy = null;
const ghReset = () => { ghCheck = { at: 0, asset: null, releaseId: 0, releaseUpdated: '', build: 0, status: 0, error: '' }; };
const ghHeaders = (accept = 'application/vnd.github+json') => ({
  Authorization: `Bearer ${process.env.GH_TOKEN}`,
  'User-Agent': 'shadow-tunnel',
  Accept: accept,
});
const ghBuildOf = rel => +((/build\s*(\d+)/i.exec((rel && (rel.name || rel.tag_name)) || '') || [])[1] || 0);
const ghPick = rel => (rel && (rel.assets || []).find(a => /\.apk$/i.test(a.name))) || null;

// بيجيب الريلز الحالية من جيت هاب. بيجرّب التاج "latest" الأول، ولو مش موجود
// (الريلز اتمسح ولسه ما اتعملش، أو بقى draft) بياخد أحدث ريلز فيه APK.
async function ghFetchRelease() {
  const repo = process.env.GH_REPO, tok = process.env.GH_TOKEN;
  if (!repo || !tok) { const e = new Error('GH_REPO/GH_TOKEN مش مضبوطين'); e.status = 0; throw e; }
  const base = `https://api.github.com/repos/${repo}/releases`;
  const r = await fetch(`${base}/tags/latest`, { headers: ghHeaders(), redirect: 'follow' });
  if (r.ok) {
    const rel = await r.json();
    return { releaseId: rel.id, releaseUpdated: rel.updated_at || rel.published_at || '', build: ghBuildOf(rel), asset: ghPick(rel), via: 'tag' };
  }
  const firstStatus = r.status;
  const list = await fetch(`${base}?per_page=10`, { headers: ghHeaders(), redirect: 'follow' });
  if (!list.ok) {
    const lt = await list.text().catch(() => '');
    const e = new Error(`github ${list.status}${lt ? ' ' + lt.slice(0, 120) : ''}`);
    e.status = list.status; e.firstStatus = firstStatus; throw e;
  }
  const rels = await list.json();
  const rel = (rels || []).find(x => ghPick(x));
  if (!rel) { const e = new Error(`github ${firstStatus} · مفيش ريلز فيه APK`); e.status = firstStatus || 404; throw e; }
  return { releaseId: rel.id, releaseUpdated: rel.updated_at || rel.published_at || '', build: ghBuildOf(rel), asset: ghPick(rel), via: 'list' };
}

// بيرجع الـ asset الحالي. force = اسأل جيت هاب من الأول من غير كاش.
async function currentAsset(force) {
  if (!force && ghCheck.asset && Date.now() - ghCheck.at < GH_TTL) return ghCheck.asset;
  try {
    const r = await ghFetchRelease();
    ghCheck = { at: Date.now(), asset: r.asset, releaseId: r.releaseId, releaseUpdated: r.releaseUpdated, build: r.build, status: 200, error: '', via: r.via };
    return r.asset;
  } catch (e) {
    ghCheck = { ...ghCheck, at: Date.now(), status: e.status || 0, error: e.message };
    throw e;
  }
}

async function syncApkFromGithub() {
  const repo = process.env.GH_REPO, tok = process.env.GH_TOKEN;
  if (!repo || !tok) return;
  // ملف مرفوع من لوحة الأدمن ليه الأولوية دايماً، ومفيش حاجة تغلبه
  const cur = readMeta();
  if (cur.source === 'upload' && _fs.existsSync(APK_FILE)) return;
  const a = await currentAsset(false);
  if (!a) throw new Error('no apk in latest release');
  const meta = readMeta();
  // المفتاح بقى (release + asset + size): لو الريلز اتعملها recreate، المفتاح بيتغير وبنحدّث.
  if (meta.source === 'github' && meta.id === a.id && meta.size === a.size && meta.releaseId === ghCheck.releaseId) {
    if ((meta.build || 0) !== (ghCheck.build || 0)) { meta.build = ghCheck.build || 0; writeMeta(meta); }
    return;
  }
  // مش بننزّل الـ APK على ديسك السيرفر: الكونتينر مساحته محدودة والملف ~150 ميجا.
  // بنحفظ بيانات الإصدار بس، والملف بيتبعت للعميل من جيت هاب وقت ما يطلبه.
  try { _fs.mkdirSync(PUB_DIR, { recursive: true }); } catch (e) { console.log('[meta] مجلد عام غير قابل للكتابة:', e.message); }
  writeMeta({ id: a.id, size: a.size, updated: a.updated_at, build: ghCheck.build || 0, releaseId: ghCheck.releaseId, source: 'github' });
}
const ensureApk = () => (ghBusy ||= syncApkFromGithub().finally(() => { ghBusy = null; }));

const apkInfo = () => {
  const m = readMeta();
  let build = +m.build || 0;
  if (!build) { try { build = +JSON.parse(_fs.readFileSync(_p.join(PUB_DIR, 'version.json'), 'utf8')).build || 0; } catch {} }
  let size = 0; try { size = _fs.statSync(APK_FILE).size; } catch {} if (!size) size = +m.size || 0;
  return {
    build, version: m.version || '', size, sha256: m.sha256 || '', package: m.package || '',
    source: m.source || (size ? 'file' : ''), updated: m.at || m.updated || 0,
  };
};
// التطبيق بيسأل هنا: فيه نسخة أحدث؟
app.get('/api/app-version', async (req, res) => {
  try { await ensureApk(); } catch (e) { console.log('[apk]', e.message); }
  const base = apkInfo();
  // اللي بيتخدم فعلاً هو ملف المِرور العام، فالتطبيق لازم يشوف نفس رقمه —
  // لو المِرور اتأخر بناء واحد، التطبيق يقول "آخر إصدار" بدل ما يفضل يطلب تحديث مش موجود.
  const pub = await publicApkMeta(!!req.query.t);
  if (pub.meta) return res.json({ ...base, build: pub.meta.build || base.build, size: pub.meta.size || base.size, updated: pub.meta.updated || base.updated, source: 'github', url: '/download' });
  res.json({ ...base, url: '/download' });
});

// ---------- مِرور التحميل العام على جيت هاب ----------
// الـ APK بيتخدم من ريبو عام فيه الملف بس (من غير أي كود)، و Vercel بيرد 302.
// كده مفيش 150 ميجا بتعدي على السيرفر، وكوتة Fast Origin Transfer ما بتتحركش.
const PUBLIC_REPO = process.env.PUBLIC_APK_REPO || 'ahmedmobark778/shadow-downloads';
const PUBLIC_TAG = process.env.PUBLIC_APK_TAG || 'latest';
const PUBLIC_APK = `https://github.com/${PUBLIC_REPO}/releases/download/${PUBLIC_TAG}/shadow-tunnel.apk`;
let pubCheck = { at: 0, meta: null, missing: false };
async function publicApkMeta(force = false) {
  // ٣٠ ثانية بدل ٥ دقايق: بعد ما ننشر نسخة، التطبيق لازم يشوفها بسرعة.
  // ومع ?t= (اللي التطبيق بيبعته) بنتخطى الكاش خالص، بس بحد أدنى ١٠ ثواني
  // عشان كل فحص ما يبقاش طلب لجيت هاب (٦٠ طلب في الساعة من غير توكن).
  const ttl = force ? 10e3 : 30e3;
  if (Date.now() - pubCheck.at < ttl) return pubCheck;
  try {
    const r = await fetch(`https://api.github.com/repos/${PUBLIC_REPO}/releases/tags/${PUBLIC_TAG}`, {
      headers: { 'User-Agent': 'shadow-tunnel', Accept: 'application/vnd.github+json' }, redirect: 'follow',
    });
    if (r.status === 404) { pubCheck = { at: Date.now(), meta: null, missing: true }; return pubCheck; }
    if (!r.ok) throw new Error('github ' + r.status);
    const rel = await r.json();
    const a = (rel.assets || []).find(x => /\.apk$/i.test(x.name));
    pubCheck = {
      at: Date.now(), missing: !a,
      meta: a ? { build: +((/build\s*(\d+)/i.exec(rel.name || '') || [])[1] || 0), size: a.size, updated: a.updated_at || rel.updated_at || '' } : null,
    };
    return pubCheck;
  } catch (e) {
    // مش عارفين حالة المِرور (شبكة أو rate limit) — بنكمّل بالتحويل، مش بنرجع لسحب الملف من هنا.
    console.log('[apk] مِرور جيت هاب:', e.message);
    pubCheck = { at: Date.now(), meta: null, missing: false };
    return pubCheck;
  }
}

// محاولة تنزيل الـ asset وتمريره للعميل. بترجع {ok:true} لو السطريم بدأ،
// أو {ok:false, status, msg} لو جيت هاب رفض قبل ما نكتب أي حاجة في الرد.
async function ghStreamAsset(asset, url, res) {
  const r = await fetch(url, { headers: ghHeaders('application/octet-stream'), redirect: 'follow' });
  if (!r.ok) {
    const txt = await r.text().catch(() => '');
    return { ok: false, status: r.status, msg: txt.slice(0, 160) };
  }
  res.setHeader('Content-Type', 'application/vnd.android.package-archive');
  res.setHeader('Content-Disposition', 'attachment; filename="Shadow-Tunnel.apk"');
  const len = r.headers.get('content-length') || asset.size;
  if (len) res.setHeader('Content-Length', String(len));
  Readable.fromWeb(r.body).pipe(res);
  return { ok: true };
}

// الاحتياطي: لو المِرور العام مش موجود خالص، بنسحب من الريلز الخاصة وبنمررها للعميل.
async function serveFromPrivateGithub(req, res) {
  const tries = [];
  const seen = { release: null, asset: null };
  const snap = () => {
    seen.release = { id: ghCheck.releaseId, updated: ghCheck.releaseUpdated, build: ghCheck.build, via: ghCheck.via, status: ghCheck.status, error: ghCheck.error };
    seen.asset = ghCheck.asset ? { id: ghCheck.asset.id, size: ghCheck.asset.size, updated: ghCheck.asset.updated_at } : null;
  };
  for (let i = 0; i < 2; i++) {
    let asset;
    try { asset = await currentAsset(i > 0); }
    catch (e) {
      tries.push({ step: 'release', attempt: i + 1, status: e.status || 0, msg: e.message });
      snap(); ghReset();
      continue;
    }
    if (!asset) {
      tries.push({ step: 'release', attempt: i + 1, status: 0, msg: 'no apk asset in release' });
      snap(); ghReset();
      continue;
    }
    for (const url of [asset.url, asset.browser_download_url].filter(Boolean)) {
      let r;
      try { r = await ghStreamAsset(asset, url, res); }
      catch (e) { r = { ok: false, status: 0, msg: e.message }; }
      if (r.ok) return;
      tries.push({ step: 'download', attempt: i + 1, status: r.status, msg: r.msg, assetId: asset.id, size: asset.size, via: /api\.github\.com/.test(url) ? 'api' : 'browser' });
    }
    snap(); ghReset();
  }
  const primary = tries.find(t => t.step === 'download' && t.via === 'api') || tries[tries.length - 1] || {};
  const status = primary.status || ghCheck.status || 0;
  const diag = JSON.stringify({ status, tries, release: seen.release, asset: seen.asset });
  console.log('[apk] تنزيل مباشر فشل:', diag);
  res.status(502).set('X-Apk-Diag', diag.slice(0, 950)).type('text')
    .send(`مقدرتش أجيب الملف من جيت هاب دلوقتي. (github ${status || '?'}${primary.step === 'download' ? ' · asset' : ' · release'})`);
}

const serveApk = async (req, res) => {
  try { await ensureApk(); } catch (e) { console.log('[apk]', e.message); }
  // ملف مرفوع من لوحة الأدمن على السيرفر نفسه ليه الأولوية
  if (_fs.existsSync(APK_FILE)) {
    res.setHeader('Content-Type', 'application/vnd.android.package-archive');
    return res.download(APK_FILE, 'Shadow-Tunnel.apk');
  }
  const pub = await publicApkMeta();
  if (pub.missing) return serveFromPrivateGithub(req, res);
  res.setHeader('Cache-Control', 'no-store');
  return res.redirect(302, PUBLIC_APK);
};
app.get('/download', async (req, res) => serveApk(req, res));
app.get('/get', (req, res) => {
  let size = '', date = '';
  const ai = apkInfo(); const ver = ai.build; const vname = ai.version;
  try { const st = _fs.statSync(APK_FILE); size = (st.size / 1048576).toFixed(0) + ' MB'; date = st.mtime.toISOString().slice(0, 10); } catch {}
  res.type('html').send(`<!doctype html><html lang="ar" dir="rtl"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Shadow Tunnel</title>
<style>
 :root{color-scheme:dark}*{box-sizing:border-box}
 body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#05070d;color:#e8ecf5;font-family:system-ui,-apple-system,"Segoe UI",Tahoma,sans-serif}
 .c{width:min(440px,92vw);padding:28px 22px;border-radius:22px;background:#0d1220;border:1px solid #1b2440;text-align:center;box-shadow:0 0 60px #0a3cff22}
 h1{margin:8px 0 4px;font-size:26px}p{color:#9aa6c4;line-height:1.7;margin:6px 0}
 .b{display:block;margin:22px 0 10px;padding:16px;border-radius:14px;background:#1f6bff;color:#fff;font-weight:700;font-size:18px;text-decoration:none}
 .m{font-size:13px;color:#7d8aa8}ol{text-align:right;color:#b7c2dc;font-size:14px;line-height:1.9;padding-inline-start:20px;margin-top:18px}
</style></head><body><div class="c">
<div style="font-size:54px">🛡️</div><h1>Shadow Tunnel</h1>
<p>نفق SSH و V2Ray وتسريع ألعاب، بيشتغل من غير نت بعد أول تحميل للملفات.</p>
<a class="b" href="/download">⬇️ تحميل التطبيق (APK)</a>
<div class="m">${size ? `${(vname || ver) ? 'الإصدار ' + (vname || ('1.0.' + ver)) + ' • ' : ''}الحجم ${size} • آخر تحديث ${date}` : 'أندرويد 7 أو أحدث'}</div>
<ol><li>نزّل الملف وافتحه.</li><li>لو طلب إذن "مصادر غير معروفة" فعّله لمتصفحك.</li><li>اضغط تثبيت، وبعدها سجّل دخولك بتليجرام مرة واحدة.</li></ol>
</div></body></html>`);
});


// الهوية بالـ Telegram ID بس. الأدمن الأساسي (OWNER) من .env، وباقي الأدمنية من قائمة db.adminIds
const OWNER = String(process.env.OWNER_TELEGRAM_ID || ADMINS[0] || '').trim();
const isOwnerId = tg => !!OWNER && String(tg) === OWNER;
const roleOf = tg => (isOwnerId(tg) || db.adminIds.includes(String(tg))) ? 'admin' : 'user';
const OWNER_USERNAME = String(process.env.OWNER_USERNAME || '').trim().toLowerCase();
const isOwnerUsername = n => !!n && !!OWNER_USERNAME && String(n).toLowerCase() === OWNER_USERNAME;
const refresh = u => {
  u.role = (isOwnerId(u.telegramId) || isOwnerUsername(u.username) || db.adminIds.includes(String(u.telegramId))) ? 'admin' : 'user';
  u.isOwner = isOwnerId(u.telegramId) || isOwnerUsername(u.username);
  return u;
};
function upsertUser(tgId, name) {
  tgId = String(tgId);
  let u = db.users.find(x => x.telegramId === tgId);
  if (!u) { u = { id: uid(), telegramId: tgId, name, banUntil: null, createdAt: Date.now() }; db.users.push(u); }
  if (name) u.name = name;
  refresh(u); u.lastSeen = Date.now(); save(); return u;
}
const isBanned = u => u.banUntil === 'perm' || (u.banUntil && u.banUntil > Date.now());
const sign = u => jwt.sign({ id: u.id, tg: u.telegramId, n: u.name }, JWT_SECRET, { expiresIn: '365d' });

// ---------- Auth ----------
app.post('/api/auth/start', (req, res) => {
  // لو اسم البوت لسه مش معروف اللينك بيطلع https://t.me/?start=... ومش بيفتح حاجة، فبنقولها صريحة
  const botName = botUsername();
  if (!botName) return res.status(503).json({ error: 'bot_not_ready' });
  const code = crypto.randomBytes(8).toString('hex');
  pending[code] = { exp: Date.now() + 10 * 60e3, verified: false };
  save();
  res.json({ code, botLink: `https://t.me/${botName}?start=${code}` });
});
app.get('/api/auth/status/:code', (req, res) => {
  const p = pending[req.params.code];
  if (!p || p.exp < Date.now()) return res.status(410).json({ error: 'expired' });
  if (!p.verified) return res.json({ verified: false });
  const u = upsertUser(p.tgId, p.name); delete pending[req.params.code];
  if (isBanned(u)) return res.status(403).json({ error: 'banned' });
  res.json({ verified: true, token: sign(u), user: u });
});
// صفحة بترجّع المستخدم للتطبيق بعد التحقق من تليجرام
app.get('/return', (req, res) => res.send('<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><body style="background:#000;color:#fff;font-family:sans-serif;text-align:center;padding-top:30vh"><p style="font-size:22px">تم التحقق</p><a style="color:#0a84ff;font-size:18px" href="shadowterminal://done">فتح التطبيق</a><script>location.href="shadowterminal://done"</script></body>'));

// ---------- تسجيل دخول بيوزر وباسورد (للي مش معاه تليجرام) ----------
const pub = u => { const { passHash, salt, ...rest } = u; return rest; };
const normUser = v => String(v || '').trim().toLowerCase();
const userOk = v => /^[a-z0-9._-]{3,24}$/.test(v);
const hashPass = (pass, salt) => crypto.scryptSync(String(pass), salt, 64).toString('hex');
const signupOpen = () => db.settings.signupOpen !== false;

app.get('/api/auth/methods', (req, res) => res.json({
  telegram: !!botUsername(),
  username: true,
  signup: signupOpen(),
  invite: !!String(db.settings.signupCode || '').trim(),
}));

app.post('/api/auth/register', (req, res) => {
  if (!signupOpen()) return res.status(403).json({ error: 'signup_closed' });
  const needCode = String(db.settings.signupCode || '').trim();
  if (needCode && String(req.body.code || '').trim() !== needCode) return res.status(403).json({ error: 'bad_invite' });
  const username = normUser(req.body.username);
  const pass = String(req.body.password || '');
  const name = String(req.body.name || '').trim();
  if (!userOk(username)) return res.status(400).json({ error: 'bad_username' });
  if (pass.length < 6) return res.status(400).json({ error: 'weak_password' });
  if (db.users.find(u => u.username && u.username === username)) return res.status(409).json({ error: 'username_taken' });
  const salt = crypto.randomBytes(16).toString('hex');
  const u = {
    id: uid(), telegramId: null, username, salt, passHash: hashPass(pass, salt),
    name: name || username, banUntil: null, createdAt: Date.now(), verified: true,
  };
  db.users.push(u); refresh(u); u.lastSeen = Date.now(); save();
  res.json({ token: sign(u), user: pub(u) });
});

app.post('/api/auth/login', (req, res) => {
  const username = normUser(req.body.username);
  const pass = String(req.body.password || '');
  const u = db.users.find(x => x.username && x.username === username);
  if (!u || !u.passHash || !u.salt) return res.status(401).json({ error: 'bad_login' });
  const h = hashPass(pass, u.salt);
  const same = h.length === u.passHash.length && crypto.timingSafeEqual(Buffer.from(h, 'hex'), Buffer.from(u.passHash, 'hex'));
  if (!same) return res.status(401).json({ error: 'bad_login' });
  if (isBanned(u)) return res.status(403).json({ error: 'banned', banUntil: u.banUntil });
  refresh(u); u.lastSeen = Date.now(); save();
  res.json({ token: sign(u), user: pub(u) });
});

const auth = (req, res, next) => {
  try {
    const t = (req.headers.authorization || '').replace('Bearer ', '');
    const payload = jwt.verify(t, JWT_SECRET);
    let u = db.users.find(x => x.id === payload.id);
    // السيرفر اتعمله restart والداتا ضاعت؟ التوكن سليم، نرجّع المستخدم من بياناته بدل ما نطلب تحقق تاني
    if (!u && payload.tg) {
      u = { id: payload.id, telegramId: String(payload.tg), name: payload.n || 'user', banUntil: null, createdAt: Date.now() };
      db.users.push(u); save();
    }
    if (!u) return res.status(401).json({ error: 'unauthorized' });
    if (isBanned(u)) return res.status(403).json({ error: 'banned', banUntil: u.banUntil });
    u.lastSeen = Date.now(); req.user = refresh(u); next();
  } catch { res.status(401).json({ error: 'unauthorized' }); }
};
const adminOnly = (req, res, next) => req.user.role === 'admin' ? next() : res.status(403).json({ error: 'admin only' });

// ---------- توليد لينك الكونفج ----------
const PLAIN_PORTS = [80, 8080, 8880, 2052, 2082, 2086, 2095]; // بورتات بدون TLS
// كونفج SSH بيتخزن كلينك واحد: ssh://user:pass@host:port?mode=..&sni=..&payload=..&proxy=host:port
function buildSshLink(c) {
  const q = new URLSearchParams();
  const mode = ['ssl', 'payload', 'ssl_payload', 'direct'].includes(c.mode) ? c.mode : 'ssl';
  q.set('mode', mode);
  // SNI بتاع SSL بس، والـ Payload والبروكسي بتوع Payload بس. كل واحد منهم مش بيتخلط مع التاني.
  if ((mode === 'ssl' || mode === 'ssl_payload') && c.sni) q.set('sni', c.sni);
  if (mode === 'payload' || mode === 'ssl_payload') {
    if (c.payload) q.set('payload', c.payload);
    if (c.proxyHost) q.set('proxy', `${c.proxyHost}:${c.proxyPort || 80}`);
  }
  return `ssh://${encodeURIComponent(c.sshUser || '')}:${encodeURIComponent(c.sshPass || '')}@${c.address}:${Number(c.port) || 22}?${q}#${encodeURIComponent(c.name || 'SSH')}`;
}
function buildLink(c) {
  if (c.rawLink) return c.rawLink;
  if (c.protocol === 'ssh') return buildSshLink(c);
  const port = Number(c.port) || 443;
  const tls = c.security ? c.security === 'tls' : (c.tls === false ? false : !PLAIN_PORTS.includes(port));
  const net = c.network || 'ws', http = c.headerType === 'http' && net === 'tcp';
  const sni = c.sni || c.host || c.address, host = c.host || sni, p = encodeURIComponent(c.path || '/');
  if (c.protocol === 'vmess') {
    const j = { v: '2', ps: c.name, add: c.address, port: String(port), id: c.uuid, aid: '0', net, type: http ? 'http' : 'none', host, path: c.path || '/', tls: tls ? 'tls' : '', sni: tls ? sni : '' };
    return 'vmess://' + Buffer.from(JSON.stringify(j)).toString('base64');
  }
  const q = `type=${net}&security=${tls ? 'tls' : 'none'}${tls ? '&sni=' + encodeURIComponent(sni) : ''}&host=${encodeURIComponent(host)}&path=${p}${http ? '&headerType=http' : ''}`;
  const id = encodeURIComponent(c.uuid);   // الـ id ممكن يكون نص فيه إيموجي أو رموز، فلازم يتشفّر
  if (c.protocol === 'trojan') return `trojan://${id}@${c.address}:${port}?${q}#${encodeURIComponent(c.name)}`;
  return `vless://${id}@${c.address}:${port}?${q}&encryption=none#${encodeURIComponent(c.name)}`;
}

// ---------- مستخدم ----------
app.get('/api/me', auth, (req, res) => res.json({ user: pub(req.user), settings: db.settings }));
app.get('/api/configs', auth, (req, res) => res.json(db.configs.filter(c => c.enabled !== false)));
app.get('/api/servers', auth, (req, res) => res.json(db.servers.filter(s => s.enabled !== false)));
app.get('/api/announcement', auth, (req, res) => res.json(db.settings));
app.get('/api/chat', auth, (req, res) => res.json(db.messages.slice(-100)));
// إشعارات للجميع (الأحدث أولاً)
app.get('/api/notices', auth, (req, res) => res.json((db.notices || []).slice(-50).reverse()));
// ملفات بايثون (للمستخدمين والأدمن) — كان ناقص وده سبب رسالة "الميزة مش موجودة على السيرفر"
app.get('/api/scripts', auth, (req, res) => res.json((db.scripts || []).slice().sort((a, b) => (b.at || 0) - (a.at || 0))));

// ---------- تشغيل سكريبت بايثون على السيرفر ----------
// بديل لبايثون المدمج في التطبيق (Chaquopy) لما البناء يطلع من غيره.
// اللي بيتنفّذ هو كود السكريبت المحفوظ عند الأدمن بس — مفيش كود جاي من العميل.
// التشغيل في عملية منفصلة بمهلة، وباينف نضيفة (من غير توكنات السيرفر).
// PY_EXEC=0 بيقفل الميزة، و PYTHON_BIN و PY_TIMEOUT_MS و PY_PIP_TIMEOUT_MS و PY_VENV بيتحكموا في المفسّر والمهل.
const { spawn } = require('child_process');
const os = require('os');
const PY_BIN = process.env.PYTHON_BIN || 'python3';
const PY_EXEC = process.env.PY_EXEC !== '0';
const PY_TIMEOUT = Math.max(1000, Number(process.env.PY_TIMEOUT_MS || 30000));
const PY_PIP_TIMEOUT = Math.max(10000, Number(process.env.PY_PIP_TIMEOUT_MS || 180000));
const PY_MAX_OUT = 200000;
const PY_VENV = process.env.PY_VENV || path.join(__dirname, '..', '.pyenv');
const VENV_PY = path.join(PY_VENV, 'bin', 'python3');
// اسم الموديول -> اسم الحزمة على PyPI (لما يختلفوا)
const PIP_ALIAS = {
  PIL: 'pillow', cv2: 'opencv-python', yaml: 'pyyaml', bs4: 'beautifulsoup4', Crypto: 'pycryptodome',
  sklearn: 'scikit-learn', dotenv: 'python-dotenv', telegram: 'python-telegram-bot', jwt: 'pyjwt',
  dateutil: 'python-dateutil', OpenSSL: 'pyopenssl', serial: 'pyserial', socks: 'pysocks',
  attr: 'attrs', websocket: 'websocket-client', skimage: 'scikit-image', telebot: 'pyTelegramBotAPI',
};
const runs = new Map();          // runId -> { text, done, exit, report, at, proc, userId }
const busyUser = new Set();      // تشغيل واحد لكل مستخدم في نفس الوقت

// Ubuntu/Debian بيعتبر بايثون النظام "externally managed" (PEP 668) وبيرفض pip install،
// وده اللي كان بيوقّع أي سكريبت محتاج مكتبة برسالة traceback من غير حل.
// بنعمل بيئة افتراضية خاصة بالسيرفر مرة واحدة، والسكريبتات بتشتغل جواها.
let venvInfo = { py: PY_BIN, degraded: false, err: '' };
let venvP = null;
const runCmd = (bin, args, timeout) => new Promise(resolve => {
  let out = '', ch;
  try { ch = spawn(bin, args, { env: { ...process.env, PIP_ROOT_USER_ACTION: 'ignore' }, stdio: ['ignore', 'pipe', 'pipe'] }); }
  catch (e) { return resolve({ code: -1, out: e.message }); }
  const t = setTimeout(() => { try { ch.kill('SIGKILL'); } catch (_) {} }, timeout);
  const add = b => { if (out.length < 4000) out += b.toString('utf8'); };
  ch.stdout.on('data', add); ch.stderr.on('data', add);
  ch.on('error', e => { clearTimeout(t); resolve({ code: -1, out: e.message }); });
  ch.on('close', code => { clearTimeout(t); resolve({ code: code === null ? -1 : code, out: out.trim() }); });
});

function ensureVenv() { if (!venvP) venvP = buildVenv(); return venvP; }
async function buildVenv() {
  try {
    if (fs.existsSync(VENV_PY)) { venvInfo = { py: VENV_PY, degraded: false, err: '' }; return venvInfo; }
    const r = await runCmd(PY_BIN, ['-m', 'venv', PY_VENV], 180000);
    if (r.code === 0 && fs.existsSync(VENV_PY)) {
      const p = await runCmd(VENV_PY, ['-m', 'pip', '--version'], 60000);
      if (p.code !== 0) await runCmd(VENV_PY, ['-m', 'ensurepip', '--upgrade'], 180000);
      // الـ pip اللي بيجي مع ensurepip قديم (22) ومش بيعرف --break-system-packages،
      // وسكريبتات كتير بتستدعيه بالخيار ده فبتموت. بنحدّثه جوه البيئة.
      const up = await runCmd(VENV_PY, ['-m', 'pip', 'install', '-q', '--disable-pip-version-check', '--upgrade', 'pip'], 180000);
      if (up.code !== 0) console.log('[py] مش قادر أحدّث pip جوه البيئة:', String(up.out || '').split('\n').slice(-2).join(' | '));
      venvInfo = { py: VENV_PY, degraded: false, err: '' };
      console.log('[py] بيئة بايثون افتراضية جاهزة: ' + VENV_PY);
    } else {
      venvInfo = { py: PY_BIN, degraded: true, err: String(r.out || '').split('\n').slice(-2).join(' | ') };
      console.log('[py] مفيش venv (غالباً python3-venv مش متسطّب): ' + venvInfo.err);
    }
  } catch (e) {
    venvInfo = { py: PY_BIN, degraded: true, err: e.message };
    console.log('[py] خطأ في تجهيز البيئة:', e.message);
  }
  return venvInfo;
}

// بيinstall جوه الـ venv، ولو الـ venv مش متاح بيحاول في مساحة المستخدم مع --break-system-packages
async function pipInstall(pkgs) {
  const v = await ensureVenv();
  const base = ['-m', 'pip', 'install', '-q', '--disable-pip-version-check', '--no-input'];
  const args = v.degraded ? [...base, '--user', '--break-system-packages', ...pkgs] : [...base, ...pkgs];
  const r = await runCmd(v.py, args, PY_PIP_TIMEOUT);
  return { ok: r.code === 0, out: String(r.out || '').split('\n').slice(-3).join(' | '), py: v.py };
}

function pipHint(pkgs) {
  if (venvInfo.degraded) {
    return 'السيرفر مش قادر يعمل بيئة بايثون افتراضية. شغّل عليه:\n' +
      '  apt install -y python3-venv python3-pip\nوبعدها اعمل Restart، أو ثبّت المكتبة يدوي:\n' +
      '  python3 -m pip install --user --break-system-packages ' + pkgs.join(' ');
  }
  return 'ثبّتها على السيرفر بالأمر ده وبعدها جرّب تاني:\n  ' + VENV_PY + ' -m pip install ' + pkgs.join(' ');
}

function gcRuns() {
  const now = Date.now();
  for (const [id, r] of runs) if (r.done && now - r.at > 5 * 60e3) runs.delete(id);
}

app.post('/api/scripts/:id/run', auth, (req, res) => {
  if (!PY_EXEC) return res.status(503).json({ error: 'script_run_disabled' });
  const sc = (db.scripts || []).find(s => s.id === req.params.id);
  if (!sc) return res.status(404).json({ error: 'not_found' });
  if (busyUser.has(req.user.id)) return res.status(429).json({ error: 'busy' });
  gcRuns();
  let dir;
  try { dir = fs.mkdtempSync(path.join(os.tmpdir(), 'shadow-')); }
  catch (e) { return res.status(500).json({ error: 'tmp: ' + e.message }); }
  const file = path.join(dir, 'script.py');
  const r = { text: '', done: false, exit: null, report: [], at: Date.now(), proc: null, userId: req.user.id };
  const id = uid();
  try { fs.writeFileSync(file, String(sc.code || '')); }
  catch (e) { try { fs.rmSync(dir, { recursive: true, force: true }); } catch (_) {} return res.status(500).json({ error: 'write: ' + e.message }); }
  // باينف نضيف: من غير JWT_SECRET ولا توكن البوت ولا أي سر تاني
  const env = {
    PATH: process.env.PATH || '/usr/local/bin:/usr/bin:/bin', HOME: dir, TMPDIR: dir,
    LANG: 'C.UTF-8', PYTHONIOENCODING: 'utf-8', PYTHONUNBUFFERED: '1',
    // لو رجعنا لبايثون النظام، الخيار ده بيخلي pip يعدّي حاجز PEP 668
    PIP_BREAK_SYSTEM_PACKAGES: '1', PIP_DISABLE_PIP_VERSION_CHECK: '1',
  };
  runs.set(id, r);
  busyUser.add(req.user.id);
  const push = (b) => {
    const s = b.toString('utf8');
    if (r.text.length >= PY_MAX_OUT) return;
    r.text += s.slice(0, PY_MAX_OUT - r.text.length);
    if (r.text.length >= PY_MAX_OUT) r.text += '\n...[الخرج اتقص عند 200 كيلو]';
  };
  const finish = (code, signal) => {
    if (r.done) return;
    r.done = true; r.exit = (code === null || code === undefined) ? -1 : code;
    const why = r.exit === 0 ? 'اتنفّذ على السيرفر بنجاح.'
      : r.timedOut ? 'اتوقف بعد المهلة (' + Math.round(PY_TIMEOUT / 1000) + ' ثانية).'
      : r.cancelled ? 'اتلغى من التطبيق.'
      : 'السكريبت خرج بكود ' + r.exit + (signal ? ' (' + signal + ')' : '') + ' على السيرفر.';
    r.report = [{ t: r.exit === 0 ? 'ok' : 'error', msg: why }, ...r.report];
    busyUser.delete(r.userId);
    try { fs.rmSync(dir, { recursive: true, force: true }); } catch (_) {}
  };
  const declared = String(sc.req || '').split(/[\s,]+/).map(x => x.trim()).filter(x => /^[A-Za-z0-9_.\-=<>!\[\]]+$/.test(x));
  let attempt = 0;
  const launch = (py) => {
    attempt++;
    const mark = r.text.length;   // عشان ندوّر على خطأ المكتبة في محاولة الحالية بس
    let ch;
    try { ch = spawn(py, ['-u', file], { cwd: dir, env, stdio: ['ignore', 'pipe', 'pipe'] }); }
    catch (e) { r.text += '\n[فشل تشغيل بايثون: ' + e.message + ']\n'; finish(-1); return; }
    r.proc = ch;
    ch.stdout.on('data', push);
    ch.stderr.on('data', push);
    ch.on('error', e => {
      r.text += '\n[فشل تشغيل بايثون: ' + e.message + ']\n';
      r.report.push({ t: 'error', msg: 'مفيش بايثون على السيرفر (' + py + ').' });
      finish(-1);
    });
    const killer = setTimeout(() => {
      r.timedOut = true;
      r.text += '\n[اتوقف: عدّت المهلة (' + Math.round(PY_TIMEOUT / 1000) + ' ثانية)]\n';
      try { ch.kill('SIGKILL'); } catch (_) {}
    }, PY_TIMEOUT);
    killer.unref && killer.unref();
    ch.on('close', async (code, signal) => {
      clearTimeout(killer);
      if (r.done) return;
      // مكتبة ناقصة؟ نثبّتها ونجرّب تاني بدل ما السكريبت يموت بـ traceback
      const chunk = r.text.slice(mark);
      // السكريبت بيحاول يثبّت بنفسه بـ --break-system-packages و pip قديم؟ نقول السبب والحل بالظبط
      if (code !== 0 && !r.timedOut && !r.cancelled && /no such option: --break-system-packages/.test(chunk)) {
        r.report.push({ t: 'error', msg: 'السكريبت بيثبّت مكتبات بنفسه بـ --break-system-packages، والـ pip جوه بيئة السيرفر قديم ومش بيعرف الخيار ده.\nشغّل على السيرفر: ' + VENV_PY + ' -m pip install -U pip' });
      }
      const miss = /ModuleNotFoundError: No module named '([^']+)'/.exec(chunk);
      if (code !== 0 && !r.timedOut && !r.cancelled && miss && attempt <= 2) {
        const mod = miss[1].split('.')[0];
        const pkg = PIP_ALIAS[mod] || mod;
        r.text += '\n[مكتبة ناقصة: ' + mod + ' — بحاول أثبّت ' + pkg + ' وأعيد التشغيل]\n';
        let ins;
        try { ins = await pipInstall([pkg]); } catch (e) { ins = { ok: false, out: e.message }; }
        if (r.done) return;
        if (ins.ok) {
          r.report.push({ t: 'fix', msg: "المكتبة '" + mod + "' كانت ناقصة: ثبّتها وأعدت التشغيل." });
          launch(venvInfo.py);
          return;
        }
        r.report.push({ t: 'error', msg: "السكريبت محتاج مكتبة '" + mod + "' ومقدرتش أثبّتها: " + ins.out + '\n' + pipHint([pkg]) });
      }
      finish(code, signal);
    });
  };
  res.json({ id });
  (async () => {
    await ensureVenv();
    // المكتبات المعلنة في خانة req بتتثبّت قبل التشغيل، عشان السكريبت ما يحتاجش ينادي pip بنفسه
    if (declared.length) {
      const ins = await pipInstall(declared);
      if (ins.ok) r.report.push({ t: 'fix', msg: 'اتثبتت المكتبات: ' + declared.join(', ') });
      else r.report.push({ t: 'warn', msg: 'مقدرتش أثبّت (' + declared.join(', ') + '): ' + ins.out + '\n' + pipHint(declared) });
    }
    launch(venvInfo.py);
  })().catch(e => {
    r.text += '\n[خطأ داخلي في تجهيز بايثون: ' + e.message + ']\n';
    r.report.push({ t: 'error', msg: 'خطأ داخلي في تجهيز بيئة بايثون: ' + e.message });
    finish(-1);
  });
});

// صاحب التشغيل بس (أو الأدمن) يشوف خرجه أو يوقفه — قبل كده أي مستخدم عنده الـ runId كان يقدر
function ownRun(req, res) {
  const r = runs.get(req.params.runId);
  if (!r) { res.status(404).json({ error: 'no_run' }); return null; }
  if (r.userId !== req.user.id && req.user.role !== 'admin') { res.status(403).json({ error: 'forbidden' }); return null; }
  return r;
}
app.get('/api/scripts/run/:runId', auth, (req, res) => {
  const r = ownRun(req, res);
  if (!r) return;
  const since = Math.max(0, Math.min(Number(req.query.since) || 0, r.text.length));
  res.json({ seq: r.text.length, text: r.text.slice(since), done: r.done, exit: r.exit, report: r.done ? r.report : [] });
});

app.delete('/api/scripts/run/:runId', auth, (req, res) => {
  const r = ownRun(req, res);
  if (!r) return;
  if (!r.done && r.proc) { r.cancelled = true; try { r.proc.kill('SIGKILL'); } catch (_) {} }
  res.json({ ok: true });
});
// الدردشة مقفولة؟ الأدمن بس يقدر يكتب وقتها
const chatBlocked = req => db.settings.chatOpen === false && req.user.role !== 'admin';
app.post('/api/chat', auth, (req, res) => {
  if (chatBlocked(req)) return res.status(403).json({ error: 'chat_closed' });
  const text = String(req.body.text || '').slice(0, 500).trim(); if (!text) return res.status(400).end();
  const m = { id: uid(), userId: req.user.id, name: req.user.name, role: req.user.role, text, at: Date.now() };
  db.messages.push(m); if (db.messages.length > 500) db.messages.shift(); save(); res.json(m);
});
// ---------- مرفقات الدردشة (صور / ملفات / صوت) ----------
// التخزين: لو STORAGE_CHAT_ID متحدد بنخزن في تليجرام (مناسب لـ Render)، وإلا في مجلد uploads/ على السيرفر
const STORAGE_CHAT = process.env.STORAGE_CHAT_ID;
const BOT = process.env.TELEGRAM_BOT_TOKEN;
const UP_DIR = path.join(__dirname, '..', 'uploads');
async function storeFile(id, buf, fileName, mime) {
  if (STORAGE_CHAT && BOT) {
    const fd = new FormData();
    fd.append('chat_id', STORAGE_CHAT);
    fd.append('document', new Blob([buf], { type: mime }), fileName);
    const r = await fetch(`https://api.telegram.org/bot${BOT}/sendDocument`, { method: 'POST', body: fd }).then(x => x.json());
    if (!r.ok) throw new Error(r.description || 'telegram');
    const d = r.result.document || r.result.audio || r.result.voice || r.result.video || r.result.animation;
    return { store: 'tg', tgFileId: d.file_id };
  }
  fs.mkdirSync(UP_DIR, { recursive: true });
  fs.writeFileSync(path.join(UP_DIR, id), buf);
  return { store: 'disk' };
}
app.post('/api/chat/upload', auth, express.raw({ type: () => true, limit: '16mb' }), async (req, res) => {
  if (chatBlocked(req)) return res.status(403).json({ error: 'chat_closed' });
  try {
    const buf = req.body;
    if (!Buffer.isBuffer(buf) || !buf.length) return res.status(400).json({ error: 'الملف فاضي' });
    const kind = ['image', 'audio', 'file'].includes(req.query.kind) ? req.query.kind : 'file';
    const fileName = String(req.query.name || 'file').replace(/[\\/\r\n]/g, '_').slice(0, 100);
    const mime = String(req.headers['x-mime'] || 'application/octet-stream').slice(0, 100);
    const fid = uid();
    const stored = await storeFile(fid, buf, fileName, mime);
    const m = { id: uid(), userId: req.user.id, name: req.user.name, role: req.user.role, text: String(req.query.caption || '').slice(0, 300), at: Date.now(),
      att: { id: fid, kind, name: fileName, size: buf.length, mime, ...stored } };
    db.messages.push(m); if (db.messages.length > 500) db.messages.shift(); save(); res.json(m);
  } catch (e) { res.status(500).json({ error: 'فشل الرفع: ' + e.message }); }
});
app.get('/api/files/:id', auth, async (req, res) => {
  const m = db.messages.find(x => x.att && x.att.id === req.params.id);
  if (!m) return res.status(404).end();
  const a = m.att;
  res.setHeader('Content-Type', a.mime || 'application/octet-stream');
  res.setHeader('Content-Disposition', `inline; filename*=UTF-8''${encodeURIComponent(a.name)}`);
  try {
    if (a.store === 'tg') {
      const gf = await fetch(`https://api.telegram.org/bot${BOT}/getFile?file_id=${encodeURIComponent(a.tgFileId || '')}`).then(x => x.json());
      if (!gf.ok) return res.status(502).end();
      const r = await fetch(`https://api.telegram.org/file/bot${BOT}/${gf.result.file_path}`);
      return res.send(Buffer.from(await r.arrayBuffer()));
    }
    const f = path.join(UP_DIR, a.id);
    if (!fs.existsSync(f)) return res.status(404).end();
    fs.createReadStream(f).on('error', () => { try { res.destroy(); } catch (_) {} }).pipe(res);
  } catch { res.status(500).end(); }
});
app.delete('/api/chat/:id', auth, (req, res) => {
  const gone = db.messages.find(m => m.id === req.params.id);
  if (!gone) return res.status(404).end();
  // الأدمن ومسؤول الدردشة يمسحوا أي رسالة، والعضو يمسح رسالته هو
  if (req.user.role !== 'admin' && db.settings.chatModerator !== req.user.id && gone.userId !== req.user.id) return res.status(403).end();
  if (gone && gone.att && gone.att.store === 'disk') fs.unlink(path.join(UP_DIR, gone.att.id), () => {});
  db.messages = db.messages.filter(m => m.id !== req.params.id); save(); res.json({ ok: true });
});

// ---------- أدمين ----------
const A = express.Router(); A.use(auth, adminOnly); app.use('/api/admin', A);
// ---------- رفع الـ APK من لوحة الأدمن: بيقرا الإصدار الحقيقي ويخدمه على /download ----------
A.get('/apk', (req, res) => { const i = apkInfo(); res.json({ ...i, url: '/download', expectPackage: APP_PACKAGE }); });

A.post('/apk', (req, res) => {
  _fs.mkdirSync(PUB_DIR, { recursive: true });
  const tmp = APK_FILE + '.part';
  const hash = crypto.createHash('sha256');
  let size = 0, done = false;
  const stop = (code, msg) => {
    if (done) return; done = true;
    try { _fs.unlinkSync(tmp); } catch {}
    res.status(code).json({ error: msg });
  };
  const w = _fs.createWriteStream(tmp);
  req.on('data', c => {
    size += c.length;
    if (size > MAX_APK) { stop(413, 'الملف أكبر من 200 ميجا'); req.destroy(); return; }
    hash.update(c);
  });
  req.on('aborted', () => stop(400, 'الرفع اتقطع في النص'));
  w.on('error', () => stop(500, 'مقدرتش أكتب الملف على السيرفر'));
  w.on('finish', () => {
    if (done) return;
    if (!size) return stop(400, 'مفيش ملف في الطلب');
    let info;
    try { info = readApkInfo(tmp); }
    catch (e) { return stop(400, e.message); }
    if (!info.versionCode) return stop(400, 'مقدرتش أقرا رقم الإصدار (versionCode) من جوه الـ APK');
    const force = String(req.query.force || '') === '1';
    if (info.package !== APP_PACKAGE && !force) {
      return stop(409, `الملف ده حزمته "${info.package}" مش "${APP_PACKAGE}". لو متأكد إنه الصح ارفعه تاني مع ?force=1`);
    }
    const sha256 = hash.digest('hex');
    done = true;
    try { _fs.renameSync(tmp, APK_FILE); } catch (e) { return res.status(500).json({ error: 'مقدرتش أحفظ الملف: ' + e.message }); }
    writeMeta({ build: info.versionCode, version: info.versionName, package: info.package, size, sha256, at: Date.now(), source: 'upload' });
    ghCheck = { at: 0, asset: null };   // عشان السحب من GitHub ما يلمسش الملف المرفوع
    console.log(`[apk] اترفع إصدار ${info.versionName} (${info.versionCode}) • ${info.package} • ${(size / 1048576).toFixed(1)}MB`);
    res.json({ ok: true, build: info.versionCode, version: info.versionName, package: info.package, size, sha256, url: '/download' });
  });
  req.pipe(w);
});

A.delete('/apk', (req, res) => {
  const m = readMeta();
  if (m.source !== 'upload') return res.status(400).json({ error: 'مفيش ملف مرفوع من لوحة الأدمن تشيله' });
  try { _fs.unlinkSync(APK_FILE); } catch {}
  try { _fs.unlinkSync(APK_META); } catch {}
  res.json({ ok: true });
});

A.get('/stats', (req, res) => res.json({
  users: db.users.length, admins: db.users.filter(u => roleOf(u.telegramId) === 'admin').length,
  banned: db.users.filter(isBanned).length, configs: db.configs.length, servers: db.servers.length, hosts: db.hosts.length,
  online: db.users.filter(u => Date.now() - (u.lastSeen || 0) < 5 * 60e3).length }));
A.get('/users', (req, res) => res.json(db.users.map(u => ({ ...pub(u), role: roleOf(u.telegramId), isOwner: isOwnerId(u.telegramId) }))));
const ownerOnly = (req, res, next) => req.user.isOwner ? next() : res.status(403).json({ error: 'للأدمن الأساسي فقط' });
A.get('/admins', ownerOnly, (req, res) => res.json({ owner: OWNER, admins: db.adminIds.map(id => { const u = db.users.find(x => x.telegramId === id); return { telegramId: id, name: u ? u.name : null }; }) }));
A.post('/admins', ownerOnly, (req, res) => {
  const id = String(req.body.telegramId || '').trim();
  if (!/^\d{5,15}$/.test(id)) return res.status(400).json({ error: 'الـ ID لازم يكون أرقام فقط' });
  if (id === OWNER || db.adminIds.includes(id)) return res.status(409).json({ error: 'الشخص ده أدمن بالفعل' });
  db.adminIds.push(id); save(); res.json({ ok: true }); });
A.delete('/admins/:id', ownerOnly, (req, res) => {
  if (req.params.id === OWNER) return res.status(400).json({ error: 'مينفعش تشيل الأدمن الأساسي' });
  db.adminIds = db.adminIds.filter(x => x !== req.params.id); save(); res.json({ ok: true }); });
A.post('/users/:id/ban', (req, res) => {
  const u = db.users.find(x => x.id === req.params.id); if (!u) return res.status(404).end();
  if (isOwnerId(u.telegramId) || (roleOf(u.telegramId) === 'admin' && !req.user.isOwner)) return res.status(403).json({ error: 'مينفعش تحظر أدمن' });
  const hours = Number(req.body && req.body.hours);
  // hours غلط كان بيعمل Date.now()+NaN = NaN، والحظر كان بيتجاهل من غير أي رسالة
  if (req.body && req.body.hours !== undefined && req.body.hours !== null && req.body.hours !== '' && !(Number.isFinite(hours) && hours > 0))
    return res.status(400).json({ error: 'hours لازم يكون رقم أكبر من صفر' });
  u.banUntil = Number.isFinite(hours) && hours > 0 ? Date.now() + hours * 3600e3 : 'perm'; save(); res.json(u); });
A.post('/users/:id/unban', (req, res) => { const u = db.users.find(x => x.id === req.params.id); if (!u) return res.status(404).end(); u.banUntil = null; save(); res.json(u); });
for (const key of ['configs', 'servers', 'hosts']) {
  A.get('/' + key, (req, res) => res.json(db[key]));
  A.post('/' + key, (req, res) => {
    const it = { id: uid(), enabled: true, ...req.body };
    if (key === 'configs') { it.port = Number(it.port) || (it.protocol === 'ssh' ? 22 : 443); it.link = buildLink(it); }
    db[key].push(it); save(); res.json(it); });
  A.put('/' + key + '/:id', (req, res) => {
    const i = db[key].findIndex(x => x.id === req.params.id); if (i < 0) return res.status(404).end();
    db[key][i] = { ...db[key][i], ...req.body, id: req.params.id };
    if (key === 'configs') db[key][i].link = buildLink(db[key][i]);
    save(); res.json(db[key][i]); });
  A.delete('/' + key + '/:id', (req, res) => { db[key] = db[key].filter(x => x.id !== req.params.id); save(); res.json({ ok: true }); });
}
const cleanScript = b => ({
  name: String(b.name || '').trim().slice(0, 80), desc: String(b.desc || '').trim().slice(0, 300),
  req: String(b.req || '').trim().slice(0, 300), code: String(b.code || '').slice(0, 300000),
});
A.post('/scripts', (req, res) => {
  const x = cleanScript(req.body); if (!x.name || !x.code.trim()) return res.status(400).json({ error: 'empty' });
  db.scripts = db.scripts || [];
  const n = { id: uid(), ...x, at: Date.now(), by: req.user.name };
  db.scripts.push(n); save(); res.json({ id: n.id });
});
A.put('/scripts/:id', (req, res) => {
  const i = (db.scripts || []).findIndex(x => x.id === req.params.id); if (i < 0) return res.status(404).json({ error: 'not found' });
  const x = cleanScript(req.body); if (!x.name || !x.code.trim()) return res.status(400).json({ error: 'empty' });
  db.scripts[i] = { ...db.scripts[i], ...x, at: Date.now() }; save(); res.json({ ok: true });
});
A.delete('/scripts/:id', (req, res) => { db.scripts = (db.scripts || []).filter(x => x.id !== req.params.id); save(); res.json({ ok: true }); });
A.post('/notices', (req, res) => {
  const text = String(req.body.text || '').trim().slice(0, 1000); if (!text) return res.status(400).json({ error: 'empty' });
  db.notices = db.notices || [];
  const n = { id: uid(), text, at: Date.now(), by: req.user.name };
  db.notices.push(n); if (db.notices.length > 200) db.notices.shift(); save(); res.json(n);
});
A.delete('/notices/:id', (req, res) => { db.notices = (db.notices || []).filter(x => x.id !== req.params.id); save(); res.json({ ok: true }); });
A.put('/settings', (req, res) => {
  if ('chatOpen' in req.body) db.settings.chatOpen = req.body.chatOpen !== false && req.body.chatOpen !== 'false';
  for (const k of ['logo', 'chatModerator', 'announcement']) if (k in req.body) db.settings[k] = req.body[k];
  save(); res.json(db.settings); });

(async () => {
  try {
    await loadRemote();
  } catch (e) {
    // مش بنقف: بنشتغل بالنسخة المحلية وبنحاول تاني كل 30 ثانية.
    // الكتابة على Upstash ممنوعة لحد ما التحميل ينجح (dbLoaded لسه false)، فمفيش خطر إننا نمسح بيانات حد.
    console.log('[db] فشل التحميل:', e.message);
    console.log('[db] هشتغل بالنسخة المحلية وبحاول تاني كل 30 ثانية.');
    retryRemote();
  }
  Object.assign(pending, db.pending || {}); db.pending = pending;
  // HTTPS اختياري: ضع مسار الشهادة والمفتاح في SSL_CERT و SSL_KEY (أو شغّل خلف Cloudflare/Nginx)
  let srv = app;
  if (process.env.SSL_CERT && process.env.SSL_KEY) {
    try { srv = require('https').createServer({ cert: fs.readFileSync(process.env.SSL_CERT), key: fs.readFileSync(process.env.SSL_KEY) }, app); console.log('[ssl] HTTPS مفعّل'); }
    catch (e) { console.log('[ssl] فشل تحميل الشهادة، هيشتغل HTTP:', e.message); srv = app; }
  }
  srv.listen(LISTEN_PORT, '0.0.0.0', () => { console.log('API on :' + LISTEN_PORT + ' • backend ' + BACKEND_VERSION + ' (scripts, notices, chatLock, apk)'); startBot(pending, save); });
})();
