#!/usr/bin/env python3
"""
بيقرا src/hev-jni.c من سورس hev-socks5-tunnel ويولّد كلاس Java مطابق له بالحرف:
اسم الكلاس والـ package + كل الدوال اللي بيسجّلها RegisterNatives بنفس التوقيع.
كده الكلاس والمكتبة المبنية من نفس السورس بيتطابقوا بالتعريف (ومفيش JNI_ERR).

الاستخدام: gen_tproxy.py <hev-src-dir> <out-java-dir> <class-file>
"""
import re, sys, pathlib

src_dir, out_dir, class_file = map(pathlib.Path, sys.argv[1:4])
jni = next(iter(src_dir.rglob('hev-jni.c')), None)
if not jni:
    sys.exit('hev-jni.c not found')
text = jni.read_text(encoding='utf-8', errors='replace')

# ---- اسم الكلاس ----
cls = None
m = re.search(r'"([A-Za-z_][\w]*(?:/[A-Za-z_][\w]*)+)"', text)  # لو مكتوب كنص صريح
for lit in re.findall(r'"([A-Za-z_][\w]*(?:/[A-Za-z_][\w]*)+)"', text):
    if lit.endswith('/TProxyService') or 'htproxy' in lit:
        cls = lit; break
if not cls:
    pkg = re.search(r'#\s*define\s+PKGNAME\s+([\w/.]+)', text)
    name = re.search(r'#\s*define\s+CLSNAME\s+(\w+)', text)
    cls = (pkg.group(1) if pkg else 'hev/htproxy').replace('.', '/') + '/' + (name.group(1) if name else 'TProxyService')
pkg_path, _, cname = cls.rpartition('/')

# ---- جدول الدوال (JNINativeMethod) ----
methods = re.findall(r'\{\s*"(\w+)"\s*,\s*"(\([^"]*\)[^"]*)"\s*,', text)
if not methods:
    sys.exit('no JNINativeMethod table found in hev-jni.c')

PRIM = {'Z': 'boolean', 'B': 'byte', 'C': 'char', 'S': 'short', 'I': 'int', 'J': 'long', 'F': 'float', 'D': 'double', 'V': 'void'}

def parse_type(sig, i):
    dims = 0
    while sig[i] == '[':
        dims += 1; i += 1
    if sig[i] == 'L':
        j = sig.index(';', i)
        t = sig[i + 1:j].replace('/', '.')
        t = {'java.lang.String': 'String', 'java.lang.Object': 'Object'}.get(t, t)
        i = j + 1
    else:
        t = PRIM[sig[i]]; i += 1
    return t + '[]' * dims, i

lines = []
names = []
for name, sig in methods:
    args, i = [], 1
    while sig[i] != ')':
        t, i = parse_type(sig, i); args.append(t)
    ret, _ = parse_type(sig, i + 1)
    params = ', '.join(f'{t} a{k}' for k, t in enumerate(args))
    lines.append(f'    public static native {ret} {name}({params});')
    names.append(name)

need = {'TProxyStartService', 'TProxyStopService', 'TProxyGetStats'}
if not need <= set(names):
    sys.exit(f'hev JNI table lacks required methods {need - set(names)}; found {names}')

java = f'''package {pkg_path.replace('/', '.')};

// مولَّد تلقائياً من hev-jni.c: لا تعدّله يدوياً
public class {cname} {{
    static {{ System.loadLibrary("hev-socks5-tunnel"); }}

''' + '\n'.join(lines) + '\n}\n'

out = out_dir / pkg_path
out.mkdir(parents=True, exist_ok=True)
(out / f'{cname}.java').write_text(java, encoding='utf-8')
class_file.write_text(cls + '\n', encoding='utf-8')
print('generated', cls, names)
