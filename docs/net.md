[简体中文](zh-CN/net.md)

# Networking, Part 1: Intel e1000 Driver + ARP + IPv4/ICMP (ping)

The first step of a network stack: **make the NIC able to receive and transmit**.
This round lands two things:

1. an **Intel e1000 driver** in `kernel/net.asm` (QEMU's default NIC): PCI probe,
   MMIO mapping, MAC/link readout, RX/TX descriptor rings, polled send/receive;
2. **ARP** (address resolution): broadcast "who has gateway 10.0.2.2?", record the
   MAC that comes back — which also proves TX/RX really work.

Two shell commands: `net` shows NIC status, `arp` asks the gateway for its MAC.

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
ip: 10.0.2.15  gw 10.0.2.2
  mac 52:54:00:12:34:56
arp cache: 1
  10.0.2.2 is 52:55:0A:00:02:02
```

## Pitfalls hit along the way

- **The ARP `tha` field is 6 bytes, not 4**: at first `stosd` wrote only 4 bytes, so
  `tpa` shifted by 2 bytes (the packet dump showed `tpa = 2.2.0.0`) and the gateway
  silently ignored it. Fixed with `stosd + stosw`.
- **Returning a RX descriptor means `RDT = the consumed index`**: e1000's RDT points at
  the last descriptor software has handed back to hardware; hardware fills RDH..RDT-1
  only. Writing `RDT = idx+1` stalls the ring: only the first frame (the ARP reply) was
  received, `rx pkts` stopped growing and every `ping` timed out. A packet capture showed
  the gateway *did* answer the ICMP echo replies -- the bug was the ring, not the network.
- **Fast sendkey drops keys**: driving QEMU's monitor to type root/root, keystrokes
  less than ~0.2 s apart get lost (login fails); ≥0.3 s apart is stable. That is why
  `type_text` in the test harness uses the delay it does.

## Testing

```bash
make test-net
```

`tests/qemu_test.py --net` asserts that the boot log contains `net: e1000 at 0:3.0`,
the MAC and `link=up`; then it runs `net` (ring addresses / counters) and `arp`
(gateway MAC + rx/tx counters).

## Known limitations

- polling only, no IRQ; fine when QEMU is fast, may drop frames on real hardware;
- local IP and gateway are hard-coded (QEMU user network 10.0.2.0/24);
- only e1000 (`8086:100E`); no rtl8139 / virtio drivers yet;
- ARP only asks for the gateway; there is no ARP cache table;
- no ARP expiry, no gratuitous ARP, no neighbor-unreachable handling.

## Next

The NIC can receive and transmit now, so the protocol layers go on top:

1. **ARP cache** and ARP for arbitrary addresses (not just the gateway);
2. **IPv4**: receive dispatch, checksums, an `ip` command;
3. **ICMP**: `ping 10.0.2.2` (QEMU user networking answers echo);
4. **UDP + DHCP**: get an address from QEMU's DHCP server (10.0.2.2) instead of
   hard-coding it;
5. **DNS**: resolve `example.com`;
6. **TCP**: the last hard bone (handshake, retransmit, window).
