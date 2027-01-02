# ملفات النواة (لازم تنزلها إنت، مش بتتضمن في المشروع)
1. `libv2ray.aar`  ← من https://github.com/2dust/AndroidLibXrayLite/releases  (حطه هنا في native/)
2. `libhev-socks5-tunnel.so` لكل معمارية ← من APK أو سورس v2rayNG (https://github.com/2dust/v2rayNG) وحطهم:
   - native/jniLibs/arm64-v8a/libhev-socks5-tunnel.so
   - native/jniLibs/armeabi-v7a/libhev-socks5-tunnel.so
   (ممكن تفك APK بتاع v2rayNG وتاخدهم من مجلد lib/)
استخدم AAR و .so من نفس إصدار v2rayNG عشان يتطابقوا.
