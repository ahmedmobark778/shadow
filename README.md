# Maro Tunnel VPN

تطبيق أندرويد لبناء نفق SSH مع دعم V2Ray/Xray.

## المكوّنات
- `app/` تطبيق Flutter (الواجهة والمنطق).
- `android_native/` محرك النفق: SSH عبر TLS/SNI، أوضاع الـ payload، وربط Xray.
- `backend/` سيرفر Node: تسجيل الدخول بكود من بوت تليجرام، وإدارة السيرفرات والإعدادات.

## التشغيل
1. الباك اند: انسخ `.env.example` إلى `.env` واملأ القيم، ثم `npm install && npm start`.
2. التطبيق: اضبط عنوان السيرفر في `app/assets/server.json` (أو وقت البناء بـ `--dart-define=API_BASE=...`).
3. البناء: ارفع الريبو على GitHub وشغّل الـ workflow الموجود في `.github/workflows/build.yml`، أو `flutter build apk`.

## ملاحظات
- التطبيق مستقل بهويته: `com.omarvpn.tunnel`.
- ملفات المفاتيح والتوكنات مش موجودة هنا. لازم تحط بتاعتك انت.
