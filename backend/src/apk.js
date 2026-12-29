// قراءة بيانات APK من غير أي مكتبة خارجية: بنقرا الـ zip من الديسك بالقطع (مش الملف كله في الرام)،
// بنفك AndroidManifest.xml (صيغة أندرويد الثنائية AXML)، ونطلّع package و versionCode و versionName.
'use strict';
const fs = require('fs');
const zlib = require('zlib');

function readAt(fd, pos, len) {
  const b = Buffer.alloc(Math.max(0, len));
  const n = fs.readSync(fd, b, 0, b.length, pos);
  return b.slice(0, n);
}

function findEOCD(tail, tailStart) {
  const min = Math.max(0, tail.length - 65557);
  for (let i = tail.length - 22; i >= min; i--) {
    if (tail.readUInt32LE(i) === 0x06054b50) return tailStart + i;
  }
  return -1;
}

function readManifest(fd, fileSize) {
  const tailLen = Math.min(fileSize, 65557 + 22);
  const tailStart = fileSize - tailLen;
  const tail = readAt(fd, tailStart, tailLen);
  const eocd = findEOCD(tail, tailStart);
  if (eocd < 0) throw new Error('الملف مش APK صالح (مفيش فهرس zip)');
  const e = readAt(fd, eocd, 22);
  const count = e.readUInt16LE(10);
  const cdSize = e.readUInt32LE(12);
  const cdOff = e.readUInt32LE(16);
  if (cdSize > 8 * 1024 * 1024) throw new Error('فهرس zip كبير بشكل غريب');
  const cd = readAt(fd, cdOff, cdSize);
  let p = 0;
  for (let i = 0; i < count && p + 46 <= cd.length; i++) {
    if (cd.readUInt32LE(p) !== 0x02014b50) break;
    const method = cd.readUInt16LE(p + 10);
    const compSize = cd.readUInt32LE(p + 20);
    const nameLen = cd.readUInt16LE(p + 28);
    const extraLen = cd.readUInt16LE(p + 30);
    const commentLen = cd.readUInt16LE(p + 32);
    const localOff = cd.readUInt32LE(p + 42);
    const name = cd.slice(p + 46, p + 46 + nameLen).toString('utf8');
    if (name === 'AndroidManifest.xml') {
      const lh = readAt(fd, localOff, 30);
      if (lh.length < 30 || lh.readUInt32LE(0) !== 0x04034b50) throw new Error('ترويسة AndroidManifest.xml تالفة');
      const lNameLen = lh.readUInt16LE(26), lExtraLen = lh.readUInt16LE(28);
      const raw = readAt(fd, localOff + 30 + lNameLen + lExtraLen, compSize);
      if (method === 0) return raw;
      if (method === 8) return zlib.inflateRawSync(raw);
      throw new Error('طريقة ضغط مش مدعومة: ' + method);
    }
    p += 46 + nameLen + extraLen + commentLen;
  }
  return null;
}

function parseStringPool(b, start) {
  const headerSize = b.readUInt16LE(start + 2);
  const count = b.readUInt32LE(start + 8);
  const flags = b.readUInt32LE(start + 16);
  const stringsStart = b.readUInt32LE(start + 20);
  const utf8 = (flags & 0x100) !== 0;
  const out = [];
  for (let i = 0; i < count; i++) {
    let q = start + stringsStart + b.readUInt32LE(start + headerSize + i * 4);
    try {
      if (utf8) {
        let n = b[q++]; if (n & 0x80) q++;                    // طول الحروف (مش محتاجينه)
        let len = b[q++]; if (len & 0x80) len = ((len & 0x7f) << 8) | b[q++];
        out.push(b.slice(q, q + len).toString('utf8'));
      } else {
        let len = b.readUInt16LE(q);
        if (len & 0x8000) { len = ((len & 0x7fff) << 16) | b.readUInt16LE(q + 2); q += 4; } else q += 2;
        out.push(b.slice(q, q + len * 2).toString('utf16le'));
      }
    } catch (_) { out.push(''); }
  }
  return out;
}

function parseAxml(b) {
  if (b.length < 8 || b.readUInt16LE(0) !== 0x0003) throw new Error('AndroidManifest.xml مش بصيغة أندرويد الثنائية');
  let p = b.readUInt16LE(2);
  const end = Math.min(b.readUInt32LE(4), b.length);
  let strings = [];
  const res = {};
  while (p + 8 <= end) {
    const type = b.readUInt16LE(p);
    const hSize = b.readUInt16LE(p + 2);
    const size = b.readUInt32LE(p + 4);
    if (size < 8 || p + size > b.length) break;
    if (type === 0x0001) strings = parseStringPool(b, p);
    else if (type === 0x0102) {
      const tag = strings[b.readUInt32LE(p + 20)] || '';
      const attrStart = b.readUInt16LE(p + 24);
      const attrSize = b.readUInt16LE(p + 26) || 20;
      const attrCount = b.readUInt16LE(p + 28);
      const attrs = {};
      for (let i = 0; i < attrCount; i++) {
        const a = p + hSize + attrStart + i * attrSize;
        if (a + 20 > b.length) break;
        const aName = strings[b.readUInt32LE(a + 4)] || '';
        const rawIdx = b.readUInt32LE(a + 8);
        const dataType = b[a + 15];
        const data = b.readUInt32LE(a + 16);
        let val;
        if (dataType === 0x03) val = strings[data];
        else if (dataType === 0x10) val = data | 0;
        else if (dataType === 0x11) val = data >>> 0;
        else if (rawIdx !== 0xffffffff) val = strings[rawIdx];
        else val = data | 0;
        attrs[aName] = val;
      }
      if (tag === 'manifest' && res.package === undefined) {
        res.package = attrs.package;
        res.versionCode = attrs.versionCode;
        res.versionName = attrs.versionName;
      }
      if (tag === 'uses-sdk' && res.minSdk === undefined) res.minSdk = attrs.minSdkVersion;
    }
    p += size;
  }
  return res;
}

function readApkInfo(filePath) {
  const size = fs.statSync(filePath).size;
  if (size < 1024) throw new Error('الملف صغير جداً على إنه APK');
  const fd = fs.openSync(filePath, 'r');
  let man;
  try { man = readManifest(fd, size); } finally { fs.closeSync(fd); }
  if (!man) throw new Error('جوه الملف مفيش AndroidManifest.xml — ده مش APK');
  const x = parseAxml(man);
  if (!x.package) throw new Error('مقدرتش أقرا اسم الحزمة من AndroidManifest.xml');
  return {
    package: String(x.package),
    versionCode: Number.isFinite(+x.versionCode) ? Math.trunc(+x.versionCode) : 0,
    versionName: x.versionName != null ? String(x.versionName) : '',
    minSdk: Number.isFinite(+x.minSdk) ? Math.trunc(+x.minSdk) : null,
  };
}

module.exports = { readApkInfo };
