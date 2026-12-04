// node scripts/seed.js  → بيضيف سيرفر وكونفجات تجريبية (بيانات وهمية، بدّلها ببياناتك)
const fs = require('fs'), path = require('path'), crypto = require('crypto');
const F = path.join(__dirname, '..', 'data.json');
const db = fs.existsSync(F) ? JSON.parse(fs.readFileSync(F)) : { users: [], configs: [], hosts: [], servers: [], messages: [], settings: { logo: '', chatModerator: '', announcement: '' } };
const sid = crypto.randomUUID();
db.servers.push({ id: sid, enabled: true, name: 'سيرفر 1', address: 'example.com', port: 443, type: 'xray' });
db.hosts.push({ id: crypto.randomUUID(), name: 'شركة تجريبية', address: 'cdn.example.com' });
db.configs.push({ id: crypto.randomUUID(), enabled: true, name: 'نت - تجريبي', category: 'net', protocol: 'vless', address: 'example.com', port: 443,
  uuid: crypto.randomUUID(), host: 'cdn.example.com', sni: 'cdn.example.com', path: '/', network: 'ws', serverId: sid,
  link: 'vless://' + crypto.randomUUID() + '@example.com:443?type=ws&security=tls&sni=cdn.example.com&host=cdn.example.com&path=%2F&encryption=none#demo' });
db.settings.announcement = 'أهلاً في Shadow Terminal Plus';
fs.writeFileSync(F, JSON.stringify(db, null, 2)); console.log('seeded');
