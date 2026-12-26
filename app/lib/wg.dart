import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';

/// لون WireGuard (أحمر) عشان يبان إنه وضع تاني مش SSH.
const Color kWgAccent = Color(0xFFB02A2A);
const Color kWgCard = Color(0xFF161616);
const Color kRedSoft = Color(0xFF3A1515);

/// ملف WireGuard محفوظ على الجهاز.
///
/// الملف نص عادي بنفس صيغة wg-quick:
///   [Interface]  PrivateKey / Address / DNS / MTU
///   [Peer]       PublicKey / Endpoint / AllowedIPs / PersistentKeepalive
/// النفق نفسه بيشتغل بمكتبة WireGuard الرسمية للأندرويد (wireguard-go) جوه التطبيق.
class WgProfile {
  final String id;
  final String name;
  final String conf;

  /// بروفايل جوه التطبيق نفسه (مش ملف المستخدم): بيظهر دايماً ومش بيتشال.
  final bool builtin;

  const WgProfile({required this.id, required this.name, required this.conf, this.builtin = false});

  /// السيرفر اللي بنتصل بيه (Endpoint). فاضي لو الملف مش مكتمل.
  String get endpoint => _field('Endpoint');

  /// عنوان الجهاز جوه النفق (Address).
  String get address => _field('Address');

  String get dns => _field('DNS');

  /// الملف بعد التطبيع: BOM في أول الملف أو سطور ويندوز (CRLF) كانت بتخلّي الحقول
  /// تبان "ناقصة" وهي موجودة، والملف يترفض وهو سليم.
  String get _clean => conf.replaceAll('\r\n', '\n').replaceAll('\r', '\n').replaceAll('\uFEFF', '').trim();

  /// اسم القسم موجود؟ من غير حساسية لحالة الحروف ولا لمسافات جوه الأقواس.
  bool _hasSection(String name) {
    final want = name.toLowerCase();
    for (final l in _clean.split('\n')) {
      final t = l.trim();
      if (t.length > 2 && t.startsWith('[') && t.endsWith(']') &&
          t.substring(1, t.length - 1).trim().toLowerCase() == want) return true;
    }
    return false;
  }

  String _field(String key) {
    // ملاحظة: Dart مش بيفهم (?im) جوه النمط — لازم Flags كباراميترز.
    // قبل كده السطر ده كان بيرمي FormatException وقت بناء صفحة WireGuard،
    // فالنسخة الريليز كانت بتعرض مستطيل رمادي فاضي بدل الصفحة.
    final m = RegExp('^\\s*' + RegExp.escape(key) + '\\s*=\\s*(.+?)\\s*\$', multiLine: true, caseSensitive: false)
        .firstMatch(_clean);
    if (m == null) return '';
    final v = m.group(1)!.trim();
    // AllowedIPs و Address ممكن يكونوا قايمة مفصولة بفواصل — بنعرض أول عنصر
    return v.split(',').first.trim();
  }

  /// سبب رفض الملف، أو فاضي لو الملف صالح للاتصال.
  ///
  /// بنرفض بدري وبرسالة مفهومة بدل ما المكتبة ترجع خطأ إنجليزي غامض.
  String get problem {
    if (!_hasSection('Interface')) return 'الملف مش فيه [Interface] — ده مش ملف WireGuard.';
    if (!_hasSection('Peer')) return 'الملف مش فيه [Peer] — ناقص بيانات السيرفر.';
    if (_field('PrivateKey').isEmpty) return 'ناقص PrivateKey جوه [Interface].';
    if (_field('PublicKey').isEmpty) return 'ناقص PublicKey بتاع السيرفر جوه [Peer].';
    if (endpoint.isEmpty) return 'ناقص Endpoint (عنوان السيرفر:البورت) جوه [Peer].';
    if (!endpoint.contains(':')) return 'الـ Endpoint مكتوب غلط — لازم يكون host:port زي 1.2.3.4:51820.';
    if (address.isEmpty) return 'ناقص Address جوه [Interface] (عنوان الجهاز جوه النفق، زي 10.0.0.2/32).';
    return '';
  }

  bool get ok => problem.isEmpty;

  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'conf': conf};

  static WgProfile? fromJson(dynamic j) {
    if (j is! Map) return null;
    final conf = '${j['conf'] ?? ''}';
    if (conf.trim().isEmpty) return null;
    return WgProfile(
      id: '${j['id'] ?? 'wg:${conf.hashCode}'}',
      name: '${j['name'] ?? 'WireGuard'}',
      conf: conf,
    );
  }
}

/// تخزين ملفات WireGuard على الجهاز (مفيش سيرفر في النص — الملف بيفضل على الموبايل).
class WgStore {
  static const _key = 'wg_profiles';

  /// البروفايلات الجاهزة اللي بتتحمّل من ملفات جوه التطبيق (assets/wg/).
  /// مش من عند المستخدم: بيشوفها من أول تشغيل وجاهزة للاتصال.
  static const _builtinSpecs = <List<String>>[
    ['builtin:warp', 'Shadow WARP — غير متحقق', 'assets/wg/warp.conf'],
    ['builtin:warp-alt', 'Shadow WARP — بورت بديل', 'assets/wg/warp-alt.conf'],
  ];

  /// الجاهزة اللي ملفاتها موجودة فعلاً في البناء (اللي مش موجود بيتخطى من غير فشل).
  static Future<List<WgProfile>> builtins() async {
    final out = <WgProfile>[];
    for (final spec in _builtinSpecs) {
      try {
        final conf = (await rootBundle.loadString(spec[2])).trim();
        if (conf.isEmpty) continue;
        out.add(WgProfile(id: spec[0], name: spec[1], conf: conf, builtin: true));
      } catch (_) {
        // الملف مش موجود في البناء ده — مفيش بروفايل جاهز، ومفيش فشل
      }
    }
    return out;
  }

  /// كل البروفايلات: الجاهزة الأول، وبعدها ملفات المستخدم.
  static Future<List<WgProfile>> all() async {
    final b = await builtins();
    final u = await load();
    return [...b, ...u];
  }

  static Future<List<WgProfile>> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_key);
      if (raw == null || raw.isEmpty) return [];
      final l = jsonDecode(raw);
      if (l is! List) return [];
      return l.map(WgProfile.fromJson).whereType<WgProfile>().toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> save(List<WgProfile> list) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_key, jsonEncode(list.map((e) => e.toJson()).toList()));
  }

  static Future<void> add(WgProfile x) async {
    final l = await load();
    l.removeWhere((e) => e.id == x.id);
    l.insert(0, x);
    await save(l);
  }

  static Future<bool> remove(String id) async {
    // البروفايل الجاهز مش بيتشال: هو اللي بيخلي وضع WireGuard شغال من أول تشغيل
    if (id.startsWith('builtin:')) return false;
    final l = await load();
    l.removeWhere((e) => e.id == id);
    await save(l);
    return true;
  }
}

/// صفحة إدارة ملفات WireGuard: إضافة (لصق أو ملف .conf)، اختيار، حذف.
class WgPage extends StatefulWidget {
  const WgPage({super.key});

  @override
  State<WgPage> createState() => _WgPageState();
}

class _WgPageState extends State<WgPage> {
  List<WgProfile> list = [];
  bool busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    // الجاهزة الأول وبعدها ملفات المستخدم — عشان تبقى ظاهرة من أول تشغيل
    final l = await WgStore.all();
    if (mounted) setState(() => list = l);
  }

  Future<void> _msg(String m) async {
    await showCupertinoDialog(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        content: Text(m),
        actions: [CupertinoDialogAction(onPressed: () => Navigator.pop(d), child: const Text('حسناً'))],
      ),
    );
  }

  /// الإضافة من زر + فوق: قايمة صغيرة تختار بين ملف ولصق.
  Future<void> _add() async {
    final pick = await showCupertinoModalPopup<String>(
      context: context,
      builder: (d) => CupertinoActionSheet(
        title: const Text('إضافة ملف WireGuard'),
        message: const Text('هات الإعداد من مزوّدك: ملف .conf، أو نص بيبدأ بـ [Interface]'),
        actions: [
          CupertinoActionSheetAction(onPressed: () => Navigator.pop(d, 'file'), child: const Text('اختار ملف .conf')),
          CupertinoActionSheetAction(onPressed: () => Navigator.pop(d, 'paste'), child: const Text('ألصق الإعداد')),
        ],
        cancelButton: CupertinoActionSheetAction(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
      ),
    );
    if (pick == 'file') return _addFromFile();
    if (pick == 'paste') return _addFromPaste();
  }

  /// اختيار ملف من الجهاز. مفيش فلتر امتدادات: أندرويد بيفلتر بالـ MIME،
  /// وملف .conf مالهوش MIME، فالفلتر كان بيخلي القايمة فاضية وميقدرش يختار.
  Future<void> _addFromFile() async {
    XFile? f;
    try {
      f = await openFile();
    } catch (e) {
      if (mounted) await _msg('منتقي الملفات مش راضي يفتح: $e\nجرّب «ألصق الإعداد» بدل كده.');
      return;
    }
    if (f == null) {
      if (mounted) await _msg('مفيش ملف اتختار. لو المنتقي فتح وقفل على طول، استخدم «ألصق الإعداد».');
      return;
    }
    String conf = '';
    try {
      conf = await f.readAsString();
    } catch (e) {
      if (mounted) await _msg('مقدرتش أقرا الملف (${f.name}): $e');
      return;
    }
    if (conf.trim().isEmpty) {
      if (mounted) await _msg('الملف اللي اتختار فاضي (${f.name}). جرّب ملف تاني أو الصق الإعداد.');
      return;
    }
    await _saveConf(conf);
  }

  /// اللصق: بيشتغل دايماً، حتى لو منتقي الملفات مش راضي يفتح.
  Future<void> _addFromPaste() async {
    final ctrl = TextEditingController();
    final ok = await showCupertinoDialog<bool>(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        title: const Text('ألصق إعداد WireGuard'),
        content: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: CupertinoTextField(
            controller: ctrl,
            placeholder: '[Interface]\nPrivateKey = ...\nAddress = 10.0.0.2/32\n\n[Peer]\nPublicKey = ...\nEndpoint = 1.2.3.4:51820\nAllowedIPs = 0.0.0.0/0',
            maxLines: 8,
            minLines: 5,
            style: const TextStyle(fontSize: 12),
            textDirection: TextDirection.ltr,
          ),
        ),
        actions: [
          CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          CupertinoDialogAction(onPressed: () => Navigator.pop(d, true), child: const Text('كمّل')),
        ],
      ),
    );
    final conf = ctrl.text;
    ctrl.dispose();
    if (ok != true) return;
    if (conf.trim().isEmpty) {
      if (mounted) await _msg('مفيش نص ملزوق.');
      return;
    }
    await _saveConf(conf);
  }

  /// تحقق وحفظ: أي ملف غلط بيقول ناقص إيه بالعربي بدل ما يختفي من غير كلام.
  Future<void> _saveConf(String raw) async {
    final conf = raw.trim();
    final probe = WgProfile(id: 'wg:${DateTime.now().millisecondsSinceEpoch}', name: 'WireGuard', conf: conf);
    if (!probe.ok) {
      if (mounted) await _msg(probe.problem);
      return;
    }
    final nameCtrl = TextEditingController(text: probe.endpoint);
    final save = await showCupertinoDialog<bool>(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        title: const Text('اسم الملف'),
        content: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: CupertinoTextField(controller: nameCtrl, placeholder: 'اسم يبان في القايمة', style: const TextStyle(fontSize: 13)),
        ),
        actions: [
          CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          CupertinoDialogAction(onPressed: () => Navigator.pop(d, true), child: const Text('حفظ')),
        ],
      ),
    );
    final nm = nameCtrl.text.trim();
    nameCtrl.dispose();
    if (save != true) return;
    await WgStore.add(WgProfile(id: probe.id, name: nm.isEmpty ? probe.endpoint : nm, conf: conf));
    await _load();
  }

  Future<void> _del(WgProfile p) async {
    if (p.builtin) {
      await _msg('البروفايل الجاهز مش بيتشال — ده اللي بيخلي وضع WireGuard يشتغل من أول مرة. تقدر تضيف بروفايلات تانية جنبه.');
      return;
    }
    final ok = await showCupertinoDialog<bool>(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        title: Text('حذف ${p.name}؟'),
        content: const Text('الملف هيتشال من الجهاز. تقدر تضيفه تاني في أي وقت.'),
        actions: [
          CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('حذف')),
        ],
      ),
    );
    if (ok != true) return;
    await WgStore.remove(p.id);
    await _load();
  }

  @override
  Widget build(BuildContext c) {
    final builtins = list.where((p) => p.builtin).toList();
    final mine = list.where((p) => !p.builtin).toList();
    return CupertinoPageScaffold(
      backgroundColor: CupertinoColors.black,
      navigationBar: CupertinoNavigationBar(
        backgroundColor: kWgCard,
        middle: const Text('WireGuard'),
        trailing: CupertinoButton(padding: EdgeInsets.zero, onPressed: _add, child: const Icon(CupertinoIcons.add)),
      ),
      child: SafeArea(
        child: ListView(children: [
          Container(
            margin: const EdgeInsets.fromLTRB(16, 14, 16, 8),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: kWgCard, borderRadius: BorderRadius.circular(14)),
            child: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('وضع WireGuard', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
              SizedBox(height: 6),
              Text(
                'أسرع وضع في التطبيق وأقل لاج — مش مبني على SSH خالص، فمش بيتأثر ببطء TCP. '
                'محتاج ملف إعداد من مزوّد WireGuard (بيبقى فيه PrivateKey و Endpoint). '
                'ملفات SSH بتاعتك بتفضل زي ما هي؛ ده وضع رابع جنبها.',
                style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey),
              ),
            ]),
          ),
          // زرارين واضحين بدل ما الإضافة تكون مخبّاة في + فوق
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: Row(children: [
              Expanded(
                child: CupertinoButton(
                  color: kWgAccent,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  onPressed: _addFromFile,
                  child: const Text('إضافة ملف .conf', style: TextStyle(fontSize: 13, color: CupertinoColors.white)),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: CupertinoButton(
                  color: kWgCard,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  onPressed: _addFromPaste,
                  child: const Text('ألصق الإعداد', style: TextStyle(fontSize: 13)),
                ),
              ),
            ]),
          ),
          if (builtins.isEmpty)
            Container(
              margin: const EdgeInsets.fromLTRB(16, 6, 16, 0),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(color: kRedSoft, borderRadius: BorderRadius.circular(14)),
              child: const Text(
                'البروفايل الجاهز مش موجود في النسخة دي — ملف الإعداد مش متضمّن في البناء. '
                'ضيف ملف .conf بنفسك من + فوق، أو الصق الإعداد.',
                style: TextStyle(fontSize: 12),
              ),
            )
          else ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 10, 20, 4),
              child: Text('جاهز من التطبيق — دوس عليه ووصّل', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: CupertinoColors.systemGrey)),
            ),
            for (final p in builtins)
              GestureDetector(
                onTap: () => Navigator.pop(context, p),
                child: Container(
                  margin: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                  decoration: BoxDecoration(color: kWgCard, borderRadius: BorderRadius.circular(14), border: Border.all(color: kWgAccent.withOpacity(.5))),
                  child: Row(children: [
                    const Icon(CupertinoIcons.checkmark_shield_fill, color: kWgAccent, size: 22),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(p.name, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
                        const SizedBox(height: 2),
                        Text(p.endpoint, textDirection: TextDirection.ltr, style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
                      ]),
                    ),
                    const Text('توصيل', style: TextStyle(fontSize: 12, color: kWgAccent, fontWeight: FontWeight.w600)),
                  ]),
                ),
              ),
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 14, 20, 2),
              child: Text('ملفاتك', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: CupertinoColors.systemGrey)),
            ),
            if (mine.isEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 4, 20, 0),
                child: Text('مفيش ملفات من عندك — اضغط + فوق لو عندك إعداد تاني.', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
              ),
          ],
          for (final p in mine)
            GestureDetector(
              onTap: () => Navigator.pop(context, p),
              child: Container(
                margin: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
                decoration: BoxDecoration(color: kWgCard, borderRadius: BorderRadius.circular(14)),
                child: Row(children: [
                  const Icon(CupertinoIcons.shield_lefthalf_fill, color: kWgAccent, size: 22),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(p.name, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                      const SizedBox(height: 2),
                      Text(p.endpoint.isEmpty ? 'ملف ناقص' : p.endpoint,
                          textDirection: TextDirection.ltr, style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
                      if (!p.ok)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(p.problem, style: const TextStyle(fontSize: 11, color: CupertinoColors.systemOrange)),
                        ),
                    ]),
                  ),
                  if (p.builtin)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 12),
                      child: Icon(CupertinoIcons.lock_fill, color: CupertinoColors.systemGrey, size: 16),
                    )
                  else
                    CupertinoButton(
                      padding: EdgeInsets.zero,
                      onPressed: () => _del(p),
                      child: const Icon(CupertinoIcons.trash, color: CupertinoColors.systemGrey, size: 20),
                    ),
                ]),
              ),
            ),
          const SizedBox(height: 30),
        ]),
      ),
    );
  }
}
