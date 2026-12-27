#!/usr/bin/env python3
"""اطبع SHA-256 لشهادة توقيع APK (v2/v3) من غير أي مكتبات خارجية.

الاستخدام: python3 tools/apk_cert_sha256.py app-release.apk
بيطبع البصمة بحروف كبيرة ونقطتين، نفس شكل keytool -list -v، عشان المقارنة تبقى مباشرة.
"""
import hashlib
import struct
import sys

SIG_MAGIC = b"APK Sig Block 42"
V2_ID = 0x7109871A
V3_ID = 0xF05368C0


def u32(b, o):
    return struct.unpack("<I", b[o:o + 4])[0]


def u64(b, o):
    return struct.unpack("<Q", b[o:o + 8])[0]


def certs_from_value(val):
    """أول شهادة في بلوك التوقيع: signers -> signer -> signed_data -> certificates."""
    outer = u32(val, 0)
    signers = val[4:4 + outer]
    n = u32(signers, 0)
    signer = signers[4:4 + n]
    sd_len = u32(signer, 0)
    sd = signer[4:4 + sd_len]
    p = 0
    digests = u32(sd, p)
    p += 4 + digests
    total = u32(sd, p)
    p += 4
    end = p + total
    out = []
    while p < end:
        ln = u32(sd, p)
        p += 4
        out.append(sd[p:p + ln])
        p += ln
    return out


def main(path):
    d = open(path, "rb").read()
    i = d.rfind(b"PK\x05\x06")
    if i < 0:
        raise SystemExit("مفيش EOCD — الملف مش APK/ZIP")
    cd = u32(d, i + 16)
    if d[cd - 16:cd] != SIG_MAGIC:
        raise SystemExit("مفيش APK Signing Block — الـ APK مش موقّع v2")
    size = u64(d, cd - 24)
    start = cd - size - 8
    o = start + 8
    certs = []
    while o < cd - 24:
        ln = u64(d, o)
        pid = u32(d, o + 8)
        val = d[o + 12:o + 8 + ln]
        o += 8 + ln
        if pid in (V2_ID, V3_ID):
            certs = certs_from_value(val)
            if certs:
                break
    if not certs:
        raise SystemExit("مفيش شهادة في بلوك التوقيع")
    h = hashlib.sha256(certs[0]).hexdigest().upper()
    print(":".join(h[i:i + 2] for i in range(0, len(h), 2)))


if __name__ == "__main__":
    main(sys.argv[1])
