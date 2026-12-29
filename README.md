# Shadow Tunnel Plus

## 1) الباك إند
```bash
cd backend && npm install && npm start     # Node 18+
```
عدّل `.env` (انسخه من `.env.example`). ملف `.env` مش بيتضمن في الـ zip ولا في git — لازم تعمله بنفسك من `.env.example`.
للبوت: أنشئ بوت من @BotFather وحط التوكن واليوزر و`ADMIN_TELEGRAM_IDS` (ID حسابك).

## 2) التطبيق (Flutter)
```bash
cd app && flutter create . --org com.shadow --project-name shadow_terminal_plus
flutter pub get && flutter run
```
- المحاكي يوصل للسيرفر على `http://10.0.2.2:3000`، وعلى موبايل حقيقي حط IP جهازك أو دومين.
- لو HTTP عادي (مش HTTPS) على أندرويد: في `android/app/src/main/AndroidManifest.xml` ضيف `android:usesCleartextTraffic="true"` على `<application>`، وضيف `<uses-permission android:name="android.permission.INTERNET"/>`.
- لفتح تليجرام على أندرويد 11+ ضيف قبل `<application>`:
  `<queries><intent><action android:name="android.intent.action.VIEW"/><data android:scheme="https"/></intent></queries>`

## 3) نواة الاتصال (V2Ray/Xray): شغّل ./setup_android.sh بعد ما تحط الملفات في native/ (شوف native/README.md)
التطبيق بينادي `MethodChannel('shadow/vpn')` بـ `connect{link, apps, dns, reconnect, compress, tdns}` و`disconnect`.
لحد ما تربطها بيشتغل وضع محاكاة. للربط الحقيقي: Kotlin `VpnService` + مكتبة libv2ray/Xray-core (AAR) في `MainActivity`.

## ترتيب التجربة
1. شغل الباك إند ← ادخل التطبيق "كأدمين" ← أضف سيرفر وكونفج.
2. اخرج ← ادخل "كمستخدم" ← هتلاقي الملف والسيرفر ظاهرين تلقائي ← Connect.

## رفعه على GitHub
`git init && git add . && git commit -m init` (ملف `.env` متجاهَل تلقائياً).

## الدخول والصلاحيات (Telegram ID فقط)
- التعرف على كل شخص بالـ Telegram ID. الأدمن الأساسي = `OWNER_TELEGRAM_ID` في `.env` (أو متغير البيئة على الاستضافة).
- أي حد تاني بيدخل كمستخدم عادي تلقائياً، ومفيش حد يبقى أدمن لوحده.
- الأدمن الأساسي بس من تبويب "أدمنية" في لوحة الأدمين يضيف أو يشيل أدمن بالـ ID.
- بعد التحقق في البوت بيظهر زرار "رجوع للتطبيق" (محتاج `PUBLIC_URL` أو يشتغل تلقائي على Render).

## اللغة والمظهر
من أيقونة الترس في شاشة الاتصال: اللغة (العربية / English) والمظهر (تلقائي / فاتح / داكن). بتتحفظ على الجهاز، والتطبيق بيعيد تحميل نفسه لما تغيّر أي واحد.

## SSH + استيراد اللينكات + مرفقات الدردشة
- **كونفج SSH:** من لوحة الأدمين ← كونفج ← "+ SSH": الوضع SSL أو Payload أو SSL+Payload أو مباشر. الـ Payload بيدعم `[crlf]` و`[host]` و`[port]` و`[host_port]` و`[protocol]`.
- **استيراد لينك:** "استيراد لينك" بيفكّ vless/vmess/trojan/ssh ويعرض الحقول، والناقص بيفضل فاضي ومكتوب فوق.
- **الدردشة:** صور وفيديو وملفات (حد أقصى 15 ميجا) وتسجيل صوت. على Render لازم `STORAGE_CHAT_ID` عشان الملفات ما تضيعش.

## حقوق
المطوّر: ahmedmobark — قناة واتساب: https://whatsapp.com/channel/0029Vb7Tdre8qJ01I3DioT01 — تليجرام: https://t.me/SE_EH0

## عنوان السيرفر (تلقائي، المستخدم مش بيعدّله)
التطبيق مفيهوش خانة عنوان. بيحدده تلقائي بالترتيب: ملف إعدادات على الموقع (`remote`) ← آخر عنوان نجح ← العنوان المدمج في `app/assets/server.json`، وبيفحص `/api/health` على كل واحد ويختار أول واحد شغال.

لتغيير العنوان من غير بناء جديد: اعمل Gist عام فيه ملف `server.json`:
```json
{ "servers": ["http://de28.spaceify.eu:26255"] }
```
وحط رابط الـ raw بتاعه في `remote` جوه `app/assets/server.json` (مرة واحدة) وابني APK. بعد كده غيّر الـ Gist بس.

## الإشارة والبيانات
وإنت متصل بتظهر قوة الإشارة (زمن استجابة عبر النفق نفسه)، وسرعة وحجم التنزيل والرفع، واستهلاك الجلسة والإجمالي (محفوظ على الجهاز).

## الاستخدام من غير نت (أوفلاين)
- **تحقق تليجرام مرة واحدة بس** (أول مرة). بعدها التوكن والمستخدم والملفات بتتحفظ على الجهاز، والتطبيق بيفتح فوراً حتى من غير نت.
- الملفات (الكونفجات) بتتحمّل مرة من السيرفر وتتحفظ. بعد كده زرار Connect بيشتغل من النسخة المحفوظة ومبيحتاجش السيرفر خالص.
- مهم: النفق نفسه لازم يلاقي شبكة (بيانات موبايل أو واي فاي) يعدّي منها، زي NetMod و HTTP Custom. لو مفيش شبكة خالص هتظهر رسالة واضحة بدل خطأ غامض.
- الخروج التلقائي بيحصل بس لو السيرفر رفض التوكن فعلاً (حظر). انقطاع النت مش بيخرّجك.
- التوكن صلاحيته سنة، وحتى لو بيانات السيرفر ضاعت (restart) بيرجّع المستخدم من التوكن من غير تحقق جديد.

## الاتصال (على طريقة NetMod / HTTP Custom)
- بيعرض مراحل الاتصال: الاتصال ← TLS (SNI) ← Payload ← مصادقة SSH ← إنشاء النفق.
- مهلة الاتصال 70 ثانية (كانت 10 وده كان بيفشّل SSH قبل ما يخلص).
- رسائل الخطأ بالعربي: DNS / مهلة / رفض / باسورد غلط / SNI أو Payload مرفوض.
- مراقبة النفق: لو SSH وقع بيتقفل الاتصال وبتظهر رسالة بدل ما يفضل شكله متصل.
- Payload بيدعم: `[crlf] [cr] [lf] [host] [port] [sni] [host_port] [netData] [ssh] [protocol] [method] [ua]` و`[ws]` (طلب WebSocket Upgrade جاهز مع Host و Key، مناسب لـ Cloudflare) و`[sni]` (دومين الـ TLS — استخدمه في هيدر Host لما السيرفر ورا Cloudflare/CDN) و`[split]` (نص ثانية) و`[delay_split]` (ثانية ونص) و`[instant_split]` (من غير انتظار).

## رفع الباك إند على Spaceify
شوف `SPACEIFY.md`.

## هيكل الطبقة الأصلية (Native) بعد التعديل
- مكتبة النفق `libhev-socks5-tunnel.so` بتتبني في الـ CI من سورس hev الرسمي (مش بتتسحب جاهزة من v2rayNG).
- `tools/gen_tproxy.py` بيقرا جدول الدوال من `hev-jni.c` ويولّد كلاس Java `TProxyService` مطابق للمكتبة بالتعريف، فمفيش `JNI_ERR`.
- لو بناء السورس فشل لأي سبب، الـ workflow بيرجع للمكتبة الجاهزة (ممكن تفشل على بعض الإصدارات).
- الـ APK الناتج بيتحمّل من Actions ← artifact اسمه `shadow-apk`.


## بايثون مدمج داخل التطبيق (بدل Termux)
- السكريبتات بتشتغل جوه التطبيق نفسه عن طريق Chaquopy: زر التشغيل بيفتح كونسول فيه الخرج ومكان للـ input وزر إيقاف.
- **إصلاح تلقائي + تقرير**: المكتبات الناقصة (pure-python) بتتنزل لوحدها، Tab/مسافات، علامات تنصيص منسوخة من الشات، print بصيغة Python 2، مسارات Termux، شهادات SSL، وأوامر `pip install` جوه السكريبت. وأي خطأ تاني بيتفسّر بالعربي مع رقم السطر.
- مكتبات native (numpy, pillow, lxml...) لازم تتضاف في `android_native/python/requirements-build.txt` وتعيد البناء.
- الـ workflow بيجرّب أكتر من نسخة Chaquopy، ولو مفيش متوافقة بيبني من غير بايثون (والتطبيق بيرجع لـ Termux).
- الكود: `android_native/python/shadow_runner.py`.
