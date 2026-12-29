import 'linkparse.dart';

/// أوضاع الاتصال اللي بيفهمها SshEngine.
const Map<String, String> kServerModes = {
  'ssl': 'SSL',
  'direct': 'مباشر',
  'payload': 'Payload',
  'ssl_payload': 'SSL + Payload',
};

/// بيعزل نص لاتيني (عنوان/بورت/يوزر) جوه كلام عربي، عشان ما يتقلبش بصرياً في RTL.
String ltr(String s) => '\u202A$s\u202C';

/// الوضع الافتراضي حسب البورت (من غير ما نفترض 443)
String modeForPort(int port) {
  const tls = {443, 8443, 2053, 2083, 2087, 2096};
  return tls.contains(port) ? 'ssl' : 'direct';
}

/// سطر سيرفر اتقرا بنجاح.
///
/// [fromLink] = السطر كان لينك `ssh://` كامل، يعني الوضع والـ SNI والـ Payload جزء من الطلب.
/// لو false (سطر `host:port@user:pass` عادي) فالحقول دي فاضية، وكل ملف بيفضل على وضعه.
class ServerLine {
  final String host;
  final int port;
  final String user;
  final String password;
  final String mode;
  final String sni;
  final String payload;
  final bool fromLink;

  const ServerLine({
    required this.host,
    required this.port,
    required this.user,
    required this.password,
    this.mode = '',
    this.sni = '',
    this.payload = '',
    this.fromLink = false,
  });

  String get endpoint => '$host:$port';

  /// ملخص بيتعرض للمستخدم بعد التحليل (من غير باسورد)
  String get summary {
    final bits = <String>[endpoint, user.isEmpty ? 'من غير يوزر' : user];
    if (fromLink && mode.isNotEmpty) bits.add(kServerModes[mode] ?? mode);
    if (fromLink && sni.isNotEmpty) bits.add('SNI $sni');
    return bits.join('  •  ');
  }
}

/// نتيجة قراءة سطر السيرفر: [line] أو [error] (سبب + حل) أو [note] (تنبيه مش مانع).
class ServerLineParse {
  final ServerLine? line;
  final String? error;
  final String? note;
  const ServerLineParse({this.line, this.error, this.note});
  const ServerLineParse.fail(String e)
      : line = null,
        error = e,
        note = null;
}

/// بيفكّ سطر واحد زي `host:port@user:pass`، أو لينك `ssh://` كامل (بـ SNI و payload و mode).
/// القواعد: آخر @ بيفصل السيرفر عن الحساب، وأول : بعد الـ @ بيفصل اليوزر عن الباسورد
/// (عشان الباسورد ينفع فيه نقطتين). مفيش بورت = 22.
ServerLineParse parseServerLine(String raw) {
  final t = raw.trim();
  if (t.isEmpty) {
    return const ServerLineParse.fail(
      'الخانة فاضية — السبب: مفيش سيرفر ملزوق. الحل: الزق السيرفر بالشكل host:port@user:pass (مثال: 1.2.3.4:443@user:pass)',
    );
  }

  // 1) لينك ssh:// كامل: بيدعم SNI و payload و mode
  if (t.contains('ssh://')) {
    final r = parseConfigLink(t);
    if (r == null || r['protocol'] != 'ssh') {
      return const ServerLineParse.fail(
        'اللينك مش ssh:// سليم — السبب: ناقص يوزر@سيرفر أو البورت. الحل: الزق لينك ssh:// كامل زي ssh://user:pass@host:443',
      );
    }
    final host = (r['address'] ?? '').trim();
    if (host.isEmpty) {
      return const ServerLineParse.fail(
        'اللينك مش فيه عنوان سيرفر — الحل: اتأكد إن اللينك فيه host بعد الـ @',
      );
    }
    final port = int.tryParse((r['port'] ?? '').trim()) ?? 22;
    final mode = (r['mode'] ?? '').trim();
    return ServerLineParse(
      line: ServerLine(
        host: host,
        port: port,
        user: (r['sshUser'] ?? '').trim(),
        password: r['sshPass'] ?? '',
        mode: mode.isEmpty ? modeForPort(port) : mode,
        sni: (r['sni'] ?? '').trim(),
        payload: r['payload'] ?? '',
        fromLink: true,
      ),
    );
  }

  // 2) سطر بسيط: host:port@user:pass
  final at = t.lastIndexOf('@');
  if (at <= 0) {
    return const ServerLineParse.fail(
      'الشكل مش مفهوم — السبب: مفيش @ تفصل السيرفر عن اليوزر. الحل: اكتبه بالشكل host:port@user:pass (مثال: 1.2.3.4:443@user:pass)',
    );
  }
  final hp = t.substring(0, at).trim();
  final up = t.substring(at + 1).trim();
  if (hp.isEmpty) {
    return const ServerLineParse.fail(
      'الجزء اللي قبل @ فاضي — الحل: حط host:port قبل @',
    );
  }
  if (up.isEmpty) {
    return const ServerLineParse.fail(
      'الجزء اللي بعد @ فاضي — الحل: حط user:pass بعد @',
    );
  }

  var host = hp;
  var portStr = '';
  if (hp.startsWith('[')) {
    final e = hp.indexOf(']');
    if (e < 0) {
      return const ServerLineParse.fail(
        'قوس IPv6 مش مقفول — الحل: اكتبه زي [::1]:443@user:pass',
      );
    }
    host = hp.substring(1, e).trim();
    final rest = hp.substring(e + 1).trim();
    if (rest.isNotEmpty) {
      if (!rest.startsWith(':')) {
        return const ServerLineParse.fail(
          'الشكل مش مفهوم بعد ] — الحل: [::1]:443@user:pass',
        );
      }
      portStr = rest.substring(1).trim();
    }
  } else {
    final c = hp.lastIndexOf(':');
    if (c > 0) {
      host = hp.substring(0, c).trim();
      portStr = hp.substring(c + 1).trim();
    }
  }
  if (host.isEmpty) {
    return const ServerLineParse.fail(
      'العنوان فاضي — الحل: اكتب الـ IP أو الدومين قبل :',
    );
  }
  final port = portStr.isEmpty ? 22 : int.tryParse(portStr);
  if (port == null || port <= 0 || port > 65535) {
    return ServerLineParse.fail(
      'البورت «$portStr» مش رقم صحيح — السبب: بعد آخر : لازم بورت من 1 لـ 65535. الحل: صحّحه أو سيب البورت خالص (بيبقى 22)',
    );
  }
  final ci = up.indexOf(':');
  if (ci <= 0) {
    return const ServerLineParse.fail(
      'مفيش باسورد بعد اليوزر — السبب: بعد @ لازم user:pass. الحل: اكتبه host:port@user:pass',
    );
  }
  final user = up.substring(0, ci).trim();
  final pass = up.substring(ci + 1).trim();
  if (user.isEmpty) {
    return const ServerLineParse.fail(
      'اليوزر فاضي — الحل: حط اليوزر قبل النقطتين',
    );
  }
  return ServerLineParse(
    line: ServerLine(host: host, port: port, user: user, password: pass),
    note: pass.isEmpty ? 'الباسورد فاضي في السطر ده — الملفات هتاخد باسورد فاضي.' : null,
  );
}
