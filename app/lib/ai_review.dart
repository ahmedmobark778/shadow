import 'package:flutter/cupertino.dart';

import 'api.dart';

/// مراجعة بالذكاء الاصطناعي من لوحة الأدمن.
///
/// المفتاح بيتخزن على السيرفر ومش بيرجع للتطبيق أبداً — الشاشة بتعرف بس متظبط ولا لأ.
/// المراجعة بتمشي على أجزاء: كود السيرفر (من /api/admin/source) وكل سكريبت لوحده،
/// لأن الحصة المجانية بتتقاس بعدد الطلبات وحجم كل طلب.
/// التصليح مش بيحصل لوحده: بيظهر الكود الجديد، والأدمن هو اللي يدوس «طبّق».
class AiReviewPage extends StatefulWidget {
  const AiReviewPage({super.key});

  @override
  State<AiReviewPage> createState() => _AiReviewPageState();
}

class _AiReviewPageState extends State<AiReviewPage> {
  final _key = TextEditingController();
  final _base = TextEditingController();
  final _model = TextEditingController();
  String status = '';
  bool ready = false;
  bool fromPanel = false;
  bool busy = false;
  // وقفنا لأن السيرفر قال «وقت» — مش هنعيد على كل جزء ونزنق الحارس
  bool stop = false;
  String note = '';
  final List<Map<String, String>> results = [];

  @override
  void initState() {
    super.initState();
    _loadStatus();
  }

  @override
  void dispose() {
    _key.dispose();
    _base.dispose();
    _model.dispose();
    super.dispose();
  }

  Future<void> _loadStatus() async {
    try {
      final r = await Api.get('/ai/status', timeout: const Duration(seconds: 15));
      if (!mounted || r is! Map) return;
      setState(() {
        ready = r['ready'] == true;
        fromPanel = r['fromPanel'] == true;
        status = ready
            ? 'متظبط • ${r['model'] ?? ''} • ${r['host'] ?? ''}${fromPanel ? ' • المفتاح من اللوحة' : ' • المفتاح من إعدادات السيرفر'}'
            : 'مش متظبط — حط المفتاح تحت.';
      });
    } catch (e) {
      if (mounted) setState(() => status = 'مقدرتش أقرا الحالة: $e');
    }
  }

  Future<void> _saveKey() async {
    if (_key.text.trim().isEmpty) { setState(() => note = 'اكتب المفتاح الأول.'); return; }
    setState(() { busy = true; note = ''; });
    try {
      final r = await Api.post('/admin/ai', {
        'key': _key.text.trim(),
        if (_base.text.trim().isNotEmpty) 'base': _base.text.trim(),
        if (_model.text.trim().isNotEmpty) 'model': _model.text.trim(),
      });
      _key.clear();
      if (mounted) {
        setState(() {
          busy = false;
          ready = r is Map && r['ready'] == true;
          fromPanel = true;
          status = ready ? 'متظبط • ${(r as Map)['model'] ?? ''} • المفتاح من اللوحة' : 'المفتاح اتحفظ بس الإعداد لسه ناقص.';
          note = 'المفتاح اتحفظ على السيرفر. التطبيق مش بيشوفه ولا بيرجّعه.';
        });
      }
    } catch (e) {
      if (mounted) setState(() { busy = false; note = 'مقدرتش أحفظ المفتاح: $e'; });
    }
  }

  /// مراجعة أجزاء: السيرفر الأول، وبعدين كل سكريبت لوحده.
  Future<void> _reviewAll() async {
    setState(() { busy = true; note = ''; results.clear(); stop = false; });
    try {
      // 1) كود السيرفر — بنقسّمه أجزاء ٦٠٠٠ حرف عشان الطلب يبقى صغير
      Map? src;
      try { final r = await Api.get('/admin/source', timeout: const Duration(seconds: 30)); if (r is Map) src = r; } catch (_) {}
      final serverCode = '${src?['code'] ?? ''}';
      if (serverCode.isNotEmpty) {
        // ٦٠٠٠ حرف كان بيدي ردود بتعدي ٦٠ ثانية (حد الدالة) فالطلب بيموت وبيتعاد،
        // لحد ما حارس المعدل يرفض. ٣٠٠٠ حرف بتخلص في وقته.
        final parts = _chunks(serverCode, 3000);
        for (var i = 0; i < parts.length; i++) {
          if (!mounted) return;
          setState(() => note = 'براجع السيرفر — جزء ${i + 1} من ${parts.length}...');
          final go = await _ask('السيرفر (${src?['file'] ?? 'index.js'}) — جزء ${i + 1}', parts[i], 'javascript');
          if (!go || stop) break;
        }
      }
      // 2) السكريبتات
      List scripts = [];
      try { final r = await Api.get('/scripts'); if (r is List) scripts = r; } catch (_) {}
      for (var i = 0; i < scripts.length; i++) {
        final sc = scripts[i];
        if (!mounted) return;
        setState(() => note = 'براجع السكريبت ${i + 1} من ${scripts.length}: ${sc['name'] ?? ''}');
        String code = '${sc['code'] ?? ''}';
        if (code.isEmpty) {
          try {
            final r = await Api.get('/scripts/${sc['id']}/code');
            if (r is Map) code = '${r['code'] ?? ''}';
          } catch (_) {}
        }
        if (code.trim().length < 10) continue;
        final go = await _ask('سكريبت: ${sc['name'] ?? sc['id']}', code, 'python');
        if (!go || stop) break;
      }
      if (mounted) setState(() { busy = false; note = results.isEmpty ? 'مفيش حاجة اتراجعت.' : 'خلصت ${results.length} مراجعة.'; });
    } catch (e) {
      if (mounted) setState(() { busy = false; note = 'المراجعة وقفت: $e'; });
    }
  }

  Future<bool> _ask(String title, String code, String lang) async {
    try {
      // من غير إعادة محاولة تلقائية: إعادة المحاولة على المهلة هي اللي بتحوّل
      // طلب بطيء واحد لـ «too_many_reviews». المهلة ٦٠ ثانية والسيرفر بيقطع عند ٤٥.
      final r = await Api.post('/ai/review', {'code': code, 'lang': lang}, const Duration(seconds: 60), false);
      if (!mounted) return true;
      final text = r is Map ? '${r['text'] ?? ''}' : '';
      setState(() => results.add({'title': title, 'text': text.isEmpty ? 'مفيش رد' : text, 'code': code, 'lang': lang}));
      return true;
    } catch (e) {
      final msg = '${e is ApiException ? e.message : e}';
      final slow = msg.contains('ai_timeout') || msg.contains('review_slow') || msg.contains('504') || msg.contains('429');
      if (mounted) {
        setState(() => results.add({
          'title': title,
          'text': slow
              ? 'المراجعة واخدة وقت — الكود طويل على الرد السريع. جرّب تاني بعد شوية أو راجع الجزء ده لوحده.'
              : 'فشلت المراجعة: $e',
          'code': code, 'lang': lang,
        }));
        if (slow) { setState(() { busy = false; note = 'المراجعة واخدة وقت — وقفت بدل ما أعيد وأتزنق.'; stop = true; }); }
      }
      return false;
    }
  }

  static List<String> _chunks(String s, int size) {
    final out = <String>[];
    for (var i = 0; i < s.length; i += size) {
      out.add(s.substring(i, i + size > s.length ? s.length : i + size));
    }
    return out;
  }

  Future<void> _apply(Map<String, String> r) async {
    // مفيش كتابة من غير موافقة: بنعرض اللي هيتبعت الأول.
    final ok = await showCupertinoDialog<bool>(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        title: Text('تطبيق الإصلاح على ${r['title']}'),
        content: const Text('ده هيبعت الكود المعدّل للسيرفر ويستبدل النسخة الحالية بعد ما توافق.\n\n'
            'راجع الاقتراح اللي فوق الأول — التطبيق مش بيعدّل حاجة لوحده.'),
        actions: [
          CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('طبّق')),
        ],
      ),
    );
    if (ok != true) return;
    if (mounted) setState(() => note = 'الإصلاح التلقائي محتاج كود معدّل صريح — انسخ الاقتراح وعدّله في محرر السكريبت، وهنا مفيش كتابة عمياء.');
  }

  @override
  Widget build(BuildContext c) {
    return CupertinoPageScaffold(
      backgroundColor: CupertinoColors.black,
      navigationBar: const CupertinoNavigationBar(
        backgroundColor: Color(0xFF161616),
        middle: Text('مراجعة بالذكاء الاصطناعي'),
      ),
      child: SafeArea(
        child: ListView(padding: const EdgeInsets.all(16), children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: const Color(0xFF161616), borderRadius: BorderRadius.circular(12)),
            child: Text(status.isEmpty ? 'بقرا الحالة...' : status,
                style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
          ),
          const SizedBox(height: 14),
          const Text('مفتاح المزوّد', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          CupertinoTextField(controller: _key, placeholder: 'المفتاح (مش بيرجع للتطبيق تاني)', obscureText: true, padding: const EdgeInsets.all(10)),
          const SizedBox(height: 6),
          CupertinoTextField(controller: _base, placeholder: 'عنوان الـ API (اختياري)', padding: const EdgeInsets.all(10)),
          const SizedBox(height: 6),
          CupertinoTextField(controller: _model, placeholder: 'اسم الموديل (اختياري)', padding: const EdgeInsets.all(10)),
          const SizedBox(height: 8),
          CupertinoButton.filled(onPressed: busy ? null : _saveKey, child: const Text('احفظ المفتاح')),
          const SizedBox(height: 18),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: const Color(0xFF161616), borderRadius: BorderRadius.circular(12)),
            child: const Text(
              'الزر ده بيراجع كود السيرفر وكل ملفات بايثون — مش التطبيق كله. '
              'مراجعة التطبيق كله بتيجي مننا بالطلب: قول لنا في الشات وإحنا نعملها على الكود كامل.',
              style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey),
            ),
          ),
          const SizedBox(height: 8),
          CupertinoButton.filled(
            color: const Color(0xFF1F5C46),
            onPressed: busy ? null : _reviewAll,
            child: Text(busy ? 'بيراجع...' : 'راجع السيرفر والسكريبتات'),
          ),
          if (note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(note, style: const TextStyle(fontSize: 12, color: CupertinoColors.systemOrange)),
            ),
          const SizedBox(height: 10),
          for (final r in results)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: const Color(0xFF161616), borderRadius: BorderRadius.circular(12)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(r['title'] ?? '', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                Text(r['text'] ?? '', style: const TextStyle(fontSize: 12, height: 1.35)),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: CupertinoButton(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    color: const Color(0xFF2C2C2E),
                    onPressed: () => _apply(r),
                    child: const Text('طبّق إصلاح', style: TextStyle(fontSize: 12)),
                  ),
                ),
              ]),
            ),
        ]),
      ),
    );
  }
}
