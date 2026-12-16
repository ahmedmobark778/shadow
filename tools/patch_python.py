#!/usr/bin/env python3
"""بيفعّل Chaquopy (بايثون جوه التطبيق) في مشروع أندرويد المتولّد. الاستخدام: patch_python.py <chaquopy_version> <root>"""
import re, sys, os
ver, root = sys.argv[1], sys.argv[2]

# مدى نسخ بايثون اللي كل إصدار Chaquopy بيدعمها (من chaquo.com/chaquopy/doc/current/versions.html).
# لو حطينا نسخة برّه المدى الـ Gradle بيفشل برسالة "Python version not supported".
PY_TABLE = {"15": ("3.8", "3.12"), "16": ("3.8", "3.13"), "17": ("3.10", "3.15")}


def _t(v):
    return tuple(int(x) for x in v.split(".")[:2])


def pick_py(version):
    want = os.environ.get("CHAQUOPY_PYTHON", "3.12")
    lo, hi = PY_TABLE.get(version.split(".")[0], ("3.8", "3.15"))
    return want if _t(lo) <= _t(want) <= _t(hi) else hi


PY_VER = pick_py(ver)
# مهم: Chaquopy بيوفّر armeabi-v7a (32-bit) لبايثون 3.11 وأقدم بس. من 3.12 مفيش نسخة 32-bit،
# ولو طلبنا armeabi-v7a مع 3.12 الـ plugin بيفشل والبناء كله بيقع -> بنرجع من غير بايثون.
ABIS = ["arm64-v8a"] if _t(PY_VER) >= (3, 12) else ["arm64-v8a", "armeabi-v7a"]
print("Chaquopy %s -> python %s, abis %s" % (ver, PY_VER, ",".join(ABIS)))
TIER = (os.environ.get("SHADOW_PY_TIER") or "full").strip() or "full"
REQ_FILE = {"minimal": "requirements-minimal.txt", "core": "requirements-core.txt"}.get(TIER, "requirements-build.txt")
REQ_PATH = os.path.join(root, "android_native/python", REQ_FILE)
if not os.path.exists(REQ_PATH):
    REQ_PATH = os.path.join(root, "android_native/python/requirements-build.txt")
reqs = [l.strip() for l in open(REQ_PATH, encoding="utf-8")
        if l.strip() and not l.strip().startswith("#")]
print("requirements tier %s -> %s (%d)" % (TIER, os.path.basename(REQ_PATH), len(reqs)))

# 1) تعريف الـ plugin (settings أو build.gradle الجذر)
done = False
for f in ("android/settings.gradle.kts", "android/settings.gradle"):
    if os.path.exists(f):
        t = open(f, encoding="utf-8").read()
        m = re.search(r'^(\s*)id\(?\s*["\']com\.android\.application["\']\)?\s+version\s+["\'][^"\']+["\']\s+apply\s+false.*$', t, re.M)
        if m and "com.chaquo.python" not in t:
            kts = f.endswith(".kts")
            line = ('%sid("com.chaquo.python") version "%s" apply false' if kts else '%sid "com.chaquo.python" version "%s" apply false') % (m.group(1), ver)
            t = t[:m.end()] + "\n" + line + t[m.end():]
            open(f, "w", encoding="utf-8").write(t)
            done = True
if not done:
    for f in ("android/build.gradle.kts", "android/build.gradle"):
        if os.path.exists(f):
            t = open(f, encoding="utf-8").read()
            m = re.search(r'classpath\(?\s*["\']com\.android\.tools\.build:gradle:[^"\']+["\']\)?', t)
            if m and "chaquo" not in t:
                kts = f.endswith(".kts")
                cp = ('\n        classpath("com.chaquo.python:gradle:%s")' if kts else "\n        classpath 'com.chaquo.python:gradle:%s'") % ver
                t = t[:m.end()] + cp + t[m.end():]
                open(f, "w", encoding="utf-8").write(t)
                done = True
if not done:
    sys.exit("patch_python: ماقدرتش ألاقي مكان أعرّف فيه plugin بتاع Chaquopy")

# 2) تطبيق الـ plugin + إعدادات بايثون في android/app/build.gradle(.kts)
for g in ("android/app/build.gradle.kts", "android/app/build.gradle"):
    if not os.path.exists(g):
        continue
    kts = g.endswith(".kts")
    s = open(g, encoding="utf-8").read()
    if "com.chaquo.python" in s:
        continue
    m = re.search(r'^(\s*)id\(?\s*["\']com\.android\.application["\']\)?.*$', s, re.M)
    if not m:
        sys.exit("patch_python: مفيش plugin بتاع com.android.application في " + g)
    line = '%sid("com.chaquo.python")' if kts else '%sid "com.chaquo.python"'
    s = s[:m.end()] + "\n" + (line % m.group(1)) + s[m.end():]
    if kts:
        installs = "\n".join('            install("%s")' % r for r in reqs)
        blk = '''
// shadow-python
chaquopy {
    defaultConfig {
        version = "%s"
        pip {
%s
        }
    }
}
android {
    defaultConfig {
        ndk { abiFilters += listOf(%s) }
    }
}
''' % (PY_VER, installs, ", ".join('"%s"' % a for a in ABIS))
    else:
        installs = "\n".join('            install "%s"' % r for r in reqs)
        blk = '''
// shadow-python
chaquopy {
    defaultConfig {
        version "%s"
        pip {
%s
        }
    }
}
android {
    defaultConfig {
        ndk { abiFilters %s }
    }
}
''' % (PY_VER, installs, ", ".join('"%s"' % a for a in ABIS))
    open(g, "w", encoding="utf-8").write(s + blk)
print("Chaquopy %s enabled (python %s, pip: %s)" % (ver, PY_VER, ", ".join(reqs)))

