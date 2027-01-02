"""
تشغيل سكريبت بايثون على السيرفر وإرجاع الخرج بس — من غير ما الكود يوصل للمستخدم.

ليه الدالة دي موجودة: السيرفر اللي شغال على Vercel (Node) مفيهوش بايثون، فالتشغيل
كان بيقف. الدالة دي runtime بتاعها Python، فبتقدر تشغّل فعلاً.

القواعد:
  - المستخدم لازم يكون مسجّل (نفس JWT بتاع الباكند).
  - الكود بيتقري من قاعدة البيانات على السيرفر، مش من العميل — العميل بيبعت id بس.
  - الكود بيتنفّذ في عملية منفصلة بمهلة، والخرج بيتقص.
  - الرد فيه الخرج وكود الخروج، ومفيش أي جزء من الكود نفسه.
  - حد أقصى للتشغيل لكل مستخدم (عدّاد في Redis) عشان محدش يعلّق السيرفر.
"""
import base64
import hashlib
import hmac
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.request
from http.server import BaseHTTPRequestHandler

UURL = os.environ.get("UPSTASH_REDIS_REST_URL", "")
UTOK = os.environ.get("UPSTASH_REDIS_REST_TOKEN", "")
SECRET = os.environ.get("JWT_SECRET", "")

TIMEOUT = int(os.environ.get("PY_TIMEOUT_MS", "8000")) / 1000.0
MAX_OUT = 40000
PER_HOUR = int(os.environ.get("PY_RUNS_PER_HOUR", "20"))


def redis(cmd):
    if not (UURL and UTOK):
        return None
    req = urllib.request.Request(
        UURL,
        data=json.dumps(cmd).encode(),
        headers={"Authorization": "Bearer " + UTOK, "Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=8) as r:
        return json.loads(r.read().decode())


def b64url(x):
    return base64.urlsafe_b64decode(x + "=" * (-len(x) % 4))


def verify(token):
    """تحقق يدوي من JWT HS256 — من غير مكتبات، عشان الدالة تفضل خفيفة."""
    try:
        h, p, s = token.split(".")
        sig = hmac.new(SECRET.encode(), (h + "." + p).encode(), hashlib.sha256).digest()
        if not hmac.compare_digest(b64url(s), sig):
            return None
        payload = json.loads(b64url(p))
        if payload.get("exp") and payload["exp"] < time.time():
            return None
        return payload
    except Exception:
        return None


def load_script(script_id):
    r = redis(["GET", "shadow_db"])
    if not r or not r.get("result"):
        return None
    db = json.loads(r["result"])
    for s in db.get("scripts") or []:
        if s.get("id") == script_id:
            return s
    return None


def rate_ok(uid):
    key = "shadow_pyrun:" + str(uid)
    try:
        r = redis(["INCR", key])
        n = int((r or {}).get("result") or 0)
        if n == 1:
            redis(["EXPIRE", key, str(3600)])
        return n <= PER_HOUR
    except Exception:
        return True


def run_code(code):
    """عملية منفصلة، باينف نضيف، مهلة، وخرج مقصوص."""
    d = tempfile.mkdtemp(prefix="shadow-")
    f = os.path.join(d, "script.py")
    with open(f, "w", encoding="utf-8") as fh:
        fh.write(code)
    env = {
        "PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
        "HOME": d, "TMPDIR": d, "LANG": "C.UTF-8",
        "PYTHONIOENCODING": "utf-8", "PYTHONUNBUFFERED": "1",
        "PYTHONDONTWRITEBYTECODE": "1",
    }
    try:
        p = subprocess.run(
            [sys.executable, "-u", f],
            cwd=d, env=env, capture_output=True, timeout=TIMEOUT,
        )
        out = (p.stdout or b"") + (p.stderr or b"")
        code_exit = p.returncode
        timed_out = False
    except subprocess.TimeoutExpired as e:
        out = (e.stdout or b"") + (e.stderr or b"")
        code_exit = -1
        timed_out = True
    except Exception as e:
        out = ("[فشل تشغيل بايثون: %s]" % e).encode()
        code_exit = -1
        timed_out = False
    finally:
        try:
            for x in os.listdir(d):
                os.remove(os.path.join(d, x))
            os.rmdir(d)
        except Exception:
            pass
    text = out.decode("utf-8", "replace")
    if len(text) > MAX_OUT:
        text = text[:MAX_OUT] + "\n...[الخرج اتقص]"
    return text, code_exit, timed_out


class handler(BaseHTTPRequestHandler):
    def _send(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        auth = self.headers.get("authorization", "")
        tok = auth[7:] if auth.lower().startswith("bearer ") else ""
        who = verify(tok)
        if not who:
            return self._send(401, {"error": "unauthorized"})
        n = int(self.headers.get("content-length") or 0)
        try:
            body = json.loads(self.rfile.read(n) or b"{}")
        except Exception:
            body = {}
        sid = str(body.get("id") or "")
        if not sid:
            return self._send(400, {"error": "id required"})
        if not rate_ok(who.get("id")):
            return self._send(429, {"error": "too_many_runs"})
        sc = load_script(sid)
        if not sc:
            return self._send(404, {"error": "not_found"})
        code = str(sc.get("code") or "")
        if not code.strip():
            return self._send(400, {"error": "empty_script"})
        t0 = time.time()
        out, rc, timed_out = run_code(code)
        return self._send(200, {
            "out": out,
            "exit": rc,
            "timedOut": timed_out,
            "ms": int((time.time() - t0) * 1000),
            "timeout": TIMEOUT,
        })
