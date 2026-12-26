import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:file_selector/file_selector.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api.dart';

/// دردشة مبنية من الأول: خفيفة، بتفتح على طول، وزي واتس في الشكل والحركة.
///
/// القرارات اللي بنت عليها:
/// - مفيش أي شغل تقيل في الـ build: الرسايل بتتحفظ في ليستة واحدة وبتترسم على طول،
///   والصورة بتحمّل نفسها بالـ Image.network العادي مع كاش فلاتر.
/// - مفيش polling إلا والشاشة مفتوحة وقدام المستخدم (Timer بيتقفل في dispose)،
///   وكل اللي بيتعمل في الدورة قراءة كاش محلي قبل الشبكة.
/// - الصور من المعرض عن طريق زر +، وبتترفع بالشرائح مع نسبة، وبتظهر فوراً.
/// - البروفايل (الاسم + الصورة) وخلفية الدردشة من الإعدادات جوه نفس الشاشة.
class ChatPage extends StatefulWidget {
  const ChatPage({super.key});

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _t = TextEditingController();
  final _scroll = ScrollController();

  List<Map> msgs = [];
  bool loading = true;
  bool closed = false;
  String note = '';
  double? uploadPct;
  String? bgPath;
  String? avatarUrl;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  @override
  void dispose() {
    _poll?.cancel();
    _t.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _boot() async {
    final p = await SharedPreferences.getInstance();
    bgPath = p.getString('chat_bg');
    avatarUrl = '${Api.user?['avatar'] ?? ''}';
    await _load(first: true);
    if (!mounted) return;
    // كل ٤ ثواني قراءة، والشاشة بس هي اللي بتعملها
    _poll = Timer.periodic(const Duration(seconds: 4), (_) => _load());
  }

  Future<void> _load({bool first = false}) async {
    try {
      // الكاش الأول: الشاشة بتفتح بالرسايل القديمة على طول بدل شاشة فاضية
      if (first) {
        final cached = await Api.cacheGet('chat_msgs');
        if (cached is List && mounted) {
          setState(() { msgs = cached.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList(); loading = false; });
        }
      }
      final r = await Api.getCached('/chat', onSource: (c) => Api.cacheSet('chat_msgs', c));
      if (!mounted) return;
      setState(() {
        msgs = (r as List).whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
        loading = false;
        note = '';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() { loading = false; if (msgs.isEmpty) note = 'مقدرتش أقرا الرسايل دلوقتي.'; });
    }
  }

  // ---------- إرسال ----------
  Future<void> _sendText() async {
    final text = _t.text.trim();
    if (text.isEmpty) return;
    _t.clear();
    final tmp = <String, dynamic>{
      'id': 'tmp-${DateTime.now().microsecondsSinceEpoch}',
      'text': text,
      'userId': Api.user?['id'],
      'name': '${Api.user?['displayName'] ?? Api.user?['name'] ?? ''}',
      'avatar': avatarUrl ?? '',
      'at': DateTime.now().millisecondsSinceEpoch,
      'pending': true,
    };
    setState(() => msgs = [...msgs, tmp]);
    _jump();
    try {
      await Api.post('/chat', {'text': text}, const Duration(seconds: 15));
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() => msgs = msgs.where((m) => m['id'] != tmp['id']).toList());
      note = Api.offline
          ? 'مفيش اتصال دلوقتي — الرسالة اتمسحت، جرّب تاني لما الاتصال يرجع.'
          : 'مقدرتش أبعت: $e';
    }
  }

  /// زر +: صورة من المعرض → رفع → الرسالة بترجع من السيرفر وبتظهر على طول
  Future<void> _sendImage() async {
    try {
      final x = await _pick();
      if (x == null) return;
      final bytes = await x.readAsBytes();
      setState(() { uploadPct = 0; note = ''; });
      await Api.upload('image', x.name.isEmpty ? 'photo.jpg' : x.name, _mimeOf(x.name), bytes,
          onProgress: (p) { if (mounted) setState(() => uploadPct = p); });
      if (!mounted) return;
      setState(() => uploadPct = null);
      await _load();
      _jump();
    } catch (e) {
      if (!mounted) return;
      setState(() { uploadPct = null; note = 'مقدرتش أرفع الصورة: $e'; });
    }
  }

  /// صورة من المعرض. file_selector هو اللي التطبيق بيستخدمه أصلاً للاختيار،
  /// فمفيش اعتماد جديد بيتحمّل ولا صلاحية زيادة.
  Future<XFile?> _pick() async {
    const group = XTypeGroup(label: 'صور', extensions: ['jpg', 'jpeg', 'png', 'webp', 'gif'], mimeTypes: ['image/*']);
    return openFile(acceptedTypeGroups: const [group]);
  }

  String _mimeOf(String n) {
    final l = n.toLowerCase();
    if (l.endsWith('.png')) return 'image/png';
    if (l.endsWith('.gif')) return 'image/gif';
    if (l.endsWith('.webp')) return 'image/webp';
    return 'image/jpeg';
  }

  void _jump() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(0);
    });
  }

  // ---------- بروفايل ----------
  Future<void> _editProfile() async {
    final c = TextEditingController(text: '${Api.user?['displayName'] ?? Api.user?['name'] ?? ''}');
    final go = await showCupertinoDialog<bool>(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        title: const Text('بروفايلك'),
        content: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: CupertinoTextField(controller: c, placeholder: 'اسمك اللي الناس تشوفه', maxLength: 24),
        ),
        actions: [
          CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('حفظ')),
        ],
      ),
    );
    if (go != true) return;
    try {
      final r = await Api.put('/profile', {'displayName': c.text.trim()});
      if (r is Map && r['user'] is Map) Api.user = Map<String, dynamic>.from(r['user']);
      if (mounted) setState(() {});
      await _load();
    } catch (e) {
      if (mounted) setState(() => note = 'مقدرتش أحفظ الاسم: $e');
    }
  }

  Future<void> _pickAvatar() async {
    try {
      final x = await _pick();
      if (x == null) return;
      final bytes = await x.readAsBytes();
      setState(() { uploadPct = 0; note = ''; });
      final r = await Api.upload('image', 'avatar.jpg', 'image/jpeg', bytes,
          onProgress: (p) { if (mounted) setState(() => uploadPct = p); });
      final id = (r is Map && r['att'] is Map) ? '${r['att']['id']}' : '';
      if (id.isEmpty) throw 'مفيش رد من السيرفر';
      final url = '${Api.base}/api/files/$id';
      await Api.put('/profile', {'avatar': url});
      if (mounted) setState(() { uploadPct = null; avatarUrl = url; });
      await _load();
    } catch (e) {
      if (mounted) setState(() { uploadPct = null; note = 'مقدرتش أغير الصورة: $e'; });
    }
  }

  Future<void> _pickBg() async {
    try {
      final x = await _pick();
      if (x == null) return;
      final p = await SharedPreferences.getInstance();
      final dir = await _dir();
      final f = File('$dir/chat_bg_${DateTime.now().millisecondsSinceEpoch}.jpg');
      await f.writeAsBytes(await x.readAsBytes());
      await p.setString('chat_bg', f.path);
      if (mounted) setState(() => bgPath = f.path);
    } catch (e) {
      if (mounted) setState(() => note = 'مقدرتش أظبط الخلفية: $e');
    }
  }

  Future<String> _dir() async {
    // مجلد التطبيق نفسه، مش /tmp: الخلفية لازم تفضل بعد ما النظام ينضف المؤقتات
    final d = await getApplicationDocumentsDirectory();
    return d.path;
  }

  Future<void> _react(Map m, String emoji) async {
    try {
      await Api.post('/chat/${m['id']}/react', {'emoji': emoji});
      await _load();
    } catch (_) {
      // الرسالة مش عند السيرفر: نحدّث بس
      await _load();
    }
  }

  // ---------- واجهة ----------
  Widget _avatarOf(Map m, double size) {
    final a = '${m['avatar'] ?? ''}';
    final name = '${m['displayName'] ?? m['name'] ?? '?'}';
    final letter = name.isEmpty ? '?' : name.substring(0, 1).toUpperCase();
    Widget fallback() => Container(
          width: size, height: size,
          alignment: Alignment.center,
          decoration: const BoxDecoration(color: Color(0xFF2C2C2E), shape: BoxShape.circle),
          child: Text(letter, style: TextStyle(fontSize: size * 0.45, fontWeight: FontWeight.w600)),
        );
    if (a.isEmpty) return fallback();
    if (RegExp(r'^a[1-8]$').hasMatch(a)) return fallback();
    return ClipOval(
      child: Image.network(a, width: size, height: size, fit: BoxFit.cover,
          headers: Api.authHeaders,
          errorBuilder: (_, __, ___) => fallback(),
          loadingBuilder: (c, w, p) => p == null ? w : fallback()),
    );
  }

  Widget _bubble(Map m) {
    final mine = '${m['userId']}' == '${Api.user?['id']}';
    final text = '${m['text'] ?? ''}';
    final att = m['att'] is Map ? Map<String, dynamic>.from(m['att'] as Map) : null;
    final react = m['react'] is Map ? Map<String, dynamic>.from(m['react'] as Map) : const <String, dynamic>{};
    final t = DateTime.fromMillisecondsSinceEpoch((m['at'] as num?)?.toInt() ?? 0);
    final hh = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    final pending = m['pending'] == true;

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 3, 10, 3),
      child: Row(
        mainAxisAlignment: mine ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!mine) Padding(padding: const EdgeInsets.only(left: 6, top: 2), child: _avatarOf(m, 26)),
          Flexible(
            child: GestureDetector(
              onLongPress: () => _react(m, '❤️'),
              child: Container(
                padding: EdgeInsets.all(att != null ? 4 : 10),
                constraints: const BoxConstraints(maxWidth: 300),
                decoration: BoxDecoration(
                  color: mine ? const Color(0xFF1F5C46) : const Color(0xFF222226),
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(14), topRight: const Radius.circular(14),
                    bottomLeft: Radius.circular(mine ? 14 : 4), bottomRight: Radius.circular(mine ? 4 : 14),
                  ),
                ),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (!mine)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text('${m['displayName'] ?? m['name'] ?? ''}',
                          style: const TextStyle(fontSize: 11, color: Color(0xFF8FD3B8), fontWeight: FontWeight.w600)),
                    ),
                  if (att != null && '${att['kind']}' == 'image')
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.network('${Api.base}/api/files/${att['id']}', headers: Api.authHeaders,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => const Padding(
                                padding: EdgeInsets.all(10),
                                child: Text('الصورة مش راضية تتحمل', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
                              )),
                    ),
                  if (text.isNotEmpty)
                    Padding(
                      padding: EdgeInsets.only(top: att != null ? 6 : 0, left: att != null ? 4 : 0, right: att != null ? 4 : 0),
                      child: Text(text, style: const TextStyle(fontSize: 15, height: 1.25)),
                    ),
                  Padding(
                    padding: EdgeInsets.only(top: 2, left: att != null ? 4 : 0, right: att != null ? 4 : 0),
                    child: Text(pending ? 'بيتبعت…' : hh,
                        style: const TextStyle(fontSize: 10, color: CupertinoColors.systemGrey)),
                  ),
                  if (react.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Wrap(spacing: 4, children: [
                        for (final k in react.keys)
                          if ((react[k] as List?)?.isNotEmpty == true)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                              decoration: BoxDecoration(color: const Color(0xFF00000033), borderRadius: BorderRadius.circular(8)),
                              child: Text('$k ${(react[k] as List).length}', style: const TextStyle(fontSize: 11)),
                            ),
                      ]),
                    ),
                ]),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext c) {
    final list = msgs.reversed.toList();
    return CupertinoPageScaffold(
      backgroundColor: CupertinoColors.black,
      navigationBar: CupertinoNavigationBar(
        backgroundColor: const Color(0xFF161616),
        middle: const Text('الدردشة'),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          CupertinoButton(padding: EdgeInsets.zero, onPressed: _pickAvatar, child: _avatarOf({'avatar': avatarUrl ?? '', 'name': '${Api.user?['name'] ?? ''}'}, 26)),
          CupertinoButton(padding: EdgeInsets.zero, onPressed: _editProfile, child: const Icon(CupertinoIcons.person)),
          CupertinoButton(padding: EdgeInsets.zero, onPressed: _pickBg, child: const Icon(CupertinoIcons.photo)),
        ]),
      ),
      child: Container(
        decoration: bgPath == null
            ? null
            : BoxDecoration(image: DecorationImage(image: FileImage(File(bgPath!)), fit: BoxFit.cover, opacity: 0.35)),
        child: SafeArea(
          child: Column(children: [
            if (note.isNotEmpty)
              Container(
                width: double.infinity,
                color: const Color(0xFF3A2A10),
                padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
                child: Text(note, style: const TextStyle(fontSize: 12, color: Color(0xFFFFC46B))),
              ),
            if (uploadPct != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Row(children: [
                  Expanded(child: CupertinoActivityIndicator(radius: 7)),
                  const SizedBox(width: 8),
                  Text('${(uploadPct! * 100).round()}%', style: const TextStyle(fontSize: 12)),
                ]),
              ),
            Expanded(
              child: loading && list.isEmpty
                  ? const Center(child: CupertinoActivityIndicator(radius: 14))
                  : ListView.builder(
                      controller: _scroll,
                      reverse: true,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      itemCount: list.length,
                      itemBuilder: (_, i) => _bubble(list[i]),
                    ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
              color: const Color(0xFF161616),
              child: Row(children: [
                CupertinoButton(
                  padding: const EdgeInsets.all(6),
                  onPressed: uploadPct == null ? _sendImage : null,
                  child: const Icon(CupertinoIcons.add_circled_solid, size: 28),
                ),
                Expanded(
                  child: CupertinoTextField(
                    controller: _t,
                    placeholder: 'اكتب رسالة',
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    maxLines: 4,
                    minLines: 1,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _sendText(),
                  ),
                ),
                CupertinoButton(
                  padding: const EdgeInsets.all(6),
                  onPressed: _sendText,
                  child: const Icon(CupertinoIcons.arrow_up_circle_fill, size: 30),
                ),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}
