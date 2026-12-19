// إرسال إيميل عبر SMTP من غير أي مكتبة خارجية (net/tls من Node نفسه)
const net = require('net');
const tls = require('tls');
const os = require('os');
const { once } = require('events');

const HOST = (process.env.SMTP_HOST || '').trim();
const PORT = Number(process.env.SMTP_PORT || 587);
const USER = (process.env.SMTP_USER || '').trim();
const PASS = process.env.SMTP_PASS || '';
const FROM = (process.env.SMTP_FROM || USER).trim();
const FROM_NAME = (process.env.SMTP_FROM_NAME || 'Maro Tunnel VPN').trim();
const SECURE = process.env.SMTP_SECURE === '1' || PORT === 465;

const enabled = () => !!(HOST && FROM);

const b64 = s => Buffer.from(String(s), 'utf8').toString('base64');
const wrap76 = s => s.replace(/(.{76})/g, '$1\r\n');

function conn(socket) {
  let buf = '';
  let err = null;
  const ready = [];
  const waiters = [];
  const pump = () => {
    let i;
    while ((i = buf.indexOf('\r\n')) !== -1) {
      const line = buf.slice(0, i);
      buf = buf.slice(i + 2);
      if (line.length > 3 && line[3] === '-') continue; // رد متعدد السطور
      const w = waiters.shift();
      if (w) w.res(line); else ready.push(line);
    }
  };
  const die = e => {
    err = err || e;
    while (waiters.length) waiters.shift().rej(err);
  };
  socket.on('data', d => { buf += d.toString('utf8'); pump(); });
  socket.on('error', die);
  socket.on('close', () => die(new Error('smtp_closed')));
  return {
    write: s => socket.write(s + '\r\n'),
    next: () => (ready.length
      ? Promise.resolve(ready.shift())
      : err
        ? Promise.reject(err)
        : new Promise((res, rej) => waiters.push({ res, rej }))),
  };
}

async function send({ to, subject, text }) {
  if (!enabled()) throw new Error('smtp_not_configured');
  let socket = SECURE
    ? tls.connect({ host: HOST, port: PORT, servername: HOST })
    : net.connect({ host: HOST, port: PORT });
  socket.setTimeout(20000, () => socket.destroy(new Error('smtp_timeout')));
  await once(socket, SECURE ? 'secureConnect' : 'connect');
  let C = conn(socket);

  const expect = async (prefix, what) => {
    const line = await C.next();
    if (!String(line).startsWith(prefix)) throw new Error(`smtp_${what}: ${line}`);
    return line;
  };

  await expect('2', 'greeting');
  const helo = os.hostname() || 'localhost';
  C.write('EHLO ' + helo);
  await expect('2', 'ehlo');

  if (!SECURE) {
    C.write('STARTTLS');
    const r = await C.next();
    // لو السيرفر مش بيدعم STARTTLS نكمل عادي (بيحصل في سيرفرات محلية/تجريبية بس)
    if (String(r).startsWith('220')) {
      socket = tls.connect({ socket, servername: HOST });
      await once(socket, 'secureConnect');
      C = conn(socket);
      C.write('EHLO ' + helo);
      await expect('2', 'ehlo2');
    }
  }

  if (USER) {
    C.write('AUTH LOGIN');
    await expect('3', 'auth');
    C.write(b64(USER));
    await expect('3', 'auth_user');
    C.write(b64(PASS));
    await expect('2', 'auth_pass');
  }

  C.write(`MAIL FROM:<${FROM}>`);
  await expect('2', 'mail_from');
  C.write(`RCPT TO:<${to}>`);
  await expect('2', 'rcpt');
  C.write('DATA');
  await expect('3', 'data');

  const body = [
    `From: ${FROM_NAME ? '=?UTF-8?B?' + b64(FROM_NAME) + '?= ' : ''}<${FROM}>`,
    `To: <${to}>`,
    `Subject: =?UTF-8?B?${b64(subject)}?=`,
    `Date: ${new Date().toUTCString()}`,
    'MIME-Version: 1.0',
    'Content-Type: text/plain; charset=utf-8',
    'Content-Transfer-Encoding: base64',
    '',
    wrap76(b64(text)),
  ].join('\r\n');

  C.write(body + '\r\n.');
  await expect('2', 'body');
  C.write('QUIT');
  try { socket.end(); } catch (_) {}
  return true;
}

module.exports = { enabled, send };
