import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart' show rootBundle, MethodChannel, MissingPluginException;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'linkparse.dart';

/// أوضاع الاتصال اللي بيفهمها SshEngine. `websocket` = SSL + بايلود WebSocket جاهز.
const Map<String, String> kServerModes = {
  'ssl': 'SSL',
  'direct': 'مباشر',
  'payload': 'Payload',
  'ssl_payload': 'SSL + Payload',
  'websocket': 'WebSocket',
};

/// بايلود WebSocket جاهز (نفس اللي بيستخدمه التطبيق في محاولات الإصلاح الذاتي)
const String kWsPayload =
    'GET / HTTP/1.1[crlf]Host: [host][crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf]User-Agent: [ua][crlf][crlf]';

/// سيرفر SSH محفوظ على الجهاز.
///
/// الباسورد **مش** جزء من الـ JSON اللي بيتخزن أو بيتصدّر: بيتحفظ في مفتاح منفصل في تخزين
/// الجهاز ([Servers] بيعمل ده)، ومش بيتطبع في أي لوج ولا رسالة خطأ.
class SavedServer {
  String id;
  String name;
  String host;
  int port;
  String user;
  String mode;
  String sni;
  String payload;

  /// الحالة المتوقعة من رد السيرفر على الـ Payload (0 = مش بنتحقق)
  int expect;

  /// في الذاكرة بس — بيتحفظ في مفتاح مستقل ومش بيتصدّر
  String password;

  SavedServer({
    required this.id,
    required this.name,
    required this.host,
    required this.port,
    this.user = '',
    this.mode = 'ssl',
    this.sni = '',
    this.payload = '',
    this.expect = 0,
    this.password = '',
  });

  factory SavedServer.fromJson(Map j) => SavedServer(
        id: '${j['id'] ?? ''}'.isEmpty ? Servers.newId() : '${j['id']}',
        name: '${j['name'] ?? ''}',
        host: '${j['host'] ?? ''}'.trim(),
        port: int.tryParse('${j['port'] ?? ''}') ?? 443,
        user: '${j['user'] ?? ''}',
        mode: '${j['mode'] ?? 'ssl'}'.isEmpty ? 'ssl' : '${j['mode']}',
        sni: '${j['sni'] ?? ''}',
        payload: '${j['payload'] ?? ''}',
        expect: int.tryParse('${j['expect'] ?? ''}') ?? 0,
      );

  /// الـ JSON اللي بيتخزن/بيتصدّر: من غير باسورد أبداً
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'host': host,
        'port': port,
        'user': user,
        'mode': mode,
        'sni': sni,
        'payload': payload,
        'expect': expect,
      };

  String get endpoint => '$host:$port';

  /// اللينك اللي بيتسلم لخدمة الـ VPN (نفس صيغة ssh:// اللي التطبيق بيفهمها)
  String link({String? modeOverride}) {
    final md = modeOverride ?? mode;
    final sb = StringBuffer('ssh://');
    final u = Uri.encodeComponent(user);
    final p = Uri.encodeComponent(password);
    if (u.isNotEmpty || p.isNotEmpty) sb.write('$u:$p@');
    sb.write(host);
    sb.write(':');
    sb.write(port);
    final q = <String, String>{};
    final m = md == 'websocket' ? 'ssl_payload' : md;
    q['mode'] = m;
    if (sni.trim().isNotEmpty) q['sni'] = sni.trim();
    final pl =
        md == 'websocket' && payload.trim().isEmpty ? kWsPayload : payload;
    if (pl.trim().isNotEmpty && (m == 'payload' || m == 'ssl_payload'))
      q['payload'] = pl;
    if (expect > 0) q['expect'] = '$expect';
    final qs = q.entries
        .map((e) => '${e.key}=${Uri.encodeComponent(e.value)}')
        .join('&');
    if (qs.isNotEmpty) {
      sb.write('?');
      sb.write(qs);
    }
    if (name.trim().isNotEmpty) {
      sb.write('#');
      sb.write(Uri.encodeComponent(name.trim()));
    }
    return sb.toString();
  }

  SavedServer copy() => SavedServer(
        id: id,
        name: name,
        host: host,
        port: port,
        user: user,
        mode: mode,
        sni: sni,
        payload: payload,
        expect: expect,
        password: password,
      );

  /// ملخص قصير للعرض في القايمة
  String get summary {
    final m = kServerModes[mode] ?? mode;
    final pw = password.trim().isEmpty ? 'باسورد فاضي' : 'الباسورد محفوظ';
    return '${ltr(endpoint)} • $m • $pw';
  }
}

/// بيعزل نص لاتيني (عنوان/بورت/يوزر) جوه كلام عربي، عشان ما يتقلبش بصرياً في RTL.
/// الأرقام والنقط في IP بتتقلب لو سبناها للاتجاه العربي، فبنحطها بين علامتين عزل.
String ltr(String s) => '\u202A$s\u202C';

/// نتيجة تحليل السطر السريع (host:port@user:pass أو لينك ssh://)
class QuickParse {
  final SavedServer? server;
  final String? error;
  final String? note;
  const QuickParse({this.server, this.error, this.note});
  const QuickParse.fail(String e)
      : server = null,
        error = e,
        note = null;
}

/// قايمة السيرفرات: بتتحفظ على الجهاز، وأول تشغيل بتتزرع من `assets/ssh_servers.json`.
///
/// ترتيب القراءة (مهم لو بتعدّل بإيدك):
/// 1) ملف المستخدم في تخزين التطبيق: `<مجلد ملفات التطبيق>/shadow_servers.json`
/// 2) نسخة داخلية في تخزين التطبيق (بتتكتب مع أي تعديل من الشاشة)
/// 3) `assets/ssh_servers.json` (اللي بيتبعت مع التطبيق، أول تشغيل بس)
/// الباسوردات مش في أي ملف من دول: مفتاح مستقل لكل سيرفر (`srvpw:<id>`).
class Servers {
  static const _key = 'ssh_servers';
  static const _activeKey = 'ssh_active';
  static const _seedAsset = 'assets/ssh_servers.json';

  static List<SavedServer> items = [];
  static String activeId = '';
  static final ValueNotifier<int> rev = ValueNotifier(0);
  static int _seq = 0;

  /// مسار ملف الإعدادات اللي المستخدم بيعدّله بإيده (بيتعرض في شاشة السيرفرات)
  static String overridePath = '';
  static String _lastFileText = '';

  static String newId() {
    _seq++;
    return 'srv-${DateTime.now().millisecondsSinceEpoch}-$_seq';
  }

  static String _pwKey(String id) => 'srvpw:$id';

  static SavedServer? get active {
    for (final s in items) {
      if (s.id == activeId) return s;
    }
    return null;
  }

  static SavedServer? byId(String id) {
    for (final s in items) {
      if (s.id == id) return s;
    }
    return null;
  }

  static List<SavedServer> _fromDoc(dynamic doc) {
    final raw = doc is List ? doc : (doc is Map ? doc['servers'] : null);
    if (raw is! List) return [];
    return [
      for (final e in raw)
        if (e is Map) SavedServer.fromJson(Map<String, dynamic>.from(e)),
    ];
  }

  static Map<String, dynamic> _doc(List<SavedServer> list) => {
        'version': 1,
        'servers': [for (final s in list) s.toJson()],
      };

  /// بيقرا القايمة من تخزين الجهاز. أول تشغيل (مفيش قايمة محفوظة) بياخدها من الـ assets.
  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    var list = <SavedServer>[];
    final raw = p.getString(_key);
    if (raw != null && raw.trim().isNotEmpty) {
      try {
        list = _fromDoc(jsonDecode(raw));
      } catch (_) {
        list = [];
      }
    }
    if (list.isEmpty) {
      try {
        list = _fromDoc(jsonDecode(await rootBundle.loadString(_seedAsset)));
        await p.setString(_key, jsonEncode(_doc(list)));
      } catch (_) {
        list = [];
      }
    }
    // الباسورد بيتقرا من مفتاحه المستقل، مش من الـ JSON
    for (final s in list) {
      s.password = p.getString(_pwKey(s.id)) ?? '';
    }
    items = list;
    final a = p.getString(_activeKey) ?? '';
    activeId = byId(a) != null ? a : '';
    // ملف المستخدم (لو موجود) بياخد الأولوية على أي حاجة فوق
    await refresh(force: true);
    rev.value++;
  }

  /// ملف الإعدادات اللي المستخدم بيعدّله بإيده، في مجلد ملفات التطبيق
  static Future<File?> overrideFile() async {
    try {
      final d = await getApplicationDocumentsDirectory();
      final f = File('${d.path}/shadow_servers.json');
      overridePath = f.path;
      return f;
    } catch (_) {
      return null;
    }
  }

  /// بيقرا ملف المستخدم (لو موجود واتغيّر) ويستبدل بيه القايمة.
  /// بيتندى عند فتح التطبيق، وكل ما يرجع من الخلفية، وقبل كل اتصال، ومن زر «اقرا الملف».
  /// ملف مكسور أو فاضي = مش بنلمس القايمة الشغالة.
  static Future<bool> refresh({bool force = false}) async {
    final f = await overrideFile();
    if (f == null || !await f.exists()) return false;
    String text;
    try {
      text = await f.readAsString();
    } catch (_) {
      return false;
    }
    if (!force && text.trim() == _lastFileText.trim()) return false;
    List<SavedServer> list;
    try {
      list = _fromDoc(jsonDecode(text));
    } catch (_) {
      return false;
    }
    list.removeWhere((s) => s.host.trim().isEmpty);
    if (list.isEmpty) return false;
    final p = await SharedPreferences.getInstance();
    for (final s in list) {
      // الباسورد من مفتاحه، أو من سيرفر بنفس العنوان والبورت والوضع
      var pw = p.getString(_pwKey(s.id)) ?? '';
      if (pw.isEmpty) {
        for (final old in items) {
          if (old.host == s.host && old.port == s.port && old.mode == s.mode) {
            pw = old.password;
            break;
          }
        }
      }
      s.password = pw;
    }
    _lastFileText = text;
    items = list;
    if (byId(activeId) == null) activeId = '';
    rev.value++;
    return true;
  }

  /// بيكتب القايمة الحالية في ملف المستخدم (بيتعمل تلقائياً مع أي تعديل من الشاشة)
  static Future<String> writeOverrideFile() async {
    final f = await overrideFile();
    if (f == null) return 'مش قادر أوصل لمجلد ملفات التطبيق.';
    try {
      final text = const JsonEncoder.withIndent('  ').convert(_doc(items));
      await f.writeAsString(text);
      _lastFileText = text;
      return 'اتكتب في: ${f.path}';
    } catch (e) {
      return 'الكتابة فشلت: $e';
    }
  }

  static Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_key, jsonEncode(_doc(items)));
    await p.setString(_activeKey, activeId);
    // الملف بيتكتب مع كل تعديل، فاللي يعدّله بإيده بيلاقي آخر نسخة
    await writeOverrideFile();
    rev.value++;
  }

  static Future<void> setActive(String id) async {
    activeId = byId(id) != null ? id : '';
    await save();
  }

  /// الباسورد بيتحفظ في مفتاح لوحده (مش جوه الـ JSON)، وفاضي = المفتاح بيتشال
  static Future<void> setPassword(SavedServer s, String v) async {
    s.password = v;
    final p = await SharedPreferences.getInstance();
    if (v.trim().isEmpty) {
      await p.remove(_pwKey(s.id));
    } else {
      await p.setString(_pwKey(s.id), v);
    }
  }

  static Future<void> add(SavedServer s) async {
    items.add(s);
    await setPassword(s, s.password);
    await save();
  }

  static Future<void> update(SavedServer s) async {
    final i = items.indexWhere((x) => x.id == s.id);
    if (i < 0) {
      await add(s);
      return;
    }
    items[i] = s;
    await setPassword(s, s.password);
    await save();
  }

  static Future<void> remove(String id) async {
    items.removeWhere((s) => s.id == id);
    if (activeId == id) activeId = '';
    final p = await SharedPreferences.getInstance();
    await p.remove(_pwKey(id));
    await save();
  }

  static const _ch = MethodChannel('shadow/vpn');

  /// فحص سيرفر واحد على مراحل: DNS ← TCP ← TLS/Payload ← تسجيل الدخول.
  /// بيرجّع {ok, ms, line, stages} من الطبقة الأصلية (نفس مسار الاتصال الحقيقي).
  static Future<Map> diagnoseLink(String link) async {
    try {
      final r = await _ch.invokeMethod('diagnose', {'link': link});
      if (r is Map) return Map<String, dynamic>.from(r);
      return {'ok': false, 'ms': 0, 'line': 'مفيش رد من الفحص', 'stages': []};
    } on MissingPluginException {
      return {'ok': false, 'ms': 0, 'line': 'الفحص مش متاح في وضع المحاكاة (النواة مش مربوطة)', 'stages': []};
    } catch (e) {
      return {'ok': false, 'ms': 0, 'line': 'الفحص فشل: $e', 'stages': []};
    }
  }

  /// الأوضاع اللي السيرفر ينفع يشتغل بيها على نفس البورت (نفس منطق بدائل الاتصال في الخدمة)
  static List<String> modesFor(SavedServer s) {
    const tlsPorts = {443, 8443, 2053, 2083, 2087, 2096};
    const plainPorts = {80, 8080};
    final base = s.mode == 'websocket' ? 'ssl_payload' : s.mode;
    final hasPl = s.payload.trim().isNotEmpty;
    final out = <String>[base];
    // SSL على بورت 80 محاولة مضمونة الفشل، والعكس صحيح
    final canAlt = base.contains('ssl') ? !plainPorts.contains(s.port) : tlsPorts.contains(s.port);
    if (canAlt) {
      final alt = base.contains('ssl') ? (hasPl ? 'payload' : 'direct') : (hasPl ? 'ssl_payload' : 'ssl');
      if (alt != base) out.add(alt);
    }
    return out;
  }

  /// الإصلاح الذاتي: بيقيس السيرفرات المحفوظة (وكل وضع ينفع معاها) ويرجّع الأسرع الشغال.
  /// [fastest] = false: بيرجع أول واحد شغال (أسرع وقتاً لما بنصلّح اتصال واقع).
  /// مفيش ولا واحد شغال = none: true، واختيار المستخدم القديم بيفضل زي ما هو.
  static Future<AutoPick> autoSelect({
    bool fastest = true,
    int maxServers = 4,
    int maxAttempts = 6,
    void Function(String)? onStep,
  }) async {
    final list = <SavedServer>[
      for (final s in items)
        if (s.host.trim().isNotEmpty && s.password.trim().isNotEmpty) s
    ];
    if (list.isEmpty) {
      return const AutoPick(
          none: true,
          note: 'مفيش سيرفر محفوظ عنده باسورد. افتح شاشة السيرفرات واكتب السيرفر والباسورد الأول.');
    }
    // السيرفر الشغال دلوقتي الأول، وبعده الباقي
    list.sort((a, b) => (a.id == activeId ? 0 : 1).compareTo(b.id == activeId ? 0 : 1));
    final tries = <AutoPick>[];
    var n = 0;
    for (final s in list.take(maxServers)) {
      for (final m in modesFor(s)) {
        if (n >= maxAttempts) break;
        n++;
        onStep?.call('بيفحص ${s.name} — $m ($n)');
        final r = await diagnoseLink(s.link(modeOverride: m));
        final ok = r['ok'] == true;
        final ms = (r['ms'] is num) ? (r['ms'] as num).toInt() : 0;
        final stages = (r['stages'] is List) ? (r['stages'] as List) : const [];
        final p = AutoPick(
            server: s, mode: m, ok: ok, ms: ms, line: '${r['line'] ?? ''}', stages: stages);
        tries.add(p);
        if (ok && !fastest) {
          return AutoPick(server: s, mode: m, ok: true, ms: ms, tries: tries);
        }
      }
    }
    final good = tries.where((t) => t.ok).toList()..sort((a, b) => a.ms.compareTo(b.ms));
    if (good.isEmpty) {
      return AutoPick(
          none: true, tries: tries, note: 'مفيش سيرفر شغال من اللي جربتهم. اختيارك القديم سايبه زي ما هو.');
    }
    final best = good.first;
    return AutoPick(server: best.server, mode: best.mode, ok: true, ms: best.ms, tries: tries);
  }

  /// بيثبّت النتيجة: الوضع الشغال بيتحفظ على السيرفر، والسيرفر بيتفعّل للاتصال الجاي
  static Future<void> applyPick(AutoPick p) async {
    final s = p.server;
    if (s == null) return;
    if (s.mode != p.mode) {
      s.mode = p.mode;
      await update(s);
    }
    await setActive(s.id);
  }

  /// الوضع الافتراضي حسب البورت (من غير ما نفترض 443)
  static String modeForPort(int port) {
    const tls = {443, 8443, 2053, 2083, 2087, 2096};
    if (tls.contains(port)) return 'ssl';
    return 'direct';
  }

  /// بيفكّ سطر واحد زي `host:port@user:pass`، أو لينك `ssh://` كامل (بـ SNI و payload و mode).
  /// القواعد: الجزء اللي قبل آخر @ هو host:port (وبنقسم على آخر :)، واللي بعدها user:pass
  /// (وبنقسم على أول : عشان الباسورد ينفع فيه نقطتين). مفيش بورت = 22.
  static QuickParse parseQuick(String raw) {
    final t = raw.trim();
    if (t.isEmpty)
      return const QuickParse.fail(
        'الخانة فاضية — السبب: مفيش سيرفر ملزوق. الحل: الزق السيرفر بالشكل host:port@user:pass (مثال: 1.2.3.4:443@user:pass)',
      );

    // 1) لينك ssh:// كامل: بيدعم SNI و payload و mode
    if (t.contains('ssh://')) {
      final r = parseConfigLink(t);
      if (r == null || r['protocol'] != 'ssh') {
        return const QuickParse.fail(
          'اللينك مش ssh:// سليم — السبب: ناقص يوزر@سيرفر أو البورت. الحل: الزق لينك ssh:// كامل زي ssh://user:pass@host:443',
        );
      }
      final host = (r['address'] ?? '').trim();
      if (host.isEmpty) {
        return const QuickParse.fail(
          'اللينك مش فيه عنوان سيرفر — الحل: اتأكد إن اللينك فيه host بعد الـ @',
        );
      }
      final port = int.tryParse((r['port'] ?? '').trim()) ?? 22;
      final mode = (r['mode'] ?? '').trim();
      final s = SavedServer(
        id: newId(),
        name: (r['name'] ?? '').trim().isNotEmpty ? r['name']!.trim() : host,
        host: host,
        port: port,
        user: (r['sshUser'] ?? '').trim(),
        mode: mode.isEmpty ? modeForPort(port) : mode,
        sni: (r['sni'] ?? '').trim(),
        payload: r['payload'] ?? '',
        password: r['sshPass'] ?? '',
      );
      return QuickParse(server: s);
    }

    // 2) سطر بسيط: host:port@user:pass
    final at = t.lastIndexOf('@');
    if (at <= 0) {
      return const QuickParse.fail(
        'الشكل مش مفهوم — السبب: مفيش @ تفصل السيرفر عن اليوزر. الحل: اكتبه بالشكل host:port@user:pass (مثال: 1.2.3.4:443@user:pass)',
      );
    }
    final hp = t.substring(0, at).trim();
    final up = t.substring(at + 1).trim();
    if (hp.isEmpty) {
      return const QuickParse.fail(
        'الجزء اللي قبل @ فاضي — الحل: حط host:port قبل @',
      );
    }
    if (up.isEmpty) {
      return const QuickParse.fail(
        'الجزء اللي بعد @ فاضي — الحل: حط user:pass بعد @',
      );
    }

    var host = hp;
    var portStr = '';
    if (hp.startsWith('[')) {
      final e = hp.indexOf(']');
      if (e < 0)
        return const QuickParse.fail(
          'قوس IPv6 مش مقفول — الحل: اكتبه زي [::1]:443@user:pass',
        );
      host = hp.substring(1, e).trim();
      final rest = hp.substring(e + 1).trim();
      if (rest.isNotEmpty) {
        if (!rest.startsWith(':'))
          return const QuickParse.fail(
            'الشكل مش مفهوم بعد ] — الحل: [::1]:443@user:pass',
          );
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
      return const QuickParse.fail(
        'العنوان فاضي — الحل: اكتب الـ IP أو الدومين قبل :',
      );
    }
    final port = portStr.isEmpty ? 22 : int.tryParse(portStr);
    if (port == null || port <= 0 || port > 65535) {
      return QuickParse.fail(
        'البورت «$portStr» مش رقم صحيح — السبب: بعد آخر : لازم بورت من 1 لـ 65535. الحل: صحّحه أو سيب البورت خالص (بيبقى 22)',
      );
    }
    final ci = up.indexOf(':');
    if (ci <= 0) {
      return const QuickParse.fail(
        'مفيش باسورد بعد اليوزر — السبب: بعد @ لازم user:pass. الحل: اكتبه host:port@user:pass',
      );
    }
    final user = up.substring(0, ci).trim();
    final pass = up.substring(ci + 1).trim();
    if (user.isEmpty) {
      return const QuickParse.fail(
        'اليوزر فاضي — الحل: حط اليوزر قبل النقطتين',
      );
    }
    final s = SavedServer(
      id: newId(),
      name: host,
      host: host,
      port: port,
      user: user,
      mode: modeForPort(port),
      password: pass,
    );
    return QuickParse(
      server: s,
      note: pass.isEmpty ? 'الباسورد فاضي — اكتبه من التعديل' : null,
    );
  }

  /// بياخد السطر السريع: بيضيف سيرفر جديد أو بيحدّث الموجود بنفس العنوان والبورت (طريق التجديد)،
  /// وبيخليه الشغّال. بيرجّع رسالة للمستخدم (نجاح أو سبب+حل).
  static Future<String> applyQuick(String raw) async {
    final q = parseQuick(raw);
    final s = q.server;
    if (s == null) return q.error ?? 'الشكل مش مفهوم.';
    final same =
        items.where((x) => x.host == s.host && x.port == s.port).toList();
    if (same.isNotEmpty) {
      final old = same.firstWhere(
        (x) => x.mode == s.mode,
        orElse: () => same.first,
      );
      s.id = old.id;
      s.name = s.name.isEmpty ? old.name : s.name;
      if (s.user.isEmpty) s.user = old.user;
      if (s.password.isEmpty) s.password = old.password;
      items[items.indexOf(old)] = s;
      activeId = s.id;
      await setPassword(s, s.password);
      await save();
      return 'اتحدّث السيرفر الموجود «${s.name}» (${ltr(s.endpoint)}) وبقى الشغّال${q.note == null ? '' : ' — ${q.note}'}';
    }
    items.add(s);
    activeId = s.id;
    await setPassword(s, s.password);
    await save();
    return 'اتضاف «${s.name}» (${ltr(s.endpoint)}) وبقى الشغّال${q.note == null ? '' : ' — ${q.note}'}';
  }

  /// استيراد لينك ssh:// : بيضيف سيرفر جديد، أو بيحدّث الموجود بنفس العنوان والبورت
  /// (ده طريق التجديد: نفس السيرفر بحساب جديد مش بيبقى نسخة مكرّرة).
  static Future<String> importLink(String text) async {
    final r = parseConfigLink(text);
    if (r == null) return 'مفيش لينك ssh:// في النص ده.';
    if (r['protocol'] != 'ssh')
      return 'اللينك ده ${r['protocol']} مش SSH. شاشة السيرفرات للـ SSH بس.';
    final host = (r['address'] ?? '').trim();
    if (host.isEmpty) return 'اللينك مش فيه عنوان سيرفر.';
    final port = int.tryParse(r['port'] ?? '') ?? 443;
    final mode = (r['mode'] ?? 'ssl').trim();
    final pw = r['sshPass'] ?? '';
    // نفس العنوان والبورت: بنحدّث اللي بنفس الوضع الأول، ولو مفيش بنحدّث أول واحد
    final same = items.where((s) => s.host == host && s.port == port).toList();
    if (same.isNotEmpty) {
      final s = same.firstWhere(
        (x) => x.mode == mode,
        orElse: () => same.first,
      );
      s.name = (r['name'] ?? '').trim().isNotEmpty ? r['name']!.trim() : s.name;
      s.user = (r['sshUser'] ?? '').trim().isNotEmpty
          ? r['sshUser']!.trim()
          : s.user;
      s.mode = mode.isNotEmpty ? mode : s.mode;
      if ((r['sni'] ?? '').trim().isNotEmpty) s.sni = r['sni']!.trim();
      if ((r['payload'] ?? '').trim().isNotEmpty) s.payload = r['payload']!;
      if (pw.isNotEmpty) await setPassword(s, pw);
      activeId = s.id;
      await save();
      return 'اتحدّث السيرفر الموجود «${s.name}» بدل ما يتكرر.';
    }
    final s = SavedServer(
      id: newId(),
      name: (r['name'] ?? '').trim().isNotEmpty ? r['name']!.trim() : host,
      host: host,
      port: port,
      user: (r['sshUser'] ?? '').trim(),
      mode: mode.isEmpty ? 'ssl' : mode,
      sni: (r['sni'] ?? '').trim(),
      payload: r['payload'] ?? '',
    );
    await setPassword(s, pw);
    items.add(s);
    activeId = s.id;
    await save();
    return 'اتضاف سيرفر جديد: ${s.name}';
  }

  static String exportJson() =>
      const JsonEncoder.withIndent('  ').convert(_doc(items));

  /// استيراد قايمة JSON: بيحدّث الموجود بنفس العنوان والبورت ويضيف الجديد.
  /// الباسوردات في الملف بتتجاهل (مش بتستورد)، عشان ملف مشتركش أسرار حد.
  static Future<String> importJson(String text) async {
    dynamic doc;
    try {
      doc = jsonDecode(text);
    } catch (_) {
      return 'الملف مش JSON سليم.';
    }
    final list = _fromDoc(doc);
    if (list.isEmpty) return 'مفيش سيرفرات في الملف.';
    var added = 0, updated = 0;
    for (final s in list) {
      if (s.host.trim().isEmpty) continue;
      final same =
          items.where((x) => x.host == s.host && x.port == s.port).toList();
      if (same.isEmpty) {
        s.id = newId();
        items.add(s);
        added++;
      } else {
        final old = same.firstWhere(
          (x) => x.mode == s.mode,
          orElse: () => same.first,
        );
        final keepPw = old.password;
        s.id = old.id;
        s.password = keepPw; // باسورد الجهاز بيفضل زي ما هو
        items[items.indexOf(old)] = s;
        updated++;
      }
    }
    await save();
    return 'اتضاف $added واتحدّث $updated. الباسوردات مش بتتستورد — اكتبها من الشاشة.';
  }
}

/// نتيجة فحص/اختيار تلقائي لسيرفر واحد
class AutoPick {
  final SavedServer? server;
  final String mode;
  final bool ok;
  final int ms;
  final String line;
  final List stages;
  final List<AutoPick> tries;
  final bool none;
  final String note;

  const AutoPick({
    this.server,
    this.mode = '',
    this.ok = false,
    this.ms = 0,
    this.line = '',
    this.stages = const [],
    this.tries = const [],
    this.none = false,
    this.note = '',
  });

  String get title => server == null ? '' : '${server!.name} — $mode';

  /// سطر المراحل: DNS 12ms ✓ • TCP 240ms ✓ • TLS ✗
  String get stagesLine {
    final parts = <String>[];
    for (final s in stages) {
      if (s is! Map) continue;
      final ok = s['ok'] == true;
      final ms = (s['ms'] is num) ? (s['ms'] as num).toInt() : 0;
      parts.add('${s['name'] ?? '?'} ${ms > 0 ? '${ms}ms ' : ''}${ok ? '✓' : '✗'}');
    }
    return parts.join(' • ');
  }
}
