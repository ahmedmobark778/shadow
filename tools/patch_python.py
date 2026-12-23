#!/usr/bin/env python3
"""تفعيل بايثون المدمج (Chaquopy) في مشروع أندرويد المتولّد.

الاستخدام: python3 tools/patch_python.py <root>

الطريقة: نسخة Chaquopy واحدة، نسخة بايثون واحدة، معمارية واحدة (arm64-v8a)،
وملف مكتبات واحد. مافيش نسخ احتياطية ولا محاولات متعددة: لو أي حاجة مش زي ما
المفروض، السكربت بيوقف برسالة واضحة بدل ما يعدّي بصمت ويطلع APK من غير بايثون.
"""
import os
import re
import sys

CHAQUOPY_VERSION = "17.2.0"   # آخر نسخة منشورة على Maven Central (اتأكدت منها)
PYTHON_VERSION = "3.11"       # آخر نسخة عندها 32-بت في Chaquopy (3.12+ مالهاش armeabi-v7a)
ABIS = tuple(_os.environ.get("SHADOW_ABIS", "armeabi-v7a,arm64-v8a").split(","))  # 32-بت و64-بت، أو من SHADOW_ABIS (نسخة الاختبار)

root = sys.argv[1] if len(sys.argv) > 1 else "."
android = os.path.join(root, "app", "android")
req_file = os.path.join(root, "android_native", "python", "requirements.txt")


def die(msg):
    sys.exit("patch_python: " + msg)


def read(p):
    with open(p, encoding="utf-8") as f:
        return f.read()


def write(p, s):
    with open(p, "w", encoding="utf-8") as f:
        f.write(s)


def pick(*paths):
    for p in paths:
        if os.path.exists(p):
            return p
    return None


if not os.path.isdir(android):
    die("مفيش مجلد أندرويد في %s — شغّل flutter create الأول" % android)
if not os.path.exists(req_file):
    die("مفيش ملف المكتبات %s" % req_file)

reqs = [l.strip() for l in read(req_file).splitlines()
        if l.strip() and not l.strip().startswith("#")]

# ---------------------------------------------------------------- 1) الـ plugin
settings = pick(os.path.join(android, "settings.gradle.kts"),
                os.path.join(android, "settings.gradle"))
if not settings:
    die("مفيش settings.gradle أو settings.gradle.kts في " + android)
kts = settings.endswith(".kts")
t = read(settings)

# Chaquopy منشور على Maven Central، فلازم تكون في pluginManagement repositories
if "mavenCentral" not in t:
    m = re.search(r"pluginManagement\s*\{.*?repositories\s*\{", t, re.S)
    if not m:
        die("مفيش repositories جوه pluginManagement في " + settings)
    t = t[:m.end()] + "\n        mavenCentral()" + t[m.end():]

if "com.chaquo.python" not in t:
    pat = (r'^([ \t]*)id\(?\s*["\']com\.android\.application["\']\)?[^\n]*$' if kts
           else r'^([ \t]*)id\s+["\']com\.android\.application["\'][^\n]*$')
    m = re.search(pat, t, re.M)
    if not m:
        die("مفيش سطر com.android.application في plugins بتاع " + settings)
    line = ('%sid("com.chaquo.python") version "%s" apply false' % (m.group(1), CHAQUOPY_VERSION) if kts
            else '%sid "com.chaquo.python" version "%s" apply false' % (m.group(1), CHAQUOPY_VERSION))
    t = t[:m.end()] + "\n" + line + t[m.end():]
    write(settings, t)

# ------------------------------------------------- 2) الـ plugin جوه الموديول
app = pick(os.path.join(android, "app", "build.gradle.kts"),
           os.path.join(android, "app", "build.gradle"))
if not app:
    die("مفيش app/build.gradle أو app/build.gradle.kts")
akts = app.endswith(".kts")
s = read(app)

if "com.chaquo.python" not in s:
    pat = (r'^([ \t]*)id\(?\s*["\']com\.android\.application["\']\)?[^\n]*$' if akts
           else r'^([ \t]*)id\s+["\']com\.android\.application["\'][^\n]*$')
    m = re.search(pat, s, re.M)
    if not m:
        die("مفيش سطر com.android.application في plugins بتاع " + app)
    line = ('%sid("com.chaquo.python")' % m.group(1) if akts
            else '%sid "com.chaquo.python"' % m.group(1))
    s = s[:m.end()] + "\n" + line + s[m.end():]

# ------------------------------------- 3) إعدادات بايثون + المعماريتين (مرة واحدة)
if "shadow-python" not in s:
    if akts:
        installs = "\n".join('            install("%s")' % r for r in reqs)
        block = '''
// shadow-python — بايثون مدمج (Chaquopy). اتولد من tools/patch_python.py، متعدّلوش بإيد.
chaquopy {
    defaultConfig {
        version = "%(py)s"
        pip {
%(installs)s
        }
    }
}

// shadow-python-abi — 32-بت و64-بت مع بعض. بايثون 3.12+ في Chaquopy مالهاش
// armeabi-v7a خالص، عشان كده بنستخدم 3.11. بنمسح قائمة Flutter ونحط الاتنين،
// وبنوقف تدخّل Flutter عن طريق disable-abi-filtering=true في gradle.properties.
android {
    defaultConfig {
        ndk {
            abiFilters.clear()
            abiFilters.addAll(listOf(%(abis_kts)s))
        }
    }
}
''' % {"py": PYTHON_VERSION, "installs": installs, "abis_kts": ", ".join('"%s"' % a for a in ABIS)}
    else:
        installs = "\n".join('            install "%s"' % r for r in reqs)
        block = '''
// shadow-python — بايثون مدمج (Chaquopy). اتولد من tools/patch_python.py، متعدّلوش بإيد.
chaquopy {
    defaultConfig {
        version "%(py)s"
        pip {
%(installs)s
        }
    }
}

// shadow-python-abi — 32-بت و64-بت (شوف الشرح في نسخة kts).
android {
    defaultConfig {
        ndk {
            abiFilters.clear()
%(abi_adds)s
        }
    }
}
''' % {"py": PYTHON_VERSION, "installs": installs, "abi_adds": "\n".join('            abiFilters.add("%s")' % a for a in ABIS)}
    s = s.rstrip() + "\n" + block
    write(app, s)

# ------------------------------------------- 4) منع Flutter من مسح abiFilters
props = os.path.join(android, "gradle.properties")
pt = read(props) if os.path.exists(props) else ""
if "disable-abi-filtering" not in pt:
    if pt and not pt.endswith("\n"):
        pt += "\n"
    pt += ("\n# shadow-python: Flutter Gradle plugin بيعيد كتابة abiFilters بالقائمة الافتراضية\n"
           "# (فيها armeabi-v7a) وده بيكسر Chaquopy مع بايثون 3.12. السطر ده بيمنعه.\n"
           "disable-abi-filtering=true\n")
    write(props, pt)

print("Chaquopy %s • Python %s • %s • %d مكتبة: %s"
      % (CHAQUOPY_VERSION, PYTHON_VERSION, "+".join(ABIS), len(reqs), ", ".join(reqs)))
