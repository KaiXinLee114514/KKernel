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

; ---------------------------------------------------------------------------
;  网络常量都在 kernel/net.inc(PCI 身份/e1000 寄存器/协议端口/缓冲上限…)
;  同一个平铺二进制里别的模块也能 %include "net.inc" 复用。
; ---------------------------------------------------------------------------
%include "net.inc"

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
    mov eax, NET_ICR_ALL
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

    ; ---- TCP 接收缓冲:优先动态大缓冲(默认 256 KiB),失败回退静态 16 KiB ----
    mov ecx, TCP_RX_PAGES
    call pmem_alloc_pages
    test eax, eax
    jz .rx_small
    mov [tcp_rx_ptr], eax
    mov dword [tcp_rx_cap], TCP_RX_CAP
    jmp .rx_done
.rx_small:
    mov dword [tcp_rx_ptr], tcp_rx_static
    mov dword [tcp_rx_cap], TCP_RX_SMALL_CAP
.rx_done:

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
    mov eax, NET_TIPG_VAL                ; IPGT=10 IPGR1=8 IPGR2=6
    call net_write

    ; ---- 开 RX/TX ----
    ; RCTL:EN | BAM(收广播) | SECRC(硬件剥 CRC) | BSIZE=2048
    ;   注意 BSIZE 是 bits16-17:00=2048/01=1024/10=512/11=256 字节。
    ;   之前误写成 0x04028002(=BSIZE 10=512 字节缓冲),导致 >512 字节的帧
    ;   被 DMA 截断、接收缓冲后半段是旧数据/0,浏览器页面一长就渲染缺字。
    mov edx, E1000_RCTL
    mov eax, NET_RCTL_VAL
    call net_write
    ; TCTL:EN | PSP(填充到 64 字节) | CT=0x10 | COLD=0x40
    mov edx, E1000_TCTL
    mov eax, NET_TCTL_VAL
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

    mov esi, net_msg_rxbuf
    call term_print
    mov eax, [tcp_rx_ptr]
    call term_print_hex
    mov esi, net_msg_rxcap
    call term_print
    mov eax, [tcp_rx_cap]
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
; （以太网类型/IP 协议号见 kernel/net.inc）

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
    ; 本函数按小端 16 位字累加、调用方以 AX 小端写回内存,等价于网络字节序
    ; 校验和;奇数尾字节必须按"低字节"加入(不左移),否则奇数长度会算错。
    movzx eax, byte [esi]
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
    cmp eax, NET_IP_BROADCAST
    jne .unicast
    ; 广播目的 IP:直接用以太网广播 MAC,不发 ARP
    mov dword [nis_mac], net_mac_broadcast
    jmp .have_mac
.unicast:
    ; 路由:同网段直接解析目的地址;不同网段则解析默认网关,
    ; 由网关转发(IP 头里的目的地址仍是最终目的地址)
    mov eax, [nis_dst]
    xor eax, [net_our_ip]
    and eax, [net_netmask]
    jz .arp_dst
    mov eax, [net_gw_ip]
    jmp .arp_go
.arp_dst:
    mov eax, [nis_dst]
.arp_go:
    call net_arp_resolve
    test eax, eax
    jz .fail
    mov [nis_mac], eax
.have_mac:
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
    ; DHCP 等场景允许源 IP 为 0.0.0.0(由 net_src_zero 控制)
    cmp dword [net_src_zero], 0
    jne .src_zero
    mov eax, [net_our_ip]
    jmp .src_done
.src_zero:
    xor eax, eax
.src_done:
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
;  net_ip_handle:esi=IPv4 帧,eax=帧长 -> 收包分发(ICMP / UDP)
; ---------------------------------------------------------------------------
net_ip_handle:
    pushad
    movzx eax, byte [esi + 14]
    shr eax, 4
    cmp eax, 4
    jne .out
    mov eax, [esi + 30]                ; 目的 IP
    cmp eax, [net_our_ip]
    je .matched
    cmp eax, NET_IP_BROADCAST                ; 广播包(DHCP 应答等)
    jne .out
.matched:
    inc dword [net_ip_rx]
    movzx eax, byte [esi + 23]         ; 协议号
    cmp eax, NET_IP_ICMP
    je .icmp
    cmp eax, NET_IP_UDP
    je .udp
    cmp eax, NET_IP_TCP
    je .tcp
    jmp .out
.icmp:
    call net_icmp_handle
    jmp .out
.udp:
    call net_udp_handle
    jmp .out
.tcp:
    call net_tcp_handle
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
    mov esi, ip_msg_mask
    call term_print
    mov esi, net_netmask
    call net_print_ip
    mov esi, ip_msg_gw
    call term_print
    mov esi, net_gw_ip
    call net_print_ip
    mov al, 10
    call term_putc
    mov esi, ip_msg_dns
    call term_print
    mov esi, net_dns_ip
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
;  M4:UDP + DHCP + DNS
;    UDP:收发 + 一个"最后收到的数据报"槽(够 DHCP/DNS 用)
;    DHCP:用 UDP 67/68 走 DISCOVER/OFFER/REQUEST/ACK,拿回地址/掩码/网关/DNS
;    DNS :用 UDP 53 发 A 记录查询,把域名解析成 IP
; ---------------------------------------------------------------------------
; （UDP/DHCP/DNS 端口见 kernel/net.inc）

; ---------------------------------------------------------------------------
;  net_udp_send:esi=数据,ecx=长度,eax=源端口,ebx=目的端口,edx=目的 IP
;    -> eax=0 成功 / 1 失败;UDP 校验和填 0(IPv4 下合法,接收方也不校验)
; ---------------------------------------------------------------------------
net_udp_send:
    pushad
    mov [us_payload], esi
    mov [us_len], ecx
    mov [us_sport], eax
    mov [us_dport], ebx
    mov [us_dst], edx
    cmp ecx, 1472
    ja .fail
    mov edi, udp_buf
    mov eax, [us_sport]
    mov byte [edi], ah
    mov byte [edi + 1], al
    mov eax, [us_dport]
    mov byte [edi + 2], ah
    mov byte [edi + 3], al
    mov eax, [us_len]
    add eax, 8
    mov byte [edi + 4], ah
    mov byte [edi + 5], al
    mov word [edi + 6], 0
    add edi, 8
    mov esi, [us_payload]
    mov ecx, [us_len]
    rep movsb
    mov esi, udp_buf
    mov ecx, [us_len]
    add ecx, 8
    mov edx, NET_IP_UDP
    mov ebx, [us_dst]
    call net_ip_send
    mov [us_ret], eax
    popad
    mov eax, [us_ret]
    ret
.fail:
    mov dword [us_ret], 1
    popad
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
;  net_udp_handle:esi=IPv4 帧 -> 把 UDP 载荷存进"最后收到的数据报"槽
; ---------------------------------------------------------------------------
net_udp_handle:
    pushad
    mov [udp_ip_hdr], esi
    movzx eax, byte [esi + 14]
    and eax, 0x0F
    shl eax, 2
    add eax, 14
    mov edi, esi
    add edi, eax
    ; 源/目的端口(大端 -> 数值)
    movzx eax, word [edi]
    xchg al, ah
    mov [udp_src_port], ax
    movzx eax, word [edi + 2]
    xchg al, ah
    mov [udp_dst_port], ax
    movzx eax, word [edi + 4]
    xchg al, ah
    sub eax, 8
    jbe .done
    cmp eax, 2048
    jbe .len_ok
    mov eax, 2048
.len_ok:
    mov [udp_payload_len], eax
    mov ecx, eax
    lea esi, [edi + 8]
    mov edi, udp_rx_buf
    rep movsb
    mov esi, [udp_ip_hdr]
    mov eax, [esi + 26]
    mov [udp_src_ip], eax
    mov dword [udp_ready], 1
    inc dword [udp_rx_cnt]
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  net_udp_wait:eax=期望的源端口 -> 等一个数据报;成功 eax=载荷长度(0=超时)
; ---------------------------------------------------------------------------
net_udp_wait:
    pushad
    mov [uw_port], eax
    mov dword [uw_tries], 400000
.loop:
    cmp dword [udp_ready], 0
    je .poll
    movzx eax, word [udp_src_port]
    cmp eax, [uw_port]
    jne .drop
    mov dword [udp_ready], 0
    mov eax, [udp_payload_len]
    mov [uw_ret], eax
    popad
    mov eax, [uw_ret]
    ret
.drop:
    mov dword [udp_ready], 0
.poll:
    call net_poll_frame
    dec dword [uw_tries]
    jnz .loop
    mov dword [uw_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  dhcp_opt:esi=DHCP 载荷起始(含 magic),edx=选项号
;    -> eax=选项数据指针(0=没有),ecx=选项长度
; ---------------------------------------------------------------------------
dhcp_opt:
    pushad
    mov [do_buf], esi
    mov [do_code], edx
    mov esi, [do_buf]
    add esi, 240
    mov ecx, [udp_payload_len]
    sub ecx, 240
    jbe .none
.loop:
    movzx eax, byte [esi]
    test eax, eax
    jz .none
    cmp eax, 255
    je .none
    inc esi
    movzx ebx, byte [esi]
    inc esi
    cmp eax, [do_code]
    je .found
    add esi, ebx
    jmp .loop
.found:
    mov [do_ret], esi
    mov [do_retlen], ebx
    popad
    mov eax, [do_ret]
    mov ecx, [do_retlen]
    ret
.none:
    mov dword [do_ret], 0
    popad
    xor eax, eax
    xor ecx, ecx
    ret

; ---------------------------------------------------------------------------
;  dhcp_build:al=消息类型(1=DISCOVER / 3=REQUEST) -> 构造 dhcp_buf
;    REQUEST 时用 dhcp_req_ip / dhcp_server_id 填充 option 50/54
; ---------------------------------------------------------------------------
dhcp_build:
    pushad
    mov [db_type], al
    mov edi, dhcp_buf
    mov ecx, 240
    xor eax, eax
    rep stosb
    mov byte [dhcp_buf + 0], 1
    mov byte [dhcp_buf + 1], 1
    mov byte [dhcp_buf + 2], 6
    mov eax, [dhcp_xid]
    mov [dhcp_buf + 4], eax
    mov word [dhcp_buf + 10], NET_DHCP_FLAG_BCAST >> 8   ; flags = 0x8000(大端存储)
    mov eax, [net_mac_bytes]
    mov [dhcp_buf + 28], eax
    mov ax, [net_mac_bytes + 4]
    mov [dhcp_buf + 32], ax
    mov eax, NET_DHCP_MAGIC               ; magic cookie: 63 82 53 63
    mov [dhcp_buf + 236], eax
    mov edi, dhcp_buf + 240
    mov al, 53
    stosb
    mov al, 1
    stosb
    mov al, [db_type]
    stosb
    cmp al, 1
    jne .request
    ; DISCOVER:参数请求列表(子网掩码/路由器/DNS)
    mov al, 55
    stosb
    mov al, 3
    stosb
    mov al, 1
    stosb
    mov al, 3
    stosb
    mov al, 6
    stosb
    jmp .end
.request:
    mov al, 50
    stosb
    mov al, 4
    stosb
    mov eax, [dhcp_req_ip]
    stosd
    mov al, 54
    stosb
    mov al, 4
    stosb
    mov eax, [dhcp_server_id]
    stosd
.end:
    mov al, 255
    stosb
    mov eax, edi
    sub eax, dhcp_buf
    mov [dhcp_len], eax
    popad
    ret

; ---------------------------------------------------------------------------
;  dhcp_send:把 dhcp_buf 发给 255.255.255.255:67(源端口 68,源 IP 0.0.0.0)
; ---------------------------------------------------------------------------
dhcp_send:
    pushad
    mov dword [net_src_zero], 1
    mov esi, dhcp_buf
    mov ecx, [dhcp_len]
    mov eax, NET_UDP_PORT_DHCP_CLIENT
    mov ebx, NET_UDP_PORT_DHCP_SERVER
    mov edx, NET_IP_BROADCAST
    call net_udp_send
    mov dword [net_src_zero], 0
    mov [dhcp_ret], eax
    popad
    mov eax, [dhcp_ret]
    ret

; ---------------------------------------------------------------------------
;  cmd_dhcp:shell 命令 dhcp —— 完整走一遍 DISCOVER/OFFER/REQUEST/ACK
; ---------------------------------------------------------------------------
cmd_dhcp:
    pushad
    cmp dword [net_present], 0
    je .absent
    call pit_get_ticks
    xor eax, NET_DNS_ID << 16
    mov [dhcp_xid], eax
    mov dword [udp_ready], 0
    ; ---- DISCOVER ----
    mov al, 1
    call dhcp_build
    mov esi, dhcp_msg_discover
    call term_print
    call dhcp_send
    mov eax, NET_UDP_PORT_DHCP_SERVER
    call net_udp_wait
    test eax, eax
    jz .timeout
    mov esi, udp_rx_buf
    mov edx, 53
    call dhcp_opt
    test eax, eax
    jz .timeout
    cmp byte [eax], 2                     ; OFFER
    jne .timeout
    mov eax, [udp_rx_buf + 16]            ; yiaddr
    mov [dhcp_req_ip], eax
    mov esi, udp_rx_buf
    mov edx, 54                           ; server identifier
    call dhcp_opt
    test eax, eax
    jz .timeout
    mov eax, [eax]
    mov [dhcp_server_id], eax
    ; 打印 OFFER
    mov al, COL_OK
    call term_set_color
    mov esi, dhcp_msg_offer
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    mov eax, [dhcp_req_ip]
    mov [tmp_ip], eax
    mov esi, tmp_ip
    call net_print_ip
    mov esi, dhcp_msg_server
    call term_print
    mov esi, dhcp_server_id
    call net_print_ip
    mov al, 10
    call term_putc
    ; ---- REQUEST ----
    mov dword [udp_ready], 0
    mov al, 3
    call dhcp_build
    mov esi, dhcp_msg_request
    call term_print
    call dhcp_send
    mov eax, NET_UDP_PORT_DHCP_SERVER
    call net_udp_wait
    test eax, eax
    jz .timeout
    mov esi, udp_rx_buf
    mov edx, 53
    call dhcp_opt
    test eax, eax
    jz .timeout
    cmp byte [eax], 5                     ; ACK
    jne .timeout
    ; ---- 解析 ACK 里的配置 ----
    mov eax, [udp_rx_buf + 16]
    mov [net_our_ip], eax
    mov esi, udp_rx_buf
    mov edx, 1                            ; subnet mask
    call dhcp_opt
    test eax, eax
    jz .no_mask
    mov eax, [eax]
    mov [net_netmask], eax
.no_mask:
    mov esi, udp_rx_buf
    mov edx, 3                            ; router
    call dhcp_opt
    test eax, eax
    jz .no_gw
    mov eax, [eax]
    mov [net_gw_ip], eax
.no_gw:
    mov esi, udp_rx_buf
    mov edx, 6                            ; DNS
    call dhcp_opt
    test eax, eax
    jz .no_dns
    mov eax, [eax]
    mov [net_dns_ip], eax
.no_dns:
    mov dword [net_arp_used], 0           ; 地址可能变了,ARP 缓存清空
    mov al, COL_OK
    call term_set_color
    mov esi, dhcp_msg_ack
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    mov esi, dhcp_msg_ip
    call term_print
    mov esi, net_our_ip
    call net_print_ip
    mov esi, dhcp_msg_mask
    call term_print
    mov esi, net_netmask
    call net_print_ip
    mov esi, dhcp_msg_gw
    call term_print
    mov esi, net_gw_ip
    call net_print_ip
    mov esi, dhcp_msg_dns
    call term_print
    mov esi, net_dns_ip
    call net_print_ip
    mov al, 10
    call term_putc
    popad
    ret
.timeout:
    mov al, COL_ERR
    call term_set_color
    mov esi, dhcp_msg_timeout
    call term_print
    mov al, COL_NORMAL
    call term_set_color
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
;  dns_build:构造 A 记录查询;esi=域名 -> 填 dns_buf,返回 dns_len
; ---------------------------------------------------------------------------
dns_build:
    pushad
    mov [dnb_name], esi
    mov edi, dns_buf
    mov byte [edi + 0], 0x4B
    mov byte [edi + 1], 0x4B
    mov byte [edi + 2], 0x01              ; flags: RD
    mov byte [edi + 3], 0x00
    mov byte [edi + 4], 0x00              ; QDCOUNT = 1
    mov byte [edi + 5], 0x01
    mov dword [edi + 6], 0
    add edi, 12
    mov esi, [dnb_name]
.label_loop:
    mov ebx, esi
.scan:
    mov al, [ebx]
    test al, al
    jz .label_end
    cmp al, ' '
    je .label_end
    cmp al, '.'
    je .label_end
    inc ebx
    jmp .scan
.label_end:
    mov ecx, ebx
    sub ecx, esi
    test ecx, ecx
    jz .qname_done
    cmp ecx, 63
    jbe .ok
    mov ecx, 63
.ok:
    mov eax, ecx
    stosb
    rep movsb
    mov esi, ebx
    cmp byte [esi], '.'
    jne .qname_done
    inc esi
    jmp .label_loop
.qname_done:
    xor eax, eax
    stosb                                 ; 结尾 0
    mov word [edi], 0x0100                ; QTYPE=1(A) 大端 -> 内存 00 01
    add edi, 2
    mov word [edi], 0x0100                ; QCLASS=1(IN) 大端
    add edi, 2
    mov eax, edi
    sub eax, dns_buf
    mov [dns_len], eax
    popad
    ret

; ---------------------------------------------------------------------------
;  dns_parse:解析 udp_rx_buf 里的 DNS 应答,取第一个 A 记录 -> eax=IP/0
; ---------------------------------------------------------------------------
dns_parse:
    pushad
    mov esi, udp_rx_buf
    movzx eax, word [esi + 6]             ; ANCOUNT(大端)
    xchg al, ah
    mov [dns_ancount], eax
    test eax, eax
    jz .fail
    mov esi, udp_rx_buf
    add esi, 12
.skip_qname:
    movzx eax, byte [esi]
    test eax, eax
    jz .qname_end
    cmp al, 0xC0
    jae .qname_ptr
    inc esi
    add esi, eax
    jmp .skip_qname
.qname_ptr:
    add esi, 2
    jmp .answers
.qname_end:
    inc esi
.answers:
    add esi, 4                            ; qtype + qclass
    xor ecx, ecx
.answer_loop:
    cmp ecx, [dns_ancount]
    jae .fail
    ; name(指针或标签)
.answer_name:
    movzx eax, byte [esi]
    test eax, eax
    jz .name_end
    cmp al, 0xC0
    jae .name_ptr
    inc esi
    add esi, eax
    jmp .answer_name
.name_ptr:
    add esi, 2
    jmp .type
.name_end:
    inc esi
.type:
    movzx eax, word [esi]
    xchg al, ah
    mov [dns_type], eax
    add esi, 2
    add esi, 2                            ; class
    add esi, 4                            ; ttl
    movzx eax, word [esi]                 ; rdlength
    xchg al, ah
    mov [dns_rdlen], eax
    add esi, 2
    cmp dword [dns_type], 1
    jne .next
    cmp dword [dns_rdlen], 4
    jne .next
    mov eax, [esi]
    mov [net_dns_ans], eax
    mov dword [dns_ret], 1
    popad
    mov eax, 1
    ret
.next:
    add esi, [dns_rdlen]
    inc ecx
    jmp .answer_loop
.fail:
    mov dword [dns_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  net_dns_lookup:esi=域名 -> eax=解析出的 IPv4 地址(网络字节序,0=失败)
; ---------------------------------------------------------------------------
net_dns_lookup:
    pushad
    call dns_build
    mov dword [udp_ready], 0
    mov esi, dns_buf
    mov ecx, [dns_len]
    mov eax, NET_UDP_DNS_LOCAL_PORT
    mov ebx, NET_UDP_PORT_DNS
    mov edx, [net_dns_ip]
    call net_udp_send
    test eax, eax
    jnz .fail
    mov eax, NET_UDP_PORT_DNS
    call net_udp_wait
    test eax, eax
    jz .fail
    call dns_parse
    test eax, eax
    jz .fail
    mov eax, [net_dns_ans]
    mov [dns_ret], eax
    popad
    mov eax, [dns_ret]
    ret
.fail:
    mov dword [dns_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  cmd_dns:shell 命令 dns <域名> —— 查 A 记录并打印
; ---------------------------------------------------------------------------
cmd_dns:
    pushad
    cmp dword [net_present], 0
    je .absent
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .usage
    call net_dns_lookup
    test eax, eax
    jz .fail
    mov al, COL_OK
    call term_set_color
    mov esi, dns_msg_head
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    mov esi, [cmd_arg]
.name_loop:
    mov al, [esi]
    test al, al
    jz .name_done
    cmp al, ' '
    je .name_done
    call term_putc
    inc esi
    jmp .name_loop
.name_done:
    mov esi, dns_msg_arrow
    call term_print
    mov esi, net_dns_ans
    call net_print_ip
    mov al, 10
    call term_putc
    popad
    ret
.fail:
    mov al, COL_ERR
    call term_set_color
    mov esi, dns_msg_fail
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    mov al, 10
    call term_putc
    popad
    ret
.usage:
    mov esi, dns_msg_usage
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
;  net_udp_handle 的辅助:记录当前帧的 IP 头指针(供上面取源 IP)
;    handle 入口保存 esi,避免改动寄存器
; ---------------------------------------------------------------------------
; ---------------------------------------------------------------------------

; ===========================================================================
;  M5:TCP 客户端 —— 三次握手 / 发送 / 接收 / 关闭
;    只做"主动发起连接"的客户端:够浏览器抓网页用。
;    QEMU 用户网络里 10.0.2.2 是宿主机;测试用 guestfwd 把
;    10.0.2.100:<port> 转发到宿主机上的小脚本,不依赖外网。
; ===========================================================================
; （TCP 窗口/端口/标志位见 kernel/net.inc）

; ---------------------------------------------------------------------------
;  net_sum16:esi=数据,ecx=字节数 -> eax=折叠后的 16 位和(不取反)
; ---------------------------------------------------------------------------
net_sum16:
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
    ; 本函数按小端 16 位字累加、调用方以 AX 小端写回内存,等价于网络字节序
    ; 校验和;奇数尾字节必须按"低字节"加入(不左移),否则奇数长度会算错。
    movzx eax, byte [esi]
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
    and eax, 0xFFFF
    mov [ns16_ret], eax
    popad
    mov eax, [ns16_ret]
    ret

; ---------------------------------------------------------------------------
;  net_tcp_checksum:esi=TCP 段(头+载荷),ecx=段长 -> eax=校验和
;    伪首部:源 IP(4) + 目的 IP(4) + 0 + 协议号(6) + TCP 长度(2,大端)
; ---------------------------------------------------------------------------
net_tcp_checksum:
    pushad
    mov [tcp_ck_len], ecx
    mov [tcp_ck_ptr], esi
    mov edi, tcp_pseudo
    mov eax, [net_our_ip]
    mov [edi], eax
    mov eax, [tcp_dst_ip]
    mov [edi + 4], eax
    mov byte [edi + 8], 0
    mov byte [edi + 9], NET_IP_TCP
    mov eax, [tcp_ck_len]
    mov byte [edi + 10], ah
    mov byte [edi + 11], al
    mov esi, edi
    mov ecx, 12
    call net_sum16
    mov [tcp_ck_sum], eax
    mov esi, [tcp_ck_ptr]
    mov ecx, [tcp_ck_len]
    call net_sum16
    add eax, [tcp_ck_sum]
.fold:
    mov ecx, eax
    shr ecx, 16
    jz .done
    and eax, 0xFFFF
    add eax, ecx
    jmp .fold
.done:
    not eax
    and eax, 0xFFFF
    mov [tcp_ck_sum], eax
    popad
    mov eax, [tcp_ck_sum]
    ret

; ---------------------------------------------------------------------------
;  tcp_build:构造 TCP 段(al=标志,esi=载荷,ecx=载荷长度)
;    用全局 tcp_snd_nxt / tcp_rcv_nxt / tcp_dst_ip / tcp_dst_port;
;    结果在 tcp_seg_buf,长度 tcp_seg_len,校验和已填
; ---------------------------------------------------------------------------
tcp_build:
    pushad
    mov [tcp_flags_tmp], al
    mov [tcp_tx_payload], esi
    mov [tcp_tx_len], ecx
    mov edi, tcp_seg_buf
    movzx eax, word [tcp_src_port]
    mov byte [edi], ah
    mov byte [edi + 1], al
    movzx eax, word [tcp_dst_port]
    mov byte [edi + 2], ah
    mov byte [edi + 3], al
    mov eax, [tcp_snd_nxt]
    mov edx, eax
    shr eax, 16
    mov byte [edi + 4], ah
    mov byte [edi + 5], al
    mov eax, edx
    mov byte [edi + 6], ah
    mov byte [edi + 7], al
    mov eax, [tcp_rcv_nxt]
    mov edx, eax
    shr eax, 16
    mov byte [edi + 8], ah
    mov byte [edi + 9], al
    mov eax, edx
    mov byte [edi + 10], ah
    mov byte [edi + 11], al
    mov byte [edi + 12], 0x50            ; 数据偏移 = 5 * 4 = 20 字节
    mov al, [tcp_flags_tmp]
    mov byte [edi + 13], al
    mov byte [edi + 14], TCP_WIN >> 8
    mov byte [edi + 15], TCP_WIN & 0xFF
    mov word [edi + 16], 0               ; 校验和
    mov word [edi + 18], 0               ; 紧急指针
    add edi, 20
    mov esi, [tcp_tx_payload]
    mov ecx, [tcp_tx_len]
    rep movsb
    mov eax, [tcp_tx_len]
    add eax, 20
    mov [tcp_seg_len], eax
    mov esi, tcp_seg_buf
    mov ecx, eax
    call net_tcp_checksum
    mov esi, tcp_seg_buf
    mov word [esi + 16], ax
    popad
    ret

; ---------------------------------------------------------------------------
;  tcp_transmit:把 tcp_seg_buf 发出去 -> eax=0 成功/1 失败
; ---------------------------------------------------------------------------
tcp_transmit:
    pushad
    mov esi, tcp_seg_buf
    mov ecx, [tcp_seg_len]
    mov edx, NET_IP_TCP
    mov ebx, [tcp_dst_ip]
    call net_ip_send
    mov [tcp_ret], eax
    popad
    mov eax, [tcp_ret]
    ret

; ---------------------------------------------------------------------------
;  tcp_wait_ack:eax=希望被确认到的序号 -> eax=1 已确认 / 0 超时
; ---------------------------------------------------------------------------
tcp_wait_ack:
    pushad
    mov [twa_want], eax
    mov dword [twa_tries], 600000
.loop:
    mov eax, [tcp_snd_una]
    cmp eax, [twa_want]
    jae .ok
    call net_poll_frame
    dec dword [twa_tries]
    jnz .loop
    mov dword [twa_ret], 0
    popad
    xor eax, eax
    ret
.ok:
    mov dword [twa_ret], 1
    popad
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
;  tcp_connect:eax=目的 IP,edx=目的端口 -> eax=1 成功 / 0 失败
; ---------------------------------------------------------------------------
tcp_connect:
    pushad
    mov [tcp_dst_ip], eax
    mov ax, dx
    mov [tcp_dst_port], ax
    ; 每次连接用不同的源端口(0x4B00~0x4B1F 轮转):否则连续两次连接
    ; 4 元组相同,QEMU slirp 会把第二次的 SYN 当成旧连接的重传丢掉。
    call pit_get_ticks
    and eax, 0x1F
    add eax, TCP_SRC_PORT
    mov [tcp_src_port], ax
    mov dword [tcp_state], 1
    mov dword [tcp_rx_len], 0
    mov dword [tcp_rx_fin], 0
    mov dword [tcp_rst], 0
    mov dword [tcp_rcv_nxt], 0
    call pit_get_ticks
    xor eax, 0x5A5A0000
    mov [tcp_snd_iss], eax
    mov [tcp_snd_una], eax
    mov [tcp_snd_nxt], eax               ; SYN 的 seq = ISS
    mov al, TCP_FLAG_SYN
    xor esi, esi
    xor ecx, ecx
    call tcp_build
    call tcp_transmit
    mov eax, [tcp_snd_iss]
    inc eax
    mov [tcp_snd_nxt], eax
    mov dword [tcp_tries], 500000
.wait:
    cmp dword [tcp_state], 2
    je .ok
    cmp dword [tcp_rst], 0
    jne .fail
    call net_poll_frame
    dec dword [tcp_tries]
    jnz .wait
    jmp .fail
.ok:
    mov dword [tcp_ret], 1
    popad
    mov eax, 1
    ret
.fail:
    mov dword [tcp_state], 0
    mov dword [tcp_ret], 0
    popad
    xor eax, eax
    ret


; ---------------------------------------------------------------------------
;  tcp_stream_read:esi=缓冲, ecx=上限 -> eax=读到的字节数
;                  0 = 对端已关闭且没数据; -1 = 超时
;   把 tcp_rx_buf 里已收到的字节搬给调用方(TLS 模块用),剩余数据前移。
; ---------------------------------------------------------------------------
tcp_stream_read:
    pushad
    mov [tsr_buf], esi
    mov [tsr_cap], ecx
    ; 时间截止:数据没来就等最多 500 tick(约 5 秒);数据/关闭立即返回。
    ;   (原来固定轮询 120 万次,在 QEMU 里太快,几秒没数据就误报超时)
    call pit_get_ticks
    mov [tsr_start], eax
.loop:
    mov eax, [tcp_rx_len]
    test eax, eax
    jnz .have
    cmp dword [tcp_rx_fin], 0
    jne .closed
    call net_poll_frame
    call pit_get_ticks
    sub eax, [tsr_start]
    cmp eax, 500
    jb .loop
    mov dword [tsr_ret], -1
    jmp .done
.have:
    mov ecx, [tcp_rx_len]
    cmp ecx, [tsr_cap]
    jbe .n
    mov ecx, [tsr_cap]
.n:
    mov [tsr_n], ecx
    mov esi, [tcp_rx_ptr]
    mov edi, [tsr_buf]
    rep movsb
    ; 剩余数据前移
    mov eax, [tcp_rx_len]
    sub eax, [tsr_n]
    mov [tcp_rx_len], eax
    test eax, eax
    jz .copied
    mov esi, [tcp_rx_ptr]
    add esi, [tsr_n]
    mov edi, [tcp_rx_ptr]
    mov ecx, eax
    rep movsb
.copied:
    mov eax, [tsr_n]
    mov [tsr_ret], eax
    jmp .done
.closed:
    mov dword [tsr_ret], 0
.done:
    popad
    mov eax, [tsr_ret]
    ret

; ---------------------------------------------------------------------------
;  tcp_send:esi=数据,ecx=长度 -> eax=1 成功 / 0 失败(按 MSS 1460 分段发)
; ---------------------------------------------------------------------------
tcp_send:
    pushad
    mov [ts_data], esi
    mov [ts_len], ecx
    test ecx, ecx
    jz .ok
.loop:
    mov ecx, [ts_len]
    cmp ecx, 1460
    jbe .chunk
    mov ecx, 1460
.chunk:
    mov esi, [ts_data]
    mov al, TCP_FLAG_PSH | TCP_FLAG_ACK
    call tcp_build
    call tcp_transmit
    test eax, eax
    jnz .fail
    mov eax, [tcp_tx_len]
    add [tcp_snd_nxt], eax
    add [ts_data], eax
    sub [ts_len], eax
    mov eax, [tcp_snd_nxt]
    call tcp_wait_ack
    test eax, eax
    jz .fail
    cmp dword [ts_len], 0
    jne .loop
.ok:
    mov dword [ts_ret], 1
    popad
    mov eax, 1
    ret
.fail:
    mov dword [ts_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  tcp_close:发 FIN 并等确认 -> eax=1
; ---------------------------------------------------------------------------
tcp_close:
    pushad
    cmp dword [tcp_state], 2
    jne .done
    mov al, TCP_FLAG_FIN | TCP_FLAG_ACK
    xor esi, esi
    xor ecx, ecx
    call tcp_build
    call tcp_transmit
    inc dword [tcp_snd_nxt]
    mov eax, [tcp_snd_nxt]
    call tcp_wait_ack
    mov dword [tcp_state], 0
.done:
    mov dword [tcp_ret], 1
    popad
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
;  net_tcp_handle:esi=IPv4 帧 -> 处理一个 TCP 段(只处理发给本机端口的)
; ---------------------------------------------------------------------------
net_tcp_handle:
    pushad
    mov [tcp_ip_ptr], esi
    movzx eax, byte [esi + 14]
    and eax, 0x0F
    shl eax, 2
    mov [tcp_ip_hlen], eax
    add eax, 14
    mov edi, esi
    add edi, eax                       ; TCP 头起点
    mov [tcp_hdr_ptr], edi
    ; 目的端口必须是我们自己的端口
    movzx eax, word [edi + 2]
    xchg al, ah
    cmp ax, [tcp_src_port]
    jne .out
    ; 头长(数据偏移)
    movzx edx, byte [edi + 12]
    shr edx, 4
    shl edx, 2
    mov [tcp_hdr_len], edx
    ; 标志
    movzx eax, byte [edi + 13]
    mov [tcp_flags_tmp], eax
    ; 载荷长度 = IP 总长 - IP 头 - TCP 头
    movzx eax, word [esi + 16]
    xchg al, ah
    sub eax, [tcp_ip_hlen]
    sub eax, [tcp_hdr_len]
    jns .len_ok
    xor eax, eax
.len_ok:
    mov [tcp_payload_len], eax
    ; RST?
    test dword [tcp_flags_tmp], TCP_FLAG_RST
    jz .no_rst
    mov dword [tcp_rst], 1
    mov dword [tcp_state], 0
    jmp .out
.no_rst:
    ; SYN-ACK?
    test dword [tcp_flags_tmp], TCP_FLAG_SYN
    jz .no_syn
    mov eax, [edi + 4]
    bswap eax
    inc eax
    mov [tcp_rcv_nxt], eax
    mov eax, [edi + 8]
    bswap eax
    mov [tcp_snd_una], eax
    cmp dword [tcp_state], 1
    jne .out
    mov dword [tcp_state], 2
    mov al, TCP_FLAG_ACK
    xor esi, esi
    xor ecx, ecx
    call tcp_build
    call tcp_transmit
    jmp .out
.no_syn:
    ; 普通 ACK:更新 snd_una
    test dword [tcp_flags_tmp], TCP_FLAG_ACK
    jz .no_ack
    mov eax, [edi + 8]
    bswap eax
    cmp eax, [tcp_snd_una]
    jbe .no_ack
    mov [tcp_snd_una], eax
.no_ack:
    ; 载荷
    mov eax, [tcp_payload_len]
    test eax, eax
    jz .check_fin
    ; 序号必须正好接上(简化:不做乱序重组)
    mov eax, [edi + 4]
    bswap eax
    cmp eax, [tcp_rcv_nxt]
    jne .need_ack
    mov eax, [tcp_payload_len]
    mov [tcp_raw_len], eax
    ; 缓冲区装不下就只拷能装的(序列号照样推进)
    mov ecx, eax
    mov eax, [tcp_rx_len]
    add eax, ecx
    cmp eax, [tcp_rx_cap]
    jbe .copy
    mov ecx, [tcp_rx_cap]
    sub ecx, [tcp_rx_len]
    test ecx, ecx
    jle .advance
.copy:
    mov edx, ecx
    mov edi, [tcp_rx_ptr]
    add edi, [tcp_rx_len]
    mov esi, [tcp_hdr_ptr]
    add esi, [tcp_hdr_len]
    rep movsb
    add [tcp_rx_len], edx
.advance:
    mov eax, [tcp_raw_len]
    add [tcp_rcv_nxt], eax
.check_fin:
    test dword [tcp_flags_tmp], TCP_FLAG_FIN
    jz .fin_done
    inc dword [tcp_rcv_nxt]
    mov dword [tcp_rx_fin], 1
.fin_done:
    ; 收到数据/FIN 就回 ACK
    cmp dword [tcp_raw_len], 0
    jne .need_ack
    test dword [tcp_flags_tmp], TCP_FLAG_FIN
    jz .out
.need_ack:
    mov dword [tcp_raw_len], 0
    mov al, TCP_FLAG_ACK
    xor esi, esi
    xor ecx, ecx
    call tcp_build
    call tcp_transmit
.out:
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_tcp:shell 命令 tcp <a.b.c.d>[:port] —— 连上去发一个 HTTP/1.0 GET,
;          打印响应字节数与首行,然后关闭连接(浏览器内核的雏形)
; ---------------------------------------------------------------------------
cmd_tcp:
    pushad
    cmp dword [net_present], 0
    je .absent
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .usage
    ; ---- 解析 "<ip>[:port]" ----
    mov edi, tcp_ip_str
    xor ebx, ebx                       ; 端口值
    xor ecx, ecx                       ; 端口位数
.parse_ip:
    mov al, [esi]
    test al, al
    jz .ip_end
    cmp al, ':'
    je .parse_port_start
    cmp al, ' '
    je .parse_port_start
    mov [edi], al
    inc edi
    inc esi
    jmp .parse_ip
.parse_port_start:
    inc esi
.skip_sp:
    mov al, [esi]
    cmp al, ' '
    jne .parse_port
    inc esi
    jmp .skip_sp
.parse_port:
    mov al, [esi]
    test al, al
    jz .ip_end
    cmp al, '0'
    jb .ip_end
    cmp al, '9'
    ja .ip_end
    imul ebx, ebx, 10
    movzx eax, al
    sub eax, '0'
    add ebx, eax
    inc ecx
    inc esi
    jmp .parse_port
.ip_end:
    mov byte [edi], 0
    mov esi, tcp_ip_str
    call net_parse_ip
    jc .usage
    mov [tcp_dst_ip], eax
    test ecx, ecx
    jz .default_port
    mov [tcp_dst_port], bx
    jmp .have_port
.default_port:
    mov word [tcp_dst_port], 80
.have_port:
    ; ---- 连接 ----
    mov esi, tcp_msg_conn
    call term_print
    mov eax, [tcp_dst_ip]
    mov [tcp_tmp_ip], eax
    mov esi, tcp_tmp_ip
    call net_print_ip
    mov al, ':'
    call term_putc
    movzx eax, word [tcp_dst_port]
    call term_print_dec
    mov al, 10
    call term_putc
    mov eax, [tcp_dst_ip]
    movzx edx, word [tcp_dst_port]
    call tcp_connect
    test eax, eax
    jz .conn_fail
    mov esi, tcp_msg_established
    call term_print
    ; ---- 发 HTTP/1.0 GET ----
    mov esi, tcp_req_buf
    mov ecx, tcp_req_len
    call tcp_send
    test eax, eax
    jz .conn_fail
    mov esi, tcp_msg_sent
    call term_print
    mov eax, tcp_req_len
    call term_print_dec
    mov esi, tcp_msg_bytes
    call term_print
    ; ---- 收响应(等到 FIN 或超时)----
    mov dword [tcp_tries], 1200000
.recv_loop:
    cmp dword [tcp_rx_fin], 0
    jne .recv_done
    call net_poll_frame
    dec dword [tcp_tries]
    jnz .recv_loop
.recv_done:
    mov esi, tcp_msg_recv
    call term_print
    mov eax, [tcp_rx_len]
    call term_print_dec
    mov esi, tcp_msg_bytes
    call term_print
    ; ---- 打首行 ----
    mov ecx, [tcp_rx_len]
    test ecx, ecx
    jz .no_line
    mov esi, [tcp_rx_ptr]
    mov edi, tcp_line_buf
    xor ebx, ebx
.line_loop:
    mov al, [esi]
    cmp al, 13
    je .line_done
    cmp al, 10
    je .line_done
    test al, al
    jz .line_done
    mov [edi], al
    inc edi
    inc esi
    inc ebx
    cmp ebx, 127
    jae .line_done
    dec ecx
    jnz .line_loop
.line_done:
    mov byte [edi], 0
    mov esi, tcp_msg_response
    call term_print
    mov esi, tcp_line_buf
    call term_print
    mov al, 10
    call term_putc
.no_line:
    ; ---- 关闭 ----
    call tcp_close
    mov esi, tcp_msg_closed
    call term_print
    popad
    ret
.conn_fail:
    call tcp_close
    mov esi, tcp_msg_fail
    call term_print
    mov esi, tcp_msg_hint
    call term_print
    popad
    ret
.usage:
    mov esi, tcp_msg_usage
    call term_print
    popad
    ret
.absent:
    mov esi, net_msg_absent
    call term_print
    popad
    ret



; ===========================================================================
;  M6:HTTP 客户端 + HTML→文本渲染 —— browse <url> 命令(文本浏览器内核)
;    可接受 "http://host[:port][/path]" 或 "host[:port][/path]";
;    host 是纯数字 IP 就直接用,否则先走 DNS(net_dns_lookup)。
;    响应(HTTP 头 + HTML)收在 tcp_rx_buf 里,跳过头部后做标签剥离/换行/
;    实体解码,按 78 列折行输出。
; ===========================================================================
; （HTTP/浏览器常量见 kernel/net.inc）

; ---------------------------------------------------------------------------
;  http_append:esi=源字符串,edi=目标 → edi 前移(用于拼请求)
; ---------------------------------------------------------------------------
http_append:
    pushad
    mov [ha_src], esi
    mov [ha_dst], edi
    mov esi, [ha_src]
    mov edi, [ha_dst]
.loop:
    lodsb
    test al, al
    jz .done
    stosb
    jmp .loop
.done:
    mov [ha_end], edi
    popad
    mov edi, [ha_end]
    ret

; ---------------------------------------------------------------------------
;  http_parse:解析 cmd_arg("<url>") → http_host / http_path / http_port
;    -> eax=1 成功 / 0 失败
; ---------------------------------------------------------------------------
http_parse:
    pushad
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .fail
    ; 识别 "http://" / "https://" 前缀
    mov dword [http_is_https], 0
    cmp byte [esi], 'h'
    jne .after_scheme
    cmp byte [esi + 1], 't'
    jne .after_scheme
    cmp byte [esi + 2], 't'
    jne .after_scheme
    cmp byte [esi + 3], 'p'
    jne .after_scheme
    cmp byte [esi + 4], 's'
    je .scheme_https
    cmp byte [esi + 4], ':'
    jne .after_scheme
    cmp byte [esi + 5], '/'
    jne .after_scheme
    cmp byte [esi + 6], '/'
    jne .after_scheme
    add esi, 7
    jmp .after_scheme
.scheme_https:
    cmp byte [esi + 5], ':'
    jne .after_scheme
    cmp byte [esi + 6], '/'
    jne .after_scheme
    cmp byte [esi + 7], '/'
    jne .after_scheme
    mov dword [http_is_https], 1
    add esi, 8
.after_scheme:
    mov edi, http_host
.host_loop:
    mov al, [esi]
    test al, al
    jz .host_done
    cmp al, ':'
    je .host_done
    cmp al, '/'
    je .host_done
    cmp al, ' '
    je .host_done
    mov [edi], al
    inc edi
    inc esi
    jmp .host_loop
.host_done:
    mov byte [edi], 0
    cmp byte [http_host], 0
    je .fail
    mov word [http_port], 80
    cmp dword [http_is_https], 0
    je .port_default_done
    mov word [http_port], 443
.port_default_done:
    cmp byte [esi], ':'
    je .port
    cmp byte [esi], '/'
    je .path
    cmp byte [esi], ' '
    je .space_port
    jmp .path_default
.port:
    inc esi
    jmp .port_parse
.space_port:
.sp1:
    cmp byte [esi], ' '
    jne .port_parse
    inc esi
    jmp .sp1
.port_parse:
    xor ebx, ebx
    xor ecx, ecx
.port_loop:
    mov al, [esi]
    cmp al, '0'
    jb .port_done
    cmp al, '9'
    ja .port_done
    imul ebx, ebx, 10
    movzx eax, al
    sub eax, '0'
    add ebx, eax
    inc ecx
    inc esi
    jmp .port_loop
.port_done:
    test ecx, ecx
    jz .path
    mov [http_port], bx
.sp2:
    cmp byte [esi], ' '
    jne .path
    inc esi
    jmp .sp2
.path:
    cmp byte [esi], 0
    jne .copy_path
.path_default:
    mov byte [http_path], '/'
    mov byte [http_path + 1], 0
    jmp .ok
.copy_path:
    mov edi, http_path
.path_loop:
    mov al, [esi]
    test al, al
    jz .path_done
    mov [edi], al
    inc edi
    inc esi
    jmp .path_loop
.path_done:
    mov byte [edi], 0
.ok:
    mov dword [http_ret], 1
    popad
    mov eax, 1
    ret
.fail:
    mov dword [http_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  http_build_request:用 http_host/http_path 拼 "GET … HTTP/1.0\r\nHost: …\r\n\r\n"
;    -> http_req_buf / http_req_len
; ---------------------------------------------------------------------------
http_build_request:
    pushad
    mov edi, http_req_buf
    mov esi, http_msg_get
    call http_append
    mov esi, http_path
    call http_append
    mov esi, http_msg_http10
    call http_append
    mov esi, http_msg_host
    call http_append
    mov esi, http_host
    call http_append
    mov esi, http_msg_crlf
    call http_append
    ; ---- 照 w3m 的请求头来:Accept / Accept-Encoding: identity /
    ;      User-Agent / Accept-Language。不少站(比如 Bing)看到裸请求
    ;      会回另一套编码/精简页面;带上这套头就是普通文本浏览器待遇。----
    mov esi, http_msg_accept
    call http_append
    mov esi, http_msg_accept_enc
    call http_append
    mov esi, http_msg_ua
    call http_append
    mov esi, http_msg_accept_lang
    call http_append
    mov esi, http_msg_connclose
    call http_append
    mov esi, http_msg_crlf
    call http_append
    mov esi, http_msg_crlf
    call http_append
    mov eax, http_req_buf
    neg eax
    add eax, edi
    mov [http_req_len], eax
    popad
    ret

; ---------------------------------------------------------------------------
;  http_find_body:esi=缓冲,ecx=长度 -> eax=正文偏移(0=没找到)
; ---------------------------------------------------------------------------
http_find_body:
    pushad
    mov [hfb_ptr], esi
    mov [hfb_len], ecx
    xor ebx, ebx
.scan:
    mov eax, [hfb_len]
    sub eax, 4
    cmp ebx, eax
    ja .fail
    mov esi, [hfb_ptr]
    add esi, ebx
    cmp dword [esi], 0x0A0D0A0D
    je .found
    inc ebx
    jmp .scan
.found:
    add ebx, 4
    mov [hfb_ret], ebx
    popad
    mov eax, [hfb_ret]
    ret
.fail:
    mov dword [hfb_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  http_tag_eq:esi=标签名,edi=候选名 -> eax=1 匹配(候选是标签的前缀,
;              且标签下一个字符是 0 或空格)
; ---------------------------------------------------------------------------
http_tag_eq:
    pushad
    mov [hte_a], esi
    mov [hte_b], edi
.ll:
    mov esi, [hte_a]
    mov edi, [hte_b]
.ll2:
    mov al, [edi]
    test al, al
    jz .match
    mov dl, [esi]
    cmp dl, 0
    je .no
    cmp dl, ' '
    je .no
    cmp dl, al
    jne .no
    inc esi
    inc edi
    mov [hte_a], esi
    mov [hte_b], edi
    jmp .ll2
.match:
    mov dword [hte_ret], 1
    popad
    mov eax, 1
    ret
.no:
    mov dword [hte_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  http_emit:al=字符 -> 按当前输出模式送到终端或页面缓冲
;    http_out_mode=0:普通终端(term_putc)
;    http_out_mode=1:交互式浏览器(view.asm)的页面缓冲(view_buf_put)
; ---------------------------------------------------------------------------
http_emit:
    cmp dword [http_out_mode], 0
    jne .buf
    jmp term_putc
.buf:
    jmp view_buf_put

; ---------------------------------------------------------------------------
;  http_newline:输出换行并把列清零
; ---------------------------------------------------------------------------
http_newline:
    pushad
    mov al, 10
    call http_emit
    mov dword [hr_col], 0
    mov dword [hr_space], 1
    popad
    ret

; ---------------------------------------------------------------------------
;  http_put:al=字符 -> 终端模式按 UTF-8 解码成码位输出;view 模式原样存字节
;    折行按显示宽度:ASCII 1 格,三/四字节 UTF-8(汉字/emoji)= 2 格
; ---------------------------------------------------------------------------
http_put:
    pushad
    mov [hp_ch], al
    cmp al, 10
    je .nl
    ; ---- 显示宽度 ----
    mov dword [hp_w], 1
    mov dl, al
    and dl, 0xC0
    cmp dl, 0x80
    jne .lead
    mov dword [hp_w], 0        ; 续字节不占列
    jmp .after_width
.lead:
    cmp al, 0xE0
    jb .after_width
    mov dword [hp_w], 2
.after_width:
    ; ---- 折行 ----
    mov eax, [hr_col]
    add eax, [hp_w]
    cmp eax, 78
    jbe .emit
    call http_newline
.emit:
    cmp dword [http_out_mode], 0
    jne .view_out
    ; ---- 终端模式:UTF-8 解码 ----
    movzx eax, byte [hp_ch]
    cmp dword [hp_need], 0
    jne .dec_cont
    cmp al, 0x80
    jb .dec_one
    cmp al, 0xE0
    jb .dec_two
    cmp al, 0xF0
    jb .dec_three
    and eax, 0x07
    mov dword [hp_need], 3
    jmp .dec_start
.dec_two:
    and eax, 0x1F
    mov dword [hp_need], 1
    jmp .dec_start
.dec_three:
    and eax, 0x0F
    mov dword [hp_need], 2
.dec_start:
    mov [hp_cp], eax
    jmp .done
.dec_cont:
    dec dword [hp_need]
    and eax, 0x3F
    mov edx, [hp_cp]
    shl edx, 6
    or edx, eax
    mov [hp_cp], edx
    cmp dword [hp_need], 0
    jne .done
    mov eax, [hp_cp]
    call term_print_cp
    jmp .done
.dec_one:
    mov al, [hp_ch]
    call term_putc
    jmp .done
.view_out:
    mov al, [hp_ch]
    call view_buf_put
.done:
    mov eax, [hp_w]
    add [hr_col], eax
    mov dword [hr_space], 0
    popad
    ret
.nl:
    call http_newline
    popad
    ret

; ---------------------------------------------------------------------------
;  http_entity:esi=指向 '&' 的指针 -> eax=解码字符(0=不认识),ecx=消耗字节
; ---------------------------------------------------------------------------
http_entity:
    pushad
    mov [he_ptr], esi
    ; &amp;
    cmp byte [esi + 1], 'a'
    jne .lt
    cmp byte [esi + 2], 'm'
    jne .no
    cmp byte [esi + 3], 'p'
    jne .no
    cmp byte [esi + 4], ';'
    jne .no
    mov dword [he_ret], 0x26
    mov dword [he_use], 5
    jmp .ok
.lt:
    cmp byte [esi + 1], 'l'
    jne .gt
    cmp byte [esi + 2], 't'
    jne .no
    cmp byte [esi + 3], ';'
    jne .no
    mov dword [he_ret], 0x3C
    mov dword [he_use], 4
    jmp .ok
.gt:
    cmp byte [esi + 1], 'g'
    jne .quot
    cmp byte [esi + 2], 't'
    jne .no
    cmp byte [esi + 3], ';'
    jne .no
    mov dword [he_ret], 0x3E
    mov dword [he_use], 4
    jmp .ok
.quot:
    cmp byte [esi + 1], 'q'
    jne .hash
    cmp byte [esi + 2], 'u'
    jne .no
    cmp byte [esi + 3], 'o'
    jne .no
    cmp byte [esi + 4], 't'
    jne .no
    cmp byte [esi + 5], ';'
    jne .no
    mov dword [he_ret], 0x22
    mov dword [he_use], 6
    jmp .ok
.hash:
    cmp byte [esi + 1], '#'
    jne .nbsp
    cmp byte [esi + 2], '3'
    jne .no
    cmp byte [esi + 3], '9'
    jne .no
    cmp byte [esi + 4], ';'
    jne .no
    mov dword [he_ret], 0x27
    mov dword [he_use], 5
    jmp .ok
.nbsp:
    cmp byte [esi + 1], 'n'
    jne .no
    cmp byte [esi + 2], 'b'
    jne .no
    cmp byte [esi + 3], 's'
    jne .no
    cmp byte [esi + 4], 'p'
    jne .no
    cmp byte [esi + 5], ';'
    jne .no
    mov dword [he_ret], 0x20
    mov dword [he_use], 6
    jmp .ok
.ok:
    popad
    mov eax, [he_ret]
    mov ecx, [he_use]
    ret
.no:
    mov dword [he_ret], 0
    mov dword [he_use], 0
    popad
    xor eax, eax
    xor ecx, ecx
    ret

; ---------------------------------------------------------------------------
;  http_tag_handle:处理一个标签(hr_tag_buf 里是去掉 '<' '>' 的内容)
; ---------------------------------------------------------------------------
http_tag_handle:
    pushad
    ; ---- 在 <script>/<style> 里:只认结束标签 ----
    cmp dword [hr_skip], 0
    je .normal
    cmp dword [hr_tag_end], 0
    je .out
    mov esi, hr_tag_buf
    mov edi, http_t_script
    call http_tag_eq
    test eax, eax
    jnz .end_skip
    mov esi, hr_tag_buf
    mov edi, http_t_style
    call http_tag_eq
    test eax, eax
    jz .skip_title
    jmp .end_skip
.skip_title:
    mov esi, hr_tag_buf
    mov edi, http_t_title
    call http_tag_eq
    test eax, eax
    jz .out
.end_skip:
    mov dword [hr_skip], 0
    jmp .out
.normal:
    ; <pre>
    mov esi, hr_tag_buf
    mov edi, http_t_pre
    call http_tag_eq
    test eax, eax
    jz .no_pre
    cmp dword [hr_tag_end], 0
    jne .pre_off
    mov dword [hr_pre], 1
    jmp .out
.pre_off:
    mov dword [hr_pre], 0
    jmp .out
.no_pre:
    ; <script> / <style> 开始 → 跳过文本
    mov esi, hr_tag_buf
    mov edi, http_t_script
    call http_tag_eq
    test eax, eax
    jz .no_script
    cmp dword [hr_tag_end], 0
    jne .out
    mov dword [hr_skip], 1
    jmp .out
.no_script:
    mov esi, hr_tag_buf
    mov edi, http_t_style
    call http_tag_eq
    test eax, eax
    jz .no_style
    cmp dword [hr_tag_end], 0
    jne .out
    mov dword [hr_skip], 1
    jmp .out
.no_style:
    ; <title> 开始 → 跳过文本(标题不进正文)
    mov esi, hr_tag_buf
    mov edi, http_t_title
    call http_tag_eq
    test eax, eax
    jz .no_title
    cmp dword [hr_tag_end], 0
    jne .out
    mov dword [hr_skip], 1
    jmp .out
.no_title:
    ; <br> → 换行
    mov esi, hr_tag_buf
    mov edi, http_t_br
    call http_tag_eq
    test eax, eax
    jz .no_br
    call http_newline
    jmp .out
.no_br:
    ; <hr> → 分隔线
    mov esi, hr_tag_buf
    mov edi, http_t_hr
    call http_tag_eq
    test eax, eax
    jz .no_hr
    call http_newline
    mov dword [hx_cnt], 40
.hr_loop:
    mov al, '-'
    call term_putc
    dec dword [hx_cnt]
    jnz .hr_loop
    call http_newline
    jmp .out
.no_hr:
    ; <img> → 占位符
    mov esi, hr_tag_buf
    mov edi, http_t_img
    call http_tag_eq
    test eax, eax
    jz .no_img
    mov esi, http_msg_img
    call term_print
    jmp .out
.no_img:
    ; ---- <form action=...>:记下提交地址(只支持 GET)----
    mov esi, hr_tag_buf
    mov edi, http_t_form
    call http_tag_eq
    test eax, eax
    jz .no_form
    cmp dword [hr_tag_end], 0
    jne .out
    mov esi, hr_tag_buf
    mov edi, http_t_action
    call http_attr
    test eax, eax
    jz .out
    mov esi, eax
    mov edi, http_form_action
    mov ecx, HTTP_FORM_ACTION_MAX
    call http_copy_tok
    mov dword [http_form_action_len], 1
    jmp .out
.no_form:
    ; ---- <input ...>:文本框→可输入标记;提交按钮→提交标记 ----
    mov esi, hr_tag_buf
    mov edi, http_t_input
    call http_tag_eq
    test eax, eax
    jz .no_input
    cmp dword [hr_tag_end], 0
    jne .out
    mov dword [hi_type], 0
    mov esi, hr_tag_buf
    mov edi, http_t_type
    call http_attr
    mov [hi_type], eax
    mov esi, hr_tag_buf
    mov edi, http_t_name
    call http_attr
    mov [hi_name], eax
    mov esi, hr_tag_buf
    mov edi, http_t_value
    call http_attr
    mov [hi_val], eax
    ; type:默认 text;submit/button/reset/image → 提交按钮;hidden/checkbox/radio 先不管
    mov esi, [hi_type]
    test esi, esi
    jz .inp_text
    mov edi, http_t_hidden
    call http_tag_eq
    test eax, eax
    jnz .out
    mov esi, [hi_type]
    mov edi, http_t_checkbox
    call http_tag_eq
    test eax, eax
    jnz .out
    mov esi, [hi_type]
    mov edi, http_t_radio
    call http_tag_eq
    test eax, eax
    jnz .out
    mov esi, [hi_type]
    mov edi, http_t_submit
    call http_tag_eq
    test eax, eax
    jnz .inp_submit
    mov esi, [hi_type]
    mov edi, http_t_button
    call http_tag_eq
    test eax, eax
    jnz .inp_submit
    mov esi, [hi_type]
    mov edi, http_t_reset
    call http_tag_eq
    test eax, eax
    jnz .inp_submit
    mov esi, [hi_type]
    mov edi, http_t_image
    call http_tag_eq
    test eax, eax
    jnz .inp_submit
.inp_text:
    mov eax, HTTP_MARKER_INPUT
    mov esi, [hi_name]
    mov edi, [hi_val]
    call http_marker_add
    jmp .out
.inp_submit:
    mov eax, HTTP_MARKER_SUBMIT
    mov esi, [hi_name]
    mov edi, [hi_val]
    call http_marker_add
    jmp .out
.no_input:
    ; ---- <button>提交按钮 ----
    mov esi, hr_tag_buf
    mov edi, http_t_button
    call http_tag_eq
    test eax, eax
    jz .try_a
    cmp dword [hr_tag_end], 0
    jne .out
    mov eax, HTTP_MARKER_SUBMIT
    xor esi, esi
    xor edi, edi
    call http_marker_add
    jmp .out
.try_a:
    ; <a href=...> → 收集链接并显示 [n]
    mov esi, hr_tag_buf
    mov edi, http_t_a
    call http_tag_eq
    test eax, eax
    jz .no_a
    cmp dword [hr_tag_end], 0
    jne .out
    call http_link_add
    jmp .out
.no_a:
    ; 块级标签:p/div/li/ul/tr/table/h1..h6 → 换行
    mov esi, hr_tag_buf
    mov edi, http_t_block
    call http_tag_eq
    test eax, eax
    jnz .block
    mov esi, hr_tag_buf
    mov edi, http_t_div
    call http_tag_eq
    test eax, eax
    jnz .block
    mov esi, hr_tag_buf
    mov edi, http_t_li
    call http_tag_eq
    test eax, eax
    jnz .block
    mov esi, hr_tag_buf
    mov edi, http_t_ul
    call http_tag_eq
    test eax, eax
    jnz .block
    mov esi, hr_tag_buf
    mov edi, http_t_tr
    call http_tag_eq
    test eax, eax
    jnz .block
    mov esi, hr_tag_buf
    mov edi, http_t_center
    call http_tag_eq
    test eax, eax
    jnz .block
    ; h1..h6:标签名以 'h' + 数字开头
    mov esi, hr_tag_buf
    cmp byte [esi], 'h'
    jne .out
    mov al, [esi + 1]
    cmp al, '1'
    jb .out
    cmp al, '6'
    ja .out
.block:
.block:
    cmp dword [hr_col], 0
    je .out
    call http_newline
.out:
    popad
    ret

; ---------------------------------------------------------------------------
;  http_render:esi=HTML 文本,ecx=长度 → 渲染到终端
; ---------------------------------------------------------------------------
http_render:
    pushad
    mov [hr_ptr], esi
    mov [hr_len], ecx
    mov dword [hr_state], 0
    mov dword [hr_skip], 0
    mov dword [hr_pre], 0
    mov dword [hr_col], 0
    mov dword [hr_space], 1
    mov dword [hr_tag_end], 0
    mov dword [hr_tag_len], 0
    mov dword [http_link_count], 0
    mov edi, http_link_kind
    xor eax, eax
    mov ecx, HTTP_MAX_LINKS / 4
    rep stosd
    mov dword [http_form_action_len], 0
    mov byte [http_form_action], 0
    xor ebx, ebx
.loop:
    cmp ebx, [hr_len]
    jae .done
    mov esi, [hr_ptr]
    movzx eax, byte [esi + ebx]
    inc ebx
    mov [hr_ch], al
    cmp dword [hr_state], 0
    jne .in_tag
    ; ---- 文本 ----
    mov al, [hr_ch]
    cmp al, '<'
    jne .text_char
    mov dword [hr_state], 1
    mov dword [hr_tag_len], 0
    mov dword [hr_tag_end], 0
    jmp .loop
.text_char:
    cmp dword [hr_skip], 0
    jne .loop
    ; 空白(空格/回车/换行/制表):<pre> 里原样,否则折叠
    cmp al, ' '
    je .space
    cmp al, 13
    je .space
    cmp al, 10
    je .space
    cmp al, 9
    je .space
    cmp al, '&'
    jne .plain
    push esi
    add esi, ebx
    dec esi
    call http_entity
    pop esi
    test eax, eax
    jz .emit_amp
    dec ecx
    add ebx, ecx
    call http_put
    jmp .loop
.emit_amp:
    mov al, '&'
    call http_put
    jmp .loop
.plain:
    cmp dword [hr_pre], 0
    jne .emit_plain
    ; 非 pre 下,前一个字符是空格则吃掉
    cmp dword [hr_space], 0
    je .emit_plain
    cmp al, ' '
    je .loop
.emit_plain:
    call http_put
    jmp .loop
.space:
    cmp dword [hr_pre], 0
    jne .emit_space
    cmp dword [hr_space], 0
    jne .loop
    mov al, ' '
    call http_put
    jmp .loop
.emit_space:
    mov al, [hr_ch]
    cmp al, ' '
    je .emit_space_ok
    mov al, 10
.emit_space_ok:
    call http_put
    jmp .loop
.in_tag:
    mov al, [hr_ch]
    cmp al, '>'
    je .tag_close
    ; 首次字符 '/':结束标签
    cmp dword [hr_tag_len], 0
    jne .tag_store
    cmp al, '/'
    jne .tag_store
    mov dword [hr_tag_end], 1
    jmp .loop
.tag_store:
    cmp dword [hr_tag_len], 92
    jae .loop
    mov edi, hr_tag_buf
    add edi, [hr_tag_len]
    mov [edi], al
    inc dword [hr_tag_len]
    jmp .loop
.tag_close:
    mov dword [hr_state], 0
    mov edi, hr_tag_buf
    add edi, [hr_tag_len]
    mov byte [edi], 0
    call http_tag_handle
    jmp .loop
.done:
    call http_newline
    popad
    ret

; ---------------------------------------------------------------------------
;  ; ---------------------------------------------------------------------------
;  http_put_dec:eax=十进制值 → 经 http_put 输出(维护列/折行)
;    破坏 eax/ebx/ecx/edx
; ---------------------------------------------------------------------------
http_put_dec:
    mov ebx, 10
    xor ecx, ecx
.pd_loop:
    xor edx, edx
    div ebx
    push edx
    inc ecx
    test eax, eax
    jnz .pd_loop
.pd_pop:
    pop eax
    add al, '0'
    call http_put
    dec ecx
    jnz .pd_pop
    ret

; ---------------------------------------------------------------------------
;  http_append_dec:eax=值,edi=目标 → 十进制追加到 [edi],edi 前移
;    破坏 eax/ebx/ecx/edx
; ---------------------------------------------------------------------------
http_append_dec:
    mov ebx, 10
    xor ecx, ecx
.apd_loop:
    xor edx, edx
    div ebx
    push edx
    inc ecx
    test eax, eax
    jnz .apd_loop
.apd_pop:
    pop eax
    add al, '0'
    stosb
    dec ecx
    jnz .apd_pop
    ret

; ---------------------------------------------------------------------------
;  http_strcpy:esi=源,edi=目标(含 NUL)
; ---------------------------------------------------------------------------
http_strcpy:
    pushad
    mov [hs_src], esi
    mov [hs_dst], edi
    mov esi, [hs_src]
    mov edi, [hs_dst]
.loop:
    lodsb
    stosb
    test al, al
    jnz .loop
    popad
    ret

; ---------------------------------------------------------------------------
;  http_link_add:从当前 <a ...> 标签里取 href,存进链接表并输出 "[n] "
;    -> eax=1 成功 / 0 无链接或已满
; ---------------------------------------------------------------------------
http_link_add:
    pushad
    ; 找 '='
    mov esi, hr_tag_buf
.scan:
    mov al, [esi]
    test al, al
    jz .fail
    cmp al, '='
    je .val
    inc esi
    jmp .scan
.val:
    inc esi
    cmp byte [esi], '"'
    jne .q2
    inc esi
    jmp .copy
.q2:
    cmp byte [esi], 39
    jne .copy
    inc esi
.copy:
    mov edi, http_link_tmp
.cp:
    mov al, [esi]
    test al, al
    jz .cp_done
    cmp al, '"'
    je .cp_done
    cmp al, 39
    je .cp_done
    cmp al, '>'
    je .cp_done
    mov [edi], al
    inc edi
    inc esi
    jmp .cp
.cp_done:
    mov byte [edi], 0
    cmp byte [http_link_tmp], 0
    je .fail
    cmp dword [http_link_count], HTTP_MAX_LINKS
    jae .fail
    mov eax, [http_link_count]
    imul eax, HTTP_LINK_SIZE
    mov edi, http_link_tab
    add edi, eax
    mov esi, http_link_tmp
.cp2:
    lodsb
    stosb
    test al, al
    jnz .cp2
    mov eax, [http_link_count]
    mov byte [http_link_kind + eax], HTTP_MARKER_LINK
    inc dword [http_link_count]
    ; 交互式浏览(view.asm):标记链接位置,view_buf_put 据此记录 "[n]" 的行列
    cmp dword [http_out_mode], 0
    je .no_capture
    mov dword [view_capture], 1
.no_capture:
    ; 输出 "[n] "
    mov al, '['
    call http_put
    mov eax, [http_link_count]
    call http_put_dec
    mov al, ']'
    call http_put
    mov al, ' '
    call http_put
    mov dword [view_capture], 0
    mov dword [hla_ret], 1
    popad
    mov eax, 1
    ret
.fail:
    mov dword [hla_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  http_resolve:esi=href,edi=输出缓冲 → 拼成 http://host[:port]/path 形式的
;    完整 URL(支持绝对 URL / 根相对 / 普通相对路径) -> eax=1/0
; ---------------------------------------------------------------------------
http_resolve:
    pushad
    mov [hrs_href], esi
    mov [hrs_dst], edi
    ; 绝对 URL?
    cmp byte [esi], 'h'
    jne .relative
    cmp byte [esi + 1], 't'
    jne .relative
    cmp byte [esi + 2], 't'
    jne .relative
    cmp byte [esi + 3], 'p'
    jne .relative
    mov edi, [hrs_dst]
    call http_strcpy
    mov dword [hrs_ret], 1
    jmp .done
.relative:
    mov edi, [hrs_dst]
    cmp dword [http_is_https], 0
    jne .use_https
    mov esi, http_abs_prefix
    call http_append
    jmp .after_scheme
.use_https:
    mov esi, http_abs_prefix_https
    call http_append
.after_scheme:
    mov esi, http_last_host
    call http_append
    movzx eax, word [http_last_port]
    cmp dword [http_is_https], 0
    je .cmp_http_port
    cmp eax, 443
    je .no_port
    jmp .append_port
.cmp_http_port:
    cmp eax, 80
    je .no_port
.append_port:
    mov al, ':'
    stosb
    movzx eax, word [http_last_port]
    call http_append_dec
.no_port:
    ; href 以 '/' 开头 = 根相对:直接追加,不拼目录
    mov esi, [hrs_href]
    cmp byte [esi], '/'
    jne .need_dir
    call http_append
    mov dword [hrs_ret], 1
    jmp .done
.need_dir:
    ; 目录部分 = http_last_path 到最后一个 '/'(含)
    mov esi, http_last_path
    xor ebx, ebx
    xor ecx, ecx
.dir_scan:
    mov al, [esi + ecx]
    test al, al
    jz .dir_done
    cmp al, '/'
    jne .dir_next
    mov ebx, ecx
.dir_next:
    inc ecx
    jmp .dir_scan
.dir_done:
    xor ecx, ecx
.dir_copy:
    cmp ecx, ebx
    ja .dir_copied
    mov esi, http_last_path
    mov al, [esi + ecx]
    stosb
    inc ecx
    jmp .dir_copy
.dir_copied:
    mov esi, [hrs_href]
    call http_append
    mov dword [hrs_ret], 1
.done:
    popad
    mov eax, [hrs_ret]
    ret

; ---------------------------------------------------------------------------
;  http_set_url:esi=URL 字符串 → http_host/http_port/http_path -> eax=1/0
;    内部借助 http_parse(它读 [cmd_arg]),临时替换 cmd_arg
; ---------------------------------------------------------------------------
http_set_url:
    pushad
    mov eax, [cmd_arg]
    mov [http_saved_arg], eax
    mov [cmd_arg], esi
    call http_parse
    mov ecx, [http_saved_arg]
    mov [cmd_arg], ecx
    mov [hsu_ret], eax
    popad
    mov eax, [hsu_ret]
    ret

; ---------------------------------------------------------------------------
;  http_status_code:从 tcp_rx_buf 响应头取状态码 -> eax(0=不是 HTTP)
; ---------------------------------------------------------------------------
http_status_code:
    pushad
    mov esi, [tcp_rx_ptr]
    cmp byte [esi], 'H'
    jne .no
    cmp byte [esi + 1], 'T'
    jne .no
    cmp byte [esi + 2], 'T'
    jne .no
    cmp byte [esi + 3], 'P'
    jne .no
.find_sp:
    cmp byte [esi], 0
    je .no
    cmp byte [esi], ' '
    je .sp
    inc esi
    jmp .find_sp
.sp:
    inc esi
    xor eax, eax
    mov ecx, 3
.digit:
    movzx edx, byte [esi]
    cmp dl, '0'
    jb .done
    cmp dl, '9'
    ja .done
    imul eax, eax, 10
    sub edx, '0'
    add eax, edx
    inc esi
    dec ecx
    jnz .digit
.done:
    mov [hsc_ret], eax
    popad
    mov eax, [hsc_ret]
    ret
.no:
    mov dword [hsc_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  http_location:3xx 且带 Location 头时,把目标 URL 拷到 http_target -> eax=1/0
; ---------------------------------------------------------------------------
http_location:
    pushad
    call http_status_code
    cmp eax, 301
    je .ok_code
    cmp eax, 302
    je .ok_code
    cmp eax, 303
    je .ok_code
    cmp eax, 307
    je .ok_code
    jmp .no
.ok_code:
    mov esi, [tcp_rx_ptr]
.scan:
    cmp byte [esi], 0
    je .no
    mov al, [esi]
    cmp al, 'L'
    je .try
    cmp al, 'l'
    je .try
.next:
.find_nl:
    cmp byte [esi], 0
    je .no
    cmp byte [esi], 10
    je .nl
    inc esi
    jmp .find_nl
.nl:
    inc esi
    jmp .scan
.try:
    mov edi, http_msg_loc
.tcmp:
    mov al, [edi]
    test al, al
    jz .tfound
    mov dl, [esi]
    or dl, 0x20
    cmp dl, al
    jne .next
    inc esi
    inc edi
    jmp .tcmp
.tfound:
.tskip:
    cmp byte [esi], ' '
    jne .tcopystart
    inc esi
    jmp .tskip
.tcopystart:
    mov edi, http_target
.tcopy:
    mov al, [esi]
    test al, al
    jz .tcopy_done
    cmp al, 13
    je .tcopy_done
    cmp al, 10
    je .tcopy_done
    mov [edi], al
    inc edi
    inc esi
    jmp .tcopy
.tcopy_done:
    mov byte [edi], 0
    cmp byte [http_target], 0
    je .no
    mov dword [hloc_ret], 1
    popad
    mov eax, 1
    ret
.no:
    mov dword [hloc_ret], 0
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  http_visit:用 http_host/http_port/http_path 访问一页并渲染(含 3xx 重定向)
; ---------------------------------------------------------------------------
http_visit:
    pushad
    mov dword [http_redirects], 0
    mov dword [http_home_mode], 0
.vloop:
    ; ---- 解析主机(数字 IP 或 DNS)----
    mov esi, http_host
    mov ecx, 0
.ip_scan:
    mov al, [esi]
    test al, al
    jz .ip_scan_done
    cmp al, '.'
    je .ip_next
    cmp al, '0'
    jb .not_ip
    cmp al, '9'
    ja .not_ip
.ip_next:
    inc esi
    inc ecx
    jmp .ip_scan
.ip_scan_done:
    test ecx, ecx
    jz .usage
    mov esi, http_host
    call net_parse_ip
    jc .usage
    mov [http_ip], eax
    jmp .resolved
.not_ip:
    mov esi, http_msg_resolve
    call term_print
    mov esi, http_host
    call term_print
    mov al, 10
    call term_putc
    mov esi, http_host
    call net_dns_lookup
    test eax, eax
    jz .dns_fail
    mov [http_ip], eax
    mov esi, http_msg_resolved
    call term_print
    mov esi, http_ip
    call net_print_ip
    mov al, 10
    call term_putc
.resolved:
    ; ---- 记住"当前页"作为相对链接/重定向的基准 ----
    mov esi, http_host
    mov edi, http_last_host
    call http_strcpy
    mov eax, [http_port]
    mov [http_last_port], ax
    mov esi, http_path
    mov edi, http_last_path
    call http_strcpy
    ; ---- 连接 ----
    mov esi, http_msg_get2
    call term_print
    mov esi, http_path
    call term_print
    mov esi, http_msg_from
    call term_print
    mov esi, http_ip
    call net_print_ip
    mov al, ':'
    call term_putc
    movzx eax, word [http_port]
    call term_print_dec
    mov al, 10
    call term_putc
    ; ---- 先拼好请求(https 也要用) ----
    call http_build_request
    cmp dword [http_is_https], 0
    jne .do_https
    mov eax, [http_ip]
    movzx edx, word [http_port]
    call tcp_connect
    test eax, eax
    jz .conn_fail
    mov esi, http_msg_conn
    call term_print
    ; ---- 发请求 ----
    mov esi, http_req_buf
    mov ecx, [http_req_len]
    call tcp_send
    test eax, eax
    jz .conn_fail
    jmp .after_send
.do_https:
    ; ---- TLS 客户端(C 模块):整段请求/响应都在这里完成 ----
    call tls_https_fetch
    cmp eax, -1
    je .conn_fail
    mov esi, http_msg_conn
    call term_print
.after_send:
    ; ---- 收响应(https 已直接拿到明文,跳过 TCP 收包循环) ----
    cmp dword [http_is_https], 0
    jne .recv_done
    mov dword [tcp_tries], 1200000
.recv_loop:
    cmp dword [tcp_rx_fin], 0
    jne .recv_done
    call net_poll_frame
    dec dword [tcp_tries]
    jnz .recv_loop
.recv_done:
    mov esi, http_msg_recv
    call term_print
    mov eax, [tcp_rx_len]
    call term_print_dec
    mov esi, http_msg_bytes
    call term_print
    ; ---- 3xx 重定向? ----
    call http_location
    test eax, eax
    jz .render
    cmp dword [http_redirects], 3
    jae .too_many
    mov esi, http_msg_redirect
    call term_print
    mov esi, http_target
    call term_print
    mov al, 10
    call term_putc
    ; Location 可能是绝对 URL / 根相对 / 相对路径 → 先用 http_resolve 补全
    mov esi, http_target
    mov edi, http_resolved
    call http_resolve
    test eax, eax
    jz .render
    mov esi, http_resolved
    call http_set_url
    test eax, eax
    jz .render
    inc dword [http_redirects]
    call tcp_close
    jmp .vloop
.too_many:
    mov esi, http_msg_redir_lim
    call term_print
    call tcp_close
    popad
    ret
.render:
    mov esi, [tcp_rx_ptr]
    mov ecx, [tcp_rx_len]
    call http_find_body
    test eax, eax
    jz .no_body
    mov esi, [tcp_rx_ptr]
    add esi, eax
    mov ecx, [tcp_rx_len]
    sub ecx, eax
    call http_render
    mov esi, http_msg_end
    call term_print
    call tcp_close
    popad
    ret
.no_body:
    mov esi, http_msg_nobody
    call term_print
    call tcp_close
    popad
    ret
.conn_fail:
    mov esi, http_msg_fail
    call term_print
    call tcp_close
    popad
    ret
.dns_fail:
    mov esi, http_msg_dnsfail
    call term_print
    popad
    ret
.usage:
    mov esi, http_msg_usage
    call term_print
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_browse:browse <url> —— 解析 URL 并访问渲染
; ---------------------------------------------------------------------------
cmd_browse:
    pushad
    cmp dword [net_present], 0
    je .absent
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    jne .have_url
    ; 不带参数 = 打开内置默认主页(mainpage.html,构建时嵌入)
    mov esi, http_msg_home
    call term_print
    mov dword [http_home_mode], 1
    call home_render
    popad
    ret
.have_url:
    call http_parse
    test eax, eax
    jz .usage
    call http_visit
    popad
    ret
.absent:
    mov esi, net_msg_absent
    call term_print
    popad
    ret
.usage:
    mov esi, http_msg_usage
    call term_print
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_links:列出上一页收集到的链接
; ---------------------------------------------------------------------------
cmd_links:
    pushad
    mov eax, [http_link_count]
    test eax, eax
    jz .none
    mov esi, links_msg_hdr
    call term_print
    mov eax, [http_link_count]
    call term_print_dec
    mov al, 10
    call term_putc
    xor ebx, ebx
.loop:
    cmp ebx, [http_link_count]
    jae .done
    mov eax, ebx
    inc eax
    call term_print_dec
    mov esi, links_msg_colon
    call term_print
    mov eax, ebx
    imul eax, HTTP_LINK_SIZE
    mov esi, http_link_tab
    add esi, eax
    call term_print
    mov al, 10
    call term_putc
    inc ebx
    jmp .loop
.done:
    popad
    ret
.none:
    mov esi, links_msg_none
    call term_print
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_follow:follow <n> —— 打开上一页第 n 个链接(相对链接自动补全)
; ---------------------------------------------------------------------------
cmd_follow:
    pushad
    cmp dword [net_present], 0
    je .absent
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .usage
    xor ebx, ebx
    xor ecx, ecx
.fp:
    mov al, [esi]
    test al, al
    jz .fp_done
    cmp al, '0'
    jb .usage
    cmp al, '9'
    ja .usage
    imul ebx, ebx, 10
    movzx eax, al
    sub eax, '0'
    add ebx, eax
    inc ecx
    inc esi
    jmp .fp
.fp_done:
    test ecx, ecx
    jz .usage
    test ebx, ebx
    jz .usage
    cmp ebx, [http_link_count]
    ja .usage
    dec ebx
    mov eax, ebx
    imul eax, HTTP_LINK_SIZE
    mov esi, http_link_tab
    add esi, eax
    cmp byte [esi], 0
    je .bad
    mov edi, http_target
    call http_resolve
    test eax, eax
    jz .bad
    mov esi, http_target
    call http_set_url
    test eax, eax
    jz .bad
    call http_visit
    popad
    ret
.bad:
    mov esi, follow_msg_bad
    call term_print
    popad
    ret
.usage:
    mov esi, follow_msg_usage
    call term_print
    popad
    ret
.absent:
    mov esi, net_msg_absent
    call term_print
    popad
    ret



; ===========================================================================
;  M9:表单输入框 / 提交按钮
; ===========================================================================

; ---------------------------------------------------------------------------
;  http_copy_tok:esi=源,edi=目标,ecx=目标缓冲上限(含结尾 0)
;    拷贝到空白/引号/'>'/0 为止,末尾写 0;edi 停在结尾 0 处
; ---------------------------------------------------------------------------
http_copy_tok:
    test ecx, ecx
    jz .done
    dec ecx
.cp:
    test ecx, ecx
    jz .done
    mov al, [esi]
    test al, al
    jz .done
    cmp al, ' '
    je .done
    cmp al, '"'
    je .done
    cmp al, 39
    je .done
    cmp al, '>'
    je .done
    mov [edi], al
    inc edi
    inc esi
    dec ecx
    jmp .cp
.done:
    mov byte [edi], 0
    ret

; ---------------------------------------------------------------------------
;  http_attr:esi=标签内容,edi=属性名(小写 ASCII,0 结尾)
;    → eax=属性值起点(指向标签缓冲内)/0=没有该属性
;    只认前面是空格或标签起点的 name=value / name='value' / name="value"
; ---------------------------------------------------------------------------
http_attr:
    pushad
    mov [ha_tag], esi
    mov [ha_name], edi
    mov dword [ha_ret], 0
    mov esi, [ha_tag]
.news:
    mov al, [esi]
    test al, al
    jz .out
    ; token 起点判断:第一个字符,或前一个字符是空格/引号
    cmp esi, [ha_tag]
    je .try
    mov dl, [esi - 1]
    cmp dl, ' '
    je .try
    cmp dl, '"'
    je .try
    cmp dl, 39
    je .try
    jmp .adv
.try:
    mov edi, [ha_name]
    mov edx, esi
.cmp:
    mov al, [edi]
    test al, al
    jz .cmp_ok
    mov cl, [edx]
    cmp cl, al
    jne .adv
    inc edi
    inc edx
    jmp .cmp
.cmp_ok:
    cmp byte [edx], '='
    jne .adv
    inc edx
    mov al, [edx]
    cmp al, '"'
    je .skip_q
    cmp al, 39
    jne .set
.skip_q:
    inc edx
.set:
    mov [ha_ret], edx
    jmp .out
.adv:
    inc esi
    jmp .news
.out:
    popad
    mov eax, [ha_ret]
    ret

; ---------------------------------------------------------------------------
;  http_marker_add:eax=种类(HTTP_MARKER_*),esi=name 指针/0,edi=value 指针/0
;    登记标记(输入框额外拷 name/value),输出 "[n] "(走 http_put,兼容 view)
; ---------------------------------------------------------------------------
http_marker_add:
    pushad
    mov [hma_kind], eax
    mov [hma_name], esi
    mov [hma_val], edi
    mov ebx, [http_link_count]
    cmp ebx, HTTP_MAX_LINKS
    jae .out
    mov al, [hma_kind]
    mov [http_link_kind + ebx], al
    ; 输入框/提交按钮才需要 name/value
    cmp eax, HTTP_MARKER_INPUT
    je .fields
    cmp eax, HTTP_MARKER_SUBMIT
    je .fields
    jmp .emit
.fields:
    ; name
    mov eax, ebx
    imul eax, HTTP_INPUT_NAME_MAX
    mov edi, http_input_name
    add edi, eax
    mov esi, [hma_name]
    test esi, esi
    jz .no_name
    mov ecx, HTTP_INPUT_NAME_MAX
    call http_copy_tok
.no_name:
    ; value
    mov eax, ebx
    imul eax, HTTP_INPUT_VAL_MAX
    mov edi, http_input_val
    add edi, eax
    mov esi, [hma_val]
    test esi, esi
    jz .no_val
    mov ecx, HTTP_INPUT_VAL_MAX
    call http_copy_tok
.no_val:
.emit:
    inc dword [http_link_count]
    cmp dword [http_out_mode], 0
    je .nocap
    mov dword [view_capture], 1
.nocap:
    mov al, '['
    call http_put
    mov eax, [http_link_count]
    call http_put_dec
    mov al, ']'
    call http_put
    mov al, ' '
    call http_put
    mov dword [view_capture], 0
.out:
    popad
    ret

; ---------------------------------------------------------------------------
;  http_urlenc:esi=源串(0 结尾),edi=目标 → 逐字节 URL 编码,edi 前移到结尾
;    空格→'+';字母数字与 -._~ 直传;其余 %XX
; ---------------------------------------------------------------------------
http_urlenc:
    mov [hue_src], esi
    mov [hue_dst], edi
    mov esi, [hue_src]
    mov edi, [hue_dst]
.loop:
    movzx eax, byte [esi]
    test eax, eax
    jz .done
    inc esi
    mov [hue_ch], eax
    cmp al, ' '
    je .space
    cmp al, '0'
    jb .pct
    cmp al, '9'
    jbe .keep
    cmp al, 'A'
    jb .chk2
    cmp al, 'Z'
    jbe .keep
    cmp al, 'a'
    jb .chk2
    cmp al, 'z'
    jbe .keep
.chk2:
    cmp al, '-'
    je .keep
    cmp al, '.'
    je .keep
    cmp al, '_'
    je .keep
    cmp al, '~'
    je .keep
.pct:
    mov al, '%'
    stosb
    mov eax, [hue_ch]
    mov ebx, eax
    shr eax, 4
    mov al, [http_hex + eax]
    stosb
    mov eax, ebx
    and eax, 0x0F
    mov al, [http_hex + eax]
    stosb
    jmp .loop
.space:
    mov al, '+'
    stosb
    jmp .loop
.keep:
    mov eax, [hue_ch]
    stosb
    jmp .loop
.done:
    mov [http_urlenc_out], edi
    ret

; ---------------------------------------------------------------------------
;  http_form_submit:用当前页面里记下的表单拼提交 URL(GET)
;    → eax=URL 长度(0=失败);URL 在 http_submit_url
; ---------------------------------------------------------------------------
http_form_submit:
    pushad
    mov dword [http_submit_len], 0
    ; 1) 解析 action:没有就退回当前路径
    mov esi, http_form_action
    cmp dword [http_form_action_len], 0
    jne .have
    mov esi, http_last_path
.have:
    mov edi, http_submit_url
    call http_resolve
    test eax, eax
    jz .fail
    ; 2) 找到 URL 结尾
    mov edi, http_submit_url
.sl:
    cmp byte [edi], 0
    je .end
    inc edi
    jmp .sl
.end:
    mov dword [hfs_any], 0
    xor ebx, ebx
.fields:
    cmp ebx, [http_link_count]
    jae .finish
    cmp byte [http_link_kind + ebx], HTTP_MARKER_INPUT
    jne .next
    mov eax, ebx
    imul eax, HTTP_INPUT_NAME_MAX
    mov esi, http_input_name
    add esi, eax
    cmp byte [esi], 0
    je .next
    ; 分隔符
    cmp dword [hfs_any], 0
    jne .amp
    mov al, '?'
    stosb
    jmp .name
.amp:
    mov al, '&'
    stosb
.name:
    mov dword [hfs_any], 1
    ; 字段名(直接拷)
.cn:
    lodsb
    test al, al
    jz .cn_done
    stosb
    jmp .cn
.cn_done:
    mov al, '='
    stosb
    ; 字段值(编码)
    mov eax, ebx
    imul eax, HTTP_INPUT_VAL_MAX
    mov esi, http_input_val
    add esi, eax
    call http_urlenc
    mov edi, [http_urlenc_out]
.next:
    inc ebx
    jmp .fields
.finish:
    mov byte [edi], 0
    mov eax, edi
    mov ecx, http_submit_url
    sub eax, ecx
    mov [http_submit_len], eax
    popad
    mov eax, [http_submit_len]
    ret
.fail:
    popad
    xor eax, eax
    ret

; ===========================================================================
;  数据
; ===========================================================================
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
net_msg_rxbuf    db '  rx buf  @', 0
net_msg_rxcap    db '  cap ', 0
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
net_icmp_id      dw NET_ICMP_ID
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
ip_msg_mask      db '  mask ', 0
ip_msg_gw        db '  gw ', 0
ip_msg_dns       db 'dns ', 0
ip_msg_mac       db '  mac ', 0
ip_msg_arp       db 'arp cache: ', 0
ip_msg_row       db '  ', 0
ip_msg_is        db ' is ', 0

; ---- M4:UDP/DHCP/DNS 用到的数据 ----
net_netmask      db 255, 255, 255, 0
net_dns_ip       db 10, 0, 2, 3
net_dns_lease    dd 0
net_src_zero     dd 0
udp_buf          times 1600 db 0
udp_rx_buf       times 2048 db 0
udp_src_ip       dd 0
udp_src_port     dw 0
udp_dst_port     dw 0
udp_payload_len  dd 0
udp_ready        dd 0
udp_rx_cnt       dd 0
udp_tx_cnt       dd 0
udp_ip_hdr       dd 0
us_payload       dd 0
us_len           dd 0
us_sport         dd 0
us_dport         dd 0
us_dst           dd 0
us_ret           dd 0
uw_port          dd 0
uw_tries         dd 0
uw_ret           dd 0
do_buf           dd 0
do_code          dd 0
do_ret           dd 0
do_retlen        dd 0
dhcp_buf         times 600 db 0
dhcp_len         dd 0
dhcp_xid         dd 0
dhcp_req_ip      dd 0
dhcp_server_id   dd 0
dhcp_ret         dd 0
db_type          db 0
tmp_ip           dd 0
dns_buf          times 600 db 0
dns_len          dd 0
dns_ancount      dd 0
dns_type         dd 0
dns_rdlen        dd 0
dns_ret          dd 0
net_dns_ans      dd 0
dnb_name         dd 0

dhcp_msg_discover db 'dhcp: DHCPDISCOVER ...', 10, 0
dhcp_msg_offer    db 'dhcp: OFFER ip=', 0
dhcp_msg_server   db '  server ', 0
dhcp_msg_request  db 'dhcp: DHCPREQUEST ...', 10, 0
dhcp_msg_ack      db 'dhcp: ACK ', 0
dhcp_msg_ip       db '  ip=', 0
dhcp_msg_mask     db '  mask=', 0
dhcp_msg_gw       db '  gw=', 0
dhcp_msg_dns      db '  dns=', 0
dhcp_msg_timeout  db 'dhcp: timeout, no DHCP reply (10.0.2.2:67)', 10, 0
dns_msg_head      db 'dns: ', 0
dns_msg_arrow     db ' -> ', 0
dns_msg_fail      db 'dns: no reply from ', 0
dns_msg_usage     db 'usage: dns <name>', 10, 0

; ---- M5:TCP 用到的数据 ----
ns16_ret        dd 0
tcp_ck_len      dd 0
tcp_ck_ptr      dd 0
tcp_ck_sum      dd 0
tcp_flags_tmp   dd 0
tcp_tx_payload  dd 0
tcp_tx_len      dd 0
tcp_seg_len     dd 0
tcp_seg_buf     times 1500 db 0
tcp_pseudo      times 12 db 0
tcp_ret         dd 0
twa_want        dd 0
twa_tries       dd 0
twa_ret         dd 0
ts_data         dd 0
ts_len          dd 0
ts_ret          dd 0
tcp_state       dd 0
tcp_dst_ip      dd 0
tcp_dst_port    dw 0
tcp_src_port    dw 0
tcp_snd_iss     dd 0
tcp_snd_nxt     dd 0
tcp_snd_una     dd 0
tcp_rcv_nxt     dd 0
tcp_rx_ptr      dd 0                  ; TCP 接收缓冲基址(pmem 大缓冲或静态回退)
tcp_rx_cap      dd TCP_RX_SMALL_CAP   ; 当前接收缓冲容量
tcp_rx_static   times 16384 db 0      ; pmem 分配失败时的回退缓冲
tcp_rx_len      dd 0
tcp_rx_fin      dd 0
tcp_rst         dd 0
tcp_tries       dd 0
; tcp_stream_read 的局部量
 tsr_buf         dd 0
 tsr_cap         dd 0
 tsr_tries       dd 0
tsr_start       dd 0
 tsr_n           dd 0
 tsr_ret         dd 0
tcp_ip_ptr      dd 0
tcp_ip_hlen     dd 0
tcp_hdr_ptr     dd 0
tcp_hdr_len     dd 0
tcp_payload_len dd 0
tcp_raw_len     dd 0
tcp_tmp_ip      dd 0
tcp_ip_str      times 32 db 0
tcp_line_buf    times 128 db 0
tcp_req_buf     db 'GET / HTTP/1.0', 13, 10, 13, 10
tcp_req_len     equ $ - tcp_req_buf

tcp_msg_conn     db 'tcp: connecting to ', 0
tcp_msg_established db 'tcp: established (SYN-ACK ok)', 10, 0
tcp_msg_sent     db 'tcp: sent ', 0
tcp_msg_bytes    db ' bytes', 10, 0
tcp_msg_recv     db 'tcp: received ', 0
tcp_msg_response db 'tcp: response: ', 0
tcp_msg_closed   db 'tcp: closed', 10, 0
tcp_msg_fail     db 'tcp: connect failed (no SYN-ACK)', 10, 0
tcp_msg_hint     db '  (QEMU user net: try 10.0.2.100:<port> with guestfwd, or a real host)', 10, 0
tcp_msg_usage    db 'usage: tcp <a.b.c.d>[:port]', 10, 0

; ---- M6:HTTP/HTML 浏览器用到的数据 ----
ha_src          dd 0
ha_dst          dd 0
ha_end          dd 0
htt_ret         dd 0
hte_a           dd 0
hte_b           dd 0
hte_ret         dd 0
he_ptr          dd 0
he_ret          dd 0
he_use          dd 0
hfb_ptr         dd 0
hfb_len         dd 0
hfb_ret         dd 0
hp_ch           dd 0
hp_w            dd 0
hp_need         dd 0
hp_cp           dd 0
hx_cnt          dd 0
hr_ptr          dd 0
hr_len          dd 0
hr_state        dd 0
hr_skip         dd 0
hr_pre          dd 0
hr_col          dd 0
hr_space        dd 0
hr_tag_len      dd 0
hr_tag_end      dd 0
hr_ch           dd 0
hr_tag_buf      times 96 db 0
http_ret        dd 0
http_is_https   dd 0
http_host       times 64 db 0
http_path       times 128 db 0
http_port       dw 80
http_ip         dd 0
http_req_buf    times HTTP_REQ_MAX db 0
http_req_len    dd 0

http_t_script   db 'script', 0
http_t_style    db 'style', 0
http_t_title    db 'title', 0
http_t_center   db 'center', 0
http_t_pre      db 'pre', 0
http_t_br       db 'br', 0
http_t_hr       db 'hr', 0
http_t_img      db 'img', 0
http_t_block    db 'p', 0
http_t_div      db 'div', 0
http_t_li       db 'li', 0
http_t_ul       db 'ul', 0
http_t_tr       db 'tr', 0

http_msg_get      db 'GET ', 0
http_msg_http10   db ' HTTP/1.0', 13, 10, 0
http_msg_host     db 'Host: ', 0
http_msg_crlf     db 13, 10, 0
http_msg_connclose db 'Connection: close', 0
http_msg_accept   db 'Accept: text/html, text/plain, text/*', 13, 10, 0
http_msg_accept_enc db 'Accept-Encoding: identity', 13, 10, 0
http_msg_ua       db 'User-Agent: w3m/0.5.3', 13, 10, 0
http_msg_accept_lang db 'Accept-Language: zh-CN,zh;q=0.9,en;q=0.8', 13, 10, 0
http_msg_get2     db 'browse: GET ', 0
http_msg_from     db ' from ', 0
http_msg_conn     db 'browse: connected, waiting for response...', 10, 0
http_msg_recv     db 'browse: received ', 0
http_msg_bytes    db ' bytes of HTTP response', 10, 0
http_msg_end      db 'browse: done (connection closed)', 10, 0
http_msg_nobody   db 'browse: no HTTP body found (bad response?)', 10, 0
http_msg_fail     db 'browse: connect failed (no SYN-ACK)', 10, 0
http_msg_dnsfail  db 'browse: DNS lookup failed', 10, 0
http_msg_resolve  db 'browse: resolving ', 0
http_msg_resolved db 'browse: resolved -> ', 0
http_msg_img      db '[image]', 0
http_msg_usage    db 'usage: browse <host|ip>[:port][/path]', 10, 0
http_msg_home     db 'browse: about:home (built-in mainpage)', 10, 0
http_home_mode    dd 0
http_t_a         db 'a', 0
http_msg_loc     db 'location:', 0
http_abs_prefix  db 'http://', 0
http_abs_prefix_https db 'https://', 0
http_msg_redirect db 'browse: redirect -> ', 0
http_msg_redir_lim db 'browse: too many redirects', 10, 0
follow_msg_bad   db 'follow: invalid link number (see links)', 10, 0
follow_msg_usage db 'usage: follow <n>   (n from links)', 10, 0
links_msg_hdr    db 'links: ', 0
links_msg_colon  db ': ', 0
links_msg_none   db 'links: no links on the last page (browse a page first)', 10, 0
http_link_tab    times HTTP_MAX_LINKS * HTTP_LINK_SIZE db 0
http_link_count  dd 0
http_out_mode    dd 0                   ; 0=输出到终端 1=写 view.asm 页面缓冲
http_link_tmp    times 128 db 0
http_target      times 256 db 0
http_resolved    times 256 db 0
http_saved_arg   dd 0
http_redirects   dd 0
http_last_host   times 64 db 0
http_last_port   dw 80
http_last_path   times 128 db 0
hla_ret          dd 0
hloc_ret         dd 0
hsc_ret          dd 0
hrs_href         dd 0
hrs_dst          dd 0
hrs_ret          dd 0
hsu_ret          dd 0
hs_src           dd 0
hs_dst           dd 0


; ---- M9:表单(输入框/提交按钮)用到的数据 ----
http_link_kind   times HTTP_MAX_LINKS db 0
http_input_name  times HTTP_MAX_LINKS * HTTP_INPUT_NAME_MAX db 0
http_input_val   times HTTP_MAX_LINKS * HTTP_INPUT_VAL_MAX db 0
http_form_action times HTTP_FORM_ACTION_MAX db 0
http_form_action_len dd 0
http_submit_url  times HTTP_SUBMIT_URL_MAX db 0
http_submit_len  dd 0
http_urlenc_out  dd 0
hue_src          dd 0
hue_dst          dd 0
hue_ch           dd 0
hfs_any          dd 0
ha_tag           dd 0
ha_name          dd 0
ha_ret           dd 0
hma_kind         dd 0
hma_name         dd 0
hma_val          dd 0
hi_type          dd 0
hi_name          dd 0
hi_val           dd 0
http_hex         db '0123456789ABCDEF', 0
http_msg_form_none db 'view: form has no action URL', 10, 0
http_t_form      db 'form', 0
http_t_input     db 'input', 0
http_t_button    db 'button', 0
http_t_type      db 'type', 0
http_t_name      db 'name', 0
http_t_value     db 'value', 0
http_t_action    db 'action', 0
http_t_hidden    db 'hidden', 0
http_t_submit    db 'submit', 0
http_t_reset     db 'reset', 0
http_t_image     db 'image', 0
http_t_checkbox  db 'checkbox', 0
http_t_radio     db 'radio', 0
