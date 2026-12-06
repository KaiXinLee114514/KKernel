#!/usr/bin/env python3
"""QEMU guestfwd 用的自签证书 TLS 服务器(M12 证书链验证反向用例)。

自签证书 -> 内核必须拒绝(未知 CA)。TLS 走 stdin/stdout 管道
(ssl.MemoryBIO),所以单独包一层:设置 KK_TLS=1 后转到 guestfwd_http.py。
"""
import os
import sys

here = os.path.dirname(os.path.abspath(__file__))
target = os.path.join(here, "guestfwd_http.py")
env = dict(os.environ)
env["KK_TLS"] = "1"
os.execve(sys.executable, [sys.executable, target], env)
