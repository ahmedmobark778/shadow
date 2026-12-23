import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shadow_terminal_plus/api.dart';
import 'package:shadow_terminal_plus/main.dart';

/// فحص بدون محاكي: التطبيق بيتبني، شاشة الدخول بتترسم، ووضع WireGuard مقفول
/// على غير الأدمن. اللي مش بيغطيه: إن التطبيق يفتح فعلاً على أندرويد —
/// ده ما بيتأكدش غير على موبايل حقيقي.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    Api.user = null;
    Api.token = null;
  });

  testWidgets('شاشة الدخول بتتبني وبتترسم', (tester) async {
    await tester.pumpWidget(CupertinoApp(
      theme: const CupertinoThemeData(primaryColor: kAccent),
      builder: (ctx, child) => Directionality(textDirection: TextDirection.rtl, child: child!),
      home: const LoginPage(),
    ));
    // طلب /auth/methods بيفشل في الاختبار (مفيش نت) وده متوقع — التطبيق بيكمّل.
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(LoginPage), findsOneWidget);
    expect(find.text('Shadow Tunnel Plus'), findsOneWidget);
    expect(find.text('تسجيل دخول بالتليجرام'), findsOneWidget);
    expect(find.text('تليجرام'), findsOneWidget);
    expect(find.text('يوزر'), findsOneWidget);
  });

  test('مستخدم عادي = مش أدمن', () {
    Api.user = {'role': 'user'};
    expect(Api.isAdmin, isFalse);
    Api.user = {'role': 'admin'};
    expect(Api.isAdmin, isTrue);
    Api.user = null;
    expect(Api.isAdmin, isFalse);
  });

  test('مدخل WireGuard متلفّف بـ Api.isAdmin في الشاشة', () {
    final src = File('lib/main.dart').readAsStringSync();
    // المدخل في الشاشة
    final i = src.indexOf("WireGuard (أقل لاج)");
    expect(i, greaterThan(0), reason: 'مدخل WireGuard مش موجود — لو اتشال، الفحص ده محتاج يتحدّث');
    final before = src.substring(i - 400 < 0 ? 0 : i - 400, i);
    expect(before.contains('Api.isAdmin'), isTrue,
        reason: 'مدخل WireGuard مش متلفّف بـ Api.isAdmin — يعني مستخدم عادي هيشوفه');
    // والاتصال نفسه كمان
    final j = src.indexOf('wgMode = wgSel != null && modePref == \'1\'');
    expect(j, greaterThan(0));
    final after = src.substring(j, j + 80);
    expect(after.contains('Api.isAdmin'), isTrue,
        reason: 'وضع WireGuard بيتفعّل لغير الأدمن لو القيمة المحفوظة كانت من حساب أدمن');
  });
}
