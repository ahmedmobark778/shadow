const _p = require('path'), _fs = require('fs');
// بيدوّر على .env في: مجلد السيرفر (استضافة Pterodactyl/Spaceify) ثم جذر المشروع. ومتغيرات لوحة الاستضافة ليها الأولوية.
for (const f of [_p.join(__dirname, '..', '.env'), _p.join(__dirname, '..', '..', '.env')]) {
  if (_fs.existsSync(f)) { require('dotenv').config({ path: f }); break; }
}
const express = require('express'), cors = require('cors'), jwt = require('jsonwebtoken');
const fs = require('fs'), path = require('path'), crypto = require('crypto');
const { startBot, botUsername, handleUpdate, useWebhook, fetchBotUsername, gateProbe, TG_CHANNEL } = require('./bot');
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
// على الاستضافات اللي بتقوم وتقعد (Vercel) الطلب ممكن يوصل قبل ما نقرا من Upstash،
// فبنستنى التحميل شوية بدل ما نرد 401 غلط على أول محاولة دخول.
let dbReadyResolve; const dbReady = new Promise(r => { dbReadyResolve = r; });
const markDbReady = () => { try { dbReadyResolve(); } catch (_) {} };
// على serverless كل طلب ممكن يروح نسخة مختلفة، فبنعيد قراءة الحالة من Upstash قبل أي عملية
// بتعتمد على pending (بدء الدخول، الـ webhook، وفحص الحالة) عشان الأكواد تتشاف من أي نسخة.
async function refreshDb() {
  if (!UURL) return;
  try { await loadRemote(); for (const k of Object.keys(pending)) delete pending[k]; Object.assign(pending, db.pending || {}); db.pending = pending; } catch (e) { console.log('[db] refresh فشل:', e.message); }
}
const flush = () => {
  if (!dbLoaded) return console.log('[save] مفيش بيانات محمّلة، مش هكتب فوق اللي على السيرفر');
  return UURL
    ? redis(['SET', 'shadow_db', JSON.stringify(db)]).catch(e => console.log('[save] خطأ:', e.message))
    : fs.writeFileSync(FILE, JSON.stringify(db, null, 2));
};
let saveTimer = null;
const save = () => { clearTimeout(saveTimer); saveTimer = setTimeout(flush, 800); };
// حفظ فوري: على Vercel النسخة بتتجمّد بعد ما الرد يرجع، فمؤقّت الـ800ms بيتأجل أو يضيع
// والتعديل يبان "اتحفظ" وهو لسه في الذاكرة بس. أي كتابة المفروض المستخدم يشوفها
// لازم تتكتب على Upstash قبل ما الرد يرجع.
const flushNow = async () => { clearTimeout(saveTimer); saveTimer = null; return flush(); };

// ---------- التخزين: قراءة فورية قبل أي كتابة + كتابة شرطية (CAS) ----------
// قبل كده كل حفظ كان بيكتب المستند كله من نسخة الذاكرة. أي instance قديم (Vercel
// وNetlify بيسيبوا نسخ شغالة دقايق) كان يكتب نسخته فوق تعديل اتحفظ من instance
// تانية، فالتعديل يختفي من غير أي خطأ — ده اللي كان بيرجّع أسماء الملفات القديمة.
// دلوقتي: بنقرا المستند الحالي، بنطبّق التعديل عليه، وبعدين بنكتب بشرط إن اللي على
// السيرفر لسه هو نفسه اللي قريناه. لو اتغيّر في النص، بنعيد القراءة والتطبيق.
// ولو كل المحاولات فشلت بنرجّع خطأ صريح بدل ما نكتب فوق شغل حد تاني.
const DB_KEY = process.env.DB_KEY || 'shadow_db';
const getRaw = async () => {
  if (!UURL) return null;
  const r = await redis(['GET', DB_KEY]);
  return r && typeof r.result === 'string' ? r.result : null;
};
const CAS_LUA = "local c = redis.call('GET', KEYS[1]) or '' " +
  "if c == ARGV[1] then redis.call('SET', KEYS[1], ARGV[2]) return 1 else return 0 end";
const casSet = async (expect, next) => {
  if (!UURL) { fs.writeFileSync(FILE, next); return true; }
  const r = await redis(['EVAL', CAS_LUA, '1', DB_KEY, expect || '', next]);
  return Number(r && r.result) === 1;
};
let conflictsSeen = 0;
/** بيطبّق تعديل على أحدث نسخة من المستند ويحفظها، وبيرجع اللي التعديل رجّعه. */
async function commit(mutate, tries = 8) {
  if (!UURL) {                       // ملف محلي: عملية واحدة، مفيش تعارض
    const out = await mutate(db);
    if (dbLoaded) fs.writeFileSync(FILE, JSON.stringify(db, null, 2));
    return out;
  }
  let lastErr = null;
  for (let i = 0; i < tries; i++) {
    try {
      const raw = (await getRaw()) || '';
      const doc = raw ? JSON.parse(raw) : JSON.parse(JSON.stringify(DEFAULT_DB));
      const out = await mutate(doc);
      const next = JSON.stringify(doc);
      if (await casSet(raw, next)) { db = doc; dbLoaded = true; return out; }
      conflictsSeen++;
      console.log('[db] تعارض كتابة، محاولة ' + (i + 1) + '/' + tries);
    } catch (e) { lastErr = e; break; }
    await new Promise(r => setTimeout(r, 20 + Math.random() * 60 * (i + 1)));
  }
  const e = new Error(lastErr ? lastErr.message : 'conflict: another write landed first');
  e.code = 'conflict';
  throw e;
}
// قبل أي تعديل: بنقرا آخر نسخة من Upstash، عشان نسخة قديمة في instance تانية
// ما تكتبش الملف كله فوق تعديل حد تاني (كل حفظ بيكتب المستند كامل).
const reloadForWrite = async () => { try {
  if (saveTimer) await flushNow();   // أي تعديل لسه في الذاكرة يتكتب قبل ما نقرا النسخة المحفوظة
  await refreshDb();
} catch (e) { console.log('[db] reload قبل الكتابة فشل:', e.message); } };
// القراءة كمان لازم تبقى طازة: النسخة اللي على Vercel بتفضل شغالة دقايق بنسخة قديمة من الملف،
// فقايمة السيرفرات كانت تفضل زي ما هي عند المستخدمين بعد أي تعديل من اللوحة.
let lastReadRefresh = 0;
async function refreshForRead(maxAgeMs = 15000) {
  if (Date.now() - lastReadRefresh < maxAgeMs) return;
  lastReadRefresh = Date.now();
  await reloadForWrite();
}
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
  if (!UURL) { dbLoaded = true; markDbReady(); return console.log('[db] ملف محلي data.json'); }
  let lastErr;
  for (let i = 0; i < 3; i++) {
    try {
      const r = await redis(['GET', 'shadow_db']);
      if (r.result) db = { ...db, ...JSON.parse(r.result) };
      dbLoaded = true; markDbReady();
      console.log('[db] Upstash Redis ✔ (مستخدمين: ' + db.users.length + ')');

      return;
    } catch (e) {
      lastErr = e;
      console.log('[db] محاولة ' + (i + 1) + '/3 فشلت:', e.message);
      await new Promise(x => setTimeout(x, 1500 * (i + 1)));
    }
  }
  markDbReady();
  throw new Error(lastErr ? lastErr.message : 'unknown');
}
process.on('SIGTERM', () => { clearTimeout(saveTimer); Promise.resolve(flush()).finally(() => process.exit(0)); });
const uid = () => crypto.randomUUID();
const pending = {};
// تنظيف أكواد الدخول المنتهية أول بأول، مش بس لما حد يبدأ تسجيل دخول جديد
setInterval(() => { const n = Date.now(); for (const k of Object.keys(pending)) if (!pending[k] || !pending[k].exp || pending[k].exp < n) delete pending[k]; }, 60e3).unref();
// الاستضافات اللي على Pterodactyl بتدّي البورت في SERVER_PORT
const LISTEN_PORT = Number(process.env.SERVER_PORT || process.env.PORT || 3000);

const BACKEND_VERSION = '2027-01-02.1';   // بتظهر في الكونسول وفي /api/health عشان تتأكد إن السيرفر اتحدّث
const app = express(); app.disable('x-powered-by'); app.use(cors()); app.use(express.json({ limit: '1mb' }));
app.use((req, res, next) => {
  if (dbLoaded) return next();
  let done = false; const go = () => { if (!done) { done = true; next(); } };
  dbReady.then(go).catch(go); setTimeout(go, 4000);
});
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
// شاشة الدخول بتسأل /auth/status كل ثانيتين. الحد القديم (٢٠ طلب في الدقيقة لكل مسار+IP)
// كان بيخليها ترجع 429 بعد ~٤٠ ثانية، والدخول يعلّق للأبد. بقى:
// مسار الحالة له حد سخي (١٥٠/دقيقة = ضعف الاستطلاع بمرتين)، وباقي مسارات الدخول حدها صارم.
app.use('/api/auth/status', limiter(150, 60e3));
const authStrict = limiter(20, 60e3);
app.use('/api/auth', (req, res, next) => req.path.startsWith('/status') ? next() : authStrict(req, res, next));
app.use('/api', limiter(600, 60e3));
// الجذر بيخدم نفس صفحة التحميل: العنوان العريان كان بيرجّع ٢٥ بايت نص وده يبان موقع واقع.
app.get('/og.jpg', (req, res) => {
  res.set('Content-Type', 'image/jpeg').set('Cache-Control', 'public, max-age=86400').send(OG_JPG);
});
app.get('/', async (req, res) => {
  try { await ensureApk(); } catch (e) { console.log('[apk]', e.message); }
  res.type('html').send(renderLanding(pageInfo()));
});
app.get('/api/health', (req, res) => { maybeAutoPrune(); res.json({ ok: true, v: BACKEND_VERSION, features: ['notices', 'chatLock', 'scripts', 'scriptRun', 'apk', 'appVersion'] }); });

// ---------- عدّاد الزيارات والتحميلات لكل سلَج ----------
// صفحة التحميل ما كانتش بتقرا ?v= أبداً، ولوحة الإحصائيات بتقرا مخزن مفيش حاجة
// بتكتب فيه — فكل الأرقام كانت صفر من أول يوم. المفاتيح هنا منفصلة تماماً عن
// shadow_db و shadow_file:<id> اللي التطبيق بيقراهم في كل cold start، فمفيش
// أي زيادة في حجم القيمة اللي التطبيق بيحمّلها.
const SLUG_RE = /^[a-z0-9-]{1,40}$/;


// Upstash: الأمر الواحد على الجذر، وأكتر من أمر على /pipeline. الأول كنت ببعت
// المصفوفة على الجذر فكان بيرجع خطأ والكتابة بتضيع — الإحصائيات فضلت صفر.
const redisMulti = cmds => fetch(UURL + '/pipeline', {
  method: 'POST',
  headers: { Authorization: 'Bearer ' + UTOK, 'Content-Type': 'application/json' },
  body: JSON.stringify(cmds),
}).then(r => r.json());

async function bumpStats(slug, event) {
  if (!(UURL && UTOK)) return;
  const field = event === 'download' ? 'downloads' : 'visits';
  const day = new Date().toISOString().slice(0, 10);
  await redisMulti([
    ['HINCRBY', 'stats:v1:slug:' + slug, field, 1],
    ['SADD', 'stats:v1:index', slug],
    ['HINCRBY', 'stats:v1:day:' + day, slug + ':' + field, 1],
    ['EXPIRE', 'stats:v1:day:' + day, 15552000],
  ]);
}

// الرد 204 بعد الكتابة بحد أقصى ١.٥ ثانية. الأول كنت باردّ وبعدين بكتب، وVercel
// بيسقّف الدالة أول ما الرد يخلص فالكتابة كانت بتضيع (الإحصائيات فضلت صفر).
// الصفحة مش بتستنى الرد أصلاً (fetch من غير await)، فالتأخير ده مش ملموس للمستخدم.
app.post('/api/track', limiter(60, 60e3), async (req, res) => {
  const slug = String((req.body && req.body.slug) || '').toLowerCase().trim();
  const event = String((req.body && req.body.event) || 'visit').toLowerCase();
  if (!SLUG_RE.test(slug)) return res.status(400).json({ error: 'bad_slug' });
  if (event !== 'visit' && event !== 'download') return res.status(400).json({ error: 'bad_event' });
  try {
    await Promise.race([bumpStats(slug, event), new Promise(r => setTimeout(r, 1500))]);
  } catch (e) { console.log('[track]', e.message); }
  res.status(204).end();
});

// قراءة بس، كاش ٣٠ ثانية. مفيهاش أي بيانات شخصية: أعداد لكل سلَج.
app.get('/api/stats', async (req, res) => {
  try {
    const idx = await redis(['SMEMBERS', 'stats:v1:index']);
    const slugs = (idx && Array.isArray(idx.result)) ? idx.result : [];
    if (!slugs.length) {
      return res.set('Cache-Control', 'public, max-age=30')
        .json({ generated_at: new Date().toISOString(), totals: { visits: 0, downloads: 0 }, slugs: [] });
    }
    const rows = await redisMulti(slugs.map(sl => ['HMGET', 'stats:v1:slug:' + sl, 'visits', 'downloads']));
    let tv = 0, td = 0;
    const out = slugs.map((sl, i) => {
      const r = (rows[i] && rows[i].result) || [];
      const v = Number(r[0]) || 0, d = Number(r[1]) || 0;
      tv += v; td += d;
      return { slug: sl, visits: v, downloads: d };
    }).sort((a, b) => b.visits - a.visits);
    res.set('Cache-Control', 'public, max-age=30')
      .json({ generated_at: new Date().toISOString(), totals: { visits: tv, downloads: td }, slugs: out });
  } catch (e) {
    console.log('[stats]', e.message);
    res.status(500).json({ error: 'stats_failed' });
  }
});
// ---------- صفحة تحميل التطبيق + رابط مباشر للـ APK ----------
// الرابط اللي تبعته لأي حد:  <عنوان السيرفر>/get
// المصدر الرسمي بقى: ملف بترفعه من لوحة الأدمن (POST /api/admin/apk) — السيرفر بيقرا منه رقم الإصدار
// الحقيقي (versionCode/versionName) من جوه الـ APK نفسه، ويخزّنه ويخدمه على /download فوراً.
// البديل: السحب من GitHub Releases، بس لو مفيش ملف مرفوع و GH_REPO/GH_TOKEN مضبوطين.
const { Readable } = require('stream');
const { renderLanding, OG_JPG } = require('./landing');
const { readApkInfo } = require('./apk');
const PUB_DIR = _p.join(__dirname, '..', 'public');
const APK_FILE = _p.join(PUB_DIR, 'shadow-tunnel.apk');
const APK_META = _p.join(PUB_DIR, 'apk.meta.json');
const APP_PACKAGE = process.env.APP_PACKAGE || 'com.shadow.shadow_terminal_plus';
const MAX_APK = 200 * 1024 * 1024;
// meta في الذاكرة كمان: على استضافة بقرص للقراءة فقط (Vercel وأمثالها) الكتابة بتفشل،
// وكانت بتوقّع /download. الذاكرة بتغطي الطلب الحالي، والقرص لو موجود بيفضل أفضل.
let memMeta = {};
const readMeta = () => { try { return JSON.parse(_fs.readFileSync(APK_META, 'utf8')) || {}; } catch { return memMeta; } };
const writeMeta = m => { memMeta = m; try { _fs.mkdirSync(PUB_DIR, { recursive: true }); _fs.writeFileSync(APK_META, JSON.stringify(m)); } catch (e) { console.log('[meta] مش قادر أكتب على القرص:', e.message); } };

// ---------- جيت هاب: الريلز الحالية + تنزيل مباشر للعميل ----------
// الـ workflow بيمسح الريلز ويعيد إنشاءها مع كل build، فالـ asset id اللي في الكاش
// بيبقى مش موجود والتنزيل يرد 502 لحد ما الكاش يخلص. الكاش دلوقتي مربوط بالـ release
// نفسه (id + updated_at) والـ asset (id + size)، وأي فشل في التنزيل = cache miss
// بنسأل بعده جيت هاب من الأول، مش عطل.
// ٣٠ ثانية بدل ٥ دقايق: بعد النشر التطبيق لازم يشوف النسخة الجديدة بسرعة.
const GH_TTL = 30e3;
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
  // force = الطلب فيه ?t= (التطبيق بيبعته) فبنتخطى الكاش، بحد أدنى ١٠ ثواني
  // عشان حلقة تحديث ما تحرقش حد جيت هاب (٦٠ طلب في الساعة من غير توكن).
  if (Date.now() - pubCheck.at < (force ? 10e3 : 30e3)) return pubCheck;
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

// نفس اللينك بيوري صفحة التحميل للمتصفحات، وبيرجّع ملف الـ APK لأي عميل تاني
// (التطبيق نفسه بيسأل على الملف بـ Accept: */*، فمش هيتأثر).
const CRAWLER = /(facebookexternalhit|whatsapp|telegrambot|twitterbot|slackbot|discordbot|googlebot|bingbot|linkedinbot|pinterest)/i;
const pageInfo = () => { try { return apkInfo(); } catch (e) { return {}; } };
app.get('/download/apk', serveApk);
app.get('/download', async (req, res) => {
  const ua = String(req.headers['user-agent'] || '');
  const accept = String(req.headers.accept || '');
  const forced = req.query.dl === '1' || req.query.apk === '1';
  const wantsPage = !forced && (accept.includes('text/html') || CRAWLER.test(ua));
  if (!wantsPage) return serveApk(req, res);
  try { await ensureApk(); } catch (e) { console.log('[apk]', e.message); }
  res.type('html').send(renderLanding(pageInfo()));
});

app.get('/get', async (req, res) => {
  try { await ensureApk(); } catch (e) { console.log('[apk]', e.message); }
  res.type('html').send(renderLanding(pageInfo()));
});

// الهوية بالـ Telegram ID بس. الأدمن الأساسي (OWNER) من .env، وباقي الأدمنية من قائمة db.adminIds
const OWNER = String(process.env.OWNER_TELEGRAM_ID || ADMINS[0] || '').trim();
const isOwnerId = tg => !!OWNER && String(tg) === OWNER;
const roleOf = tg => (isOwnerId(tg) || db.adminIds.includes(String(tg))) ? 'admin' : 'user';
const OWNER_USERNAME = String(process.env.OWNER_USERNAME || '').trim().toLowerCase();
const isOwnerUsername = n => !!n && !!OWNER_USERNAME && String(n).toLowerCase() === OWNER_USERNAME;
// لحظة تفعيل اسم المالك (epoch ms). أي حساب بالاسم ده اتعمل بعدها مش مالك.
const OWNER_SINCE = Number(process.env.OWNER_SINCE || 0) || 0;
const refresh = u => {
  // المالك لازم يبقى أدمن مهما كان طريق الدخول (كود تليجرام أو يوزر وباسورد).
  // الاسم لوحده كان ثغرة: أي حد يسجّل باسم المالك قبل ما المالك يعمل حسابه يبقى أدمن.
  // الحل: اسم المالك + شرط إن الحساب اتعمل قبل اللحظة اللي فعّلنا فيها الاسم (OWNER_SINCE).
  // أي حساب جديد بالاسم ده بعد كده ما بياخدش حاجة.
  const ownerName = isOwnerUsername(u.username) && (!OWNER_SINCE || (Number(u.createdAt) || 0) < OWNER_SINCE);
  u.role = (isOwnerId(u.telegramId) || ownerName || db.adminIds.includes(String(u.telegramId))) ? 'admin' : 'user';
  u.isOwner = isOwnerId(u.telegramId) || ownerName;
  return u;
};
function upsertUser(tgId, name) {
  tgId = String(tgId);
  let u = db.users.find(x => x.telegramId === tgId);
  if (!u) { u = { id: uid(), telegramId: tgId, name, banUntil: null, createdAt: Date.now() }; db.users.push(u); }
  if (name) u.name = name;
  refresh(u); u.lastSeen = Date.now();
  commit(d => {
    let x = d.users.find(y => y.telegramId === tgId);
    if (!x) { x = { id: uid(), telegramId: tgId, name, banUntil: null, createdAt: Date.now() }; d.users.push(x); }
    if (name) x.name = name;
    x.lastSeen = Date.now();
  }).catch(e => console.log('[save] upsertUser:', e.message));
  return u;
}
const isBanned = u => u.banUntil === 'perm' || (u.banUntil && u.banUntil > Date.now());
const sign = u => jwt.sign({ id: u.id, tg: u.telegramId, n: u.name }, JWT_SECRET, { expiresIn: '365d' });

// ---------- Auth ----------
app.post('/api/auth/start', async (req, res) => {
  await refreshDb();
  // لو اسم البوت لسه مش معروف اللينك بيطلع https://t.me/?start=... ومش بيفتح حاجة، فبنقولها صريحة
  const botName = botUsername() || await fetchBotUsername();
  if (!botName) return res.status(503).json({ error: 'bot_not_ready' });
  const code = crypto.randomBytes(8).toString('hex');
  pending[code] = { exp: Date.now() + 10 * 60e3, verified: false };
  db.pending = pending;
  clearTimeout(saveTimer);
  try { await flush(); } catch (e) { console.log('[save] فشل حفظ كود الدخول:', e.message); }
  res.json({ code, botLink: `https://t.me/${botName}?start=${code}` });
});
app.get('/api/auth/status/:code', async (req, res) => {
  await refreshDb();
  const p = pending[req.params.code];
  if (!p || p.exp < Date.now()) return res.status(410).json({ error: 'expired' });
  if (!p.verified) return res.json({ verified: false });
  const u = upsertUser(p.tgId, p.name); delete pending[req.params.code]; clearTimeout(saveTimer); await flush();
  if (isBanned(u)) return res.status(403).json({ error: 'banned' });
  res.json({ verified: true, token: sign(u), user: pub(u) });
});
// صفحة بترجّع المستخدم للتطبيق بعد التحقق من تليجرام
app.get('/return', (req, res) => res.send('<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><body style="background:#000;color:#fff;font-family:sans-serif;text-align:center;padding-top:30vh"><p style="font-size:22px">تم التحقق</p><a style="color:#0a84ff;font-size:18px" href="shadowterminal://done">فتح التطبيق</a><script>location.href="shadowterminal://done"</script></body>'));

// تشغيل الـ webhook مرة واحدة (أو بعد أي تغيير في العنوان)
app.all('/api/telegram/setup', async (req, res) => {
  // نفس سيكرت الويبهوك: مش أي حد يعيد ضبط الويبهوك
  const sec = String(process.env.TELEGRAM_WEBHOOK_SECRET || '');
  if (!sec || (req.headers['x-telegram-bot-api-secret-token'] !== sec && String(req.query.secret || '') !== sec)) return res.status(403).json({ ok: false });
  try { await useWebhook(process.env.PUBLIC_URL); } catch (e) { console.log('[bot] setup:', e.message); }
  const un = botUsername() || await fetchBotUsername();
  res.json({ ok: !!un, username: un || '' });
});

// فحص بوابة الاشتراك (محمي بنفس سيكرت الـ webhook) — بيرجّع حالة العضو في القناة
app.all('/api/telegram/gate-check', async (req, res) => {
  const secret = String(process.env.TELEGRAM_WEBHOOK_SECRET || '');
  if (!secret || req.headers['x-telegram-bot-api-secret-token'] !== secret) return res.status(403).json({ ok: false });
  const uid = String(req.query.user_id || process.env.OWNER_TELEGRAM_ID || '');
  const r = await gateProbe(uid);
  res.json({ channel: '@' + TG_CHANNEL, user_id: uid, ...r });
});

// ---------- Telegram webhook (البديل عن long polling على استضافات serverless) ----------
app.post('/api/telegram/webhook', async (req, res) => {
  // من غير السيكرت الباب بيتقفل، مش بيتفتح: الويبهوك هو اللي بيأكد كود الدخول،
  // فأي حد يبعتله تحديث مزيف كان يقدر يدخل بحساب صاحب التطبيق نفسه.
  const secret = String(process.env.TELEGRAM_WEBHOOK_SECRET || '');
  if (!secret || req.headers['x-telegram-bot-api-secret-token'] !== secret) return res.status(403).json({ ok: false });
  try {
    await refreshDb();
    await handleUpdate(req.body || {}, pending, save);
    clearTimeout(saveTimer);
    await flush();
  } catch (e) { console.log('[bot] webhook:', e.message); }
  res.json({ ok: true });
});

// ---------- تسجيل دخول بيوزر وباسورد (للي مش معاه تليجرام) ----------
// الشارات تلاتة منفصلة، مش علم واحد: «المنشئ» لأحمد بس (وكل الناس بتشوفها)،
// وبعدها «أدمن» لباقي الأدمنية، وبعدها «مشرف» لمسؤول الدردشة.
const badgeOf = u => {
  if (!u) return '';
  if (isOwnerId(u.telegramId)) return 'creator';
  if (u.role === 'admin') return 'admin';
  if (db.settings.chatModerator && db.settings.chatModerator === u.id) return 'moderator';
  return '';
};
const pub = u => {
  const { passHash, salt, ...rest } = u;
  // avatar: القيمة الأصلية (مفتاح جاهز a1..a8 أو /api/files/<id> أو رابط https) — هي اللي
  // التطبيق بيبعتها تاني عند الحفظ. avatarUrl: رابط موقّع للعرض بس، عشان Image.network
  // مش بيبعت هيدر التوكن وكان بياخد 401.
  return { ...rest, displayName: u.displayName || u.name || '', avatar: u.avatar || '',
    avatarUrl: signLocalUrl(u.avatar || ''), badge: badgeOf(u) };
};
const normUser = v => String(v || '').trim().toLowerCase();
const userOk = v => /^[a-z0-9._-]{3,24}$/.test(v);
const hashPass = (pass, salt) => crypto.scryptSync(String(pass), salt, 64).toString('hex');
const signupOpen = () => db.settings.signupOpen !== false;

app.get('/api/auth/methods', async (req, res) => res.json({
  telegram: !!(botUsername() || await fetchBotUsername()),
  username: true,
  signup: signupOpen(),
  invite: !!String(db.settings.signupCode || '').trim(),
}));

app.post('/api/auth/register', async (req, res) => {
  await refreshDb();
  if (!signupOpen()) return res.status(403).json({ error: 'signup_closed' });
  const needCode = String(db.settings.signupCode || '').trim();
  if (needCode && String(req.body.code || '').trim() !== needCode) return res.status(403).json({ error: 'bad_invite' });
  const username = normUser(req.body.username);
  const pass = String(req.body.password || '');
  const name = String(req.body.name || '').trim();
  if (!userOk(username)) return res.status(400).json({ error: 'bad_username' });
  // اسم المالك محجوز: قبل كده الحماية كانت متعلّقة بـ OWNER_SINCE، ولو المتغير ده
  // مش متظبط كانت بتتحول لملكية لأي حد يسجّل بالاسم. دلوقتي التسجيل بيه مرفوض
  // دايماً — حساب المالك موجود أصلاً ومش متأثر، ومفيش طريق تاني ياخد الاسم.
  if (isOwnerUsername(username)) return res.status(403).json({ error: 'username_taken' });
  if (pass.length < 6) return res.status(400).json({ error: 'weak_password' });
  if (db.users.find(u => u.username && u.username === username)) return res.status(409).json({ error: 'username_taken' });
  const salt = crypto.randomBytes(16).toString('hex');
  const u = {
    id: uid(), telegramId: null, username, salt, passHash: hashPass(pass, salt),
    name: name || username, banUntil: null, createdAt: Date.now(), verified: true,
  };
  u.lastSeen = Date.now();
  try {
    await commit(d => {
      d.users = d.users || [];
      if (d.users.some(x => x.username && x.username === username)) { const e = new Error('username_taken'); e.status = 409; throw e; }
      d.users.push(u);
    });
  } catch (e) { return res.status(e.status || 500).json({ error: e.status === 409 ? 'username_taken' : 'save_failed' }); }
  refresh(u);
  res.json({ token: sign(u), user: pub(u) });
});

app.post('/api/auth/login', async (req, res) => {
  await refreshDb();
  const username = normUser(req.body.username);
  const pass = String(req.body.password || '');
  const u = db.users.find(x => x.username && x.username === username);
  if (!u || !u.passHash || !u.salt) return res.status(401).json({ error: 'bad_login' });
  const h = hashPass(pass, u.salt);
  const same = h.length === u.passHash.length && crypto.timingSafeEqual(Buffer.from(h, 'hex'), Buffer.from(u.passHash, 'hex'));
  if (!same) return res.status(401).json({ error: 'bad_login' });
  if (isBanned(u)) return res.status(403).json({ error: 'banned', banUntil: u.banUntil });
  refresh(u); u.lastSeen = Date.now();
  try { await commit(d => { const x = d.users.find(y => y.id === u.id); if (x) x.lastSeen = Date.now(); }); }
  catch (e) { console.log('[save] lastSeen:', e.message); }
  res.json({ token: sign(u), user: pub(u) });
});

const auth = async (req, res, next) => {
  try {
    const t = (req.headers.authorization || '').replace('Bearer ', '');
    const payload = jwt.verify(t, JWT_SECRET);
    let u = db.users.find(x => x.id === payload.id);
    // على Vercel النسخة بتقعد شغالة ومعاها صورة من الداتا وقت ما قامت. حساب جديد
    // بيتكتب على Upstash من النسخة اللي عملت التسجيل، فأي طلب بعده بيروح لنسخة
    // قديمة مش شايفاه ويرد 401 unauthorized — وده اللي كان بيرجّع المستخدم الجديد
    // لشاشة الدخول بعد ما حسابه اتعمل فعلاً. بنقرا الحالة من Upstash مرة ونحاول
    // تاني قبل ما نرفض؛ الرفض بعد المحاولة بس.
    if (!u) { await refreshDb(); u = db.users.find(x => x.id === payload.id); }
    // السيرفر اتعمله restart والداتا ضاعت؟ التوكن سليم، نرجّع المستخدم من بياناته بدل ما نطلب تحقق تاني
    if (!u && payload.tg) {
      u = { id: payload.id, telegramId: String(payload.tg), name: payload.n || 'user', banUntil: null, createdAt: Date.now() };
      db.users.push(u);
      commit(d => { if (!d.users.some(y => y.id === u.id)) d.users.push(u); }).catch(e => console.log('[save] restore user:', e.message));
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
// الإعدادات اللي بتطلع للمستخدم: الحقول العامة بس.
// قبل كده كان بيرجّع db.settings كله، وفيه signupCode (كود الدعوة) وchatModerator —
// يعني أي مستخدم عادي كان بيقرا كود الدعوة ويوزّعه، ويشوف مين مسؤول الدردشة.
const pubSettings = () => ({ logo: db.settings.logo || '', announcement: db.settings.announcement || '', chatOpen: db.settings.chatOpen !== false });
app.get('/api/me', auth, (req, res) => res.json({ user: pub(req.user), settings: pubSettings() }));
// ---------- البروفايل: الاسم المعروض والصورة ----------
// الصورة: مفتاح من الصور الجاهزة (a1..a8) أو رابط https (صورة تليجرام)، أو فاضي = أول حرف من الاسم.
// مفيش رفع صور للبروفايل عمداً: مش عايزين نخزّن ملفات شخصية على السيرفر.
app.get('/api/profile', auth, (req, res) => res.json(pub(req.user)));
app.put('/api/profile', auth, async (req, res) => {
  const dn = String(req.body.displayName || '').trim().slice(0, 24);
  if (dn && dn.length < 2) return res.status(400).json({ error: 'short_name' });
  // الرابط الموقّع اللي راجع من السيرفر فيه ?e=&t= — بنخزّن المسار الأصلي بس،
  // وإلا التوقيع بيكتب نفسه في البروفايل ويموت بعد ٦ ساعات.
  const av = String(req.body.avatar ?? req.user.avatar ?? '').trim().split('?')[0].slice(0, 300);
  const okAv = !av || /^a[1-8]$/.test(av) || /^https:\/\//.test(av) || /^\/api\/files\/[A-Za-z0-9_-]{1,64}$/.test(av);
  if (!okAv) return res.status(400).json({ error: 'bad_avatar' });
  if (dn) req.user.displayName = dn;
  req.user.avatar = av.slice(0, 300);
  try {
    await commit(d => {
      const x = d.users.find(y => y.id === req.user.id);
      if (x) { x.displayName = req.user.displayName; x.avatar = req.user.avatar; }
    });
  } catch (e) { return saveFail(res, e); }
  res.json(pub(req.user));
});
// ---------- تغيير كلمة السر ----------
// الحساب اللي دخل بتيليجرام ومفيش عنده باسورد: أول مرة بيحط باسورد من غير old.
app.post('/api/password', auth, async (req, res) => {
  const oldPass = String(req.body.old || '');
  const next = String(req.body.password || '');
  if (next.length < 6) return res.status(400).json({ error: 'weak_password' });
  if (req.user.passHash && req.user.salt) {
    const h = hashPass(oldPass, req.user.salt);
    const same = h.length === req.user.passHash.length && crypto.timingSafeEqual(Buffer.from(h, 'hex'), Buffer.from(req.user.passHash, 'hex'));
    if (!same) return res.status(403).json({ error: 'bad_password' });
  }
  req.user.salt = crypto.randomBytes(16).toString('hex');
  req.user.passHash = hashPass(next, req.user.salt);
  try {
    await commit(d => {
      const x = d.users.find(y => y.id === req.user.id);
      if (x) { x.salt = req.user.salt; x.passHash = req.user.passHash; }
    });
  } catch (e) { return saveFail(res, e); }
  res.json({ ok: true });
});
app.get('/api/configs', auth, async (req, res) => { await refreshForRead(); res.json(db.configs.filter(c => c.enabled !== false)); });
// السيرفر اللي تاريخ انتهائه عدّى بيختفي من قايمة المستخدم لوحده — من غير بناء ولا
// تدخل يدوي. لسه موجود في /api/admin/servers عشان الأدمن يشوفه ويجدده أو يمسحه.
const expiredSrv = (s) => {
  const e = String(s && s.expires || '').slice(0, 10);
  return !!e && e < new Date().toISOString().slice(0, 10);
};
app.get('/api/servers', auth, async (req, res) => {
  await refreshForRead();
  res.json(db.servers.filter(s => s.enabled !== false && !expiredSrv(s))); });
// ---------- سجل الأخطاء من التطبيق ----------
// التطبيق كان بيبعت هنا وكل الطلبات بترجع 404، فأي انقطاع عند المستخدم كان أعمى
// لحد ما يصدّر ملف بإيده. السجل بيتخزن في نفس قاعدة البيانات، ومحدود الحجم عشان
// مايكلّفش: آخر ٢٠٠٠ سطر و٤٠ كيلو للسطر الواحد.
const LOG_MAX = 2000;
app.post('/api/logs', auth, async (req, res) => {
  const msg = String(req.body.msg || '').slice(0, 40000);
  if (!msg.trim()) return res.status(400).json({ error: 'empty_log' });
  const entry = {
    id: uid(),
    at: Number(req.body.at) || Date.now(),
    level: ['info', 'warn', 'error'].includes(String(req.body.level)) ? String(req.body.level) : 'info',
    event: String(req.body.event || '').slice(0, 60),
    msg,
    user: req.user.username || req.user.displayName || req.user.id,
    build: Number(req.body.build) || 0,
  };
  try {
    await commit(d => {
      d.logs = d.logs || [];
      d.logs.push(entry);
      if (d.logs.length > LOG_MAX) d.logs = d.logs.slice(-LOG_MAX);
    });
  } catch (e) { return saveFail(res, e); }
  res.json({ ok: true });
});
app.get('/api/announcement', auth, (req, res) => res.json(pubSettings()));
// ---------- الدردشة: رد / تفاعلات / ملصقات ----------
// الملصقات مفاتيح ثابتة، والتطبيق بيرسمها إيموجي كبير — مفيش ملفات صور تتحمّل
// ولا حجم بيزيد في الـ APK.
const STICKERS = ['wave', 'heart', 'fire', 'laugh', 'cry', 'angry', 'cool', 'star'];
const REACTS = ['👍', '❤️', '😂', '😮', '😢', '🔥'];
const msgUser = m => db.users.find(x => x.id === m.userId) || null;
const msgPreview = m => ({ id: m.id, name: (msgUser(m) || {}).displayName || m.name || '', text: String(m.text || '').slice(0, 90), sticker: m.sticker || '' });
// الرسالة اللي بتطلع للتطبيق: بيانات المرسل من الحساب الحالي (مش من لحظة الإرسال)
// + الرد المختصر + عدّاد التفاعلات + تفاعلي أنا.
// ---------- روابط وسائط موقّعة ----------
// المشغّل (audioplayers) والمتصفح وImage.network بيفتحوا الرابط من غير أي هيدر،
// و/api/files/:id كان محمي بالتوكن فكانوا كلهم بياخدوا 401. الحل: توقيع قصير العمر
// على الرابط نفسه، بيتولّد على السيرفر ومش بيتسرّب لمستخدم تاني لأن عمره ساعات قليلة.
const MEDIA_SECRET = process.env.MEDIA_SECRET || JWT_SECRET;
function mediaSig(id, exp) {
  return crypto.createHmac('sha256', MEDIA_SECRET).update(`${id}.${exp}`).digest('hex').slice(0, 32);
}
/// لو الرابط بيشاور على ملف عندنا (/api/files/..) بنوقّعه، وإلا نسيبه زي ما هو.
function signLocalUrl(u) {
  const m = /^\/api\/files\/([^/?#]+)/.exec(String(u || ''));
  return m ? signedFileUrl(m[1]) : (u || '');
}
function signedFileUrl(id, ttlSec = 6 * 3600) {
  const exp = Date.now() + ttlSec * 1000;
  return `/api/files/${id}?e=${exp}&t=${mediaSig(id, exp)}`;
}
/// بديل الـ auth لمسارات الوسائط: توقيع صحيح = ماشي، غير كده بنرجع لليوزر العادي.
function mediaAuth(req, res, next) {
  const id = req.params.id || '';
  const e = Number(req.query.e || 0), t = String(req.query.t || '');
  if (e && t && e > Date.now() && mediaSig(id, e) === t) return next();
  return auth(req, res, next);
}

const pubMsg = (m, me) => {
  const u = msgUser(m);
  const react = m.react || {};
  const counts = {}; let mine = '';
  for (const [e, ids] of Object.entries(react)) {
    if (!Array.isArray(ids) || !ids.length) continue;
    counts[e] = ids.length;
    if (me && ids.includes(me)) mine = e;
  }
  const rep = m.reply ? db.messages.find(x => x.id === m.reply) : null;
  return {
    id: m.id, userId: m.userId,
    name: (u && (u.displayName || u.name)) || m.name || '',
    badge: badgeOf(u), avatar: signLocalUrl((u && u.avatar) || ''),
    text: m.text || '', at: m.at,
    att: m.att ? { ...m.att, url: signedFileUrl(m.att.id) } : null,
    sticker: m.sticker || '',
    reply: rep ? msgPreview(rep) : null, react: counts, mine,
  };
};
app.get('/api/chat', auth, (req, res) => res.json(db.messages.slice(-100).map(m => pubMsg(m, req.user.id))));
// إشعارات للجميع (الأحدث أولاً)
app.get('/api/notices', auth, (req, res) => res.json((db.notices || []).slice(-50).reverse()));
// ملفات بايثون (للمستخدمين والأدمن) — كان ناقص وده سبب رسالة "الميزة مش موجودة على السيرفر"
// قايمة السكريبتات بقت لكل المستخدمين، لكن الكود نفسه مش بيتبعت لحد مش أدمن:
// التطبيق بيشغّل الملف على تليفونه، مش على السيرفر، فمحتاج الكود وقت التشغيل بس
// (من /api/scripts/:id/code) — ومن غير ما يتعرض في الواجهة.
app.get('/api/scripts', auth, (req, res) => {
  const list = (db.scripts || []).slice().sort((a, b) => (b.at || 0) - (a.at || 0));
  const isAdmin = req.user.role === 'admin';
  res.json(list.map(sc => isAdmin ? sc : {
    id: sc.id, name: sc.name, desc: sc.desc || '', lang: sc.lang || 'python', at: sc.at || 0,
  }));
});
// الكود: بيتسلّم للتطبيق عشان يشغّله محلياً. مش بيتعرض للمستخدم العادي في الواجهة.
// الكود نفسه للأدمن بس. المستخدم العادي بيشغّل السكريبت من /run ويشوف الخرج،
// مش بياخد الكود — ده شرط صاحبه: «ميعرفش يشوف الكود».
app.get('/api/scripts/:id/code', auth, adminOnly, (req, res) => {
  const sc = (db.scripts || []).find(x => x.id === req.params.id);
  if (!sc) return res.status(404).json({ error: 'not_found' });
  res.json({ id: sc.id, name: sc.name, code: sc.code || '', lang: sc.lang || 'python' });
});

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

app.post('/api/scripts/:id/run', auth, async (req, res) => {
  if (!PY_EXEC) return res.status(503).json({ error: 'script_run_disabled' });
  const sc = (db.scripts || []).find(s => s.id === req.params.id);
  if (!sc) return res.status(404).json({ error: 'not_found' });
  // على فيرسل مفيش بايثون في runtime الـ Node، فالتشغيل بيتم في دالة بايثون منفصلة.
  // العميل بيبعت الـ id بس، والدالة هي اللي بتقرا الكود من قاعدة البيانات وتشغّله
  // وترجّع الخرج — يعني الكود مش بيمر على العميل في أي لحظة.
  if (process.env.VERCEL || process.env.PY_REMOTE === '1') {
    try {
      const r = await fetch('https://' + req.headers.host + '/api/py/run', {
        method: 'POST',
        headers: { 'content-type': 'application/json', authorization: req.headers.authorization || '' },
        body: JSON.stringify({ id: sc.id }),
      });
      const j = await r.json().catch(() => ({}));
      if (!r.ok) return res.status(r.status).json(j);
      return res.json(j);
    } catch (e) {
      return res.status(502).json({ error: 'script_runner_unreachable: ' + e.message });
    }
  }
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
app.get('/api/scripts/run/:runId', auth, adminOnly, (req, res) => {
  const r = ownRun(req, res);
  if (!r) return;
  const since = Math.max(0, Math.min(Number(req.query.since) || 0, r.text.length));
  res.json({ seq: r.text.length, text: r.text.slice(since), done: r.done, exit: r.exit, report: r.done ? r.report : [] });
});

app.delete('/api/scripts/run/:runId', auth, adminOnly, (req, res) => {
  const r = ownRun(req, res);
  if (!r) return;
  if (!r.done && r.proc) { r.cancelled = true; try { r.proc.kill('SIGKILL'); } catch (_) {} }
  res.json({ ok: true });
});
// الدردشة مقفولة؟ الأدمن بس يقدر يكتب وقتها
const chatBlocked = req => db.settings.chatOpen === false && req.user.role !== 'admin';
app.post('/api/chat', auth, async (req, res) => {
  if (chatBlocked(req)) return res.status(403).json({ error: 'chat_closed' });
  const text = String(req.body.text || '').slice(0, 500).trim();
  const sticker = STICKERS.includes(req.body.sticker) ? req.body.sticker : '';
  if (!text && !sticker) return res.status(400).json({ error: 'empty' });
  // الرد: بنتأكد إن الرسالة اللي بيرد عليها موجودة فعلاً
  const replyTo = req.body.replyTo ? String(req.body.replyTo) : '';
  const reply = replyTo && db.messages.some(x => x.id === replyTo) ? replyTo : '';
  const m = { id: uid(), userId: req.user.id, name: req.user.name, role: req.user.role,
    text, sticker, reply, react: {}, at: Date.now() };
  try {
    await commit(d => {
      d.messages = d.messages || [];
      d.messages.push(m);
      if (d.messages.length > 500) d.messages.shift();
    });
  } catch (e) { return saveFail(res, e); }
  res.json(pubMsg(m, req.user.id));
});
// تفاعل: بيضيف أو بيشيل تفاعل المستخدم على الرسالة (تفاعل واحد لكل مستخدم لكل رسالة)
app.post('/api/chat/:id/react', auth, async (req, res) => {
  if (chatBlocked(req)) return res.status(403).json({ error: 'chat_closed' });
  const emoji = String(req.body.emoji || '');
  if (!REACTS.includes(emoji)) return res.status(400).json({ error: 'bad_emoji' });
  const m = db.messages.find(x => x.id === req.params.id);
  if (!m) return res.status(404).json({ error: 'not_found' });
  m.react = m.react || {};
  // نشيل تفاعله القديم من أي إيموجي تاني الأول
  for (const k of Object.keys(m.react)) {
    if (Array.isArray(m.react[k])) m.react[k] = m.react[k].filter(id => id !== req.user.id);
    if (Array.isArray(m.react[k]) && !m.react[k].length) delete m.react[k];
  }
  const had = (m.react[emoji] || []).includes(req.user.id);
  if (had) {
    m.react[emoji] = (m.react[emoji] || []).filter(id => id !== req.user.id);
    if (!m.react[emoji].length) delete m.react[emoji];
  } else {
    if (Object.keys(m.react).length >= 6 && !m.react[emoji]) return res.status(400).json({ error: 'too_many' });
    m.react[emoji] = [...(m.react[emoji] || []), req.user.id];
  }
  try {
    await commit(d => {
      const t = (d.messages || []).find(x => x.id === m.id);
      if (t) t.react = m.react;
    });
  } catch (e) { return saveFail(res, e); }
  res.json(pubMsg(m, req.user.id));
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
  // على Vercel مفيش ديسك دائم: الكتابة جوه مجلد الدالة بترمي EROFS،
  // فالصور والتسجيلات كانت بترجع 500 («فشل الرفع») والنص بيمشي عادي لأنه JSON.
  // الحل: الملفات الصغيرة في Redis (نفس قاعدة البيانات)، والكبيرة رسالة مفهومة.
  if (UURL && buf.length <= 900 * 1024) {
    const r = await redis(['SET', 'shadow_file:' + id, buf.toString('base64')]);
    if (r && r.error) throw new Error(r.error);
    return { store: 'redis' };
  }
  fs.mkdirSync(UP_DIR, { recursive: true });
  fs.writeFileSync(path.join(UP_DIR, id), buf);
  return { store: 'disk' };
}
// حد رفع لكل مستخدم في الساعة: من غير كده 600 طلب في الدقيقة × 16 ميجا = تخزين بيتاكل في دقايق
const uploadLog = new Map();
const uploadAllowed = (id) => {
  const now = Date.now();
  const arr = (uploadLog.get(id) || []).filter(t => now - t < 3600e3);
  if (arr.length >= 20) { uploadLog.set(id, arr); return false; }
  arr.push(now); uploadLog.set(id, arr); return true;
};
app.post('/api/chat/upload', auth, express.raw({ type: () => true, limit: '16mb' }), async (req, res) => {
  if (chatBlocked(req)) return res.status(403).json({ error: 'chat_closed' });
  if (!uploadAllowed(req.user.id)) return res.status(429).json({ error: 'too_many_uploads' });
  try {
    const buf = req.body;
    if (!Buffer.isBuffer(buf) || !buf.length) return res.status(400).json({ error: 'الملف فاضي' });
    const kind = ['image', 'audio', 'file'].includes(req.query.kind) ? req.query.kind : 'file';
    const fileName = String(req.query.name || 'file').replace(/[\\/\r\n]/g, '_').slice(0, 100);
    const mime = String(req.headers['x-mime'] || 'application/octet-stream').slice(0, 100);
    if (!(STORAGE_CHAT && BOT) && buf.length > 900 * 1024) {
      return res.status(413).json({ error: 'الملف أكبر من الحد الحالي (٩٠٠ كيلو). جرّب صورة أصغر أو ابعت الكلام نص.' });
    }
    const fid = uid();
    const stored = await storeFile(fid, buf, fileName, mime);
    const m = { id: uid(), userId: req.user.id, name: req.user.name, role: req.user.role, text: String(req.query.caption || '').slice(0, 300), at: Date.now(),
      att: { id: fid, kind, name: fileName, size: buf.length, mime, ...stored } };
    try {
      await commit(d => {
        d.messages = d.messages || [];
        d.messages.push(m);
        if (d.messages.length > 500) d.messages.shift();
      });
    } catch (e) { return saveFail(res, e); }
    res.json(m);
  } catch (e) { res.status(500).json({ error: 'فشل الرفع: ' + e.message }); }
});
app.get('/api/files/:id', mediaAuth, async (req, res) => {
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
    if (a.store === 'redis') {
      const r = await redis(['GET', 'shadow_file:' + a.id]);
      const b64 = r && r.result;
      if (!b64) return res.status(404).end();
      return res.send(Buffer.from(b64, 'base64'));
    }
    const f = path.join(UP_DIR, a.id);
    if (!fs.existsSync(f)) return res.status(404).end();
    fs.createReadStream(f).on('error', () => { try { res.destroy(); } catch (_) {} }).pipe(res);
  } catch { res.status(500).end(); }
});
app.delete('/api/chat/:id', auth, async (req, res) => {
  const gone = db.messages.find(m => m.id === req.params.id);
  if (!gone) return res.status(404).end();
  // الأدمن ومسؤول الدردشة يمسحوا أي رسالة، والعضو يمسح رسالته هو
  if (req.user.role !== 'admin' && db.settings.chatModerator !== req.user.id && gone.userId !== req.user.id) return res.status(403).end();
  if (gone && gone.att && gone.att.store === 'disk') fs.unlink(path.join(UP_DIR, gone.att.id), () => {});
  try { await commit(d => { d.messages = (d.messages || []).filter(m => m.id !== req.params.id); }); }
  catch (e) { return saveFail(res, e); }
  res.json({ ok: true });
});

// ---------- مراجعة الكود بالـ AI (متوافق مع OpenAI) ----------
// المفتاح على السيرفر بس — التطبيق عمره ما يشوفه. المزوّد بيتحدد من الـ env:
// AI_BASE_URL (مثال https://api.openai.com/v1) و AI_API_KEY و AI_MODEL.
// من غيرهم الميزة مقفولة وبتقول للمستخدم إنها مش متظبطة، مش بتفشل بغموض.
// المفتاح ممكن يتحدد من لوحة الأدمن (بيتخزن على السيرفر بس ومش بيرجع للتطبيق أبداً)،
// وإلا من الـ env. اللي في اللوحة بيكسب عشان صاحب المشروع يقدر يغيّره من غير نشر.
const aiCfg = () => {
  const st = (db.settings || {});
  return {
    base: String(st.aiBase || process.env.AI_BASE_URL || '').replace(/\/+$/, ''),
    key: String(st.aiKey || process.env.AI_API_KEY || ''),
    model: String(st.aiModel || process.env.AI_MODEL || 'gpt-4o-mini'),
  };
};
const aiHits = new Map();
const aiAllowed = id => {
  const now = Date.now();
  const arr = (aiHits.get(id) || []).filter(t => now - t < 3600e3);
  if (arr.length >= 20) { aiHits.set(id, arr); return false; }
  arr.push(now); aiHits.set(id, arr); return true;
};
// ---------- طلبات مراجعة من صاحب التطبيق (بدل مفتاح API) ----------
// الأدمن بيطلب مراجعة، والطلب بيتخزن بحالة، ووكيل عندنا بيقراه ويكتب النتيجة.
// الطلب مش بينفّذ أي حاجة لوحده: التطبيق بيقرا الحالة والنتيجة بس.
app.post('/api/admin/review-request', auth, adminOnly, async (req, res) => {
  const note = String(req.body.note || '').slice(0, 1000);
  const r = { id: uid(), userId: req.user.id, name: req.user.name || '', note,
    at: Date.now(), status: 'waiting', result: '' };
  try {
    await commit(d => {
      d.reviews = d.reviews || [];
      d.reviews.push(r);
      if (d.reviews.length > 50) d.reviews.shift();
    });
  } catch (e) { return saveFail(res, e); }
  res.json(r);
});
// ---------- وكيل المراجعة: مفتاح سري من البيئة، صلاحية ضيقة جداً ----------
// يقدر يعمل حاجتين بس: يشوف الطلبات اللي حالتها waiting، ويكتب حالة/نتيجة لطلب واحد.
// مفيش قراءة مستخدمين ولا كونفجات ولا سكريبتات، ومفيش إنشاء أو حذف.
// ولو السري مش متظبط، الراوت بيرفض كل حاجة (نفس غلطة ويب هوك تيليجرام قبل كده).
const REVIEW_KEY = String(process.env.REVIEW_AGENT_KEY || '');
const reviewAuth = (req, res, next) => {
  if (!REVIEW_KEY) return res.status(503).json({ error: 'agent_key_not_set' });
  const got = String(req.headers['x-review-key'] || '');
  const a = Buffer.from(got), b = Buffer.from(REVIEW_KEY);
  if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) return res.status(401).json({ error: 'unauthorized' });
  next();
};
app.get('/api/agent/reviews', reviewAuth, (req, res) => {
  const open = (db.reviews || []).filter(r => r.status === 'waiting');
  console.log('[agent] list waiting reviews:', open.length);
  res.json(open);
});
app.put('/api/agent/review/:id', reviewAuth, async (req, res) => {
  const st = String(req.body.status || '');
  const result = req.body.result != null ? String(req.body.result).slice(0, 40000) : null;
  let r;
  try {
    r = await commit(d => {
      const x = (d.reviews || []).find(y => y.id === req.params.id);
      if (!x) return null;
      if (['waiting', 'running', 'done'].includes(st)) x.status = st;
      if (result != null) x.result = result;
      return x;
    });
  } catch (e) { return saveFail(res, e); }
  if (!r) return res.status(404).json({ error: 'not_found' });
  console.log('[agent] review', r.id, '->', r.status);
  res.json({ id: r.id, status: r.status });
});

app.get('/api/admin/review-requests', auth, adminOnly, (req, res) =>
  res.json((db.reviews || []).slice().reverse()));
app.get('/api/admin/review-request/:id', auth, adminOnly, (req, res) => {
  const r = (db.reviews || []).find(x => x.id === req.params.id);
  if (!r) return res.status(404).json({ error: 'not_found' });
  res.json(r);
});
app.put('/api/admin/review-request/:id', auth, adminOnly, async (req, res) => {
  const st = String(req.body.status || '');
  const result = req.body.result != null ? String(req.body.result).slice(0, 40000) : null;
  let r;
  try {
    r = await commit(d => {
      const x = (d.reviews || []).find(y => y.id === req.params.id);
      if (!x) return null;
      if (['waiting', 'running', 'done'].includes(st)) x.status = st;
      if (result != null) x.result = result;
      return x;
    });
  } catch (e) { return saveFail(res, e); }
  if (!r) return res.status(404).json({ error: 'not_found' });
  res.json(r);
});

// كود السيرفر نفسه للأدمن، عشان زر المراجعة يقدر يراجع السيرفر مش السكريبتات بس.
// بيرجع ملف الدالة اللي شغالة دلوقتي، ومفيش أي حاجة تانية.
app.get('/api/admin/source', auth, adminOnly, (req, res) => {
  try {
    const src = fs.readFileSync(__filename, 'utf8');
    res.json({ file: path.basename(__filename), code: src.slice(0, 400000) });
  } catch (e) { res.status(500).json({ error: 'read_failed' }); }
});
app.get('/api/ai/status', auth, adminOnly, (req, res) => {
  const c = aiCfg();
  const on = !!(c.base && c.key);
  res.json({ ready: on, model: on ? c.model : '', host: on ? c.base.replace(/^https?:\/\//, '') : '', fromPanel: !!(db.settings || {}).aiKey });
});
// مفتاح الذكاء الاصطناعي من لوحة الأدمن: بيتخزن على السيرفر، ومش بيرجع أبداً —
// الرد بيقول متظبط ولا لأ بس.
app.post('/api/admin/ai', auth, adminOnly, async (req, res) => {
  db.settings = db.settings || {};
  const key = String(req.body.key || '').trim();
  const base = String(req.body.base || '').trim();
  const model = String(req.body.model || '').trim();
  try {
    await commit(d => {
      d.settings = d.settings || {};
      if (key) d.settings.aiKey = key.slice(0, 300);
      if (base) d.settings.aiBase = base.replace(/\/+$/, '').slice(0, 300);
      if (model) d.settings.aiModel = model.slice(0, 100);
      if (req.body.clear === true) delete d.settings.aiKey;
    });
  } catch (e) { return saveFail(res, e); }
  const c = aiCfg();
  res.json({ ready: !!(c.base && c.key), model: c.model, host: c.base.replace(/^https?:\/\//, ''), fromPanel: !!db.settings.aiKey });
});
app.post('/api/ai/review', auth, adminOnly, async (req, res) => {
  const cfg = aiCfg();
  if (!(cfg.base && cfg.key)) return res.status(503).json({ error: 'ai_not_configured' });
  // ٢٠ ألف حرف مكانوش بيخلصوا في ٦٠ ثانية (حد الدالة على Vercel) فالطلب كان بيموت.
  const code = String(req.body.code || '').slice(0, 8000);
  const lang = String(req.body.lang || '').slice(0, 30);
  const note = String(req.body.note || '').slice(0, 500);
  if (code.trim().length < 10) return res.status(400).json({ error: 'empty_code' });
  // الحارس بتاعنا: بعد ٢٠ طلب في الساعة بنقول «المراجعة واخدة وقت» بدل رمز إنجليزي
  // المستخدم مش فاهمه. الرقم ده مش خطأ في الكود، ده حد معدل الطلبات.
  if (!aiAllowed(req.user.id)) return res.status(429).json({ error: 'review_slow' });
  const sys = 'انت مراجع كود خبير. راجع الكود اللي هيوصلك ورد بالمصري وباختصار: '
    + '(1) أخطاء فعلية تمنع الشغل، (2) ثغرات أمنية، (3) مشاكل أداء، (4) تحسينات مهمة. '
    + 'لكل نقطة: السطر والسبب والإصلاح المطلوب. لو الكود سليم قول كده بصراحة وبلاش تلفيق ملاحظات.';
  const userMsg = (lang ? 'اللغة: ' + lang + '\n' : '') + (note ? 'ملاحظة من صاحب الكود: ' + note + '\n' : '')
    + '\nالكود:\n```\n' + code + '\n```';
  try {
    const r = await fetch(cfg.base + '/chat/completions', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + cfg.key },
      body: JSON.stringify({
        model: cfg.model,
        messages: [{ role: 'system', content: sys }, { role: 'user', content: userMsg }],
        temperature: 0.2,
      }),
      // ٤٥ ثانية: أقل من حد الدالة (٦٠) عشان نقدر نرد برسالة مفهومة بدل ما الطلب يتقتل من المنصة.
      signal: AbortSignal.timeout(45000),
    });
    const j = await r.json().catch(() => null);
    if (!r.ok) {
      const why = (j && (j.error && j.error.message)) || ('http ' + r.status);
      return res.status(502).json({ error: 'ai_failed', detail: String(why).slice(0, 200) });
    }
    const text = j && j.choices && j.choices[0] && j.choices[0].message && j.choices[0].message.content;
    if (!text) return res.status(502).json({ error: 'ai_empty' });
    res.json({ text: String(text).slice(0, 20000), model: cfg.model });
  } catch (e) {
    const name = String((e && e.name) || '');
    if (name === 'TimeoutError' || name === 'AbortError') {
      return res.status(504).json({ error: 'ai_timeout', detail: 'الموديل أخد وقت أكتر من ٤٥ ثانية' });
    }
    res.status(502).json({ error: 'ai_failed', detail: String(e.message || e).slice(0, 200) });
  }
});

// ---------- زرع سيرفر متحقق منه ----------
// حساب اتعمل من الموقع بتاريخ 2026-12-26 وصالح لحد 2026-12-30 (حسابات المزوّد ٤ أيام).
// بيضاف مرة واحدة بس: لو فيه كونفج بنفس العنوان، مفيش أي كتابة.
// السيرفرات المجانية: كانت مدمجة في الـ APK (اليوزر والباسورد بيتقروا من الملف
// التنفيذي)، وبقت هنا في قايمة الأدمن. تجديدها بقى تعديل في الداشبورد مش بناء.
// `expires` بيخلي السيرفر يختفي من قايمة المستخدم لوحده بعد تاريخ الانتهاء.
// القايمة دي كانت بترجّع سيرفرات مجانية قديمة (ألمانيا/بولندا/إنجلترا) أول ما
// السيرفر يعيد التشغيل، فكانت بترجع تظهر في قايمة المستخدم بعد ما اتشالت.
// اتفرّغت 2027-01-02: السيرفرات بقت تتضاف من لوحة الأدمن بس.
const SEED_SRVS = [];
function seedServer() {
  if (!dbLoaded) return;
  try {
    db.configs = db.configs || []; db.servers = db.servers || [];
    for (const S of SEED_SRVS) {
      const key = String(S.address || '') + '|' + String(S.user || '');
      if (db.configs.some(c => String(c.address || '') + '|' + String(c.sshUser || '') === key)) continue;
      const c = {
        id: uid(), enabled: true, name: S.name, category: 'ssh', protocol: 'ssh',
        address: S.address, port: S.port, mode: 'ssl', sni: S.sni,
        sshUser: S.user, sshPass: S.pass, at: Date.now(),
      };
      if (S.expires) c.expires = S.expires;
      c.link = buildLink(c);
      db.configs.push(c);
      if (!db.servers.some(x => String(x.host || '') + '|' + String(x.user || '') === key)) {
        const row = { id: uid(), enabled: true, name: S.name, host: S.address,
          port: S.port, user: S.user, pass: S.pass, sni: S.sni,
          mode: 'ssl', at: Date.now() };
        if (S.expires) row.expires = S.expires;
        db.servers.push(row);
      }
      console.log('[seed] تم زرع سيرفر ' + S.address + ' (' + S.name + ')');
    }
    save();
  } catch (e) { console.log('[seed] فشل:', e.message); }
}

// ---------- أدمين ----------
const A = express.Router(); A.use(auth, adminOnly); app.use('/api/admin', A);
// ---------- رفع الـ APK من لوحة الأدمن: بيقرا الإصدار الحقيقي ويخدمه على /download ----------
A.get('/apk', (req, res) => { const i = apkInfo(); res.json({ ...i, url: '/download', expectPackage: APP_PACKAGE }); });

// سجل الأخطاء المرفوع من التطبيقات — الأحدث الأول
A.get('/logs', (req, res) => res.json((db.logs || []).slice().reverse().slice(0, 500)));
A.delete('/logs', async (req, res) => { try { await commit(d => { d.logs = []; }); } catch (e) { return saveFail(res, e); } res.json({ ok: true }); });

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
    ghReset();   // عشان السحب من GitHub ما يلمسش الملف المرفوع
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

// ---------- مسح الحسابات الخاملة ----------
// القاعدة: أي حساب آخر ظهور له (lastSeen) أقدم من IDLE_DAYS يوم بيتشال — إلا المالك
// وأي أدمن (adminIds أو ADMIN_TELEGRAM_IDS أو role=admin). الحساب اللي مالوش lastSeen
// خالص بيتقاس بتاريخ إنشائه. المسح التلقائي مقفول لحد ما الأدمن يفتحه من اللوحة،
// واللوحة بتعرض القطع والعدد والقايمة قبل أي حذف.
const IDLE_DAYS = 10;
const idleCutoff = () => Date.now() - IDLE_DAYS * 86400e3;
const isProtectedUser = u => { const r = refresh(u); return r.isOwner === true || r.role === 'admin'; };
const idleCandidates = () => (db.users || []).filter(u => {
  if (isProtectedUser(u)) return false;
  const seen = Number(u.lastSeen || u.createdAt || 0);
  return seen > 0 && seen < idleCutoff();
});
A.get('/prune', (req, res) => {
  const c = idleCandidates();
  res.json({
    days: IDLE_DAYS, cutoff: idleCutoff(), auto: db.settings.pruneAuto === true,
    count: c.length, total: (db.users || []).length,
    users: c.slice(0, 300).map(u => ({ id: u.id, username: u.username || '', name: u.name || '', lastSeen: Number(u.lastSeen || 0), createdAt: Number(u.createdAt || 0) })),
  });
});
A.post('/prune', async (req, res) => {
  let before = 0, left = 0;
  try {
    await commit(d => {
      before = (d.users || []).length;
      const cut = idleCutoff();
      d.users = (d.users || []).filter(u => {
        if (refresh(u).isOwner || roleOf(u.telegramId) === 'admin') return true;
        const seen = Number(u.lastSeen || u.createdAt || 0);
        return !(seen > 0 && seen < cut);
      });
      left = d.users.length;
    });
  } catch (e) { return saveFail(res, e); }
  res.json({ deleted: before - left, left, days: IDLE_DAYS });
});
A.post('/prune/auto', async (req, res) => {
  const on = req.body && req.body.on === true;
  try { await commit(d => { d.settings = d.settings || {}; d.settings.pruneAuto = on; }); }
  catch (e) { return saveFail(res, e); }
  res.json({ auto: on });
});
// بيدور لوحده مرة كل ٦ ساعات، وبس لو الأدمن فعّله. بيتمسح اللي عدّى ١٠ أيام فعلاً.
let lastAutoPrune = 0;
const maybeAutoPrune = async () => {
  try {
    if ((db.settings || {}).pruneAuto !== true) return;
    if (Date.now() - lastAutoPrune < 6 * 3600e3) return;
    lastAutoPrune = Date.now();
    const v = idleCandidates();
    if (!v.length) return;
    const ids = new Set(v.map(u => u.id));
    await commit(d => { d.users = (d.users || []).filter(u => !ids.has(u.id)); });
  } catch (_) {}
};
A.get('/stats', (req, res) => res.json({
  users: db.users.length, admins: db.users.filter(u => roleOf(u.telegramId) === 'admin').length,
  banned: db.users.filter(isBanned).length, configs: db.configs.length, servers: db.servers.length, hosts: db.hosts.length,
  online: db.users.filter(u => Date.now() - (u.lastSeen || 0) < 5 * 60e3).length }));
A.get('/users', (req, res) => res.json(db.users.map(u => ({ ...pub(u), role: roleOf(u.telegramId), isOwner: isOwnerId(u.telegramId) }))));
const ownerOnly = (req, res, next) => req.user.isOwner ? next() : res.status(403).json({ error: 'للأدمن الأساسي فقط' });
A.get('/admins', ownerOnly, (req, res) => res.json({ owner: OWNER, admins: db.adminIds.map(id => { const u = db.users.find(x => x.telegramId === id); return { telegramId: id, name: u ? u.name : null }; }) }));
A.post('/admins', ownerOnly, async (req, res) => {
  const id = String(req.body.telegramId || '').trim();
  if (!/^\d{5,15}$/.test(id)) return res.status(400).json({ error: 'الـ ID لازم يكون أرقام فقط' });
  if (id === OWNER || db.adminIds.includes(id)) return res.status(409).json({ error: 'الشخص ده أدمن بالفعل' });
  try { await commit(d => { d.adminIds = d.adminIds || []; if (!d.adminIds.includes(id)) d.adminIds.push(id); }); }
  catch (e) { return saveFail(res, e); }
  res.json({ ok: true }); });
A.delete('/admins/:id', ownerOnly, async (req, res) => {
  if (req.params.id === OWNER) return res.status(400).json({ error: 'مينفعش تشيل الأدمن الأساسي' });
  try { await commit(d => { d.adminIds = (d.adminIds || []).filter(x => x !== req.params.id); }); }
  catch (e) { return saveFail(res, e); }
  res.json({ ok: true }); });
A.post('/users/:id/ban', async (req, res) => {
  const u = db.users.find(x => x.id === req.params.id); if (!u) return res.status(404).end();
  // refresh(u) بيحسب isOwner بالـ ID وباليوزر — قبل كده المالك اللي داخل باليوزر
  // (تليجرام ID فاضي) كان ممكن يتحظر من أدمن تاني.
  if (refresh(u).isOwner || (roleOf(u.telegramId) === 'admin' && !req.user.isOwner)) return res.status(403).json({ error: 'مينفعش تحظر أدمن' });
  const hours = Number(req.body && req.body.hours);
  // hours غلط كان بيعمل Date.now()+NaN = NaN، والحظر كان بيتجاهل من غير أي رسالة
  if (req.body && req.body.hours !== undefined && req.body.hours !== null && req.body.hours !== '' && !(Number.isFinite(hours) && hours > 0))
    return res.status(400).json({ error: 'hours لازم يكون رقم أكبر من صفر' });
  const until = Number.isFinite(hours) && hours > 0 ? Date.now() + hours * 3600e3 : 'perm';
  let tu;
  try { tu = await commit(d => { const x = d.users.find(y => y.id === req.params.id); if (x) x.banUntil = until; return x; }); }
  catch (e) { return saveFail(res, e); }
  if (!tu) return res.status(404).end();
  res.json(pub(tu)); });
A.post('/users/:id/unban', async (req, res) => {
  let u;
  try { u = await commit(d => { const x = d.users.find(y => y.id === req.params.id); if (x) x.banUntil = null; return x; }); }
  catch (e) { return saveFail(res, e); }
  if (!u) return res.status(404).end();
  res.json(pub(u)); });
// الحفظ هنا متزامن (flushNow) قبل الرد: التطبيق بيقرا الملف تاني بعد الحفظ،
// ولو الرد سبق الكتابة بيرجع بالقيم القديمة حتى لو التعديل اتحفظ بعدين.
const saveFail = (res, e) => res.status(500).json({ error: 'save_failed', detail: String(e && e.message || e) });
for (const key of ['configs', 'servers', 'hosts']) {
  A.get('/' + key, async (req, res) => { await refreshForRead(0); res.json(db[key]); });
  A.post('/' + key, async (req, res) => {
    const it = { id: uid(), enabled: true, at: Date.now(), ...req.body };
    if (key === 'configs') { it.port = Number(it.port) || (it.protocol === 'ssh' ? 22 : 443); it.link = buildLink(it); }
    try { await commit(d => { d[key] = d[key] || []; d[key].push(it); }); } catch (e) { return saveFail(res, e); }
    res.json(it); });
  A.put('/' + key + '/:id', async (req, res) => {
    let saved;
    try {
      saved = await commit(d => {
        d[key] = d[key] || [];
        const i = d[key].findIndex(x => x.id === req.params.id);
        if (i < 0) return null;
        d[key][i] = { ...d[key][i], ...req.body, id: req.params.id };
        if (key === 'configs') d[key][i].link = buildLink(d[key][i]);
        return d[key][i];
      });
    } catch (e) { return saveFail(res, e); }
    if (!saved) return res.status(404).end();
    res.json(saved); });
  A.delete('/' + key + '/:id', async (req, res) => {
    try { await commit(d => { d[key] = (d[key] || []).filter(x => x.id !== req.params.id); }); }
    catch (e) { return saveFail(res, e); }
    res.json({ ok: true }); });
}
const cleanScript = b => ({
  name: String(b.name || '').trim().slice(0, 80), desc: String(b.desc || '').trim().slice(0, 300),
  req: String(b.req || '').trim().slice(0, 300), code: String(b.code || '').slice(0, 300000),
});
A.post('/scripts', async (req, res) => {
  const x = cleanScript(req.body); if (!x.name || !x.code.trim()) return res.status(400).json({ error: 'empty' });
  const n = { id: uid(), ...x, at: Date.now(), by: req.user.name };
  try { await commit(d => { d.scripts = d.scripts || []; d.scripts.push(n); }); }
  catch (e) { return saveFail(res, e); }
  res.json({ id: n.id });
});
A.put('/scripts/:id', async (req, res) => {
  const x = cleanScript(req.body); if (!x.name || !x.code.trim()) return res.status(400).json({ error: 'empty' });
  let found = false;
  try {
    await commit(d => {
      d.scripts = d.scripts || [];
      const i = d.scripts.findIndex(y => y.id === req.params.id);
      if (i < 0) return;
      d.scripts[i] = { ...d.scripts[i], ...x, at: Date.now() };
      found = true;
    });
  } catch (e) { return saveFail(res, e); }
  if (!found) return res.status(404).json({ error: 'not found' });
  res.json({ ok: true });
});
A.delete('/scripts/:id', async (req, res) => {
  try { await commit(d => { d.scripts = (d.scripts || []).filter(x => x.id !== req.params.id); }); }
  catch (e) { return saveFail(res, e); }
  res.json({ ok: true }); });
A.post('/notices', async (req, res) => {
  const text = String(req.body.text || '').trim().slice(0, 1000); if (!text) return res.status(400).json({ error: 'empty' });
  const n = { id: uid(), text, at: Date.now(), by: req.user.name };
  try {
    await commit(d => {
      d.notices = d.notices || [];
      d.notices.push(n);
      if (d.notices.length > 200) d.notices.shift();
    });
  } catch (e) { return saveFail(res, e); }
  res.json(n);
});
A.delete('/notices/:id', async (req, res) => {
  try { await commit(d => { d.notices = (d.notices || []).filter(x => x.id !== req.params.id); }); }
  catch (e) { return saveFail(res, e); }
  res.json({ ok: true }); });
A.put('/settings', async (req, res) => {
  let out;
  try {
    out = await commit(d => {
      d.settings = d.settings || {};
      if ('chatOpen' in req.body) d.settings.chatOpen = req.body.chatOpen !== false && req.body.chatOpen !== 'false';
      for (const k of ['logo', 'chatModerator', 'announcement']) if (k in req.body) d.settings[k] = req.body[k];
      return d.settings;
    });
  } catch (e) { return saveFail(res, e); }
  res.json(out); });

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
  seedServer();
  // HTTPS اختياري: ضع مسار الشهادة والمفتاح في SSL_CERT و SSL_KEY (أو شغّل خلف Cloudflare/Nginx)
  let srv = app;
  if (process.env.SSL_CERT && process.env.SSL_KEY) {
    try { srv = require('https').createServer({ cert: fs.readFileSync(process.env.SSL_CERT), key: fs.readFileSync(process.env.SSL_KEY) }, app); console.log('[ssl] HTTPS مفعّل'); }
    catch (e) { console.log('[ssl] فشل تحميل الشهادة، هيشتغل HTTP:', e.message); srv = app; }
  }
  if (process.env.VERCEL) {
    console.log('serverless mode • backend ' + BACKEND_VERSION);
    useWebhook(process.env.PUBLIC_URL).catch(e => console.log('[bot] webhook boot:', e.message));
  } else srv.listen(LISTEN_PORT, '0.0.0.0', () => { console.log('API on :' + LISTEN_PORT + ' • backend ' + BACKEND_VERSION + ' (scripts, notices, chatLock, apk)'); startBot(pending, save); });
})();

module.exports = app;
