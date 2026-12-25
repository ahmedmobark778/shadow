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
class SitePage extends StatefulWidget {
  const SitePage({super.key, this.startUrl = 'https://sshs8.com/ssh-dropbear/', this.auto = false});
  final String startUrl;

  /// وضع الزرار الواحد: يفتح صفحة الحساب، يملا الفورم ويبعته، ويستنى البيانات،
  /// ويرجع بيها على طول من غير ما المستخدم يدوس حاجة.
  final bool auto;

  @override
  State<SitePage> createState() => _SitePageState();
}

class _SitePageState extends State<SitePage> {
  late final WebViewController _c;
  bool _busy = false;
  bool _didAuto = false;
  String _note = 'اختار النوع والدولة، اعمل الحساب، وبعد ما البيانات تظهر اضغط «سحب الحساب».';

  @override
  void initState() {
    super.initState();
    _c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF0B0B0B))
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) => setState(() => _busy = true),
        onPageFinished: (_) {
          setState(() => _busy = false);
          // الزرار الواحد: أول تحميل للصفحة بس، وبعدين نسيب المستخدم يتصرف لو فشل
          if (widget.auto && !_didAuto) {
            _didAuto = true;
            _autoCreate();
          }
        },
      ));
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


  /// بيملا فورم المزوّد (يوزر/باسورد) ويبعته. الصفحة Livewire، فالإرسال
  /// بيحدّث نفسها من غير إعادة تحميل — عشان كده بعدها بنستنى البيانات تظهر.
  static const _fillJs = r'''
(function(){
  try{
    function rnd(n){var s='';var a='abcdefghijklmnopqrstuvwxyz0123456789';for(var i=0;i<n;i++)s+=a[Math.floor(Math.random()*a.length)];return s;}
    function set(el,v){
      if(!el) return;
      var d=Object.getOwnPropertyDescriptor(el.__proto__,'value');
      if(d&&d.set){d.set.call(el,v);}else{el.value=v;}
      el.dispatchEvent(new Event('input',{bubbles:true}));
      el.dispatchEvent(new Event('change',{bubbles:true}));
    }
    var all=document.querySelectorAll('input');
    var u=null,p=null;
    for(var i=0;i<all.length;i++){
      var a=(all[i].getAttribute('wire:model')||all[i].name||all[i].id||'');
      if(!u && /user/i.test(a)) u=all[i];
      if(!p && /pass/i.test(a)) p=all[i];
    }
    if(u && !u.value) set(u,'sh'+rnd(6));
    if(p && !p.value) set(p,rnd(10));
    var f=document.querySelector('form');
    if(!f) return 'noform';
    var b=f.querySelector('button[type="submit"],button');
    if(b){b.click();return 'clicked';}
    if(f.requestSubmit){f.requestSubmit();return 'submitted';}
    f.submit();return 'submitted';
  }catch(e){return 'err:'+e;}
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
      values = (m['values'] as List?)?.join('\n') ?? '';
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

  Future<void> _autoCreate() async {
    setState(() { _busy = true; _note = 'بملا البيانات وبعمل الحساب...'; });
    try { await _c.runJavaScript(_fillJs); } catch (_) {}
    // Livewire بيحدّث الصفحة من غير ما يعيد تحميلها، فبنستنى البيانات تظهر بنفسها
    for (var i = 0; i < 12; i++) {
      await Future.delayed(const Duration(seconds: 2));
      if (!mounted) return;
      final acc = await _readAccount();
      if (acc != null) {
        Navigator.pop(context, acc);
        return;
      }
      // لو الفورم اتأخر، بنبعت تاني مرة واحدة
      if (i == 3) { try { await _c.runJavaScript(_fillJs); } catch (_) {} }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _note = 'الحساب مش ظهر لوحده — اضغط «سحب الحساب» تحت، أو جرّب سيرفر تاني.';
    });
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
      values = (m['values'] as List?)?.join('\n') ?? '';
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
    // البورت: اللي مكتوب في الصفحة هو الصح، وإلا حسب النوع (Websocket 80 و SSL 443)
    var port = ws ? 80 : 443;
    // سطر قصير زي «Port: 80» هو الأدق (مقالات الموقع فيها كلام كتير عن البورتات)
    for (final l in lines) {
      if (l.length > 30) continue;
      final m = RegExp(r'^(?:ssh\s*|ws\s*)?port\s*[:=\-]?\s*(\d{2,5})$', caseSensitive: false).firstMatch(l);
      if (m != null) { port = int.parse(m.group(1)!); break; }
    }
    if (port == (ws ? 80 : 443)) {
      final pm = RegExp(r'\bport\b[^0-9]{0,8}(\d{2,5})', caseSensitive: false).firstMatch(raw);
      if (pm != null) port = int.parse(pm.group(1)!);
    }
    // مفيش اختراع باسورد من اليوزر: اللي مش موجود في الصفحة بيفضل فاضي والمستخدم يكتبه
    final made = DateTime.now();
    return SiteAccount(host: host, user: user, pass: pass, port: port, kind: ws ? 'ws' : 'ssl',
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
        middle: const Text('سحب سيرفر من الموقع'),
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
