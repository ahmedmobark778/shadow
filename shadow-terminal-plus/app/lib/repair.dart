import 'package:flutter/cupertino.dart' hide Text;
import 'package:flutter/services.dart';
import 'api.dart';
import 'l10n.dart';
import 'main.dart' show kGreen, kRed, toast, card;
import 'servers.dart';

/// الإصلاح الذاتي: فحص على مراحل لكل سيرفر محفوظ، وبعدين اختيار أسرع واحد شغال.
/// كل حاجة على الجهاز: مفيش أي طلب للسيرفر الخلفي، ولا صلاحية زيادة، ولا خدمة في الخلفية.
class RepairPage extends StatefulWidget {
  const RepairPage({super.key});
  @override
  State<RepairPage> createState() => _RepairPageState();
}

class _RepairPageState extends State<RepairPage> {
  static const ch = MethodChannel('shadow/vpn');
  bool running = false;
  String step = '';
  AutoPick? pick;
  List<AutoPick> tries = const [];
  String applied = '';

  Future<bool> _isConnected() async {
    try {
      final r = await ch.invokeMethod('status');
      return r is Map && r['running'] == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> run() async {
    if (running) return;
    setState(() {
      running = true;
      step = 'بيبدأ الفحص...';
      pick = null;
      tries = const [];
      applied = '';
    });
    // بنقرا ملف السيرفرات الأول، فلو عدّله بإيده الفحص بياخد آخر نسخة
    await Servers.refresh();
    final p = await Servers.autoSelect(onStep: (s) {
      if (mounted) setState(() => step = s);
    });
    if (!mounted) return;
    setState(() {
      running = false;
      step = '';
      pick = p;
      tries = p.tries;
    });
    if (p.none || p.server == null) return;

    final cur = Servers.active;
    final same = cur != null && cur.id == p.server!.id && cur.mode == p.mode;
    if (same) {
      await Servers.setActive(p.server!.id);
      if (mounted) setState(() => applied = 'السيرفر اللي شغال دلوقتي هو نفسه الأسرع، ومختار بالفعل.');
      return;
    }
    if (await _isConnected()) {
      if (!mounted) return;
      final go = await showCupertinoDialog<bool>(
        context: context,
        builder: (d) => CupertinoAlertDialog(
          title: const Text('في اتصال شغال'),
          content: Text('الأسرع الشغال هو «${p.server!.name}» (${p.mode}). أقطع الاتصال الحالي وأبدّل عليه؟'),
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
      await Servers.applyPick(p);
      if (mounted) setState(() => applied = 'اتبدّل على «${p.server!.name}» (${p.mode}) وبيعد الاتصال دلوقتي.');
      await _reconnect();
      return;
    }
    await Servers.applyPick(p);
    if (mounted) setState(() => applied = 'اتفعّل «${p.server!.name}» (${p.mode}) كسيرفر الاتصال الجاي.');
  }

  // إعادة الاتصال بعد التبديل. نفس الإعدادات اللي صفحة الاتصال بتستخدمها.
  Future<void> _reconnect() async {
    final s = Servers.active;
    if (s == null) return;
    try {
      await ch.invokeMethod('disconnect');
    } catch (_) {}
    try {
      await ch.invokeMethod('connect', {
        'link': s.link(),
        'dns': await Api.prefGet('dns'),
        'dnsmode': await Api.prefGet('dnsmode') ?? 'tcp',
        'mtu': int.tryParse(await Api.prefGet('mtu') ?? '') ?? 1400,
        'reconnect': (await Api.prefGet('reconnect')) != '0',
        'compress': (await Api.prefGet('compress')) != '0',
        'tdns': (await Api.prefGet('tdns')) != '0',
        'force': true,
      });
    } catch (e) {
      if (mounted) toast(context, 'التبديل تم، بس إعادة الاتصال فشلت. اضغط Connect في الشاشة الرئيسية.');
    }
  }

  Widget _row(AutoPick t) => Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(12)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(t.ok ? CupertinoIcons.checkmark_circle_fill : CupertinoIcons.xmark_circle_fill,
                color: t.ok ? kGreen : kRed, size: 18),
            const SizedBox(width: 8),
            Expanded(
                child: Text('${t.server?.name ?? ''}',
                    maxLines: 1, overflow: TextOverflow.ellipsis)),
            Directionality(
                textDirection: TextDirection.ltr,
                child: Text(t.mode,
                    style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey))),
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
              Text('DNS ← الاتصال بالسيرفر ← TLS أو الـ Payload ← الحالة المتوقعة ← تسجيل الدخول SSH',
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
                    color: kGreen.withOpacity(0.15), borderRadius: BorderRadius.circular(12)),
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
