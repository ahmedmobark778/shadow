# Maro Tunnel VPN

تطبيق أندرويد لبناء نفق SSH مع دعم V2Ray/Xray.

## المكوّنات
- `app/` تطبيق Flutter (الواجهة والمنطق).
- `android_native/` محرك النفق: SSH عبر TLS/SNI، أوضاع الـ payload، وربط Xray.
- `backend/` سيرفر Node: تسجيل الدخول (كود من بوت تليجرام، أو إيميل وباسورد)، وإدارة السيرفرات والإعدادات.

## التشغيل
1. الباك اند: انسخ `.env.example` إلى `.env` واملأ القيم، ثم `npm install && npm start`.
2. التطبيق: اضبط عنوان السيرفر في `app/assets/server.json` (أو وقت البناء بـ `--dart-define=API_BASE=...`).
3. البناء: ارفع الريبو على GitHub وشغّل الـ workflow الموجود في `.github/workflows/build.yml`، أو `flutter build apk`.

## تسجيل الدخول
- تليجرام: `/api/auth/start` ثم البوت يبعت كود، والتطبيق يتابع `/api/auth/status/:code`.
- يوزر وباسورد: `POST /api/auth/register` و `POST /api/auth/login`. الباسورد متخزن scrypt مع salt، والتوكن JWT زي مسار تليجرام.
- كود التحقق بيتبعت SMS: `POST /api/auth/verify` و `POST /api/auth/resend`. الحساب مش بيدخل قبل التفعيل.
- SMS: إما Twilio (`SMS_PROVIDER=twilio` + `TWILIO_SID/TOKEN/FROM`) أو أي بوابة برابط HTTP (`SMS_URL` فيه `{to}` و `{text}`). لو مش متظبط، التسجيل بيفتح من غير كود.
- كود الدعوة (مجاني وبيوقف الحسابات الوهمية): الأدمن بيحدد كود من لوحة التحكم (`PUT /api/admin/settings` بحقل `signupCode`)، وأي حد بيعمل حساب لازم يكتبه. لو الحقل فاضي، التسجيل مفتوح للكل.
- قفل التسجيل خالص: نفس المسار بحقل `signupOpen=false`، وساعتها الأدمن بس هو اللي يعمل الحسابات.
- استرجاع الباسورد: مفيش. الأدمن بيغيّر الباسورد من لوحة التحكم.
- يوزر الأدمن: حط `OWNER_USERNAME` في `.env` عشان الحساب ده يبقى أدمن.

## ملاحظات
- التطبيق مستقل بهويته: `com.omarvpn.tunnel`.
- ملفات المفاتيح والتوكنات مش موجودة هنا. لازم تحط بتاعتك انت.
