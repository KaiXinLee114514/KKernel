#!/usr/bin/env python3
"""QEMU guestfwd 用的最小 HTTP/1.0 服务器。

qemu_test.py 的 --net 用例用:
    -netdev user,id=knet,guestfwd=tcp:10.0.2.100:8080-cmd:tests/guestfwd_http.py

QEMU 把 guest 发往 10.0.2.100:8080 的 TCP 连接交给本进程:
stdin = guest 发来的字节,stdout = 回给 guest 的字节。读到空行(请求头结束)
后回一个固定的 HTML 页面,然后退出(连接关闭,内核收到 FIN)。

页面是给 `tcp` 和 `browse` 两个用例共用的:
- `tcp` 只会打印状态行 HTTP/1.0 200 OK;
- `browse` 会剥离标签/解实体,渲染出可见文本(断言见 qemu_test.py)。
"""
import sys

while True:
    line = sys.stdin.buffer.readline()
    if not line:
        break
    if line in (b"\r\n", b"\n"):
        break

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
    b"</body></html>\n"
)
RESP = (
    b"HTTP/1.0 200 OK\r\n"
    b"Content-Type: text/html\r\n"
    b"Content-Length: " + str(len(BODY)).encode() + b"\r\n"
    b"Connection: close\r\n"
    b"\r\n" + BODY
)
sys.stdout.buffer.write(RESP)
sys.stdout.buffer.flush()
