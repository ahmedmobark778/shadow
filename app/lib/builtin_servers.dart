/// سيرفرات مجانية مؤقتة مدمجة في التطبيق.
///
/// المصدر: حسابات sshs8 المجانية (٤ أيام)، واتأكدت من بره التطبيق:
/// TLS على 443 بنفس SNI بتاع السيرفر، وبعدها مصادقة SSH بكلمة السر.
///
/// ⚠️ **تنتهي صلاحيتها في 2026-12-31.** بعد التاريخ ده هتبطل تشتغل من غير أي
/// تعديل في الكود، وده مقصود: دي سيرفرات مؤقتة مش جزء دائم من التطبيق.
/// لو لسه مطلوبة بعد كده، لازم تتولّد حسابات جديدة وتتحدّث القايمة دي.
///
/// القايمة دي **بتتضاف** على اللي جاي من السيرفر (GET /admin/servers)، ومش
/// بتستبدل ولا تعدّل أي سيرفر عنده. ولو المستخدم أخفى واحد منها بيتخزن الاختيار
/// في الإعدادات ومش بيرجع تاني.
class BuiltinServer {
  final String id;
  final String name;
  final String host;
  final int port;
  final String user;
  final String pass;
  final String sni;
  final String expires;

  const BuiltinServer({
    required this.id,
    required this.name,
    required this.host,
    required this.port,
    required this.user,
    required this.pass,
    required this.sni,
    this.expires = '2026-12-31',
  });

  /// نفس شكل السيرفر الجاي من الباك-إند، عشان الشاشة تتعامل معاهم بنفس الكود.
  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'host': host,
        'port': port,
        'user': user,
        'pass': pass,
        'sni': sni,
        'mode': 'ssl',
        'enabled': true,
        'builtin': true,
        'expires': expires,
      };
}

/// التلاتة اللي اتأكدوا فعلاً (SSL 443). مفيش غيرهم عن قصد.
const List<BuiltinServer> kBuiltinServers = [
  BuiltinServer(
    id: 'builtin-de',
    name: 'ألمانيا (مؤقت)',
    host: 'ov-germany1.09vpn.com',
    port: 443,
    user: 'u2843280978',
    pass: 'Shfaai8hqmw6',
    sni: 'ov-germany1.09vpn.com',
  ),
  BuiltinServer(
    id: 'builtin-pl',
    name: 'بولندا (مؤقت)',
    host: '3h-poland1.09vpn.com',
    port: 443,
    user: 'u1007856502',
    pass: 'Shhf8sm8h15z',
    sni: '3h-poland1.09vpn.com',
  ),
  BuiltinServer(
    id: 'builtin-uk',
    name: 'المملكة المتحدة (مؤقت)',
    host: 'ul-unitedkingdom1.09vpn.com',
    port: 443,
    user: 'u5091195117',
    pass: 'Shiml1q5hiko',
    sni: 'ul-unitedkingdom1.09vpn.com',
  ),
];
