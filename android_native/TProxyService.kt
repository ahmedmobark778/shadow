package com.v2ray.ang.service

// ⚠️ الاسم والـ package ولازم الدوال التلاتة تفضل زي ما هي:
// libhev-socks5-tunnel.so (من v2rayNG) بيسجّل الدوال دي على الكلاس ده بالظبط، ولو دالة منهم ناقصة JNI_OnLoad بيفشل.
class TProxyService {
    companion object {
        init { System.loadLibrary("hev-socks5-tunnel") }

        @JvmStatic external fun TProxyStartService(configPath: String, fd: Int)
        @JvmStatic external fun TProxyStopService()
        @JvmStatic external fun TProxyGetStats(): LongArray
    }
}
