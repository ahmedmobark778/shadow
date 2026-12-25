import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shadow_terminal_plus/wg.dart';

/// الفحص ده اتولد من عطل حقيقي: صفحة WireGuard كانت بتطلع مستطيل رمادي فاضي
/// على الموبايل، والسبب FormatException في RegExp بعلامات (?im) اللي Dart مش بيفهمها.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('WgPage بيفتح ويعرض حاجة (مفيش بروفايل جاهز)', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const CupertinoApp(home: WgPage()));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(WgPage), findsOneWidget);
    expect(find.text('وضع WireGuard'), findsOneWidget);
    expect(find.text('إضافة ملف .conf'), findsOneWidget);
  });

  testWidgets('WgPage بيعرض ملف محفوظ ويقرا الـ Endpoint', (tester) async {
    // getInstance بيحتفظ بنسخة واحدة: من غير resetStatic الفحص التاني بيشوف
    // القيم الفاضية بتاعة الفحص الأول، فالصفحة تفضل فاضية والفحص يفشل.
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({
      'wg_profiles': '[{"id":"u1","name":"ملفي","conf":"[Interface]\\nPrivateKey = a\\nAddress = 10.0.0.2/32\\n\\n[Peer]\\nPublicKey = b\\nEndpoint = 1.2.3.4:51820\\nAllowedIPs = 0.0.0.0/0\\n"}]'
    });
    await tester.pumpWidget(const CupertinoApp(home: WgPage()));
    // الصفحة بتقرا البروفايلات الجاهزة من ملفات جوه التطبيق (rootBundle) قبل ملفات المستخدم،
    // فالتحميل بياخد أكتر من ٣٠٠ مللي في الفحص. بنستنى لحد ما تظهر بدل ما نفترض مدة.
    for (var i = 0; i < 25 && find.text('ملفي').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('ملفي'), findsOneWidget);
    expect(find.text('1.2.3.4:51820'), findsOneWidget);
  });

  test('WgProfile بيفك الحقول بأي حالة حروف', () {
    const conf = '[Interface]\nprivatekey = a\naddress = 10.0.0.2/32\n\n[Peer]\nPUBLICKEY = b\nendpoint = 1.2.3.4:51820\n';
    const p = WgProfile(id: 'x', name: 'x', conf: conf);
    expect(p.endpoint, '1.2.3.4:51820');
    expect(p.address, '10.0.0.2/32');
    expect(p.problem, '');   // ملف كامل: مفيش سبب رفض
  });
}
