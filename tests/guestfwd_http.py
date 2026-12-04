#!/usr/bin/env python3
"""QEMU guestfwd 用的最小 HTTP/1.0 服务器。

qemu_test.py 的 --net 用例用:
    -netdev user,id=knet,guestfwd=tcp:10.0.2.100:8080-cmd:tests/guestfwd_http.py

QEMU 把 guest 发往 10.0.2.100:8080 的每个 TCP 连接交给本进程一次:
stdin = guest 发来的字节,stdout = 回给 guest 的字节。读到空行(请求头结束)后
按请求路径回不同页面,然后退出(连接关闭,内核收到 FIN)。

页面是给 `tcp` / `browse` / `follow` 用例共用的:
- `tcp` 只打印状态行(HTTP/1.0 200 OK);
- `browse` 剥标签/解实体渲染可见文本,并收集 <a href> 链接(页面里有相对/
  根相对/绝对三种链接,供 `links` / `follow` 断言);
- `follow` 打开上一页的第 n 个链接;`/redir` 用来测 302 重定向跟随。
"""
import sys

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


def respond(status: str, body: bytes, extra: bytes = b""):
    return (
        b"HTTP/1.0 " + status + b"\r\n"
        b"Content-Type: text/html\r\n"
        + extra +
        b"Content-Length: " + str(len(body)).encode() + b"\r\n"
        b"Connection: close\r\n"
        b"\r\n" + body
    )


if path == "/":
    BODY = (
        b"<html><head><title>KKernel Test Page</title>"
        b"<style>body{color:red}</style></head>\n"
        b"<body><h1>Welcome to KKernel</h1>\n"
        b"<p>Hello &amp; welcome to the text browser.</p>\n"
        b"<script>var secret = 42;</script>\n"
        b"<br>line two &lt;tag&gt;\n"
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
    RESP = respond(b"200 OK", BODY)
elif path == "/page2":
    BODY = (
        b"<html><body><h1>Page Two</h1>"
        b"<p>This is page two.</p>"
        b"<p>Back to <a href=\"/\">home</a>.</p></body></html>\n"
    )
    RESP = respond(b"200 OK", BODY)
elif path == "/page3":
    BODY = b"<html><body><h1>Page Three</h1><p>Relative link works.</p></body></html>\n"
    RESP = respond(b"200 OK", BODY)
elif path == "/page4":
    BODY = b"<html><body><h1>Page Four</h1><p>Absolute link works.</p></body></html>\n"
    RESP = respond(b"200 OK", BODY)
elif path.startswith("/search"):
    # 表单页 + 提交后的结果页(M9 输入框测试用)
    if "?" in path:
        q = path.split("?", 1)[1]
        q = q.split("q=", 1)[1].split("&", 1)[0] if "q=" in q else ""
        from urllib.parse import unquote
        q = unquote(q.replace("+", " "))
        q = q.replace("<", "&lt;").replace(">", "&gt;")
        BODY = (
            b"<html><body><h1>Search</h1><p>Results for "
            + q.encode("utf-8")
            + b"</p></body></html>\n"
        )
        RESP = respond(b"200 OK", BODY)
    else:
        BODY = (
            b"<html><body><h1>Search</h1>"
            b"<form action=\"/search\" method=\"get\">"
            b"<input type=\"text\" name=\"q\" value=\"\">"
            b"<input type=\"submit\" value=\"Search\">"
            b"</form></body></html>\n"
        )
        RESP = respond(b"200 OK", BODY)
elif path == "/redir":
    RESP = respond(b"302 Found", b"", extra=b"Location: /page2\r\n")
else:
    BODY = b"<html><body><h1>404 Not Found</h1></body></html>\n"
    RESP = respond(b"404 Not Found", BODY)

sys.stdout.buffer.write(RESP)
sys.stdout.buffer.flush()
