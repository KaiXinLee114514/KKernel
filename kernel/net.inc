; ============================================================================
;  KKernel — 网络栈常量头文件(NASM include)
;
;  ── 这是什么 ──
;  把网络相关的数值、位标志、端口、缓冲区上限集中到一处。内核的 .asm
;  模块都是被 kernel/start.asm 用 %include 平铺装进同一个二进制的,
;  所以别的模块想用网络常量,只要在自己文件顶部写:
;
;      %include "net.inc"
;
;  Makefile 编译内核的命令是 `nasm -f bin -I kernel/ kernel/start.asm`,
;  所以 %include 的文件名按 kernel/ 目录来找,这里就是 kernel/net.inc。
;
;  ── 为什么要有它 ──
;  以前这些数字散在 kernel/net.asm 里:改一个窗口大小要翻几百行、写新
;  协议代码时满屏魔数。现在:
;    · 协议参数(端口/窗口/MSS/缓冲上限)只改这里;
;    · 寄存器偏移/位定义只写一次;
;    · 头文件里不放数据、不放代码,纯常量,谁 include 都不会重复分配。
;
;  ── 内容分区 ──
;  1. PCI 身份            2. MMIO 虚拟窗口
;  3. e1000 寄存器        4. e1000 控制位/初始化聚合值
;  5. 以太网 / ARP        6. IPv4 / ICMP
;  7. UDP / DHCP / DNS    8. TCP
;  9. HTTP / 文本浏览器
; ============================================================================

; ---------------------------------------------------------------------------
;  1. PCI 身份
; ---------------------------------------------------------------------------
NET_PCI_VENDOR_INTEL equ 0x8086          ; Intel
NET_PCI_DEV_82540EM  equ 0x100E          ; QEMU 默认 NIC(-device e1000)
NET_PCI_DEV_82545EM  equ 0x100F          ; 同系列,寄存器兼容
NET_PCI_DEV_82574L   equ 0x10D3          ; 同系列(新一点)
NET_PCI_BAR0_OFFSET  equ 0x10            ; PCI 配置空间 BAR0 偏移(= PCI_R_BAR0)
NET_PCI_BAR0_MASK    equ 0xFFFE0000      ; 128 KiB 对齐(低 17 位是标志)

; ---------------------------------------------------------------------------
;  2. MMIO 虚拟窗口
; ---------------------------------------------------------------------------
NET_MMIO_VIRT   equ 0xD0000000           ; 把 BAR0 映射到这块虚地址(内核没占)
NET_MMIO_PAGES  equ 32                   ; 128 KiB = 32 × 4 KiB
; 页表标志:P(0x1) | RW(0x2) | PWT(0x8) | PCD(0x10)
; 设备寄存器:可写、不能进 cache,也不该 write-back
NET_MMIO_FLAGS  equ 0x1B

; ---------------------------------------------------------------------------
;  3. e1000 寄存器偏移(相对 BAR0)
;   参考 Intel 82540EM 手册;只列本内核用到的那些。
; ---------------------------------------------------------------------------
E1000_CTRL      equ 0x0000               ; 设备控制
E1000_STATUS    equ 0x0008               ; 设备状态(bit1 = LU Link Up)
E1000_ICR       equ 0x00C0               ; 中断原因(读即清)
E1000_IMC       equ 0x00D8               ; 中断屏蔽(写 1 关)
E1000_RCTL      equ 0x0100               ; 接收控制
E1000_TCTL      equ 0x0400               ; 发送控制
E1000_TIPG      equ 0x0410               ; 发送包间隙(IPGT/IPGR1/IPGR2)
E1000_RDBAL     equ 0x2800               ; RX 描述符环基址低 32 位
E1000_RDBAH     equ 0x2804               ; RX 描述符环基址高 32 位
E1000_RDLEN     equ 0x2808               ; RX 环长度(字节,128 的倍数)
E1000_RDH       equ 0x2810               ; RX 环头(硬件写)
E1000_RDT       equ 0x2818               ; RX 环尾(软件写:最后一个已还的槽)
E1000_TDBAL     equ 0x3800               ; TX 描述符环基址低 32 位
E1000_TDBAH     equ 0x3804               ; TX 描述符环基址高 32 位
E1000_TDLEN     equ 0x3808               ; TX 环长度
E1000_TDH       equ 0x3810               ; TX 环头
E1000_TDT       equ 0x3818               ; TX 环尾(软件写:下一个给硬件的槽)
E1000_RAL0      equ 0x5400               ; 接收地址低(RX MAC 低 4 字节)
E1000_RAH0      equ 0x5404               ; 接收地址高(RX MAC 高 2 字节 + 有效位)

; ---------------------------------------------------------------------------
;  4. e1000 控制位 / 初始化聚合值
; ---------------------------------------------------------------------------
E1000_CTRL_SLU      equ 0x00000040       ; Set Link Up
E1000_STATUS_LU     equ 0x00000002       ; Link Up(STATUS 寄存器位)

; 关所有中断:IMC 写全 1,ICR 读全 1 清掉挂起的
NET_ICR_ALL         equ 0xFFFFFFFF

; TIPG = IPGT(10) | IPGR1(8) << 10 | IPGR2(6) << 20(IPGT=10 是官方推荐值)
NET_TIPG_VAL        equ 0x0060200A

; RCTL:EN(收包) | BAM(收广播) | SECRC(硬件剥 CRC) | BSIZE=00(2048 字节缓冲)
NET_RCTL_EN         equ 0x00000002
NET_RCTL_BAM        equ 0x00008000
NET_RCTL_SECRC      equ 0x04000000
NET_RCTL_BSIZE_2048 equ 0x0000           ; bits 16-17 = 00
NET_RCTL_VAL        equ NET_RCTL_EN | NET_RCTL_BAM | NET_RCTL_SECRC | (NET_RCTL_BSIZE_2048 << 16)

; TCTL:EN(发包) | PSP(短包补零) | CT=0x10(碰撞阈值) | COLD=0x40(碰撞延时)
NET_TCTL_EN         equ 0x00000002
NET_TCTL_PSP        equ 0x00000008
NET_TCTL_CT         equ 0x00000100       ; 0x10 << 4
NET_TCTL_COLD       equ 0x00040000       ; 0x40 << 12
NET_TCTL_VAL        equ NET_TCTL_EN | NET_TCTL_PSP | NET_TCTL_CT | NET_TCTL_COLD

; 描述符:legacy 格式,每项 16 字节
NET_RX_DESC     equ 8                    ; 8 项 × 16 B = 128 B(一页够)
NET_TX_DESC     equ 8
NET_DESC_SIZE   equ 16
NET_BUF_SIZE    equ 2048                 ; 每个 RX 缓冲 2 KiB

; TX 描述符命令位(legacy)
NET_TXD_CMD_EOP  equ 0x01                ; End Of Packet
NET_TXD_CMD_IFCS equ 0x02                ; Insert FCS(CRC)
NET_TXD_CMD_RS   equ 0x08                ; Report Status(硬件写完置 DD)

; ---------------------------------------------------------------------------
;  5. 以太网 / ARP
; ---------------------------------------------------------------------------
NET_ETYPE_IP   equ 0x0800                ; 以太网类型:IPv4(内存里按小端放,见 NET_W_*)
NET_ETYPE_ARP  equ 0x0806                ; 以太网类型:ARP
; 帧里直接按 word 比较时的字节序(0x0800 存进去是 00 08 -> word 0x0008)
NET_W_IP       equ 0x0008
NET_W_ARP      equ 0x0608

NET_ETH_HDR_SIZE   equ 14                ; 以太网头:目的 MAC 6 + 源 MAC 6 + 类型 2
NET_ARP_HDR_SIZE   equ 28                ; ARP 头(以太网/IPv4 场景)
NET_ARP_OP_REQUEST equ 1
NET_ARP_OP_REPLY   equ 2
NET_ARP_HTYPE_ETH  equ 1
NET_ARP_PTYPE_IP   equ 0x0800
NET_ARP_CACHE_SIZE equ 4                 ; ARP 缓存表项数(与 net.asm 的 net_arp_tab 一致)
NET_ARP_ENTRY_SIZE equ 16                ; 每项:IP 4 + MAC 6 + 填充 2 + 有效标记 4

; ---------------------------------------------------------------------------
;  6. IPv4 / ICMP
; ---------------------------------------------------------------------------
NET_IP_ICMP    equ 1
NET_IP_TCP     equ 6
NET_IP_UDP     equ 17
NET_IP_HDR_SIZE      equ 20              ; 不含选项的 IPv4 头(本栈不处理选项)
NET_IP_BROADCAST     equ 0xFFFFFFFF      ; 255.255.255.255(内存序)
NET_IP_TTL_DEFAULT   equ 64

NET_ICMP_TYPE_ECHO_REPLY   equ 0
NET_ICMP_TYPE_ECHO_REQUEST equ 8
NET_ICMP_ID    equ 0x4B4B                ; 本栈 ping 的标识(KKKK)

; ---------------------------------------------------------------------------
;  7. UDP / DHCP / DNS
; ---------------------------------------------------------------------------
NET_UDP_HDR_SIZE  equ 8
NET_UDP_PORT_DHCP_SERVER equ 67
NET_UDP_PORT_DHCP_CLIENT equ 68
NET_UDP_PORT_DNS         equ 53
NET_UDP_DNS_LOCAL_PORT   equ 0x4B00      ; 本栈 DNS 查询源端口
NET_UDP_MAX_PAYLOAD      equ 1472        ; 以太网 MTU 1500 - IP 20 - UDP 8

; DHCP(RFC 2131)常量
NET_DHCP_MAGIC      equ 0x63538263       ; magic cookie 63 82 53 63(内存序)
NET_DHCP_FLAG_BCAST equ 0x8000           ; flags:期望广播应答(大端存放)
NET_DHCP_OPT_SUBNET_MASK equ 1
NET_DHCP_OPT_ROUTER      equ 3
NET_DHCP_OPT_DNS         equ 6
NET_DHCP_OPT_MSG_TYPE    equ 53
NET_DHCP_OPT_SERVER_ID   equ 54
NET_DHCP_OPT_PARAM_LIST  equ 55
NET_DHCP_OPT_END         equ 255
NET_DHCP_TYPE_DISCOVER   equ 1
NET_DHCP_TYPE_REQUEST    equ 3
NET_DHCP_HDR_FIXED       equ 236         ; 固定字段长度(到 magic 为止)

; DNS(RFC 1035)常量
NET_DNS_ID          equ 0x4B4B           ; 查询 ID(与 ICMP 复用同一组,好认)
NET_DNS_FLAG_RD     equ 0x0100           ; 递归查询期望(flags 字段)
NET_DNS_QTYPE_A      equ 1
NET_DNS_QCLASS_IN    equ 1
NET_DNS_HDR_SIZE     equ 12              ; ID 2 + flags 2 + QD 2 + AN 2 + NS 2 + AR 2
NET_DNS_RR_TYPE_A    equ 1
NET_DNS_RR_CLASS_IN  equ 1
NET_DNS_MAX_ANSWER   equ 512             ; 答案缓冲上限

; ---------------------------------------------------------------------------
;  8. TCP(本栈是“客户端”实现:主动握手/收发/关闭,无重传)
; ---------------------------------------------------------------------------
NET_TCP_HDR_SIZE  equ 20
NET_TCP_MSS       equ 1460               ; IP 1500 - IP 20 - TCP 20
TCP_WIN           equ 4096               ; 通告窗口(本栈接收上限)
TCP_RX_PAGES      equ 64                 ; TCP 接收缓冲页数(64 × 4096 = 256 KiB)
TCP_RX_CAP        equ TCP_RX_PAGES * 4096 ; 大一统接收缓冲上限(动态分配)
TCP_RX_SMALL_CAP  equ 16384              ; 分配失败时的静态回退缓冲上限
TCP_SRC_PORT      equ 0x4B00             ; 本地端口基数(实际会轮转,见 tcp_connect)
NET_TCP_PORT_HTTP equ 80
TCP_FLAG_FIN      equ 0x01
TCP_FLAG_SYN      equ 0x02
TCP_FLAG_RST      equ 0x04
TCP_FLAG_PSH      equ 0x08
TCP_FLAG_ACK      equ 0x10
TCP_FLAG_URG      equ 0x20

; ---------------------------------------------------------------------------
;  9. HTTP / 文本浏览器
; ---------------------------------------------------------------------------
HTTP_REQ_MAX     equ 512                 ; HTTP 请求串上限
HTTP_MAX_LINKS   equ 16                  ; 渲染时收集的链接数上限(<a href>)
HTTP_LINK_SIZE   equ 96                  ; 每条链接(含相对路径)的存储长度
HTTP_INPUT_NAME_MAX equ 24               ; <input name=> 的最大长度(含结尾 0)
HTTP_INPUT_VAL_MAX  equ 48               ; <input value=> 的最大长度(含结尾 0)
HTTP_FORM_ACTION_MAX equ 192             ; <form action=> 的最大长度(含结尾 0)
HTTP_SUBMIT_URL_MAX equ 512              ; 拼好的提交 URL 上限

; 渲染器给每个可见标记记一个种类(view.asm 用它决定 Enter 干什么)
HTTP_MARKER_LINK   equ 0
HTTP_MARKER_INPUT  equ 1
HTTP_MARKER_SUBMIT equ 2
HTTP_MSG_REDIRECT equ 302                ; 3xx 重定向(本栈跟 301/302/303/307 里的 302)
