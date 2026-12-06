[简体中文](zh-CN/net.md)

# Networking, Part 1: Intel e1000 Driver + ARP + IPv4/ICMP + UDP/DHCP/DNS + a TCP Client + a Text Browser

The first steps of a network stack: **make the NIC able to receive and transmit,
then stack protocols on top, one layer at a time**. So far:

1. an **Intel e1000 driver** in `kernel/net.asm` (QEMU's default NIC): PCI probe,
   MMIO mapping, MAC/link readout, RX/TX descriptor rings, polled send/receive;
2. **ARP** (address resolution): broadcast "who has gateway 10.0.2.2?", record the
   MAC that comes back, and keep a small ARP cache;
3. **IPv4 + ICMP**: build IP headers, dispatch received packets, `ping` the gateway;
4. **UDP + DHCP**: lease an address from QEMU user networking's DHCP server instead
   of only hard-coding it;
5. **DNS**: resolve `example.com` into an IPv4 address;
6. a **TCP client**: three-way handshake, segmented send, in-order receive, FIN
   shutdown — plus a `tcp` command that connects, sends `GET / HTTP/1.0` and prints
   the response;
7. **HTTP + HTML-to-text rendering**: the `browse <url>` command fetches a page,
   strips tags, skips `<script>`/`<style>`, decodes HTML entities and wraps the text
   at 78 columns — the core of a lynx/links-style text browser.

All network constants (PCI IDs, e1000 register offsets, protocol numbers, ports,
windows, buffer limits) live in **`kernel/net.inc`**, a NASM header that
`kernel/net.asm` pulls in with `%include "net.inc"`; any other assembly module in
the same flat binary can include it too.

Shell commands: `net` (NIC status), `arp` (ask the gateway for its MAC),
`ping [a.b.c.d]`, `ip` (config + ARP cache), `dhcp` (run the DHCP client once),
`dns <name>` (A-record lookup), `tcp <ip>[:port]` (HTTP/1.0 GET + print response),
`browse <host|ip>[:port][/path]` (fetch a page and render it as plain text, e.g.
`browse 10.0.2.100 8080` or `browse example.com/`), `links` (list the links
collected from the last page) and `follow <n>` (open link #n from the last page).

## Mechanism #1: find the card via PCI, map its MMIO

QEMU configures an **e1000 82540EM** for `qemu-system-i386` (the default model for
`-nic user`), and it appears at `00:03.0` on the PCI bus, vendor:device `8086:100E`.

The driver does this (with `kernel/pci.asm` and `kernel/paging.asm`):

1. scan bus 0, slots 0–31, funcs 0–7, looking for `8086:100E`;
2. point `pci_bus/pci_slot/pci_func` at it and `call pci_cur_enable` to set
   I/O | MMIO | BusMaster;
3. read BAR0 (`pci_cur_read, dl=0x10`), clear the low 4 bits → physical address
   (about `0xFEBF0000` on QEMU);
4. **key point**: the e1000 register window lives up high in physical memory, outside
   the identity-mapped 0–4 MiB window. `paging_map` maps it to virtual `0xD0000000`
   (32 pages = 128 KiB, flags `P|RW|PWT|PCD` — PCD/PWT keep the CPU from caching MMIO
   registers);
5. after that every register access goes through `net_read` / `net_write`
   (`edx = register offset`).

## Mechanism #2: legacy descriptor rings

The e1000 sends and receives through **descriptor rings**; KKernel uses the legacy
16-byte descriptors (the simplest layout):

| Descriptor | Offset | Meaning |
|---|---|---|
| RX | `+0` 8 bytes | receive buffer physical address (each points at a 2 KiB buffer) |
| RX | `+8` u16 | frame length (filled by hardware) |
| RX | `+12` u8 | status, bit0 = DD (hardware filled this slot) |
| TX | `+0` 8 bytes | transmit buffer physical address |
| TX | `+8` u16 | frame length |
| TX | `+11` u8 | cmd: EOP (end of packet) | IFCS (insert FCS) | RS (report status) |
| TX | `+12` u8 | status, bit0 = DD (hardware finished send) |

Init order (`net_init`):

1. disable interrupts first: `IMC = 0xFFFFFFFF`, then read `ICR` to clear pending bits;
2. set `CTRL.SLU` (link up) → read `RAL0/RAH0` for the MAC → read `STATUS.LU` for link;
3. grab pages with `pmem_alloc_pages`: RX ring 1 page, TX ring 1 page, RX buffers
   4 pages (8 × 2 KiB), TX buffer 1 page;
4. point each RX descriptor at its own buffer; program `RDBAL/RDBAH/RDLEN/RDH/RDT`;
5. same for TX; program `TIPG` (inter-packet gap);
6. enable last: `RCTL = EN|BAM|SECRC|BSIZE`, `TCTL = EN|PSP|CT|COLD`.

**BAM** (Broadcast Accept Mode) must be on — an ARP request is a broadcast;
**SECRC** makes the hardware strip the 4-byte FCS so the upper layer doesn't see it;
**PSP** makes TX pad short frames to the 64-byte Ethernet minimum.

## Mechanism #3: polled send/receive

There is no interrupt (this version installs no IRQ handler for the e1000), so it is
**polling**:

- `net_recv(esi=buf, ecx=size)` → look at the DD bit of the current RX descriptor;
  if a frame is there, copy it out, clear the status, hand the descriptor back
  (advance the `RDT` tail), and return the frame length; return 0 when empty;
- `net_send(esi=frame, ecx=length)` → fill the TX descriptor, copy the frame into the
  TX buffer, bump `TDT`, then poll the DD bit until the hardware is done (with a
  timeout cap so a stuck NIC can't hang the kernel forever).

## Mechanism #4: ARP

An ARP packet is 28 bytes with Ethernet type `0x0806`:

| Field | Value |
|---|---|
| htype / ptype | 1 / `0x0800` (IPv4) |
| hlen / plen | 6 / 4 |
| oper | 1 = request, 2 = reply |
| sha / spa | sender MAC / IP |
| tha / tpa | target MAC (0 when unknown) / target IP |

What the `arp` command does:

1. build a broadcast frame (destination MAC `ff:ff:ff:ff:ff:ff`): "who has 10.0.2.2?
   tell 10.0.2.15" — the local IP is hard-coded `10.0.2.15` and the gateway `10.0.2.2`
   (QEMU user networking's fixed convention);
2. send it with `net_send`;
3. poll with `net_recv` for the reply (Ethernet type 0x0806, oper=2, sender IP
   10.0.2.2), remember the MAC and print it.

On QEMU you should see:

```
net: e1000 at 0:3.0
  bar0=0xFEBF0000 -> 0xD0000000  mac=52:54:00:12:34:56  link=up
(・ω・) /> arp
arp: who has 10.0.2.2? tell 10.0.2.15
arp: reply from 10.0.2.2 is 52:55:0A:00:02:02
  rx pkts=1  tx pkts=1
```

## Mechanism #5: ARP cache + IPv4 + ICMP (ping)

M2's ARP was just "ask the gateway once"; M3 turns it into a base that IPv4 can sit on:

- **ARP cache**: 4 entries x 16 bytes (`ip4 + mac6 + pad2 + valid4`). `net_arp_lookup`
  finds an entry by IP, `net_arp_learn` inserts/updates one. `net_arp_resolve` checks
  the cache first; on a miss it broadcasts an ARP request and polls for the reply
  (up to 100,000 polls) before returning a MAC pointer.
- **Answering ARP requests**: when someone asks "who has our IP", we reply with our MAC
  (a good exercise in the 6-byte MAC field pitfall, see below).
- **IPv4 send**: `net_ip_send(payload=esi, len=ecx, proto=dl, dst=ebx)` builds the
  Ethernet header + a 20-byte IPv4 header (version/IHL 0x45, TTL 64, auto-increment ID,
  header checksum), resolves the destination MAC through the ARP cache, then `net_send`.
- **IPv4 receive**: `net_poll_frame` demultiplexes by EtherType (0x0806 ARP / 0x0800
  IPv4); the IPv4 handler only accepts packets addressed to us and demultiplexes by
  protocol number (ICMP only for now).
- **ICMP**: `cmd_ping` sends 3 echo requests (fixed id 0x4B4B, 32 data bytes
  `KKernel ping data ...`); each echo reply (type=0, matching id) records source IP/TTL/seq
  and prints `  reply from a.b.c.d seq=N ttl=T`; the summary is `ping: N/3 received`.
- **Shell commands**: `ping [a.b.c.d]` (default gateway 10.0.2.2) and `ip`
  (our IP / gateway / MAC / ARP cache). `arp` now resolves through the cache and
  prints immediately on a hit.

Real transceive against the QEMU user network (`ping` output):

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

## Mechanism #6: UDP datagrams + a DHCP client

UDP is a thin wrapper over IPv4 (protocol 17), but DHCP also wants **broadcast**:

- **UDP send**: `net_udp_send(payload=esi, len=ecx, src port=eax, dst port=ebx,
  dst IP=edx)` — builds the 8-byte UDP header (length = 8 + payload, checksum 0:
  under IPv4 a zero UDP checksum means "not computed", which is legal).
  Payload is capped at 1472 bytes.
- **UDP receive**: `net_udp_handle` stores the "last received datagram" in a
  single slot (`udp_rx_buf` + source IP/port, destination port, length and a
  `udp_ready` flag); `net_udp_wait(eax=expected source port)` polls for a matching
  datagram (up to 400,000 polls).
- **DHCP client**: `cmd_dhcp` runs the standard four steps:
  · DISCOVER: source IP 0.0.0.0 (temporary `net_src_zero=1`), source port 68,
    destination IP 255.255.255.255, destination port 67, **Ethernet broadcast MAC**
    (no ARP);
  · on OFFER (option 53=2): parse `yiaddr` and the server identifier (option 54);
  · REQUEST (option 53=3) carrying option 50 (requested IP) and option 54 (server id);
  · on ACK (option 53=5): parse option 1 (subnet mask), 3 (router), 6 (DNS), update
    `net_our_ip / net_netmask / net_gw_ip / net_dns_ip`, flush the ARP cache, and
    print `dhcp: ACK  ip=… mask=… gw=… dns=…`.
- To make broadcast possible, `net_ip_send` gained two switches: when the destination
  IP is 255.255.255.255 it fills the Ethernet broadcast MAC directly (skipping ARP);
  when `net_src_zero` is non-zero the source IP is 0.0.0.0. `net_ip_handle` now accepts
  both "to me" and broadcast destinations and dispatches protocol 17 to UDP.

Real output:

```
(・ω・) /> dhcp
dhcp: DHCPDISCOVER ...
dhcp: OFFER ip=10.0.2.15  server 10.0.2.2
dhcp: DHCPREQUEST ...
dhcp: ACK   ip=10.0.2.15  mask=255.255.255.0  gw=10.0.2.2  dns=10.0.2.3
```

## Mechanism #7: DNS A-record lookup

- `dns_build(esi=name)`: build the DNS message (fixed ID 0x4B4B, flags 0x0100 = RD,
  QDCOUNT=1, split the dotted name into length+label chunks, QTYPE=A, QCLASS=IN)
  into `dns_buf`.
- `net_dns_lookup`: sends the query over UDP from local port 0x4B00 to
  `net_dns_ip:53`, waits for a reply from source port 53, and `dns_parse` walks it:
  skip the question section, then iterate ANCOUNT resource records (names may be
  compression pointers `0xC0xx`, which must be handled), take the first type=1 /
  rdlength=4 A record and store the 4-byte IP in `net_dns_ans`.
- `dns <name>` prints `dns: example.com -> 93.184.216.34`.
- Under QEMU user networking the DNS server is 10.0.2.3; slirp forwards the query to
  the host's DNS. If the host is offline you get `dns: no reply from 10.0.2.3`
  (the test tolerates that case).

## Mechanism #8: a TCP client (handshake / send / receive / close)

The hard part of TCP is not sending bytes, it is the **state machine plus sequence
numbers**. This round only implements the active-connector side (enough for a
browser to fetch pages): one connection, fixed window 4096, 1460-byte segments, no
retransmission yet.

Three-way handshake:

1. send `SYN` (seq=ISS, ack=0), enter `SYN_SENT`;
2. on `SYN|ACK`: `rcv_nxt = seq+1`, `snd_una = ack`, enter `ESTABLISHED`, reply `ACK`;
3. each data segment: `snd_nxt += payload length`, then poll until
   `snd_una >= snd_nxt` (wait for the ACK before continuing).

Receive: accept only when the segment's sequence equals `rcv_nxt` (no
reordering/assembly), copy into `tcp_rx_buf` (256 KiB pmem-backed by default; falls back to a 16 KiB
static buffer if allocation fails), `rcv_nxt += payload length`, send
`ACK`. On `FIN`: `rcv_nxt++`, set a flag, ACK and close.

**TCP checksums are mandatory** (UDP may use 0, TCP may not), and they cover a
pseudo-header: source IP (4) + dest IP (4) + 0 + protocol (6) + TCP length (2),
then the 16-bit one's-complement sum over "pseudo-header + TCP segment". Forgetting
the pseudo-header is the classic "packet goes out but the peer never answers".

```
(* w *) > tcp 10.0.2.100 8080
tcp: connecting to 10.0.2.100:8080
tcp: established (SYN-ACK ok)
tcp: sent 18 bytes
tcp: received 138 bytes
tcp: response: HTTP/1.0 200 OK
tcp: closed
```

The test uses QEMU's `guestfwd`: connections from the guest to `10.0.2.100:8080` are
forwarded to `tests/guestfwd_http.py` on the host, so the suite needs no internet.

## Mechanism #9: HTTP client + HTML-to-text rendering (`browse`)

`browse` glues the previous eight layers into a "look at a web page" command:

1. parse the URL `http://host[:port][/path]` or `host[:port][/path]`; a numeric host
   goes through `net_parse_ip`, otherwise `net_dns_lookup`; default port 80 and path `/`.
   (For the QEMU monitor test the port may also be separated by a space:
   `browse 10.0.2.100 8080`.)
2. open a TCP connection and send an HTTP/1.0 request:
   `GET <path> HTTP/1.0\r\nHost: <host>\r\n` plus w3m-style
   `Accept: text/html, text/plain, text/*`, `Accept-Encoding: identity`,
   `User-Agent: w3m/0.5.3` and `Accept-Language: zh-CN,...`, then
   `Connection: close\r\n\r\n` (bare requests make sites like Bing return
   a different page variant)
3. receive until the peer sends FIN; skip the response headers (the first blank line)
   and hand the body to the renderer.
4. the renderer is a small state machine:
   - text outside tags is emitted character by character, runs of whitespace collapse
     to one space;
   - `<script>`/`<style>` blocks and `<title>` text are skipped entirely;
   - `<pre>` preserves whitespace and line breaks;
   - entities are decoded (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&#39;`, `&nbsp;`, ...);
   - block tags (`p`/`div`/`center`/`li`/`ul`/`tr`/`table`/`h1`..`h6` ...) start a
     new line, `br` breaks a line, `hr` draws a `----` rule, images render as `[image]`;
   - lines wrap at 78 **display columns**: ASCII counts 1, multi-byte UTF-8
     (CJK/emoji, three or four bytes) counts 2, continuation bytes count 0, so a
     Chinese line wraps after 39 characters instead of mid-sequence.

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

The test also goes through QEMU `guestfwd`: `10.0.2.100:8080` is forwarded to
`tests/guestfwd_http.py`, which serves a page with `<h1>`/`<p>&amp;`/`<script>`/
`<ul>`/`<pre>`/`<hr>`/`<img>`; the assertions check that the rendered text is
correct, shows `[image]`, and contains no `<script>` content.


Built-in home page: running `browse` / `view` without an argument renders the
**built-in default home page**. Its content comes from the repository root file
`mainpage.html`, converted to `build/mainpage.inc` at build time by
`tools/embed_html.py` and embedded into the kernel (`kernel/homepage.asm`). The
Google/Bing links on it can be opened by pressing Enter; `view`'s status bar shows
`about:home`.

## Mechanism #10: link collection + `links` / `follow` + HTTP 302 redirects

Being able to *look at one page* is not quite a browser; following links is. This
round adds three things to the renderer:

1. **Link collection**: when a `<a href="...">` tag is rendered, its href is stored
   in a 16-entry table (96 bytes each) and an `[n]` marker is printed in front of the
   link text -- the same idea as lynx's numbered links; the `links` command prints
   every link collected from the last page.
2. **`follow <n>` opens link #n**, resolving relative references:
   - absolute URL (`http://...`) is used as-is;
   - root-relative (`/page2`) becomes `http://<current host>:<port>/page2`;
   - plain relative (`page3`) is joined with the **directory of the current page**
     (from `/` it becomes `/page3`).
3. **HTTP 301/302/303/307 redirects**: when a 3xx response carries `Location:`, the
   target is resolved by the same rules, the connection is closed and the request is
   retried, up to 3 hops.

The tag buffer (`http_tag_buf`) was also grown to 96 bytes: a long
`<a href="http://host:port/path">` truncated at 30 bytes breaks the URL (hit in
practice: `follow 3` sent only `GET /`).

## Verified on the real internet

Without `guestfwd`, plain `-nic user,model=e1000` (QEMU user-mode NAT) also reaches
the real internet:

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

So a single command inside KKernel can cross NAT, fetch a real web page over HTTP and
render it as text.

## Pitfalls hit along the way

- **The ARP `tha` field is 6 bytes, not 4**: at first `stosd` wrote only 4 bytes, so
  `tpa` shifted by 2 bytes (the packet dump showed `tpa = 2.2.0.0`) and the gateway
  silently ignored it. Fixed with `stosd + stosw`.
- **Returning a RX descriptor means `RDT = the consumed index`**: e1000's RDT points at
  the last descriptor software has handed back to hardware; hardware fills RDH..RDT-1
  only. Writing `RDT = idx+1` stalls the ring: only the first frame (the ARP reply) was
  received, `rx pkts` stopped growing and every `ping` timed out. A packet capture showed
  the gateway *did* answer the ICMP echo replies -- the bug was the ring, not the network.
- **The TCP checksum "dialect" bug (odd lengths)**: `net_sum16` accumulates
  little-endian 16-bit words and stores AX little-endian — for *even* lengths that
  exactly equals the network-order checksum, but for odd lengths the trailing byte
  must be added as the *low* byte (no shift), otherwise the checksum is off by a
  constant. The symptom was very confusing: the `tcp` command (18-byte request)
  worked, while `browse` (55-byte request) connected and then the data was dropped —
  a packet dump showed the guest sent the PSH segment but the server never ACKed it,
  and recomputing the checksum showed `0x03BC` instead of `0xF9C5`. Fix: drop the
  `shl eax, 8` on the trailing byte.
- **TCP SYN and FIN both consume a sequence number**, and a TCP checksum may never
  be 0 (unlike UDP) and must include the pseudo-header.
- **Fast sendkey drops keys**: driving QEMU's monitor to type root/root, keystrokes
  less than ~0.2 s apart get lost (login fails); ≥0.3 s apart is stable. That is why
  `type_text` in the test harness uses the delay it does.
- **Broadcast packets cannot go through ARP**: 255.255.255.255 has no MAC, so an ARP
  resolution would just block waiting for a reply; DHCP frames fill the Ethernet
  destination with `FF:FF:FF:FF:FF:FF` directly.
- **DHCP's source IP must be able to become 0**: during DISCOVER/REQUEST the client
  has no address yet, so the source IP must be 0.0.0.0 — filling in the local address
  would make some servers ignore the request.
- **A zero UDP checksum is legal under IPv4** and means "not computed"; computing it
  properly would require building the pseudo-header (src/dst IP + 0 + protocol + UDP
  length), which this round skips.
- **DNS answers use name compression pointers**: ANCOUNT may be > 1 and a record's
  name may be a `0xC0xx` pointer instead of a label sequence; not handling it shifts
  the following type/class fields.

## Mechanism #11: interactive browser `view` (fullscreen / scroll / link select / back)

`browse` prints a page; `view` *uses* one: full-screen redraw, arrow-key scrolling,
Tab/left/right to move between links, Enter to open, `u` to go back, `q` to quit.
It reuses the renderer instead of writing a new one — `http_render`'s output is
redirected into a page buffer:

- `net.asm` gains `http_out_mode`: `0` = write to the terminal (VGA/VBE console),
  `1` = write into `view.asm`'s page buffer. A small `http_emit` layer does the
  switch; `http_put`/`http_newline` call it, the rendering logic is untouched.
- The page buffer is 17 pages from `pmem_alloc_pages` (16 pages = 64 KiB of text,
  1 page = 4 KiB line-offset table), allocated once and reused. Lines are
  NUL-terminated; the offset table records every line start.
- Fetching reuses `http_set_url` + `http_visit` (DNS, 302s and relative links all
  live there); only the output is redirected. After the fetch the screen is redrawn.
- Link positions: when the renderer prints an `[n]` marker, `view_buf_put` records
  the marker's line/column; the selected marker is repainted in bright yellow.
  `http_last_host/port/path` rebuilds the current page URL for the status bar, the
  back-history and relative-link resolution.
- History: four 256-byte URL slots; Enter pushes the current URL, `u` pops it and
  refetches. Relative links are still resolved by `http_resolve` against the
  **current** page.

```
(* w *) > view 10.0.2.100 8080
  (full screen: title/body/numbered links; the bottom two rows are status + keys)
  [1/13] link 1/3 http://10.0.2.100:8080/
  up/down scroll  Tab/left/right link  Enter open  1-9 link  u back  space PgUp/PgDn  r reload  q quit
(* w *) >      <- press q: screen is cleared and the shell prompt returns
```

Keys: `up/down` (or `j/k`) scroll, `Tab`/`left`/`right` select a link, `1`-`9`
select directly, `Enter` opens, `u`/`Backspace` goes back, `space`/`PgDn`/`PgUp`/`b`
page, `Home`/`End` (or `g`/`G`) jump to the ends, `r` reloads, `q`/`ESC` quits.

Two bugs fixed along the way: (1) `view_finish` must always NUL-terminate the last
line — otherwise stale bytes from the previous page leak out after empty lines
(a page-3 render grew a phantom `nel` line); (2) in VBE graphics mode the reverse
attribute `0x70` is mapped to plain grey by `fb_color_of` (it reads the high
nibble), so the highlight uses bright yellow `0x0E` instead.

## Mechanism #12: form input boxes + GET submission

`view` understands `<form>` / `<input>` / `<button>` (GET only):

- Every rendered marker gets a kind (`http_link_kind`: link / input / submit).
  `<input type="text" name="q" value="...">` prints an `[n]` marker and stores
  name/value in `http_input_name` / `http_input_val` (bounded lengths);
  `<input type="submit">` and `<button>` print submit markers; `hidden`,
  `checkbox` and `radio` are skipped for now.
- `<form action=...>` stores the action in `http_form_action`; without an action
  the current path is used.
- On submit, `http_form_submit` resolves the action into an absolute URL with
  `http_resolve`, appends `?name=urlencode(value)&...` (space → `+`, unreserved
  bytes as-is, everything else `%XX`) into `http_submit_url`, and `view_load`
  opens it.
- Enter dispatches on the marker kind: link → open, input → edit, submit → submit.

```
(* w *) > view 10.0.2.100 8080/search
  Search
  [1] [2]
  [1/2] link 1/2 input q http://10.0.2.100:8080/search
(* w *) >      <- Enter edits the input, type kkernel and press Enter
  [1/4] http://10.0.2.100:8080/search?q=kkernel
  Results for kkernel
```

## Mechanism #13: input-line editing (cursor + pinyin IME)

The input field is now a real line editor:

- A 64-byte edit buffer with a cursor position; left/right move the cursor,
  Home/End jump to the ends, Delete removes the character under the cursor and
  Backspace the one before it. Insert/delete operate on whole UTF-8 characters
  (Backspace skips `0x80~0xBF` continuation bytes, so CJK characters never get
  cut in half).
- The cursor is drawn as an underscore character on the edit line (no reliance
  on a hardware text cursor in VBE mode).
- The IME reuses the kernel's own `kernel/ime.asm` (the same pinyin engine the
  shell uses): a lone Shift toggles Chinese mode, pinyin letters are collected
  (`zhong`), space/Enter opens the candidate page, `1`-`9` pick, `,/.` page and
  Esc cancels. The chosen character is inserted at the cursor; the pinyin echo
  is shown on the status line.
- Enter submits: with no pinyin typed, Enter submits the form even while the IME
  is on. The value is URL-encoded as UTF-8 bytes (`中` → `%E4%B8%AD`).

```
(* w *) > view 10.0.2.100 8080/search   <- Enter, Shift, type zhong
  input> _  拼音: zhong
  1.中 2.种 3.重 ... 1-9 pick  space pick first ,/. page 1/2 Esc cancel
  <- press 1
  input> 中_
  <- press Enter
  [1/4] http://10.0.2.100:8080/search?q=%E4%B8%AD
  Results for 中
```

## Mechanism #14: HTTPS/TLS (a BearSSL C module)

The last hard bone: HTTPS. TLS is not something to hand-write in assembly, so it
lives in a **C module** that the kernel loads and calls directly:

```
FAT16 disk   BIN/TLS.BIN  (BearSSL, ~100 KiB)
      |  fat_path + fat_read_file
      v
0x00800000  kernel-reserved region (pmem_reserve, 512 KiB)
      |  call 0x00800000 (cdecl, argument = struct tls_req*)
      v
C module: br_ssl_client_init_full -> br_x509_minimal (full certificate
          chain + host name + validity validation)
          br_ssl_engine_set_buffer(BR_SSL_BUFSIZE_BIDI)
          br_ssl_engine_inject_entropy(kernel xorshift entropy)
          br_x509_minimal_set_time(RTC date -> BearSSL epoch)
          br_ssl_client_reset(host, 0) -> br_sslio read/write
      |  service table callbacks: print / print_hex / entropy /
      |                           tcp_connect / tcp_send / tcp_recv /
      |                           time_ymd / time_hms
      v
kernel: the TLS module writes plaintext into its own 128 KiB pmem buffer
        (BearSSL's ciphertext staging also lives in tcp_rx_buf, so the two must
        not overlap); after the fetch the plaintext is copied into tcp_rx_buf,
        and the rest of the HTTP/HTML pipeline (body detection, redirects,
        rendering, forms) is reused unchanged
```

Highlights:

- The C module is a flat binary blob (custom crt0 zeroes `.bss`; linker script
  pins the base at `0x00800000`). The kernel reserves the region with
  `pmem_reserve` and calls it in ring 0 (shared address space); the module gets
  kernel services through a **function-pointer service table**, so no new system
  calls are needed.
- Kernel-side `https://` scheme: `http_parse` recognises the scheme and defaults
  the port to 443; `http_visit` sends https requests through `tls_https_fetch`
  and treats the module's plaintext output as the HTTP response.
- Certificates: **fully validated (M12)** -- `br_ssl_client_init_full` wires in
  BearSSL's `br_x509_minimal` with 148 trust anchors embedded at build time
  (`extensions/tls/gen_ca_anchors.py` parses `/etc/ssl/certs/ca-certificates.crt`
  with the Python standard library and emits `ca_anchors.c`, ~68 KiB in the
  module). The chain is built up to a trusted root, signatures and CA flags are
  checked, the server name from the URL must match a dNSName in the certificate,
  and the validity window is checked against the kernel RTC (the `time_ymd` /
  `time_hms` service callbacks; if the RTC is unusable the module falls back to
  2025-01-01 and prints a warning). Failures print a human-readable reason
  (`[x509] certificate expired or not yet valid`, `... does not match the host
  name`, `... chain is not trusted (unknown CA)`). Still missing: CRL/OCSP and
  intermediate-chain caching -- this is offline validation only.
- Plaintext goes to a **separate 128 KiB pmem buffer** (32 pages): while
  BearSSL reads the network, the kernel is also using `tcp_rx_buf` as the
  ciphertext staging area, so plaintext and ciphertext must live in different
  memory; the result is copied into `tcp_rx_buf` afterwards. Reads use a
  PIT-based deadline (5 s per wait, up to 12 empty waits) so a momentarily quiet
  socket is not mistaken for an I/O error and large pages are not truncated.
- Line wrapping (`http_put`) counts display width (CJK = two cells), never breaks
  inside a UTF-8 multi-byte sequence, and the terminal output path decodes UTF-8
  to code points (`term_print_cp`) so Chinese is rendered with real glyphs
  instead of one Latin-1 glyph per byte.
- Request headers follow w3m (`Accept`, `Accept-Encoding: identity`,
  `User-Agent: w3m/0.5.3`, `Accept-Language`); Bing then returns its normal
  server-rendered result page. `view https://cn.bing.com` opens the home page,
  Enter focuses the input box, typing a query and pressing Enter renders the
  result page.

Example (real internet via `-nic user,model=e1000`):

```
(* w *) browse https://example.com
browse: resolving example.com
browse: resolved -> 172.66.147.243
browse: GET / from 172.66.147.243:443
tls: C module loaded, 103016 bytes
tls: handshake + fetch (this may take a few seconds)...
tls: bearssl client, connecting tcp...
tls: sending request...
tls: reading response...
tls: response bytes=0x00000379
tls: got 889 bytes
browse: connected, waiting for response...
browse: received 889 bytes of HTTP response
This domain is for use in documentation examples without needing permission.
...
```

`view https://example.com` works too (the status bar shows
`https://example.com/`), and `view https://cn.bing.com/search?q=kkernel`
renders the real result page (titles, snippets and links), limited by the
128 KiB plaintext buffer and the no-certificate-validation MVP trade-off.

The `tls` command is a module self-check (load + report size):

```
(* w *) tls
tls: C module loaded, 103016 bytes
```

## Testing

```bash
make test-net
```

`tests/qemu_test.py --net` asserts that the boot log contains `net: e1000 at 0:3.0`,
the MAC and `link=up`; then it runs `net` (ring addresses / counters), `arp`
(gateway MAC + rx/tx counters), `ping` (seq 1/2/3 replies + `3/3 received`), `ip`
(10.0.2.15 / gateway / MAC / ARP cache), `dhcp` (all four steps + lease parameters),
`ip` again (mask/dns from the lease), `dns example.com` (a real IPv4 answer is
required when the host can resolve; offline environments may get `no reply`),
`tcp 10.0.2.100 8080` (handshake / 18-byte GET / status line / FIN close) and finally
`browse 10.0.2.100 8080` (GET line / connect / `Welcome to KKernel` / entity decode /
inline `<tag>` text / list and `[image]` / no `<script>` content / connection closed),
then M7: the page renders `[1] Page Two` / `[2] Page Three` / `[3] Absolute Page Four`,
`links` lists all three (root-relative / relative / absolute), `follow 1/2/3` opens
each of them, and `browse 10.0.2.100 8080/redir` follows the 302 to `/page2`; finally the
interactive browser `view 10.0.2.100 8080` (full-screen render + status bar with
URL/link count, `right` selects the next link, `Tab` wraps to the last one, `Enter`
opens the absolute page4 link, `u` returns to the root page, `q` clears the screen
and returns to the shell).

Then M9/M10: `view 10.0.2.100 8080/search` opens the form page (asserting
`Search` / `[1]` / `[2]`), Enter enters the input (edit line `input>`), typing
`kkernel`, two left arrows and an inserted `X`, Enter submits (result page
`Results for kkXernel`), `u` returns to the form, Shift switches to Chinese,
`zhong` shows the pinyin echo, space opens the candidate page (the `pick` hint is
visible), `1` picks the character (pinyin echo disappears), Enter submits (the
status-bar URL contains `q=%E4%B8%AD` and the result page renders) and `q` quits
back to a working shell `net` command, plus HTTPS via the BearSSL C module. It
also asserts the built-in home page (`browse`/`view` with no argument -> `about:home`)
and the 256 KiB receive buffer (`net` prints `cap 262144`). 67 assertions in total.

### Unsafe mode (`insecure on|off`)

Debugging a site with a self-signed/expired certificate (or a local test server)
would be annoying if the strict verifier always refused it, so the kernel keeps a
switch:

```
(* w *) > insecure            # show current state
insecure: OFF (HTTPS certificates are verified)
(* w *) > insecure on
insecure: unsafe mode ON (HTTPS certificate validation disabled)
(* w *) > browse https://internal.example/
tls: INSECURE MODE - certificate validation DISABLED
...
(* w *) > insecure off        # back to full validation
```

Implementation: the shell command sets `tls_insecure` in `kernel/tls.asm`, which
travels in `struct tls_req.flags` bit 0 to the C module; in unsafe mode
`tls_main.c` replaces the `br_x509_minimal` verifier with a small decoder-only
`br_x509_class` that extracts the server public key (required for the handshake
signature check) but performs no chain/name/time validation. Everything else is
still TLS. The setting is off by default and never written to disk.

- **ARP only resolves the next hop, not the final destination**: for an off-subnet
  address, ARPing the final destination gets no reply and the frame is never sent
  (symptom: gateway `10.0.2.2` and guestfwd `10.0.2.100` work, but a real external IP
  always ends in `connect failed (no SYN-ACK)` — a packet dump shows not even a SYN
  leaves). The fix: compare (dst ^ our_ip) & netmask — same subnet ARPs the
  destination, otherwise ARP the **default gateway** MAC while the IP header keeps the
  final destination address.
- **The DNS return value**: `dns_parse` returned 1 for success (the answer is in
  `net_dns_ans`), but `net_dns_lookup` returned that 1 as if it were the IPv4 address,
  so `browse example.com` printed `resolved -> 1.0.0.0` and the connection failed.
  Returning the address from `net_dns_ans` (0 = failure) fixed it.

## Known limitations

- polling only, no IRQ; fine when QEMU is fast, may drop frames on real hardware;
- UDP keeps only the "last received datagram" (a single slot); there is no socket/port
  table or queue;
- DHCP only performs a single lease acquisition: no renew/release, no NAK handling;
- DNS only does A records; no IPv6/PTR, no cache, no transaction-ID validation;
- only e1000 (`8086:100E`); no rtl8139 / virtio drivers yet;
- the ARP cache has 4 entries and no expiry (when full no new entries are added, a
  reboot clears it);
- the IP layer does not validate IP checksums and does not handle fragmentation or
  options;
- unknown protocols are silently dropped; no ICMP unreachable is generated;
- TCP is a **single-connection client**: no retransmission/timeouts, no window
  shaping (fixed 4096), no out-of-order reassembly, and only a tiny ephemeral source
  port range (`0x4B00`–`0x4B1F`, rotated per connection to avoid 4-tuple reuse); no
  server/listen mode;
- TCP receives in order only: a sequence mismatch just ACKs and waits for a
  retransmission we cannot yet trigger (a real-world loss would stall).
- `browse` is only a **text-browser core**: HTTP/1.0 + single-page rendering + link
  collection/`follow` + 302 redirects, but no history/back navigation, no proxy/auth,
  no cookies, no forms, no CSS layout, no image decoding; HTTPS is supported via
  Mechanism #14 (since M12 the CA chain, host name and validity dates are
  validated); its job is to prove the TCP/IP stack can carry a real application.
- `view` is a home-grown **interactive** browser: full-screen redraw + scrolling +
  link select/open/back, plus form input boxes (GET submission) and line editing with
  a pinyin IME; but still no real `curses`/termcap library, no forward history, no
  table alignment, GET-only forms (no POST/checkboxes/file uploads), its link
  highlight only works with the 8x16 ASCII font, and https pages are limited to
  the 128 KiB TLS plaintext buffer. It proves interactive browsing and form filling works,
  while porting a more complete lynx/links (w3m's dump path + a mini curses)
  remains future work.

## Next

The NIC can receive and transmit, IP works, and an address can be leased; one hard
bone remains:

1. ~~ARP cache~~ (M3 done);
2. ~~IPv4 receive dispatch + `ip` command~~ (M3 done);
3. ~~ICMP `ping`~~ (M3 done);
4. ~~UDP + DHCP: lease an address from QEMU's DHCP server (10.0.2.2)~~ (M4 done);
5. ~~DNS: resolve `example.com`~~ (M4 done);
6. ~~TCP client: handshake/send/receive/close + `tcp` command~~ (M5 done;
   retransmission/windows later);
7. ~~text browser: HTTP fetch + HTML-to-text rendering + `browse` command~~
   (M6 done, see Mechanism #9 above);
8. ~~link collection + `links`/`follow` + HTTP 302 redirects~~ (M7 done, see
   Mechanism #10 above);
9. ~~interactive browser `view`: fullscreen/scroll/link select/open/back/quit~~
   (M8 done, see Mechanism #11 above);
10. ~~form input boxes + GET submission~~ (M9 done, see Mechanism #12 above);
11. ~~input-line cursor editing + pinyin IME~~ (M10 done, see Mechanism #13 above);
12. ~~HTTPS/TLS: a BearSSL C module + the `https://` scheme~~ (M11 done, see
    Mechanism #14 above; the TLS plaintext buffer is a separate 128 KiB pmem
    buffer);
13. ~~real certificate-chain validation~~ (M12 done: `br_x509_minimal` + 148
    embedded trust anchors + host-name + expiry checks against the RTC, see
    Mechanism #14 above);
14. further improvements: server-rendered alternative for Bing/JS pages (or a
    search endpoint that renders server-side), TCP retransmission/timeout/sliding window,
    DNS cache, forward history, POST forms, table alignment, then evaluate porting
    a more complete browser (part of lynx/links, or w3m's rendering core).
