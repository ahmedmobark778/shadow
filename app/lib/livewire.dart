import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'site.dart';

/// نتيجة محاولة إنشاء حساب من المزوّد.
///
/// [account] = الحساب جاهز، و[error] = سبب الفشل بالعربي (بيتعرض للمستخدم زي ما هو).
class LwResult {
  final SiteAccount? account;
  final String? error;
  const LwResult({this.account, this.error});
  const LwResult.fail(String e)
      : account = null,
        error = e;
  bool get ok => account != null;
}

/// إنشاء حساب SSH من مزوّد sshs8 من غير متصفح.
///
/// الموقع (من ٢٤/١٢) صفحته بقت مكوّن Livewire: الفورم مش بيتعمل له POST عادي،
/// والزرار بيبعت طلب JSON لـ /livewire/update فيه نسخة من حالة المكوّن (snapshot)
/// والتغييرات (updates) والنداءات (calls). المتصفح جوه التطبيق كان بيملا خانات
/// ويدوس زرار، والموقع بقى بيتجاهل ده لأن Livewire بيربط بالـ JS مش بالفورم —
/// فالحساب ما كانش بيتعمل. هنا بنكلّم نفس الـ endpoint بنفس الشكل.
class LivewirePull {
  static const _ua =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Mobile Safari/537.36';

  /// باسورد عشوائي للحساب الجديد. الموقع بيرفض إنشاء حساب من غير باسورد.
  static String genPass([int n = 14]) {
    const a = 'abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final r = Random.secure();
    return String.fromCharCodes(
      List<int>.generate(n, (_) => a.codeUnitAt(r.nextInt(a.length))),
    );
  }

  /// إنشاء حساب على سيرفر واحد.
  ///
  /// [sub] = هوست المزوّد (vpneurope)، [proto] = SSH_DROPBEAR، [id] = رقم السيرفر.
  static Future<LwResult> createAccount({
    required String sub,
    required String proto,
    required String id,
    String? password,
    Duration timeout = const Duration(seconds: 55),   // المزوّد ساعات بيبطأ؛ ٣٠ كانت بتقطع مراجعة سليمة
  }) async {
    if (sub.isEmpty || proto.isEmpty || id.isEmpty) {
      return const LwResult.fail('بيانات السيرفر ناقصة.');
    }
    final base = 'https://$sub.sshs8.com';
    final url = '$base/accounts/$proto/$id';
    final client = http.Client();
    try {
      // ١) الصفحة: منها الـ snapshot والـ csrf والكوكيز
      final g = await client.get(
        Uri.parse(url),
        headers: {'User-Agent': _ua, 'Accept': 'text/html'},
      ).timeout(timeout);
      if (g.statusCode != 200) {
        return LwResult.fail('صفحة الحساب ردّت ${g.statusCode} — جرّب سيرفر تاني.');
      }
      final snap = _attr(g.body, 'wire:snapshot');
      if (snap == null) {
        return const LwResult.fail(
            'الصفحة دي مش صفحة حساب (مفيش مكوّن Livewire) — جرّب سيرفر تاني.');
      }
      final csrf = _meta(g.body, 'csrf-token') ?? '';
      final cookie = _cookieHeader(g.headers);

      // ٢) نفس الطلب اللي بيعمله الزرار في المتصفح
      final pw = (password == null || password.isEmpty) ? genPass() : password;
      final payload = jsonEncode({
        '_token': csrf,
        'components': [
          {
            'snapshot': snap,
            'updates': {'password': pw},
            'calls': [
              {'path': '', 'method': 'submit', 'params': <dynamic>[]}
            ],
          }
        ],
      });
      final p = await client.post(
        Uri.parse('$base/livewire/update'),
        headers: {
          'User-Agent': _ua,
          'Content-Type': 'application/json',
          'X-Livewire': 'true',
          'X-CSRF-TOKEN': csrf,
          'Accept': 'application/json',
          'Referer': url,
          'Origin': base,
          if (cookie.isNotEmpty) 'Cookie': cookie,
        },
        body: payload,
      ).timeout(timeout);

      if (p.statusCode == 419) {
        return const LwResult.fail(
            'الجلسة عند المزوّد انتهت (419) — جرّب تاني، لو بتتكرر جرّب سيرفر تاني.');
      }
      if (p.statusCode != 200) {
        return LwResult.fail('طلب إنشاء الحساب ردّ ${p.statusCode} — جرّب تاني.');
      }

      // ٣) الرد: الحالة الجديدة + HTML فيه بيانات الحساب
      dynamic j;
      try {
        j = jsonDecode(p.body);
      } catch (_) {
        return const LwResult.fail('رد المزوّد مش JSON — جرّب تاني.');
      }
      if (j is! Map || j['components'] is! List || (j['components'] as List).isEmpty) {
        return const LwResult.fail('رد المزوّد مش مفهوم — جرّب تاني.');
      }
      final comp = (j['components'] as List).first;
      if (comp is! Map) return const LwResult.fail('رد المزوّد مش مفهوم — جرّب تاني.');

      final effects = comp['effects'] is Map ? comp['effects'] as Map : <String, dynamic>{};
      final html = '${effects['html'] ?? ''}';
      var snapUser = '';
      var snapPass = '';
      try {
        final s = comp['snapshot'];
        final sm = s is String ? jsonDecode(s) : s;
        if (sm is Map && sm['data'] is Map) {
          final d = sm['data'] as Map;
          snapUser = '${d['username'] ?? ''}';
          snapPass = '${d['password'] ?? ''}';
        }
      } catch (_) {}

      final low = html.toLowerCase();
      if (low.contains('unexpected error')) {
        // ده رد المزوّد لما يرفض: السيرفر واقع، أو الحد اليومي لعدد الحسابات من نفس الشبكة خلص.
        return const LwResult.fail(
            'المزوّد رفض إنشاء الحساب دلوقتي («unexpected error») — يا إما السيرفر مش متاح، '
            'يا إما الحد اليومي من الشبكة دي خلص. جرّب سيرفر تاني أو استنى شوية.');
      }

      final text = _textOf(html);
      final probe = '$snapUser\n$snapPass\n$text';
      final section = proto.toLowerCase().contains('websocket') ? 'websocket' : 'dropbear';
      var acc = parseSiteAccount(
        probe,
        ws: section == 'websocket',
        section: section,
      );
      if (acc == null && snapUser.isNotEmpty && snapPass.isNotEmpty) {
        // الحالة نفسها فيها اليوزر والباسورد؛ الهوست لازم يكون في الـ HTML.
        // من غير هوست مفيش اتصال، فبنرجّع سبب واضح بدل حساب ناقص.
        return const LwResult.fail(
            'الحساب اتعمل بس الموقع مش بيّن عنوان السيرفر في الرد — افتح الموقع من '
            '«افتح موقع المزوّد بنفسي» واسحب الحساب من هناك.');
      }
      if (acc == null) {
        return const LwResult.fail(
            'مفيش بيانات حساب في رد المزوّد — جرّب سيرفر تاني.');
      }
      // لو الـ HTML ماكانش فيه يوزر/باسورد، الحالة بتحملهم.
      if (acc.user.isEmpty || acc.pass.isEmpty) {
        acc = SiteAccount(
          host: acc.host,
          user: acc.user.isEmpty ? snapUser : acc.user,
          pass: acc.pass.isEmpty ? snapPass : acc.pass,
          port: acc.port,
          kind: acc.kind,
          section: acc.section,
          hostHeader: acc.hostHeader,
          createdAt: acc.createdAt ?? DateTime.now(),
          expiresAt: acc.expiresAt,
        );
      }
      return LwResult(account: acc);
    } catch (e) {
      return LwResult.fail('مقدرتش أوصل للمزوّد: $e');
    } finally {
      client.close();
    }
  }

  /// قيمة أتريبيوت في HTML (بعد فك ترميز HTML).
  static String? _attr(String html, String name) {
    final m = RegExp('$name="([^"]*)"').firstMatch(html);
    if (m == null) return null;
    return _unescape(m.group(1)!);
  }

  static String? _meta(String html, String name) {
    final m = RegExp('<meta[^>]+name="$name"[^>]+content="([^"]*)"').firstMatch(html) ??
        RegExp('<meta[^>]+content="([^"]*)"[^>]+name="$name"').firstMatch(html);
    return m == null ? null : _unescape(m.group(1)!);
  }

  /// الكوكيز من الرد (laravel_session و XSRF-TOKEN) في هيدر واحد.
  static String _cookieHeader(Map<String, String> headers) {
    final raw = headers['set-cookie'];
    if (raw == null || raw.isEmpty) return '';
    final out = <String>[];
    for (final part in raw.split(RegExp(r',(?=[^;]+=)'))) {
      final kv = part.split(';').first.trim();
      if (kv.contains('=') && kv.isNotEmpty) out.add(kv);
    }
    return out.join('; ');
  }

  static String _unescape(String s) => s
      .replaceAll('&quot;', '"')
      .replaceAll('&#34;', '"')
      .replaceAll('&#039;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&');

  /// نص الصفحة من غير تاجات (كل بلوك في سطر) — نفس اللي بيقراه المتصفح.
  static String _textOf(String html) {
    var s = html;
    s = s.replaceAll(RegExp(r'<(script|style)[\s\S]*?</\1>', caseSensitive: false), ' ');
    s = s.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
    s = s.replaceAll(
        RegExp(r'</(div|p|li|tr|td|th|h[1-6]|section|article|form|label)>',
            caseSensitive: false),
        '\n');
    s = s.replaceAll(RegExp(r'<[^>]+>'), ' ');
    s = _unescape(s);
    s = s.replaceAll(RegExp(r'[ \t]+'), ' ');
    s = s.replaceAll(RegExp(r'\n{2,}'), '\n');
    return s.trim();
  }
}
