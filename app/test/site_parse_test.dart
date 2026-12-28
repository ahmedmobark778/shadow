import 'package:flutter_test/flutter_test.dart';
import 'package:shadow_terminal_plus/site.dart';

/// بيانات تجريبية بس — مفيش أي باسورد أو حساب حقيقي في الملف ده.
void main() {
  group('parseSiteAccount: البورت والنوع', () {
    test('صفحة فيها 80 و443 مع بعض = بناخد 443 (SSL/TLS)', () {
      const page = '''
Server: 203.0.113.9
Username: u1234567
Password: demo-pass
Port: 80
Port: 443
''';
      final a = parseSiteAccount(page, ws: true, section: 'websocket');
      expect(a, isNotNull);
      final r = a!;
      expect(r.port, 443);
      expect(r.kind, 'ssl');
      expect(r.payloadOn80, isFalse);
      expect(r.link.contains('mode=ssl'), isTrue);
    });

    test('صفحة فيها 80 بس = حساب طلب، وبيتعرف عليه', () {
      const page = '''
Host: 203.0.113.10
Username: u7654321
Password: demo-pass
Port: 80
''';
      final a = parseSiteAccount(page, ws: true, section: 'websocket');
      expect(a, isNotNull);
      final r = a!;
      expect(r.port, 80);
      expect(r.kind, 'ws');
      expect(r.payloadOn80, isTrue);
      expect(r.link.contains('mode=payload'), isTrue);
    });

    test('قسم Websocket من غير بورت مكتوب = 80', () {
      const page = '''
Server: 203.0.113.11
Username: u1111111
Password: demo-pass
''';
      final a = parseSiteAccount(page, ws: true, section: 'websocket');
      expect(a, isNotNull);
      final r = a!;
      expect(r.port, 80);
      expect(r.payloadOn80, isTrue);
    });

    test('قسم STunnel من غير بورت مكتوب = 443', () {
      const page = '''
Server: 203.0.113.12
Username: u2222222
Password: demo-pass
''';
      final a = parseSiteAccount(page, ws: false, section: 'stunnel');
      expect(a, isNotNull);
      final r = a!;
      expect(r.port, 443);
      expect(r.kind, 'ssl');
      expect(r.payloadOn80, isFalse);
    });
  });
}
