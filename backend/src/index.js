require('dotenv').config({ path: require('path').join(__dirname, '..', '..', '.env') });
const express = require('express'), cors = require('cors'), jwt = require('jsonwebtoken');
const fs = require('fs'), path = require('path'), crypto = require('crypto');
const { startBot } = require('./bot');
const { PORT = 3000, JWT_SECRET = 'dev', ADMIN_TELEGRAM_IDS = '' } = process.env;
const ADMINS = ADMIN_TELEGRAM_IDS.split(',').map(s => s.trim()).filter(Boolean);

const FILE = path.join(__dirname, '..', 'data.json');
const { UPSTASH_REDIS_REST_URL: UURL, UPSTASH_REDIS_REST_TOKEN: UTOK } = process.env;
const DEFAULT_DB = { users: [], configs: [], hosts: [], servers: [], messages: [], settings: { logo: '', chatModerator: '', announcement: '' }, adminIds: [] };
let db = JSON.parse(JSON.stringify(DEFAULT_DB));
if (!UURL && fs.existsSync(FILE)) db = { ...db, ...JSON.parse(fs.readFileSync(FILE)) };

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

const app = express(); app.use(cors()); app.use(express.json());
app.get('/', (req, res) => res.send('Shadow Terminal Plus API OK'));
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
const sign = u => jwt.sign({ id: u.id }, JWT_SECRET, { expiresIn: '30d' });

// ---------- Auth ----------
app.post('/api/auth/start', (req, res) => {
  const code = crypto.randomBytes(8).toString('hex');
  pending[code] = { exp: Date.now() + 10 * 60e3, verified: false };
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
    const u = db.users.find(x => x.id === jwt.verify(t, JWT_SECRET).id);
    if (!u) return res.status(401).json({ error: 'no user' });
    if (isBanned(u)) return res.status(403).json({ error: 'banned', banUntil: u.banUntil });
    u.lastSeen = Date.now(); req.user = refresh(u); next();
  } catch { res.status(401).json({ error: 'unauthorized' }); }
};
const adminOnly = (req, res, next) => req.user.role === 'admin' ? next() : res.status(403).json({ error: 'admin only' });

// ---------- توليد لينك الكونفج ----------
function buildLink(c) {
  if (c.rawLink) return c.rawLink;
  const sni = c.sni || c.host || c.address, host = c.host || sni, p = encodeURIComponent(c.path || '/');
  if (c.protocol === 'vmess') {
    const j = { v: '2', ps: c.name, add: c.address, port: String(c.port), id: c.uuid, aid: '0', net: c.network || 'ws', type: 'none', host, path: c.path || '/', tls: c.tls === false ? '' : 'tls', sni };
    return 'vmess://' + Buffer.from(JSON.stringify(j)).toString('base64');
  }
  if (c.protocol === 'trojan')
    return `trojan://${c.uuid}@${c.address}:${c.port}?type=${c.network || 'ws'}&security=tls&sni=${sni}&host=${host}&path=${p}#${encodeURIComponent(c.name)}`;
  return `vless://${c.uuid}@${c.address}:${c.port}?type=${c.network || 'ws'}&security=${c.tls === false ? 'none' : 'tls'}&sni=${sni}&host=${host}&path=${p}&encryption=none#${encodeURIComponent(c.name)}`;
}

// ---------- مستخدم ----------
app.get('/api/me', auth, (req, res) => res.json({ user: req.user, settings: db.settings }));
app.get('/api/configs', auth, (req, res) => res.json(db.configs.filter(c => c.enabled !== false)));
app.get('/api/servers', auth, (req, res) => res.json(db.servers.filter(s => s.enabled !== false)));
app.get('/api/announcement', auth, (req, res) => res.json(db.settings));
app.get('/api/chat', auth, (req, res) => res.json(db.messages.slice(-100)));
app.post('/api/chat', auth, (req, res) => {
  const text = String(req.body.text || '').slice(0, 500).trim(); if (!text) return res.status(400).end();
  const m = { id: uid(), userId: req.user.id, name: req.user.name, role: req.user.role, text, at: Date.now() };
  db.messages.push(m); if (db.messages.length > 500) db.messages.shift(); save(); res.json(m);
});
app.delete('/api/chat/:id', auth, (req, res) => {
  if (req.user.role !== 'admin' && db.settings.chatModerator !== req.user.id) return res.status(403).end();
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
    if (key === 'configs') { it.port = Number(it.port) || 443; it.link = buildLink(it); }
    db[key].push(it); save(); res.json(it); });
  A.put('/' + key + '/:id', (req, res) => {
    const i = db[key].findIndex(x => x.id === req.params.id); if (i < 0) return res.status(404).end();
    db[key][i] = { ...db[key][i], ...req.body, id: req.params.id };
    if (key === 'configs') db[key][i].link = buildLink(db[key][i]);
    save(); res.json(db[key][i]); });
  A.delete('/' + key + '/:id', (req, res) => { db[key] = db[key].filter(x => x.id !== req.params.id); save(); res.json({ ok: true }); });
}
A.put('/settings', (req, res) => {
  for (const k of ['logo', 'chatModerator', 'announcement']) if (k in req.body) db.settings[k] = req.body[k];
  save(); res.json(db.settings); });

loadRemote().catch(e => console.log('[db] فشل التحميل:', e.message)).then(() => app.listen(PORT, () => { console.log('API on :' + PORT); startBot(pending); }));
