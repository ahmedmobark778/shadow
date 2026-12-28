import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api.dart';
import 'l10n.dart' hide Text;
import 'site.dart';

/// حساب اتسحب من موقع مزوّد (sshs8 أو SSHMax) ومحفوظ على الجهاز.
///
/// ليه قايمة محلية أصلاً: قايمة السيرفرات اللي فوق جاية من الباك-إند
/// (/api/servers) والتطبيق مالوش حق يكتب فيها. الحسابات اللي هو بيسحبها
/// بحسابه هو لازم تتحفظ عنده، عشان «امسح القديم وحط الجديد مكانه» يبقى له معنى.
class PulledAccount {
  final String id;
  final String name;
  final String host;
  final int port;
  final String user;
  final String pass;
  final String link;
  final String site;      // sshs8 / SSHMax
  final String section;   // websocket / dropbear / stunnel / tunnel
  final int at;           // وقت السحب (ms)
  final int? expires;     // تاريخ انتهاء الحساب لو الموقع قاله (ms)

  const PulledAccount({
    required this.id, required this.name, required this.host, required this.port,
    required this.user, required this.pass, required this.link, required this.site,
    required this.section, required this.at, this.expires,
  });

  Map<String, dynamic> toJson() => {
        'id': id, 'name': name, 'host': host, 'port': port, 'user': user,
        'pass': pass, 'link': link, 'site': site, 'section': section,
        'at': at, if (expires != null) 'expires': expires,
      };

  static PulledAccount? fromJson(Map m) {
    final host = '${m['host'] ?? ''}';
    if (host.isEmpty) return null;
    return PulledAccount(
      id: '${m['id'] ?? host}',
      name: '${m['name'] ?? host}',
      host: host,
      port: (m['port'] is num) ? (m['port'] as num).toInt() : 22,
      user: '${m['user'] ?? ''}',
      pass: '${m['pass'] ?? ''}',
      link: '${m['link'] ?? ''}',
      site: '${m['site'] ?? ''}',
      section: '${m['section'] ?? ''}',
      at: (m['at'] is num) ? (m['at'] as num).toInt() : 0,
      expires: (m['expires'] is num) ? (m['expires'] as num).toInt() : null,
    );
  }

  Map toCfg() => {
        'id': id, 'name': name, 'host': host, 'address': host, 'port': port,
        'user': user, 'pass': pass, 'link': link,
      };

  bool get expired => expires != null && expires! < DateTime.now().millisecondsSinceEpoch;

  /// فاضل كام على الانتهاء (أيام). null = الموقع ماقالش تاريخ.
  int? get daysLeft =>
      expires == null ? null : ((expires! - DateTime.now().millisecondsSinceEpoch) / 86400000).floor();

  String get ageLine {
    final d = at > 0 ? DateTime.fromMillisecondsSinceEpoch(at) : null;
    String two(int n) => n.toString().padLeft(2, '0');
    final pulled = d == null ? '' : 'اتسحب ${two(d.day)}/${two(d.month)}';
    if (expires == null) return pulled;
    final e = DateTime.fromMillisecondsSinceEpoch(expires!);
    final left = daysLeft ?? 0;
    final leftTxt = expired ? 'منتهي' : (left <= 0 ? 'ينتهي النهارده' : 'فاضل $left يوم');
    return '$pulled • ينتهي ${two(e.day)}/${two(e.month)} ($leftTxt)';
  }
}

class PulledStore {
  static const _k = 'pulled_accounts_v1';

  static Future<List<PulledAccount>> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_k);
      if (raw == null || raw.isEmpty) return [];
      final list = jsonDecode(raw);
      if (list is! List) return [];
      return list
          .whereType<Map>()
          .map((e) => PulledAccount.fromJson(Map<String, dynamic>.from(e)))
          .whereType<PulledAccount>()
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _save(List<PulledAccount> list) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_k, jsonEncode([for (final a in list) a.toJson()]));
    } catch (_) {}
  }

  /// بيحفظ الحساب، ولو فيه حساب تاني لنفس الهوست بيستبدله في مكانه
  /// (مش بيضيف نسخة تانية فوقه).
  static Future<List<PulledAccount>> put(PulledAccount a) async {
    final list = await load();
    final i = list.indexWhere((x) => x.host == a.host);
    if (i >= 0) {
      list[i] = a;
    } else {
      list.insert(0, a);
    }
    await _save(list);
    return list;
  }

  static Future<List<PulledAccount>> remove(String id) async {
    final list = await load();
    list.removeWhere((x) => x.id == id);
    await _save(list);
    return list;
  }

  /// بيحوّل حساب الموقع لصف محفوظ. الـ link هو اللي التطبيق بيتصل بيه.
  static PulledAccount fromSite(SiteAccount acc, {required String site}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    return PulledAccount(
      id: 'p-${acc.host}-${acc.user}',
      name: '${acc.host} • ${acc.section.isEmpty ? acc.kind : acc.section}',
      host: acc.host,
      port: acc.port,
      user: acc.user,
      pass: acc.pass,
      link: acc.link,
      site: site,
      section: acc.section.isEmpty ? acc.kind : acc.section,
      at: now,
      expires: acc.expiresAt?.millisecondsSinceEpoch,
    );
  }
}

/// شاشة «حساباتي المسحوبة» — قايمة محلية، منفصلة تماماً عن سيرفرات الباك-إند.
class PulledPage extends StatefulWidget {
  const PulledPage({super.key, required this.onConnect, this.onTest});
  final void Function(PulledAccount a) onConnect;
  /// اختبار السيرفر من جوّه التطبيق: بيرجّع نص المراحل. null = مفيش اختبار.
  final Future<String> Function(PulledAccount a)? onTest;

  @override
  State<PulledPage> createState() => _PulledPageState();
}

class _PulledPageState extends State<PulledPage> {
  List<PulledAccount> items = [];
  bool loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final l = await PulledStore.load();
    if (mounted) setState(() { items = l; loading = false; });
  }

  Future<void> _del(PulledAccount a) async {
    final ok = await showCupertinoDialog<bool>(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        title: Text('مسح ${a.host}؟'),
        content: const Text('هيتشال من الجهاز. تقدر تسحبه تاني من الموقع في أي وقت.'),
        actions: [
          CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('امسح')),
        ],
      ),
    );
    if (ok != true) return;
    final l = await PulledStore.remove(a.id);
    if (mounted) setState(() => items = l);
  }

  bool _testing = false;

  Future<void> _test(PulledAccount a) async {
    if (_testing) return;
    setState(() => _testing = true);
    String text;
    try {
      text = await widget.onTest!(a);
    } catch (e) {
      text = 'الاختبار وقع: $e';
    }
    if (!mounted) return;
    setState(() => _testing = false);
    await showCupertinoDialog<void>(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        title: Text('اختبار ${a.host}'),
        content: SingleChildScrollView(child: Text(text, style: const TextStyle(fontSize: 13))),
        actions: [CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d), child: const Text('تمام'))],
      ),
    );
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: const CupertinoNavigationBar(middle: Text('حساباتي المسحوبة')),
        child: SafeArea(
          child: loading
              ? const Center(child: CupertinoActivityIndicator())
              : items.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'مفيش حسابات محفوظة.\nمن شاشة الاتصال: «سحب حساب من الموقع» — بعد ما تسحب، الحساب بيتحفظ هنا.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: CupertinoColors.systemGrey),
                        ),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.all(12),
                      itemCount: items.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (_, i) {
                        final a = items[i];
                        final old = a.expired;
                        return Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: kCard,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: old ? kRedC.withOpacity(.6) : kField.withOpacity(.5)),
                          ),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Row(children: [
                              Expanded(
                                child: Text('${a.host}:${a.port}',
                                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                decoration: BoxDecoration(color: kAccentC.withOpacity(.16), borderRadius: BorderRadius.circular(8)),
                                child: Text(a.site.isEmpty ? 'موقع' : a.site, style: const TextStyle(fontSize: 11)),
                              ),
                            ]),
                            const SizedBox(height: 4),
                            Text(a.ageLine, style: TextStyle(fontSize: 11, color: old ? kRedC : CupertinoColors.systemGrey)),
                            // الحساب ده طلب على 80: بنقولها في الصف نفسه قبل ما يدوس «اتصل»،
                            // بدل ما يكتشفها من رسالة فشل بعد المحاولة.
                            if (a.port == 80 || a.link.contains('mode=payload')) ...[
                              const SizedBox(height: 4),
                              const Text('طلب على بورت 80 — مش هيعدي Cloudflare. محتاج حساب SSL/TLS على 443.',
                                  style: TextStyle(fontSize: 11, color: kRedC)),
                            ],
                            const SizedBox(height: 8),
                            Row(children: [
                              CupertinoButton(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                color: kAccentC.withOpacity(.2),
                                onPressed: () => widget.onConnect(a),
                                child: const Text('اتصل', style: TextStyle(fontSize: 13)),
                              ),
                              const SizedBox(width: 8),
                              CupertinoButton(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                onPressed: widget.onTest == null ? null : () => _test(a),
                                child: const Text('اختبر', style: TextStyle(fontSize: 13)),
                              ),
                              const SizedBox(width: 8),
                              CupertinoButton(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                onPressed: () => _del(a),
                                child: const Text('امسح', style: TextStyle(fontSize: 13, color: kRedC)),
                              ),
                            ]),
                          ]),
                        );
                      },
                    ),
        ),
      );
}

const Color kAccentC = Color(0xFF0A84FF);
const Color kRedC = Color(0xFFFF453A);
