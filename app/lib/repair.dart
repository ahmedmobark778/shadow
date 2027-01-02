import 'package:flutter/cupertino.dart' hide Text;
import 'main.dart' show kGreen, kRed, kAccent, toast, card;
import 'l10n.dart';

/// الإصلاح الذاتي: فحص على مراحل لكل سيرفر محفوظ، وبعدين اختيار أسرع واحد شغال.
///
/// المحرك الأصلي (android_native/Diagnose.kt) بيعمل المراحل بنفسه: DNS ← TCP ←
/// TLS أو الـ Payload ← تسجيل الدخول SSH، وبيرجّع زمن كل مرحلة بالمللي واسم أول
/// مرحلة فشلت. الصفحة دي بتنده عليه سيرفر ورا سيرفر، وبتختار الأسرع اللي وصل
/// لتسجيل الدخول. كل حاجة على الجهاز: مفيش طلب للسيرفر الخلفي، ولا صلاحية زيادة.
///
/// اللي بيتعمله في التطبيق (main.dart) بيتلخّص في [RepairHost] عشان الصفحة دي
/// تفضل واجهة بس، ومفيش نسخة تانية من منطق الاتصال تفرق عنه مع الوقت.

/// نتيجة فحص سيرفر واحد.
class RepairTry {
  final Map cfg;
  final bool ok;
  final int ms;
  final String stagesLine;
  final String line;
  final String failedAt;
  const RepairTry({
    required this.cfg,
    required this.ok,
    required this.ms,
    this.stagesLine = '',
    this.line = '',
    this.failedAt = '',
  });

  String get name => '${cfg['name'] ?? cfg['address'] ?? ''}';
  String get address => '${cfg['address'] ?? ''}';
}

/// نتيجة الفحص كله.
class RepairPick {
  final bool none;
  final String note;
  final RepairTry? best;
  final List<RepairTry> tries;
  const RepairPick({required this.none, required this.note, required this.best, required this.tries});
}

/// اللي التطبيق بيوفّره للفحص. التنفيذ في main.dart.
abstract class RepairHost {
  /// السيرفرات المحفوظة اللي ينفع تتفخص، مرتبة بالأكثر استقراراً الأول.
  Future<List<Map>> candidates();

  /// في اتصال شغال دلوقتي؟
  bool get connected;

  /// id السيرفر المختار حالياً.
  Object? get activeId;

  /// فحص سيرفر واحد. [onStep] بتحدّث السطر اللي المستخدم شايفه.
  Future<RepairTry> probe(Map cfg, void Function(String) onStep);

  /// تفعيل سيرفر كاختيار للاتصال الجاي (واختياره محفوظ).
  Future<void> apply(Map cfg);

  /// إعادة الاتصال على السيرفر المختار.
  Future<void> reconnect();
}

class RepairPage extends StatefulWidget {
  final RepairHost host;
  const RepairPage({super.key, required this.host});
  @override
  State<RepairPage> createState() => _RepairPageState();
}

class _RepairPageState extends State<RepairPage> {
  static const int maxServers = 8;
  bool running = false;
  String step = '';
  RepairPick? pick;
  List<RepairTry> tries = const [];
  String applied = '';
  // الرسالة الخضرا مسموحة بس لما الفحص يبقى عمل حاجة فعلاً واتأكدنا منها
  bool appliedGood = false;

  Future<void> run() async {
    if (running) return;
    setState(() {
      running = true;
      step = 'بيبدأ الفحص...';
      pick = null;
      tries = const [];
      applied = '';
      appliedGood = false;
    });
    List<Map> list;
    try {
      list = await widget.host.candidates();
    } catch (_) {
      list = const [];
    }
    if (!mounted) return;
    if (list.isEmpty) {
      setState(() {
        running = false;
        step = '';
        pick = const RepairPick(
            none: true, note: 'مفيش سيرفرات محفوظة تفحصها. افتح النت مرة عشان تتحمّل، أو ضيف سيرفر بنفسك.', best: null, tries: []);
      });
      return;
    }
    final limit = list.length > maxServers ? maxServers : list.length;
    final out = <RepairTry>[];
    for (var i = 0; i < limit; i++) {
      final c = list[i];
      final nm = '${c['name'] ?? c['address'] ?? ''}';
      if (mounted) setState(() => step = 'بيفحص $nm (${i + 1}/$limit)');
      RepairTry t;
      try {
        t = await widget.host.probe(c, (s) {
          if (mounted) setState(() => step = s);
        });
      } catch (e) {
        t = RepairTry(cfg: c, ok: false, ms: 0, line: 'الفحص وقع: $e');
      }
      out.add(t);
      if (mounted) setState(() => tries = List<RepairTry>.unmodifiable(out));
    }
    RepairTry? best;
    for (final t in out) {
      if (t.ok && (best == null || t.ms < best.ms)) best = t;
    }
    final p = RepairPick(
      none: best == null,
      best: best,
      tries: List<RepairTry>.unmodifiable(out),
      note: best == null
          ? 'مفيش سيرفر وصل لتسجيل الدخول. ${out.first.line.isEmpty ? 'بص على نتيجة الفحص تحت.' : 'أول فشل: ${out.first.line}'}'
          : '',
    );
    if (!mounted) return;
    setState(() {
      running = false;
      step = '';
      pick = p;
    });
    if (best == null) return;
    // Dart مش بيعمل promotion لمتغير متغيّر جوه closure — نثبّته في متغير نهائي
    final RepairTry bestTry = best;

    final active = widget.host.activeId;
    if (active != null && '$active' == '${bestTry.cfg['id']}') {
      if (mounted) {
        setState(() {
          appliedGood = false;
          applied = widget.host.connected
              ? 'الفحص ملقاش أسرع من اللي شغال: «${bestTry.name}» هو الأسرع فعلاً (${bestTry.ms} ms) وفيه اتصال قايم. مفيش حاجة محتاجة تتغيّر.'
              : 'الفحص ملقاش أسرع من المختار: «${bestTry.name}» هو الأسرع (${bestTry.ms} ms)، وهو مختار بالفعل. بس إنت مش متصل دلوقتي — الفحص مش بيعمل اتصال بنفسه. اضغط Connect في الشاشة الرئيسية.';
        });
      }
      return;
    }

    final wasConnected = widget.host.connected;
    if (wasConnected) {
      final go = await showCupertinoDialog<bool>(
        context: context,
        builder: (d) => CupertinoAlertDialog(
          title: const Text('في اتصال شغال'),
          content: Text('الأسرع الشغال هو «${bestTry.name}» (${bestTry.ms} ms). أقطع الاتصال الحالي وأبدّل عليه؟'),
          actions: [
            CupertinoDialogAction(
                onPressed: () => Navigator.pop(d, false), child: const Text('سيب الاتصال الحالي')),
            CupertinoDialogAction(
                isDefaultAction: true,
                onPressed: () => Navigator.pop(d, true),
                child: const Text('بدّل وأعد الاتصال')),
          ],
        ),
      );
      if (go != true) {
        if (mounted) setState(() => applied = 'سايب كل حاجة زي ما هي. مفيش حاجة اتغيّرت.');
        return;
      }
    }

    await widget.host.apply(bestTry.cfg);
    if (wasConnected) {
      if (mounted) {
        setState(() {
          appliedGood = false;
          applied = 'اتبدّل على «${bestTry.name}» وبيعد الاتصال دلوقتي...';
        });
      }
      var okNow = false;
      try {
        await widget.host.reconnect();
        okNow = widget.host.connected;
      } catch (_) {
        okNow = false;
      }
      if (!mounted) return;
      setState(() {
        appliedGood = okNow;
        applied = okNow
            ? 'اتبدّل على «${bestTry.name}» والاتصال قام فعلاً.'
            : 'اتبدّل على «${bestTry.name}»، بس الاتصال لسه مش قايم. ده مش إصلاح: اضغط Connect في الشاشة الرئيسية، ولو فشل برضه جرّب سيرفر تاني من الإعدادات.';
      });
      return;
    }
    if (mounted) {
      setState(() {
        appliedGood = false;
        applied = 'اتفعّل «${bestTry.name}» كسيرفر الاتصال الجاي. الفحص مش بيعمل اتصال بنفسه — اضغط Connect عشان تجرّبه.';
      });
    }
  }

  Widget _row(RepairTry t) => Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(12)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(t.ok ? CupertinoIcons.checkmark_circle_fill : CupertinoIcons.xmark_circle_fill,
                color: t.ok ? kGreen : kRed, size: 18),
            const SizedBox(width: 8),
            Expanded(
                child: Text(t.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
            if (t.address.isNotEmpty && t.address != t.name)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 8),
                child: Directionality(
                    textDirection: TextDirection.ltr,
                    child: Text(t.address,
                        style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey))),
              ),
          ]),
          if (t.stagesLine.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: Text(t.stagesLine, style: const TextStyle(fontSize: 12)),
              ),
            ),
          if (t.ok)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('وصل لتسجيل الدخول في ${t.ms} ms',
                  style: const TextStyle(fontSize: 12, color: kGreen)),
            ),
          if (!t.ok && t.line.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(t.line, style: const TextStyle(fontSize: 12, color: kRed)),
            ),
        ]),
      );

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: const CupertinoNavigationBar(middle: Text('الإصلاح الذاتي')),
        child: SafeArea(
          child: ListView(padding: const EdgeInsets.all(14), children: [
            card(const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('بيفحص كل سيرفر محفوظ على مراحل، وبيقف عند أول واحدة تفشل:',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              SizedBox(height: 8),
              Text('DNS ← الاتصال بالسيرفر ← TLS أو الـ Payload ← تسجيل الدخول SSH',
                  style: TextStyle(fontSize: 13)),
              SizedBox(height: 8),
              Text('وبعدين بيختار أسرع واحد شغال ويفعّله للاتصال الجاي.',
                  style: TextStyle(fontSize: 13)),
              SizedBox(height: 8),
              Text(
                  'مفيش زيادة سرعة إلا من سيرفر أو وضع أسرع فعلاً: الفحص بيقيس وقت الوصول لتسجيل الدخول ومش بيلمس أي إعداد سرعة. '
                  'وDNS جوه النفق مش ممكن يتقاس قبل الاتصال (محتاج جلسة SSH شغالة)، فاللي بيتقاس هنا DNS بمحلّل النظام.',
                  style: TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
            ])),
            const SizedBox(height: 14),
            CupertinoButton.filled(
              padding: const EdgeInsets.symmetric(vertical: 14),
              onPressed: running ? null : run,
              child: Text(running ? 'بيفحص...' : 'أصلح دلوقتي'),
            ),
            if (running) ...[
              const SizedBox(height: 12),
              const Center(child: CupertinoActivityIndicator()),
              const SizedBox(height: 8),
              Center(
                  child: Text(step,
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 13, color: CupertinoColors.systemGrey))),
            ],
            if (applied.isNotEmpty) ...[
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                    color: (appliedGood ? kGreen : kAccent).withOpacity(0.15),
                    borderRadius: BorderRadius.circular(12)),
                child: Text(applied, style: const TextStyle(fontSize: 13)),
              ),
            ],
            if (pick != null && pick!.none && pick!.note.isNotEmpty) ...[
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                    color: kRed.withOpacity(0.15), borderRadius: BorderRadius.circular(12)),
                child: Text(pick!.note, style: const TextStyle(fontSize: 13)),
              ),
            ],
            if (tries.isNotEmpty) ...[
              const SizedBox(height: 18),
              const Text('نتيجة الفحص', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              for (final t in tries) _row(t),
            ],
          ]),
        ),
      );
}
