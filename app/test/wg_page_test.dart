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

  // تحميل الملفات المحفوظة بيحصل في async حقيقي (prefs + ملفات جوه التطبيق)،
  // والفحص الواجهي بيعيش في زمن وهمي فمش بيستناه. فبنفحص التحميل نفسه هنا،
  // والفحص الواجهي فوق بيفضل بيتأكد إن الصفحة بتترسم من غير استثناء.
  test('WgStore.load بيقرا الملف المحفوظ وبيطلّع الـ Endpoint', () async {
    SharedPreferences.setMockInitialValues({
      'wg_profiles': '[{"id":"u1","name":"ملفي","conf":"[Interface]\\nPrivateKey = a\\nAddress = 10.0.0.2/32\\n\\n[Peer]\\nPublicKey = b\\nEndpoint = 1.2.3.4:51820\\nAllowedIPs = 0.0.0.0/0\\n"}]'
    });
    final l = await WgStore.load();
    expect(l.length, 1);
    expect(l.first.name, 'ملفي');
    expect(l.first.endpoint, '1.2.3.4:51820');
  });

  test('WgProfile بيفك الحقول بأي حالة حروف', () {
    const conf = '[Interface]\nprivatekey = a\naddress = 10.0.0.2/32\n\n[Peer]\nPUBLICKEY = b\nendpoint = 1.2.3.4:51820\n';
    const p = WgProfile(id: 'x', name: 'x', conf: conf);
    expect(p.endpoint, '1.2.3.4:51820');
    expect(p.address, '10.0.0.2/32');
    expect(p.problem, '');   // ملف كامل: مفيش سبب رفض
  });
}
