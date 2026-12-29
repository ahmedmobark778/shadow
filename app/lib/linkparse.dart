import 'dart:convert';

/// بيفكّ لينك vless:// vmess:// trojan:// ssh:// لحقول الكونفج. الحقول الناقصة بتفضل فاضية.
/// بيستخرج اللينك من أي نص ملزوق، ومبيعتمدش على Uri.parse (اللي بيفشل مع الإيموجي والرموز الغريبة).
Map<String, String>? parseConfigLink(String text) {
  final m = RegExp(r'(vless|vmess|trojan|ssh|ss)://[^\r\n]+', unicode: true).firstMatch(text.trim());
  if (m == null) return null;
  var raw = m.group(0)!.trim();
  // الجزء اللي قبل # مينفعش يكون فيه مسافات (يعني اللينك خلص). الاسم بعد # ممكن يكون فيه مسافات.
  final hh = raw.indexOf('#');
  final head = hh < 0 ? raw : raw.substring(0, hh);
  if (head.contains(RegExp(r'\s'))) raw = head.split(RegExp(r'\s')).first;
  String dec(String x) { try { return Uri.decodeComponent(x); } catch (_) { return x; } }
  try {
    final scheme = raw.substring(0, raw.indexOf('://'));
    if (scheme == 'ss') {
      // Shadowsocks — الشكلين المدعومين:
      //   ss://BASE64(method:password)@host:port?plugin=...#tag   (SIP002)
      //   ss://BASE64(method:password@host:port)#tag              (القديم)
      // وفي الحالتين ممكن الجزء الأول يبقى نص عادي مش base64.
      String unb64(String x) {
        var t = x.trim().replaceAll('-', '+').replaceAll('_', '/');
        while (t.length % 4 != 0) { t += '='; }
        try { return utf8.decode(base64.decode(t)); } catch (_) { return x; }
      }
      final body = raw.substring(raw.indexOf('://') + 3);
      final fragS = body.contains('#') ? dec(body.substring(body.indexOf('#') + 1)) : '';
      final coreS = body.split('#').first.split('?').first;
      final qS = body.contains('?') ? body.substring(body.indexOf('?') + 1).split('#').first : '';
      String method = '', pass = '', hostS = '', portS = '';
      final atS = coreS.lastIndexOf('@');
      if (atS > 0) {
        var ui = coreS.substring(0, atS);
        if (!ui.contains(':')) ui = unb64(ui);          // SIP002: base64
        if (!ui.contains(':')) ui = dec(ui);
        method = ui.contains(':') ? ui.substring(0, ui.indexOf(':')) : ui;
        pass = ui.contains(':') ? ui.substring(ui.indexOf(':') + 1) : '';
        final hpS = coreS.substring(atS + 1);
        hostS = hpS.contains(':') ? hpS.substring(0, hpS.lastIndexOf(':')) : hpS;
        portS = hpS.contains(':') ? hpS.substring(hpS.lastIndexOf(':') + 1) : '8388';
      } else {
        final dS = unb64(coreS);
        method = dS.contains(':') ? dS.substring(0, dS.indexOf(':')) : '';
        final rS = dS.contains(':') ? dS.substring(dS.indexOf(':') + 1) : '';
        pass = rS.contains('@') ? rS.substring(0, rS.indexOf('@')) : rS;
        final hpS = rS.contains('@') ? rS.substring(rS.indexOf('@') + 1) : '';
        hostS = hpS.contains(':') ? hpS.substring(0, hpS.lastIndexOf(':')) : hpS;
        portS = hpS.contains(':') ? hpS.substring(hpS.lastIndexOf(':') + 1) : '8388';
      }
      if (hostS.isEmpty || method.isEmpty) return null;
      return {
        'protocol': 'ss', 'name': fragS.isNotEmpty ? fragS : hostS, 'address': hostS,
        'port': portS.isNotEmpty ? portS : '8388', 'method': method, 'password': pass,
        'plugin': qS.contains('plugin=') ? dec(qS.substring(qS.indexOf('plugin=') + 7).split('&').first) : '',
      };
    }
    if (scheme == 'vmess') {
      var b = raw.substring(8).split('#').first.replaceAll('-', '+').replaceAll('_', '/');
      while (b.length % 4 != 0) { b += '='; }
      final j = jsonDecode(utf8.decode(base64.decode(b))) as Map;
      String g(String k, [String d = '']) => (j[k] == null || '${j[k]}'.isEmpty) ? d : '${j[k]}';
      return {
        'protocol': 'vmess', 'name': g('ps'), 'address': g('add'), 'port': g('port', '443'), 'uuid': g('id'),
        'network': g('net', 'tcp'), 'host': g('host'), 'sni': g('sni'), 'path': g('path', '/'),
        'security': g('tls') == 'tls' ? 'tls' : 'none', 'headerType': g('type') == 'http' ? 'http' : '',
      };
    }

    // ---- تقسيم يدوي: scheme://user@host:port/path?query#fragment ----
    var rest = raw.substring(raw.indexOf('://') + 3);
    var frag = '';
    final hi = rest.indexOf('#');
    if (hi >= 0) { frag = dec(rest.substring(hi + 1)); rest = rest.substring(0, hi); }
    var query = '';
    final qi = rest.indexOf('?');
    if (qi >= 0) { query = rest.substring(qi + 1); rest = rest.substring(0, qi); }
    final at = rest.lastIndexOf('@');
    if (at < 0) return null;
    final user = rest.substring(0, at);
    var hp = rest.substring(at + 1);
    final sl = hp.indexOf('/');
    if (sl >= 0) hp = hp.substring(0, sl);
    var host = hp, port = '';
    if (hp.startsWith('[')) {
      final e = hp.indexOf(']');
      host = hp.substring(1, e);
      if (hp.length > e + 1 && hp[e + 1] == ':') port = hp.substring(e + 2);
    } else {
      final c = hp.lastIndexOf(':');
      if (c >= 0) { host = hp.substring(0, c); port = hp.substring(c + 1); }
    }
    host = dec(host);

    // باراميترات الكويري (أسماء مفاتيحها صغيرة عشان نتجاوز اختلاف الحروف)
    final q = <String, String>{};
    for (final part in query.replaceAll('&amp;', '&').split('&')) {
      if (part.isEmpty) continue;
      final i = part.indexOf('=');
      final k = (i < 0 ? part : part.substring(0, i)).toLowerCase();
      q[k] = i < 0 ? '' : dec(part.substring(i + 1));
    }
    String g(List<String> keys, [String d = '']) { for (final k in keys) { if ((q[k] ?? '').isNotEmpty) return q[k]!; } return d; }

    if (scheme == 'vless' || scheme == 'trojan') {
      var net = g(['type'], 'tcp').toLowerCase();
      var header = g(['headertype', 'header', 'obfs']).toLowerCase() == 'http' ? 'http' : '';
      if (net == 'http') { net = 'tcp'; header = 'http'; }   // بعض اللينكات بتكتب type=http يقصد tcp + HTTP header
      var sec = g(['security']).toLowerCase();
      if (sec.isEmpty) sec = (scheme == 'trojan' || g(['tls']) == '1' || g(['tls']) == 'tls') ? 'tls' : 'none';
      return {
        'protocol': scheme, 'name': frag.isNotEmpty ? frag : host, 'address': host,
        'port': port.isNotEmpty ? port : '443', 'uuid': dec(user),
        'network': net, 'host': g(['host', 'obfsparam', 'obfs-host']), 'sni': g(['sni', 'peer', 'servername']),
        'path': g(['path'], '/'), 'security': sec, 'headerType': header,
        // Reality وأي إعدادات متقدمة بنحفظ اللينك الأصلي زي ما هو
        if (sec == 'reality' || q.containsKey('flow') && g(['flow']).isNotEmpty || q.containsKey('pbk')) 'rawLink': raw,
      };
    }
    if (scheme == 'ssh') {
      final ci = user.indexOf(':');
      final u = ci < 0 ? user : user.substring(0, ci);
      final pw = ci < 0 ? '' : user.substring(ci + 1);
      final px = g(['proxy']);
      return {
        'protocol': 'ssh', 'name': frag.isNotEmpty ? frag : host, 'address': host, 'port': port.isNotEmpty ? port : '22',
        'sshUser': dec(u), 'sshPass': dec(pw),
        // الوضع الافتراضي حسب البورت، مش SSL دايماً:
        // لينك ssh:// من غير ?mode= على بورت 22 كان بياخد SSL، فالمصافحة بتروح
        // لبورت SSH وبتفشل على طول — وده اللي كان بيخلّي "SSL مش بيتصل".
        'mode': g(['mode'], _defaultSshMode(port)), 'sni': g(['sni']), 'payload': g(['payload']),
        'proxyHost': px.contains(':') ? px.substring(0, px.lastIndexOf(':')) : '',
        'proxyPort': px.contains(':') ? px.substring(px.lastIndexOf(':') + 1) : '80',
      };
    }
  } catch (_) {}
  return null;
}

/// الوضع الافتراضي للينك SSH اللي مش محدد وضع: 443 وأخواته SSL، وغير كده مباشر.
String _defaultSshMode(String port) {
  const tlsPorts = {'443', '8443', '2053', '2083', '2087', '2096'};
  final p = port.trim();
  return tlsPorts.contains(p) ? 'ssl' : 'direct';
}

/// أسماء الحقول الناقصة (بالعربي) عشان تتعرض بعد الاستيراد
List<String> missingFields(Map<String, String> r) {
  final m = <String>[];
  bool e(String k) => (r[k] ?? '').trim().isEmpty;
  if (r['protocol'] == 'ssh') {
    if (e('address')) m.add('عنوان السيرفر');
    if (e('sshUser')) m.add('يوزر SSH');
    if (e('sshPass')) m.add('باسورد SSH');
    final mode = r['mode'] ?? 'ssl';
    if ((mode == 'ssl' || mode == 'ssl_payload') && e('sni')) m.add('SNI');
    if ((mode == 'payload' || mode == 'ssl_payload') && e('payload')) m.add('Payload');
  } else if (r['protocol'] == 'ss') {
    // Shadowsocks: المطلوب طريقة التشفير والباسورد مش UUID
    if (e('address')) m.add('عنوان السيرفر');
    if (e('method')) m.add('طريقة التشفير (method)');
    if (e('password')) m.add('باسورد Shadowsocks');
  } else {
    if (e('address')) m.add('عنوان السيرفر');
    if (e('uuid')) m.add('UUID / كلمة السر');
    if (r['security'] == 'tls' && e('sni') && e('host')) m.add('SNI');
    if (r['network'] == 'ws' && e('host')) m.add('الهوست');
  }
  return m;
}

