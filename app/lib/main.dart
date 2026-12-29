import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:file_selector/file_selector.dart';
import 'package:image/image.dart' as imgt;
import 'package:flutter/cupertino.dart' hide Text;
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'api.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'l10n.dart';
import 'linkparse.dart';
import 'servers.dart';
import 'logbook.dart';
import 'site.dart';
import 'pulled.dart';
import 'chat.dart';
import 'ai_review.dart';
import 'repair.dart';
import 'sshs8.dart';
import 'wg.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:file_selector/file_selector.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:share_plus/share_plus.dart';

const kAccent = Color(0xFF0A84FF);
const kGreen = Color(0xFF30D158);
const kRed = Color(0xFFFF453A);
// حالة ثالثة غير «متصل» وغير «غير متصل»: النفق شغال بس مش قادرين نثبت إن الترافيك
// بيعدّي (وضع تطبيقات مختارة أو Xray). ليها لونها وكلامها عشان تبان من نظرة.
const kAmber = Color(0xFFFF9F0A);

/// رقم البناء (بيتحدد من الـ CI بـ --dart-define=BUILD=N). بيستخدم لفحص وجود نسخة أحدث.
const int kBuild = int.fromEnvironment('BUILD', defaultValue: 0);

/// الرقم اللي بيتعرض للمستخدم. الـ CI بيبعت 239+N عشان يفضل متسلسل مع 239 القديمة،
/// بينما kBuild بيفضل 100000+N عشان يطابق versionCode ومقارنة التحديث مع السيرفر.
const int kDisplayBuild = int.fromEnvironment('DISPLAY_BUILD', defaultValue: 0);
const int kShownBuild = kDisplayBuild > 0 ? kDisplayBuild : kBuild;

final GlobalKey<NavigatorState> rootNav = GlobalKey<NavigatorState>();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Api.load();
  await Settings.load();
  await Logbook.load();
  // لو السيرفر رفض التوكن فعلاً (محظور / منتهي) نرجّع لشاشة الدخول. مفيش نت = مش سبب للخروج.
  Api.onAuthFail = () {
    if (Api.token == null) return;
    Api.token = null; Api.user = null; Api.save();
    rootNav.currentState?.pushAndRemoveUntil(CupertinoPageRoute(builder: (_) => const LoginPage()), (_) => false);
  };
  // أي استثناء وقت بناء شاشة كان بيعرض مستطيل رمادي فاضي في النسخة الريليز،
  // ومحدش يعرف إيه اللي حصل. دلوقتي بيقول للمستخدم حاجة مفهومة، وبيتسجل في
  // سجل الأخطاء عشان يبعته للإدارة ويتصلح.
  ErrorWidget.builder = (d) {
    // d.context بيقول اسم الويدجت اللي بيتعمل له بناء (زي building ConnectPage).
    // من غيره السجل كان يقول «type 'int' is not a subtype…» من غير ما نعرف الشاشة،
    // وده اللي خلّى ٢١٠ خطأ في سجله مش معروفين.
    try {
      Logbook.add('error', 'ui', 'خطأ في بناء شاشة [${d.context ?? '?'}]: ${d.exception}');
    } catch (_) {}
    return Container(
      color: const Color(0xFF1C1C1E),
      padding: const EdgeInsets.all(22),
      alignment: Alignment.center,
      child: const Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Text('حصل خطأ في الشاشة دي', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        SizedBox(height: 8),
        Text('الشاشة مش قادرة تترسم. افتح «سجل الأخطاء» وابعت آخر سطر للإدارة عشان يتصلح.',
            textAlign: TextAlign.center, style: TextStyle(fontSize: 13, color: CupertinoColors.systemGrey)),
      ]),
    );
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
  final raw = '$e';
  // «مفيش اتصال» كانت بتتقال على أي فشل شبكة، حتى لو النت شغال والسيرفر هو اللي مش بيرد
  // أو النفق قافل الطلب. بنفرّق بين الحالات عشان المستخدم يعرف يعمل إيه.
  if (e is TimeoutException || raw.contains('TimeoutException') || raw.contains('مهلة')) {
    return 'السيرفر مش بيرد (مهلة). جرّب تاني، ولو بتتكرر جرّب سيرفر تاني أو اقفل الاتصال وافتحه.';
  }
  if (raw.contains('HandshakeException') || raw.contains('TlsException')) {
    return 'الاتصال اتقطع في المصافحة (SSL/SNI). جرّب سيرفر تاني أو الوضع المباشر.';
  }
  if (Api.isNetworkError(e)) return 'مفيش اتصال بالسيرفر دلوقتي. جرّب تاني لما النت يرجع.';
  final m = '$e';
  const map = {
    'chat_closed': 'الدردشة مقفولة حالياً من الإدارة', 'unauthorized': 'انتهت الجلسة، سجّل دخول تاني',
    'banned': 'الحساب ده محظور', 'forbidden': 'مش مسموح لك بالعملية دي', 'empty': 'الحقل فاضي',
    'ai_not_configured': 'المراجعة بالذكاء الاصطناعي مش متظبطة على السيرفر — محتاج مفتاح المزوّد.',
    'ai_timeout': 'المراجعة أخدت وقت طويل — جرّب كود أقصر أو جرّب تاني.',
    'review_slow': 'المراجعة مزنوقة دلوقتي — جرّب تاني بعد شوية.',
    'ai_failed': 'المزوّد رفض المراجعة — جرّب تاني.',
    'bad_name': 'الاسم لازم حرفين على الأقل.', 'bad_avatar': 'الصورة دي مش مقبولة.',
    'weak_password': 'كلمة السر ٦ حروف على الأقل.', 'no_file': 'الملف مش موجود على السيرفر.',
  };
  if (map.containsKey(m)) return map[m]!;
  if (m == '404') return 'الميزة دي مش موجودة على السيرفر اللي التطبيق بيتكلم معاه. جرّب تحدّث التطبيق، ولو لسه، السيرفر محتاج آخر نسخة من الباك-إند.';
  if (m == '413') return 'الحجم كبير على السيرفر.';
  if (RegExp(r'^5\d\d$').hasMatch(m)) return 'السيرفر فيه مشكلة دلوقتي ($m). جرّب بعد شوية.';
  return m;
}

/// بيعزل نص لاتيني (عنوان/يوزر/بورت) جوه سطر عربي — من غيره `192.0.2.1:22` بيتقري معكوس.
String ltr(String s) => '\u202A$s\u202C';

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
  // البوت بيبعت كود دخول 6 أرقام في الشات — من غيره السيرفر مش بيرجّع توكن.
  bool needCode = false, badCode = false;
  String? code, botLink;
  Timer? timer;
  final _codeCtl = TextEditingController();
  // تسجيل دخول بيوزر وباسورد — للناس اللي مش معاها تليجرام
  bool useUser = false, signup = false, inviteNeeded = false;
  final _userCtl = TextEditingController(), _passCtl = TextEditingController(),
      _nameCtl = TextEditingController(), _inviteCtl = TextEditingController();

  @override
  void initState() { super.initState(); WidgetsBinding.instance.addObserver(this); _loadMethods(); }

  // السيرفر بيقولنا هل كود الدعوة مطلوب ولا التسجيل عادي
  Future<void> _loadMethods() async {
    try {
      final m = await Api.get('/auth/methods');
      if (m is Map && mounted) setState(() => inviteNeeded = m['invite'] == true);
    } catch (_) {}
  }

  @override
  void dispose() { WidgetsBinding.instance.removeObserver(this); timer?.cancel(); _codeCtl.dispose(); _userCtl.dispose(); _passCtl.dispose(); _nameCtl.dispose(); _inviteCtl.dispose(); super.dispose(); }

  // أول ما المستخدم يرجع من تليجرام للتطبيق نفحص التحقق فوراً
  @override
  void didChangeAppLifecycleState(AppLifecycleState st) { if (st == AppLifecycleState.resumed) _check(); }

  // فترة استطلاع التحقق بالثواني — بتزيد لو السيرفر رد 429 (بدل ما نزن عليه)
  int pollSec = 2;

  void _stop() { timer?.cancel(); code = null; if (mounted) setState(() { busy = false; needCode = false; badCode = false; }); }

  Future<void> _check({bool submit = false}) async {
    if (code == null || done || checking) return;
    checking = true;
    try {
      final typed = _codeCtl.text.trim();
      final r = await Api.get('/auth/status/$code${typed.isEmpty ? '' : '?confirm=$typed'}');
      if (r is Map && r['verified'] == true && !done) {
        done = true; pollSec = 2; timer?.cancel();
        Api.token = r['token'];
        Api.user = Map<String, dynamic>.from(r['user'] as Map);
        await Api.save();
        await Logbook.add('info', 'login', 'تم تسجيل الدخول بالتليجرام', push: false);
        if (mounted) Navigator.pushReplacement(context, CupertinoPageRoute(builder: (_) => const HomePage()));
      } else if (r is Map && r['needCode'] == true) {
        // لسه محتاج كود الدخول اللي وصله في شات البوت
        if (mounted) setState(() { needCode = true; if (submit) badCode = r['bad'] == true; });
        if (submit && r['bad'] == true) {
          await Logbook.add('warn', 'login', 'كود دخول غلط من المستخدم', push: false);
          if (mounted) toast(context, 'الكود غلط. بص على آخر رسالة من البوت واكتب الستة أرقام زي ما هي.');
        }
      }
    } catch (e) {
      if (done) { checking = false; return; }
      final m = '$e';
      if (m.contains('too_many') || m.contains('429')) {
        // السيرفر بيحد الطلبات: نضاعف الفترة (٢ ← ٤ ← ٨ ← ١٥ ثانية) بدل ما نفضل نضرب
        pollSec = pollSec >= 15 ? 15 : pollSec * 2;
        timer?.cancel();
        timer = Timer.periodic(Duration(seconds: pollSec), (_) => _check());
      }
      else if (m.contains('banned')) { _stop(); if (mounted) toast(context, 'حسابك محظور'); }
      else if (m.contains('expired')) { _stop(); if (mounted) toast(context, 'انتهت المهلة، جرب تاني'); }
    }
    checking = false;
  }

  Future<void> _openBot() async {
    final l = botLink;
    if (l == null || l.isEmpty) return;
    try { await launchUrl(Uri.parse(l), mode: LaunchMode.externalApplication); } catch (_) {}
  }

  Future<void> telegram() async {
    setState(() { busy = true; needCode = false; badCode = false; });
    try {
      await Api.resolve(force: true);
      final s = await Api.post('/auth/start');
      code = s['code'];
      botLink = s['botLink'];
      await Logbook.add('info', 'login', 'بدأ تسجيل دخول جديد', push: false);
      // فتح تليجرام مش شرط: لو مفيش تليجرام على الجهاز، الكود لسه بيتعمل على السيرفر
      // وبيفضل مستني — بنكمّل المتابعة بدل ما نلغي المحاولة.
      final link = '${s['botLink'] ?? ''}';
      if (link.isNotEmpty) {
        try {
          await launchUrl(Uri.parse(link), mode: LaunchMode.externalApplication);
        } catch (e) {
          await Logbook.add('warn', 'login', 'مقدرتش أفتح تليجرام: $e', push: false);
          if (mounted) toast(context, 'مفيش تليجرام على الجهاز؟ اضغط «افتح البوت» تحت، الكود بيظهر في الشات.');
        }
      }
      timer?.cancel();
      pollSec = 2;
      timer = Timer.periodic(Duration(seconds: pollSec), (_) => _check());
    } catch (e) {
      setState(() => busy = false);
      await Logbook.add('error', 'login', 'فشل بدء تسجيل الدخول: $e');
      toast(context, Api.isNetworkError(e)
          ? 'محتاج نت أول مرة بس عشان التحقق بتليجرام. افتح النت وجرّب تاني، وبعدها التطبيق بيفتح من غير نت.'
          : 'مقدرتش أتصل بالسيرفر: $e');
    }
  }

  Future<void> _loginOk(dynamic r, String note) async {
    Api.token = r['token'];
    Api.user = Map<String, dynamic>.from(r['user'] as Map);
    await Api.save();
    await Logbook.add('info', 'login', note, push: false);
    if (mounted) Navigator.pushReplacement(context, CupertinoPageRoute(builder: (_) => const HomePage()));
  }

  Future<void> userAuth() async {
    final user = _userCtl.text.trim();
    final pass = _passCtl.text;
    if (user.length < 3) { toast(context, 'اليوزر 3 حروف على الأقل'); return; }
    if (pass.length < 6) { toast(context, 'الباسورد 6 حروف على الأقل'); return; }
    setState(() => busy = true);
    try {
      await Api.resolve(force: true);
      final r = await Api.post(signup ? '/auth/register' : '/auth/login', {
        'username': user,
        'password': pass,
        if (signup) 'name': _nameCtl.text.trim(),
        if (signup && _inviteCtl.text.trim().isNotEmpty) 'code': _inviteCtl.text.trim(),
      });
      await _loginOk(r, signup ? 'تم إنشاء حساب جديد' : 'تم تسجيل الدخول باليوزر');
    } catch (e) {
      if (mounted) setState(() => busy = false);
      final m = '$e';
      await Logbook.add('error', 'login', 'فشل الدخول باليوزر: $m');
      if (!mounted) return;
      if (m.contains('username_taken')) toast(context, 'اليوزر ده محجوز — جرّب واحد تاني');
      else if (m.contains('bad_login')) toast(context, 'اليوزر أو الباسورد غلط');
      else if (m.contains('bad_username')) toast(context, 'اليوزر 3 لـ 24 حرف، حروف إنجليزي وأرقام و _ . - بس');
      else if (m.contains('weak_password')) toast(context, 'الباسورد 6 حروف على الأقل');
      else if (m.contains('bad_invite')) toast(context, 'كود الدعوة غلط');
      else if (m.contains('signup_closed')) toast(context, 'التسجيل مقفول دلوقتي — كلم الأدمن يعملك حساب');
      else if (m.contains('banned')) toast(context, 'حسابك محظور');
      else toast(context, Api.isNetworkError(e) ? 'مفيش اتصال بالسيرفر دلوقتي. جرّب لما النت يرجع.' : 'مقدرتش أدخل: $m');
    }
  }

  Widget _field(TextEditingController ctl, String hint, {bool pass = false, TextInputType? kb, ValueChanged<String>? onSub}) =>
      CupertinoTextField(
        controller: ctl,
        placeholder: hint,
        obscureText: pass,
        keyboardType: kb,
        autocorrect: false,
        textCapitalization: TextCapitalization.none,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: kField, borderRadius: BorderRadius.circular(12)),
        onSubmitted: onSub,
      );

  Widget _userForm(BuildContext c) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (signup) ...[
          _field(_nameCtl, 'الاسم (اختياري)'),
          const SizedBox(height: 10),
        ],
        _field(_userCtl, 'اليوزر'),
        const SizedBox(height: 10),
        _field(_passCtl, 'الباسورد', pass: true, onSub: (_) { if (!busy) userAuth(); }),
        if (signup && inviteNeeded) ...[
          const SizedBox(height: 10),
          _field(_inviteCtl, 'كود الدعوة'),
        ],
        const SizedBox(height: 16),
        CupertinoButton.filled(
            padding: const EdgeInsets.symmetric(vertical: 14),
            onPressed: busy ? null : userAuth,
            child: busy
                ? const CupertinoActivityIndicator()
                : Text(signup ? 'إنشاء حساب' : 'تسجيل الدخول', style: const TextStyle(fontWeight: FontWeight.w600))),
        CupertinoButton(
            padding: const EdgeInsets.only(top: 2),
            onPressed: busy ? null : () => setState(() => signup = !signup),
            child: Text(signup ? 'عندي حساب بالفعل' : 'معنديش حساب — أعمل واحد', style: const TextStyle(fontSize: 13))),
        if (!signup)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text('نسيت الباسورد؟ كلم الأدمن يغيّره لك.',
                textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
          ),
      ]);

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
              const SizedBox(height: 60),
              CupertinoSlidingSegmentedControl<int>(
                groupValue: useUser ? 1 : 0,
                thumbColor: kAccent.withOpacity(.85),
                backgroundColor: kCard,
                children: const {
                  0: Padding(padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8), child: Text('تليجرام')),
                  1: Padding(padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8), child: Text('يوزر')),
                },
                onValueChanged: (v) { if (busy) return; setState(() { useUser = v == 1; needCode = false; badCode = false; }); },
              ),
              const SizedBox(height: 18),
              if (useUser) _userForm(c),
              if (!useUser) CupertinoButton.filled(
                  onPressed: busy ? null : telegram,
                  child: busy
                      ? const Row(mainAxisAlignment: MainAxisAlignment.center, children: [CupertinoActivityIndicator(), SizedBox(width: 10), Text('في انتظار التحقق من تليجرام...')])
                      : const Row(mainAxisAlignment: MainAxisAlignment.center, children: [Icon(CupertinoIcons.paperplane_fill, size: 18), SizedBox(width: 8), Text('تسجيل دخول بالتليجرام')])),
              // خانة كود الدخول: البوت بيبعت ٦ أرقام و`_check` بيقراها من `_codeCtl`،
              // بس الخانة نفسها ما كانتش موجودة في الشاشة — فالمستخدم يستنى سبينر للأبد
              // ومفيش مكان يكتب فيه الكود.
              if (!useUser && needCode) ...[
                const SizedBox(height: 6),
                CupertinoTextField(
                  controller: _codeCtl,
                  placeholder: 'الكود اللي وصلك من البوت',
                  keyboardType: TextInputType.number,
                  textAlign: TextAlign.center,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                  onSubmitted: (_) => _check(submit: true),
                ),
                if (badCode) const Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: Text('الكود مش صح — بص على آخر رسالة من البوت واكتب الستة أرقام زي ما هي.',
                      textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: kRed)),
                ),
                CupertinoButton.filled(
                  onPressed: () => _check(submit: true),
                  child: const Text('تأكيد الكود'),
                ),
              ],
              if (busy && !useUser) CupertinoButton(onPressed: _stop, child: const Text('إلغاء')),
              if (busy && !useUser && (botLink ?? '').isNotEmpty)
                CupertinoButton(onPressed: _openBot, child: const Text('افتح البوت')),
              if (!useUser && !busy) const Padding(
                padding: EdgeInsets.only(top: 14),
                child: Column(children: [
                  Text('هيفتح تليجرام على شات البوت. هيبعتلك سؤال حساب صغير زي «كام 3 + 5 ؟»، دوس على الإجابة الصح وارجع للتطبيق وهيدخل لوحده.',
                      textAlign: TextAlign.center, style: TextStyle(fontSize: 13, color: CupertinoColors.systemGrey)),
                  SizedBox(height: 6),
                  Text('مش عندك تليجرام؟ بدّل التاب اللي فوق لـ «يوزر» واعمل حساب بيوزر وباسورد، من غير رقم.',
                      textAlign: TextAlign.center, style: TextStyle(fontSize: 13, color: CupertinoColors.systemGrey)),
                ]),
              ),
              const SizedBox(height: 40),
              const SizedBox(height: 26),
              const Center(child: Text('© ahmedmobark • ShadowExploit', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey))),
            ]),
          )),
        ]),
      );
}

// ---------- سجل الأخطاء ----------
// كل محاولة اتصال وكل فشل بيتسجل هنا على الجهاز (آخر 300 سطر)، وبتقدر تبعته للسيرفر بزرار.
class LogsPage extends StatefulWidget {
  const LogsPage({super.key});
  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  List<LogItem> items = const [];
  bool loading = true, sending = false;

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _load() async {
    await Logbook.load();
    if (mounted) setState(() { items = Logbook.items; loading = false; });
  }

  Color _c(String l) => l == 'error' ? kRed : (l == 'warn' ? CupertinoColors.systemOrange : CupertinoColors.systemGrey);

  Future<void> _clear() async {
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => CupertinoAlertDialog(
      title: const Text('مسح السجل'),
      content: const Text('هيتشال كل السجل من الجهاز. متأكد؟'),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
        CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('امسح')),
      ],
    ));
    if (ok != true) return;
    await Logbook.clear();
    await _load();
  }

  Future<void> _send() async {
    setState(() => sending = true);
    try {
      await Api.post('/logs', {
        'level': 'info', 'event': 'logbook',
        'msg': Logbook.dump(),
        'at': DateTime.now().millisecondsSinceEpoch,
      });
      if (mounted) toast(context, 'اتبعت للسيرفر ✅');
    } catch (e) {
      if (mounted) toast(context, Api.isNetworkError(e) ? 'مفيش نت دلوقتي، جرّب لما النت يرجع.' : errText(e));
    }
    if (mounted) setState(() => sending = false);
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: const Text('سجل الأخطاء'),
          trailing: CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.trash), onPressed: items.isEmpty ? null : _clear),
        ),
        child: SafeArea(child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Row(children: [
              Expanded(child: CupertinoButton(
                padding: const EdgeInsets.symmetric(vertical: 8),
                color: kField, borderRadius: BorderRadius.circular(10),
                onPressed: items.isEmpty ? null : () {
                  Clipboard.setData(ClipboardData(text: Logbook.dump()));
                  toast(context, 'اتنسخ السجل كله');
                },
                child: const Row(mainAxisAlignment: MainAxisAlignment.center, children: [Icon(CupertinoIcons.doc_on_clipboard, size: 17), SizedBox(width: 6), Text('نسخ', style: TextStyle(fontSize: 13))]),
              )),
              const SizedBox(width: 10),
              Expanded(child: CupertinoButton(
                padding: const EdgeInsets.symmetric(vertical: 8),
                color: kAccent, borderRadius: BorderRadius.circular(10),
                onPressed: (items.isEmpty || sending) ? null : _send,
                child: sending
                    ? const CupertinoActivityIndicator(radius: 8)
                    : const Row(mainAxisAlignment: MainAxisAlignment.center, children: [Icon(CupertinoIcons.paperplane, size: 17), SizedBox(width: 6), Text('إرسال للسيرفر', style: TextStyle(fontSize: 13))]),
              )),
            ]),
          ),
          Expanded(
            child: loading
                ? const Center(child: CupertinoActivityIndicator())
                : items.isEmpty
                    ? const Center(child: Text('مفيش أخطاء مسجلة — تمام 👌', style: TextStyle(color: CupertinoColors.systemGrey)))
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(12, 6, 12, 24),
                        itemCount: items.length,
                        itemBuilder: (_, i) {
                          final it = items[i];
                          return Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(10), border: Border(left: BorderSide(color: _c(it.level), width: 3))),
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Row(children: [
                                Text(it.time, style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                                const SizedBox(width: 8),
                                Expanded(child: Text(it.event, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: _c(it.level)))),
                              ]),
                              const SizedBox(height: 4),
                              Text(it.msg, style: const TextStyle(fontSize: 13)),
                            ]),
                          );
                        },
                      ),
          ),
        ])),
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

/// نسخة مبسّطة (لصاحبك): من غير بايثون، من غير سحب سيرفرات من الموقع، ومن غير تبديل تلقائي.
/// بتتفعّل وقت البناء: --dart-define=LITE_BUILD=true
const bool kLite = bool.fromEnvironment('LITE_BUILD');

// ---------- Home (Tab bar) ----------
class HomePage extends StatelessWidget {
  const HomePage({super.key});
  @override
  Widget build(BuildContext c) {
    // تاب بايثون للأدمن بس. قبل كده كان بيظهر لأي حد، فأي مستخدم عادي كان يقدر
    // يفتح محرر بايثون ويشغّل كود على تليفونه — وده اللي اتقفل من ناحية السيرفر
    // (كل راوتس السكريبتات بقت adminOnly) ولازم يتقفل من ناحية الواجهة كمان.
    // والقايمة اللي تحت بتتبني بنفس الشروط بالظبط، عشان ترتيب التابات ما يختلش.
    // تاب بايثون لكل المستخدمين: السكريبت بيشتغل على تليفونه هو (بايثون مدمج
    // جوه التطبيق)، مش على السيرفر — وده اللي كان بيفتح ثغرة لما راوتس السيرفر
    // كانت مفتوحة. دلوقتي راوتس التشغيل على السيرفر لسه أدمن بس، والكود نفسه
    // مش بيتعرض لغير الأدمن في الواجهة.
    final showPy = !kLite;
    final showAdmin = Api.isAdmin;
    final items = <BottomNavigationBarItem>[
      BottomNavigationBarItem(icon: Icon(CupertinoIcons.power), label: tr('اتصال')),
      if (showPy) BottomNavigationBarItem(icon: const PythonLogo(size: 24), label: tr('بايثون')),
      BottomNavigationBarItem(icon: Icon(CupertinoIcons.chat_bubble_2_fill), label: tr('الدردشة')),
      if (showAdmin) BottomNavigationBarItem(icon: Icon(CupertinoIcons.gear_alt_fill), label: tr('الأدمن')),
    ];
    final pages = <Widget>[
      const ConnectPage(),
      if (showPy) const ScriptsPage(),
      ChatPage(onProfile: () => Navigator.of(c).push(CupertinoPageRoute(builder: (_) => const ProfilePage()))),
      if (showAdmin) const AdminPage(),
    ];
    return CupertinoTabScaffold(
      tabBar: CupertinoTabBar(items: items),
      tabBuilder: (ctx, i) => CupertinoTabView(builder: (_) => pages[i]),
    );
  }
}

// ---------- Connect ----------
class ConnectPage extends StatefulWidget {
  const ConnectPage({super.key});
  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  static const ch = MethodChannel('shadow/vpn');
  // الإصلاح الذاتي: الصفحة بتندّه، والفحص نفسه في Diagnose على الجهاز
  late final RepairHost repairHost = _RepairHostImpl(this);
  List configs = [];
  Map? cfg;
  String ann = '', syncText = '';
  List notices = [];
  int unread = 0;
  bool connected = false, busy = false, fromCache = false, reconnect = true, autoSwitch = true, share = false;
  // رسم بياني حي للسرعة (آخر ~80 ثانية)
  final List<double> histDown = <double>[];
  final List<double> histUp = <double>[];
  String hotIp = '';
  int newBuild = 0;
  bool upFail = false;   // فحص النسخة فشل (مش معناها إنك على آخر نسخة)
  // وضع WireGuard: ملفات محلية على الجهاز، والاتصال بمكتبة WireGuard الرسمية مش SSH
  List<WgProfile> wg = [];
  WgProfile? wgSel;
  bool wgMode = false;
  // رقم المحاولة الحالية: أي نتيجة (نجاح/فشل) من محاولة اتلغت بتتجاهل تماماً
  int connGen = 0;
  String stage = '', diag = '';
  // شريط الشبكة: كل حاجة فيه من ConnectivityManager + طلب حقيقي، مفيش تخمين
  int netLevel = 0;          // 0 بيفحص • 1 مشكلة • 2 سليم
  String netTitle = 'بيفحص الشبكة...';
  String netHint = '';
  String netIp = '';
  String netAt = '';
  Timer? netCheck;
  Timer? tick, auto, syncTimer, stageTimer;
  final sw = Stopwatch();
  Timer? netTimer;
  int? ms; // null = بيفحص، -1 = مفيش إشارة
  int up = 0, down = 0, lastUp = 0, lastDown = 0, totalBytes = 0, samples = 0;
  double spUp = 0, spDown = 0;
  // نتيجة قياس السرعة الحقيقي (ميجابت/ثانية) بعد الاتصال. null = لسه ما اتقاسش.
  double? speedMbps;
  bool speedTesting = false;
  // عدّاد النفق بيرجّع أرقام؟ لو لأ الشاشة تقول "بدون بيانات" بدل ٠ بايت/ثانية
  bool statsOk = true;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) { totalBytes = p.getInt('usage_total') ?? 0; });
    Api.prefGet('reconnect').then((v) { if (mounted) setState(() => reconnect = v != '0'); });
    Api.prefGet('autoswitch').then((v) { if (mounted) setState(() => autoSwitch = v != '0'); });
    Api.prefGet('share').then((v) { if (mounted) setState(() => share = v == '1'); });
    ch.invokeMethod('hotspotIp').then((v) { if (mounted && v is String) setState(() => hotIp = v); }).catchError((_) => null);
    load().then((_) => _autoConnect());
    _sync();
    _checkUpdate();   // فحص النسخة مع فتح التطبيق، مش مربوط بتحميل الملفات
    // بيفحص كل نص ساعة، بس مش بيحدّث فعلياً غير لو عدّت 6 ساعات من آخر تحديث
    auto = Timer.periodic(const Duration(minutes: 30), (_) { if (!busy) load(silent: true); });
    syncTimer = Timer.periodic(const Duration(seconds: 5), (_) => _sync());
    _checkNet();
    _loadWg();
    // كل ٣٠ ثانية: كان كل ١٠ ثواني، وكل فحص بيعمل طلبين حقيقيين على الشبكة —
    // على شبكة ضعيفة ده كان بيزاحم النفق نفسه
    netCheck = Timer.periodic(const Duration(seconds: 30), (_) => _checkNet());
  }

  @override
  void dispose() { tick?.cancel(); auto?.cancel(); syncTimer?.cancel(); netTimer?.cancel(); stageTimer?.cancel(); netCheck?.cancel(); super.dispose(); }

  // اتصال تلقائي عند فتح التطبيق (من الإعدادات) بآخر ملف استخدمته
  Future<void> _autoConnect() async {
    // نفق كان شغال من قبل ما التطبيق يتقفل: بنتبنّاه بدل ما الواجهة تفضل فاكرة إنه مقفول
    // (كانت بتعمل اتصال جديد والخدمة بترفض لأن فيه واحد شغال، فيفضل لازم يقتله بإيده).
    try {
      final r = await ch.invokeMethod('status');
      if (r is Map && r['running'] == true) {
        if (mounted && !connected) { await _log('info', 'النفق كان شغال قبل القفل — اتبنّيته بدل اتصال جديد'); _set(true); }
        return;
      }
    } catch (_) {}
    if ((await Api.prefGet('auto')) != '1') return;
    await Future.delayed(const Duration(milliseconds: 800));
    if (mounted && !connected && !busy && cfg != null) toggle();
  }

  List _normal(List l) => l;

  /// وضع payload على بورت 80: دلوقتي مفيش سيرفر مجاني بيمرّره (وCloudflare مش بتمرّره
  /// مهما نجرّب). التطبيق بيقوله للمستخدم في سطر، بس أول ما يفتح لازم ما يبدأش بالوضع
  /// اللي مش شغال — كان بيختار أول كونفج في القايمة، وأول خمسة عندنا payload على 80.
  bool _payload80(Map c) {
    final link = '${c['link'] ?? ''}';
    final port = int.tryParse('${c['port'] ?? ''}') ?? 0;
    return link.contains('mode=payload') || port == 80;
  }

  Map? _defaultCfg() {
    if (configs.isEmpty) return null;
    for (final c in configs) {
      if (c is Map && !_payload80(c)) return c;
    }
    return configs.first is Map ? configs.first as Map : null;
  }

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

  // فيه نسخة أحدث من التطبيق على السيرفر؟ (بيظهر بانر في صفحة الاتصال)
  /// آخر ٧ الصبح عدّت: النهاردة لو إحنا بعدها، وإمبارح لو إحنا قبلها.
  /// أي فحص اتسجّل بعد الوقت ده معناه «فحصت النهاردة» فمش بنكرر.
  DateTime _dailyCheckAnchor() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day, 7);
    return now.isBefore(today) ? today.subtract(const Duration(days: 1)) : today;
  }

  // فحص واحد في المرة: initState بينده، وload() بينده كمان مع أول تحميل،
  // فالاتنين كانوا بيقفزوا في نفس اللحظة وبيتبعتوا طلبين لنفس الحاجة.
  bool _upChecking = false;

  Future<void> _checkUpdate({bool loud = false}) async {
    if (kBuild <= 0) return;
    if (_upChecking) return;
    _upChecking = true;
    try {
      await _checkUpdateInner(loud: loud);
    } finally {
      _upChecking = false;
    }
  }

  Future<void> _checkUpdateInner({bool loud = false}) async {
    // الفحص مرة واحدة كل يوم الساعة ٧ الصبح بالتوقيت المحلي (طلب المستخدم).
    // لو التطبيق كان مقفول الساعة ٧، بيفحص أول ما يفتح بعدها — مرة واحدة في اليوم.
    // قبل كده كان كل ٢٤ ساعة من آخر فحص، والوقت كان بيتسجّل **قبل** الطلب، فأي فشل
    // شبكة كان بيقفل الفحص يوم كامل. ده اللي خلّى بناء ٢٣٩ ينزل ومحدش يعرف بيه.
    if (!loud) {
      final at = int.tryParse(await Api.prefGet('update_at') ?? '') ?? 0;
      if (at >= _dailyCheckAnchor().millisecondsSinceEpoch) {
        // فحص النهارده خلص: بنعرض اللي اتلقاه قبل كده بدل ما ننساه
        final kept = int.tryParse(await Api.prefGet('update_build') ?? '') ?? 0;
        if (mounted && kept > kBuild && kept != newBuild) setState(() => newBuild = kept);
        return;
      }
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        // كاش-باستنغ: بعد ما ننشر نسخة، الرد المخزّن على السيرفر أو على الطريق كان
        // بيرجّع رقم قديم، فالتطبيق يقول «إنت على آخر نسخة» وهو مش كده (حصل مع ١٣٣).
        final r = await Api.get('/app-version?t=${DateTime.now().millisecondsSinceEpoch}',
            timeout: const Duration(seconds: 20),
            extra: {'Cache-Control': 'no-cache', 'Pragma': 'no-cache'});
        final b = r is Map && r['build'] is int ? r['build'] as int : 0;
        if (!mounted) return;
        if (b <= 0 || b < kBuild) {
          // رد قديم/ناقص مش معناه «إنت على آخر نسخة»: بنقول للمستخدم إننا مش متأكدين
          setState(() { upFail = true; newBuild = 0; });
          Logbook.add('warn', 'update', 'رد إصدار مش موثوق: build=$b ونسختي $kBuild');
          if (loud && mounted) toast(context, 'السيرفر لسه بيرجّع رقم إصدار قديم ($b) — جرّب تاني بعد شوية.');
          return;
        }
        final was = newBuild;
        setState(() { upFail = false; newBuild = b > kBuild ? b : 0; });
        // الرقم بيتحفظ: الفحص اليومي بيخرج فوراً لبقية اليوم بعد أول فحص ناجح، فبعد أي
        // إعادة تشغيل كان التطبيق ينسى إن فيه نسخة جديدة ويعرض «آخر نسخة» وهو مش كده.
        try { await Api.prefSet('update_build', '${b > kBuild ? b : 0}'); } catch (_) {}
        // وقت آخر فحص ناجح بس — مش قبل الطلب
        try { await Api.prefSet('update_at', '${DateTime.now().millisecondsSinceEpoch}'); } catch (_) {}
        // إشعار نظام عادي لما تنزل نسخة جديدة، مرة واحدة لكل رقم بناء
        if (newBuild > 0 && newBuild != was) {
          final seen = await Api.prefGet('update_notified') ?? '';
          if (seen != '$newBuild') {
            var told = false;
            try {
              await ch.invokeMethod('notify', {'title': 'نسخة جديدة من Shadow', 'body': 'الإصدار ${newBuild} جاهز — اضغط للتحميل'});
              told = true;
            } catch (_) {}
            // لو الإشعار ما اتقالش (صلاحية مش ممنوحة مثلاً) مش بنعلّمه كأنه اتقال:
            // البانر جوه التطبيق بيفضل ظاهر، والفحص الجاي بيحاول يبلّغ تاني.
            if (told) await Api.prefSet('update_notified', '$newBuild');
          }
        }
        return;
      } catch (e) {
        if (attempt == 0) { await Future.delayed(const Duration(seconds: 2)); continue; }
        // فشل الفحص مش "إنت على آخر نسخة": بنقولها للمستخدم وبنسجّلها
        if (mounted) setState(() => upFail = true);
        Logbook.add('warn', 'update', 'فشل التحقق من آخر نسخة: $e');
        if (loud && mounted) toast(context, 'مش قادر أتأكد من آخر نسخة دلوقتي.');
      }
    }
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
        // لو مفيش اختيار سابق (أول فتح أو الحساب ده جديد): نبدأ بسيرفر شغال مش
        // بأول واحد في القايمة. الأول كان بيختار configs.first، وأول خمسة payload على 80 —
        // يعني مستخدم جديد يدوس Connect وياخد «مفيش سيرفرات payload دلوقتي» كأول تجربة.
        cfg = configs.cast<Map?>().firstWhere((x) => x!['id'] == prev, orElse: _defaultCfg);
      });
      _calcUnread();
    }
    if (!force && cc is List && !(await Api.syncDue())) return;
    try {
      const to = Duration(seconds: 10);
      Future<List> fetch(Duration t) => Future.wait([
        Api.get('/configs', timeout: t),
        Api.get('/announcement', timeout: t).catchError((_) => <String, dynamic>{}),
        Api.get('/notices', timeout: t).catchError((_) => []),
      ]);
      // ملفات مش بتتحمّل أحياناً: محاولة تانية بعد ما نعيد اختيار أسرع عنوان للسيرفر
      List r;
      try {
        r = await fetch(to);
      } catch (_) {
        try { await Api.resolve(force: true); } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 700));
        r = await fetch(const Duration(seconds: 20));
      }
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
    // ملاحظة: مفيش خروج هنا لما busy تكون true. قبل كده كان الخروج ده بيسيب الشاشة
    // على "جاري الاتصال" للأبد لو محاولة الاتصال علّقت.
    try {
      final r = await ch.invokeMethod('status');
      final running = r is Map && r['running'] == true;
      // سبب آخر قطع بيتحط جوّه التشخيص نفسه، فالمستخدم يشوفه على الشاشة
      // من غير ما يفتح السجل — ده اللي بيقول لنا النفق مات ولا التطبيق هو اللي قفل.
      final dropWhy = (r is Map && r['lastDrop'] != null) ? '${r['lastDrop']}' : '';
      final tOk = (r is Map) ? r['tunOk'] : null;
      final tTxt = (r is Map && r['tunProbe'] != null) ? '${r['tunProbe']}' : '';
      if (mounted && (tOk != tunOk || tTxt != tunProbe)) setState(() { tunOk = tOk is bool ? tOk : null; tunProbe = tTxt; });
      final base = (r is Map && running) ? '${r['diag'] ?? ''}' : '';
      final d = base + (dropWhy.isEmpty ? '' : '\nآخر قطع: $dropWhy');
      if (mounted && d != diag) setState(() => diag = d);
      if (running != connected && mounted) {
        final err = (r is Map && r['error'] != null) ? '${r['error']}' : null;
        final wasConnected = connected;
        setState(() => _set(running));
        if (wasConnected && !running) {
          // سبب الانقطاع بيتكتب في السجل (وبيتدفع للسيرفر) عشان نعرف مين قطع الاتصال
          // وقت القطع الخدمة بتكون وقفت وdiag بيتفضى، فبناخد آخر تشخيص محفوظ
          // (lastDiag) — من غيره سطر الانقطاع كان بيطلع من غير العدّادات خالص.
          final live = (r is Map && r['diag'] != null) ? '${r['diag']}' : '';
          final kept = (r is Map && r['lastDiag'] != null) ? '${r['lastDiag']}' : '';
          final d = live.isNotEmpty ? live : kept;
          final drop = (r is Map && r['lastDrop'] != null) ? '${r['lastDrop']}' : '';
          Logbook.add('error', 'vpn', 'انقطع الاتصال${err == null ? '' : ': $err'}${drop.isEmpty ? '' : '\n$drop'}${d.isEmpty ? '' : '\n$d'}');
          if (err != null) toast(context, 'انقطع الاتصال: $err');
          _recordDrop();
          // «لازم أبقى متصل»: بنعيد المحاولة لوحدنا بدل ما نستنى المستخدم يلاحظ
          _autoReconnect();
        }
        _checkNet();
      }
    } catch (_) {}
  }

  /// بنسجّل القطعة: السيرفر ومدة الجلسة. آخر ٣٠ قطعة بس.
  Future<void> _recordDrop() async {
    try {
      final secs = _connectedAt == 0 ? 0 : (DateTime.now().millisecondsSinceEpoch - _connectedAt) ~/ 1000;
      if (secs < 5) return;
      final raw = await Api.cacheGet(_kDrops);
      final list = raw is List ? List<Map>.from(raw.whereType<Map>()) : <Map>[];
      list.add({'id': '${cfg?['id'] ?? ''}', 'name': '${cfg?['name'] ?? cfg?['address'] ?? ''}', 'secs': secs, 'at': DateTime.now().millisecondsSinceEpoch});
      while (list.length > 30) { list.removeAt(0); }
      await Api.cacheSet(_kDrops, list);
      await _log('warn', 'قطعة بعد $secs ثانية على ${cfg?['name'] ?? ''}');
    } catch (_) {}
  }

  /// عدد القطعيات المسجّلة لكل سيرفر — بيستخدم في ترتيب بدائل التبديل التلقائي.
  Future<Map<String, int>> _dropCounts() async {
    try {
      final raw = await Api.cacheGet(_kDrops);
      final m = <String, int>{};
      if (raw is List) {
        for (final x in raw.whereType<Map>()) {
          final k = '${x['id'] ?? ''}';
          if (k.isNotEmpty) m[k] = (m[k] ?? 0) + 1;
        }
      }
      return m;
    } catch (_) { return {}; }
  }

  // ---------- إعادة الاتصال التلقائي ----------
  // المفتاح في الإعدادات كان موجود من زمان بس مفيش حاجة بتستخدمه: القطع كان
  // بيسيب الشاشة على «مش متصل» لحد ما المستخدم يدوس تاني.
  int _reconnectTries = 0;
  // وقت الاتصال بيتحدّث كل ثانية — لكن مش بإعادة رسم الشاشة كلها.
  // قبل كده كان setState كل ثانية على شاشة الاتصال كاملة، وده أوضح تهنيج
  // على الأجهزة الضعيفة لأن المستخدم واقف يتفرج على العدّاد نفسه.
  final ValueNotifier<int> _secs = ValueNotifier<int>(0);
  // آخر القطعيات: (السيرفر، مدة الجلسة، الوقت). بعد يوم استخدام عادي بتبيّن
  // أي سيرفرات بتقطع فعلاً، بدل التخمين.
  int _connectedAt = 0;
  static const _kDrops = 'drop_hist';
  // المستخدم فصل بإيده؟ لو كده مفيش إعادة اتصال تلقائية — الإرادة أهم من العدّاد.
  bool _userDisconnected = false;
  int _reconnectWindow = 0;

  // آخر بداية محاولة اتصال — بيفرق بين «محاولة شغالة» و«busy معلّقة»
  int _lastAttemptAt = 0;

  Future<void> _autoReconnect() async {
    if (!reconnect || !mounted || _userDisconnected) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _reconnectWindow > 10 * 60 * 1000) { _reconnectWindow = now; _reconnectTries = 0; }
    if (_reconnectTries >= 5) {
      toast(context, 'قطع كذا مرة في وقت قصير — وقفت المحاولة. جرّب سيرفر تاني.');
      return;
    }
    _reconnectTries++;
    toast(context, 'انقطع — بعيد المحاولة لوحدي ($_reconnectTries)');
    await Future<void>.delayed(const Duration(seconds: 2));
    if (!mounted || connected) return;
    // شبكة أمان: busy اللي فاضلة من محاولة ماتت من غير ما تقفل مش تمنع الإصلاح.
    // المحاولة الحقيقية مهلة الاتصال فيها 200 ثانية، فأي حاجة أقدم من ٤ دقايق ميتة.
    if (busy && DateTime.now().millisecondsSinceEpoch - _lastAttemptAt < 4 * 60 * 1000) return;
    if (busy) { Logbook.add('warn', 'vpn', 'busy كانت معلّقة — بفكّها وبعيد المحاولة'); setState(() { busy = false; stage = ''; }); }
    final gen = ++connGen;
    setState(() { busy = true; stage = 'إعادة الاتصال...'; });
    Logbook.add('info', 'vpn', 'إعادة اتصال تلقائي (محاولة $_reconnectTries)');
    // try/finally: قبل كده لو المحاولة رمت استثناء، busy كانت تفضل true للأبد
    // وكل إعادة اتصال بعد كده كانت بترجع من غير ما تعمل حاجة — النفق بيفضل ميت والشاشة ساكتة.
    try {
      await _connectWithFailover(gen);
    } catch (e) {
      Logbook.add('error', 'vpn', 'إعادة الاتصال التلقائي وقعت: $e');
    } finally {
      if (mounted && gen == connGen) setState(() { busy = false; stage = ''; });
    }
    // محاولة فاشلة كانت بتنتهي عند كده: مفيش حاجة بعدها، و`_sync` بيبعت إعادة الاتصال
    // مرة واحدة عند لحظة القطع بس. يعني تبديل واي فاي/داتا بياخد ثواني كان بيسيبه
    // مفصول لحد ما يدوس بإيده. بنعيد بعد ٢٠ ثانية طول ما لسه مش متصل.
    if (mounted && !connected && !_userDisconnected && _reconnectTries < 5) {
      Future.delayed(const Duration(seconds: 20), () {
        if (mounted && !connected && !_userDisconnected && !busy) _autoReconnect();
      });
    }
  }

  // ---------- WireGuard ----------
  /// بيقرا ملفات WireGuard المحفوظة على الجهاز، وآخر ملف اتختار.
  Future<void> _loadWg() async {
    // الجاهز الأول وبعدها ملفات المستخدم
    final l = await WgStore.all();
    final selId = await Api.prefGet('wg_sel');
    final modePref = await Api.prefGet('wg_mode');
    if (!mounted) return;
    setState(() {
      wg = l;
      wgSel = l.isEmpty ? null : l.firstWhere((x) => x.id == selId, orElse: () => l.first);
      // WireGuard للأدمن بس: مستخدم عادي مش بيشوفه ولا بيتصل بيه حتى لو
      // الوضع كان محفوظ من حساب أدمن على نفس الجهاز.
      wgMode = wgSel != null && modePref == '1' && Api.isAdmin;
    });
  }

  /// فتح صفحة ملفات WireGuard، وبعدها الملف اللي يختاره بيبقى هو الوضع الشغال.
  Future<void> _openWg() async {
    final p = await Navigator.push<WgProfile>(context, CupertinoPageRoute(builder: (_) => const WgPage()));
    await _loadWg();
    if (p == null || !mounted) return;
    await Api.prefSet('wg_sel', p.id);
    await Api.prefSet('wg_mode', '1');
    setState(() { wgSel = p; wgMode = true; });
    toast(context, 'اتختار ${p.name} — اضغط Connect');
  }

  /// اتصال/فصل وضع WireGuard.
  /// النفق هنا مش SSH: المكتبة الرسمية (wireguard-go) هي اللي بتفتحه،
  /// والعدادات والـ ping بييجوا من نفس المكتبة عن طريق القناة الأصلية.
  Future<void> _wgToggle() async {
    final gen = ++connGen;
    if (connected) {
      setState(() { busy = true; stage = 'بفصل WireGuard...'; });
      try { await ch.invokeMethod('disconnect'); } catch (_) {}
      _set(false);
      await _log('info', 'تم قطع اتصال WireGuard يدوياً');
      if (mounted && gen == connGen) setState(() { busy = false; stage = ''; });
      return;
    }
    final p = wgSel;
    if (p == null) { toast(context, 'مفيش ملف WireGuard. ضيف ملف .conf من صفحة WireGuard الأول.'); return; }
    if (!p.ok) { toast(context, p.problem); return; }
    setState(() { busy = true; stage = 'WireGuard: بشتغل...'; });
    stageTimer?.cancel();
    stageTimer = Timer.periodic(const Duration(milliseconds: 600), (_) async {
      try {
        final r = await ch.invokeMethod('wgStatus');
        final st = (r is Map ? '${r['stage'] ?? ''}' : '');
        if (st.isNotEmpty && st != stage && mounted && busy) setState(() => stage = st);
      } catch (_) {}
    });
    try {
      await ch.invokeMethod('wgConnect', {'conf': p.conf, 'name': p.name})
          .timeout(const Duration(seconds: 90));
      if (gen != connGen) return;
      await _log('info', 'اتصل WireGuard: ${p.name} (${p.endpoint})');
      await _onConnected();
    } on TimeoutException {
      if (gen != connGen) return;
      try { await ch.invokeMethod('disconnect'); } catch (_) {}
      if (mounted) toast(context, 'WireGuard علّق أكتر من ٩٠ ثانية، قفلته.');
    } on PlatformException catch (e) {
      if (gen != connGen) return;
      final m = e.message ?? 'خطأ غير معروف';
      await _log('error', 'فشل WireGuard (${p.name}): $m');
      if (mounted) toast(context, m);
    } catch (e) {
      if (gen != connGen) return;
      final m = errText(e);
      await _log('error', 'فشل WireGuard (${p.name}): $m');
      if (mounted) toast(context, m);
    }
    stageTimer?.cancel();
    if (mounted && gen == connGen) setState(() { busy = false; stage = ''; });
  }

  // ---------- التبديل التلقائي ----------
  /// نفس لينك الكونفج بس من غير بروكسي (اتصال مباشر بالسيرفر) — الوضع بيتحوّل لـ ssl/direct.
  String _withoutProxy(String link) {
    final u = Uri.tryParse(link);
    if (u == null) return link;
    // لو اللينك مش محدد وضع: حسب البورت مش SSL دايماً (22 = مباشر)
    final pnum = u.hasPort ? u.port : int.tryParse('${u.queryParameters['port'] ?? ''}') ?? 0;
    const tlsPorts = {443, 8443, 2053, 2083, 2087, 2096};
    final mode = '${u.queryParameters['mode'] ?? (tlsPorts.contains(pnum) ? 'ssl' : 'direct')}';
    final q = <String, String>{'mode': mode.contains('ssl') ? 'ssl' : 'direct'};
    final sni = u.queryParameters['sni'] ?? '';
    if (sni.isNotEmpty) q['sni'] = sni;
    final base = link.split('?').first.split('#').first;
    final frag = link.contains('#') ? '#${link.split('#').last}' : '';
    return '$base?${Uri(queryParameters: q).query}$frag';
  }

  Future<void> _log(String level, String msg) => Logbook.add(level, 'connect', msg);

  /// فتح الموقع جوه التطبيق وسحب حساب منه، وبعدها اتصال مباشر بيه.
  Future<void> _pullFromSite({String url = 'https://sshs8.com/ssh-dropbear/', String label = 'من الموقع'}) async {
    if (busy) { toast(context, 'في محاولة اتصال شغالة. استنى تخلص أو الغيها الأول.'); return; }
    // نفس الشاشة اللي كانت شغالة قبل كده بالحرف: متصفح الموقع وزر «سحب الحساب».
    // SSHMax بقى بيمشي من هنا كمان، بدل ما يعمل طلبات مخفية في الخلفية:
    // المستخدم بيفتح الموقع ويتعامل معاه زي أي زيارة، والتطبيق بيقرا الحساب من الصفحة.
    final acc = await Navigator.push<SiteAccount>(context, CupertinoPageRoute(builder: (_) => SitePage(startUrl: url)));
    if (acc == null || !mounted) return;
    await _log('info', 'حساب من $label: ${acc.host} / ${acc.user}');
    // بنحفظ الحساب على الجهاز: «امسح القديم وحط الجديد مكانه» مش ممكن يشتغل
    // على حساب مش محفوظ. الاستبدال بنفس الهوست، فمفيش نسخ مكررة.
    try {
      await PulledStore.put(PulledStore.fromSite(acc, site: label));
      if (mounted) toast(context, 'الحساب اتحفظ في «حساباتي المسحوبة»');
    } catch (_) {}
    // حساب طلب على 80: بنحفظه وبنقوله السبب بدل ما ندخل اتصال هيموت عند «إرسال الطلب».
    // الاتصال مش بيبدأ لوحده هنا — القرار له هو بعد ما يشوف السبب.
    if (acc.payloadOn80 && mounted) {
      await showCupertinoDialog<void>(
        context: context,
        builder: (d) => CupertinoAlertDialog(
          title: const Text('الحساب ده مش هينفع'),
          content: Text('${acc.host}:${acc.port}\n\n${SiteAccount.cfNote}'),
          actions: [CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d), child: const Text('تمام'))],
        ),
      );
      await _log('error', 'حساب طلب على 80 من $label (${acc.host}) — مش هيعدي Cloudflare');
      return;
    }
    final gen = ++connGen;
    setState(() { busy = true; stage = 'الاتصال بالسيرفر من $label...'; });
    final err = await _tryConnect({'name': label, 'link': acc.link}, acc.link, label, gen);
    if (!mounted || gen != connGen) return;
    if (err == null || err == '__SIM__') {
      await _onConnected();
    } else if (err != '__CANCELLED__') {
      toast(context, err);
    }
    if (mounted && gen == connGen) setState(() { busy = false; stage = ''; });
  }

  /// محاولة اتصال واحدة. null = نجحت، '__SIM__' = وضع محاكاة، غير كده نص الخطأ.
  Future<String?> _tryConnect(Map c, String link, String label, int gen) async {
    _lastAttemptAt = DateTime.now().millisecondsSinceEpoch;
    _activeLink = link;
    if (mounted) setState(() => stage = label);
    final name = '${c['name'] ?? c['address']}';
    final args = <String, dynamic>{
      'link': link,
      'dns': await Api.prefGet('dns'),
      'reconnect': reconnect,
      'compress': (await Api.prefGet('compress')) != '0',
      'tdns': (await Api.prefGet('tdns')) != '0',
    };
    bool busyMsg(String m) => m.contains('محاولة اتصال شغالة') || m.contains('BUSY');
    try {
      await ch.invokeMethod('connect', args).timeout(const Duration(seconds: 200));
      if (gen != connGen) return '__CANCELLED__';
      await _log('info', 'تم الاتصال ($label) — $name');
      // الخدمة بتحكيلنا لو لقيت نفق قديم شغال وقفلته قبل المحاولة دي — بنسجّلها في السجل
      try {
        final st = await ch.invokeMethod('status');
        final d = st is Map ? '${st['lastDrop'] ?? ''}' : '';
        if (d.contains('نفق قديم')) await _log('info', d);
      } catch (_) {}
      return null;
    } on MissingPluginException {
      return '__SIM__';
    } on TimeoutException {
      if (gen != connGen) return '__CANCELLED__';
      try { await ch.invokeMethod('disconnect'); } catch (_) {}
      return 'المحاولة علّقت أكتر من ٣ دقايق، قفلتها وبجرّب غيرها.';
    } on PlatformException catch (e) {
      if (gen != connGen) return '__CANCELLED__';
      var m = e.message ?? 'خطأ غير معروف';
      // "في محاولة اتصال شغالة" مش فشل اتصال: المحاولة اللي قبلها لسه بتقفل عند الخدمة.
      // قبل كده كنا بنسجّلها فشل أحمر وبنحسبها محاولة جديدة، والخدمة كانت بترفضها
      // (ده اللي كان بيطلع في السجل: فشل — 300 اتصالات: في محاولة شغالة بالفعل).
      if (busyMsg(m)) {
        for (var i = 0; i < 6; i++) {
          await Future.delayed(const Duration(milliseconds: 800));
          if (gen != connGen) return '__CANCELLED__';
          try {
            await ch.invokeMethod('connect', args).timeout(const Duration(seconds: 200));
            if (gen != connGen) return '__CANCELLED__';
            await _log('info', 'تم الاتصال ($label) — $name');
            return null;
          } on PlatformException catch (e2) {
            m = e2.message ?? m;
            if (!busyMsg(m)) break;
          } on TimeoutException {
            if (gen != connGen) return '__CANCELLED__';
            try { await ch.invokeMethod('disconnect'); } catch (_) {}
            return 'المحاولة علّقت أكتر من ٣ دقايق، قفلتها وبجرّب غيرها.';
          }
        }
        if (gen != connGen) return '__CANCELLED__';
        await _log('warn', 'المحاولة اللي قبلها لسه بتقفل — $label ($name)');
        return 'في محاولة اتصال شغالة بالفعل. استنى تخلص أو الغيها الأول.';
      }
      await _log('error', 'فشل ($label) — $name: $m');
      lastErrLine = _whyLines(m);
      return m;
    } catch (e) {
      if (gen != connGen) return '__CANCELLED__';
      final m = errText(e);
      await _log('error', 'فشل ($label) — $name: $m');
      lastErrLine = _whyLines(m);
      return m;
    }
  }

  // قياس سرعة حقيقي بعد الاتصال: تنزيل ٢٥٦ كيلو من نقطة سريعة عبر النفق نفسه.
  // قبل كده «قوة الإشارة» كانت زمن فتح اتصال TCP جوه النفق (٣ رحلات فوق TCP تاني)،
  // فكانت بتطلع عالية على طول والشاشة تقول «ضعيفة» والنت شغال سريع — ده اللي اشتكى منه.
  Future<void> _speedTest() async {
    if (speedTesting || !connected) return;
    speedTesting = true;
    if (mounted) setState(() {});
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      // ميجا بدل ٢٥٦ كيلو: على نفق TCP فوق TCP، أول ١٠٠-٢٠٠ كيلو بتضيع في بداية الاتصال
      // (slow start) فالمقاس كان بيطلع أقل من الحقيقة بكتير واللافتة تقول «ضعيفة» على نت سريع.
      // وكمان بنحسب السرعة على الجزء اللي بعد أول ٢٥٦ كيلو، يعني على الحالة المستقرة.
      final req = await client.getUrl(Uri.parse('https://speed.cloudflare.com/__down?bytes=1048576'));
      req.headers.set('Cache-Control', 'no-cache');
      final sw2 = Stopwatch()..start();
      final res = await req.close().timeout(const Duration(seconds: 30));
      const warm = 262144;   // اللي بنرميه من الحساب
      var n = 0;
      var warmMs = 0;
      await for (final chunk in res) {
        n += chunk.length;
        if (warmMs == 0 && n >= warm) warmMs = sw2.elapsedMilliseconds;
      }
      sw2.stop();
      final t = sw2.elapsedMilliseconds;
      final steadyBytes = n - warm;
      final steadyMs = t - warmMs;
      if (res.statusCode == 200 && steadyBytes > 64 * 1024 && steadyMs > 200) {
        final mbps = (steadyBytes * 8) / (steadyMs * 1000.0);
        if (mounted) setState(() => speedMbps = mbps);
      } else if (res.statusCode == 200 && n > 64 * 1024 && t > 0) {
        // الملف خلص قبل ما نوصل للحالة المستقرة (نت سريع جداً): نحسب الكل
        final mbps = (n * 8) / (t * 1000.0);
        if (mounted) setState(() => speedMbps = mbps);
      }
    } catch (_) {
      // فشل القياس مش معناه إن النت واقع — بنسيب الشاشة على قياس الإشارة
    } finally {
      client.close(force: true);
      speedTesting = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _onConnected() async {
    _connectedAt = DateTime.now().millisecondsSinceEpoch;
    lastErrLine = '';
    _reconnectTries = 0;
    _userDisconnected = false;
    _set(true);
    Future.delayed(const Duration(seconds: 4), () { if (mounted && connected) _speedTest(); });
    Api.cacheSet('last_cfg', cfg?['id']);
    Future.delayed(const Duration(seconds: 3), () { if (mounted && connected) load(silent: true); });
  }

  /// وضع payload على بورت 80: مفيش مزوّد مجاني بيمرّره دلوقتي، واللي راكب Cloudflare
  /// مش هيمرّره مهما جرّبنا. بنقوله في سطر واحد وبنمنع حلقة إعادة المحاولة.
  /// الشرط بيتفحص من الشبكة كل مرة — فلو اتضاف سيرفر بيرد على 80 فعلاً، الرسالة تختفي
  /// لوحدها من غير أي كود يتغيّر. والوضع نفسه بيفضل في الواجهة.
  Future<String> _payload80Blocked(Map c) async {
    final link = '${c['link'] ?? ''}';
    final port = int.tryParse('${c['port'] ?? ''}') ?? 0;
    if (!link.contains('mode=payload') && port != 80) return '';
    final host = '${c['host'] ?? c['address'] ?? ''}'.trim();
    if (host.isEmpty) return '';
    try {
      final ips = await InternetAddress.lookup(host).timeout(const Duration(seconds: 4));
      for (final a in ips) {
        if (a.type == InternetAddressType.IPv4 && isCloudflareIp(a.address)) {
          return 'مفيش سيرفرات payload على بورت 80 دلوقتي — استخدم SSL/TLS على 443.';
        }
      }
      // مش Cloudflare: نشوف البورت 80 بيرد أصلاً ولا لأ
      try {
        final sk = await Socket.connect(host, 80, timeout: const Duration(seconds: 5));
        sk.destroy();
        return '';   // بيرد على 80 — سيبه يجرّب عادي
      } catch (_) {
        return 'مفيش سيرفرات payload على بورت 80 دلوقتي — استخدم SSL/TLS على 443.';
      }
    } catch (_) {
      return '';   // معرفناش نحل الاسم: نسيب المسار العادي يقول السبب الحقيقي
    }
  }

  /// اتصال بتبديل تلقائي: الملف المختار → نفسه من غير بروكسي → باقي الملفات (وكل واحد كمان من غير بروكسي).
  Future<void> _connectWithFailover(int gen) async {
    // وضع payload على 80: مفيش حاجة تتبعت لها طلبات أصلاً
    final pay = await _payload80Blocked(cfg!);
    if (pay.isNotEmpty) {
      if (mounted && gen == connGen) {
        setState(() { lastErrLine = pay; busy = false; stage = ''; });
        await _log('warn', pay);
        toast(context, pay);
      }
      return;
    }
    final autoSwitch = !kLite && (await Api.prefGet('autoswitch')) != '0';
    final start = cfg!;
    String? err = await _tryConnect(start, '${start['link']}', 'الاتصال الأصلي', gen);
    if (gen != connGen || err == '__CANCELLED__') return;
    if (err == null) { await _onConnected(); return; }
    if (err == '__SIM__') { _set(true); return; }

    // اتشال: إعادة المحاولة «من غير بروكسي» كانت بتعيد كتابة الوضع (payload ← ssl/direct)
    // من غير علم المستخدم، وهو طلب صريح إن البايلود يفضل بايلود.

    if (!autoSwitch) {
      if (mounted) toast(context, err ?? 'فشل الاتصال');
      return;
    }

    // باقي الملفات: الأسرع الأول لو عرفناه، وإلا بالترتيب
    // الأكثر استقراراً الأول: عدد القطعيات المسجّلة لكل سيرفر (الأقل أولاً)
    final drops = await _dropCounts();
    final rest = configs.whereType<Map>().where((x) => '${x['id']}' != '${start['id']}' && '${x['link'] ?? ''}'.isNotEmpty).toList()
      ..sort((a, b) => (drops['${a['id']}'] ?? 0).compareTo(drops['${b['id']}'] ?? 0));
    rest.removeRange(rest.length > 4 ? 4 : rest.length, rest.length);
    for (final o in rest) {
      final name = '${o['name'] ?? o['address']}';
      await _log('warn', 'تبديل تلقائي: تجربة $name');
      err = await _tryConnect(o, '${o['link']}', 'ملف تاني', gen);
      if (gen != connGen || err == '__CANCELLED__') return;
      if (err == null) {
        if (mounted) setState(() => cfg = o);
        if (mounted) toast(context, 'اتوصلنا بـ $name بعد التبديل التلقائي');
        await _onConnected();
        return;
      }
      if ('${o['link']}'.contains('proxy=')) {
        err = await _tryConnect(o, _withoutProxy('${o['link']}'), 'ملف تاني بدون بروكسي', gen);
        if (gen != connGen || err == '__CANCELLED__') return;
        if (err == null) {
          if (mounted) setState(() => cfg = o);
          await _onConnected();
          return;
        }
      }
    }
    if (mounted) toast(context, err ?? 'فشل الاتصال');
  }

// نطاقات Cloudflare الرسمية (IPv4). الهدف مش تشخيص كامل: لو العنوان اللي
// السيرفر بيحل عليه جوه النطاقات دي، يبقى الاتصال رايح لـ Cloudflare نفسها،
// ومش هيعدّي نفق SSH خام على 80 — بترد HTTP ومش بتمرر مصافحة SSH.
static const List<String> _cfRanges = <String>[
  '103.21.244.', '103.22.200.', '103.31.4.', '104.16.', '104.17.', '104.18.',
  '104.19.', '104.20.', '104.21.', '104.22.', '104.23.', '104.24.', '104.25.',
  '104.26.', '104.27.', '108.162.192.', '108.162.193.', '108.162.194', '108.162.195',
  '131.0.72.', '141.101.64.', '141.101.65', '162.158.', '162.159.', '172.64.',
  '172.65.', '172.66.', '172.67.', '173.245.48.', '188.114.96.', '190.93.240.',
  '197.234.240.', '198.41.128.',
];

bool isCloudflareIp(String ip) {
  final s = ip.trim();
  for (final p in _cfRanges) {
    if (s.startsWith(p)) return true;
  }
  return false;
}

/// بيرجّع نص السبب لو الوجهة Cloudflare على بورت HTTP خام، وإلا فاضي.
Future<String> cloudflareBlockReason(Map c) async {
  final host = '${c['host'] ?? c['address'] ?? ''}'.trim();
  final port = int.tryParse('${c['port'] ?? 22}') ?? 22;
  final mode = '${c['mode'] ?? ''}'.toLowerCase();
  if (host.isEmpty) return '';
  // الأنماط اللي بتمرر كـ TLS/WS حقيقي مش المشكلة دي
  if (mode == 'tls' || mode == 'ws' || mode == 'wss' || port == 443) return '';
  if (port != 80) return '';
  try {
    final ips = await InternetAddress.lookup(host).timeout(const Duration(seconds: 4));
    for (final a in ips) {
      if (a.type == InternetAddressType.IPv4 && isCloudflareIp(a.address)) {
        return 'السيرفر ده ($host) راكب على Cloudflare (${a.address}). '
            'Cloudflare بترد HTTP على بورت 80 ومش بتمرر نفق SSH خام — '
            'الطلب بيموت عند مرحلة «إرسال الطلب» مهما جرّبت. '
            'استخدم سيرفر SSL/TLS على 443 أو سيرفر مش على Cloudflare.';
      }
    }
  } catch (_) {}
  return '';
}

  Future<void> toggle() async {
    // وضع WireGuard: الزرار بيفتح/بيقفل نفق WireGuard، ومش محتاج ملف SSH مختار
    if (wgMode && wgSel != null) return _wgToggle();
    if (cfg == null) return toast(context, configs.isEmpty ? 'مفيش ملفات. افتح النت مرة واحدة عشان تتحمّل.' : 'اختار ملف الأول');
    // ضغط تاني وإحنا بنتصل = إلغاء بأمره (مش فشل اتصال)
    if (busy) { await _cancelConnect(); return; }
    // قبل ما نبدأ: لو الوجهة Cloudflare على 80 خام، بنقول السبب على طول.
    if (!connected) {
      final pay = await _payload80Blocked(cfg!);
      if (pay.isNotEmpty) {
        if (mounted) {
          setState(() { busy = false; stage = ''; lastErrLine = pay; });
          await _log('warn', pay);
          toast(context, pay);
        }
        return;
      }
      final why = await cloudflareBlockReason(cfg!);
      if (why.isNotEmpty) {
        if (mounted) {
          setState(() { busy = false; stage = ''; lastErrLine = why; });
          await _log('error', why);
          toast(context, why);
        }
        return;
      }
    }
    final gen = ++connGen;
    setState(() { busy = true; stage = connected ? '' : 'جاري الاتصال...'; if (!connected) lastErrLine = ''; });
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
      if (connected) {
        _userDisconnected = true;
        await ch.invokeMethod('disconnect');
        _set(false);
        await _log('info', 'تم قطع الاتصال يدوياً');
      } else {
        await _connectWithFailover(gen);
      }
    } catch (e) {
      if (mounted && gen == connGen) toast(context, errText(e));
    }
    stageTimer?.cancel();
    if (mounted && gen == connGen) setState(() { busy = false; stage = ''; });
  }

  /// إعادة اتصال من التحذير الأحمر: بنفصل عن النفق الحالي ونعيد المحاولة بنفس مسار
  /// الاتصال. قبل كده كان بينادي `toggle()` وإحنا متصلين، و`toggle` بيدخل فرع الفصل
  /// ويحط `_userDisconnected = true` — يعني التحذير اللي بيقول «دوس أعيد» كان بيفصل
  /// وبيوقف إعادة الاتصال التلقائي كمان، فالتطبيق يقعد ساكت والنفق ميت.
  Future<void> _reconnectNow() async {
    if (busy) return;
    final gen = ++connGen;
    setState(() {
      busy = true;
      stage = 'بفصل الاتصال القديم...';
      tunnelDead = false;
      _deadChecks = 0;
      lastErrLine = '';
    });
    stageTimer?.cancel();
    stageTimer = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      try {
        final r = await ch.invokeMethod('status');
        final st = (r is Map ? '${r['stage'] ?? ''}' : '');
        if (st.isNotEmpty && st != stage && mounted && busy) setState(() => stage = st);
      } catch (_) {}
    });
    try { await ch.invokeMethod('disconnect'); } catch (_) {}
    if (!mounted || gen != connGen) return;
    _set(false);
    await _log('info', 'إعادة اتصال من التحذير الأحمر');
    if (cfg == null) {
      stageTimer?.cancel();
      if (mounted) setState(() { busy = false; stage = ''; });
      return;
    }
    await _connectWithFailover(gen);
    stageTimer?.cancel();
    if (mounted && gen == connGen) setState(() { busy = false; stage = ''; });
  }

  /// إلغاء المحاولة الجارية بأمره: بنقفل الاتصال، بنقول له إنه اتلغى (مش فشل)،
  /// وبنجهّز الواجهة إنها تتجاهل أي نتيجة جاية من المحاولة القديمة.
  Future<void> _cancelConnect() async {
    _userDisconnected = true;
    connGen++;
    stageTimer?.cancel();
    try { await ch.invokeMethod('disconnect'); } catch (_) {}
    if (mounted) {
      _set(false);
      setState(() { busy = false; stage = ''; });
      toast(context, 'اتلغى الاتصال بأمرك.');
    }
    await _log('info', 'اتلغى الاتصال بأمرك');
  }

  void _set(bool v) {
    connected = v; tick?.cancel(); netTimer?.cancel();
    if (v) {
      sw..reset()..start();
      tick = Timer.periodic(const Duration(seconds: 1), (_) { if (mounted) _secs.value = sw.elapsed.inSeconds; });
      ms = null; up = down = lastUp = lastDown = samples = 0; spUp = spDown = 0; statsOk = true;
      speedMbps = null; speedTesting = false;
      histDown.clear(); histUp.clear();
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
        // آخر 40 عيّنة (كل 2 ثانية) = ~80 ثانية من الحركة
        histDown.add(spDown); histUp.add(spUp);
        if (histDown.length > 40) histDown.removeAt(0);
        if (histUp.length > 40) histUp.removeAt(0);
        statsOk = true;
        // setState كل ثانيتين على شاشة كاملة = تهنيج على الأجهزة الضعيفة.
        // بنعيد الرسم بس لما رقم ظاهر يتغيّر فعلاً (السرعة بالعُشر، أو العدّادات).
        final shownDown = (spDown / 1024).round(), shownUp = (spUp / 1024).round();
        final sig = '$shownDown/$shownUp/${ms ?? 0}';
        if (mounted && sig != _lastStatsSig) { _lastStatsSig = sig; setState(() {}); }
      } else if (statsOk && mounted) {
        // العداد رجّع null: النفق مش بيرجّع أرقام — ودي حاجة تانية عن "السرعة صفر"
        setState(() => statsOk = false);
      }
    } catch (_) {
      if (statsOk && mounted) setState(() => statsOk = false);
    }
    samples++;
    if (samples % 3 == 1) _pingOnce();
    // كل ~10 ثواني: طلب صغير من السيرفر عبر النفق نفسه. لو فشل ٣ مرات ورا بعض
    // والنفق لسه بيقول "شغال"، يبقى التطبيق بيكدب علينا ويقول متصل وهو مش بيمرر.
    if (samples % 5 == 0) _liveness();
    if (samples % 5 == 0) _saveTotal();
  }

  int _deadChecks = 0;
  String _lastStatsSig = '';
  bool tunnelDead = false;
  // نتيجة الفحص الحقيقي من جوّه النفق: null = مش معروف، true = بايتات عدّت ورجعت،
  // false = النفق شغال والترافيك مش بيعدّي.
  bool? tunOk;
  String tunProbe = '';
  // سبب آخر فشل اتصال — سطر واحد بسيط للمستخدم العادي (التشخيص الكامل يفضل للأدمن)
  String lastErrLine = '';

  /// كلام الحالة: «متصل» مش بتتقال غير لما الفحص الحقيقي يثبت إن بايتات عدّت.
  /// tunOk == false معناها النفق شغال والترافيك واقف، وnull معناها مش قادرين نثبت.
  String get _stateText {
    if (!connected) return 'غير متصل';
    if (tunOk == false) return 'النفق شغال — الترافيك مش بيعدّي';
    if (tunOk == null) return 'متصل — مش متأكد إن الترافيك بيعدّي';
    return tr('متصل');
  }

  Color get _stateColor {
    if (!connected) return CupertinoColors.systemGrey;
    if (tunOk == false) return kRed;
    if (tunOk == null) return kAmber;
    return kGreen;
  }

  /// أول سطرين من رسالة الفشل: المرحلة اللي وقف عندها، وبعدها السبب نفسه.
  /// `split('\n').first` كان بياخد «وقف عند مرحلة: «...»» بس — عنوان من غير حكاية.
  String _whyLines(String m) => m
      .split('\n')
      .map((x) => x.trim())
      .where((x) => x.isNotEmpty)
      .take(2)
      .join('\n');
  // نوع الوصلة الشغالة: في SSH كل ترافيك التطبيق بيعدّي من النفق، فالفحص بيقيس النفق فعلاً.
  // في Xray التطبيق مستثنى من النفق، فأي طلب من جوّه التطبيق بيقيس الشبكة مش النفق — منعملوش.
  String _activeLink = '';

  // آخر قراءة لعداد النفق وقت الفحص — بنقارن بيها عشان الحكم يبقى على الترافيك الحقيقي
  int _liveBytesAt = 0;
  // أكتر من هدف: هدف واحد محجوب على شبكة معيّنة كان بيخلي نفق شغال يبان ميّت.
  // النجاح من أي واحد منهم معناه إن الترافيك بيعدّي.
  static const _probeHosts = <String>[
    'https://www.gstatic.com/generate_204',
    'https://cp.cloudflare.com/generate_204',
    'https://connectivitycheck.gstatic.com/generate_204',
  ];

  /// فحص حياة: أصغر طلب ممكن للسيرفر من جوه النفق. نجاحه معناه إن الترافيك فعلاً بيعدّي.
  Future<bool> _probeOnce() async {
    for (final u in _probeHosts) {
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 6);
      try {
        final req = await c.getUrl(Uri.parse(u));
        final res = await req.close().timeout(const Duration(seconds: 8));
        await res.drain<void>();
        if (res.statusCode >= 200 && res.statusCode < 400) return true;
      } catch (_) {
        // جرّب الهدف اللي بعده
      } finally {
        c.close(force: true);
      }
    }
    return false;
  }

  Future<void> _liveness() async {
    // في Xray التطبيق نفسه مستثنى من النفق، فقياسه مش بيقول حاجة عن النفق
    if (!connected || !_activeLink.startsWith('ssh://')) { _deadChecks = 0; return; }
    final movedSince = (up + down) - _liveBytesAt;
    _liveBytesAt = up + down;
    if (await _probeOnce()) {
      if (!mounted) return;
      if (_deadChecks != 0 || tunnelDead) setState(() { _deadChecks = 0; tunnelDead = false; });
      return;
    }
    // فشل الفحص مش معناه إن النفق بايظ: الأهداف ممكن تكون محجوبة على الشبكة دي،
    // أو الـ DNS بيرجع متأخر. لو النفق بيحرّك بايتات فعلاً في نفس الفترة، الترافيك
    // بيعدّي — والحكم لازم يقول كده. الشريط الأحمر لما الفحص يفشل ومفيش بايت بيتحرك.
    if (movedSince > 16 * 1024) {
      _deadChecks = 0;
      if (tunnelDead && mounted) setState(() => tunnelDead = false);
      return;
    }
    _deadChecks++;
    if (!mounted) return;
    if (_deadChecks >= 3 && !tunnelDead) {
      setState(() => tunnelDead = true);
      Logbook.add('error', 'vpn', 'النفق شغال بس مفيش ترافيك بيعدّي (٣ فحوصات فاشلة ومفيش بايت اتحرك)');
    }
  }

  Future<void> _pingOnce() async {
    try {
      final r = await ch.invokeMethod('ping');
      if (mounted) setState(() => ms = (r as num).toInt());
    } catch (_) {}
  }

  /// بيقرأ حالة الشبكة الحقيقية: هل فيه شبكة أصلاً، هل النظام شايفها متصلة (validated)،
  /// وهل السيرفر بيرد فعلاً — وبعدين يقول للمستخدم يعمل إيه لو فيه مشكلة.
  Future<void> _checkNet() async {
    // أثناء محاولة اتصال مش بنعمل فحوصات: بتزاحم النفق على نفس الشبكة
    if (busy && !connected) return;
    Map info = {};
    try { final r = await ch.invokeMethod('netInfo'); if (r is Map) info = r; } catch (_) {}
    // الشريط بقى بيقول الحالة بس — مفيش أي قياس سرعة أو زمن استجابة،
    // ومفيش أي طلب شبكة من التطبيق نفسه (كان ده بيزاحم النفق على الشبكة الضعيفة).
    final has = info['hasNetwork'] == true;
    final validated = info['validated'] == true;
    final tr = (info['transports'] is List) ? (info['transports'] as List).where((x) => '$x'.isNotEmpty).join(' + ') : '';
    final ip = '${info['localIp'] ?? ''}';
    var level = 1; var title = ''; var hint = '';
    if (!has) {
      title = 'مفيش شبكة';
      hint = 'شغّل الواي فاي أو الداتا، وبعدين اضغط Connect.';
    } else if (!validated) {
      title = 'الشبكة موجودة بس مش متصلة بالإنترنت${tr.isNotEmpty ? ' • $tr' : ''}';
      hint = 'اقفل وضع الطيران ١٠ ثواني وشغّله تاني، أو بدّل بين الواي فاي والداتا، وبعدين جرّب Connect.';
    } else {
      level = 2;
      title = 'الشبكة متصلة${tr.isNotEmpty ? ' • $tr' : ''}';
      hint = connected ? '' : '';
    }
    final now = DateTime.now();
    final at = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    if (mounted) setState(() { netLevel = level; netTitle = title; netHint = hint; netIp = ip; netAt = at; });
  }

  Widget _netStrip() {
    final col = netLevel == 2 ? kGreen : (netLevel == 1 ? kRed : CupertinoColors.systemGrey);
    final icon = netLevel == 2
        ? CupertinoIcons.checkmark_shield_fill
        : (netLevel == 1 ? CupertinoIcons.exclamationmark_triangle_fill : CupertinoIcons.arrow_2_circlepath);
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 2),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(12), border: Border.all(color: col.withOpacity(.55))),
      child: Row(children: [
        Icon(icon, color: col, size: 20), const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(netTitle, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
          if (netHint.isNotEmpty)
            Padding(padding: const EdgeInsets.only(top: 2), child: Text(netHint, style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey))),
          if (netIp.isNotEmpty || netAt.isNotEmpty)
            Padding(padding: const EdgeInsets.only(top: 2), child: Text(
              '${netIp.isEmpty ? '' : '${connected ? 'IP بعد النفق' : 'IP الجهاز'}: $netIp'}${netAt.isEmpty ? '' : '  •  اتحدّث $netAt'}',
              style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey))),
        ])),
        CupertinoButton(padding: EdgeInsets.zero, minSize: 0, onPressed: _checkNet, child: const Icon(CupertinoIcons.refresh, size: 18, color: kAccent)),
      ]),
    );
  }

  int get _level {
    // السرعة المقاسة هي الحكم الأول؛ زمن الاتصال احتياطي بس
    final sp = speedMbps;
    if (sp != null) {
      if (sp >= 8) return 4;
      if (sp >= 3) return 3;
      if (sp >= 1) return 2;
      return 1;
    }
    final m = ms;
    if (m == null || m < 0) return 0;
    // جوه نفق TCP فوق TCP، زمن فتح الاتصال = ٣ رحلات، فالأرقام أعلى بطبيعتها
    if (m <= 300) return 4;
    if (m <= 600) return 3;
    if (m <= 1000) return 2;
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
    final col = (busy && !connected) ? kRed : (connected ? kGreen : kAccent);
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: const Text('Shadow Tunnel'),
        // البروفايل كان شاشة ميتة: الوصول الوحيد ليها كان من OldChatPage اللي مفيش حاجة
        // بتفتحها، فشجرة البناء كانت بترميها من الـ APK. بقى ليها مدخل من هنا ومن صورة الشات.
        leading: Row(mainAxisSize: MainAxisSize.min, children: [
          CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.gear), onPressed: () => Navigator.of(context).push(CupertinoPageRoute(builder: (_) => PrefsPage(repairHost: repairHost)))),
          CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.person_crop_circle), onPressed: () => Navigator.of(context).push(CupertinoPageRoute(builder: (_) => const ProfilePage()))),
        ]),
        trailing: CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.square_arrow_left),
            onPressed: () { Api.token = null; Api.user = null; Api.save(); Navigator.of(context, rootNavigator: true).pushReplacement(CupertinoPageRoute(builder: (_) => const LoginPage())); }),
      ),
      child: Stack(children: [Positioned.fill(child: bgImage('wallpaper.jpg', dim: .72)), SafeArea(child: CustomScrollView(physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()), slivers: [
        CupertinoSliverRefreshControl(onRefresh: () async { await load(force: true); await _checkNet(); }),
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
            if (!kLite && Api.isAdmin) CupertinoListTile(
              leading: const Icon(CupertinoIcons.compass_fill, color: kAccent),
              title: const Text('سحب سيرفر من الموقع'),
              subtitle: const Text('تفتح الموقع جوه التطبيق وتاخد الحساب بزرار'),
              trailing: const CupertinoListTileChevron(),
              onTap: _pullFromSite,
            ),
            if (!kLite && Api.isAdmin) CupertinoListTile(
              leading: const Icon(CupertinoIcons.bolt_fill, color: kAccent),
              title: const Text('سيرفرات جاهزة (زر واحد) — تجريبي'),
              subtitle: const Text('بصّة على السيرفرات، دوس «إنشاء»، والتطبيق يعمل الحساب ويتوصل بيه'),
              trailing: const CupertinoListTileChevron(),
              onTap: () async {
                final acc = await Navigator.push<SiteAccount>(context, CupertinoPageRoute(builder: (_) => const CarriersPage()));
                if (acc == null || !mounted) return;
                await _log('info', 'حساب من الموقع (زر واحد): ${acc.host} / ${acc.user}');
                final gen = ++connGen;
                setState(() { busy = true; stage = 'الاتصال بالسيرفر من الموقع...'; });
                final err = await _tryConnect({'name': 'من الموقع', 'link': acc.link}, acc.link, 'من الموقع', gen);
                if (!mounted || gen != connGen) return;
                if (err == null || err == '__SIM__') {
                  await _onConnected();
                } else if (err != '__CANCELLED__') {
                  toast(context, err);
                }
                if (mounted && gen == connGen) setState(() { busy = false; stage = ''; });
              },
            ),
            if (!kLite && Api.isAdmin) CupertinoListTile(
              leading: const Icon(CupertinoIcons.tray_full, color: kAccent),
              title: const Text('حساباتي المسحوبة (محفوظة على الجهاز)'),
              subtitle: const Text('اللي سحبته من sshs8 وSSHMax — اتصل، امسح، أو اسحب نسخة جديدة مكان القديمة'),
              onTap: () => Navigator.of(context).push(CupertinoPageRoute(builder: (_) => PulledPage(
                onTest: (a) async {
                  // نفس مسار التشخيص اللي بيستخدمه الإصلاح: بيرجع مرحلة مرحلة،
                  // فالمستخدم يعرف السيرفر هو المشكلة ولا التطبيق.
                  try {
                    final r = await _ConnectPageState.ch
                        .invokeMethod('diagnose', {'link': a.link})
                        .timeout(const Duration(seconds: 120));
                    final m = r is Map ? r : const {};
                    final stages = (m['stages'] is List) ? (m['stages'] as List) : const [];
                    if (stages.isEmpty) return 'مفيش نتيجة من الفحص.';
                    final b = <String>[];
                    for (final st in stages) {
                      if (st is Map) {
                        final ms = st['ms'] is int ? st['ms'] as int : 0;
                        b.add('${st['name']} ${st['ok'] == true ? '✓' : '✗'}${ms > 0 ? ' ${ms}ms' : ''}');
                      }
                    }
                    return b.join('\n');
                  } catch (e) {
                    return 'الاختبار ما كملش: $e';
                  }
                },
                onConnect: (a) async {
                Navigator.of(context).pop();
                final gen = ++connGen;
                // الحساب المسحوب لازم يبقى هو السيرفر المختار: قبل كده كنا بنتصل بيه من
                // غير ما نحطه في `cfg`، فالشاشة تفضل على السيرفر القديم، وإعادة الاتصال
                // التلقائي ترجع للقديم، ولو مفيش سيرفر مختار أصلاً `cfg!` ترمي والاتصال
                // مايبدأش — يعني يسحب سيرفر جديد ويضغط اتصل ويقعد على الميت.
                Api.cacheSet('last_cfg', a.id);
                setState(() { cfg = a.toCfg(); busy = true; stage = 'الاتصال بـ ${a.host}...'; });
                final err = await _tryConnect(a.toCfg(), a.link, 'مسحوب • ${a.site}', gen);
                if (!mounted || gen != connGen) return;
                if (err == null || err == '__SIM__') { await _onConnected(); }
                else if (err != '__CANCELLED__') { toast(context, err); }
                if (mounted && gen == connGen) setState(() { busy = false; stage = ''; });
              }))),
            ),
            CupertinoListTile(
              title: const Text('سيرفرات SSHMax — مزوّد تاني'),
              subtitle: const Text('بيفتح SSHMax جوه التطبيق: اختار قسم STunnel (SSL/TLS على 443) — '
                  'قسم Websocket بيطلع طلب على 80 ومش بيعدي Cloudflare'),
              trailing: const CupertinoListTileChevron(),
              // نفس مسار الموقع التاني بالظبط — مفيش طلبات مخفية ولا توكن كابتشا في الخلفية
              onTap: () => _pullFromSite(url: 'https://sshmax.net/ssh-stunnel', label: 'SSHMax'),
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
            if (!kLite) CupertinoListTile(
              leading: const Icon(CupertinoIcons.arrow_branch, color: kAccent),
              title: const Text('التبديل التلقائي بين السيرفرات'),
              subtitle: const Text('لو السيرفر مش بيوصل، بيجرّب نفسه من غير بروكسي وبعدها باقي الملفات لوحده'),
              trailing: CupertinoSwitch(value: autoSwitch, onChanged: (v) {
                setState(() => autoSwitch = v);
                Api.prefSet('autoswitch', v ? '1' : '0');
              }),
            ),
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.wifi, color: kAccent),
              title: const Text('مشاركة النفق على نقطة الاتصال'),
              subtitle: Text(share
                  ? 'افتح النقطة من هنا، والأجهزة التانية تحط بروكسي SOCKS5 على ${hotIp.isEmpty ? 'IP الموبايل اللي في شاشة النقطة' : hotIp} وبورت 10808'
                  : 'تخلي الأجهزة اللي على النقطة تمشي على النفق — محتاج تقفل وتفتح الاتصال بعد ما تشغّلها'),
              trailing: CupertinoSwitch(value: share, onChanged: (v) async {
                setState(() => share = v);
                await Api.prefSet('share', v ? '1' : '0');
                if (!v) return;
                final ip = await ch.invokeMethod('hotspotIp').catchError((_) => '');
                if (mounted && ip is String && ip.isNotEmpty) setState(() => hotIp = ip);
                await ch.invokeMethod('openHotspot').catchError((_) => false);
                if (mounted) toast(context, 'شغّل النقطة، وبعدها اقفل الاتصال وافتحه تاني');
              }),
            ),
            if (Api.isAdmin) CupertinoListTile(
              leading: const Icon(CupertinoIcons.exclamationmark_bubble, color: kAccent),
              title: const Text('سجل الأخطاء'),
              subtitle: const Text('كل محاولات الاتصال وأسباب الفشل — انسخه أو ابعته للسيرفر'),
              trailing: const CupertinoListTileChevron(),
              onTap: () => Navigator.push(context, CupertinoPageRoute(builder: (_) => const LogsPage())),
            ),
            // WireGuard للأدمن بس لحد ما يثبت على جهاز حقيقي
            if (Api.isAdmin) CupertinoListTile(
              leading: const Icon(CupertinoIcons.shield_lefthalf_fill, color: kWgAccent),
              title: const Text('WireGuard (أقل لاج)'),
              subtitle: Text(wg.isEmpty
                  ? 'ضيف ملف .conf — ده الوضع اللي بيحل اللاج في الألعاب'
                  : (wgMode && wgSel != null ? 'مختار: ${wgSel!.name}' : '${wg.length} بروفايل — اضغط للاختيار')),
              trailing: const CupertinoListTileChevron(),
              onTap: connected ? null : _openWg,
            ),
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.share, color: kAccent),
              title: Text(tr('شارك التطبيق')),
              subtitle: const Text('انسخ رابط التحميل وابعته لأي حد'),
              onTap: () async {
                final link = 'https://shadow-backend-ten.vercel.app/get';
                await Clipboard.setData(ClipboardData(text: link));
                if (mounted) toast(context, 'اتنسخ الرابط: $link');
              },
            ),
          ]),
          CupertinoListSection.insetGrouped(children: [
            CupertinoListTile(
              leading: Icon(wgMode ? CupertinoIcons.shield_lefthalf_fill : (cfg?['protocol'] == 'ssh' ? CupertinoIcons.lock_shield_fill : CupertinoIcons.paperplane_fill),
                  color: wgMode ? kWgAccent : kAccent),
              title: Text(wgMode ? (wgSel?.name ?? 'WireGuard') : '${cfg?['name'] ?? 'اختر'}'),
              subtitle: wgMode
                  ? Text('WireGuard • ${wgSel?.endpoint ?? ''}', maxLines: 1, overflow: TextOverflow.ellipsis)
                  : (cfg == null ? null : Text(_info(cfg!), maxLines: 1, overflow: TextOverflow.ellipsis)),
              trailing: const CupertinoListTileChevron(),
              onTap: connected ? null : () async {
                if (configs.isEmpty && wg.isEmpty) await load(silent: true); // من الكاش فوراً، بيتصل بس لو مفيش حاجة محفوظة
                await _loadWg();
                if (!mounted) return;
                if (configs.isEmpty && wg.isEmpty) {
                  // رسالة مختلفة للأدمن والمستخدم: الأدمن هو اللي بيضيف السيرفرات،
                  // والمستخدم العادي مالوش أي طريق تاني — لازم يعرف إن المشكلة عند الأدمن مش عنده.
                  toast(context, Api.isAdmin
                      ? 'مفيش سيرفرات. ضيف واحد من لوحة الأدمن ← «سيرفرات» ← «+ سيرفر جديد»، أو الصق سطر host:port@user:pass في نفس الخانة.'
                      : 'مفيش سيرفرات متاحة دلوقتي. كلّم الأدمن يضيف سيرفر، وبعدها اضغط «تحديث الملفات».');
                  return;
                }
                // قياس سرعة السيرفرات اتشال بطلب المستخدم: كان بيعمل ping لكل ملف قبل ما
                // القايمة تفتح، فالقايمة كانت تتعلّق ثواني على شبكة ضعيفة (وبعدين تقول "غير متاح").
                // دلوقتي القايمة بتفتح على طول بالترتيب.
                final list = configs.whereType<Map>().toList();
                final entries = <MapEntry<String, Map>>[
                  for (final c in list) MapEntry('${c['name']}', c),
                ];
                if (!mounted) return;
                final r = await sheet<Map>(context, 'اختر الملف', entries);
                if (r == null || !mounted) return;
                if ('${r['protocol']}' == 'wg') {
                  final match = wg.where((x) => x.id == '${r['id']}');
                  if (match.isEmpty) {
                    if (mounted) toast(context, 'الملف ده مش موجود على الجهاز. ضيفه من صفحة WireGuard الأول.');
                    return;
                  }
                  final p = match.first;
                  await Api.prefSet('wg_sel', p.id);
                  await Api.prefSet('wg_mode', '1');
                  if (!mounted) return;
                  setState(() { wgSel = p; wgMode = true; });
                  toast(context, 'اتختار ${p.name} — اضغط Connect');
                } else {
                  await Api.prefSet('wg_mode', '0');
                  if (!mounted) return;
                  setState(() { cfg = r; wgMode = false; });
                }
              },
            ),
          ]),
          const SizedBox(height: 40),
          // وهو متصل: الدايرة الحمراء الكبيرة بتتشال خالص (طلبه)، وبيفضل مؤشر صغير
          // "متصل" وزرار صغير بسيط لقطع الاتصال جنبه.
          if (connected)
            Center(child: Row(mainAxisSize: MainAxisSize.min, children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                    color: _stateColor.withOpacity(.12),
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(color: _stateColor.withOpacity(.45))),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(tunOk == true ? CupertinoIcons.checkmark_shield_fill : CupertinoIcons.exclamationmark_shield_fill,
                      size: 16, color: _stateColor),
                  const SizedBox(width: 6),
                  Text(tunOk == true ? 'متصل' : (tunOk == false ? 'مفيش ترافيك' : 'مش متأكد'),
                      style: TextStyle(fontSize: 13, color: _stateColor, fontWeight: FontWeight.w600)),
                ]),
              ),
              const SizedBox(width: 8),
              CupertinoButton(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                minSize: 0,
                onPressed: busy ? null : toggle,
                child: const Text('قطع الاتصال', style: TextStyle(fontSize: 13, color: CupertinoColors.systemGrey)),
              ),
            ])),
          Center(child: GestureDetector(
            // الدايرة رجعت تبان على طول زي التصميم القديم (طلب المستخدم): أخضر وهو
            // متصل، أكسنت وهو مش متصل، أحمر وهو بيثصل. كانت بتختفي وهو متصل وبيبقى
            // فيه علامة حمرا مكانها، وده اللي شكله غلط عنده.
            onTap: (busy && connected) ? null : toggle,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 350),
              width: 176, height: 176,
              decoration: BoxDecoration(shape: BoxShape.circle,
                  gradient: LinearGradient(colors: [col, col.withOpacity(.65)], begin: Alignment.topLeft, end: Alignment.bottomRight),
                  boxShadow: [BoxShadow(color: col.withOpacity(.5), blurRadius: 36, spreadRadius: 2)]),
              child: Center(child: busy
                  ? (connected
                      ? const CupertinoActivityIndicator(radius: 18, color: CupertinoColors.white)
                      : const Column(mainAxisSize: MainAxisSize.min, children: [
                          Icon(CupertinoIcons.xmark_circle_fill, size: 46, color: CupertinoColors.white),
                          SizedBox(height: 6),
                          Text('إلغاء', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: CupertinoColors.white)),
                        ]))
                  : Column(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(CupertinoIcons.power, size: 54, color: CupertinoColors.white),
                      const SizedBox(height: 6),
                      Text(connected ? 'Disconnect' : 'Connect', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: CupertinoColors.white)),
                    ])),
            ),
          )),
          const SizedBox(height: 22),
          ValueListenableBuilder<int>(
            valueListenable: _secs,
            builder: (_, __, ___) => Center(
              child: Text(
                busy ? (stage.isEmpty ? 'جاري الاتصال...' : stage)
                    : (connected ? '$_stateText  •  ${fmt(sw.elapsed)}' : 'غير متصل'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: busy ? (connected ? kGreen : CupertinoColors.systemGrey) : _stateColor),
              ),
            ),
          ),
          Padding(padding: const EdgeInsets.only(top: 4), child: Center(child: Text(kShownBuild > 0 ? 'بناء $kShownBuild' : 'نسخة تجريبية', style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)))),
          if (connected && diag.isNotEmpty && Api.isAdmin)
            Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 0), child: Center(child: Text(diag, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)))),
          if (fromCache && !connected && !busy)
            const Padding(padding: EdgeInsets.only(top: 6), child: Center(child: Text('وضع أوفلاين • الملفات المحفوظة على الجهاز', style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)))),
          // سبب الفشل بيتعرض لما مش متصل. قبل كده كان جوه `if (connected)` ومعاه شرط
          // `!connected` — الشرطين ما يتحققوش مع بعض أبداً، فالسطر كان كود ميت: المستخدم
          // ما كانش يشوف غير توست بيعدّي، والشاشة ترجع «غير متصل» من غير أي سبب.
          // سبب الحالة الثالثة: بيقول الوضع اللي منعنا نتأكد (تطبيقات مختارة / Xray)
          if (connected && tunOk != true && tunProbe.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(tunProbe, textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: tunOk == false ? kRed : kAmber)),
            ),
          if (lastErrLine.isNotEmpty && !connected && !busy)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Text(lastErrLine, textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12, color: kRed)),
            ),
          if (connected) ...[
            // النفق شغال بس مفيش ترافيك بيعدّي: بنقولها صريحة بدل ما نسيب الشاشة خضرا
            // وهو مش عارف ليه مفيش نت. الضغط بيعيد الاتصال.
            if (tunnelDead)
              GestureDetector(
                onTap: _reconnectNow,
                child: Container(
                  margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: kRed.withOpacity(.14),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: kRed.withOpacity(.6)),
                  ),
                  child: const Row(children: [
                    Icon(CupertinoIcons.exclamationmark_triangle_fill, color: kRed, size: 20),
                    SizedBox(width: 10),
                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('الاتصال مش بيمرر', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: kRed)),
                      Text('النفق شغال بس مفيش داتا بتعدّي. اضغط هنا لإعادة الاتصال.',
                          style: TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                    ])),
                  ]),
                ),
              ),
            const SizedBox(height: 18),
            card(Column(children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                // مؤشر الإشارة رجع زي ما كان: المستخدم قال إنه كان بيفيده يعرف التطبيق
                // واصل بإشارة ولا لأ من غير ما يقرا أرقام — الشريط الملوّن (أحمر/برتقالي/أخضر)
                // هو اللي اتشال بالغلط مع الرقم اللي فوقه.
                _stat('الإشارة', _bars(), ms == null ? '...' : (ms! < 0 ? tr('بدون إشارة') : '$ms ms\n${tr(const ['', 'ضعيفة', 'متوسطة', 'جيدة', 'ممتازة'][_level])}')),
                _stat('تنزيل', const Icon(CupertinoIcons.arrow_down_circle_fill, color: kGreen), statsOk ? '${fmtBytes(down)}\n${fmtBytes(spDown.round())}/s' : 'بدون بيانات'),
                _stat('رفع', const Icon(CupertinoIcons.arrow_up_circle_fill, color: kAccent), statsOk ? '${fmtBytes(up)}\n${fmtBytes(spUp.round())}/s' : 'بدون بيانات'),
              ]),
              const SizedBox(height: 10),
              // رسم بياني حي: التنزيل أخضر والرفع أزرق، آخر ~80 ثانية
              SizedBox(
                height: 46,
                width: double.infinity,
                child: CustomPaint(painter: TrafficGraph(histDown, histUp)),
              ),
              const SizedBox(height: 6),
              if (speedTesting || speedMbps != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Center(
                    child: Text(
                      speedTesting
                          ? 'بجرب السرعة...'
                          : 'السرعة: ${speedMbps!.toStringAsFixed(1)} ميجا/ث — ${tr(const ['', 'ضعيفة', 'متوسطة', 'جيدة', 'ممتازة'][_level])}',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: speedTesting ? CupertinoColors.systemGrey : (_level >= 3 ? kGreen : (_level == 2 ? CupertinoColors.systemOrange : kRed)),
                      ),
                    ),
                  ),
                ),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                Container(width: 8, height: 8, decoration: const BoxDecoration(color: kGreen, shape: BoxShape.circle)),
                const SizedBox(width: 5),
                Text(tr('تنزيل'), style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                const SizedBox(width: 14),
                Container(width: 8, height: 8, decoration: const BoxDecoration(color: kAccent, shape: BoxShape.circle)),
                const SizedBox(width: 5),
                Text(tr('رفع'), style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
              ]),
              const SizedBox(height: 10),
              GestureDetector(
                onTap: () async {
                  final p = await SharedPreferences.getInstance();
                  await p.setInt('usage_total', 0);
                  if (mounted) setState(() => totalBytes = 0);
                },
                child: Text('${tr('الجلسة')}: ${fmtBytes(up + down)}   •   إجمالي من أول تثبيت: ${fmtBytes(totalBytes)} (اضغط للتصفير)',
                    textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
              ),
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
// ملصقات وإيموجي: مفاتيح ثابتة، التطبيق بيرسمها — مفيش صور بتتحمّل ولا حجم بيزيد.
const Map<String, String> kStickers = {
  'wave': '👋', 'heart': '❤️', 'fire': '🔥', 'laugh': '😂',
  'cry': '😢', 'angry': '😠', 'cool': '😎', 'star': '⭐',
};
const List<String> kReacts = ['👍', '❤️', '😂', '😮', '😢', '🔥'];
// صور جاهزة: إيموجي في دايرة ملوّنة. الصورة الحقيقية (تليجرام) بتيجي كرابط https.
const Map<String, String> kAvatars = {
  'a1': '🦊', 'a2': '🐺', 'a3': '🦅', 'a4': '🐉',
  'a5': '⚡', 'a6': '🌙', 'a7': '🛡️', 'a8': '💀',
};
// تلات شارات منفصلة — «المنشئ» مش أدمن، وده فرق مقصود
String badgeLabel(String b) => b == 'creator' ? 'المنشئ' : b == 'admin' ? 'أدمن' : b == 'moderator' ? 'مشرف' : '';
Color badgeColor(String b) => b == 'creator'
    ? const Color(0xFFFFD60A)
    : b == 'admin'
        ? const Color(0xFFFF453A)
        : const Color(0xFF64D2FF);
class OldChatPage extends StatefulWidget {
  const OldChatPage({super.key});
  @override
  State<OldChatPage> createState() => _OldChatPageState();
}

class _OldChatPageState extends State<OldChatPage> with WidgetsBindingObserver {
  List msgs = [];
  final t = TextEditingController();
  Timer? timer, recTimer;
  AudioRecorder? rec;
  final player = AudioPlayer();
  final Map<String, Uint8List> _cache = {};
  bool recording = false, sending = false, chatClosed = false;
  double upProgress = 0;   // نسبة الرفع الحالية (0..1)
  int recSec = 0;
  // الرد على رسالة: بنحفظ الرسالة نفسها عشان نعرض اسمها ونصها فوق خانة الكتابة
  Map? replyPrev;
  bool stickersOpen = false;
  String? playingId;
  PlayerState pstate = PlayerState.stopped;
  Duration pos = Duration.zero, dur = Duration.zero;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    load();
    timer = Timer.periodic(const Duration(seconds: 4), (_) => load());
    t.addListener(() { if (mounted) setState(() {}); });
    player.setReleaseMode(ReleaseMode.stop);
    player.onPlayerStateChanged.listen((s) { if (mounted) setState(() => pstate = s); });
    player.onPositionChanged.listen((d) { if (mounted) setState(() => pos = d); });
    player.onDurationChanged.listen((d) { if (mounted) setState(() => dur = d); });
  }

  /// التطبيق في الخلفية أو الشاشة مقفولة: بنوقف السؤال كل ٤ ثواني.
  /// كان بيفضل يسأل للأبد — داتا على باقة محدودة وبطارية على الفاضي.
  @override
  void didChangeAppLifecycleState(AppLifecycleState st) {
    if (st == AppLifecycleState.resumed) {
      load();
      timer ??= Timer.periodic(const Duration(seconds: 4), (_) => load());
    } else {
      timer?.cancel();
      timer = null;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    timer?.cancel();
    recTimer?.cancel();
    rec?.dispose();
    player.dispose();
    super.dispose();
  }

  bool offlineChat = false;

  // الرسايل بتتحمّل من السيرفر لو فيه اتصال (حتى عبر النفق)، وإلا بتظهر آخر نسخة محفوظة
  bool _loading = false;
  Future<void> load() async {
    if (_loading) return;   // مؤقت الـ٤ ثواني كان بيكدّس طلبات لما الشبكة تبطأ
    _loading = true;
    try { await _loadInner(); } finally { _loading = false; }
  }

  Future<void> _loadInner() async {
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
      // القديم كان نص بس؛ الجديد خريطة فيها الرد والملصق كمان
      final body = m is Map ? Map<String, dynamic>.from(m) : <String, dynamic>{'text': '$m'};
      try { await Api.post('/chat', body); }
      catch (e) {
        // الرسالة تفضل في الطابور لو المشكلة مؤقتة (نت أو السيرفر واقع)، وبنشيلها بس لو الدردشة مقفولة
        if ('$e' != 'chat_closed') left.add(m);
      }
    }
    await Api.cacheSet('chat_outbox', left);
  }

  Future<void> send({String? sticker}) async {
    final m = t.text.trim();
    if (m.isEmpty && sticker == null) return;
    if (sticker == null) t.clear();
    final rep = replyPrev;
    setState(() { replyPrev = null; stickersOpen = false; });
    // الرسالة بتظهر في الشاشة فوراً: قبل كده كانت الشاشة مستنية رد السيرفر،
    // وApi بيعيد المحاولة بعد فشل الشبكة، فالسند ياخد لحد ٣٠ ثانية ويبان معلّق.
    setState(() => msgs = [...msgs, {
      'text': m, 'userId': Api.user?['id'], 'name': Api.user?['name'],
      'at': DateTime.now().millisecondsSinceEpoch, 'pending': true,
      if (sticker != null) 'sticker': sticker,
      if (rep != null) 'reply': {'id': rep['id'], 'name': '${rep['name'] ?? ''}', 'text': '${rep['text'] ?? ''}'},
    }]);
    final payload = <String, dynamic>{
      'text': m,
      if (sticker != null) 'sticker': sticker,
      if (rep != null) 'replyTo': '${rep['id']}',
    };
    try {
      await Api.post('/chat', payload, const Duration(seconds: 8));
      load();
    }
    catch (e) {
      if (Api.isNetworkError(e)) {
        // بنحفظ نفس اللي هيتبعت (نص + رد + ملصق) بدل النص لوحده
        final box = await _outbox(); box.add(payload); await Api.cacheSet('chat_outbox', box);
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
    setState(() { sending = true; upProgress = 0; });
    try {
      await Api.upload(kind, name, mime, bytes,
          caption: kind == 'audio' ? '' : t.text.trim(),
          onProgress: (x) { if (mounted) setState(() => upProgress = x); });
      if (kind != 'audio') t.clear();
      await load();
    }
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

  Future<void> _react(Map m, String emoji) async {
    try { await Api.post('/chat/${m['id']}/react', {'emoji': emoji}); load(); }
    catch (e) { if (mounted) toast(context, errText(e)); }
  }

  /// ضغطة على الرسالة: صف الإيموجي على طول فوق، وتحته رد/نسخ/حذف.
  /// أحمد طلب إن التفاعل يبقى ضغطة واحدة، مش جوّه قائمة اختيار.
  Future<void> _msgMenu(Map m) async {
    final text = '${m['text'] ?? ''}';
    final picked = await showCupertinoModalPopup<String>(
      context: context,
      builder: (ctx) => Container(
        color: kCard,
        padding: const EdgeInsets.fromLTRB(10, 10, 10, 18),
        child: SafeArea(top: false, child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
            for (final e in kReacts)
              GestureDetector(
                onTap: () => Navigator.pop(ctx, 'r:$e'),
                child: Container(
                  width: 44, height: 44,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: kField, shape: BoxShape.circle),
                  child: Text(e, style: const TextStyle(fontSize: 22)),
                ),
              ),
          ]),
          const SizedBox(height: 12),
          Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
            CupertinoButton(padding: EdgeInsets.zero, onPressed: () => Navigator.pop(ctx, 'reply'), child: const Text('رد')),
            if (text.isNotEmpty) CupertinoButton(padding: EdgeInsets.zero, onPressed: () => Navigator.pop(ctx, 'copy'), child: const Text('نسخ')),
            CupertinoButton(padding: EdgeInsets.zero, onPressed: () => Navigator.pop(ctx, 'del'), child: const Text('حذف', style: TextStyle(color: kRed))),
          ]),
        ])),
      ),
    );
    if (picked == null || !mounted) return;
    if (picked.startsWith('r:')) { await _react(m, picked.substring(2)); return; }
    if (picked == 'reply') { setState(() { replyPrev = m; stickersOpen = false; }); return; }
    if (picked == 'copy') { Clipboard.setData(ClipboardData(text: text)); if (mounted) toast(context, 'تم النسخ'); return; }
    if (picked == 'del') {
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
          onTap: () => _msgMenu(m),
          onLongPress: () => _msgMenu(m),
          onDoubleTap: () => _react(m, '❤️'),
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
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Flexible(child: Text('${m['name']}',
                        maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: _nameColor('${m['userId']}')))),
                    if (badgeLabel('${m['badge'] ?? ''}').isNotEmpty) ...[
                      const SizedBox(width: 5),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                        decoration: BoxDecoration(
                          color: badgeColor('${m['badge']}').withOpacity(.18),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: badgeColor('${m['badge']}').withOpacity(.55), width: .8),
                        ),
                        child: Text(badgeLabel('${m['badge']}'),
                            style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: badgeColor('${m['badge']}'))),
                      ),
                    ],
                  ]),
                ),
              // الرد: اسم اللي بيرد عليه ونصه المختصر
              if (m['reply'] != null)
                Container(
                  margin: EdgeInsets.only(bottom: 4, left: isImg ? 8 : 0, right: isImg ? 8 : 0, top: isImg ? 4 : 0),
                  padding: const EdgeInsets.fromLTRB(8, 5, 8, 5),
                  decoration: BoxDecoration(
                    color: mine ? CupertinoColors.white.withOpacity(.16) : kField,
                    borderRadius: BorderRadius.circular(8),
                    border: Border(left: BorderSide(color: mine ? CupertinoColors.white.withOpacity(.7) : kAccent, width: 3)),
                  ),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    Text('${(m['reply'] as Map)['name'] ?? ''}',
                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: mine ? CupertinoColors.white : kAccent)),
                    Text('${(m['reply'] as Map)['text'] ?? ''}'.isEmpty ? 'ملصق' : '${(m['reply'] as Map)['text']}',
                        maxLines: 2, overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: mine ? CupertinoColors.white.withOpacity(.85) : CupertinoColors.systemGrey)),
                  ]),
                ),
              if ('${m['sticker'] ?? ''}'.isNotEmpty)
                Padding(
                  padding: EdgeInsets.only(top: 2, bottom: 2, left: isImg ? 8 : 0, right: isImg ? 8 : 0),
                  child: Text(kStickers['${m['sticker']}'] ?? '⭐', style: const TextStyle(fontSize: 54)),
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
      // تفاعلات الرسالة: كل إيموجي وعدده، وتفاعلي أنا متلوّن
      if (m['react'] is Map && (m['react'] as Map).isNotEmpty)
        Align(
          alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.only(top: 1, bottom: 2, left: 4, right: 4),
            child: Wrap(spacing: 4, children: [
              for (final e in (m['react'] as Map).entries)
                GestureDetector(
                  onTap: () => _react(m, '${e.key}'),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: '${m['mine'] ?? ''}' == '${e.key}' ? kAccent.withOpacity(.28) : kField,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: '${m['mine'] ?? ''}' == '${e.key}' ? kAccent : CupertinoColors.transparent, width: 1),
                    ),
                    child: Text('${e.key} ${e.value}', style: const TextStyle(fontSize: 11)),
                  ),
                ),
            ]),
          ),
        ),
    ]);
  }

  @override
  Widget build(BuildContext c) {
    final hasText = t.text.trim().isNotEmpty;
    final myId = Api.user?['id'];
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: const Text('الدردشة'),
        trailing: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: () => Navigator.of(context).push(CupertinoPageRoute(builder: (_) => const ProfilePage())),
          child: const Icon(CupertinoIcons.person_crop_circle, size: 26),
        ),
      ),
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
          Padding(
            padding: const EdgeInsets.all(6),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              const CupertinoActivityIndicator(), const SizedBox(width: 8),
              Text('جاري الرفع... ${(upProgress * 100).toStringAsFixed(0)}%',
                  style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
            ]),
          ),
        if (chatClosed && Api.user?['role'] != 'admin')
          Container(
            width: double.infinity, padding: const EdgeInsets.all(16), color: kCard,
            child: const Text('🔒 الدردشة مقفولة حالياً من الإدارة', textAlign: TextAlign.center, style: TextStyle(color: CupertinoColors.systemGrey)),
          )
        else
        if (replyPrev != null)
          Container(
            color: kCard,
            padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
            child: Row(children: [
              Container(width: 3, height: 30, decoration: BoxDecoration(color: kAccent, borderRadius: BorderRadius.circular(2))),
              const SizedBox(width: 8),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                Text('بترد على ${replyPrev!['name'] ?? ''}', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: kAccent)),
                Text('${replyPrev!['text'] ?? ''}'.isEmpty ? 'ملصق' : '${replyPrev!['text']}',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
              ])),
              CupertinoButton(padding: EdgeInsets.zero, onPressed: () => setState(() => replyPrev = null), child: const Icon(CupertinoIcons.xmark_circle_fill, size: 22, color: CupertinoColors.systemGrey)),
            ]),
          ),
        if (stickersOpen)
          Container(
            color: kCard,
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
            child: Wrap(spacing: 6, runSpacing: 6, children: [
              for (final e in kStickers.entries)
                GestureDetector(
                  onTap: () => send(sticker: e.key),
                  child: Container(
                    width: 52, height: 52,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(color: kField, borderRadius: BorderRadius.circular(12)),
                    child: Text(e.value, style: const TextStyle(fontSize: 26)),
                  ),
                ),
            ]),
          ),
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
                  CupertinoButton(
                    padding: EdgeInsets.zero,
                    onPressed: () => setState(() => stickersOpen = !stickersOpen),
                    child: Icon(CupertinoIcons.smiley, size: 26, color: stickersOpen ? kAccent : null),
                  ),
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

// ---------- البروفايل: الاسم المعروض والصورة والشارة ----------
// الصورة: صور جاهزة (إيموجي في دايرة) أو صورة تليجرام كرابط، أو أول حرف من الاسم.
// الشارة بتتحسب من السيرفر: «المنشئ» لوحده، «أدمن»، «مشرف» — تلاتة منفصلين.
class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key});
  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  final name = TextEditingController();
  final pass1 = TextEditingController();
  final pass2 = TextEditingController();
  String avatar = '';       // القيمة الأصلية اللي بتتحفظ (a1..a8 أو /api/files/<id>)
  String avatarShown = '';  // رابط موقّع للعرض بس
  String badge = '';
  bool loading = true, saving = false, uploading = false, changingPass = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final r = await Api.get('/profile');
      if (!mounted) return;
      setState(() {
        name.text = '${r['displayName'] ?? r['name'] ?? ''}';
        avatar = '${r['avatar'] ?? ''}';
        avatarShown = '${r['avatarUrl'] ?? ''}';
        badge = '${r['badge'] ?? ''}';
        loading = false;
      });
    } catch (e) {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> _save() async {
    final n = name.text.trim();
    if (n.isNotEmpty && n.length < 2) { toast(context, 'الاسم لازم حرفين على الأقل'); return; }
    setState(() => saving = true);
    try {
      final r = await Api.put('/profile', {'displayName': n, 'avatar': avatar});
      // الرد مستخدم مسطّح مش {user:{...}} — بنحدّث Api.user بيه عشان الاسم/الصورة
      // يتغيروا على طول بدل ما يستنوا إعادة تشغيل.
      if (r is Map) Api.user = Map<String, dynamic>.from(r);
      if (mounted && r is Map) {
        setState(() { avatar = '${r['avatar'] ?? avatar}'; avatarShown = '${r['avatarUrl'] ?? avatarShown}'; });
      }
      if (mounted) toast(context, 'اتحفظ ✅');
    } catch (e) {
      if (mounted) toast(context, errText(e));
    }
    if (mounted) setState(() => saving = false);
  }

  /// تصغير الصورة قبل الرفع: صورة الموبايل ٥-٨ ميجا وحد Vercel ٤.٥ ميجا، فكانت
  /// بترجع 413. ٥١٢ بكسل وJPEG جودة ٨٢ بيدّي ٤٠-١٢٠ كيلو وكفاية لصورة ٩٢ بكسل.
  Future<Uint8List> _shrink(Uint8List src, {int maxW = 512, int quality = 82}) async {
    try {
      final codec = await ui.instantiateImageCodec(src, targetWidth: maxW);
      final frame = await codec.getNextFrame();
      final im = frame.image;
      final data = await im.toByteData(format: ui.ImageByteFormat.rawRgba);
      final w = im.width, h = im.height;
      im.dispose();
      if (data == null) return src;
      final pic = imgt.Image.fromBytes(width: w, height: h, bytes: data.buffer, numChannels: 4);
      final out = Uint8List.fromList(imgt.encodeJpg(pic, quality: quality));
      return out.length < src.length ? out : src;
    } catch (_) {
      return src;
    }
  }

  Future<void> _pickPhoto() async {
    try {
      const group = XTypeGroup(label: 'صور', extensions: ['jpg', 'jpeg', 'png', 'webp'], mimeTypes: ['image/*']);
      final x = await openFile(acceptedTypeGroups: const [group]);
      if (x == null) return;
      setState(() => uploading = true);
      final raw = await x.readAsBytes();
      final small = await _shrink(raw);
      if (small.length > 900 * 1024) {
        if (mounted) { setState(() => uploading = false); toast(context, 'الصورة كبيرة حتى بعد الضغط. جرّب صورة تانية.'); }
        return;
      }
      final r = await Api.upload('image', 'avatar.jpg', 'image/jpeg', small);
      final att = (r is Map && r['att'] is Map) ? Map<String, dynamic>.from(r['att']) : null;
      final id = att == null ? '' : '${att['id']}';
      if (id.isEmpty) throw 'مفيش رد من السيرفر';
      final u = await Api.put('/profile', {'avatar': '/api/files/$id'});
      if (mounted) {
        setState(() {
          uploading = false;
          avatar = '/api/files/$id';
          avatarShown = (att!['url'] is String) ? '${att['url']}' : avatarShown;
        });
        if (u is Map) Api.user = Map<String, dynamic>.from(u);
        toast(context, 'الصورة اتغيرت ✅');
      }
    } catch (e) {
      if (mounted) { setState(() => uploading = false); toast(context, errText(e)); }
    }
  }

  Future<void> _changePass() async {
    final a = pass1.text, b = pass2.text;
    if (a.length < 6) { toast(context, 'كلمة السر ٦ حروف على الأقل'); return; }
    if (a != b) { toast(context, 'الكلمتين مش زي بعض'); return; }
    setState(() => changingPass = true);
    try {
      await Api.post('/password', {'password': a});
      pass1.clear(); pass2.clear();
      if (mounted) toast(context, 'كلمة السر اتغيرت ✅');
    } catch (e) {
      if (mounted) toast(context, errText(e));
    }
    if (mounted) setState(() => changingPass = false);
  }

  Widget _big() {
    // الصورة اللي اترفعت عندنا بتيجي مسار نسبي موقّع (/api/files/..?e=&t=)،
    // وImage.network مش بيبعت هيدر التوكن — بالرابط الموقّع بيفتح من غير هيدر.
    final shown = avatarShown.isNotEmpty ? avatarShown : avatar;
    if (shown.startsWith('/')) {
      return ClipOval(child: Image.network('${Api.base}$shown', width: 92, height: 92, fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => _initial()));
    }
    if (shown.startsWith('http')) {
      return ClipOval(child: Image.network(shown, width: 92, height: 92, fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => _initial()));
    }
    if (kAvatars.containsKey(avatar)) {
      return Container(
        width: 92, height: 92, alignment: Alignment.center,
        decoration: BoxDecoration(color: kAccent.withOpacity(.18), shape: BoxShape.circle, border: Border.all(color: kAccent, width: 2)),
        child: Text(kAvatars[avatar]!, style: const TextStyle(fontSize: 44)),
      );
    }
    return _initial();
  }

  Widget _initial() {
    final n = name.text.trim();
    final ch = n.isEmpty ? '؟' : n.substring(0, 1);
    return Container(
      width: 92, height: 92, alignment: Alignment.center,
      decoration: BoxDecoration(color: kAccent.withOpacity(.18), shape: BoxShape.circle, border: Border.all(color: kAccent, width: 2)),
      child: Text(ch, style: const TextStyle(fontSize: 38, fontWeight: FontWeight.w700, color: kAccent)),
    );
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: const Text('البروفايل'),
          trailing: CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: saving || loading ? null : _save,
            child: saving ? const CupertinoActivityIndicator(radius: 9) : const Text('حفظ'),
          ),
        ),
        child: SafeArea(
          child: loading
              ? const Center(child: CupertinoActivityIndicator())
              : ListView(padding: const EdgeInsets.all(16), children: [
                  Center(child: _big()),
                  if (badgeLabel(badge).isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                          decoration: BoxDecoration(
                            color: badgeColor(badge).withOpacity(.18),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: badgeColor(badge).withOpacity(.6)),
                          ),
                          child: Text(badgeLabel(badge),
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: badgeColor(badge))),
                        ),
                      ),
                    ),
                  const SizedBox(height: 18),
                  const Padding(
                    padding: EdgeInsets.only(bottom: 6, right: 4),
                    child: Text('الاسم اللي بيظهر في الدردشة', style: TextStyle(fontSize: 13, color: CupertinoColors.systemGrey)),
                  ),
                  CupertinoTextField(
                    controller: name,
                    placeholder: 'اسمك',
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(color: kField, borderRadius: BorderRadius.circular(12)),
                    onChanged: (_) => setState(() {}),
                  ),
                  const Padding(
                    padding: EdgeInsets.only(top: 20, bottom: 8, right: 4),
                    child: Text('صورة جاهزة', style: TextStyle(fontSize: 13, color: CupertinoColors.systemGrey)),
                  ),
                  Wrap(spacing: 10, runSpacing: 10, children: [
                    for (final e in kAvatars.entries)
                      GestureDetector(
                        onTap: () => setState(() => avatar = e.key),
                        child: Container(
                          width: 56, height: 56, alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: kField,
                            shape: BoxShape.circle,
                            border: Border.all(color: avatar == e.key ? kAccent : CupertinoColors.transparent, width: 2),
                          ),
                          child: Text(e.value, style: const TextStyle(fontSize: 26)),
                        ),
                      ),
                    GestureDetector(
                      onTap: () => setState(() => avatar = ''),
                      child: Container(
                        width: 56, height: 56, alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: kField, shape: BoxShape.circle,
                          border: Border.all(color: avatar.isEmpty ? kAccent : CupertinoColors.transparent, width: 2),
                        ),
                        child: const Text('أ ب', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                      ),
                    ),
                  ]),
                  const Padding(
                    padding: EdgeInsets.only(top: 16),
                    child: Text('الصورة بتتحفظ على حسابك وبتظهر لكل اللي في الدردشة.',
                        style: TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                  ),
                  const SizedBox(height: 12),
                  CupertinoButton(
                    color: kAccent.withOpacity(.16),
                    onPressed: uploading ? null : _pickPhoto,
                    child: uploading
                        ? const CupertinoActivityIndicator(radius: 9)
                        : const Text('صورة من المعرض', style: TextStyle(fontWeight: FontWeight.w600)),
                  ),
                  const Padding(
                    padding: EdgeInsets.only(top: 26, bottom: 6, right: 4),
                    child: Text('كلمة السر', style: TextStyle(fontSize: 13, color: CupertinoColors.systemGrey)),
                  ),
                  CupertinoTextField(
                    controller: pass1,
                    placeholder: 'كلمة السر الجديدة',
                    obscureText: true,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(color: kField, borderRadius: BorderRadius.circular(12)),
                  ),
                  const SizedBox(height: 10),
                  CupertinoTextField(
                    controller: pass2,
                    placeholder: 'تأكيد كلمة السر',
                    obscureText: true,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(color: kField, borderRadius: BorderRadius.circular(12)),
                  ),
                  const SizedBox(height: 12),
                  CupertinoButton(
                    color: kAccent.withOpacity(.16),
                    onPressed: changingPass ? null : _changePass,
                    child: changingPass
                        ? const CupertinoActivityIndicator(radius: 9)
                        : const Text('تغيير كلمة السر', style: TextStyle(fontWeight: FontWeight.w600)),
                  ),
                  const Padding(
                    padding: EdgeInsets.only(top: 10),
                    child: Text('الحساب اللي داخل بتيليجرام ومفيش عنده كلمة سر: أول واحدة بتحطها من هنا من غير القديمة.',
                        style: TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                  ),
                ]),
        ),
      );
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
    // بنبني التاب المختار بس. قبل كده كنا بنعمل الكل في كل build —
    // تسعة widgets جديدة مع كل نقرة على الشريط أو أي setState في الصفحة.
    // تاب واحد لكل (اسم + محتوى) في نفس الليستة. قبل كده كان في ليستة أسماء وswitch
    // منفصل، والاتنين مختلفين لغير المالك: «أدمنية» ما كانتش في الأسماء بس الـswitch
    // كان لسه بيحسب لها رقم، فكل تاب بعدها كان مزحوط واحد — «إشعارات» تفتح الأعضاء
    // و«مراجعة AI» ما كانتش توصل أصلاً.
    final isOwner = Api.user?['isOwner'] == true;
    final tabs = <(String, Widget Function())>[
      ('إحصاء', () => const StatsTab()),
      ('سيرفرات', () => const ServersTab()),
      ('كونفج', () => const ConfigsTab()),
      ('أعضاء', () => const UsersTab()),
      if (isOwner) ('أدمنية', () => const AdminsTab()),
      ('إشعارات', () => const NoticesTab()),
      ('سكريبتات السيرفر', () => const ScriptsTab()),
      ('إعدادات', () => const SettingsTab()),
      ('مراجعة AI', () => AiReviewPage()),
    ];
    Widget tabFor(int i) => i >= 0 && i < tabs.length ? tabs[i].$2() : const StatsTab();
    final names = <String>[for (final t in tabs) t.$1];
    if (tab >= names.length) tab = 0;
    return CupertinoPageScaffold(
      navigationBar: const CupertinoNavigationBar(middle: Text('لوحة الأدمن')),
      child: SafeArea(child: Column(children: [
        Padding(padding: const EdgeInsets.all(12), child: CupertinoSlidingSegmentedControl<int>(
          groupValue: tab, onValueChanged: (v) => setState(() => tab = v ?? 0),
          // 9 تابات على شاشة ضيقة: FittedBox بيمنع أي overflow بدل ما الكلام يتقصّ
          children: {for (var i = 0; i < names.length; i++) i: FittedBox(fit: BoxFit.scaleDown, child: Text(names[i], style: const TextStyle(fontSize: 11)))},
        )),
        Expanded(child: KeyedSubtree(key: ValueKey(tab), child: tabFor(tab))),
      ])),
    );
  }
}

class StatsTab extends StatefulWidget { const StatsTab({super.key}); @override State<StatsTab> createState() => _StatsTabState(); }
class _StatsTabState extends State<StatsTab> {
  Map s = {};
  bool loading = true;
  String? err;
  @override
  void initState() { super.initState(); _load(); }

  /// قبل كده كانت بتقرا مرة واحدة وتسيب «-» للأبد لو فشلت — الأدمن يفتكر مفيش بيانات.
  Future<void> _load() async {
    setState(() { loading = true; err = null; });
    try {
      final r = await Api.get('/admin/stats');
      if (mounted) setState(() { s = r is Map ? r : {}; loading = false; });
    } catch (e) {
      if (mounted) setState(() { loading = false; err = errText(e); });
    }
  }
  @override
  Widget build(BuildContext c) {
    const items = [
      ['users', 'المستخدمين', CupertinoIcons.person_2_fill], ['online', 'أونلاين', CupertinoIcons.dot_radiowaves_left_right],
      ['admins', 'الأدمنية', CupertinoIcons.star_fill], ['banned', 'المحظورين', CupertinoIcons.nosign],
      ['configs', 'الكونفجات', CupertinoIcons.doc_text_fill], ['servers', 'السيرفرات', CupertinoIcons.cloud_fill],
    ];
    if (loading) return const Center(child: Padding(padding: EdgeInsets.all(40), child: CupertinoActivityIndicator(radius: 14)));
    if (err != null) {
      return Center(child: Padding(padding: const EdgeInsets.all(24), child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(CupertinoIcons.exclamationmark_triangle_fill, color: kRed, size: 30),
        const SizedBox(height: 10),
        Text(err!, textAlign: TextAlign.center, style: const TextStyle(fontSize: 13)),
        const SizedBox(height: 14),
        CupertinoButton.filled(onPressed: _load, child: const Text('جرّب تاني')),
      ])));
    }
    return ListView(padding: const EdgeInsets.all(14), children: [
      Align(
        alignment: AlignmentDirectional.centerEnd,
        child: CupertinoButton(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          onPressed: _load,
          child: const Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(CupertinoIcons.refresh, size: 16, color: kAccent), SizedBox(width: 5),
            Text('تحديث', style: TextStyle(fontSize: 13, color: kAccent)),
          ]),
        ),
      ),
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

  String err = '';
  Future<void> load() async {
    try {
      final r = await Api.get('/admin/apk');
      if (mounted) setState(() { info = r is Map ? r : {}; loading = false; err = ''; });
    } catch (e) {
      if (mounted) setState(() { loading = false; err = errText(e); });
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
      // فشل التحميل مايتقالش عليه «مفيش نسخة على السيرفر»: ده كان بيخلي الأدمن يرفع
      // نسخة تانية وهو مش عارف إن المشكلة في الشبكة.
      if (err.isNotEmpty)
        Padding(padding: const EdgeInsets.only(bottom: 8), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('مقدرتش أقرا حالة النسخة: $err', style: const TextStyle(fontSize: 12, color: kRed)),
          CupertinoButton(padding: EdgeInsets.zero, onPressed: load, child: const Text('جرّب تاني', style: TextStyle(fontSize: 12))),
        ])),
      _row('الإصدار', err.isNotEmpty ? '—' : ((info['build'] ?? 0) == 0 ? 'مفيش نسخة على السيرفر' : '${info['version'] ?? ''} • build ${info['build']}')),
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
  String err = '';
  Future<void> load() async {
    try {
      final r = await Api.get(widget.path);
      if (mounted) setState(() { items = r; err = ''; });
    } catch (e) {
      // الفشل بيتعرض فشل. قبل كده أي خطأ شبكة كان بيتحوّل لقايمة فاضية،
      // والمستخدم يقرا «لا يوجد عناصر» وهو أصلاً ما وصلش للسيرفر.
      if (mounted) setState(() => err = errText(e));
    }
  }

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
        if (err.isNotEmpty)
          Padding(padding: const EdgeInsets.all(12), child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: kRed.withOpacity(.12), borderRadius: BorderRadius.circular(10), border: Border.all(color: kRed.withOpacity(.5))),
            child: Column(children: [
              Text('مقدرتش أحمّل: $err', textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: kRed)),
              CupertinoButton(padding: EdgeInsets.zero, onPressed: load, child: const Text('جرّب تاني', style: TextStyle(fontSize: 12))),
            ]),
          )),
        if (items.isEmpty && err.isEmpty) const Padding(padding: EdgeInsets.all(30), child: Center(child: Text('لا يوجد عناصر', style: TextStyle(color: CupertinoColors.systemGrey)))),
        CupertinoListSection.insetGrouped(children: [
          for (final it in items)
            Dismissible(
              key: ValueKey(it['id']), direction: DismissDirection.endToStart,
              background: Container(color: kRed, alignment: Alignment.centerLeft, padding: const EdgeInsets.only(left: 20), child: const Icon(CupertinoIcons.delete, color: CupertinoColors.white)),
              // مسحة بالغلط كانت بتمسح على طول. بنسأل الأول.
              confirmDismiss: (_) async => await showCupertinoDialog<bool>(
                    context: context,
                    builder: (d) => CupertinoAlertDialog(
                      title: const Text('تحذف؟'),
                      content: const Text('الحذف مفيش رجوع فيه.'),
                      actions: [
                        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
                        CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('احذف')),
                      ],
                    ),
                  ) == true,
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

// ---------- السيرفرات (إدخال يدوي) ----------
// الخانة دي مكان السيرفرات: بتكتب الهوست/البورت/اليوزر/الباسورد بإيدك، وبتتحوّل بزرار واحد
// لكونفج SSH شغّال في تاب «كونفج» (بـ SSL أو مباشر). مفيش أي سحب تلقائي هنا.
class ServersTab extends StatefulWidget { const ServersTab({super.key}); @override State<ServersTab> createState() => _ServersTabState(); }

class _ServersTabState extends State<ServersTab> {
  List items = [];
  bool loading = true;
  // السيرفرات المدمجة المؤقتة اللي المستخدم أخفاها — بتتخزن محلياً، ومش بترجع تاني.
  static const _kHiddenBuiltins = 'builtin_hidden';
  Set<String> hiddenBuiltins = {};

  @override
  void initState() { super.initState(); _loadHidden(); load(); }

  Future<void> _loadHidden() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getStringList(_kHiddenBuiltins) ?? <String>[];
      if (mounted) setState(() => hiddenBuiltins = raw.toSet());
    } catch (_) {}
  }

  Future<void> _hideBuiltin(String id) async {
    final next = {...hiddenBuiltins, id};
    setState(() => hiddenBuiltins = next);
    try {
      final p = await SharedPreferences.getInstance();
      await p.setStringList(_kHiddenBuiltins, next.toList());
    } catch (_) {}
  }

  String err = '';
  Future<void> load() async {
    try {
      final r = await Api.get('/admin/servers');
      if (mounted) setState(() { items = r is List ? r : []; loading = false; err = ''; });
    } catch (e) {
      // مفيش نت مش معناها «مفيش سيرفرات»: بنقول الفشل زي ما هو
      if (mounted) setState(() { loading = false; err = errText(e); });
    }
  }

  Future<void> edit([Map? it]) async {
    final ctl = {
      // سطر واحد يتلزق زي ما هو (من رسالة أو من صفحة المزوّد) وبيملا الخانات لوحده
      'line': TextEditingController(text: ''),
      'name': TextEditingController(text: '${it?['name'] ?? ''}'),
      'host': TextEditingController(text: '${it?['host'] ?? ''}'),
      'port': TextEditingController(text: '${it?['port'] ?? '22'}'),
      'user': TextEditingController(text: '${it?['user'] ?? ''}'),
      'pass': TextEditingController(text: '${it?['pass'] ?? ''}'),
      'sni': TextEditingController(text: '${it?['sni'] ?? ''}'),
    };
    String mode = '${it?['mode'] ?? 'ssl'}';
    const modes = {'ssl': 'SSL', 'direct': 'مباشر'};
    try {
      final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => StatefulBuilder(builder: (_, set) => CupertinoAlertDialog(
        title: Text(it == null ? 'سيرفر جديد' : 'تعديل السيرفر'),
        content: SizedBox(height: 330, child: SingleChildScrollView(child: Column(children: [
          const SizedBox(height: 10),
          CupertinoSlidingSegmentedControl<String>(
            groupValue: mode, onValueChanged: (v) => set(() => mode = v ?? mode),
            children: {for (final e in modes.entries) e.key: Text(e.value, style: const TextStyle(fontSize: 12))},
          ),
          for (final e in const {
            'line': 'الصق سطر: host:port@user:pass (بيملا اللي تحته)',
            'name': 'الاسم (اختياري)', 'host': 'الهوست / IP', 'port': 'البورت (22)',
            'user': 'اليوزر', 'pass': 'الباسورد', 'sni': 'SNI (لو SSL)',
          }.entries)
            Padding(padding: const EdgeInsets.only(top: 8), child: CupertinoTextField(
              controller: ctl[e.key],
              placeholder: e.value,
              obscureText: e.key == 'pass',
              keyboardType: (e.key == 'port') ? TextInputType.number : TextInputType.text,
            )),
        ]))),
        actions: [
          CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('حفظ')),
        ],
      )));
      if (ok != true) return;
      // لو فيه سطر ملزوق، هو اللي بيحدد العنوان والبورت واليوزر والباسورد
      final raw = ctl['line']!.text.trim();
      var pHost = ctl['host']!.text.trim();
      var pPort = ctl['port']!.text.trim();
      var pUser = ctl['user']!.text.trim();
      var pPass = ctl['pass']!.text;
      if (raw.isNotEmpty) {
        final p = parseServerLine(raw);
        final line = p.line;
        if (line == null) {
          if (mounted) toast(context, p.error ?? 'السطر مش مفهوم');
          return;
        }
        pHost = line.host;
        pPort = '${line.port}';
        pUser = line.user;
        pPass = line.password;
      }
      final body = <String, dynamic>{
        'name': ctl['name']!.text.trim(),
        'host': pHost,
        'port': pPort,
        'user': pUser,
        'pass': pPass,
        'sni': ctl['sni']!.text.trim(),
        'mode': mode,
      };
      if (body['host'] == '') { if (mounted) toast(context, 'اكتب الهوست الأول'); return; }
      if (it == null) { await Api.post('/admin/servers', body); }
      else { await Api.put('/admin/servers/${it['id']}', body); }
      if (mounted) toast(context, 'اتحفظ ✅');
      load();
    } catch (e) {
      if (mounted) toast(context, errText(e));
    } finally {
      for (final c in ctl.values) { c.dispose(); }
    }
  }

  /// «آخر سيرفر اتضاف: النهاردة 15:40» — من الحقل at اللي السيرفر بيحطه.
  String _lastAdded(List list) {
    int newest = 0;
    for (final x in list) {
      final at = (x is Map && x['at'] is num) ? (x['at'] as num).toInt() : 0;
      if (at > newest) newest = at;
    }
    if (newest == 0) return 'مفيش تاريخ إضافة مسجّل للسيرفرات دي.';
    final d = DateTime.fromMillisecondsSinceEpoch(newest);
    final now = DateTime.now();
    final sameDay = d.year == now.year && d.month == now.month && d.day == now.day;
    final hm = '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    final when = sameDay ? 'النهاردة $hm' : '${d.day}/${d.month} $hm';
    final days = now.difference(d).inDays;
    return 'آخر سيرفر اتضاف: $when${days >= 3 ? ' (بقاله $days أيام — راجع إن السيرفرات لسه شغالة)' : ''}';
  }

  /// بيحوّل السيرفر لكونفج SSH شغّال (SSL أو مباشر) بيظهر في تاب «كونفج» وقايمة الاتصال.
  Future<void> toConfig(Map it) async {
    try {
      await Api.post('/admin/configs', {
        'name': '${(it['name'] ?? '').toString().isEmpty ? it['host'] : it['name']}',
        'protocol': 'ssh',
        'address': it['host'],
        'port': '${it['port'] ?? 22}',
        'sshUser': it['user'] ?? '',
        'sshPass': it['pass'] ?? '',
        'mode': '${it['mode'] ?? 'ssl'}',
        'sni': it['sni'] ?? '',
      });
      if (mounted) toast(context, 'اتعمل كونفج من السيرفر ✅ — شوفه في تاب «كونفج»');
    } catch (e) {
      if (mounted) toast(context, errText(e));
    }
  }

  Future<void> _openLogs() => Navigator.push(context, CupertinoPageRoute(builder: (_) => const AdminLogsPage()));

  @override
  Widget build(BuildContext c) => ListView(children: [
        // آخر سيرفر اتضاف: هو المصدر الوحيد للسيرفرات لكل المستخدمين، فلو القايمة
        // قربت تفضى لازم يبان قبل ما تقف.
        if (items.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(_lastAdded(items), style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
          child: Row(children: [
            Expanded(child: CupertinoButton.filled(
              padding: const EdgeInsets.symmetric(vertical: 10), onPressed: () => edit(),
              child: const Text('+ سيرفر جديد'),
            )),
            const SizedBox(width: 10),
            CupertinoButton(
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
              color: kField, borderRadius: BorderRadius.circular(10), onPressed: _openLogs,
              child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(CupertinoIcons.exclamationmark_bubble, size: 16), SizedBox(width: 6), Text('الأخطاء', style: TextStyle(fontSize: 13))]),
            ),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text('البيانات دي بتتخزن على السيرفر وبتتحوّل لكونفج SSH بزرار — تقدر تكتب اليوزر والباسورد بإيدك في أي وقت.',
              style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey.resolveFrom(context))),
        ),
        const SizedBox(height: 10),
        if (loading) const Padding(padding: EdgeInsets.all(24), child: Center(child: CupertinoActivityIndicator())),
        if (err.isNotEmpty)
          Padding(padding: const EdgeInsets.all(12), child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: kRed.withOpacity(.12), borderRadius: BorderRadius.circular(10), border: Border.all(color: kRed.withOpacity(.5))),
            child: Column(children: [
              Text('مقدرتش أحمّل السيرفرات: $err', textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: kRed)),
              CupertinoButton(padding: EdgeInsets.zero, onPressed: load, child: const Text('جرّب تاني', style: TextStyle(fontSize: 12))),
            ]),
          )),
        if (!loading && items.isEmpty && err.isEmpty) const Padding(padding: EdgeInsets.all(30), child: Center(child: Text('مفيش سيرفرات — اضغط «+ سيرفر جديد»', style: TextStyle(color: CupertinoColors.systemGrey)))),
        CupertinoListSection.insetGrouped(children: [
          for (final it in items.whereType<Map>())
            Dismissible(
              key: ValueKey('${it['id']}'),
              direction: DismissDirection.endToStart,
              background: Container(color: kRed, alignment: Alignment.centerLeft, padding: const EdgeInsets.only(left: 20), child: const Icon(CupertinoIcons.delete, color: CupertinoColors.white)),
              onDismissed: (_) async {
                // المدمجة مش على السيرفر، فالحذف معناه إخفاء محلي دائم — ومش بترجع تاني.
                if (it['builtin'] == true) { await _hideBuiltin('${it['id']}'); return; }
                await Api.del('/admin/servers/${it['id']}'); load();
              },
              child: CupertinoListTile(
                leading: Icon(it['enabled'] == false ? CupertinoIcons.bolt_slash_fill : CupertinoIcons.bolt_fill, color: it['enabled'] == false ? CupertinoColors.systemGrey : kGreen),
                title: Text('${(it['name'] ?? '').toString().isEmpty ? it['host'] : it['name']}'),
                subtitle: Text(ltr('${it['host']}:${it['port'] ?? 22}') + '  •  ${it['user'] ?? ''}  •  ${it['mode'] == 'direct' ? 'مباشر' : 'SSL'}' +
                    (it['builtin'] == true ? '  •  مؤقت لحد ${it['expires'] ?? ''}' : ''),
                    style: const TextStyle(fontSize: 12)),
                trailing: it['builtin'] == true
                    ? const CupertinoListTileChevron()
                    : CupertinoSwitch(value: it['enabled'] != false, onChanged: (v) async {
                        await Api.put('/admin/servers/${it['id']}', {'enabled': v});
                        load();
                      }),
                onTap: () async {
                  final a = await showCupertinoModalPopup<String>(context: context, builder: (d) => CupertinoActionSheet(
                    title: Text('${it['host']}'),
                    message: Text(ltr('${it['user'] ?? ''}@${it['host']}:${it['port'] ?? 22}')),
                    actions: [
                      CupertinoActionSheetAction(onPressed: () => Navigator.pop(d, 'cfg'), child: const Text('تحويله لكونفج شغّال')),
                      if (it['builtin'] != true) CupertinoActionSheetAction(onPressed: () => Navigator.pop(d, 'edit'), child: const Text('تعديل اليوزر/الباسورد')),
                      CupertinoActionSheetAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, it['builtin'] == true ? 'hide' : 'del'), child: Text(it['builtin'] == true ? 'إخفاؤه من القايمة' : 'حذف')),
                    ],
                    cancelButton: CupertinoActionSheetAction(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
                  ));
                  if (a == 'cfg') await toConfig(it);
                  else if (a == 'edit') await edit(it);
                  else if (a == 'hide') await _hideBuiltin('${it['id']}');
                  else if (a == 'del') { await Api.del('/admin/servers/${it['id']}'); load(); }
                },
              ),
            ),
        ]),
        const SizedBox(height: 20),
      ]);
}

// ---------- سجل أخطاء المستخدمين (للأدمن) ----------
class AdminLogsPage extends StatefulWidget { const AdminLogsPage({super.key}); @override State<AdminLogsPage> createState() => _AdminLogsPageState(); }

class _AdminLogsPageState extends State<AdminLogsPage> {
  List items = [];
  bool loading = true;
  @override
  void initState() { super.initState(); load(); }
  String err = '';
  Future<void> load() async {
    try {
      final r = await Api.get('/admin/logs');
      if (mounted) setState(() { items = r is List ? r : []; loading = false; err = ''; });
    } catch (e) {
      if (mounted) setState(() { loading = false; err = errText(e); });
    }
  }
  static String _t(int at) {
    if (at <= 0) return '--';
    final d = DateTime.fromMillisecondsSinceEpoch(at);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.day)}/${two(d.month)} ${two(d.hour)}:${two(d.minute)}';
  }
  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
    navigationBar: CupertinoNavigationBar(
      middle: const Text('سجل الأخطاء'),
      trailing: CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.trash), onPressed: items.isEmpty ? null : () async {
        await Api.del('/admin/logs'); load();
      }),
    ),
    child: SafeArea(child: loading
      ? const Center(child: CupertinoActivityIndicator())
      : err.isNotEmpty
        ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text('مقدرتش أحمّل السجل: $err', textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: kRed)),
            CupertinoButton(onPressed: load, child: const Text('جرّب تاني')),
          ])))
        : items.isEmpty
        ? const Center(child: Text('مفيش أخطاء مرفوعة', style: TextStyle(color: CupertinoColors.systemGrey)))
        : ListView.builder(padding: const EdgeInsets.all(12), itemCount: items.length, itemBuilder: (_, i) {
            final it = items[i];
            final lv = '${it['level']}';
            final col = lv == 'error' ? kRed : (lv == 'warn' ? CupertinoColors.systemOrange : CupertinoColors.systemGrey);
            return Container(
              margin: const EdgeInsets.only(bottom: 8), padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(10), border: Border(left: BorderSide(color: col, width: 3))),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Text(_t((it['at'] as num?)?.toInt() ?? 0), style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                  const SizedBox(width: 8),
                  Expanded(child: Text('${it['event'] ?? ''} • ${it['user'] ?? ''}', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: col))),
                ]),
                const SizedBox(height: 4),
                Text('${it['msg'] ?? ''}', style: const TextStyle(fontSize: 12)),
              ]),
            );
          }),
    ),
  );
}

class ConfigsTab extends StatefulWidget { const ConfigsTab({super.key}); @override State<ConfigsTab> createState() => _ConfigsTabState(); }
class _ConfigsTabState extends State<ConfigsTab> {
  List items = [];
  // خانة السيرفر الواحد: بتستبدل السيرفر في الملفات اللي بتختارها
  final _lineCtl = TextEditingController();
  ServerLineParse? _parsed;
  final Set<String> _picked = <String>{};
  bool _applying = false;
  bool _undoing = false;
  String _progress = '';
  // آخر استبدال، للرجوع عنه. في الذاكرة بس: الباسورد عمره ما بيتكتب في أي ملف على الجهاز.
  final List<Map<String, dynamic>> _lastReplace = [];

  @override
  void initState() { super.initState(); load(); }

  @override
  void dispose() { _lineCtl.dispose(); super.dispose(); }

  Future<void> load() async { try { final r = await Api.get('/admin/configs'); if (mounted) setState(() => items = r); } catch (e) { if (mounted && !Api.isNetworkError(e)) toast(context, errText(e)); } }

  static const _labels = {
    'name': 'اسم الملف', 'protocol': 'vless / vmess / trojan', 'address': 'عنوان السيرفر', 'port': 'البورت',
    'uuid': 'UUID / كلمة السر', 'host': 'الهوست (شركة)', 'sni': 'SNI', 'path': 'Path', 'network': 'ws / tcp / grpc',
    'security': 'tls / none (فاضي = تلقائي حسب البورت)', 'headerType': 'http لو payload على tcp (اختياري)',
    'serverId': 'serverId (اختياري)', 'sshUser': 'يوزر SSH', 'sshPass': 'باسورد SSH',
    'method': 'طريقة التشفير (Shadowsocks: aes-256-gcm …)', 'password': 'باسورد Shadowsocks',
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

  // كل الحقول اللي الباك اند بيعرفها في الكونفج. بنبعت الموجود منها مع أي تعديل،
  // عشان لو الباك اند بيعمل استبدال بدل دمج ما نمسحش حقل مش ظاهر في الشاشة.
  static const _configKeys = [
    'name', 'protocol', 'address', 'port', 'uuid', 'host', 'sni', 'path', 'network', 'security',
    'headerType', 'serverId', 'sshUser', 'sshPass', 'payload', 'proxyHost', 'proxyPort',
    // Shadowsocks: من غيرهم الكونفج بيتبعت من غير باسورد، وXray مش بيقدر يتصل
    'method', 'password',
    'category', 'mode', 'enabled',
  ];

  Map<String, dynamic> _withChanges(Map it, Map<String, dynamic> changes) {
    final body = <String, dynamic>{};
    for (final k in _configKeys) {
      if (it[k] != null) body[k] = it[k];
    }
    body.addAll(changes);
    return body;
  }

  /// التغيير اللي بيتكتب في ملف واحد: السيرفر الجديد بدل القديم في نفس الملف.
  /// الوضع والـ SNI والـ Payload بيفضلوا زي ما هما، إلا لو اللينك نفسه حددهم (شكل ssh://).
  Map<String, dynamic> _changesFor(Map it, ServerLine line) {
    final ssh = '${it['protocol']}' == 'ssh';
    return <String, dynamic>{
      'address': line.host,
      'port': '${line.port}',
      if (ssh) ...{
        'sshUser': line.user,
        if (line.password.isNotEmpty) 'sshPass': line.password,
        if (line.fromLink && line.mode.isNotEmpty) 'mode': line.mode,
        if (line.fromLink && line.sni.isNotEmpty) 'sni': line.sni,
        if (line.fromLink && line.payload.isNotEmpty) 'payload': line.payload,
      },
    };
  }

  /// بيتأكد إن القيم الجديدة رجعت فعلاً من السيرفر بعد الحفظ. null = تمام.
  String? _savedProblem(Map it, String address, String port, String? user, String? mode, String? sni) {
    final now = items.firstWhere((x) => x is Map && '${x['id']}' == '${it['id']}', orElse: () => null);
    if (now is! Map) return 'مش راجع في القايمة بعد الحفظ';
    if ('${now['address']}' != address || '${now['port']}' != port) return 'العنوان/البورت ما اتغيّروش';
    if (user != null && '${it['protocol']}' == 'ssh' && '${now['sshUser']}' != user) return 'اليوزر ما اتغيّرش';
    if (mode != null && '${now['mode']}' != mode) return 'الوضع ما اتغيّرش';
    if (sni != null && '${now['sni']}' != sni) return 'الـ SNI ما اتغيّرش';
    return null;
  }

  static const _notSavedWhy =
      'السبب: السيرفر الخلفي رد «تم» بس رجّع القيم القديمة، يعني نسخته مش بتقبل تعديل حقول الكونفج من التطبيق.\n'
      'الحل: اتأكد من مسار /api/admin/configs/:id في index.js إنه بياخد الحقول من req.body، أو عدّل الملف من لوحة الاستضافة.';

  /// بيكتب التغييرات في السيرفر، وبيرجّع اللي فشل واللي السيرفر ما حفظهوش.
  /// [check] بيرجّع توقّع كل ملف للتحقق بعد الحفظ.
  Future<({List<String> failed, List<String> notSaved})> _putAll(
      List sel, Map<String, dynamic> Function(Map) body, String? Function(Map) check) async {
    final failed = <String>[];
    final sent = <Map>[];
    var n = 0;
    for (final it in sel) {
      n++;
      try {
        await Api.put('/admin/configs/${it['id']}', body(it));
        sent.add(it);
      } catch (e) {
        failed.add('${it['name']}: ${errText(e)}');
      }
      if (mounted) setState(() => _progress = '$n/${sel.length}');
    }
    await load();
    final notSaved = <String>[];
    for (final it in sent) {
      final p = check(it);
      if (p != null) notSaved.add('${it['name']} ($p)');
    }
    return (failed: failed, notSaved: notSaved);
  }

  /// بيستبدل السيرفر القديم بالجديد في الملفات المختارة، بعد ما يعرض اللي هيتغيّر
  Future<void> _applyLine() async {
    final line = _parsed?.line;
    if (line == null) return;
    final sel = [for (final it in items) if (it is Map && _picked.contains('${it['id']}')) it];
    if (sel.isEmpty) { toast(context, 'اختار ملف واحد على الأقل من قايمة الملفات تحت الخانة.'); return; }

    // قبل أي كتابة: بنعرض بالظبط اللي هيتغيّر في كل ملف
    final preview = StringBuffer();
    for (final it in sel) {
      final ssh = '${it['protocol']}' == 'ssh';
      preview.write('• ${it['name']}\n   ${it['address']}:${it['port']} ← ${line.host}:${line.port}');
      if (ssh) preview.write('\n   اليوزر: ${it['sshUser'] ?? '-'} ← ${line.user}');
      if (ssh && line.fromLink && line.mode.isNotEmpty) preview.write('\n   الوضع: ${it['mode'] ?? '-'} ← ${line.mode}');
      if (ssh && line.fromLink && line.sni.isNotEmpty) preview.write('\n   الـ SNI: ${it['sni'] ?? '-'} ← ${line.sni}');
      preview.write('\n');
    }
    final go = await showCupertinoDialog<bool>(context: context, builder: (d) => CupertinoAlertDialog(
      title: Text('استبدال السيرفر في ${sel.length} ملف'),
      content: SizedBox(height: 300, child: SingleChildScrollView(child: Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Directionality(textDirection: TextDirection.rtl, child: Text(preview.toString(), style: const TextStyle(fontSize: 12))),
      ))),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
        CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('استبدل')),
      ],
    ));
    if (go != true) return;

    // بنحفظ القيم القديمة في الذاكرة عشان الرجوع
    _lastReplace
      ..clear()
      ..addAll([for (final it in sel) {'id': '${it['id']}', 'name': '${it['name']}', 'body': _withChanges(it, const {})}]);
    setState(() { _applying = true; _progress = '0/${sel.length}'; });
    final r = await _putAll(
      sel,
      (it) => _withChanges(it, _changesFor(it, line)),
      (it) => _savedProblem(it, line.host, '${line.port}', line.user,
          line.fromLink && line.mode.isNotEmpty ? line.mode : null,
          line.fromLink && line.sni.isNotEmpty ? line.sni : null),
    );
    // لو كل الطلبات فشلت مفيش حاجة اتغيّرت، فالرجوع مالوش معنى
    if (r.failed.length == sel.length) _lastReplace.clear();
    if (!mounted) return;
    setState(() { _applying = false; _progress = ''; });
    final done = sel.length - r.failed.length - r.notSaved.length;
    final out = StringBuffer();
    if (done > 0) out.write('استبدلت السيرفر في $done ملف، واتأكدت من الرد إن العنوان والبورت اتحدّثوا. الرجوع متاح تحت الخانة.');
    if (r.failed.isNotEmpty) {
      if (out.isNotEmpty) out.write('\n\n');
      out.write('${r.failed.length} ملف الطلب نفسه فشل:\n${r.failed.join('\n')}\nالسبب: السيرفر رفض الطلب. الحل: اتأكد إنك داخل بحساب أدمن والنت شغال، وجرّب تاني.');
    }
    if (r.notSaved.isNotEmpty) {
      if (out.isNotEmpty) out.write('\n\n');
      out.write('${r.notSaved.length} ملف السيرفر ما حفظش فيه:\n${r.notSaved.join('\n')}\n$_notSavedWhy');
    }
    if (out.isEmpty) out.write('مفيش حاجة اتغيّرت.');
    toast(context, out.toString());
  }

  /// بيرجّع القيم اللي كانت قبل آخر استبدال
  Future<void> _undoLast() async {
    if (_lastReplace.isEmpty) return;
    final jobs = [for (final e in _lastReplace) e];
    setState(() { _undoing = true; _progress = '0/${jobs.length}'; });
    final failed = <String>[];
    var n = 0;
    for (final e in jobs) {
      n++;
      try { await Api.put('/admin/configs/${e['id']}', e['body']); }
      catch (err) { failed.add('${e['name']}: ${errText(err)}'); }
      if (mounted) setState(() => _progress = '$n/${jobs.length}');
    }
    await load();
    if (!mounted) return;
    setState(() { _undoing = false; _progress = ''; if (failed.isEmpty) _lastReplace.clear(); });
    toast(context, failed.isEmpty
        ? 'رجعت القيم اللي كانت قبل الاستبدال.'
        : 'الرجوع ما كمّلش في ${failed.length} ملف:\n${failed.join('\n')}\nالسبب: السيرفر رفض الطلب. الحل: جرّب تاني.');
  }

  Future<void> form(String type, {Map<String, String> init = const {}, String note = '', Map? edit}) async {
    final ssh = type == 'ssh';
    final allKeys = ssh
        ? ['name', 'address', 'port', 'sshUser', 'sshPass', 'sni', 'payload', 'proxyHost', 'proxyPort']
        : ['name', 'protocol', 'address', 'port', 'uuid', 'host', 'sni', 'path', 'network', 'security', 'headerType',
           'method', 'password'];
    final defs = {'port': ssh ? '22' : '443', 'protocol': 'vless', 'path': '/', 'network': 'ws', 'proxyPort': '80'};
    // القيم اللي الخانات بتبدأ بيها: من اللينك المستورد، أو من الملف اللي بنعدّله
    final cur = <String, String>{...init};
    if (edit != null) {
      for (final k in allKeys) { cur[k] = '${edit[k] ?? ''}'; }
      cur['category'] = '${edit['category'] ?? ''}';
      cur['mode'] = '${edit['mode'] ?? ''}';
    }
    final keys = allKeys;
    final ctl = {for (final k in keys) k: TextEditingController(text: cur[k] ?? defs[k] ?? '')};
    String cat = (cur['category'] == 'company') ? 'company' : 'net';
    String mode = (cur['mode'] ?? '').isEmpty ? 'ssl' : cur['mode']!;
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => StatefulBuilder(builder: (_, set) => CupertinoAlertDialog(
      title: Text(edit != null ? 'تعديل: ${cur['name'] ?? ''}' : (ssh ? 'كونفج SSH جديد' : 'كونفج V2Ray جديد')),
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
    final changes = <String, dynamic>{
      for (final k in keys)
        k: shown.contains(k)
            ? ctl[k]!.text.trim()
            // حقل مش ظاهر في الشاشة: في التعديل بيفضل زي ما هو (ما نمسحوش بالغلط)
            : (edit != null ? '${edit[k] ?? ''}' : ''),
      'category': cat,
      'protocol': ssh ? 'ssh' : ctl['protocol']!.text.trim().toLowerCase(),
    };
    if (ssh) changes['mode'] = mode;
    if (edit == null && init['rawLink'] != null) changes['rawLink'] = init['rawLink']!;
    if ('${changes['name']}'.trim().isEmpty) changes['name'] = '${changes['protocol']} ${changes['address']}';
    // باسورد فاضي في التعديل ومفيش باسورد أصلاً: ما نبعتهوش عشان ما نمسحش حقل محفوظ في السيرفر
    if (edit != null && '${changes['sshPass']}'.isEmpty && '${edit['sshPass'] ?? ''}'.isEmpty) changes.remove('sshPass');
    try {
      if (edit == null) {
        await Api.post('/admin/configs', changes);
        await load();
      } else {
        await Api.put('/admin/configs/${edit['id']}', _withChanges(edit, changes));
        await load();
        final bad = _savedProblem(edit, '${changes['address']}', '${changes['port']}',
            ssh ? '${changes['sshUser']}' : null, ssh ? mode : null, null);
        if (mounted) {
          toast(context, bad == null
              ? 'اتحفظ التعديل، واتأكدت من الرد إن القيم الجديدة وصلت.'
              : 'التعديل ما اتحفظش في «${edit['name']}» ($bad).\n$_notSavedWhy');
        }
      }
    } catch (e) { if (mounted) toast(context, errText(e)); }
  }

  Future<void> importLink() async {
    final c = TextEditingController();
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => CupertinoAlertDialog(
      title: const Text('استيراد لينك'),
      content: Padding(padding: const EdgeInsets.only(top: 10), child: CupertinoTextField(controller: c, maxLines: 5, placeholder: 'vless:// vmess:// trojan:// ss:// ssh://')),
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

  // ---------- خانة السيرفر الواحد ----------
  Widget _pickRow(Map it) {
    final id = '${it['id']}';
    final on = _picked.contains(id);
    final busy = _applying || _undoing;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: busy ? null : () => setState(() => on ? _picked.remove(id) : _picked.add(id)),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(children: [
          Icon(on ? CupertinoIcons.check_mark_circled_solid : CupertinoIcons.circle, size: 20,
              color: on ? kAccent : CupertinoColors.systemGrey),
          const SizedBox(width: 8),
          Expanded(child: Text('${it['name']} (${it['protocol']})',
              maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13))),
          Directionality(
            textDirection: TextDirection.ltr,
            child: Text('${it['address']}:${it['port']}',
                style: const TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
          ),
        ]),
      ),
    );
  }

  Widget _lineCard() {
    final parsed = _parsed;
    final line = parsed?.line;
    final all = items.whereType<Map>().toList();
    final picked = all.where((it) => _picked.contains('${it['id']}')).toList();
    final sshPicked = picked.where((it) => '${it['protocol']}' == 'ssh').length;
    final busy = _applying || _undoing;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Text('تجديد السيرفر', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
        const Padding(padding: EdgeInsets.only(top: 4), child: Text(
            'الزق السطر كامل: host:port@user:pass — أو لينك ssh:// لو عايز تحدد الوضع والـ SNI كمان. بعدها اختار الملفات، والسيرفر القديم بيتشال والجديد بيتحط مكانه فيهم.',
            style: TextStyle(fontSize: 12, color: CupertinoColors.systemGrey))),
        const SizedBox(height: 10),
        CupertinoTextField(
          controller: _lineCtl,
          placeholder: '51.210.183.106:443@user:pass',
          placeholderStyle: const TextStyle(fontSize: 12),
          padding: const EdgeInsets.all(10),
          style: const TextStyle(fontSize: 13),
          minLines: 1, maxLines: 3,
          autocorrect: false, enableSuggestions: false,
          onChanged: (v) => setState(() => _parsed = v.trim().isEmpty ? null : parseServerLine(v)),
        ),
        if (parsed?.error != null)
          Padding(padding: const EdgeInsets.only(top: 8), child: Text(parsed!.error!, style: const TextStyle(fontSize: 12, color: kRed))),
        if (line != null) ...[
          const SizedBox(height: 10),
          Directionality(
            textDirection: TextDirection.ltr,
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(line.summary, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
            ),
          ),
          const Padding(padding: EdgeInsets.only(top: 6), child: Text(
              'بيتغيّر في الملفات المختارة: العنوان والبورت، واليوزر والباسورد في ملفات SSH. الاسم والـ Payload وأي حقل تاني بيفضل زي ما هو.',
              style: TextStyle(fontSize: 11.5, color: CupertinoColors.systemGrey))),
          if (line.fromLink)
            const Padding(padding: EdgeInsets.only(top: 2), child: Text(
                'واللينك ده بيحدد الوضع والـ SNI، فالاتنين هيتغيّروا كمان.',
                style: TextStyle(fontSize: 11.5, color: CupertinoColors.systemGrey))),
          if (parsed?.note != null)
            Padding(padding: const EdgeInsets.only(top: 4), child: Text(parsed!.note!, style: const TextStyle(fontSize: 11.5, color: kRed))),
        ],
        if (all.isNotEmpty) ...[
          const SizedBox(height: 12),
          Row(children: [
            const Expanded(child: Text('الملفات اللي السيرفر هيتغيّر فيها', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
            CupertinoButton(
              padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: const Size(0, 28),
              onPressed: busy ? null : () => setState(() { _picked.clear(); for (final it in all) { _picked.add('${it['id']}'); } }),
              child: const Text('الكل', style: TextStyle(fontSize: 12)),
            ),
            CupertinoButton(
              padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: const Size(0, 28),
              onPressed: busy ? null : () => setState(_picked.clear),
              child: const Text('مفيش', style: TextStyle(fontSize: 12)),
            ),
          ]),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: SingleChildScrollView(child: Column(children: [for (final it in all) _pickRow(it)])),
          ),
        ],
        const SizedBox(height: 10),
        CupertinoButton.filled(
          padding: const EdgeInsets.symmetric(vertical: 10),
          onPressed: (line == null || picked.isEmpty || busy) ? null : _applyLine,
          child: Text(
              _applying
                  ? 'بيتغيّر... $_progress'
                  : 'استبدل السيرفر في ${picked.length} ملف${sshPicked > 0 ? ' (منهم $sshPicked SSH)' : ''}',
              style: const TextStyle(fontSize: 13)),
        ),
        if (_lastReplace.isNotEmpty) Padding(
          padding: const EdgeInsets.only(top: 8),
          child: CupertinoButton(
            padding: const EdgeInsets.symmetric(vertical: 8),
            color: kField,
            onPressed: busy ? null : _undoLast,
            child: Text(_undoing ? 'بيرجّع... $_progress' : 'رجوع عن آخر استبدال (${_lastReplace.length} ملف)',
                style: const TextStyle(fontSize: 13)),
          ),
        ),
      ]),
    );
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
        const SizedBox(height: 10),
        _lineCard(),
        if (items.isEmpty) const Padding(padding: EdgeInsets.all(30), child: Center(child: Text('لا يوجد عناصر', style: TextStyle(color: CupertinoColors.systemGrey)))),
        CupertinoListSection.insetGrouped(header: const Text('الملفات'), children: [
          for (final it in items)
            Dismissible(
              key: ValueKey(it['id']), direction: DismissDirection.endToStart,
              background: Container(color: kRed, alignment: Alignment.centerLeft, padding: const EdgeInsets.only(left: 20), child: const Icon(CupertinoIcons.delete, color: CupertinoColors.white)),
              // مسحة بالغلط ما بتمسحش على طول، والفشل ما بيشيلش الصف من الشاشة
              confirmDismiss: (_) async {
                final ok = await showCupertinoDialog<bool>(
                  context: context,
                  builder: (d) => CupertinoAlertDialog(
                    title: Text('تحذف ${it['name']}؟'),
                    content: const Text('الحذف مفيش رجوع فيه، والمستخدمين اللي على الكونفج ده هيتأثروا.'),
                    actions: [
                      CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
                      CupertinoDialogAction(isDestructiveAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('احذف')),
                    ],
                  ),
                );
                if (ok != true) return false;
                try {
                  await Api.del('/admin/configs/${it['id']}');
                  return true;
                } catch (e) {
                  if (mounted) toast(context, 'مقدرتش أحذف: ${errText(e)}');
                  return false;
                }
              },
              onDismissed: (_) { load(); },
              child: CupertinoListTile(
                title: Text('${it['name']} (${it['protocol']})'),
                subtitle: Text('${it['category']} • ${it['address']}:${it['port']}${it['protocol'] == 'ssh' ? ' • ${it['mode'] ?? ''}' : ''} • ${tr('اضغط للنسخ')}', maxLines: 1, overflow: TextOverflow.ellipsis),
                onTap: () { Clipboard.setData(ClipboardData(text: '${it['link']}')); toast(context, 'تم نسخ لينك الكونفج'); },
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  // قلم التعديل: بيفتح نفس الملف بكل قيمه وبيحفظ فوقه
                  CupertinoButton(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(28, 28),
                    onPressed: () => form('${it['protocol']}' == 'ssh' ? 'ssh' : 'v2ray', edit: it is Map ? it : null),
                    child: const Icon(CupertinoIcons.pencil, size: 20, color: kAccent),
                  ),
                  CupertinoSwitch(value: it['enabled'] != false, onChanged: (v) async { await Api.put('/admin/configs/${it['id']}', {'enabled': v}); load(); }),
                ]),
              ),
            ),
        ]),
      ]);
}

class UsersTab extends StatefulWidget { const UsersTab({super.key}); @override State<UsersTab> createState() => _UsersTabState(); }
class _UsersTabState extends State<UsersTab> {
  List users = [];
  bool loading = true;
  String? err;
  // اللوحة كانت بتبني كل الأعضاء مرة واحدة (ListView عادي) — مع ألف عضو ده تجميد كامل.
  int shown = 50;
  bool get owner => Api.user?['isOwner'] == true;
  @override
  void initState() { super.initState(); load(); }
  // الفشل كان بيتبلع، فالقايمة الفاضية كانت بتبان كأن مفيش أعضاء خالص.
  Future<void> load() async {
    setState(() { loading = true; err = null; });
    try {
      final r = await Api.get('/admin/users');
      if (mounted) setState(() { users = r is List ? r : []; loading = false; });
    } catch (e) {
      if (mounted) setState(() { loading = false; err = errText(e); });
    }
  }
  Future<void> act(Future f) async { try { await f; load(); } catch (e) { if (mounted) toast(context, errText(e)); } }

  @override
  Widget build(BuildContext c) => ListView(children: [
        if (loading) const Padding(padding: EdgeInsets.all(24), child: Center(child: CupertinoActivityIndicator())),
        if (err != null)
          Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 0), child: Column(children: [
            Text(err!, textAlign: TextAlign.center, style: const TextStyle(fontSize: 13, color: kRed)),
            CupertinoButton(onPressed: load, child: const Text('جرّب تاني')),
          ])),
        CupertinoListSection.insetGrouped(header: Text('${users.length} ${tr('مستخدم')}'), children: [
          for (final u in users.take(shown))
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
        if (users.length > shown)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
            child: CupertinoButton(
              onPressed: () => setState(() => shown += 100),
              child: Text('عرض ${users.length - shown > 100 ? 100 : users.length - shown} كمان (${users.length - shown} متبقي)'),
            ),
          ),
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
  bool loading = true;
  String? err;
  @override
  void initState() { super.initState(); _load(); }

  /// تحميل الإعدادات. لو فشل، الشاشة ما تفتحش فاضية: الحفظ وقتها كان بيكتب
  /// قيم فاضية فوق الإعدادات الحقيقية (لوجو/إعلان/مسؤول الدردشة) — يعني ضياع بيانات.
  Future<void> _load() async {
    setState(() { loading = true; err = null; });
    try {
      final r = await Api.get('/announcement');
      if (!mounted) return;
      setState(() {
        logo.text = '${r['logo'] ?? ''}';
        ann.text = '${r['announcement'] ?? ''}';
        mod.text = '${r['chatModerator'] ?? ''}';
        chatOpen = r['chatOpen'] != false;
        loading = false;
      });
    } catch (e) {
      if (mounted) setState(() { loading = false; err = errText(e); });
    }
  }

  @override
  Widget build(BuildContext c) {
    if (loading) return const Center(child: CupertinoActivityIndicator(radius: 14));
    if (err != null) {
      return Center(child: Padding(padding: const EdgeInsets.all(24), child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(CupertinoIcons.exclamationmark_triangle_fill, color: kRed, size: 30),
        const SizedBox(height: 10),
        Text(err!, textAlign: TextAlign.center, style: const TextStyle(fontSize: 13)),
        const SizedBox(height: 14),
        CupertinoButton.filled(onPressed: _load, child: const Text('جرّب تاني')),
      ])));
    }
    return ListView(padding: const EdgeInsets.all(16), children: [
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
  bool loading = true;
  String? err;
  @override
  void initState() { super.initState(); _load(); }
  Future<void> _load() async {
    setState(() { loading = true; err = null; });
    try {
      final r = await Api.get('/notices');
      if (mounted) setState(() { items = r is List ? r : []; loading = false; });
    } catch (e) {
      if (mounted) setState(() { loading = false; err = errText(e); });
    }
  }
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
        if (loading) const Padding(padding: EdgeInsets.all(20), child: Center(child: CupertinoActivityIndicator())),
        if (err != null)
          Padding(padding: const EdgeInsets.only(bottom: 8), child: Column(children: [
            Text(err!, textAlign: TextAlign.center, style: const TextStyle(fontSize: 13, color: kRed)),
            CupertinoButton(onPressed: _load, child: const Text('جرّب تاني')),
          ])),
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

/// قايمة السكريبتات بقت من غير الكود (عشان أي مستخدم ما يقدرش يقراه)، فالكود
/// الكامل بيتجاب من /scripts/<id>/code وقت الحاجة بس — للأدمن. قبل كده الشاشة كانت
/// بتقرا `code` من القايمة، والسيرفر مبقاش بيبعته، فالعرض والنسخ والتعديل بيطلعوا فاضيين.
Future<Map> scriptWithCode(Map sc) async {
  if ('${sc['code'] ?? ''}'.trim().isNotEmpty) return sc;
  try {
    final r = await Api.get('/scripts/${sc['id']}/code', timeout: const Duration(seconds: 15));
    if (r is Map) return Map<String, dynamic>.from(r);
  } catch (_) {}
  return sc;
}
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
    // المستخدم العادي: السكريبت بيتشغّل على السيرفر والخرج بس هو اللي بيرجع.
    // قبل كده كان التطبيق بينزّل الكود ويشغّله محلياً — وده كان بيدي أي مستخدم
    // الكود كامل، عكس شرط صاحبه: «ميعرفش يشوف الكود». محلياً بقى للأدمن بس.
    if (!Api.isAdmin) return _runOnServer(sc);
    // الأدمن بياخد القايمة من غير كود؛ بنجيب الكود وقت التشغيل بس.
    var script = sc;
    if ('${sc['code'] ?? ''}'.isEmpty) {
      try {
        final r = await Api.get('/scripts/${sc['id']}/code', timeout: const Duration(seconds: 15));
        if (r is Map) script = Map<String, dynamic>.from(r);
      } catch (e) {
        if (mounted) toast(context, 'مقدرتش أحمّل الملف: $e');
        return;
      }
    }
    sc = script;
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

  /// تشغيل على السيرفر: بنبعت الـ id بس، والسيرفر بيشغّل الكود ويرجّع الخرج.
  /// الكود نفسه مش بيوصل للتطبيق في أي لحظة.
  Future<void> _runOnServer(Map sc) async {
    if (mounted) Navigator.of(context).push(CupertinoPageRoute(
        builder: (_) => ServerRunPage(id: '${sc['id']}', name: '${sc['name'] ?? ''}')));
  }

  Future<void> _open(Map sc) async {
    // المستخدم العادي بيشغّل بس. قراءة الكود ونسخه للأدمن — ده اللي اتطلب بالحرف:
    // «يشغّلوا الملفات، ما يقروهاش».
    final r = await sheet<String>(context, '${sc['name']}', [
      const MapEntry('تشغيل', 'run'),
      if (Api.isAdmin) const MapEntry('عرض الكود', 'view'),
      if (Api.isAdmin) const MapEntry('نسخ الكود', 'copy'),
    ]);
    if (r == 'run') { await _run(sc); return; }
    if (r != 'view' && r != 'copy') return;
    final full = await scriptWithCode(sc);
    if (!mounted) return;
    if ('${full['code'] ?? ''}'.trim().isEmpty) { toast(context, 'مقدرتش أحمّل الكود من السيرفر'); return; }
    if (r == 'copy') { await Clipboard.setData(ClipboardData(text: '${full['code'] ?? ''}')); if (mounted) toast(context, 'اتنسخ الكود'); }
    else if (r == 'view' && mounted) {
      showCupertinoDialog(context: context, builder: (d) => CupertinoAlertDialog(
        title: Text('${full['name'] ?? sc['name']}'),
        content: SizedBox(height: 320, child: SingleChildScrollView(child: Padding(padding: const EdgeInsets.only(top: 8), child: Text('${full['code'] ?? ''}', textAlign: TextAlign.left, style: const TextStyle(fontSize: 11, fontFamily: 'monospace'))))),
        actions: [CupertinoDialogAction(onPressed: () => Navigator.pop(d), child: const Text('إغلاق'))]));
    }
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: const CupertinoNavigationBar(middle: Row(mainAxisSize: MainAxisSize.min, children: [PythonLogo(size: 20), SizedBox(width: 8), Text('بايثون')])),
        child: SafeArea(child: CustomScrollView(slivers: [
          CupertinoSliverRefreshControl(onRefresh: _load),
          SliverToBoxAdapter(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            // سطر تعريفي: زر المراجعة بالـ AI جوه المحرر مش على الشاشة دي،
            // فأحمد سأل «فين بتاعت تصحيح الأخطاء» وهو واقف هنا. السطر ده بيقولها.
            Container(
              margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: kAccent.withOpacity(.12),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: kAccent.withOpacity(.45)),
              ),
              child: Row(children: [
                const Icon(CupertinoIcons.sparkles, color: kAccent, size: 20),
                const SizedBox(width: 10),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('مراجعة الكود بالـ AI', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                  const Text('افتح أي سكريبت، وبعدين دوس أيقونة ✨ اللي جانب زر التشغيل ▶ فوق — بتقرا الكود وتقول الأخطاء والثغرات والإصلاح.',
                      style: TextStyle(fontSize: 11, color: CupertinoColors.systemGrey)),
                  const SizedBox(height: 4),
                  GestureDetector(
                    onTap: () => Navigator.of(context).push(CupertinoPageRoute(
                        builder: (_) => const PyIdePage(name: 'review.py', code: ''))),
                    child: const Text('افتح محرر فاضي وجرّب', style: TextStyle(fontSize: 12, color: kAccent, fontWeight: FontWeight.w600)),
                  ),
                ])),
              ]),
            ),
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
  final inputCtl = TextEditingController();   // سطر الإدخال وقت التشغيل
  final inputFocus = FocusNode();
  final outScroll = ScrollController();
  String? id;
  String out = '';
  int seq = 0;
  bool running = false, starting = false, done = true, dirty = false;
  bool aiBusy = false;
  dynamic exitCode;
  String? fatal;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    code.addListener(() { if (!dirty) setState(() => dirty = true); });
    // سكريبت كان شغال وسيبنا الشاشة: بنرجع نمسك فيه بدل ما يفضل شغال ومش باين.
    _reattach();
  }

  Future<void> _reattach() async {
    final saved = await Api.prefGet('py_run:${widget.name}');
    if (saved == null || saved.isEmpty || !mounted) return;
    id = saved;
    setState(() { running = true; done = false; starting = false; });
    timer = Timer.periodic(const Duration(milliseconds: 250), (_) => _poll());
  }

  /// سطر بنكتبه للسكريبت اللي شغال (input() في بايثون بيقراه).
  Future<void> _send() async {
    final t = inputCtl.text;
    if (id == null || t.trim().isEmpty) return;
    inputCtl.clear();
    setState(() => out += '$t\n');
    try { await ch.invokeMethod('pySend', {'id': id, 'text': t}); } catch (_) {}
    if (outScroll.hasClients) outScroll.jumpTo(outScroll.position.maxScrollExtent);
  }

  @override
  void dispose() {
    // مش بنوقف السكريبت لما نسيب الشاشة — بيفضل شغال لحد ما المستخدم يوقفه بنفسه.
    timer?.cancel();
    code.dispose(); inputCtl.dispose(); inputFocus.dispose(); outScroll.dispose();
    super.dispose();
  }

  /// مراجعة الكود بالـ AI: المفتاح على السيرفر بس، والتطبيق بيبعت الكود ويستقبل المراجعة.
  /// الميزة محتاجة AI_BASE_URL/AI_API_KEY في إعدادات السيرفر، ولو مش متظبطة بتقولها صريحة.
  Future<void> _aiReview() async {
    if (code.text.trim().length < 10) { toast(context, 'اكتب كود الأول'); return; }
    setState(() => aiBusy = true);
    try {
      final r = await Api.post('/ai/review', {'code': code.text, 'lang': 'python'}, const Duration(seconds: 120));
      final text = '${r['text'] ?? ''}';
      if (!mounted) return;
      if (text.trim().isEmpty) { toast(context, 'المراجعة رجعت فاضية، جرّب تاني'); return; }
      await showCupertinoModalPopup<void>(
        context: context,
        builder: (ctx) => Container(
          height: MediaQuery.of(ctx).size.height * .7,
          decoration: const BoxDecoration(color: Color(0xFF111111), borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
          child: SafeArea(child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 6),
              child: Row(children: [
                const Icon(CupertinoIcons.sparkles, color: kAccent, size: 18),
                const SizedBox(width: 8),
                const Expanded(child: Text('مراجعة الكود', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700))),
                CupertinoButton(
                  padding: EdgeInsets.zero,
                  onPressed: () { Clipboard.setData(ClipboardData(text: text)); toast(context, 'اتنسخت'); },
                  child: const Icon(CupertinoIcons.doc_on_doc, size: 20),
                ),
                CupertinoButton(padding: EdgeInsets.zero, onPressed: () => Navigator.pop(ctx), child: const Icon(CupertinoIcons.xmark_circle_fill, size: 22, color: CupertinoColors.systemGrey)),
              ]),
            ),
            Expanded(child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Text(text, style: const TextStyle(fontSize: 14, height: 1.6)),
            )),
          ])),
        ),
      );
    } catch (e) {
      if (mounted) {
        final msg = '$e';
        toast(context, msg.contains('ai_not_configured')
            ? 'المراجعة بالـ AI مش متظبطة على السيرفر بعد (محتاجة مفتاح)'
            : errText(e));
      }
    }
    if (mounted) setState(() => aiBusy = false);
  }

  Future<void> _run() async {
    if (code.text.trim().isEmpty) { toast(context, 'اكتب كود بايثون الأول'); return; }
    timer?.cancel();
    setState(() { out = ''; seq = 0; done = false; starting = true; running = true; exitCode = null; fatal = null; });
    await _save(silent: true);
    try {
      final r = await ch.invokeMethod('pyStart', {'name': widget.name, 'code': code.text, 'req': ''});
      id = '$r';
      await Api.prefSet('py_run:${widget.name}', id!);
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
        if (fin) { try { await Api.prefSet('py_run:${widget.name}', ''); } catch (_) {} }
        if (fin) timer?.cancel();
        WidgetsBinding.instance.addPostFrameCallback((_) { if (outScroll.hasClients) outScroll.jumpTo(outScroll.position.maxScrollExtent); });
      }
    } catch (_) {} finally { _polling = false; }
  }

  Future<void> _stop() async {
    if (id != null) { try { await ch.invokeMethod('pyStop', {'id': id}); } catch (_) {} }
    try { await Api.prefSet('py_run:${widget.name}', ''); } catch (_) {}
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
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            CupertinoButton(
              padding: EdgeInsets.zero,
              onPressed: aiBusy ? null : _aiReview,
              child: aiBusy
                  ? const CupertinoActivityIndicator(radius: 9)
                  : const Icon(CupertinoIcons.sparkles, size: 24, color: kAccent),
            ),
            const SizedBox(width: 10),
            CupertinoButton(
              padding: EdgeInsets.zero,
              onPressed: running ? _stop : _run,
              child: Icon(running ? CupertinoIcons.stop_circle_fill : CupertinoIcons.play_circle_fill, size: 30, color: running ? kRed : kGreen)),
          ]),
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
          // سطر الإدخال: بايثون بيسأل (input) والمستخدم بيرد من هنا وهو شغال
          if (running && !done) Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
            child: Row(children: [
              Expanded(child: CupertinoTextField(
                controller: inputCtl, focusNode: inputFocus,
                placeholder: 'اكتب هنا وسيب السكريبت يقرا (Enter)',
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                padding: const EdgeInsets.all(9),
                onSubmitted: (_) => _send(),
                decoration: BoxDecoration(color: const Color(0xFF141821), borderRadius: BorderRadius.circular(10), border: Border.all(color: const Color(0xFF232B3B))),
              )),
              const SizedBox(width: 6),
              CupertinoButton(padding: const EdgeInsets.all(8), onPressed: _send, child: const Icon(CupertinoIcons.arrow_up_circle_fill, size: 26, color: kAccent)),
            ])),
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
          if (fin) { done = true; exitCode = d['exit']; report = (d['report'] is List) ? (d['report'] as List) : []; }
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
  // ملاحظة توضيحية: تاب «بايثون» في الشريط السفلي بيشغّل بايثون على التليفون نفسه،
  // وده تاب تاني خالص — سكريبتات بتتخزن وتشتغل على السيرفر لكل المستخدمين.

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
              CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.pencil, color: kAccent), onPressed: () async {
                final full = await scriptWithCode(sc);
                if (!mounted) return;
                if ('${full['code'] ?? ''}'.trim().isEmpty) { toast(context, 'مقدرتش أحمّل الكود من السيرفر'); return; }
                setState(() {
                  editId = '${full['id']}'; name.text = '${full['name']}'; desc.text = '${full['desc'] ?? ''}'; req.text = '${full['req'] ?? ''}'; code.text = '${full['code'] ?? ''}';
                });
              }),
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
  '1.1.1.1': 'Cloudflare  1.1.1.1',
  '8.8.8.8': 'Google  8.8.8.8',
  '9.9.9.9': 'Quad9  9.9.9.9',
  '94.140.14.14': 'AdGuard  94.140.14.14',
};

class PrefsExtras extends StatefulWidget { const PrefsExtras({super.key}); @override State<PrefsExtras> createState() => _PrefsExtrasState(); }
class _PrefsExtrasState extends State<PrefsExtras> {
  bool auto = false, compress = true, tdns = true;
  String dns = '1.1.1.1';
  @override
  void initState() { super.initState(); _init(); }
  Future<void> _init() async {
    final a = await Api.prefGet('auto'), d = await Api.prefGet('dns'), cp = await Api.prefGet('compress'), td = await Api.prefGet('tdns');
    if (mounted) setState(() { auto = a == '1'; compress = cp != '0'; tdns = td != '0'; if (d != null && kDnsOptions.containsKey(d)) dns = d; });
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
            subtitle: const Text('بيحل الأسماء من خلال النفق بالـ DNS اللي اخترته بدل DNS السيرفر البطيء. بيحسّن الاتصال لو الطلبات بتتأخر.'),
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
            additionalInfo: Text(kShownBuild > 0 ? 'بناء $kShownBuild' : 'نسخة تجريبية'),
          ),
          CupertinoListTile(
            leading: const Icon(CupertinoIcons.share, color: kAccent),
            title: const Text('شارك التطبيق'),
            subtitle: const Text('انسخ رابط التحميل وابعته لأي حد'),
            trailing: const CupertinoListTileChevron(),
            onTap: () async {
              final link = 'https://shadow-backend-ten.vercel.app/get';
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
  final RepairHost? repairHost;
  const PrefsPage({super.key, this.repairHost});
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
        if (repairHost != null)
          CupertinoListSection.insetGrouped(header: const Text('الاتصال'), children: [
            CupertinoListTile(
              leading: const Icon(CupertinoIcons.wrench_fill, color: kAccent),
              title: const Text('الإصلاح الذاتي'),
              subtitle: const Text('يفحص كل سيرفر على مراحل ويختار أسرع واحد شغال'),
              trailing: const CupertinoListTileChevron(),
              onTap: () => Navigator.of(c).push(CupertinoPageRoute(builder: (_) => RepairPage(host: repairHost!))),
            ),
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

/// رسم بياني صغير للسرعة: خطين (تنزيل ورفع) بيتحركوا مع كل عيّنة.
/// مش بيقيس حاجة بنفسه — بيرسم اللي _sample جمعه من عدادات النفق.
class TrafficGraph extends CustomPainter {
  TrafficGraph(this.down, this.up);
  final List<double> down;
  final List<double> up;

  @override
  void paint(Canvas c, Size size) {
    final bg = Paint()..color = const Color(0xFF0E0E0E);
    final r = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(8));
    c.drawRRect(r, bg);
    var max = 1.0;
    for (final v in [...down, ...up]) {
      if (v > max) max = v;
    }
    void line(List<double> pts, Color col) {
      if (pts.length < 2) return;
      final p = Paint()
        ..color = col
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..strokeCap = StrokeCap.round;
      final path = Path();
      final dx = size.width / (pts.length - 1);
      for (var i = 0; i < pts.length; i++) {
        final x = i * dx;
        final y = size.height - (pts[i] / max) * (size.height - 6) - 3;
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      c.drawPath(path, p);
    }
    line(down, kGreen);
    line(up, kAccent);
  }

  @override
  bool shouldRepaint(covariant TrafficGraph old) {
    if (old.down.length != down.length || old.up.length != up.length) return true;
    for (var i = 0; i < down.length; i++) {
      if (old.down[i] != down[i] || old.up[i] != up[i]) return true;
    }
    return false;
  }
}

/// تنفيذ [RepairHost] فوق حالة صفحة الاتصال: نفس الاتصال الحقيقي، مفيش نسخة تانية.
class _RepairHostImpl implements RepairHost {
  final _ConnectPageState s;
  _RepairHostImpl(this.s);

  @override
  Future<List<Map>> candidates() async {
    final drops = await s._dropCounts();
    final l = s.configs.whereType<Map>().where((c) => '${c['link'] ?? ''}'.isNotEmpty).toList()
      ..sort((a, b) => (drops['${a['id']}'] ?? 0).compareTo(drops['${b['id']}'] ?? 0));
    return l;
  }

  @override
  bool get connected => s.connected;

  @override
  Object? get activeId => s.cfg?['id'];

  @override
  Future<RepairTry> probe(Map c, void Function(String) onStep) async {
    final name = '${c['name'] ?? c['address'] ?? ''}';
    onStep('بيفحص $name…');
    final sw = Stopwatch()..start();
    try {
      final r = await _ConnectPageState.ch
          .invokeMethod('diagnose', {'link': '${c['link'] ?? ''}'})
          .timeout(const Duration(seconds: 120));
      sw.stop();
      final m = r is Map ? r : const {};
      final stages = m['stages'] is List ? m['stages'] as List : const [];
      final buf = <String>[];
      for (final st in stages) {
        if (st is Map) {
          final ms = st['ms'] is int ? st['ms'] as int : 0;
          buf.add('${st['name']} ${st['ok'] == true ? '✓' : '✗'}${ms > 0 ? ' ${ms}ms' : ''}');
        }
      }
      final ms = m['ms'] is int ? m['ms'] as int : sw.elapsedMilliseconds;
      return RepairTry(
        cfg: c,
        ok: m['ok'] == true,
        ms: ms,
        stagesLine: buf.join(' · '),
        line: '${m['line'] ?? ''}',
        failedAt: '${m['stage'] ?? ''}',
      );
    } on MissingPluginException {
      return RepairTry(cfg: c, ok: false, ms: 0, line: 'الفحص مش مدعوم في النسخة دي (محرك الفحص مش موجود).');
    } catch (e) {
      return RepairTry(cfg: c, ok: false, ms: sw.elapsedMilliseconds, line: 'الفحص وقع: ${errText(e)}');
    }
  }

  @override
  Future<void> apply(Map c) async {
    if (s.mounted) s.setState(() => s.cfg = c);
    await Api.cacheSet('last_cfg', c['id']);
  }

  @override
  Future<void> reconnect() async {
    final gen = ++s.connGen;
    if (s.mounted) s.setState(() { s.busy = true; s.stage = 'إعادة الاتصال...'; });
    try { await _ConnectPageState.ch.invokeMethod('disconnect'); } catch (_) {}
    s._set(false);
    s._userDisconnected = false;
    await s._connectWithFailover(gen);
    if (s.mounted && gen == s.connGen) s.setState(() { s.busy = false; s.stage = ''; });
  }
}

/// شاشة تشغيل سكريبت مشترك على السيرفر: بتطلب من السيرفر يشغّله وبتعرض الخرج بس.
class ServerRunPage extends StatefulWidget {
  const ServerRunPage({super.key, required this.id, required this.name});
  final String id;
  final String name;
  @override
  State<ServerRunPage> createState() => _ServerRunPageState();
}

class _ServerRunPageState extends State<ServerRunPage> {
  String out = '';
  bool busy = true;
  String? err;
  String? runId;
  int seq = 0;
  List report = [];
  Timer? _timer;
  bool _polling = false;

  @override
  void initState() { super.initState(); _go(); }

  @override
  void dispose() { _timer?.cancel(); super.dispose(); }

  Future<void> _go() async {
    _timer?.cancel(); _timer = null;
    setState(() { busy = true; err = null; out = ''; report = []; seq = 0; runId = null; });
    try {
      final r = await Api.post('/scripts/${widget.id}/run', {}, const Duration(seconds: 60));
      if (!mounted) return;
      final m = (r is Map) ? r : const {};
      final id = '${m['id'] ?? ''}';
      // السيرفر بيرجّع رقم تشغيل والخرج بيتبني على مراحل، أو بيرجّع الخرج جاهز.
      // بنقبل الشكلين بدل ما نفترض واحد منهم ونقول «(مفيش خرج)» وهو شغال.
      if (id.isNotEmpty && !m.containsKey('out')) {
        runId = id;
        _timer = Timer.periodic(const Duration(milliseconds: 600), (_) => _poll());
        await _poll();
        return;
      }
      final o = '${m['out'] ?? ''}';
      final ex = m['exit'];
      final to = m['timedOut'] == true;
      setState(() {
        out = o.isEmpty ? '(مفيش خرج)' : o;
        if (to) err = 'اتوقف بعد المهلة — السكريبت أخد وقت أطول من المسموح على السيرفر.';
        else if (ex is int && ex != 0) err = 'السكريبت خرج بكود $ex.';
        busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() { busy = false; err = Api.isNetworkError(e) ? 'مفيش اتصال.' : errText(e); });
    }
  }

  /// التشغيل لما يكون غير متزامن: بنسأل /scripts/run/<id>?since= لحد ما يخلص.
  Future<void> _poll() async {
    if (_polling || runId == null || !mounted) return;
    _polling = true;
    try {
      final r = await Api.get('/scripts/run/$runId?since=$seq', timeout: const Duration(seconds: 20));
      if (!mounted || r is! Map) return;
      final t = '${r['text'] ?? ''}';
      final fin = r['done'] == true;
      setState(() {
        if (t.isNotEmpty) out += t;
        seq = (r['seq'] is num) ? (r['seq'] as num).toInt() : seq + t.length;
        if (fin) {
          busy = false;
          report = r['report'] is List ? r['report'] as List : [];
          final ex = r['exit'];
          if (ex is int && ex != 0) err = 'السكريبت خرج بكود $ex.';
        }
      });
      if (fin) { _timer?.cancel(); _timer = null; }
    } catch (_) {
      // الشبكة قطعت مؤقتاً: منلغيش التشغيل، الفحص الجاي بيكمّل
    } finally { _polling = false; }
  }

  @override
  Widget build(BuildContext context) {
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: busy ? null : _go,
          child: const Text('تاني'),
        ),
      ),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (err != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(err!, style: const TextStyle(fontSize: 13, color: CupertinoColors.systemRed)),
              ),
            for (final e in report.whereType<Map>())
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text('• ${e['msg'] ?? ''}',
                    style: TextStyle(fontSize: 12,
                        color: e['t'] == 'error' ? kRed : (e['t'] == 'ok' ? kGreen : CupertinoColors.systemGrey))),
              ),
            Expanded(
              child: busy && out.isEmpty
                  ? const Center(child: CupertinoActivityIndicator())
                  : SingleChildScrollView(
                      child: Directionality(
                        textDirection: TextDirection.ltr,
                        child: Text(
                          out.isEmpty ? (busy ? 'بيشتغل...' : '(مفيش خرج)') : out,
                          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                        ),
                      ),
                    ),
            ),
          ]),
        ),
      ),
    );
  }
}
