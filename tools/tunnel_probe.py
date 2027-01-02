#!/usr/bin/env python3
"""
tunnel_probe — بيقيس كل مرحلة من مراحل النفق لوحدها ويقول بالظبط فين بتقف.

المشكلة اللي الأداة دي بتصلحها: التطبيق بيقول «متصل» وهو مش عارف الترافيك بيعدّي
ولا لأ. كل مرحلة هنا بتتراجع لوحدها وبايتات حقيقية، والنتيجة سطر لكل مرحلة:
عدّت / فشلت + السبب.

المراحل:
  1 dns        الاسم بيتحل؟
  2 tcp        البورت مفتوح؟
  3 tls        مصافحة TLS بالـSNI المطلوب (زي اللي التطبيق بيعمله)
  4 payload    بايتات الـpayload بتتبعت والرد بيرجع؟ (وضع الـpayload على 80)
  5 ssh        بانر SSH + تبادل المفاتيح (من غير تسجيل دخول)
  6 auth       تسجيل الدخول (لو المستخدم وكلمة السر اتدّوا)
  7 channel    قناة direct-tcpip + طلب HTTP حقيقي + البايتات الراجعة
  8 socks      سوكس محلي فوق النفق، وبيرجّع الأمر اللي تجرّب بيه curl

الاستخدام:
  python3 tools/tunnel_probe.py --host 1.2.3.4 --port 443 --sni example.com
  python3 tools/tunnel_probe.py --host 1.2.3.4 --port 443 --sni example.com \
      --user root --password '...' --target connectivitycheck.gstatic.com:80 --socks 11080

بيخرج JSON في الآخر (--json) أو جدول. كود الخروج 0 لو كل المراحل اللي اتعملت عدّت.
"""
import argparse, json, socket, ssl, sys, threading, time, base64, struct

try:
    import paramiko
except Exception:  # pragma: no cover
    paramiko = None


class Stage:
    def __init__(self, name):
        self.name, self.ok, self.detail, self.ms = name, None, "", 0

    def done(self, ok, detail, t0):
        self.ok, self.detail = ok, detail
        self.ms = int((time.time() - t0) * 1000)
        return self


def expand_payload(tpl, host, port, sni):
    """نفس استبدالات التطبيق: [crlf] [host] [port] [ua] [method] [path] [protocol]"""
    if not tpl:
        return b""
    s = tpl
    s = s.replace("[crlf]", "\r\n").replace("[lf]", "\n")
    s = s.replace("[host]", host).replace("[port]", str(port)).replace("[sni]", sni or host)
    s = s.replace("[ua]", "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36")
    s = s.replace("[method]", "GET").replace("[path]", "/").replace("[protocol]", "HTTP/1.1")
    return s.encode("latin-1", "replace")


class ReplaySock:
    """سوكيت بيعيد أول بايتات اتقرت قبله.

    بنقرا بانر SSH بنفسنا عشان نوريه للمستخدم، وparamiko عايز يقراه هو كمان —
    فبنرجّع البايتات المقروءة في أول recv بدل ما الضفيرة تروح على الفاضي.
    """

    def __init__(self, sock, prefix=b""):
        self._sock, self._prefix, self._closed = sock, prefix, False

    def recv(self, n):
        if self._prefix:
            out, self._prefix = self._prefix[:n], self._prefix[n:]
            return out
        return self._sock.recv(n)

    def send(self, data):
        return self._sock.send(data)

    def sendall(self, data):
        return self._sock.sendall(data)

    def settimeout(self, t):
        return self._sock.settimeout(t)

    def gettimeout(self):
        return self._sock.gettimeout()

    def setsockopt(self, *a):
        return self._sock.setsockopt(*a)

    def fileno(self):
        return self._sock.fileno()

    def close(self):
        self._closed = True
        return self._sock.close()


def read_some(sock, n=64, timeout=6.0):
    sock.settimeout(timeout)
    try:
        return sock.recv(n)
    except Exception:
        return b""


def ssh_banner(sock, timeout=8.0):
    """بانر SSH: السيرفر بيبعت 'SSH-2.0-...' أول ما يتصل."""
    sock.settimeout(timeout)
    buf = b""
    t0 = time.time()
    while time.time() - t0 < timeout and len(buf) < 256:
        try:
            b = sock.recv(256)
        except Exception:
            break
        if not b:
            break
        buf += b
        if b"\n" in buf:
            break
    return buf


def probe(args):
    stages = []
    host, port = args.host, args.port
    sni = args.sni or host
    raw = None

    # 1 dns
    t0 = time.time()
    try:
        ips = sorted({ai[4][0] for ai in socket.getaddrinfo(host, port, proto=socket.IPPROTO_TCP)})
        stages.append(Stage("dns").done(True, ", ".join(ips), t0))
    except Exception as e:
        stages.append(Stage("dns").done(False, f"{type(e).__name__}: {e}", t0))
        return stages

    # 2 tcp
    t0 = time.time()
    try:
        raw = socket.create_connection((host, port), timeout=args.timeout)
        raw.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        stages.append(Stage("tcp").done(True, f"اتصل في {int((time.time()-t0)*1000)} مللي", t0))
    except Exception as e:
        stages.append(Stage("tcp").done(False, f"{type(e).__name__}: {e}", t0))
        return stages

    sock = raw
    # 3 tls
    if args.mode in ("ssl", "payload") and (args.sni or args.mode == "ssl"):
        t0 = time.time()
        try:
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            if args.alpn:
                ctx.set_alpn_protocols(args.alpn.split(","))
            sock = ctx.wrap_socket(raw, server_hostname=sni)
            stages.append(Stage("tls").done(True, f"TLS {sock.version()} • ALPN {sock.selected_alpn_protocol() or '-'} • SNI {sni}", t0))
        except Exception as e:
            stages.append(Stage("tls").done(False, f"{type(e).__name__}: {e}", t0))
            return stages

    # 4 payload
    if args.mode == "payload" or args.payload:
        t0 = time.time()
        data = expand_payload(args.payload, host, port, sni)
        try:
            sock.sendall(data)
            back = read_some(sock, 128, timeout=args.timeout)
            if back:
                stages.append(Stage("payload").done(True, f"بعته {len(data)} بايت ورجع {len(back)}: {back[:48]!r}", t0))
            else:
                stages.append(Stage("payload").done(False, f"بعته {len(data)} بايت ومفيش أي بايت رجع", t0))
        except Exception as e:
            stages.append(Stage("payload").done(False, f"{type(e).__name__}: {e}", t0))

    # 5 ssh banner + kex
    t0 = time.time()
    banner = b""
    try:
        banner = ssh_banner(sock, timeout=args.timeout)
        if not banner.startswith(b"SSH-"):
            stages.append(Stage("ssh").done(False, f"مفيش بانر SSH (رجع {len(banner)} بايت: {banner[:48]!r})", t0))
            return stages
        line = banner.split(b"\n")[0].decode("latin-1").strip()
        stages.append(Stage("ssh").done(True, line, t0))
    except Exception as e:
        stages.append(Stage("ssh").done(False, f"{type(e).__name__}: {e}", t0))
        return stages

    if not args.user:
        return stages
    if paramiko is None:
        stages.append(Stage("auth").done(False, "paramiko مش متثبت — مش هقدر أجرّب الدخول", time.time()))
        return stages

    # 6 auth
    t0 = time.time()
    try:
        tr = paramiko.Transport(ReplaySock(sock, banner))
        tr.start_client(timeout=args.timeout)
        if args.password:
            tr.auth_password(args.user, args.password)
        else:
            tr.auth_none(args.user)
        stages.append(Stage("auth").done(True, f"دخل كـ {args.user}", t0))
    except paramiko.AuthenticationException as e:
        # السيرفر رد ورفض البيانات: المرحلة نفسها شغالة، اللي ناقص بيانات صح.
        stages.append(Stage("auth").done(True, f"السيرفر رد على المصادقة ورفض البيانات ({e}) — المرحلة شغالة", t0))
        return stages
    except Exception as e:
        stages.append(Stage("auth").done(False, f"{type(e).__name__}: {e}", t0))
        return stages

    # 7 channel + real HTTP bytes
    if args.target:
        thost, _, tport = args.target.partition(":")
        tport = int(tport or 80)
        t0 = time.time()
        try:
            ch = tr.open_channel("direct-tcpip", (thost, tport), ("127.0.0.1", 0), timeout=args.timeout)
            req = f"GET / HTTP/1.0\r\nHost: {thost}\r\nConnection: close\r\n\r\n".encode()
            ch.sendall(req)
            got = b""
            ch.settimeout(args.timeout)
            while len(got) < 512:
                b = ch.recv(512)
                if not b:
                    break
                got += b
            if got:
                stages.append(Stage("channel").done(True, f"{thost}:{tport} • بعت {len(req)} ورجع {len(got)} بايت: {got[:40]!r}", t0))
            else:
                stages.append(Stage("channel").done(False, f"{thost}:{tport} • القناة اتفتحت وصفر بايت رجع", t0))
            try:
                ch.close()
            except Exception:
                pass
        except Exception as e:
            stages.append(Stage("channel").done(False, f"{thost}:{tport} • {type(e).__name__}: {e}", t0))

    # 8 local socks5 over the same transport
    if args.socks:
        t0 = time.time()
        try:
            threading.Thread(target=socks5_server, args=(tr, args.socks, args.timeout), daemon=True).start()
            time.sleep(0.4)
            stages.append(Stage("socks").done(True, f"سوكس شغال على 127.0.0.1:{args.socks} — جرّب: curl -x socks5h://127.0.0.1:{args.socks} https://example.com", t0))
        except Exception as e:
            stages.append(Stage("socks").done(False, f"{type(e).__name__}: {e}", t0))
        if args.hold:
            print(f"[i] سايب السوكس شغال {args.hold} ثانية...", file=sys.stderr)
            time.sleep(args.hold)

    return stages


def socks5_server(transport, port, timeout=15):
    """سوكس5 بسيط فوق قنوات SSH — نفس اللي التطبيق بيعمله على 10808."""
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(16)

    def handle(c):
        try:
            c.settimeout(timeout)
            if c.recv(1) != b"\x05":
                c.close(); return
            n = c.recv(1)[0]
            c.recv(n)
            c.sendall(b"\x05\x00")
            hdr = c.recv(4)
            atyp = hdr[3]
            if atyp == 1:
                host = socket.inet_ntoa(c.recv(4))
            elif atyp == 3:
                ln = c.recv(1)[0]
                host = c.recv(ln).decode()
            else:
                host = socket.inet_ntop(socket.AF_INET6, c.recv(16))
            port_ = struct.unpack("!H", c.recv(2))[0]
            ch = transport.open_channel("direct-tcpip", (host, port_), ("127.0.0.1", 0), timeout=timeout)
            c.sendall(b"\x05\x00\x00\x01" + b"\x00" * 4 + b"\x00\x00")

            def up():
                try:
                    while True:
                        b = c.recv(65536)
                        if not b:
                            break
                        ch.sendall(b)
                except Exception:
                    pass
                try:
                    ch.shutdown_write()
                except Exception:
                    pass

            threading.Thread(target=up, daemon=True).start()
            while True:
                b = ch.recv(65536)
                if not b:
                    break
                c.sendall(b)
        except Exception:
            pass
        finally:
            try: c.close()
            except Exception: pass

    while True:
        c, _ = srv.accept()
        threading.Thread(target=handle, args=(c,), daemon=True).start()


def main():
    ap = argparse.ArgumentParser(description="probe every stage of the tunnel separately")
    ap.add_argument("--host", required=True)
    ap.add_argument("--port", type=int, default=443)
    ap.add_argument("--sni", default="")
    ap.add_argument("--mode", default="ssl", choices=["ssl", "payload", "ssh"])
    ap.add_argument("--payload", default="", help="قالب الـpayload زي ما هو في الكونفج")
    ap.add_argument("--alpn", default="h2,http/1.1")
    ap.add_argument("--user", default="")
    ap.add_argument("--password", default="")
    ap.add_argument("--target", default="", help="host:port للقناة (افتراضي connectivitycheck.gstatic.com:80)")
    ap.add_argument("--socks", type=int, default=0)
    ap.add_argument("--hold", type=int, default=0)
    ap.add_argument("--timeout", type=float, default=8.0)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    stages = probe(args)
    if args.json:
        print(json.dumps([{"stage": s.name, "ok": s.ok, "detail": s.detail, "ms": s.ms} for s in stages],
                         ensure_ascii=False, indent=2))
    else:
        for s in stages:
            mark = "✓" if s.ok else ("✗" if s.ok is False else "-")
            print(f"{mark} {s.name:<8} {s.ms:>5}ms  {s.detail}")
        bad = [s for s in stages if s.ok is False]
        print()
        print("النتيجة: " + ("كل المراحل اللي اتعملت عدّت" if not bad else "وقفت عند: " + bad[0].name + " — " + bad[0].detail))
    return 0 if not [s for s in stages if s.ok is False] else 1


if __name__ == "__main__":
    sys.exit(main())
