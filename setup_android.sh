#!/usr/bin/env bash
# بيجهز مشروع أندرويد كامل: flutter create + نسخ كود Kotlin + تعديل Manifest و Gradle
set -e
ROOT="$(cd "$(dirname "$0")" && pwd)"; cd "$ROOT/app"
PKG="com.shadow.shadow_terminal_plus"
[ -d android ] || flutter create . --org com.shadow --project-name shadow_terminal_plus --platforms android
KDIR="android/app/src/main/kotlin/$(echo $PKG | tr . /)"
mkdir -p "$KDIR" android/app/libs android/app/src/main/kotlin/com/v2ray/ang/service
for f in MainActivity ShadowVpnService TunBridge LinkParser SshEngine WgEngine HostResolver TunnelSupervisor WarpRegistrar PyKeepAlive Diagnose; do sed "s/PKG/$PKG/g" "$ROOT/android_native/$f.kt" > "$KDIR/$f.kt"; done
# بايثون مدمج (Chaquopy): مفيش نسخة من غير بايثون.
# PyBridge الحقيقي بيتنسخ دايماً، و patch_python.py لو ما قدرش يظبط Chaquopy بيفشل،
# و set -e بيوقف السكربت، فالبناء بيفشل بسببه بدل ما يطلع APK من غير بايثون.
rm -f "$KDIR/PyBridge.kt"
sed "s/PKG/$PKG/g" "$ROOT/android_native/PyBridge.kt" > "$KDIR/PyBridge.kt"
mkdir -p android/app/src/main/python
cp "$ROOT"/android_native/python/*.py android/app/src/main/python/
python3 "$ROOT/tools/patch_python.py" "$ROOT"
# اسم كلاس الـ JNI لازم يطابق اللي مكتوب جوه libhev-socks5-tunnel.so (الـ workflow بيكتشفه)، وإلا التحميل بيفشل.
# بنولّد كلاس لكل مسار مكتشف، والكود بيتربط بالأول. الافتراضي لو مفيش اكتشاف: com/v2ray/ang/service/TProxyService
TP_LIST="$(grep -E '^[A-Za-z0-9_/]+$' "$ROOT/native/tproxy_class.txt" 2>/dev/null || true)"
[ -n "$TP_LIST" ] || TP_LIST="com/v2ray/ang/service/TProxyService"
if [ ! -d "$ROOT/native/tproxy_gen" ]; then
  echo "$TP_LIST" | grep -qx "com/v2ray/ang/service/TProxyService" || TP_LIST="$TP_LIST"$'\n'"com/v2ray/ang/service/TProxyService"
fi
TP_FIRST=""
while IFS= read -r TP_CLASS; do
  [ -n "$TP_CLASS" ] || continue
  TP_PKG_PATH="$(dirname "$TP_CLASS")"; TP_NAME="$(basename "$TP_CLASS")"; TP_PKG="$(echo "$TP_PKG_PATH" | tr / .)"
  [ -n "$TP_FIRST" ] || TP_FIRST="$TP_PKG.$TP_NAME"
  echo "hev JNI class: $TP_PKG.$TP_NAME"
  mkdir -p "android/app/src/main/java/$TP_PKG_PATH"
  rm -f "android/app/src/main/kotlin/$TP_PKG_PATH/$TP_NAME.kt"
  if [ -f "$ROOT/native/tproxy_gen/$TP_PKG_PATH/$TP_NAME.java" ]; then
    # الكلاس اتولّد من سورس hev نفسه: مطابق للمكتبة المبنية 100%
    cp "$ROOT/native/tproxy_gen/$TP_PKG_PATH/$TP_NAME.java" "android/app/src/main/java/$TP_PKG_PATH/$TP_NAME.java"
  else
    cat > "android/app/src/main/java/$TP_PKG_PATH/$TP_NAME.java" <<JV
package $TP_PKG;

// الاسم والـ package لازم يطابقوا اللي جوه libhev-socks5-tunnel.so، والدوال التلاتة لازم تفضل
public class $TP_NAME {
    static { System.loadLibrary("hev-socks5-tunnel"); }

    // التوقيعات دي لازم تطابق جدول JNINativeMethod في src/hev-jni.c بالحرف،
    // وإلا RegisterNatives بيفشل وJNI_OnLoad بيرجع JNI_ERR (اللي حصل في 250:
    // TProxyIsRunning كانت ناقصة أصلاً، واتنين راجعين void بدل boolean).
    public static native boolean TProxyStartService(String configPath, int fd);
    public static native boolean TProxyStopService();
    public static native boolean TProxyIsRunning();
    public static native long[] TProxyGetStats();
}
JV
  fi
done <<< "$TP_LIST"
# باقي الكود بينادي TProxyService، فبنربطه بالكلاس المكتشف بـ import alias
for f in MainActivity ShadowVpnService TunBridge; do
  sed -i "s#^import com.v2ray.ang.service.TProxyService\$#import $TP_FIRST as TProxyService#" "$KDIR/$f.kt"
done
if [ -f "$ROOT/native/libv2ray.aar" ]; then
  cp "$ROOT/native/libv2ray.aar" android/app/libs/
  # geoip.dat (16MB) + geosite.dat (12MB) جايين جوه الـ AAR، وبنشيلهم منه قبل ما Gradle يدمجهم.
  # إعدادات Xray بتاعتنا مش بتستخدم أي قاعدة geo، فمفيش أي وظيفة بتتأثر — بس الـ APK بيصغر 28 ميجا.
  ( cd android/app/libs && zip -q -d libv2ray.aar "assets/geoip.dat" "assets/geosite.dat" 2>/dev/null || true )
else
  echo "⚠️ حط libv2ray.aar في native/"
fi
if [ -d "$ROOT/native/jniLibs" ]; then mkdir -p android/app/src/main/jniLibs && cp -r "$ROOT/native/jniLibs/." android/app/src/main/jniLibs/; fi
cat > android/app/proguard-rules.pro <<'RULES'
-keep class com.jcraft.jsch.** { *; }
-keep class com.v2ray.ang.** { *; }
-keep class hev.** { *; }
-keep class go.** { *; }
-keep class libv2ray.** { *; }
-keep class com.chaquo.python.** { *; }
-keep class com.wireguard.** { *; }
-dontwarn com.wireguard.**
-dontwarn com.jcraft.jsch.**
-dontwarn org.ietf.jgss.**
-dontwarn org.slf4j.**
-dontwarn org.apache.logging.log4j.**
-dontwarn com.sun.jna.**
-dontwarn javax.naming.**
RULES
if [ -d "$ROOT/native/icons" ]; then cp -r "$ROOT/native/icons/." android/app/src/main/res/; fi
python3 - <<PY
import re,glob,os
m=open('android/app/src/main/AndroidManifest.xml').read()
if 'ShadowVpnService' not in m:
    perms='''<uses-permission android:name="android.permission.INTERNET"/>
    <uses-permission android:name="android.permission.ACCESS_NETWORK_STATE"/>
    <uses-permission android:name="android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS"/>
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE"/>
    <uses-permission android:name="android.permission.WAKE_LOCK"/>
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_SPECIAL_USE"/>
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS"/>
    <uses-permission android:name="android.permission.RECORD_AUDIO"/>
    <queries>
        <intent><action android:name="android.intent.action.VIEW"/><data android:scheme="https"/></intent>
    </queries>
    '''
    svc='''<service android:name=".ShadowVpnService" android:exported="false"
            android:permission="android.permission.BIND_VPN_SERVICE" android:foregroundServiceType="specialUse">
            <intent-filter><action android:name="android.net.VpnService"/></intent-filter>
            <property android:name="android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE" android:value="vpn"/>
        </service>
    '''
    m=m.replace('<application','%s<application'%perms,1)
    m=re.sub(r'(<application[^>]*?)>',r'\1 android:usesCleartextTraffic="true">',m,1)
    m=m.replace('</application>',svc+'</application>')
if 'PyKeepAlive' not in m:
    pysvc='''<service android:name=".PyKeepAlive" android:exported="false" android:foregroundServiceType="specialUse">
            <property android:name="android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE" android:value="python"/>
        </service>
    '''
    m=m.replace('</application>',pysvc+'</application>')
    open('android/app/src/main/AndroidManifest.xml','w').write(m)
    open('android/app/src/main/AndroidManifest.xml','w').write(m)
m=open('android/app/src/main/AndroidManifest.xml').read()
if 'shadowterminal' not in m:
    link='''<intent-filter><action android:name="android.intent.action.VIEW"/><category android:name="android.intent.category.DEFAULT"/><category android:name="android.intent.category.BROWSABLE"/><data android:scheme="shadowterminal" android:host="done"/></intent-filter>
            <meta-data android:name="flutter_deeplinking_enabled" android:value="false"/>
        '''
    m=m.replace('</activity>',link+'</activity>',1)
    open('android/app/src/main/AndroidManifest.xml','w').write(m)

KTS_PATCH = """// shadow-compilesdk: بعض الـ plugins قديمة ومترجمة بـ compileSdk أقل من المطلوب
subprojects {
    afterEvaluate {
        val ext = extensions.findByName("android")
        if (ext != null) {
            val cur = try { ext.javaClass.getMethod("getCompileSdk").invoke(ext) as? Int } catch (e: Throwable) { null }
            if (cur == null || cur < 36) {
                try { ext.javaClass.getMethod("setCompileSdk", Int::class.javaObjectType).invoke(ext, 36) }
                catch (e: Throwable) { try { ext.javaClass.getMethod("compileSdkVersion", Int::class.javaPrimitiveType).invoke(ext, 36) } catch (e2: Throwable) {} }
            }
        }
    }
}

"""
GROOVY_PATCH = """// shadow-compilesdk
subprojects {
    afterEvaluate { p ->
        if (p.hasProperty('android')) {
            try { if (p.android.compileSdkVersion == null || p.android.compileSdkVersion.replace('android-', '').toInteger() < 36) { p.android.compileSdkVersion 36 } } catch (Throwable t) { try { p.android.compileSdkVersion 36 } catch (Throwable t2) {} }
        }
    }
}

"""
for rg,patch in (('android/build.gradle.kts',KTS_PATCH),('android/build.gradle',GROOVY_PATCH)):
    if os.path.exists(rg):
        t=open(rg).read()
        if 'shadow-compilesdk' not in t: open(rg,'w').write(patch+t)
m=open('android/app/src/main/AndroidManifest.xml').read()
m=re.sub(r'(<application[^>]*?android:label=")[^"]*(")', lambda x: x.group(1)+'Shadow Tunnel Plus'+x.group(2), m, 1)
open('android/app/src/main/AndroidManifest.xml','w').write(m)
for g in glob.glob('android/app/build.gradle*'):
    s=open(g).read()
    if 'libv2ray.aar' not in s:
        kts=g.endswith('.kts')
        # com.wireguard.android:tunnel = مكتبة WireGuard الرسمية (نفق wireguard-go) لوضع WireGuard
        dep = ('files("libs/libv2ray.aar")','"com.github.mwiede:jsch:0.2.18"','"com.wireguard.android:tunnel:1.0.20260102"') if kts else ("files('libs/libv2ray.aar')","'com.github.mwiede:jsch:0.2.18'","'com.wireguard.android:tunnel:1.0.20260102'")
        s+='\ndependencies {\n    implementation(%s)\n    implementation(%s)\n    implementation(%s)\n}\n'%dep
        s=re.sub(r'minSdk(Version)?(\s*=\s*|\s+)(flutter\.minSdkVersion|\d+)', lambda m: 'minSdk%s%s24'%(m.group(1) or '', m.group(2)), s)
        open(g,'w').write(s)
    if 'shadow-lint' not in s:
        isk=g.endswith('.kts')
        lint_block=('android {\n    // shadow-lint\n    lint {\n        checkReleaseBuilds = false\n        abortOnError = false\n    }' if isk
                    else 'android {\n    // shadow-lint\n    lint {\n        checkReleaseBuilds false\n        abortOnError false\n    }')
        s=re.sub(r'android\s*\{', lambda x: lint_block, s, 1)
        open(g,'w').write(s)
    if 'shadow-r8' not in s:
        isk2=g.endswith('.kts')
        blk=('\n// shadow-r8\nandroid {\n    buildTypes {\n        getByName("release") {\n            isMinifyEnabled = false\n            isShrinkResources = false\n            proguardFiles("proguard-rules.pro")\n        }\n    }\n}\n' if isk2
             else '\n// shadow-r8\nandroid {\n    buildTypes {\n        release {\n            minifyEnabled false\n            shrinkResources false\n            proguardFiles "proguard-rules.pro"\n        }\n    }\n}\n')
        s=s+blk
        open(g,'w').write(s)
    # shadow-pack: ضغط المكتبات الأصلية (.so) جوه الـ APK.
    # قبل كده كانت متخزّنة من غير ضغط (extractNativeLibs=false) فالملف كان 151 ميجا.
    # الضغط بينزّل الحجم لنصّه تقريباً من غير ما نشيل أي معمارية أو أي مكتبة؛
    # أندرويد بيفكّها وقت التثبيت زي أي تطبيق عادي.
    if 'shadow-pack' not in s:
        iskp=g.endswith('.kts')
        pack=('\n// shadow-pack\nandroid {\n    packaging {\n        jniLibs {\n            useLegacyPackaging = true\n        }\n    }\n}\n' if iskp
              else '\n// shadow-pack\nandroid {\n    packagingOptions {\n        jniLibs {\n            useLegacyPackaging = true\n        }\n    }\n}\n')
        s=s+pack
        open(g,'w').write(s)
    if 'shadow-sign' not in s:
        isk3=g.endswith('.kts')
        sign=('\n// shadow-sign\nval ksPath: String? = System.getenv("KS_PATH")\nif (ksPath != null && file(ksPath).exists()) {\n    android {\n        signingConfigs {\n            create("shadowRelease") {\n                storeFile = file(ksPath)\n                storePassword = System.getenv("KS_PASS")\n                keyAlias = "shadow"\n                keyPassword = System.getenv("KS_PASS")\n                enableV1Signing = true\n                enableV2Signing = true\n            }\n        }\n        buildTypes {\n            getByName("release") { signingConfig = signingConfigs.getByName("shadowRelease") }\n        }\n    }\n}\n' if isk3
              else '\n// shadow-sign\ndef ksPath = System.getenv("KS_PATH")\nif (ksPath != null && new File(ksPath).exists()) {\n    android {\n        signingConfigs {\n            shadowRelease {\n                storeFile file(ksPath)\n                storePassword System.getenv("KS_PASS")\n                keyAlias "shadow"\n                keyPassword System.getenv("KS_PASS")\n                enableV1Signing true\n                enableV2Signing true\n            }\n        }\n        buildTypes {\n            release { signingConfig signingConfigs.shadowRelease }\n        }\n    }\n}\n')
        s=s+sign
        open(g,'w').write(s)
PY
flutter pub get
echo "✅ جاهز. شغّل: cd app && flutter run   (أو flutter build apk --release)"


