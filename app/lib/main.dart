import 'dart:async';
import 'dart:io';
import 'package:flutter/cupertino.dart' hide Text;
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'api.dart';
import 'l10n.dart';
import 'linkparse.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:file_selector/file_selector.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

const kAccent = Color(0xFF0A84FF);
const kGreen = Color(0xFF30D158);
const kRed = Color(0xFFFF453A);

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Api.load();
  await Settings.load();
  runApp(const ShadowApp());
}

class ShadowApp extends StatefulWidget {
  const ShadowApp({super.key});
  @override
  State<ShadowApp> createState() => _ShadowAppState();
}

class _ShadowAppState extends State<ShadowApp> with WidgetsBindingObserver {
  @override
  void initState() { super.initState(); WidgetsBinding.instance.addObserver(this); }
  @override
  void dispose() { WidgetsBinding.instance.removeObserver(this); super.dispose(); }
  @override
  void didChangePlatformBrightness() { if (Settings.mode == 'system') Settings.rev.value++; }

  @override
  Widget build(BuildContext c) => ValueListenableBuilder<int>(
        valueListenable: Settings.rev,
        builder: (_, rev, __) => CupertinoApp(
          key: ValueKey(rev),
          title: 'Shadow Tunnel Plus',
          debugShowCheckedModeBanner: false,
          theme: CupertinoThemeData(
              brightness: Settings.mode == 'system' ? null : (Settings.mode == 'dark' ? Brightness.dark : Brightness.light),
              primaryColor: kAccent),
          builder: (ctx, child) => Directionality(
              textDirection: Settings.lang == 'ar' ? TextDirection.rtl : TextDirection.ltr, child: child!),
          home: const Splash(),
          onUnknownRoute: (_) => CupertinoPageRoute(builder: (_) => const Splash()),
        ),
      );
}

// ---------- helpers ----------
Future<void> toast(BuildContext c, String m) => showCupertinoDialog(
    context: c,
    builder: (d) => CupertinoAlertDialog(
        content: Text(m.replaceFirst('Exception: ', '')), actions: [CupertinoDialogAction(child: const Text('حسناً'), onPressed: () => Navigator.pop(d))]));

Future<T?> sheet<T>(BuildContext c, String title, List<MapEntry<String, T>> opts, {String? danger}) =>
    showCupertinoModalPopup<T>(
        context: c,
        builder: (d) => CupertinoActionSheet(
              title: Text(title),
              actions: [for (final o in opts) CupertinoActionSheetAction(onPressed: () => Navigator.pop(d, o.value), child: Text(o.key))],
              cancelButton: CupertinoActionSheetAction(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
            ));

Widget card(Widget child, {EdgeInsets pad = const EdgeInsets.all(14)}) => Container(
    margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
    padding: pad,
    decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(14)),
    child: child);

Widget bgImage(String name, {double dim = .65}) => Stack(fit: StackFit.expand, children: [
      Image.asset('assets/images/$name', fit: BoxFit.cover),
      Container(color: dim < 0 ? null : (Settings.isDark ? CupertinoColors.black.withOpacity(dim) : CupertinoColors.white.withOpacity(.9))),
    ]);

String fmt(Duration d) =>
    '${d.inHours.toString().padLeft(2, '0')}:${(d.inMinutes % 60).toString().padLeft(2, '0')}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

// ---------- Splash ----------
class Splash extends StatefulWidget {
  const Splash({super.key});
  @override
  State<Splash> createState() => _SplashState();
}

class _SplashState extends State<Splash> {
  @override
  void initState() { super.initState(); _init(); }
  Future<void> _init() async {
    Widget next = const LoginPage();
    if (Api.token != null) {
      try {
        final r = await Api.get('/me');
        Api.user = Map<String, dynamic>.from(r['user']);
        next = const HomePage();
      } catch (_) {}
    }
    if (mounted) Navigator.pushReplacement(context, CupertinoPageRoute(builder: (_) => next));
  }
  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
      backgroundColor: CupertinoColors.black,
      child: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
        Image.asset('assets/images/poster.jpg', width: 280),
        const SizedBox(height: 18),
        const CupertinoActivityIndicator(radius: 14, color: CupertinoColors.white),
      ])));
}

// ---------- Login (تسجيل دخول بالتليجرام فقط) ----------
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> with WidgetsBindingObserver {
  final url = TextEditingController(text: Api.base);
  bool busy = false, done = false, checking = false;
  String? code;
  Timer? timer;

  @override
  void initState() { super.initState(); WidgetsBinding.instance.addObserver(this); }

  @override
  void dispose() { WidgetsBinding.instance.removeObserver(this); timer?.cancel(); super.dispose(); }

  // أول ما المستخدم يرجع من تليجرام للتطبيق نفحص التحقق فوراً
  @override
  void didChangeAppLifecycleState(AppLifecycleState st) { if (st == AppLifecycleState.resumed) _check(); }

  void _stop() { timer?.cancel(); code = null; if (mounted) setState(() => busy = false); }

  Future<void> _check() async {
    if (code == null || done || checking) return;
    checking = true;
    try {
      final r = await Api.get('/auth/status/$code');
      if (r['verified'] == true && !done) {
        done = true; timer?.cancel();
        Api.token = r['token'];
        Api.user = Map<String, dynamic>.from(r['user']);
        await Api.save();
        if (mounted) Navigator.pushReplacement(context, CupertinoPageRoute(builder: (_) => const HomePage()));
      }
    } catch (e) {
      if (done) { checking = false; return; }
      final m = '$e';
      if (m.contains('banned')) { _stop(); if (mounted) toast(context, 'حسابك محظور'); }
      else if (m.contains('expired')) { _stop(); if (mounted) toast(context, 'انتهت المهلة، جرب تاني'); }
    }
    checking = false;
  }

  Future<void> telegram() async {
    Api.base = url.text.trim().replaceAll(RegExp(r'/+$'), '');
    setState(() => busy = true);
    try {
      final s = await Api.post('/auth/start');
      code = s['code'];
      await launchUrl(Uri.parse(s['botLink']), mode: LaunchMode.externalApplication);
      timer?.cancel();
      timer = Timer.periodic(const Duration(seconds: 2), (_) => _check());
    } catch (e) {
      setState(() => busy = false);
      toast(context, 'مقدرتش أتصل بالسيرفر: $e');
    }
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        backgroundColor: CupertinoColors.black,
        child: Stack(fit: StackFit.expand, children: [
          bgImage('moon.jpg', dim: .45),
          DefaultTextStyle(
            style: CupertinoTheme.of(c).textTheme.textStyle.copyWith(color: CupertinoColors.white),
            child: SafeArea(
            child: ListView(padding: const EdgeInsets.all(24), children: [
              const SizedBox(height: 50),
              Center(child: ClipRRect(borderRadius: BorderRadius.circular(26), child: Image.asset('assets/images/logo.png', width: 104, height: 104))),
              const SizedBox(height: 16),
              const Center(child: Text('Shadow Tunnel Plus', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w700))),
              const SizedBox(height: 4),
              const Center(child: Text('اتصال آمن وسريع', style: TextStyle(color: CupertinoColors.systemGrey))),
              const SizedBox(height: 90),
              CupertinoButton.filled(
                  onPressed: busy ? null : telegram,
                  child: busy
                      ? const Row(mainAxisAlignment: MainAxisAlignment.center, children: [CupertinoActivityIndicator(), SizedBox(width: 10), Text('في انتظار التحقق من تليجرام...')])
                      : const Row(mainAxisAlignment: MainAxisAlignment.center, children: [Icon(CupertinoIcons.paperplane_fill, size: 18), SizedBox(width: 8), Text('تسجيل دخول بالتليجرام')])),
              if (busy) CupertinoButton(onPressed: _stop, child: const Text('إلغاء')),
              const SizedBox(height: 40),
              CupertinoTextField(controller: url, placeholder: tr('عنوان السيرفر'), padding: const EdgeInsets.all(12),
                  style: const TextStyle(fontSize: 13, color: CupertinoColors.white), decoration: BoxDecoration(color: const Color(0x66000000), borderRadius: BorderRadius.circular(10))),
            ]),
          )),
        ]),
      );
}

// ---------- Home (Tab bar) ----------
class HomePage extends StatelessWidget {
  const HomePage({super.key});
  @override
  Widget build(BuildContext c) => CupertinoTabScaffold(
        tabBar: CupertinoTabBar(items: [
          BottomNavigationBarItem(icon: Icon(CupertinoIcons.power), label: tr('اتصال')),
          BottomNavigationBarItem(icon: Icon(CupertinoIcons.chat_bubble_2_fill), label: tr('الدردشة')),
          if (Api.isAdmin) BottomNavigationBarItem(icon: Icon(CupertinoIcons.gear_alt_fill), label: tr('الأدمين')),
        ]),
        tabBuilder: (ctx, i) => CupertinoTabView(builder: (_) => [const ConnectPage(), const ChatPage(), const AdminPage()][i]),
      );
}

// ---------- Connect ----------
class ConnectPage extends StatefulWidget {
  const ConnectPage({super.key});
  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  static const ch = MethodChannel('shadow/vpn');
  List configs = [], servers = [];
  Map? cfg, srv;
  final Map<String, int?> pings = {};
  String ann = '';
  bool connected = false, busy = false;
  Timer? tick;
  final sw = Stopwatch();

  Timer? auto;
  @override
  void initState() { super.initState(); load(); auto = Timer.periodic(const Duration(seconds: 20), (_) { if (!connected && !busy) load(); }); }
  @override
  void dispose() { tick?.cancel(); auto?.cancel(); super.dispose(); }

  List get _filtered => srv == null
      ? configs
      : configs.where((c) => c['serverId'] == null || c['serverId'] == '' || c['serverId'] == srv!['id']).toList();

  Future<void> load() async {
    try {
      final prevSrv = srv?['id'], prevCfg = cfg?['id'];
      final r = await Future.wait([Api.get('/configs'), Api.get('/servers'), Api.get('/announcement')]);
      if (!mounted) return;
      setState(() {
        configs = r[0]; servers = r[1]; ann = (r[2]['announcement'] ?? '').toString();
        srv = servers.cast<Map?>().firstWhere((x) => x!['id'] == prevSrv, orElse: () => servers.isNotEmpty ? servers.first as Map : null);
        final f = _filtered;
        cfg = f.cast<Map?>().firstWhere((x) => x!['id'] == prevCfg, orElse: () => f.isNotEmpty ? f.first as Map : null);
      });
      for (final s in servers) { _ping(s); }
    } catch (e) { if (mounted) toast(context, 'فشل التحميل: $e'); }
  }

  Future<void> _ping(Map s) async {
    final t = Stopwatch()..start();
    int? ms;
    try {
      final sock = await Socket.connect(s['address'], int.tryParse('${s['port']}') ?? 443, timeout: const Duration(seconds: 3));
      sock.destroy(); ms = t.elapsedMilliseconds;
    } catch (_) {}
    if (mounted) setState(() => pings['${s['id']}'] = ms ?? -1);
  }

  Future<void> toggle() async {
    if (cfg == null) return toast(context, 'اختار ملف الأول');
    setState(() => busy = true);
    try {
      if (connected) { await ch.invokeMethod('disconnect'); _set(false); }
      else { await ch.invokeMethod('connect', {'link': cfg!['link'], 'server': srv?['address']}); _set(true); }
    } on MissingPluginException {
      _set(!connected);
      if (mounted) toast(context, 'وضع محاكاة: النواة مش مربوطة على الجهاز ده');
    } on PlatformException catch (e) {
      if (mounted) toast(context, e.message ?? 'خطأ');
    } catch (e) { if (mounted) toast(context, '$e'); }
    if (mounted) setState(() => busy = false);
  }

  void _set(bool v) {
    connected = v; tick?.cancel();
    if (v) { sw..reset()..start(); tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {})); }
    else { sw.stop(); }
  }

  Widget _row(IconData i, String t, String v, VoidCallback? f, {Widget? extra}) => CupertinoListTile(
        leading: Icon(i, color: kAccent), title: Text(t), additionalInfo: Text(v, overflow: TextOverflow.ellipsis),
        trailing: extra ?? const CupertinoListTileChevron(), onTap: f);

  @override
  Widget build(BuildContext c) {
    final col = connected ? kGreen : kAccent;
    final p = srv == null ? null : pings['${srv!['id']}'];
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: const Text('Shadow Tunnel'),
        leading: CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.gear), onPressed: () => Navigator.of(context).push(CupertinoPageRoute(builder: (_) => const PrefsPage()))),
        trailing: CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.square_arrow_left),
            onPressed: () { Api.token = null; Api.save(); Navigator.of(context, rootNavigator: true).pushReplacement(CupertinoPageRoute(builder: (_) => const LoginPage())); }),
      ),
      child: Stack(children: [Positioned.fill(child: bgImage('wallpaper.jpg', dim: .72)), SafeArea(child: CustomScrollView(physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()), slivers: [
        CupertinoSliverRefreshControl(onRefresh: load),
        SliverList(delegate: SliverChildListDelegate([
          if (ann.isNotEmpty) card(Row(children: [const Icon(CupertinoIcons.speaker_2_fill, color: kAccent), const SizedBox(width: 10), Expanded(child: Text(ann))])),
          CupertinoListSection.insetGrouped(children: [
            _row(CupertinoIcons.doc_text, 'الملف', cfg?['name'] ?? 'اختر', connected ? null : () async {
              await load();
              if (_filtered.isEmpty) return;
              final r = await sheet<Map>(context, 'اختر الملف', [for (final x in _filtered) MapEntry('${x['name']} • ${x['category'] ?? ''}', x as Map)]);
              if (r != null) setState(() => cfg = r);
            }),
            _row(CupertinoIcons.cloud, 'السيرفرات', srv?['name'] ?? 'اختر', connected ? null : () async {
              await load();
              if (servers.isEmpty) return;
              final r = await sheet<Map>(context, 'اختر السيرفر', [
                for (final x in servers) MapEntry('${x['name']}  ${pings['${x['id']}'] == null ? '…' : (pings['${x['id']}']! < 0 ? '✕' : '${pings['${x['id']}']}ms')}', x as Map)]);
              if (r != null) setState(() { srv = r; cfg = _filtered.isNotEmpty ? _filtered.first : null; });
            }, extra: Text(p == null ? '' : (p < 0 ? 'غير متاح' : '$p ms'),
                style: TextStyle(color: p == null || p < 0 ? kRed : kGreen, fontSize: 13))),
          ]),
          const SizedBox(height: 40),
          Center(child: GestureDetector(
            onTap: busy ? null : toggle,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 350),
              width: 176, height: 176,
              decoration: BoxDecoration(shape: BoxShape.circle,
                  gradient: LinearGradient(colors: [col, col.withOpacity(.65)], begin: Alignment.topLeft, end: Alignment.bottomRight),
                  boxShadow: [BoxShadow(color: col.withOpacity(.5), blurRadius: 36, spreadRadius: 2)]),
              child: Center(child: busy
                  ? const CupertinoActivityIndicator(radius: 18, color: CupertinoColors.white)
                  : Column(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(CupertinoIcons.power, size: 54, color: CupertinoColors.white),
                      const SizedBox(height: 6),
                      Text(connected ? 'Disconnect' : 'Connect', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: CupertinoColors.white)),
                    ])),
            ),
          )),
          const SizedBox(height: 22),
          Center(child: Text(connected ? '${tr('متصل')}  •  ${fmt(sw.elapsed)}' : 'غير متصل',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: connected ? kGreen : CupertinoColors.systemGrey))),
        ])),
      ]))]),
    );
  }
}

// ---------- Chat (نص + صور + ملفات + تسجيل صوت) ----------
class ChatPage extends StatefulWidget {
  const ChatPage({super.key});
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  List msgs = [];
  final t = TextEditingController();
  Timer? timer, recTimer;
  final rec = AudioRecorder();
  final player = AudioPlayer();
  bool recording = false, sending = false;
  int recSec = 0;
  String? playingId;

  @override
  void initState() {
    super.initState();
    load();
    timer = Timer.periodic(const Duration(seconds: 4), (_) => load());
    t.addListener(() { if (mounted) setState(() {}); });
    player.onPlayerComplete.listen((_) { if (mounted) setState(() => playingId = null); });
  }

  @override
  void dispose() {
    timer?.cancel();
    recTimer?.cancel();
    rec.dispose();
    player.dispose();
    super.dispose();
  }

  Future<void> load() async { try { final r = await Api.get('/chat'); if (mounted) setState(() => msgs = r); } catch (_) {} }

  Future<void> send() async {
    final m = t.text.trim(); if (m.isEmpty) return; t.clear();
    try { await Api.post('/chat', {'text': m}); load(); } catch (e) { if (mounted) toast(context, '$e'); }
  }

  String _mime(String n) {
    final e = n.split('.').last.toLowerCase();
    const m = {'jpg': 'image/jpeg', 'jpeg': 'image/jpeg', 'png': 'image/png', 'gif': 'image/gif', 'webp': 'image/webp',
      'mp4': 'video/mp4', 'mov': 'video/quicktime', 'pdf': 'application/pdf', 'm4a': 'audio/mp4', 'mp3': 'audio/mpeg',
      'zip': 'application/zip', 'txt': 'text/plain'};
    return m[e] ?? 'application/octet-stream';
  }

  String _size(dynamic n) {
    final b = (n as num?)?.toInt() ?? 0;
    return b > 1048576 ? '${(b / 1048576).toStringAsFixed(1)} MB' : '${(b / 1024).toStringAsFixed(0)} KB';
  }

  Future<void> _upload(String kind, String name, String mime, List<int> bytes) async {
    if (bytes.length > 15 * 1024 * 1024) { if (mounted) toast(context, 'الحد الأقصى للملف 15 ميجا'); return; }
    setState(() => sending = true);
    try { await Api.upload(kind, name, mime, bytes, caption: t.text.trim()); t.clear(); await load(); }
    catch (e) { if (mounted) toast(context, 'فشل الرفع: $e'); }
    if (mounted) setState(() => sending = false);
  }

  Future<void> pick(String type, String kind) async {
    try {
      final groups = type == 'image'
          ? [const XTypeGroup(label: 'images', mimeTypes: ['image/*'])]
          : (type == 'video' ? [const XTypeGroup(label: 'videos', mimeTypes: ['video/*'])] : <XTypeGroup>[]);
      final f = await openFile(acceptedTypeGroups: groups);
      if (f == null) return;
      final bytes = await f.readAsBytes();
      await _upload(kind, f.name, _mime(f.name), bytes);
    } catch (e) { if (mounted) toast(context, 'خطأ: $e'); }
  }

  Future<void> attach() async {
    final v = await sheet<String>(context, 'إرفاق', const [MapEntry('صورة', 'image'), MapEntry('فيديو', 'video'), MapEntry('ملف', 'file')]);
    if (v == 'image') pick('image', 'image');
    if (v == 'video') pick('video', 'file');
    if (v == 'file') pick('any', 'file');
  }

  Future<void> toggleRec() async {
    try {
      if (recording) {
        recTimer?.cancel();
        final p = await rec.stop();
        setState(() => recording = false);
        if (p == null) return;
        final bytes = await File(p).readAsBytes();
        await _upload('audio', 'voice_${DateTime.now().millisecondsSinceEpoch}.m4a', 'audio/mp4', bytes);
        return;
      }
      if (!await rec.hasPermission()) { if (mounted) toast(context, 'محتاج إذن الميكروفون'); return; }
      final dir = await getTemporaryDirectory();
      await rec.start(const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 32000, sampleRate: 22050),
          path: '${dir.path}/vn_${DateTime.now().millisecondsSinceEpoch}.m4a');
      recSec = 0;
      recTimer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() => recSec++));
      setState(() => recording = true);
    } catch (e) { setState(() => recording = false); if (mounted) toast(context, 'خطأ: $e'); }
  }

  Future<void> _play(Map a) async {
    try {
      if (playingId == a['id']) { await player.stop(); setState(() => playingId = null); return; }
      final bytes = await Api.fileBytes('${a['id']}');
      await player.stop();
      await player.play(BytesSource(bytes));
      setState(() => playingId = '${a['id']}');
    } catch (e) { if (mounted) toast(context, '$e'); }
  }

  Future<void> _open(Map a) async {
    try {
      final bytes = await Api.fileBytes('${a['id']}');
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}/${a['name']}');
      await f.writeAsBytes(bytes);
      await OpenFilex.open(f.path);
    } catch (e) { if (mounted) toast(context, '$e'); }
  }

  Widget _att(Map m) {
    final a = Map<String, dynamic>.from(m['att']);
    final url = '${Api.base}/api/files/${a['id']}';
    if (a['kind'] == 'image') {
      return GestureDetector(
        onTap: () => Navigator.of(context).push(CupertinoPageRoute(builder: (_) => ImageViewPage(url: url))),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.network(url, headers: Api.authHeaders, width: 220, fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const SizedBox(width: 220, height: 80, child: Icon(CupertinoIcons.photo))),
        ),
      );
    }
    if (a['kind'] == 'audio') {
      final playing = playingId == a['id'];
      return GestureDetector(
        onTap: () => _play(a),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(playing ? CupertinoIcons.pause_circle_fill : CupertinoIcons.play_circle_fill, size: 36),
          const SizedBox(width: 8),
          const Text('رسالة صوتية'),
        ]),
      );
    }
    return GestureDetector(
      onTap: () => _open(a),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        const Icon(CupertinoIcons.doc_fill),
        const SizedBox(width: 8),
        Flexible(child: Text('${a['name']} • ${_size(a['size'])}', maxLines: 2, overflow: TextOverflow.ellipsis)),
      ]),
    );
  }

  @override
  Widget build(BuildContext c) {
    final hasText = t.text.trim().isNotEmpty;
    return CupertinoPageScaffold(
      navigationBar: const CupertinoNavigationBar(middle: Text('الدردشة')),
      child: SafeArea(child: Column(children: [
        Expanded(child: ListView.builder(
          reverse: true, padding: const EdgeInsets.all(12), itemCount: msgs.length,
          itemBuilder: (_, i) {
            final m = msgs[msgs.length - 1 - i];
            final mine = m['userId'] == Api.user?['id'];
            final text = '${m['text'] ?? ''}';
            return Align(
              alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
              child: GestureDetector(
                onLongPress: () async { try { await Api.del('/chat/${m['id']}'); load(); } catch (_) { toast(context, 'مش مسموح'); } },
                child: Container(
                  margin: const EdgeInsets.symmetric(vertical: 3), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * .75),
                  decoration: BoxDecoration(color: mine ? kAccent : kCard, borderRadius: BorderRadius.circular(18)),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    if (!mine) Text('${m['name']}${m['role'] == 'admin' ? ' 👑' : ''}', style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                    if (m['att'] != null) _att(m),
                    if (text.isNotEmpty) Padding(padding: EdgeInsets.only(top: m['att'] != null ? 6 : 0), child: Text(text, style: const TextStyle(fontSize: 16))),
                  ]),
                ),
              ),
            );
          },
        )),
        if (sending) const Padding(padding: EdgeInsets.all(6), child: CupertinoActivityIndicator()),
        Container(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 8), color: kCard,
          child: Row(children: [
            CupertinoButton(padding: EdgeInsets.zero, onPressed: recording || sending ? null : attach, child: const Icon(CupertinoIcons.paperclip, size: 26)),
            Expanded(child: recording
                ? Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                    decoration: BoxDecoration(color: kField, borderRadius: BorderRadius.circular(20)),
                    child: Row(children: [
                      const Icon(CupertinoIcons.circle_fill, color: kRed, size: 12),
                      const SizedBox(width: 8),
                      Text('${recSec ~/ 60}:${(recSec % 60).toString().padLeft(2, '0')}'),
                      const SizedBox(width: 10),
                      const Expanded(child: Text('اضغط للإيقاف والإرسال', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey))),
                    ]))
                : CupertinoTextField(controller: t, placeholder: tr('اكتب رسالة...'), onSubmitted: (_) => send(),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10), decoration: BoxDecoration(color: kField, borderRadius: BorderRadius.circular(20)))),
            if (hasText && !recording)
              CupertinoButton(padding: const EdgeInsets.only(right: 4), onPressed: send, child: const Icon(CupertinoIcons.arrow_up_circle_fill, size: 34))
            else
              CupertinoButton(padding: const EdgeInsets.only(right: 4), onPressed: sending ? null : toggleRec,
                  child: Icon(recording ? CupertinoIcons.stop_circle_fill : CupertinoIcons.mic_circle_fill, size: 34, color: recording ? kRed : kAccent)),
          ]),
        ),
      ])),
    );
  }
}

class ImageViewPage extends StatelessWidget {
  final String url;
  const ImageViewPage({super.key, required this.url});
  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        backgroundColor: CupertinoColors.black,
        navigationBar: const CupertinoNavigationBar(),
        child: SafeArea(child: InteractiveViewer(child: Center(child: Image.network(url, headers: Api.authHeaders)))),
      );
}

// ---------- Admin ----------
class AdminPage extends StatefulWidget {
  const AdminPage({super.key});
  @override
  State<AdminPage> createState() => _AdminPageState();
}

class _AdminPageState extends State<AdminPage> {
  int tab = 0;
  @override
  Widget build(BuildContext c) {
    final tabs = <String, Widget>{
      'إحصاء': const StatsTab(), 'كونفج': const ConfigsTab(), 'سيرفر': const ServersTab(), 'أعضاء': const UsersTab(),
      if (Api.user?['isOwner'] == true) 'أدمنية': const AdminsTab(),
      'إعدادات': const SettingsTab(),
    };
    final names = tabs.keys.toList();
    if (tab >= names.length) tab = 0;
    return CupertinoPageScaffold(
      navigationBar: const CupertinoNavigationBar(middle: Text('لوحة الأدمين')),
      child: SafeArea(child: Column(children: [
        Padding(padding: const EdgeInsets.all(12), child: CupertinoSlidingSegmentedControl<int>(
          groupValue: tab, onValueChanged: (v) => setState(() => tab = v ?? 0),
          children: {for (var i = 0; i < names.length; i++) i: Text(names[i], style: const TextStyle(fontSize: 11))},
        )),
        Expanded(child: KeyedSubtree(key: ValueKey(tab), child: tabs.values.elementAt(tab))),
      ])),
    );
  }
}

class StatsTab extends StatefulWidget { const StatsTab({super.key}); @override State<StatsTab> createState() => _StatsTabState(); }
class _StatsTabState extends State<StatsTab> {
  Map s = {};
  @override
  void initState() { super.initState(); Api.get('/admin/stats').then((r) { if (mounted) setState(() => s = r); }); }
  @override
  Widget build(BuildContext c) {
    const items = [
      ['users', 'المستخدمين', CupertinoIcons.person_2_fill], ['online', 'أونلاين', CupertinoIcons.dot_radiowaves_left_right],
      ['admins', 'الأدمنية', CupertinoIcons.star_fill], ['banned', 'المحظورين', CupertinoIcons.nosign],
      ['configs', 'الكونفجات', CupertinoIcons.doc_text_fill], ['servers', 'السيرفرات', CupertinoIcons.cloud_fill],
    ];
    return GridView.count(crossAxisCount: 2, padding: const EdgeInsets.all(14), crossAxisSpacing: 12, mainAxisSpacing: 12, childAspectRatio: 1.35, children: [
      for (final it in items)
        Container(
          decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(16)),
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(it[2] as IconData, color: kAccent), const SizedBox(height: 4),
            Text('${s[it[0]] ?? '-'}', style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w700)),
            Text(it[1] as String, style: const TextStyle(color: CupertinoColors.systemGrey, fontSize: 13)),
          ]),
        ),
    ]);
  }
}

class CrudList extends StatefulWidget {
  final String path, addLabel;
  final String Function(Map) title, sub;
  final List<List<String>> fields; // [key,label,default]
  final String? dropdownKey; final List<String>? dropdownValues;
  final bool copyLink;
  const CrudList({super.key, required this.path, required this.title, required this.sub, required this.fields,
      this.dropdownKey, this.dropdownValues, this.addLabel = 'إضافة', this.copyLink = false});
  @override
  State<CrudList> createState() => _CrudListState();
}

class _CrudListState extends State<CrudList> {
  List items = [];
  @override
  void initState() { super.initState(); load(); }
  Future<void> load() async { try { final r = await Api.get(widget.path); if (mounted) setState(() => items = r); } catch (e) { if (mounted) toast(context, '$e'); } }

  Future<void> add() async {
    final ctl = {for (final f in widget.fields) f[0]: TextEditingController(text: f[2])};
    String dd = widget.dropdownValues?.first ?? '';
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => StatefulBuilder(builder: (_, set) => CupertinoAlertDialog(
      title: Text(widget.addLabel),
      content: SizedBox(height: 300, child: SingleChildScrollView(child: Column(children: [
        const SizedBox(height: 10),
        if (widget.dropdownKey != null) CupertinoSlidingSegmentedControl<String>(
            groupValue: dd, onValueChanged: (v) => set(() => dd = v ?? dd),
            children: {for (final v in widget.dropdownValues!) v: Text(v, style: const TextStyle(fontSize: 12))}),
        for (final f in widget.fields) Padding(padding: const EdgeInsets.only(top: 8), child: CupertinoTextField(controller: ctl[f[0]], placeholder: tr(f[1]))),
      ]))),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
        CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('حفظ')),
      ],
    )));
    if (ok != true) return;
    final body = {for (final e in ctl.entries) e.key: e.value.text.trim(), if (widget.dropdownKey != null) widget.dropdownKey!: dd};
    try { await Api.post(widget.path, body); load(); } catch (e) { if (mounted) toast(context, '$e'); }
  }

  @override
  Widget build(BuildContext c) => ListView(children: [
        Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: CupertinoButton.filled(padding: const EdgeInsets.symmetric(vertical: 10),
            onPressed: add, child: Text('+ ${widget.addLabel}'))),
        const SizedBox(height: 8),
        if (items.isEmpty) const Padding(padding: EdgeInsets.all(30), child: Center(child: Text('لا يوجد عناصر', style: TextStyle(color: CupertinoColors.systemGrey)))),
        CupertinoListSection.insetGrouped(children: [
          for (final it in items)
            Dismissible(
              key: ValueKey(it['id']), direction: DismissDirection.endToStart,
              background: Container(color: kRed, alignment: Alignment.centerLeft, padding: const EdgeInsets.only(left: 20), child: const Icon(CupertinoIcons.delete, color: CupertinoColors.white)),
              onDismissed: (_) async { await Api.del('${widget.path}/${it['id']}'); load(); },
              child: CupertinoListTile(
                title: Text(widget.title(it)), subtitle: Text(widget.sub(it), maxLines: 1, overflow: TextOverflow.ellipsis),
                onTap: widget.copyLink ? () { Clipboard.setData(ClipboardData(text: '${it['link']}')); toast(context, 'تم نسخ لينك الكونفج'); } : null,
                trailing: CupertinoSwitch(value: it['enabled'] != false, onChanged: (v) async { await Api.put('${widget.path}/${it['id']}', {'enabled': v}); load(); }),
              ),
            ),
        ]),
      ]);
}

class ConfigsTab extends StatefulWidget { const ConfigsTab({super.key}); @override State<ConfigsTab> createState() => _ConfigsTabState(); }
class _ConfigsTabState extends State<ConfigsTab> {
  List items = [];
  @override
  void initState() { super.initState(); load(); }
  Future<void> load() async { try { final r = await Api.get('/admin/configs'); if (mounted) setState(() => items = r); } catch (e) { if (mounted) toast(context, '$e'); } }

  static const _labels = {
    'name': 'اسم الملف', 'protocol': 'vless / vmess / trojan', 'address': 'عنوان السيرفر', 'port': 'البورت',
    'uuid': 'UUID / كلمة السر', 'host': 'الهوست (شركة)', 'sni': 'SNI', 'path': 'Path', 'network': 'ws / tcp / grpc',
    'security': 'tls / none (فاضي = تلقائي حسب البورت)', 'headerType': 'http لو payload على tcp (اختياري)',
    'serverId': 'serverId (اختياري)', 'sshUser': 'يوزر SSH', 'sshPass': 'باسورد SSH',
    'payload': 'Payload  مثال: GET / HTTP/1.1[crlf]Host: [host][crlf][crlf]', 'proxyHost': 'بروكسي (اختياري)', 'proxyPort': 'بورت البروكسي',
  };

  Future<void> form(String type, {Map<String, String> init = const {}, String note = ''}) async {
    final ssh = type == 'ssh';
    final keys = ssh
        ? ['name', 'address', 'port', 'sshUser', 'sshPass', 'sni', 'payload', 'proxyHost', 'proxyPort', 'serverId']
        : ['name', 'protocol', 'address', 'port', 'uuid', 'host', 'sni', 'path', 'network', 'security', 'headerType', 'serverId'];
    final defs = {'port': ssh ? '22' : '443', 'protocol': 'vless', 'path': '/', 'network': 'ws', 'proxyPort': '8080'};
    final ctl = {for (final k in keys) k: TextEditingController(text: init[k] ?? defs[k] ?? '')};
    String cat = init['category'] ?? 'net', mode = init['mode'] ?? 'ssl';
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => StatefulBuilder(builder: (_, set) => CupertinoAlertDialog(
      title: Text(ssh ? 'كونفج SSH جديد' : 'كونفج V2Ray جديد'),
      content: SizedBox(height: 380, child: SingleChildScrollView(child: Column(children: [
        if (note.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text(note, style: const TextStyle(color: kRed, fontSize: 12))),
        const SizedBox(height: 8),
        CupertinoSlidingSegmentedControl<String>(groupValue: cat, onValueChanged: (v) => set(() => cat = v ?? cat), children: const {
          'net': Text('net', style: TextStyle(fontSize: 12)), 'games': Text('games', style: TextStyle(fontSize: 12)), 'company': Text('company', style: TextStyle(fontSize: 12))}),
        if (ssh) ...[
          const SizedBox(height: 8),
          CupertinoSlidingSegmentedControl<String>(groupValue: mode, onValueChanged: (v) => set(() => mode = v ?? mode), children: const {
            'ssl': Text('SSL', style: TextStyle(fontSize: 11)), 'payload': Text('Payload', style: TextStyle(fontSize: 11)),
            'ssl_payload': Text('SSL+Payload', style: TextStyle(fontSize: 11)), 'direct': Text('مباشر', style: TextStyle(fontSize: 11))}),
        ],
        for (final k in keys) Padding(padding: const EdgeInsets.only(top: 8),
            child: CupertinoTextField(controller: ctl[k], placeholder: tr(_labels[k]!), maxLines: k == 'payload' ? 3 : 1)),
      ]))),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
        CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('حفظ')),
      ],
    )));
    if (ok != true) return;
    final body = <String, dynamic>{
      for (final k in keys) k: ctl[k]!.text.trim(),
      'category': cat,
      'protocol': ssh ? 'ssh' : ctl['protocol']!.text.trim().toLowerCase(),
    };
    if (ssh) body['mode'] = mode;
    if (init['rawLink'] != null) body['rawLink'] = init['rawLink']!;
    if (body['name'] == '') body['name'] = '${body['protocol']} ${body['address']}';
    try { await Api.post('/admin/configs', body); load(); } catch (e) { if (mounted) toast(context, '$e'); }
  }

  Future<void> importLink() async {
    final c = TextEditingController();
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => CupertinoAlertDialog(
      title: const Text('استيراد لينك'),
      content: Padding(padding: const EdgeInsets.only(top: 10), child: CupertinoTextField(controller: c, maxLines: 5, placeholder: 'vless:// vmess:// trojan:// ssh://')),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
        CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('تفكيك')),
      ],
    ));
    if (ok != true) return;
    final r = parseConfigLink(c.text);
    if (r == null) { if (mounted) toast(context, 'اللينك مش مفهوم'); return; }
    final miss = missingFields(r).map(tr).toList();
    if (!mounted) return;
    form(r['protocol'] == 'ssh' ? 'ssh' : 'v2ray', init: r, note: miss.isEmpty ? '' : '${tr('ناقص')}: ${miss.join('، ')}');
  }

  @override
  Widget build(BuildContext c) => ListView(children: [
        Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: Row(children: [
          Expanded(child: CupertinoButton.filled(padding: const EdgeInsets.symmetric(vertical: 10), onPressed: () => form('v2ray'), child: const Text('+ V2Ray', style: TextStyle(fontSize: 13)))),
          const SizedBox(width: 6),
          Expanded(child: CupertinoButton.filled(padding: const EdgeInsets.symmetric(vertical: 10), onPressed: () => form('ssh'), child: const Text('+ SSH', style: TextStyle(fontSize: 13)))),
          const SizedBox(width: 6),
          Expanded(child: CupertinoButton(color: kField, padding: const EdgeInsets.symmetric(vertical: 10), onPressed: importLink, child: const Text('استيراد لينك', style: TextStyle(fontSize: 13)))),
        ])),
        const SizedBox(height: 8),
        if (items.isEmpty) const Padding(padding: EdgeInsets.all(30), child: Center(child: Text('لا يوجد عناصر', style: TextStyle(color: CupertinoColors.systemGrey)))),
        CupertinoListSection.insetGrouped(children: [
          for (final it in items)
            Dismissible(
              key: ValueKey(it['id']), direction: DismissDirection.endToStart,
              background: Container(color: kRed, alignment: Alignment.centerLeft, padding: const EdgeInsets.only(left: 20), child: const Icon(CupertinoIcons.delete, color: CupertinoColors.white)),
              onDismissed: (_) async { await Api.del('/admin/configs/${it['id']}'); load(); },
              child: CupertinoListTile(
                title: Text('${it['name']} (${it['protocol']})'),
                subtitle: Text('${it['category']} • ${it['address']}:${it['port']}${it['protocol'] == 'ssh' ? ' • ${it['mode'] ?? ''}' : ''} • ${tr('اضغط للنسخ')}', maxLines: 1, overflow: TextOverflow.ellipsis),
                onTap: () { Clipboard.setData(ClipboardData(text: '${it['link']}')); toast(context, 'تم نسخ لينك الكونفج'); },
                trailing: CupertinoSwitch(value: it['enabled'] != false, onChanged: (v) async { await Api.put('/admin/configs/${it['id']}', {'enabled': v}); load(); }),
              ),
            ),
        ]),
      ]);
}

class ServersTab extends StatelessWidget {
  const ServersTab({super.key});
  static String _t(Map m) => '${m['name']}';
  static String _s(Map m) => '${m['address'] ?? ''} ${m['type'] ?? ''}';
  @override
  Widget build(BuildContext c) => ListView(children: [
        SizedBox(height: 380, child: CrudList(path: '/admin/servers', title: _t, sub: _s, addLabel: 'سيرفر جديد',
            dropdownKey: 'type', dropdownValues: const ['v2ray', 'xray', 'trojan'],
            fields: const [['name', 'اسم السيرفر', ''], ['address', 'العنوان', ''], ['port', 'البورت', '443']])),
        SizedBox(height: 380, child: CrudList(path: '/admin/hosts', title: _t, sub: _s, addLabel: 'هوست شركة',
            fields: const [['name', 'اسم الشركة', ''], ['address', 'الهوست / SNI', '']])),
      ]);
}

class UsersTab extends StatefulWidget { const UsersTab({super.key}); @override State<UsersTab> createState() => _UsersTabState(); }
class _UsersTabState extends State<UsersTab> {
  List users = [];
  bool get owner => Api.user?['isOwner'] == true;
  @override
  void initState() { super.initState(); load(); }
  Future<void> load() async { try { final r = await Api.get('/admin/users'); if (mounted) setState(() => users = r); } catch (_) {} }
  Future<void> act(Future f) async { try { await f; load(); } catch (e) { if (mounted) toast(context, '$e'); } }

  @override
  Widget build(BuildContext c) => ListView(children: [
        CupertinoListSection.insetGrouped(header: Text('${users.length} ${tr('مستخدم')}'), children: [
          for (final u in users)
            CupertinoListTile(
              leading: Icon(u['role'] == 'admin' ? CupertinoIcons.star_circle_fill : CupertinoIcons.person_circle, color: u['role'] == 'admin' ? CupertinoColors.systemYellow : kAccent),
              title: Text('${u['name']}${u['isOwner'] == true ? '  ${tr('(الأساسي)')}' : ''}'),
              subtitle: Text('ID: ${u['telegramId']} • ${tr(u['banUntil'] == null ? 'نشط' : (u['banUntil'] == 'perm' ? 'محظور دائم' : 'محظور مؤقت'))}'),
              trailing: const CupertinoListTileChevron(),
              onTap: () async {
                final isAdmin = u['role'] == 'admin';
                final v = await sheet<String>(context, '${u['name']}', [
                  if (owner && !isAdmin) const MapEntry('رفع أدمن', 'admin'),
                  if (owner && isAdmin && u['isOwner'] != true) const MapEntry('إزالة أدمن', 'user'),
                  const MapEntry('حظر 24 ساعة', 'ban1'), const MapEntry('حظر دائم', 'perm'),
                  const MapEntry('فك الحظر', 'unban'), const MapEntry('تعيين مسؤول الدردشة', 'mod'),
                ]);
                final id = u['id'];
                if (v == 'admin') act(Api.post('/admin/admins', {'telegramId': '${u['telegramId']}'}));
                if (v == 'user') act(Api.del('/admin/admins/${u['telegramId']}'));
                if (v == 'ban1') act(Api.post('/admin/users/$id/ban', {'hours': 24}));
                if (v == 'perm') act(Api.post('/admin/users/$id/ban'));
                if (v == 'unban') act(Api.post('/admin/users/$id/unban'));
                if (v == 'mod') { await Api.put('/admin/settings', {'chatModerator': id}); if (mounted) toast(context, 'تم التعيين'); }
              },
            ),
        ]),
      ]);
}

// ---------- أدمنية (للأدمن الأساسي فقط) ----------
class AdminsTab extends StatefulWidget { const AdminsTab({super.key}); @override State<AdminsTab> createState() => _AdminsTabState(); }
class _AdminsTabState extends State<AdminsTab> {
  final idCtl = TextEditingController();
  List admins = [];
  String owner = '';
  @override
  void initState() { super.initState(); load(); }
  Future<void> load() async {
    try { final r = await Api.get('/admin/admins'); if (mounted) setState(() { admins = r['admins']; owner = '${r['owner']}'; }); }
    catch (e) { if (mounted) toast(context, '$e'); }
  }
  Future<void> add() async {
    final v = idCtl.text.trim();
    if (v.isEmpty) return;
    try {
      await Api.post('/admin/admins', {'telegramId': v});
      idCtl.clear(); load();
      if (mounted) toast(context, 'تمت الإضافة. هيبقى أدمن أول ما يدخل بالتليجرام.');
    } catch (e) { if (mounted) toast(context, '$e'); }
  }
  Future<void> remove(String id) async {
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => CupertinoAlertDialog(
      title: const Text('إزالة أدمن'), content: Text('${tr('إزالة الأدمن صاحب الـ ID')} $id'),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
        CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('إزالة')),
      ]));
    if (ok != true) return;
    try { await Api.del('/admin/admins/$id'); load(); } catch (e) { if (mounted) toast(context, '$e'); }
  }
  @override
  Widget build(BuildContext c) => ListView(padding: const EdgeInsets.all(16), children: [
        const Text('أضف أدمن', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        CupertinoTextField(controller: idCtl, placeholder: tr('Telegram ID (أرقام فقط)'), keyboardType: TextInputType.number, padding: const EdgeInsets.all(14)),
        const SizedBox(height: 10),
        CupertinoButton.filled(onPressed: add, child: const Text('إضافة')),
        const SizedBox(height: 16),
        CupertinoListSection.insetGrouped(margin: EdgeInsets.zero, header: const Text('الأدمنية'), children: [
          CupertinoListTile(leading: const Icon(CupertinoIcons.star_circle_fill, color: CupertinoColors.systemYellow), title: const Text('الأدمن الأساسي'), subtitle: Text('ID: $owner')),
          for (final a in admins)
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.person_circle, color: kAccent),
              title: Text('${a['name'] ?? 'لسه ما دخلش'}'), subtitle: Text('ID: ${a['telegramId']}'),
              trailing: CupertinoButton(padding: EdgeInsets.zero, onPressed: () => remove('${a['telegramId']}'), child: const Icon(CupertinoIcons.delete, color: kRed)),
            ),
        ]),
      ]);
}

class SettingsTab extends StatefulWidget { const SettingsTab({super.key}); @override State<SettingsTab> createState() => _SettingsTabState(); }
class _SettingsTabState extends State<SettingsTab> {
  final logo = TextEditingController(), ann = TextEditingController(), mod = TextEditingController();
  @override
  void initState() {
    super.initState();
    Api.get('/announcement').then((r) { logo.text = r['logo'] ?? ''; ann.text = r['announcement'] ?? ''; mod.text = r['chatModerator'] ?? ''; });
  }
  @override
  Widget build(BuildContext c) => ListView(padding: const EdgeInsets.all(16), children: [
        CupertinoTextField(controller: ann, placeholder: tr('شعار / إعلان للجميع'), padding: const EdgeInsets.all(14), maxLines: 3),
        const SizedBox(height: 10),
        CupertinoTextField(controller: logo, placeholder: tr('رابط اللوجو'), padding: const EdgeInsets.all(14)),
        const SizedBox(height: 10),
        CupertinoTextField(controller: mod, placeholder: tr('ID مسؤول الدردشة'), padding: const EdgeInsets.all(14)),
        const SizedBox(height: 18),
        CupertinoButton.filled(onPressed: () async {
          await Api.put('/admin/settings', {'announcement': ann.text, 'logo': logo.text, 'chatModerator': mod.text});
          if (mounted) toast(context, 'تم الحفظ');
        }, child: const Text('حفظ')),
      ]);
}

// ---------- الإعدادات: اللغة + المظهر + الحساب ----------
class PrefsPage extends StatelessWidget {
  const PrefsPage({super.key});
  Widget _opt(String label, bool on, VoidCallback f) => CupertinoListTile(
      title: Text(label), trailing: on ? const Icon(CupertinoIcons.check_mark, color: kAccent, size: 20) : null, onTap: f);

  @override
  Widget build(BuildContext c) {
    final u = Api.user ?? {};
    return CupertinoPageScaffold(
      navigationBar: const CupertinoNavigationBar(middle: Text('الإعدادات')),
      child: SafeArea(child: ListView(children: [
        CupertinoListSection.insetGrouped(header: const Text('اللغة'), children: [
          _opt('العربية', Settings.lang == 'ar', () => Settings.setLang('ar')),
          _opt('English', Settings.lang == 'en', () => Settings.setLang('en')),
        ]),
        CupertinoListSection.insetGrouped(header: const Text('المظهر'), children: [
          _opt('تلقائي (النظام)', Settings.mode == 'system', () => Settings.setMode('system')),
          _opt('فاتح', Settings.mode == 'light', () => Settings.setMode('light')),
          _opt('داكن', Settings.mode == 'dark', () => Settings.setMode('dark')),
        ]),
        CupertinoListSection.insetGrouped(header: const Text('حسابي'), children: [
          CupertinoListTile(
            title: Text('${u['name'] ?? ''}'), subtitle: Text('ID: ${u['telegramId'] ?? ''}'),
            additionalInfo: Text(u['isOwner'] == true ? 'الأدمن الأساسي' : (u['role'] == 'admin' ? 'أدمن' : 'مستخدم عادي')),
          ),
          CupertinoListTile(
            title: const Text('تسجيل الخروج', style: TextStyle(color: kRed)),
            onTap: () {
              Api.token = null; Api.save();
              Navigator.of(c, rootNavigator: true).pushAndRemoveUntil(CupertinoPageRoute(builder: (_) => const LoginPage()), (r) => false);
            },
          ),
        ]),
      ])),
    );
  }
}
