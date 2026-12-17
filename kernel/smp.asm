; ============================================================================
;  KKernel 32-bit — SMP P1 (APIC/IOAPIC + per-CPU + IPI + AP idle):
;    BSP 通过 xAPIC(MMIO 0xFEE00000, 用 paging_map 映射一页)INIT-SIPI-SIPI
;    拉起 AP;AP 从 0x8000 的实模式 trampoline 进入 32 位保护模式(载入 BSP
;    的 CR0/CR3/CR4 与内核 GDT),然后跳到 kernel 里的 ap32_entry。
;    不解析 ACPI MADT:盲发 APIC ID 1..SMP_MAX_AP,谁来报到算谁。
;    P1:BSP 映射 IOAPIC、屏蔽 8259、把 IRQ0/IRQ1 以固定投递路由到 BSP;
;    每个核有独立的 GDT/TSS 与 current 槽;AP 开自己的 LAPIC、开 IF 后
;    hlt 等 IPI(0x40),被叫醒就跑压测。BSP 的调度器仍只在 BSP 上跑。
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
SMP_MAX_CPU    equ 9                 ; BSP(槽 0) + APIC ID 1..8 的 per-CPU 槽
AP_STACK_SIZE  equ 4096
LAPIC_BASE     equ 0xFEE00000
IOAPIC_BASE    equ 0xFEC00000
LAPIC_EOI      equ 0xFEE000B0
SMP_IPI_VECTOR equ 0x40              ; IPI 固定投递向量(未被其它子系统占用)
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
    ; ---- 1b) 映射 IOAPIC MMIO(4 KiB,UNCACHED);失败则退回 8259 PIC ----
    mov dword [smp_ioapic_ok], 0
    mov eax, IOAPIC_BASE
    mov ebx, IOAPIC_BASE
    mov ecx, SMP_MMIO_FLAGS
    call paging_map
    jc .no_ioapic
    mov dword [smp_ioapic_ok], 1
.no_ioapic:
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
    ; ---- 4b) 装 IPI 向量(AP 进 idle 后靠它被 BSP 叫醒)----
    mov eax, SMP_IPI_VECTOR
    mov ebx, smp_ipi_stub
    call idt_install
    ; 伪中断向量 0xFF(SPIV 低字节):只 iret,不回 EOI
    mov eax, 0xFF
    mov ebx, smp_spurious_stub
    call idt_install
    ; ---- 4c) IOAPIC:屏蔽 8259,把 IRQ0/IRQ1 路由到 BSP 的 LAPIC ----
    mov dword [lapic_eoi_on], 0
    mov dword [smp_hw_ready], 0
    cmp dword [smp_ioapic_ok], 0
    je .no_ioapic_init
    call smp_ioapic_init
.no_ioapic_init:
    ; ---- 5) 清状态 ----
    mov dword [smp_online], 0
    xor eax, eax
    mov edi, smp_flags
    mov ecx, 64                       ; 256 字节
    cld
    rep stosd
    mov edi, per_cpu_ran
    mov ecx, SMP_MAX_CPU
    rep stosb
    mov edi, per_cpu_ipi
    mov ecx, SMP_MAX_CPU
    rep stosd
    mov edi, per_cpu_cur
    mov ecx, SMP_MAX_CPU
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
;  smp_ioapic_init: 屏蔽所有重定向项,把 IRQ0/IRQ1 以固定投递方式送到 BSP,
;  然后屏蔽 8259。调用时已 cli;BSP 的 LAPIC 已使能。
;  (IRQ0=PIT 0x20,IRQ1=键盘 0x21;其它 IRQ 本内核没有处理程序,保持屏蔽。)
; ---------------------------------------------------------------------------
smp_ioapic_init:
    pushad
    ; 目标 = BSP LAPIC ID(放在重定向项高 32 位的 31:24)
    mov eax, [LAPIC_BASE + 0x20]
    shr eax, 24
    shl eax, 24
    mov [smp_io_dest], eax
    ; 读 IOAPICVER(reg 1):bits 23:16 = 重定向项数 - 1
    mov eax, 1
    call smp_ioapic_read
    shr eax, 16
    and eax, 0xFF
    mov [smp_io_max], eax
    ; 全部先屏蔽(低 dword bit16=1)
    xor ebx, ebx
.mask:
    cmp ebx, [smp_io_max]
    ja .route
    mov eax, ebx
    shl eax, 1
    add eax, 0x10
    mov edx, 0x10000
    call smp_ioapic_write
    inc eax
    xor edx, edx
    call smp_ioapic_write
    inc ebx
    jmp .mask
.route:
    mov ebx, 0
    mov ecx, 0x20
    call smp_ioapic_route
    mov ebx, 1
    mov ecx, 0x21
    call smp_ioapic_route
    ; 8259 全屏蔽(从此 IRQ 只走 IOAPIC -> LAPIC)
    mov al, 0xFF
    out 0x21, al
    out 0xA1, al
    mov dword [lapic_eoi_on], 1
    mov dword [smp_hw_ready], 1
    popad
    ret

; smp_ioapic_read: eax = 寄存器号 -> eax = 值
smp_ioapic_read:
    push edi
    mov edi, IOAPIC_BASE
    mov [edi], eax
    mov eax, [edi + 0x10]
    pop edi
    ret

; smp_ioapic_write: eax = 寄存器号,edx = 值
smp_ioapic_write:
    push edi
    mov edi, IOAPIC_BASE
    mov [edi], eax
    mov [edi + 0x10], edx
    pop edi
    ret

; smp_ioapic_route: ebx = IRQ 号,ecx = 向量;目标 BSP 在 [smp_io_dest]
smp_ioapic_route:
    push eax
    push edx
    mov eax, ebx
    shl eax, 1
    add eax, 0x10
    mov edx, ecx
    call smp_ioapic_write
    inc eax
    mov edx, [smp_io_dest]
    call smp_ioapic_write
    pop edx
    pop eax
    ret

; ---------------------------------------------------------------------------
;  smp_legacy_irq_restore: 把 IRQ0/IRQ1 从 IOAPIC 重新屏蔽掉,交还给 8259
;  (start64 切 64 位内核前调用;64 位内核仍走 PIC + 自己的 IDT)
; ---------------------------------------------------------------------------
smp_legacy_irq_restore:
    pushad
    cmp dword [smp_ioapic_ok], 0
    je .out
    ; IRQ0 项(0x10/0x11)屏蔽:低 dword bit16=1
    mov eax, 0x10
    mov edx, 0x10000
    call smp_ioapic_write
    mov eax, 0x11
    xor edx, edx
    call smp_ioapic_write
    ; IRQ1 项(0x12/0x13)
    mov eax, 0x12
    mov edx, 0x10000
    call smp_ioapic_write
    mov eax, 0x13
    xor edx, edx
    call smp_ioapic_write
    mov dword [lapic_eoi_on], 0
    mov dword [smp_hw_ready], 0
.out:
    popad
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
;  smp_ipi_stub / smp_ipi_handler: 0x40 号 IPI 入口
;  只记一笔「收到 IPI」并给 LAPIC 发 EOI;真正的活(压测)在 AP idle 循环里
;  看到 smp_go 后做,所以中断处理本身极短、不持任何锁。
; ---------------------------------------------------------------------------
smp_spurious_stub:
    iret

smp_ipi_stub:
    push dword 0
    push dword SMP_IPI_VECTOR
    pushad
    call smp_ipi_handler
    popad
    add esp, 8
    iret

smp_ipi_handler:
    push eax
    push edi
    mov edi, LAPIC_BASE
    mov eax, [edi + 0x20]
    shr eax, 24
    cmp eax, SMP_MAX_CPU
    jae .no_stat
    lock inc dword [per_cpu_ipi + eax * 4]
.no_stat:
    mov dword [edi + 0xB0], 0         ; LAPIC EOI
    pop edi
    pop eax
    ret

; ---------------------------------------------------------------------------
;  smp_ipi_ap_all: 给所有在线 AP 发固定投递 IPI(向量 0x40,物理目标)
;  调用方需保证自己不被调度/抢占(smp_stress 里在 cli 中调用)。
; ---------------------------------------------------------------------------
smp_ipi_ap_all:
    pushad
    mov ebx, 1
.loop:
    cmp ebx, SMP_MAX_AP
    ja .done
    cmp byte [smp_flags + ebx], 0
    je .next
    mov edi, LAPIC_BASE
.wait:
    mov eax, [edi + 0x300]
    test eax, 0x1000
    jnz .wait
    mov eax, ebx
    shl eax, 24
    mov [edi + 0x310], eax
    mov dword [edi + 0x300], SMP_IPI_VECTOR
.next:
    inc ebx
    jmp .loop
.done:
    popad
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
    cmp dword [smp_hw_ready], 0
    je .no_hw
    mov esi, msg_smp_hw
    call term_print
    mov al, 10
    call term_putc
.no_hw:
    call smp_stress
    call smp_workers_report
    call console_unlock
    popad
    ret

; ---------------------------------------------------------------------------
;  smp_stress: BSP 与所有在线 AP 各做 smp_n 次:
;    (1) lock inc dword [smp_counter]       (原子,应精确 == (1+AP)*n)
;    (2) 自旋锁保护下 inc dword [smp_locked] (普通 RMW,应同样精确)
;  用 cli 保证 BSP 这一轮不被 shell 线程切换打断。
;  ★ SMP P1:AP 现在在 IF=1 的 idle 循环里 hlt,不再轮询 smp_go —— BSP 置
;    go=1 后必须给每个在线 AP 发 IPI(向量 0x40)把它们从 hlt 叫醒。AP 做完
;    压测会清自己的 ran 标志并 +done;BSP 还要等每核的 IPI 计数到齐才清 go,
;    这样「真是被 IPI 叫起来的」也有据可查。
; ---------------------------------------------------------------------------
smp_stress:
    pushfd
    cli
    pushad
    mov dword [smp_counter], 0
    mov dword [smp_locked], 0
    mov dword [smp_ap_done], 0
    xor eax, eax
    mov edi, per_cpu_ran
    mov ecx, SMP_MAX_CPU
    cld
    rep stosb
    mov edi, per_cpu_ipi
    mov ecx, SMP_MAX_CPU
    rep stosd
    mov byte [smp_go], 1
    call smp_ipi_ap_all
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
    ; 再确认每个在线 AP 这一轮都收到了 IPI(防止「没被叫醒就自己跑了」的假象)
    mov esi, 1
.chk_ipi:
    cmp esi, SMP_MAX_AP
    ja .ipi_ready
    cmp byte [smp_flags + esi], 0
    je .chk_next
    cmp dword [per_cpu_ipi + esi * 4], 0
    je .ipi_retry
.chk_next:
    inc esi
    jmp .chk_ipi
.ipi_retry:
    pause
    jmp .ap_ready
.ipi_ready:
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

; ---------------------------------------------------------------------------
;  smp_workers_report: 核对每个在线 AP 这一轮都收到 IPI 且真的跑了压测
; ---------------------------------------------------------------------------
smp_workers_report:
    pushad
    xor ebx, ebx                      ; 真正干活的 AP 数
    mov edx, 1
    xor ecx, ecx
.loop:
    cmp ecx, SMP_MAX_AP
    ja .done
    cmp byte [smp_flags + ecx], 0
    je .next
    cmp dword [per_cpu_ipi + ecx * 4], 0
    je .bad
    cmp byte [per_cpu_ran + ecx], 0
    je .bad
    inc ebx
    jmp .next
.bad:
    xor edx, edx
.next:
    inc ecx
    jmp .loop
.done:
    cmp ebx, [smp_online]
    je .count_ok
    xor edx, edx
.count_ok:
    mov [smp_wk_flag], edx
    mov esi, msg_smp_wk
    call term_print
    mov eax, ebx
    call term_print_dec
    cmp dword [smp_wk_flag], 0
    je .fail
    mov esi, msg_smp_wk_ok
    call term_print
    jmp .out
.fail:
    mov esi, msg_smp_wk_fail
    call term_print
.out:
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
smp_ioapic_ok dd 0
smp_hw_ready dd 0
smp_io_dest  dd 0
smp_io_max   dd 0
smp_ap_cpu   dd 0
smp_wk_flag  dd 0
lapic_eoi_on dd 0                    ; pit/keyboard 发 LAPIC EOI 的闸(映射后才置 1)
per_cpu_tss      times (SMP_MAX_CPU * TSS_SIZE) db 0
per_cpu_gdt      times (SMP_MAX_CPU * 64) db 0
per_cpu_gdt_desc times (SMP_MAX_CPU * 6) db 0
per_cpu_cur      times SMP_MAX_CPU dd 0   ; 每核当前任务槽号(BSP 由 sched_pick 更新)
per_cpu_ipi      times SMP_MAX_CPU dd 0   ; 每核收到的 IPI 次数
per_cpu_ran      times SMP_MAX_CPU db 0   ; 每核本轮是否已跑压测
msg_smp      db 'smp: ', 0
msg_smp_cpu  db ' CPU(s) online; APs: ', 0
msg_smp_sp   db ' ', 0
msg_smp_zero db 'BSP only', 0
msg_smp_hw   db 'smp hw: LAPIC+IOAPIC (IRQ0/1->BSP), PIC masked, per-CPU GDT/TSS, IPI 0x40', 0
msg_smp_st   db 'smp stress: atomic=', 0
msg_smp_lk   db ' locked=', 0
msg_smp_exp  db ' expected=', 0
msg_smp_pass db ' (PASS)', 10, 0
msg_smp_fail db ' (FAIL)', 10, 0
msg_smp_wk   db 'smp workers: ', 0
msg_smp_wk_ok db ' AP(s) ran via IPI (PASS)', 10, 0
msg_smp_wk_fail db ' AP(s) via IPI (FAIL)', 10, 0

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
;  SMP P1:每个 AP 有自己的 GDT/TSS(per_cpu_gdt/per_cpu_tss),开自己的 LAPIC,
;  开中断后 hlt 等 IPI;BSP 用 IPI(0x40)把它叫起来跑压力测试。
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
    ; APIC ID = LAPIC 0xFEE00020 >> 24;保存在 ebx(要跨 rdmsr 和远跳转)
    mov eax, [LAPIC_BASE + 0x20]
    shr eax, 24
    mov ebx, eax
    cmp ebx, SMP_MAX_CPU
    jae ap32_halt
    ; 选自身栈:smp_init 从页池借的一页,栈顶 = 页基址 + 4 KiB
    mov ecx, ebx
    dec ecx
    and ecx, 7
    mov esp, [smp_ap_stack + ecx * 4]
    add esp, AP_STACK_SIZE
    xor ebp, ebp
    ; ---- 复制 BSP 的 7 项 GDT 到本核专属副本 ----
    mov edi, per_cpu_gdt
    mov eax, ebx
    shl eax, 6
    add edi, eax
    mov esi, gdt_new
    mov ecx, gdt_new_end - gdt_new
    cld
    rep movsb
    ; ---- 本核 GDT 基址 -> edi ----
    mov edi, per_cpu_gdt
    mov eax, ebx
    shl eax, 6
    add edi, eax
    ; ---- 把 TSS 描述符(0x28)指向本核的 per_cpu_tss 槽 ----
    mov eax, ebx
    imul eax, TSS_SIZE
    add eax, per_cpu_tss
    mov [edi + 0x28 + 2], ax
    mov edx, eax
    shr edx, 16
    mov [edi + 0x28 + 4], dl
    mov [edi + 0x28 + 7], dh
    ; ★ BSP 的 ltr 已经把 gdt_new 里 0x28 的 busy 位置 1(类型 0xB);
    ;   副本必须改回「可用 32 位 TSS」(0x89),否则 AP 的 ltr 会 #GP(0x28)。
    mov byte [edi + 0x28 + 5], 0x89
    ; ---- 把 DF 任务门(0x30)指向全局 df_tss ----
    mov eax, df_tss
    mov [edi + 0x30 + 2], ax
    mov edx, eax
    shr edx, 16
    mov [edi + 0x30 + 4], dl
    mov [edi + 0x30 + 7], dh
    mov byte [edi + 0x30 + 5], 0x89
    ; ---- 建本核 GDTR(限长 55)并装载 ----
    mov eax, ebx
    imul eax, 6
    add eax, per_cpu_gdt_desc
    mov word [eax], 55
    mov [eax + 2], edi
    mov esi, eax
    lgdt [esi]
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    jmp dword 0x08:ap32_pcpu

; 非法 APIC ID(>8):停下来
ap32_halt:
    cli
    hlt
    jmp ap32_halt

ap32_pcpu:
    ; ---- 清零并初始化本核 TSS ----
    mov eax, ebx
    imul eax, TSS_SIZE
    add eax, per_cpu_tss
    mov edi, eax
    xor eax, eax
    mov ecx, TSS_SIZE / 4
    cld
    rep stosd
    mov eax, ebx
    imul eax, TSS_SIZE
    add eax, per_cpu_tss
    mov ecx, esp
    mov [eax + TSS_ESP0], ecx
    mov word [eax + TSS_SS0], 0x10
    mov word [eax + TSS_IOMAP], TSS_SIZE
    mov ax, 0x28
    ltr ax
    ; ---- 开本核 LAPIC ----
    mov ecx, 0x1B
    rdmsr
    or eax, 0x800
    wrmsr
    mov dword [LAPIC_BASE + 0xF0], 0x1FF
    ; ---- 在线标志 + per-CPU 初始化 ----
    mov byte [smp_flags + ebx], 1
    lock inc dword [smp_online]
    mov dword [per_cpu_cur + ebx * 4], -1
    mov dword [per_cpu_ipi + ebx * 4], 0
    mov byte [per_cpu_ran + ebx], 0
    ; ---- 开中断,进 idle: hlt 等 IPI;被叫醒且 smp_go=1 就跑压测 ----
ap32_idle:
    sti
ap32_idle_loop:
    hlt
    cmp byte [smp_go], 0
    je ap32_idle_loop
    cmp byte [per_cpu_ran + ebx], 0
    jne ap32_idle_loop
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
    ; 完事:置本核 ran(告诉 BSP 这轮做完)、+done、回 idle 等下一轮
    mov byte [per_cpu_ran + ebx], 1
    lock inc dword [smp_ap_done]
    jmp ap32_idle_loop
