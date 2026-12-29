import 'package:flutter/cupertino.dart' hide Text;
import 'package:flutter/cupertino.dart' as c show Text;
import 'package:shared_preferences/shared_preferences.dart';

/// الإعدادات: اللغة (ar/en) والمظهر (system/light/dark)
class Settings {
  static String lang = 'ar';
  static String mode = 'dark';
  static final ValueNotifier<int> rev = ValueNotifier(0);

  static bool get isDark =>
      mode == 'dark' || (mode == 'system' && WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark);

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    lang = p.getString('lang') ?? 'ar';
    mode = p.getString('mode') ?? 'dark';
  }

  static Future<void> setLang(String v) async {
    lang = v;
    (await SharedPreferences.getInstance()).setString('lang', v);
    rev.value++;
  }

  static Future<void> setMode(String v) async {
    mode = v;
    (await SharedPreferences.getInstance()).setString('mode', v);
    rev.value++;
  }
}

Color get kCard => Settings.isDark ? const Color(0xFF1C1C1E) : const Color(0xFFF2F2F7);
Color get kField => Settings.isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA);

/// ترجمة بالتطابق التام فقط (عشان ما نبوّظش رسائل الشات وأسماء الكونفجات).
/// وللرسائل اللي شكلها "نص: تفاصيل" بنترجم النص اللي قبل النقطتين بس.
String tr(String s) {
  if (Settings.lang == 'ar') return s;
  final hit = _en[s];
  if (hit != null) return hit;
  final i = s.indexOf(': ');
  if (i > 0) {
    final head = _en[s.substring(0, i)];
    if (head != null) return '$head${s.substring(i)}';
  }
  return s;
}

/// بديل لـ Text بنفس الشكل، بيترجم تلقائي. ده بيخلّي كل `const Text('عربي')` في التطبيق يشتغل بلغتين.
class Text extends StatelessWidget {
  final String data;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;
  final TextAlign? textAlign;
  const Text(this.data, {super.key, this.style, this.maxLines, this.overflow, this.textAlign});
  @override
  Widget build(BuildContext context) =>
      c.Text(tr(data), style: style, maxLines: maxLines, overflow: overflow, textAlign: textAlign);
}

const Map<String, String> _en = {
  'الإجمالي': "Total",
  'استهلاك الجلسة': "Session usage",
  'ممتازة': "Excellent",
  'جيدة': "Good",
  'متوسطة': "Fair",
  'ضعيفة': "Weak",
  'بدون إشارة': "No signal",
  'رفع': "Upload",
  'تنزيل': "Download",
  'الإشارة': "Signal",
  '© ahmedmobark — جميع الحقوق محفوظة': "© ahmedmobark — All rights reserved",
  'قناة تليجرام': "Telegram channel",
  'تابع قناة ShadowExploit في واتساب': "Follow the ShadowExploit channel on WhatsApp",
  'تابعنا': "Follow us",
  'حقوق المطوّر': "Credits",
  'انقطع الاتصال': "Disconnected",
  'تعذر تشغيل الصوت': "Couldn't play the audio",
  'التسجيل فاضي': "Recording is empty",
  'التسجيل قصير جداً': "Recording is too short",
  'جاري التسجيل... اضغط للإرسال': "Recording... tap to send",
  'جاري الرفع...': "Uploading...",
  'ابدأ المحادثة': "Start the conversation",
  'تم النسخ': "Copied",
  'الرسالة': "Message",
  'حذف': "Delete",
  'نسخ': "Copy",
  'أمس': "Yesterday",
  'اليوم': "Today",
  'الهوست': "Host",
  'ناقص': "Missing",
  'اللينك مش مفهوم': "Couldn't understand this link",
  'تفكيك': "Parse",
  'استيراد لينك': "Import link",
  'مباشر': "Direct",
  'بورت البروكسي': "Proxy port",
  'بروكسي (اختياري)': "Proxy (optional)",
  'Payload  مثال: GET / HTTP/1.1[crlf]Host: [host][crlf][crlf]': "Payload e.g. GET / HTTP/1.1[crlf]Host: [host][crlf][crlf]",
  'باسورد SSH': "SSH password",
  'يوزر SSH': "SSH username",
  'كونفج V2Ray جديد': "New V2Ray config",
  'كونفج SSH جديد': "New SSH config",
  'الملف فاضي': "The file is empty",
  'فشل الرفع': "Upload failed",
  'الحد الأقصى للملف 15 ميجا': "Max file size is 15 MB",
  'محتاج إذن الميكروفون': "Microphone permission needed",
  'اضغط للإيقاف والإرسال': "Tap to stop and send",
  'رسالة صوتية': "Voice message",
  'ملف': "File (any)",
  'فيديو': "Video",
  'صورة': "Photo",
  'إرفاق': "Attach",
  'حسناً': 'OK',
  'إلغاء': 'Cancel',
  'حسابك محظور': 'Your account is banned',
  'انتهت المهلة، جرب تاني': 'Timed out, try again',
  'مقدرتش أتصل بالسيرفر': "Couldn't reach the server",
  'اتصال آمن وسريع': 'Fast, secure connection',
  'في انتظار التحقق من تليجرام...': 'Waiting for Telegram verification...',
  'تسجيل دخول بالتليجرام': 'Sign in with Telegram',
  'عنوان السيرفر': 'Server address',
  'اتصال': 'Connect',
  'الدردشة': 'Chat',
  'الأدمن': 'Admin',
  'تسريع الألعاب': 'Game Boost',
  'فشل التحميل': 'Failed to load',
  'اختار ملف الأول': 'Pick a file first',
  'وضع محاكاة: النواة مش مربوطة على الجهاز ده': "Simulation mode: the core isn't linked on this device",
  'خطأ': 'Error',
  'الملف': 'File',
  'اختر': 'Choose',
  'اختر الملف': 'Choose file',
  'السيرفرات': 'Servers',
  'اختر السيرفر': 'Choose server',
  'غير متاح': 'Unavailable',
  'متصل': 'Connected',
  'غير متصل': 'Disconnected',
  'مش مسموح': 'Not allowed',
  'اكتب رسالة...': 'Type a message...',
  'إحصاء': 'Stats',
  'كونفج': 'Configs',
  'سيرفر': 'Server',
  'أعضاء': 'Users',
  'أدمنية': 'Admins',
  'إعدادات': 'Settings',
  'لوحة الأدمن': 'Admin panel',
  'المستخدمين': 'Users',
  'أونلاين': 'Online',
  'الأدمنية': 'Admins',
  'المحظورين': 'Banned',
  'الكونفجات': 'Configs',
  'إضافة': 'Add',
  'حفظ': 'Save',
  'لا يوجد عناصر': 'No items',
  'تم نسخ لينك الكونفج': 'Config link copied',
  'كونفج جديد': 'New config',
  'اضغط للنسخ': 'tap to copy',
  'اسم الملف': 'File name',
  'البورت': 'Port',
  'الهوست (شركة)': 'Host (company)',
  'UUID / كلمة السر': 'UUID / password',
  'tls / none (فاضي = تلقائي حسب البورت)': 'tls / none (empty = auto by port)',
  'http لو payload على tcp (اختياري)': 'http for tcp payload (optional)',
  'serverId (اختياري)': 'serverId (optional)',
  'أو الصق لينك جاهز': 'Or paste a ready link',
  'سيرفر جديد': 'New server',
  'اسم السيرفر': 'Server name',
  'العنوان': 'Address',
  'هوست شركة': 'Company host',
  'اسم الشركة': 'Company name',
  'الهوست / SNI': 'Host / SNI',
  'مستخدم': 'users',
  '(الأساسي)': '(owner)',
  'نشط': 'Active',
  'محظور دائم': 'Permanently banned',
  'محظور مؤقت': 'Temporarily banned',
  'رفع أدمن': 'Make admin',
  'إزالة أدمن': 'Remove admin',
  'حظر 24 ساعة': 'Ban for 24 hours',
  'حظر دائم': 'Ban permanently',
  'فك الحظر': 'Unban',
  'تعيين مسؤول الدردشة': 'Set chat moderator',
  'تم التعيين': 'Assigned',
  'تمت الإضافة. هيبقى أدمن أول ما يدخل بالتليجرام.': 'Added. They become admin as soon as they sign in with Telegram.',
  'إزالة الأدمن صاحب الـ ID': 'Remove the admin with ID',
  'إزالة': 'Remove',
  'أضف أدمن': 'Add admin',
  'Telegram ID (أرقام فقط)': 'Telegram ID (numbers only)',
  'الأدمن الأساسي': 'Owner admin',
  'لسه ما دخلش': 'Not signed in yet',
  'شعار / إعلان للجميع': 'Announcement for everyone',
  'رابط اللوجو': 'Logo URL',
  'ID مسؤول الدردشة': 'Chat moderator ID',
  'تم الحفظ': 'Saved',
  'الإعدادات': 'Settings',
  'اللغة': 'Language',
  'المظهر': 'Appearance',
  'تلقائي (النظام)': 'Automatic (system)',
  'فاتح': 'Light',
  'داكن': 'Dark',
  'حسابي': 'My account',
  'أدمن': 'Admin',
  'مستخدم عادي': 'Regular user',
  'تسجيل الخروج': 'Sign out',
  'للأدمن الأساسي فقط': 'Owner admin only',
  'الـ ID لازم يكون أرقام فقط': 'The ID must be numbers only',
  'الشخص ده أدمن بالفعل': 'This person is already an admin',
  'مينفعش تشيل الأدمن الأساسي': "You can't remove the owner admin",
  'مينفعش تحظر أدمن': "You can't ban an admin",
  // DNS و MTU (السرعة)
  'طريقة DNS': 'DNS method',
  'DoH بيمرّر أسماء المواقع على 443 (زي أي موقع)، فمش بيتحجب زي بورت 53. لو DoH فشل بيرجع TCP لوحده.':
      'DoH carries name lookups over 443 like any website, so it is not blocked the way port 53 is. If DoH fails it falls back to TCP by itself.',
  'DoH — DNS-over-HTTPS (أسرع، الافتراضي)': 'DoH — DNS-over-HTTPS (faster, default)',
  'TCP — DNS-over-TCP على 53 (لو DoH مش شغال)': 'TCP — DNS-over-TCP on 53 (if DoH is not working)',
  'حجم الباكيت (MTU)': 'Packet size (MTU)',
  'حجم الباكيت الواحد: 1400 مناسب للموبايل، ولو النت بيقطع جرّب 1300 أو 1200.':
      'Size of one packet: 1400 suits mobile; if the connection keeps stalling, try 1300 or 1200.',
  '1200 — أأمن حاجة لو النت بيقطع كتير': '1200 — safest if the connection stalls a lot',
  '1300 — احتياطي': '1300 — middle ground',
  '1400 — الافتراضي (مناسب للموبايل)': '1400 — default (suits mobile)',
  '1500 — أعلى سرعة، بس بيتقطّع على شبكات كتير': '1500 — fastest, but stalls on many networks',
  'حماية DNS': 'DNS protection',
  'اختر سيرفر DNS': 'Choose a DNS server',
  'هيتطبق في الاتصال الجاي': 'Applies on the next connection',
  'بيحل الأسماء من خلال النفق بالـ DNS اللي اخترته بدل DNS السيرفر البطيء. لو قفلته، السيرفر هو اللي بيحل الأسماء.':
      'Resolves names inside the tunnel with the DNS you picked instead of the server slow DNS. If you turn it off, the server resolves names.',
};

