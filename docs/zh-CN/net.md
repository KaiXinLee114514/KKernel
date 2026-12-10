[English](../net.md)

# 网络(一):Intel e1000 驱动 + ARP + IPv4/ICMP + UDP/DHCP/DNS + TCP 客户端 + 文本浏览器

网络栈的第一步——**让网卡能收能发,再一层层往上叠协议**。到目前为止落地了:

1. `kernel/net.asm` 里的 **Intel e1000 驱动**(QEMU 默认网卡):PCI 探测、MMIO 映射、
   MAC/link 读取、RX/TX 描述符环、轮询收发包;
2. **ARP**(地址解析):广播问"谁是网关 10.0.2.2",把回应的 MAC 记下来,并维护
   一个 ARP 缓存表;
3. **IPv4 + ICMP**:拼 IP 头、分发收包、`ping` 网关;
4. **UDP + DHCP**:从 QEMU 用户网络的 DHCP 服务器租到地址(不再只写死);
5. **DNS**:把 `example.com` 解析成 IPv4 地址;
6. **TCP 客户端**:三次握手、按段发数据、按序收数据、发 FIN 关闭,并有一个
   `tcp` 命令:连上服务器发一个 `GET / HTTP/1.0` 再把响应打印出来;
7. **HTTP + HTML→文本渲染 + 文本浏览器内核**:`browse <url>` 抓一个网页,
   剥掉标签/跳过 script/style、解 HTML 实体、按行折行排版,输出成纯文本 ——
   这就是 lynx/links 式文本浏览器的最核心部分。

所有网络常量(PCI 身份、e1000 寄存器偏移、协议号、端口、窗口、缓冲上限)集中在
**`kernel/net.inc`** —— 一个 NASM 头文件,`kernel/net.asm` 顶部 `%include "net.inc"`;
同一个平铺二进制里的其它汇编模块想用网络常量,也只要在文件顶部 include 一次。

shell 命令:`net`(网卡状态)、`arp`(问网关要 MAC)、`ping [a.b.c.d]`、
`ip`(配置与 ARP 表)、`dhcp`(跑一遍 DHCP 客户端)、`dns <name>`(查 A 记录)、
`tcp <ip>[:port]`(发 HTTP/1.0 GET 并打印响应)、
`browse <host|ip>[:port][/path]`(抓网页并渲染成纯文本,例如
`browse 10.0.2.100 8080` 或 `browse example.com/`)、
`links`(列出上一页收集到的链接)、`follow <n>`(打开上一页第 n 个链接)。

## 机制 #1:PCI 找卡 + 映射 MMIO

QEMU 默认给 `qemu-system-i386` 配的网卡是 **e1000 82540EM**(`-nic user` 的默认型号),
在 PCI 上出现在 `00:03.0`,厂商:设备号 `8086:100E`。

驱动做这几步(和 `kernel/pci.asm`、`kernel/paging.asm` 配合):

1. 扫 bus 0 的 slot 0–31 / func 0–7,找 `8086:100E`;
2. 把 `pci_bus/pci_slot/pci_func` 设成它,`call pci_cur_enable` 打开 I/O|MMIO|BusMaster;
3. 读 BAR0(`pci_cur_read, dl=0x10`),清低 4 位得物理地址(QEMU 上约 `0xFEBF0000`);
4. **关键**:e1000 的寄存器窗口在物理高地址,不在已映射的 0–4 MiB 恒等区,
   `paging_map` 把它映射到虚拟地址 `0xD0000000`(32 页 = 128 KiB,
   标志 `P|RW|PWT|PCD` —— PCD/PWT 防止 CPU 缓存 MMIO 寄存器);
5. 之后所有寄存器访问都走 `net_read` / `net_write`(`edx = 寄存器偏移`)。

## 机制 #2:legacy 描述符环

e1000 用**描述符环**收发,KKernel 用 legacy 16 字节描述符(最简单的那套):

| 描述符 | 偏移 | 含义 |
|---|---|---|
| RX | `+0` 8 字节 | 接收缓冲物理地址(每项指向 2 KiB 缓冲) |
| RX | `+8` u16 | 帧长度(硬件填) |
| RX | `+12` u8 | status,bit0 = DD(硬件填好这一格) |
| TX | `+0` 8 字节 | 发送缓冲物理地址 |
| TX | `+8` u16 | 帧长度 |
| TX | `+11` u8 | cmd:EOP(帧结束)| IFCS(硬件补 FCS)| RS(写回状态) |
| TX | `+12` u8 | status,bit0 = DD(硬件发完) |

初始化顺序(`net_init`):

1. 关闭中断:RCTL/TCTL 之前先 `IMC = 0xFFFFFFFF`(关全部中断)、读 `ICR` 清挂起位;
2. `CTRL.SLU` 置位(链路开启) → 读 `RAL0/RAH0` 得 MAC → 读 `STATUS.LU` 看链路;
3. `pmem_alloc_pages` 拿页:RX 环 1 页、TX 环 1 页、RX 缓冲 4 页(8×2 KiB)、TX 缓冲 1 页;
4. RX 描述符每项指向自己的缓冲;写 `RDBAL/RDBAH/RDLEN/RDH/RDT`;
5. TX 描述符同理;写 `TIPG`(包间隔);
6. 最后开: `RCTL = EN|BAM|SECRC|BSIZE`、`TCTL = EN|PSP|CT|COLD`。

**BAM**(Broadcast Accept Mode)必须开——ARP 请求是广播;
**SECRC** 让硬件剥掉 4 字节 FCS,不然上层要多算一遍;
**PSP** 让 TX 把不足 64 字节的帧补齐(以太网最小帧长)。

## 机制 #3:轮询收发

没有中断(这一版没给 e1000 装 IRQ 中断门),所以是**轮询**:

- `net_recv(esi=缓冲, ecx=大小)` → 看当前 RX 描述符的 DD 位;有帧就拷走、
  清状态、把描述符还回去(`RDT` 尾指针后移一格),返回帧长;没有帧返回 0;
- `net_send(esi=帧, ecx=长度)` → 填 TX 描述符、把帧拷进 TX 缓冲、挪 `TDT`,
  然后轮询 DD 位等硬件发完(有超时上限,防止硬件卡死时死循环)。

## 机制 #4:ARP

ARP 报文 28 字节,以太网类型 `0x0806`:

| 字段 | 值 |
|---|---|
| htype / ptype | 1 / `0x0800`(IPv4) |
| hlen / plen | 6 / 4 |
| oper | 1 = request,2 = reply |
| sha / spa | 发送方 MAC / IP |
| tha / tpa | 目标 MAC(未知时填 0)/ 目标 IP |

`arp` 命令做的事:

1. 组广播帧(目的 MAC `ff:ff:ff:ff:ff:ff`):"谁是 10.0.2.2?告诉 10.0.2.15" —
   本机 IP 暂时写死 `10.0.2.15`,网关写死 `10.0.2.2`(QEMU 用户网络的固定约定);
2. `net_send` 发出去;
3. `net_recv` 轮询等 reply(以太网类型 0x0806、oper=2、发送者 IP 是 10.0.2.2),
   记下 MAC 打印出来。

QEMU 上应当看到:

```
net: e1000 at 0:3.0
  bar0=0xFEBF0000 -> 0xD0000000  mac=52:54:00:12:34:56  link=up
(・ω・) /> arp
arp: who has 10.0.2.2? tell 10.0.2.15
arp: reply from 10.0.2.2 is 52:55:0A:00:02:02
  rx pkts=1  tx pkts=1
```

## 机制 #5:ARP 缓存 + IPv4 + ICMP(ping)

M2 的 ARP 只够"问一次网关",M3 把它补成能支撑 IPv4 的底座:

- **ARP 缓存表**:4 项 × 16 字节(`ip4 + mac6 + pad2 + valid4`),`net_arp_lookup`
  按 IP 查表,`net_arp_learn` 学习/更新;`net_arp_resolve` 先查缓存,没有再发
  ARP request 并轮询等应答(最长 10 万次轮询),拿到 MAC 指针才继续。
- **应答别人的 ARP request**:收到"who has 本机 IP"就回一个 reply(顺带练习
  6 字节 MAC 字段的坑,见下文)。
- **IPv4 发**:`net_ip_send(payload=esi, len=ecx, proto=dl, dst=ebx)` 自己拼
  以太网头 + 20 字节 IP 头(版本/头长 0x45、TTL 64、ID 自增、校验和),
  目的 IP 先过 ARP 缓存解析出 MAC,再走 `net_send`。
- **IPv4 收**:`net_poll_frame` 收一帧后按以太网类型分发(0x0806 ARP /
  0x0800 IPv4);IPv4 只认"发给本机"的包,按协议号再分发(现在只有 ICMP)。
- **ICMP**:`cmd_ping` 发 3 个 echo request(id 固定 0x4B4B、32 字节
  `KKernel ping data ...`);收到 echo reply(type=0、id 匹配)就记录源 IP/TTL/seq,
  打印一行 `  reply from a.b.c.d seq=N ttl=T`;3 个发完汇总 `ping: N/3 received`。
- **shell 命令**:`ping [a.b.c.d]`(默认网关 10.0.2.2)、`ip`(本机 IP/网关/
  MAC/ARP 缓存表)。`arp` 命令改成走缓存解析,命中就直接打印。

QEMU 用户网络的收发实测(见 `ping` 输出):

```
(・ω・) /> ping
ping: 3 x ICMP echo -> 10.0.2.2 (32 data bytes)
  reply from 10.0.2.2 seq=1 ttl=64
  reply from 10.0.2.2 seq=2 ttl=64
  reply from 10.0.2.2 seq=3 ttl=64
ping: 3/3 received
(・ω・) /> ip
ip: 10.0.2.15  mask 255.255.255.0  gw 10.0.2.2
dns 10.0.2.3
  mac 52:54:00:12:34:56
arp cache: 1
  10.0.2.2 is 52:55:0A:00:02:02
```

## 机制 #6:UDP 数据报 + DHCP 客户端

UDP 只做了一层薄封装(IPv4 协议号 17),但 DHCP 要求它会**发广播**:

- **UDP 发**:`net_udp_send(payload=esi, len=ecx, 源端口=eax, 目的端口=ebx,
  目的 IP=edx)` — 拼 8 字节 UDP 头(长度 = 8 + 载荷,校验和填 0:IPv4 下
  UDP 校验和可选,填 0 表示"不校验")。载荷上限 1472 字节。
- **UDP 收**:`net_udp_handle` 把"最后收到的一个数据报"存进单槽
  (`udp_rx_buf` + 源 IP/源端口/目的端口/长度 + `udp_ready` 标志);
  `net_udp_wait(eax=期望源端口)` 轮询等匹配的数据报(最长 40 万次轮询)。
- **DHCP 客户端**:`cmd_dhcp` 按标准四步走:
  · DISCOVER:源 IP 0.0.0.0(`net_src_zero=1` 临时覆盖)、源端口 68、
    目的 IP 255.255.255.255、目的端口 67,**以太网广播 MAC**(不走 ARP);
  · 收到 OFFER(option 53=2):解析 `yiaddr` 和 server identifier(option 54);
  · REQUEST(option 53=3,带上 option 50 想要的 IP、option 54 服务器 ID);
  · 收到 ACK(option 53=5):依次解析 option 1(子网掩码)、3(路由器)、
    6(DNS),更新 `net_our_ip / net_netmask / net_gw_ip / net_dns_ip`,
    清空 ARP 缓存,打印一行 `dhcp: ACK  ip=… mask=… gw=… dns=…`。
- 为了让广播包能发出去,`net_ip_send` 增加了两个开关:
  目的 IP 为 255.255.255.255 时直接填以太网广播 MAC(跳过 ARP);
  `net_src_zero` 非 0 时源 IP 置 0.0.0.0。`net_ip_handle` 同时接受
  目的 IP = 本机 / 广播地址,协议号 17 分发给 UDP。

实测输出:

```
(・ω・) /> dhcp
dhcp: DHCPDISCOVER ...
dhcp: OFFER ip=10.0.2.15  server 10.0.2.2
dhcp: DHCPREQUEST ...
dhcp: ACK   ip=10.0.2.15  mask=255.255.255.0  gw=10.0.2.2  dns=10.0.2.3
```

## 机制 #7:DNS 查询(A 记录)

- `dns_build(esi=域名)`:拼 DNS 报文(ID 固定 0x4B4B、flags 0x0100=RD、
  QDCOUNT=1、把 `a.b.c.d` 点分域名拆成"长度 + 标签"序列、QTYPE=A、
  QCLASS=IN),存进 `dns_buf`。
- `net_dns_lookup`:用 UDP 从本地端口 0x4B00 发给 `net_dns_ip:53`,
  等源端口 53 的应答,`dns_parse` 解析:跳过问题区,按 ANCOUNT 逐条走
  资源记录(名字可能是压缩指针 0xC0xx,要处理),找第一个 type=1、
  rdlength=4 的 A 记录,把 4 字节 IP 存进 `net_dns_ans`。
- `dns <name>` 命令打印 `dns: example.com -> 93.184.216.34`。
- QEMU 用户网络里 DNS 服务器是 10.0.2.3,slirp 会把查询转发给宿主机 DNS;
  宿主机离线时表现为 `dns: no reply from 10.0.2.3`(测试里对这种情况做了容错)。

## 机制 #8:TCP 客户端(三次握手 / 收发 / 关闭)

TCP 的难点不在"发数据",而在**状态机 + 序号**。这一轮只做主动发起连接的一侧
(够浏览器抓网页用):单连接、固定窗口 4096、按 1460 字节分段,不做重传。

三次握手:

1. 发 `SYN`(seq=ISS,ack=0),进入 `SYN_SENT`;
2. 收到 `SYN|ACK`:`rcv_nxt = seq+1`、`snd_una = ack`,进入 `ESTABLISHED`,
   回一个 `ACK`;
3. 之后每发一段数据:`snd_nxt += 载荷长度`,再轮询到 `snd_una >= snd_nxt`
   (ACK 回来才继续)。

收数据:序号正好等于 `rcv_nxt` 才收(不做乱序重组),拷贝进 `tcp_rx_buf`
(默认 256 KiB pmem 动态缓冲,分配失败回退 16 KiB 静态缓冲),
`rcv_nxt += 载荷长度`,回 `ACK`。收到 `FIN` 时 `rcv_nxt++`、置结束标志,回
`ACK` 后关闭连接。

**TCP 必须有校验和**(UDP 可以填 0,TCP 不行),而且要拼伪首部:
源 IP(4)+ 目的 IP(4)+ 0 + 协议号(6)+ TCP 长度(2),再对"伪首部 + TCP 段"
求 16 位反码和。少拼伪首部是"包发出去对方不理"最常见的原因。

```
(* w *) > tcp 10.0.2.100 8080
tcp: connecting to 10.0.2.100:8080
tcp: established (SYN-ACK ok)
tcp: sent 18 bytes
tcp: received 138 bytes
tcp: response: HTTP/1.0 200 OK
tcp: closed
```

测试用 QEMU 的 `guestfwd`:把 guest 发往 `10.0.2.100:8080` 的连接转发到本机
`tests/guestfwd_http.py`,所以这套用例不依赖外网。

## 机制 #9:HTTP 客户端 + HTML→文本渲染(browse 文本浏览器)

`browse` 把前 8 层拼起来做成一个能"看网页"的命令:

1. 解析 URL:`http://host[:port][/path]` 或 `host[:port][/path]`;host 是纯数字
   就直接 `net_parse_ip`,否则 `net_dns_lookup`;缺省端口 80、缺省路径 `/`。
   (为了 QEMU monitor 自动测试方便,端口也可以用空格分隔:`browse 10.0.2.100 8080`。)
2. TCP 连接到 host:port,发一个 HTTP/1.0 请求:
   `GET <path> HTTP/1.0\r\nHost: <host>\r\n` 加 w3m 风格的
   `Accept: text/html, text/plain, text/*` / `Accept-Encoding: identity` /
   `User-Agent: w3m/0.5.3` / `Accept-Language: zh-CN,...`，最后
   `Connection: close\r\n\r\n`（裸请求会让 Bing 这类站回另一套页面）
3. 收响应直到对方发 FIN;跳过响应头(找第一个空行),只把 body 交给渲染器。
4. 渲染器是一个很小的状态机:
   - 标签外的文本 → 逐字符输出,连续空白折叠成一个空格;
   - `<script>`/`<style>` 整段跳过(所以页脚统计脚本不会混进正文);
   - `<pre>` 里保留原始空白和换行;
   - 实体解码:`&amp;` `&lt;` `&gt;` `&quot;` `&#39;` `&nbsp;` 等;
   - `<script>`/`<style>` 与 `<title>` 的内容整个跳过(标题文字不进正文);
   - 块级标签(`p`/`div`/`center`/`li`/`ul`/`tr`/`table`/`h1`..`h6` 等)之前换行,
     `br` 换行,`hr` 画一行 `----`,图片显示成 `[image]`;
   - 按**显示宽度** 78 列折行:ASCII 占 1 格,三/四字节 UTF-8(汉字/emoji)占 2 格,
     续字节占 0 格 —— 所以中文一行最多 39 个汉字,且不会把一个汉字劈成两半。

```
(* w *) > browse 10.0.2.100 8080
browse: GET / from 10.0.2.100:8080
browse: connected, waiting for response...
browse: received 138 bytes of HTTP response
Welcome to KKernel
Hello & welcome to the text browser.
line two <tag>
item one
item two
  pre  formatted
  second line
----------------------------------------
[image]
browse: done (connection closed)
```

测试同样走 QEMU `guestfwd`:把 `10.0.2.100:8080` 接到 `tests/guestfwd_http.py`,
它回一个带 `<h1>`/`<p>&amp;`/`<script>`/`<ul>`/`<pre>`/`<hr>`/`<img>` 的页面,
断言渲染结果里没有 `<script>` 内容、但有正确的文本和 `[image]`。


内置主页:`browse` / `view` 不带参数时会渲染**内置默认主页**,内容来自仓库根目录的
`mainpage.html`,构建时由 `tools/embed_html.py` 转成 `build/mainpage.inc` 嵌入内核
(`kernel/homepage.asm`)。主页里的 Google/Bing 链接可以直接回车打开;`view` 的
状态栏显示 `about:home`。

## 机制 #10:链接收集 + `links` / `follow` + HTTP 302 重定向

光能"看一页"不算浏览器,能顺着链接走才像。这一轮给渲染器加了三样东西:

1. **链接收集**:渲染遇到 `<a href="...">` 时,把 href 存进链接表(16 项 x 96
   字节),并在正文里给这个链接打上 `[n]` 标记 —— 和 lynx 的编号链接是一个思路;
   `links` 命令列出上一页收集到的全部链接。
2. **`follow <n>` 打开第 n 个链接**,并且会补全相对路径:
   - 绝对 URL(`http://...`)直接使用;
   - 根相对(`/page2`)拼成 `http://<当前 host>:<port>/page2`;
   - 普通相对(`page3`)按**当前页面路径的目录**拼(当前页 `/` 就拼成 `/page3`)。
3. **HTTP 302/301/303/307 重定向**:收到 3xx 且响应头里有 `Location:` 时,把目标
   地址同样用上面的规则补全,然后关闭当前连接、重新发起请求,最多跟 3 跳。

```
(* w *) > browse 10.0.2.100 8080
...
Links
[1] Page Two and [2] Page Three and [3] Absolute Page Four
browse: done (connection closed)
(* w *) > links
links: 3
1: /page2
2: page3
3: http://10.0.2.100:8080/page4
(* w *) > follow 2
browse: GET /page3 from 10.0.2.100:8080
Page Three
Relative link works.
browse: done (connection closed)
(* w *) > browse 10.0.2.100 8080/redir
browse: redirect -> /page2
browse: GET /page2 from 10.0.2.100:8080
Page Two
This is page two.
browse: done (connection closed)
```

顺带给 `http_tag_buf` 扩到 96 字节:长 URL 的 `<a href="http://host:port/path">`
如果只存 30 字节,链接会被截断(踩过:`follow 3` 只发出 `GET /`)。

## 机制 #11:交互式浏览器 `view`(全屏/滚动/选链接/返回)

`browse` 是"把网页打印出来",`view` 才是"用浏览器看网页":全屏重画、方向键滚动、
Tab/左右键在链接之间跳、回车打开、`u` 后退、`q` 退出。实现上它没有新写一个渲染器,
而是把 `http_render` 的输出接进了页面缓冲:

- 给 `net.asm` 加了 `http_out_mode`:`0` 输出到终端(VGA/VBE 控制台),
  `1` 输出到 `view.asm` 的页面缓冲 —— 用 `http_emit` 这一层转接,`http_put`
  和 `http_newline` 都改走它,渲染逻辑一行没动;
- 页面缓冲用 `pmem_alloc_pages` 分配 17 页(16 页 = 64 KiB 文本,1 页 = 4 KiB
  行偏移表),一次分配长期复用;每行以 NUL 结尾,行偏移表记录每行起点;
- 抓页面直接复用 `http_set_url` + `http_visit`(DNS、302、相对链接全都在里面),
  只是把渲染输出改到缓冲;抓完再整屏画出来;
- 链接位置:渲染到 `<a>` 的 `[n]` 标记时,`view_buf_put` 顺便记下这个标记的
  行/列,画屏时把选中的那个标记用亮黄色重印一遍(选中态);`http_last_host/port/path`
  用来拼回当前页 URL,发给状态栏,也作为返回历史和相对链接的基准;
- 历史:4 个 256 字节的 URL 槽,`Enter` 打开链接前把当前 URL 压栈,`u` 弹栈后
  重新抓取;相对链接仍然走 `http_resolve`,以**当前页**为基准补全。

```
(* w *) > view 10.0.2.100 8080
  (整屏:标题/正文/链接标号;底部两行是状态栏和按键提示)
  [1/13] link 1/3 http://10.0.2.100:8080/
  up/down scroll  Tab/left/right link  Enter open  1-9 link  u back  space PgUp/PgDn  r reload  q quit
(* w *) >      ← 按 q 退出,清屏回到 shell
```

按键:`up/down`(或 `j/k`)滚动、`Tab`/`left`/`right` 选链接、`1`-`9` 直接选、
`Enter` 打开、`u`/`Backspace` 返回、`space`/`PgDn`/`PgUp`/`b` 翻页、
`Home`/`End`(或 `g`/`G`)首尾、`r` 重载、`q`/`ESC` 退出。

顺手修的两个坑:① `view_finish` 必须给最后一行补 NUL —— 否则缓冲区里上一页的
旧字节会从空行后面"漏"出来(踩过:页面 3 多出一行 `nel`);② VBE 图形模式下
反白属性 `0x70` 会被 `fb_color_of` 当成普通灰(它取高半字节),高亮改成亮黄
`0x0E` 才看得见。

## 机制 #12:表单输入框 + GET 提交

`view` 现在能认 `<form>` / `<input>` / `<button>` 了(只支持 GET):

- 渲染器给每个标记记一个种类(`http_link_kind`:链接/输入框/提交按钮);
  `<input type="text" name="q" value="...">` 会输出 `[n]` 标记并把 name/value
  存进 `http_input_name` / `http_input_val`(各有长度上限),`<input type="submit">`
  和 `<button>` 输出提交按钮标记;`hidden`/`checkbox`/`radio` 先跳过;
  `type=submit/button/reset/image` 都按"提交按钮"处理;
- `<form action=...>` 的 action 记进 `http_form_action`;没写 action 就退回当前路径;
- 提交时 `http_form_submit` 把 action 用 `http_resolve` 补成绝对 URL,再拼
  `?name=urlencode(value)&...`(空格→`+`,普通字符直传,其余 `%XX`),得到
  `http_submit_url`,然后照常 `view_load` 打开结果页;
- `view` 里 Enter 按种类分派:链接→打开、输入框→进入编辑、提交按钮→提交。

```
(* w *) > view 10.0.2.100 8080/search
  Search
  [1] [2]
  [1/2] link 1/2 input q http://10.0.2.100:8080/search
(* w *) >      ← Enter 进输入框,敲 kkernel 回车
  [1/4] http://10.0.2.100:8080/search?q=kkernel
  Results for kkernel
```

## 机制 #13:输入框编辑(光标 + 拼音输入法)

输入框不再只能"从末尾追加+退格",而是真正的行编辑:

- 编辑缓冲 `view_edit_buf` 64 字节 + 光标位置;←/→ 移光标、Home/End 首尾、
  Delete 删光标处字符、退格删前一个字符;插入/删除都按 UTF-8 整字符处理
  (退格会跳过 `0x80~0xBF` 续字节,不会把汉字删成半个);
- 光标用一个下划线字符画在输入行(BE 模式下不依赖硬件光标);
- 输入法直接复用内核自带的 `kernel/ime.asm`(和 shell 同一套拼音):Shift 单独
  按一下切中英,中文状态下敲拼音(`zhong`)、空格/回车出候选、`1`-`9` 选字、
  `,/.` 翻页、Esc 取消;选中的汉字插进编辑缓冲,状态行显示拼音回显;
- 回车提交:没敲拼音时回车 = 提交表单(中文输入法开着也一样),值按 UTF-8
  逐字节 URL 编码(`中` → `%E4%B8%AD`)。

```
(* w *) > view 10.0.2.100 8080/search   ← Enter 进输入框,Shift 切中文,敲 zhong
  input> _  拼音: zhong
  1.中 2.种 3.重 ... 1-9 pick  space pick first ,/. page 1/2 Esc cancel
  ← 按 1 上屏
  input> 中_
  ← 回车提交
  [1/4] http://10.0.2.100:8080/search?q=%E4%B8%AD
  Results for 中
```


## 机制 #14:HTTPS/TLS(BearSSL C 模块)

浏览器最后一块硬骨头是 HTTPS。TLS 不是手写汇编能搞定的东西,所以这一版把
**TLS 实现成一个 C 模块**,由内核加载后直接调用(M11);M12 又把证书链验证补全:

```
FAT16 磁盘  BIN/TLS.BIN  (BearSSL, ~100 KiB)
      │  fat_path + fat_read_file
      ▼
0x00800000  内核预留区(pmem_reserve,512 KiB)
      │  call 0x00800000 (cdecl,参数=struct tls_req*)
      ▼
C 模块内:  br_ssl_client_init_full → 自定义 x509(只解析证书取公钥)
           br_ssl_engine_set_buffer(BR_SSL_BUFSIZE_BIDI)
           br_ssl_engine_inject_entropy(内核 xorshift 熵)
           br_ssl_client_reset(host, 0) → br_sslio 收发
      │  服务表回调: print / print_hex / entropy / tcp_connect / tcp_send / tcp_recv
      ▼
内核:  TLS 模块把明文直接写进 tcp_rx_buf(256 KiB pmem 大缓冲),后续 HTTP/HTML 管线复用
```

要点:

- C 模块是扁平的二进制 blob(自写 crt0 清 `.bss`,链接脚本固定基址
  `0x00800000`),内核用 `pmem_reserve` 预留后直接 call,ring0 共享地址空间;
  模块通过**函数指针服务表**用内核能力(打印/熵/TCP),不需要新增系统调用。
- 内核侧 `https://` scheme:`http_parse` 识别 scheme 并设默认端口 443;
  `http_visit` 遇到 https 走 `tls_https_fetch`,把模块返回的明文当作响应体,
  后面的 body 定位/重定向/渲染/表单逻辑完全复用。
- 证书:**完整验证(M12)**——`br_ssl_client_init_full` 挂上 BearSSL 的
  `br_x509_minimal`,信任锚在构建时由 `extensions/tls/gen_ca_anchors.py`
  解析 `/etc/ssl/certs/ca-certificates.crt` 生成(148 个根,纯标准库,
  生成 `ca_anchors.c`,模块里约 68 KiB):建链到受信根、校验签名与 CA 标志、
  URL 里的主机名必须匹配证书 dNSName、有效期对着内核 RTC 校验
  (`time_ymd`/`time_hms` 服务回调;RTC 不可用时退回 2025-01-01 并打警告)。
  失败会打印人能看懂的原因(`[x509] certificate expired or not yet valid`/
  `does not match the host name`/`chain is not trusted (unknown CA)`)。
  仍缺:CRL/OCSP 吊销检查与中间证书缓存——目前是纯离线校验。
- 明文写**独立的 pmem 缓冲**(32 页 = 128 KiB):BearSSL 读网络时内核也在用
  `tcp_rx_buf` 当密文暂存区,两者不能共用一块内存;抓完后再拷进 `tcp_rx_buf`
  交给上层解析。读取按 PIT 计时超时(单次最多 5 秒、连续 12 次没数据才放弃),
  不会再把「一时没数据」误判成 IO 错误而截断大页面。
- 渲染侧配合:`http_put` 按显示宽度折行(汉字算两格、续字节不算列),终端输出路径
  把 UTF-8 解码成码位(`term_print_cp`)再交给字库 —— 否则每个字节会被当成一个
  Latin-1 字符,渲染成「ä¸­」式的乱码。
- 请求头照 w3m 补齐(`Accept`/`Accept-Encoding: identity`/`User-Agent: w3m/0.5.3`
  /`Accept-Language`),Bing 会返回正常的服务端渲染结果页;`view https://cn.bing.com`
  打开首页 → 回车进输入框 → 输入关键字 → 回车,已能渲染搜索结果页。

示例(真实外网,`-nic user,model=e1000`):

```
(* w *) browse https://example.com
browse: resolving example.com
browse: resolved -> 172.66.147.243
browse: GET / from 172.66.147.243:443
tls: C module loaded, 103016 bytes
tls: handshake + fetch (this may take a few seconds)...
tls: bearssl client, connecting tcp...
tsending request...
tls: reading response...
tls: response bytes=0x00000379
tls: got 889 bytes
browse: connected, waiting for response...
browse: received 889 bytes of HTTP response
This domain is for use in documentation examples without needing permission.
...
```

`view https://example.com` 同样可用(状态栏显示 `https://example.com/`),
`view https://www.bing.com/search?q=kkernel` 也能拿到 Bing 的 HTML 并渲染标题,
但搜索结果正文由 JS 生成,纯文本浏览器里只有标题等少量文字。

`tls` 命令只做模块自检(加载 + 打印大小):
```
(* w *) tls
tls: C module loaded, 103016 bytes
```

## 真实外网验证

不用 `guestfwd`,直接 `-nic user,model=e1000`(QEMU 用户网络 NAT)也能真的上网:

```
(* w *) > browse example.com
browse: resolving example.com
browse: resolved -> 104.20.23.154
browse: GET / from 104.20.23.154:80
browse: connected, waiting for response...
browse: received 888 bytes of HTTP response
This domain is for use in documentation examples without needing permission. ...
browse: done (connection closed)
```

也就是 KKernel 里敲一条命令,就能跨过 NAT 把真实网站的 HTML 抓下来并渲染成文本。

## 踩过的坑

- **ARP 的 tha 字段是 6 字节,不是 4**:一开始用 `stosd` 只写了 4 字节,
  结果 tpa 错位 2 字节(抓包看到 `tpa = 2.2.0.0`),网关当然不理。改成 `stosd + stosw`。
- **RX 描述符还回去要写 `RDT = 刚消费的那一格`**:e1000 的 RDT 语义是"软件已还给
  硬件的最后一格",硬件只能填 RDH..RDT-1。一开始写成 `RDT = idx+1`,环直接卡死:
  表现是只收到第一帧(ARP 应答)之后 `rx pkts` 不再涨,`ping` 全部超时。抓包能看到
  网关 **确实回了** ICMP echo reply,但内核收不到——问题在环而不是网络。
- **fast sendkey 会掉键**:用 QEMU monitor 自动敲 root/root 时,按键间隔 < 0.2 秒
  会丢字符(登录失败);间隔 0.3 秒以上才稳。测试脚本里 `type_text` 的 delay 就是这么来的。
- **广播包不能走 ARP**:255.255.255.255 没有 MAC,硬去 ARP 解析会卡死在
  "没应答"上;DHCP 的以太网目的地址要直接填 `FF:FF:FF:FF:FF:FF`。
- **DHCP 的源 IP 得能置 0**:DISCOVER/REQUEST 阶段客户端还没有地址,
  源 IP 必须是 0.0.0.0,不能偷懒填本机地址,否则服务器可能不理。
- **UDP 校验和填 0 在 IPv4 下合法**,表示"发送方没算";真要算的话还得拼
  伪首部(源/目的 IP + 0 + 协议号 + UDP 长度),我们这轮先省了。
- **DNS 应答里的名字压缩指针**:ANCOUNT 可能 > 1,逐条解析时名字字段可能
  是 `0xC0xx` 指针而不是标签序列;不处理指针就会把后面的 type/class 读错位。
- **TCP 的 SYN 和 FIN 都消耗一个序号**:SYN 之后 `snd_nxt = ISS + 1`,
  FIN 之后 `rcv_nxt++`/`snd_nxt++`;少加这个 1,后面的 ACK 序号会永远差一位。
- **TCP 校验和不能填 0**:和 UDP 不同,TCP 校验和是强制的,而且必须算上伪首部。
- **分段的 MSS 要按 IP 层上限倒推**:`net_ip_send` 的载荷上限 1480 字节,
  减去 20 字节 TCP 头,一段最多 1460 字节载荷。
- **TCP 校验和的"方言" bug(奇数长度)**:`net_sum16` 按小端 16 位字累加、
  最后把 AX 小端写回内存,对**偶数长度**恰好等于网络字节序校验和;但奇数长度时
  尾字节要按"低字节"加入(不左移),否则校验和差一个固定值。表现非常有迷惑性:
  `tcp` 命令(18 字节请求)正常,`browse`(55 字节请求)却一直连上又被丢弃——
  抓包看到 guest 发了 PSH 数据包、服务器只回"没确认这段"的 ACK,重算校验和才发现
  是 0x03BC vs 应有的 0xF9C5。修法:去掉尾字节的 `shl eax, 8`。
- **用 QEMU monitor 自动输入时 '.'/':' 是特殊键名**:`sendkey .` 不认,要
  `dot`/`shift-semicolon`;`tcp 10.0.2.100:8080` 里的冒号在测试里干脆用空格代替
  (`tcp 10.0.2.100 8080`)。

## 测试

```bash
make test-net
```

`tests/qemu_test.py --net` 会断言:启动日志里 `net: e1000 at 0:3.0`、MAC、`link=up`;
然后执行 `net` 命令(环地址/计数)、`arp` 命令(网关 MAC + 收发包计数)、
`ping` 命令(3 个 echo 的 seq 1/2/3 应答 + `3/3 received`)、`ip` 命令
(10.0.2.15 / 网关 / MAC / ARP 缓存表),接着 `dhcp` 命令(完整四步 + 租约参数),
再跑一次 `ip`(mask/dns 来自租约),最后 `dns example.com`(宿主机能解析时必须
拿到真实的 IPv4 地址;离线环境允许 `no reply`),最后 `tcp 10.0.2.100 8080`
(握手成功 / 发出 18 字节 GET / 收到响应并打印 `HTTP/1.0 200 OK` / 收到 FIN 后
`tcp: closed`),最后 `browse 10.0.2.100 8080`(GET 行 / 建连 / 收到响应 /
渲染出 `Welcome to KKernel` / 实体解码 `Hello & welcome` / 行内 `<tag>` 保留 /
列表与 `[image]` / `<script>` 内容不出现 / `browse: done (connection closed)`),
再验证 M7:渲染出 `[1] Page Two` / `[2] Page Three` / `[3] Absolute Page Four`,
`links` 列出三种链接,`follow 1/2/3` 分别打开根相对 / 相对 / 绝对链接,
`browse 10.0.2.100 8080/redir` 跟随 302 到 `/page2` 并渲染出正文;
最后跑交互式浏览器 `view 10.0.2.100 8080`(全屏渲染 + 状态栏 URL/链接计数、
`right` 选中下一个链接、`Tab` 循环到最后一个、`Enter` 打开绝对链接 page4、
`u` 返回根页面、`q` 退出后清屏回到 shell)。

最后是 M9/M10 的表单与输入法:`view 10.0.2.100 8080/search` 打开表单页
(断言 `Search` / `[1]` / `[2]`)、Enter 进输入框(编辑行 `input>`)、键入
`kkernel`、← 左移两次后插入 `X`、回车提交(结果页 `Results for kkXernel`)、
`u` 回表单页、Shift 切中文后敲 `zhong`(拼音回显)、空格出候选(pick 提示)、
按 `1` 上屏(拼音回显消失)、回车提交(状态栏 URL 里 `q=%E4%B8%AD` 且结果页
正常)、`q` 退出后 shell 的 `net` 命令仍可用。还断言内置主页(`browse`/`view`
无参数 → about:home)和 256 KiB 大接收缓冲(`net` 输出 `cap 262144`)。共 **74 项**。

### unsafe 模式(`insecure on|off`)

调试自签名/过期证书的站点(或本地测试服务器)时,严格校验总是拒绝会很烦,
所以内核留了一个开关:

```
(* w *) > insecure            # 看当前状态
insecure: OFF (HTTPS certificates are verified)
(* w *) > insecure on
insecure: unsafe mode ON (HTTPS certificate validation disabled)
(* w *) > browse https://internal.example/
tls: INSECURE MODE - certificate validation DISABLED
...
(* w *) > insecure off        # 恢复完整校验
```

实现:`kernel/tls.asm` 的 shell 命令设置 `tls_insecure`,经
`struct tls_req.flags` 的 bit0 传给 C 模块;unsafe 模式下 `tls_main.c` 把
`br_x509_minimal` 验证器换成一个只解公钥的 `br_x509_class`(握手需要的
服务器公钥仍要拿到,但不验证链/主机名/有效期),其余仍是完整 TLS。
默认关闭、不落盘,仅调试用。

- **ARP 只能解析"下一跳",不能解析最终目的 IP**:发送给外网地址时,如果直接对
  目的 IP 发 ARP 请求,没人会应答,帧根本发不出去(症状:网关 `10.0.2.2`、guestfwd
  `10.0.2.100` 都能连,但真实外网 IP 一直 `connect failed (no SYN-ACK)`,抓包连 SYN
  都看不到)。正确做法:先判断目的地址是否同网段——同网段 ARP 目的地址,不同网段
  ARP **默认网关**的 MAC,而 IP 头里的目的地址仍写最终地址。
- **DNS 查询的返回值**:`dns_parse` 返回 1 表示成功(答案在 `net_dns_ans`),
  `net_dns_lookup` 一开始直接把这个 1 当 IPv4 地址返回,于是 `browse example.com`
  打印 `resolved -> 1.0.0.0`、连接自然失败。改成返回 `net_dns_ans` 里的地址
  (0 表示失败)后正常。

## 已知限制

- 只有轮询,没有 IRQ;QEMU 不忙时很快,真机忙时可能丢包;
- UDP 只保留"最后收到的一个数据报"(单槽),没有 socket/端口表;
- DHCP 只做了一次租约获取,没有续租/释放,也不处理 NAK;
- DNS 只查 A 记录,不做 IPv6/PTR/缓存,不校验事务 ID;
- 只认 e1000(`8086:100E`);别的网卡(rtl8139、virtio 等)还没有驱动;
- ARP 缓存只有 4 项,且没有过期时间(满了就不再加新项,靠重启清空);
- IP 层不做 IP 校验和验证,不处理分片/选项;
- 收到不认识协议的包直接丢弃,没有回 ICMP 不可达。
- TCP 是**单连接客户端**:没有重传/超时重发、没有窗口调节(固定 4096)、
  不支持乱序重组、端口固定 `0x4B00`,也不支持 listen 当服务器;
- TCP 收数据只按顺序接:序号对不上就只回 ACK、等发送方重发(重发我们还没实现,
  真实网络丢包时会卡住)——这也是下一步要补的。
- `browse` 只是"文本浏览器内核":支持 HTTP/1.0 + 单页渲染 + 链接收集/`follow` +
  302 重定向,但没有历史回退、代理/认证、Cookie、表单、CSS 布局、图片解码;
  HTTPS 已支持(见机制 #14,自 M12 起会校验 CA 链、主机名与有效期);它的
  定位是证明"TCP/IP 栈能撑起真实应用"。
- `view` 是自研的**交互式**浏览器:全屏重画 + 滚动 + 链接选中/打开/后退,
  并支持表单输入框(GET 提交)与行编辑/拼音输入法;但仍然没有真 `curses`/
  termcap 库、没有历史前进、没有表格对齐、表单只支持 GET(没有 POST/多选/
  文件上传)、只认 8×16 ASCII 字体画链接高亮;它证明"能交互地浏览和填写网页",
  而完整的 lynx/links 移植(w3m 的 dump 路径 + 迷你 curses)留作后续。

## 下一步

网卡能收发、IP 能通、地址能租之后,还差最后一块硬骨头:

1. ~~ARP 缓存~~(M3 已完成);
2. ~~IPv4 收包分发 + `ip` 命令~~(M3 已完成);
3. ~~ICMP `ping`~~(M3 已完成);
4. ~~UDP + DHCP:从 QEMU 的 DHCP 服务器(10.0.2.2)租地址~~(M4 已完成);
5. ~~DNS:查 `example.com`~~(M4 已完成);
6. ~~TCP 客户端:握手/收发/关闭 + `tcp` 命令~~(M5 已完成,重传/窗口留给后续);
7. ~~文本浏览器:HTTP 请求 + HTML→文本渲染 + `browse` 命令~~(M6 已完成,见上文机制 #9);
8. ~~链接收集 + `links`/`follow` + HTTP 302 重定向~~(M7 已完成,见上文机制 #10);
9. ~~交互式浏览器 `view`:全屏/滚动/选链接/打开/返回/退出~~(M8 已完成,见上文机制 #11);
10. ~~表单输入框 + GET 提交~~(M9 已完成,见上文机制 #12);
11. ~~输入框光标编辑 + 拼音输入法~~(M10 已完成,见上文机制 #13);
12. ~~HTTPS/TLS:BearSSL C 模块 + `https://` scheme~~(M11 已完成,见上文机制 #14;
    明文缓冲已扩到 256 KiB pmem 大缓冲);
13. ~~证书链真验证~~(M12 已完成:`br_x509_minimal` + 148 个内置信任锚 +
    主机名 + 对 RTC 的有效期校验,见上文机制 #14);
14. 之后的增强方向:Bing 结果页
   的排版/翻页体验、TCP 重传/超时/滑动窗口、DNS 缓存、浏览器前进历史、
   POST 表单、表格对齐,再评估把更完整的浏览器(lynx/links 的一部分,
   或 w3m 的渲染核心)移植进来。
