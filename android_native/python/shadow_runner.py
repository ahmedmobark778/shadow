# -*- coding: utf-8 -*-
"""
محرك تشغيل سكريبتات بايثون جوه التطبيق (Chaquopy) بدل Termux.
- بيشغّل الكود في Thread، وبيجمع الخرج، وبيستقبل input() من التطبيق.
- بيصلّح تلقائياً أشهر الأخطاء ويطلّع "تقرير" بالعربي بيقول إيه اللي حصل واتصلّح:
  مكتبة ناقصة (بينزّلها)، مسافات/تابات، علامات تنصيص منسوخة من الشات، كود Python 2،
  مسارات Termux، شهادات SSL، أوامر pip داخل السكريبت.
- poll() بيرجّع JSON للتطبيق.
"""
import sys, os, io, re, ast, json, time, queue, shutil, ctypes, difflib, hashlib, builtins
import zipfile, textwrap, threading, traceback, urllib.request, urllib.error

# اسم الاستيراد -> اسم الحزمة في PyPI (لما يختلفوا)
PIP_NAMES = {
    "cv2": "opencv-python", "PIL": "pillow", "bs4": "beautifulsoup4", "yaml": "pyyaml",
    "Crypto": "pycryptodome", "Cryptodome": "pycryptodomex", "sklearn": "scikit-learn",
    "dateutil": "python-dateutil", "telegram": "python-telegram-bot", "serial": "pyserial",
    "OpenSSL": "pyopenssl", "jwt": "pyjwt", "dotenv": "python-dotenv", "attr": "attrs",
    "magic": "python-magic", "nacl": "pynacl", "socks": "pysocks", "discord": "discord.py",
    "fake_useragent": "fake-useragent", "telebot": "pyTelegramBotAPI", "websocket": "websocket-client",
    "Cython": "cython", "skimage": "scikit-image", "usb": "pyusb", "zmq": "pyzmq", "git": "gitpython",
    "faker": "Faker", "pyrogram": "pyrogram", "telethon": "telethon",
}
# مكتبات فيها كود native: مش بتتنزل وقت التشغيل، لازم تتحط في بناء التطبيق
NATIVE_ONLY = {"numpy", "pandas", "scipy", "cv2", "opencv-python", "pillow", "PIL", "lxml", "cryptography",
               "scikit-learn", "sklearn", "matplotlib", "torch", "tensorflow", "grpc", "pycryptodome"}

_lock = threading.RLock()
_active = None
_BASE = {"dir": None}
_seq_lock = threading.Lock()
_seq_n = [0]


def _seq():
    # معرّف التشغيل كان time.time() بالميلي ثانية، وتشغيلين في نفس الميلي ثانية بياخدوا نفس الـ id
    with _seq_lock:
        _seq_n[0] += 1
        return _seq_n[0]


class _Stop(BaseException):
    pass


class Run:
    def __init__(self, name, code, req):
        self.id = "r%d_%d" % (int(time.time() * 1000), _seq())
        self.name, self.code, self.req = name, code, req
        self.text, self.cut = "", 0
        self.done, self.exit = False, None
        self.report = []
        self.stdin = queue.Queue()
        self.thread = None
        self.cancelled = False
        self.lock = threading.Lock()

    def write(self, s):
        if not s:
            return
        with self.lock:
            self.text += s
            if len(self.text) > 400_000:
                d = len(self.text) - 300_000
                self.text, self.cut = self.text[d:], self.cut + d

    def note(self, kind, msg):
        self.report.append({"t": kind, "msg": msg})
        tag = {"fix": "[إصلاح تلقائي] ", "error": "[مشكلة] ", "warn": "[تنبيه] "}.get(kind)
        if tag:
            self.write("\n" + tag + msg + "\n")


# ---------------- streams ----------------
class _Out(io.TextIOBase):
    def __init__(self, err=False):
        self.err = err

    def writable(self):
        return True

    def write(self, s):
        r = _active
        if r is not None:
            r.write(s)
        return len(s)

    def flush(self):
        pass


class _In(io.TextIOBase):
    def readable(self):
        return True

    def readline(self, *a):
        r = _active
        if r is None:
            return ""
        while True:
            if r.cancelled:
                raise _Stop()
            try:
                v = r.stdin.get(timeout=0.2)
            except queue.Empty:
                continue
            if v is None:
                raise _Stop()
            r.write(v + "\n")
            return v + "\n"

    def read(self, *a):
        return self.readline()


_real_out, _real_err, _real_in = sys.stdout, sys.stderr, sys.stdin


def _install_streams():
    sys.stdout, sys.stderr, sys.stdin = _Out(), _Out(True), _In()


def _restore_streams():
    sys.stdout, sys.stderr, sys.stdin = _real_out, _real_err, _real_in


# ---------------- paths / env ----------------
def _dirs():
    base = _BASE["dir"]
    scripts = os.path.join(base, "shadow_scripts")
    site = os.path.join(base, "pysite")
    os.makedirs(scripts, exist_ok=True)
    os.makedirs(site, exist_ok=True)
    if site not in sys.path:
        sys.path.insert(0, site)
    return base, scripts, site


def _setup_env(r):
    base, scripts, _ = _dirs()
    os.environ["HOME"] = base
    os.environ.setdefault("TMPDIR", os.path.join(base, "tmp"))
    os.makedirs(os.environ["TMPDIR"], exist_ok=True)
    try:
        os.chdir(scripts)
    except Exception:
        pass
    # أندرويد مفيهوش مخزن شهادات لـ OpenSSL: بنستخدم certifi لو موجودة (أشهر سبب لخطأ SSL)
    try:
        import certifi
        p = certifi.where()
        if os.path.exists(p):
            os.environ["SSL_CERT_FILE"] = p
            os.environ["REQUESTS_CA_BUNDLE"] = p
    except Exception:
        pass


# ---------------- مثبّت مكتبات (pure-python wheels من PyPI) ----------------
class _V(str):
    def _t(self, o):
        f = lambda x: tuple(int(p) if p.isdigit() else 0 for p in re.split(r"[.\-+]", str(x)))
        return f(self), f(o)

    def __lt__(s, o): a, b = s._t(o); return a < b
    def __le__(s, o): a, b = s._t(o); return a <= b
    def __gt__(s, o): a, b = s._t(o); return a > b
    def __ge__(s, o): a, b = s._t(o); return a >= b


def _marker_ok(marker):
    if not marker:
        return True
    if "extra" in marker:
        return False
    env = {
        "python_version": _V("%d.%d" % sys.version_info[:2]),
        "python_full_version": _V("%d.%d.%d" % sys.version_info[:3]),
        "sys_platform": "linux", "platform_system": "Linux", "os_name": "posix",
        "implementation_name": "cpython", "platform_machine": "aarch64", "platform_python_implementation": "CPython",
    }
    try:
        return bool(eval(marker, {"__builtins__": {}}, env))
    except Exception:
        return False


def _importable(mod):
    try:
        import importlib.util
        return importlib.util.find_spec(mod) is not None
    except Exception:
        return False


def _http_json(url):
    with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "shadow-tunnel"}), timeout=25) as f:
        return json.loads(f.read().decode("utf-8"))


def pip_install(name, r=None, _seen=None):
    """بينزّل مكتبة pure-python وتبعياتها. بيرجّع (نجح؟، رسالة)."""
    _seen = _seen if _seen is not None else set()
    key = re.sub(r"[-_.]+", "-", name).lower()
    if key in _seen:
        return True, ""
    _seen.add(key)
    if key in {re.sub(r"[-_.]+", "-", x).lower() for x in NATIVE_ONLY}:
        return False, "المكتبة '%s' فيها كود native ومينفعش تتنزل وقت التشغيل. لازم تتضاف في بناء التطبيق (ملف python/requirements-build.txt)." % name
    _, _, site = _dirs()
    try:
        meta = _http_json("https://pypi.org/pypi/%s/json" % name)
    except urllib.error.HTTPError as e:
        return False, "المكتبة '%s' مش موجودة على PyPI (%s). اتأكد من الاسم." % (name, e.code)
    except Exception as e:
        return False, "مقدرتش أوصل لـ PyPI عشان أنزّل '%s': %s. اتأكد إن النت/النفق شغال." % (name, e)
    files = meta.get("urls") or []
    wheel = next((f for f in files if f["filename"].endswith("-none-any.whl")), None)
    if wheel is None:
        return False, "المكتبة '%s' ملهاش نسخة pure-python (فيها كود native). لازم تتضاف في بناء التطبيق." % name
    try:
        req = urllib.request.Request(wheel["url"], headers={"User-Agent": "shadow-tunnel"})
        with urllib.request.urlopen(req, timeout=60) as f:
            data = f.read()
        want = (wheel.get("digests") or {}).get("sha256")
        if want and hashlib.sha256(data).hexdigest() != want:
            return False, "فشل التحقق من سلامة ملف '%s' (sha256 مش مطابق). جرّب تاني." % name
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            # أمان: ما نفكّش أي مسار بيطلع برّه مجلد المكتبات
            for n in z.namelist():
                if n.startswith(("/", "\\")) or ".." in n.replace("\\", "/").split("/"):
                    return False, "الملف '%s' فيه مسار غلط، مش هفكّه." % name
            z.extractall(site)
            metas = [n for n in z.namelist() if n.endswith(".dist-info/METADATA")]
            md = z.read(metas[0]).decode("utf-8", "replace") if metas else ""
    except Exception as e:
        return False, "فشل تنزيل/فك '%s': %s" % (name, e)
    importlib_invalidate()
    if r:
        r.write("[تم تنزيل %s %s]\n" % (name, meta.get("info", {}).get("version", "")))
    for line in md.splitlines():
        if not line.startswith("Requires-Dist:"):
            continue
        spec = line.split(":", 1)[1].strip()
        base, _, marker = spec.partition(";")
        if not _marker_ok(marker.strip()):
            continue
        dep = re.split(r"[\s\[(<>=!~;]", base.strip())[0]
        if dep and not _importable(dep.replace("-", "_")):
            ok, msg = pip_install(dep, r, _seen)
            if not ok:
                return False, "نزّلت '%s' بس تبعيتها '%s' فشلت: %s" % (name, dep, msg)
    return True, "اتنزّلت المكتبة '%s'" % name


def importlib_invalidate():
    import importlib
    importlib.invalidate_caches()


# ---------------- إصلاحات الكود (قبل التشغيل) ----------------
SMART = {"\u201c": '"', "\u201d": '"', "\u2018": "'", "\u2019": "'", "\u00a0": " ", "\u2013": "-", "\u2014": "-",
         "\u200b": "", "\u200c": "", "\u200d": "", "\ufeff": "", "\u2212": "-", "\u00d7": "*"}


def _fix_py2_print(src, lineno):
    lines = src.split("\n")
    i = lineno - 1
    if 0 <= i < len(lines):
        m = re.match(r"^(\s*)print\s+(?!\()(.+)$", lines[i])
        if m:
            lines[i] = "%sprint(%s)" % (m.group(1), m.group(2).rstrip())
            return "\n".join(lines), True
    return src, False


def prepare_source(src, r):
    """بيحاول يصلّح مشاكل الصياغة الشائعة. بيرجّع الكود بعد الإصلاح."""
    if src.startswith("\ufeff"):
        src = src[1:]
    if "\r" in src:
        src = src.replace("\r\n", "\n").replace("\r", "\n")
        r.note("fix", "حوّلت نهايات الأسطر (Windows) لشكل يفهمه بايثون.")
    termux_home = "/data/data/com.termux/files/home"
    if termux_home in src:
        src = src.replace(termux_home, os.environ.get("HOME", _BASE["dir"] or "."))
        r.note("fix", "غيّرت مسارات Termux لمسار التطبيق الداخلي.")
    for _ in range(12):
        try:
            compile(src, "<script>", "exec")
            return src
        except SyntaxError as e:
            msg = (e.msg or "")
            ln = e.lineno or 1
            if isinstance(e, TabError) or "inconsistent use of tabs" in msg or ("\t" in src and "unindent" in msg):
                new = src.expandtabs(4)
                if new != src:
                    src = new
                    r.note("fix", "كان فيه خلط بين Tab ومسافات (سطر %d): حوّلت كل الـ Tab لـ 4 مسافات." % ln)
                    continue
            bad = [c for c in SMART if c in src]
            if bad and ("invalid character" in msg or "invalid non-printable" in msg or "unterminated" in msg
                        or "invalid syntax" in msg or "unexpected character" in msg):
                new = "".join(SMART.get(c, c) for c in src)
                if new != src:
                    src = new
                    r.note("fix", "لقيت علامات تنصيص/شرطات/مسافات غريبة (غالباً من نسخ الكود من الشات): استبدلتها بالعادية (%s)."
                           % " ".join("U+%04X" % ord(c) for c in bad))
                    continue
            if "Missing parentheses in call to 'print'" in msg or "Missing parentheses" in msg:
                new, ok = _fix_py2_print(src, ln)
                if ok:
                    src = new
                    r.note("fix", "السطر %d كان بصيغة Python 2 (print بدون أقواس): ضفت الأقواس." % ln)
                    continue
            if "unexpected indent" in msg or "unindent does not match" in msg or "expected an indented block" in msg:
                d = textwrap.dedent(src)
                if d != src:
                    src = d
                    r.note("fix", "الكود كله كان مزاح مسافة زيادة: شلت المسافة الزايدة.")
                    continue
            _explain_syntax(e, src, r)
            return src
    return src


def _explain_syntax(e, src, r):
    ln = e.lineno or 0
    line = ""
    lines = src.split("\n")
    if 0 < ln <= len(lines):
        line = lines[ln - 1].strip()
    hints = {
        "was never closed": "فيه قوس/علامة مفتوحة ومتقفلتش (راجع السطر ده أو اللي قبله).",
        "expected ':'": "ناقص نقطتين ':' في آخر السطر (if / for / def / class).",
        "unterminated string": "نص (string) مفتوح ومتقفلش بنفس علامة التنصيص.",
        "invalid syntax": "صياغة غلط في السطر ده. راجع الأقواس والنقطتين والـ = مقابل ==.",
        "expected an indented block": "ناقص مسافة بادئة (indent) تحت السطر اللي قبله.",
        "unindent does not match": "مسافات السطر مش مطابقة للي قبله.",
    }
    h = next((v for k, v in hints.items() if k in (e.msg or "")), "راجع صياغة السطر.")
    r.note("error", "خطأ في كتابة الكود (سطر %d): %s\n%s\nالسطر: %s\n(ماقدرتش أصلّحه تلقائياً لأنه محتاج قرار منك)"
           % (ln, e.msg, h, line[:120]))


def detect_imports(src):
    mods = set()
    try:
        tree = ast.parse(src)
    except Exception:
        return mods
    for n in ast.walk(tree):
        if isinstance(n, ast.Import):
            for a in n.names:
                mods.add(a.name.split(".")[0])
        elif isinstance(n, ast.ImportFrom) and n.level == 0 and n.module:
            mods.add(n.module.split(".")[0])
    return mods


def _is_std(mod):
    return mod in getattr(sys, "stdlib_module_names", ()) or mod in sys.builtin_module_names


def ensure_deps(src, req, r):
    wanted = []
    for tok in re.split(r"[,\s]+", req or ""):
        tok = tok.strip()
        if tok:
            wanted.append((tok, tok))
    for m in sorted(detect_imports(src)):
        if _is_std(m) or m == "__future__" or _importable(m) or m in ("shadow_runner",):
            continue
        wanted.append((m, PIP_NAMES.get(m, m)))
    seen = set()
    for mod, pipname in wanted:
        if pipname in seen:
            continue
        seen.add(pipname)
        base = re.split(r"[<>=!~\[]", pipname)[0]
        if _importable(PIP_NAMES.get(base, base).replace("-", "_")) or _importable(base.replace("-", "_")):
            continue
        r.write("[بنزّل المكتبة الناقصة: %s ...]\n" % base)
        ok, msg = pip_install(base, r)
        r.note("fix" if ok else "error", ("نزّلت المكتبة الناقصة '%s' تلقائياً." % base) if ok else msg)


# ---------------- تفسير الأخطاء وقت التشغيل ----------------
def _user_frames(tb, path):
    out = []
    for fs in traceback.extract_tb(tb):
        if fs.filename == path:
            out.append(fs)
    return out


def explain_exception(e, tb, path, g):
    name = type(e).__name__
    fr = _user_frames(tb, path)
    where = ""
    if fr:
        f = fr[-1]
        where = "في السطر %d: %s" % (f.lineno, (f.line or "").strip()[:120])
    m = str(e)
    if isinstance(e, NameError):
        nm = re.findall(r"'(.+?)'", m)
        sug = difflib.get_close_matches(nm[0], list(g.keys()) + dir(builtins), 1, 0.7) if nm else []
        t = "اسم '%s' مش معرّف (اتكتب غلط أو ما اتعملوش import/تعريف قبل استخدامه)." % (nm[0] if nm else "?")
        if sug:
            t += " قصدك '%s'؟" % sug[0]
    elif isinstance(e, ZeroDivisionError):
        t = "قسمة على صفر."
    elif isinstance(e, KeyError):
        t = "المفتاح %s مش موجود في القاموس/الـ JSON. اتأكد من الاسم أو استخدم .get()." % m
    elif isinstance(e, IndexError):
        t = "رقم عنصر برّه حدود القائمة (القائمة أقصر من المتوقع)."
    elif isinstance(e, AttributeError):
        t = "الكائن مالوش الخاصية دي: %s. غالباً القيمة None أو نوعها مش اللي متوقعه." % m
    elif isinstance(e, TypeError):
        t = "نوع قيمة مش مناسب للعملية: %s" % m
    elif isinstance(e, json_error()):
        t = "الرد/الملف مش JSON صالح (ممكن السيرفر رجّع صفحة خطأ أو رد فاضي)."
    elif isinstance(e, ValueError):
        t = "قيمة مش صالحة: %s" % m
    elif isinstance(e, FileNotFoundError):
        t = "الملف/المجلد مش موجود: %s. الملفات هنا جوه مساحة التطبيق (%s) مش مساحة Termux." % (getattr(e, "filename", m), _BASE["dir"])
    elif isinstance(e, PermissionError):
        t = "مفيش صلاحية للوصول: %s. التطبيق مش بيقدر يقرأ ملفات تطبيقات تانية أو الذاكرة العامة من غير إذن." % m
    elif isinstance(e, EOFError):
        t = "السكريبت طلب إدخال (input) ومفيش حاجة اتبعتت. اكتب في خانة الإدخال أسفل الشاشة."
    elif isinstance(e, UnicodeError):
        t = "مشكلة ترميز نصوص. جرّب encoding='utf-8' أو errors='ignore' عند القراءة."
    elif isinstance(e, RecursionError):
        t = "استدعاء ذاتي بلا نهاية (الدالة بتنادي نفسها من غير شرط توقف)."
    elif isinstance(e, MemoryError):
        t = "الذاكرة خلصت. قلّل حجم البيانات."
    elif _is_ssl(e):
        t = "فشل تحقق شهادة SSL. لو بتستخدم نفق بـ SNI مختلف، أو الوقت غلط على الموبايل، أو الموقع بيستخدم شهادة غير موثوقة."
    elif _is_net(e):
        t = "مشكلة في الاتصال بالإنترنت/السيرفر (%s). اتأكد إن النت شغال، ولو الموقع محجوب شغّل النفق الأول." % name
    elif isinstance(e, OSError) and getattr(e, "errno", None) == 98:
        t = "البورت مستخدم بالفعل (Address already in use). اقفل التشغيل القديم أو غيّر البورت."
    elif isinstance(e, OSError) and getattr(e, "errno", None) == 13:
        t = "مفيش صلاحية (errno 13) — البورتات تحت 1024 مش مسموحة على أندرويد، استخدم بورت أعلى."
    else:
        t = "%s: %s" % (name, m)
    return (t + ("\n" + where if where else "")), name


def json_error():
    import json as _j
    return _j.JSONDecodeError


def _is_ssl(e):
    import ssl
    if isinstance(e, ssl.SSLError):
        return True
    return "CERTIFICATE_VERIFY_FAILED" in str(e) or "SSLError" in type(e).__name__ or "SSL" in str(e)[:200] and "certificate" in str(e).lower()


def _is_net(e):
    import socket
    return isinstance(e, (ConnectionError, TimeoutError, socket.gaierror, socket.timeout)) or \
        type(e).__name__ in ("ConnectionError", "Timeout", "ConnectTimeout", "ReadTimeout", "URLError", "MaxRetryError",
                             "ClientConnectorError", "NewConnectionError")


# ---------------- os.system ذكي (pip / pkg / clear) ----------------
_real_system = os.system


def _smart_system(cmd):
    r = _active
    c = (cmd or "").strip()
    if c in ("clear", "cls"):
        if r: r.write("\n" * 2)
        return 0
    m = re.match(r"^(?:python3?\s+-m\s+)?pip3?\s+install\s+(.+)$", c)
    if m and r:
        pk = [t for t in m.group(1).split() if not t.startswith("-")]
        code = 0
        for p in pk:
            base = re.split(r"[<>=!~\[]", p)[0]
            ok, msg = pip_install(base, r)
            r.note("fix" if ok else "error", ("السكريبت طلب pip install %s: نزّلتها." % base) if ok else msg)
            if not ok:
                code = 1
        return code
    if re.match(r"^(pkg|apt|apt-get)\s+(install|update|upgrade)", c) and r:
        r.note("warn", "السكريبت نادى '%s' وده خاص بـ Termux ومش متاح جوه التطبيق (اتجاهلته)." % c[:60])
        return 0
    if c.startswith("termux-") and r:
        r.note("warn", "الأمر '%s' خاص بـ Termux:API ومش متاح جوه التطبيق." % c.split()[0])
        return 127
    return _real_system(cmd)


# ---------------- التنفيذ ----------------
def _run_thread(r):
    global _active
    path = None
    try:
        _setup_env(r)
        base, scripts, _ = _dirs()
        safe = re.sub(r"[^\w\-.]+", "_", r.name or "script")[:60] or "script"
        path = os.path.join(scripts, safe + ".py")
        src = prepare_source(r.code, r)
        try:
            compile(src, path, "exec")
        except SyntaxError:
            r.exit = 1
            return
        with open(path, "w", encoding="utf-8") as f:
            f.write(src)
        if "/data/data/com.termux" in src or "termux-" in src:
            r.note("warn", "السكريبت بيشير لحاجات خاصة بـ Termux، ممكن بعضها ميشتغلش.")
        ensure_deps(src, r.req, r)
        if any(x["t"] == "error" for x in r.report):
            r.write("\n[توقفت قبل التشغيل لأن فيه مكتبة ناقصة ماقدرتش أنزّلها]\n")
            r.exit = 1
            return
        os.system = _smart_system
        tried_modules, ssl_retry = set(), False
        for attempt in range(4):
            g = {"__name__": "__main__", "__file__": path, "__builtins__": builtins}
            sys.argv = [path]
            try:
                exec(compile(src, path, "exec"), g)
                r.exit = 0
                break
            except _Stop:
                r.exit = -1
                r.note("info", "اتوقف التنفيذ بطلب منك.")
                break
            except SystemExit as e:
                r.exit = e.code if isinstance(e.code, int) else (0 if e.code is None else 1)
                break
            except BaseException as e:
                tb = e.__traceback__
                if r.cancelled:
                    r.exit = -1
                    break
                if isinstance(e, ImportError):
                    mod = getattr(e, "name", None) or ""
                    top = mod.split(".")[0]
                    if top and top not in tried_modules and not _is_std(top):
                        tried_modules.add(top)
                        pipname = PIP_NAMES.get(top, top)
                        r.write("\n[مكتبة ناقصة: %s — بحاول أنزّلها وأعيد التشغيل]\n" % top)
                        ok, msg = pip_install(pipname, r)
                        r.note("fix" if ok else "error", ("المكتبة '%s' كانت ناقصة: نزّلتها وأعدت التشغيل." % pipname) if ok else msg)
                        if ok:
                            continue
                        r.exit = 1
                        break
                if _is_ssl(e) and not ssl_retry:
                    ssl_retry = True
                    try:
                        import certifi
                        os.environ["SSL_CERT_FILE"] = certifi.where()
                        os.environ["REQUESTS_CA_BUNDLE"] = certifi.where()
                        r.note("fix", "فشل تحقق SSL: ضبطت شهادات certifi وأعدت التشغيل.")
                        r.write("\n[فشل SSL — أعدت المحاولة بشهادات certifi]\n")
                        continue
                    except Exception:
                        pass
                text, kind = explain_exception(e, tb, path, g)
                uf = _user_frames(tb, path)
                if uf:
                    r.write("\nTraceback (آخر الأخطاء في كودك):\n" + "".join(traceback.format_list(uf[-4:])))
                r.write("".join(traceback.format_exception_only(type(e), e)))
                r.note("error", "السكريبت وقع بـ %s:\n%s" % (kind, text))
                r.exit = 1
                break
    except BaseException as e:
        r.write("\n[خطأ داخلي في المحرك] %s\n" % e)
        r.note("error", "خطأ داخلي في محرك التشغيل: %s" % e)
        r.exit = 1
    finally:
        os.system = _real_system
        if r.exit == 0 and not r.report:
            r.note("ok", "اتنفّذ بنجاح من غير أي مشاكل.")
        elif r.exit == 0:
            r.note("ok", "اتنفّذ بنجاح بعد الإصلاحات اللي فوق.")
        r.write("\n[انتهى التنفيذ — كود الخروج %s]\n" % r.exit)
        r.done = True
        _restore_streams()


def init(base_dir):
    _BASE["dir"] = base_dir
    _dirs()
    return "ok"


def start(name, code, req=""):
    global _active
    with _lock:
        if _active is not None and not _active.done:
            stop(_active.id)
            for _ in range(30):
                if _active.done:
                    break
                time.sleep(0.1)
        r = Run(name, code, req)
        _active = r
        _install_streams()
        r.thread = threading.Thread(target=_run_thread, args=(r,), daemon=True, name="shadow-script")
        r.thread.start()
        return r.id


def poll(rid, since):
    r = _active
    if r is None or r.id != rid:
        return json.dumps({"seq": since, "text": "", "done": True, "exit": -1, "report": []})
    with r.lock:
        idx = max(0, int(since) - r.cut)
        text, seq = r.text[idx:], r.cut + len(r.text)
    return json.dumps({"seq": seq, "text": text, "done": r.done, "exit": r.exit, "report": r.report if r.done else []},
                      ensure_ascii=False)


def send(rid, text):
    r = _active
    if r is not None and r.id == rid and not r.done:
        r.stdin.put(text)
        return True
    return False


def stop(rid):
    r = _active
    if r is None or r.id != rid or r.done:
        return False
    r.cancelled = True
    r.stdin.put(None)
    t = r.thread
    if t is not None and t.is_alive():
        ctypes.pythonapi.PyThreadState_SetAsyncExc(ctypes.c_ulong(t.ident), ctypes.py_object(_Stop))
    return True
