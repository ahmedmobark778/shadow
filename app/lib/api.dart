import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class _Cfg {
  final List<String> servers;
  final String remote;
  _Cfg(this.servers, this.remote);
}

class Api {
  // عنوان السيرفر مش بيتعدّل يدوي: بيتحدد تلقائي من assets/server.json (ومن ملف إعدادات على الموقع لو متحدد)
  static String base = 'http://de28.spaceify.eu:26255';
  static String? token;
  static Map<String, dynamic>? user;
  static bool get isAdmin => user?['role'] == 'admin';
  static DateTime _lastResolve = DateTime.fromMillisecondsSinceEpoch(0);

  static Future<_Cfg> _bundled() async {
    try {
      final j = jsonDecode(await rootBundle.loadString('assets/server.json')) as Map;
      return _Cfg([for (final u in (j['servers'] as List? ?? [])) '$u'], '${j['remote'] ?? ''}');
    } catch (_) {
      return _Cfg([base], '');
    }
  }

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    token = p.getString('token');
    final good = p.getString('lastGood');
    if (good != null && good.isNotEmpty) {
      base = good;
    } else {
      final c = await _bundled();
      if (c.servers.isNotEmpty) base = c.servers.first;
    }
  }

  static Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    if (token == null) { await p.remove('token'); } else { await p.setString('token', token!); }
  }

  static Future<bool> _healthy(String u) async {
    try {
      final r = await http.get(Uri.parse('$u/api/health')).timeout(const Duration(seconds: 4));
      return r.statusCode == 200 && r.body.contains('"ok"');
    } catch (_) {
      return false;
    }
  }

  /// بيفحص العناوين المحتملة (من الموقع ← آخر عنوان شغال ← المدمج في التطبيق) ويختار أول واحد شغال.
  static Future<String> resolve({bool force = false}) async {
    if (!force && DateTime.now().difference(_lastResolve).inSeconds < 20) return base;
    _lastResolve = DateTime.now();
    final p = await SharedPreferences.getInstance();
    final cfg = await _bundled();
    final cands = <String>[];
    void add(dynamic u) {
      final s = '$u'.trim().replaceAll(RegExp(r'/+$'), '');
      if (s.startsWith('http') && !cands.contains(s)) cands.add(s);
    }

    if (cfg.remote.isNotEmpty) {
      try {
        final r = await http.get(Uri.parse(cfg.remote)).timeout(const Duration(seconds: 5));
        if (r.statusCode == 200) {
          final j = jsonDecode(r.body) as Map;
          for (final u in (j['servers'] as List? ?? [])) { add(u); }
          if (j['api'] != null) add(j['api']);
        }
      } catch (_) {}
    }
    add(p.getString('lastGood'));
    for (final u in cfg.servers) { add(u); }
    add(base);

    final ok = await Future.wait(cands.map(_healthy));
    for (var i = 0; i < cands.length; i++) {
      if (ok[i]) {
        base = cands[i];
        await p.setString('lastGood', base);
        return base;
      }
    }
    return base;
  }

  static Map<String, String> get _h => {
        'Content-Type': 'application/json',
        if (token != null) 'Authorization': 'Bearer $token',
      };

  static Future<dynamic> _go(Future<http.Response> Function() f) async {
    http.Response r;
    try {
      r = await f().timeout(const Duration(seconds: 15));
    } on Exception catch (e) {
      if (e is SocketException || e is http.ClientException || e is TimeoutException) {
        final before = base;
        await resolve(force: true);
        if (base == before) rethrow;
        r = await f().timeout(const Duration(seconds: 15));
      } else {
        rethrow;
      }
    }
    final body = r.body.isEmpty ? null : jsonDecode(r.body);
    if (r.statusCode >= 400) throw Exception(body is Map ? (body['error'] ?? r.statusCode) : r.statusCode);
    return body;
  }

  static Future get(String p) => _go(() => http.get(Uri.parse('$base/api$p'), headers: _h));
  static Future post(String p, [Map? b]) => _go(() => http.post(Uri.parse('$base/api$p'), headers: _h, body: jsonEncode(b ?? {})));
  static Future put(String p, Map b) => _go(() => http.put(Uri.parse('$base/api$p'), headers: _h, body: jsonEncode(b)));
  static Future del(String p) => _go(() => http.delete(Uri.parse('$base/api$p'), headers: _h));

  static Map<String, String> get authHeaders => {if (token != null) 'Authorization': 'Bearer $token'};

  /// رفع مرفق للدردشة (صورة / ملف / صوت)
  static Future<dynamic> upload(String kind, String name, String mime, List<int> bytes, {String caption = ''}) async {
    final u = Uri.parse('$base/api/chat/upload').replace(queryParameters: {'kind': kind, 'name': name, 'caption': caption});
    final r = await http
        .post(u, headers: {...authHeaders, 'Content-Type': 'application/octet-stream', 'x-mime': mime}, body: bytes)
        .timeout(const Duration(minutes: 3));
    final body = r.body.isEmpty ? null : jsonDecode(r.body);
    if (r.statusCode >= 400) throw Exception(body is Map ? (body['error'] ?? r.statusCode) : r.statusCode);
    return body;
  }

  static Future<Uint8List> fileBytes(String id) async {
    final r = await http.get(Uri.parse('$base/api/files/$id'), headers: authHeaders).timeout(const Duration(minutes: 2));
    if (r.statusCode >= 400) throw Exception('${r.statusCode}');
    return r.bodyBytes;
  }
}
