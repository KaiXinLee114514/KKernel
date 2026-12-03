; ============================================================================
;  KKernel — 网卡驱动:Intel e1000(82540EM,QEMU 默认 NIC)
;
;  ── 这是在解决什么问题 ──
;  32 位 KKernel 一直没有网络。加网络栈的第一步不是协议,是"能收发包的
;  网卡驱动"。选 e1000 的理由很实际:QEMU 的默认 user 网络就是 82540EM,
;  不用改任何 QEMU 命令行(测试脚本里也没有 -nic),docs/pci.md 里写的
;  设备清单里就有 00:03.0 8086:100E。
;
;  ── e1000 是什么脾气 ──
;  · 寄存器全在 BAR0 的 MMIO 窗口里(128 KiB),不是 I/O 端口;
;  · 收发包靠两个"描述符环"(RX/TX 各 8 项,每项 16 字节):把描述符的
;    物理地址写进 RDBAL/TDBAL,数据缓冲的物理地址写进描述符自身;
;  · 收发都能中断,但我们的 IDT 还没有给网卡装门 —— 所以全部轮询:
;    RX 看描述符 status 的 DD 位,TX 也看 DD 表示"硬件发完了";
;  · 想 DMA 必须打开 PCI 命令寄存器的 Bus Master 位,不然描述符写了
;    硬件也读不到(和控制台调试时踩过的坑同一个道理)。
;
;  ── MMIO 映射 ──
;  分页只恒等映射了低 ident 段 + VBE LFB 的窗口;BAR0 通常在 0xFE... 那种
;  高位物理地址,不映射直接访问就是 #PF。所以用 paging_map 把 BAR0 的
;  128 KiB 窗口映射到自选的虚拟地址 0xD0000000,并带 PCD|PWT(设备寄存器
;  不能进 cache,也不该 write-back)。
;
;  ── 本文件现在做到哪一步(M1) ──
;  · PCI 上找 8086:100E / 100F / 10D3(只扫 bus 0)
;  · 开内存译码 + Bus Master;BAR0 → 0xD0000000
;  · 读 MAC(RAL0/RAH0)与 link 状态(STATUS.LU)
;  · 建 RX/TX 描述符环(RX 8 × 2 KiB 缓冲),shell 命令 net 看状态
;  · 轮询收发接口 net_send / net_recv 已写好,M2(ARP)直接调用
;  中断不用:IDT 里没有对应门;等以后要了再补。
; ============================================================================

; ---- PCI 身份 ----
NET_PCI_VENDOR_INTEL equ 0x8086
NET_PCI_DEV_82540EM  equ 0x100E         ; QEMU 默认(-device e1000 就是它)
NET_PCI_DEV_82545EM  equ 0x100F
NET_PCI_DEV_82574L   equ 0x10D3

; ---- MMIO 虚拟窗口 ----
NET_MMIO_VIRT   equ 0xD0000000          ; 自选虚地址(内核没占这块)
NET_MMIO_PAGES  equ 32                  ; 128 KiB = 32 × 4 KiB
; 页表标志:P | RW | PWT | PCD(设备寄存器:可写、不缓存)
NET_MMIO_FLAGS  equ 0x1B

; ---- e1000 寄存器偏移(相对 BAR0) ----
E1000_CTRL      equ 0x0000
E1000_STATUS    equ 0x0008
E1000_ICR       equ 0x00C0
E1000_IMC       equ 0x00D8
E1000_RCTL      equ 0x0100
E1000_TCTL      equ 0x0400
E1000_TIPG      equ 0x0410
E1000_RDBAL     equ 0x2800
E1000_RDBAH     equ 0x2804
E1000_RDLEN     equ 0x2808
E1000_RDH       equ 0x2810
E1000_RDT       equ 0x2818
E1000_TDBAL     equ 0x3800
E1000_TDBAH     equ 0x3804
E1000_TDLEN     equ 0x3808
E1000_TDH       equ 0x3810
E1000_TDT       equ 0x3818
E1000_RAL0      equ 0x5400
E1000_RAH0      equ 0x5404

; ---- CTRL 位 ----
E1000_CTRL_SLU  equ 0x00000040          ; Set Link Up

; ---- RX/TX 描述符环 ----
NET_RX_DESC     equ 8                   ; 8 项 × 16 字节 = 128 字节(一页够)
NET_TX_DESC     equ 8
NET_BUF_SIZE    equ 2048                ; 每个 RX 缓冲 2 KiB

; ---- TX 描述符命令位(legacy 描述符) ----
NET_TXD_CMD_EOP  equ 0x01               ; End Of Packet
NET_TXD_CMD_IFCS equ 0x02               ; Insert FCS(CRC)
NET_TXD_CMD_RS   equ 0x08               ; Report Status(置位后硬件写 DD)

; ---------------------------------------------------------------------------
;  net_init:开机时调(kmain 在 pci_scan 之后)
;  没找到网卡只打一行提示,不停机 —— 没网卡也该能进 shell。
; ---------------------------------------------------------------------------
net_init:
    pushad
    mov dword [net_present], 0

    ; ---- 在 bus 0 上逐个 slot/func 找 e1000 ----
    mov dword [net_scan_slot], 0
.slot:
    mov dword [net_scan_func], 0
.func:
    mov eax, 0                          ; bus 0
    mov ebx, [net_scan_slot]
    mov ecx, [net_scan_func]
    xor edx, edx                        ; offset 0 = vendor + device
    call pci_mk_addr
    call pci_read32
    cmp ax, NET_PCI_VENDOR_INTEL
    jne .next
    mov edx, eax
    shr edx, 16                         ; device id
    cmp dx, NET_PCI_DEV_82540EM
    je .found
    cmp dx, NET_PCI_DEV_82545EM
    je .found
    cmp dx, NET_PCI_DEV_82574L
    je .found
.next:
    inc dword [net_scan_func]
    cmp dword [net_scan_func], 8
    jb .func
    inc dword [net_scan_slot]
    cmp dword [net_scan_slot], 32
    jb .slot

    ; ---- 没找到:打一行,安静退出 ----
    mov al, COL_NORMAL
    call term_set_color
    mov esi, net_msg_absent
    call term_print
    popad
    ret

.found:
    mov dword [net_present], 1

    ; ---- 记住这台设备,开内存译码 + Bus Master ----
    mov byte [pci_bus], 0
    mov eax, [net_scan_slot]
    mov [pci_slot], al
    mov eax, [net_scan_func]
    mov [pci_func], al
    call pci_cur_enable

    ; ---- 读 BAR0(内存 BAR,低 4 位是标志;e1000 BAR0 = 128 KiB) ----
    mov dl, PCI_R_BAR0
    call pci_cur_read
    and eax, 0xFFFE0000                 ; 128 KiB 对齐
    mov [net_bar], eax
    test eax, eax
    jz .nomem

    ; ---- 把 128 KiB MMIO 映射到 0xD0000000 ----
    mov dword [net_map_i], 0
.map_loop:
    mov eax, NET_MMIO_VIRT
    mov ebx, [net_map_i]
    shl ebx, 12
    add eax, ebx                        ; 虚拟地址
    mov ecx, [net_map_i]
    shl ecx, 12
    mov ebx, [net_bar]
    add ebx, ecx                        ; 物理地址
    mov ecx, NET_MMIO_FLAGS
    call paging_map
    jc .nomem
    inc dword [net_map_i]
    cmp dword [net_map_i], NET_MMIO_PAGES
    jb .map_loop

    ; ---- 关中断(全部轮询),读 ICR 清掉挂起位 ----
    mov edx, E1000_IMC
    mov eax, 0xFFFFFFFF
    call net_write
    mov edx, E1000_ICR
    call net_read

    ; ---- CTRL.SLU:让 link 起来 ----
    mov edx, E1000_CTRL
    call net_read
    or eax, E1000_CTRL_SLU
    call net_write

    ; ---- 读 MAC(RAL0 = 低 4 字节,RAH0 = 高 2 字节) ----
    mov edx, E1000_RAL0
    call net_read
    mov [net_mac_lo], eax
    mov ebx, eax
    mov [net_mac_bytes], bl             ; MAC[0]
    shr eax, 8
    mov [net_mac_bytes + 1], al         ; MAC[1]
    shr eax, 8
    mov [net_mac_bytes + 2], al         ; MAC[2]
    shr eax, 8
    mov [net_mac_bytes + 3], al         ; MAC[3]
    mov edx, E1000_RAH0
    call net_read
    mov [net_mac_hi], eax
    mov [net_mac_bytes + 4], al         ; MAC[4]
    shr eax, 8
    mov [net_mac_bytes + 5], al         ; MAC[5]
    mov eax, [net_mac_hi]
    test eax, eax
    jnz .mac_ok
    ; RAH0 全 0(EEPROM 还没加载):MAC 读不出来也继续,ARP 阶段会再报
.mac_ok:

    ; ---- 读 link 状态(STATUS bit1 = LU) ----
    mov edx, E1000_STATUS
    call net_read
    mov [net_status], eax
    and eax, 0x00000002
    mov [net_link], eax

    ; ---- 分配描述符环 + 缓冲 ----
    call pmem_alloc                     ; RX 描述符环:1 页
    test eax, eax
    jz .nomem
    mov [net_rx_desc], eax
    call pmem_alloc                     ; TX 描述符环:1 页
    test eax, eax
    jz .nomem
    mov [net_tx_desc], eax
    mov ecx, 4                          ; RX 数据缓冲:4 页 = 8 × 2 KiB
    call pmem_alloc_pages
    test eax, eax
    jz .nomem
    mov [net_rx_buf], eax
    call pmem_alloc                     ; TX 数据缓冲:1 页(单包发送足够)
    test eax, eax
    jz .nomem
    mov [net_tx_buf], eax

    ; ---- 两个环先清零 ----
    mov edi, [net_rx_desc]
    xor eax, eax
    mov ecx, 1024
    rep stosd
    mov edi, [net_tx_desc]
    xor eax, eax
    mov ecx, 1024
    rep stosd

    ; ---- RX 描述符:每项指向各自的 2 KiB 缓冲 ----
    xor ecx, ecx
.rx_init:
    mov eax, ecx
    shl eax, 11                         ; i × 2048
    add eax, [net_rx_buf]
    mov edi, ecx
    shl edi, 4                          ; i × 16
    add edi, [net_rx_desc]
    mov [edi], eax                      ; 缓冲物理地址(低 32 位)
    inc ecx
    cmp ecx, NET_RX_DESC
    jb .rx_init

    ; ---- 编程 RX 环寄存器 ----
    mov edx, E1000_RDBAL
    mov eax, [net_rx_desc]
    call net_write
    mov edx, E1000_RDBAH
    xor eax, eax
    call net_write
    mov edx, E1000_RDLEN
    mov eax, NET_RX_DESC * 16
    call net_write
    mov edx, E1000_RDH
    xor eax, eax
    call net_write
    mov edx, E1000_RDT
    mov eax, NET_RX_DESC - 1            ; 尾 = 最后一项(硬件的"最后一格")
    call net_write

    ; ---- 编程 TX 环寄存器 ----
    mov edx, E1000_TDBAL
    mov eax, [net_tx_desc]
    call net_write
    mov edx, E1000_TDBAH
    xor eax, eax
    call net_write
    mov edx, E1000_TDLEN
    mov eax, NET_TX_DESC * 16
    call net_write
    mov edx, E1000_TDH
    xor eax, eax
    call net_write
    mov edx, E1000_TDT
    xor eax, eax
    call net_write
    mov edx, E1000_TIPG
    mov eax, 0x0060200A                 ; IPGT=10 IPGR1=8 IPGR2=6
    call net_write

    ; ---- 开 RX/TX ----
    ; RCTL:EN | BAM(收广播) | SECRC(硬件剥 CRC) | BSIZE=2048(2<<16)
    mov edx, E1000_RCTL
    mov eax, 0x04028002
    call net_write
    ; TCTL:EN | PSP(填充到 64 字节) | CT=0x10 | COLD=0x40
    mov edx, E1000_TCTL
    mov eax, 0x0004010A
    call net_write

    ; ---- 报到 ----
    mov al, COL_HEADER
    call term_set_color
    mov esi, net_msg_found
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    mov eax, [net_scan_slot]
    call term_print_dec
    mov esi, net_msg_dot
    call term_print
    mov eax, [net_scan_func]
    call term_print_dec
    mov al, 10
    call term_putc

    mov esi, net_msg_bar
    call term_print
    mov eax, [net_bar]
    call term_print_hex
    mov esi, net_msg_arrow
    call term_print
    mov eax, NET_MMIO_VIRT
    call term_print_hex

    mov esi, net_msg_mac
    call term_print
    call net_print_mac

    cmp dword [net_link], 0
    je .link_down
    mov esi, net_msg_link_up
    jmp .link_done
.link_down:
    mov esi, net_msg_link_down
.link_done:
    call term_print
    popad
    ret

.nomem:
    mov dword [net_present], 0
    mov al, COL_ERR
    call term_set_color
    mov esi, net_msg_nomem
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  net_read / net_write:edx = 寄存器偏移(相对 BAR0),读/写 32 位
;  net_read → eax = 值;两者都保留 edx,方便连着读写
; ---------------------------------------------------------------------------
net_read:
    push edx
    add edx, [net_mmio]
    mov eax, [edx]
    pop edx
    ret

net_write:
    push edx
    add edx, [net_mmio]
    mov [edx], eax
    pop edx
    ret

; ---------------------------------------------------------------------------
;  net_print_mac:打印 6 字节 MAC,格式 xx:xx:xx:xx:xx:xx
; ---------------------------------------------------------------------------
net_print_mac:
    pushad
    mov dword [net_mac_i], 0
.loop:
    mov ecx, [net_mac_i]
    movzx eax, byte [net_mac_bytes + ecx]
    call net_puthex8
    inc dword [net_mac_i]
    cmp dword [net_mac_i], 6
    jae .done
    mov al, ':'
    call term_putc
    jmp .loop
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  net_puthex8:al 的低 8 位按两个大写十六进制字符打出
; ---------------------------------------------------------------------------
net_puthex8:
    push eax
    push ebx
    mov ebx, eax
    shr eax, 4
    and eax, 0x0F
    call .digit
    mov eax, ebx
    and eax, 0x0F
    call .digit
    pop ebx
    pop eax
    ret
.digit:
    cmp al, 10
    jb .num
    add al, 'A' - 10
    jmp .emit
.num:
    add al, '0'
.emit:
    call term_putc
    ret

; ---------------------------------------------------------------------------
;  net_send:发一个以太网帧(轮询等硬件发完)
;    esi = 帧数据指针,ecx = 帧长度(≤ 1518)
;    返回 eax = 0 成功 / 1 失败(没网卡、太长、硬件超时)
;  简化:只有一个 TX 缓冲,同一时间只发一帧(调用的协议栈也是串行的)。
; ---------------------------------------------------------------------------
net_send:
    pushad
    cmp dword [net_present], 0
    je .fail
    cmp ecx, 1518
    ja .fail
    mov [ns_len], ecx
    mov [ns_buf], esi

    ; 当前 TX 描述符下标
    mov eax, [net_tx_cur]
    mov [ns_idx], eax
    mov edx, eax
    shl edx, 4
    add edx, [net_tx_desc]
    mov [ns_desc], edx

    ; 填描述符:缓冲地址(物理=虚拟)、长度、命令
    mov eax, [net_tx_buf]
    mov [edx], eax
    mov dword [edx + 4], 0
    mov eax, [ns_len]
    mov [edx + 8], ax
    mov byte [edx + 12], 0              ; status 清 0
    mov byte [edx + 11], NET_TXD_CMD_EOP | NET_TXD_CMD_IFCS | NET_TXD_CMD_RS

    ; 把帧拷进 TX 缓冲
    mov edi, [net_tx_buf]
    mov esi, [ns_buf]
    mov ecx, [ns_len]
    rep movsb

    ; 通知硬件:尾指针 = 下一格
    mov eax, [ns_idx]
    inc eax
    and eax, NET_TX_DESC - 1
    mov edx, E1000_TDT
    call net_write

    ; 轮询 DD(硬件发完才置位)
    mov ecx, 10000000
.poll:
    mov edx, [ns_desc]
    test byte [edx + 12], 1
    jnz .ok
    dec ecx
    jnz .poll
    mov dword [net_tx_err], 1
    jmp .fail_reported
.ok:
    inc dword [net_tx_cnt]
    mov eax, [ns_idx]
    inc eax
    and eax, NET_TX_DESC - 1
    mov [net_tx_cur], eax
    popad
    xor eax, eax
    ret
.fail_reported:
.fail:
    popad
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
;  net_recv:取一个收到的帧(轮询)
;    esi = 接收缓冲指针,ecx = 缓冲大小
;    返回 eax = 帧长度(0 = 暂时没有帧)
; ---------------------------------------------------------------------------
net_recv:
    pushad
    cmp dword [net_present], 0
    je .none
    mov [nr_dest], esi
    mov [nr_max], ecx

    mov eax, [net_rx_cur]
    mov [nr_idx], eax
    mov edx, eax
    shl edx, 4
    add edx, [net_rx_desc]
    mov [nr_desc], edx

    ; 描述符 status 的 DD 位 = 硬件填好了这一格
    test byte [edx + 12], 1
    jz .none

    movzx eax, word [edx + 8]           ; 帧长度(硬件填)
    mov [nr_len], eax
    cmp eax, [nr_max]
    jbe .copy
    mov eax, [nr_max]
    mov [nr_len], eax
.copy:
    mov esi, [nr_desc]
    mov esi, [esi]                      ; 描述符里的缓冲物理地址
    mov edi, [nr_dest]
    mov ecx, [nr_len]
    rep movsb

    ; 归还描述符:清状态,尾指针后移
    mov edx, [nr_desc]
    mov byte [edx + 12], 0
    mov byte [edx + 11], 0
    mov eax, [nr_idx]
    inc eax
    and eax, NET_RX_DESC - 1
    mov edx, E1000_RDT
    call net_write

    mov eax, [nr_idx]
    inc eax
    and eax, NET_RX_DESC - 1
    mov [net_rx_cur], eax
    inc dword [net_rx_cnt]
    popad
    mov eax, [nr_len]
    ret
.none:
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  net_print_info:打印网卡详情(shell 命令 net 用)
; ---------------------------------------------------------------------------
net_print_info:
    pushad
    cmp dword [net_present], 0
    je .absent

    mov al, COL_HEADER
    call term_set_color
    mov esi, net_msg_info_head
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    mov eax, [net_scan_slot]
    call term_print_dec
    mov esi, net_msg_dot
    call term_print
    mov eax, [net_scan_func]
    call term_print_dec
    mov al, 10
    call term_putc

    mov esi, net_msg_bar
    call term_print
    mov eax, [net_bar]
    call term_print_hex
    mov esi, net_msg_arrow
    call term_print
    mov eax, NET_MMIO_VIRT
    call term_print_hex
    mov al, 10
    call term_putc

    mov esi, net_msg_mac
    call term_print
    call net_print_mac

    cmp dword [net_link], 0
    je .down
    mov esi, net_msg_link_up
    jmp .link_done
.down:
    mov esi, net_msg_link_down
.link_done:
    call term_print

    mov esi, net_msg_ring
    call term_print
    mov eax, [net_rx_desc]
    call term_print_hex
    mov esi, net_msg_ring2
    call term_print
    mov eax, [net_tx_desc]
    call term_print_hex
    mov al, 10
    call term_putc

    mov esi, net_msg_count
    call term_print
    mov eax, [net_rx_cnt]
    call term_print_dec
    mov esi, net_msg_count2
    call term_print
    mov eax, [net_tx_cnt]
    call term_print_dec
    mov al, 10
    call term_putc
    popad
    ret
.absent:
    mov al, COL_ERR
    call term_set_color
    mov esi, net_msg_absent
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_net:shell 命令 net —— 看网卡状态
; ---------------------------------------------------------------------------
cmd_net:
    pushad
    call net_print_info
    popad
    ret


; ---------------------------------------------------------------------------
;  M2:ARP —— 先只会"问网关",用来验证 TX/RX 真的通
;    QEMU 用户网络的网关固定 = 10.0.2.2,本机 IP 暂时写死 10.0.2.15
; ---------------------------------------------------------------------------
NET_ETHERTYPE_IP  equ 0x0800
NET_ETHERTYPE_ARP equ 0x0806

; ---------------------------------------------------------------------------
;  net_print_mac_at:打印 esi 指向的 6 字节 MAC(xx:xx:xx:xx:xx:xx)
; ---------------------------------------------------------------------------
net_print_mac_at:
    pushad
    mov dword [net_mac_i], 0
.loop:
    mov ecx, [net_mac_i]
    movzx eax, byte [esi + ecx]
    call net_puthex8
    inc dword [net_mac_i]
    cmp dword [net_mac_i], 6
    jae .done
    mov al, ':'
    call term_putc
    jmp .loop
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  net_arp_send:广播 ARP request —— "谁是 10.0.2.2?请告诉我"
;    返回 eax = net_send 的返回值(0 成功)
; ---------------------------------------------------------------------------
net_arp_send:
    pushad
    mov edi, net_tx_frame

    ; 以太网头:dst = ff:ff:ff:ff:ff:ff
    mov esi, net_mac_broadcast
    mov ecx, 6
    rep movsb
    ; src = 本机 MAC
    mov esi, net_mac_bytes
    mov ecx, 6
    rep movsb
    ; 类型 = 0x0806(大端)
    mov al, NET_ETHERTYPE_ARP >> 8
    stosb
    mov al, NET_ETHERTYPE_ARP & 0xFF
    stosb

    ; ARP 头:htype=1, ptype=0x0800, hlen=6, plen=4, oper=1(request)
    xor eax, eax
    stosb                               ; htype 高字节
    mov al, 1
    stosb                               ; htype 低字节
    mov al, NET_ETHERTYPE_IP >> 8
    stosb
    mov al, NET_ETHERTYPE_IP & 0xFF
    stosb
    mov al, 6
    stosb                               ; hlen
    mov al, 4
    stosb                               ; plen
    xor eax, eax
    stosb                               ; oper 高字节
    mov al, 1
    stosb                               ; oper 低字节

    ; sha = 本机 MAC
    mov esi, net_mac_bytes
    mov ecx, 6
    rep movsb
    ; spa = 本机 IP
    mov esi, net_our_ip
    mov ecx, 4
    rep movsb
    ; tha = 0(还不知道对方 MAC):6 字节
    xor eax, eax
    stosd
    stosw
    ; tpa = 网关 IP
    mov eax, [net_gw_ip]
    stosd

    mov esi, net_tx_frame
    mov ecx, 42                         ; 14 以太网头 + 28 ARP
    call net_send
    mov [na_send_ret], eax
    popad
    mov eax, [na_send_ret]
    ret

; ---------------------------------------------------------------------------
;  net_arp_poll:轮询等 ARP reply(最多 na_tries 次,失败打印超时)
;    成功:eax=1,并把网关 MAC 存进 net_gw_mac + 打印一行
;    失败:eax=0
; ---------------------------------------------------------------------------
net_arp_poll:
    pushad
    mov dword [na_tries], 200000
.loop:
    mov esi, net_rx_frame
    mov ecx, 1600
    call net_recv
    test eax, eax
    jz .next
    cmp eax, 42
    jb .next
    cmp byte [net_rx_frame + 12], NET_ETHERTYPE_ARP >> 8
    jne .next
    cmp byte [net_rx_frame + 13], NET_ETHERTYPE_ARP & 0xFF
    jne .next
    cmp word [net_rx_frame + 20], 0x0200 ; oper = 2(reply),大端
    jne .next
    mov eax, [net_rx_frame + 28]         ; 发送者 IP
    cmp eax, [net_gw_ip]
    jne .next

    ; 保存网关 MAC
    mov eax, [net_rx_frame + 22]
    mov [net_gw_mac], eax
    mov ax, [net_rx_frame + 26]
    mov [net_gw_mac + 4], ax

    ; 打印 "arp: reply from 10.0.2.2 is xx:xx:..."
    mov al, COL_OK
    call term_set_color
    mov esi, na_msg_reply
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    mov esi, net_gw_ip
    call net_print_ip
    mov esi, na_msg_is
    call term_print
    mov esi, net_gw_mac
    call net_print_mac_at
    mov al, 10
    call term_putc
    popad
    mov eax, 1
    ret
.next:
    dec dword [na_tries]
    jnz .loop
    mov al, COL_ERR
    call term_set_color
    mov esi, na_msg_timeout
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  net_print_ip:打印 esi 指向的 4 字节 IP(a.b.c.d,十进制)
; ---------------------------------------------------------------------------
net_print_ip:
    pushad
    mov dword [net_ip_i], 0
.loop:
    mov ecx, [net_ip_i]
    movzx eax, byte [esi + ecx]
    call term_print_dec
    inc dword [net_ip_i]
    cmp dword [net_ip_i], 4
    jae .done
    mov al, '.'
    call term_putc
    jmp .loop
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_arp:shell 命令 arp —— 问网关要 MAC,看 TX/RX 是否真通
; ---------------------------------------------------------------------------
cmd_arp:
    pushad
    cmp dword [net_present], 0
    je .absent
    mov esi, na_msg_request
    call term_print
    call net_arp_send
    test eax, eax
    jnz .sendfail
    call net_arp_poll
    jmp .stats
.sendfail:
    mov al, COL_ERR
    call term_set_color
    mov esi, na_msg_sendfail
    call term_print
    mov al, COL_NORMAL
    call term_set_color
.stats:
    mov esi, net_msg_count
    call term_print
    mov eax, [net_rx_cnt]
    call term_print_dec
    mov esi, net_msg_count2
    call term_print
    mov eax, [net_tx_cnt]
    call term_print_dec
    mov al, 10
    call term_putc
    popad
    ret
.absent:
    mov al, COL_ERR
    call term_set_color
    mov esi, net_msg_absent
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  数据
; ---------------------------------------------------------------------------

net_present     dd 0
net_scan_slot   dd 0
net_scan_func   dd 0
net_map_i       dd 0
net_bar         dd 0
net_mmio        dd NET_MMIO_VIRT
net_mac_lo      dd 0
net_mac_hi      dd 0
net_mac_bytes   db 0, 0, 0, 0, 0, 0
net_mac_i       dd 0
net_status      dd 0
net_link        dd 0
net_rx_desc     dd 0
net_tx_desc     dd 0
net_rx_buf      dd 0
net_tx_buf      dd 0
net_rx_cur      dd 0
net_tx_cur      dd 0
net_rx_cnt      dd 0
net_tx_cnt      dd 0
net_tx_err      dd 0
ns_len          dd 0
ns_buf          dd 0
ns_idx          dd 0
ns_desc         dd 0
nr_dest         dd 0
nr_max          dd 0
nr_len          dd 0
nr_idx          dd 0
nr_desc         dd 0

net_msg_absent   db 'net: no e1000 NIC found (network disabled)', 10, 0
net_msg_nomem    db 'net: out of pages while setting up (network disabled)', 10, 0
net_msg_found    db 'net: e1000 at 0:', 0
net_msg_info_head db 'net: e1000 at 0:', 0
net_msg_dot      db '.', 0
net_msg_bar      db '  bar0=', 0
net_msg_arrow    db ' -> ', 0
net_msg_mac      db '  mac=', 0
net_msg_link_up  db '  link=up', 10, 0
net_msg_link_down db '  link=down', 10, 0
net_msg_ring     db '  rx ring @', 0
net_msg_ring2    db '  tx ring @', 0
net_msg_count    db '  rx pkts=', 0
net_msg_count2   db '  tx pkts=', 0

; ---- M2:ARP 用到的数据 ----
net_our_ip       db 10, 0, 2, 15
net_gw_ip        db 10, 0, 2, 2
net_gw_mac       db 0, 0, 0, 0, 0, 0
net_mac_broadcast db 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF
net_ip_i         dd 0
na_tries         dd 0
na_send_ret      dd 0
net_tx_frame     times 1600 db 0
net_rx_frame     times 1600 db 0

na_msg_request   db 'arp: who has 10.0.2.2? tell 10.0.2.15 ', 10, 0
na_msg_reply     db 'arp: reply from ', 0
na_msg_is        db ' is ', 0
na_msg_timeout   db 'arp: no reply (network is down?)', 10, 0
na_msg_sendfail  db 'arp: send failed', 10, 0
