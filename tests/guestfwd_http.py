#!/usr/bin/env python3
"""QEMU guestfwd 用的最小 HTTP/1.0 服务器(以及自签证书的 TLS 版本)。

qemu_test.py 的 --net 用例用两条 guestfwd:
    -netdev user,id=knet,
      guestfwd=tcp:10.0.2.100:8080-cmd:tests/guestfwd_http.py,
      guestfwd=tcp:10.0.2.100:8443-cmd:env KK_TLS=1 tests/guestfwd_http.py

QEMU 把 guest 发往对应地址的每个 TCP 连接交给本进程一次:
stdin = guest 发来的字节,stdout = 回给 guest 的字节。读完请求头后按请求路径
回不同页面,然后退出(连接关闭,内核收到 FIN)。

KK_TLS=1 时走 TLS 版本:自签证书(RSA 2048,CN=guestfwd.invalid),用
ssl.MemoryBIO 在 stdin/stdout 管道上跑 TLS(TLS 走管道,不能直接 wrap socket)。
它用来测 M12 证书链验证:内核必须拒绝这条链(未知 CA),即
BR_ERR_X509_NOT_TRUSTED(62)。

HTTP 页面是给 `tcp` / `browse` / `follow` 用例共用的:
- `tcp` 只打印状态行(HTTP/1.0 200 OK);
- `browse` 剥标签/解实体渲染可见文本,并收集 <a href> 链接(页面里有相对/
  根相对/绝对三种链接,供 `links` / `follow` 断言);
- `follow` 打开上一页的第 n 个链接;`/redir` 用来测 302 重定向跟随。
"""
import os
import sys

"""Embedded self-signed cert/key for the TLS guestfwd mode (generated locally, test-only)."""

TLS_KEY_PEM = """-----BEGIN PRIVATE KEY-----
MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQDCu235eKk4m2kB
sPJ9fmYw92deAxowbfndQhyUaUawpF3zR3VjDJonBc7rr66UEt9rDk8Rvmlj4x7g
SaXDbhcSy6Q1lQQV0VY5ddePByf7OEy5HAJe2CjgdbjZlVqxam4d+j2yh3A9xRUx
RPMpOgroM378YeR+pSL+yKEeC/dEkFQSbjLwNpPGhpKZ/i7yqMIYtbLW0RgJLk5w
hzGdrq+Eh0Oh7GhRoxDoIXjYLP6xnJKclELrldgRg2rKK9+YwodlJr3cmXjbY1eO
5oxv0YF4SoG4qqFOBP/8gasVA2oX7e1hdTDSY+Vsmf70jebzEY4tcPIiG+LIDSzf
KF5ElOvVAgMBAAECggEAEQ8k4Po0TuB0eEC1WY+RacA+trJsYKo9vaedQ9YeKnrX
vSh5LOJtfbYpTKXhFBk8J8+C10HYTzcWHR1uj1qNXGjpG4WQrE2gsVt0tROyKbSi
qgO9ZGwo1pMRjMQkBA9YErm5nnJ1f3/MrbqF18p9Kp7aRMdZokuar3nJfY2cTY31
GgmRSHxb/gbd33k653V4Nqm3UfOso0UTfUeoCDCPy6+cfrYcuHhdJ3g01sTOKbZw
/HM/zEDEfL3zbA1n5d8GVprXy0hpjxuYeRo+H9wwLfiHuk0OxEqCiS9S6evoUEbj
yscne3vTsXccc7YpZFdWQJDQdZFoWnsQcF81uDUHCQKBgQDp5sgvfPSffsjt/xDX
cIc8W3/sOdDIWj7AyyCOwdUW1e7QBByRk703HemxL3GsNXKKIlTg94J5sTSWTn6Z
/+5RI6c6xZJ3aQUv22ION1ljpayPtdzddr6+l29sHf1ep/FSlIDaitHmYWoUAtig
cEXd3kXATWO2rziTWVLa06Cg3QKBgQDVIUj2hyvzQn8k3PWvf1mHyMjBSdpfZ1Zu
ps9lizd4JJKUfKTB1jThWBjX4TKxDC8VzbKaK25D1XVtF0HyafUkpfkAPHZXfhw5
y7hXMzoldnaWEEeGZzg3qmRdTBYTRukgiiOrHcPRNwFTR9PtGPaUaWJq8b32FOkG
evVsoymLWQKBgB1DIRJH2LbHfs2/llTNoC2d6OAdz4/xMl6eSwFxIH6N3yWpDgXs
bMSjemQPYnI/8Yd0ihfm/yzITaLsSQxtJ1yBUF+a7hsASYTWNms+43EC/hawkuQm
AfEIMwlcqyEXc6p4J7KvoVjoIQRF4uIXibYbI7DOPcZSH4rXpvT3euYFAoGBAL8J
7tTLpOGPoVfxl2ePxzinCQv4nv0VK6xTaWOjvjy6y4i9kREOaKf0x4/6E+4O9cWd
c5Iti9DR7UezqTEZONt4yhEkIQ+bwsErkjjXei9KWFF6liIrM4DyArR+FuuAjEbW
i9I+A9/sZgu4PoYv8hZlwAoMVjHV3GoqnQKb3glBAoGBAL1GmiEXNevGat61suRU
dd1SZfSm5R91iYj1kaNnwl7lis30pMRMxIDcoNpKgrdH7fpNcLKce+K08+LpwRye
fhSrTveh+oSWeRS9LGNEAyt1f11PoYXmgfn9fGXQP1OOenIXQ168VdYsNVimZrZG
HJ3KfiJo8GxyNpHHilwRPkx/
-----END PRIVATE KEY-----
"""

TLS_CERT_PEM = """-----BEGIN CERTIFICATE-----
MIIDIjCCAgqgAwIBAgIUIrUvxpV8b9JA+b9+jR9bEWBCD4swDQYJKoZIhvcNAQEL
BQAwFTETMBEGA1UEAwwKMTAuMC4yLjEwMDAeFw0yNjEyMDYwNjM5MjlaFw0zNjEy
MDMwNjM5MjlaMBUxEzARBgNVBAMMCjEwLjAuMi4xMDAwggEiMA0GCSqGSIb3DQEB
AQUAA4IBDwAwggEKAoIBAQDCu235eKk4m2kBsPJ9fmYw92deAxowbfndQhyUaUaw
pF3zR3VjDJonBc7rr66UEt9rDk8Rvmlj4x7gSaXDbhcSy6Q1lQQV0VY5ddePByf7
OEy5HAJe2CjgdbjZlVqxam4d+j2yh3A9xRUxRPMpOgroM378YeR+pSL+yKEeC/dE
kFQSbjLwNpPGhpKZ/i7yqMIYtbLW0RgJLk5whzGdrq+Eh0Oh7GhRoxDoIXjYLP6x
nJKclELrldgRg2rKK9+YwodlJr3cmXjbY1eO5oxv0YF4SoG4qqFOBP/8gasVA2oX
7e1hdTDSY+Vsmf70jebzEY4tcPIiG+LIDSzfKF5ElOvVAgMBAAGjajBoMB0GA1Ud
DgQWBBTUUQS61NhnHSMzLWJbscQ4s3hd+DAfBgNVHSMEGDAWgBTUUQS61NhnHSMz
LWJbscQ4s3hd+DAPBgNVHRMBAf8EBTADAQH/MBUGA1UdEQQOMAyCCjEwLjAuMi4x
MDAwDQYJKoZIhvcNAQELBQADggEBAGHKvMK44Djet/AhHmpDCMWByUhThrT8WO5C
obn1CY4/+tF3kTqBH8uMQL8qACYu+mLu2qKpvdIeWGVevIrzKIKLv47eaKxwUJzg
px6NEK/I52R7pVh7Kc+qnv+/IUiPygp4kWSZBI4EyAR3MoZV4y5bM8xAzOvBge0+
cyWgPDoF8tFdRCVIXBUc14OMokfspRLmCfTrhsOu5ULj/6GfC/a8aM1OQJ4xk2nX
oQINvDiJTPHZRmBjmyP7bjByocIyYH6/7LF1WAJVoqIyRu3b+4Zi5FDacvOEFkZF
jMZf7PYTj+94i3UTs3lvP0u1GZV8h7lrepZgAwrJHi+mXK1P404=
-----END CERTIFICATE-----
"""


def build_response(path: str) -> bytes:
    if path == "/":
        body = (
            b"<html><head><title>Hidden Title Text</title>"
            b"<style>body{color:red}</style></head>\n"
            b"<body><h1>Welcome to KKernel</h1>\n"
            b"<p>Hello &amp; welcome to the text browser.</p>\n"
            b"<script>var secret = 42;</script>\n"
            b"<br>line two &lt;tag&gt;\n"
            b"<p>BR before<br>BR after</p>\n"
            b"<center>CENTERED</center>\n"
            b"<div>tail after center</div>\n"
            b"<ul><li>item one</li><li>item two</li></ul>\n"
            b"<pre>  pre  formatted\n  second line</pre>\n"
            b"<hr>\n"
            b"<img src=\"x.png\">\n"
            b"<h2>Links</h2>\n"
            b"<p><a href=\"/page2\">Page Two</a> and "
            b"<a href=\"page3\">Page Three</a> and "
            b"<a href=\"http://10.0.2.100:8080/page4\">Absolute Page Four</a></p>\n"
            b"</body></html>\n"
        )
        return respond(b"200 OK", body)
    if path == "/cjk":
        # 60 个汉字(每个 2 格宽)→ 应该折成两行;标题不应显示
        text = "中文排版折行测试"
        body = (
            b"<html><head><title>hidden cjk title</title></head>"
            b"<body><p>"
            + (text * 8).encode("utf-8")
            + b"</p></body></html>\n"
        )
        return respond(b"200 OK", body)
    if path == "/page2":
        body = (
            b"<html><body><h1>Page Two</h1>"
            b"<p>This is page two.</p>"
            b"<p>Back to <a href=\"/\">home</a>.</p></body></html>\n"
        )
        return respond(b"200 OK", body)
    if path == "/page3":
        body = b"<html><body><h1>Page Three</h1><p>Relative link works.</p></body></html>\n"
        return respond(b"200 OK", body)
    if path == "/page4":
        body = b"<html><body><h1>Page Four</h1><p>Absolute link works.</p></body></html>\n"
        return respond(b"200 OK", body)
    if path.startswith("/search"):
        if "?" in path:
            q = path.split("?", 1)[1]
            q = q.split("q=", 1)[1].split("&", 1)[0] if "q=" in q else ""
            from urllib.parse import unquote
            q = unquote(q.replace("+", " "))
            q = q.replace("<", "&lt;").replace(">", "&gt;")
            body = (
                b"<html><body><h1>Search</h1><p>Results for "
                + q.encode("utf-8")
                + b"</p></body></html>\n"
            )
            return respond(b"200 OK", body)
        body = (
            b"<html><body><h1>Search</h1>"
            b"<form action=\"/search\" method=\"get\">"
            b"<input type=\"text\" name=\"q\" value=\"\">"
            b"<input type=\"submit\" value=\"Search\">"
            b"</form></body></html>\n"
        )
        return respond(b"200 OK", body)
    if path == "/redir":
        return respond(b"302 Found", b"", extra=b"Location: /page2\r\n")
    body = b"<html><body><h1>404 Not Found</h1></body></html>\n"
    return respond(b"404 Not Found", body)


def respond(status: bytes, body: bytes, extra: bytes = b"") -> bytes:
    return (
        b"HTTP/1.0 " + status + b"\r\n"
        b"Content-Type: text/html\r\n"
        + extra +
        b"Content-Length: " + str(len(body)).encode() + b"\r\n"
        b"Connection: close\r\n"
        b"\r\n" + body
    )


def request_path(req: bytes) -> str:
    for line in req.split(b"\r\n"):
        if line.upper().startswith(b"GET "):
            parts = line.split()
            if len(parts) >= 2:
                return parts[1].decode("latin-1")
            break
    return "/"


def serve_plain() -> None:
    path = "/"
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            break
        if line in (b"\r\n", b"\n"):
            break
        if line.upper().startswith(b"GET "):
            parts = line.split()
            if len(parts) >= 2:
                path = parts[1].decode("latin-1")
    sys.stdout.buffer.write(build_response(path))
    sys.stdout.buffer.flush()


def serve_tls() -> None:
    """在 stdin/stdout 管道上跑 TLS(ssl.MemoryBIO),给内核 M12 用例拒绝用。"""
    import ssl
    import tempfile

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    with tempfile.NamedTemporaryFile("wb", delete=False) as fc, \
            tempfile.NamedTemporaryFile("wb", delete=False) as fk:
        fc.write(TLS_CERT_PEM.encode())
        fk.write(TLS_KEY_PEM.encode())
        cert_path, key_path = fc.name, fk.name
    try:
        ctx.load_cert_chain(cert_path, key_path)
        incoming = ssl.MemoryBIO()
        outgoing = ssl.MemoryBIO()
        obj = ctx.wrap_bio(incoming, outgoing, server_side=True)

        def flush() -> None:
            data = outgoing.read()
            if data:
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()

        def feed() -> bool:
            data = os.read(0, 65536)
            if not data:
                return False
            incoming.write(data)
            return True

        # 握手:收 ClientHello 回 ServerHello/Certificate...;客户端拒绝自签证书
        # 后会发 alert,这里把 alert 写回去或直接退出即可。
        while True:
            try:
                obj.do_handshake()
                break
            except ssl.SSLWantReadError:
                flush()
                if not feed():
                    return
            except ssl.SSLError:
                flush()
                return
            flush()
        # do_handshake() 成功后,服务端的 Finished 记录已经写进 outgoing BIO,
        # 但上面循环的 flush() 在 break 时被跳过了 —— 这里必须补一次,
        # 否则客户端永远等不到 ServerFinished(会一直卡在握手里)。
        flush()

        # 握手成功(理论上不会发生):读请求并回一个页面。
        req = b""
        while b"\r\n\r\n" not in req and len(req) < 65536:
            try:
                chunk = obj.read(4096)
            except ssl.SSLWantReadError:
                flush()          # 可能还有挂起的手握/记录数据
                if not feed():
                    return
                continue
            if not chunk:
                break
            req += chunk
        try:
            obj.write(build_response(request_path(req)))
            flush()
        except ssl.SSLError:
            pass
    finally:
        try:
            os.unlink(cert_path)
        except OSError:
            pass
        try:
            os.unlink(key_path)
        except OSError:
            pass


if __name__ == "__main__":
    if os.environ.get("KK_TLS") == "1":
        serve_tls()
    else:
        serve_plain()
