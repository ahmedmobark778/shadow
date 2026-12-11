const _p = require('path'), _fs = require('fs');
// بيدوّر على .env في: مجلد السيرفر (استضافة Pterodactyl/Spaceify) ثم جذر المشروع. ومتغيرات لوحة الاستضافة ليها الأولوية.
for (const f of [_p.join(__dirname, '..', '.env'), _p.join(__dirname, '..', '..', '.env')]) {
  if (_fs.existsSync(f)) { require('dotenv').config({ path: f }); break; }
}
const express = require('express'), cors = require('cors'), jwt = require('jsonwebtoken');
const fs = require('fs'), path = require('path'), crypto = require('crypto');
const { startBot } = require('./bot');
const { PORT = 3000, JWT_SECRET = 'dev', ADMIN_TELEGRAM_IDS = '' } = process.env;
const ADMINS = ADMIN_TELEGRAM_IDS.split(',').map(s => s.trim()).filter(Boolean);

const FILE = path.join(__dirname, '..', 'data.json');
const { UPSTASH_REDIS_REST_URL: UURL, UPSTASH_REDIS_REST_TOKEN: UTOK } = process.env;
const DEFAULT_DB = { users: [], configs: [], hosts: [], servers: [], messages: [], notices: [], settings: { logo: '', chatModerator: '', announcement: '', chatOpen: true }, adminIds: [] };
let db = JSON.parse(JSON.stringify(DEFAULT_DB));
if (!UURL && fs.existsSync(FILE)) {
  try { db = { ...db, ...JSON.parse(fs.readFileSync(FILE, 'utf8')) }; }
  catch (e) { console.log('[db] data.json تالف، هبدأ بنسخة فاضية وأحتفظ بالقديم:', e.message); try { fs.copyFileSync(FILE, FILE + '.bad'); } catch {} }
}

// تخزين دائم مجاني على Upstash Redis (لو متوفر)، وإلا ملف data.json
const redis = cmd => fetch(UURL, { method: 'POST', headers: { Authorization: 'Bearer ' + UTOK, 'Content-Type': 'application/json' }, body: JSON.stringify(cmd) }).then(r => r.json());
const flush = () => UURL
  ? redis(['SET', 'shadow_db', JSON.stringify(db)]).catch(e => console.log('[save] خطأ:', e.message))
  : fs.writeFileSync(FILE, JSON.stringify(db, null, 2));
let saveTimer = null;
const save = () => { clearTimeout(saveTimer); saveTimer = setTimeout(flush, 800); };
async function loadRemote() {
  if (!UURL) return console.log('[db] ملف محلي data.json');
  const r = await redis(['GET', 'shadow_db']);
  if (r.result) db = { ...db, ...JSON.parse(r.result) };
  console.log('[db] Upstash Redis ✔ (مستخدمين: ' + db.users.length + ')');
}
process.on('SIGTERM', () => { clearTimeout(saveTimer); Promise.resolve(flush()).finally(() => process.exit(0)); });
const uid = () => crypto.randomUUID();
const pending = {};
// الاستضافات اللي على Pterodactyl بتدّي البورت في SERVER_PORT
const LISTEN_PORT = Number(process.env.SERVER_PORT || process.env.PORT || 3000);

const app = express(); app.use(cors()); app.use(express.json());
app.get('/', (req, res) => res.send('Shadow Tunnel Plus API OK'));
app.get('/api/health', (req, res) => res.json({ ok: true }));

// الهوية بالـ Telegram ID بس. الأدمن الأساسي (OWNER) من .env، وباقي الأدمنية من قائمة db.adminIds
const OWNER = String(process.env.OWNER_TELEGRAM_ID || ADMINS[0] || '').trim();
const isOwnerId = tg => !!OWNER && String(tg) === OWNER;
const roleOf = tg => (isOwnerId(tg) || db.adminIds.includes(String(tg))) ? 'admin' : 'user';
const refresh = u => { u.role = roleOf(u.telegramId); u.isOwner = isOwnerId(u.telegramId); return u; };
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
  const code = crypto.randomBytes(8).toString('hex');
  for (const k of Object.keys(pending)) if (pending[k].exp < Date.now()) delete pending[k];
  pending[code] = { exp: Date.now() + 10 * 60e3, verified: false };
  save();
  res.json({ code, botLink: `https://t.me/${process.env.TELEGRAM_BOT_USERNAME}?start=${code}` });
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
  const q = `type=${net}&security=${tls ? 'tls' : 'none'}${tls ? '&sni=' + sni : ''}&host=${host}&path=${p}${http ? '&headerType=http' : ''}`;
  if (c.protocol === 'trojan') return `trojan://${c.uuid}@${c.address}:${port}?${q}#${encodeURIComponent(c.name)}`;
  return `vless://${c.uuid}@${c.address}:${port}?${q}&encryption=none#${encodeURIComponent(c.name)}`;
}

// ---------- مستخدم ----------
app.get('/api/me', auth, (req, res) => res.json({ user: req.user, settings: db.settings }));
app.get('/api/configs', auth, (req, res) => res.json(db.configs.filter(c => c.enabled !== false)));
app.get('/api/servers', auth, (req, res) => res.json(db.servers.filter(s => s.enabled !== false)));
app.get('/api/announcement', auth, (req, res) => res.json(db.settings));
app.get('/api/chat', auth, (req, res) => res.json(db.messages.slice(-100)));
// إشعارات للجميع (الأحدث أولاً)
app.get('/api/notices', auth, (req, res) => res.json((db.notices || []).slice(-50).reverse()));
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
      const gf = await fetch(`https://api.telegram.org/bot${BOT}/getFile?file_id=${a.tgFileId}`).then(x => x.json());
      if (!gf.ok) return res.status(502).end();
      const r = await fetch(`https://api.telegram.org/file/bot${BOT}/${gf.result.file_path}`);
      return res.send(Buffer.from(await r.arrayBuffer()));
    }
    const f = path.join(UP_DIR, a.id);
    if (!fs.existsSync(f)) return res.status(404).end();
    fs.createReadStream(f).pipe(res);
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
A.get('/stats', (req, res) => res.json({
  users: db.users.length, admins: db.users.filter(u => roleOf(u.telegramId) === 'admin').length,
  banned: db.users.filter(isBanned).length, configs: db.configs.length, servers: db.servers.length, hosts: db.hosts.length,
  online: db.users.filter(u => Date.now() - (u.lastSeen || 0) < 5 * 60e3).length }));
A.get('/users', (req, res) => res.json(db.users.map(u => ({ ...u, role: roleOf(u.telegramId), isOwner: isOwnerId(u.telegramId) }))));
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
  u.banUntil = req.body.hours ? Date.now() + Number(req.body.hours) * 3600e3 : 'perm'; save(); res.json(u); });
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

loadRemote().catch(e => console.log('[db] فشل التحميل:', e.message)).then(() => {
  Object.assign(pending, db.pending || {}); db.pending = pending;
  app.listen(LISTEN_PORT, '0.0.0.0', () => { console.log('API on :' + LISTEN_PORT); startBot(pending, save); });
});
