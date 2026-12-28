import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:file_selector/file_selector.dart';
import 'package:record/record.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:image/image.dart' as imgt;

import 'api.dart';

/// حد الرفع اللي التطبيق بيرفض عنده قبل ما يبعت. السيرفر على Vercel بيرفض أي
/// جسم أكبر من ٤.٥ ميجا عند الحافة، فالسقف الحقيقي ٤ ميجا (تحت الحد بشوية).
/// ٩٠٠ كيلو كانت سقف التخزين في Redis؛ لما اتظبط تخزين تيليجرام بقى السقف هو
/// ده. الرسالة بتقول الرقم الحقيقي قبل التسجيل، مش بعده.
const int kMaxUpload = 4 * 1024 * 1024;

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
  const ChatPage({super.key, this.onProfile});
  /// فتح شاشة البروفايل من صورة الشات — الشاشة نفسها عايشة في main.dart
  final VoidCallback? onProfile;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _t = TextEditingController();
  final _scroll = ScrollController();

  List<Map> msgs = [];
  String _lastMsgsSig = '';
  bool loading = true;
  bool closed = false;
  String note = '';
  double? uploadPct;
  String? bgPath;
  String? avatarUrl;
  Timer? _poll;
  // الرد على رسالة + الملصقات + الصوت: كلهم جزء من الدردشة، مش زينة
  Map? replyPrev;
  bool stickersOpen = false;
  AudioRecorder? rec;
  Timer? recTimer;
  int recSec = 0;
  bool recording = false;
  final player = AudioPlayer();
  String? playingId;

  static const Map<String, String> kStickers = {
    'wave': '👋', 'heart': '❤️', 'fire': '🔥', 'laugh': '😂',
    'cry': '😢', 'angry': '😠', 'cool': '😎', 'star': '⭐',
  };
  static const List<String> kReacts = ['👍', '❤️', '😂', '😮', '😢', '🔥'];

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
      final fresh = (r as List).whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      // مفيش رسالة جديدة؟ مفيش إعادة رسم. الـ polling كل ٤ ثواني كان بيرسم
      // الشاشة كلها حتى لو مفيش أي جديد.
      final sig = fresh.isEmpty ? '' : '${fresh.length}:${fresh.last['id']}:${fresh.last['at']}';
      if (sig == _lastMsgsSig) { if (loading) setState(() => loading = false); return; }
      _lastMsgsSig = sig;
      setState(() {
        msgs = fresh;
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
    setState(() => replyPrev = null);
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
      final rep0 = replyPrev;
      await Api.post('/chat', {'text': text, if (rep0 != null) 'replyTo': '${rep0['id']}'}, const Duration(seconds: 15));
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() => msgs = msgs.where((m) => m['id'] != tmp['id']).toList());
      note = Api.offline
          ? 'مفيش اتصال دلوقتي — الرسالة اتمسحت، جرّب تاني لما الاتصال يرجع.'
          : 'مقدرتش أبعت: $e';
    }
  }

  Future<void> _sendSticker(String key) async {
    setState(() => stickersOpen = false);
    try {
      await Api.post('/chat', {'sticker': key}, const Duration(seconds: 15));
      await _load();
      _jump();
    } catch (e) {
      if (mounted) setState(() => note = 'مقدرتش أبعت الملصق: $e');
    }
  }

  // ---------- تسجيل صوت ----------
  Future<void> _startRec() async {
    try {
      final r = AudioRecorder();
      if (!await r.hasPermission()) { await r.dispose(); if (mounted) setState(() => note = 'محتاج إذن الميكروفون'); return; }
      final dir = await getTemporaryDirectory();
      await r.start(const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 64000, sampleRate: 44100),
          path: '${dir.path}/vn_${DateTime.now().millisecondsSinceEpoch}.m4a');
      rec = r; recSec = 0;
      recTimer?.cancel();
      recTimer = Timer.periodic(const Duration(seconds: 1), (_) { if (mounted) setState(() => recSec++); });
      if (mounted) setState(() { recording = true; note = ''; });
    } catch (e) {
      if (mounted) setState(() { recording = false; note = 'مقدرتش أسجّل: $e'; });
    }
  }

  Future<void> _stopRec({bool send = true}) async {
    recTimer?.cancel();
    final r = rec; rec = null;
    final secs = recSec;
    if (mounted) setState(() => recording = false);
    if (r == null) return;
    try {
      final path = await r.stop();
      await r.dispose();
      if (!send || path == null) return;
      if (secs < 1) { if (mounted) setState(() => note = 'التسجيل قصير جداً'); return; }
      final bytes = await File(path).readAsBytes();
      if (bytes.isEmpty) { if (mounted) setState(() => note = 'التسجيل فاضي'); return; }
      if (bytes.length > kMaxUpload) {
        if (mounted) setState(() => note = 'التسجيل ${(bytes.length / 1048576).toStringAsFixed(1)} ميجا والحد ${(kMaxUpload / 1048576).round()} ميجا. سجّل أقصر شوية.');
        return;
      }
      setState(() => uploadPct = 0);
      await Api.upload('audio', 'voice_${DateTime.now().millisecondsSinceEpoch}.m4a', 'audio/mp4', bytes,
          onProgress: (p) { if (mounted) setState(() => uploadPct = p); });
      if (mounted) setState(() => uploadPct = null);
      await _load();
      _jump();
    } catch (e) {
      if (mounted) setState(() { uploadPct = null; note = 'مقدرتش أبعت التسجيل: $e'; });
    }
  }

  Future<void> _play(Map m) async {
    final att = m['att'] is Map ? Map<String, dynamic>.from(m['att'] as Map) : null;
    if (att == null) return;
    final id = '${att['id']}';
    if (playingId == id) { await player.stop(); if (mounted) setState(() => playingId = null); return; }
    try {
      await player.stop();
      await player.play(UrlSource(_fileUrl(att)));
      if (mounted) setState(() => playingId = id);
      player.onPlayerComplete.first.then((_) { if (mounted) setState(() => playingId = null); });
    } catch (e) {
      if (mounted) setState(() => note = 'مقدرتش أشغّل التسجيل: $e');
    }
  }

  /// رابط الملف: السيرفر بيرجّع `att['url']` موقّع وقصير العمر، والمشغّل/المتصفح
  /// بيفتحوه من غير هيدر. لو الرد قديم ومفيهوش url بنرجع للرابط القديم بالتوكن.
  String _fileUrl(Map att) {
    final u = '${att['url'] ?? ''}';
    if (u.isEmpty) return '${Api.base}/api/files/${att['id']}';
    return u.startsWith('http') ? u : '${Api.base}$u';
  }

  /// زر +: صورة من المعرض → رفع → الرسالة بترجع من السيرفر وبتظهر على طول
  Future<void> _sendImage() async {
    try {
      final x = await _pick();
      if (x == null) return;
      final raw = await x.readAsBytes();
      setState(() { uploadPct = 0; note = 'بضغط الصورة...'; });
      // صورة الموبايل ٢-٨ ميجا، والسيرفر بيخزن لحد ٩٠٠ كيلو. بندرّس بالديكودر الأصلي
      // (سريع) وبعدين بنرمّز JPEG، والنتيجة عادة ١٥٠-٤٠٠ كيلو.
      var bytes = await _shrink(raw);
      if (bytes.length > kMaxUpload) bytes = await _shrink(raw, maxW: 900, quality: 62);
      if (!mounted) return;
      if (bytes.length > kMaxUpload) {
        setState(() { uploadPct = null; note = 'الصورة ${(bytes.length / 1048576).toStringAsFixed(1)} ميجا حتى بعد الضغط والحد ${(kMaxUpload / 1048576).round()} ميجا. جرّب صورة تانية.'; });
        return;
      }
      setState(() { uploadPct = 0; note = ''; });
      await Api.upload('image', x.name.isEmpty ? 'photo.jpg' : x.name, 'image/jpeg', bytes,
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

  /// أقصى حجم للفيديو: ٢٠ ميجا.
  ///
  /// الرقم ده مش اختيارنا: Bot API بيرفع لحد ٥٠ ميجا، لكن تنزيل الملف من
  /// getFile محدود بـ ٢٠ ميجا (توثيق تيليجرام الرسمي، getFile). يعني فيديو
  /// أكبر من كده بيترفع ومش هيتفتح عند المستخدم، فبنمنعه من الأول برسالة واضحة.
  static const int kMaxVideoBytes = 20 * 1024 * 1024;
  static const int kMaxVideoSecs = 5 * 60;

  // ignore: unused_element
  /// فيديو من المعرض — نفس مسار الصوت في الرفع، بحد ٢٠ ميجا و٥ دقايق.
  Future<void> _sendVideo() async {
    try {
      final x = await _pickVideo();
      if (x == null) return;
      final bytes = await x.readAsBytes();
      if (!mounted) return;
      if (bytes.length > kMaxVideoBytes) {
        setState(() => note = 'الفيديو ${(bytes.length / (1024 * 1024)).toStringAsFixed(1)} ميجا، والحد ٢٠ ميجا '
            '(تيليجرام نفسه مش بينزّل أكبر من كده). قصّره أو صوّره بجودة أقل.');
        return;
      }
      final secs = await _videoSecs(x.path);
      if (secs != null && secs > kMaxVideoSecs) {
        final m = (secs / 60).floor(); final r = secs % 60;
        setState(() => note = 'الفيديو $m:${r.toString().padLeft(2, '0')} دقيقة، والحد ٥ دقايق.');
        return;
      }
      final name = x.name.isEmpty ? 'video.mp4' : x.name;
      setState(() { uploadPct = 0; note = ''; });
      await Api.upload('file', name, _videoMime(name), bytes,
          onProgress: (p) { if (mounted) setState(() => uploadPct = p); });
      if (!mounted) return;
      setState(() => uploadPct = null);
      await _load();
      _jump();
    } catch (e) {
      if (!mounted) return;
      setState(() { uploadPct = null; note = 'مقدرتش أرفع الفيديو: $e'; });
    }
  }

  String _videoMime(String name) {
    final n = name.toLowerCase();
    if (n.endsWith('.mov')) return 'video/quicktime';
    if (n.endsWith('.webm')) return 'video/webm';
    if (n.endsWith('.mkv')) return 'video/x-matroska';
    return 'video/mp4';
  }

  /// مدة الفيديو من غير أي مكتبة إضافية: بنقرا صندوق mvhd جوه moov في MP4/MOV.
  /// بيرجّع null لو الملف مش MP4 أو الصندوق مش موجود — وساعتها الحجم لوحده هو الحكم.
  Future<int?> _videoSecs(String path) async {
    try {
      final f = File(path);
      final len = await f.length();
      final raf = await f.open();
      try {
        const maxScan = 4 * 1024 * 1024;
        final buf = await raf.read(len < maxScan ? len : maxScan);
        final i = _indexOf(buf, 'mvhd'.codeUnits);
        if (i < 0 || i + 24 > buf.length) return null;
        final version = buf[i + 4];
        if (version == 1) {
          if (i + 32 > buf.length) return null;
          final timescale = _be32(buf, i + 24);
          final duration = _be64(buf, i + 28);
          if (timescale == 0) return null;
          return (duration / timescale).round();
        }
        final timescale = _be32(buf, i + 16);
        final duration = _be32(buf, i + 20);
        if (timescale == 0) return null;
        return (duration / timescale).round();
      } finally {
        await raf.close();
      }
    } catch (_) {
      return null;
    }
  }

  static int _indexOf(Uint8List b, List<int> pat) {
    outer:
    for (var i = 0; i + pat.length <= b.length; i++) {
      for (var j = 0; j < pat.length; j++) {
        if (b[i + j] != pat[j]) continue outer;
      }
      return i;
    }
    return -1;
  }

  static int _be32(Uint8List b, int o) => (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];

  static int _be64(Uint8List b, int o) => (_be32(b, o) << 32) | _be32(b, o + 4);

  /// فيديو من المعرض.
  Future<XFile?> _pickVideo() async {
    const group = XTypeGroup(label: 'فيديو', extensions: ['mp4', 'mov', 'm4v', 'webm', 'mkv'], mimeTypes: ['video/*']);
    return openFile(acceptedTypeGroups: const [group]);
  }

  /// تصغير صورة قبل الرفع: الديكودر الأصلي بيصغّرها (سريع)، والترميز JPEG في Dart.
  /// بيرجّع الأصل لو أي خطوة فشلت أو لو الناتج مش أصغر منه.
  Future<Uint8List> _shrink(Uint8List src, {int maxW = 1280, int quality = 78}) async {
    try {
      final codec = await ui.instantiateImageCodec(src, targetWidth: maxW);
      final frame = await codec.getNextFrame();
      final im = frame.image;
      final w = im.width, h = im.height;
      final data = await im.toByteData(format: ui.ImageByteFormat.rawRgba);
      im.dispose();
      if (data == null) return src;
      final pic = imgt.Image.fromBytes(width: w, height: h, bytes: data.buffer, numChannels: 4);
      final out = imgt.encodeJpg(pic, quality: quality);
      final bytes = Uint8List.fromList(out);
      return bytes.length < src.length ? bytes : src;
    } catch (_) {
      return src;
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
      // PUT /api/profile بيرجّع المستخدم نفسه مسطّح (displayName فوق)، مش {user:{...}}.
      // الشرط القديم كان عمره ما بيتحقق، فالاسم كان بيتحفظ على السيرفر وبيفضل زي ما هو في التطبيق.
      if (r is Map) Api.user = Map<String, dynamic>.from(r);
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
      // صورة الموبايل ٥-٨ ميجا والحد ٤.٥ ميجا على Vercel، فكانت بترجع 413.
      // بنصغّرها هنا الأول (٥١٢ بكسل) قبل ما تلمس الشبكة.
      setState(() { uploadPct = 0; note = 'بضغط الصورة...'; });
      final small = await _shrink(bytes, maxW: 512, quality: 82);
      if (small.length > kMaxUpload) {
        setState(() { uploadPct = null; note = 'الصورة كبيرة حتى بعد الضغط. جرّب صورة تانية.'; });
        return;
      }
      final r = await Api.upload('image', 'avatar.jpg', 'image/jpeg', small,
          onProgress: (p) { if (mounted) setState(() => uploadPct = p); });
      final att = (r is Map && r['att'] is Map) ? Map<String, dynamic>.from(r['att']) : null;
      final id = att == null ? '' : '${att['id']}';
      if (id.isEmpty) throw 'مفيش رد من السيرفر';
      // بنخزّن المسار العادي على البروفايل، والسيرفر بيدّي رابط موقّع كل مرة بيرجّع
      // بيانات المستخدم — كده الصورة مش بتقف عن الشغل بعد ساعات.
      await Api.put('/profile', {'avatar': '/api/files/$id'});
      final shown = _fileUrl(att!);
      if (mounted) setState(() { uploadPct = null; avatarUrl = shown; });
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

  Future<void> _menu(Map m) async {
    final mine = '${m['userId']}' == '${Api.user?['id']}';
    await showCupertinoModalPopup<void>(
      context: context,
      builder: (d) => CupertinoActionSheet(
        title: const Text('الرسالة'),
        actions: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
              for (final e in kReacts)
                CupertinoButton(
                  padding: const EdgeInsets.all(4),
                  onPressed: () { Navigator.pop(d); _react(m, e); },
                  child: Text(e, style: const TextStyle(fontSize: 26)),
                ),
            ]),
          ),
          CupertinoActionSheetAction(
            onPressed: () { Navigator.pop(d); setState(() => replyPrev = m); },
            child: const Text('رد'),
          ),
          CupertinoActionSheetAction(
            onPressed: () { Navigator.pop(d); setState(() => stickersOpen = true); },
            child: const Text('ملصق'),
          ),
          if (mine)
            CupertinoActionSheetAction(
              isDestructiveAction: true,
              onPressed: () async {
                Navigator.pop(d);
                try { await Api.del('/chat/${m['id']}'); await _load(); } catch (_) {}
              },
              child: const Text('حذف'),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
      ),
    );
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
    // السيرفر بيرجّع مسار نسبي موقّع (/api/files/..?e=&t=) — كان بيرجع حرف لأن
    // الشرط بيطلب http، فالصورة كانت بتختفي بعد ما تتغير.
    final full = a.startsWith('/') ? '${Api.base}$a' : a;
    if (!full.startsWith('http://') && !full.startsWith('https://')) return fallback();
    return ClipOval(
      child: Image.network(full, width: size, height: size, fit: BoxFit.cover,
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
    final atRaw = m['at'];
    final atMs = atRaw is num ? atRaw.toInt() : int.tryParse('$atRaw') ?? 0;
    final t = DateTime.fromMillisecondsSinceEpoch(atMs);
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
              onTap: () => _menu(m),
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
                  if ('${m['sticker'] ?? ''}' != '' && kStickers.containsKey('${m['sticker']}'))
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(kStickers['${m['sticker']}']!, style: const TextStyle(fontSize: 44)),
                    ),
                  if (att != null && '${att['kind']}' == 'audio')
                    CupertinoButton(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                      onPressed: () => _play(m),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(playingId == '${att['id']}' ? CupertinoIcons.pause_circle_fill : CupertinoIcons.play_circle_fill, size: 28),
                        const SizedBox(width: 6),
                        const Text('رسالة صوتية', style: TextStyle(fontSize: 13)),
                      ]),
                    ),
                  if (att != null && '${att['kind']}' == 'file' && '${att['mime'] ?? ''}'.startsWith('video/'))
                    CupertinoButton(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                      onPressed: () => launchUrl(Uri.parse(_fileUrl(att)), mode: LaunchMode.externalApplication),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(CupertinoIcons.play_rectangle_fill, size: 28),
                        const SizedBox(width: 6),
                        Text('فيديو • ${((att['size'] ?? 0) / (1024 * 1024)).toStringAsFixed(1)} ميجا', style: const TextStyle(fontSize: 13)),
                      ]),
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
                  if (m['reply'] is Map && '${(m['reply'] as Map)['text'] ?? ''}'.isNotEmpty)
                    Container(
                      margin: const EdgeInsets.only(bottom: 4),
                      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                      decoration: BoxDecoration(color: const Color(0x33000000), borderRadius: BorderRadius.circular(8)),
                      child: Text('${(m['reply'] as Map)['name'] ?? ''}: ${(m['reply'] as Map)['text'] ?? ''}',
                          maxLines: 2, overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11, color: Color(0xFFB9E6D3))),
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
                          if (react[k] is List && (react[k] as List).isNotEmpty)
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
          CupertinoButton(padding: EdgeInsets.zero, onPressed: widget.onProfile ?? _pickAvatar, child: _avatarOf({'avatar': avatarUrl ?? '', 'name': '${Api.user?['name'] ?? ''}'}, 26)),
          CupertinoButton(padding: EdgeInsets.zero, onPressed: _editProfile, child: const Icon(CupertinoIcons.person)),
          CupertinoButton(padding: EdgeInsets.zero, onPressed: _pickBg, child: const Icon(CupertinoIcons.photo)),
        ]),
      ),
      child: Container(
        decoration: (bgPath == null || !File(bgPath!).existsSync())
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
            if (replyPrev != null)
              Container(
                color: const Color(0xFF1C1C1E),
                padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
                child: Row(children: [
                  Expanded(child: Text('رد على ${replyPrev!['name'] ?? ''}: ${replyPrev!['text'] ?? ''}',
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12))),
                  CupertinoButton(padding: EdgeInsets.zero, onPressed: () => setState(() => replyPrev = null),
                      child: const Icon(CupertinoIcons.xmark_circle_fill, size: 20)),
                ]),
              ),
            if (stickersOpen)
              Container(
                color: const Color(0xFF1C1C1E),
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                  for (final e in kStickers.entries)
                    CupertinoButton(
                      padding: const EdgeInsets.all(4),
                      onPressed: () => _sendSticker(e.key),
                      child: Text(e.value, style: const TextStyle(fontSize: 28)),
                    ),
                ]),
              ),
            if (recording)
              Container(
                color: const Color(0xFF3A1010),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                child: Row(children: [
                  const Icon(CupertinoIcons.mic_fill, color: CupertinoColors.systemRed, size: 18),
                  const SizedBox(width: 8),
                  Text('بسجّل… $recSec ثانية', style: const TextStyle(fontSize: 13)),
                  const Spacer(),
                  CupertinoButton(padding: EdgeInsets.zero, onPressed: () => _stopRec(send: false),
                      child: const Text('إلغاء', style: TextStyle(fontSize: 13, color: CupertinoColors.systemRed))),
                ]),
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
                // زر الفيديو مش موجود عن قصد: أي فيديو حقيقي أكبر من حد الحافة
                // (٤.٥ ميجا) وبيترفض، وزر بيفشل دايمًا أسوأ من زر مش موجود.
                // بيرجع مع مسار الرفع المباشر (Blob) في النص التاني من الشات الجديد.
                CupertinoButton(
                  padding: const EdgeInsets.all(6),
                  onPressed: recording ? () => _stopRec() : _startRec,
                  child: Icon(recording ? CupertinoIcons.stop_circle_fill : CupertinoIcons.mic_fill, size: 28,
                      color: recording ? CupertinoColors.systemRed : null),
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
