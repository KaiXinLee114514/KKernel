; ============================================================================
;  KKernel 32-bit — SMP P0 (最小对称多处理里程碑):
;    BSP 通过 xAPIC(MMIO 0xFEE00000, 用 paging_map 映射一页)INIT-SIPI-SIPI
;    拉起 AP;AP 从 0x8000 的实模式 trampoline 进入 32 位保护模式(载入 BSP
;    的 CR0/CR3/CR4 与内核 GDT),然后跳到 kernel 里的 ap32_entry 等命令。
;    不解析 ACPI MADT:盲发 APIC ID 1..SMP_MAX_AP,谁来报到算谁。
;    AP 全程 IF=0,不碰 PIC/PIT/IDT 里的任何中断入口,所以 8259 那套完全不动。
;
;  入口:
;    smp_init   — 内核初始化时调用(可带 IF=1,内部自己 pushfd/cli)
;    cmd_smp    — shell `smp` 命令:打印在线 CPU/APIC ID + 双核并发压测
;
;  ★ 注意:本文件会被 %include 在 kernel/start.asm 末尾(flat binary, ORG
;    0x10000)。trampoline 里用 T(x) 计算"复制到 0x8000 之后"的地址。
; ============================================================================

SMP_TRAMP_ADDR equ 0x8000
SMP_MAX_AP     equ 8
AP_STACK_SIZE  equ 4096
LAPIC_BASE     equ 0xFEE00000
SMP_MMIO_FLAGS equ 0x1B              ; P|RW|PWT|PCD(和 e1000 BAR 一样)

; ---- 带进 trampoline 的固定偏移(在 0x8000 处运行时用)----
%define T(x) (SMP_TRAMP_ADDR + ((x) - smp_tramp_start))

[bits 32]

; ============================================================================
;  smp_init: BSP 侧 — 映射 LAPIC、复制 trampoline、开 LAPIC、逐个 AP 发 INIT/SIPI
;  调用点:kmain 在 paging_init 之后、ime_load 附近(此时键盘已开 IF,故自己 cli)
; ============================================================================
smp_init:
    pushfd
    cli
    pushad
    ; ---- 1) 映射 LAPIC MMIO(4 KiB,UNCACHED)----
    mov eax, LAPIC_BASE
    mov ebx, LAPIC_BASE
    mov ecx, SMP_MMIO_FLAGS
    call paging_map
    jc .no_lapic
    ; ---- 2) 复制 trampoline 到 0x8000 ----
    mov esi, smp_tramp_start
    mov edi, SMP_TRAMP_ADDR
    mov ecx, smp_tramp_end - smp_tramp_start
    cld
    rep movsb
    ; ---- 3) 填 AP 启动状态:CR0/CR3/CR4(BSP 当前值)----
    mov eax, cr0
    mov [T(tramp_state)+0], eax
    mov eax, cr3
    mov [T(tramp_state)+4], eax
    mov eax, cr4
    mov [T(tramp_state)+8], eax
    ; 保存 BSP 的 GDTR(AP 进保护模式后用它载入内核 GDT,选 0x08/0x10)
    sgdt [smp_gdt_desc]
    ; ---- 3b) 给每个 AP 从物理页池借一页当栈(静态 32 KiB 会挤爆 256 KiB 镜像)----
    mov dword [smp_alloc_idx], 0
.alloc_stacks:
    call pmem_alloc
    test eax, eax
    jz .no_lapic                      ; 页池空了:放弃 SMP,不影响单核启动
    mov ebx, [smp_alloc_idx]
    mov [smp_ap_stack + ebx * 4], eax
    inc ebx
    mov [smp_alloc_idx], ebx
    cmp ebx, SMP_MAX_AP
    jb .alloc_stacks
    ; ---- 4) 开 LAPIC:IA32_APIC_BASE(0x1B) bit11=1 ----
    mov ecx, 0x1B
    rdmsr
    or eax, 0x800
    wrmsr
    ; SPIV(0xF0): bit8=APIC enable,伪中断向量 0xFF
    mov edi, LAPIC_BASE
    mov dword [edi + 0xF0], 0x1FF
    ; ---- 5) 清状态 ----
    mov dword [smp_online], 0
    xor eax, eax
    mov edi, smp_flags
    mov ecx, 64                       ; 256 字节
    cld
    rep stosd
    mov byte [smp_go], 0
    ; ---- 6) 依次拉 AP:APIC ID 1..SMP_MAX_AP ----
    xor ebx, ebx
.ap_loop:
    inc ebx
    cmp ebx, SMP_MAX_AP
    ja .ap_done
    mov [smp_ap_id], ebx
    ; INIT assert: delivery=101, level=1 -> 0x4500
    mov edx, 0x4500
    call smp_send_icr
    mov ecx, 20000000                 ; ~20ms
    call smp_delay_tsc
    ; INIT deassert: 0x8500
    mov edx, 0x8500
    call smp_send_icr
    mov ecx, 2000000
    call smp_delay_tsc
    ; SIPI: vector 0x08(trampoline @0x8000), delivery=110, level=1 -> 0x4608
    mov edx, 0x4608
    call smp_send_icr
    mov ecx, 2000000
    call smp_delay_tsc
    mov edx, 0x4608
    call smp_send_icr
    ; ---- 7) 等这个 AP 上线(最多 ~300ms),超时认为后面没有更多核 ----
    mov dword [smp_timeout], 300000000
.wait_ap:
    mov eax, [smp_online]
    cmp eax, ebx
    jae .ap_next                      ; 上线数 >= id => 该 AP 已响应
    mov ecx, 20000000
    call smp_delay_tsc
    sub dword [smp_timeout], 20000000
    jg .wait_ap
    jmp .ap_done                      ; 超时
.ap_next:
    jmp .ap_loop
.ap_done:
    popad
    popfd
    ret
.no_lapic:
    popad
    popfd
    ret

; ---------------------------------------------------------------------------
;  smp_send_icr: 目标 APIC ID 在 [smp_ap_id],edx=ICR low(触发发送)
; ---------------------------------------------------------------------------
smp_send_icr:
    pushad
    mov edi, LAPIC_BASE
.bsy:
    mov eax, [edi + 0x300]
    test eax, 0x1000                  ; ICR busy
    jnz .bsy
    mov eax, [smp_ap_id]
    shl eax, 24
    mov [edi + 0x310], eax            ; ICR high: 目标 APIC ID
    mov [edi + 0x300], edx            ; ICR low: 触发
.wait:
    mov eax, [edi + 0x300]
    test eax, 0x1000
    jnz .wait
    popad
    ret

; ---------------------------------------------------------------------------
;  smp_delay_tsc: ecx = 等待的 TSC 周期数(粗延时,不依赖中断/PIT)
; ---------------------------------------------------------------------------
smp_delay_tsc:
    push eax
    push edx
    push ebx
    push esi
    rdtsc
    add eax, ecx
    adc edx, 0
    mov ebx, eax                      ; 目标低 32 位
    mov esi, edx                      ; 目标高 32 位
.rd:
    rdtsc
    cmp edx, esi
    jb .rd
    ja .done
    cmp eax, ebx
    jb .rd
.done:
    pop esi
    pop ebx
    pop edx
    pop eax
    ret

; ---------------------------------------------------------------------------
;  cmd_smp: shell `smp` — 打印在线 CPU 数 + AP 的 APIC ID,然后压测
; ---------------------------------------------------------------------------
cmd_smp:
    pushad
    call console_lock                ; 整条命令/压测输出独占控制台(可递归;term_print 再拿一次)
    mov esi, msg_smp
    call term_print
    mov eax, [smp_online]
    inc eax
    call term_print_dec
    mov esi, msg_smp_cpu
    call term_print
    xor ebx, ebx
.list:
    cmp ebx, 256
    jae .list_done
    cmp byte [smp_flags + ebx], 0
    je .skip
    mov eax, ebx
    call term_print_dec
    mov esi, msg_smp_sp
    call term_print
.skip:
    inc ebx
    jmp .list
.list_done:
    cmp dword [smp_online], 0
    jne .nl
    mov esi, msg_smp_zero
    call term_print
.nl:
    mov al, 10
    call term_putc
    call smp_stress
    call console_unlock
    popad
    ret

; ---------------------------------------------------------------------------
;  smp_stress: BSP 与所有在线 AP 各做 smp_n 次:
;    (1) lock inc dword [smp_counter]       (原子,应精确 == (1+AP)*n)
;    (2) 自旋锁保护下 inc dword [smp_locked] (普通 RMW,应同样精确)
;  用 cli 保证 BSP 这一轮不被 shell 线程切换打断(AP 自己始终 IF=0)。
; ---------------------------------------------------------------------------
smp_stress:
    pushfd
    cli
    pushad
    mov dword [smp_counter], 0
    mov dword [smp_locked], 0
    mov dword [smp_ap_done], 0
    mov byte [smp_go], 1
    ; BSP: lock inc 部分
    mov ecx, [smp_n]
.bsp_atom:
    lock inc dword [smp_counter]
    dec ecx
    jnz .bsp_atom
    ; BSP: 自旋锁部分
    mov ecx, [smp_n]
.bsp_lock:
    mov al, 1
.bsp_spin:
    xchg al, [smp_lock]
    test al, al
    jnz .bsp_spin
    inc dword [smp_locked]
    mov byte [smp_lock], 0
    dec ecx
    jnz .bsp_lock
    ; 等 AP 全部完成
.wait_ap:
    mov eax, [smp_ap_done]
    cmp eax, [smp_online]
    jae .ap_ready
    pause
    jmp .wait_ap
.ap_ready:
    mov byte [smp_go], 0              ; 放 AP 回等待态
    ; 期望值 = (1 + AP 数) * n
    mov ecx, [smp_online]
    inc ecx
    mov eax, [smp_n]
    imul eax, ecx
    mov [smp_expected], eax
    ; 恢复 IF 再打印(console_mutex 由 cmd_smp 持有,别的 shell 线程不会并发跑 smp)
    popad
    popfd
    pushad
    ; 打印
    mov esi, msg_smp_st
    call term_print
    mov eax, [smp_counter]
    call term_print_dec
    mov esi, msg_smp_lk
    call term_print
    mov eax, [smp_locked]
    call term_print_dec
    mov esi, msg_smp_exp
    call term_print
    mov eax, [smp_expected]
    call term_print_dec
    mov eax, [smp_counter]
    cmp eax, [smp_expected]
    jne .fail
    mov eax, [smp_locked]
    cmp eax, [smp_expected]
    jne .fail
    mov esi, msg_smp_pass
    call term_print
    jmp .done
.fail:
    mov esi, msg_smp_fail
    call term_print
.done:
    popad
    ret

; ============================================================================
;  数据
; ============================================================================
align 8
smp_online   dd 0
smp_flags    times 256 db 0
smp_go       db 0                    ; 0=AP 等待; 1=开始压测
smp_n        dd 20000                ; 每核迭代次数
smp_counter  dd 0                    ; lock inc 原子计数器
smp_locked   dd 0                    ; 自旋锁保护的普通计数器
smp_ap_done  dd 0                    ; 完成压测的 AP 数
smp_expected dd 0
smp_timeout  dd 0
smp_alloc_idx dd 0
smp_ap_id    dd 0
smp_ap_stack times SMP_MAX_AP dd 0   ; 每个 AP 的栈页基址(页池借的)
smp_lock     db 0                    ; 自旋锁
smp_gdt_desc times 6 db 0            ; sgdt 保存的 BSP GDTR
msg_smp      db 'smp: ', 0
msg_smp_cpu  db ' CPU(s) online; APs: ', 0
msg_smp_sp   db ' ', 0
msg_smp_zero db 'BSP only', 0
msg_smp_st   db 'smp stress: atomic=', 0
msg_smp_lk   db ' locked=', 0
msg_smp_exp  db ' expected=', 0
msg_smp_pass db ' (PASS)', 10, 0
msg_smp_fail db ' (FAIL)', 10, 0

; ============================================================================
;  AP trampoline(复制到 0x8000 执行;内部用 T(x) 的固定偏移)
;  0x8000: 实模式入口 → 32 位保护模式 → 跳进 kernel 的 ap32_entry
; ============================================================================
align 16
smp_tramp_start:
[bits 16]
    cli
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov sp, 0x7000
    o32 lgdt [T(tramp_gdt32_desc)]
    mov eax, cr0
    or eax, 1                          ; PE=1
    mov cr0, eax
    jmp dword 0x08:T(tramp_pm32)

[bits 32]
tramp_pm32:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    ; 载入 BSP 的 CR4 / CR3 / CR0(CR0 带 PG=1,这一步打开分页)
    mov eax, [T(tramp_state)+8]
    mov cr4, eax
    mov eax, [T(tramp_state)+4]
    mov cr3, eax
    mov eax, [T(tramp_state)+0]
    mov cr0, eax
    ; 换到 BSP 的内核 GDT(0x08 内核代码 / 0x10 内核数据)
    lgdt [smp_gdt_desc]
    jmp dword 0x08:ap32_entry

align 8
tramp_gdt32:
    dq 0
    dw 0xFFFF
    dw 0x0000
    db 0x00
    db 0x9A
    db 0xCF
    db 0x00
    dw 0xFFFF
    dw 0x0000
    db 0x00
    db 0x92
    db 0xCF
    db 0x00
tramp_gdt32_desc:
    dw 23
    dd T(tramp_gdt32)
align 8
tramp_state:
    dd 0                                ; cr0
    dd 0                                ; cr3
    dd 0                                ; cr4
smp_tramp_end:

; ============================================================================
;  AP 入口(kernel 里,32 位保护模式)
;  AP 的 IF 从 SIPI 起一直是 0;不打开 LAPIC SPIV,不接任何中断。
; ============================================================================
align 16
ap32_entry:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    lidt [idt_desc]
    ; APIC ID = LAPIC 0xFEE00020 >> 24
    mov eax, [LAPIC_BASE + 0x20]
    shr eax, 24
    mov edx, eax
    ; 选自身栈:smp_init 从页池借的一页,栈顶 = 页基址 + 4 KiB
    and eax, 7
    mov esp, [smp_ap_stack + eax * 4]
    add esp, AP_STACK_SIZE
    xor ebp, ebp
    ; 置在线标志 + 计数
    mov byte [smp_flags + edx], 1
    lock inc dword [smp_online]
.ap_wait:
    ; 等 BSP 把 smp_go 置 1
    cmp byte [smp_go], 0
    je .ap_wait
    ; ---- 压测: atomic lock inc 部分 ----
    mov ecx, [smp_n]
.ap_atom:
    lock inc dword [smp_counter]
    dec ecx
    jnz .ap_atom
    ; ---- 压测: 自旋锁部分 ----
    mov ecx, [smp_n]
.ap_lock:
    mov al, 1
.ap_spin:
    xchg al, [smp_lock]
    test al, al
    jnz .ap_spin
    inc dword [smp_locked]
    mov byte [smp_lock], 0
    dec ecx
    jnz .ap_lock
    ; 完成计数 +1
    lock inc dword [smp_ap_done]
    ; 等 BSP 清 smp_go 后回去等下一轮
.ap_wait0:
    cmp byte [smp_go], 0
    jne .ap_wait0
    jmp .ap_wait
