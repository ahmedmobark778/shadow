import 'dart:async';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'api.dart';

const kAccent = Color(0xFF0A84FF);
const kGreen = Color(0xFF30D158);
const kRed = Color(0xFFFF453A);
const kCard = Color(0xFF1C1C1E);

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Api.load();
  runApp(const ShadowApp());
}

class ShadowApp extends StatelessWidget {
  const ShadowApp({super.key});
  @override
  Widget build(BuildContext c) => CupertinoApp(
        title: 'Shadow Terminal Plus',
        debugShowCheckedModeBanner: false,
        theme: const CupertinoThemeData(brightness: Brightness.dark, primaryColor: kAccent),
        builder: (ctx, child) => Directionality(textDirection: TextDirection.rtl, child: child!),
        home: const Splash(),
      );
}

// ---------- helpers ----------
Future<void> toast(BuildContext c, String m) => showCupertinoDialog(
    context: c,
    builder: (d) => CupertinoAlertDialog(
        content: Text(m), actions: [CupertinoDialogAction(child: const Text('حسناً'), onPressed: () => Navigator.pop(d))]));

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
  Widget build(BuildContext c) => const CupertinoPageScaffold(child: Center(child: CupertinoActivityIndicator(radius: 16)));
}

// ---------- Login ----------
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final url = TextEditingController(text: Api.base);
  bool busy = false;
  Timer? timer;

  void _done(Map r) {
    Api.token = r['token'];
    Api.user = Map<String, dynamic>.from(r['user']);
    Api.save();
    timer?.cancel();
    Navigator.pushReplacement(context, CupertinoPageRoute(builder: (_) => const HomePage()));
  }

  Future<void> telegram() async {
    Api.base = url.text.trim();
    setState(() => busy = true);
    try {
      final s = await Api.post('/auth/start');
      await launchUrl(Uri.parse(s['botLink']), mode: LaunchMode.externalApplication);
      timer = Timer.periodic(const Duration(seconds: 2), (t) async {
        try {
          final r = await Api.get('/auth/status/${s['code']}');
          if (r['verified'] == true) _done(r);
        } catch (e) {
          t.cancel();
          if (mounted) { setState(() => busy = false); toast(context, 'فشل التحقق: $e'); }
        }
      });
    } catch (e) {
      setState(() => busy = false);
      toast(context, 'خطأ: $e');
    }
  }

  Future<void> adminLogin() async {
    Api.base = url.text.trim();
    final u = TextEditingController(), p = TextEditingController();
    final ok = await showCupertinoDialog<bool>(context: context, builder: (d) => CupertinoAlertDialog(
      title: const Text('دخول الأدمين'),
      content: Column(children: [
        const SizedBox(height: 10),
        CupertinoTextField(controller: u, placeholder: 'اليوزر'),
        const SizedBox(height: 8),
        CupertinoTextField(controller: p, placeholder: 'الباسورد', obscureText: true),
      ]),
      actions: [
        CupertinoDialogAction(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
        CupertinoDialogAction(isDefaultAction: true, onPressed: () => Navigator.pop(d, true), child: const Text('دخول')),
      ],
    ));
    if (ok != true) return;
    try { _done(await Api.post('/auth/admin-login', {'username': u.text.trim(), 'password': p.text})); }
    catch (e) { if (mounted) toast(context, 'فشل الدخول: $e'); }
  }

  @override
  void dispose() { timer?.cancel(); super.dispose(); }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        child: SafeArea(
          child: ListView(padding: const EdgeInsets.all(24), children: [
            const SizedBox(height: 40),
            Center(child: Container(
              width: 96, height: 96,
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(24),
                  gradient: const LinearGradient(colors: [Color(0xFF5E5CE6), kAccent], begin: Alignment.topLeft, end: Alignment.bottomRight)),
              child: const Icon(CupertinoIcons.shield_lefthalf_fill, size: 54, color: CupertinoColors.white),
            )),
            const SizedBox(height: 16),
            const Center(child: Text('Shadow Terminal Plus', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w700))),
            const SizedBox(height: 4),
            const Center(child: Text('اتصال آمن وسريع', style: TextStyle(color: CupertinoColors.systemGrey))),
            const SizedBox(height: 32),
            CupertinoTextField(controller: url, placeholder: 'عنوان السيرفر (API)', padding: const EdgeInsets.all(14),
                prefix: const Padding(padding: EdgeInsets.only(right: 12), child: Icon(CupertinoIcons.globe, color: CupertinoColors.systemGrey))),
            const SizedBox(height: 16),
            CupertinoButton.filled(
                onPressed: busy ? null : telegram,
                child: busy
                    ? const Row(mainAxisAlignment: MainAxisAlignment.center, children: [CupertinoActivityIndicator(), SizedBox(width: 10), Text('في انتظار تليجرام...')])
                    : const Text('تحقق عبر تليجرام')),
            const SizedBox(height: 12),
            CupertinoButton(onPressed: adminLogin, child: const Text('دخول الأدمين')),
          ]),
        ),
      );
}

// ---------- Home (Tab bar) ----------
class HomePage extends StatelessWidget {
  const HomePage({super.key});
  @override
  Widget build(BuildContext c) => CupertinoTabScaffold(
        tabBar: CupertinoTabBar(items: [
          const BottomNavigationBarItem(icon: Icon(CupertinoIcons.power), label: 'اتصال'),
          const BottomNavigationBarItem(icon: Icon(CupertinoIcons.chat_bubble_2_fill), label: 'الدردشة'),
          if (Api.isAdmin) const BottomNavigationBarItem(icon: Icon(CupertinoIcons.gear_alt_fill), label: 'الأدمين'),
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

  @override
  void initState() { super.initState(); load(); }
  @override
  void dispose() { tick?.cancel(); super.dispose(); }

  List get _filtered => srv == null
      ? configs
      : configs.where((c) => c['serverId'] == null || c['serverId'] == '' || c['serverId'] == srv!['id']).toList();

  Future<void> load() async {
    try {
      final r = await Future.wait([Api.get('/configs'), Api.get('/servers'), Api.get('/announcement')]);
      setState(() {
        configs = r[0]; servers = r[1]; ann = (r[2]['announcement'] ?? '').toString();
        srv = servers.isNotEmpty ? servers.first : null;
        cfg = _filtered.isNotEmpty ? _filtered.first : null;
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
        middle: const Text('Shadow Terminal'),
        trailing: CupertinoButton(padding: EdgeInsets.zero, child: const Icon(CupertinoIcons.square_arrow_left),
            onPressed: () { Api.token = null; Api.save(); Navigator.of(context, rootNavigator: true).pushReplacement(CupertinoPageRoute(builder: (_) => const LoginPage())); }),
      ),
      child: SafeArea(child: CustomScrollView(slivers: [
        CupertinoSliverRefreshControl(onRefresh: load),
        SliverList(delegate: SliverChildListDelegate([
          if (ann.isNotEmpty) card(Row(children: [const Icon(CupertinoIcons.speaker_2_fill, color: kAccent), const SizedBox(width: 10), Expanded(child: Text(ann))])),
          CupertinoListSection.insetGrouped(children: [
            _row(CupertinoIcons.doc_text, 'الملف', cfg?['name'] ?? 'اختر', connected || _filtered.isEmpty ? null : () async {
              final r = await sheet<Map>(context, 'اختر الملف', [for (final x in _filtered) MapEntry('${x['name']} • ${x['category'] ?? ''}', x as Map)]);
              if (r != null) setState(() => cfg = r);
            }),
            _row(CupertinoIcons.cloud, 'السيرفرات', srv?['name'] ?? 'اختر', connected || servers.isEmpty ? null : () async {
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
          Center(child: Text(connected ? 'متصل  •  ${fmt(sw.elapsed)}' : 'غير متصل',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: connected ? kGreen : CupertinoColors.systemGrey))),
        ])),
      ])),
    );
  }
}

// ---------- Chat ----------
class ChatPage extends StatefulWidget {
  const ChatPage({super.key});
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  List msgs = [];
  final t = TextEditingController();
  Timer? timer;
  @override
  void initState() { super.initState(); load(); timer = Timer.periodic(const Duration(seconds: 4), (_) => load()); }
  @override
  void dispose() { timer?.cancel(); super.dispose(); }
  Future<void> load() async { try { final r = await Api.get('/chat'); if (mounted) setState(() => msgs = r); } catch (_) {} }
  Future<void> send() async {
    final m = t.text.trim(); if (m.isEmpty) return; t.clear();
    try { await Api.post('/chat', {'text': m}); load(); } catch (e) { if (mounted) toast(context, '$e'); }
  }

  @override
  Widget build(BuildContext c) => CupertinoPageScaffold(
        navigationBar: const CupertinoNavigationBar(middle: Text('الدردشة')),
        child: SafeArea(child: Column(children: [
          Expanded(child: ListView.builder(
            reverse: true, padding: const EdgeInsets.all(12), itemCount: msgs.length,
            itemBuilder: (_, i) {
              final m = msgs[msgs.length - 1 - i];
              final mine = m['userId'] == Api.user?['id'];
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
                      Text(m['text'], style: const TextStyle(fontSize: 16)),
                    ]),
                  ),
                ),
              );
            },
          )),
          Container(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 8), color: kCard,
            child: Row(children: [
              Expanded(child: CupertinoTextField(controller: t, placeholder: 'اكتب رسالة...', onSubmitted: (_) => send(),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10), decoration: BoxDecoration(color: const Color(0xFF2C2C2E), borderRadius: BorderRadius.circular(20)))),
              CupertinoButton(padding: const EdgeInsets.only(right: 8), onPressed: send, child: const Icon(CupertinoIcons.arrow_up_circle_fill, size: 34)),
            ]),
          ),
        ])),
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
    final pages = <Widget>[
      const StatsTab(), const ConfigsTab(), const ServersTab(), const UsersTab(), const SettingsTab(),
    ];
    return CupertinoPageScaffold(
      navigationBar: const CupertinoNavigationBar(middle: Text('لوحة الأدمين')),
      child: SafeArea(child: Column(children: [
        Padding(padding: const EdgeInsets.all(12), child: CupertinoSlidingSegmentedControl<int>(
          groupValue: tab, onValueChanged: (v) => setState(() => tab = v ?? 0),
          children: const {
            0: Text('إحصاء', style: TextStyle(fontSize: 12)), 1: Text('كونفج', style: TextStyle(fontSize: 12)),
            2: Text('سيرفر', style: TextStyle(fontSize: 12)), 3: Text('أعضاء', style: TextStyle(fontSize: 12)),
            4: Text('إعدادات', style: TextStyle(fontSize: 12)),
          },
        )),
        Expanded(child: KeyedSubtree(key: ValueKey(tab), child: pages[tab])),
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
        for (final f in widget.fields) Padding(padding: const EdgeInsets.only(top: 8), child: CupertinoTextField(controller: ctl[f[0]], placeholder: f[1])),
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

class ConfigsTab extends StatelessWidget {
  const ConfigsTab({super.key});
  @override
  Widget build(BuildContext c) => CrudList(
        path: '/admin/configs', addLabel: 'كونفج جديد', copyLink: true,
        title: (m) => '${m['name']} (${m['protocol']})',
        sub: (m) => '${m['category']} • ${m['address']}:${m['port']} • اضغط للنسخ',
        dropdownKey: 'category', dropdownValues: const ['net', 'games', 'company'],
        fields: const [
          ['name', 'اسم الملف', ''], ['protocol', 'vless / vmess / trojan', 'vless'],
          ['address', 'عنوان السيرفر', ''], ['port', 'البورت', '443'], ['uuid', 'UUID / كلمة السر', ''],
          ['host', 'الهوست (شركة)', ''], ['sni', 'SNI', ''], ['path', 'Path', '/'], ['network', 'ws / tcp / grpc', 'ws'],
          ['serverId', 'serverId (اختياري)', ''], ['rawLink', 'أو الصق لينك جاهز', ''],
        ],
      );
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
  @override
  void initState() { super.initState(); load(); }
  Future<void> load() async { try { final r = await Api.get('/admin/users'); if (mounted) setState(() => users = r); } catch (_) {} }
  Future<void> act(String id, String a, [Map? b]) async { try { await Api.post('/admin/users/$id/$a', b); load(); } catch (e) { toast(context, '$e'); } }

  @override
  Widget build(BuildContext c) => ListView(children: [
        CupertinoListSection.insetGrouped(header: Text('${users.length} مستخدم'), children: [
          for (final u in users)
            CupertinoListTile(
              leading: Icon(u['role'] == 'admin' ? CupertinoIcons.star_circle_fill : CupertinoIcons.person_circle, color: u['role'] == 'admin' ? CupertinoColors.systemYellow : kAccent),
              title: Text('${u['name']}'),
              subtitle: Text(u['banUntil'] == null ? 'نشط' : (u['banUntil'] == 'perm' ? 'محظور دائم' : 'محظور مؤقت')),
              additionalInfo: Text('${u['id']}'.substring(0, 6)),
              trailing: const CupertinoListTileChevron(),
              onTap: () async {
                final v = await sheet<String>(context, '${u['name']}', const [
                  MapEntry('رفع أدمين', 'admin'), MapEntry('إزالة أدمين', 'user'), MapEntry('حظر 24 ساعة', 'ban1'),
                  MapEntry('حظر دائم', 'perm'), MapEntry('فك الحظر', 'unban'), MapEntry('تعيين مسؤول الدردشة', 'mod'),
                ]);
                if (v == 'admin') act(u['id'], 'role', {'role': 'admin'});
                if (v == 'user') act(u['id'], 'role', {'role': 'user'});
                if (v == 'ban1') act(u['id'], 'ban', {'hours': 24});
                if (v == 'perm') act(u['id'], 'ban');
                if (v == 'unban') act(u['id'], 'unban');
                if (v == 'mod') { await Api.put('/admin/settings', {'chatModerator': u['id']}); if (mounted) toast(context, 'تم التعيين'); }
              },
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
        CupertinoTextField(controller: ann, placeholder: 'شعار / إعلان للجميع', padding: const EdgeInsets.all(14), maxLines: 3),
        const SizedBox(height: 10),
        CupertinoTextField(controller: logo, placeholder: 'رابط اللوجو', padding: const EdgeInsets.all(14)),
        const SizedBox(height: 10),
        CupertinoTextField(controller: mod, placeholder: 'ID مسؤول الدردشة', padding: const EdgeInsets.all(14)),
        const SizedBox(height: 18),
        CupertinoButton.filled(onPressed: () async {
          await Api.put('/admin/settings', {'announcement': ann.text, 'logo': logo.text, 'chatModerator': mod.text});
          if (mounted) toast(context, 'تم الحفظ');
        }, child: const Text('حفظ')),
      ]);
}
