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
;  net_print_mac_at:esi=MAC 指针 -> 打印 6 字节 MAC(xx:xx:xx:xx:xx:xx)
; ---------------------------------------------------------------------------
net_print_mac_at:
    pushad
    mov [npma_ptr], esi
    mov dword [net_mac_i], 0
.loop:
    mov ecx, [net_mac_i]
    mov esi, [npma_ptr]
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
;  net_print_ip:esi=4 字节 IP 指针 -> 打印 a.b.c.d
; ---------------------------------------------------------------------------
net_print_ip:
    pushad
    mov [npi_ptr], esi
    mov dword [net_mac_i], 0
.loop:
    mov ecx, [net_mac_i]
    mov esi, [npi_ptr]
    movzx eax, byte [esi + ecx]
    call term_print_dec
    inc dword [net_mac_i]
    cmp dword [net_mac_i], 4
    jae .done
    mov al, '.'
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

    ; 归还描述符:清状态,把 RDT 指到刚消费的这一格
    ;   e1000 的 RDT 语义:指向"软件已还给硬件的最后一格",硬件只能填 RDH..RDT-1;
    ;   归还第 i 格要写 RDT=i —— 写成 i+1 会让环卡死(踩过:只能收到第一帧)
    mov edx, [nr_desc]
    mov byte [edx + 12], 0
    mov byte [edx + 11], 0
    mov eax, [nr_idx]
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
;  M3:ARP 缓存 + IPv4 + ICMP(ping) —— 让 shell 能 ping 通 QEMU 用户网络的网关
;    QEMU 用户网络固定约定:网关 10.0.2.2、DNS 10.0.2.3,本机先写死 10.0.2.15
; ---------------------------------------------------------------------------
NET_ETYPE_IP   equ 0x0800
NET_ETYPE_ARP  equ 0x0806
NET_IP_ICMP    equ 1
NET_IP_UDP     equ 17
NET_IP_TCP     equ 6

; 以太网类型在内存里是小端:0x0800 -> word 0x0008,0x0806 -> word 0x0608
NET_W_IP       equ 0x0008
NET_W_ARP      equ 0x0608

; ---------------------------------------------------------------------------
;  net_checksum:esi=数据,ecx=字节数 -> eax=16 位反码校验和(已按协议取反)
; ---------------------------------------------------------------------------
net_checksum:
    pushad
    xor ebx, ebx
.loop:
    cmp ecx, 2
    jb .tail
    movzx eax, word [esi]
    add ebx, eax
    add esi, 2
    sub ecx, 2
    jmp .loop
.tail:
    test ecx, ecx
    jz .fold
    movzx eax, byte [esi]
    shl eax, 8
    add ebx, eax
.fold:
    mov eax, ebx
.fold2:
    mov ecx, eax
    shr ecx, 16
    jz .done
    and eax, 0xFFFF
    add eax, ecx
    jmp .fold2
.done:
    not eax
    and eax, 0xFFFF
    mov [ntc_sum], eax
    popad
    mov eax, [ntc_sum]
    ret

; ---------------------------------------------------------------------------
;  net_arp_lookup:eax=IP -> eax=ARP 表项指针(0 = 没有)
; ---------------------------------------------------------------------------
net_arp_lookup:
    pushad
    mov [nal_ip], eax
    xor ecx, ecx
    mov esi, net_arp_tab
.loop:
    cmp ecx, [net_arp_used]
    jae .miss
    mov eax, [esi]
    cmp eax, [nal_ip]
    je .hit
    add esi, 16
    inc ecx
    jmp .loop
.hit:
    mov [nal_ret], esi
    popad
    mov eax, [nal_ret]
    ret
.miss:
    mov dword [nal_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  net_arp_learn:eax=IP,edx=MAC 指针 -> eax=1 成功 / 0 表满
; ---------------------------------------------------------------------------
net_arp_learn:
    pushad
    mov [nal_ip], eax
    mov [nal_mac], edx
    mov eax, [nal_ip]
    call net_arp_lookup
    test eax, eax
    jz .new
    mov edi, eax
    jmp .store
.new:
    cmp dword [net_arp_used], 4
    jae .full
    mov edi, net_arp_tab
    mov ecx, [net_arp_used]
    shl ecx, 4
    add edi, ecx
    inc dword [net_arp_used]
.store:
    mov eax, [nal_ip]
    mov [edi], eax
    mov esi, [nal_mac]
    mov eax, [esi]
    mov [edi + 4], eax
    mov ax, [esi + 4]
    mov [edi + 8], ax
    mov dword [edi + 12], 1
    mov dword [nal_ret], 1
    popad
    mov eax, [nal_ret]
    ret
.full:
    mov dword [nal_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  net_arp_send:eax=目标 IP -> 广播 ARP request;返回 eax=net_send 结果(0 成功)
; ---------------------------------------------------------------------------
net_arp_send:
    pushad
    mov [na_target], eax
    mov edi, net_tx_frame
    mov esi, net_mac_broadcast
    mov ecx, 6
    rep movsb
    mov esi, net_mac_bytes
    mov ecx, 6
    rep movsb
    mov al, NET_ETYPE_ARP >> 8
    stosb
    mov al, NET_ETYPE_ARP & 0xFF
    stosb
    xor eax, eax
    stosb
    mov al, 1
    stosb
    mov al, NET_ETYPE_IP >> 8
    stosb
    mov al, NET_ETYPE_IP & 0xFF
    stosb
    mov al, 6
    stosb
    mov al, 4
    stosb
    xor eax, eax
    stosb
    mov al, 1
    stosb
    mov esi, net_mac_bytes
    mov ecx, 6
    rep movsb
    mov esi, net_our_ip
    mov ecx, 4
    rep movsb
    xor eax, eax
    stosd
    stosw
    mov eax, [na_target]
    stosd
    mov esi, net_tx_frame
    mov ecx, 42
    call net_send
    mov [na_ret], eax
    popad
    mov eax, [na_ret]
    ret

; ---------------------------------------------------------------------------
;  net_arp_reply:esi=收到的 ARP 帧 -> 如果是问本机 IP 的,回一个 reply
; ---------------------------------------------------------------------------
net_arp_reply:
    pushad
    mov [nar_frame], esi
    cmp word [esi + 20], 0x0100        ; oper=1(大端 00 01 -> word 0x0100)
    jne .out
    mov eax, [esi + 38]                ; tpa
    cmp eax, [net_our_ip]
    jne .out
    ; 以太网头:dst = 请求方 sha,src = 本机 mac,类型 0x0806
    mov edi, net_tx_frame
    mov eax, [esi + 22]
    mov [edi], eax
    mov ax, [esi + 26]
    mov [edi + 4], ax
    mov eax, [net_mac_bytes]
    mov [edi + 6], eax
    mov ax, [net_mac_bytes + 4]
    mov [edi + 10], ax
    mov byte [edi + 12], NET_ETYPE_ARP >> 8
    mov byte [edi + 13], NET_ETYPE_ARP & 0xFF
    ; ARP 头
    xor eax, eax
    mov byte [edi + 14], al
    mov byte [edi + 15], 1
    mov byte [edi + 16], NET_ETYPE_IP >> 8
    mov byte [edi + 17], NET_ETYPE_IP & 0xFF
    mov byte [edi + 18], 6
    mov byte [edi + 19], 4
    mov byte [edi + 20], 0
    mov byte [edi + 21], 2             ; oper=2(reply)
    ; sha/spa = 本机 mac / ip
    mov eax, [net_mac_bytes]
    mov [edi + 22], eax
    mov ax, [net_mac_bytes + 4]
    mov [edi + 26], ax
    mov eax, [net_our_ip]
    mov [edi + 28], eax
    ; tha/tpa = 请求方 sha / spa
    mov esi, [nar_frame]
    mov eax, [esi + 22]
    mov [edi + 32], eax
    mov ax, [esi + 26]
    mov [edi + 36], ax
    mov eax, [esi + 28]
    mov [edi + 38], eax
    mov esi, net_tx_frame
    mov ecx, 42
    call net_send
.out:
    popad
    ret

; ---------------------------------------------------------------------------
;  net_arp_handle:esi=ARP 帧 -> 学习 reply / 应答 request
; ---------------------------------------------------------------------------
net_arp_handle:
    pushad
    cmp word [esi + 20], 0x0200        ; oper=2(reply)
    jne .maybe_req
    mov eax, [esi + 28]                ; sender ip
    lea edx, [esi + 22]                ; sender mac
    call net_arp_learn
.maybe_req:
    call net_arp_reply
    popad
    ret

; ---------------------------------------------------------------------------
;  net_arp_resolve:eax=目标 IP -> eax=MAC 指针(表项+4),0=解析失败
;    先查缓存;没有就发 ARP request 并轮询等 reply
; ---------------------------------------------------------------------------
net_arp_resolve:
    pushad
    mov [nar_ip], eax
    call net_arp_lookup
    test eax, eax
    jnz .hit
    mov eax, [nar_ip]
    call net_arp_send
    mov dword [nar_tries], 100000
.loop:
    call net_poll_frame
    mov eax, [nar_ip]
    call net_arp_lookup
    test eax, eax
    jnz .hit
    dec dword [nar_tries]
    jnz .loop
    mov dword [nar_ret], 0
    popad
    xor eax, eax
    ret
.hit:
    mov [nar_ret], eax
    popad
    mov eax, [nar_ret]
    add eax, 4
    ret

; ---------------------------------------------------------------------------
;  net_ip_send:payload=esi,len=ecx,proto=dl,dst ip=ebx -> eax=0 成功/1 失败
; ---------------------------------------------------------------------------
net_ip_send:
    pushad
    mov [nis_payload], esi
    mov [nis_len], ecx
    mov [nis_proto], edx
    mov [nis_dst], ebx
    cmp ecx, 1480
    ja .fail
    mov eax, [nis_dst]
    call net_arp_resolve
    test eax, eax
    jz .fail
    mov [nis_mac], eax
    ; 以太网头
    mov edi, net_tx_frame
    mov esi, [nis_mac]
    mov eax, [esi]
    mov [edi], eax
    mov ax, [esi + 4]
    mov [edi + 4], ax
    mov eax, [net_mac_bytes]
    mov [edi + 6], eax
    mov ax, [net_mac_bytes + 4]
    mov [edi + 10], ax
    mov byte [edi + 12], NET_ETYPE_IP >> 8
    mov byte [edi + 13], NET_ETYPE_IP & 0xFF
    ; IPv4 头(20 字节,不含选项)
    mov byte [edi + 14], 0x45
    mov byte [edi + 15], 0
    mov ebx, [nis_len]
    add ebx, 20
    mov byte [edi + 16], bh
    mov byte [edi + 17], bl
    inc dword [net_ip_id]
    mov eax, [net_ip_id]
    mov byte [edi + 18], ah
    mov byte [edi + 19], al
    mov word [edi + 20], 0
    mov byte [edi + 22], 64
    mov eax, [nis_proto]
    mov byte [edi + 23], al
    mov word [edi + 24], 0
    mov eax, [net_our_ip]
    mov [edi + 26], eax
    mov eax, [nis_dst]
    mov [edi + 30], eax
    ; 校验和
    mov esi, edi
    add esi, 14
    mov ecx, 20
    call net_checksum
    mov esi, edi
    mov word [esi + 24], ax
    ; payload
    mov esi, [nis_payload]
    mov edi, net_tx_frame
    add edi, 34
    mov ecx, [nis_len]
    rep movsb
    mov esi, net_tx_frame
    mov ecx, [nis_len]
    add ecx, 34
    call net_send
    mov [nis_ret], eax
    popad
    mov eax, [nis_ret]
    ret
.fail:
    popad
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
;  net_icmp_handle:esi=IPv4 帧 -> 处理 ICMP echo reply
; ---------------------------------------------------------------------------
net_icmp_handle:
    pushad
    movzx eax, byte [esi + 14]
    and eax, 0x0F
    shl eax, 2
    add eax, 14
    mov edi, esi
    add edi, eax
    cmp byte [edi], 0                  ; type=0 = echo reply
    jne .out
    inc dword [net_icmp_rx]
    mov ax, [edi + 4]
    cmp ax, [net_icmp_id]
    jne .out
    mov ax, [edi + 6]
    mov [net_icmp_reply_seq], ax
    mov eax, [esi + 26]                ; src ip
    mov [net_icmp_reply_ip], eax
    movzx eax, byte [esi + 22]         ; ttl
    mov [net_icmp_reply_ttl], eax
    mov dword [net_icmp_reply], 1
.out:
    popad
    ret

; ---------------------------------------------------------------------------
;  net_ip_handle:esi=IPv4 帧,eax=帧长 -> 收包分发(目前只做 ICMP)
; ---------------------------------------------------------------------------
net_ip_handle:
    pushad
    movzx eax, byte [esi + 14]
    shr eax, 4
    cmp eax, 4
    jne .out
    mov eax, [esi + 30]                ; 目的 IP
    cmp eax, [net_our_ip]
    jne .out
    inc dword [net_ip_rx]
    movzx eax, byte [esi + 23]         ; 协议号
    cmp eax, NET_IP_ICMP
    je .icmp
    jmp .out
.icmp:
    call net_icmp_handle
.out:
    popad
    ret

; ---------------------------------------------------------------------------
;  net_poll_frame:收一帧并分发 -> eax=1 处理了 / 0 没帧
; ---------------------------------------------------------------------------
net_poll_frame:
    pushad
    mov esi, net_rx_frame
    mov ecx, 1600
    call net_recv
    test eax, eax
    jz .none
    mov [npf_len], eax
    movzx eax, word [net_rx_frame + 12]
    cmp eax, NET_W_ARP
    je .arp
    cmp eax, NET_W_IP
    je .ip
    jmp .none
.arp:
    mov esi, net_rx_frame
    call net_arp_handle
    jmp .done
.ip:
    mov esi, net_rx_frame
    mov eax, [npf_len]
    call net_ip_handle
.done:
    mov dword [npf_ret], 1
    popad
    mov eax, [npf_ret]
    ret
.none:
    mov dword [npf_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  net_parse_ip:esi=字符串 "a.b.c.d" -> eax=IP(按字节序打包),CF=1 失败
; ---------------------------------------------------------------------------
net_parse_ip:
    pushad
    mov [npi_str], esi
    mov edi, npi_bytes
    mov ecx, 4
    mov esi, [npi_str]
.loop:
    xor eax, eax
    xor ebx, ebx
.digits:
    movzx edx, byte [esi]
    cmp dl, '0'
    jb .sep
    cmp dl, '9'
    ja .sep
    imul eax, eax, 10
    sub edx, '0'
    add eax, edx
    inc esi
    inc ebx
    cmp ebx, 3
    ja .bad
    jmp .digits
.sep:
    test ebx, ebx
    jz .bad
    cmp eax, 255
    ja .bad
    mov [edi], al
    inc edi
    dec ecx
    jz .done
    cmp byte [esi], '.'
    jne .bad
    inc esi
    jmp .loop
.done:
    mov eax, [npi_bytes]
    mov [npi_ret], eax
    popad
    clc
    mov eax, [npi_ret]
    ret
.bad:
    popad
    stc
    ret

; ---------------------------------------------------------------------------
;  net_ping_send:eax=seq -> 发一个 ICMP echo request 给 [net_ping_ip]
; ---------------------------------------------------------------------------
net_ping_send:
    pushad
    mov [np_seq], eax
    mov edi, net_icmp_buf
    mov byte [edi], 8                  ; type=8 echo request
    mov byte [edi + 1], 0
    mov word [edi + 2], 0
    mov ax, [net_icmp_id]
    mov [edi + 4], ax
    mov ax, [np_seq]
    mov [edi + 6], ax
    mov esi, np_payload
    lea edi, [net_icmp_buf + 8]
    mov ecx, 32
    rep movsb
    mov esi, net_icmp_buf
    mov ecx, 40
    call net_checksum
    mov [net_icmp_buf + 2], ax
    mov esi, net_icmp_buf
    mov ecx, 40
    mov edx, NET_IP_ICMP
    mov ebx, [net_ping_ip]
    call net_ip_send
    mov [np_ret], eax
    popad
    mov eax, [np_ret]
    ret

; ---------------------------------------------------------------------------
;  cmd_arp:shell 命令 arp —— 解析网关 MAC(缓存命中就直接打印)
; ---------------------------------------------------------------------------
cmd_arp:
    pushad
    cmp dword [net_present], 0
    je .absent
    mov esi, na_msg_request
    call term_print
    mov esi, net_gw_ip
    call net_print_ip
    mov al, 10
    call term_putc
    mov eax, [net_gw_ip]
    call net_arp_resolve
    test eax, eax
    jz .timeout
    mov [na_ret], eax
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
    mov esi, [na_ret]
    call net_print_mac_at
    mov al, 10
    call term_putc
    jmp .stats
.timeout:
    mov al, COL_ERR
    call term_set_color
    mov esi, na_msg_timeout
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
;  cmd_ping:shell 命令 ping [a.b.c.d] —— 发 3 个 ICMP echo,打印应答
; ---------------------------------------------------------------------------
cmd_ping:
    pushad
    cmp dword [net_present], 0
    je .absent
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .default_gw
    call net_parse_ip
    jc .usage
    mov [net_ping_ip], eax
    jmp .ready
.default_gw:
    mov eax, [net_gw_ip]
    mov [net_ping_ip], eax
.ready:
    mov esi, np_msg_head
    call term_print
    mov esi, net_ping_ip
    call net_print_ip
    mov esi, np_msg_head2
    call term_print
    mov dword [np_ok], 0
    mov dword [np_seq], 1
.seq_loop:
    mov dword [net_icmp_reply], 0
    mov eax, [np_seq]
    call net_ping_send
    test eax, eax
    jnz .sendfail
    mov dword [np_tries], 300000
.wait:
    call net_poll_frame
    cmp dword [net_icmp_reply], 0
    jne .got
    dec dword [np_tries]
    jnz .wait
    mov esi, np_msg_timeout
    call term_print
    jmp .next
.got:
    inc dword [np_ok]
    mov esi, np_msg_reply
    call term_print
    mov esi, net_icmp_reply_ip
    call net_print_ip
    mov esi, np_msg_seq
    call term_print
    movzx eax, word [net_icmp_reply_seq]
    call term_print_dec
    mov esi, np_msg_ttl
    call term_print
    mov eax, [net_icmp_reply_ttl]
    call term_print_dec
    mov al, 10
    call term_putc
.next:
    inc dword [np_seq]
    cmp dword [np_seq], 4
    jb .seq_loop
    mov al, COL_OK
    call term_set_color
    mov esi, np_msg_sum
    call term_print
    mov eax, [np_ok]
    call term_print_dec
    mov esi, np_msg_sum2
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret
.sendfail:
    mov al, COL_ERR
    call term_set_color
    mov esi, np_msg_sendfail
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret
.usage:
    mov esi, np_msg_usage
    call term_print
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
;  cmd_ip:shell 命令 ip —— 网络配置 + ARP 缓存表
; ---------------------------------------------------------------------------
cmd_ip:
    pushad
    cmp dword [net_present], 0
    je .absent
    mov esi, ip_msg_head
    call term_print
    mov esi, net_our_ip
    call net_print_ip
    mov esi, ip_msg_gw
    call term_print
    mov esi, net_gw_ip
    call net_print_ip
    mov al, 10
    call term_putc
    mov esi, ip_msg_mac
    call term_print
    call net_print_mac
    mov al, 10
    call term_putc
    mov esi, ip_msg_arp
    call term_print
    mov eax, [net_arp_used]
    call term_print_dec
    mov al, 10
    call term_putc
    xor ecx, ecx
.table:
    cmp ecx, [net_arp_used]
    jae .done
    push ecx
    mov eax, ecx
    shl eax, 4
    lea esi, [net_arp_tab + eax]
    push esi
    mov esi, ip_msg_row
    call term_print
    pop esi
    push esi
    mov eax, [esi]
    mov [ip_tmp_ip], eax
    lea esi, [ip_tmp_ip]
    call net_print_ip
    mov esi, ip_msg_is
    call term_print
    pop esi
    add esi, 4
    call net_print_mac_at
    mov al, 10
    call term_putc
    pop ecx
    inc ecx
    jmp .table
.done:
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


; ---- M3:ARP 缓存 / IPv4 / ICMP 用到的数据 ----
net_our_ip       db 10, 0, 2, 15
net_gw_ip        db 10, 0, 2, 2
net_mac_broadcast db 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF
net_tx_frame     times 1600 db 0
net_rx_frame     times 1600 db 0

net_arp_tab      times 64 db 0          ; 4 项 × 16 字节(ip4 + mac6 + pad2 + valid4)
net_arp_used     dd 0

ntc_sum          dd 0
nal_ip           dd 0
nal_mac          dd 0
nal_ret          dd 0
na_target        dd 0
na_ret           dd 0
nar_ip           dd 0
nar_tries        dd 0
nar_ret          dd 0
nar_frame        dd 0
nis_payload      dd 0
nis_len          dd 0
nis_proto        dd 0
nis_dst          dd 0
nis_mac          dd 0
nis_ret          dd 0
net_ip_id        dd 0
net_ip_rx        dd 0
net_icmp_rx      dd 0
net_icmp_id      dw 0x4B4B
net_icmp_reply   dd 0
net_icmp_reply_ip dd 0
net_icmp_reply_ttl dd 0
net_icmp_reply_seq dw 0
net_icmp_buf     times 64 db 0
np_payload       db 'KKernel ping data 0123456789abcd'
np_seq           dd 0
np_ok            dd 0
np_tries         dd 0
np_ret           dd 0
net_ping_ip      dd 0
npf_len          dd 0
npf_ret          dd 0
npi_str          dd 0
npi_ret          dd 0
npi_bytes        times 4 db 0
ip_tmp_ip        dd 0
npma_ptr         dd 0
npi_ptr          dd 0

na_msg_request   db 'arp: resolving gateway ', 0
na_msg_reply     db 'arp: reply from ', 0
na_msg_is        db ' is ', 0
na_msg_timeout   db 'arp: no reply (network is down?)', 10, 0

np_msg_head      db 'ping: 3 x ICMP echo -> ', 0
np_msg_head2     db ' (32 data bytes)', 10, 0
np_msg_reply     db '  reply from ', 0
np_msg_seq       db ' seq=', 0
np_msg_ttl       db ' ttl=', 0
np_msg_timeout   db '  timeout', 10, 0
np_msg_sum       db 'ping: ', 0
np_msg_sum2      db '/3 received', 10, 0
np_msg_usage     db 'usage: ping [a.b.c.d]', 10, 0
np_msg_sendfail  db 'ping: send failed (no ARP reply?)', 10, 0

ip_msg_head      db 'ip: ', 0
ip_msg_gw        db '  gw ', 0
ip_msg_mac       db '  mac ', 0
ip_msg_arp       db 'arp cache: ', 0
ip_msg_row       db '  ', 0
ip_msg_is        db ' is ', 0
