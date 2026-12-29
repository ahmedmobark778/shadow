#!/usr/bin/env bash
# مسح شامل للشاشات على محاكي x86_64 ببناء debug من نفس الكود.
set -x
adb logcat -c
adb shell pm list packages | tr -d '\r' | sort > before.txt
adb install -r app-debug.apk
adb shell pm list packages | tr -d '\r' | sort > after.txt
comm -13 before.txt after.txt > newpkgs.txt
PKG=$(sed 's/package://' newpkgs.txt | head -1)
[ -z "$PKG" ] && { echo "مفيش حزمة"; exit 1; }
ACT=$(adb shell cmd package resolve-activity --brief "$PKG" | tail -1 | tr -d '\r')
adb shell am start -n "$ACT"
sleep 12

shot() { # $1 = tag
  adb exec-out screencap -p > "shot-$1.png"
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || true
  adb pull /sdcard/ui.xml "ui-$1.xml" >/dev/null 2>&1 || true
  python3 - "$1" <<'PY' > "text-$1.txt"
import sys, xml.etree.ElementTree as ET
try: t = ET.parse(f'ui-{sys.argv[1]}.xml')
except Exception: print('no-ui'); raise SystemExit
seen=set()
for n in t.iter('node'):
    for k in ('text','content-desc'):
        v=(n.get(k) or '').strip()
        if v and v not in seen:
            seen.add(v); print(v)
PY
}

tap_label() { # $1 = نص التاب
  python3 - "$1" <<'PY' > tap.txt
import sys, re, xml.etree.ElementTree as ET
want=sys.argv[1]
try: t=ET.parse('ui-now.xml')
except Exception: print('no-ui'); raise SystemExit
for n in t.iter('node'):
    txt=(n.get('text') or '')+' '+(n.get('content-desc') or '')
    if want in txt:
        m=re.findall(r'\d+', n.get('bounds') or '')
        if len(m)==4:
            print((int(m[0])+int(m[2]))//2, (int(m[1])+int(m[3]))//2); raise SystemExit
print('not-found')
PY
  read X Y < tap.txt || return 1
  [ "$X" = "not-found" ] && return 1
  adb shell input tap "$X" "$Y"
  sleep 6
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || true
  adb pull /sdcard/ui.xml ui-now.xml >/dev/null 2>&1 || true
}

adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || true
adb pull /sdcard/ui.xml ui-now.xml >/dev/null 2>&1 || true
shot 01-home

i=2
for label in "الدردشة" "اتصال" "بايثون" "الأدمن"; do
  if tap_label "$label"; then
    tag=$(printf "%02d" $i)
    shot "$tag-$(echo "$label" | tr -d ' ')"; i=$((i+1))
  else
    echo "SCREEN_MISSING: $label"
  fi
done

adb logcat -d -v time > logcat.txt
grep -iE "FATAL|AndroidRuntime" logcat.txt | tail -80 > logcat-errors.txt || true
echo "===TEXTS==="
for f in text-*.txt; do echo "--- $f"; cat "$f"; done
echo "===SHOTS==="
for f in shot-*.png; do echo "MARK $f"; base64 -w 2000 "$f" | sed "s|^|B64 $f |"; done
ls -la *.png *.txt
