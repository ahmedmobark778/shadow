# اللي اتصلّح في Shadow Tunnel Plus

الملفات المعدّلة: `android_native/ShadowVpnService.kt`، `android_native/SshEngine.kt`، `android_native/LinkParser.kt`،
`android_native/python/shadow_runner.py`، `setup_android.sh`، `app/lib/main.dart`، `app/lib/api.dart`، `.gitignore`، `README.md`،
و`backend/` بقى نسخة من نفس السيرفر المصلّح اللي في مشروع `test`.

## 1) حاجات كانت بتكسر التطبيق
| الملف:السطر | المشكلة | الإصلاح |
|---|---|---|
| `ShadowVpnService.kt` — `startFg()` | `Notification.Builder(this, channel)` موجود من أندرويد 8 بس، و`minSdk` عندك 24. على أندرويد 7 التطبيق كان **بيقفل** أول ما تدوس Connect (`NoSuchMethodError`). | بقى فيه فرع لأندرويد 7 وأقل. |
| `ShadowVpnService.kt` — إعداد `mapdns` | الجهاز بياخد `198.18.0.2` كـ DNS، بس `mapdns` كان مضبوط على `100.64.0.0/10`. يعني استعلامات DNS في وضع SSH كانت بتطلع من النفق ومحدش بيرد عليها → **النت يفتح بالـ IP ويفشل في فتح أي موقع بالاسم**. | الـ range بقى `198.18.0.0/16` اللي جواه عنوان الـ DNS. |
| `LinkParser.kt` — `vmess()` | فك الـ base64 بحروف عادية بس: لينكات كتير بتبقى URL-safe (`-` و `_`) أو من غير padding → `IllegalArgumentException` والكونفج ما يشتغلش. | فك آمن + padding تلقائي. |
| `LinkParser.kt` — `vmess()` | `port` فاضي أو مش رقم → `NumberFormatException`. | `toIntOrNull() ?: 443`. |
| `LinkParser.kt` — `uriBased()` | أي `security` غير `tls` كان بيتعامل كأنه بدون تشفير، فسيرفرات **Reality** (و`xtls`) كانت بتفشل في المصافحة، و`flow` (xtls-rprx-vision) كان بيتشال. | دعم `reality` + `flow` + `xtls`. |
| `SshEngine.kt` — `tls()` | `SNIHostName` بيرفض عناوين IP ويرمي `IllegalArgumentException`، فاتصال SSL بـ SNI = IP كان بيفشل من غير سبب واضح. | بيتخطى الـ SNI لو العنوان IP. |
| `SshEngine.kt` — `handle()` | `ci.read()` بيرجّع `-1` لما التطبيق يقفل السوكيت، و`ByteArray(-1)` بيرمي استثناء في كل مرة تطبيق يقفل اتصال بسرعة. | تحقق قبل القراءة. |
| `setup_android.sh` — المانيفست | كان بيحط **اثنين `<queries>`** في نفس المانيفست، والـ manifest merger بيرفض التكرار. | واحد بس، جواه الاتنين. |
| `shadow_runner.py` — `explain_exception` | فرع `JSONDecodeError` كان بعد `ValueError`، و`JSONDecodeError` أصله `ValueError`، فكان مستحيل يوصل له (رسالة الخطأ كانت عامة). | الترتيب اتصلح. |
| `shadow_runner.py` — `pip_install` | `zip.extractall` من غير فحص للمسارات (zip slip). | بيرفض أي مسار فيه `..` أو مطلق. |
| `shadow_runner.py` — `Run.id` | `time.time()*1000` — تشغيلين في نفس الميلي ثانية بياخدوا نفس الـ id. | عدّاد تسلسلي. |
| `app/lib/api.dart` — `upload()` | لو السيرفر رجّع صفحة HTML/نص (500 مثلاً)، `jsonDecode` كان بيرمي `FormatException` ورسالة الخطأ تطلع مبهمة. | `try/catch`. |
| `app/lib/main.dart` — `_flushOutbox()` | رسالة محفوظة تفشل بسيب سبب غير الشبكة (500 مثلاً) كانت **بتتشال من الطابور وتضيع**. | بتفضل في الطابور إلا لو الدردشة مقفولة. |

## 2) أمان — محتاج قرارك
- **`app/assets/server.json` + `api.dart`:** السيرفر على `http://` عادي، و`Authorization: Bearer <token>` بيعدّي مكشوف على أي واي فاي/شبكة. الحل: دومين بـ HTTPS (Cloudflare مجاني) وغيّر العنوان في `app/assets/server.json`. مش غيّرته لأني مش عارف العنوان الجديد.
- **مفتاح التوقيع في Release اسمه `signing`:** لو الريبو Public، أي حد ينزّل المفتاح ويبني نسخة موقّعة بنفسك تتركب فوق تطبيقك. خلي الريبو Private أو استخدم `KEYSTORE_BASE64` + `KEYSTORE_PASSWORD` في Secrets وامسح الـ Release.
- **التحقق من مفتاح السيرفر مقفول** (`StrictHostKeyChecking=no`) في `SshEngine`: ده معناه سيرفر SSH مزوّر يقدر ياخد الباسورد. سيبته زي ما هو لأنه بيشتغل مع سيرفرات SSH المجانية اللي مفاتيحها بتتغير، بس اعرف المخاطرة.

## 3) اتأكدت منه
- `python3 -m py_compile` على `shadow_runner.py` ✔
- توازن الأقواس في كل ملفات Kotlin و Dart قبل/بعد التعديل زي ما هو (مفيش قوس ناقص) ✔
- **مش متأكد بالتشغيل:** مفيش Flutter ولا Android SDK هنا، فمقدرتش أعمل `flutter build apk` ولا أشغّل الكوتلن. التعديلات دي مراجعة كود، جرّب Build على GitHub Actions الأول.

## 4) فشل الاتصال: HTTP/1.1 400 Bad Request على الـ Payload
**السبب مش في فك اللينك ولا في الـ SSH.** التطبيق بيبعت الـ Payload وبعدين يقرا أول رد. الرد كان 400 من السيرفر/الـ CDN نفسه،
يعني الطلب وصل واترفض. أشهر سببين:
1. **الـ Payload فيه CONNECT** (أو فيه `[method]`) والدومين على Cloudflare — Cloudflare مش بيقبل CONNECT على 443 وبيرد 400.
2. **هيدر Host مش نفس دومين الـ SNI** (مثلاً الـ address IP والـ SNI دومين) — الـ CDN بيرد 400 لو الـ Host مش بتاعه.

**اللي اتغيّر في الكود:**
- `SshEngine`: إضافة `[sni]` كـ placeholder في الـ Payload (دومين الـ TLS) عشان تكتب `Host: [sni]` حتى لو العنوان IP.
- `SshEngine`: الـ diag بقى بيعرض **الطلب اللي اتبعت** (أول سطر) جنب رد السيرفر، فتقدر تشوف بعينك إيه اللي اتبعت.
- `SshEngine`: رسالة الـ 400 بقت بتقول الإعدادات الصح لـ Cloudflare بالحرف.
- `ShadowVpnService`: رد HTTP على الـ Payload بقى **نهائي** — مفيش 3 محاولات عبور على نفس الطلب المرفوض (كان بيضيّع ~6 ثواني ويلخبط الرسالة).

**إعدادات سيرفر ورا Cloudflare:**
- الوضع: **SSL + Payload**، البورت 443.
- SNI = الدومين (مثلاً `sub.example.com`)، والـ address يفضل يكون نفس الدومين.
- الـ Payload:
  `GET / HTTP/1.1[crlf]Host: [sni][crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf]Sec-WebSocket-Key: SGVsbG8sIHdvcmxkIQ==[crlf]Sec-WebSocket-Version: 13[crlf][crlf]`
  (أو `[ws]` بس لو الـ address هو الدومين نفسه.)
- ملاحظة مهمة: Cloudflare مش بيمرّر SSH خام. لازم مزوّد الحساب يكون شغّل جسر WebSocket للـ TCP. لو الـ 400 فضل مع الـ Host الصح، الحساب نفسه مش بيدعم الطريقة دي — هات الـ Payload/SNI/Host من المزوّد، أو استخدم سيرفر SSH متاح مباشرة (وضع SSL من غير Payload).

## 5) البناء على GitHub Actions
- `retention-days: 1` كان بيخلي الـ artifact يختفي بعد يوم، والرن القديم يبان "Artifacts -". بقى 7 أيام.
- `continue-on-error: true` + `if-no-files-found` الافتراضي (warn) كانوا بيخلّوا الرن **يطلع أخضر ومفيش APK**. بقى `if-no-files-found: error` وبدون continue-on-error.
- خطوة جديدة `Check APK exists` بتفشل صريح لو الملف مش موجود أو حجمه مش منطقي، وبتحذّر لو الـ keystore مش موجود (APK متوقّع بمفتاح debug).
- خطوة جديدة بترفع `/tmp/attempt_*.log` في artifact اسمه `build-logs` لو البناء فشل (تقرأ السبب من الموبايل).
- `concurrency` + `timeout-minutes: 60`، و `cache: true` للـ Flutter، وشلت `--no-shrink` (خيار موجود بس مالوش أي تأثير في Flutter الحالي).

## 6) الـ Payload على طريقة NetMod / HTTP Custom (اتصلح)
**السبب الحقيقي لفشل الاتصال:** الـ Payloads دي فيها **طلبين** ورا بعض: طلب تحضيري زي
`GET /cdn-cgi/trace` (بيرد 200 وبودي نصي)، وبعده طلب النفق `GET-RAY /` أو `PATCH /`.
التطبيق كان بيبعتهم الاتنين صح، لكن بعدها كان بيقرا **هيدر** الرد الأول بس ويسيب **بوديه** في الـ stream.
البودي ده كان بيدخل في مصافحة SSH، فالنتيجة إما 400 غامض أو فشل مصافحة.

**الإصلاح في `SshEngine.kt`:**
- كشف تلقائي: لو الـ Payload فيه أكتر من سطر طلب HTTP، أول طلب (أو طلبات) بيتعامل كـ `pre_request`:
  بيتبعت، بيتقرا رده بالكامل (هيدر + بودي حسب Content-Length أو لحد سكوت قصير)، وبيترمي.
- بودي الرد بيتقرا بحلقة بتحتفظ بآخر 5 بايت، فلو ظهر `HTTP/` أو `SSH-` بيرجّعهم للـ stream عشان مصافحة SSH تلاقيهم.
- الطلب الأخير هو طلب النفق، وردّه هو اللي بيتفحص (200 Connection established / 101).
- **الـ Payload العادي (طلب واحد) ما اتغيّرش خالص** — نفس البايتات ونفس مسار `[split]`.
- توكنات جديدة: `[sni]` (دومين الـ TLS)، `[random]`، `[rand]`، `[timestamp]`، `[random-ua]`، و`[ua]` بقى User-Agent حقيقي.
- رسالة الخطأ بقت تسمّي أي توكن مش مدعوم موجود في الـ Payload، بدل "400 Bad Request" العام.

**متأكد منه:** طبّقت نفس منطق التقسيم بـ Python على الـ Payloads اللي في الصور:
اللي فيها طلبين (speedtest + GET-RAY) بتتقسم لـ pre_request + طلب نفق، واللي فيها طلب واحد (PATCH / CONNECT / [ws] / [split]) بتفضل على المسار القديم.
**مش متأكد منه:** الكوتلن نفسه ما اتكومبايلش هنا (مفيش Android SDK)، فالتجربة الحقيقية محتاجة بناء جديد.
