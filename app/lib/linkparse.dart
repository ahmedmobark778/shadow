import 'dart:convert';

/// بيفكّ لينك vless:// vmess:// trojan:// ssh:// لحقول الكونفج. الحقول الناقصة بتفضل فاضية.
Map<String, String>? parseConfigLink(String raw) {
  raw = raw.trim();
  try {
    if (raw.startsWith('vmess://')) {
      var b = raw.substring(8).replaceAll('-', '+').replaceAll('_', '/');
      while (b.length % 4 != 0) { b += '='; }
      final j = jsonDecode(utf8.decode(base64.decode(b))) as Map;
      String g(String k, [String d = '']) => (j[k] == null || '${j[k]}'.isEmpty) ? d : '${j[k]}';
      return {
        'protocol': 'vmess', 'name': g('ps'), 'address': g('add'), 'port': g('port', '443'), 'uuid': g('id'),
        'network': g('net', 'tcp'), 'host': g('host'), 'sni': g('sni'), 'path': g('path', '/'),
        'security': g('tls') == 'tls' ? 'tls' : 'none', 'headerType': g('type') == 'http' ? 'http' : '',
      };
    }
    final u = Uri.parse(raw);
    String frag() { try { return Uri.decodeComponent(u.fragment); } catch (_) { return u.fragment; } }
    String dec(String x) { try { return Uri.decodeComponent(x); } catch (_) { return x; } }
    final q = u.queryParameters;
    if (u.scheme == 'vless' || u.scheme == 'trojan') {
      final sec = q['security'] ?? (u.scheme == 'trojan' ? 'tls' : 'none');
      return {
        'protocol': u.scheme, 'name': frag(), 'address': u.host, 'port': '${u.hasPort ? u.port : 443}', 'uuid': dec(u.userInfo),
        'network': q['type'] ?? 'tcp', 'host': q['host'] ?? '', 'sni': q['sni'] ?? '', 'path': q['path'] ?? '/',
        'security': sec, 'headerType': q['headerType'] == 'http' ? 'http' : '',
        // Reality وأي إعدادات متقدمة بنحفظ اللينك الأصلي زي ما هو
        if (sec == 'reality' || q.containsKey('flow') || q.containsKey('pbk')) 'rawLink': raw,
      };
    }
    if (u.scheme == 'ssh') {
      final parts = u.userInfo.split(':');
      return {
        'protocol': 'ssh', 'name': frag(), 'address': u.host, 'port': '${u.hasPort ? u.port : 22}',
        'sshUser': dec(parts.first), 'sshPass': parts.length > 1 ? dec(parts.sublist(1).join(':')) : '',
        'mode': q['mode'] ?? 'ssl', 'sni': q['sni'] ?? '', 'payload': q['payload'] ?? '',
        'proxyHost': (q['proxy'] ?? '').contains(':') ? q['proxy']!.substring(0, q['proxy']!.lastIndexOf(':')) : '',
        'proxyPort': (q['proxy'] ?? '').contains(':') ? q['proxy']!.substring(q['proxy']!.lastIndexOf(':') + 1) : '8080',
      };
    }
  } catch (_) {}
  return null;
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
  } else {
    if (e('address')) m.add('عنوان السيرفر');
    if (e('uuid')) m.add('UUID / كلمة السر');
    if (r['security'] == 'tls' && e('sni') && e('host')) m.add('SNI');
    if (r['network'] == 'ws' && e('host')) m.add('الهوست');
  }
  return m;
}
