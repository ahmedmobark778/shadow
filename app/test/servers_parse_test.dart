import 'package:flutter_test/flutter_test.dart';
import 'package:shadow_terminal_plus/servers.dart';

/// بيانات تجريبية بس — مفيش أي باسورد حقيقي في الملف ده.
void main() {
  group('parseQuick: host:port@user:pass', () {
    test('سطر كامل بمسافات حواليه', () {
      final q = Servers.parseQuick(
          '  198.51.100.7:443@provider.example-user:se*cr:et  ');
      expect(q.error, isNull);
      final s = q.server!;
      expect(s.host, '198.51.100.7');
      expect(s.port, 443);
      // اليوزر فيه نقط وشرطة زي أسماء المزوّدين
      expect(s.user, 'provider.example-user');
      // الباسورد فيه نجمة ونقطتين، والنقطتين بتفضل جزء منه
      expect(s.password, 'se*cr:et');
      expect(s.mode, 'ssl');
    });

    test('من غير بورت = 22 ووضع مباشر', () {
      final q = Servers.parseQuick('host.example@user1:pw1');
      expect(q.error, isNull);
      expect(q.server!.port, 22);
      expect(q.server!.mode, 'direct');
    });

    test('بورت 80 بيبقى مباشر ومش بيفترض 443', () {
      final q = Servers.parseQuick('198.51.100.9:80@user1:pw1');
      expect(q.error, isNull);
      expect(q.server!.port, 80);
      expect(q.server!.mode, 'direct');
    });

    test('لينك ssh:// بياخد الوضع والـ SNI والـ Payload', () {
      final q = Servers.parseQuick(
          'ssh://u1:p1@host.example:443?mode=ssl_payload&sni=a.example&payload=GET%20%2F%20HTTP%2F1.1');
      expect(q.error, isNull);
      final s = q.server!;
      expect(s.mode, 'ssl_payload');
      expect(s.sni, 'a.example');
      expect(s.payload, 'GET / HTTP/1.1');
      expect(s.port, 443);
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
        final q = Servers.parseQuick(bad);
        expect(q.server, isNull, reason: bad);
        expect(q.error, isNotNull, reason: bad);
        expect(q.error!.contains('الحل'), isTrue, reason: '$bad -> ${q.error}');
      }
    });

    test('IPv6 بين قوسين', () {
      final q = Servers.parseQuick('[2001:db8::1]:443@u:p');
      expect(q.error, isNull);
      expect(q.server!.host, '2001:db8::1');
      expect(q.server!.port, 443);
    });
  });

  group('link() والتصدير', () {
    test('websocket = SSL + بايلود جاهز، والحالة المتوقعة بتفضل', () {
      final s = SavedServer(
          id: 'x',
          name: 'n',
          host: 'h.example',
          port: 443,
          user: 'u',
          mode: 'websocket',
          expect: 101);
      final l = s.link();
      expect(l.startsWith('ssh://u:@h.example:443?'), isTrue);
      expect(l.contains('mode=ssl_payload'), isTrue);
      expect(l.contains('payload='), isTrue);
      expect(l.contains('expect=101'), isTrue);
    });

    test('الباسورد مش بيتصدّر ولا بيتخزن في الـ JSON', () {
      final s = SavedServer(
          id: 'x',
          name: 'n',
          host: 'h',
          port: 22,
          user: 'u',
          password: 'secret1');
      expect(s.toJson().containsKey('password'), isFalse);
      Servers.items = [s];
      expect(Servers.exportJson().contains('secret1'), isFalse);
      expect(s.link().contains('secret1'),
          isTrue); // اللينك الداخلي بيوصله للخدمة بس
    });
  });
}
