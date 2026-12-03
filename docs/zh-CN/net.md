[English](../net.md)

# 网络(一):Intel e1000 驱动 + ARP + IPv4/ICMP(ping)

网络栈的第一步——**让网卡能收能发**。这一轮落地了两件事:

1. `kernel/net.asm` 里的 **Intel e1000 驱动**(QEMU 默认网卡):PCI 探测、MMIO 映射、
   MAC/link 读取、RX/TX 描述符环、轮询收发包;
2. **ARP**(地址解析):广播问"谁是网关 10.0.2.2",把回应的 MAC 记下来——
   顺便验证了 TX/RX 真的通。

shell 里两条命令:`net` 看网卡状态、`arp` 问网关要 MAC。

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
ip: 10.0.2.15  gw 10.0.2.2
  mac 52:54:00:12:34:56
arp cache: 1
  10.0.2.2 is 52:55:0A:00:02:02
```

## 踩过的坑

- **ARP 的 tha 字段是 6 字节,不是 4**:一开始用 `stosd` 只写了 4 字节,
  结果 tpa 错位 2 字节(抓包看到 `tpa = 2.2.0.0`),网关当然不理。改成 `stosd + stosw`。
- **RX 描述符还回去要写 `RDT = 刚消费的那一格`**:e1000 的 RDT 语义是"软件已还给
  硬件的最后一格",硬件只能填 RDH..RDT-1。一开始写成 `RDT = idx+1`,环直接卡死:
  表现是只收到第一帧(ARP 应答)之后 `rx pkts` 不再涨,`ping` 全部超时。抓包能看到
  网关 **确实回了** ICMP echo reply,但内核收不到——问题在环而不是网络。
- **fast sendkey 会掉键**:用 QEMU monitor 自动敲 root/root 时,按键间隔 < 0.2 秒
  会丢字符(登录失败);间隔 0.3 秒以上才稳。测试脚本里 `type_text` 的 delay 就是这么来的。

## 测试

```bash
make test-net
```

`tests/qemu_test.py --net` 会断言:启动日志里 `net: e1000 at 0:3.0`、MAC、`link=up`;
然后执行 `net` 命令(环地址/计数)、`arp` 命令(网关 MAC + 收发包计数)、
`ping` 命令(3 个 echo 的 seq 1/2/3 应答 + `3/3 received`)、`ip` 命令
(10.0.2.15 / 网关 / MAC / ARP 缓存表),共 9 项。

## 已知限制

- 只有轮询,没有 IRQ;QEMU 不忙时很快,真机忙时可能丢包;
- 本机 IP、网关都是写死的(QEMU 用户网络 10.0.2.0/24);
- 只认 e1000(`8086:100E`);别的网卡(rtl8139、virtio 等)还没有驱动;
- ARP 缓存只有 4 项,且没有过期时间(满了就不再加新项,靠重启清空);
- IP 层只收了单播、没处理分片/选项/广播,校验和也不校验(发的时候算,收的时候信);
- 收到不认识协议的包直接丢弃,没有回 ICMP 不可达。

## 下一步

网卡能收发了,后面就按协议一层层往上叠:

1. ~~ARP 缓存~~(M3 已完成);
2. ~~IPv4 收包分发 + 校验和 + `ip` 命令~~(M3 已完成);
3. ~~ICMP `ping`~~(M3 已完成);
4. **UDP + DHCP**:从 QEMU 的 DHCP 服务器(10.0.2.2)要地址,不再写死;
5. **DNS**:查 `example.com`;
6. **TCP**:最后一块硬骨头(握手、重传、窗口);
7. 再往上就是文本浏览器(lynx/links 风格的移植目标)。
