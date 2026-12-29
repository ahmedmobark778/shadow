import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'api.dart';

/// سطر واحد في سجل الأخطاء.
///
/// الفكرة: كل حاجة بتحصل في الاتصال (محاولة، تبديل، فشل، تسجيل دخول) بتتكتب هنا،
/// والسجل بيفضل محفوظ على الجهاز حتى بعد ما التطبيق يتقفل — عشان تعرف السبب الحقيقي
/// مش بس «فشل الاتصال».
class LogItem {
  final int at;
  final String level; // info | warn | error
  final String event; // connect / login / switch / api ...
  final String msg;

  const LogItem(this.at, this.level, this.event, this.msg);

  Map<String, dynamic> toJson() => {'at': at, 'level': level, 'event': event, 'msg': msg};

  factory LogItem.fromJson(Map m) => LogItem(
        (m['at'] as num?)?.toInt() ?? 0,
        '${m['level'] ?? 'info'}',
        '${m['event'] ?? ''}',
        '${m['msg'] ?? ''}',
      );

  static String _two(int n) => n.toString().padLeft(2, '0');

  String get time {
    if (at <= 0) return '--';
    final d = DateTime.fromMillisecondsSinceEpoch(at);
    return '${_two(d.day)}/${_two(d.month)} ${_two(d.hour)}:${_two(d.minute)}:${_two(d.second)}';
  }

  /// السطر زي ما بيتنسخ أو بيتبعت للسيرفر (من غير أي بيانات دخول).
  String get text => '[$time] ${level.toUpperCase()} · $event\n$msg';
}

/// سجل الأخطاء: محفوظ محلياً (آخر 300 سطر)، وبيتبعت للسيرفر مرة واحدة لما تحب.
class Logbook {
  static const String _key = 'logbook_v1';
  static const int cap = 300;
  static final List<LogItem> _items = <LogItem>[];
  static bool _loaded = false;

  static List<LogItem> get items => List.unmodifiable(_items.reversed);

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_key);
      if (raw == null || raw.isEmpty) return;
      final list = jsonDecode(raw);
      if (list is! List) return;
      _items
        ..clear()
        ..addAll(list.whereType<Map>().map(LogItem.fromJson));
    } catch (_) {}
  }

  static Future<void> _save() async {
    try {
      final p = await SharedPreferences.getInstance();
      final keep = _items.length > cap ? _items.sublist(_items.length - cap) : _items;
      if (keep.length != _items.length) {
        _items
          ..clear()
          ..addAll(keep);
      }
      await p.setString(_key, jsonEncode([for (final i in _items) i.toJson()]));
    } catch (_) {}
  }

  /// بيضيف سطر. لو [push] true (أو المستوى error) بيحاول يبعته للسيرفر كمان — من غير ما يعطّل التطبيق.
  static Future<void> add(String level, String event, String msg, {bool push = true}) async {
    await load();
    final clean = msg.length > 2000 ? msg.substring(0, 2000) : msg;
    _items.add(LogItem(DateTime.now().millisecondsSinceEpoch, level, event, clean));
    await _save();
    if (push && level != 'info') {
      // best effort: لو مفيش نت أو السيرفر قديم، السجل المحلي بيفضل زي ما هو
      try {
        await Api.post('/logs?a=1', {
          'level': level,
          'event': event,
          'msg': clean,
          'at': DateTime.now().millisecondsSinceEpoch,
        });
      } catch (_) {}
    }
  }

  static Future<void> clear() async {
    _items.clear();
    _loaded = true;
    try {
      final p = await SharedPreferences.getInstance();
      await p.remove(_key);
    } catch (_) {}
  }

  /// كل السجل كنص واحد (للنسخ أو المشاركة).
  static String dump() => _items.isEmpty ? 'السجل فاضي.' : [for (final i in _items) i.text].join('\n\n');
}
