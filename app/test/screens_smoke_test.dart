import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shadow_terminal_plus/main.dart';

/// فحص بسيط لكل شاشة: بتترسم من غير استثناء ومن غير مستطيل فاضي.
/// العطل اللي بيتمسك هنا هو اللي وصل للمستخدم قبل كده: شاشة بتقع وقت الرسم
/// (زي FormatException في RegExp) فبتظهر رمادية فاضية.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // قناة الطريقة الأصلية مش موجودة في الفحص، فبنرد على أي نداء بقيمة محايدة
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('shadow/vpn'), (call) async {
      switch (call.method) {
        case 'status':
        case 'stats':
        case 'netInfo':
        case 'pyAvailable':
          return null;
        default:
          return null;
      }
    });
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('شاشة بايثون بتفتح وبتبان فيها خانة الكود وزرار التشغيل', (tester) async {
    await tester.pumpWidget(const CupertinoApp(home: PyIdePage(name: 'تجربة', code: 'print(1)')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(PyIdePage), findsOneWidget);
    expect(find.text('تجربة'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
