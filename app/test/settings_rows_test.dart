// حارس بسيط: الصفوف اللي المفروض تكون في الإعدادات لازم تكون موجودة فعلاً،
// والشاشات اللي بتفتح منها لازم تكون مستخدمة في مكان ما.
// الحاجة دي اتولدت لأن صف «سيرفرات SSHMax» اتشال بالغلط في كوميت مالوش علاقة،
// ومحدش لاحظ غير لما المستخدم شاف الشاشة ناقصة.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  late String mainSrc;

  setUpAll(() {
    mainSrc = File('lib/main.dart').readAsStringSync();
  });

  // صفوف لازم تفضل ظاهرة في قائمة الإعدادات، بالنص اللي المستخدم بيشوفه.
  const requiredRows = <String>[
    'الإشعارات',
    'تحديث الملفات',
    'سحب سيرفر من الموقع',
    'سيرفرات جاهزة (زر واحد) — تجريبي',
    'سيرفرات SSHMax — مزوّد تاني',
    'إعادة الاتصال تلقائياً',
    'التبديل التلقائي بين السيرفرات',
    'مشاركة النفق على نقطة الاتصال',
    'سجل الأخطاء',
    'شارك التطبيق',
  ];

  test('كل صفوف الإعدادات المطلوبة موجودة', () {
    final missing = requiredRows.where((r) => !mainSrc.contains(r)).toList();
    expect(missing, isEmpty,
        reason: 'صفوف اختفت من lib/main.dart: ${missing.join(' | ')}');
  });

  // صفحات بتتفتح من صفوف الإعدادات: لازم تكون مستخدمة فعلاً (مش كلاس يتيم).
  const rowPages = <String>[
    'NoticesPage',
    'CarriersPage',
    'SshmaxPage',
  ];

  test('كل صفحة مربوطة بصف في الإعدادات مستخدمة فعلاً', () {
    final orphans = rowPages
        .where((p) => !mainSrc.contains('const $p(') && !mainSrc.contains('$p('))
        .toList();
    expect(orphans, isEmpty,
        reason: 'صفحات مفيش صف بيفتحها: ${orphans.join(' | ')}');
  });
}
