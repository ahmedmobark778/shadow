import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class Api {
  static String base = 'http://127.0.0.1:3000'; // السيرفر على نفس الموبايل (Termux). للمحاكي: 10.0.2.2
  static String? token;
  static Map<String, dynamic>? user;
  static bool get isAdmin => user?['role'] == 'admin';

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    base = p.getString('base') ?? base;
    token = p.getString('token');
  }

  static Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('base', base);
    if (token == null) { await p.remove('token'); } else { await p.setString('token', token!); }
  }

  static Map<String, String> get _h => {
        'Content-Type': 'application/json',
        if (token != null) 'Authorization': 'Bearer $token',
      };

  static Future<dynamic> _go(Future<http.Response> f) async {
    final r = await f.timeout(const Duration(seconds: 15));
    final body = r.body.isEmpty ? null : jsonDecode(r.body);
    if (r.statusCode >= 400) throw Exception(body is Map ? (body['error'] ?? r.statusCode) : r.statusCode);
    return body;
  }

  static Future get(String p) => _go(http.get(Uri.parse('$base/api$p'), headers: _h));
  static Future post(String p, [Map? b]) => _go(http.post(Uri.parse('$base/api$p'), headers: _h, body: jsonEncode(b ?? {})));
  static Future put(String p, Map b) => _go(http.put(Uri.parse('$base/api$p'), headers: _h, body: jsonEncode(b)));
  static Future del(String p) => _go(http.delete(Uri.parse('$base/api$p'), headers: _h));
}
