import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// بيانات سيرفر اتسحبت من صفحة الموقع.
class SiteAccount {
  final String host;
  final String user;
  final String pass;
  final int port;
  const SiteAccount({required this.host, required this.user, required this.pass, this.port = 443});

  /// لينك جاهز للاتصال بنفس صيغة باقي الكونفجات.
  String get link {
    final u = Uri.encodeComponent(user);
    final p = Uri.encodeComponent(pass);
    return 'ssh://$u:$p@$host:$port?mode=ssl&sni=$host';
  }
}

/// متصفح جوه التطبيق: بيفتح موقع السيرفرات زي أي متصفح، وبياخد منه الحساب بزرار واحد.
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

  @override
  void initState() {
    super.initState();
    _c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF0B0B0B))
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) => setState(() => _busy = true),
        onPageFinished: (_) => setState(() => _busy = false),
      ))
      ..loadRequest(Uri.parse(widget.startUrl));
  }

  static const _js = r'''
(function(){
  try{
    var t = document.body ? document.body.innerText : '';
    var v = [];
    var els = document.querySelectorAll('input,textarea,select');
    for (var i=0;i<els.length;i++){ if(els[i].value) v.push(els[i].value); }
    return JSON.stringify({text:t, values:v});
  }catch(e){ return JSON.stringify({text:'', values:[]}); }
})()
''';

  Future<void> _grab() async {
    setState(() => _busy = true);
    String text = '', values = '';
    try {
      final raw = await _c.runJavaScriptReturningResult(_js);
      final s = raw is String ? raw : raw.toString();
      final m = jsonDecode(s) as Map;
      text = '${m['text'] ?? ''}';
      values = (m['values'] as List?)?.join('\n') ?? '';
    } catch (e) {
      if (mounted) setState(() { _busy = false; _note = 'مقدرتش أقرا الصفحة.'; });
      return;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    final acc = _parse('$text\n$values');
    _edit(acc ?? const SiteAccount(host: '', user: '', pass: ''));
  }

  static final _ip = RegExp(r'\b(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\b');
  static final _hostLike = RegExp(r'\b((?:[a-z0-9-]+\.)+(?:com|net|org|xyz|info|me|io|dev))\b', caseSensitive: false);

  /// استخراج تقريبي: أول IP، وبعده اليوزر والباسورد من اللابل اللي قبلهم أو من شكل u1234567.
  static SiteAccount? _parse(String raw) {
    final lines = raw.split(RegExp(r'[\r\n]+')).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    String? host;
    for (final l in lines) {
      final m = _ip.firstMatch(l);
      if (m != null) { host = m.group(1); break; }
    }
    if (host == null) {
      final m = _hostLike.firstMatch(raw);
      if (m != null) host = m.group(1);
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
    if (pass.isEmpty) pass = user; // حسابات كثيرة الباسورد = اليوزر
    return SiteAccount(host: host, user: user, pass: pass);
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
          const SizedBox(height: 12),
          _box(host, 'السيرفر (IP أو الاسم)'),
          const SizedBox(height: 8),
          _box(user, 'اسم المستخدم'),
          const SizedBox(height: 8),
          _box(pass, 'كلمة المرور'),
          const SizedBox(height: 8),
          _box(port, 'البورت', number: true),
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
      port: int.tryParse(port.text.trim()) ?? 443,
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
        trailing: CupertinoButton(
          padding: EdgeInsets.zero,
          child: const Icon(CupertinoIcons.refresh),
          onPressed: () => _c.reload(),
        ),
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
