import 'package:flutter_test/flutter_test.dart';
import 'package:shadow_terminal_plus/servers.dart';

/// بيانات تجريبية بس — مفيش أي باسورد حقيقي في الملف ده.
void main() {
  group('parseServerLine: host:port@user:pass', () {
    test('سطر كامل بمسافات حواليه', () {
      final q = parseServerLine(
          '  198.51.100.7:443@provider.example-user:se*cr:et  ');
      expect(q.error, isNull);
      final s = q.line!;
      expect(s.host, '198.51.100.7');
      expect(s.port, 443);
      // اليوزر فيه نقط وشرطة زي أسماء المزوّدين
      expect(s.user, 'provider.example-user');
      // الباسورد فيه نجمة ونقطتين، والنقطتين بتفضل جزء منه
      expect(s.password, 'se*cr:et');
      expect(s.fromLink, isFalse);
      // سطر عادي مش بيحدد وضع ولا SNI: كل ملف بيفضل على وضعه
      expect(s.mode, '');
      expect(s.sni, '');
    });

    test('من غير بورت = 22', () {
      final q = parseServerLine('host.example@user1:pw1');
      expect(q.error, isNull);
      expect(q.line!.port, 22);
      expect(q.line!.host, 'host.example');
    });

    test('بورت 80 بيتقرا زي ما هو (مش بيفترض 443)', () {
      final q = parseServerLine('198.51.100.9:80@user1:pw1');
      expect(q.error, isNull);
      expect(q.line!.port, 80);
    });

    test('لينك ssh:// بياخد الوضع والـ SNI والـ Payload', () {
      final q = parseServerLine(
          'ssh://u1:p1@host.example:443?mode=ssl&sni=api.hcaptcha.com');
      expect(q.error, isNull);
      final s = q.line!;
      expect(s.mode, 'ssl');
      expect(s.sni, 'api.hcaptcha.com');
      expect(s.port, 443);
      expect(s.fromLink, isTrue);
      expect(s.user, 'u1');
      expect(s.password, 'p1');
    });

    test('لينك ssh:// ببايلود', () {
      final q = parseServerLine(
          'ssh://u1:p1@host.example:443?mode=ssl_payload&sni=a.example&payload=GET%20%2F%20HTTP%2F1.1');
      expect(q.error, isNull);
      final s = q.line!;
      expect(s.mode, 'ssl_payload');
      expect(s.payload, 'GET / HTTP/1.1');
    });

    test('أشكال غلط بترجع سبب وحل', () {
      for (final bad in [
        '',
        '   ',
        'nonsense',
        '1.2.3.4:443',
        '@user:pass',
        '1.2.3.4:443@',
        '1.2.3.4:99999@u:p',
        '1.2.3.4:443@user'
      ]) {
        final q = parseServerLine(bad);
        expect(q.line, isNull, reason: bad);
        expect(q.error, isNotNull, reason: bad);
        expect(q.error!.contains('الحل'), isTrue, reason: '$bad -> ${q.error}');
      }
    });

    test('IPv6 بين قوسين', () {
      final q = parseServerLine('[2001:db8::1]:443@u:p');
      expect(q.error, isNull);
      expect(q.line!.host, '2001:db8::1');
      expect(q.line!.port, 443);
    });

    test('الباسورد الفاضي بيتنبّه عليه ومش بيرمي', () {
      final q = parseServerLine('1.2.3.4:443@u:');
      expect(q.error, isNull);
      expect(q.line!.password, '');
      expect(q.note, isNotNull);
    });
  });

  group('مساعدات العرض', () {
    test('modeForPort', () {
      expect(modeForPort(443), 'ssl');
      expect(modeForPort(8443), 'ssl');
      expect(modeForPort(80), 'direct');
      expect(modeForPort(22), 'direct');
    });

    test('ltr بيعزل النص اللاتيني', () {
      expect(ltr('1.2.3.4:443'), '\u202A1.2.3.4:443\u202C');
    });
  });
}
