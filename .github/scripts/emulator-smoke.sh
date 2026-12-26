#!/usr/bin/env bash
# هارنس المحاكي: تثبيت، تشغيل، صورة، دخول الدردشة، صورة تانية، ولوج.
# بنشغّله كسكربت واحد لأن مشغّل المحاكي بينفّذ سطور script كل واحد لوحده،
# والمتغيّرات مش بتعيش بينهم.
set -x
adb logcat -c
adb shell pm list packages | tr -d '\r' | sort > before.txt
adb install -r apk/*.apk
adb shell pm list packages | tr -d '\r' | sort > after.txt
comm -13 before.txt after.txt > newpkgs.txt
cat newpkgs.txt
PKG=$(sed 's/package://' newpkgs.txt | head -1)
echo "PKG=$PKG"
if [ -z "$PKG" ]; then echo "مفيش حزمة اتثبتت"; exit 1; fi
ACT=$(adb shell cmd package resolve-activity --brief "$PKG" | tail -1 | tr -d '\r')
echo "ACT=$ACT"
adb shell am start -n "$ACT" || adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1
sleep 15
adb exec-out screencap -p > shot1-home.png
adb shell uiautomator dump /sdcard/ui.xml || true
adb pull /sdcard/ui.xml ui.xml || true
# كل النصوص الظاهرة على الشاشة: بنعرف بيها التطبيق وقف على أنهي شاشة
python3 - <<'PY2' > ui-text.txt
import xml.etree.ElementTree as ET
try:
    t = ET.parse('ui.xml')
except Exception:
    print('no-ui'); raise SystemExit
for n in t.iter('node'):
    for k in ('text', 'content-desc'):
        v = (n.get(k) or '').strip()
        if v:
            print(v)
PY2
cat ui-text.txt
python3 - <<'PY' > tap.txt
import re, xml.etree.ElementTree as ET
try:
    t = ET.parse('ui.xml')
except Exception:
    print('no-chat'); raise SystemExit
best = None
for n in t.iter('node'):
    txt = (n.get('text') or '') + ' ' + (n.get('content-desc') or '')
    if any(k in txt for k in ('دردشة', 'الدردشة', 'chat', 'Chat')):
        m = re.findall(r'\d+', n.get('bounds') or '')
        if len(m) == 4:
            best = ((int(m[0]) + int(m[2])) // 2, (int(m[1]) + int(m[3])) // 2, txt.strip()[:40])
            break
print(f'{best[0]} {best[1]} {best[2]}' if best else 'no-chat')
PY
cat tap.txt
if ! grep -q no-chat tap.txt; then
  X=$(cut -d' ' -f1 tap.txt); Y=$(cut -d' ' -f2 tap.txt)
  adb shell input tap "$X" "$Y"
  sleep 10
  adb exec-out screencap -p > shot2-chat.png
fi
adb exec-out screencap -p > shot3-after.png
adb logcat -d -v time > logcat.txt
grep -iE "FATAL|AndroidRuntime" logcat.txt | tail -60 > logcat-errors.txt || true
adb shell dumpsys activity activities | head -40 > activity.txt || true
ls -la *.png *.txt
echo "===UI-TEXT==="
cat ui-text.txt
# الصور في اللوج: كل سطر بيبدأ بعلامة، عشان أي prefix بيضيفه اللوج ما يبوّظش البيانات
base64 -w 2000 shot1-home.png | sed 's/^/B64S1 /'
base64 -w 2000 shot3-after.png | sed 's/^/B64S3 /'
