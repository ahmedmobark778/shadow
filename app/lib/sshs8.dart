import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'site.dart';

/// سيرفر من مزوّد SSH المجاني (sshs8) اللي التطبيق بيسحب منه.
/// [id] رقم السيرفر عند المزوّد، و[sub] هوست المزوّد اللي صفحة الحساب بتفتح عليه.
class Carrier {
  final String region;   // أوروبا / آسيا ... (للعرض والتجميع)
  final String proto;    // SSH_DROPBEAR / SSH_WEBSOCKET ...
  final String id;       // 105
  final String sub;      // vpneurope
  final String label;    // نص الصف

  const Carrier({required this.region, required this.proto, required this.id, required this.sub, required this.label});

  /// صفحة الحساب عند المزوّد: بيفتحها زر الإنشاء ويقرا منها البيانات.
  String get accountUrl => 'https://$sub.sshs8.com/accounts/$proto/$id';

  String get key => '$sub/$proto/$id';

  Map<String, dynamic> toJson() => {'region': region, 'proto': proto, 'id': id, 'sub': sub, 'label': label};

  static Carrier? fromJson(dynamic j) {
    if (j is! Map) return null;
    final id = '${j['id'] ?? ''}';
    final sub = '${j['sub'] ?? ''}';
    if (id.isEmpty || sub.isEmpty) return null;
    return Carrier(
      region: '${j['region'] ?? ''}',
      proto: '${j['proto'] ?? 'SSH_DROPBEAR'}',
      id: id,
      sub: sub,
      label: '${j['label'] ?? id}',
    );
  }
}

/// قراءة سيرفرات المزوّد + كاش لكل سيرفر (آخر حساب اتعمل منه).
///
/// الكاش مقصود: المزوّد بيدي حساب واحد كل فترة لكل سيرفر، فبنوري آخر حساب
/// اتعمل من نفس السيرفر على الجهاز بدل ما نعمل واحد جديد كل مرة.
class Sshs8 {
  static const _kList = 'sshs8_carriers';
  static const _kListAt = 'sshs8_carriers_at';
  static const _kStatus = 'sshs8_status';

  /// صفحات الأقسام اللي بنقرا منها قايمة السيرفرات.
  static const _pages = <String, String>{
    'SSH_DROPBEAR': 'https://sshs8.com/ssh-dropbear/',
    'SSH_WEBSOCKET': 'https://sshs8.com/ssh-websocket/',
  };

  static const _regions = <String, String>{
    'europe': 'أوروبا',
    'asia': 'آسيا',
    'africa': 'أفريقيا',
    'northamerica': 'أمريكا الشمالية',
    'southamerica': 'أمريكا الجنوبية',
  };

  /// قايمة السيرفرات: من الكاش لو لسه جديدة، وإلا بنقراها من الموقع.
  static Future<List<Carrier>> carriers({bool force = false}) async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_kList);
    final at = p.getInt(_kListAt) ?? 0;
    final fresh = DateTime.now().millisecondsSinceEpoch - at < 6 * 3600 * 1000;
    if (!force && raw != null && raw.isNotEmpty && fresh) {
      try {
        final l = jsonDecode(raw);
        if (l is List) {
          final out = l.map(Carrier.fromJson).whereType<Carrier>().toList();
          if (out.isNotEmpty) return out;
        }
      } catch (_) {}
    }
    final fetched = await _fetch();
    if (fetched.isNotEmpty) {
      await p.setString(_kList, jsonEncode(fetched.map((e) => e.toJson()).toList()));
      await p.setInt(_kListAt, DateTime.now().millisecondsSinceEpoch);
      return fetched;
    }
    if (raw != null && raw.isNotEmpty) {
      try {
        final l = jsonDecode(raw);
        if (l is List) return l.map(Carrier.fromJson).whereType<Carrier>().toList();
      } catch (_) {}
    }
    return [];
  }

  /// بنقرا صفحات الأقسام وبنطلّع منها لينكات السيرفرات نفسها:
  ///   https://vpneurope.sshs8.com/accounts/SSH_DROPBEAR/105
  /// يعني القايمة دي بتيجي من الموقع نفسه، مش مكتوبة عندنا — لو اتغيرت بتتحدّث لوحدها.
  static Future<List<Carrier>> _fetch() async {
    final out = <Carrier>[];
    final seen = <String>{};
    for (final proto in _pages.keys) {
      try {
        final r = await http
            .get(Uri.parse(_pages[proto]!))
            .timeout(const Duration(seconds: 12));
        if (r.statusCode != 200) continue;
        final body = r.body;
        final re = RegExp(r'https://(vp[a-z0-9]+)\.sshs8\.com/accounts/(SSH_[A-Z]+)/(\d+)');
        for (final m in re.allMatches(body)) {
          final sub = m.group(1)!, pr = m.group(2)!, id = m.group(3)!;
          final key = '$sub/$pr/$id';
          if (!seen.add(key)) continue;
          out.add(Carrier(
            region: _regionOf(sub),
            proto: pr,
            id: id,
            sub: sub,
            label: '${_regionOf(sub)} • $id',
          ));
        }
      } catch (_) {
        // قسم مش متاح دلوقتي — مش مشكلة، باقي الأقسام بتتحاول
      }
    }
    out.sort((a, b) => a.region == b.region ? a.id.compareTo(b.id) : a.region.compareTo(b.region));
    return out;
  }

  static String _regionOf(String sub) {
    final s = sub.toLowerCase().replaceAll('vp', '');
    return _regions[s] ?? s;
  }

  /// آخر حساب اتعمل من كل سيرفر (عشان الصف يقول الحقيقة بدل ما يفضل فاضي).
  static Future<Map<String, String>> status() async {
    final p = await SharedPreferences.getInstance();
    try {
      final raw = p.getString(_kStatus);
      if (raw == null || raw.isEmpty) return {};
      final m = jsonDecode(raw);
      if (m is Map) return m.map((k, v) => MapEntry('$k', '$v'));
    } catch (_) {}
    return {};
  }

  static Future<void> setStatus(String key, String note) async {
    final p = await SharedPreferences.getInstance();
    final m = await status();
    m[key] = note;
    await p.setString(_kStatus, jsonEncode(m));
  }
}

/// صفحة السيرفرات الجاهزة: صف لكل سيرفر وزر واحد بيعمل حساب ويرجّع بياناته.
class CarriersPage extends StatefulWidget {
  const CarriersPage({super.key});

  @override
  State<CarriersPage> createState() => _CarriersPageState();
}

class _CarriersPageState extends State<CarriersPage> {
  List<Carrier> list = [];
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
    final l = await Sshs8.carriers(force: force);
    final s = await Sshs8.status();
    if (!mounted) return;
    setState(() { list = l; status = s; loading = false; note = l.isEmpty ? 'مقدرتش أقرا قايمة السيرفرات من الموقع دلوقتي.' : ''; });
  }

  /// الزرار الواحد: بيفتح صفحة الحساب عند المزوّد، بيملا الفورم ويبعته،
  /// وبيرجع بالبيانات. لو المزوّد غيّر الصفحة، المستخدم لسه قادر يسحب الحساب بإيده من نفس الشاشة.
  Future<void> _create(Carrier c) async {
    if (busyKey != null) return;
    setState(() { busyKey = c.key; });
    SiteAccount? acc;
    try {
      acc = await Navigator.push<SiteAccount>(
        context,
        CupertinoPageRoute(builder: (_) => SitePage(startUrl: c.accountUrl, auto: true)),
      );
    } catch (_) {}
    if (!mounted) return;
    setState(() => busyKey = null);
    if (acc == null) return;
    await Sshs8.setStatus(c.key, 'آخر حساب: ${acc.user} • ${_hhmm()}');
    if (!mounted) return;
    Navigator.pop(context, acc);
  }

  String _hhmm() {
    final n = DateTime.now();
    return '${n.hour.toString().padLeft(2, '0')}:${n.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext c) {
    final byRegion = <String, List<Carrier>>{};
    for (final x in list) {
      byRegion.putIfAbsent(x.region, () => []).add(x);
    }
    return CupertinoPageScaffold(
      backgroundColor: CupertinoColors.black,
      navigationBar: CupertinoNavigationBar(
        backgroundColor: const Color(0xFF161616),
        middle: const Text('سيرفرات جاهزة'),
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
              'دوس «إنشاء» على أي سيرفر: التطبيق بيعمل الحساب عند المزوّد ويرجع بالبيانات ويوصّل بيه على طول، '
              'من غير ما تفتح الموقع ولا تنسخ حاجة. الحساب بياخد شوية ثواني.',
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
          for (final region in byRegion.keys) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
              child: Text(region, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: CupertinoColors.systemGrey)),
            ),
            for (final s in byRegion[region]!)
              Container(
                margin: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
                decoration: BoxDecoration(color: const Color(0xFF161616), borderRadius: BorderRadius.circular(12)),
                child: Row(children: [
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('${s.id} • ${s.proto.replaceAll('SSH_', '').toLowerCase()}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 2),
                      Text(status[s.key] ?? 'لسه ما اتعملش حساب من السيرفر ده',
                          style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                    ]),
                  ),
                  CupertinoButton(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                    color: busyKey == s.key ? CupertinoColors.systemGrey : kSiteAccent,
                    onPressed: busyKey == null ? () => _create(s) : null,
                    child: busyKey == s.key
                        ? const CupertinoActivityIndicator(radius: 8, color: CupertinoColors.white)
                        : const Text('إنشاء', style: TextStyle(fontSize: 12, color: CupertinoColors.white)),
                  ),
                ]),
              ),
          ],
          const SizedBox(height: 20),
          Center(
            child: CupertinoButton(
              padding: EdgeInsets.zero,
              onPressed: () => Navigator.push(context, CupertinoPageRoute(builder: (_) => const SitePage())),
              child: const Text('افتح موقع المزوّد بنفسي', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
            ),
          ),
          const SizedBox(height: 30),
        ]),
      ),
    );
  }
}
