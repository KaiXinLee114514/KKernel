#!/usr/bin/env python3
"""把 html 文件转成 NASM 数据段包含文件(build/*.inc)，供内核内嵌默认主页使用。

用法: embed_html.py <输入.html> <输出.inc>
"""
import sys

def main():
    if len(sys.argv) != 3:
        print("usage: embed_html.py <input.html> <output.inc>", file=sys.stderr)
        return 1
    src, dst = sys.argv[1], sys.argv[2]
    data = open(src, "rb").read()
    lines = [
        "; 本文件由 tools/embed_html.py 从 %s 生成，不要手改。" % src,
        "home_page_html:",
    ]
    for i in range(0, len(data), 16):
        chunk = data[i:i + 16]
        lines.append("    db " + ", ".join("0x%02X" % b for b in chunk))
    lines.append("home_page_len equ $ - home_page_html")
    lines.append("")
    with open(dst, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines))
    print("embedded %s (%d bytes) -> %s" % (src, len(data), dst))
    return 0

if __name__ == "__main__":
    sys.exit(main())
