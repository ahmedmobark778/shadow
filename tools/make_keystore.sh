#!/usr/bin/env bash
# بيولّد مفتاح توقيع جديد ويطبعلك القيم اللي تحطها في GitHub ← Settings ← Secrets ← Actions
# ملاحظة: التوقيع بمفتاح جديد = المستخدمين لازم يشيلوا النسخة القديمة مرة واحدة قبل التثبيت.
set -e
read -rsp "اختار كلمة سر قوية للمفتاح: " PASS; echo
keytool -genkeypair -keystore shadow-release.jks -storepass "$PASS" -keypass "$PASS" \
  -alias shadow -keyalg RSA -keysize 4096 -validity 10000 -dname "CN=Shadow Tunnel, O=ShadowExploit, C=EG"
echo; echo "== Secret: KEYSTORE_PASSWORD =="; echo "(كلمة السر اللي كتبتها)"
echo "== Secret: KEYSTORE_BASE64 =="; base64 -w0 shadow-release.jks; echo
echo; echo "احتفظ بنسخة shadow-release.jks في مكان آمن ولا ترفعها على GitHub."
