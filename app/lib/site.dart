import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// بيانات سيرفر اتسحبت من صفحة الموقع.
class SiteAccount {
  final String host;
  final String user;
  final String pass;
  final int port;
  // نوع الحساب: ssl (بورت 443) أو ws (بورت 80 + طلب Upgrade)
  final String kind;
  // القسم اللي الحساب جاي منه: websocket / dropbear / stunnel / tunnel (للعرض والتأكيد)
  final String section;
  // هوست الهيدر لحسابات الويب سوكت لو الموقع بياخد دومين تاني غير عنوان السيرفر.
  // مكان جاهز للتعبئة لما نشوف صفحة حساب Websocket حقيقية — فاضي = نستخدم عنوان السيرفر.
  final String hostHeader;
  // تاريخ الإنشاء والانتهاء. حسابات المزوّد المجانية بتعيش ٤ أيام، وده اللي
  // بيخلي المستخدم عارف امتى يجدّد بدل ما يتفاجئ إن السيرفر وقع.
  final DateTime? createdAt;
  final DateTime? expiresAt;
  const SiteAccount({required this.host, required this.user, required this.pass,
    this.port = 443, this.kind = 'ssl', this.section = '', this.hostHeader = '',
    this.createdAt, this.expiresAt});

  static String _d(DateTime x) =>
      '${x.day.toString().padLeft(2, '0')}/${x.month.toString().padLeft(2, '0')}';

  /// سطر العمر: «اتعمل 26/12 • ينتهي 30/12 (فاضل يومين)»
  String get lifeLabel {
    final c = createdAt;
    final e = expiresAt;
    if (c == null && e == null) return '';
    final bits = <String>[];
    if (c != null) bits.add('اتعمل ${_d(c)}');
    if (e != null) {
      final left = e.difference(DateTime.now()).inDays;
      final tail = left <= 0 ? 'خلص' : left == 1 ? 'فاضل يوم' : 'فاضل $left أيام';
      bits.add('ينتهي ${_d(e)} ($tail)');
    }
    return bits.join(' • ');
  }

  /// حساب طلب (Payload) على بورت 80: بيمشي HTTP خام، فلو السيرفر راكب Cloudflare
  /// الطلب بيموت عند «إرسال الطلب». الحساب الصح للـ Cloudflare هو SSL/TLS على 443.
  bool get payloadOn80 => kind == 'ws' || port == 80;

  /// التحذير اللي بيتقال قبل الاتصال بحساب طلب على 80.
  static const String cfNote =
      'ده حساب طلب (Payload) على بورت 80. Cloudflare بترد HTTP على 80 ومش بتمرر نفق SSH خام، '
      'فالطلب بيموت عند مرحلة «إرسال الطلب» مهما جرّبت. '
      'ارجع للقسم اللي فيه SSL/TLS (STunnel) واسحب حساب على 443.';

  /// سطر بيقول للمستخدم هو ساحب أنهي نوع، عشان يمسك الغلط قبل ما يتصل.
  String get typeLabel {
    final n = section == 'websocket' ? 'SSH Websocket'
        : section == 'dropbear' ? 'SSH Dropbear'
        : section == 'stunnel' ? 'SSH STunnel'
        : section == 'tunnel' ? 'SSH Tunnel'
        : (kind == 'ws' ? 'Websocket' : 'SSL');
    final how = kind == 'ws' ? 'Websocket' : (port == 22 ? 'SSH عادي' : 'SSL/TLS');
    return '$n • $how • بورت $port';
  }

  /// لينك جاهز للاتصال بنفس صيغة باقي الكونفجات.
  String get link {
    final u = Uri.encodeComponent(user);
    final p = Uri.encodeComponent(pass);
    if (kind == 'ws') {
      // Websocket = HTTP عادي على بورت 80 مع طلب Upgrade. المحرك عنده [ws] جاهز
      // (بيتحوّل لطلب GET كامل بالـ [host] والسوكيت مفتاحه عشوائي)، فمفيش بروتوكول جديد هنا.
      // لو الحساب بياخد هوست تاني (دومين CDN) بنكتب نفس الطلب بالهوست اللي في hostHeader.
      final pl = hostHeader.isEmpty
          ? '[ws]'
          : 'GET / HTTP/1.1[crlf]Host: $hostHeader[crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf]Sec-WebSocket-Key: [rand][crlf]Sec-WebSocket-Version: 13[crlf][crlf]';
      return 'ssh://$u:$p@$host:$port?mode=payload&payload=${Uri.encodeComponent(pl)}';
    }
    // بورت 22 = SSH عادي من غير TLS (زي حسابات Dropbear). أي بورت تاني = SSL/TLS.
    if (port == 22) return 'ssh://$u:$p@$host:$port?mode=direct';
    return 'ssh://$u:$p@$host:$port?mode=ssl&sni=$host';
  }
}

/// متصفح جوه التطبيق: بيفتح موقع السيرفرات زي أي متصفح، وبياخد منه الحساب بزرار واحد.
/// متصفح الموقع الوحيد اللي التطبيق بيستخدمه لسحب الحسابات (sshs8 و SSHMax).
///
/// الجلسة **للي بيسحب بس**: كل فتحة بتمسح الكوكيز والكاش والتخزين المحلي الأول
/// (`_freshLoad`)، فالموقع بيشوف زيارة جديدة من المستخدم ده، ومفيش صفحة حساب قديم
/// بتفضل مفتوحة تتنقل لحد تاني. والحساب بيتقرا من الصفحة اللي هو شايفها بنفسه،
/// مش من طلب مخفي في الخلفية — ده اللي كان بيرجّع سيرفر مش بتاعه.
class SitePage extends StatefulWidget {
  const SitePage({super.key, this.startUrl = 'https://sshs8.com/ssh-dropbear/'});
  final String startUrl;

  @override
  State<SitePage> createState() => _SitePageState();
}

class _SitePageState extends State<SitePage> {
  late final WebViewController _c;
  bool _busy = false;
  String _note = 'اختار النوع والدولة، اعمل الحساب، وبعد ما البيانات تظهر اضغط «سحب الحساب».';

  String _title = 'سحب سيرفر من الموقع';

  @override
  void initState() {
    super.initState();
    _c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF0B0B0B))
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) => setState(() => _busy = true),
        onPageFinished: (_) async {
          setState(() => _busy = false);
          try {
            final u = await _c.currentUrl() ?? '';
            final host = Uri.tryParse(u)?.host ?? '';
            if (mounted && host.isNotEmpty) setState(() => _title = host);
          } catch (_) {}
        },
      ));
    if (widget.startUrl.toLowerCase().contains('sshmax')) {
      _note = 'اختار قسم STunnel (SSL/TLS على 443) — قسم Websocket بيطلع حساب طلب على 80 '
          'ومش بيعدي Cloudflare.';
    }
    _freshLoad();
  }

  /// فتح الموقع من الأول خالص: كوكيز وجلسة وكاش بيتمسحوا قبل التحميل،
  /// فمفيش صفحة حساب قديم بتفضل مفتوحة من الزيارة اللي فاتت.
  Future<void> _freshLoad() async {
    try { await WebViewCookieManager().clearCookies(); } catch (_) {}
    try { await _c.clearCache(); } catch (_) {}
    try { await _c.clearLocalStorage(); } catch (_) {}
    await _c.loadRequest(Uri.parse(widget.startUrl));
  }

  static const _js = r'''
(function(){
  try{
    var SKIP = {SCRIPT:1,STYLE:1,NOSCRIPT:1,NAV:1,HEADER:1,FOOTER:1};
    var BLOCK = {DIV:1,P:1,LI:1,TR:1,TD:1,TH:1,H1:1,H2:1,H3:1,H4:1,H5:1,H6:1,BR:1,SECTION:1,ARTICLE:1,UL:1,OL:1,TABLE:1,FORM:1,LABEL:1,CENTER:1,MAIN:1,ASIDE:1,DT:1,DD:1,PRE:1};
    function walk(n){
      var out='';
      for (var c=n.firstChild;c;c=c.nextSibling){
        if (c.nodeType===3){ out+=c.nodeValue; continue; }
        if (c.nodeType!==1) continue;
        if (SKIP[c.tagName]) continue;
        var b = BLOCK[c.tagName] ? 1 : 0;
        out += (b?'\n':'') + walk(c) + (b?'\n':'');
      }
      return out;
    }
    var t = walk(document.body||document.documentElement).replace(/[ \t]+/g,' ').replace(/\n{2,}/g,'\n');
    var v = [];
    var els = document.querySelectorAll('input,textarea,select');
    for (var i=0;i<els.length;i++){ if(els[i].value) v.push(els[i].value); }
    return JSON.stringify({text:t, values:v});
  }catch(e){ return JSON.stringify({text:'', error:String(e)}); }
})()
''';


  /// بيقرا الحساب من الصفحة الحالية (نفس قراءة زر «سحب الحساب»، من غير واجهة).
  Future<SiteAccount?> _readAccount() async {
    String text = '', values = '', url = '';
    try {
      final raw = await _c.runJavaScriptReturningResult(_js);
      final s = raw is String ? raw : '$raw';
      dynamic m = jsonDecode(s);
      if (m is String) m = jsonDecode(m);
      if (m is! Map) return null;
      text = '${m['text'] ?? ''}';
      values = (m['values'] is List) ? (m['values'] as List).join('\n') : '';
      url = await _c.currentUrl() ?? '';
    } catch (_) {
      return null;
    }
    final probe = '$url\n$text'.toLowerCase();
    final section = probe.contains('websocket')
        ? 'websocket'
        : probe.contains('dropbear')
            ? 'dropbear'
            : probe.contains('stunnel')
                ? 'stunnel'
                : probe.contains('tunnel')
                    ? 'tunnel'
                    : '';
    return parseText('$text\n$values', ws: section == 'websocket', section: section);
  }

  Future<void> _grab() async {
    setState(() { _busy = true; _note = 'بقرا الصفحة...'; });
    String text = '', values = '';
    try {
      final raw = await _c.runJavaScriptReturningResult(_js);
      final s = raw is String ? raw : '$raw';
      // أندرويد بيرجّع نتيجة الـ JS متحوّلة JSON (سلسلة بين علامتي تنصيص)، فبنفكّها
      // مرتين لو لزم الأمر — قبل كده كانت بتفشل وبتقول «مقدرتش أقرا» والصفحة مقروءة تماماً
      dynamic m = jsonDecode(s);
      if (m is String) m = jsonDecode(m);
      if (m is! Map) throw const FormatException('رد غير متوقع من الصفحة');
      text = '${m['text'] ?? ''}';
      values = (m['values'] is List) ? (m['values'] as List).join('\n') : '';
    } catch (e) {
      if (mounted) setState(() { _busy = false; _note = 'مقدرتش أقرا الصفحة: $e'; });
      return;
    }
    if (!mounted) return;
    // النوع من الصفحة نفسها. الموقع بيسمّيه في المسار:
    //   sshs8.com/ssh-websocket-…  للقسم، و vp*.sshs8.com/accounts/SSH_WEBSOCKET/<رقم> لصفحة الحساب.
    // نص الصفحة احتياطي (النافبار متشال منه فوق، عشان كلمة Websocket في قائمة كل صفحة).
    String url = '';
    try { url = await _c.currentUrl() ?? ''; } catch (_) {}
    final urlProbe = url.toLowerCase();
    // أقسام الموقع اللي مش SSH (V2Ray / OpenVPN / Trojan / WireGuard / Shadowsocks) بتدي
    // إعداد مش يوزر وباسورد — بنقولها صريحة بدل «مقدرتش أقرا».
    final notSsh = ['vless', 'vmess', 'wireguard', 'openvpn', 'trojan', 'shadowsocks']
        .any((k) => urlProbe.contains(k));
    // المسار بيكسب على النص: sshs8 بيسمّي القسم في العنوان
    // (ssh-websocket-… / SSH-Dropbear-… / SSH-STunnel-… / SSH-Tunnel-…) وفي صفحة الحساب
    // (accounts/SSH_WEBSOCKET/…). ترتيب الفحص مهم: stunnel قبل tunnel.
    String pick2(String h) =>
        h.contains('websocket') ? 'websocket'
        : h.contains('dropbear') ? 'dropbear'
        : h.contains('stunnel') ? 'stunnel'
        : h.contains('tunnel') ? 'tunnel'
        : '';
    final fromUrl = pick2(urlProbe);
    final probe = '$url\n$text'.toLowerCase();
    final section = fromUrl.isNotEmpty ? fromUrl : pick2(probe);
    final isWs = section == 'websocket';
    final acc = parseText('$text\n$values', ws: isWs, section: section);
    // مفيش بيانات = مفيش شيت بخانات فاضية. بنقول السبب ونسيب الصفحة زي ما هي
    setState(() {
      _busy = false;
      _note = acc == null
          ? (notSsh
              ? 'دي صفحة قسم مش SSH — التطبيق بيسحب حسابات SSH بس (Websocket / Dropbear / STunnel / Tunnel).'
              : 'الصفحة دي مفيهاش حساب — لو دي صفحة أنواع أو دول، افتح صفحة الحساب اللي فيها اسم المستخدم والباسورد، وبعدين اضغط سحب الحساب.')
          : acc.payloadOn80
              ? 'النوع: ${acc.typeLabel} — ${SiteAccount.cfNote}'
              : 'النوع: ${acc.typeLabel} — أكد البيانات قبل الاتصال.';
    });
    if (acc == null) return;
    await _edit(acc);
  }

  static final _ip = RegExp(r'\b(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\b');
  static final _hostLike = RegExp(r'\b((?:[a-z0-9-]+\.)+(?:com|net|org|xyz|info|me|io|dev))\b', caseSensitive: false);

  /// تاريخ الانتهاء لو الصفحة كتبته (2026-12-29 أو 29/12/2026)، وإلا تاريخ الإنشاء + ٤ أيام
  /// (مدة حساب المزوّد المجاني المعروفة).
  static DateTime? _expiryOf(String raw) {
    final iso = RegExp(r'(20\d{2})-(\d{2})-(\d{2})').firstMatch(raw);
    if (iso != null) {
      final d = DateTime.tryParse('${iso.group(1)}-${iso.group(2)}-${iso.group(3)}');
      if (d != null) return d;
    }
    final dmy = RegExp(r'\b(\d{1,2})/(\d{1,2})/(20\d{2})\b').firstMatch(raw);
    if (dmy != null) {
      final d = DateTime.tryParse('${dmy.group(3)}-${dmy.group(2)!.padLeft(2, '0')}-${dmy.group(1)!.padLeft(2, '0')}');
      if (d != null) return d;
    }
    return null;
  }

  /// استخراج تقريبي: أول IP، وبعده اليوزر والباسورد من اللابل اللي قبلهم أو من شكل u1234567.
  static SiteAccount? parseText(String raw, {bool ws = false, String section = ''}) {
    final lines = raw.split(RegExp(r'[\r\n]+')).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    String? host;
    // 1) اللي مكتوب جنب Host / IP / Server هو الأدق (صفحة الحساب بتكتبه كده)
    final lm = RegExp(r'\b(?:host|hostname|ip|server)\b\s*[:\-]?\s*((?:\d{1,3}\.){3}\d{1,3}|(?:[a-z0-9-]+\.)+[a-z]{2,})', caseSensitive: false).firstMatch(raw);
    if (lm != null) host = lm.group(1);
    // 2) أول IP في الصفحة
    if (host == null) {
      for (final l in lines) {
        final m = _ip.firstMatch(l);
        if (m != null) { host = m.group(1); break; }
      }
    }
    // 3) آخر حل: أول دومين، بس مش دومين الموقع نفسه (sshs8.com)
    if (host == null) {
      for (final m in _hostLike.allMatches(raw)) {
        final c = m.group(1)!;
        if (c.toLowerCase() == 'sshs8.com') continue;
        host = c;
        break;
      }
    }
    if (host == null) return null;

    String pick(List<String> labels) {
      for (var i = 0; i < lines.length; i++) {
        final low = lines[i].toLowerCase();
        for (final lab in labels) {
          if (!low.contains(lab)) continue;
          final after = lines[i]
              .split(RegExp(RegExp.escape(lab), caseSensitive: false))
              .last
              .trim()
              .replaceAll(RegExp(r'^[:=\-–\s]+'), '');
          if (after.isNotEmpty && !_ip.hasMatch(after) && after.length <= 40) return after;
          if (i + 1 < lines.length) return lines[i + 1];
        }
      }
      return '';
    }

    var user = pick(['username', 'user name', 'user', 'اسم المستخدم', 'اليوزر']);
    var pass = pick(['password', 'pass', 'كلمة المرور', 'الباسورد', 'كلمة السر']);
    if (user.isEmpty) {
      final m = RegExp(r'\bu\d{6,}\b').firstMatch(raw);
      if (m != null) user = m.group(0)!;
    }
    if (user.isEmpty && pass.isEmpty) return null;
    // البورت: اللي مكتوب في الصفحة هو الصح، وإلا حسب النوع (Websocket 80 و SSL 443).
    // لو الصفحة فيها الاتنين، بناخد 443 (SSL/TLS) قبل 80: حساب الطلب على 80
    // مش بيعدي Cloudflare، وحساب 443 هو اللي بيشتغل. الترتيب ده مقصود.
    final ports = <int>{};
    // سطر قصير زي «Port: 443» هو الأدق (مقالات الموقع فيها كلام كتير عن البورتات)
    for (final l in lines) {
      if (l.length > 40) continue;
      final m = RegExp(r'port\s*[:=\-]?\s*(\d{2,5})', caseSensitive: false).firstMatch(l);
      if (m != null) ports.add(int.parse(m.group(1)!));
    }
    // مفيش لابل واضح: بنبص على «port» في نص الصفحة كلها كاحتياط
    if (ports.isEmpty) {
      for (final m in RegExp(r'\bport\b[^0-9]{0,8}(\d{2,5})', caseSensitive: false).allMatches(raw)) {
        ports.add(int.parse(m.group(1)!));
      }
    }
    final int port = ports.contains(443)
        ? 443
        : (ports.isNotEmpty ? ports.first : (ws ? 80 : 443));
    // النوع بيتبع البورت المختار مش اسم القسم: 443 = SSL/TLS، 80 = طلب (payload)
    final String kind = port == 80 ? 'ws' : 'ssl';
    // مفيش اختراع باسورد من اليوزر: اللي مش موجود في الصفحة بيفضل فاضي والمستخدم يكتبه
    final made = DateTime.now();
    return SiteAccount(host: host, user: user, pass: pass, port: port, kind: kind,
        section: section, createdAt: made,
        expiresAt: _expiryOf(raw) ?? made.add(const Duration(days: 4)));
  }

  Future<void> _edit(SiteAccount a) async {
    final host = TextEditingController(text: a.host);
    final user = TextEditingController(text: a.user);
    final pass = TextEditingController(text: a.pass);
    final port = TextEditingController(text: '${a.port}');
    final ok = await showCupertinoModalPopup<bool>(
      context: context,
      builder: (ctx) => Container(
        color: const Color(0xFF111111),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('تأكد من بيانات الحساب', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
          const SizedBox(height: 4),
          Text('النوع: ${a.typeLabel}',
              style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
          if (a.payloadOn80) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: CupertinoColors.systemRed.withOpacity(.12),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(SiteAccount.cfNote,
                  style: TextStyle(fontSize: 11, color: CupertinoColors.systemRed)),
            ),
          ],
          const SizedBox(height: 12),
          _box(host, 'السيرفر (IP أو الاسم)'),
          const SizedBox(height: 8),
          _box(user, 'اسم المستخدم'),
          const SizedBox(height: 8),
          _box(pass, 'كلمة المرور'),
          const SizedBox(height: 8),
          _box(port, 'البورت (افتراضي ${a.kind == 'ws' ? 80 : 443} لو مش مكتوب في الصفحة)', number: true),
          const SizedBox(height: 14),
          Row(children: [
            Expanded(child: CupertinoButton(
              color: CupertinoColors.systemGrey5,
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('إلغاء', style: TextStyle(color: CupertinoColors.black)),
            )),
            const SizedBox(width: 10),
            Expanded(child: CupertinoButton(
              color: kSiteAccent,
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('اتصل بيه', style: TextStyle(color: CupertinoColors.white)),
            )),
          ]),
        ]),
      ),
    );
    final acc = SiteAccount(
      host: host.text.trim(),
      user: user.text.trim(),
      pass: pass.text,
      port: int.tryParse(port.text.trim()) ?? (a.kind == 'ws' ? 80 : 443),
      kind: a.kind,
      section: a.section,
      hostHeader: a.hostHeader,
      // تاريخ الإنشاء والانتهاء لازم يفضلوا مع الحساب بعد التعديل. قبل كده كانوا
      // بيتحطوا null هنا، فالصف المحفوظ ما كانش يعرف يقول «ينتهي ...» أبداً.
      createdAt: a.createdAt,
      expiresAt: a.expiresAt,
    );
    host.dispose(); user.dispose(); pass.dispose(); port.dispose();
    if (ok == true && acc.host.isNotEmpty && acc.user.isNotEmpty && mounted) {
      Navigator.pop(context, acc);
    }
  }

  Widget _box(TextEditingController c, String hint, {bool number = false}) => CupertinoTextField(
        controller: c,
        placeholder: hint,
        keyboardType: number ? TextInputType.number : TextInputType.text,
        textDirection: TextDirection.ltr,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        style: const TextStyle(fontSize: 13),
      );

  @override
  Widget build(BuildContext context) {
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        // شريط زي أي متصفح: رجوع + عنوان الصفحة الحالية. الموقع محتاج تنقّل
        // حقيقي (تسجيل دخول ← سيرفراتي ← صفحة الحساب)، ومش صفحة واحدة ثابتة.
        leading: CupertinoButton(
          padding: EdgeInsets.zero,
          child: const Icon(CupertinoIcons.back),
          onPressed: () async {
            try { if (await _c.canGoBack()) { await _c.goBack(); return; } } catch (_) {}
            if (Navigator.of(context).canPop()) Navigator.of(context).pop();
          },
        ),
        middle: Text(_title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14)),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          CupertinoButton(
            padding: EdgeInsets.zero,
            child: const Icon(CupertinoIcons.refresh),
            onPressed: () => _c.reload(),
          ),
          CupertinoButton(
            padding: EdgeInsets.zero,
            child: const Icon(CupertinoIcons.arrow_counterclockwise),
            onPressed: _busy ? null : () { setState(() => _note = 'بفتح الموقع من الأول...'); _freshLoad(); },
          ),
        ]),
      ),
      child: SafeArea(
        child: Column(children: [
          Expanded(child: WebViewWidget(controller: _c)),
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            color: const Color(0xFF111111),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(_note, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: CupertinoColors.systemGrey)),
              const SizedBox(height: 8),
              CupertinoButton(
                color: kSiteAccent,
                onPressed: _busy ? null : _grab,
                child: _busy
                    ? const CupertinoActivityIndicator(color: CupertinoColors.white)
                    : const Text('سحب الحساب', style: TextStyle(color: CupertinoColors.white)),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}

const Color kSiteAccent = Color(0xFF1E88E5);


/// قراءة حساب من نص صفحة المزوّد (بعد شيل التاجات). بتستخدمها شاشة المتصفح
/// ومسار Livewire اللي بيعمل الحساب من غير متصفح — نفس القواعد في الاتنين.
SiteAccount? parseSiteAccount(String raw, {bool ws = false, String section = ''}) =>
    _SitePageState.parseText(raw, ws: ws, section: section);
