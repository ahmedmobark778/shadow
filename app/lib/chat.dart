import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show LinearProgressIndicator;
import 'package:flutter/services.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:file_selector/file_selector.dart';
import 'package:record/record.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:image/image.dart' as imgt;

import 'api.dart';
// l10n فيها Text بتاع التطبيق، وده بيتعارض مع Text بتاع كوبرتينو — بنخفي القديم
import 'l10n.dart' hide Text;

/// سقف الرفع في التطبيق. السيرفر على Vercel بيرفض أي جسم أكبر من ٤.٥ ميجا عند
/// الحافة، فالرقم ده تحت الحد بشوية. الصور بتتصغّر قبل الرفع فبتوصل ١٠٠-٤٠٠ كيلو،
/// والصوت بينزل تحت السقف ده بسهولة.
const int kMaxUpload = 4 * 1024 * 1024;

// نفس ألوان التطبيق (main.dart) — مستوردة هنا كقيم محلية عشان مفيش import دائري.
const Color kAccentC = Color(0xFF0A84FF);
const Color kRedC = Color(0xFFFF453A);

/// أقصى مدة تسجيل صوتي مسموحة قبل ما نوقف لوحدنا (السقف الحقيقي هو الحجم).
const int kMaxVoiceSecs = 300;

const Map<String, String> kStickers = {
  'wave': '👋', 'heart': '❤️', 'fire': '🔥', 'laugh': '😂',
  'cry': '😢', 'angry': '😠', 'cool': '😎', 'star': '⭐',
};

/// الدردشة — مكتوبة من الأول.
///
/// القرارات:
/// - مفيش شغل تقيل في build: الرسايل في ليستة واحدة، والقوائم بتتبني على طول.
/// - كل رسالة ليها حالة: مرسلة، بتتبعت، أو فشلت. اللي فشلت بتفضل مكانها
///   ومعاها «إعادة» — الرسالة اللي بتختفي بتبان كأن التطبيق بلعها.
/// - الصور بتتصغّر قبل الرفع، والصوت بيتوقف لوحده عند السقف، والرقم مكتوب
///   للمستخدم قبل ما يسجّل مش بعد ما الرفع يفشل.
/// - الفيديو مش موجود هنا عن قصد: مكانش ليه مسار رفع يقدر ينجح.
class ChatPage extends StatefulWidget {
  const ChatPage({super.key, this.onProfile});
  final VoidCallback? onProfile;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _t = TextEditingController();
  final _scroll = ScrollController();

  List<Map> msgs = [];
  List<Map> outbox = [];       // رسايل فشلت ومستنية إعادة
  bool loading = true;
  String note = '';
  bool sending = false;
  double? uploadPct;

  // صوت
  AudioRecorder? rec;
  Timer? recTimer;
  bool recording = false;
  int recSec = 0;
  final _player = AudioPlayer();
  String? playingId;

  // رد على رسالة
  Map? replyTo;
  bool stickersOpen = false;

  Timer? _poll;
  bool _busyLoad = false;

  // نفس قايمة السيرفر بالحرف (REACTS). لازم تتطابق وإلا السيرفر بيرد bad_emoji.
  static const List<String> kChatReacts = ['👍', '❤️', '😂', '😮', '😢', '🔥'];

  @override
  void initState() {
    super.initState();
    _player.onPlayerComplete.listen((_) { if (mounted) setState(() => playingId = null); });
    _load();
    _loadOutbox().then((_) => _flushOutbox());
    _poll = Timer.periodic(const Duration(seconds: 6), (_) {
      if (recording) return;
      _load(silent: true);
      if (outbox.isNotEmpty) _flushOutbox();   // اللي فشل وقت الأوفلاين بيتبعت لوحده لما النت يرجع
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    recTimer?.cancel();
    rec?.dispose();
    _player.dispose();
    _t.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // ---------- تحميل ----------
  Future<void> _load({bool silent = false}) async {
    if (_busyLoad) return;
    _busyLoad = true;
    try {
      bool cached = false;
      final r = await Api.getCached('/chat', onSource: (c) => cached = c);
      if (!mounted) return;
      final fresh = (r is List)
          ? r.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
          : <Map>[];
      setState(() {
        msgs = fresh;
        loading = false;
        if (cached) note = 'بتقرا من النسخة المحفوظة — النت مش موصل دلوقتي.';
        else if (note.startsWith('بتقرا من النسخة')) note = '';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        loading = false;
        if (!silent) note = Api.offline ? 'مفيش اتصال — الرسايل المحفوظة بس.' : 'مقدرتش أحمّل الدردشة: $e';
      });
    } finally {
      _busyLoad = false;
    }
  }

  /// مفتاح الطابور مربوط بالمستخدم. قبل كده كان مفتاح ثابت واحد، فحساب يقدر يبعت
  /// نص محفوظ بتاع حساب تاني — وده أسوأ غلط ممكن: التطبيق يتكلم باسم حد مش هو.
  String get _outboxKey => 'cache:chat_outbox:${Api.user?['id'] ?? 'anon'}';

  Future<void> _loadOutbox() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_outboxKey);
      if (raw == null || raw.isEmpty) return;
      final list = (jsonDecodeList(raw)).whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      if (mounted) setState(() => outbox = list);
    } catch (_) {}
  }

  bool _flushing = false;

  /// بيحفظ اللي فشل إرساله (صورة/ملف/تسجيل) في الطابور عشان يتبعت لوحده لما النت يرجع.
  /// البايتات بتتكتب في مجلد التطبيق مش في المؤقت: ملفات الاختيار والتسجيل بتتمسح
  /// بعد شوية، فلو خزّنا المسار بس كان المرفق يضيع.
  Future<void> _queueMedia(String kind, String name, String mime, Uint8List bytes, {String caption = ''}) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}/outbox_${DateTime.now().microsecondsSinceEpoch}');
      await f.writeAsBytes(bytes, flush: true);
      final item = {
        'id': 'tmp-${DateTime.now().microsecondsSinceEpoch}',
        'text': caption,
        'at': DateTime.now().millisecondsSinceEpoch,
        'mine': true,
        'name': '${Api.user?['displayName'] ?? Api.user?['name'] ?? ''}',
        'pending': true,
        'media': {'kind': kind, 'name': name, 'mime': mime, 'path': f.path},
      };
      outbox = [...outbox, item];
      await _saveOutbox();
      if (mounted) {
        setState(() => note = 'النت مش موصل — المرفق اتحفظ وهيتابع لوحده لما يرجع.');
      }
    } catch (_) {}
  }

  /// بيبعت اللي في الطابور بالترتيب. قبل كده ما كانش فيه أي حاجة بتفضّي الطابور:
  /// الرسالة كانت تتقال «هتتبعت لما ترجع» وتقعد هناك لحد ما المستخدم يدوس بإيده.
  Future<void> _flushOutbox() async {
    if (_flushing || outbox.isEmpty) return;
    _flushing = true;
    try {
      for (final m in List<Map>.from(outbox)) {
        if (!mounted) break;
        final text = '${m['text'] ?? ''}';
        final sticker = '${m['sticker'] ?? ''}';
        if (text.isEmpty && sticker.isNotEmpty) {
          try {
            await Api.post('/chat', {'sticker': sticker}, const Duration(seconds: 15));
          } catch (e) { break; }
          outbox = outbox.where((x) => x['id'] != m['id']).toList();
          await _saveOutbox();
          continue;
        }
        if (text.isEmpty) {
          outbox = outbox.where((x) => x['id'] != m['id']).toList();
          await _saveOutbox();
          continue;
        }
        final media = (m['media'] is Map) ? Map<String, dynamic>.from(m['media'] as Map) : null;
        if (media != null) {
          final f = File('${media['path'] ?? ''}');
          // قبل أي رفع تاني: لو نفس اسم الملف موجود أصلاً في رسايل السيرفر، يبقى الرفع
          // الأول نجح والرد هو اللي اتقطع — وإعادة الرفع كانت بتعمل رسالة صوتية مكررة
          // تتبعت لوحدها. الاسم فريد لكل تسجيل/صورة، فالتطابق = نفس الملف بالظبط.
          final nm = '${media['name'] ?? ''}';
          if (nm.isNotEmpty && await _alreadySent(nm)) {
            try { await f.delete(); } catch (_) {}
            outbox = outbox.where((x) => x['id'] != m['id']).toList();
            await _saveOutbox();
            continue;
          }
          if (!await f.exists()) {
            // الملف ضاع (مسحه النظام أو المستخدم): منقدرش نبعته، بنشيله بدل ما يفضل عالق
            outbox = outbox.where((x) => x['id'] != m['id']).toList();
            await _saveOutbox();
            continue;
          }
          try {
            final bytes = await f.readAsBytes();
            await Api.upload('${media['kind']}', '${media['name']}', '${media['mime']}', bytes, caption: text);
          } catch (e) {
            break;   // الشبكة لسه واقعة: نكمل بعدين
          }
          try { await f.delete(); } catch (_) {}
          outbox = outbox.where((x) => x['id'] != m['id']).toList();
          await _saveOutbox();
          continue;
        }
        final rep = (m['reply'] is Map) ? '${(m['reply'] as Map)['id'] ?? ''}' : '';
        // نفس الحكاية للنص: لو السيرفر حفظ الرسالة والرد هو اللي ضاع، الإعادة كانت
        // بتبعت نفس الكلام مرتين لشخص تاني — أحرج غلط ممكن في الدردشة.
        if (await _alreadySaid(text, (m['at'] is int) ? m['at'] as int : 0)) {
          outbox = outbox.where((x) => x['id'] != m['id']).toList();
          await _saveOutbox();
          continue;
        }
        try {
          await Api.post('/chat', {'text': text, if (rep.isNotEmpty) 'replyTo': rep}, const Duration(seconds: 20));
        } catch (e) {
          // الشبكة واقعة أو السيرفر رفض: منحاولش الباقي دلوقتي، ونسيب اللي فاضل زي ما هو
          if (Api.isNetworkError(e)) break;
          break;
        }
        outbox = outbox.where((x) => x['id'] != m['id']).toList();
        await _saveOutbox();
      }
      if (mounted) await _load(silent: true);
    } finally {
      _flushing = false;
    }
  }

  /// الملف ده اترفع فعلاً؟ بنقارن الاسم في آخر رسايل السيرفر (من الشبكة، مش الكاش).
  Future<bool> _alreadySent(String name) async {
    try {
      final r = await Api.get('/chat', timeout: const Duration(seconds: 15));
      if (r is! List) return false;
      for (final x in r) {
        if (x is! Map) continue;
        final a = x['att'];
        if (a is Map && '${a['name'] ?? ''}' == name) return true;
      }
    } catch (_) {}
    return false;
  }

  /// النص ده اتبعت مني فعلاً بعد ما دخل الطابور؟ (نافذة ضيقة عشان ما نبلعش رسالة جديدة)
  Future<bool> _alreadySaid(String text, int queuedAt) async {
    if (text.isEmpty || queuedAt <= 0) return false;
    try {
      final r = await Api.get('/chat', timeout: const Duration(seconds: 15));
      if (r is! List) return false;
      final me = Api.user?['id'];
      for (final x in r) {
        if (x is! Map) continue;
        if (me != null && x['userId'] != me) continue;
        if ('${x['text'] ?? ''}' != text) continue;
        final at = x['at'];
        if (at is int && at >= queuedAt - 2000 && at <= queuedAt + 60000) return true;
      }
    } catch (_) {}
    return false;
  }

  Future<void> _saveOutbox() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_outboxKey, jsonEncodeList(outbox));
    } catch (_) {}
  }

  void _jump() {
    if (!_scroll.hasClients) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.animateTo(0, duration: const Duration(milliseconds: 220), curve: Curves.easeOut);
    });
  }

  // ---------- إرسال نص ----------
  Future<void> _sendText() async {
    final text = _t.text.trim();
    if (text.isEmpty || sending) return;
    final rep = replyTo;
    _t.clear();
    setState(() { sending = true; replyTo = null; note = ''; });
    final tmp = {
      'id': 'tmp-${DateTime.now().microsecondsSinceEpoch}',
      'text': text,
      'at': DateTime.now().millisecondsSinceEpoch,
      'mine': true,
      'name': '${Api.user?['displayName'] ?? Api.user?['name'] ?? ''}',
      'pending': true,
      if (rep != null) 'reply': {'id': '${rep['id']}', 'text': '${rep['text'] ?? ''}'},
    };
    setState(() => msgs = [...msgs, tmp]);
    _jump();
    try {
      await Api.post('/chat', {'text': text, if (rep != null) 'replyTo': '${rep['id']}'}, const Duration(seconds: 20));
      await _load(silent: true);
    } catch (e) {
      // مش بنمسحها: بتفضل في الطابور، والمستخدم بيعيد بضغطة.
      // الترتيب مهم: لو المستخدم ساب الشاشة، `setState` بترمي، و`_saveOutbox` اللي بعدها
      // ما كانتش بتتنفّذ — فالرسالة تضيع: لا اتبعتت ولا اتسجلت. بنسجل الأول، وبعدها
      // بنحدّث الشاشة لو لسه موجودة.
      outbox = [...outbox, tmp];
      await _saveOutbox();
      if (!mounted) return;
      setState(() {
        msgs = msgs.where((m) => m['id'] != tmp['id']).toList();
        note = Api.offline ? 'مفيش اتصال — الرسالة اتحفظت وهتتبعت لما ترجع.' : 'مقدرتش أبعت: $e';
      });
    }
    if (mounted) setState(() => sending = false);
  }

  /// مسح رسالة من الطابور المحلي (مش من السيرفر): دي رسالة ما وصلتش أصلاً، فمسحها
  /// محلي بحت — ودي الحاجة اللي ما كانتش موجودة خالص قبل كده.
  Future<void> _dropLocal(Map m) async {
    final ok = await showCupertinoDialog<bool>(
      context: context,
      builder: (d) => CupertinoAlertDialog(
        title: const Text('مسح الرسالة؟'),
        content: const Text('دي رسالة ما اتبعتتش. لو مسحتها مش هترجع.'),
        actions: [
          CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('امسح')),
        ],
      ),
    );
    if (ok != true) return;
    outbox = outbox.where((x) => x['id'] != m['id']).toList();
    await _saveOutbox();
    if (mounted) setState(() {});
  }

  Future<void> _retry(Map m) async {
    setState(() => outbox = outbox.where((x) => x['id'] != m['id']).toList());
    await _saveOutbox();
    _t.text = '${m['text'] ?? ''}';
    await _sendText();
  }

  // ---------- صورة ----------
  Future<XFile?> _pickFile(List<String> ext, String label) async {
    final group = XTypeGroup(label: label, extensions: ext);
    return openFile(acceptedTypeGroups: [group]);
  }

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
      final out = Uint8List.fromList(imgt.encodeJpg(pic, quality: quality));
      return out.length < src.length ? out : src;
    } catch (_) {
      return src;
    }
  }

  Future<void> _sendPhoto() async {
    Uint8List? queued;
    String qName = '';
    try {
      final x = await _pickFile(const ['jpg', 'jpeg', 'png', 'webp', 'gif'], 'صور');
      if (x == null) return;
      final raw = await x.readAsBytes();
      setState(() { uploadPct = 0; note = 'بضغط الصورة...'; });
      var bytes = await _shrink(raw);
      if (bytes.length > 900 * 1024) bytes = await _shrink(raw, maxW: 1000, quality: 62);
      if (bytes.length > kMaxUpload) {
        setState(() { uploadPct = null; note = 'الصورة ${(bytes.length / 1048576).toStringAsFixed(1)} ميجا حتى بعد الضغط والحد ${(kMaxUpload / 1048576).round()} ميجا.'; });
        return;
      }
      setState(() { uploadPct = 0; note = ''; });
      qName = 'photo_${DateTime.now().millisecondsSinceEpoch}.jpg';
      queued = bytes;
      await Api.upload('image', qName, 'image/jpeg', bytes,
          onProgress: (p) { if (mounted) setState(() => uploadPct = p); });
      if (mounted) setState(() => uploadPct = null);
      await _load(silent: true);
      _jump();
    } catch (e) {
      if (queued != null && Api.isNetworkError(e)) {
        await _queueMedia('image', qName, 'image/jpeg', queued!);
        return;
      }
      if (mounted) setState(() { uploadPct = null; note = 'مقدرتش أبعت الصورة: $e'; });
    }
  }

  Future<void> _sendFile() async {
    Uint8List? queued;
    String qName = '', qMime = 'application/octet-stream';
    try {
      final x = await _pickFile(const ['pdf', 'zip', 'txt', 'doc', 'docx', 'apk'], 'ملفات');
      if (x == null) return;
      final bytes = await x.readAsBytes();
      if (bytes.length > kMaxUpload) {
        if (mounted) setState(() => note = 'الملف ${(bytes.length / 1048576).toStringAsFixed(1)} ميجا والحد ${(kMaxUpload / 1048576).round()} ميجا.');
        return;
      }
      setState(() { uploadPct = 0; note = ''; });
      qName = x.name.isEmpty ? 'file' : x.name;
      queued = bytes;
      await Api.upload('file', qName, qMime, bytes,
          onProgress: (p) { if (mounted) setState(() => uploadPct = p); });
      if (mounted) setState(() => uploadPct = null);
      await _load(silent: true);
      _jump();
    } catch (e) {
      if (queued != null && Api.isNetworkError(e)) {
        await _queueMedia('file', qName, qMime, queued!);
        return;
      }
      if (mounted) setState(() { uploadPct = null; note = 'مقدرتش أبعت الملف: $e'; });
    }
  }

  // ---------- صوت ----------
  Future<void> _startRec() async {
    try {
      final r = AudioRecorder();
      if (!await r.hasPermission()) { await r.dispose(); if (mounted) setState(() => note = 'محتاج إذن الميكروفون'); return; }
      final dir = await getTemporaryDirectory();
      await r.start(const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 64000, sampleRate: 44100),
          path: '${dir.path}/vn_${DateTime.now().millisecondsSinceEpoch}.m4a');
      rec = r;
      recSec = 0;
      recTimer?.cancel();
      recTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() => recSec++);
        if (recSec >= kMaxVoiceSecs) _stopRec();
      });
      if (mounted) setState(() { recording = true; note = 'بسجّل — الحد ${(kMaxUpload / 1048576).round()} ميجا، وبعدها بوقف لوحدي.'; });
    } catch (e) {
      if (mounted) setState(() { recording = false; note = 'مقدرتش أسجّل: $e'; });
    }
  }

  Future<void> _stopRec({bool send = true}) async {
    Uint8List? queued;
    String qName = '';
    recTimer?.cancel();
    final r = rec;
    rec = null;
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
        if (mounted) setState(() => note = 'التسجيل ${(bytes.length / 1048576).toStringAsFixed(1)} ميجا والحد ${(kMaxUpload / 1048576).round()} ميجا.');
        return;
      }
      setState(() { uploadPct = 0; note = ''; });
      qName = 'voice_${DateTime.now().millisecondsSinceEpoch}.m4a';
      queued = bytes;
      await Api.upload('audio', qName, 'audio/mp4', bytes,
          onProgress: (p) { if (mounted) setState(() => uploadPct = p); });
      if (mounted) setState(() => uploadPct = null);
      await _load(silent: true);
      _jump();
    } catch (e) {
      if (queued != null && Api.isNetworkError(e)) {
        await _queueMedia('audio', qName, 'audio/mp4', queued!);
        return;
      }
      if (mounted) setState(() { uploadPct = null; note = 'مقدرتش أبعت التسجيل: $e'; });
    }
  }

  // ---------- ملصقات / حذف / رد ----------
  Future<void> _sendSticker(String key) async {
    setState(() => stickersOpen = false);
    try {
      await Api.post('/chat', {'sticker': key}, const Duration(seconds: 15));
      await _load(silent: true);
      _jump();
    } catch (e) {
      if (Api.isNetworkError(e)) {
        // الملصق رسالة صغيرة: بيتحفظ في الطابور زي النص بالظبط
        final item = {
          'id': 'tmp-${DateTime.now().microsecondsSinceEpoch}',
          'text': '', 'at': DateTime.now().millisecondsSinceEpoch, 'mine': true,
          'name': '${Api.user?['displayName'] ?? Api.user?['name'] ?? ''}',
          'pending': true, 'sticker': key,
        };
        outbox = [...outbox, item];
        await _saveOutbox();
        if (mounted) setState(() => note = 'النت مش موصل — الملصق اتحفظ وهيتابع لوحده.');
        return;
      }
      if (mounted) setState(() => note = 'مقدرتش أبعت الملصق: $e');
    }
  }

  Future<void> _delete(Map m) async {
    try {
      await Api.del('/chat/${m['id']}');
      setState(() => msgs = msgs.where((x) => x['id'] != m['id']).toList());
    } catch (e) {
      if (mounted) setState(() => note = 'مقدرتش أمسح: $e');
    }
  }

  /// تفاعل على رسالة: نفس المسار اللي السيرفر بيقبله، وبعدها بنعيد التحميل
  /// عشان العدّاد يظهر فوراً. قبل كده الشاشة الجديدة ما كانتش بتنادي المسار ده
  /// خالص — فالتفاعل كان موجود على السيرفر ومش موجود في التطبيق.
  Future<void> _react(Map m, String emoji) async {
    final id = '${m['id'] ?? ''}';
    if (id.isEmpty || id.startsWith('tmp-')) return;   // رسالة لسه في الطابور
    try {
      await Api.post('/chat/$id/react', {'emoji': emoji}, const Duration(seconds: 15));
      await _load(silent: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => note = Api.offline ? 'مفيش اتصال — التفاعل ما اتبعتش.' : 'مقدرتش أتفاعل: $e');
    }
  }

  /// الاقتباس في الرد: الاسم + الكلام. لو الرسالة صورة/تسجيل/ملصق فالنص فاضي،
  /// والاقتباس كان بيطلع فاضي تماماً — يعني اللي بيرد عليه مش باين خالص.
  String _replyLabel(Map rep) {
    final who = '${rep['name'] ?? ''}'.trim();
    var body = '${rep['text'] ?? ''}'.trim();
    if (body.isEmpty) {
      final id = '${rep['id'] ?? ''}';
      Map orig = const {};
      for (final x in msgs) { if ('${x['id'] ?? ''}' == id) { orig = x; break; } }
      final a = orig['att'];
      final st = '${orig['sticker'] ?? rep['sticker'] ?? ''}';
      if (a is Map) {
        final k = '${a['kind'] ?? ''}';
        body = k == 'image' ? 'صورة' : (k == 'audio' ? 'تسجيل صوتي' : 'ملف');
      } else if (st.isNotEmpty) {
        body = kStickers[st] ?? 'ملصق';
      } else {
        body = 'رسالة';
      }
    }
    return who.isEmpty ? body : '$who: $body';
  }

  void _sheet(Map m) {
    final mine = m['mine'] == true || m['userId'] == Api.user?['id'];
    showCupertinoModalPopup<void>(
      context: context,
      builder: (c) => CupertinoActionSheet(
        // صف الإيموجي فوق على طول: ضغطة واحدة، مش قايمة جوه قايمة
        title: Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            for (final e in kChatReacts)
              GestureDetector(
                onTap: () { Navigator.pop(c); _react(m, e); },
                child: Container(
                  width: 42, height: 42,
                  alignment: Alignment.center,
                  decoration: const BoxDecoration(color: Color(0x22FFFFFF), shape: BoxShape.circle),
                  child: Text(e, style: const TextStyle(fontSize: 21)),
                ),
              ),
          ],
        ),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () { Navigator.pop(c); setState(() => replyTo = m); },
            child: const Text('رد'),
          ),
          CupertinoActionSheetAction(
            onPressed: () async {
              Navigator.pop(c);
              final t = '${m['text'] ?? ''}';
              if (t.isNotEmpty) {
                await Clipboard.setData(ClipboardData(text: t));
                if (mounted) setState(() => note = 'اتنسخ');
              }
            },
            child: const Text('نسخ'),
          ),
          if (mine)
            CupertinoActionSheetAction(
              isDestructiveAction: true,
              onPressed: () { Navigator.pop(c); _delete(m); },
              child: const Text('حذف'),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(onPressed: () => Navigator.pop(c), child: const Text('إلغاء')),
      ),
    );
  }

  // ---------- تشغيل الصوت ----------
  String _fileUrl(Map att) {
    final u = '${att['url'] ?? ''}';
    if (u.isEmpty) return '${Api.base}/api/files/${att['id']}';
    return u.startsWith('http') ? u : '${Api.base}$u';
  }

  Future<void> _play(Map att) async {
    final id = '${att['id']}';
    try {
      if (playingId == id) {
        await _player.stop();
        if (mounted) setState(() => playingId = null);
        return;
      }
      await _player.stop();
      await _player.play(UrlSource(_fileUrl(att)));
      if (mounted) setState(() => playingId = id);
    } catch (e) {
      if (mounted) setState(() => note = 'مقدرتش أشغّل التسجيل: $e');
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
          decoration: BoxDecoration(color: kField, shape: BoxShape.circle),
          child: Text(letter, style: TextStyle(fontSize: size * 0.45, fontWeight: FontWeight.w600)),
        );
    if (a.isEmpty || RegExp(r'^a[1-8]$').hasMatch(a)) return fallback();
    final full = a.startsWith('/') ? '${Api.base}$a' : a;
    if (!full.startsWith('http')) return fallback();
    return ClipOval(
      child: Image.network(full, width: size, height: size, fit: BoxFit.cover,
          headers: Api.authHeaders,
          errorBuilder: (_, __, ___) => fallback(),
          loadingBuilder: (c, w, p) => p == null ? w : fallback()),
    );
  }

  Widget _bubble(Map m, {bool failed = false}) {
    final mine = m['mine'] == true || m['userId'] == Api.user?['id'];
    final att = m['att'] is Map ? Map<String, dynamic>.from(m['att'] as Map) : null;
    final sticker = '${m['sticker'] ?? ''}';
    final text = '${m['text'] ?? ''}';
    // الرسالة اللي في الطابور بتبقى `pending: true` للأبد، وكانت بتتعرض «بيتبعت...»
    // حتى بعد ما فشلت — يعني المستخدم يشوف رسالة بتتبعت من ساعات ومفيش طريقة يمسحها.
    final pending = m['pending'] == true && !failed;
    final rep = m['reply'] is Map ? Map<String, dynamic>.from(m['reply'] as Map) : null;
    final bg = mine ? const Color(0xFF0B5C3B) : kCard;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      child: Row(
        mainAxisAlignment: mine ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (!mine) Padding(padding: const EdgeInsets.only(left: 6), child: _avatarOf(m, 26)),
          Flexible(
            child: GestureDetector(
              onLongPress: (pending || failed) ? null : () => _sheet(m),
              child: Container(
                constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * .76),
                padding: EdgeInsets.all(att != null && att['kind'] == 'image' ? 4 : 10),
                decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(14)),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (!mine)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 3),
                      child: Text('${m['name'] ?? ''}', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: kAccentC)),
                    ),
                  if (rep != null)
                    Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(color: const Color(0x33000000), borderRadius: BorderRadius.circular(8)),
                      child: Text('↩ ${_replyLabel(rep)}', maxLines: 2, overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                    ),
                  if (att != null && att['kind'] == 'image')
                    GestureDetector(
                      onTap: () => launchUrl(Uri.parse(_fileUrl(att)), mode: LaunchMode.externalApplication),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: Image.network(_fileUrl(att), headers: Api.authHeaders,
                            width: 240, fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => const SizedBox(
                                width: 200, height: 90,
                                child: Center(child: Text('الصورة مش متاحة', style: TextStyle(fontSize: 12)))),
                            loadingBuilder: (c, w, p) => p == null
                                ? w
                                : const SizedBox(width: 200, height: 120, child: Center(child: CupertinoActivityIndicator()))),
                      ),
                    ),
                  if (att != null && att['kind'] == 'audio')
                    GestureDetector(
                      onTap: () => _play(att),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(playingId == '${att['id']}' ? CupertinoIcons.stop_circle_fill : CupertinoIcons.play_circle_fill, size: 28),
                        const SizedBox(width: 8),
                        Text(playingId == '${att['id']}' ? 'بيتشغّل...' : 'تسجيل صوتي • ${_kb(att['size'])}',
                            style: const TextStyle(fontSize: 13)),
                      ]),
                    ),
                  if (att != null && att['kind'] != 'image' && att['kind'] != 'audio')
                    GestureDetector(
                      onTap: () => launchUrl(Uri.parse(_fileUrl(att)), mode: LaunchMode.externalApplication),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(CupertinoIcons.doc_fill, size: 24),
                        const SizedBox(width: 8),
                        Flexible(child: Text('${att['name'] ?? 'ملف'} • ${_kb(att['size'])}',
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13))),
                      ]),
                    ),
                  if (sticker.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(kStickers[sticker] ?? '⭐', style: const TextStyle(fontSize: 44)),
                    ),
                  if (text.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(text, style: const TextStyle(fontSize: 15)),
                    ),
                  // عدّاد التفاعلات: السيرفر بيرجّع {إيموجي: عدد} و`mine` إيموجيي أنا.
                  // الشاشة كانت بتستقبلهم وترميهم، فالمستخدم كان بيتفاعل ومش شايف حاجة.
                  if (m['react'] is Map && (m['react'] as Map).isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Wrap(spacing: 6, runSpacing: 4, children: [
                        for (final e in (m['react'] as Map).entries)
                          if ('${e.value}' != '0')
                            GestureDetector(
                              onTap: () => _react(m, '${e.key}'),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: '${m['mine'] ?? ''}' == '${e.key}'
                                      ? kAccentC.withValues(alpha: 0.30)
                                      : const Color(0x22FFFFFF),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text('${e.key} ${e.value}', style: const TextStyle(fontSize: 12)),
                              ),
                            ),
                      ]),
                    ),
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(pending ? 'بيتبعت...' : _time(m['at']),
                        style: const TextStyle(fontSize: 10, color: CupertinoColors.systemGrey)),
                  ),
                ]),
              ),
            ),
          ),
          if (mine) const SizedBox(width: 4),
        ],
      ),
    );
  }

  String _kb(dynamic b) {
    final n = b is num ? b.toInt() : int.tryParse('$b') ?? 0;
    if (n <= 0) return '';
    return n > 1048576 ? '${(n / 1048576).toStringAsFixed(1)} ميجا' : '${(n / 1024).round()} كيلو';
  }

  String _time(dynamic at) {
    final n = at is num ? at.toInt() : int.tryParse('$at') ?? 0;
    if (n <= 0) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(n);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(d.hour)}:${two(d.minute)}';
  }

  Widget _composer() {
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
      decoration: BoxDecoration(color: const Color(0xFF161616), border: Border(top: BorderSide(color: kField.withOpacity(.4)))),
      child: SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (replyTo != null)
            Row(children: [
              const Icon(CupertinoIcons.reply, size: 16),
              const SizedBox(width: 6),
              Expanded(child: Text('رد على: ${_replyLabel(replyTo ?? const {})}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12))),
              CupertinoButton(padding: EdgeInsets.zero, onPressed: () => setState(() => replyTo = null),
                  child: const Icon(CupertinoIcons.xmark_circle_fill, size: 18)),
            ]),
          if (recording)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(children: [
                const Icon(CupertinoIcons.mic_fill, color: CupertinoColors.systemRed, size: 18),
                const SizedBox(width: 8),
                Text('${recSec ~/ 60}:${(recSec % 60).toString().padLeft(2, '0')} / ${kMaxVoiceSecs ~/ 60}:00',
                    style: const TextStyle(fontSize: 13)),
                const Spacer(),
                CupertinoButton(padding: EdgeInsets.zero, onPressed: () => _stopRec(send: false),
                    child: const Text('إلغاء')),
                CupertinoButton(padding: EdgeInsets.zero, onPressed: _stopRec, child: const Text('إرسال')),
              ]),
            ),
          if (uploadPct != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: SizedBox(
                  height: 5,
                  child: LinearProgressIndicator(value: uploadPct!.clamp(0.0, 1.0), minHeight: 5),
                ),
              ),
            ),
          if (stickersOpen)
            SizedBox(
              height: 56,
              child: ListView(scrollDirection: Axis.horizontal, children: [
                for (final e in kStickers.entries)
                  CupertinoButton(onPressed: () => _sendSticker(e.key), child: Text(e.value, style: const TextStyle(fontSize: 26))),
              ]),
            ),
          Row(children: [
            CupertinoButton(padding: const EdgeInsets.all(4), onPressed: () => setState(() => stickersOpen = !stickersOpen),
                child: const Icon(CupertinoIcons.smiley_fill, size: 26)),
            CupertinoButton(padding: const EdgeInsets.all(4), onPressed: _sendPhoto, child: const Icon(CupertinoIcons.photo_fill, size: 26)),
            CupertinoButton(padding: const EdgeInsets.all(4), onPressed: _sendFile, child: const Icon(CupertinoIcons.paperclip, size: 26)),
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
              padding: const EdgeInsets.all(4),
              onPressed: recording ? () => _stopRec() : _startRec,
              child: Icon(recording ? CupertinoIcons.stop_circle_fill : CupertinoIcons.mic_fill, size: 26,
                  color: recording ? CupertinoColors.systemRed : null),
            ),
            CupertinoButton(padding: const EdgeInsets.all(4), onPressed: _sendText,
                child: const Icon(CupertinoIcons.arrow_up_circle_fill, size: 30)),
          ]),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext c) {
    final rows = [...msgs, ...outbox];
    return CupertinoPageScaffold(
      backgroundColor: CupertinoColors.black,
      navigationBar: CupertinoNavigationBar(
        backgroundColor: const Color(0xFF161616),
        middle: const Text('الدردشة'),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          CupertinoButton(padding: EdgeInsets.zero, onPressed: widget.onProfile ?? () {},
              child: _avatarOf({'avatar': '${Api.user?['avatar'] ?? ''}', 'name': '${Api.user?['name'] ?? ''}'}, 26)),
          CupertinoButton(padding: EdgeInsets.zero, onPressed: () => _load(), child: const Icon(CupertinoIcons.refresh)),
        ]),
      ),
      child: Column(children: [
        if (note.isNotEmpty)
          GestureDetector(
            onTap: () => setState(() => note = ''),
            child: Container(
              width: double.infinity,
              color: kRedC.withOpacity(.16),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Text(note, style: const TextStyle(fontSize: 12)),
            ),
          ),
        Expanded(
          child: loading
              ? const Center(child: CupertinoActivityIndicator())
              : rows.isEmpty
                  ? const Center(child: Text('مفيش رسايل لسه', style: TextStyle(color: CupertinoColors.systemGrey)))
                  : ListView.builder(
                      controller: _scroll,
                      reverse: true,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      itemCount: rows.length,
                      itemBuilder: (_, i) {
                        final m = rows[rows.length - 1 - i];
                        final failed = outbox.any((x) => x['id'] == m['id']);
                        if (!failed) return _bubble(m);
                        return Column(children: [
                          _bubble(m, failed: true),
                          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                            CupertinoButton(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              onPressed: () => _retry(m),
                              child: const Text('إرسال تاني', style: TextStyle(fontSize: 12, color: kAccentC)),
                            ),
                            CupertinoButton(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              onPressed: () => _dropLocal(m),
                              child: const Text('امسح', style: TextStyle(fontSize: 12, color: kRedC)),
                            ),
                          ]),
                        ]);
                      },
                    ),
        ),
        _composer(),
      ]),
    );
  }
}

// ---------- JSON helpers صغيرة (بدون مكتبات زيادة) ----------
List jsonDecodeList(String s) {
  try {
    final v = jsonDecode(s);
    return v is List ? v : const [];
  } catch (_) {
    return const [];
  }
}

String jsonEncodeList(List v) {
  try {
    return jsonEncode(v);
  } catch (_) {
    return '[]';
  }
}
