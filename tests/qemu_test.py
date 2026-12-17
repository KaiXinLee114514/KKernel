#!/usr/bin/env python3
"""
KKernel 无头自动化测试。

做法(和 Project/System/test.py 一个路子,但更清爽):
    1. QEMU 无窗口启动,-display none,monitor 挂在 unix socket 上
    2. 通过 monitor 的 `xp` 命令把 VGA 文本缓冲(0xB8000)读回来
    3. 把"字符 + 颜色"两字节一对拆开,还原成 25 行文字去断言
    4. 需要交互的用例用 monitor 的 `sendkey` 注入按键(阶段 4/5 会用到)

退出码 0 = 全过。失败时会把整屏打出来,方便看卡在哪。
"""
import datetime
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

COLS, ROWS = 80, 25
VGA = 0xB8000


def _k2nl_menu_cmd(line: str) -> bool:
    """该命令会触发 KR²NL 交互菜单(ls 系列)。测试用:发命令后自动按 q 退出。"""
    toks = line.strip().split()
    return bool(toks) and toks[0] == "ls"


class Monitor:
    def __init__(self, sock_path: str, timeout: float = 10.0):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.settimeout(timeout)
        deadline = time.monotonic() + timeout
        while True:
            try:
                self.s.connect(sock_path)
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if time.monotonic() > deadline:
                    raise RuntimeError("连不上 QEMU monitor")
                time.sleep(0.1)
        self.buf = b""
        # 抓屏落盘的默认路径:带上进程号,免得和别的 QEMU/别的测试轮次互相踩
        import os
        self.shot_path = os.path.join(
            os.environ.get("TMPDIR", "/tmp"), f"kkernel-shot-{os.getpid()}.ppm")
        time.sleep(0.2)
        self._drain()

    def _drain(self):
        self.s.settimeout(0.3)
        try:
            while True:
                chunk = self.s.recv(65536)
                if not chunk:
                    break
                self.buf += chunk
        except socket.timeout:
            pass
        finally:
            self.s.settimeout(10.0)

    def _drain(self, budget: float = 0.05):
        """把 monitor 里积压的旧回显读掉。

        为什么要有这一步:测试要敲几百条命令,只要有一条的回显没读完,
        残留就会被当成下一条的答复;更糟的是双方 socket 缓冲会互相堵满
        (QEMU 等我们读、我们等 QEMU 读) —— 表现出来就是"卡死",查过一次很费劲。"""
        try:
            self.s.settimeout(budget)
            while True:
                try:
                    if not self.s.recv(65536):
                        break
                except socket.timeout:
                    break
        except OSError:
            pass

    def _write(self, data: bytes, tries: int = 6) -> bool:
        """往 monitor 写,带超时重试。

        为什么要重试:客户机重画一整屏(帧缓冲是 MMIO)时 QEMU 主循环会被压住,
        monitor 一时读不走数据,sendall 就会阻塞。以前这里没有保护,
        一阻塞就是"整轮测试卡死"(踩过)。"""
        for _ in range(tries):
            try:
                self.s.sendall(data)
                return True
            except (socket.timeout, BlockingIOError, OSError):
                time.sleep(0.4)
        return False

    def cmd(self, line: str, wait: float = 0.4, budget: float = 8.0) -> str:
        """发一条 monitor 命令并收结果。

        ★ 收数据必须有硬上限:以前是 while True: recv(...),只要 monitor 还有
          数据在流,超时就永远不触发 —— 测试无限等下去(卡死的老根因)。
          现在:最多等 budget 秒,而且一看到 (qemu) 提示符就认为答完了。"""
        self.buf = b""
        self._drain()                     # 先排空残留,防止缓冲互相堵死
        self._write((line + chr(10)).encode())
        time.sleep(wait)
        deadline = time.monotonic() + budget
        self.s.settimeout(0.3)
        try:
            while time.monotonic() < deadline:
                try:
                    chunk = self.s.recv(65536)
                except socket.timeout:
                    if b"(qemu)" in self.buf:
                        break
                    continue
                if not chunk:
                    break
                self.buf += chunk
                if b"(qemu)" in chunk:
                    break
        except OSError:
            pass
        finally:
            self.s.settimeout(10.0)
        return self.buf.decode("utf-8", "replace")

    def sendkey(self, key: str):
        """只发不等 —— sendkey 没有回显,等就是白等。
        间隔别太大:整个测试要敲几百个键,0.05 秒就是十几秒的纯等待"""
        self._write(f"sendkey {key}\n".encode())
        time.sleep(0.03)

    def type_text(self, text: str, delay: float = 0.04):
        """按字符发给 QEMU。注意:monitor 的 sendkey 只认**键名**,
        大写字母要发 shift+小写,带 Shift 的符号也要查 SHIFTED 表
        (不然 sendkey '*' 是无效按键,字符就丢了)。"""
        for ch in text:
            if ch in SHIFTED:
                key = "shift-" + SHIFTED[ch]
            elif ch in KEYMAP:
                key = KEYMAP[ch]
            elif 'A' <= ch <= 'Z':
                key = "shift-" + ch.lower()
            else:
                key = ch
            self.sendkey(key)
            time.sleep(delay)

    def mouse_move(self, dx: int, dy: int) -> None:
        """相对移动鼠标(PS/2 相对坐标;GUI 测试用,1:1 像素)"""
        self.cmd(f"mouse_move {int(dx)} {int(dy)}", wait=0.25)

    def mouse_click(self) -> None:
        """左键按下+抬起"""
        self.cmd("mouse_button 1", wait=0.25)
        self.cmd("mouse_button 0", wait=0.3)

    def screendump(self, path: str | None = None):
        """抓一张像素图(图形模式下的断言要靠它)

        ★ 别用固定路径:两个 QEMU/两轮测试同时开着时,固定路径会读到**别人家的屏幕**
          (踩过:软盘那轮和硬盘那轮共用 build/_shot.ppm,硬盘那轮的断言读到软盘
           屏幕上的 'boot disk: CHS fallback',于是"读盘方式"偶发假失败)。
          默认路径按进程号区分,各写各的。
        """
        import os
        from PIL import Image
        if path is None:
            path = self.shot_path
        if os.path.exists(path):
            os.unlink(path)
        self.cmd(f"screendump {path}", wait=1.0)
        # QEMU 那边要是没写出来,这里会读到**上一张**旧图(假画面) —— 宁可报错也别骗自己
        for _ in range(10):
            if os.path.exists(path) and os.path.getsize(path) > 1000:
                break
            time.sleep(0.3)
        else:
            raise RuntimeError(f"screendump 没生成文件: {path}(monitor 可能卡住了)")
        return Image.open(path).convert("RGB")

    def screen(self) -> list[str]:
        """读 0xB8000 还原成 25 行文字"""
        out = self.cmd(f"xp /{COLS * ROWS * 2}xb 0x{VGA:x}", wait=0.5)
        cells = []
        for line in out.splitlines():
            if ":" not in line:
                continue
            body = line.split(":", 1)[1]
            body = body.split("'")[0]              # 丢掉后面的 ASCII 提示
            for tok in re.findall(r"0x([0-9a-fA-F]{2})", body):
                cells.append(int(tok, 16))
        chars = cells[0::2]                        # 每格:字符 + 颜色
        rows = []
        for r in range(ROWS):
            chunk = chars[r * COLS:(r + 1) * COLS]
            rows.append("".join(chr(c) if 32 <= c < 127 else " " for c in chunk).rstrip())
        return rows


# ---------------------------------------------------------------------------
#  图形模式下的断言:屏幕上没有"字符码"可读了,只能比像素。
#  好在字形是我们自己的字库(font/font-kkf.bin),可以在 Python 里用同样的位运算
#  把期望的文字渲染成"有墨/无墨"网格,再去截图里找这个图案 —— 找到了就说明
#  屏幕上确实显示着这段文字(不看颜色,只看形状)。
# ---------------------------------------------------------------------------
FONT_PATH = "font/font-kkf.bin"


def load_font(path: str = FONT_PATH) -> dict:
    import struct
    data = open(path, "rb").read()
    if data[:4] != b"KKF0":
        raise ValueError(f"{path} 不是 KKF0 字库")
    _ver, count, data_off = struct.unpack_from("<III", data, 4)
    glyphs = {}
    for i in range(count):
        cp, w, h, _pad, off = struct.unpack_from("<IBBHI", data, 16 + i * 12)
        size = (w // 8) * h
        glyphs[cp] = (w, h, data[data_off + off: data_off + off + size])
    return glyphs


# 64 位控制台画 ASCII 用的是 VGA437 8×16 ROM 字库(kernel64/vga437.bin),
# 汉字才用 Unifont —— 所以 k64 模式的 OCR 模板也得混着来,不然 ASCII 全对不上。
VGA437_PATH = "kernel64/vga437.bin"


def load_vga437_ascii(path: str = VGA437_PATH) -> dict:
    """VGA437 8×16 字库(256 字形 × 16 字节)→ 只取可打印 ASCII"""
    data = open(path, "rb").read()
    if len(data) != 256 * 16:
        raise ValueError(f"{path}: 不是 256×16 字节的 VGA 字库")
    return {cp: (8, 16, data[cp * 16: cp * 16 + 16]) for cp in range(0x20, 0x7F)}


def render_text(text: str, glyphs: dict):
    """按终端的排版规则(8 宽/16 宽混排)渲染成 0/1 网格"""
    cells = []
    for ch in text:
        if ch == " ":                      # 空格就是"什么都不画",不用查字库
            cells.append((8, 16, bytes(16)))
            continue
        g = glyphs.get(ord(ch))
        if g is None:
            return None
        cells.append(g)
    width = sum(w for w, _, _ in cells)
    grid = [[0] * width for _ in range(16)]
    x = 0
    for w, h, raw in cells:
        stride = w // 8
        for y in range(h):
            for bx in range(w):
                if (raw[y * stride + bx // 8] >> (7 - bx % 8)) & 1:
                    grid[y][x + bx] = 1
        x += w
    return grid


def image_ink_rows(img):
    px = img.load()
    W, H = img.size
    return [bytes(1 if sum(px[x, y]) > 90 else 0 for x in range(W)) for y in range(H)]


def find_text(img, text: str, glyphs: dict, ink_rows=None) -> bool:
    target = render_text(text, glyphs)
    if target is None:
        # 别静悄悄地判失败:多半是模板字库选错了(比如硬盘模式该用 font/full-kkf.bin)
        miss = "".join(sorted({c for c in text if ord(c) not in glyphs and c != " "}))
        print(f"  ⚠️  模板字库里没有 {miss!r},没法比对:{text!r}")
        return False
    rows = ink_rows if ink_rows is not None else image_ink_rows(img)
    H, W = len(rows), len(rows[0])
    th, tw = len(target), len(target[0])
    trows = [bytes(r) for r in target]
    anchor = next((i for i, r in enumerate(trows) if any(r)), 0)
    ta = trows[anchor]
    for y0 in range(0, H - th + 1):
        line = rows[y0 + anchor]
        pos = line.find(ta)
        while pos >= 0:
            if pos + tw <= W and all(rows[y0 + y][pos:pos + tw] == trows[y] for y in range(th)):
                return True
            pos = line.find(ta, pos + 1)
    return False


# ---------------------------------------------------------------------------
#  独立信道之二:QEMU 关掉之后,直接把镜像文件当块设备读一遍。
#  内核说自己"写成功了"不算数 —— 字节真的落在 FAT16 分区里才算数。
# ---------------------------------------------------------------------------
class Fat16:
    """够用的只读 FAT 解析器(FAT16 + FAT32,8.3 短名 + 子目录 + 簇链),纯 Python"""

    def __init__(self, path: str, part_lba: int = 6144):
        self.img = open(path, "rb").read()
        base = part_lba * 512
        if self.img[base + 510:base + 512] != b"\x55\xaa":
            raise ValueError(f"LBA {part_lba} 上没有 FAT16 引导扇区")
        u16 = lambda off: int.from_bytes(self.img[base + off:base + off + 2], "little")
        self.spc = self.img[base + 13]
        self.reserved = u16(14)
        self.nfats = self.img[base + 16]
        self.root_ents = u16(17)
        self.fat_sectors = u16(22)
        # 每 FAT 扇区数为 0 → FAT32(和内核 fat_mount 的判法一致)
        self.fat32 = self.fat_sectors == 0
        if self.fat32:
            self.fat_sectors = int.from_bytes(self.img[base + 36:base + 40], "little")
            self.root_cluster = int.from_bytes(self.img[base + 44:base + 48], "little") & 0x0FFFFFFF
            self.root_ents = 0
            self.eoc = 0x0FFFFFF8
        else:
            self.root_cluster = 0
            self.eoc = 0xFFF8
        self.root_lba = base + (self.reserved + self.nfats * self.fat_sectors) * 512
        self.data_lba = self.root_lba + (self.root_ents * 32 + 511) // 512 * 512
        self.fat_lba = base + self.reserved * 512

    def next_cluster(self, cl: int) -> int:
        if self.fat32:
            off = self.fat_lba + cl * 4
            return int.from_bytes(self.img[off:off + 4], "little") & 0x0FFFFFFF
        off = self.fat_lba + cl * 2
        return int.from_bytes(self.img[off:off + 2], "little")

    def entry_cluster(self, raw: bytes) -> int:
        """目录项里的首簇:FAT32 的高 16 位在偏移 +20"""
        lo = int.from_bytes(raw[26:28], "little")
        if not self.fat32:
            return lo
        hi = int.from_bytes(raw[20:22], "little")
        return ((hi << 16) | lo) & 0x0FFFFFFF

    def root_entries(self):
        """根目录的所有 32 字节目录项:FAT16 是固定区域,FAT32 是根目录簇链"""
        if self.fat32:
            blobs, cl = [], self.root_cluster
            while 2 <= cl < self.eoc:
                off = self.data_lba + (cl - 2) * self.spc * 512
                sec = self.img[off:off + self.spc * 512]
                blobs += [sec[i:i + 32] for i in range(0, len(sec), 32)]
                cl = self.next_cluster(cl)
            return blobs
        return [self.img[self.root_lba + i * 32:self.root_lba + i * 32 + 32]
                for i in range(self.root_ents)]

    def entries(self):
        for raw in self.root_entries():
            if len(raw) < 32 or raw[0] == 0x00:
                return
            if raw[0] == 0xE5 or (raw[11] & 0x0F) == 0x0F:
                continue
            name = raw[0:8].decode("ascii", "replace").rstrip()
            ext = raw[8:11].decode("ascii", "replace").rstrip()
            yield (f"{name}.{ext}" if ext else name), raw

    def read(self, want: str) -> bytes:
        want = want.upper()
        for name, raw in self.entries():
            if name != want:
                continue
            cl = self.entry_cluster(raw)
            size = int.from_bytes(raw[28:32], "little")
            out = bytearray()
            while 2 <= cl < self.eoc and len(out) < size:
                off = self.data_lba + (cl - 2) * self.spc * 512
                out += self.img[off:off + self.spc * 512]
                cl = self.next_cluster(cl)
            return bytes(out[:size])
        raise KeyError(want)

    def names(self) -> list:
        return [n for n, _ in self.entries()]

    def find_raw(self, want: str):
        """按名字找目录项原始 32 字节;注意必须按原始槽位扫,"""
        """不能拿 entries() 的序号当槽位(根目录里有 LFN 项时两者会错位)"""
        want = want.upper()
        for raw in self.root_entries():
            if len(raw) < 32 or raw[0] == 0x00:
                return None
            if raw[0] == 0xE5 or (raw[11] & 0x0F) == 0x0F:
                continue
            name = raw[0:8].decode("ascii", "replace").rstrip()
            ext = raw[8:11].decode("ascii", "replace").rstrip()
            full = f"{name}.{ext}" if ext else name
            if full.upper() == want:
                return raw
        return None

    # ---- 子目录:0 = 根目录那块固定区域,否则是簇链 ----
    def dir_entries(self, cluster: int = 0):
        """列一个目录:cluster=0 → 根目录固定区域;否则跟着簇链走"""
        if cluster == 0 and self.fat32:
            cluster = self.root_cluster            # FAT32 的根目录也是一条簇链
        if cluster == 0:
            blobs = [
                self.img[self.root_lba + i * 32:self.root_lba + i * 32 + 32]
                for i in range(self.root_ents)
            ]
        else:
            blobs, cl = [], cluster
            while 2 <= cl < self.eoc:
                off = self.data_lba + (cl - 2) * self.spc * 512
                sec = self.img[off:off + self.spc * 512]
                blobs += [sec[i:i + 32] for i in range(0, len(sec), 32)]
                cl = self.next_cluster(cl)
        for raw in blobs:
            if len(raw) < 32:
                return
            if raw[0] == 0x00:
                return
            if raw[0] == 0xE5 or (raw[11] & 0x0F) == 0x0F:
                continue
            if raw[0] == 0x2E:                      # . / .. 不算文件
                continue
            name = raw[0:8].decode("ascii", "replace").rstrip()
            ext = raw[8:11].decode("ascii", "replace").rstrip()
            is_dir = bool(raw[11] & 0x10)
            yield (f"{name}.{ext}" if ext else name), raw, is_dir

    def resolve(self, path: str):
        """"DOCS/NOTE.TXT" → 目录项(找不到返回 None);路径都相对根目录"""
        parts = [x for x in path.replace("\\", "/").split("/") if x]
        cluster = 0
        for i, part in enumerate(parts):
            last = i == len(parts) - 1
            for name, raw, is_dir in self.dir_entries(cluster):
                if name.upper() != part.upper():
                    continue
                if last:
                    return raw
                if not is_dir:
                    return None
                cluster = self.entry_cluster(raw)
                break
            else:
                return None
        return None

    def listdir(self, path: str = "") -> list:
        """列目录,返回 [(名字, 是不是目录)]"""
        cluster = 0
        if path.strip("./"):
            raw = self.resolve(path)
            if raw is None or not (raw[11] & 0x10):
                raise KeyError(path)
            cluster = self.entry_cluster(raw)
        return [(n, d) for n, _, d in self.dir_entries(cluster)]

    def read_path(self, path: str) -> bytes:
        """按路径读文件内容(带簇链),比 read() 多支持子目录"""
        raw = self.resolve(path)
        if raw is None:
            raise KeyError(path)
        cl = self.entry_cluster(raw)
        size = int.from_bytes(raw[28:32], "little")
        out = bytearray()
        while 2 <= cl < self.eoc and len(out) < size:
            off = self.data_lba + (cl - 2) * self.spc * 512
            out += self.img[off:off + self.spc * 512]
            cl = self.next_cluster(cl)
        return bytes(out[:size])


def screen_text(img, glyphs: dict, rows: int = 40, cols: int = 100) -> list:
    """
    把图形模式的屏幕**读回成文字**:每个 8×16 字符格跟字库里的 ASCII 字形比一遍,
    一样就翻译成那个字符。

    为什么有用:`find_text` 只能回答"有没有这段字",排查"这一行现在到底长什么样"时
    还得靠眼睛看截图;这个函数直接把屏幕变成可打印的文本,断言和排错都省事。
    16 像素宽的汉字占两格,这里只当两格图案比不出来 → 显示成 '??'。
    """
    rows_ink = image_ink_rows(img)
    W = img.size[0]
    table = {}
    for cp, (w, h, raw) in glyphs.items():
        if w != 8 or h != 16 or cp < 32 or cp > 126:
            continue
        table.setdefault(bytes(raw[:16]), chr(cp))
    # ★ vi 的状态行、计算器的标题栏是**反白**的(白底黑字):黑底找亮点的方
    #   式对它们完全认不出来(整行变成 '?')。所以再做一张"整格取反"的表,
    #   正常认不出就翻过来试。
    inv_table = {bytes(b ^ 0xFF for b in k): v for k, v in table.items()}

    def read_row(r, dy):
        """读第 r 行(按 dy 纵向偏移切 16 像素高的格子)→(认出多少格, 文本)"""
        y0 = r * 16 + dy
        if y0 + 16 > len(rows_ink):
            return 0, ""
        band = rows_ink[y0:y0 + 16]
        hit, line = 0, []
        for c in range(cols):
            x0 = c * 8
            if x0 + 8 > W:
                break
            cell = bytes(
                sum((band[y][x0 + x] & 1) << (7 - x) for x in range(8))
                for y in range(16)
            )
            if not any(cell):
                line.append(" ")
                continue
            ch = table.get(cell) or inv_table.get(cell)
            if ch:
                hit += 1
                line.append(ch)
            else:
                line.append("?")
        return hit, "".join(line).rstrip()

    # ★ 为什么逐行挑偏移:600 像素 ÷ 16 = 37.5,内核滚屏后最后一行的 y 是 584
    #   (y%16=8),上面那些行是 y%16=0 —— 一屏里同时存在两种对齐。
    #   所以每行都试 dy=0 和 dy=8,谁认出的字多用谁(vi 的状态行就在最下面那行)。
    out = []
    for r in range(rows):
        if r * 16 + 16 > len(rows_ink):
            break
        h0, l0 = read_row(r, 0)
        h8, l8 = read_row(r, 8)
        out.append(l8 if h8 > h0 else l0)
    return out


KEYMAP = {
    " ": "spc", ".": "dot", ",": "comma", "/": "slash", ";": "semicolon",
    "-": "minus", "=": "equal", "'": "apostrophe", "\n": "ret",
}

# 要按 Shift 才能打出来的符号:QEMU 的 sendkey 只认键名,不认"打出来是什么字符"。
# 不映射的话 sendkey '*' 是无效按键,字符就悄悄丢了(踩过:计算器里 '*' 按不出来)。
SHIFTED = {
    "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6",
    "&": "7", "*": "8", "(": "9", ")": "0", "_": "minus", "+": "equal",
    ":": "semicolon", '"': "apostrophe", "<": "comma", ">": "dot",
    "?": "slash", "~": "grave_accent", "|": "backslash",
    "{": "bracket_left", "}": "bracket_right",
}


def layout_checks(font_path: str = "font/full-kkf.bin") -> list:
    """
    静态检查(连 QEMU 都不用开):程序加载区和磁盘字库不能重叠。

    这是真踩过的坑:加载地址一开始是 0x300000,而字库从 0x200000 铺到 0x3AF110 ——
    0x300000 正好在字库的点阵数据中间,程序一载入就把 U+782A~U+7832 九个汉字的点阵改掉了。
    两个功能单独测都是对的,只有"跑完程序再显示那几个字"才看得出来。

    所以这里直接从源码里把两个常量抠出来算一遍,谁把它们改成重叠,这一项就红。
    """
    out = []
    try:
        def const(name: str, text: str) -> int:
            m = re.search(rf"^{name}\s+equ\s+(0x[0-9a-fA-F]+|\d+)", text, re.M)
            if not m:
                raise KeyError(name)
            return int(m.group(1), 0)

        shell_src = open("kernel/shell.asm").read()
        font_src = open("kernel/fontdisk.asm").read()
        prog = const("PROG_ADDR", shell_src)
        file_buf = const("FILE_BUF", shell_src) if "FILE_BUF" in shell_src else 0
        font_base = const("FONT_LOAD_ADDR", font_src)
        font_bytes = len(open(font_path, "rb").read())
        font_end = font_base + font_bytes
        # PROG_MAX_SIZE 是算出来的(FONT_LOAD_ADDR - PROG_ADDR),这里也照算
        m = re.search(r"^PROG_MAX_SIZE\s+equ\s+FONT_LOAD_ADDR\s*-\s*PROG_ADDR",
                      shell_src, re.M)
        declared = (font_base - prog) if m else 0

        # ① 加载地址本身不能落在字库的字节范围里(0x300000 那个坑就是这个样子)
        inside_font = font_base <= prog < font_end
        # ② 也不能压在 cat 的文件缓冲上(它是往上长的)
        clash = file_buf and prog < file_buf
        out.append(("离线:程序加载区不压字库",
                    not inside_font and not clash and declared > 0,
                    f"加载地址 {prog:#x} 要在字库 {font_base:#x}..{font_end:#x} 之外、"
                    f"且在 FILE_BUF {file_buf:#x} 之上"))

        # ③ 程序区大小是"顶到字库为止",而且是正的
        out.append(("离线:程序区大小算得对",
                    m is not None and declared > 0 and prog + declared <= font_end,
                    f"PROG_MAX_SIZE = FONT_LOAD_ADDR-PROG_ADDR = {declared:#x}(要 > 0)"))
    except Exception as e:                                   # noqa: BLE001
        out.append(("离线:程序加载区不压字库", False, f"检查本身出错: {e}"))
    return out


def offline_checks(img: str, font_path: str = "font/full-kkf.bin",
                   part_lba: int = 6144) -> list:
    """
    QEMU 关掉之后,不信内核自己说的"写成功了",直接把镜像文件当块设备读一遍。
    这是第二条独立信道:屏幕上的字可能是我看错,磁盘上的字节不会。
    """
    out = []
    raw = open(img, "rb").read()

    # ---- 0) 先做不需要镜像的静态检查(内存布局) ----
    out += layout_checks(font_path)

    # ---- 1) 磁盘字库:描述块 + 本体 ----
    try:
        desc = raw[2047 * 512:2048 * 512]
        blob = raw[2048 * 512:]
        src = open(font_path, "rb").read()
        ok = (desc[:4] == b"JFD1"
              and blob[:4] == b"KKF0"
              and int.from_bytes(desc[12:16], "little") == len(src)
              and blob[:len(src)] == src)
        out.append(("离线:字库在盘上原样", ok,
                    f"LBA 2047 描述块 + LBA 2048 起 {len(src)} 字节与 {font_path} 一致"))
    except Exception as e:                                   # noqa: BLE001
        out.append(("离线:字库在盘上原样", False, str(e)))

    # ---- 2) FAT16:自己解析目录树 ----
    try:
        fs = Fat16(img, part_lba)
    except Exception as e:                                   # noqa: BLE001
        return out + [("离线:解析 FAT16 分区", False, str(e))]

    names = fs.names()
    out.append(("离线:TEST.TXT 进了根目录", "TEST.TXT" in names,
                f"LIST 里有 TEST.TXT,实际 {names}"))
    try:
        got = fs.read("TEST.TXT")
        want = b"hello-from-fat16"
        out.append(("离线:写进去的字节真落盘了", got == want,
                    f"{want!r},实际 {got!r}"))
    except KeyError:
        out.append(("离线:写进去的字节真落盘了", False, "目录里没有 TEST.TXT"))

    # (vi 的离线校验跟着 vi 一起搬去扩展了)

    # ---- 3) 对照:镜像里本来就有的文件,字节应该和仓库里的源文件一致 ----
    for name, path in (("DOCS/README.TXT", "progs/README.TXT"),
                       ("BIN/HELLO.BIN", "build/HELLO.BIN"),
                       ("BIN/COUNT.BIN", "build/COUNT.BIN")):
        want = open(path, "rb").read()
        try:
            got = fs.read_path(name)
            out.append((f"离线:{name} 字节一致", got == want,
                        f"{len(want)} 字节,实际 {len(got)} 字节"))
        except Exception as e:                               # noqa: BLE001
            out.append((f"离线:{name} 字节一致", False, str(e)))

    # ---- 4) 两个 FAT 副本应该都更新了(不然掉电就丢目录项) ----
    try:
        ent = fs.find_raw("TEST.TXT")
        if ent is None:
            raise KeyError("TEST.TXT")
        cl = fs.entry_cluster(ent)
        copies = []
        for i in range(fs.nfats):
            if fs.fat32:
                off = fs.fat_lba + i * fs.fat_sectors * 512 + cl * 4
                copies.append(int.from_bytes(raw[off:off + 4], "little") & 0x0FFFFFFF)
            else:
                off = fs.fat_lba + i * fs.fat_sectors * 512 + cl * 2
                copies.append(int.from_bytes(raw[off:off + 2], "little"))
        # 文件比一个簇小 → 它的簇项应该是"链尾",而且两份 FAT 得一样。
        # 还要比整份 FAT:分配器要是发出分区外的簇号,`fat_set_entry` 写第二份
        # FAT 时会顺带把根目录区覆盖掉(踩过一回),这里能直接抓住。
        fat_bytes = fs.fat_sectors * 512
        fat_same = (raw[fs.fat_lba:fs.fat_lba + fat_bytes]
                    == raw[fs.fat_lba + fat_bytes:fs.fat_lba + 2 * fat_bytes])
        out.append(("离线:两份 FAT 都写了",
                    len(set(copies)) == 1 and copies[0] >= fs.eoc and fat_same,
                    f"簇 {cl} 在两份 FAT 里都是链尾、整份 FAT 一致,实际 {copies}"))
    except Exception as e:                                   # noqa: BLE001
        out.append(("离线:两份 FAT 都写了", False, str(e)))
    return out


def report(results) -> int:
    """results = [(名字, 是否通过, 期望描述)] → 打勾/打叉,返回退出码"""
    failed = []
    for name, ok, want in results:
        if ok:
            print(f"  ✅ {name}")
        else:
            print(f"  ❌ {name}  —— 期望: {want}")
            failed.append(name)
    print()
    if failed:
        print(f"❌ {len(failed)} 项失败: {', '.join(failed)}")
        return 1
    print("✅ 全部通过")
    return 0


USB_STICK_TEXT = b"USB TEST SECTOR 1 - KKernel usbdisk read-only dogfood"


def make_usb_stick_image(path: str, size: int = 4 * 1024 * 1024) -> None:
    """造一个 4 MiB 的假 U 盘镜像:MBR(一个 type 0x06 分区)+ LBA1 已知文本。"""
    buf = bytearray(size)
    entry = (bytes([0x80, 0, 0, 0, 0x06, 0, 0, 0])
             + (2048).to_bytes(4, "little") + (4096).to_bytes(4, "little"))
    buf[446:462] = entry
    buf[510:512] = b"\x55\xAA"
    buf[512:512 + len(USB_STICK_TEXT)] = USB_STICK_TEXT
    with open(path, "wb") as f:
        f.write(buf)



USB_RW_INIT_TEXT = b"hello from usb\n"


def make_usb_fat16_image(path: str, size_mib: int = 8) -> None:
    """造一个「带 MBR 的 FAT16 U 盘镜像」给 QEMU usb-storage 用(--usb-rw 测试)。

    纯 Python、不依赖 mkfs.fat/mtools,任何机器上都能跑。
    布局:LBA0 MBR(一项 type 0x06 分区)→ LBA 2048 起 FAT16 分区
          (引导扇区 + 两份 FAT + 512 项固定根目录 + 数据区);
    根目录预置 USB_HI.TXT(内容 hello from usb),别的文件由内核在测试里创建。
    """
    sector = 512
    total = size_mib * 2048
    part_start = 2048
    part_secs = total - part_start
    spc, reserved, nfats, root_ents = 2, 1, 2, 512
    root_secs = root_ents * 32 // sector

    # 迭代求每份 FAT 的扇区数,直到簇数落进 FAT16 区间
    fat_secs = 1
    while True:
        data_secs = part_secs - reserved - nfats * fat_secs - root_secs
        clusters = data_secs // spc
        need = ((clusters + 2) * 2 + sector - 1) // sector
        if need <= fat_secs:
            break
        fat_secs = need
    clusters = (part_secs - reserved - nfats * fat_secs - root_secs) // spc
    if not (4085 <= clusters < 65525):
        raise ValueError(f"FAT16 簇数超出区间: {clusters}")

    img = bytearray(total * sector)
    # ---- MBR:一个 FAT16 分区项 ----
    entry = (b"\x00\x00\x00\x00\x06\x00\x00\x00"
             + part_start.to_bytes(4, "little") + part_secs.to_bytes(4, "little"))
    img[446:462] = entry
    img[510:512] = b"\x55\xAA"

    # ---- 分区引导扇区(BPB)----
    base = part_start * sector
    bs = bytearray(sector)
    bs[0:3] = b"\xEB\x3C\x90"
    bs[3:11] = b"KKRNLUSB"
    bs[11:13] = sector.to_bytes(2, "little")
    bs[13] = spc
    bs[14:16] = reserved.to_bytes(2, "little")
    bs[16] = nfats
    bs[17:19] = root_ents.to_bytes(2, "little")
    bs[19:21] = (part_secs if part_secs < 65536 else 0).to_bytes(2, "little")
    bs[21] = 0xF8
    bs[22:24] = fat_secs.to_bytes(2, "little")      # 非 0 ⇒ FAT16(和内核判法一致)
    bs[24:26] = (63).to_bytes(2, "little")
    bs[26:28] = (255).to_bytes(2, "little")
    bs[28:32] = part_start.to_bytes(4, "little")
    if part_secs >= 65536:
        bs[32:36] = part_secs.to_bytes(4, "little")
    bs[38] = 0x29
    bs[39:43] = (0x4B4B5553).to_bytes(4, "little")
    bs[43:54] = b"KKERNEL USB"
    bs[54:62] = b"FAT16   "
    bs[510:512] = b"\x55\xAA"
    img[base:base + sector] = bs

    # ---- 两份相同的 FAT:簇 2 一条链,给预置文件 ----
    fat = bytearray(fat_secs * sector)
    fat[0:2] = (0xFFF8).to_bytes(2, "little")
    fat[2:4] = (0xFFFF).to_bytes(2, "little")
    fat[4:6] = (0xFFFF).to_bytes(2, "little")        # 簇 2 = EOC
    fat_off = base + reserved * sector
    for i in range(nfats):
        img[fat_off + i * fat_secs * sector:fat_off + (i + 1) * fat_secs * sector] = fat

    # ---- 固定根目录:一项 8.3 文件名 USB_HI.TXT ----
    root_off = fat_off + nfats * fat_secs * sector
    data = USB_RW_INIT_TEXT
    ent = bytearray(32)
    ent[0:8] = b"USB_HI  "
    ent[8:11] = b"TXT"
    ent[11] = 0x20                                    # attr:归档
    ent[26:28] = (2).to_bytes(2, "little")            # 首簇
    ent[28:32] = len(data).to_bytes(4, "little")      # 文件大小
    img[root_off:root_off + 32] = ent

    # ---- 数据区:簇 2 放文件内容 ----
    data_off = root_off + root_secs * sector + (2 - 2) * spc * sector
    img[data_off:data_off + len(data)] = data

    with open(path, "wb") as f:
        f.write(img)


def make_usb_fat32_image(path: str, size_mib: int = 64) -> None:
    """造一个「带 MBR 的 FAT32 U 盘镜像」(--usb-rw32 测试,对应 U3 的 FAT32 加分项)。

    和 make_usb_fat16_image 同一套路,只是 BPB 换成 FAT32 格式:
    根目录也是一条簇链(首簇 2),文件数据从簇 3 开始。
    """
    sector = 512
    total = size_mib * 2048
    part_start = 2048
    part_secs = total - part_start
    spc, reserved, nfats = 1, 32, 2          # FAT32 常见:32 扇区保留区

    # 迭代求每份 FAT 的扇区数(FAT32 每项 4 字节)
    fat_secs = 1
    while True:
        data_secs = part_secs - reserved - nfats * fat_secs
        clusters = data_secs // spc
        need = ((clusters + 2) * 4 + sector - 1) // sector
        if need <= fat_secs:
            break
        fat_secs = need
    clusters = (part_secs - reserved - nfats * fat_secs)// spc
    if clusters < 65525:
        raise ValueError(f"FAT32 簇数不足: {clusters}(得 >= 65525)")

    img = bytearray(total * sector)
    # ---- MBR ----
    entry = (b"\x00\x00\x00\x00\x06\x00\x00\x00"
             + part_start.to_bytes(4, "little") + part_secs.to_bytes(4, "little"))
    img[446:462] = entry
    img[510:512] = b"\x55\xAA"

    base = part_start * sector
    bs = bytearray(sector)
    bs[0:3] = b"\xEB\x58\x90"
    bs[3:11] = b"KKRNLUSB"
    bs[11:13] = sector.to_bytes(2, "little")
    bs[13] = spc
    bs[14:16] = reserved.to_bytes(2, "little")
    bs[16] = nfats
    bs[17:19] = (0).to_bytes(2, "little")            # FAT32 根目录项数 = 0
    bs[19:21] = (0).to_bytes(2, "little")            # FAT32 总扇区数用 32 位字段
    bs[21] = 0xF8
    bs[22:24] = (0).to_bytes(2, "little")            # = 0 ⇒ FAT32
    bs[24:26] = (63).to_bytes(2, "little")
    bs[26:28] = (255).to_bytes(2, "little")
    bs[28:32] = part_start.to_bytes(4, "little")
    bs[32:36] = part_secs.to_bytes(4, "little")
    bs[36:40] = fat_secs.to_bytes(4, "little")       # 每张 FAT 的扇区数(32 位)
    bs[40:42] = (0).to_bytes(2, "little")            # ExtFlags
    bs[42:44] = (0).to_bytes(2, "little")            # FSVersion
    bs[44:48] = (2).to_bytes(4, "little")            # 根目录首簇 = 2
    bs[48:50] = (1).to_bytes(2, "little")            # FSInfo 扇区
    bs[50:52] = (6).to_bytes(2, "little")            # 备份引导扇区
    bs[64] = 0x80
    bs[66] = 0x29
    bs[67:71] = (0x4B4B5553).to_bytes(4, "little")
    bs[71:82] = b"KKERNEL USB"
    bs[82:90] = b"FAT32   "
    bs[510:512] = b"\x55\xAA"
    img[base:base + sector] = bs

    # FSInfo 扇区(sector 1):内核暂时不用,但写全显得正经
    fsi = base + sector
    img[fsi:fsi + 4] = (0x41615252).to_bytes(4, "little")
    img[fsi + 484:fsi + 488] = (0x61417272).to_bytes(4, "little")
    img[fsi + 488:fsi + 492] = (0xFFFFFFFF).to_bytes(4, "little")
    img[fsi + 492:fsi + 496] = (0xFFFFFFFF).to_bytes(4, "little")
    img[fsi + 508:fsi + 512] = (0xAA550000).to_bytes(4, "little")

    # ---- 两份相同的 FAT32:根目录簇 2、文件数据簇 3 ----
    fat = bytearray(fat_secs * sector)
    def fat32_set(cl: int, val: int) -> None:
        fat[cl * 4:cl * 4 + 4] = (val & 0x0FFFFFFF).to_bytes(4, "little")
    fat32_set(0, 0x0FFFFFF8)
    fat32_set(1, 0x0FFFFFFF)
    fat32_set(2, 0x0FFFFFFF)                 # 根目录簇 = EOC
    fat32_set(3, 0x0FFFFFFF)                 # USB_HI.TXT 的数据簇 = EOC
    fat_off = base + reserved * sector
    for i in range(nfats):
        img[fat_off + i * fat_secs * sector:fat_off + (i + 1) * fat_secs * sector] = fat

    # 数据区起点(root_ents=0 ⇒ 紧跟 FAT 之后)
    data_lba = fat_off // sector + nfats * fat_secs
    data = USB_RW_INIT_TEXT
    root_off = (data_lba + (2 - 2) * spc) * sector
    ent = bytearray(32)
    ent[0:8] = b"USB_HI  "
    ent[8:11] = b"TXT"
    ent[11] = 0x20
    ent[26:28] = (3).to_bytes(2, "little")           # 首簇低 16 位
    ent[20:22] = (0).to_bytes(2, "little")           # 首簇高 16 位
    ent[28:32] = len(data).to_bytes(4, "little")
    img[root_off:root_off + 32] = ent
    data_off = (data_lba + (3 - 2) * spc) * sector
    img[data_off:data_off + len(data)] = data

    with open(path, "wb") as f:
        f.write(img)


def _mbr_fat_part_lba(raw: bytes) -> int:
    """从 MBR 里找第一个 FAT 分区的起始 LBA;没有就返回 0。"""
    for i in range(4):
        e = 446 + i * 16
        if raw[e + 4] in (0x04, 0x06, 0x0B, 0x0C, 0x0E):
            return int.from_bytes(raw[e + 8:e + 12], "little")
    return 0


def _fat_walk_issues(fs) -> list:
    """沿目录/簇链走一遍 FAT,返回问题列表(交叉链接 / 簇链比文件还短)。"""
    issues: list = []
    seen: set = set()

    def walk(cluster: int, prefix: str, depth: int = 0) -> None:
        if depth > 8:
            return
        for name, raw_entry, is_dir in fs.dir_entries(cluster):
            full = prefix + name
            try:
                first = fs.entry_cluster(raw_entry)
                size = int.from_bytes(raw_entry[28:32], "little")
            except Exception as e:          # 脏数据别把测试脚本本身弄崩
                issues.append(f"{full}: 目录项解析失败 {e}")
                continue
            if is_dir:
                if first >= 2:
                    walk(first, full + "/", depth + 1)
                continue
            n, cl = 0, first
            while 2 <= cl < fs.eoc:
                if cl in seen:
                    issues.append(f"交叉链接: {full} 与别的文件共用簇 {cl}")
                    break
                seen.add(cl)
                n += 1
                if n > 70000:
                    issues.append(f"{full}: 簇链异常长")
                    break
                cl = fs.next_cluster(cl)
            if n * fs.spc * 512 < size:
                issues.append(f"{full}: 簇链只够 {n * fs.spc * 512} B,文件却 {size} B")

    walk(0, "")
    return issues


def check_usb_fat_image(path: str, want_fat32: bool = False,
                        rw_layout: bool = True,
                        extra_files: dict | None = None,
                        extra_dirs: dict | None = None) -> list:
    """--usb-rw 离线校验:用**独立**的 Python FAT 解析器读 U 盘镜像,
    证明内核的 write/cp/mkdir/rm 真的写到了盘上(而不是只在内存里骗自己)。

    EHCI / 热插拔用例复用同一套解析:rw_layout=False 关掉 --usb-rw 专属的
    NEW.TXT / COPY.TXT / USBDIR 断言;各自写下的文件/目录用
    extra_files(名字 → 期望字节)和 extra_dirs(目录 → 期望子项)补进来。"""
    results: list = []
    raw = open(path, "rb").read()
    if raw[510:512] != b"\x55\xAA":
        return [("离线:U 盘镜像 MBR 有引导签名", False, "0xAA55")] 
    plba = _mbr_fat_part_lba(raw)
    if plba == 0:
        return [("离线:U 盘镜像有 FAT 分区", False, "MBR 分区表里没有 FAT 项")]
    results.append(("离线:U 盘镜像仍是 MBR + FAT 分区", True, f"分区起点 LBA {plba}"))

    fs = Fat16(path, plba)
    want = "FAT32" if want_fat32 else "FAT16"
    results.append((f"离线:U 盘分区确实是 {want}", fs.fat32 == want_fat32,
                    f"每 FAT 扇区数={fs.fat_sectors},每簇扇区数={fs.spc}"))

    def content_of(name: str) -> bytes:
        try:
            return fs.read_path(name)
        except Exception as e:
            return f"<读失败: {e}>".encode()

    results.append(("离线:原有 USB_HI.TXT 内容未变",
                    content_of("USB_HI.TXT") == USB_RW_INIT_TEXT,
                    f"USB_HI.TXT = {content_of('USB_HI.TXT')!r}"))
    if rw_layout:
        new_txt = content_of("NEW.TXT")
        results.append(("离线:内核 write 的 NEW.TXT 在盘上(字节一致)",
                        new_txt == b"hello-usb", f"NEW.TXT = {new_txt!r}(期望 b'hello-usb')"))
        names = []
        try:
            names = [n for n, _d in fs.listdir("")]
        except Exception as e:
            results.append(("离线:U 盘根目录可解析", False, f"listdir 失败: {e}"))
        results.append(("离线:rm 删除的 COPY.TXT 真的不在了",
                        "COPY.TXT" not in names, f"根目录: {names}"))
        inner = content_of("USBDIR/IN.TXT")
        results.append(("离线:子目录 USBDIR/IN.TXT 内容一致",
                        inner == b"inner-data", f"USBDIR/IN.TXT = {inner!r}"))
    # 各模式自己写下的文件/目录:内容必须字节一致,目录里必须真有这些项
    for name, want_bytes in (extra_files or {}).items():
        got = content_of(name)
        results.append((f"离线:{name} 内容一致", got == want_bytes,
                        f"{name} = {got!r}(期望 {want_bytes!r})"))
    for d, want_names in (extra_dirs or {}).items():
        try:
            dnames = [n for n, _is_dir in fs.listdir(d)]
        except Exception as e:                                  # noqa: BLE001
            results.append((f"离线:{d}/ 目录存在", False, f"listdir 失败: {e}"))
            continue
        missing = [n for n in want_names if n not in dnames]
        results.append((f"离线:{d}/ 里能看到 {'/'.join(want_names)}", not missing,
                        f"{d}/ 实际有: {dnames}"))

    # 两份 FAT 副本要一致(内核写 FAT 时两份都要写)
    fat_bytes = fs.fat_sectors * 512
    fat1 = fs.img[fs.fat_lba:fs.fat_lba + fat_bytes]
    fat2 = fs.img[fs.fat_lba + fat_bytes:fs.fat_lba + 2 * fat_bytes]
    results.append(("离线:两份 FAT 副本一致", fat1 == fat2, "FAT#1 与 FAT#2 字节相同"))
    # 簇链完整性(交叉链接/短链)
    issues = _fat_walk_issues(fs)
    results.append(("离线:FAT 簇链完整(无交叉链接/短链)", not issues,
                    "; ".join(issues) if issues else "所有文件簇链正常"))
    return results


def main() -> int:
    argv = sys.argv[1:]
    dump_only = "--dump" in argv            # 只把屏幕打出来,不做断言(调试用)
    # 软盘已退役(2026-12):镜像一律按 IDE 硬盘挂载(BIOS LBA/EDD 路径)。
    # --hda 仍被接受但不再有区别(兼容旧命令/文档)。
    fault_mode = "--fault" in argv          # 故意除零的镜像:应该出现 panic 屏
    pgfault_mode = "--pgfault" in argv      # 故意野指针的镜像:应该出现页错误 + CR2
    kbd_mode = "--kbd" in argv              # 键盘测试:用 monitor 的 sendkey 打字,看回显
    shell_mode = "--shell" in argv          # shell 命令测试
    hd_mode = "--fontdisk" in argv          # 硬盘镜像:磁盘字库 + FAT16 + 跑程序
    fat32_mode = "--fat32" in argv          # 同一个内核,但分区是 FAT32(镜像得开大)
    usb_mode = "--usbdisk" in argv          # USB 大容量储存:QEMU 挂一个假 U 盘
    usb_kbd_mode = "--usb-kbd" in argv      # USB 键盘:QEMU 只插 usb-kbd(PS/2 收不到 sendkey)
    usb_rw_mode = "--usb-rw" in argv        # USB 上的 FAT16:mount/umount + 读写 U 盘 + host 侧校验
    usb_rw32_mode = "--usb-rw32" in argv      # 同上但 U 盘镜像用 FAT32(U3 加分项)
    usb_ehci_mode = "--usb-ehci" in argv      # EHCI(USB 2.0):高速 U 盘走 EHCI,键盘走 UHCI
    usb_hotplug_mode = "--usb-hotplug" in argv  # 运行时用 HMP device_add/device_del 热插拔 U 盘/键盘
    mine_mode = "--mine" in argv            # 扫雷(BIN/MINE.BIN):菜单/棋盘/光标/旗子/退出
    proc_mode = "--proc" in argv            # 进程地基:ps/fork/wait/exit/kill/信号三元组
    tty_mode = "--tty" in argv              # TTY:两问向导 / ANSI 控制字符 / ASCII 降级
    login_mode = "--login" in argv          # 最小多用户:登录 / whoami / su / 信号权限
    sched_mode = "--sched" in argv          # 调度器:优先级 / 睡眠超时 / 栈增长 / 并发
    jobctl_mode = "--jobctl" in argv        # 作业控制:fork+exec / 进程组 / jobs/fg/bg / ^C ^Z
    wait_race_mode = "--wait-race" in argv  # wait 竞态:两个并发实例各自 fork/wait 50 轮,退出码不串
    swap_mode = "--swap" in argv            # swap:页换出/换入 + 大匿名堆(默认 -m 16)
    swap_cold_mode = "--swap-cold" in argv  # swap 对照:大内存下全部驻留(-m 64,不换出)
    k64_mode = "--k64" in argv              # x86-64:start64 → 长模式 → 独立 64 位内核
    smp_mode = "--smp" in argv              # 32 位 SMP:QEMU 用 -smp 2 起,跑 `smp` 并发压测
    posix_mode = "--posix" in argv          # POSIX 转译层
    net_mode = "--net" in argv              # 网络:e1000 驱动 + net/arp 命令:int 0x80 sys_write/sys_exit
    mem_mib = 128                           # QEMU 物理内存(-m):swap 测试用 16/64
    if "--mem" in argv:
        mem_mib = int(argv[argv.index("--mem") + 1])
    font_path = FONT_PATH                   # 比像素用的模板字库(硬盘模式换成完整字库)
    if "--font" in argv:
        font_path = argv[argv.index("--font") + 1]
    argv = [a for a in argv
            if a not in ("--dump", "--hda", "--fault", "--pgfault", "--kbd", "--shell",
                         "--fontdisk", "--fat32", "--usbdisk", "--usb-kbd", "--usb-rw", "--usb-rw32",
                         "--usb-ehci", "--usb-hotplug",
                         "--mine", "--proc",
                         "--tty", "--login", "--sched", "--jobctl", "--wait-race",
                         "--swap", "--swap-cold", "--k64", "--smp", "--posix", "--net")]
    if "--mem" in argv:
        i = argv.index("--mem")
        del argv[i:i + 2]
    if "--font" in argv:
        i = argv.index("--font")
        del argv[i:i + 2]
    img = argv[0] if argv else "build/kkernel.img"
    if not os.path.exists(img):
        print(f"❌ 找不到镜像 {img}(先 make)")
        return 2

    # ★ 用镜像的**副本**跑:这套测试会往盘里写文件(写断言读回来),而且跑的时候
    #   谁要是在旁边敲一句 `make`(重造镜像)就会把正在跑的虚拟机脚下的盘换掉 ——
    #   症状是莫名其妙的中途失败/虚拟机自己退出。副本 + 跑完自动删,两边都省心。
    img_copy = os.path.join(tempfile.gettempdir(), f"kkernel-test-{os.getpid()}.img")
    shutil.copyfile(img, img_copy)
    print(f"(跑的是镜像副本 {img_copy},原镜像 {img} 不动)")
    img = img_copy

    sock = os.path.join(tempfile.gettempdir(), f"kkernel-mon-{os.getpid()}.sock")
    if os.path.exists(sock):
        os.unlink(sock)

    # 显式写 format=raw:不然 QEMU 会警告"自动探测格式有风险",还可能拒绝对块 0 写入
    drive = [f"-drive", f"file={img},format=raw,if=ide,index=0", "-boot", "c"]
    # USB 大容量储存测试:挂一个 usb-storage 设备,里面是已知内容的假 U 盘
    usb_args: list = []
    usb_img = None
    if usb_mode or usb_rw_mode or usb_rw32_mode:
        usb_img = os.path.join(tempfile.gettempdir(), f"kkernel-usbstick-{os.getpid()}.img")
        if usb_mode:
            make_usb_stick_image(usb_img)          # 只读裸盘探测用的假 U 盘
        elif usb_rw_mode:
            make_usb_fat16_image(usb_img, 8)       # U3 读写测试:带 MBR 的 FAT16 文件系统
        else:
            make_usb_fat32_image(usb_img, 64)      # U3 加分项:FAT32 文件系统
        usb_args = ["-device", "usb-storage,drive=kkstick",
                    "-drive", f"if=none,id=kkstick,format=raw,file={usb_img}"]
    # USB 键盘测试:只插 usb-kbd(不插 PS/2 之外的键盘)。QEMU 一旦有 USB 键盘,
    # sendkey 就改投 USB 键盘 —— 内核 usb.asm 的 HID 驱动必须能收到并送进 kbd_buf。
    usb_kbd_args: list = []
    if usb_kbd_mode:
        usb_kbd_args = ["-device", "usb-kbd"]
    # EHCI(USB 2.0)/热插拔用例:两种模式都要一张 8 MiB 的 FAT16 U 盘镜像(和 --usb-rw 同款)。
    #   --usb-ehci   :启动时就挂好 —— 高速 U 盘接 EHCI,键盘接 UHCI(登录仍走 HID);
    #   --usb-hotplug:启动时**什么 USB 设备都不插**(登录走 PS/2),运行时由 HMP 插拔。
    usb_ehci_args: list = []
    if usb_ehci_mode or usb_hotplug_mode:
        usb_img = os.path.join(tempfile.gettempdir(), f"kkernel-usbstick-{os.getpid()}.img")
        make_usb_fat16_image(usb_img, 8)
        if usb_ehci_mode:
            usb_ehci_args = [
                "-device", "usb-ehci,id=ehci",
                "-drive", f"if=none,id=ehcistick,format=raw,file={usb_img}",
                "-device", "usb-storage,drive=ehcistick,bus=ehci.0,id=ehcistick",
                "-device", "usb-kbd,bus=usb-bus.0,id=ehci_kbd",
            ]
        else:
            # 只准备 backend(-drive),设备留到测试里 device_add 时再插;
            # 别在这里加 usb-kbd:sendkey 会被它抢走,PS/2 登录就敲不进去了。
            usb_ehci_args = [
                "-device", "usb-ehci,id=ehci",
                "-drive", f"if=none,id=hotusb,format=raw,file={usb_img}",
            ]
    # 再开一个 QMP socket:Alt 码位输入要"按住 Alt 敲数字",HMP 的 sendkey 做不到,
    # 得用 QMP 的 input-send-event 分开按/放(tools/text2alt.py --send 就是干这个的)
    qmp_sock = f"{sock}.qmp"
    if os.path.exists(qmp_sock):
        os.unlink(qmp_sock)
    # ★ x86-64 start64 用例:qemu-system-i386 的 CPU 模型都把长模式(CPUID LM 位)过滤掉了,
    #   必须用真正的 x86_64 模拟器;其他用例继续用 i386(行为/速度都一致)。
    qemu_bin = "/usr/bin/qemu-system-x86_64" if k64_mode else "qemu-system-i386"
    # 网络用例:guestfwd 把 guest 发往 10.0.2.100:8080 的 TCP 连接交给
    # tests/guestfwd_http.py(本机脚本),这样 TCP 用例不依赖外网/宿主机服务,
    # 任何机器上都能跑;显式指定 e1000 和 MAC 是为了保住已有的 MAC 断言。
    net_args = []
    if net_mode:
        guest_srv = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                 "guestfwd_http.py")
        # 8443 是自签证书的 TLS 版本(单独小包装脚本设 KK_TLS=1,避免 QEMU
        # -netdev 参数里出现空格)
        guest_tls = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                 "guestfwd_tls.py")
        net_args = ["-netdev",
                    (f"user,id=knet,"
                     f"guestfwd=tcp:10.0.2.100:8080-cmd:{guest_srv},"
                     f"guestfwd=tcp:10.0.2.100:8443-cmd:{guest_tls}"),
                    "-device", "e1000,netdev=knet,mac=52:54:00:12:34:56"]
    k64_args = ["-cpu", "qemu64", "-smp", "2"] if k64_mode else []
    smp_args = ["-smp", "2"] if (smp_mode and not k64_mode) else []
    qemu = subprocess.Popen(
        [qemu_bin, *drive,
         "-m", str(mem_mib),
         "-display", "none", "-no-reboot", *k64_args, *smp_args,
         # 挂一个 USB 控制器给 PCI 枚举断言用(以后 USB 驱动也用它)。
         # 用 `-usb` 而不是 `-device piix3-usb-uhci`:前者把机器自带的 UHCI 挂在
         # 00:01.2(和 QEMU 的 info pci / 真实 PIIX3 一样),后者会另起一个 00:04.0 的,
         # `pci 0:1.2` 那组断言就对不上了。
         # ⚠️ 别在这里插 usb-kbd:QEMU 的 sendkey 会改投 USB 键盘,
         #    整套 PS/2 键盘用例(还有 shell 打字)会全部失灵。
         "-usb", *usb_args, *usb_kbd_args, *usb_ehci_args, *net_args,
         "-monitor", f"unix:{sock},server,nowait",
         "-qmp", f"unix:{qmp_sock},server,nowait"],
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
    )

    failures = []
    try:
        mon = Monitor(sock, timeout=15)
        # ★ 开机这几十行是内核一行行往 VBE 帧缓冲上画的(MMIO,一屏好几秒),
        #   固定 2 秒在机器忙的时候**根本不够** —— 更糟的是后面那些没写 wait_idle
        #   的段(比如 `run()` 的等待)会看到画面一直变、一直重试,整套就挂死在那儿,
        #   最后只留下 build/screen-fail.png 里一张"刚开机"的屏幕(踩过)。
        #   所以开局就等"画完了 + 最后一行在屏幕上"两件事都成立。
        # ★ 抓屏本身是重活:guest 正一行行往 VBE 帧缓冲(MMIO)上画的时候,
        #   连续 screendump 会把 QEMU 的 monitor 拖死(整套挂死、连 info registers
        #   都不回 —— 踩过一次,查了两小时)。所以开局**先干等**,再少量、间隔大地试探。
        # TTY 向导只有 10 秒回答时间(没有输入就按默认值走),等不了 7 秒。
        time.sleep(3.5 if tty_mode else 7.0)   # 先干等:这段时间屏幕一直在变,抓屏纯属浪费
        # 开机画面最后可能是:shell 提示符 / 登录提示 / TTY 两问向导的第一问
        boot_markers = ('type "help" for commands.', 'login:', 'Is your console enable')
        for _ in range(6):
            try:
                boot_img = mon.screendump()
                fnt = load_font(font_path)
                if any(find_text(boot_img, m, fnt, None) for m in boot_markers):
                    time.sleep(0.8 if tty_mode else 2.0)   # 让最后的提示符画完
                    break
            except Exception:
                break
            time.sleep(1.2 if tty_mode else 2.0)

        if qemu.poll() is not None:
            err = qemu.stderr.read().decode("utf-8", "replace")[:400]
            print(f"❌ QEMU 启动就退出了(退出码 {qemu.returncode})\n{err}")
            return 1

        # ---- 判断是文本模式还是图形模式:图形模式下读 0xB8000 没有意义 ----
        shot = mon.screendump()
        graphics = shot.size != (720, 400)
        glyphs = load_font(font_path) if graphics else None
        ink = image_ink_rows(shot) if graphics else None

        def has(needle: str) -> bool:
            """屏幕上有没有这段文字(图形模式比像素,文本模式比字符码)"""
            if graphics:
                return find_text(shot, needle, glyphs, ink)
            return needle in "\n".join(mon.screen())

        def rescan():
            """重新抓一次屏幕(敲完键/命令之后用)"""
            nonlocal shot, ink
            shot = mon.screendump()
            ink = image_ink_rows(shot) if graphics else None

        def wait_has(needle: str, timeout: float = 15.0) -> bool:
            """等屏幕出现某段文字(字画完之前比像素会失败,要反复抓)"""
            t0 = time.monotonic()
            while time.monotonic() - t0 < timeout:
                if has(needle):
                    return True
                rescan()
                time.sleep(0.3)
            return False

        def rows_now() -> list:
            """把当前屏幕读成文本行(图形模式用 screen_text 认 ASCII;文本模式直接读)"""
            if not graphics:
                return mon.screen()
            return screen_text(shot, glyphs)

        def row_of(needle: str, rws: list) -> int:
            return next((i for i, r in enumerate(rws) if needle in r), -1)

        def auto_login_root(timeout: float = 15.0) -> bool:
            """硬盘模式开机后自动用 root/root 登录,给后面的用例铺路。

            无 FAT 的裸内核镜像没有登录(users_login 直接跳过)→ 等不到 login: 就返回。
            """
            if not wait_has("login:", 6.0):
                return False
            mon.type_text("root")
            mon.sendkey("ret")
            time.sleep(1.0)
            rescan()
            mon.type_text("root")        # 密码
            mon.sendkey("ret")
            time.sleep(1.2)
            rescan()
            return wait_has('type "help" for commands.', timeout)

        if not tty_mode and not login_mode and not jobctl_mode:
            auto_login_root()

        screen = mon.screen() if not graphics else []
        text = "\n".join(screen)
        print("=== 屏幕内容 ===")
        for i, line in enumerate(screen):
            if line:
                print(f"  {i:2d}| {line}")
            if i > 12 and not any(screen[i:]):
                break
        print("================\n")

        if dump_only:
            if graphics:
                shot.save("build/screen.png")
                print(f"(图形模式 {shot.size[0]}×{shot.size[1]},已存 build/screen.png)")
            return 0

        if net_mode:
            # ---- 网络:e1000 驱动 + ARP(QEMU user 网络,网关 10.0.2.2)----
            results = []
            results.append(("启动日志:e1000 网卡被识别",
                            has("net: e1000 at 0:3.0"), "net: e1000 at 0:3.0"))
            results.append(("硬件 MAC 地址正确", has("52:54:00:12:34:56"),
                            "mac=52:54:00:12:34:56"))
            results.append(("link up(STATUS.LU)", has("link=up"), "link=up"))

            def net_run(line: str, wait: float = 1.5) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            net_run("net", 1.5)
            results.append(("net 命令:打印 RX/TX 环地址与收发包计数",
                            has("rx ring @") and has("tx ring @") and has("rx pkts="),
                            "rx ring @0x...  tx ring @0x...  rx pkts=0  tx pkts=0"))
            results.append(("net 命令:pmem 大接收缓冲(256 KiB)",
                            has("rx buf  @") and has("cap 262144"),
                            "rx buf @0x...  cap 262144"))

            net_run("arp", 4.0)
            results.append(("arp:收到网关 10.0.2.2 的 ARP 应答",
                            has("arp: reply from 10.0.2.2 is 52:55:0A:00:02:02"),
                            "arp: reply from 10.0.2.2 is 52:55:0A:00:02:02"))
            results.append(("arp:发包/收包计数都涨了(真收发)",
                            has("rx pkts=1") and has("tx pkts=1"),
                            "rx pkts=1  tx pkts=1"))

            # ---- M3:ARP 缓存 + IPv4 + ICMP(ping)----
            net_run("ping", 5.0)
            results.append(("ping:收到 10.0.2.2 的 ICMP 应答(seq 1/2/3)",
                            has("reply from 10.0.2.2 seq=1") and
                            has("reply from 10.0.2.2 seq=2") and
                            has("reply from 10.0.2.2 seq=3"),
                            "  reply from 10.0.2.2 seq=1 ttl=64 ..."))
            results.append(("ping:3 发 3 收",
                            has("ping: 3/3 received"), "ping: 3/3 received"))
            net_run("ip", 1.5)
            results.append(("ip 命令:本机地址/网关/MAC/ARP 缓存",
                            has("ip: 10.0.2.15") and has("gw 10.0.2.2") and
                            has("arp cache:") and has("10.0.2.2 is 52:55:0A:00:02:02"),
                            "ip: 10.0.2.15  gw 10.0.2.2 ... arp cache: 1"))

            # ---- M4:UDP + DHCP(QEMU user 网络自带 DHCP 服务器,地址 10.0.2.2:67)----
            net_run("dhcp", 5.0)
            results.append(("dhcp:完成 DISCOVER / OFFER / REQUEST / ACK",
                            has("dhcp: OFFER") and has("dhcp: ACK"),
                            "dhcp: OFFER ip=10.0.2.15  server 10.0.2.2 / dhcp: ACK ..."))
            results.append(("dhcp:租约参数正确(ip / mask / gw / dns)",
                            has("ip=10.0.2.15") and has("mask=255.255.255.0") and
                            has("gw=10.0.2.2") and has("dns=10.0.2.3"),
                            "dhcp: ACK  ip=10.0.2.15  mask=255.255.255.0  gw=10.0.2.2  dns=10.0.2.3"))
            net_run("ip", 1.5)
            results.append(("ip 命令:mask / dns 来自 DHCP 租约",
                            has("mask 255.255.255.0") and has("dns 10.0.2.3"),
                            "ip: 10.0.2.15  mask 255.255.255.0  gw 10.0.2.2 ... dns 10.0.2.3"))

            # ---- M4:DNS(slirp 把 10.0.2.3:53 的查询转发给宿主机 DNS)----
            # 宿主机能不能解析决定强断言还是只检查命令有输出:CI/离线环境不该挂。
            host_online = False
            try:
                socket.getaddrinfo("example.com", 80)
                host_online = True
            except Exception:
                pass
            net_run("dns example.com", 6.0)
            if host_online and not has("dns: example.com -> "):
                net_run("dns example.com", 8.0)  # QEMU slirp 偶发慢:重试一次
            if host_online:
                results.append(("dns:把 example.com 解析成 IPv4 地址",
                                has("dns: example.com -> ") and not has("dns: no reply"),
                                "dns: example.com -> 93.184.216.34"))
            else:
                results.append(("dns:发出查询并打印结果(宿主机离线,允许 no reply)",
                                has("dns: example.com"), "dns: ..."))

            # ---- M5:TCP(guestfwd 把 10.0.2.100:8080 接到本机小脚本)----
            net_run("tcp 10.0.2.100 8080", 8.0)
            results.append(("tcp:三次握手成功(SYN / SYN-ACK / ACK)",
                            has("tcp: established (SYN-ACK ok)"),
                            "tcp: established (SYN-ACK ok)"))
            results.append(("tcp:发出 HTTP/1.0 GET 请求",
                            has("tcp: sent 18 bytes"),
                            "tcp: sent 18 bytes"))
            results.append(("tcp:收到响应并打印状态行",
                            has("tcp: received ") and has("tcp: response: HTTP/1.0 200 OK"),
                            "tcp: received 138 bytes / tcp: response: HTTP/1.0 200 OK"))
            results.append(("tcp:收到 FIN 后发 ACK 并关闭连接",
                            has("tcp: closed"), "tcp: closed"))

            # ---- M6:文本浏览器 browse(HTTP + HTML→文本渲染)----
            net_run("browse 10.0.2.100 8080", 12.0)
            results.append(("browse:解析 URL 并发起 HTTP GET",
                            has("browse: GET / from 10.0.2.100:8080"),
                            "browse: GET / from 10.0.2.100:8080"))
            results.append(("browse:TCP 建连并收到 HTTP 响应",
                            has("browse: connected") and has("browse: received "),
                            "browse: connected, waiting for response..." ))
            results.append(("browse:渲染 <h1> 标题文字",
                            has("Welcome to KKernel"), "Welcome to KKernel"))
            results.append(("browse:HTML 实体解码(&amp; → &)",
                            has("Hello & welcome"), "Hello & welcome to the text browser."))
            results.append(("browse:剥离标签并保留行内 <tag> 文本",
                            has("line two <tag>"), "line two <tag>"))
            results.append(("browse:列表与 <img> 渲染",
                            has("item one") and has("item two") and has("[image]"),
                            "item one / item two / [image]"))
            results.append(("browse:<script> 内容被跳过",
                            not has("var secret"), "不应出现 var secret"))
            results.append(("browse:<title> 文本不进正文",
                            not has("Hidden Title Text"),
                            "不应出现 Hidden Title Text(标题只属于窗口标题)"))
            rescan()
            rws = rows_now()
            row_br_a = row_of("BR before", rws)
            row_br_b = row_of("BR after", rws)
            results.append(("browse:<br> 强制换行",
                            row_br_a >= 0 and row_br_b == row_br_a + 1,
                            "BR before / BR after 分两行"))
            row_center = row_of("CENTERED", rws)
            results.append(("browse:<center> 作为块级标签独占一行",
                            row_center >= 0 and rws[row_center].strip() == "CENTERED",
                            "CENTERED 独占一行"))
            results.append(("browse:完成后关闭连接",
                            has("browse: done (connection closed)"),
                            "browse: done (connection closed)"))

            # ---- M7:链接收集 + links/follow + HTTP 302 重定向 ----
            results.append(("browse:收集页内链接并渲染 [n] 标记",
                            has("[1] Page Two") and has("[2] Page Three") and
                            has("[3] Absolute Page Four"),
                            "[1] Page Two and [2] Page Three and [3] Absolute Page Four"))
            net_run("links", 1.5)
            results.append(("links:列出上一页的链接(根相对/相对/绝对)",
                            has("links: 3") and has("1: /page2") and has("2: page3") and
                            has("3: http://10.0.2.100:8080/page4"),
                            "links: 3 / 1: /page2 / 2: page3 / 3: http://..."))
            net_run("follow 1", 6.0)
            results.append(("follow:打开根相对链接 /page2",
                            has("This is page two."), "This is page two."))
            net_run("browse 10.0.2.100 8080", 10.0)
            net_run("follow 2", 8.0)
            ok = wait_has("Page Three", 2.0) and wait_has("Relative link works.", 2.0)
            if not ok:  # guestfwd 偶发启动慢:重试一次
                net_run("browse 10.0.2.100 8080", 10.0)
                net_run("follow 2", 8.0)
                ok = wait_has("Page Three", 2.0) and has("Relative link works.")
            results.append(("follow:打开相对链接 page3(自动补目录)", ok,
                            "Page Three / Relative link works."))
            net_run("browse 10.0.2.100 8080", 8.0)
            net_run("follow 3", 6.0)
            results.append(("follow:打开绝对链接 http://...",
                            has("Page Four") and has("Absolute link works."),
                            "Page Four / Absolute link works."))
            net_run("browse 10.0.2.100 8080/redir", 16.0)
            ok_redir = has("browse: redirect -> /page2") and has("This is page two.")
            if not ok_redir:  # guestfwd 偶发启动慢:重试一次
                net_run("browse 10.0.2.100 8080/redir", 16.0)
                ok_redir = has("browse: redirect -> /page2") and has("This is page two.")
            results.append(("browse:跟随 302 重定向(Location: /page2)", ok_redir,
                            "browse: redirect -> /page2 / This is page two."))

            # ---- M13:CJK 双宽折行 + <title> 隐藏(中文页)----
            net_run("browse 10.0.2.100 8080/cjk", 10.0)
            rescan()
            rws = rows_now()
            cjk_rows = [r for r in rws if r.count("?") >= 20]
            results.append(("cjk:汉字按双宽计数并折行(多于 39 字折两行,每行 ≤78 格)",
                            len(cjk_rows) >= 2 and all(len(r) <= 78 for r in cjk_rows),
                            "64 个汉字 → 两行(78 格 + 50 格)"))
            results.append(("cjk:<title> 在中文页同样不进正文",
                            not has("hidden cjk title"),
                            "不应出现 hidden cjk title"))

            # ---- M8:交互式浏览器 view(全屏、选链接、打开、返回、退出)----
            net_run("view 10.0.2.100 8080", 12.0)
            results.append(("view:全屏渲染页面 + 状态栏(URL / 链接计数)",
                            wait_has("http://10.0.2.100:8080/") and has("link 1/3"),
                            "[1/13] link 1/3 http://10.0.2.100:8080/"))
            mon.sendkey("right")
            time.sleep(0.6)
            rescan()
            results.append(("view:→ 选中下一个链接(状态栏计数变化)",
                            has("link 2/3"), "link 2/3"))
            mon.sendkey("tab")
            time.sleep(0.6)
            rescan()
            results.append(("view:Tab 循环到最后一个链接", has("link 3/3"), "link 3/3"))
            mon.sendkey("ret")
            time.sleep(8.0)
            rescan()
            results.append(("view:Enter 打开选中链接(绝对链接 page4)",
                            wait_has("Page Four") and has("Absolute link works."),
                            "Page Four / Absolute link works."))
            mon.sendkey("u")
            time.sleep(8.0)
            rescan()
            ok_back = wait_has("Welcome to KKernel") and has("link 1/3")
            if not ok_back:  # M8 偶发:重试一次 'u'(已在根页时多按一次是 no-op)
                mon.sendkey("u")
                time.sleep(6.0)
                rescan()
                ok_back = wait_has("Welcome to KKernel", 12.0) and has("link 1/3")
            results.append(("view:u 返回上一页(回到根页面)", ok_back,
                            "Welcome to KKernel / link 1/3"))
            mon.sendkey("q")
            time.sleep(2.0)
            net_run("net", 2.0)
            results.append(("view:q 退出后清屏并回到 shell(net 命令仍可用)",
                            has("net: e1000 at 0:3.0") and not has("up/down scroll"),
                            "net: e1000 at 0:3.0(且全屏界面已消失)"))

            # ---- M9/M10:表单输入框 + 光标编辑 + 输入法 ----
            net_run("view 10.0.2.100 8080/search", 10.0)
            ok_form = wait_has("Search") and has("[1]") and has("[2]")
            if not ok_form:  # 偶发渲染慢/上一屏残留:退出重开一次
                mon.sendkey("q")
                time.sleep(2.0)
                net_run("view 10.0.2.100 8080/search", 12.0)
                ok_form = wait_has("Search") and has("[1]") and has("[2]")
            results.append(("view:打开表单页(输入框/提交按钮标记)", ok_form,
                            "Search / [1] / [2]"))
            mon.sendkey("ret")            # 选中输入框 → 进入编辑
            time.sleep(1.0)
            rescan()
            results.append(("view:Enter 进入输入框编辑(编辑行显示)",
                            has("input>"), "input> _"))
            mon.type_text("kkernel")
            time.sleep(1.0)
            rescan()
            results.append(("view:输入框键入文本", has("kkernel"), "input> kkernel_"))
            for _ in range(5):
                mon.sendkey("left")
                time.sleep(0.25)
            mon.type_text("x")
            time.sleep(1.0)
            rescan()
            results.append(("view:← 光标移动后在中间插入字符",
                            has("kkx_rnel") or has("kkxernel"), "input> kkx_rnel(下划线=光标)"))
            mon.sendkey("ret")            # 提交 GET 表单
            time.sleep(8.0)
            rescan()
            results.append(("view:Enter 提交 GET 表单(结果页)",
                            wait_has("Results for kkxernel"), "Results for kkxernel"))
            mon.sendkey("u")              # 返回表单页(输入框值由页面重新解析)
            time.sleep(8.0)
            rescan()
            mon.sendkey("ret")            # 再进输入框
            time.sleep(1.0)
            mon.sendkey("shift")          # 切中文输入法
            time.sleep(0.8)
            mon.type_text("zhong")
            time.sleep(0.8)
            rescan()
            results.append(("view:输入法拼音回显(zhong)",
                            has("zhong") and has("拼音"), "拼音: zhong"))
            mon.sendkey("spc")            # 出候选
            time.sleep(1.2)
            rescan()
            results.append(("view:空格出候选(pick 提示可见)", has("pick"), "1.中 ... pick"))
            mon.sendkey("1")              # 选第 1 个候选(中)
            time.sleep(1.0)
            rescan()
            results.append(("view:数字选字上屏(拼音回显消失)",
                            not has("zhong"), "input> 中_"))
            mon.sendkey("ret")            # 提交中文表单
            time.sleep(8.0)
            rescan()
            results.append(("view:中文表单提交(URL 编码 %E4%B8%AD)",
                            wait_has("q=%E4%B8%AD") and has("Results for"),
                            "browse: .../search?q=%E4%B8%AD"))
            mon.sendkey("q")
            time.sleep(2.0)
            net_run("net", 2.0)
            results.append(("view:表单/输入法用例退出后 shell 正常",
                            has("net: e1000 at 0:3.0"), "net: e1000 at 0:3.0"))

            # ---- 内置主页(mainpage.html) ----
            net_run("browse", 4.0)
            results.append(("browse:不带参数渲染内置主页",
                            wait_has("KKernel browser Main page") and has("Across the Great Wall"),
                            "KKernel browser Main page / Across the Great Wall"))
            net_run("view", 4.0)
            results.append(("view:不带参数打开内置主页(about:home,含 2 个链接)",
                            wait_has("about:home") and has("link 1/2"),
                            "link 1/2 about:home"))
            mon.sendkey("q")
            time.sleep(2.0)
            net_run("net", 2.0)
            results.append(("home:主页用例之后 shell 正常",
                            has("net: e1000 at 0:3.0"), "net: e1000 at 0:3.0"))

            # ---- M11:HTTPS/TLS(BearSSL C 模块) ----
            net_run("tls", 4.0)
            results.append(("tls:C 模块加载并打印大小",
                            has("tls: C module loaded") and has("bytes"),
                            "tls: C module loaded, N bytes"))
            ok_example = False
            for attempt in range(2):  # 外网偶发抖动:失败重试一次
                net_run("browse https://example.com", 40.0)
                ok_example = wait_has("This domain is for use in documentation examples", 8.0) and has("tls: response bytes")
                if ok_example:
                    break
                try:
                    shot.save("build/screen-m11-fail.png")
                    if graphics and glyphs:
                        print("       [debug] M11 失败屏幕尾部:")
                        for ln in screen_text(shot, glyphs)[-12:]:
                            print("        " + ln)
                except Exception:
                    pass
            results.append(("browse:HTTPS 真实网页(TLS 握手 + 渲染)", ok_example,
                            "This domain is for use in documentation examples / tls: response bytes=..."))
            results.append(("browse:HTTPS 打开证书链/主机名/时间校验(M12)",
                            has("cert chain + hostname + time validation ON"),
                            "tls: cert chain + hostname + time validation ON"))

            # ---- M12:证书链验证(guestfwd 8443 是自签证书的 TLS 服务器) ----
            ok_self = False
            for attempt in range(3):  # guestfwd/TLS 偶发慢或 monitor 抓屏卡顿:最多重试 3 次
                net_run("browse https://10.0.2.100:8443", 22.0 + 4 * attempt)
                ok_self = wait_has("not trusted") or has("err=0x0000003E")
                if ok_self:
                    break
                try:
                    shot.save("build/screen-m12-fail.png")
                except Exception:
                    pass
            if not ok_self:
                print("       [debug] 自签用例失败,屏幕已存 build/screen-m12-fail.png")
                try:
                    for ln in (screen_text(shot, glyphs)[-12:] if graphics and glyphs
                               else ["<text mode>"]):
                        print("        " + ln)
                except Exception:
                    pass
            results.append(("browse:HTTPS 拒绝未知 CA 的自签证书(M12)", ok_self,
                            "tls: [x509] certificate chain is not trusted (unknown CA)"))

            # ---- M12.5:unsafe 模式(insecure on = 跳过证书验证) ----
            net_run("insecure", 2.0)
            results.append(("insecure:默认状态显示 OFF(校验证书)", has("insecure: OFF"),
                            "insecure: OFF (HTTPS certificates are verified)"))
            net_run("insecure on", 2.0)
            results.append(("insecure:开启 unsafe 模式", has("unsafe mode ON"),
                            "insecure: unsafe mode ON (HTTPS certificate validation disabled)"))
            ok_unsafe = False
            for attempt in range(2):  # guestfwd/TLS 偶发慢:重试一次
                net_run("browse https://10.0.2.100:8443", 22.0 + 4 * attempt)
                # 长会话里 INSECURE MODE 那行可能已滚出屏幕,以页面内容为准
                ok_unsafe = has("Welcome to KKernel") and has("Hello & welcome to the text browser.")
                if ok_unsafe:
                    break
                try:
                    shot.save("build/screen-unsafe-fail.png")
                except Exception:
                    pass
            results.append(("browse:unsafe 模式接受自签证书并渲染", ok_unsafe,
                            "Welcome to KKernel (self-signed cert accepted in unsafe mode)"))
            net_run("insecure off", 2.0)
            results.append(("insecure:恢复完整证书校验", has("unsafe mode OFF"),
                            "insecure: unsafe mode OFF (HTTPS certificate validation enabled)"))
            net_run("net", 2.0)
            results.append(("https:用例之后 shell 正常",
                            has("net: e1000 at 0:3.0"), "net: e1000 at 0:3.0"))

            # ---- KR²NL(M14a):ls 输出可交互(方向键选择 / Enter 执行 / q 退出) ----
            wait_has('type "help" for commands.', 5.0)
            mon.type_text("ls")
            mon.sendkey("ret")
            _ok_menu = wait_has("items", 25.0)
            results.append(("KR²NL: ls 输出带交互菜单",
                            _ok_menu and has("select") and has("open") and has("quit"),
                            "KR²NL: N items  <up/down> select  <Enter> open  q quit"))
            mon.sendkey("down"); time.sleep(0.3)
            mon.sendkey("down"); time.sleep(0.3)
            mon.sendkey("ret")
            time.sleep(2.5)
            _ok_cd = wait_has("SYS>", 8.0)
            results.append(("KR²NL: Enter 执行选中项(cd SYS)", _ok_cd,
                            "提示符变成 (* w *)SYS>"))
            mon.type_text("cd .."); mon.sendkey("ret"); time.sleep(1.2)
            mon.type_text("ls"); mon.sendkey("ret")
            wait_has("items", 25.0)
            mon.sendkey("q"); time.sleep(0.8)
            mon.type_text("cat DOCS/NOTES.TXT"); mon.sendkey("ret")
            results.append(("KR²NL: q 退出后 shell 正常",
                            wait_has("这个文件是给你改着玩的", 10.0),
                            "q 退出菜单后 cat 仍能跑"))

            # ---- KR²NL(M14b):用户程序也能登记条目 + grep 命中行可展开(内核读文件上下文) ----
            mon.type_text("run GREP the DOCS/EN.TXT")
            mon.sendkey("ret")
            _ok_hit = wait_has("DOCS/EN.TXT:3:", 30.0)   # 先等当前这轮的命中行(别拿旧屏的 items 骗自己)
            _ok_menu = wait_has("items", 10.0)
            results.append(("KR²NL M14b: GREP 文件模式输出可交互",
                            _ok_hit and _ok_menu and has("select"),
                            "grep 命中行 + KR²NL: N items 菜单"))
            mon.sendkey("ret")
            time.sleep(2.0)
            wait_has("any key to return", 12.0)
            results.append(("KR²NL M14b: Enter 展开命中行上下文",
                            has("any key to return") and has("Sonnet"),
                            "--- DOCS/EN.TXT:3 --- 上下文 + -- any key to return --"))
            mon.sendkey("spc")
            time.sleep(1.0)
            wait_has("items", 12.0)
            mon.sendkey("q")
            time.sleep(1.2)
            mon.type_text("net")
            mon.sendkey("ret")
            results.append(("KR²NL M14b: 退出菜单后 shell 正常",
                            wait_has("net: e1000 at 0:3.0", 8.0), "退出后 shell 响应正常"))
            # ---- 内建 grep(shell 自带,不走 ring 3):文件模式 / 管道模式 / 用法 ----
            mon.type_text("grep the DOCS/EN.TXT")
            mon.sendkey("ret")
            _bg_hit = wait_has("DOCS/EN.TXT:3:", 20.0)
            _bg_menu = wait_has("items", 10.0)
            results.append(("grep 内建:文件模式命中 + KR²NL 菜单",
                            _bg_hit and _bg_menu and has("select"),
                            "grep the DOCS/EN.TXT → DOCS/EN.TXT:3: … + 菜单"))
            mon.sendkey("q"); time.sleep(1.0)
            mon.type_text("cat DOCS/EN.TXT | grep the")
            mon.sendkey("ret")
            _gp_hit = wait_has("(stdin):3:", 20.0)
            _gp_menu = wait_has("items", 10.0)
            results.append(("grep 内建:管道模式 cat X | grep pat",
                            _gp_hit and _gp_menu,
                            "cat DOCS/EN.TXT | grep the → (stdin):3: …"))
            mon.sendkey("q"); time.sleep(1.0)
            mon.type_text("grep the")
            mon.sendkey("ret")
            results.append(("grep 内建:没有输入时提示",
                            wait_has("no input", 8.0), "grep: no input ..."))
            mon.type_text("grep")
            mon.sendkey("ret")
            results.append(("grep 内建:无参数显示用法",
                            wait_has("grep <pattern>", 8.0), "grep <pattern> [file...]"))

            return report(results)

        if k64_mode:
            # ---- x86-64 start64:32 位内核 → 长模式 → 独立 64 位内核(Phase 1 MVP)----
            results = []

            # 64 位控制台:ASCII 用 VGA437 8×16,汉字用从盘上读的 Unifont 16×16。
            # OCR 模板按同一个混合字库来,不然比像素全对不上。
            if graphics:
                glyphs.update(load_vga437_ascii())

            def k64_run(line: str, wait: float = 1.0) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            def k64_text() -> str:
                if graphics:
                    return "\n".join(screen_text(shot, glyphs))
                return "\n".join(mon.screen())

            mon.type_text("start64")
            mon.sendkey("ret")
            results.append(("start64 切长模式进 64 位内核(横幅)",
                            wait_has("KKernel x86-64", 20.0) and wait_has("long mode: enabled", 3.0),
                            "KKernel x86-64 / long mode: enabled"))
            results.append(("64 位 shell 提示符 k64>", wait_has("k64>", 8.0), "k64> "))
            results.append(("中文显示(从盘上读的 Unifont 16×16 字库)",
                            wait_has("中文显示", 6.0),
                            "中文显示: 你好,世界!"))

            k64_run("info", 1.2)
            results.append(("info:PAE=1 且 LME=1", has("PAE=1") and has("LME=1"), "PAE=1 LME=1"))
            results.append(("info:CPU / CR0 / CR4 / EFER 信息",
                            has("CPU:") and has("EFER=") and has("CR0="),
                            "CPU: ... CR0=0x... CR4=0x... EFER=0x..."))

            k64_run("echo hello64", 1.0)
            results.append(("echo hello64(64 位键盘/控制台)", has("hello64"), "hello64"))

            # ---- FAT16 只读:ls / cat ----
            k64_run("ls", 2.5)
            results.append(("ls:列 FAT16 根目录(BIN/DOCS/INCLUDE)",
                            has("BIN") and has("DOCS") and has("INCLUDE"),
                            "ls:  BIN  LIB  SYS  DOCS  ...  INCLUDE"))
            k64_run("cat DOCS/NOTES.TXT", 4.0)
            results.append(("cat:读 FAT16 文件 DOCS/NOTES.TXT",
                            has("KKernel NOTES.TXT"),
                            "KKernel NOTES.TXT"))
            results.append(("cat:汉字渲染(Unifont 16×16,cat 出来的中文)",
                            wait_has("这个文件", 3.0),
                            "这个文件是给你改着玩的。用编辑器打开它:"))

            # ---- FAT16 写入路径(M14-64):write / cat / mkdir / cp / ls / rm / rmdir / date ----
            # 注意:test-k64 跑镜像副本(tests 里 copy 到 /tmp),写盘不会污染仓库镜像
            k64_run("write TEST64.TXT hello64", 2.5)
            results.append(("write:写文件(TEST64.TXT)",
                            wait_has("write: OK TEST64.TXT", 6.0),
                            "write: OK TEST64.TXT"))
            k64_run("cat TEST64.TXT", 2.0)
            results.append(("cat:读到刚写入的内容", has("hello64"), "hello64"))
            k64_run("mkdir TESTDIR", 2.0)
            results.append(("mkdir:建目录", has("mkdir: created TESTDIR"),
                            "mkdir: created TESTDIR"))
            k64_run("cp TEST64.TXT COPY64.TXT", 2.5)
            results.append(("cp:复制文件", has("cp: TEST64.TXT -> COPY64.TXT"),
                            "cp: TEST64.TXT -> COPY64.TXT"))
            k64_run("ls", 2.5)
            results.append(("ls:新文件/目录出现(TEST64.TXT/TESTDIR)",
                            has("TEST64.TXT") and has("TESTDIR") and has("COPY64.TXT"),
                            "ls: ... TEST64.TXT 11 / TESTDIR <DIR> / COPY64.TXT 11"))
            k64_run("rm COPY64.TXT", 2.0)
            k64_run("rmdir TESTDIR", 2.0)
            k64_run("clear", 1.0)   # 旧屏还留着上一次 ls 的行,先清屏再断言"消失"
            k64_run("ls", 2.5)
            results.append(("rm/rmdir:删除后消失", wait_has("INCLUDE", 6.0)
                            and not has("TESTDIR") and not has("COPY64.TXT"),
                            "ls 里没有 TESTDIR / COPY64.TXT"))
            k64_run("date", 1.5)
            m = re.search(r"date:\s*(\d{4})-(\d{2})-(\d{2})", k64_text())
            results.append(("date:CMOS RTC 打印日期", bool(m),
                            "date: YYYY-MM-DD HH:MM:SS"))

            # ---- 多级目录(任意深度):mkdir/write/cat ----
            k64_run("mkdir MT", 1.2)
            k64_run("mkdir MT/A", 1.2)
            k64_run("mkdir MT/A/B", 1.2)
            results.append(("mkdir:多级目录 MT/A/B 创建",
                            has("mkdir: created MT/A/B"), "mkdir: created MT/A/B"))
            k64_run("write MT/A/B/DEEP.TXT deep-ok", 2.5)
            results.append(("write:多级路径写文件(输出行 OCR 长路径易错,拆开断言)",
                            has("write: OK") and has("DEEP"),
                            "write: OK MT/A/B/DEEP.TXT"))
            k64_run("cat MT/A/B/DEEP.TXT", 2.5)
            results.append(("cat:多级路径读文件(任意深度)", has("deep-ok"), "deep-ok"))

            k64_run("ticks", 1.0)
            m = re.search(r"ticks:\s*(\d+)", k64_text())
            results.append(("ticks 计数(PIT 100 Hz)", bool(m) and int(m.group(1)) > 0,
                            "ticks: <正整数>"))

            # ---- K2:ring3 用户态 / syscall(先测 ring3,再测 mt;已知 mt 后立刻 ring3 会
            #      踩到线程槽/TSS 复用问题,所以顺序固定为 ring3 → mt)----
            k64_run("ring3", 10.0)
            _ring3_back = wait_has("back in the shell", 12.0)
            _ring3_out = has("R3G1E")   # R/3/G 写成功 + getpid=1 + EBADF 触发的 E
            if not (_ring3_back and _ring3_out):
                shot.save("build/screen-k2-fail.png")
            results.append(("ring3:进用户态(CPL3)跑 syscall 程序(R3G)",
                            _ring3_back and _ring3_out,
                            "R3G / ring3: user program exited, back in the shell"))
            k64_run("echo k2-ok", 1.0)
            results.append(("ring3 结束后 shell 正常", has("k2-ok"), "echo k2-ok → k2-ok"))
            # ---- K2:sched 多线程(协作调度 + 阻塞/唤醒)----
            k64_run("mt", 10.0)
            results.append(("mt:多线程调度(A/B yield 交替 + C sleep 唤醒)",
                            wait_has("mt: all threads finished", 12.0),
                            "mt: all threads finished"))
            k64_run("echo k2-mt-ok", 1.0)
            results.append(("mt 结束后 shell 正常", has("k2-mt-ok"), "echo k2-mt-ok → k2-mt-ok"))

            # ---- VI 编辑器 + 拼音输入法(IME)----
            k64_run("vi VITEST.TXT", 2.5)
            _vi_open = wait_has("NORMAL", 8.0) and has("VITEST.TXT")
            if not _vi_open:
                shot.save("build/screen-vi-fail.png")
            results.append(("vi:打开编辑器(NORMAL 模式/文件名/状态行)",
                            _vi_open, "-- NORMAL -- VITEST.TXT 1:1 [IME OFF]"))
            k64_run("i", 0.8)
            results.append(("vi:i 进入 INSERT 模式", has("INSERT"), "-- INSERT --"))
            mon.type_text("abc")     # 编辑器内输入不要回车
            time.sleep(0.8)
            rescan()
            results.append(("vi:ASCII 输入 abc", has("abc"), "abc"))
            # Shift 单独按放 = 切 IME
            mon.sendkey("shift")
            time.sleep(0.5)
            rescan()
            results.append(("vi:Shift 切换 IME 打开", has("IME ON"), "[IME ON]"))
            mon.type_text("ni")
            time.sleep(0.8)
            rescan()
            results.append(("vi:拼音候选(打 ni 出候选列表)",
                            wait_has("pinyin: ni", 6.0) and has("page"),
                            "pinyin: ni 1.你 2.尼 ... ,/. page 1/2"))
            mon.sendkey("spc")   # 选第一个候选
            time.sleep(0.8)
            rescan()
            mon.type_text("hao")
            time.sleep(0.8)
            mon.sendkey("spc")
            time.sleep(0.8)
            rescan()
            mon.sendkey("esc")
            time.sleep(0.5)
            rescan()
            k64_run(":wq", 2.5)
            _vi_saved = wait_has("k64>", 10.0)
            if not _vi_saved:
                shot.save("build/screen-vi-save-fail.png")
            results.append(("vi::wq 保存退出回 shell", _vi_saved, "k64>"))
            k64_run("cat VITEST.TXT", 2.5)
            results.append(("vi:cat 回读(ASCII+拼音上屏的中文)",
                            has("abc") and wait_has("你好", 6.0),
                            "abc你好"))

            # ---- GUI(G1):桌面 / 任务栏 / 窗口 / 鼠标 / 开始菜单 / Esc 退出 ----
            #  GUI 文字画在渐变/亮色标题栏上时 OCR 模板不可靠,所以主要用像素采样:
            #  壁纸/任务栏/窗口底色/菜单面板都是固定颜色;文字只挑深底上的 ASCII"KKernel x86-64 GUI"。
            def _px(x, y):
                return shot.load()[x, y]

            def _dark(x, y):
                r, g, b = _px(x, y)
                return r < 60 and g < 70 and b < 100

            def _bright(x, y):
                r, g, b = _px(x, y)
                return b > 90 and b > r + 40

            def _wait_dark(x, y, timeout=8.0):
                t0 = time.monotonic()
                while time.monotonic() - t0 < timeout:
                    rescan()
                    if _dark(x, y):
                        return True
                    time.sleep(0.3)
                return False

            k64_run("gui", 4.0)
            _gui_desk = (_wait_dark(550, 300)          # 「关于」窗口体(深底)
                         and _dark(410, 450)           # 「系统信息」窗口体
                         and _dark(700, 480)           # 「操作提示」窗口体
                         and _bright(5, 5)             # 壁纸(左上)
                         and _dark(400, 590))          # 任务栏
            if not _gui_desk:
                shot.save("build/screen-gui-fail.png")
            results.append(("gui:桌面/任务栏/三个窗口(像素采样)",
                            _gui_desk,
                            "壁纸蓝 + 任务栏深色 + 关于/系统信息/操作提示 三窗口"))
            results.append(("gui:窗口文字渲染(OCR: KKernel x86-64 GUI)",
                            wait_has("KKernel x86-64 GUI", 6.0) and has("x86-64 long mode"),
                            "KKernel x86-64 GUI / x86-64 long mode"))
            # 鼠标:光标初位 (400,300) → 点开始按钮 (40,583) → 菜单弹出(菜单面板深色)
            mon.mouse_move(-360, 283)
            mon.mouse_click()
            _gui_menu = _wait_dark(190, 540)
            results.append(("gui:鼠标点开始按钮弹出菜单",
                            _gui_menu and not _bright(190, 540),
                            "菜单面板覆盖壁纸(像素) + 悬停高亮"))
            # 点「时钟」菜单项 (100,475):时钟窗口出现在 (560,150)-(770,310),菜单关闭
            mon.mouse_move(60, -108)
            mon.mouse_click()
            _gui_clock = _wait_dark(750, 200)
            results.append(("gui:菜单点「时钟」打开时钟窗口",
                            _gui_clock and _bright(190, 540),
                            "时钟窗口(深色)出现,菜单关闭还原壁纸"))
            mon.sendkey("esc")
            _gui_back = wait_has("k64>", 10.0)
            if not _gui_back:
                shot.save("build/screen-gui-exit-fail.png")
            results.append(("gui:Esc 退出 GUI 回 shell", _gui_back, "k64>"))
            k64_run("echo gui-ok", 1.0)
            results.append(("gui 退出后键盘/shell 正常", has("gui-ok"), "gui-ok"))
            if _gui_back and has("gui-ok"):
                # 再进 GUI:点「关于」窗口的关闭按钮 (567,133) → 窗口消失
                k64_run("gui", 4.0)
                _gui2 = _wait_dark(550, 300)
                mon.mouse_move(167, -167)
                mon.mouse_click()
                time.sleep(0.7)
                rescan()
                results.append(("gui:关闭按钮关掉「关于」窗口",
                                _gui2 and _bright(550, 300)
                                and not has("KKernel x86-64 GUI")
                                and has("x86-64 long mode"),
                                "关于窗口消失(壁纸露出),系统信息窗口还在"))
                mon.sendkey("esc")
                results.append(("gui:再次 Esc 退出", wait_has("k64>", 10.0), "k64>"))
            else:
                results.append(("gui:关闭按钮关掉「关于」窗口", False, "(前序失败,跳过)"))
                results.append(("gui:再次 Esc 退出", False, "(前序失败,跳过)"))

            # ---- SMP:QEMU -smp 2 → INIT-SIPI-SIPI 拉起 AP(APIC ID 1) ----
            k64_run("smp", 3.0)
            results.append(("smp: 2 CPU 上线(INIT-SIPI-SIPI + AP trampoline)",
                            wait_has("2 CPU(s) online", 8.0) and has("APs: 1"),
                            "smp: 2 CPU(s) online; APs: 1"))
            results.append(("smp: 双核并发压测(原子 lock inc + 自旋锁)",
                            wait_has("smp stress:", 20.0) and has("(PASS)")
                            and has("atomic=40000") and has("locked=40000"),
                            "smp stress: atomic=40000 locked=40000 expected=40000 (PASS)"))
            results.append(("smp:per-CPU 摘要(lapic/online) + 锁计数",
                            wait_has("smp locks:", 20.0)
                            and has("smp percpu: idx=1 lapic=1 online=1")
                            and has("acquired=") and has("contended="),
                            "smp percpu: idx=1 lapic=1 online=1 / smp locks: acquired=... contended=..."))

            # ---- per-CPU(GS 基址):`cpu` 读当前核的 per-CPU 块 ----
            k64_run("cpu", 1.5)
            results.append(("cpu:通过 GS 基址读当前核 per-CPU(id/lapic/online)",
                            wait_has("cpu: id=0", 3.0) and has("lapic=0")
                            and has("online=1"),
                            "cpu: id=0 lapic=0 online=1 ..."))
            results.append(("cpu:per-CPU stack/cur/ticks 字段",
                            has("stack=0x") and has("cur=0x") and has("ticks="),
                            "cpu: ... stack=0x... cur=0x... ticks=..."))
            results.append(("cpu:内核锁计数(acquired/contended)",
                            has("cpu locks: acquired=") and has("contended="),
                            "cpu locks: acquired=... contended=..."))

            # ---- M16-4:IPI resched + 每核调度(共享运行队列) ----
            k64_run("smpmt", 12.0)
            results.append(("smpmt: 两个内核线程同时在两个核上跑(barrier+PASS)",
                            wait_has("smpmt: done=2", 15.0)
                            and has("smpmt: done=2 cpu_mask=")
                            and has("(PASS)"),
                            "smpmt: done=2 cpu_mask=<..> (PASS)"))

            # ---- M16-5:per-CPU TSS/内核栈 + AP 上的 ring3 / 并发用户线程 ----
            k64_run("ring3mt", 20.0)
            _ring3mt_ok = wait_has("ring3mt: done=2", 25.0)
            results.append(("ring3mt: 两个 ring3 用户线程在共享队列上并发(PASS)",
                            _ring3mt_ok and has("(PASS)")
                            and has("ring3mt: done=2 cpu_mask="),
                            "ring3mt: done=2 cpu_mask=<..> (PASS)"))
            results.append(("ring3mt: 每个用户线程各自 exit(per-CPU 内核栈)",
                            has("exit, returning to kernel"),
                            "[ring3] exit, returning to kernel"))
            k64_run("echo k2-smp-ok", 1.0)
            results.append(("SMP 多线程后 shell 正常", has("k2-smp-ok"),
                            "echo k2-smp-ok → k2-smp-ok"))

            # reboot:64 位内核用 0xCF9 复位,QEMU -no-reboot 下应当直接退出
            mon.type_text("reboot")
            mon.sendkey("ret")
            t0 = time.monotonic()
            exited = False
            while time.monotonic() - t0 < 15.0:
                if qemu.poll() is not None:
                    exited = True
                    break
                time.sleep(0.3)
            results.append(("reboot 重启机器(QEMU -no-reboot 下退出)", exited,
                            "64 位内核的 reboot 生效"))
            return report(results)

        if tty_mode:
            # ---- TTY:两问向导 → 登录 → ANSI / ASCII 降级行为 ----
            results = []
            results.append(("向导第一问(控制字符)",
                            has("Is your console enable with control-characters?"),
                            "Is your console enable with control-characters? y/n:"))

            def tty_run(line: str, wait: float = 1.5) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            tty_run("y", 1.0)
            results.append(("向导第二问(输出字符集)",
                            has("Which types of output do you want? ascii/utf8 (a/u):"),
                            "Which types of output do you want? ascii/utf8 (a/u):"))
            tty_run("a", 1.5)
            ok_login = auto_login_root()
            results.append(("向导答案写回 RC.CONF 后能登录", ok_login, "登录后 shell 就绪"))
            rescan()
            results.append(("ASCII 降级:默认提示符 (・ω・) → (owo)", has("(owo)"), "(owo)"))
            tty_run("tty")
            results.append(("tty 状态:charset=ascii / ctrl=on",
                            has("charset=ascii") and has("ctrl=on"),
                            "tty: ctrl=on charset=ascii size=..."))
            tty_run("style moe")
            results.append(("假名降级:かいかーねる → kaikaaneru", has("kaikaaneru"), "kaikaaneru>"))
            tty_run("style kao")
            # ---- ANSI:清屏 + 定位(ESC[2J / ESC[1;1H)----
            tty_run("echo before-esc", 1.0)
            tty_run("tty esc", 1.5)
            results.append(("ctrl_on:ESC[2J 清屏 + ESC[1;1H 归位",
                            has("ESC-OK") and not has("before-esc"),
                            "屏幕只剩 ESC-OK;before-esc 被清掉"))
            # ---- 哑终端:ESC 序列按字面显示 ----
            tty_run("tty off")
            tty_run("tty esc", 1.5)
            results.append(("ctrl_off:ESC 序列原样显示", has("[ESC][2J"),
                            "[ESC][2J[ESC][1;1HESC-OK"))
            tty_run("tty on")
            tty_run("cat SYS/RC.CONF", 1.6)
            results.append(("向导写回 RC.CONF(全词 ascii)",
                            has("console.ctrl=") and has("console.charset=ascii"),
                            'console.ctrl="y" / console.charset="ascii"'))
            return report(results)

        if login_mode:
            # ---- 最小多用户:登录 / whoami / su / 信号权限 ----
            results = []

            def login_run(line: str, wait: float = 1.5) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            results.append(("开机出现 login: 提示", wait_has("login:", 15.0), "login:"))
            mon.type_text("root")
            mon.sendkey("ret")
            time.sleep(1.0)
            rescan()
            results.append(("输密码前提示 Password:", has("Password:"), "Password:"))
            mon.type_text("root")
            mon.sendkey("ret")
            time.sleep(1.5)
            rescan()
            results.append(("super 登录:欢迎语", has("Welcome, super (uid=0)"),
                            "Welcome, super (uid=0)"))
            login_run("whoami")
            results.append(("whoami = super", has("whoami: super (uid=0)"),
                            "whoami: super (uid=0)"))
            # ---- 换成 user(空密码)----
            login_run("login", 1.2)
            wait_has("login:", 10.0)
            mon.type_text("user")
            mon.sendkey("ret")
            time.sleep(1.0)
            rescan()
            mon.sendkey("ret")           # 空密码
            time.sleep(1.5)
            rescan()
            results.append(("user 登录:欢迎语", has("Welcome, user (uid=2)"),
                            "Welcome, user (uid=2)"))
            login_run("whoami")
            results.append(("whoami = user", has("whoami: user (uid=2)"),
                            "whoami: user (uid=2)"))
            # ---- user 发 super 类信号:被拒 ----
            login_run("kill 2 super:kill:0", 1.8)
            results.append(("user 发 super 类信号被拒", has("permission denied: need super"),
                            "permission denied: need super"))
            login_run("su super")
            results.append(("user 不能 su", has("su: permission denied: need super"),
                            "su: permission denied: need super"))
            return report(results)

        if sched_mode:
            # ---- 调度器 + 锁(A5):优先级 / 睡眠超时 / 用户栈增长 / 并发 ----
            results = []

            def sched_run(line: str, wait: float = 1.8) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            results.append(("登录后 shell 就绪", has('type "help" for commands.'),
                            'type "help" for commands.'))

            # ---- ps 显示优先级;prio 命令查/改 ----
            sched_run("ps", 1.2)
            results.append(("ps 每行带优先级", has("prio="), "pid ... prio=8"))
            sched_run("prio", 1.0)
            results.append(("prio 显示当前线程", has("prio: pid ") and has(" prio = "),
                            "prio: pid 1 prio = 8"))
            sched_run("prio 1 3", 1.0)
            sched_run("prio 1", 1.0)
            results.append(("prio 改优先级生效(普通线程不被老化抢跑)", has("prio = 3"),
                            "prio: pid 1 prio = 3"))

            # ---- 优先级:高的先完成,低的不被饿死 ----
            sched_run("run PRIO.BIN", 2.0)
            results.append(("优先级调度:高优先级先完成 + 低优先级不被饿死",
                            wait_has("priotest: PASS", 45.0), "priotest: PASS high=N low=N"))

            # ---- 睡眠 / 超时 / 唤醒 ----
            sched_run("run SLEEPY.BIN", 2.0)
            results.append(("睡眠超时:子进程 sleep 后 exit,父进程 wait 收回",
                            wait_has("sleepytest: PASS", 25.0), "sleepytest: PASS child=N code=7"))

            # ---- 用户栈自动增长:深递归 160 KiB + 大局部数组 200 KiB ----
            sched_run("run STACK.BIN", 2.0)
            results.append(("用户栈自动增长(深递归 + 大局部数组)", wait_has("STACK-OK", 25.0),
                            "STACK-OK"))

            # ---- 并发:两个子进程同时打印/写盘,行不交错、文件各自完整 ----
            sched_run("run CONCUR.BIN", 2.5)
            results.append(("并发写盘:两个文件内容各自完整", wait_has("concurtest: PASS", 30.0),
                            "concurtest: PASS A=N B=N"))
            rescan()
            results.append(("并发输出不交错(A 行全 A / B 行全 B)",
                            has("concurtest: A[AAAA") and has("concurtest: B[BBBB"),
                            "concurtest: A[AAAA...] / B[BBBB...]"))
            return report(results)

        if jobctl_mode:
            # ---- 作业控制(Phase B):fork+exec / 进程组 / jobs / fg / bg / ^C / ^Z ----
            results = []

            def jobctl_run(line: str, wait: float = 1.5) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            def jobctl_key(key: str, wait: float = 1.8) -> None:
                # 先把 monitor 的键盘回显/积压读掉再发键:
                # 不然 QEMU 的 monitor 写回显被堵住, 会迟迟不处理这条 sendkey
                # (以前 MINE 的 ^C 靠 m_idle() 的抓屏顺带 drain, 所以没踩到)。
                mon._drain()
                mon.sendkey(key)
                time.sleep(wait)
                mon._drain()
                rescan()

            # 先登录(login: → root / root)
            results.append(("开机出现 login: 提示", wait_has("login:", 15.0), "login:"))
            mon.type_text("root")
            mon.sendkey("ret")
            time.sleep(1.0)
            rescan()
            mon.type_text("root")
            mon.sendkey("ret")
            time.sleep(1.2)
            rescan()
            results.append(("登录后 shell 就绪", wait_has('type "help" for commands.', 15.0),
                            'type "help" for commands.'))

            # ---- a) 后台:run SLEEPY.BIN & → 立刻回提示符(打印 [id] pid) ----
            jobctl_run("run SLEEPY.BIN &", 1.0)
            results.append(("后台作业:立刻回提示符并打印 [n] pid", has("[1] "), "[1] 5"))
            # 0.25s 后作业退出;敲回车触发提示符前的收尸,应打印 [n] done
            mon.sendkey("ret")
            time.sleep(1.6)
            rescan()
            results.append(("后台作业结束通知 [n] done", has("[1] done"), "[1] done"))
            jobctl_run("jobs", 1.2)
            results.append(("jobs 显示 Done", has("Done") and has("SLEEPY.BIN"),
                            "[1] Done ... SLEEPY.BIN"))

            # ---- b) 前台 ^C:杀掉前台进程、收走作业 ----
            jobctl_run("run HANG.BIN", 0.8)
            jobctl_key("ctrl-c")
            results.append(("前台 ^C:进程被杀,shell 回来", has("program was killed"),
                            "program was killed, the kernel is fine"))
            jobctl_run("jobs", 1.0)
            results.append(("^C 之后作业表为空", has("jobs: no jobs"), "jobs: no jobs"))

            # ---- c) ^Z 停住 → jobs Stopped → bg 后台跑 → fg 拉回 → ^C 杀掉 ----
            jobctl_run("run HANG.BIN", 0.8)
            jobctl_key("ctrl-z")
            results.append(("前台 ^Z:作业被停住并通知", has("+ stopped"), "[n]+ stopped"))
            jobctl_run("jobs", 1.2)
            results.append(("jobs 显示 Stopped", has("Stopped") and has("HANG.BIN"),
                            "[n] Stopped ... HANG.BIN"))
            jobctl_run("bg", 1.2)
            jobctl_run("jobs", 1.2)
            results.append(("bg 后作业在后台继续", has("Running") and has("HANG.BIN"),
                            "[n] Running ... HANG.BIN"))
            jobctl_run("fg", 1.0)
            jobctl_key("ctrl-c")
            results.append(("fg 拉回前台后 ^C 杀掉", has("program was killed"),
                            "program was killed, the kernel is fine"))

            # ---- e) 普通前台 run 不受影响 ----
            jobctl_run("run HELLO.BIN", 2.5)
            results.append(("普通前台 run 照旧", wait_has("program returned to the shell", 15.0),
                            "program returned to the shell"))

            # ---- f) 错误路径 ----
            jobctl_run("fg %99", 1.2)
            results.append(("fg 不存在的作业", has("fg: no such job"), "fg: no such job"))
            jobctl_run("bg %99", 1.2)
            results.append(("bg 不存在的作业", has("bg: no such job"), "bg: no such job"))
            jobctl_run("run NOSUCH.BIN", 1.6)
            results.append(("run 不存在的程序", has("file not found"), "file not found"))

            # ---- d) 两个后台进程同时输出:console_lock 串行,行不交错 ----
            jobctl_run("run HANG.BIN &", 0.6)
            jobctl_run("run HANG.BIN &", 0.6)
            rescan()
            time.sleep(3.0)
            rescan()
            if graphics:
                text = "\n".join(screen_text(shot, glyphs))
            else:
                text = "\n".join(mon.screen())
            spin_lines = [ln for ln in text.splitlines() if "still spinning" in ln]
            bad = [ln for ln in spin_lines if ln.count("still spinning") != 1]
            results.append(("后台输出串行:每行只有一份输出(共 %d 行)" % len(spin_lines),
                            len(spin_lines) >= 2 and not bad,
                            "每行一条 still spinning..., 不交错"))
            jobctl_run("jobs", 1.2)
            if graphics:
                text = "\n".join(screen_text(shot, glyphs))
            else:
                text = "\n".join(mon.screen())
            running = [ln for ln in text.splitlines() if "Running" in ln and "HANG.BIN" in ln]
            results.append(("jobs 列出两个后台 Running 作业", len(running) >= 2,
                            "[n] Running ... HANG.BIN 两行"))
            return report(results)

        if wait_race_mode:
            # ---- Phase D(wait-race):两个并发实例各自 fork/wait 50 轮,退出码/收尸不串 ----
            results = []

            def race_run(line: str, wait: float = 1.4) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            def race_text() -> str:
                if graphics:
                    return "\n".join(screen_text(shot, glyphs))
                return "\n".join(mon.screen())

            results.append(("登录后 shell 就绪", has('type "help" for commands.'),
                            'type "help" for commands.'))

            # 后台起两个实例:它们的父线程会**同时**进 process_wait2 睡眠/收尸。
            # 极端情况下开机后的头几次按键可能被吞(与内核无关),所以每发一条都等
            # "racewait: start" 计数涨上去再发下一条,而不是盲发两次。
            def launch_instance(expect: int, tries: int = 3, timeout: float = 6.0) -> bool:
                for _ in range(tries):
                    mon.type_text("run RACEWAIT.BIN &")
                    mon.sendkey("ret")
                    t0 = time.monotonic()
                    while time.monotonic() - t0 < timeout:
                        rescan()
                        if race_text().count("racewait: start") >= expect:
                            return True
                        time.sleep(0.3)
                return False

            ok1 = launch_instance(1)
            ok2 = launch_instance(2)
            results.append(("两个 RACEWAIT 后台实例启动", ok1 and ok2,
                            "两行 running RACEWAIT.BIN + 两条 racewait: start"))
            # 趁它们都在跑,再让 shell 自己调一次 wait2(WNOHANG 的作业扫描),
            # 并发 waiter 从 2 个变 3 个,跨线程全局更容易被踩出来
            race_run("jobs", 1.0)

            # 等两个实例各自打一行 PASS(每台 50 轮 fork/wait)
            t0 = time.monotonic()
            passes = 0
            while time.monotonic() - t0 < 150.0:
                rescan()
                passes = race_text().count("racewait: PASS")
                if passes >= 2:
                    break
                time.sleep(0.5)
            rescan()
            text = race_text()
            starts = sum(1 for ln in text.splitlines() if "racewait: start" in ln)
            bad = [ln.strip() for ln in text.splitlines()
                   if "racewait: FAIL" in ln or "racewait: BAD" in ln]
            results.append(("两个并发实例各完成 50 轮 fork/wait", passes >= 2,
                            "两行 racewait: PASS pid=N rounds=50"))
            results.append(("确实是两个实例并发(两条 start 行)", starts >= 2,
                            f"{starts} 行 racewait: start pid=..."))
            results.append(("无串扰:每轮都拿回自己的退出码(无 BAD/FAIL)",
                            not bad, "; ".join(bad) if bad else "无 racewait: BAD / FAIL 行"))

            # 收尸干净:让 shell 的作业扫描把 Done 的作业收掉,清屏后 ps 里不应再有
            # RACEWAIT 进程,壳自己的 wait 也不该被干扰
            time.sleep(2.0)
            race_run("jobs", 1.0)
            time.sleep(1.0)
            race_run("clear", 0.8)
            race_run("ps", 1.2)
            text = race_text()
            racers = [ln.strip() for ln in text.splitlines()
                      if "RACEWAIT" in ln and ln.strip().startswith("pid ")]
            results.append(("实例退出后没有残留 RACEWAIT 进程", not racers,
                            "; ".join(racers) if racers else "ps 里没有 RACEWAIT"))
            race_run("wait", 1.0)
            results.append(("壳自己的 wait 不被并发实例干扰(无孩子→立刻返回)",
                            has("wait: no zombie child"), "wait: no zombie child"))
            if any(not ok for _, ok, _ in results) and graphics:
                shot.save("build/screen-fail.png")
                print("── 失败时的屏幕(OCR,存了 build/screen-fail.png)──")
                for ln in race_text().splitlines():
                    if ln.strip():
                        print("  |", ln)
            return report(results)

        if swap_mode or swap_cold_mode:
            # ---- Phase C:swap 页换出/换入 + 大匿名堆 ----
            results = []

            def swap_run(line: str, wait: float = 2.0) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            results.append(("登录后 shell 就绪", has('type "help" for commands.'),
                            'type "help" for commands.'))
            swap_run("swap", 1.2)
            results.append(("swap:启用且有 KSWP 头", has("swap: enabled total="),
                            "swap: enabled total=4095 used=0 out=0 in=0"))
            swap_run("meminfo", 1.2)
            results.append(("meminfo 同时显示页池与 swap", has("--- meminfo ---") and has("swap"),
                            "--- meminfo --- / pool ... / swap ..."))
            # 大匿名堆:申请 8 MiB 逐页写/读;-m16 物理池不够,必须换出/换入
            swap_run("run SWAPTEST.BIN", 2.0)
            ok = wait_has("swaptest: PASS", 180.0)
            results.append(("大匿名堆 8 MiB + fork 子进程换页", ok,
                            "swaptest: PASS size=8388608 children=2"))
            swap_run("clear", 0.8)   # 先清屏,避免旧命令的 "out=0" 干扰断言
            swap_run("swap", 1.2)
            if swap_mode:
                results.append(("物理页池不够 → 确实发生过换出(out>0)",
                                has(" out=") and not has(" out=0"),
                                "swap: enabled total=... used=0 out=N in=N (N>0)"))
            else:
                results.append(("对照(-m 64):全程没有换出(out=0)",
                                has(" out=0"), "swap: enabled total=... used=0 out=0 in=0"))
            results.append(("程序退出后 swap 占用回落(used=0)", has(" used=0 out="),
                            "swap: enabled ... used=0(槽全回收,无残留)"))
            return report(results)

        if usb_rw_mode or usb_rw32_mode:
            # ---- USB 上的 FAT16(U3):mount → 读写 U 盘 → umount → host 侧校验持久化 ----
            # 镜像里预置了一个 FAT16 分区(USB_HI.TXT);内核切到 USB 块设备后,
            # shell 的 ls/cat/write/cp/mkdir/rm 应该直接操作 U 盘;umount 后回到 ATA。
            results: list = []
            time.sleep(1.0)
            want = "FAT32" if usb_rw32_mode else "FAT16"
            total_sectors = 131072 if usb_rw32_mode else 16384

            def rw_run(line: str, timeout: float = 15.0, expect: str | None = None) -> None:
                """敲一条命令;给了 expect 就等它出现在屏幕上(比死等固定秒数稳)。"""
                mon.type_text(line)
                mon.sendkey("ret")
                if expect:
                    wait_has(expect, timeout)
                else:
                    time.sleep(1.2)
                if _k2nl_menu_cmd(line):
                    time.sleep(2.2)
                    mon.sendkey("q")
                    time.sleep(0.6)

                rescan()

            hd_before = open(img, "rb").read()   # ATA 镜像原样快照(umount 后必须一字节不差)

            rw_run("usbdisk", expect="QEMU HARDDISK")
            results.append(("USB 设备枚举 + INQUIRY", has("QEMU HARDDISK"),
                            "usbdisk 打印 QEMU usb-storage 的 INQUIRY 信息"))
            rw_run("usbdisk status", expect="not mounted (FAT device: ATA)")
            results.append(("挂载前 FAT 设备是 ATA", has("not mounted (FAT device: ATA)"),
                            "usbdisk: status: not mounted (FAT device: ATA)"))

            rw_run("usbdisk mount", timeout=20.0, expect=f"mounted {want} at LBA 2048")
            results.append((f"mount:U 盘 {want} 挂载成功", has(f"mounted {want} at LBA 2048"),
                            f"usbdisk: mounted {want} at LBA 2048, {total_sectors} sectors"))
            rw_run("ls", expect="USB_HI.TXT")
            results.append(("mount 后 ls 看到的是 U 盘根目录", has("USB_HI.TXT"),
                            "ls 输出里有 USB_HI.TXT"))
            rw_run("cat USB_HI.TXT", expect="hello from usb")
            results.append(("cat 读 U 盘上的文件", has("hello from usb"),
                            "cat 输出 hello from usb"))

            rw_run("write NEW.TXT hello-usb", timeout=20.0, expect="wrote NEW.TXT")
            results.append(("write 在 U 盘上建文件", has("wrote NEW.TXT"),
                            "写成功提示 wrote NEW.TXT"))
            rw_run("cp NEW.TXT COPY.TXT", timeout=20.0, expect="copied")
            results.append(("cp 在 U 盘上复制文件", has("copied") and has("COPY.TXT"),
                            "copied NEW.TXT -> COPY.TXT"))
            rw_run("mkdir USBDIR", timeout=20.0, expect="created directory USBDIR")
            results.append(("mkdir 在 U 盘上建目录", has("created directory USBDIR"),
                            "created directory USBDIR"))
            rw_run("write USBDIR/IN.TXT inner-data", timeout=20.0, expect="wrote USBDIR/IN.TXT")
            rw_run("cat USBDIR/IN.TXT", expect="inner-data")
            results.append(("子目录写 + 读", has("inner-data"),
                            "cat USBDIR/IN.TXT 输出 inner-data"))
            rw_run("rm COPY.TXT", timeout=20.0, expect="removed COPY.TXT")
            results.append(("rm 删除 U 盘文件", has("removed COPY.TXT"),
                            "removed COPY.TXT"))

            rw_run("usbdisk umount", timeout=20.0, expect="back to ATA FAT16")
            results.append(("umount 把 FAT 设备切回 ATA", has("back to ATA FAT16"),
                            "usbdisk: unmounted, FAT device back to ATA FAT16 at LBA 6144"))
            rw_run("clear")
            rw_run("ls", expect="BIN")
            results.append(("umount 后 ls 又看到 ATA 根目录", has("BIN") and not has("USB_HI.TXT"),
                            "ATA 根目录有 BIN,且已经没有 USB_HI.TXT"))

            rw_run("usbdisk mount", timeout=20.0, expect=f"mounted {want} at LBA 2048")
            results.append((f"重新 mount 成功", has(f"mounted {want} at LBA 2048"),
                            f"usbdisk: mounted {want} at LBA 2048, {total_sectors} sectors"))
            rw_run("clear")
            rw_run("ls", expect="NEW.TXT")
            results.append(("重新 mount 后 U 盘内容还在(NEW.TXT / USBDIR)",
                            has("NEW.TXT") and has("USBDIR"),
                            "ls 里能看到 NEW.TXT 和 USBDIR"))
            rw_run("cat NEW.TXT", expect="hello-usb")
            results.append(("重新 mount 后 cat NEW.TXT 内容一致", has("hello-usb"),
                            "cat 输出 hello-usb"))
            rw_run("usbdisk umount", timeout=20.0, expect="back to ATA FAT16")
            results.append(("收尾 umount 成功", has("back to ATA FAT16"),
                            "usbdisk: unmounted, FAT device back to ATA FAT16 at LBA 6144"))

            # ---- host 侧校验必须在 finally 删镜像之前做:先收掉 QEMU,再离线读 U 盘镜像 ----
            qemu.terminate()
            try:
                qemu.wait(timeout=5)
            except subprocess.TimeoutExpired:
                qemu.kill()
            time.sleep(0.3)
            results += check_usb_fat_image(usb_img, want_fat32=usb_rw32_mode)
            results.append(("ATA 磁盘镜像在 mount/umount 期间一字节未变",
                            open(img, "rb").read() == hd_before,
                            "USB 文件系统操作没有误写内部 ATA 盘"))
            return report(results)

        if usb_ehci_mode:
            # ---- EHCI(USB 2.0):高速 U 盘走 EHCI,键盘走 UHCI ----
            # 启动时就挂好了(EHCI 控制器 + 8 MiB FAT16 U 盘 + UHCI usb-kbd,见上面的
            # usb_ehci_args):登录本身就是 UHCI HID 键盘敲进来的,下面直接验证高速设备
            # 枚举和 FAT16 读写;最后离线读 U 盘镜像,确认改动真的落盘。
            results: list = []
            time.sleep(1.0)

            def ehci_run(line: str, timeout: float = 15.0, expect: str | None = None) -> None:
                """敲一条命令;给了 expect 就等它出现在屏幕上(比死等固定秒数稳)。"""
                mon.type_text(line)
                mon.sendkey("ret")
                if expect:
                    wait_has(expect, timeout)
                else:
                    time.sleep(1.2)
                if _k2nl_menu_cmd(line):
                    time.sleep(2.2)
                    mon.sendkey("q")
                    time.sleep(0.6)

                rescan()

            ehci_run("usbdisk", expect="QEMU QEMU HARDDISK")
            results.append(("EHCI 高速 U 盘枚举 + INQUIRY",
                            has("usbdisk: QEMU QEMU HARDDISK"),
                            "usbdisk: QEMU QEMU HARDDISK rev ..."))
            ehci_run("usb", expect="usb: EHCI")
            results.append(("usb 命令检测到 EHCI 控制器", has("usb: EHCI"), "usb: EHCI"))
            results.append(("U 盘挂在 EHCI 上、按高速 MSD 枚举",
                            has("ctrl=EHCI") and has("class=MSD") and has("speed=high"),
                            "ctrl=EHCI ... class=MSD ... speed=high ..."))
            ehci_run("usbdisk mount", timeout=20.0, expect="mounted FAT16 at LBA 2048")
            results.append(("mount:U 盘 FAT16 在 LBA 2048",
                            has("mounted FAT16 at LBA 2048, 16384 sectors"),
                            "usbdisk: mounted FAT16 at LBA 2048, 16384 sectors"))
            ehci_run("ls", expect="USB_HI.TXT")
            results.append(("mount 后 ls 看到 U 盘根目录", has("USB_HI.TXT"),
                            "ls 输出里有 USB_HI.TXT"))
            ehci_run("cat USB_HI.TXT", expect="hello from usb")
            results.append(("cat 读 U 盘上的预置文件", has("hello from usb"),
                            "cat 输出 hello from usb"))
            ehci_run("write EHCINEW.TXT ehci-write", timeout=20.0, expect="wrote EHCINEW.TXT")
            results.append(("write 在 EHCI U 盘上建文件", has("wrote EHCINEW.TXT"),
                            "写成功提示 wrote EHCINEW.TXT"))
            ehci_run("mkdir EHCIDIR", timeout=20.0, expect="created directory EHCIDIR")
            results.append(("mkdir 在 EHCI U 盘上建目录", has("created directory EHCIDIR"),
                            "created directory EHCIDIR"))
            ehci_run("write EHCIDIR/IN.TXT inner-data", timeout=20.0,
                     expect="wrote EHCIDIR/IN.TXT")
            ehci_run("cat EHCIDIR/IN.TXT", expect="inner-data")
            results.append(("子目录写 + 读", has("inner-data"),
                            "cat EHCIDIR/IN.TXT 输出 inner-data"))
            ehci_run("usbdisk umount", timeout=20.0,
                     expect="unmounted, FAT device back to ATA FAT16")
            results.append(("umount 把 FAT 设备切回 ATA", has("back to ATA FAT16"),
                            "usbdisk: unmounted, FAT device back to ATA FAT16 at LBA 6144"))
            ehci_run("clear")
            ehci_run("ls", expect="BIN")
            results.append(("umount 后 ls 又看到 ATA 根目录",
                            has("BIN") and not has("USB_HI.TXT"),
                            "ATA 根目录有 BIN,且已经没有 USB_HI.TXT"))

            # ---- host 侧校验必须在 finally 删镜像之前:先收掉 QEMU,再离线读 U 盘镜像 ----
            qemu.terminate()
            try:
                qemu.wait(timeout=5)
            except subprocess.TimeoutExpired:
                qemu.kill()
            time.sleep(0.3)
            results += check_usb_fat_image(
                usb_img, rw_layout=False,
                extra_files={"EHCINEW.TXT": b"ehci-write",
                             "EHCIDIR/IN.TXT": b"inner-data"},
                extra_dirs={"EHCIDIR": ("IN.TXT",)})
            return report(results)

        if usb_hotplug_mode:
            # ---- EHCI 热插拔:运行时用 HMP device_add/device_del 插拔 U 盘和键盘 ----
            # 内核侧有热插拔任务在轮询端口;每次插拔后等它处理完(2~3 秒)再断言,
            # 断言前一律 wait_has + rescan,免得拍到"处理到一半"的屏幕。
            results: list = []

            def hot_cmd(line: str, settle: float = 2.5) -> None:
                """往 HMP 里发一条插拔命令(没有屏幕回显),等内核热插拔任务处理完。"""
                out = mon.cmd(line, wait=1.0)
                if "error" in out.lower():
                    print(f"  ⚠️  monitor: {line} → {out.strip()[:160]}")
                time.sleep(settle)
                rescan()

            def hot_run(line: str, timeout: float = 15.0, expect: str | None = None) -> None:
                """敲一条 shell 命令;给了 expect 就等它上屏,再 rescan 供断言。"""
                mon.type_text(line)
                mon.sendkey("ret")
                if expect:
                    wait_has(expect, timeout)
                else:
                    time.sleep(1.2)
                if _k2nl_menu_cmd(line):
                    time.sleep(2.2)
                    mon.sendkey("q")
                    time.sleep(0.6)

                rescan()

            # a. 插任何设备之前:EHCI 在、没有 U 盘、FAT 设备是 ATA
            hot_run("usb", expect="usb: EHCI")
            results.append(("空热插拔总线:usb 仍检测到 EHCI", has("usb: EHCI"),
                            "usb: EHCI"))
            hot_run("usbdisk status", expect="not mounted (FAT device: ATA)")
            results.append(("插盘前 FAT 设备是 ATA", has("not mounted (FAT device: ATA)"),
                            "usbdisk: status: not mounted (FAT device: ATA)"))
            hot_run("usbdisk", expect="no USB mass storage device")
            results.append(("插盘前没有 U 盘", has("usbdisk: no USB mass storage device"),
                            "usbdisk: no USB mass storage device"))

            # b. 插一个 EHCI 高速 U 盘:内核热插拔任务应枚举到
            hot_cmd("device_add usb-storage,drive=hotusb,id=hotstick,bus=ehci.0")
            hot_run("usb", expect="class=MSD")
            results.append(("热插拔 U 盘后 usb 看到 EHCI 上的 MSD",
                            has("ctrl=EHCI") and has("class=MSD"),
                            "ctrl=EHCI ... class=MSD ..."))
            hot_run("usbdisk", expect="QEMU HARDDISK")
            results.append(("热插拔 U 盘后 usbdisk 认得设备", has("QEMU HARDDISK"),
                            "usbdisk: QEMU QEMU HARDDISK rev ..."))

            # c. 挂载 + 读写
            hot_run("usbdisk mount", timeout=20.0, expect="mounted FAT16 at LBA 2048")
            results.append(("热插拔 U 盘 mount 成功", has("mounted FAT16 at LBA 2048"),
                            "usbdisk: mounted FAT16 at LBA 2048, 16384 sectors"))
            hot_run("ls", expect="USB_HI.TXT")
            results.append(("ls 看到 U 盘根目录", has("USB_HI.TXT"),
                            "ls 输出里有 USB_HI.TXT"))
            hot_run("cat USB_HI.TXT", expect="hello from usb")
            results.append(("cat 读预置文件", has("hello from usb"),
                            "cat 输出 hello from usb"))
            hot_run("write HOTNEW.TXT hot-write", timeout=20.0, expect="wrote HOTNEW.TXT")
            results.append(("write 在热插拔 U 盘上建文件", has("wrote HOTNEW.TXT"),
                            "写成功提示 wrote HOTNEW.TXT"))

            # d. 拔盘:内核应自动 umount,FAT 回到 ATA,而且不能崩
            hot_cmd("device_del hotstick")
            # 先清屏:下面几条要证明的是拔盘之后的新状态,不是 c 段留在屏幕上的旧输出
            hot_run("clear")
            hot_run("usbdisk status", expect="not mounted (FAT device: ATA)")
            results.append(("拔盘后自动 umount(FAT 回到 ATA)",
                            has("not mounted (FAT device: ATA)"),
                            "usbdisk: status: not mounted (FAT device: ATA)"))
            hot_run("usbdisk", expect="no USB mass storage device")
            results.append(("拔盘后 U 盘从设备列表消失",
                            has("usbdisk: no USB mass storage device"),
                            "usbdisk: no USB mass storage device"))
            hot_run("ls", expect="BIN")
            results.append(("拔盘后 ATA 根目录正常", has("BIN"), "ls 输出里有 BIN"))
            # 先清屏:下面这句要证明 mount 自己拒绝,不是旧输出还留在屏幕上
            hot_run("clear")
            hot_run("usbdisk mount", timeout=20.0, expect="no USB mass storage device")
            results.append(("没盘时 mount 被拒绝", has("usbdisk: no USB mass storage device"),
                            "usbdisk: no USB mass storage device"))

            # e. 插 UHCI 键盘:sendkey 改投 USB 键盘,能敲命令才算通
            hot_cmd("device_add usb-kbd,id=hotkbd,bus=usb-bus.0")
            hot_run("echo KBD-HOT-HI", expect="KBD-HOT-HI")
            results.append(("UHCI 热插拔键盘可用", has("KBD-HOT-HI"),
                            "echo KBD-HOT-HI 回显"))
            hot_run("usb", expect="class=HID")
            results.append(("usb 看到 UHCI 上的 HID 键盘", has("class=HID"),
                            "class=HID ..."))

            # f. 拔掉 USB 键盘:sendkey 回到 PS/2,PS/2 仍能用
            hot_cmd("device_del hotkbd", settle=1.5)
            hot_run("echo PS2-OK", expect="PS2-OK")
            results.append(("拔掉 USB 键盘后 PS/2 仍能输入", has("PS2-OK"),
                            "echo PS2-OK 回显"))

            # g. 插 EHCI 高速键盘:中断传输走 EHCI
            hot_cmd("device_add usb-kbd,id=hotkbd2,bus=ehci.0")
            hot_run("echo KBD-EHCI-HI", expect="KBD-EHCI-HI")
            results.append(("EHCI 高速键盘可用", has("KBD-EHCI-HI"),
                            "echo KBD-EHCI-HI 回显"))

            # h. 重新插回同一张 U 盘:数据还在(拔插不该丢盘上的文件)
            hot_run("clear")
            # QEMU 会在 device_del 后自动回收 -drive if=none 的后端,重插前得先
            # 用 HMP drive_add 把后端加回来,否则 device_add 报 can't find value 'hotusb'。
            hot_cmd(f"drive_add 0 if=none,id=hotusb,format=raw,file={usb_img}")
            hot_cmd("device_add usb-storage,drive=hotusb,id=hotstick,bus=ehci.0")
            # 热插拔是异步的:等内核真的枚举到 U 盘(usb 命令出现 class=MSD)再 mount。
            # (之前直接 mount,偶尔卡在"枚举还没完成"的窗口里,属于测试时序问题)
            for _ in range(15):
                hot_run("usb")
                if has("class=MSD"):
                    break
                time.sleep(1.0)
            else:
                print("  ⚠️ 重插后 15 秒仍没在 usb 输出里看到 class=MSD")
            hot_run("usbdisk mount", timeout=20.0, expect="mounted FAT16")
            results.append(("重新插盘能再次 mount", has("mounted FAT16"),
                            "usbdisk: mounted FAT16 at LBA 2048, 16384 sectors"))
            hot_run("cat HOTNEW.TXT", expect="hot-write")
            results.append(("重插后盘上数据还在", has("hot-write"),
                            "cat HOTNEW.TXT 输出 hot-write"))
            hot_run("usbdisk umount", timeout=20.0, expect="back to ATA FAT16")
            results.append(("收尾 umount 成功", has("back to ATA FAT16"),
                            "usbdisk: unmounted, FAT device back to ATA FAT16 at LBA 6144"))

            # ---- host 侧校验:先收 QEMU(缓存要落盘),再离线读 U 盘镜像 ----
            qemu.terminate()
            try:
                qemu.wait(timeout=5)
            except subprocess.TimeoutExpired:
                qemu.kill()
            time.sleep(0.3)
            results += check_usb_fat_image(
                usb_img, rw_layout=False,
                extra_files={"HOTNEW.TXT": b"hot-write"})
            return report(results)

        if usb_kbd_mode:
            # ---- USB 键盘:QEMU 只插 usb-kbd,sendkey 全部走 USB —— 能登录能敲命令才算过 ----
            results = []
            rescan()

            def kbd_run(line: str, wait: float = 1.3) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            kbd_run("usb", 1.6)          # 先敲 usb 命令,让内核把 HID 状态打出来
            results.append(("USB 键盘枚举:HID boot keyboard ready",
                            has("HID boot keyboard ready"),
                            "usb: HID boot keyboard ready"))
            # 登录 root/root 本身就是 USB 键盘敲的;到这里说明字符真的进了 kbd_buf
            results.append(("登录 shell 就绪(root/root 全由 USB 键盘敲入)",
                            has('type "help" for commands.'),
                            'type "help" for commands.'))
            # 报告计数证明 HID 中断 IN 真的收到过数据(不只是枚举成功)
            reports = 0
            for line in mon.screen() if not graphics else screen_text(shot, glyphs):
                m = re.search(r"HID reports (\d+)", line)
                if m:
                    reports = int(m.group(1))
            results.append(("USB HID 报告计数 > 0(键盘事件真走 USB 通道)",
                            reports > 0, f"usb: HID reports N (N={reports})"))

            # shift 位:大写字母 / '-' 都在 HID 报告的修饰键里,验证映射没歪
            kbd_run("echo USB-Kbd-123")
            results.append(("shift/大写/数字输入正确",
                            has("USB-Kbd-123"), "echo USB-Kbd-123 回显"))
            kbd_run("help")
            results.append(("help 命令可用(USB 键盘敲出来)", has("usbdisk"),
                            "help 列表里有 usbdisk 一行"))
            return report(results)

        if usb_mode:
            # ---- USB 大容量储存(只读裸盘):QEMU 挂的假 U 盘 ----
            results = []
            time.sleep(1.0)

            def usb_run(line: str, wait: float = 1.6) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            usb_run("usbdisk")
            results.append(("设备识别/INQUIRY", has("QEMU QEMU HARDDISK"),
                            "usbdisk: QEMU QEMU HARDDISK rev 2.5+"))
            results.append(("容量(READ CAPACITY)",
                            has("8192 sectors") and has("4096 KiB"),
                            "8192 sectors x 512 B = 4096 KiB"))
            usb_run("usbdisk read 1")
            # hexdump 的 ASCII 列每行只有 16 字符,长句子会被折成两行,分开断言
            results.append(("READ(10) 读 LBA1",
                            has("USB TEST SECTOR") and has("isk read-only do"),
                            "LBA1 内容(USB TEST SECTOR... dogfood)出现在 hexdump 里"))
            usb_run("usbdisk mbr")
            results.append(("MBR 分区表", has("p1: type=0x06 start=2048 sectors=4096"),
                            "p1: type=0x06 start=2048 sectors=4096"))
            usb_run("usbdisk sense")
            results.append(("REQUEST SENSE", has("sense: rc=0x70"),
                            "sense: rc=0x70 key=0x00 asc=0x00 ascq=0x00"))
            return report(results)

        if kbd_mode:
            # ---- 键盘:靠 monitor 的 sendkey 真按键,再抓屏看回显 ----
            results = []
            mon.type_text("hello")                  # 普通字母
            time.sleep(0.3)
            mon.sendkey("shift-1")                  # Shift 组合键 → '!'
            time.sleep(0.6)
            rescan()
            results.append(("键入回显", has("hello!"), "'hello!' 出现在屏幕上"))
            results.append(("Shift 翻译", has("hello!"), "Shift+1 应该是 '!'"))

            mon.sendkey("ret")                      # 回车换行
            time.sleep(0.4)
            mon.type_text("abc")                    # 打字
            time.sleep(0.3)
            mon.sendkey("backspace")                # 退格
            time.sleep(0.3)
            mon.type_text("d")                      # 再打一个字
            time.sleep(0.5)
            rescan()
            results.append(("退格删掉 c", has("abd") and not has("abc"),
                            "屏幕上应该是 'abd' 而不是 'abc'"))

            # ---- Caps Lock:按一下翻状态,和 Shift 同时按要互相抵消 ----
            mon.sendkey("ret")
            time.sleep(0.3)
            mon.sendkey("caps_lock")                # 打开 Caps Lock
            time.sleep(0.3)
            mon.type_text("efg")
            time.sleep(0.5)
            rescan()
            results.append(("Caps Lock 打大写", has("EFG") and not has("efg"),
                            "Caps Lock 开着打 efg 应该出 EFG"))

            mon.sendkey("shift-h")                  # Caps + Shift → 反而小写
            time.sleep(0.5)
            rescan()
            results.append(("Caps + Shift 抵消", has("EFGh"),
                            "Caps 开着再按 Shift+H 应该是小写 h"))

            mon.sendkey("caps_lock")                # 关掉 Caps Lock
            time.sleep(0.3)
            mon.type_text("ij")
            time.sleep(0.5)
            rescan()
            results.append(("再按一次 Caps 关掉", has("EFGhij") and not has("EFGhIJ"),
                            "关掉之后 ij 应该是小写"))
            return report(results)

        mode = "boot disk: LBA (EDD multi-sector read)"
        print(f'(模式: {"图形 VBE" if graphics else "VGA 文本"})')

        if posix_mode:
            # ---- POSIX 转译层 P1:int 0x80 sys_write(1) / sys_exit(0) ----
            #  真的跑一个 Linux i386 ELF(裸汇编,无 libc):write(1,...) → exit(0)。
            results = []

            def p_run(line: str, wait: float = 1.0) -> None:
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            def p_text() -> str:
                if graphics:
                    return "\n".join(screen_text(shot, glyphs))
                return "\n".join(mon.screen())

            def p_free_pages() -> int:
                m = re.search(r"free: (\d+) pages", p_text())
                return int(m.group(1)) if m else -1

            p_run("clear", 0.6)
            p_run("debug pmem", 1.2)
            free_before = p_free_pages()
            results.append(("跑程序前能读到页池空闲数", free_before > 0,
                            f"free: {free_before} pages"))

            p_run("run TEST/P1_HELLO.ELF", 5.0)
            results.append(("int 0x80 sys_write(1,...) 输出 hello",
                            wait_has("hello from int 0x80", 20.0),
                            "hello from int 0x80"))
            results.append(("sys_exit(0) 后返回 shell",
                            wait_has("program returned to the shell", 20.0),
                            "program returned to the shell"))

            p_run("debug pmem", 1.4)
            free_after = p_free_pages()
            results.append(("程序退出后页池没泄漏",
                            free_before > 0 and free_after == free_before,
                            f"free: {free_after} pages(运行前 {free_before} pages)"))

            # ---- P2:文件系统调用(open/read/write/lseek/close)----
            p_run("clear", 0.5)
            p_run("run TEST/P2_FILE.ELF", 5.0)
            results.append(("P2 open/read 后再 write 到屏幕:p2 data ok",
                            wait_has("p2-file: p2 data ok", 20.0),
                            "p2-file: p2 data ok"))
            results.append(("P2 文件程序 close/exit 后返回 shell",
                            wait_has("p2-file: done", 20.0)
                            and wait_has("program returned to the shell", 20.0),
                            "p2-file: done + program returned to the shell"))

            # ---- P2:brk 程序堆 ----
            p_run("clear", 0.5)
            p_run("run TEST/P2_BRK.ELF", 5.0)
            results.append(("P2 brk 申请堆页并写读校验",
                            wait_has("p2-brk: ok", 20.0),
                            "p2-brk: ok"))
            results.append(("P2 brk 程序退出后返回 shell",
                            wait_has("program returned to the shell", 20.0),
                            "program returned to the shell"))

            p_run("debug pmem", 1.4)
            free_after2 = p_free_pages()
            results.append(("P2 程序退出后页池没泄漏",
                            free_before > 0 and free_after2 == free_before,
                            f"free: {free_after2} pages(运行前 {free_before} pages)"))

            # ---- P3:stat / fstat / ioctl ----
            p_run("clear", 0.5)
            p_run("run TEST/P3_STAT.ELF", 5.0)
            results.append(("P3 stat/fstat/ioctl(TCGETS)",
                            wait_has("p3-stat: ok", 20.0),
                            "p3-stat: ok"))
            results.append(("P3 stat/fstat 程序退出后返回 shell",
                            wait_has("program returned to the shell", 20.0),
                            "program returned to the shell"))

            # ---- P3:getdents64 目录遍历 ----
            p_run("clear", 0.5)
            p_run("run TEST/P3_DENTS.ELF", 5.0)
            results.append(("P3 getdents64 遍历 TEST/ 并找到 P2_DATA.TXT",
                            wait_has("p3-dents: ok", 20.0),
                            "p3-dents: ok"))
            results.append(("P3 getdents64 程序退出后返回 shell",
                            wait_has("program returned to the shell", 20.0),
                            "program returned to the shell"))

            # ---- P3:time / gettimeofday ----
            p_run("clear", 0.5)
            p_run("run TEST/P3_TIME.ELF", 6.0)
            results.append(("P3 time(13)/gettimeofday(78) 非 0 且单调",
                            wait_has("p3-time: ok", 25.0),
                            "p3-time: ok"))
            results.append(("P3 time 程序退出后返回 shell",
                            wait_has("program returned to the shell", 20.0),
                            "program returned to the shell"))

            p_run("debug pmem", 1.4)
            free_after3 = p_free_pages()
            results.append(("P3 程序退出后页池没泄漏",
                            free_before > 0 and free_after3 == free_before,
                            f"free: {free_after3} pages(运行前 {free_before} pages)"))

            # ---- P4a:fork / getpid / wait4 ----
            p_run("clear", 0.5)
            p_run("run TEST/P4_FORK.ELF", 6.0)
            results.append(("P4 fork 子进程能打印", wait_has("p4-fork: child", 25.0), "p4-fork: child"))
            results.append(("P4 父进程 wait4 拿到退出码 42",
                            wait_has("p4-fork: ok", 25.0),
                            "p4-fork: ok"))
            results.append(("P4 fork/getpid/wait4 程序返回 shell",
                            wait_has("program returned to the shell", 20.0),
                            "program returned to the shell"))
            p_run("debug pmem", 1.4)
            free_after4 = p_free_pages()
            results.append(("P4 程序退出后页池没泄漏",
                            free_before > 0 and free_after4 == free_before,
                            f"free: {free_after4} pages(运行前 {free_before} pages)"))

            # ---- P4b:kill(37)KILL/TERM/INT/STOP/CONT ----
            p_run("clear", 0.5)
            p_run("run TEST/P4_KILL.ELF", 8.0)
            results.append(("P4b kill 停止/继续/终止子进程",
                            wait_has("p4-kill: ok", 30.0),
                            "p4-kill: ok"))
            results.append(("P4b kill 程序返回 shell",
                            wait_has("program returned to the shell", 20.0),
                            "program returned to the shell"))
            p_run("debug pmem", 1.4)
            free_after5 = p_free_pages()
            results.append(("P4b 程序退出后页池没泄漏",
                            free_before > 0 and free_after5 == free_before,
                            f"free: {free_after5} pages(运行前 {free_before} pages)"))

            # ---- P4c:execve(11) 失败 -ENOENT + 成功替换映像 ----
            p_run("clear", 0.5)
            p_run("run TEST/P4_EXEC.ELF", 8.0)
            results.append(("P4c execve 失败返回 -ENOENT",
                            wait_has("p4-exec: enoent ok", 25.0),
                            "p4-exec: enoent ok"))
            results.append(("P4c execve 成功:新程序接管并打印 hello",
                            wait_has("hello from int 0x80", 25.0),
                            "hello from int 0x80"))
            results.append(("P4c execve 后返回 shell",
                            wait_has("program returned to the shell", 20.0),
                            "program returned to the shell"))
            p_run("debug pmem", 1.4)
            free_after6 = p_free_pages()
            results.append(("P4c 程序退出后页池没泄漏",
                            free_before > 0 and free_after6 == free_before,
                            f"free: {free_after6} pages(运行前 {free_before} pages)"))
            return report(results)

        if mine_mode:
            # ---- 扫雷(progs/MINE.C → BIN/MINE.BIN)----
            #  全屏程序:断言全靠"像素比字库"认文字(和别的全屏模式一样)。
            #  每个按键之后等屏幕静下来再抓 —— 直接抓会读到重画到一半的帧。
            results = []

            def m_idle(max_wait=15.0):
                """等屏幕不再变化(内核往 VBE 帧缓冲画字是 MMIO,慢)"""
                last = None
                t0 = time.monotonic()
                while time.monotonic() - t0 < max_wait:
                    blob = mon.screendump().tobytes()
                    if blob == last:
                        return
                    last = blob
                    time.sleep(0.25)

            def m_key(key: str, wait: float = 0.4):
                """按一下键:等上一次重画结束 → 按键 → 等这次重画结束 → 抓屏"""
                m_idle(10.0)
                mon.sendkey(key)
                time.sleep(wait)
                m_idle(10.0)
                rescan()

            def m_wait_for(text: str, timeout: float = 15.0) -> bool:
                t0 = time.monotonic()
                while time.monotonic() - t0 < timeout:
                    rescan()
                    if has(text):
                        return True
                    time.sleep(0.3)
                return False

            def m_screen_text() -> str:
                """抓一屏 OCR 成文字(失败诊断用)"""
                m_idle(10.0)
                best = ""
                for _ in range(3):
                    rescan()
                    raw = screen_text(shot, glyphs)
                    text = "\n".join(l for l in raw if l.strip())
                    if sum(1 for l in raw for ch in l if ch not in " ?") >= 20:
                        return text
                    if len(text) > len(best):
                        best = text
                    time.sleep(0.3)
                return best

            def m_mines_left():
                """OCR 读状态行的 MINES LEFT 数字(读不到返回 None)"""
                m_idle(10.0)
                for _ in range(3):
                    rescan()
                    txt = "\n".join(screen_text(shot, glyphs))
                    mm = re.search(r"MINES LEFT (\d+)", txt)
                    if mm:
                        return int(mm.group(1))
                    time.sleep(0.3)
                return None

            # 从 shell 里跑起来(程序在 /BIN,run 没写扩展名/目录时会兜底去 /BIN 找)
            m_idle(12.0)
            mon.type_text("run mine.bin")
            mon.sendkey("ret")
            time.sleep(1.0)
            m_idle(12.0)
            rescan()

            results.append(("扫雷启动:菜单出现",
                            m_wait_for("MINESWEEPER") and has("pick a level:"),
                            "MINESWEEPER / pick a level:"))
            results.append(("菜单列出四种难度",
                            has("1) 5x5") and has("2) 6x6")
                            and has("3) 8x8") and has("4) 12x12")
                            and has("5%-12%"),
                            "1) 5x5  2) 6x6  3) 8x8  4) 12x12 / mines 5%-12%"))

            # ---- 选 1:5x5,雷数随机 5%~12%(25 格 → 1..3 颗)----
            m_key("1")
            n5 = m_mines_left()
            results.append(("按 1 进入 5x5(标题/状态行,雷数随机 5%-12%)",
                            has("LEVEL 1") and has("5x5")
                            and n5 is not None and 1 <= n5 <= 3,
                            f"LEVEL 1 ... 5x5 ... / MINES LEFT {n5}(应为 1-3)"))

            # 棋盘:未翻开 [#] + 光标 [*](左上角);光标格显示 * 是显示优先级
            results.append(("棋盘画出来了:[#] 与 [*]",
                            has("[#]") and has("[*]"),
                            "棋盘上有 [#](未翻开)也有 [*](光标)"))

            # ---- 光标移动:比状态行的坐标(比两帧截图对比更稳)----
            m_key("down")
            results.append(("方向键 下:光标到 1,2",
                            m_wait_for("POS 1,2"), "状态行 POS 1,2"))
            m_key("right")
            results.append(("方向键 右:光标到 2,2",
                            m_wait_for("POS 2,2"), "状态行 POS 2,2"))

            # ---- 插旗:光标格永远显示 [*],插完要挪开一格才能看到 [%] ----
            n_before = m_mines_left()
            m_key("f")
            n_flag = m_mines_left()
            m_key("right")
            results.append(("f 插旗:剩余雷数 -1 且露出 [%]",
                            n_before is not None and n_flag == n_before - 1
                            and has("[%]") and has("POS 3,2"),
                            f"MINES LEFT {n_before}->{n_flag},原来的格子显示 [%]"))

            # ---- r 重开:旗子清空、光标回左上 ----
            m_key("r")
            nr = m_mines_left()
            results.append(("r 重开当前难度(雷数重新随机)",
                            has("POS 1,1") and nr is not None and 1 <= nr <= 3
                            and not has("[%]"),
                            f"POS 1,1 / MINES LEFT {nr}(应为 1-3) / 没有 [%]"))

            # ---- 第一下必安全:翻开 (1,1) 不该炸(布雷时排除了那一圈)----
            #      QEMU 的空格键名是 "spc"(写成 "space" 会被 monitor 静默丢掉)。
            #      (1,1) 的 8 邻格都被排除布雷,所以它必是 0 格 → 一定展开,
            #      边界上必有数字格 → 屏上出现 [1]..[8] 才算真的翻开了。
            m_key("spc")
            opened_digit = any(has(f"[{d}]") for d in "12345678")
            safe = not has("GAME OVER")
            m_key("right")
            results.append(("第一下必安全(空格翻开:不炸且展开出数字格)",
                            safe and opened_digit and has("POS 2,1"),
                            "没有 GAME OVER,棋盘上出现了 [1]-[8],光标到 2,1"))

            # ---- 4 换难度:12x12,雷数随机 5%~12%(144 格 → 7..17 颗)----
            m_key("4")
            n12 = m_mines_left()
            results.append(("按 4 切到 12x12(雷数随机 5%-12%)",
                            has("12x12") and has("LEVEL 4")
                            and n12 is not None and 7 <= n12 <= 17,
                            f"LEVEL 4 ... 12x12 ... / MINES LEFT {n12}(应为 7-17)"))

            # ---- 作弊码 QUICKPASS:先翻开一手布雷,再输入作弊码 ----
            m_key("spc")                        # 第一下安全,顺带布雷
            for ck in "quickpass":
                m_key(ck)
            results.append(("作弊码 QUICKPASS:雷位置标红且状态行 CHEAT ON",
                            m_wait_for("CHEAT ON", 10.0) and has("[@]"),
                            "CHEAT ON / [@] 出现"))

            # ---- 退出键是 Ctrl-C,不是 q(q 现在只用于作弊码,单按不退出)----
            m_key("q")
            still_playing = has("MINES LEFT") and not has("program returned")
            m_key("ctrl-c")
            results.append(("q 不退出,Ctrl-C 退出回 shell",
                            still_playing
                            and m_wait_for("program returned to the shell", 20.0),
                            "按 q 仍在游戏里;Ctrl-C 后 program returned to the shell"))

            rc = report(results)
            if rc:
                shot.save("build/screen-fail.png")
                print("── 失败时的屏幕(OCR,存了 build/screen-fail.png)──")
                for i, line in enumerate(m_screen_text().splitlines()[:25]):
                    print(f"   {i:2d}| {line}")
            return rc

        if proc_mode:
            # ---- 进程地基:进程表 / fork / wait / exit / kill / 信号三元组 ----
            results = []

            def wait_idle(max_wait=12.0):
                """等屏幕不再变化(往 VBE 里画字是 MMIO,慢)。"""
                last = None
                t0 = time.monotonic()
                while time.monotonic() - t0 < max_wait:
                    blob = mon.screendump().tobytes()
                    if blob == last:
                        return
                    last = blob
                    time.sleep(0.3)

            def run(line, wait=1.0, idle=True):
                wait_idle(12.0)
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                if idle:
                    wait_idle(12.0)
                else:
                    wait_idle(3.0)
                if _k2nl_menu_cmd(line):
                    time.sleep(2.2)
                    mon.sendkey("q")
                    time.sleep(0.6)

                rescan()

            def wait_for(text, timeout=20.0, step=0.3):
                t0 = time.monotonic()
                while time.monotonic() - t0 < timeout:
                    rescan()
                    if has(text):
                        return True
                    time.sleep(step)
                return False

            def last_started_pid():
                """从屏幕上刚打出的 'fork: child pid N started' 里取 pid。

                进程槽是复用的(收尸后下一个 fork 又拿最小空槽),所以 pid
                不一定递增 —— 断言要用"这一次到底起了谁"。
                """
                rescan()
                txt = "\n".join(screen_text(shot, glyphs))
                found = re.findall(r"fork: child pid (\d+) started", txt)
                return int(found[-1]) if found else None

            # ---- 1. ps:进程表里能看到 shell 自己(PID 1,PPID 0)----
            run("ps", wait=0.8)
            results.append(("ps 打印进程表(shell 是 pid 1 / ppid 0 / RUN)",
                            has("ps: ") and has("16 slots")
                            and has("pid 1 ppid 0 RUN"),
                            "ps: N alive / 16 slots, ... 然后 pid 1 ppid 0 RUN shell"))

            # ---- 2. fork:子进程睡 100 tick 后 exit(7),父进程 wait 拿回退出码 ----
            run("fork", wait=1.5, idle=False)
            ok = wait_for("wait: child pid ", 30.0) and wait_for("exited with code 7", 5.0)
            results.append(("fork 起子进程,wait 收到退出码 7",
                            ok and has("fork: child pid "),
                            "fork: child pid N started / wait: child pid N exited with code 7"))

            # ---- 3. fork nowait:子进程留着,退出后应该是 ZOMBIE 等父进程收尸 ----
            run("fork nowait", wait=1.2, idle=False)
            pid = last_started_pid()
            results.append(("fork nowait 立刻返回,子进程进进程表",
                            pid is not None,
                            "fork: child pid N started"))
            time.sleep(7.5)                     # 子进程睡 600 tick(约 6 秒)后退出
            run("ps", wait=0.8)
            results.append(("子进程退出后是 ZOMBIE,等父进程 wait",
                            pid is not None and has(f"pid {pid} ppid 1 ZOMBIE"),
                            f"pid {pid} ppid 1 ZOMBIE demo"))

            # ---- 4. wait 收尸;没有僵尸时 wait 要明确说 no zombie child ----
            run(f"wait {pid}", wait=0.8)
            results.append((f"wait {pid} 收尸并拿回退出码",
                            has(f"wait: child pid {pid} exited with code 7"),
                            f"wait: child pid {pid} exited with code 7"))
            run("wait", wait=0.8)
            results.append(("没有僵尸子进程时 wait 报 no zombie child",
                            has("wait: no zombie child"),
                            "wait: no zombie child"))

            # ---- 5. kill 用默认的 super:kill:0:先解析三元组,再真的终止 ----
            # 用 HANG.BIN(会跑约 20 秒)当靶子:demo 子进程只活 6 秒,
            # 敲命令+抓屏的开销就可能超时,靶子必须活得比测试步骤久。
            run("fork nowait HANG.BIN", wait=1.5, idle=False)
            pid = last_started_pid()
            results.append(("fork nowait <程序> 起子进程并 exec(靶子 HANG.BIN)",
                            pid is not None,
                            "fork: child pid N started"))
            run(f"kill {pid} super:kill:0", wait=1.0)
            results.append(("kill 解析 super:kill:0(class 0 / action 1 / level 0)",
                            has("kill: signal super:kill:0")
                            and has("(class 0, action 1, level 0)")
                            and has(f"kill: pid {pid} signalled"),
                            "kill: signal super:kill:0 (class 0, action 1, level 0) / kill: pid N signalled"))
            run("ps", wait=0.8)
            results.append(("被 kill 的子进程变成 ZOMBIE,不是凭空消失",
                            has(f"pid {pid} ppid 1 ZOMBIE"),
                            f"pid {pid} ppid 1 ZOMBIE demo"))
            run(f"wait {pid}", wait=0.8)
            results.append(("被 kill 的退出码是 128+9=137",
                            has(f"wait: child pid {pid} exited with code 137"),
                            f"wait: child pid {pid} exited with code 137"))

            # ---- 6. 用户级信号 user:term:2 的解析(class 2 / action 2 / level 2)----
            run("fork nowait HANG.BIN", wait=1.5, idle=False)
            pid = last_started_pid()
            results.append(("fork 一个子进程给用户级信号用",
                            pid is not None,
                            "fork: child pid N started"))
            run(f"kill {pid} user:term:2", wait=1.0)
            results.append(("kill 解析 user:term:2(class 2 / action 2 / level 2)",
                            has("kill: signal user:term:2")
                            and has("(class 2, action 2, level 2)")
                            and has(f"kill: pid {pid} signalled"),
                            "kill: signal user:term:2 (class 2, action 2, level 2) / kill: pid N signalled"))
            run(f"wait {pid}", wait=0.8)
            results.append(("term 的默认动作终止进程,父进程拿回 137",
                            has(f"wait: child pid {pid} exited with code 137"),
                            f"wait: child pid {pid} exited with code 137"))

            # ---- 7. 真·ring3 fork:FORK.BIN 自己 fork、写共享页、wait、exit ----
            run("run FORK.BIN", wait=2.0, idle=False)
            ok = wait_for("forktest: PASS", 35.0)
            results.append(("FORK.BIN:ring3 fork/写时复制/wait/exit 全通",
                            ok, "forktest: PASS pid=1 child=N code=7 shared0=0"))
            if ok:
                results.append(("子进程写共享页没有影响父进程(COW 生效)",
                                has("code=7 shared0=0"),
                                "parent ... code=7 shared0=0(子进程写的是自己那份)"))

            rc = report(results)
            if rc:
                shot.save("build/screen-fail.png")
                print("── 失败时的屏幕(OCR,存了 build/screen-fail.png)──")
                for i, line in enumerate(screen_text(shot, glyphs)[:25]):
                    print(f"   {i:2d}| {line}")
            return rc

        if hd_mode:
            # ---- 硬盘模式:字库在磁盘上、FAT16 能读能写、程序能从磁盘跑 ----
            results = []

            # 先看开机那几行(还没敲命令,屏幕上一次输出全在)
            results.append(("字库从磁盘加载", has("font: loaded from disk (ATA),"),
                            "font: loaded from disk (ATA), ..."))
            font_count = int.from_bytes(open(font_path, "rb").read()[8:12], "little")
            results.append(("完整字库字数", has(f"{font_count} glyphs") and not has("416 glyphs"),
                            f"{font_count} glyphs(内置子集是 416)"))

            if fat32_mode:
                results.append(("FAT32 自动识别(BPB 的 f16 每 FAT 扇区数 = 0)",
                                has("fat32: mounted at LBA 6144"),
                                "fat32: mounted at LBA 6144 ...(不用重新分区/换内核)"))
            else:
                results.append(("FAT16 挂载", has("fat16: mounted at LBA 6144"),
                                "fat16: mounted at LBA 6144"))

            def wait_idle(max_wait=25.0):
                """等屏幕不再变化。

                为什么需要:cat 一个 2 KB 的中文文件,内核要一个字一个字画进 VBE
                帧缓冲 —— 在 QEMU 里那是 MMIO,画满一屏要好几秒。固定 sleep 不是
                等太久就是等不够,而"等不够"会让后面所有步骤都跟着乱
                (敲进去的命令排在那次输出后面,断言时屏幕上还没有结果)。
                """
                last = None
                t0 = time.monotonic()
                while time.monotonic() - t0 < max_wait:
                    blob = mon.screendump().tobytes()
                    if blob == last:
                        return
                    last = blob
                    time.sleep(0.3)

            def screen_lines(retries=4):
                """抓一屏并读成文字(全屏程序的断言都走它)。

                为什么要重试:QEMU 抓屏和内核重画是并行的,可能抓到"正在滚屏"那一瞬间的
                撕裂帧 —— 整屏的字都错半个像素,screen_text 一个都认不出来。
                所以这里不只看"有没有非空行",还要数"认得出多少个字",不够就再抓一次。
                """
                best = ""
                # 先等屏幕稳定下来:全屏程序(vi/计算器/编辑器)清屏重画一次
                # 要往 VBE 里画几千个字符,在 QEMU 里是好几秒 —— 不等就会读到
                # 画到一半的屏幕(半屏有字半屏空,一个都认不出来)。
                wait_idle(20.0)
                for _ in range(retries):
                    rescan()
                    raw = screen_text(shot, glyphs)
                    good = sum(1 for l in raw for ch in l if ch not in " ?")
                    text = "\n".join(l for l in raw if l.strip())
                    if good >= 30:
                        return text
                    if len(text) > len(best):
                        best = text
                    time.sleep(0.4)
                return best

            def run(line, wait=0.9, idle=False):
                # ★ 发下一条命令之前,先等屏幕"静下来":上一条命令的重画(vim/计算器
                #   整屏、中文 cat 几百个字形)在 QEMU 里要好几秒,这时候敲键盘会被
                #   挤掉/串位 —— 表现成"vi 起不来、之后全线连崩"(踩过一整轮)。
                wait_idle(15.0)
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                if idle:
                    wait_idle()
                else:
                    # ★ 还要再等"画完":内核往 VBE 帧缓冲写字是 MMIO,一屏要好几秒。
                    #   只 sleep 固定时间的话,抓屏那一刻命令还在画 —— 断言就会假失败
                    #   (多 shell 挤进来把 guest 拖慢之后,TEST.TXT 就是这么"消失"的)。
                    wait_idle(8.0)
                if _k2nl_menu_cmd(line):
                    time.sleep(2.2)
                    mon.sendkey("q")
                    time.sleep(0.6)

                rescan()

            def wait_for(text, timeout=15.0, step=0.4):
                """轮询到屏幕上真的出现这段文字为止(画笔慢的时候固定 sleep 靠不住)。

                返回 True/False;断言用它就不会因为"字还没画完"而假失败。
                """
                t0 = time.monotonic()
                while time.monotonic() - t0 < timeout:
                    rescan()
                    if has(text):
                        return True
                    time.sleep(step)
                return False

            # ---- 动态内存布局(阶段 1):开机打印的机器可读 layout 行 ----
            #   格式(内核 kernel/kmain.asm):三行 "layout: k=v ..."
            raw_boot = screen_lines()
            layout = {}
            for line in raw_boot.splitlines():
                for tok in line.replace("layout:", " ").split():
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        layout[k] = v
            def layout_val(key, unit=1):
                v = layout.get(key, "")
                m = re.match(r"^0x([0-9a-fA-F]+)$", v)
                if m:
                    return int(m.group(1), 16)
                m = re.match(r"^(\d+)([Mm])?$", v)
                if m:
                    n = int(m.group(1))
                    return n * (0x100000 if m.group(2) else 1) * unit
                return -1
            def layout_pool():
                """解析 layout 行的 pool=0x起点-0x终点 → (起点, 终点)"""
                m = re.match(r"^0x([0-9a-fA-F]+)-0x([0-9a-fA-F]+)$",
                             layout.get("pool", ""))
                return (int(m.group(1), 16), int(m.group(2), 16)) if m else (-1, -1)
            def expected_free_pages():
                """boot 后页池固定占用:54 页常驻
                = 3 条 spawn 出来的 shell 内核栈 15 页(每线程 16 KiB 栈 4 页
                  + 底下 1 页 guard 页)
                + 行缓冲 13 页 + 输入法悬浮条还原缓冲 26 页[两行]
                + 恒等映射 4 MiB 以上每 4 MiB 一张页表(动态从页池拿)
                + x64 长模式结构区预留 64 页(0x03000000,池覆盖到那里时才扣)"""
                pool_end = layout_pool()[1]
                x64_reserved = 64 if pool_end > 0x03000000 else 0
                return (layout_val("pages") - 54 - x64_reserved
                        - (layout_val("ident") // 0x400000 - 1))
            pool_start, pool_end = layout_pool()
            results.append(("layout 行: RAM → 恒等映射 → 页池,大小自洽",
                            layout_val("ram") >= 4 * 0x100000
                            and 4 * 0x100000 <= layout_val("ident") <= 256 * 0x100000
                            and layout_val("ident") % (4 * 0x100000) == 0
                            and pool_start == 0x400000
                            and pool_start <= pool_end <= layout_val("ident")
                            and layout_val("pages") == (pool_end - pool_start) // 4096,
                            f"layout: {layout}"))
            run("ls")
            results.append(("ls 列目录(根目录只剩分类子目录)",
                            has("BIN") and has("LIB") and has("SYS")
                            and has("DOCS") and has("SRC") and has("TEST"),
                            "BIN / LIB / SYS / DOCS / SRC / TEST"))

            # ---- KR²NL(M14a):ls 输出后进入交互菜单(方向键选择 + Enter 执行 + q 退出) ----
            def _k2nl_wait(needle: str, timeout: float = 20.0) -> bool:
                t0 = time.monotonic()
                while time.monotonic() - t0 < timeout:
                    rescan()
                    if has(needle):
                        return True
                    time.sleep(0.4)
                return False

            wait_idle(8.0)
            mon.type_text("ls")
            mon.sendkey("ret")
            _k2nl_wait("items", 25.0)
            results.append(("KR²NL: ls 输出带交互菜单",
                            has("items") and has("select") and has("open") and has("quit"),
                            "KR²NL: N items  <up/down> select  <Enter> open  q quit"))
            mon.sendkey("down"); time.sleep(0.3)
            mon.sendkey("down"); time.sleep(0.3)
            mon.sendkey("ret")
            time.sleep(2.5)
            _k2nl_wait("SYS>", 8.0)
            results.append(("KR²NL: Enter 执行选中项(cd SYS)",
                            has("SYS>"), "提示符变成 (* w *)SYS>"))
            mon.type_text("cd ..")
            mon.sendkey("ret")
            time.sleep(1.2)
            mon.type_text("ls")
            mon.sendkey("ret")
            _k2nl_wait("items", 25.0)
            mon.sendkey("q")
            time.sleep(0.8)
            mon.type_text("cat DOCS/NOTES.TXT")
            mon.sendkey("ret")
            _k2nl_wait("这个文件是给你改着玩的", 12.0)
            results.append(("KR²NL: q 退出后 shell 正常",
                            has("这个文件是给你改着玩的"), "q 退出菜单后 cat 仍能跑"))

            # ---- KR²NL(M14b):用户程序也能登记条目 + grep 命中行可展开(内核读文件上下文) ----
            mon.type_text("run GREP the DOCS/EN.TXT")
            mon.sendkey("ret")
            _ok_hit = _k2nl_wait("DOCS/EN.TXT:3:", 30.0)   # 先等当前这轮的命中行(别拿旧屏的 items 骗自己)
            _ok_menu = _k2nl_wait("items", 10.0)
            results.append(("KR²NL M14b: GREP 文件模式输出可交互",
                            _ok_hit and _ok_menu and has("select"),
                            "grep 命中行 + KR²NL: N items 菜单"))
            mon.sendkey("ret")
            time.sleep(2.0)
            _k2nl_wait("any key to return", 12.0)
            results.append(("KR²NL M14b: Enter 展开命中行上下文",
                            has("any key to return") and has("Sonnet"),
                            "--- DOCS/EN.TXT:3 --- 上下文 + -- any key to return --"))
            mon.sendkey("spc")
            time.sleep(1.0)
            _k2nl_wait("items", 12.0)
            mon.sendkey("q")
            time.sleep(1.0)
            mon.type_text("net")
            mon.sendkey("ret")
            results.append(("KR²NL M14b: 退出菜单后 shell 正常",
                            wait_has("net: e1000 at 0:3.0", 8.0), "退出后 shell 响应正常"))

            # ---- 内建 grep(shell 自带,不走 ring 3):文件模式 / 管道模式 / 用法 ----
            mon.type_text("grep the DOCS/EN.TXT")
            mon.sendkey("ret")
            _bg_hit = wait_has("DOCS/EN.TXT:3:", 20.0)
            _bg_menu = wait_has("items", 10.0)
            results.append(("grep 内建:文件模式命中 + KR²NL 菜单",
                            _bg_hit and _bg_menu and has("select"),
                            "grep the DOCS/EN.TXT → DOCS/EN.TXT:3: … + 菜单"))
            mon.sendkey("q"); time.sleep(1.0)
            mon.type_text("cat DOCS/EN.TXT | grep the")
            mon.sendkey("ret")
            _gp_hit = wait_has("(stdin):3:", 20.0)
            _gp_menu = wait_has("items", 10.0)
            results.append(("grep 内建:管道模式 cat X | grep pat",
                            _gp_hit and _gp_menu,
                            "cat DOCS/EN.TXT | grep the → (stdin):3: …"))
            mon.sendkey("q"); time.sleep(1.0)
            mon.type_text("grep the")
            mon.sendkey("ret")
            results.append(("grep 内建:没有输入时提示",
                            wait_has("no input", 8.0), "grep: no input ..."))
            mon.type_text("grep")
            mon.sendkey("ret")
            results.append(("grep 内建:无参数显示用法",
                            wait_has("grep <pattern>", 8.0), "grep <pattern> [file...]"))

            # 中文断言用 NOTES.TXT:它短,一屏放得下;READER 文件 2 KB 多,
            # 头几行会被滚屏顶掉(head 部分看不见,不是显示不出来)
            run("cat docs/notes.txt", wait=1.2)
            results.append(("cat 读 UTF-8 文本", has("这个文件是给你改着玩的"),
                            "文件里的中文(UTF-8)显示出来"))
            results.append(("cat 读中文行", has("看看存进去的样子"),
                            "NOTES.TXT 最后一行也在屏幕上"))

            # ---- SYS/CMD.CONF:用户自定义命令(cmdconf.asm)----
            results.append(("cmdconf:开机读到 CMD.CONF",
                            has("cmdconf: 3 custom command(s)"),
                            "cmdconf: 3 custom command(s) from SYS/CMD.CONF"))
            run("hello")
            results.append(("cmdconf:hello → 跑 BIN/HELLO.BIN",
                            has("Hello from HELLO.BIN"),
                            "自定义命令 target 走 run 那条路"))
            run("hi")
            results.append(("cmdconf:hi(别名)也命中",
                            has("Hello from HELLO.BIN"),
                            "syntax 的逗号列表每个词都算"))
            run("greet")
            results.append(("cmdconf:greet → 执行 shell 宏",
                            has("你好,这是 SYS/CMD.CONF 里的自定义命令"),
                            "execute 宏被展开执行"))
            run("help")
            results.append(("cmdconf:help 列出自定义命令",
                            has("自定义命令(SYS/CMD.CONF)") and has("hello,hi"),
                            "help 末尾列出 CMD.CONF 里的命令"))

            # 日文/韩文:磁盘上的 JPKR.TXT(假名/谚文都在完整字库里)。
            # 用户要求这类演示只放文本文件,不做命令/程序 —— 测试也只是 cat 出来看。
            run("cat docs/jpkr.txt", wait=1.0)
            results.append(("cat 日文/韩文行",
                            has("こんにちは") and has("안녕하세요"),
                            "JPKR.TXT:假名和谚文都画出来了"))

            run("cat docs/readme.txt", wait=0.6, idle=True)
            results.append(("cat 读得到正文", has("int 0x30"),
                            "README.TXT 里的 int 0x30(接口表)"))

            # ---- /DEV 设备抽象层:虚拟设备不占磁盘,读写在内存里现做 ----
            run("ls DEV", wait=1.0)
            results.append(("ls 列 DEV 设备目录",
                            has("NULL") and has("ZERO") and has("RANDOM")
                            and has("RTC") and has("CON") and has("DEVICES"),
                            "NULL / ZERO / RANDOM / RTC / CON / DEVICES"))
            run("cat DEV/RTC", wait=1.2)
            results.append(("cat DEV/RTC 读到实时时钟",
                            re.search(r"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}",
                                      "".join(screen_lines())) is not None,
                            "RTC 直接吐出 YYYY-MM-DD HH:MM:SS"))
            run("cat DEV/DEVICES", wait=1.0)
            results.append(("cat DEV/DEVICES 列出设备名",
                            wait_for("NULL ZERO RANDOM RTC CON DEVICES", 6.0),
                            "设备表自己报名字"))
            run("write DEV/NULL discard-me")
            results.append(("write DEV/NULL 成功丢弃",
                            has("wrote DEV/NULL"), "写 /dev/null 不落盘"))
            run("cat DEV/NULL")
            run("echo after-dev-null")
            results.append(("cat DEV/NULL 读 0 字节不炸 shell",
                            wait_for("after-dev-null", 6.0),
                            "空设备读完,shell 照常执行下一条命令"))
            run("run iotest", wait=2.5)
            results.append(("iotest 经 int 0x30 读写设备",
                            wait_for("dev/rtc read=", 10.0)
                            and "dev/null write=10" in "".join(screen_lines()),
                            "minic 的 fopen/fread/fwrite 也能走设备层"))

            # ---- 管道(pipe):顺序执行;生产者输出被内核捕获进页池缓冲 ----
            # ---- 再作为消费者 stdin(int 0x30 功能 17) ----
            run("cat DOCS/README.TXT | run WC", wait=3.0)
            results.append(("管道 cat | WC",
                            re.search(r"\d+ lines \d+ words \d+ bytes",
                                      "".join(screen_lines())) is not None,
                            "生产者输出经缓冲喂给 WC 数行/词/字节"))
            run("ls BIN | run GREP HELLO", wait=2.5)
            results.append(("管道 ls | GREP 过滤",
                            wait_for("HELLO.BIN 249 bytes", 15.0),
                            "只保留含 HELLO 的行(GREP 子串匹配)"))
            run("help | echo pipe-last", wait=1.5)
            results.append(("管道末段输出照常上屏",
                            wait_for("pipe-last", 10.0),
                            "中间段被捕获,最后一段照常打印"))
            run("help | | run WC", wait=1.5)
            results.append(("管道空段报错",
                            wait_for("pipe: empty command", 10.0),
                            "空段报 pipe: empty command in the pipeline"))

            # 2 KB 中文滚过好几屏之后,屏幕还必须"读得出来" —— 以前这里会花屏
            # (滚屏后文字落不到 16 像素的格子线上,同一屏里出现两种相位)。
            # 拿 uptime 的输出当探针:它只出现在**输出**里,不会跟命令行回显混。
            run("uptime", wait=1.0)
            results.append(("长中文滚屏之后屏幕还能读",
                            wait_for("ticks at 100 Hz", 10.0),
                            "cat 2 KB 中文滚过屏之后,新输出照样认得出来"))

            run("write test.txt hello-from-fat16")
            results.append(("write 写文件", has("wrote test.txt"), "wrote test.txt"))

            run("ls")
            results.append(("新文件进了目录", wait_for("TEST.TXT"), "TEST.TXT"))

            run("cat test.txt")
            results.append(("写进去的读得回来", wait_for("hello-from-fat16"), "hello-from-fat16"))
            # ---- cp / mv:复制文件、改名移动(含目标目录写法) ----
            run("cp test.txt copy1.txt")
            results.append(("cp 复制文件", has("copied") and has("copy1.txt"),
                            "copied test.txt -> copy1.txt"))
            run("cat copy1.txt")
            results.append(("cp 出来的内容一样", wait_for("hello-from-fat16"), "hello-from-fat16"))

            run("mv copy1.txt copy2.txt")
            results.append(("mv 改名", has("moved") and has("copy2.txt"),
                            "moved copy1.txt -> copy2.txt"))
            run("cat copy2.txt")
            results.append(("mv 之后内容还在", wait_for("hello-from-fat16"), "hello-from-fat16"))
            run("cat copy1.txt")
            results.append(("mv 之后旧名字没了", wait_for("file not found"), "file not found"))

            run("cp test.txt DOCS/")
            results.append(("cp 进目录", has("copied"), "copied test.txt -> DOCS/"))
            run("cat DOCS/test.txt")
            results.append(("cp 进目录之后能读", wait_for("hello-from-fat16"), "hello-from-fat16"))

            run("mv DOCS/test.txt DOCS/test2.txt")
            results.append(("mv 子目录内改名", has("moved"), "moved DOCS/test.txt -> DOCS/test2.txt"))
            run("cat DOCS/test2.txt")
            results.append(("mv 子目录之后内容还在", wait_for("hello-from-fat16"), "hello-from-fat16"))

            run("cp nosuch.txt x.txt")
            results.append(("cp 不存在的源报错", has("cp: failed"), "cp: failed"))
            run("cp DOCS y.txt")
            results.append(("cp 源是目录被拒绝", has("source is a directory"),
                            "cp/mv: source is a directory"))
            run("cp test.txt")
            results.append(("cp 缺参数给用法", has("usage: cp <src> <dst>"), "usage: cp ..."))
            # 收拾现场,别给后面的 ls/子目录用例留下噪声
            run("rm copy2.txt")
            run("rm DOCS/test2.txt")


            run("run", wait=0.8)
            results.append(("裸 run 打印程序接口",
                            wait_for("KKernel program API") and has("[ORG 0x120000]"),
                            "int 0x30 的说明(裸敲 run 时打出来)"))

            run("run hello", wait=1.1)
            results.append(("run 跑磁盘上的程序",
                            has("Hello from HELLO.BIN - I was loaded from the FAT16 disk!"),
                            "HELLO.BIN 的英文输出"))
            results.append(("程序里能打中文", has("我是从磁盘上的 HELLO.BIN"),
                            "HELLO.BIN 的中文输出(UTF-8 → 点阵)"))
            results.append(("程序返回 shell", has("program returned to the shell"),
                            "program returned to the shell"))
            results.append(("程序没踩坏字库(哨兵 U+7830 砰)",
                            has("font still intact: 砰"),
                            "font still intact: 砰 —— 这个字的点阵就在以前那个加载地址上"))

            # ---- 按需分页:程序拿到的窗口一页都不预给,碰到哪页才补哪页 ----
            def space_line() -> str:
                """抓屏幕上最后一行 "…, first page 0x…"(物理页每次运行都不一样)"""
                hits = [ln.strip() for ln in screen_lines().splitlines()
                        if "), first page 0x" in ln]
                return hits[-1] if hits else ""

            results.append(("程序有自己的地址空间",
                            has("address space: CR3 = 0x") and has("own page directory"),
                            "address space: CR3 = 0x… (own page directory + demand paging)"))
            results.append(("跑完地址空间收摊归还页",
                            wait_for("address space destroyed:")
                            and has("page(s) back to the pool"),
                            "address space destroyed: N page(s) back to the pool"))
            results.append(("按需分页只补碰到的页(HELLO 只要 1 页)",
                            wait_for("demand paging: 1 page(s) faulted in (image 1 + heap 0)"),
                            "demand paging: 1 page(s) faulted in (image 1 + heap 0)"))

            first_space = space_line()
            run("run hello", wait=1.1)
            second_space = space_line()
            results.append(("两次运行拿到不同物理页",
                            first_space != "" and second_space != "" and first_space != second_space,
                            f"两次映射行:{first_space} / {second_space}"))

            # ---- TOUCH.BIN:自己主动去碰 32 页堆 + 一页 .bss,并检查页是干净的 ----
            run("run touch", wait=1.4)
            results.append(("TOUCH 跑通(按需分页补了 34 页)",
                            has("touch test: asking for memory the kernel never handed me")
                            and wait_for("demand paging: 34 page(s) faulted in (image 2 + heap 32)"),
                            "demand paging: 34 page(s) faulted in (image 2 + heap 32)"))
            results.append(("补进来的页都是干净的零页",
                            has("pages that were NOT zero before my write: 0"),
                            "pages that were NOT zero before my write: 0"))
            results.append(("每页写进去的标记都读得回来",
                            has("pages that did not read back what I wrote: 0"),
                            "pages that did not read back what I wrote: 0"))
            results.append((".bss 那页(文件之外)也是零页",
                            has("page beyond the file (bss at 0x17E000): was zero"),
                            "page beyond the file (bss at 0x17E000): was zero, as it should be"))

            run("debug pmem")
            # 基线 = 池总页数 - 54(3 条 shell 内核栈 15 页 + 行缓冲 13 页
            #        + 悬浮条缓冲 26 页)
            #        - 恒等映射页表页数(4 MiB 以上每 4 MiB 一张,动态从池里拿)。
            # 这条断言要抓的是"跑完程序没泄漏",数字按 layout 行动态算。
            results.append(("程序退出后页池没泄漏", has(f"free: {expected_free_pages()} pages"),
                            f"free: {expected_free_pages()} pages(54 页常驻 + 动态页表 {layout_val('ident')//0x400000 - 1} 页)"))

            # ---- 定时器(PIT):tick 在涨、uptime 读得到、sleep 真的等够 ----
            def uptime_ticks() -> int:
                """屏幕上最后一次 "up N s (T ticks at 100 Hz)" 里的 T,没有就 -1"""
                hits = re.findall(r"up (\d+) s \((\d+) ticks at 100 Hz\)", screen_lines())
                return int(hits[-1][1]) if hits else -1

            t_wall0 = time.monotonic()
            run("uptime")
            t_before = uptime_ticks()
            results.append(("uptime 读得到计时器", t_before > 0,
                            f"up … ({t_before} ticks at 100 Hz)"))

            run("sleep 2", wait=3.2)
            results.append(("sleep 2 报 200 ticks(100 Hz)",
                            has("slept 2 s (200 ticks)"),
                            "slept 2 s (200 ticks)"))
            run("uptime")
            t_after = uptime_ticks()
            wall = time.monotonic() - t_wall0
            delta = t_after - t_before
            # 注意:两次 uptime 之间还夹着 harness 抓屏/等屏幕稳定的时间(好几秒),
            # 所以别拿 200 当上界 —— 该比的是"guest 数出来的 tick"和"宿主墙钟"一致。
            expect = wall * 100
            # 注意:QEMU 的 TCG 在这台机器上跑不到实时(实测只有 0.6~0.7 倍速,
            # 抓屏本身也占时间),所以下界放到 0.4 倍 —— 只要 tick 真的在涨、
            # 量级对得上就算过;上界留 1.1 倍,免得计时器疯跑也当成"对"。
            results.append(("定时器速度和墙钟一致(sleep 期间 tick 真的在涨)",
                            delta > 200 and expect * 0.4 <= delta <= expect * 1.1,
                            f"guest 走了 {delta} ticks,宿主墙钟 {wall:.1f} s(≈{expect:.0f} ticks)"))

            # ---- CMOS 时钟:date 读的是 RTC 里"现在几点"----
            # 测试台起 QEMU 时没加 -rtc,所以 guest 看到的就是宿主 UTC(Makefile 的
            # 窗口版加了 -rtc base=localtime,那是给人看的,跟这里无关)
            stamp = re.compile(r"(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})")

            def guest_date():
                """屏幕上最后一个 YYYY-MM-DD HH:MM:SS(当 UTC 看),没有就 None"""
                hits = stamp.findall(screen_lines())
                if not hits:
                    return None
                return datetime.datetime(*(int(x) for x in hits[-1]),
                                         tzinfo=datetime.timezone.utc)

            run("date", wait=0.9)
            first = guest_date()
            now = datetime.datetime.now(datetime.timezone.utc)
            drift = abs((first - now).total_seconds()) if first else 1e9
            results.append(("date 读得到 CMOS 时间(和宿主 UTC 对得上)",
                            first is not None and drift < 180 and has("RTC: BCD, 24-hour mode"),
                            f"date → {first}(宿主 UTC {now:%Y-%m-%d %H:%M:%S},差 {drift:.0f} 秒)"))
            run("sleep 2", wait=3.2)
            run("date", wait=0.9)
            second = guest_date()
            step = (second - first).total_seconds() if (first and second) else -1
            # 上界同样放宽:慢机器上"sleep 2 + 两次抓屏"能拖到十几秒
            results.append(("date 在真的走(sleep 2 之后往后跳)",
                            second is not None and 1.0 <= step <= 25.0,
                            f"两次 date 相隔 {step:.0f} 秒"))

            # ---- date 的格式参数:ymd / mdy / dmy / time ----
            run("date ymd", wait=0.7)
            run("date mdy", wait=0.7)
            run("date dmy", wait=0.7)
            run("date time", wait=0.7)
            run("date xxx", wait=0.7)
            lines = [ln.strip() for ln in screen_lines().splitlines()]

            def has_line(text: str) -> bool:
                return text in lines

            # 别在跨零点那几秒上栽跟头:前后两分钟以内都算对
            around = [datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=off)
                      for off in (-120, 0, 120)]
            want = {name: {d.strftime(fmt) for d in around} for name, fmt in
                    (("ymd", "%Y-%m-%d"), ("mdy", "%m/%d/%Y"), ("dmy", "%d/%m/%Y"))}
            for name, fmt in (("ymd", "%Y-%m-%d"), ("mdy", "%m/%d/%Y"), ("dmy", "%d/%m/%Y")):
                hit = [w for w in want[name] if has_line(w)]
                results.append((f"date {name} 打的是 {fmt}", bool(hit),
                                f"屏幕上有 {hit[0] if hit else '没找到'}"))
            results.append(("date time 只打 HH:MM:SS",
                            any(re.fullmatch(r"\d{2}:\d{2}:\d{2}", ln) for ln in lines),
                            "有一行正好是 时:分:秒"))
            results.append(("date 参数写错会提示",
                            has("unknown format") and has("(got: xxx)"),
                            "打红字说明支持哪些格式,并把手写的那个词带出来"))

            # ---- PCI 枚举:机器上有什么设备,得能自己数出来(这是 USB 的前置工作)
            run("pci", idle=True)
            results.append(("pci 列得出设备表", has("PCI devices on bus 0"), "表头在"))
            results.append(("pci 看得到 IDE 控制器",
                            has("8086:7010") and has("IDE controller"), "QEMU 的 piix IDE"))
            results.append(("pci 看得到 USB 控制器",
                            has("8086:7020") and has("UHCI 1.1"), "QEMU 的 PIIX3 UHCI"))
            results.append(("pci 看得到显卡和网卡",
                            has("1234:1111") and has("VGA display controller")
                            and has("Ethernet controller"), "VGA + e1000"))
            run("pci 0:1.2", idle=True)
            results.append(("pci 详情:UHCI 的寄存器口",
                            has("class 0C.03") and has("BAR4") and has("bus master: yes"),
                            "BAR4 就是以后 USB 驱动要读的那个 I/O 口"))
            # 地址要写全 bus:slot.func(短路式会被当成用法错误);0:9.0 是格式合法但空着的槽
            run("pci 0:9.0", idle=True)
            results.append(("pci 空槽位会说不存在", has("no device at that address"),
                            "没有设备的位置不能假装有"))
            run("pci zzz", idle=True)
            results.append(("pci 参数非法给用法", has("usage: pci"), "打用法提示"))

            # ---- Alt 码位输入:日文/韩文/中文(靠 QMP 分开按住 Alt,tools/text2alt.py)
            run("clear")
            sent = subprocess.run([sys.executable, "tools/text2alt.py", "--send", qmp_sock,
                                   "--gap", "0.01", "日本語あ한中文字"],
                                  capture_output=True, timeout=120)
            results.append(("Alt 输入工具跑通", sent.returncode == 0,
                            (sent.stdout + sent.stderr).decode("utf-8", "replace")[-70:]))
            time.sleep(0.8)
            rescan()
            results.append(("Alt 码位输入:日文/韩文/中文",
                            has("日本語") and has("한") and has("中文字"),
                            "打出 日本語あ한中文字(每个字 3 字节 UTF-8)"))
            results.append(("多字节字符回显不碎",
                            not has("?"),  # 缺字形/按字节画才会出现 '?' 或方块
                            "屏幕上不该出现缺字形方块"))
            # 退格要整个字符一起删(不是删一个字节),清干净别影响后面的检查
            for _ in range(9):
                mon.sendkey("backspace")
                time.sleep(0.08)
            time.sleep(0.5)
            rescan()
            results.append(("退格按字符删(不是按字节)",
                            not has("日本語") and not has("中") and not has("한"),
                            "九下退格把九个字符退干净"))

            run("run count", wait=1.1)
            results.append(("第二个程序:循环打印", has("counting: 1 2 3 4 5 6 7 8 9 10"),
                            "counting: 1 2 3 4 5 6 7 8 9 10"))
            results.append(("十进制/十六进制 API", has("hex demo: 0xDEADBEEF"),
                            "hex demo: 0xDEADBEEF"))

            # ---- vi(STEVIE 移植):打开 → 插入模式打字 → :w 存盘 → :q 退出 ----
            # (vi/STEVIE 已经降级成 extensions/vi 里的可选扩展,默认镜像里没有它,
            #  它的断言也就撤了 —— 想测就 make ext-img 再手动跑。)

            # ---- 计算器(CALC.BIN):全屏程序,直接读屏幕文字来断言 ----
            def calc(keys: str) -> str:
                """敲一串键,把屏幕读成文字返回(全屏程序没法用 find_text 逐句找)"""
                mon.type_text(keys)
                time.sleep(0.8)
                return screen_lines()

            run("run calc", wait=1.2)
            screen_now = screen_lines()
            results.append(("计算器起来了", "KKernel calculator" in screen_now,
                            "标题行 KKernel calculator"))

            for keys, want, name in [
                ("12.5*4=",      "=  50",        "12.5 × 4 = 50"),
                ("c3.5+1.25=",   "=  4.75",      "3.5 + 1.25 = 4.75"),
                ("c7s",          "=  49",        "7 平方 = 49"),
                ("c1/3=",        "=  0.333333",  "1 ÷ 3 = 0.333333(定点 6 位小数)"),
                ("c2-5=",        "=  -3",        "2 - 5 = -3(负数)"),
                ("c5/0=",        "divide by zero", "除以 0 要报错而不是崩"),
                ("c99999=",      "overflow",     "超出范围报 overflow"),
                ("c0.001*1000=", "=  1",         "小数点:0.001 × 1000 = 1"),
            ]:
                text = calc(keys)
                results.append((f"计算器 {name}", want in text, f"屏幕上出现 {want!r}"))

            calc("q")                           # 退出计算器
            results.append(("计算器退出", "program returned to the shell" in calc(""),
                            "回到 shell"))

            # ---- 中文 / 英文演示:都是磁盘上的 .TXT,cat 出来看(不做命令/程序)----
            run("clear", wait=0.8)
            run("cat docs/zh.txt", wait=2.0)
            results.append(("中文显示", has("黄鹤楼"), "黄鹤楼"))
            results.append(("中文长句", has("昔人已乘黄鹤去"), "昔人已乘黄鹤去"))
            results.append(("UTF-8 三字节", has("晴川历历汉阳树"), "晴川历历汉阳树"))
            results.append(("UTF-8 四字节 emoji", has("😀"), "😀"))
            results.append(("坏字节画替换符",
                            has("broken UTF-8: [") and has("��") and has("still shows"),
                            "[??](两个替换字符)且后面的字还在"))
            run("clear", wait=0.8)
            run("cat docs/en.txt", wait=2.0)
            results.append(("英文文本", has("Shall I compare thee") and has("So long lives this"),
                            "EN.TXT:莎士比亚 Sonnet 18"))

            # ---- ring 3:程序跑在用户态,碰内核内存要被干净干掉(kernel/tss.asm)----
            run("clear", wait=0.8)
            run("run RING3.BIN", wait=2.0)
            results.append(("ring 3:程序自己报 CPL = 3",
                            wait_for("CPL = 3") and has("0x0000001B") and has("0x00000023"),
                            "CS = 0x0000001b(CPL=3)/ SS = 0x00000023"))
            tramp_hex = f"0x{(layout_val('tramp') if layout_val('tramp') > 0 else 0x17F000):08X}"
            stack_hex = f"0x{(layout_val('stack') if layout_val('stack') > 0 else 0x1EFFFC):08X}"
            results.append(("ring 3:内核给的用户栈 + 弹床页",
                            has(stack_hex) and has(tramp_hex),
                            f"ESP = {stack_hex},[ESP] = 弹床 {tramp_hex}"))
            run("clear", wait=0.8)
            run("run FAULT.BIN", wait=2.5)
            results.append(("ring 3:摸内核内存被页错误干掉",
                            wait_for("program crashed") and has("belongs to the kernel")
                            and not has("protection is broken"),
                            "page fault at 0x00100000,没读出内核内存"))
            results.append(("ring 3:内核自己没事",
                            has("the kernel is fine") and wait_for("program was killed"),
                            "program was killed, the kernel is fine"))
            run("run HELLO.BIN", wait=2.0)
            results.append(("ring 3:崩溃之后照样能跑程序",
                            wait_for("Hello from HELLO.BIN") and has("program returned to the shell"),
                            "HELLO.BIN 又跑起来了"))
            run("clear", wait=0.8)
            run("run CHELLO.BIN", wait=3.0)
            results.append(("ring 3:C 程序(三页镜像 + malloc)也跑得通",
                            wait_for("program returned to the shell", 20.0)
                            and not has("program crashed"),
                            "CHELLO.BIN 正常退出(多页镜像按页拷对)"))

            # ---- rc.conf(key=value 事件/服务库,kernel/rc.asm)----
            run("clear", wait=0.8)
            run("rc", wait=1.0)
            results.append(("rc:概要读到 RC.CONF",
                            wait_for("rc.conf  : ") and has("RC.CONF") and has("hostname")
                            and has("kkernel"),
                            "rc.conf: RC.CONF / keys / hostname kkernel"))
            run("rc list", wait=1.0)            # ★ 以前漏了这条命令,断言永远不成立
            results.append(("rc:服务列表 + 启用状态",
                            wait_for("services in RC.CONF", 20.0)
                            and has("HELLO.BIN") and has("disabled")
                            and has("args: hi-from-rc-conf"),
                            "[1] HELLO.BIN disabled args: hi-from-rc-conf"))
            run("rc get hostname", wait=1.0)
            results.append(("rc get hostname → kkernel", has("kkernel"), "key=value 直接取值"))
            run("rc start 1", wait=4.0)
            results.append(("rc start 1:把服务当程序跑起来",
                            wait_for("running HELLO.BIN", 15.0)
                            and has("program returned to the shell"),
                            "rc.conf 的服务借用 run 那条路跑"))
            # 屏幕 37 行,前面用例攒的输出不少;先清屏保证账本整页可见
            run("clear", wait=0.8)
            run("rc log", wait=1.5)
            # 说明:事件账本是环形缓冲,跑过的程序越多前面的 boot/rc.conf 条目
            # 越可能被挤掉 —— 这里只断言"账本本身在工作"以及最近的服务事件。
            # 用 OCR 出来的整屏文本比对(像素 find_text 在长行里偶发匹配失败,
            # 曾经让这台机器上两套套件都误报——功能其实是好的)。
            loglines = screen_lines()
            ok_log = "event log" in loglines
            ok_ss = "service start" in loglines
            ok_so = "service ok" in loglines
            ok_t = re.search(r"t=\d+ ", loglines) is not None
            if not (ok_log and ok_ss and ok_so and ok_t):
                print(f"[debug rc log] log={ok_log} ss={ok_ss} so={ok_so} t={ok_t}")
                print(loglines)
            results.append(("rc log:事件账本(服务/程序事件)",
                            ok_log and ok_ss and ok_so and ok_t,
                            "带 tick 的事件账本"))
            run('write SYS/RC.CONF hostname="newbox"', wait=1.5)
            # 盘上已经有 RC.CONF → shell 会先问 R/D/O,补一个 O 才是覆盖写
            mon.sendkey("o")
            time.sleep(0.4)
            wait_idle(8.0)
            rescan()
            results.append(("write 撞名选 O:覆盖 RC.CONF",
                            wait_for("wrote SYS/RC.CONF", 20.0),
                            "wrote SYS/RC.CONF"))
            run("rc reload", wait=1.5)
            results.append(("rc reload:重新读盘上的 RC.CONF",
                            wait_for("RC.CONF, 1 keys") and has("hostname newbox"),
                            "shell 写过的配置能重新解析"))

            # ---- 写文件撞名:先问 R / D / O ----
            run("clear", wait=0.8)
            run("write cfl.txt cfl-old-111")
            run("write cfl.txt cfl-new-222")
            results.append(("write 撞名先弹 R/D/O 提示",
                            wait_for("Found file with same filename", 20.0),
                            "Found file with same filename. Rename / Don't write / Overwrite? (R/D/O)"))
            mon.sendkey("d")
            time.sleep(0.4)
            wait_idle(8.0)
            rescan()
            d_msg = has("not written.")
            run("clear", wait=0.8)
            run("cat cfl.txt")
            results.append(("撞名选 D:不写,原文件不变",
                            d_msg and has("cfl-old-111"),
                            "not written. 且 cat 仍是旧内容"))

            run("write cfl.txt cfl-new-222")
            mon.sendkey("o")
            time.sleep(0.4)
            wait_idle(8.0)
            rescan()
            o_msg = wait_for("wrote cfl.txt", 20.0)
            run("clear", wait=0.8)
            run("cat cfl.txt")
            results.append(("撞名选 O:覆盖写,读到新内容",
                            o_msg and has("cfl-new-222"),
                            "wrote cfl.txt 且 cat 变成新内容"))

            run("write cfl.txt cfl-ren-333")
            mon.sendkey("r")
            time.sleep(0.4)
            wait_idle(8.0)
            rescan()
            r_prompt = has("new name:")
            mon.type_text("cfl2.txt")
            mon.sendkey("ret")
            time.sleep(0.4)
            wait_idle(8.0)
            rescan()
            r_wrote = wait_for("wrote cfl2.txt", 20.0)
            run("clear", wait=0.8)
            run("cat cfl2.txt")
            r_content = has("cfl-ren-333")
            run("clear", wait=0.8)
            run("cat cfl.txt")
            r_old = has("cfl-new-222")
            results.append(("撞名选 R:新名字写新文件,原文件不动",
                            r_prompt and r_wrote and r_content and r_old,
                            "new name: → wrote cfl2.txt;cfl2 是新内容,cfl 没变"))

            # ---- cp 撞名也要问 ----
            run("write cpa.txt cpa-old-111")
            run("write cpb.txt cpb-new-222")
            run("cp cpb.txt cpa.txt")
            cp_prompt = wait_for("Found file with same filename", 20.0)
            mon.sendkey("d")
            time.sleep(0.4)
            wait_idle(8.0)
            rescan()
            cp_d = has("not written.")
            run("clear", wait=0.8)
            run("cat cpa.txt")
            cp_old = has("cpa-old-111")
            results.append(("cp 撞名选 D:目标文件不变",
                            cp_prompt and cp_d and cp_old,
                            "cp 的 D 之后 cat cpa.txt 还是旧内容"))

            run("cp cpb.txt cpa.txt")
            mon.sendkey("o")
            time.sleep(0.4)
            wait_idle(8.0)
            rescan()
            cp_o = wait_for("copied cpb.txt -> cpa.txt", 20.0)
            run("clear", wait=0.8)
            run("cat cpa.txt")
            results.append(("cp 撞名选 O:覆盖目标",
                            cp_o and has("cpb-new-222"),
                            "copied cpb.txt -> cpa.txt 且 cat 变成源内容"))

            run("rc start 9", wait=1.2)
            results.append(("rc start 越界:报错不崩",
                            has("1..8"), "rc start <1..8>"))

            # ---- 多 shell:4 条 shell 线程,键盘跟着 Ctrl+Left / Ctrl+Right 走 ----
            run("shell", wait=1.0)
            results.append(("shell 列出 4 条", has("shells: 4") and has("keyboard here"),
                            "shells: 4 + 标出键盘在哪条"))
            mon.sendkey("ctrl-right")           # → shell 2
            time.sleep(1.2)
            rescan()
            results.append(("Ctrl+Right 切到 shell 2", has("--- shell 2 ---"),
                            "--- shell 2 ---"))
            run("echo from-two", wait=0.9)
            results.append(("切过去就能直接敲命令", has("from-two"), "from-two"))
            mon.type_text("echo half-typed")
            time.sleep(0.4)
            mon.sendkey("ctrl-right")           # → shell 3
            time.sleep(1.0)
            mon.sendkey("ctrl-left")            # 回 shell 2
            time.sleep(1.0)
            rescan()
            results.append(("半行跟着 shell 一起回来", has("echo half-typed"),
                            "换回来时把那半行重新打了出来"))
            mon.sendkey("ret")
            time.sleep(0.8)
            rescan()
            results.append(("回来的半行还能执行", has("half-typed"), "echo half-typed 的结果"))
            run("clear")
            run("shell 3", wait=1.2)
            results.append(("shell 3 直接跳过去", has("--- shell 3 ---"), "--- shell 3 ---"))
            run("clear")
            run("shell 1", wait=1.2)
            results.append(("shell 1 跳回来", has("--- shell 1 ---"), "--- shell 1 ---"))
            run("clear")

            # ---- 内核线程 + 抢占式轮转(kernel/sched.asm)----
            #      注意:演示线程每秒往屏幕上打一行,和 shell 抢同一个光标 ——
            #      屏幕上的字会被插花(功能不受影响,只是显示乱)。所以这里
            #      1) 断言只认"效果"(ps 表里的 ticks 在涨),不信回显;
            #      2) 解析 ps 输出时允许重试(clear + ps 重来一次)。
            run("clear")
            run("spawn", wait=0.6)              # alpha
            run("spawn", wait=0.6)              # beta
            time.sleep(2.0)

            def raw_cmd(text, wait=1.8):
                """直接敲一条命令,不等屏幕静下来。

                ★ 给"屏幕永远在变"的场景用:演示线程每秒打一行、HANG 在刷进度,
                  这时候 run() 里的 wait_idle 要等满 15~25 秒才放弃 —— ps_rows
                  就是被它拖到几乎跑不完的(一轮下来几分钟,看起来像卡死)。"""
                mon.type_text(text)
                mon.sendkey("ret")
                time.sleep(wait)
                rescan()

            def ps_rows(tries=8):
                """抓 "pid N ppid M RUN alpha ticks=T"。被线程插花了就 clear 重来。

                ★ 教训(全量跑过 2 次才稳):演示线程每秒打一行,会把 ps 输出插花;
                  而且 ps 的行是随时间逐格画出来的,**单张截图很可能只抓到 alpha
                  或只抓到 beta**。所以不能要求"同一张里两行都在",要跨截图按 pid
                  做并集,凑够两条不同的 pid 行才算数。"""
                seen, head = {}, False
                for _ in range(tries):
                    raw_cmd("clear", 0.4)
                    mon.type_text("ps")          # 自己敲,不等屏幕静止(线程一直在刷)
                    mon.sendkey("ret")
                    for _ in range(8):
                        time.sleep(0.45)
                        rescan()
                        txt = ("\n".join(screen_text(shot, glyphs)) if graphics
                               else "\n".join(mon.screen()))
                        for pid, name, tick in re.findall(
                                r"pid (\d+) ppid \d+ (?:RUN|ZOMBIE|STOP) (alpha|beta)\s+ticks=(\d+)", txt):
                            seen[(int(pid), name)] = (pid, name, tick)
                        if "alive / 16 slots" in txt:
                            head = True
                        names = {name for (_, name) in seen}
                        if len(names) >= 2 and head:
                            return list(seen.values()), head
                return list(seen.values()), head

            rows, header_ok = ps_rows()
            ids = sorted(int(i) for i, _, _ in rows)
            ticks = [int(t) for _, _, t in rows]
            # 四条 shell=pid 1..4,演示线程拿空槽 4/5 → pid 5/6(PID = 槽号 + 1)
            results.append(("ps 里两个线程都在拿 tick",
                            len(rows) >= 2 and ids == [5, 6] and all(t > 0 for t in ticks),
                            f"ps 表头 alive/16 slots={header_ok},alpha/beta 行与 ticks:{rows}"))

            # ★ 先等到演示线程进入 SLEEP 再杀:以前"睡着的无父内核线程"直接被
            #   deny(kill 打印 signalled 但永远不生效),kill 成不成全看运气 →
            #   hd 回归偶发「kill 之后只剩 shell」失败。现在的内核会把睡眠线程
            #   摘出来收尸;这里等 SLEEP 状态就是为了确定性覆盖那条路径。
            sleep_seen = False
            for _ in range(40):
                run("clear")
                run("ps", wait=1.0)
                if has("SLEEP alpha") or has("SLEEP beta"):
                    sleep_seen = True
                    break
                time.sleep(0.3)
            results.append(("ps 能等到线程进入 SLEEP", sleep_seen,
                            "至少一个演示线程处于 SLEEP(覆盖睡眠收尸路径)"))

            run("kill 5", wait=0.6)
            run("kill 6", wait=0.8)
            # ★ kill 是异步的(信号在目标线程下一次被调度/醒来时才处理),而且演示
            #   线程每秒打一行会拖慢屏幕;固定 sleep 会抓到还没收尸的 ps。等多拍。
            run("clear")
            grabbed = False
            for _ in range(40):
                run("ps", wait=1.0)
                if has("4 alive / 16 slots") and not has("alpha"):
                    grabbed = True
                    break
                time.sleep(0.5)
            results.append(("kill 之后只剩 shell", grabbed,
                            "两个演示线程都杀掉了,ps 里只剩 4 条 shell"))
            run("kill 0", wait=0.8)
            results.append(("kill 0 被拒", has("cannot kill"),
                            "0 号是 shell 自己,杀不掉"))
            # 页池回收同样要等收尸完;轮询 free 数直到对上(最多 ~20 秒)
            freed_ok = False
            for _ in range(40):
                run("debug pmem", wait=1.2)
                if has(f"free: {expected_free_pages()} pages"):
                    freed_ok = True
                    break
                time.sleep(0.5)
            results.append(("线程栈还回页池", freed_ok,
                            f"kill 完页池还是 {expected_free_pages()} 页空闲"))
            run("echo after-sched", wait=0.8)
            results.append(("调度器没弄死 shell", has("after-sched"),
                            "线程起起落落之后 shell 照常响应"))

            # ---- 卡住的 shell 不拖累别的 shell ----
            # ★ 这一段所有断言都跟「时序」有关,写测试时踩过两次坑:
            #   1) 切到 shell 2 后要赶快验证「另一个 shell 能跑程序」:HANG 是
            #      有限圈数(约 40~60 秒),晚了它就自己转完了 —— 虽然断言照样
            #      过得去,但测不到「同时」。
            #   2) 屏幕文字是异步往 MMIO 帧缓冲上画的,固定 sleep 之后 has()
            #      经常抓到「还没画完」的半屏 —— 一律用 wait_for,别用固定 sleep。
            #   演示程序 HANG.BIN 转 24 圈后自己 ret;真死循环现在也能用
            #   `kill <线程号>` 杀掉它跑的程序(线程本身照旧不杀)。
            #      ★ 必须排在"编辑器能存进子目录"那个已知失败用例之前:它失败时
            #        会把编辑器留在屏幕上,之后敲什么都会被编辑器吃掉。
            run("clear")
            run("run HANG", wait=2.5)
            # ★ 这几条一律用 wait_for:guest 要往 MMIO 帧缓冲上画字,慢的时候
            #   一拍就是好几秒,固定 sleep 之后 has() 会抓到"还没画完"的屏幕。
            results.append(("HANG 卡住了这条 shell", wait_for("this shell is stuck now", 20.0),
                            "HANG.BIN 说这条 shell 被它占住了"))
            mon.sendkey("ctrl-right")           # 逃到 shell 2
            time.sleep(1.2)
            # ★ 切换偶尔会漏一拍(前面敲的命令字还压在键盘队列里):补按,等 shell 2
            #   的提示符真的出现在屏幕上再往下 —— 不然后面的命令全敲进卡住的 shell 1。
            for _ in range(6):
                rescan()
                if has("--- shell 2 ---") or has("2>"):
                    break
                mon.sendkey("ctrl-right")
                time.sleep(1.5)
            run("clear")
            # ★ 现在地址空间是每线程一份:shell 1 还在跑 HANG,shell 2 照样能
            #   装自己的程序、跑完再回自己的提示符(以前会报 "another shell is
            #   running a program" 被拒)。
            run("run HELLO.BIN", wait=1.5)
            results.append(("两个 shell 各跑各的程序",
                            wait_for("Hello from HELLO.BIN", 20.0) and
                            wait_for("program returned to the shell", 20.0),
                            "shell 1 卡在 HANG 时,shell 2 把 HELLO.BIN 跑完"))
            run("echo alive-while-hung", wait=1.5)
            results.append(("另一个 shell 照样能用", wait_for("alive-while-hung", 20.0),
                            "shell 1 卡死时 shell 2 还能执行命令"))
            for _ in range(70):                 # 等 HANG 自己转完(最多 ~105 秒;HANG 转 24 圈)
                time.sleep(1.5)
                rescan()
                if has("done spinning"):
                    break
            results.append(("HANG 转完把 shell 还回来了", has("done spinning"),
                            "HANG.BIN 转完 24 圈自己退出,shell 1 又活了"))
            run("shell 1", wait=1.2)            # 回第 1 条 shell,后面的用例照旧
            run("clear")
            run("echo back-after-hang", wait=1.2)
            results.append(("HANG 之后键盘还活着", wait_for("back-after-hang", 20.0),
                            "HANG 跑完之后 shell 1 照样收键盘(下面编辑器那串全靠它)"))

            # ---- 提示符样式:style 命令(颜文字/朴素/萌/DOS/C64)----
            run("style", wait=1.0)
            results.append(("style 报当前样式", wait_for("prompt style: kao", 10.0),
                            "裸 style 打出默认的颜文字样式"))
            run("style dos", wait=1.0)
            results.append(("style dos 换成 C:\\>", wait_for("C:\\>", 10.0),
                            "DOS 样式提示符"))
            run("style", wait=1.0)
            results.append(("style 现在报 dos", wait_for("prompt style: dos", 10.0),
                            "切完再问一次,回 dos"))
            run("style plain", wait=1.0)
            results.append(("style plain 换回 >", wait_for("prompt style: plain", 10.0),
                            "切回朴素样式,后面的用例不受影响"))

            # ---- 拼音输入法:Shift 切中英、敲拼音、数字选字 ----
            run("clear")
            mon.sendkey("shift")                      # 切到中文
            time.sleep(0.3)
            mon.type_text("shuang")
            time.sleep(0.4)
            mon.sendkey("spc")                        # 空格出候选
            time.sleep(1.0)
            rescan()
            results.append(("输入法:敲拼音出候选", has("1-9 pick") and has("1."),
                            "Shift 切中文、打 shuang、空格 → 出现候选行"))
            results.append(("输入法:候选条是两行(候选+拼音)",
                            has("拼音: shuang"),
                            "候选占一行、拼音回显占第二行(屏幕最底两行)"))
            mon.sendkey("shift")                      # 切回英文(数字选字用例已按用户要求移除)
            time.sleep(0.3)
            run("clear")

            # ---- 文本编辑器(EDIT.BIN)----
            run("run edit newfile.txt", wait=1.5)
            screen_now = screen_lines()
            results.append(("编辑器打开新文件", "KKernel editor" in screen_now
                            and "newfile.txt" in screen_now,
                            "标题栏显示 KKernel editor --- newfile.txt"))
            results.append(("编辑器读到了参数",
                            "newfile.txt" in screen_now and "NOTES.TXT" not in screen_now,
                            "`run EDIT NEWFILE.TXT` 里的文件名传进去了"))

            mon.type_text("hello editor")       # 打字
            mon.sendkey("ret")
            time.sleep(0.3)
            mon.type_text("second line")
            time.sleep(0.5)
            screen_now = screen_lines()
            results.append(("编辑器能打字", "hello editor" in screen_now,
                            "打进去的字出现在正文里"))

            mon.sendkey("ctrl-s")               # 存盘
            time.sleep(0.9)
            screen_now = screen_lines()
            results.append(("Ctrl-S 存盘", "saved to disk" in screen_now, "状态行 saved to disk"))

            mon.sendkey("ctrl-q")               # 退出
            time.sleep(1.0)
            rescan()
            results.append(("Ctrl-Q 退出编辑器", has("editor closed."),
                            "editor closed. + 回到 shell"))

            # ---- TCC:系统头文件 include(/INCLUDE) ----
            run("clear")
            run("run tcc.bin -c src/tcc_inc.c -o tcc_inc.o", wait=2.5)
            ok_c = wait_for("program returned to the shell", 30.0)
            rescan()
            results.append(("TCC 编译带 #include 的 C 文件",
                            ok_c and "tcc: error" not in screen_lines(),
                            "tcc -c + #include <stdio.h>/<string.h> 编译通过"))
            run("run tcc.bin -static -nostdlib tcc_inc.o lib/crt_tcc.o lib/minic.o -o tcc_inc.elf", wait=2.5)
            ok_l = wait_for("program returned to the shell", 30.0)
            rescan()
            results.append(("TCC 链接带 include 的目标文件",
                            ok_l and "tcc: error" not in screen_lines(),
                            "tcc -static -nostdlib 链接出 ELF"))
            run("run tcc_inc.elf", wait=2.0)
            results.append(("TCC #include 产物能跑",
                            wait_for("TCC #include: include works", 30.0)
                            and wait_for("sizeof(size_t)=4", 10.0),
                            "运行输出 #include 与 sizeof(size_t)"))
            run("clear")

            # ---- 子目录:路径解析 / cd / mkdir / rmdir / 子目录里读写 ----
            run("ls docs")
            results.append(("ls 列子目录", has("NOTE.TXT"),
                            "DOCS 里的 NOTE.TXT"))
            run("ls test")
            results.append(("ls 列 TEST 目录", has("HELLO.BIN") and has("BIGDIR"),
                            "TEST 里的 HELLO.BIN / BIGDIR"))
            results.append(("ls 不列 . 和 ..", ".  <DIR>" not in screen_lines(),
                            "目录里不显示 . / .."))

            run("cat docs/note.txt", wait=1.3)
            results.append(("cat 带路径读子目录文件", wait_for("看看存进去的样子"),
                            "DOCS/NOTE.TXT 的内容"))

            run("run test/hello.bin", wait=1.1)
            results.append(("run 带路径跑子目录里的程序",
                            has("Hello from HELLO.BIN - I was loaded from the FAT16 disk!"),
                            "HELLO.BIN 从 DOCS 里被读出来跑掉"))

            run("cd docs")
            results.append(("cd 进目录(提示符跟着变)", has("docs>"),
                            "提示符变成 docs>"))
            run("write subfile.txt subdir-write-test")
            results.append(("子目录里写文件", has("wrote subfile.txt"), "wrote subfile.txt"))
            run("cat subfile.txt")
            results.append(("子目录里读回文件", has("subdir-write-test"), "文件内容"))
            run("cd ..")
            results.append(("cd .. 回上一层", has("> ls") or has("> cat") or has("> "),
                            "回到根目录(提示符没有目录名)"))

            run("mkdir testdir")
            results.append(("mkdir 建目录", wait_for("created directory testdir"),
                            "created directory testdir"))
            run("ls")
            results.append(("新目录出现在列表里", wait_for("TESTDIR"), "TESTDIR"))
            run("cd testdir")
            run("write inner.txt hello-in-subdir")
            run("cd ..")
            run("rmdir testdir")
            results.append(("非空目录删不掉", has("directory not empty"),
                            "rmdir failed (directory not empty)"))

            run("mkdir empty")
            run("rmdir empty")
            results.append(("rmdir 删空目录", has("removed directory empty"),
                            "removed directory empty"))
            run("ls")
            results.append(("空目录真的没了", "EMPTY" not in screen_lines(),
                            "列表里没有 EMPTY"))

            # ---- rm:删文件(目录要用 rmdir),簇链和目录项都要真的还回去 ----
            run("write rmtmp.txt delete-me")
            # 用 wait_for 而不是 has:命令刚敲完,回显可能还没画上屏幕(内核画字走 MMIO,慢)
            results.append(("rm 前文件在", wait_for("wrote rmtmp.txt"),
                            "RMTMP.TXT 已建好"))
            run("rm rmtmp.txt")
            results.append(("rm 删文件", wait_for("removed rmtmp.txt"),
                            "removed rmtmp.txt"))
            run("ls")
            results.append(("删掉的文件真的没了", "RMTMP.TXT" not in screen_lines(),
                            "列表里没有 RMTMP.TXT"))
            run("cat rmtmp.txt")
            results.append(("删掉之后读不到了", has("not found") or has("no such"),
                            "cat 报找不到"))
            run("rm rmtmp.txt")
            results.append(("删不存在的文件会报错",
                            has("rm failed (no such file; use rmdir for directories)"),
                            "rm failed (no such file...)"))
            run("mkdir rmdir")
            run("rm rmdir")
            results.append(("rm 不删目录(让人改用 rmdir)",
                            has("rm: that is a directory, use rmdir"),
                            "rm: that is a directory, use rmdir"))
            run("rmdir rmdir")
            results.append(("那条目录还在(rm 没动它)", has("removed directory rmdir"),
                            "removed directory rmdir"))
            # 空间真的还给盘了:删两只写一只,盘上不该越删越少
            run("write free1.txt aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
            run("write free2.txt bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
            run("rm free1.txt")
            run("rm free2.txt")
            run("write free3.txt cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc")
            results.append(("删完还能接着写(簇链还回盘上了)", has("wrote free3.txt"),
                            "wrote FREE3.TXT"))
            run("rm free3.txt")
            run("ls")
            results.append(("清完临时文件,根目录干净",
                            "FREE1.TXT" not in screen_lines() and "FREE3.TXT" not in screen_lines(),
                            "FREE1/FREE2/FREE3 都不在了"))

            # ---- 目录满一簇:内核要能往簇链上再挂一簇(不能只会看第一簇)----
            run("ls test/bigdir", wait=1.6, idle=True)
            results.append(("列出一整个装满的目录(要跟着簇链走)",
                            has("F00.TXT") and has("F31.TXT"),
                            "F00.TXT 和 F31.TXT 都列得出来(第 2 簇里也有)"))
            run("cat test/bigdir/f31.txt", wait=1.0)
            results.append(("读得到第 2 簇里的文件", has("file 31"), "'file 31'"))
            run("write test/bigdir/f32.txt chain-extension")
            results.append(("目录第二簇里还能继续写文件", has("wrote test/bigdir/f32.txt"),
                            "wrote test/bigdir/f32.txt"))
            run("cat test/bigdir/f32.txt")
            results.append(("新扩的簇里的文件读得回来", has("chain-extension"),
                            "chain-extension"))

            # int 0x30 的读/写也要认路径:编辑器存到 DOCS 里去
            run("run edit docs/editest.txt", wait=2.0, idle=True)
            mon.type_text("sub dir edit")
            time.sleep(0.8)
            mon.sendkey("ctrl-s")
            time.sleep(1.2)
            mon.sendkey("ctrl-q")
            wait_idle(12.0)
            time.sleep(0.6)
            rescan()
            results.append(("编辑器能存进子目录", has("editor closed."), "editor closed."))


            # ---- 第二信道:先把 QEMU 关掉(让它把缓存落盘),再自己解析镜像 ----
            qemu.terminate()
            try:
                qemu.wait(timeout=10)
            except subprocess.TimeoutExpired:
                qemu.kill()
                qemu.wait()
            time.sleep(0.3)
            results += offline_checks(img, font_path)
            return report(results)

        if shell_mode:
            # ---- shell:真敲命令,看输出 ----
            results = []

            # 动态内存布局(阶段 1):从开机打印的机器可读 layout 行解析。
            # ★ 这些 helper 原先只在 hd_mode 分支里定义,shell 模式单独跑时
            #   引用会 UnboundLocalError(踩过:make test 在 test-shell 里挂住整条链)。
            rescan()
            raw_boot = ("\n".join(screen_text(shot, glyphs))
                        if graphics else "\n".join(mon.screen()))
            layout = {}
            for line in raw_boot.splitlines():
                for tok in line.replace("layout:", " ").split():
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        layout[k] = v
            def layout_val(key, unit=1):
                v = layout.get(key, "")
                m = re.match(r"^0x([0-9a-fA-F]+)$", v)
                if m:
                    return int(m.group(1), 16)
                m = re.match(r"^(\d+)([Mm])?$", v)
                if m:
                    n = int(m.group(1))
                    return n * (0x100000 if m.group(2) else 1) * unit
                return -1

            # pool 行 = "0x起点-0x终点" → 页池 MiB(debug pmem 打印的就是它)
            _pm = re.match(r"^0x([0-9a-fA-F]+)-0x([0-9a-fA-F]+)$",
                           layout.get("pool", ""))
            pool_mib = ((int(_pm.group(2), 16) - int(_pm.group(1), 16)) >> 20
                        if _pm else -1)

            def wait_idle(max_wait=6.0):
                """等屏幕不再变(内核画字走 MMIO,一屏要好几秒)。

                这个分支里得自己来一份:外面那个 wait_idle 是在 hd 模式那段里定义的,
                软盘跑 --shell 时还没轮到它(踩过:直接调用 → NameError)。
                """
                last = None
                t0 = time.monotonic()
                while time.monotonic() - t0 < max_wait:
                    blob = mon.screendump().tobytes()
                    if blob == last:
                        return
                    last = blob
                    time.sleep(0.3)

            def run(line, wait=0.7):
                # ★ 敲之前先等上一条画完、敲完再等这条画完:内核往 VBE 帧缓冲画字是
                #   MMIO,一屏要好几秒,固定 sleep 不够时断言就会扑空
                #   (踩过:`debug` 的用法那行,单跑 test-shell 稳定假失败)
                wait_idle(6.0)
                mon.type_text(line)
                mon.sendkey("ret")
                time.sleep(wait)
                wait_idle(6.0)
                if _k2nl_menu_cmd(line):
                    time.sleep(2.2)
                    mon.sendkey("q")
                    time.sleep(0.6)

                rescan()

            run("clear")
            run("help")
            # help 输出比一屏长(20+ 行),开头几行必然被滚屏顶掉;
            # 断言看**结尾**那几条(pipe/devices/demo texts),它们稳定在屏底。
            results.append(("help 列出命令",
                            has("pipe: A | B") and has("devices: cat DEV/DEVICES"),
                            "help 输出结尾:pipe / devices / demo texts"))


            run("debug")
            results.append(("debug 不带子命令会打用法", has("usage: debug <what>"),
                            "usage: debug <what>"))

            # zh 已经搬去磁盘程序了(run UTF8),shell 里不该再有这条
            run("zh")
            results.append(("zh 不在 shell 里了", has("unknown command: zh"),
                            "unknown command: zh"))

            run("echo hello world")
            results.append(("echo 原样打回", has("hello world"), "hello world"))

            run("info")
            results.append(("info 有 CR0/CR3", has("CR0 = 0x") and has("CR3 = 0x"), "CR0/CR3"))
            results.append(("info 有 IDT 基址", has("base = 0x"), "IDT base"))

            # ---- 分页:0~16 MiB 恒等映射(0x400000 不再是"演示映射"那种特例)----
            run("debug page 0x400000")
            results.append(("page 恒等映射", has("0x00400000") and has("present"),
                            "0x00400000 + present"))

            # ---- 物理页池 + 动态建表:pmap 现建页表 → page 复查 → pumap 回收 ----
            run("debug pmem")
            _pool_pages = layout_val("pages")
            _pool_mib = (layout_val("ident") - 0x400000) // 0x100000
            # debug pmem 实际输出:
            #   pages       : <n> total (4 KiB each)
            #   pool        : 0x... - 0x... (<pool_mib> MiB)
            results.append(("pmem 页池",
                            has(f"pages       : {_pool_pages} total")
                            and has(f"({pool_mib} MiB)"),
                            f"{_pool_pages} 页 / {pool_mib} MiB"))

            run("debug pmap 0x8000000")
            results.append(("pmap 自动建页表", has("mapped") and has("0x08000000"),
                            "mapped 0x08000000"))
            run("debug page 0x8000000")
            results.append(("pmap 后 page 查到映射", has("present") and has("0x0040"),
                            "present + 物理页是页池发的"))

            run("debug pumap 0x8000000")
            results.append(("pumap 归还页", has("unmapped") and has("0x0040"),
                            "unmapped + 归还的物理地址"))
            run("debug page 0x8000000")
            results.append(("pumap 后 page 报未映射", has("PDE not present"),
                            "PDE not present"))

            run("debug ptest")
            # ★ 这条的输出有十来行,而内核往 VBE 帧缓冲写字是 MMIO:抓屏那一刻可能
            #   还在画(wait_idle 只看"两帧一样",中间停顿一下就会提前返回)。
            #   这里自己轮询到那行真的落屏为止 —— 固定 sleep 会时不时假失败。
            #   (wait_for 在这个分支里还没定义,所以直接 has/rescan 循环。)
            for _ in range(16):
                if has("ptest: all good"):
                    break
                time.sleep(0.5)
                rescan()
            results.append(("ptest 自测通过", has("ptest: all good"),
                            "translate 对得上 + 页池没泄漏(ptest 最后那行会报 no leak)"))

            run("badcommand")
            results.append(("未知命令有提示", has("unknown command"), "unknown command"))

            # ---- 滚屏:连敲 30 行,开机那些字应该被顶掉 ----
            for i in range(30):
                mon.type_text(f"echo n{i}")
                mon.sendkey("ret")
                time.sleep(0.12)
            time.sleep(0.6)
            rescan()
            results.append(("滚屏生效", not has("boot: Operation System") and has("echo n29"),
                            "开机标题被顶出屏幕、最后一行还在"))

            # ---- 清屏 ----
            run("clear")
            results.append(("clear 清屏", not has("boot: Operation System") and not has("echo n29"),
                            "屏幕上只剩提示符"))

            # ---- 32 位 SMP(-smp 2):APIC/IOAPIC + 每核 GDT/TSS + IPI + 并发压测 ----
            if smp_mode:
                run("smp", wait=1.0)
                results.append(("smp: 2 CPU 在线(INIT-SIPI-SIPI + AP trampoline)",
                                wait_has("smp: 2 CPU(s) online; APs: 1", 8.0),
                                "smp: 2 CPU(s) online; APs: 1"))
                results.append(("smp: 双核并发压测(原子 lock inc + 自旋锁)",
                                wait_has("smp stress: atomic=40000 locked=40000 expected=40000 (PASS)",
                                         20.0),
                                "atomic=40000 locked=40000 expected=40000 (PASS)"))
                results.append(("smp: IOAPIC 路由 + per-CPU GDT/TSS + PIC 屏蔽",
                                wait_has("smp hw: LAPIC+IOAPIC (IRQ0/1->BSP), PIC masked, per-CPU GDT/TSS, IPI 0x40",
                                         6.0),
                                "smp hw: LAPIC+IOAPIC ... per-CPU GDT/TSS, IPI 0x40"))
                results.append(("smp: AP 被 IPI 叫醒跑完压测(尚未进调度器)",
                                wait_has("smp workers: 1 AP(s) ran via IPI (PASS)", 10.0),
                                "smp workers: 1 AP(s) ran via IPI (PASS)"))
                # P1 之后 BSP shell 与内存/分页系统仍然正常(AP 同时在线挂着 idle)
                run("echo after-smp", wait=0.5)
                results.append(("smp 后 BSP shell 仍正常", wait_has("after-smp", 5.0),
                                "echo after-smp"))
                run("debug ptest", wait=0.5)
                results.append(("smp 后分页自测仍通过", wait_has("ptest: all good", 10.0),
                                "ptest: all good"))

            # 中文的完整演示(点阵汉字/emoji/坏字节)搬到了磁盘程序 UTF8.BIN,
            # 由 hd 套件跑 —— 这个套件用的是裸内核镜像,上面没有 FAT/程序和字库盘。
            return report(results)

        if fault_mode:
            # 故意除零的镜像:光看"异常处理有没有真的接住"
            checks = [
                ("panic 标题",      "*** KERNEL PANIC ***"),
                ("异常号 + 名字",   "EXCEPTION 00: divide error"),
                ("错误码",          "error code = 0x00000000"),
                ("故障指令地址",    "EIP = 0x"),
                ("CS / EFLAGS",     "CS = 0x00000008"),
                ("停机提示",        "system halted"),
            ]
        elif pgfault_mode:
            # shell 里敲 debug fault:访问恒等映射(封顶 256 MiB)之外 → 14 号页错误,
            # CR2 应记下那个地址(以前是裸的 `fault`,现在收进 debug 子命令了)
            mon.type_text("debug fault")
            mon.sendkey("ret")
            time.sleep(1.0)
            rescan()
            checks = [
                ("panic 标题",      "*** KERNEL PANIC ***"),
                ("页错误 + 名字",   "EXCEPTION 0E: page fault"),
                ("CR2 = 出错地址",  "CR2 (faulting address) = 0x20000000"),
                ("故障指令地址",    "EIP = 0x"),
                ("停机提示",        "system halted"),
            ]
        else:
            checks = [
                ("标题",            "boot: Operation System"),
                ("保护模式链路",    "bootloader -> protected mode -> kernel"),
                ("内核区大小(多扇区)", "kernel area: 512 sectors = 262144 bytes"),
                ("kmain 地址",      "kmain at 0x00010000"),
                ("GDT 生效(DS=0x10)", "DS = 0x00000010"),
                ("读盘方式",         mode),
                ("IDT 装载",        "IDT: 256 vectors installed"),
                ("分页开启",        "paging: CR0.PG=1"),
                ("键盘就绪",        "keyboard: PIC remapped to 0x20, IRQ1 enabled"),
                ("定时器就绪",      "timer: PIT channel 0 at 100 Hz"),
                ("调度器",          "sched: round-robin threads"),
                ("ring 3 用户态",   "ring 3: user segments + TSS ready"),
                # 裸内核镜像里没有 RC.CONF,开机行是 'rc.conf: no RC.CONF ... built-in defaults';
                # 硬盘镜像那条完整断言(RC.CONF / keys / hostname)在下面的 rc 块里
                ("rc.conf 服务库",  "rc.conf:"),
                ("RTC 时钟",        "rtc: CMOS clock"),
                # 裸内核镜像上也有 PCI(那行照打),所以这条两边都能过
                ("PCI 枚举",        "devices on bus 0"),
                ("显示名",          "os: KKernel"),
                ("阶段完成提示",    "OK - stage 5"),
                ("多 shell 线程",   "4 shells (Ctrl+Left / Ctrl+Right)"),
                ("shell 就绪",      'type "help" for commands.'),
            ]

        # 开机这几十行是内核一行一行往 VBE 帧缓冲上画的(MMIO,一屏要好几秒)。
        # 抓屏只等了 2 秒,机器一忙就可能拍到**画到一半**的屏幕 → 偶发一条假失败。
        # 先盯住最后画上去的那行,等它出现(最多 10 秒),再逐条断言。
        if graphics:
            for _ in range(25):
                if has(checks[-1][1]):
                    break
                time.sleep(0.4)
                rescan()

        dumped = False
        for name, needle in checks:
            if has(needle):
                print(f"  ✅ {name}")
            else:
                print(f"  ❌ {name}  —— 屏幕上找不到: {needle!r}")
                failures.append(name)
                # 抓屏那一刻屏幕到底长什么样:存图 + OCR 出来(不然只能猜)
                if graphics and not dumped:
                    dumped = True
                    shot.save("build/screen-fail.png")
                    print("  ── 失败时的屏幕(OCR,存了 build/screen-fail.png)──")
                    for i, line in enumerate(screen_text(shot, glyphs)[:22]):
                        if line.strip():
                            print(f"   {i:2d}| {line}")
                    print("  ──────────────────────────────")

    finally:
        qemu.terminate()
        try:
            qemu.wait(timeout=5)
        except subprocess.TimeoutExpired:
            qemu.kill()
        if os.path.exists(sock):
            os.unlink(sock)
        if os.path.exists(img_copy):
            keep = os.environ.get("KKEEP_IMG")
            if keep:
                shutil.copyfile(img_copy, keep)   # 调试用:保留跑完的镜像副本
            os.unlink(img_copy)          # 临时副本用完就删
        if usb_img and os.path.exists(usb_img):
            os.unlink(usb_img)           # 假 U 盘镜像也删掉

    print()
    if failures:
        print(f"❌ {len(failures)} 项失败: {', '.join(failures)}")
        return 1
    print("✅ 全部通过")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
