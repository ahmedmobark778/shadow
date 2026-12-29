import 'package:flutter/cupertino.dart' hide Text;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import 'l10n.dart';
import 'servers.dart';

const Color _accent = Color(0xFF0A84FF);
const Color _red = Color(0xFFFF453A);
Color get _field =>
    Settings.isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA);

Future<void> _msg(BuildContext c, String m) => showCupertinoDialog(
      context: c,
      builder: (d) => CupertinoAlertDialog(
        content: Text(m.replaceFirst('Exception: ', '')),
        actions: [
          CupertinoDialogAction(
            child: const Text('حسناً'),
            onPressed: () => Navigator.pop(d),
          ),
        ],
      ),
    );

/// شاشة السيرفرات: القايمة المحفوظة على الجهاز، السيرفر الشغّال، والإضافة/التعديل/الحذف.
class ServersPage extends StatefulWidget {
  const ServersPage({super.key});
  @override
  State<ServersPage> createState() => _ServersPageState();
}

class _ServersPageState extends State<ServersPage> {
  final quick = TextEditingController();

  @override
  void initState() {
    super.initState();
    Servers.overrideFile();
    Servers.refresh();
  }

  @override
  void dispose() {
    quick.dispose();
    super.dispose();
  }

  // الخانة الواحدة: host:port@user:pass أو لينك ssh://
  Future<void> _applyQuick() async {
    final t = quick.text;
    if (t.trim().isEmpty)
      return _msg(context, 'الزق السيرفر في الخانة الأول: host:port@user:pass');
    final q = Servers.parseQuick(t);
    if (q.server == null) return _msg(context, q.error ?? 'الشكل مش مفهوم.');
    final m = await Servers.applyQuick(t);
    quick.clear();
    if (mounted) _msg(context, m);
  }

  Future<void> _edit([SavedServer? s]) async {
    await Navigator.of(context)
        .push(CupertinoPageRoute(builder: (_) => ServerEditPage(s: s)));
  }

  // مربع نص واحد للصق (لينك أو JSON)
  Future<String?> _ask(String title, String hint) async {
    final ctl = TextEditingController();
    final r = await showCupertinoDialog<String>(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        title: Text(title),
        content: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: CupertinoTextField(
              controller: ctl,
              maxLines: 5,
              placeholder: hint,
              padding: const EdgeInsets.all(10),
            ),
          ),
        ),
        actions: [
          CupertinoDialogAction(
            child: const Text('إلغاء'),
            onPressed: () => Navigator.pop(d),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            child: const Text('تم'),
            onPressed: () => Navigator.pop(d, ctl.text),
          ),
        ],
      ),
    );
    return r;
  }

  Future<void> _importLink() async {
    final t = await _ask(
      'استيراد لينك SSH',
      'ssh://user:pass@host:443?mode=ssl&sni=...',
    );
    if (t == null || t.trim().isEmpty) return;
    final m = await Servers.importLink(t);
    if (mounted) _msg(context, m);
  }

  Future<void> _importJson() async {
    final t = await _ask(
      'استيراد قايمة JSON',
      '{"servers": [{"name": "...", "host": "...", "port": 443, "mode": "ssl"}]}',
    );
    if (t == null || t.trim().isEmpty) return;
    final m = await Servers.importJson(t);
    if (mounted) _msg(context, m);
  }

  Future<void> _exportJson() async {
    final j = Servers.exportJson();
    await Clipboard.setData(ClipboardData(text: j));
    if (mounted)
      _msg(
        context,
        'اتنسخت القايمة (${Servers.items.length} سيرفر). الباسوردات مش بتتصدّر.',
      );
  }

  Future<void> _del(SavedServer s) async {
    final ok = await showCupertinoDialog<bool>(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        title: Text('حذف «${s.name}»؟'),
        content: const Text('السيرفر هيتشال من القايمة على الجهاز.'),
        actions: [
          CupertinoDialogAction(
            child: const Text('إلغاء'),
            onPressed: () => Navigator.pop(d, false),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            child: const Text('حذف'),
            onPressed: () => Navigator.pop(d, true),
          ),
        ],
      ),
    );
    if (ok == true) await Servers.remove(s.id);
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: const Text('السيرفرات'),
          trailing: CupertinoButton(
            padding: EdgeInsets.zero,
            child: const Icon(CupertinoIcons.add),
            onPressed: () => _edit(),
          ),
        ),
        child: SafeArea(
          child: ValueListenableBuilder<int>(
            valueListenable: Servers.rev,
            builder: (_, __, ___) {
              final active = Servers.active;
              return ListView(
                children: [
                  CupertinoListSection.insetGrouped(
                    header: const Text('ضيف سيرفر في خانة واحدة'),
                    footer: const Text(
                      'الشكل: host:port@user:pass (مثال: 1.2.3.4:443@user:pass). البورت اختياري، ولو مفيش بيبقى 22. وينفع كمان لينك ssh:// كامل لو عايز تحدد SNI أو Payload. لو نفس العنوان والبورت موجود، بيتحدّث مكانه بدل ما يتكرر.',
                    ),
                    children: [
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          children: [
                            Directionality(
                              textDirection: TextDirection.ltr,
                              child: CupertinoTextField(
                                controller: quick,
                                placeholder: 'host:port@user:pass',
                                maxLines: 3,
                                minLines: 1,
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: _field,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                textInputAction: TextInputAction.done,
                                onSubmitted: (_) => _applyQuick(),
                              ),
                            ),
                            const SizedBox(height: 10),
                            CupertinoButton.filled(
                              padding: const EdgeInsets.symmetric(vertical: 10),
                              onPressed: _applyQuick,
                              child: const Text('أضف / حدّث'),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  CupertinoListSection.insetGrouped(
                    header: const Text('السيرفر اللي النفق بيتصل بيه'),
                    footer: Text(
                      active == null
                          ? 'مفيش سيرفر مختار، فالتطبيق بيمشي على ملفات السيرفر (زي الأول). اختار سيرفر من تحت عشان تستخدمه.'
                          : 'الشغّال دلوقتي: ${active.name}. الباسورد بيتكتب هنا مرة واحدة وبيتحفظ على الجهاز بس — مش بيتصدّر ولا بيظهر في أي رسالة.',
                    ),
                    children: [
                      if (Servers.items.isEmpty)
                        CupertinoListTile(
                          leading:
                              const Icon(CupertinoIcons.info, color: _accent),
                          title: const Text('مفيش سيرفرات محفوظة'),
                          subtitle: const Text(
                            'اضغط + فوق، أو الزق لينك ssh:// من «استيراد لينك».',
                          ),
                        ),
                      for (final s in Servers.items)
                        CupertinoListTile(
                          leading: Icon(
                            s.id == Servers.activeId
                                ? CupertinoIcons.check_mark_circled_solid
                                : CupertinoIcons.circle,
                            color: s.id == Servers.activeId
                                ? _accent
                                : CupertinoColors.systemGrey,
                          ),
                          title: Text(
                            s.name.trim().isEmpty ? 'بدون اسم' : s.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          // العنوان سطر لوحده بالاتجاه اللاتيني: الـ IP ما يتقلبش وما يتقصّش
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Directionality(
                                textDirection: TextDirection.ltr,
                                child: Text(
                                  s.endpoint,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              Text(
                                '${kServerModes[s.mode] ?? s.mode} • ${s.password.trim().isEmpty ? 'باسورد فاضي' : 'الباسورد محفوظ'}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              CupertinoButton(
                                padding: EdgeInsets.zero,
                                child: const Icon(
                                  CupertinoIcons.pencil,
                                  size: 20,
                                  color: _accent,
                                ),
                                onPressed: () => _edit(s),
                              ),
                              const SizedBox(width: 14),
                              CupertinoButton(
                                padding: EdgeInsets.zero,
                                child: const Icon(
                                  CupertinoIcons.trash,
                                  size: 20,
                                  color: _red,
                                ),
                                onPressed: () => _del(s),
                              ),
                            ],
                          ),
                          onTap: () async {
                            await Servers.setActive(s.id);
                            if (mounted)
                              _msg(context, 'بقى الشغّال: ${s.name}');
                          },
                        ),
                    ],
                  ),
                  CupertinoListSection.insetGrouped(
                    header: const Text('استيراد وتصدير'),
                    children: [
                      CupertinoListTile(
                        leading:
                            const Icon(CupertinoIcons.link, color: _accent),
                        title: const Text('استيراد لينك ssh://'),
                        subtitle: const Text(
                          'بيضيف سيرفر جديد، أو بيحدّث الموجود بنفس العنوان والبورت (طريق التجديد)',
                        ),
                        onTap: _importLink,
                      ),
                      CupertinoListTile(
                        leading: const Icon(
                          CupertinoIcons.doc_on_clipboard,
                          color: _accent,
                        ),
                        title: const Text('استيراد قايمة JSON'),
                        subtitle: const Text(
                          'بيضيف الجديد وبيحدّث الموجود. الباسوردات مش بتتستورد',
                        ),
                        onTap: _importJson,
                      ),
                      CupertinoListTile(
                        leading: const Icon(
                          CupertinoIcons.tray_arrow_up,
                          color: _accent,
                        ),
                        title: const Text('تصدير القايمة JSON'),
                        subtitle: const Text('بتتنسخ للحافظة، من غير باسوردات'),
                        onTap: _exportJson,
                      ),
                    ],
                  ),
                  CupertinoListSection.insetGrouped(
                    header: const Text('ملف الإعدادات (بتعدّله بإيدك)'),
                    footer: Text(
                      Servers.overridePath.isEmpty
                          ? 'المسار بيتحدد بعد أول قراءة.'
                          : 'المسار: ${Servers.overridePath}',
                    ),
                    children: [
                      CupertinoListTile(
                        leading: const Icon(
                          CupertinoIcons.arrow_clockwise,
                          color: _accent,
                        ),
                        title: const Text('اقرا الملف دلوقتي'),
                        subtitle: const Text(
                          'بيقرا الملف ويستبدل بيه القايمة. وبيتعمل لوحده عند فتح التطبيق، وأول ما ترجع من الخلفية، وقبل كل اتصال',
                        ),
                        onTap: () async {
                          final ok = await Servers.refresh(force: true);
                          if (mounted)
                            _msg(
                              context,
                              ok
                                  ? 'اتقرا الملف واتحدّثت القايمة.'
                                  : 'مفيش ملف موجود أو الملف مش سليم أو مفيش تغيير فيه.',
                            );
                        },
                      ),
                      CupertinoListTile(
                        leading: const Icon(
                          CupertinoIcons.tray_arrow_down,
                          color: _accent,
                        ),
                        title: const Text('اكتب القايمة في الملف'),
                        subtitle: const Text(
                          'بيحفظ القايمة الحالية في الملف عشان تعدّلها بإيدك',
                        ),
                        onTap: () async {
                          final m = await Servers.writeOverrideFile();
                          if (mounted) _msg(context, m);
                        },
                      ),
                      CupertinoListTile(
                        leading: const Icon(
                          CupertinoIcons.doc_on_clipboard,
                          color: _accent,
                        ),
                        title: const Text('انسخ مسار الملف'),
                        subtitle: Directionality(
                          textDirection: TextDirection.ltr,
                          child: Text(
                            Servers.overridePath.isEmpty
                                ? '-'
                                : Servers.overridePath,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        onTap: () async {
                          if (Servers.overridePath.isEmpty)
                            await Servers.overrideFile();
                          await Clipboard.setData(
                            ClipboardData(text: Servers.overridePath),
                          );
                          if (mounted)
                            _msg(context,
                                'اتنسخ المسار: ${Servers.overridePath}');
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 24),
                ],
              );
            },
          ),
        ),
      );
}

/// إضافة/تعديل سيرفر.
class ServerEditPage extends StatefulWidget {
  final SavedServer? s;
  const ServerEditPage({super.key, this.s});
  @override
  State<ServerEditPage> createState() => _ServerEditPageState();
}

class _ServerEditPageState extends State<ServerEditPage> {
  late final TextEditingController name;
  late final TextEditingController host;
  late final TextEditingController port;
  late final TextEditingController user;
  late final TextEditingController pass;
  late final TextEditingController sni;
  late final TextEditingController payload;
  late final TextEditingController expect;
  late String mode;
  bool hide = true;

  @override
  void initState() {
    super.initState();
    final s = widget.s;
    name = TextEditingController(text: s?.name ?? '');
    host = TextEditingController(text: s?.host ?? '');
    port = TextEditingController(text: '${s?.port ?? 443}');
    user = TextEditingController(text: s?.user ?? '');
    pass = TextEditingController(text: s?.password ?? '');
    sni = TextEditingController(text: s?.sni ?? '');
    payload = TextEditingController(text: s?.payload ?? '');
    expect = TextEditingController(
      text: (s?.expect ?? 0) > 0 ? '${s!.expect}' : '',
    );
    mode = s?.mode ?? 'ssl';
  }

  @override
  void dispose() {
    for (final x in [name, host, port, user, pass, sni, payload, expect]) {
      x.dispose();
    }
    super.dispose();
  }

  // كل حقول السيرفر (عنوان/بورت/يوزر/باسورد/SNI/Payload/الحالة) لاتينية، فبنجبر اتجاهها LTR:
  // جوه صفحة عربية الـ IP بيتقلب بصرياً (51.210.183.106 ممكن تتقري بالعكس)، وده عنوان بيتنسخ بالعين.
  Widget _f(
    String label,
    TextEditingController c, {
    String? hint,
    bool obscure = false,
    int lines = 1,
    bool rtl = false,
  }) =>
      Padding(
        padding: const EdgeInsets.only(top: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 6, right: 4, left: 4),
              child: Text(
                label,
                style: const TextStyle(
                  fontSize: 13,
                  color: CupertinoColors.systemGrey,
                ),
              ),
            ),
            Directionality(
              textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
              child: CupertinoTextField(
                controller: c,
                placeholder: hint,
                obscureText: obscure,
                maxLines: lines,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: _field,
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ],
        ),
      );

  Future<void> _save() async {
    final h = host.text.trim();
    if (h.isEmpty) return _msg(context, 'اكتب عنوان السيرفر (IP أو دومين).');
    final p = int.tryParse(port.text.trim());
    if (p == null || p <= 0 || p > 65535) {
      return _msg(context, 'البورت لازم يكون رقم من 1 لـ 65535.');
    }
    final ex = int.tryParse(expect.text.trim()) ?? 0;
    final s = widget.s?.copy() ??
        SavedServer(id: Servers.newId(), name: '', host: '', port: 443);
    s
      ..name = name.text.trim().isEmpty ? h : name.text.trim()
      ..host = h
      ..port = p
      ..user = user.text.trim()
      ..mode = mode
      ..sni = sni.text.trim()
      ..payload = payload.text
      ..expect = ex
      ..password = pass.text;
    if (widget.s == null) {
      await Servers.add(s);
    } else {
      await Servers.update(s);
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: Text(widget.s == null ? 'سيرفر جديد' : 'تعديل السيرفر'),
          trailing: CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: _save,
            child: const Text('حفظ'),
          ),
        ),
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _f('الاسم', name, hint: 'سيرفر 1', rtl: true),
              _f('العنوان (IP أو دومين)', host, hint: '1.2.3.4'),
              _f('البورت', port, hint: '443'),
              _f('اليوزر', user, hint: 'user'),
              Padding(
                padding: const EdgeInsets.only(top: 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding:
                          const EdgeInsets.only(bottom: 6, right: 4, left: 4),
                      child: Text(
                        'الباسورد (بيتحفظ على الجهاز بس)',
                        style: const TextStyle(
                          fontSize: 13,
                          color: CupertinoColors.systemGrey,
                        ),
                      ),
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: Directionality(
                            textDirection: TextDirection.ltr,
                            child: CupertinoTextField(
                              controller: pass,
                              placeholder: 'password',
                              obscureText: hide,
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: _field,
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                          ),
                        ),
                        CupertinoButton(
                          padding: const EdgeInsets.only(left: 8),
                          child: Icon(
                            hide
                                ? CupertinoIcons.eye
                                : CupertinoIcons.eye_slash,
                            color: _accent,
                          ),
                          onPressed: () => setState(() => hide = !hide),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 14),
                child: CupertinoButton(
                  color: _field,
                  padding:
                      const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
                  onPressed: () async {
                    final r = await showCupertinoModalPopup<String>(
                      context: context,
                      builder: (d) => CupertinoActionSheet(
                        title: const Text('وضع الاتصال'),
                        actions: [
                          for (final e in kServerModes.entries)
                            CupertinoActionSheetAction(
                              onPressed: () => Navigator.pop(d, e.key),
                              child: Text(e.value),
                            ),
                        ],
                        cancelButton: CupertinoActionSheetAction(
                          onPressed: () => Navigator.pop(d),
                          child: const Text('إلغاء'),
                        ),
                      ),
                    );
                    if (r != null) setState(() => mode = r);
                  },
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('وضع الاتصال'),
                      Text(
                        kServerModes[mode] ?? mode,
                        style: const TextStyle(color: _accent),
                      ),
                    ],
                  ),
                ),
              ),
              _f('SNI', sni, hint: 'api.example.com'),
              _f(
                'Payload',
                payload,
                hint: 'GET / HTTP/1.1[crlf]Host: [sni][crlf][crlf]',
                lines: 3,
              ),
              _f('الحالة المتوقعة', expect, hint: '200'),
              const Padding(
                padding: EdgeInsets.only(top: 14),
                child: Text(
                  'الباسورد بيتحفظ في تخزين التطبيق على الجهاز بس: مش في ملفات التطبيق، ومش في التصدير، ومش بيظهر في أي رسالة خطأ.',
                  style: TextStyle(
                      fontSize: 12, color: CupertinoColors.systemGrey),
                ),
              ),
              const SizedBox(height: 40),
            ],
          ),
        ),
      );
}
