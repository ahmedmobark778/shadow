package com.v2ray.ang.service

// ⚠️ الاسم والـ package لازم يفضلوا كده: libhev-socks5-tunnel.so (من v2rayNG) بيسجل الدوال دي على الكلاس ده بالظبط.
object TProxyService {
    init { System.loadLibrary("hev-socks5-tunnel") }
    @JvmStatic external fun TProxyStartService(configPath: String, fd: Int)
    @JvmStatic external fun TProxyStopService()
}
