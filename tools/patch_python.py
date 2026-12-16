#!/usr/bin/env python3
"""بيفعّل Chaquopy (بايثون جوه التطبيق) في مشروع أندرويد المتولّد. الاستخدام: patch_python.py <chaquopy_version> <root>"""
import re, sys, os
ver, root = sys.argv[1], sys.argv[2]
PY_VER = "3.12"
reqs = [l.strip() for l in open(os.path.join(root, "android_native/python/requirements-build.txt"), encoding="utf-8")
        if l.strip() and not l.strip().startswith("#")]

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
        ndk { abiFilters += listOf("arm64-v8a", "armeabi-v7a") }
    }
}
''' % (PY_VER, installs)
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
        ndk { abiFilters "arm64-v8a", "armeabi-v7a" }
    }
}
''' % (PY_VER, installs)
    open(g, "w", encoding="utf-8").write(s + blk)
print("Chaquopy %s enabled (python %s, pip: %s)" % (ver, PY_VER, ", ".join(reqs)))
