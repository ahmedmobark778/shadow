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

/// خطأ جاي من السيرفر نفسه (يعني فيه نت). عكس SocketException/TimeoutException اللي معناها مفيش اتصال.
class ApiException implements Exception {
  final int status;
  final String message;
  ApiException(this.status, this.message);
  @override
  String toString() => message;
}

class Api {
  /// بيتنادى لما السيرفر يرفض التوكن فعلاً (401 / محظور). مش بيتنادى لما النت يكون واقع.
  static void Function()? onAuthFail;
  static bool offline = false; // آخر طلب فشل بسبب مفيش اتصال

  static bool isNetworkError(Object e) => e is SocketException || e is http.ClientException || e is TimeoutException || e is HandshakeException;

  // عنوان السيرفر مش بيتعدّل يدوي: بيتحدد تلقائي من assets/server.json (ومن ملف إعدادات على الموقع لو متحدد)
  // عنوان السيرفر: لو البناء اتعمل بـ --dart-define=API_BASE=... بيبقى هو الثابت ومفيش أي حل تلقائي.
  // ده اللي بيخلي نسخة صاحبك تروح على سيرفره هو، مش على سيرفري.
  static const String _fixedBase = String.fromEnvironment('API_BASE');
  static bool get isFixed => _fixedBase.isNotEmpty;
  // العنوان الافتراضي كان سيرفر قديم مش شغال (de28.spaceify.eu بيرفض الاتصال)، وده بيأخّر
  // أول فتح وأول دخول لحد ما الحل التلقائي يلاقي عنوان شغال. بقى السيرفر الشغال على طول،
  // وserver.json فيه نفس العنوان فالحل التلقائي بيفضل شغال زي ما هو.
  // الدومين بقى العنوان الافتراضي: https://shadowahmed.duckdns.org
  // (مربوط على نفس مشروع فيرسل، والأربع فحوصات عدّوا عليه: الصحة، النسخة، طرق الدخول،
  //  والتحميل بينزّل نفس حجم الـAPK بالبايت). عنوان فيرسل القديم فضل في قايمة
  //  الاحتياط في server.json، فلو الدومين وقع التطبيق بيروح عليه لوحده بدل ما يقف.
  static const String _defaultBase = 'https://shadow-tunnel-api.netlify.app';
  static String base = _fixedBase.isNotEmpty ? _fixedBase : _defaultBase;
  static String? token;
  static Map<String, dynamic>? user;
  static bool get isAdmin => user?['role'] == 'admin';
  static DateTime _lastResolve = DateTime.fromMillisecondsSinceEpoch(0);

  static Future<_Cfg> _bundled() async {
    try {
      final j = jsonDecode(await rootBundle.loadString('assets/server.json')) as Map;
      final srv = j['servers'] is List ? (j['servers'] as List) : const [];
      return _Cfg([for (final u in srv) '$u'], '${j['remote'] ?? ''}');
    } catch (_) {
      return _Cfg([base], '');
    }
  }

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    token = p.getString('token');
    final u = p.getString('user');
    if (u != null && u.isNotEmpty) { try { user = Map<String, dynamic>.from(jsonDecode(u) as Map); } catch (_) {} }
    if (isFixed) return;   // نسخة مربوطة بسيرفر واحد: مفيش تبديل ولا حل تلقائي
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
    if (token == null) { await p.remove('token'); await p.remove('user'); }
    else {
      await p.setString('token', token!);
      if (user != null) await p.setString('user', jsonEncode(user));
    }
  }

  // ---------- كاش محلي: التطبيق يفتح ويشتغل من غير نت ----------
  static Future<void> cacheSet(String key, dynamic value) async {
    try { (await SharedPreferences.getInstance()).setString('cache:$key', jsonEncode(value)); } catch (_) {}
  }

  static Future<dynamic> cacheGet(String key) async {
    try {
      final v = (await SharedPreferences.getInstance()).getString('cache:$key');
      return v == null ? null : jsonDecode(v);
    } catch (_) { return null; }
  }

  /// GET بيحفظ النتيجة، ولو مفيش نت بيرجّع آخر نسخة محفوظة. [fromCache] بيتحدد لو رجع من الكاش.
  static Future<dynamic> getCached(String path, {void Function(bool fromCache)? onSource}) async {
    try {
      final r = await get(path);
      await cacheSet(path, r);
      onSource?.call(false);
      return r;
    } catch (e) {
      if (!isNetworkError(e)) rethrow;
      final c = await cacheGet(path);
      if (c == null) rethrow;
      onSource?.call(true);
      return c;
    }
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
          if (j['servers'] is List) { for (final u in (j['servers'] as List)) { add(u); } }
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

    // مفيش عنوان اشتغل: غالباً شبكتك مش بتحل اسم الدومين. بنسأل DNS-over-HTTPS ونجرّب العنوان بالـ IP.
    final extra = <String>[];
    for (final c in cands) {
      final v = await _viaDoh(c);
      if (v != null && !cands.contains(v) && !extra.contains(v)) extra.add(v);
    }
    if (extra.isNotEmpty) {
      final ok2 = await Future.wait(extra.map(_healthy));
      for (var i = 0; i < extra.length; i++) {
        if (ok2[i]) {
          base = extra[i];
          await p.setString('lastGood', base);
          return base;
        }
      }
    }
    return base;
  }

  static final _ipRe = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$');

  /// بيحوّل http://دومين:بورت لـ http://IP:بورت عن طريق DoH (بيتصل بـ 1.1.1.1 مباشرة من غير DNS عادي)
  static Future<String?> _viaDoh(String url) async {
    try {
      final u = Uri.parse(url);
      if (_ipRe.hasMatch(u.host)) return null;
      final r = await http
          .get(Uri.parse('https://1.1.1.1/dns-query?name=${u.host}&type=A'), headers: {'accept': 'application/dns-json'})
          .timeout(const Duration(seconds: 5));
      final jd = jsonDecode(r.body);
      final ans = (jd is Map && jd['Answer'] is List) ? (jd['Answer'] as List) : const [];
      for (final a in ans) {
        if (a['type'] == 1 && _ipRe.hasMatch('${a['data']}')) {
          return '${u.scheme}://${a['data']}${u.hasPort ? ':${u.port}' : ''}';
        }
      }
    } catch (_) {}
    return null;
  }

  static Map<String, String> get _h => {
        'Content-Type': 'application/json',
        if (token != null) 'Authorization': 'Bearer $token',
      };

  static Future<dynamic> _go(Future<http.Response> Function() f, [Duration? to, bool retry = true]) async {
    final t = to ?? const Duration(seconds: 15);
    http.Response r;
    try {
      r = await f().timeout(t);
      offline = false;
    } on Exception catch (e) {
      if (!isNetworkError(e)) rethrow;
      // استدعاء بطيء (مراجعة AI) مش عايزين نعيده لوحده: الإعادة على المهلة بتضاعف
      // الحمل وبتخلي الحارس يقول «طلبات كتير».
      if (!retry) { offline = true; rethrow; }
      // مفيش رد: نجرّب نعيد اختيار العنوان مرة واحدة (لو العنوان اتغير)، ولو لسه مفيش نت نسيب الخطأ يطلع
      final before = base;
      try { await resolve(); } catch (_) {}
      if (base == before) { offline = true; rethrow; }
      r = await f().timeout(t);
      offline = false;
    }
    dynamic body;
    try { body = r.body.isEmpty ? null : jsonDecode(r.body); } catch (_) { body = null; }
    // رد ٢٠٠ مش JSON = مش سيرفرنا: صفحة «الباقة خلصت» من الشركة، أو صفحة دخول واي فاي.
    // قبل كده كان بيرجع null ويعتبره نجاح، و`getCached` كان ممكن يكتب null فوق كاش سليم.
    if (r.statusCode < 400 && r.body.isNotEmpty && body == null) {
      throw ApiException(r.statusCode,
          'الرد جاي من صفحة تانية مش من سيرفر التطبيق (صفحة واي فاي أو نفاد الباقة). افتح أي موقع وشوف الصفحة اللي بتظهرلك.');
    }
    final msg = body is Map ? '${body['error'] ?? r.statusCode}' : '${r.statusCode}';
    if (r.statusCode >= 400) {
      if (token != null && (r.statusCode == 401 || (r.statusCode == 403 && msg == 'banned'))) onAuthFail?.call();
      throw ApiException(r.statusCode, msg);
    }
    return body;
  }

  static Future get(String p, {Duration? timeout, Map<String, String>? extra}) =>
      _go(() => http.get(Uri.parse('$base/api$p'), headers: {..._h, ...?extra}), timeout);

  // ---- تفضيلات المستخدم (اتصال تلقائي، DNS) ----
  static Future<String?> prefGet(String k) async => (await SharedPreferences.getInstance()).getString('pref:$k');
  static Future<void> prefSet(String k, String v) async => (await SharedPreferences.getInstance()).setString('pref:$k', v);

  /// بيمسح الملفات والإشعارات والرسايل المحفوظة (مش بيمسح الدخول ولا اختيارات الألعاب ولا الرسايل المنتظرة للإرسال)
  static Future<void> clearCache() async {
    final p = await SharedPreferences.getInstance();
    // الطابور بقى لكل مستخدم على حدة (cache:chat_outbox:<id>)، فبنحافظ على كل مفاتيحه
    // مش المفتاح القديم بس — وإلا «امسح الكاش» يمسح رسايل مستنية تتبعت.
    const keep = {'cache:game_apps', 'cache:game_cfg', 'cache:last_cfg'};
    bool keepKey(String k) => keep.contains(k) || k.startsWith('cache:chat_outbox');
    for (final k in p.getKeys().toList()) {
      if ((k.startsWith('cache:') && !keepKey(k)) || k == 'last_sync') await p.remove(k);
    }
  }

  // ---- سياسة التحديث: مرة كل فترة بس (الافتراضي 6 ساعات) أو لما المستخدم يطلب ----
  static Future<int> lastSync() async => (await SharedPreferences.getInstance()).getInt('last_sync') ?? 0;
  static Future<void> markSynced() async => (await SharedPreferences.getInstance()).setInt('last_sync', DateTime.now().millisecondsSinceEpoch);
  static Future<bool> syncDue({int hours = 6}) async => DateTime.now().millisecondsSinceEpoch - await lastSync() > hours * 3600 * 1000;
  static Future post(String p, [Map? b, Duration? timeout, bool retry = true]) => _go(() => http.post(Uri.parse('$base/api$p'), headers: _h, body: jsonEncode(b ?? {})), timeout, retry);
  static Future put(String p, Map b) => _go(() => http.put(Uri.parse('$base/api$p'), headers: _h, body: jsonEncode(b)));
  static Future del(String p) => _go(() => http.delete(Uri.parse('$base/api$p'), headers: _h));

  static Map<String, String> get authHeaders => {if (token != null) 'Authorization': 'Bearer $token'};

  /// رفع مرفق للدردشة (صورة / ملف / صوت)
  static Future<dynamic> upload(String kind, String name, String mime, List<int> bytes,
      {String caption = '', void Function(double)? onProgress}) async {
    final u = Uri.parse('$base/api/chat/upload').replace(queryParameters: {'kind': kind, 'name': name, 'caption': caption});
    // بث بالشرائح بدل ما الملف كله يتبعت مرة واحدة: كده نقدر نقول للمستخدم
    // هو وصل فين، بدل «جاري الرفع...» ونص ساكتة دقيقة على شبكة بطيئة.
    final client = http.Client();
    try {
      final req = http.StreamedRequest('POST', u);
      req.headers.addAll({...authHeaders, 'Content-Type': 'application/octet-stream', 'x-mime': mime});
      req.contentLength = bytes.length;
      // StreamSink مفيهاش flush، فبنبعت الشرايح ونسيب فرصة للـ sink يفرّغها
      // بين كل شريحة والتانية. النسبة بتعكس اللي اتبعت فعلاً.
      const chunk = 64 * 1024;
      var sent = 0;
      while (sent < bytes.length) {
        final end = (sent + chunk < bytes.length) ? sent + chunk : bytes.length;
        req.sink.add(bytes.sublist(sent, end));
        sent = end;
        onProgress?.call(bytes.isEmpty ? 1 : sent / bytes.length);
        await Future<void>.delayed(Duration.zero);
      }
      // `close` مابيتنفّذش غير لما اللي بيقرا يبدأ يقرا، واللي بيقرا هو `send`.
      // يعني `await close` قبل `send` كان بيعمل قفل متبادل: الطلب يوصل ١٠٠٪ ويقعد
      // للأبد، والمهلة (٣ دقايق) ما كانتش بتوصل أصلاً لأنها على `send` اللي لسه ما اتنفّذش.
      // الترتيب الصح: نبدأ الإرسال الأول (من غير await)، وبعدها نقفل الـ sink.
      final sending = client.send(req);
      unawaited(req.sink.close());
      final resp = await sending.timeout(const Duration(minutes: 3));
      final body = await resp.stream.bytesToString();
      dynamic j;
      try { j = body.isEmpty ? null : jsonDecode(body); } catch (_) { j = null; }
      if (resp.statusCode < 400 && body.isNotEmpty && j == null) {
        throw ApiException(resp.statusCode, 'الرفع رجع رد مش من سيرفر التطبيق — يبان إنك على صفحة واي فاي أو نفدت الباقة.');
      }
      if (resp.statusCode >= 400) {
        throw ApiException(resp.statusCode, j is Map ? '${j['error'] ?? resp.statusCode}' : '${resp.statusCode}');
      }
      return j;
    } finally {
      try { client.close(); } catch (_) {}
    }
  }

  /// رفع APK من لوحة الأدمن. بيبعت الملف خام من الديسك (stream) مش بيحمّله كله في الرام،
  /// والسيرفر هو اللي بيقرا رقم الإصدار من جوه الملف. بيرجّع {build, version, size, sha256, url}.
  static Future<dynamic> uploadApk(String filePath, {bool force = false, void Function(double)? onProgress}) async {
    final f = File(filePath);
    final len = await f.length();
    final u = Uri.parse('$base/api/admin/apk${force ? '?force=1' : ''}');
    final client = http.Client();
    try {
      final req = http.StreamedRequest('POST', u);
      req.headers.addAll({...authHeaders, 'Content-Type': 'application/octet-stream'});
      req.contentLength = len;
      var sent = 0;
      f.openRead().listen(
        (c) { sent += c.length; onProgress?.call(len == 0 ? 1 : sent / len); req.sink.add(c); },
        onDone: () => req.sink.close(),
        onError: (Object e) => req.sink.addError(e),
        cancelOnError: true,
      );
      final resp = await client.send(req).timeout(const Duration(minutes: 15));
      final body = await resp.stream.bytesToString();
      dynamic j;
      try { j = body.isEmpty ? null : jsonDecode(body); } catch (_) { j = null; }
      if (resp.statusCode >= 400) {
        throw ApiException(resp.statusCode, j is Map ? '${j['error'] ?? resp.statusCode}' : '${resp.statusCode}');
      }
      return j;
    } finally {
      try { client.close(); } catch (_) {}
    }
  }

  static Future<Uint8List> fileBytes(String id) async {
    final r = await http.get(Uri.parse('$base/api/files/$id'), headers: authHeaders).timeout(const Duration(minutes: 2));
    if (r.statusCode >= 400) throw Exception('${r.statusCode}');
    return r.bodyBytes;
  }
}

