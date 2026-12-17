import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/cupertino.dart' hide Text;
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'api.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'l10n.dart';
import 'linkparse.dart';
import 'servers.dart';
import 'servers_page.dart';
import 'repair.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:file_selector/file_selector.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:share_plus/share_plus.dart';

const kAccent = Color(0xFF0A84FF);
const kGreen = Color(0xFF30D158);
const kRed = Color(0xFFFF453A);

/// رقم البناء (بيتحدد من الـ CI بـ --dart-define=BUILD=N). بيستخدم لفحص وجود نسخة أحدث.
const int kBuild = int.fromEnvironment('BUILD', defaultValue: 0);

final GlobalKey<NavigatorState> rootNav = GlobalKey<NavigatorState>();

/// ترحيل لمرة واحدة: final9 كان بيستخدم DoH كافتراضي للـ DNS، فجهاز المستخدم ممكن يكون
/// محفوظ عليه 'doh' من غير ما هو يختاره. الافتراضي رجع TCP (زي النسخة اللي كان الاتصال فيها
/// كويس)، فبنرجّع القيمة دي TCP مرة واحدة. اللي اختار DoH بنفسه من الإعدادات محفوظ عليه
/// 'dnsmode_explicit' وبيفضل على اختياره.
Future<void> _migrateDnsMode() async {
  if (await Api.prefGet('dnsmode_v2') == '1') return;
  final explicit = await Api.prefGet('dnsmode_explicit');
  final cur = await Api.prefGet('dnsmode');
  if (explicit != '1' && (cur == null || cur == 'doh')) await Api.prefSet('dnsmode', 'tcp');
  await Api.prefSet('dnsmode_v2', '1');
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Api.load();
  await Settings.load();
  await Servers.load();
  await _migrateDnsMode();
  // لو السيرفر رفض التوكن فعلاً (محظور / منتهي) نرجّع لشاشة الدخول. مفيش نت = مش سبب للخروج.
  Api.onAuthFail = () {
    if (Api.token == null) return;
    Api.token = null; Api.user = null; Api.save();
    rootNav.currentState?.pushAndRemoveUntil(CupertinoPageRoute(builder: (_) => const LoginPage()), (_) => false);
  };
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

  // رجوع من الخلفية: بنقرا ملف السيرفرات تاني، فلو عدّله بإيده بيتطبّق من غير build ولا إعادة تشغيل
  @override
  void didChangeAppLifecycleState(AppLifecycleState st) {
    if (st == AppLifecycleState.resumed) Servers.refresh();
  }

  @override
  Widget build(BuildContext c) => ValueListenableBuilder<int>(
        valueListenable: Settings.rev,
        builder: (_, rev, __) => CupertinoApp(
          key: ValueKey(rev),
          navigatorKey: rootNav,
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
/// رسالة خطأ مفهومة بدل نص الاستثناء الخام (TimeoutException وغيره)
String errText(Object e) {
  if (Api.isNetworkError(e)) return 'مفيش اتصال بالسيرفر دلوقتي. جرّب تاني لما النت يرجع.';
  final m = '$e';
  const map = {
    'chat_closed': 'الدردشة مقفولة حالياً من الإدارة', 'unauthorized': 'انتهت الجلسة، سجّل دخول تاني',
    'banned': 'الحساب ده محظور', 'forbidden': 'مش مسموح لك بالعملية دي', 'empty': 'الحقل فاضي',
  };
  if (map.containsKey(m)) return map[m]!;
  if (m == '404') return 'الميزة دي مش موجودة على السيرفر، يعني الباك إند على Spaceify لسه قديم. افتح (عنوان السيرفر)/api/health وتأكد إن فيه scripts، ولو مش موجود ارفع آخر نسخة وأعمل Restart.';
  if (m == '413') return 'الحجم كبير على السيرفر.';
  if (RegExp(r'^5\d\d$').hasMatch(m)) return 'السيرفر فيه مشكلة دلوقتي ($m). جرّب بعد شوية.';
  return m;
}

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

String fmtBytes(int b) {
  if (b < 1024) return '$b B';
  if (b < 1048576) return '${(b / 1024).toStringAsFixed(0)} KB';
  if (b < 1073741824) return '${(b / 1048576).toStringAsFixed(1)} MB';
  return '${(b / 1073741824).toStringAsFixed(2)} GB';
}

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
    if (Api.token != null && Api.user != null) {
      // متسجل قبل كده: نفتح فوراً (حتى من غير نت)، ونحدّث البيانات في الخلفية
      next = const HomePage();
      _refresh();
    } else if (Api.token != null) {
      // توكن من نسخة قديمة من غير بيانات مستخدم محفوظة: محاولة واحدة، ولو مفيش نت نفتح على قدر الإمكان
      try {
        await Api.resolve(force: true);
        final r = await Api.get('/me');
        Api.user = Map<String, dynamic>.from(r['user']);
        await Api.save();
        next = const HomePage();
      } catch (e) {
        if (Api.isNetworkError(e)) { Api.user = {'role': 'user', 'name': 'user'}; next = const HomePage(); }
      }
    }
    if (mounted) Navigator.pushReplacement(context, CupertinoPageRoute(builder: (_) => next));
  }

  Future<void> _refresh() async {
    try {
      await Api.resolve(force: true);
      final r = await Api.get('/me');
      Api.user = Map<String, dynamic>.from(r['user']);
      await Api.save();
    } catch (_) {} // أوفلاين أو السيرفر واقع: نكمل بالبيانات المحفوظة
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
    setState(() => busy = true);
    try {
      await Api.resolve(force: true);
      final s = await Api.post('/auth/start');
      code = s['code'];
      await launchUrl(Uri.parse(s['botLink']), mode: LaunchMode.externalApplication);
      timer?.cancel();
      timer = Timer.periodic(const Duration(seconds: 2), (_) => _check());
    } catch (e) {
      setState(() => busy = false);
      toast(context, Api.isNetworkError(e)
          ? 'محتاج نت أول مرة بس عشان التحقق بتليجرام. افتح النت وجرّب تاني، وبعدها التطبيق بيفتح من غير نت.'
          : 'مقدرتش أتصل بالسيرفر: $e');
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
              const SizedBox(height: 26),
              const Center(child: Text('© ahmedmobark • ShadowExploit', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey))),
            ]),
          )),
        ]),
      );
}

// ---------- أيقونة بايثون (أزرق/أصفر، مرسومة بالكود — مش صورة، فبتفضل حادة بأي مقاس) ----------
class PythonLogo extends StatelessWidget {
  final double size;
  const PythonLogo({super.key, this.size = 24});
  @override
  Widget build(BuildContext c) => SizedBox(width: size, height: size, child: CustomPaint(painter: _PythonLogoPainter()));
}

class _PythonLogoPainter extends CustomPainter {
  static const _blue = Color(0xFF3776AB);
  static const _yellow = Color(0xFFFFD43B);
  static const _white = Color(0xFFFFFFFF);

  // جسم الأفعى: بلوك مدوّر + رجل نازلة. النسخة الصفراء هي نفس الشكل مدوّر 180°.
  static Path _snake(double u) {
    final body = Path()
      ..addRRect(RRect.fromLTRBR(7 * u, 4 * u, 27 * u, 21 * u, Radius.circular(6 * u)))
      ..addRRect(RRect.fromLTRBR(13 * u, 17 * u, 21 * u, 30 * u, Radius.circular(4 * u)));
    final leg = Path()..addRRect(RRect.fromLTRBR(7 * u, 16 * u, 14 * u, 23 * u, Radius.circular(3.5 * u)));
    return Path.combine(PathOperation.union, body, leg);
  }

  @override
  void paint(Canvas cv, Size s) {
    final u = s.width / 48;
    final snake = _snake(u);
    cv.drawPath(snake, Paint()..color = _blue..isAntiAlias = true);
    cv.save();
    cv.translate(48 * u, 48 * u);
    cv.rotate(3.141592653589793);
    cv.drawPath(snake, Paint()..color = _yellow..isAntiAlias = true);
    cv.restore();
    final eye = Paint()..color = _white..isAntiAlias = true;
    cv.drawCircle(Offset(22 * u, 11.5 * u), 2.2 * u, eye);
    cv.drawCircle(Offset(26 * u, 36.5 * u), 2.2 * u, eye);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ---------- Home (Tab bar) ----------
class HomePage extends StatelessWidget {
  const HomePage({super.key});
  @override
  Widget build(BuildContext c) => CupertinoTabScaffold(
        tabBar: CupertinoTabBar(items: [
          BottomNavigationBarItem(icon: Icon(CupertinoIcons.power), label: tr('اتصال')),
          BottomNavigationBarItem(icon: const PythonLogo(size: 24), label: tr('بايثون')),
          BottomNavigationBarItem(icon: Icon(CupertinoIcons.chat_bubble_2_fill), label: tr('الدردشة')),
          if (Api.isAdmin) BottomNavigationBarItem(icon: Icon(CupertinoIcons.gear_alt_fill), label: tr('الأدمن')),
        ]),
        tabBuilder: (ctx, i) => CupertinoTabView(builder: (_) => [const ConnectPage(), const ScriptsPage(), const ChatPage(), const AdminPage()][i]),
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
  List configs = [];
  Map? cfg;
  String ann = '', syncText = '';
  List notices = [];
  int unread = 0;
  bool connected = false, busy = false, fromCache = false, reconnect = true;
  int newBuild = 0;
  String stage = '', diag = '';
  // الانتظار بعد رفض السيرفر: بنعدّه في الشاشة وبنعرض معاه زرار «اتصل دلوقتي»
  int backoff = 0;
  String backoffKey = '';
  Timer? backoffTimer;
  Timer? tick, auto, syncTimer, stageTimer;
  final sw = Stopwatch();
  Timer? netTimer;
  int? ms; // null = بيفحص، -1 = مفيش إشارة
  int up = 0, down = 0, lastUp = 0, lastDown = 0, totalBytes = 0, samples = 0;
  double spUp = 0, spDown = 0;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) { totalBytes = p.getInt('usage_total') ?? 0; });
    Servers.rev.addListener(_srvChanged);
    Api.prefGet('reconnect').then((v) { if (mounted) setState(() => reconnect = v != '0'); });
    load().then((_) => _autoConnect());
    _sync();
    // بيفحص كل نص ساعة، بس مش بيحدّث فعلياً غير لو عدّت 6 ساعات من آخر تحديث
    auto = Timer.periodic(const Duration(minutes: 30), (_) { if (!busy) load(silent: true); });
    syncTimer = Timer.periodic(const Duration(seconds: 3), (_) => _sync());
  }

  @override
  void dispose() {
    Servers.rev.removeListener(_srvChanged);
    tick?.cancel(); auto?.cancel(); syncTimer?.cancel(); netTimer?.cancel(); stageTimer?.cancel();
    backoffTimer?.cancel();
    super.dispose();
  }

  // السيرفر المختار اتغيّر (من شاشة السيرفرات أو من الملف): نحدّث الشاشة
  void _srvChanged() { if (mounted) setState(() {}); }

  // اتصال تلقائي عند فتح التطبيق (من الإعدادات) بآخر ملف استخدمته
  Future<void> _autoConnect() async {
    if ((await Api.prefGet('auto')) != '1') return;
    await Future.delayed(const Duration(milliseconds: 800));
    try { final r = await ch.invokeMethod('status'); if (r is Map && r['running'] == true) return; } catch (_) {}
    if (mounted && !connected && !busy && (cfg != null || Servers.active != null)) toggle();
  }

  List _normal(List l) => l;

  String _fmtTime(int ms) {
    if (ms <= 0) return 'لسه';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.day}/${d.month} ${two(d.hour)}:${two(d.minute)}';
  }

  Future<void> _calcUnread() async {
    final seen = await Api.cacheGet('notices_seen');
    final s0 = seen is int ? seen : 0;
    var n = 0;
    for (final x in notices) { if (x is Map && (x['at'] ?? 0) > s0) n++; }
    final ls = await Api.lastSync();
    if (mounted) setState(() { unread = n; syncText = 'آخر تحديث: ${_fmtTime(ls)}'; });
  }

  // زمن الوصول للسيرفر (TCP connect). null = مش متاح
  Future<int?> _ping(Map c) async {
    final viaProxy = '${c['mode'] ?? ''}'.contains('payload') && '${c['proxyHost'] ?? ''}'.isNotEmpty;
    final h = '${viaProxy ? c['proxyHost'] : (c['address'] ?? '')}';
    final p = int.tryParse('${viaProxy ? (c['proxyPort'] ?? 80) : (c['port'] ?? '')}') ?? 443;
    if (h.isEmpty) return null;
    final sw = Stopwatch()..start();
    try {
      final s = await Socket.connect(h, p, timeout: const Duration(seconds: 3));
      sw.stop(); s.destroy();
      return sw.elapsedMilliseconds;
    } catch (_) { return null; }
  }

  // اختبار سرعة التنزيل (من خلال النفق لو متصل)
  Future<void> _speedTest() async {
    if (busy) return;
    setState(() { busy = true; stage = 'بقيس السرعة...'; });
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final sw = Stopwatch()..start();
      final req = await client.getUrl(Uri.parse('https://speed.cloudflare.com/__down?bytes=4000000'));
      final res = await req.close().timeout(const Duration(seconds: 12));
      var got = 0;
      int? first;
      await for (final chunk in res.timeout(const Duration(seconds: 15))) {
        first ??= sw.elapsedMilliseconds;
        got += chunk.length;
        if (sw.elapsed.inSeconds >= 12) break;
      }
      sw.stop();
      final secs = (sw.elapsedMilliseconds - (first ?? 0)) / 1000.0;
      final mbps = secs > 0 ? got * 8 / secs / 1e6 : 0.0;
      if (mounted) {
        showCupertinoDialog(context: context, builder: (d) => CupertinoAlertDialog(
          title: const Text('نتيجة السرعة'),
          content: Text('التنزيل: ${mbps.toStringAsFixed(1)} Mbps\nأول بايت: ${first ?? 0} ms\nالحجم: ${(got / 1e6).toStringAsFixed(1)} MB'),
          actions: [CupertinoDialogAction(onPressed: () => Navigator.pop(d), child: const Text('حسناً'))]));
      }
    } catch (e) {
      if (mounted) toast(context, Api.isNetworkError(e) ? 'مفيش نت يشتغل دلوقتي لاختبار السرعة.' : errText(e));
    } finally { client.close(force: true); }
    if (mounted) setState(() { busy = false; stage = ''; });
  }

  // فيه نسخة أحدث من التطبيق على السيرفر؟ (بيظهر بانر في صفحة الاتصال)
  Future<void> _checkUpdate() async {
    if (kBuild <= 0) return;
    try {
      final r = await Api.get('/app-version', timeout: const Duration(seconds: 8));
      final b = r is Map && r['build'] is int ? r['build'] as int : 0;
      if (mounted) setState(() => newBuild = b > kBuild ? b : 0);
    } catch (_) {}
  }

  // 1) بيعرض الملفات المحفوظة فوراً من الجهاز (من غير أي انتظار نت)
  // 2) بيحدّث من السيرفر بس لو [force] (زرار / سحب) أو عدّى 6 ساعات من آخر تحديث أو مفيش حاجة محفوظة
  Future<void> load({bool silent = false, bool force = false}) async {
    final cc = await Api.cacheGet('/configs');
    final ca = await Api.cacheGet('/announcement');
    final cn = await Api.cacheGet('/notices');
    if (mounted && cc is List) {
      final prev = cfg?['id'] ?? await Api.cacheGet('last_cfg');
      setState(() {
        fromCache = true;
        configs = _normal(cc);
        if (ca is Map) ann = (ca['announcement'] ?? '').toString();
        if (cn is List) notices = cn;
        cfg = configs.cast<Map?>().firstWhere((x) => x!['id'] == prev, orElse: () => configs.isNotEmpty ? configs.first as Map : null);
      });
      _calcUnread();
    }
    if (!force && cc is List && !(await Api.syncDue())) return;
    try {
      const to = Duration(seconds: 10);
      final r = await Future.wait([
        Api.get('/configs', timeout: to),
        Api.get('/announcement', timeout: to).catchError((_) => <String, dynamic>{}),
        Api.get('/notices', timeout: to).catchError((_) => []),
      ]);
      await Api.cacheSet('/configs', r[0]);
      if (r[1] is Map && (r[1] as Map).isNotEmpty) await Api.cacheSet('/announcement', r[1]);
      if (r[2] is List) await Api.cacheSet('/notices', r[2]);
      await Api.markSynced();
      if (!mounted) return;
      final prev = cfg?['id'];
      setState(() {
        fromCache = false;
        configs = _normal(r[0]);
        if (r[1] is Map) ann = ((r[1] as Map)['announcement'] ?? '').toString();
        if (r[2] is List) notices = r[2];
        cfg = configs.cast<Map?>().firstWhere((x) => x!['id'] == prev, orElse: () => configs.isNotEmpty ? configs.first as Map : null);
      });
      _calcUnread();
      _checkUpdate();
      if (force && !silent) toast(context, 'تم تحديث الملفات');
    } catch (e) {
      if (!mounted || silent) return;
      if (configs.isEmpty) {
        toast(context, Api.isNetworkError(e)
            ? 'مفيش ملفات محفوظة لسه. افتح النت مرة واحدة عشان الملفات تتحمّل، وبعدها تشتغل من غير نت.'
            : 'فشل التحميل: $e');
      } else if (force) {
        toast(context, Api.isNetworkError(e) ? 'مفيش اتصال دلوقتي. شغّال بالملفات المحفوظة.' : 'فشل التحديث: $e');
      }
    }
  }

  // بيزامن حالة الزرار مع حالة خدمة الـ VPN الفعلية (لو النفق وقع بنعرف)
  Future<void> _sync() async {
    if (busy) return;
    try {
      final r = await ch.invokeMethod('status');
      final running = r is Map && r['running'] == true;
      final d = (r is Map && running) ? '${r['diag'] ?? ''}' : '';
      if (mounted && d != diag) setState(() => diag = d);
      // عدّاد الانتظار بعد رفض السيرفر (بيجي من الخدمة، والشاشة بتعدّه كل ثانية)
      final bo = (r is Map && r['backoff'] is num) ? (r['backoff'] as num).toInt() : 0;
      final bok = (r is Map ? '${r['backoffKey'] ?? ''}' : '');
      if (mounted && (bo != backoff || bok != backoffKey)) {
        setState(() { backoff = bo; backoffKey = bok; });
        _tickBackoff();
      }
      if (running != connected && mounted) {
        final err = (r is Map && r['error'] != null) ? '${r['error']}' : null;
        final wasConnected = connected;
        setState(() => _set(running));
        if (wasConnected && !running && err != null) toast(context, 'انقطع الاتصال: $err');
      }
    } catch (_) {}
  }

  // العدّاد بينقص كل ثانية عشان الانتظار ما يبانش إن الشاشة واقفة
  void _tickBackoff() {
    backoffTimer?.cancel();
    if (backoff <= 0) return;
    backoffTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted || backoff <= 0) { t.cancel(); return; }
      setState(() => backoff = backoff - 1);
      if (backoff <= 0) t.cancel();
    });
  }

  Future<void> toggle({bool force = false, bool repaired = false}) async {
    // السيرفر المحفوظ المختار هو اللي بيتصل. مفيش سيرفر مختار = زي الأول: ملف السيرفر.
    // وبنقرا ملف السيرفرات هنا كمان، فلو عدّله بإيده الاتصال الجاي بياخده.
    await Servers.refresh();
    final srv = Servers.active;
    if (srv != null && srv.password.trim().isEmpty) {
      return toast(context, 'باسورد السيرفر «${srv.name}» فاضي. افتح شاشة السيرفرات واكتبه الأول.');
    }
    if (srv == null && cfg == null) return toast(context, configs.isEmpty ? 'مفيش ملفات. افتح النت مرة واحدة عشان تتحمّل.' : 'اختار ملف الأول');
    setState(() { busy = true; stage = connected ? '' : 'جاري الاتصال...'; if (force) backoff = 0; });
    // أثناء الاتصال بنسأل الخدمة هي واصلة لأنهي مرحلة (TLS / Payload / SSH...)
    stageTimer?.cancel();
    stageTimer = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      try {
        final r = await ch.invokeMethod('status');
        final st = (r is Map ? '${r['stage'] ?? ''}' : '');
        if (st.isNotEmpty && st != stage && mounted && busy) setState(() => stage = st);
      } catch (_) {}
    });
    try {
      if (connected) { await ch.invokeMethod('disconnect'); _set(false); }
      else {
        final link = srv != null ? srv.link() : cfg!['link'];
        await ch.invokeMethod('connect', {'link': link, 'force': force, 'dns': await Api.prefGet('dns'), 'dnsmode': await Api.prefGet('dnsmode') ?? 'tcp', 'mtu': int.tryParse(await Api.prefGet('mtu') ?? '') ?? 1400, 'reconnect': reconnect, 'compress': (await Api.prefGet('compress')) != '0', 'tdns': (await Api.prefGet('tdns')) != '0'}); _set(true);
        if (srv == null) Api.cacheSet('last_cfg', cfg!['id']);
        Future.delayed(const Duration(seconds: 3), () { if (mounted && connected) load(silent: true); });
      }
    } on MissingPluginException {
      _set(!connected);
      if (mounted) toast(context, 'وضع محاكاة: النواة مش مربوطة على الجهاز ده');
    } on PlatformException catch (e) {
      final msg = e.message ?? 'خطأ';
      // إصلاح ذاتي: بدل ما نعيد على سيرفر رافض، بندوّر على سيرفر شغال تاني ونبدّل عليه مرة واحدة.
      // مش بنعمل كده لو المشكلة في الشبكة نفسها (ساعتها كل السيرفرات هتفشل).
      final netProblem = msg.contains('مفيش وصول') || msg.contains('انتهت مهلة');
      if (!repaired && !netProblem) {
        stageTimer?.cancel();
        if (mounted) setState(() => stage = 'بدوّر على سيرفر شغال...');
        final p = await Servers.autoSelect(
          fastest: false,
          maxServers: 3,
          maxAttempts: 4,
          onStep: (s) { if (mounted) setState(() => stage = s); },
        );
        if (p.server != null && !p.none) {
          final same = srv != null && p.server!.id == srv.id && p.mode == srv.mode;
          if (!same) await Servers.applyPick(p);
          if (!mounted) return;
          setState(() { busy = false; stage = ''; });
          // بنعيد مرة واحدة بس على السيرفر الشغال (بـ force عشان نتخطى انتظار الـ 30 ثانية)
          return toggle(force: true, repaired: true);
        }
        if (mounted) toast(context, '$msg\n\nجرّبت السيرفرات التانية كمان وكلها فشلت.');
      } else if (mounted) {
        toast(context, msg);
      }
    } catch (e) { if (mounted) toast(context, errText(e)); }
    stageTimer?.cancel();
    if (mounted) setState(() { busy = false; stage = ''; });
    // بنقرا الحالة بعد الفشل فوراً، فالعدّاد وزرار «اتصل دلوقتي» يظهروا على طول
    _sync();
  }

  void _set(bool v) {
    connected = v; tick?.cancel(); netTimer?.cancel();
    if (v) {
      sw..reset()..start();
      tick = Timer.periodic(const Duration(seconds: 1), (_) { if (mounted) setState(() {}); });
      ms = null; up = down = lastUp = lastDown = samples = 0; spUp = spDown = 0;
      netTimer = Timer.periodic(const Duration(seconds: 2), (_) => _sample());
    } else {
      sw.stop();
      _saveTotal();
    }
  }

  void _saveTotal() { SharedPreferences.getInstance().then((p) => p.setInt('usage_total', totalBytes)); }

  // كل ثانيتين: بنقرأ عداد البيانات من النفق، وكل ~6 ثواني بنقيس قوة الإشارة (زمن الاستجابة عبر النفق)
  Future<void> _sample() async {
    try {
      final s = await ch.invokeMethod('stats');
      if (s is Map) {
        final tx = (s['tx'] as num).toInt(), rx = (s['rx'] as num).toInt();
        final dUp = tx >= lastUp ? tx - lastUp : tx, dDown = rx >= lastDown ? rx - lastDown : rx;
        lastUp = tx; lastDown = rx; up = tx; down = rx;
        totalBytes += dUp + dDown;
        spUp = dUp / 2; spDown = dDown / 2;
        if (mounted) setState(() {});
      }
    } catch (_) {}
    samples++;
    if (samples % 3 == 1) _pingOnce();
    if (samples % 5 == 0) _saveTotal();
  }

  Future<void> _pingOnce() async {
    try {
      final r = await ch.invokeMethod('ping');
      if (mounted) setState(() => ms = (r as num).toInt());
    } catch (_) {}
  }

  int get _level {
    final m = ms;
    if (m == null || m < 0) return 0;
    if (m <= 120) return 4;
    if (m <= 250) return 3;
    if (m <= 500) return 2;
    return 1;
  }

  Widget _bars() {
    final lv = _level;
    final col = lv >= 3 ? kGreen : (lv == 2 ? CupertinoColors.systemOrange : (lv == 1 ? kRed : CupertinoColors.systemGrey));
    return Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
      for (var i = 1; i <= 4; i++)
        Container(
          width: 6, height: 6.0 + i * 5, margin: const EdgeInsets.symmetric(horizontal: 1.5),
          decoration: BoxDecoration(color: i <= lv ? col : kField, borderRadius: BorderRadius.circular(2)),
        ),
    ]);
  }

  Widget _stat(String title, Widget icon, String value) => Expanded(
        child: Column(children: [
          SizedBox(height: 28, child: Center(child: icon)),
          const SizedBox(height: 4),
          Text(value, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12)),
          const SizedBox(height: 2),
          Text(title, style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
        ]),
      );

  String _info(Map x) {
    final p = '${x['protocol']}'.toUpperCase();
    final mode = x['protocol'] == 'ssh' && '${x['mode'] ?? ''}'.isNotEmpty ? ' • ${x['mode']}' : '';
    return '$p$mode • ${x['address']}:${x['port']}';
  }

  @override
  Widget build(BuildContext c) {
    final col = connected ? kGreen : kAccent;
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: const Text('Shadow Tunnel'),
        leading: CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.gear), onPressed: () => Navigator.of(context).push(CupertinoPageRoute(builder: (_) => const PrefsPage()))),
        trailing: CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.square_arrow_left),
            onPressed: () { Api.token = null; Api.user = null; Api.save(); Navigator.of(context, rootNavigator: true).pushReplacement(CupertinoPageRoute(builder: (_) => const LoginPage())); }),
      ),
      child: Stack(children: [Positioned.fill(child: bgImage('wallpaper.jpg', dim: .72)), SafeArea(child: CustomScrollView(physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()), slivers: [
        CupertinoSliverRefreshControl(onRefresh: () => load(force: true)),
        SliverList(delegate: SliverChildListDelegate([
          if (ann.isNotEmpty) card(Row(children: [const Icon(CupertinoIcons.speaker_2_fill, color: kAccent), const SizedBox(width: 10), Expanded(child: Text(ann))])),
          if (newBuild > 0)
            GestureDetector(
              onTap: () => launchUrl(Uri.parse('${Api.base}/download'), mode: LaunchMode.externalApplication),
              child: Container(
                margin: const EdgeInsets.fromLTRB(16, 4, 16, 6), padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: kAccent.withOpacity(0.18), borderRadius: BorderRadius.circular(12)),
                child: Row(children: [
                  const Icon(CupertinoIcons.arrow_down_circle_fill, color: kAccent), const SizedBox(width: 10),
                  Expanded(child: Text('فيه نسخة جديدة من التطبيق (رقم $newBuild). اضغط للتحميل.')),
                ]),
              ),
            ),
          CupertinoListSection.insetGrouped(children: [
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.bell_fill, color: kAccent),
              title: Text(tr('الإشعارات')),
              additionalInfo: unread > 0 ? Text('$unread جديد', style: const TextStyle(color: kRed)) : null,
              trailing: const CupertinoListTileChevron(),
              onTap: () async {
                await Navigator.push(context, CupertinoPageRoute(builder: (_) => const NoticesPage()));
                _calcUnread();
              },
            ),
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.arrow_clockwise, color: kAccent),
              title: Text(tr('تحديث الملفات')),
              subtitle: syncText.isEmpty ? null : Text(syncText),
              onTap: () => load(force: true),
            ),
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.speedometer, color: kAccent),
              title: Text(tr('اختبار السرعة')),
              subtitle: const Text('بيقيس سرعة التنزيل (من خلال النفق لو متصل)'),
              trailing: const CupertinoListTileChevron(),
              onTap: _speedTest,
            ),
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.arrow_2_circlepath, color: kAccent),
              title: Text(tr('إعادة الاتصال تلقائياً')),
              subtitle: const Text('لو النفق وقع أو الداتا اتقفلت وفتحت، بيرجع لوحده'),
              trailing: CupertinoSwitch(value: reconnect, onChanged: (v) {
                setState(() => reconnect = v);
                Api.prefSet('reconnect', v ? '1' : '0');
                ch.invokeMethod('setReconnect', {'value': v}).catchError((_) {});
              }),
            ),
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.share, color: kAccent),
              title: Text(tr('شارك التطبيق')),
              subtitle: const Text('انسخ رابط التحميل وابعته لأي حد'),
              onTap: () async {
                final link = 'https://shadow.spcfy.eu/get';
                await Clipboard.setData(ClipboardData(text: link));
                if (mounted) toast(context, 'اتنسخ الرابط: $link');
              },
            ),
          ]),
          CupertinoListSection.insetGrouped(children: [
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.link, color: kAccent),
              title: Text(Servers.active == null ? tr('السيرفرات') : 'السيرفر: ${Servers.active!.name}'),
              // العنوان بالاتجاه اللاتيني عشان الـ IP ما يتقلبش جوه النص العربي
              subtitle: Servers.active == null
                  ? const Text(
                      'مفيش سيرفر محفوظ مختار — التطبيق بيمشي على ملفات السيرفر',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis)
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Directionality(
                          textDirection: TextDirection.ltr,
                          child: Text(Servers.active!.endpoint,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                        Text(
                            kServerModes[Servers.active!.mode] ??
                                Servers.active!.mode,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                      ],
                    ),
              trailing: const CupertinoListTileChevron(),
              onTap: connected ? null : () => Navigator.of(context).push(CupertinoPageRoute(builder: (_) => const ServersPage())),
            ),
          ]),
          CupertinoListSection.insetGrouped(children: [
            CupertinoListTile(
              leading: Icon(cfg?['protocol'] == 'ssh' ? CupertinoIcons.lock_shield_fill : CupertinoIcons.paperplane_fill, color: kAccent),
              title: Text('${cfg?['name'] ?? 'اختر'}'),
              subtitle: cfg == null ? null : Text(_info(cfg!), maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: const CupertinoListTileChevron(),
              onTap: connected ? null : () async {
                if (configs.isEmpty) await load(silent: true); // من الكاش فوراً، بيتصل بس لو مفيش حاجة محفوظة
                if (configs.isEmpty) { if (mounted) toast(context, 'لا يوجد عناصر. افتح النت مرة واحدة لتحميل الملفات.'); return; }
                // بنقيس سرعة الوصول لكل سيرفر (ping) ونرتّبهم، عشان تختار الأسرع
                setState(() { busy = true; stage = 'بقيس سرعة السيرفرات...'; });
                final list = configs.whereType<Map>().take(25).toList();
                final ms = await Future.wait(list.map(_ping));
                if (mounted) setState(() { busy = false; stage = ''; });
                final idx = List<int>.generate(list.length, (i) => i)..sort((a, b) => (ms[a] ?? 99999).compareTo(ms[b] ?? 99999));
                final entries = <MapEntry<String, Map>>[
                  if (idx.isNotEmpty && ms[idx.first] != null) MapEntry('⚡ الأسرع تلقائياً  •  ${ms[idx.first]} ms', list[idx.first]),
                  for (final i in idx) MapEntry('${list[i]['name']}  •  ${ms[i] == null ? 'غير متاح' : '${ms[i]} ms'}', list[i]),
                ];
                if (!mounted) return;
                final r = await sheet<Map>(context, 'اختر الملف (الأسرع فوق)', entries);
                if (r != null) setState(() => cfg = r);
              },
            ),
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
          if (Servers.active != null && !busy)
            Padding(padding: const EdgeInsets.only(top: 6), child: Center(child: Text('السيرفر: ${Servers.active!.name}', textAlign: TextAlign.center, style: const TextStyle(fontSize: 13, color: CupertinoColors.systemGrey)))),
          Center(child: Text(busy && stage.isNotEmpty ? stage : (connected ? '${tr('متصل')}  •  ${fmt(sw.elapsed)}' : 'غير متصل'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: connected ? kGreen : CupertinoColors.systemGrey))),
          if (!connected && !busy && backoff > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(color: kRed.withOpacity(0.15), borderRadius: BorderRadius.circular(14)),
                child: Column(children: [
                  Text('السيرفر رفض الاتصال. المحاولة الجاية بعد $backoff ثانية.',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                  if (backoffKey.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Directionality(
                        textDirection: TextDirection.ltr,
                        child: Text(backoffKey,
                            style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
                      ),
                    ),
                  const SizedBox(height: 10),
                  CupertinoButton.filled(
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
                    onPressed: () => toggle(force: true),
                    child: const Text('اتصل دلوقتي'),
                  ),
                ]),
              ),
            ),
          if (connected && diag.isNotEmpty)
            Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 0), child: Center(child: Text(diag, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)))),
          if (fromCache && !connected && !busy)
            const Padding(padding: EdgeInsets.only(top: 6), child: Center(child: Text('وضع أوفلاين • الملفات المحفوظة على الجهاز', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)))),
          if (connected) ...[
            const SizedBox(height: 18),
            card(Column(children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                _stat('الإشارة', _bars(), ms == null ? '...' : (ms! < 0 ? tr('بدون إشارة') : '$ms ms\n${tr(const ['', 'ضعيفة', 'متوسطة', 'جيدة', 'ممتازة'][_level])}')),
                _stat('تنزيل', const Icon(CupertinoIcons.arrow_down_circle_fill, color: kGreen), '${fmtBytes(down)}\n${fmtBytes(spDown.round())}/s'),
                _stat('رفع', const Icon(CupertinoIcons.arrow_up_circle_fill, color: kAccent), '${fmtBytes(up)}\n${fmtBytes(spUp.round())}/s'),
              ]),
              const SizedBox(height: 12),
              Text('${tr('استهلاك الجلسة')}: ${fmtBytes(up + down)}   •   ${tr('الإجمالي')}: ${fmtBytes(totalBytes)}',
                  textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
            ])),
          ],
          const SizedBox(height: 30),
          Center(child: CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: () => Navigator.of(context).push(CupertinoPageRoute(builder: (_) => const CreditsPage())),
            child: const Text('© ahmedmobark • ShadowExploit', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
          )),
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
  AudioRecorder? rec;
  final player = AudioPlayer();
  final Map<String, Uint8List> _cache = {};
  bool recording = false, sending = false, chatClosed = false;
  int recSec = 0;
  String? playingId;
  PlayerState pstate = PlayerState.stopped;
  Duration pos = Duration.zero, dur = Duration.zero;

  @override
  void initState() {
    super.initState();
    load();
    timer = Timer.periodic(const Duration(seconds: 4), (_) => load());
    t.addListener(() { if (mounted) setState(() {}); });
    player.setReleaseMode(ReleaseMode.stop);
    player.onPlayerStateChanged.listen((s) { if (mounted) setState(() => pstate = s); });
    player.onPositionChanged.listen((d) { if (mounted) setState(() => pos = d); });
    player.onDurationChanged.listen((d) { if (mounted) setState(() => dur = d); });
  }

  @override
  void dispose() {
    timer?.cancel();
    recTimer?.cancel();
    rec?.dispose();
    player.dispose();
    super.dispose();
  }

  bool offlineChat = false;

  // الرسايل بتتحمّل من السيرفر لو فيه اتصال (حتى عبر النفق)، وإلا بتظهر آخر نسخة محفوظة
  Future<void> load() async {
    try {
      await _flushOutbox();
      var cached = false;
      final r = await Api.getCached('/chat', onSource: (c) => cached = c);
      var closed = chatClosed;
      try { final a = await Api.getCached('/announcement'); closed = a is Map && a['chatOpen'] == false; } catch (_) {}
      if (mounted) setState(() { msgs = r; offlineChat = cached; chatClosed = closed; });
    } catch (_) {}
  }

  // رسايل اتكتبت وفيه مفيش اتصال: بتتحفظ وتتبعت لوحدها أول ما الاتصال يرجع
  Future<List> _outbox() async { final o = await Api.cacheGet('chat_outbox'); return o is List ? List.from(o) : []; }

  Future<void> _flushOutbox() async {
    final box = await _outbox();
    if (box.isEmpty) return;
    final left = [];
    for (final m in box) {
      try { await Api.post('/chat', {'text': m}); }
      catch (e) {
        // الرسالة تفضل في الطابور لو المشكلة مؤقتة (نت أو السيرفر واقع)، وبنشيلها بس لو الدردشة مقفولة
        if ('$e' != 'chat_closed') left.add(m);
      }
    }
    await Api.cacheSet('chat_outbox', left);
  }

  Future<void> send() async {
    final m = t.text.trim(); if (m.isEmpty) return; t.clear();
    try { await Api.post('/chat', {'text': m}); load(); }
    catch (e) {
      if (Api.isNetworkError(e)) {
        final box = await _outbox(); box.add(m); await Api.cacheSet('chat_outbox', box);
        if (mounted) toast(context, 'مفيش اتصال دلوقتي. الرسالة محفوظة وهتتبعت أول ما الاتصال يرجع.');
      } else if (mounted) { toast(context, '$e' == 'chat_closed' ? 'الدردشة مقفولة حالياً من الإدارة' : '$e'); if ('$e' == 'chat_closed') setState(() => chatClosed = true); }
    }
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

  String _hm(DateTime d) => '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  String _dur(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  String _dayLabel(DateTime d) {
    final n = DateTime.now();
    bool same(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;
    if (same(d, n)) return tr('اليوم');
    if (same(d, n.subtract(const Duration(days: 1)))) return tr('أمس');
    return '${d.day}/${d.month}/${d.year}';
  }

  Color _nameColor(String id) {
    const cols = [Color(0xFFFF9F0A), Color(0xFF30D158), Color(0xFFBF5AF2), Color(0xFF64D2FF), Color(0xFFFF6482)];
    return cols[id.hashCode.abs() % cols.length];
  }

  Future<void> _upload(String kind, String name, String mime, List<int> bytes) async {
    if (bytes.length > 15 * 1024 * 1024) { if (mounted) toast(context, 'الحد الأقصى للملف 15 ميجا'); return; }
    setState(() => sending = true);
    try { await Api.upload(kind, name, mime, bytes, caption: kind == 'audio' ? '' : t.text.trim()); if (kind != 'audio') t.clear(); await load(); }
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

  // ---------- تسجيل صوت: مسجّل جديد في كل مرة عشان ما يعلقش بعد أول تسجيل ----------
  Future<void> startRec() async {
    try {
      final r = AudioRecorder();
      if (!await r.hasPermission()) { await r.dispose(); if (mounted) toast(context, 'محتاج إذن الميكروفون'); return; }
      final dir = await getTemporaryDirectory();
      await r.start(const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 64000, sampleRate: 44100),
          path: '${dir.path}/vn_${DateTime.now().millisecondsSinceEpoch}.m4a');
      rec = r; recSec = 0;
      recTimer?.cancel();
      recTimer = Timer.periodic(const Duration(seconds: 1), (_) { if (mounted) setState(() => recSec++); });
      if (mounted) setState(() => recording = true);
    } catch (e) { if (mounted) { setState(() => recording = false); toast(context, 'خطأ: $e'); } }
  }

  Future<void> stopRec({bool send = true}) async {
    recTimer?.cancel();
    final r = rec; rec = null;
    final secs = recSec;
    if (mounted) setState(() => recording = false);
    if (r == null) return;
    try {
      final p = await r.stop();
      await r.dispose();
      if (!send || p == null) return;
      if (secs < 1) { if (mounted) toast(context, 'التسجيل قصير جداً'); return; }
      final bytes = await File(p).readAsBytes();
      if (bytes.isEmpty) { if (mounted) toast(context, 'التسجيل فاضي'); return; }
      await _upload('audio', 'voice_${DateTime.now().millisecondsSinceEpoch}.m4a', 'audio/mp4', bytes);
      try { await File(p).delete(); } catch (_) {}
    } catch (e) { if (mounted) toast(context, 'خطأ: $e'); }
  }

  // ---------- تشغيل صوت: تشغيل / إيقاف مؤقت / استكمال / إعادة بعد الانتهاء ----------
  Future<void> _togglePlay(Map a) async {
    final id = '${a['id']}';
    try {
      if (playingId == id && pstate == PlayerState.playing) { await player.pause(); return; }
      if (playingId == id && pstate == PlayerState.paused) { await player.resume(); return; }
      await player.stop();
      final bytes = _cache[id] ?? await Api.fileBytes(id);
      _cache[id] = bytes;
      if (mounted) setState(() { playingId = id; pos = Duration.zero; dur = Duration.zero; });
      await player.play(BytesSource(bytes, mimeType: 'audio/mp4'));
    } catch (e) { if (mounted) toast(context, 'تعذر تشغيل الصوت: $e'); }
  }

  Future<void> _open(Map a) async {
    try {
      final bytes = await Api.fileBytes('${a['id']}');
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}/${a['name']}');
      await f.writeAsBytes(bytes);
      await OpenFilex.open(f.path);
    } catch (e) { if (mounted) toast(context, errText(e)); }
  }

  Future<void> _actions(Map m) async {
    final text = '${m['text'] ?? ''}';
    final v = await sheet<String>(context, 'الرسالة', [
      if (text.isNotEmpty) const MapEntry('نسخ', 'copy'),
      const MapEntry('حذف', 'del'),
    ]);
    if (v == 'copy') { Clipboard.setData(ClipboardData(text: text)); if (mounted) toast(context, 'تم النسخ'); }
    if (v == 'del') {
      try { await Api.del('/chat/${m['id']}'); load(); } catch (_) { if (mounted) toast(context, 'مش مسموح'); }
    }
  }

  Widget _att(Map m, bool mine) {
    final a = Map<String, dynamic>.from(m['att']);
    final url = '${Api.base}/api/files/${a['id']}';
    final fg = mine ? CupertinoColors.white : kAccent;
    final sub = mine ? CupertinoColors.white.withOpacity(.75) : CupertinoColors.systemGrey;
    if (a['kind'] == 'image') {
      return GestureDetector(
        onTap: () => Navigator.of(context).push(CupertinoPageRoute(builder: (_) => ImageViewPage(url: url))),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: Image.network(url, headers: Api.authHeaders, width: 230, fit: BoxFit.cover,
              loadingBuilder: (_, w, p) => p == null ? w : const SizedBox(width: 230, height: 120, child: Center(child: CupertinoActivityIndicator())),
              errorBuilder: (_, __, ___) => const SizedBox(width: 230, height: 80, child: Icon(CupertinoIcons.photo))),
        ),
      );
    }
    if (a['kind'] == 'audio') {
      final id = '${a['id']}';
      final active = playingId == id;
      final playing = active && pstate == PlayerState.playing;
      final hasDur = active && dur.inMilliseconds > 0;
      final v = hasDur ? (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0).toDouble() : 0.0;
      return SizedBox(
        width: 220,
        child: Row(children: [
          GestureDetector(
            onTap: () => _togglePlay(a),
            child: Icon(playing ? CupertinoIcons.pause_circle_fill : CupertinoIcons.play_circle_fill, size: 42, color: fg),
          ),
          const SizedBox(width: 8),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Stack(children: [
              Container(height: 4, decoration: BoxDecoration(color: fg.withOpacity(.3), borderRadius: BorderRadius.circular(2))),
              FractionallySizedBox(widthFactor: v, child: Container(height: 4, decoration: BoxDecoration(color: fg, borderRadius: BorderRadius.circular(2)))),
            ]),
            const SizedBox(height: 5),
            Text(hasDur ? '${_dur(pos)} / ${_dur(dur)}' : tr('رسالة صوتية'), style: TextStyle(fontSize: 11, color: sub)),
          ])),
        ]),
      );
    }
    return GestureDetector(
      onTap: () => _open(a),
      child: SizedBox(
        width: 230,
        child: Row(children: [
          Container(
            width: 42, height: 42,
            decoration: BoxDecoration(color: fg.withOpacity(.18), borderRadius: BorderRadius.circular(10)),
            child: Icon(CupertinoIcons.doc_fill, color: fg),
          ),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${a['name']}', maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14)),
            Text(_size(a['size']), style: TextStyle(fontSize: 11, color: sub)),
          ])),
        ]),
      ),
    );
  }

  Widget _msg(int idx, dynamic myId) {
    final m = msgs[idx] as Map;
    final prev = idx > 0 ? msgs[idx - 1] as Map : null;
    final mine = m['userId'] == myId;
    final d = DateTime.fromMillisecondsSinceEpoch((m['at'] as num?)?.toInt() ?? 0);
    final pd = prev == null ? null : DateTime.fromMillisecondsSinceEpoch((prev['at'] as num?)?.toInt() ?? 0);
    final newDay = pd == null || pd.year != d.year || pd.month != d.month || pd.day != d.day;
    final showName = !mine && (newDay || prev!['userId'] != m['userId']);
    final text = '${m['text'] ?? ''}';
    final hasAtt = m['att'] != null;
    final isImg = hasAtt && m['att']['kind'] == 'image';
    return Column(children: [
      if (newDay)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(color: kField, borderRadius: BorderRadius.circular(10)),
            child: Text(_dayLabel(d), style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
          ),
        ),
      Align(
        alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
        child: GestureDetector(
          onLongPress: () => _actions(m),
          child: Container(
            margin: EdgeInsets.only(top: showName || newDay ? 6 : 2, bottom: 1),
            padding: isImg ? const EdgeInsets.all(4) : const EdgeInsets.fromLTRB(12, 8, 12, 6),
            constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * .78),
            decoration: BoxDecoration(
              color: mine ? kAccent : kCard,
              borderRadius: BorderRadius.only(
                topLeft: const Radius.circular(18), topRight: const Radius.circular(18),
                bottomLeft: Radius.circular(mine ? 18 : 4), bottomRight: Radius.circular(mine ? 4 : 18)),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              if (showName)
                Padding(
                  padding: EdgeInsets.only(bottom: 3, left: isImg ? 8 : 0, right: isImg ? 8 : 0, top: isImg ? 4 : 0),
                  child: Text('${m['name']}${m['role'] == 'admin' ? ' 👑' : ''}',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: _nameColor('${m['userId']}'))),
                ),
              if (hasAtt) _att(m, mine),
              if (text.isNotEmpty)
                Padding(
                  padding: EdgeInsets.only(top: hasAtt ? 6 : 0, left: isImg ? 8 : 0, right: isImg ? 8 : 0),
                  child: Text(text, style: TextStyle(fontSize: 16, color: mine ? CupertinoColors.white : null)),
                ),
              Padding(
                padding: EdgeInsets.only(top: 2, left: isImg ? 8 : 0, right: isImg ? 8 : 0, bottom: isImg ? 4 : 0),
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Text(_hm(d), style: TextStyle(fontSize: 10, color: mine ? CupertinoColors.white.withOpacity(.7) : CupertinoColors.systemGrey)),
                ),
              ),
            ]),
          ),
        ),
      ),
    ]);
  }

  @override
  Widget build(BuildContext c) {
    final hasText = t.text.trim().isNotEmpty;
    final myId = Api.user?['id'];
    return CupertinoPageScaffold(
      navigationBar: const CupertinoNavigationBar(middle: Text('الدردشة')),
      child: SafeArea(child: Column(children: [
        if (chatClosed && Api.user?['role'] == 'admin')
          const Padding(padding: EdgeInsets.symmetric(vertical: 4), child: Text('الدردشة مقفولة للأعضاء (انت أدمن فتقدر تكتب)', style: TextStyle(fontSize: 11, color: kRed))),
        if (offlineChat)
          const Padding(padding: EdgeInsets.symmetric(vertical: 4), child: Text('وضع أوفلاين • آخر رسايل محفوظة، الجديدة هتتبعت لما الاتصال يرجع', style: TextStyle(fontSize: 11, color: CupertinoColors.systemGrey))),
        Expanded(child: msgs.isEmpty
            ? const Center(child: Text('ابدأ المحادثة', style: TextStyle(color: CupertinoColors.systemGrey)))
            : ListView.builder(
                reverse: true, padding: const EdgeInsets.fromLTRB(10, 8, 10, 8), itemCount: msgs.length,
                itemBuilder: (_, i) => _msg(msgs.length - 1 - i, myId),
              )),
        if (sending)
          const Padding(
            padding: EdgeInsets.all(6),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              CupertinoActivityIndicator(), SizedBox(width: 8), Text('جاري الرفع...', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
            ]),
          ),
        if (chatClosed && Api.user?['role'] != 'admin')
          Container(
            width: double.infinity, padding: const EdgeInsets.all(16), color: kCard,
            child: const Text('🔒 الدردشة مقفولة حالياً من الإدارة', textAlign: TextAlign.center, style: TextStyle(color: CupertinoColors.systemGrey)),
          )
        else
        Container(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 8), color: kCard,
          child: recording
              ? Row(children: [
                  CupertinoButton(padding: EdgeInsets.zero, onPressed: () => stopRec(send: false), child: const Icon(CupertinoIcons.delete, color: kRed)),
                  const SizedBox(width: 6),
                  const Icon(CupertinoIcons.circle_fill, color: kRed, size: 12),
                  const SizedBox(width: 8),
                  Text('${recSec ~/ 60}:${(recSec % 60).toString().padLeft(2, '0')}', style: const TextStyle(fontSize: 16)),
                  const SizedBox(width: 10),
                  const Expanded(child: Text('جاري التسجيل... اضغط للإرسال', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey))),
                  CupertinoButton(padding: EdgeInsets.zero, onPressed: () => stopRec(), child: const Icon(CupertinoIcons.arrow_up_circle_fill, size: 38)),
                ])
              : Row(children: [
                  CupertinoButton(padding: EdgeInsets.zero, onPressed: sending ? null : attach, child: const Icon(CupertinoIcons.paperclip, size: 26)),
                  Expanded(child: CupertinoTextField(
                    controller: t, placeholder: tr('اكتب رسالة...'), onSubmitted: (_) => send(),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(color: kField, borderRadius: BorderRadius.circular(20)),
                  )),
                  if (hasText)
                    CupertinoButton(padding: const EdgeInsets.only(right: 4), onPressed: send, child: const Icon(CupertinoIcons.arrow_up_circle_fill, size: 36))
                  else
                    CupertinoButton(padding: const EdgeInsets.only(right: 4), onPressed: sending ? null : startRec, child: const Icon(CupertinoIcons.mic_circle_fill, size: 36)),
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
      'إحصاء': const StatsTab(), 'كونفج': const ConfigsTab(), 'أعضاء': const UsersTab(),
      if (Api.user?['isOwner'] == true) 'أدمنية': const AdminsTab(),
      'إشعارات': const NoticesTab(),
      'بايثون': const ScriptsTab(),
      'إعدادات': const SettingsTab(),
    };
    final names = tabs.keys.toList();
    if (tab >= names.length) tab = 0;
    return CupertinoPageScaffold(
      navigationBar: const CupertinoNavigationBar(middle: Text('لوحة الأدمن')),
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

// الإصلاح الذاتي: فحص على مراحل لكل سيرفر محفوظ واختيار الأسرع الشغال.
// مفيش أي طلب للسيرفر الخلفي ولا صلاحية زيادة: كله على الجهاز.
class SelfRepairCard extends StatelessWidget {
  const SelfRepairCard({super.key});
  @override
  Widget build(BuildContext c) => CupertinoListSection.insetGrouped(margin: EdgeInsets.zero, header: const Text('الإصلاح الذاتي'), children: [
        CupertinoListTile(
          leading: const Icon(CupertinoIcons.wrench_fill, color: kAccent),
          title: const Text('أصلح'),
          subtitle: const Text('بيفحص كل سيرفر محفوظ على مراحل (DNS، الاتصال، TLS، Payload، تسجيل الدخول) ويختار الأسرع الشغال'),
          trailing: const CupertinoListTileChevron(),
          onTap: () => Navigator.of(c).push(CupertinoPageRoute(builder: (_) => const RepairPage())),
        ),
      ]);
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
    return ListView(padding: const EdgeInsets.all(14), children: [
      GridView.count(shrinkWrap: true, physics: const NeverScrollableScrollPhysics(), crossAxisCount: 2,
        crossAxisSpacing: 12, mainAxisSpacing: 12, childAspectRatio: 1.35, children: [
        for (final it in items)
          Container(
            decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(16)),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(it[2] as IconData, color: kAccent), const SizedBox(height: 4),
              Text('${s[it[0]] ?? '-'}', style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w700)),
              Text(it[1] as String, style: const TextStyle(color: CupertinoColors.systemGrey, fontSize: 13)),
            ]),
          ),
      ]),
      const SizedBox(height: 16),
      const SelfRepairCard(),
      const SizedBox(height: 12),
      const ApkCard(),
    ]);
  }
}

// رفع نسخة التطبيق (APK) من لوحة الأدمن: السيرفر بيقرا رقم الإصدار من جوه الملف،
// ويخدمه على /download فوراً، والتطبيق بيشوفه في /api/app-version ويعرض بانر تحديث.
class ApkCard extends StatefulWidget { const ApkCard({super.key}); @override State<ApkCard> createState() => _ApkCardState(); }
class _ApkCardState extends State<ApkCard> {
  Map info = {};
  bool busy = false, loading = true;
  double prog = 0;

  @override void initState() { super.initState(); load(); }

  Future<void> load() async {
    try {
      final r = await Api.get('/admin/apk');
      if (mounted) setState(() { info = r is Map ? r : {}; loading = false; });
    } catch (e) {
      if (mounted) setState(() => loading = false);
      if (mounted && !Api.isNetworkError(e)) toast(context, errText(e));
    }
  }

  String get _size { final b = info['size']; return b is int && b > 0 ? '${(b / 1048576).toStringAsFixed(1)} MB' : '-'; }
  String get _src { final v = '${info['source'] ?? ''}'; return v == 'upload' ? 'مرفوع من هنا' : (v == 'github' ? 'من GitHub' : 'مفيش ملف'); }

  Future<void> _pick() async {
    if (busy) return;
    try {
      final f = await openFile(acceptedTypeGroups: [const XTypeGroup(label: 'APK', extensions: ['apk'], mimeTypes: ['application/vnd.android.package-archive'])]);
      if (f == null) return;
      await _upload(f.path, false);
    } catch (e) { if (mounted) toast(context, errText(e)); }
  }

  Future<void> _upload(String path, bool force) async {
    setState(() { busy = true; prog = 0; });
    try {
      final r = await Api.uploadApk(path, force: force, onProgress: (p) { if (mounted) setState(() => prog = p); });
      if (!mounted) return;
      setState(() => busy = false);
      final m = r is Map ? r : const {};
      toast(context, 'اترفع: إصدار ${m['version'] ?? ''} (${m['build'] ?? ''})');
      await load();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => busy = false);
      if (e.status == 409) {
        final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => CupertinoAlertDialog(
          title: const Text('الملف مش بتاع التطبيق ده'),
          content: Text('${e.message}'),
          actions: [
            CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('ألغيت')),
            CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('ارفع على أي حال')),
          ]));
        if (ok == true) await _upload(path, true);
      } else { toast(context, e.message); }
    } catch (e) {
      if (!mounted) return;
      setState(() => busy = false);
      toast(context, Api.isNetworkError(e) ? 'الرفع اتقطع: اتأكد من النت وجرّب تاني' : errText(e));
    }
  }

  Future<void> _remove() async {
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => CupertinoAlertDialog(
      title: const Text('تشيل النسخة المرفوعة؟'),
      content: const Text('الرابط /download هيقف لحد ما ترفع نسخة تانية.'),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('لأ')),
        CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('شيلها')),
      ]));
    if (ok != true) return;
    try { await Api.del('/admin/apk'); await load(); if (mounted) toast(context, 'اتشالت'); }
    catch (e) { if (mounted) toast(context, errText(e)); }
  }

  @override
  Widget build(BuildContext c) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(16)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Icon(CupertinoIcons.device_phone_portrait, color: kAccent, size: 20),
        const SizedBox(width: 8),
        const Text('نسخة التطبيق (APK)', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
        const Spacer(),
        if (loading) const CupertinoActivityIndicator(radius: 8),
      ]),
      const SizedBox(height: 10),
      _row('الإصدار', (info['build'] ?? 0) == 0 ? 'مفيش نسخة على السيرفر' : '${info['version'] ?? ''} • build ${info['build']}'),
      _row('الحجم', _size),
      _row('المصدر', _src),
      if ('${info['package'] ?? ''}'.isNotEmpty) _row('الحزمة', '${info['package']}'),
      if (busy) Padding(padding: const EdgeInsets.only(top: 10), child: Column(children: [
        ClipRRect(borderRadius: BorderRadius.circular(6), child: Container(height: 6, color: CupertinoColors.systemGrey.withOpacity(0.25),
          child: FractionallySizedBox(alignment: Alignment.centerLeft,
            widthFactor: (prog <= 0 ? 0.04 : prog).clamp(0.04, 1.0).toDouble(),
            child: Container(color: kAccent)))),
        const SizedBox(height: 6),
        Text('بيترفع... ${(prog * 100).toStringAsFixed(0)}%', style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
      ])),
      const SizedBox(height: 12),
      Row(children: [
        Expanded(child: CupertinoButton(
          padding: const EdgeInsets.symmetric(vertical: 10), color: kAccent, borderRadius: BorderRadius.circular(12),
          onPressed: busy ? null : _pick, child: const Text('ارفع APK جديد'))),
        if ('${info['source'] ?? ''}' == 'upload') ...[
          const SizedBox(width: 8),
          CupertinoButton(padding: const EdgeInsets.symmetric(vertical: 10), onPressed: busy ? null : _remove, child: const Text('شيل')),
        ],
      ]),
      const Padding(padding: EdgeInsets.only(top: 8), child: Text('السيرفر بيقرا رقم الإصدار من جوه الـ APK، ويخدمه على /download فوراً. مفيش أي توكن مطلوب.',
        style: TextStyle(fontSize: 11, color: CupertinoColors.systemGrey))),
    ]),
  );

  Widget _row(String k, String v) => Padding(padding: const EdgeInsets.symmetric(vertical: 3), child: Row(children: [
    SizedBox(width: 70, child: Text(k, style: const TextStyle(fontSize: 12.5, color: CupertinoColors.systemGrey))),
    Expanded(child: Text(v, style: const TextStyle(fontSize: 12.5))),
  ]));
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
  Future<void> load() async { try { final r = await Api.get(widget.path); if (mounted) setState(() => items = r); } catch (e) { if (mounted && !Api.isNetworkError(e)) toast(context, errText(e)); } }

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
    try { await Api.post(widget.path, body); load(); } catch (e) { if (mounted) toast(context, errText(e)); }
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
  Future<void> load() async { try { final r = await Api.get('/admin/configs'); if (mounted) setState(() => items = r); } catch (e) { if (mounted && !Api.isNetworkError(e)) toast(context, errText(e)); } }

  static const _labels = {
    'name': 'اسم الملف', 'protocol': 'vless / vmess / trojan', 'address': 'عنوان السيرفر', 'port': 'البورت',
    'uuid': 'UUID / كلمة السر', 'host': 'الهوست (شركة)', 'sni': 'SNI', 'path': 'Path', 'network': 'ws / tcp / grpc',
    'security': 'tls / none (فاضي = تلقائي حسب البورت)', 'headerType': 'http لو payload على tcp (اختياري)',
    'serverId': 'serverId (اختياري)', 'sshUser': 'يوزر SSH', 'sshPass': 'باسورد SSH',
    'payload': 'Payload — التوكنات: [crlf] [host] [port] [sni] [ua] [random] [method] [protocol] [ws] [split] — مثال: GET / HTTP/1.1[crlf]Host: [sni][crlf]Upgrade: websocket[crlf][crlf]', 'proxyHost': 'هوست نفق البروكسي', 'proxyPort': 'بورت البروكسي (مثال 80)',
  };

  // الحقول اللي بتظهر لكل وضع SSH (الأساسي دايماً: الاسم والسيرفر والبورت واليوزر والباسورد)
  //  SSL          ← + SNI (هوست الشركة)
  //  Payload      ← + Payload + هوست/بورت نفق البروكسي
  //  SSL+Payload  ← الاتنين
  //  مباشر        ← الأساسي بس
  static List<String> _sshKeys(String mode) => [
        'name', 'address', 'port', 'sshUser', 'sshPass',
        if (mode == 'ssl' || mode == 'ssl_payload') 'sni',
        if (mode == 'payload' || mode == 'ssl_payload') ...['payload', 'proxyHost', 'proxyPort'],
      ];

  Future<void> form(String type, {Map<String, String> init = const {}, String note = ''}) async {
    final ssh = type == 'ssh';
    final allKeys = ssh
        ? ['name', 'address', 'port', 'sshUser', 'sshPass', 'sni', 'payload', 'proxyHost', 'proxyPort']
        : ['name', 'protocol', 'address', 'port', 'uuid', 'host', 'sni', 'path', 'network', 'security', 'headerType'];
    final defs = {'port': ssh ? '22' : '443', 'protocol': 'vless', 'path': '/', 'network': 'ws', 'proxyPort': '80'};
    final keys = allKeys;
    final ctl = {for (final k in keys) k: TextEditingController(text: init[k] ?? defs[k] ?? '')};
    String cat = (init['category'] == 'company') ? 'company' : 'net', mode = init['mode'] ?? 'ssl';
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => StatefulBuilder(builder: (_, set) => CupertinoAlertDialog(
      title: Text(ssh ? 'كونفج SSH جديد' : 'كونفج V2Ray جديد'),
      content: SizedBox(height: 380, child: SingleChildScrollView(child: Column(children: [
        if (note.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text(note, style: const TextStyle(color: kRed, fontSize: 12))),
        const SizedBox(height: 8),
        CupertinoSlidingSegmentedControl<String>(groupValue: cat, onValueChanged: (v) => set(() => cat = v ?? cat), children: const {
          'net': Text('نت', style: TextStyle(fontSize: 12)), 'company': Text('شركة', style: TextStyle(fontSize: 12))}),
        if (ssh) ...[
          const SizedBox(height: 8),
          CupertinoSlidingSegmentedControl<String>(groupValue: mode, onValueChanged: (v) => set(() => mode = v ?? mode), children: const {
            'ssl': Text('SSL', style: TextStyle(fontSize: 11)), 'payload': Text('Payload', style: TextStyle(fontSize: 11)),
            'ssl_payload': Text('SSL+Payload', style: TextStyle(fontSize: 11)), 'direct': Text('مباشر', style: TextStyle(fontSize: 11))}),
        ],
        for (final k in (ssh ? _sshKeys(mode) : keys.where((x) => x != 'headerType'))) Padding(padding: const EdgeInsets.only(top: 8),
            child: CupertinoTextField(controller: ctl[k],
                placeholder: tr(ssh && k == 'sni' ? 'SNI (هوست الشركة)' : _labels[k]!), maxLines: k == 'payload' ? 3 : 1)),
      ]))),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
        CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('حفظ')),
      ],
    )));
    if (ok != true) return;
    final shown = ssh ? _sshKeys(mode) : keys;
    final body = <String, dynamic>{
      for (final k in keys) k: shown.contains(k) ? ctl[k]!.text.trim() : '',
      'category': cat,
      'protocol': ssh ? 'ssh' : ctl['protocol']!.text.trim().toLowerCase(),
    };
    if (ssh) body['mode'] = mode;
    if (init['rawLink'] != null) body['rawLink'] = init['rawLink']!;
    if (body['name'] == '') body['name'] = '${body['protocol']} ${body['address']}';
    try { await Api.post('/admin/configs', body); load(); } catch (e) { if (mounted) toast(context, errText(e)); }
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

class UsersTab extends StatefulWidget { const UsersTab({super.key}); @override State<UsersTab> createState() => _UsersTabState(); }
class _UsersTabState extends State<UsersTab> {
  List users = [];
  bool get owner => Api.user?['isOwner'] == true;
  @override
  void initState() { super.initState(); load(); }
  Future<void> load() async { try { final r = await Api.get('/admin/users'); if (mounted) setState(() => users = r); } catch (_) {} }
  Future<void> act(Future f) async { try { await f; load(); } catch (e) { if (mounted) toast(context, errText(e)); } }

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
    catch (e) { if (mounted) toast(context, errText(e)); }
  }
  Future<void> add() async {
    final v = idCtl.text.trim();
    if (v.isEmpty) return;
    try {
      await Api.post('/admin/admins', {'telegramId': v});
      idCtl.clear(); load();
      if (mounted) toast(context, 'تمت الإضافة. هيبقى أدمن أول ما يدخل بالتليجرام.');
    } catch (e) { if (mounted) toast(context, errText(e)); }
  }
  Future<void> remove(String id) async {
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => CupertinoAlertDialog(
      title: const Text('إزالة أدمن'), content: Text('${tr('إزالة الأدمن صاحب الـ ID')} $id'),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
        CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('إزالة')),
      ]));
    if (ok != true) return;
    try { await Api.del('/admin/admins/$id'); load(); } catch (e) { if (mounted) toast(context, errText(e)); }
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
  bool chatOpen = true;
  @override
  void initState() {
    super.initState();
    Api.get('/announcement').then((r) { logo.text = r['logo'] ?? ''; ann.text = r['announcement'] ?? ''; mod.text = r['chatModerator'] ?? ''; if (mounted) setState(() => chatOpen = r['chatOpen'] != false); });
  }
  @override
  Widget build(BuildContext c) => ListView(padding: const EdgeInsets.all(16), children: [
        CupertinoListTile(
          title: Text(tr('الدردشة مفتوحة للأعضاء')),
          subtitle: Text(chatOpen ? 'الكل يقدر يكتب' : 'مقفولة: الأدمن بس يكتب'),
          trailing: CupertinoSwitch(value: chatOpen, onChanged: (v) async {
            setState(() => chatOpen = v);
            try { await Api.put('/admin/settings', {'chatOpen': v}); await Api.cacheSet('/announcement', {...(await Api.get('/announcement') as Map)}); }
            catch (e) { if (mounted) { setState(() => chatOpen = !v); toast(context, errText(e)); } }
          }),
        ),
        const SizedBox(height: 10),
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

// ---------- الإشعارات ----------
String _noticeTime(dynamic ms) {
  if (ms is! int || ms <= 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.day}/${d.month}/${d.year}  ${two(d.hour)}:${two(d.minute)}';
}

class NoticesPage extends StatefulWidget { const NoticesPage({super.key}); @override State<NoticesPage> createState() => _NoticesPageState(); }
class _NoticesPageState extends State<NoticesPage> {
  List items = [];
  bool cached = false;
  @override
  void initState() { super.initState(); _load(); }
  Future<void> _load() async {
    // الأول من المحفوظ فوراً، وبعدين من السيرفر لو فيه اتصال
    final c = await Api.cacheGet('/notices');
    if (mounted && c is List) setState(() { items = c; cached = true; });
    _markSeen();
    try {
      final r = await Api.get('/notices', timeout: const Duration(seconds: 10));
      await Api.cacheSet('/notices', r);
      if (mounted) setState(() { items = r; cached = false; });
      _markSeen();
    } catch (_) {}
  }
  void _markSeen() {
    var m = 0;
    for (final x in items) { if (x is Map && x['at'] is int && x['at'] > m) m = x['at']; }
    if (m > 0) Api.cacheSet('notices_seen', m);
  }
  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: const CupertinoNavigationBar(middle: Text('الإشعارات')),
        child: SafeArea(child: items.isEmpty
            ? const Center(child: Text('مفيش إشعارات', style: TextStyle(color: CupertinoColors.systemGrey)))
            : ListView(padding: const EdgeInsets.all(12), children: [
                if (cached) const Padding(padding: EdgeInsets.only(bottom: 8), child: Center(child: Text('وضع أوفلاين • آخر إشعارات محفوظة', style: TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)))),
                for (final n in items)
                  Container(
                    margin: const EdgeInsets.only(bottom: 10), padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(14)),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('${n['text'] ?? ''}', style: const TextStyle(fontSize: 15)),
                      const SizedBox(height: 6),
                      Text(_noticeTime(n['at']), style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                    ]),
                  ),
              ])),
      );
}

class NoticesTab extends StatefulWidget { const NoticesTab({super.key}); @override State<NoticesTab> createState() => _NoticesTabState(); }
class _NoticesTabState extends State<NoticesTab> {
  final t = TextEditingController();
  List items = [];
  bool busy = false;
  @override
  void initState() { super.initState(); _load(); }
  Future<void> _load() async { try { final r = await Api.get('/notices'); if (mounted) setState(() => items = r); } catch (_) {} }
  Future<void> _send() async {
    final m = t.text.trim(); if (m.isEmpty) return;
    setState(() => busy = true);
    try { await Api.post('/admin/notices', {'text': m}); t.clear(); await _load(); if (mounted) toast(context, 'اتبعت لكل الأعضاء'); }
    catch (e) { if (mounted) toast(context, errText(e)); }
    if (mounted) setState(() => busy = false);
  }
  @override
  Widget build(BuildContext c) => ListView(padding: const EdgeInsets.all(16), children: [
        CupertinoTextField(controller: t, placeholder: tr('اكتب إشعار للجميع'), padding: const EdgeInsets.all(14), maxLines: 4),
        const SizedBox(height: 12),
        CupertinoButton.filled(onPressed: busy ? null : _send, child: const Text('إرسال للجميع')),
        const SizedBox(height: 16),
        for (final n in items)
          Container(
            margin: const EdgeInsets.only(bottom: 8), padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(12)),
            child: Row(children: [
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${n['text'] ?? ''}'),
                const SizedBox(height: 4),
                Text(_noticeTime(n['at']), style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
              ])),
              CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.delete, color: kRed), onPressed: () async {
                try { await Api.del('/admin/notices/${n['id']}'); await _load(); } catch (e) { if (mounted) toast(context, errText(e)); }
              }),
            ]),
          ),
      ]);
}

// ---------- ملفات بايثون ----------

class ScriptsPage extends StatefulWidget { const ScriptsPage({super.key}); @override State<ScriptsPage> createState() => _ScriptsPageState(); }
class _ScriptsPageState extends State<ScriptsPage> {
  static const ch = MethodChannel('shadow/vpn');
  List items = [];
  List local = [];
  bool cached = false, loading = true, pyOk = true;
  @override
  void initState() { super.initState(); _load(); _loadLocal(); _checkPy(); }

  Future<void> _checkPy() async {
    bool v = false;
    try { v = await ch.invokeMethod('pyAvailable') == true; } catch (_) {}
    if (mounted) setState(() => pyOk = v);
  }

  Future<void> _loadLocal() async {
    final l = await Api.cacheGet('py_local');
    if (mounted) setState(() => local = l is List ? l : []);
  }

  // استيراد ملف .py من ذاكرة الجهاز وفتحه في المحرر
  Future<void> _import() async {
    try {
      final f = await openFile(acceptedTypeGroups: [const XTypeGroup(label: 'Python', extensions: ['py', 'txt'])]);
      if (f == null) return;
      final text = await File(f.path).readAsString();
      final name = f.name.trim().isEmpty ? 'script.py' : f.name;
      final old = await Api.cacheGet('py_local');
      final list = old is List ? List.from(old) : [];
      list.insert(0, {'name': name, 'code': text, 'at': DateTime.now().millisecondsSinceEpoch});
      await Api.cacheSet('py_local', list.take(50).toList());
      await _loadLocal();
      if (!mounted) return;
      await Navigator.of(context).push(CupertinoPageRoute(builder: (_) => PyIdePage(name: name, code: text)));
      _loadLocal();
    } catch (e) { if (mounted) toast(context, errText(e)); }
  }

  Future<void> _openLocal(Map f) async {
    await Navigator.of(context).push(CupertinoPageRoute(builder: (_) => PyIdePage(name: '${f['name']}', code: '${f['code'] ?? ''}')));
    _loadLocal();
  }

  Future<void> _load() async {
    final c = await Api.cacheGet('/scripts');
    if (c is List && mounted) setState(() { items = c; cached = true; loading = false; });
    try {
      final r = await Api.get('/scripts', timeout: const Duration(seconds: 10));
      await Api.cacheSet('/scripts', r);
      if (mounted) setState(() { items = r; cached = false; loading = false; });
    } catch (_) { if (mounted) setState(() => loading = false); }
  }

  // بايثون بيشتغل جوه التطبيق بس. مفيش أي طريق تاني (تيرمكس اتشال خالص)،
  // فلو النسخة مفيهاش بايثون مدمج بنقولها صريحة ونوجّه للبناء الجديد.
  Future<void> _run(Map sc) async {
    bool py = false;
    try { py = await ch.invokeMethod('pyAvailable') == true; } catch (_) {}
    if (py) {
      if (mounted) Navigator.of(context).push(CupertinoPageRoute(builder: (_) => ScriptConsolePage(script: sc)));
      return;
    }
    if (!mounted) return;
    await showCupertinoDialog(context: context, builder: (d) => CupertinoAlertDialog(
      title: const Text('مفيش بايثون جوه التطبيق'),
      content: const Text('النسخة اللي متثبتة عندك اتبنت من غير بايثون مدمج، فمفيش طريقة تشغّل السكريبت على الجهاز.\n\n'
          'نزّل نسخة التطبيق الجديدة (من السيرفر أو من صفحة Releases) وسجّل دخولك، وبعدها السكريبت هيشتغل هنا على طول.'),
      actions: [CupertinoDialogAction(onPressed: () => Navigator.pop(d), child: const Text('تمام'))]));
  }

  Future<void> _open(Map sc) async {
    final r = await sheet<String>(context, '${sc['name']}', [
      const MapEntry('تشغيل', 'run'), const MapEntry('عرض الكود', 'view'), const MapEntry('نسخ الكود', 'copy'),
    ]);
    if (r == 'run') { await _run(sc); }
    if (r == 'copy') { await Clipboard.setData(ClipboardData(text: '${sc['code']}')); if (mounted) toast(context, 'اتنسخ الكود'); }
    else if (r == 'view' && mounted) {
      showCupertinoDialog(context: context, builder: (d) => CupertinoAlertDialog(
        title: Text('${sc['name']}'),
        content: SizedBox(height: 320, child: SingleChildScrollView(child: Padding(padding: const EdgeInsets.only(top: 8), child: Text('${sc['code']}', textAlign: TextAlign.left, style: const TextStyle(fontSize: 11, fontFamily: 'monospace'))))),
        actions: [CupertinoDialogAction(onPressed: () => Navigator.pop(d), child: const Text('إغلاق'))]));
    }
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: const CupertinoNavigationBar(middle: Row(mainAxisSize: MainAxisSize.min, children: [PythonLogo(size: 20), SizedBox(width: 8), Text('بايثون')])),
        child: SafeArea(child: CustomScrollView(slivers: [
          CupertinoSliverRefreshControl(onRefresh: _load),
          SliverToBoxAdapter(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (!pyOk) Container(
              margin: const EdgeInsets.fromLTRB(12, 10, 12, 0), padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: const Color(0xFF3A1D1D), borderRadius: BorderRadius.circular(12)),
              child: const Text('النسخة اللي متثبتة اتبنت من غير بايثون مدمج، فالسكريبتات مش هتشتغل جوه التطبيق.\nنزّل نسخة جديدة من التطبيق.',
                  style: TextStyle(fontSize: 13, color: Color(0xFFFFB4B4)))),
            CupertinoListSection.insetGrouped(
              header: const Text('ملفاتي على الجهاز'),
              children: [
                CupertinoListTile(
                  leading: const Icon(CupertinoIcons.folder_badge_plus, color: kAccent),
                  title: const Text('افتح ملف .py من الجهاز'),
                  subtitle: const Text('يتعرض هنا وتقدر تعدّله وتشغّله وتشوف الخرج'),
                  onTap: _import,
                ),
                for (final f in local)
                  CupertinoListTile(
                    leading: const Icon(CupertinoIcons.doc_text_fill, color: kAccent),
                    title: Text('${f['name']}'),
                    trailing: CupertinoButton(padding: EdgeInsets.zero,
                        onPressed: () => _openLocal(f as Map),
                        child: const Icon(CupertinoIcons.play_circle_fill, size: 28, color: kGreen)),
                    onTap: () => _openLocal(f as Map),
                  ),
              ],
            ),
            if (items.isNotEmpty)
              CupertinoListSection.insetGrouped(
                header: const Text('سكريبتات السيرفر'),
                children: [
                  for (final sc in items)
                    CupertinoListTile(
                      leading: const Icon(CupertinoIcons.chevron_left_slash_chevron_right, color: kAccent),
                      title: Text('${sc['name']}'),
                      subtitle: ('${sc['desc'] ?? ''}').isEmpty ? null : Text('${sc['desc']}'),
                      trailing: CupertinoButton(padding: EdgeInsets.zero, onPressed: () => _run(sc as Map), child: const Icon(CupertinoIcons.play_circle_fill, size: 30, color: kGreen)),
                      onTap: () => _open(sc as Map),
                    ),
                ],
              ),
            if (items.isEmpty && local.isEmpty)
              const Padding(padding: EdgeInsets.all(24), child: Text('مفيش ملفات لسه. افتح ملف .py من الجهاز، أو ضيف سكريبت من لوحة الأدمن ← بايثون.',
                  textAlign: TextAlign.center, style: TextStyle(color: CupertinoColors.systemGrey))),
          ])),
        ])),
      );
}

// ---------- بايثون على الجهاز: محرر + مشغّل جوه التطبيق (من غير أي تطبيق تاني) ----------
// كل خطأ بيطلع بتلات حاجات مع بعض: الخطأ نفسه (في الخرج)، سببه المحتمل، واللي المفروض تعمله.
class PyDiag {
  final String cause, action;
  const PyDiag(this.cause, this.action);
}

PyDiag? explainPyError(String out) {
  if (out.isEmpty) return null;
  final mod = RegExp(r"ModuleNotFoundError: No module named '([^']+)'").firstMatch(out);
  if (mod != null) {
    final m = mod.group(1)!;
    return PyDiag('مكتبة "$m" مش موجودة جوه التطبيق.',
        'لو المكتبة pure-python بتتنزّل لوحدها عند التشغيل. لو فيها كود native، ضيفها في android_native/python/requirements.txt وأعد بناء التطبيق.');
  }
  final syn = RegExp(r'(SyntaxError|IndentationError)[^\n]*\n?[^\n]*line (\d+)', multiLine: true).firstMatch(out) ??
      RegExp(r'File "[^"]+", line (\d+)').firstMatch(out);
  if (RegExp(r'SyntaxError|IndentationError').hasMatch(out) && syn != null) {
    final ln = syn.groupCount >= 2 ? (syn.group(2) ?? syn.group(1)) : syn.group(1);
    return PyDiag('خطأ في السطر $ln.',
        'افتح السطر ده في المحرر، عدّله، اضغط حفظ، وبعدها شغّل تاني.');
  }
  final fnf = RegExp(r'FileNotFoundError[^\n]*[:\s]\s*[\x27"]([^\x27"]+)').firstMatch(out);
  if (fnf != null) {
    return PyDiag('الملف "${fnf.group(1)}" مش موجود.',
        'اتأكد من المسار، أو حط الملف جنب السكريبت. جوه التطبيق المسار الحالي هو مجلد التطبيق.');
  }
  final perm = RegExp(r'PermissionError[^\n]*[:\s]\s*[\x27"]([^\x27"]+)').firstMatch(out);
  if (perm != null) {
    return PyDiag('مفيش صلاحية على "${perm.group(1)}".',
        'التطبيق مش قادر يكتب في المكان ده. استخدم مجلد التطبيق (المسار الحالي) بدل مسار النظام.');
  }
  final host = RegExp(r"https?://([^/\s:']+)").firstMatch(out) ?? RegExp(r"host='([^']+)'").firstMatch(out);
  if (RegExp(r'requests\.exceptions\.(ConnectionError|ConnectTimeout|ReadTimeout|SSLError|TooManyRedirects)').hasMatch(out) ||
      RegExp(r'Max retries exceeded').hasMatch(out)) {
    final h = host?.group(1) ?? 'الموقع';
    return PyDiag('مش قادر يوصل لـ $h.',
        'لو النفق مقفول أو الموقع محجوب، شغّل الاتصال الأول. لو الموقع محتاج إنترنت عادي، جرّب من غير نفق.');
  }
  if (RegExp(r'NameError: name \x27([^\x27]+)\x27').hasMatch(out)) {
    final n = RegExp(r'NameError: name \x27([^\x27]+)\x27').firstMatch(out)!.group(1);
    return PyDiag('الاسم "$n" مش معرّف.',
        'غالباً نسيت تعريف المتغير أو الـ import. راجع السطر اللي في آخر traceback.');
  }
  if (RegExp(r'TypeError|ValueError|AttributeError|KeyError|IndexError').hasMatch(out)) {
    final line = RegExp(r'File "[^"]+", line (\d+)').allMatches(out).lastOrNull?.group(1);
    return PyDiag('خطأ في تشغيل الكود${line != null ? " عند السطر $line" : ""}.',
        'شوف آخر سطر في الـ traceback ده هو مكان المشكلة، عدّله واحفظ وشغّل تاني.');
  }
  return null;
}

class PyIdePage extends StatefulWidget {
  final String name;
  final String code;
  const PyIdePage({super.key, required this.name, required this.code});
  @override
  State<PyIdePage> createState() => _PyIdePageState();
}

class _PyIdePageState extends State<PyIdePage> {
  static const ch = MethodChannel('shadow/vpn');
  late final TextEditingController code = TextEditingController(text: widget.code);
  final outScroll = ScrollController();
  String? id;
  String out = '';
  int seq = 0;
  bool running = false, starting = false, done = true, dirty = false;
  dynamic exitCode;
  String? fatal;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    code.addListener(() { if (!dirty) setState(() => dirty = true); });
  }

  @override
  void dispose() {
    timer?.cancel();
    if (id != null && running) ch.invokeMethod('pyStop', {'id': id}).catchError((_) {});
    code.dispose(); outScroll.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    if (code.text.trim().isEmpty) { toast(context, 'اكتب كود بايثون الأول'); return; }
    timer?.cancel();
    setState(() { out = ''; seq = 0; done = false; starting = true; running = true; exitCode = null; fatal = null; });
    await _save(silent: true);
    try {
      final r = await ch.invokeMethod('pyStart', {'name': widget.name, 'code': code.text, 'req': ''});
      id = '$r';
      if (mounted) setState(() => starting = false);
      timer = Timer.periodic(const Duration(milliseconds: 250), (_) => _poll());
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() {
        starting = false; running = false; done = true;
        fatal = e.code == 'PY_UNAVAILABLE'
            ? 'التطبيق ده اتبنى من غير بايثون مدمج. نزّل نسخة جديدة عشان السكريبت يشتغل على الجهاز.'
            : 'فشل بدء بايثون: ${e.message}';
      });
    } catch (e) {
      if (mounted) setState(() { starting = false; running = false; done = true; fatal = errText(e); });
    }
  }

  bool _polling = false;
  Future<void> _poll() async {
    if (_polling || id == null) return;
    _polling = true;
    try {
      final raw = await ch.invokeMethod('pyPoll', {'id': id, 'since': seq});
      final d = jsonDecode('$raw') as Map;
      if (!mounted) return;
      final t = '${d['text'] ?? ''}';
      final fin = d['done'] == true;
      if (t.isNotEmpty || fin) {
        setState(() {
          out += t;
          seq = (d['seq'] as num).toInt();
          if (fin) { done = true; running = false; exitCode = d['exit']; }
        });
        if (fin) timer?.cancel();
        WidgetsBinding.instance.addPostFrameCallback((_) { if (outScroll.hasClients) outScroll.jumpTo(outScroll.position.maxScrollExtent); });
      }
    } catch (_) {} finally { _polling = false; }
  }

  Future<void> _stop() async {
    if (id != null) { try { await ch.invokeMethod('pyStop', {'id': id}); } catch (_) {} }
    timer?.cancel();
    if (mounted) setState(() { running = false; done = true; out += '\n[اتوقف]\n'; });
  }

  Future<void> _save({bool silent = false}) async {
    try {
      final old = await Api.cacheGet('py_local');
      final list = old is List ? List.from(old) : [];
      final item = {'name': widget.name, 'code': code.text, 'at': DateTime.now().millisecondsSinceEpoch};
      final i = list.indexWhere((e) => '${e['name']}' == widget.name);
      if (i >= 0) list[i] = item; else list.insert(0, item);
      await Api.cacheSet('py_local', list.take(50).toList());
      if (mounted) setState(() => dirty = false);
      if (!silent && mounted) toast(context, 'اتحفظ');
    } catch (e) { if (!silent && mounted) toast(context, errText(e)); }
  }

  Future<void> _export() async {
    try {
      final d = await getApplicationDocumentsDirectory();
      final safe = widget.name.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
      final f = File('${d.path}/shadow_$safe.txt');
      await f.writeAsString('${widget.name}\n\n$out');
      await OpenFilex.open(f.path);
    } catch (e) { if (mounted) toast(context, errText(e)); }
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: Text(widget.name, overflow: TextOverflow.ellipsis),
          leading: CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: _save,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(CupertinoIcons.pencil, size: 18, color: dirty ? kAccent : CupertinoColors.systemGrey),
              const SizedBox(width: 4),
              Text('حفظ', style: TextStyle(fontSize: 15, color: dirty ? kAccent : CupertinoColors.systemGrey, fontWeight: dirty ? FontWeight.w700 : FontWeight.w400)),
            ])),
          trailing: CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: running ? _stop : _run,
            child: Icon(running ? CupertinoIcons.stop_circle_fill : CupertinoIcons.play_circle_fill, size: 30, color: running ? kRed : kGreen)),
        ),
        child: SafeArea(child: Column(children: [
          Expanded(flex: 3, child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
            child: CupertinoTextField(
              controller: code, maxLines: null, expands: true, textAlignVertical: TextAlignVertical.top,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
              placeholder: 'اكتب كود بايثون هنا...',
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: const Color(0xFF141821), borderRadius: BorderRadius.circular(12), border: Border.all(color: const Color(0xFF232B3B))),
            ))),
          Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: Row(children: [
            CupertinoButton(padding: const EdgeInsets.all(8), onPressed: () { Clipboard.setData(ClipboardData(text: out)); toast(context, 'اتنسخ الخرج'); },
                child: const Icon(CupertinoIcons.doc_on_doc, size: 20)),
            CupertinoButton(padding: const EdgeInsets.all(8), onPressed: out.isEmpty ? null : () => Share.share(out, subject: widget.name),
                child: const Icon(CupertinoIcons.share, size: 20)),
            CupertinoButton(padding: const EdgeInsets.all(8), onPressed: out.isEmpty ? null : _export,
                child: const Icon(CupertinoIcons.square_arrow_down, size: 20)),
            if (dirty) const Padding(padding: EdgeInsets.symmetric(horizontal: 4), child: Text('مش محفوظ', style: TextStyle(fontSize: 11, color: CupertinoColors.systemGrey))),
            const Spacer(),
            if (starting) const CupertinoActivityIndicator(radius: 8),
            Padding(padding: const EdgeInsets.only(right: 6), child: Text(
              done ? (exitCode == null ? '' : 'خرج بكود $exitCode') : 'بيشتغل...',
              style: TextStyle(fontSize: 12, color: (exitCode == null || exitCode == 0) ? CupertinoColors.systemGrey : kRed))),
          ])),
          if (done && fatal == null && explainPyError(out) != null) Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
            child: Container(
              width: double.infinity, padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: const Color(0xFF2A1B12), borderRadius: BorderRadius.circular(12), border: Border.all(color: const Color(0xFF5A3A1A))),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  const Icon(CupertinoIcons.exclamationmark_triangle_fill, size: 16, color: Color(0xFFFF9F0A)),
                  const SizedBox(width: 6),
                  Expanded(child: Text('السبب: ${explainPyError(out)!.cause}', style: const TextStyle(fontSize: 12.5, color: Color(0xFFFFC98A), fontWeight: FontWeight.w600))),
                ]),
                const SizedBox(height: 4),
                Text('الحل: ${explainPyError(out)!.action}', style: const TextStyle(fontSize: 12.5, color: Color(0xFFE8D5C0))),
              ]),
            )),
          Expanded(flex: 2, child: Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(10, 0, 10, 10), padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: const Color(0xFF0B0E14), borderRadius: BorderRadius.circular(12)),
            child: SingleChildScrollView(controller: outScroll, child: Text(
              fatal ?? (out.isEmpty ? (running ? 'بيشتغل...' : 'الخرج هيظهر هنا') : out),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: Color(0xFFCFE3FF)),
            )),
          )),
        ])),
      );
}

// ---------- كونسول تشغيل بايثون جوه التطبيق ----------
class ScriptConsolePage extends StatefulWidget {
  final Map script;
  const ScriptConsolePage({super.key, required this.script});
  @override
  State<ScriptConsolePage> createState() => _ScriptConsolePageState();
}

class _ScriptConsolePageState extends State<ScriptConsolePage> {
  static const ch = MethodChannel('shadow/vpn');
  final scroll = ScrollController();
  final input = TextEditingController();
  String? id;
  String out = '';
  int seq = 0;
  bool done = false, starting = true;
  dynamic exitCode;
  List report = [];
  Timer? timer;
  String? fatal;

  @override
  void initState() { super.initState(); _start(); }
  @override
  void dispose() { timer?.cancel(); if (id != null && !done) ch.invokeMethod('pyStop', {'id': id}).catchError((_) {}); scroll.dispose(); input.dispose(); super.dispose(); }

  Future<void> _start() async {
    timer?.cancel();
    setState(() { out = ''; seq = 0; done = false; starting = true; exitCode = null; report = []; fatal = null; });
    try {
      final r = await ch.invokeMethod('pyStart', {'name': '${widget.script['name']}', 'code': '${widget.script['code']}', 'req': '${widget.script['req'] ?? ''}'});
      id = '$r';
      setState(() => starting = false);
      timer = Timer.periodic(const Duration(milliseconds: 250), (_) => _poll());
    } on PlatformException catch (e) {
      setState(() { starting = false; done = true; fatal = e.code == 'PY_UNAVAILABLE' ? 'التطبيق ده اتبنى من غير بايثون مدمج. نزّل نسخة جديدة من التطبيق عشان السكريبت يشتغل على الجهاز.' : 'فشل بدء بايثون: ${e.message}'; });
    } catch (e) {
      setState(() { starting = false; done = true; fatal = errText(e); });
    }
  }

  bool _polling = false;
  Future<void> _poll() async {
    if (_polling || id == null) return;
    _polling = true;
    try {
      final raw = await ch.invokeMethod('pyPoll', {'id': id, 'since': seq});
      final d = jsonDecode('$raw') as Map;
      if (!mounted) return;
      final t = '${d['text'] ?? ''}';
      final fin = d['done'] == true;
      if (t.isNotEmpty || fin) {
        setState(() {
          out += t; seq = (d['seq'] as num).toInt();
          if (fin) { done = true; exitCode = d['exit']; report = (d['report'] as List?) ?? []; }
        });
        if (fin) { timer?.cancel(); _saveReport(); }
        WidgetsBinding.instance.addPostFrameCallback((_) { if (scroll.hasClients) scroll.jumpTo(scroll.position.maxScrollExtent); });
      }
    } catch (_) {} finally { _polling = false; }
  }

  Future<void> _saveReport() async {
    try {
      final old = await Api.cacheGet('/py_reports');
      final list = old is List ? List.from(old) : [];
      list.insert(0, {'name': '${widget.script['name']}', 'at': DateTime.now().toIso8601String(), 'exit': exitCode, 'report': report});
      await Api.cacheSet('/py_reports', list.take(30).toList());
    } catch (_) {}
  }

  Future<void> _send() async {
    final t = input.text;
    if (id == null || done) return;
    input.clear();
    try { await ch.invokeMethod('pySend', {'id': id, 'text': t}); } catch (_) {}
  }

  Future<void> _stop() async { if (id != null) { try { await ch.invokeMethod('pyStop', {'id': id}); } catch (_) {} } }

  (IconData, Color) _icon(String t) {
    switch (t) {
      case 'fix': return (CupertinoIcons.wrench_fill, kGreen);
      case 'error': return (CupertinoIcons.xmark_octagon_fill, kRed);
      case 'warn': return (CupertinoIcons.exclamationmark_triangle_fill, const Color(0xFFFF9F0A));
      case 'ok': return (CupertinoIcons.checkmark_seal_fill, kGreen);
      default: return (CupertinoIcons.info_circle_fill, kAccent);
    }
  }

  Widget _reportCard() {
    if (!done || report.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8), padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: const Color(0xFF1C1C1E), borderRadius: BorderRadius.circular(14)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const Text('تقرير التشغيل', style: TextStyle(fontWeight: FontWeight.w700)),
          const Spacer(),
          CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.doc_on_doc, size: 18),
              onPressed: () { Clipboard.setData(ClipboardData(text: report.map((e) => '[${e['t']}] ${e['msg']}').join('\n\n'))); toast(context, 'اتنسخ التقرير'); }),
        ]),
        for (final e in report)
          Padding(padding: const EdgeInsets.only(top: 8), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(_icon('${e['t']}').$1, size: 18, color: _icon('${e['t']}').$2),
            const SizedBox(width: 8),
            Expanded(child: Text('${e['msg']}', style: const TextStyle(fontSize: 13))),
          ])),
      ]),
    );
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: Text('${widget.script['name']}'),
          leading: CupertinoButton(padding: EdgeInsets.zero, onPressed: () { Clipboard.setData(ClipboardData(text: out)); toast(context, 'اتنسخ الخرج'); }, child: const Icon(CupertinoIcons.doc_on_doc, size: 20)),
          trailing: done
              ? CupertinoButton(padding: EdgeInsets.zero, onPressed: _start, child: const Icon(CupertinoIcons.arrow_clockwise))
              : CupertinoButton(padding: EdgeInsets.zero, onPressed: _stop, child: const Icon(CupertinoIcons.stop_circle_fill, color: kRed)),
        ),
        child: SafeArea(child: Column(children: [
          Expanded(child: starting
              ? const Center(child: CupertinoActivityIndicator())
              : ListView(controller: scroll, padding: const EdgeInsets.all(12), children: [
                  if (fatal != null) Text(fatal!, style: const TextStyle(color: kRed)),
                  Directionality(textDirection: TextDirection.ltr, child: RichText(text: TextSpan(text: out, style: CupertinoTheme.of(c).textTheme.textStyle.copyWith(fontFamily: 'monospace', fontSize: 12.5, height: 1.35)))),
                  if (!done) const Padding(padding: EdgeInsets.only(top: 8), child: CupertinoActivityIndicator(radius: 8)),
                ])),
          _reportCard(),
          if (!done) Padding(padding: const EdgeInsets.fromLTRB(12, 0, 12, 10), child: Row(children: [
            Expanded(child: CupertinoTextField(controller: input, placeholder: 'إدخال للسكريبت (input) ...', onSubmitted: (_) => _send(), textDirection: TextDirection.ltr)),
            CupertinoButton(padding: const EdgeInsets.only(left: 8), onPressed: _send, child: const Icon(CupertinoIcons.arrow_up_circle_fill, size: 30)),
          ])),
        ])),
      );
}

class ScriptsTab extends StatefulWidget { const ScriptsTab({super.key}); @override State<ScriptsTab> createState() => _ScriptsTabState(); }
class _ScriptsTabState extends State<ScriptsTab> {
  final name = TextEditingController(), desc = TextEditingController(), req = TextEditingController(), code = TextEditingController();
  List items = [];
  String? editId;
  bool busy = false;
  @override
  void initState() { super.initState(); _load(); }
  Future<void> _load() async { try { final r = await Api.get('/scripts'); if (mounted) setState(() => items = r); } catch (e) { if (mounted && !Api.isNetworkError(e)) toast(context, errText(e)); } }

  Future<void> _pickFile() async {
    try {
      final f = await openFile(acceptedTypeGroups: [const XTypeGroup(label: 'Python', extensions: ['py', 'txt'])]);
      if (f == null) return;
      code.text = await f.readAsString();
      if (name.text.trim().isEmpty) name.text = f.name.replaceAll(RegExp(r'\.(py|txt)$'), '');
      if (mounted) setState(() {});
    } catch (e) { if (mounted) toast(context, errText(e)); }
  }

  void _clear() { name.clear(); desc.clear(); req.clear(); code.clear(); editId = null; }

  Future<void> _save() async {
    if (name.text.trim().isEmpty || code.text.trim().isEmpty) return toast(context, 'اكتب الاسم والكود (أو اختار ملف)');
    setState(() => busy = true);
    final body = {'name': name.text.trim(), 'desc': desc.text.trim(), 'req': req.text.trim(), 'code': code.text};
    try {
      if (editId == null) { await Api.post('/admin/scripts', body); } else { await Api.put('/admin/scripts/$editId', body); }
      _clear(); await _load();
      if (mounted) toast(context, 'اتحفظ');
    } catch (e) { if (mounted) toast(context, errText(e)); }
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext c) => ListView(padding: const EdgeInsets.all(16), children: [
        Text(editId == null ? 'ملف بايثون جديد' : 'تعديل الملف', style: const TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        CupertinoTextField(controller: name, placeholder: tr('الاسم'), padding: const EdgeInsets.all(12)),
        const SizedBox(height: 8),
        CupertinoTextField(controller: desc, placeholder: tr('وصف قصير (اختياري)'), padding: const EdgeInsets.all(12)),
        const SizedBox(height: 8),
        CupertinoTextField(controller: req, placeholder: tr('مكتبات pip (اختياري) مثال: requests colorama'), padding: const EdgeInsets.all(12)),
        const SizedBox(height: 8),
        CupertinoTextField(controller: code, placeholder: tr('الكود (الصقه هنا أو اختار ملف .py)'), padding: const EdgeInsets.all(12), minLines: 6, maxLines: 14, style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(child: CupertinoButton(padding: const EdgeInsets.symmetric(vertical: 12), color: kCard, onPressed: _pickFile, child: const Text('اختيار ملف .py'))),
          const SizedBox(width: 8),
          Expanded(child: CupertinoButton.filled(padding: const EdgeInsets.symmetric(vertical: 12), onPressed: busy ? null : _save, child: Text(editId == null ? 'حفظ' : 'تحديث'))),
        ]),
        if (editId != null) CupertinoButton(onPressed: () => setState(_clear), child: const Text('إلغاء التعديل')),
        const SizedBox(height: 14),
        for (final sc in items)
          Container(
            margin: const EdgeInsets.only(bottom: 8), padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(12)),
            child: Row(children: [
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${sc['name']}', style: const TextStyle(fontWeight: FontWeight.w600)),
                if (('${sc['desc'] ?? ''}').isNotEmpty) Text('${sc['desc']}', style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
              ])),
              CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.pencil, color: kAccent), onPressed: () => setState(() {
                editId = '${sc['id']}'; name.text = '${sc['name']}'; desc.text = '${sc['desc'] ?? ''}'; req.text = '${sc['req'] ?? ''}'; code.text = '${sc['code']}';
              })),
              CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.delete, color: kRed), onPressed: () async {
                try { await Api.del('/admin/scripts/${sc['id']}'); if (editId == '${sc['id']}') _clear(); await _load(); } catch (e) { if (mounted) toast(context, errText(e)); }
              }),
            ]),
          ),
      ]);
}

// ---------- حقوق المطوّر ----------
class CreditsPage extends StatelessWidget {
  const CreditsPage({super.key});
  static const wa = 'https://whatsapp.com/channel/0029Vb7Tdre8qJ01I3DioT01';
  static const tg = 'https://t.me/SE_EH0';
  Future<void> _open(String u) => launchUrl(Uri.parse(u), mode: LaunchMode.externalApplication);

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: const CupertinoNavigationBar(middle: Text('حقوق المطوّر')),
        child: SafeArea(child: ListView(padding: const EdgeInsets.all(16), children: [
          const SizedBox(height: 10),
          Center(child: ClipRRect(borderRadius: BorderRadius.circular(26), child: Image.asset('assets/images/logo.png', width: 96, height: 96))),
          const SizedBox(height: 12),
          const Center(child: Text('Shadow Tunnel Plus', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700))),
          const SizedBox(height: 6),
          const Center(child: Text('ahmedmobark', style: TextStyle(fontSize: 16, color: CupertinoColors.systemGrey))),
          const SizedBox(height: 18),
          CupertinoListSection.insetGrouped(header: const Text('تابعنا'), children: [
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.chat_bubble_text_fill, color: kGreen),
              title: const Text('تابع قناة ShadowExploit في واتساب'),
              trailing: const CupertinoListTileChevron(), onTap: () => _open(wa),
            ),
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.paperplane_fill, color: kAccent),
              title: const Text('قناة تليجرام'), subtitle: const Text('t.me/SE_EH0'),
              trailing: const CupertinoListTileChevron(), onTap: () => _open(tg),
            ),
          ]),
          const SizedBox(height: 12),
          const Center(child: Text('© ahmedmobark — جميع الحقوق محفوظة', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey))),
        ])),
      );
}

// ---------- الإعدادات: اللغة + المظهر + الحساب ----------
const kDnsOptions = <String, String>{
  '1.1.1.1': 'Cloudflare  1.1.1.1  (DoH: cloudflare-dns.com)',
  '8.8.8.8': 'Google  8.8.8.8  (DoH: dns.google)',
  '9.9.9.9': 'Quad9  9.9.9.9  (DoH: dns.quad9.net)',
  '94.140.14.14': 'AdGuard  94.140.14.14  (DoH: dns.adguard-dns.com)',
};

// طريقة DNS عبر النفق: DoH بيمرّر الاستعلام على 443 (زي أي موقع)، فمش بيتحجب زي بورت 53
const kDnsModes = <String, String>{
  'tcp': 'TCP — DNS-over-TCP على 53 (الافتراضي)',
  'doh': 'DoH — DNS-over-HTTPS على 443 (لو 53 محجوب على شبكتك)',
};

const kMtuOptions = <int, String>{
  1200: '1200 — أأمن حاجة لو النت بيقطع كتير',
  1300: '1300 — احتياطي',
  1400: '1400 — الافتراضي (مناسب للموبايل)',
  1500: '1500 — أعلى سرعة، بس بيتقطّع على شبكات كتير',
};

class PrefsExtras extends StatefulWidget { const PrefsExtras({super.key}); @override State<PrefsExtras> createState() => _PrefsExtrasState(); }
class _PrefsExtrasState extends State<PrefsExtras> {
  bool auto = false, compress = true, tdns = true;
  String dns = '1.1.1.1';
  String dnsMode = 'tcp';
  int mtu = 1400;
  @override
  void initState() { super.initState(); _init(); }
  Future<void> _init() async {
    final a = await Api.prefGet('auto'), d = await Api.prefGet('dns'), cp = await Api.prefGet('compress'), td = await Api.prefGet('tdns');
    final dm = await Api.prefGet('dnsmode'), mt = await Api.prefGet('mtu');
    final mtv = int.tryParse(mt ?? '');
    if (mounted) setState(() {
      auto = a == '1'; compress = cp != '0'; tdns = td != '0';
      if (d != null && kDnsOptions.containsKey(d)) dns = d;
      if (dm != null && kDnsModes.containsKey(dm)) dnsMode = dm;
      if (mtv != null && kMtuOptions.containsKey(mtv)) mtu = mtv;
    });
  }
  @override
  Widget build(BuildContext c) => Column(children: [
        CupertinoListSection.insetGrouped(header: const Text('التسريع والاتصال'), children: [
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.power, color: kAccent),
            title: const Text('اتصال تلقائي عند فتح التطبيق'),
            subtitle: const Text('بيوصّل بآخر ملف استخدمته أول ما تفتح'),
            trailing: CupertinoSwitch(value: auto, onChanged: (v) { setState(() => auto = v); Api.prefSet('auto', v ? '1' : '0'); }),
          ),
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.globe, color: kAccent),
            title: const Text('DNS عبر النفق (زي NetMod)'),
            subtitle: const Text('بيحل الأسماء من خلال النفق بالـ DNS اللي اخترته بدل DNS السيرفر البطيء. لو قفلته، السيرفر هو اللي بيحل الأسماء.'),
            trailing: CupertinoSwitch(value: tdns, onChanged: (v) { setState(() => tdns = v); Api.prefSet('tdns', v ? '1' : '0'); }),
          ),
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.speedometer, color: kAccent),
            title: const Text('ضغط بيانات النفق'),
            subtitle: const Text('بيسرّع التصفح على النت البطيء (SSH). فعّله أو اقفله حسب السيرفر.'),
            trailing: CupertinoSwitch(value: compress, onChanged: (v) { setState(() => compress = v); Api.prefSet('compress', v ? '1' : '0'); }),
          ),
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.battery_full, color: kAccent),
            title: const Text('السماح بالعمل في الخلفية'),
            subtitle: const Text('تجاهل توفير البطارية عشان النفق ما يتقفلش لوحده'),
            trailing: const CupertinoListTileChevron(),
            onTap: () async {
              try {
                final ok = await const MethodChannel('shadow/vpn').invokeMethod('batteryOpt');
                if (ok == true && mounted) toast(context, 'مفعّل بالفعل ✅');
              } catch (_) {}
            },
          ),
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.globe, color: kAccent),
            title: const Text('طريقة DNS'),
            subtitle: const Text('الافتراضي TCP زي النسخة اللي كان الاتصال فيها كويس. جرّب DoH لو بورت 53 محجوب على شبكتك.'),
            additionalInfo: Text(dnsMode == 'tcp' ? 'TCP 53' : 'DoH 443'),
            trailing: const CupertinoListTileChevron(),
            onTap: () async {
              final r = await sheet<String>(c, 'طريقة DNS', [for (final e in kDnsModes.entries) MapEntry(e.value, e.key)]);
              if (r != null && mounted) {
                setState(() => dnsMode = r);
                Api.prefSet('dnsmode', r);
                // اختيار صريح من المستخدم: الترحيل التلقائي مش بيلغيه
                Api.prefSet('dnsmode_explicit', '1');
                toast(context, 'هيتطبق في الاتصال الجاي');
              }
            },
          ),
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.settings, color: kAccent),
            title: const Text('حجم الباكيت (MTU)'),
            subtitle: const Text('حجم الباكيت الواحد: 1400 مناسب للموبايل، ولو النت بيقطع جرّب 1300 أو 1200.'),
            additionalInfo: Text('$mtu'),
            trailing: const CupertinoListTileChevron(),
            onTap: () async {
              final r = await sheet<int>(c, 'حجم الباكيت (MTU)', [for (final e in kMtuOptions.entries) MapEntry(e.value, e.key)]);
              if (r != null && mounted) { setState(() => mtu = r); Api.prefSet('mtu', '$r'); toast(context, 'هيتطبق في الاتصال الجاي'); }
            },
          ),
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.shield_lefthalf_fill, color: kAccent),
            title: const Text('حماية DNS'),
            subtitle: const Text('السيرفر اللي النفق بيحل بيه أسماء المواقع (SSH وV2Ray)'),
            additionalInfo: Text(kDnsOptions[dns] ?? dns),
            trailing: const CupertinoListTileChevron(),
            onTap: () async {
              final r = await sheet<String>(c, 'اختر سيرفر DNS', [for (final e in kDnsOptions.entries) MapEntry(e.value, e.key)]);
              if (r != null && mounted) { setState(() => dns = r); Api.prefSet('dns', r); toast(context, 'هيتطبق في الاتصال الجاي'); }
            },
          ),
        ]),
        CupertinoListSection.insetGrouped(header: const Text('عن التطبيق'), children: [
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.info, color: kAccent),
            title: const Text('الإصدار'),
            additionalInfo: Text(kBuild > 0 ? '1.0.$kBuild' : 'تجريبي'),
          ),
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.share, color: kAccent),
            title: const Text('شارك التطبيق'),
            subtitle: const Text('انسخ رابط التحميل وابعته لأي حد'),
            trailing: const CupertinoListTileChevron(),
            onTap: () async {
              final link = 'https://shadow.spcfy.eu/get';
              await Clipboard.setData(ClipboardData(text: link));
              if (mounted) toast(context, 'اتنسخ الرابط: $link');
            },
          ),
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.trash, color: kAccent),
            title: const Text('مسح الذاكرة المؤقتة'),
            subtitle: const Text('بيمسح الملفات والإشعارات المحفوظة (محتاج نت بعدها لتحميلهم)'),
            trailing: const CupertinoListTileChevron(),
            onTap: () async { await Api.clearCache(); if (mounted) toast(context, 'اتمسحت الذاكرة المؤقتة'); },
          ),
        ]),
      ]);
}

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
        const PrefsExtras(),
        CupertinoListSection.insetGrouped(children: [
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.heart_fill, color: kRed),
            title: const Text('حقوق المطوّر'), additionalInfo: const Text('ahmedmobark'),
            trailing: const CupertinoListTileChevron(),
            onTap: () => Navigator.of(c).push(CupertinoPageRoute(builder: (_) => const CreditsPage())),
          ),
        ]),
        CupertinoListSection.insetGrouped(header: const Text('الاتصال'), children: [
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.link, color: kAccent),
            title: const Text('السيرفرات المحفوظة'),
            subtitle: const Text('بدّل السيرفر، أو جدّد الحساب بسطر واحد أو بلينك ssh://'),
            trailing: const CupertinoListTileChevron(),
            onTap: () => Navigator.of(c).push(CupertinoPageRoute(builder: (_) => const ServersPage())),
          ),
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

