import 'dart:convert';
import 'dart:math';

import 'package:flutter/cupertino.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'site.dart';

/// عقدة عند مزوّد SSHMax (sshmax.net): دولة + سيرفر.
///
/// المزوّد ده غير sshs8: مش Livewire، وحسابه بيتعمل بطلب POST عادي على صفحة
/// العقدة نفسها، وبس بتختلف في إن فيه كابتشا بتاخد توكن من aicaptcha.site قبل
/// الطلب. الحساب بيعيش ٧ أيام، فتاريخ الانتهاء لازم يوصل للمستخدم.
class SshmaxNode {
  final String country;   // finland
  final String node;      // fi1
  final String title;     // Finland • fi1

  const SshmaxNode({required this.country, required this.node, required this.title});

  String get url => 'https://sshmax.net/ssh-stunnel/$country/$node';
  String get key => '$country/$node';

  Map<String, dynamic> toJson() => {'country': country, 'node': node, 'title': title};

  static SshmaxNode? fromJson(dynamic j) {
    if (j is! Map) return null;
    final c = '${j['country'] ?? ''}', n = '${j['node'] ?? ''}';
    if (c.isEmpty || n.isEmpty) return null;
    return SshmaxNode(country: c, node: n, title: '${j['title'] ?? '$c • $n'}');
  }
}

/// سحب السيرفرات من SSHMax + إنشاء حساب عليها.
class Sshmax {
  static const _kList = 'sshmax_nodes';
  static const _kListAt = 'sshmax_nodes_at';
  static const _kStatus = 'sshmax_status';
  static const _siteKey = 'IZAAAAAO1DNTovFgiO4hM1UHHXD4pJYpbmt8X';
  static const _ua = 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36';
  static const _listTtl = 6 * 60 * 60 * 1000;   // القايمة بتتغير نادراً: ٦ ساعات كاش

  /// قايمة العقد: من الكاش لو لسه جديدة، وإلا بنقراها من الموقع.
  static Future<List<SshmaxNode>> nodes({bool force = false}) async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_kList);
    final at = p.getInt(_kListAt) ?? 0;
    if (!force && raw != null && DateTime.now().millisecondsSinceEpoch - at < _listTtl) {
      final l = (jsonDecode(raw) as List).map(SshmaxNode.fromJson).whereType<SshmaxNode>().toList();
      if (l.isNotEmpty) return l;
    }
    try {
      final l = await _fetch();
      if (l.isNotEmpty) {
        await p.setString(_kList, jsonEncode(l.map((x) => x.toJson()).toList()));
        await p.setInt(_kListAt, DateTime.now().millisecondsSinceEpoch);
      }
      return l;
    } catch (_) {
      if (raw != null) {
        return (jsonDecode(raw) as List).map(SshmaxNode.fromJson).whereType<SshmaxNode>().toList();
      }
      return const [];
    }
  }

  static Future<List<SshmaxNode>> _fetch() async {
    final out = <SshmaxNode>[];
    final seen = <String>{};
    final home = await http.get(Uri.parse('https://sshmax.net/ssh-stunnel'),
        headers: {'User-Agent': _ua}).timeout(const Duration(seconds: 25));
    if (home.statusCode != 200) return out;
    // دول من صفحات الموقع: /ssh-stunnel/finland /ssh-stunnel/japan ...
    final countries = RegExp(r'/ssh-stunnel/([a-z][a-z0-9-]{1,24})(?![/\w-])')
        .allMatches(home.body).map((m) => m.group(1)!).toSet().toList();
    for (final c in countries.take(16)) {
      try {
        final r = await http.get(Uri.parse('https://sshmax.net/ssh-stunnel/$c'),
            headers: {'User-Agent': _ua}).timeout(const Duration(seconds: 25));
        if (r.statusCode != 200) continue;
        // عقد الدولة: /ssh-stunnel/finland/fi1 /ssh-stunnel/finland/fi2 ...
        final nodes = RegExp('/ssh-stunnel/$c/([a-z0-9][a-z0-9-]{0,12})')
            .allMatches(r.body).map((m) => m.group(1)!).toSet();
        for (final n in nodes) {
          final k = '$c/$n';
          if (!seen.add(k)) continue;
          out.add(SshmaxNode(country: c, node: n, title: '${_cap(c)} • $n'));
        }
      } catch (_) {
        continue;
      }
    }
    out.sort((a, b) => a.country == b.country ? a.node.compareTo(b.node) : a.country.compareTo(b.country));
    return out;
  }

  static String _cap(String s) => s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

  /// حالة آخر حساب لكل عقدة (للعرض تحت اسم السيرفر).
  static Future<Map<String, String>> status() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_kStatus);
    if (raw == null || raw.isEmpty) return {};
    try {
      return Map<String, String>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return {};
    }
  }

  static Future<void> setStatus(String key, String note) async {
    final p = await SharedPreferences.getInstance();
    final m = await status();
    m[key] = note;
    await p.setString(_kStatus, jsonEncode(m));
  }

  /// توكن الكابتشا: الموقع بياخده من aicaptcha.site قبل ما يقبل الطلب.
  /// من غيره الطلب بيرجع الصفحة زي ما هي من غير ما يعمل حاجة.
  static Future<String?> _captcha() async {
    try {
      final r = await http.post(
        Uri.parse('https://aicaptcha.site/api/generate-token'),
        headers: {'Content-Type': 'application/json', 'User-Agent': _ua},
        body: jsonEncode({
          'site_key': _siteKey,
          'timezone': 'Africa/Cairo',
          'screen': '1080x1920',
          'language': 'en-US',
          'mouse_entropy': 42,
          'interaction_speed': 120,
        }),
      ).timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) return null;
      final m = jsonDecode(r.body);
      final t = '${(m is Map ? m['token'] : '') ?? ''}';
      return t.isEmpty ? null : t;
    } catch (_) {
      return null;
    }
  }

  static String _randUser() {
    final r = Random.secure();
    final a = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return 'ahmed${List.generate(6, (_) => a[r.nextInt(a.length)]).join()}';
  }

  // الموقع بيصغّر الباسورد لحروف صغيرة وأرقام، فبنولّد على نفس الشكل من الأول.
  static String _randPass() {
    final r = Random.secure();
    final a = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return List.generate(14, (_) => a[r.nextInt(a.length)]).join();
  }

  /// إنشاء حساب على عقدة. بيرجع الحساب أو سبب الفشل بالعربي.
  static Future<({SiteAccount? account, String? error})> createAccount(SshmaxNode n) async {
    final token = await _captcha();
    if (token == null) {
      return (account: null, error: 'مقدرتش أعدّي تحقق الموقع (الكابتشا) — جرّب تاني بعد شوية.');
    }
    final user = _randUser(), pass = _randPass();
    http.Response r;
    try {
      r = await http.post(
        Uri.parse(n.url),
        headers: {'Content-Type': 'application/x-www-form-urlencoded', 'User-Agent': _ua},
        body: {
          'username': user,
          'password': pass,
          'ai-captcha-response': token,
          'submit': '',
        },
      ).timeout(const Duration(seconds: 40));
    } catch (e) {
      return (account: null, error: 'الموقع مش بيرد دلوقتي — جرّب تاني.');
    }
    final acc = parseAccount(r.body);
    if (acc == null) {
      final t = _text(r.body);
      if (t.contains('already') || t.contains('exist')) {
        return (account: null, error: 'الاسم محجوز عند المزوّد — جرّب تاني.');
      }
      if (t.contains('limit') || t.contains('Limit')) {
        return (account: null, error: 'المزوّد رافض يعمل حساب جديد دلوقتي (حد يومي). جرّب بعدين أو سيرفر تاني.');
      }
      return (account: null, error: 'المزوّد مردّش بحساب — جرّب سيرفر تاني.');
    }
    return (account: acc, error: null);
  }

  static String _text(String html) =>
      html.replaceAll(RegExp(r'<script[\s\S]*?</script>'), ' ').replaceAll(RegExp(r'<[^>]+>'), ' ').replaceAll(RegExp(r'\s+'), ' ');

  /// قراءة بلوك النتيجة من صفحة المزوّد:
  /// Server / Username / Password / SSH Ports / SSL/TLS Ports / Created / Expired
  static SiteAccount? parseAccount(String html) {
    final t = _text(html);
    if (!t.contains('Success')) return null;
    String? g(String label) {
      final m = RegExp('$label:\\s*([^ ]+)').firstMatch(t);
      return m?.group(1)?.trim();
    }

    final host = g('Server');
    final user = g('Username');
    final pass = g('Password');
    if (host == null || user == null || pass == null) return null;
    // بورتات SSL/TLS من رد المزوّد. بنستخدم 443 بس لو موجود، لأن 143 مش مفتوح فعلاً
    // (اتأكدنا: connection refused) وباقي البورتات مش مضمونة.
    final sslLine = RegExp(r'SSL/TLS Ports:\s*([0-9,\s]+)').firstMatch(t)?.group(1) ?? '';
    final sslPorts = sslLine.split(',').map((x) => int.tryParse(x.trim())).whereType<int>().toList();
    final sslPort = sslPorts.contains(443) ? 443 : (sslPorts.isNotEmpty ? sslPorts.first : 443);
    return SiteAccount(
      host: host,
      user: user,
      pass: pass,
      port: sslPort,
      kind: 'ssl',
      section: 'stunnel',
      hostHeader: host,   // الـ SNI هو نفس هوست العقدة
      createdAt: _date(RegExp(r'Created:\s*([0-9]{1,2} \w{3} \d{4})').firstMatch(t)?.group(1)),
      expiresAt: _date(RegExp(r'Expired:\s*([0-9]{1,2} \w{3} \d{4})').firstMatch(t)?.group(1)),
    );
  }

  static const _months = {'Jan': 1, 'Feb': 2, 'Mar': 3, 'Apr': 4, 'May': 5, 'Jun': 6,
    'Jul': 7, 'Aug': 8, 'Sep': 9, 'Oct': 10, 'Nov': 11, 'Dec': 12};

  static DateTime? _date(String? s) {
    if (s == null) return null;
    final p = s.split(' ');
    if (p.length != 3) return null;
    final d = int.tryParse(p[0]), m = _months[p[1]], y = int.tryParse(p[2]);
    if (d == null || m == null || y == null) return null;
    return DateTime(y, m, d);
  }
}

/// شاشة سيرفرات SSHMax: زي شاشة sshs8 بالظبط — دوس «إنشاء» ويرجع بالحساب.
class SshmaxPage extends StatefulWidget {
  const SshmaxPage({super.key});

  @override
  State<SshmaxPage> createState() => _SshmaxPageState();
}

class _SshmaxPageState extends State<SshmaxPage> {
  List<SshmaxNode> list = [];
  Map<String, String> status = {};
  bool loading = true;
  String? busyKey;
  String note = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool force = false}) async {
    setState(() { loading = true; note = force ? 'بقرا السيرفرات من الموقع...' : ''; });
    final l = await Sshmax.nodes(force: force);
    final s = await Sshmax.status();
    if (!mounted) return;
    setState(() {
      list = l; status = s; loading = false;
      note = l.isEmpty ? 'مقدرتش أقرا قايمة السيرفرات من الموقع دلوقتي.' : '';
    });
  }

  Future<void> _create(SshmaxNode n) async {
    if (busyKey != null) return;
    setState(() { busyKey = n.key; note = 'بعمل الحساب عند المزوّد...'; });
    final r = await Sshmax.createAccount(n);
    if (!mounted) return;
    setState(() => busyKey = null);
    final acc = r.account;
    if (acc == null) {
      setState(() => note = r.error ?? 'مقدرتش أعمل الحساب — جرّب تاني أو سيرفر تاني.');
      return;
    }
    final life = acc.lifeLabel;
    await Sshmax.setStatus(n.key, 'آخر حساب: ${acc.user}${life.isEmpty ? '' : ' • $life'}');
    if (!mounted) return;
    Navigator.pop(context, acc);
  }

  @override
  Widget build(BuildContext c) {
    final byCountry = <String, List<SshmaxNode>>{};
    for (final x in list) {
      byCountry.putIfAbsent(x.country, () => []).add(x);
    }
    return CupertinoPageScaffold(
      backgroundColor: CupertinoColors.black,
      navigationBar: CupertinoNavigationBar(
        backgroundColor: const Color(0xFF161616),
        middle: const Text('سيرفرات SSHMax'),
        trailing: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: loading ? null : () => _load(force: true),
          child: const Icon(CupertinoIcons.refresh),
        ),
      ),
      child: SafeArea(
        child: ListView(children: [
          Container(
            margin: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: const Color(0xFF161616), borderRadius: BorderRadius.circular(14)),
            child: const Text(
              'مزوّد تاني غير sshs8. دوس «إنشاء» على أي سيرفر: التطبيق بيعمل الحساب عند المزوّد '
              'ويرجع بالبيانات ويوصّل بيه على طول. حسابات المزوّد ده ٧ أيام، والتاريخ بيبان تحت اسم السيرفر.',
              style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey),
            ),
          ),
          if (note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 6, 20, 6),
              child: Text(note, style: const TextStyle(fontSize: 12, color: CupertinoColors.systemOrange)),
            ),
          if (loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 40),
              child: Center(child: CupertinoActivityIndicator(radius: 14)),
            ),
          for (final country in byCountry.keys) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
              child: Text(country, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: CupertinoColors.systemGrey)),
            ),
            for (final s in byCountry[country]!)
              Container(
                margin: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
                decoration: BoxDecoration(color: const Color(0xFF161616), borderRadius: BorderRadius.circular(12)),
                child: Row(children: [
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(s.title, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                      if (status[s.key] != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(status[s.key]!, style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                        ),
                    ]),
                  ),
                  CupertinoButton(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    color: const Color(0xFF2C2C2E),
                    onPressed: busyKey == null ? () => _create(s) : null,
                    child: busyKey == s.key
                        ? const CupertinoActivityIndicator(radius: 8)
                        : const Text('إنشاء', style: TextStyle(fontSize: 13)),
                  ),
                ]),
              ),
          ],
        ]),
      ),
    );
  }
}
