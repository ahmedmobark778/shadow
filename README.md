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
- إيميل وباسورد: `POST /api/auth/register` و `POST /api/auth/login`. الباسورد متخزن scrypt مع salt، والتوكن JWT زي مسار تليجرام.
- مفيش استرجاع باسورد لسه؛ لو ضاع باسورد، الأدمن بيغيّره من قاعدة البيانات أو بيحذف الحساب ويتعمل من جديد.

## ملاحظات
- التطبيق مستقل بهويته: `com.omarvpn.tunnel`.
- ملفات المفاتيح والتوكنات مش موجودة هنا. لازم تحط بتاعتك انت.
