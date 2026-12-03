#!/usr/bin/env python3
"""QEMU guestfwd 用的最小 HTTP/1.0 服务器。

qemu_test.py 的 --net 用例用:
    -netdev user,id=knet,guestfwd=tcp:10.0.2.100:8080-cmd:tests/guestfwd_http.py

QEMU 把 guest 发往 10.0.2.100:8080 的 TCP 连接交给本进程:
stdin = guest 发来的字节,stdout = 回给 guest 的字节。读到空行(请求头结束)
后回一个固定的 HTTP/1.0 200 响应,然后退出(连接关闭,内核收到 FIN)。
"""
import sys

REQ = b""
while True:
    line = sys.stdin.buffer.readline()
    if not line:
        break
    REQ += line
    if line in (b"\r\n", b"\n"):
        break

BODY = b"<html><body>hello from guestfwd</body></html>\n"
RESP = (
    b"HTTP/1.0 200 OK\r\n"
    b"Content-Type: text/html\r\n"
    b"Content-Length: " + str(len(BODY)).encode() + b"\r\n"
    b"Connection: close\r\n"
    b"\r\n" + BODY
)
sys.stdout.buffer.write(RESP)
sys.stdout.buffer.flush()
