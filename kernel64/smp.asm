; ============================================================================
;  KKernel x86-64 — SMP(对称多处理)最小实现:
;    BSP 通过 xAPIC(MMIO 0xFEE00000, 已在恒等映射区)INIT-SIPI-SIPI 拉起 AP;
;    AP 从 0x8000 的实模式 trampoline 进入长模式,建立 per-CPU 块并把 GS 基址
;    指向它,然后等待/参与 SMP 压测。
;    不解析 ACPI MADT:盲发 APIC ID 1..SMP_MAX_AP,谁来报到算谁。
;  入口:
;    smp_init   — 内核初始化时调用(IF=0);BSP 的 per-CPU 块 + GS 基址在此设置
;    cmd_smp    — shell `smp` 命令:在线 CPU、APIC ID、per-CPU 摘要、压测、锁统计
;    cmd_cpu    — shell `cpu` 命令:通过 GS 基址读取当前核的 per-CPU 信息
; ============================================================================

SMP_TRAMP_ADDR equ 0x8000
SMP_MAX_AP     equ 8
AP_STACK_SIZE  equ 8192
LAPIC_BASE     equ 0xFEE00000

; ---- 带进 trampoline 的固定偏移(在 0x8000 处汇编时用)----
%define T(x) (SMP_TRAMP_ADDR + ((x) - smp_tramp_start))

; ============================================================================
;  smp_init: BSP 侧 — 复制 trampoline、开 LAPIC、逐个 AP 发 INIT/SIPI
; ============================================================================
smp_init:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    cli
    ; ---- 1) 复制 trampoline 到 0x8000 ----
    mov rsi, smp_tramp_start
    mov rdi, SMP_TRAMP_ADDR
    mov rcx, smp_tramp_end - smp_tramp_start
    cld
    rep movsb
    ; ---- 2) 填 AP 启动状态:CR0/CR4/CR3/EFER ----
    mov rdi, T(tramp_state)
    mov rax, cr0
    mov [rdi + 0], rax
    mov rax, cr4
    mov [rdi + 8], rax
    mov rax, cr3
    mov [rdi + 16], rax
    mov ecx, 0xC0000080
    rdmsr
    mov [rdi + 24], eax
    mov [rdi + 28], edx
    ; ---- 3) 开 LAPIC:IA32_APIC_BASE(0x1B)bit11=1 ----
    mov ecx, 0x1B
    rdmsr
    or eax, 0x800
    wrmsr
    ; SPIV(0xF0): bit8=APIC enable, 伪中断向量 0xFF
    mov rdi, LAPIC_BASE
    mov dword [rdi + 0xF0], 0x1FF
    ; ---- 3b) BSP 的 per-CPU 块(index 0) + GS 基址 ----
    lea rbx, [per_cpu]
    mov qword [rbx + PERCPU_INDEX], 0
    mov eax, [rdi + 0x20]          ; LAPIC ID 寄存器
    shr eax, 24
    mov [rbx + PERCPU_LAPIC], rax
    mov [rbx + PERCPU_STACK], rsp
    mov qword [rbx + PERCPU_TICKS], 0
    ; CUR/KSTACK/TSS 已由 sched_init/tss_init 设置,这里不要覆盖
    mov qword [rbx + PERCPU_URSP], 0
    mov qword [rbx + PERCPU_RESCHED], 0
    mov qword [rbx + PERCPU_IPIS], 0
    mov qword [rbx + PERCPU_ONLINE], 1
    mov [rbx + PERCPU_SELF], rbx
    mov rax, rbx
    mov rdx, rax
    shr rdx, 32
    mov ecx, 0xC0000101            ; IA32_GS_BASE = per_cpu 块线性地址
    wrmsr
    ; ---- 4) 依次拉 AP:APIC ID 1..SMP_MAX_AP ----
    mov qword [smp_online], 0
    xor r8d, r8d
.ap_loop:
    inc r8d
    cmp r8d, SMP_MAX_AP
    ja .ap_done
    ; INIT assert: delivery=101, level=1 -> 0x4500
    mov edx, 0x4500
    call smp_send_icr
    mov rdi, 20000000              ; ~20ms
    call smp_delay_tsc
    ; INIT deassert: 0x8500
    mov edx, 0x8500
    call smp_send_icr
    mov rdi, 2000000
    call smp_delay_tsc
    ; SIPI: vector 0x08(trampoline @0x8000), delivery=110, level=1 -> 0x4608
    mov edx, 0x4608
    call smp_send_icr
    mov rdi, 2000000
    call smp_delay_tsc
    mov edx, 0x4608
    call smp_send_icr
    ; ---- 5) 等这个 AP 上线(最多 ~300ms),超时则认为后面没有更多 AP ----
    mov r9, 300000000
.wait_ap:
    mov rax, [smp_online]
    mov rcx, r8
    dec rcx
    cmp rax, rcx
    ja .ap_next                    ; 上线数 > id-1 => 该 AP 已响应
    mov rdi, 20000000
    call smp_delay_tsc
    sub r9, 20000000
    ja .wait_ap
    jmp .ap_done                   ; 超时:QEMU 的 APIC ID 连续,后面没有核了
.ap_next:
    jmp .ap_loop
.ap_done:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  smp_kick_all: 向除自己外的所有核发 fixed resched IPI(向量 0x40)
;    ICR low = 0x000C4040: dest shorthand=11(全除自己), level=1, vector=0x40
; ---------------------------------------------------------------------------
smp_kick_all:
    push rax
    push rdi
    cmp qword [smp_online], 0
    je .done
    mov rdi, LAPIC_BASE
.wait:
    mov eax, [rdi + 0x300]
    test eax, 0x1000
    jnz .wait
    mov dword [rdi + 0x310], 0
    mov dword [rdi + 0x300], 0x000C4040
.wait2:
    mov eax, [rdi + 0x300]
    test eax, 0x1000
    jnz .wait2
.done:
    pop rdi
    pop rax
    ret

; ---------------------------------------------------------------------------
;  smp_ap_stress: AP idle 循环里响应 BSP 的 smp 压测(smp_go 由 BSP 置 1)
; ---------------------------------------------------------------------------
smp_ap_stress:
    push rbx
    push rcx
    push rdi
    mov rcx, [smp_n]
.ap_atom:
    lock inc qword [smp_counter]
    dec rcx
    jnz .ap_atom
    mov rcx, [smp_n]
.ap_lock:
    lea rdi, [smp_lock]
    call smp_spin_lock
    inc qword [smp_locked]
    lea rdi, [smp_lock]
    call smp_spin_unlock
    dec rcx
    jnz .ap_lock
    lock inc qword [smp_ap_done]
.wait0:
    cmp byte [smp_go], 0
    jne .wait0
    pop rdi
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  smp_send_icr: r8d=目标 APIC ID, edx=ICR low(触发发送)
; ---------------------------------------------------------------------------
smp_send_icr:
    push rax
    push rdi
    mov rdi, LAPIC_BASE
.bsy:
    mov eax, [rdi + 0x300]
    test eax, 0x1000              ; ICR busy
    jnz .bsy
    mov eax, r8d
    shl eax, 24
    mov [rdi + 0x310], eax        ; ICR high: 目标 APIC ID
    mov [rdi + 0x300], edx        ; ICR low: 触发
.done:
    mov eax, [rdi + 0x300]
    test eax, 0x1000
    jnz .done
    pop rdi
    pop rax
    ret

; ---------------------------------------------------------------------------
;  smp_delay_tsc: rdi = 等待的 TSC 周期数(粗延时,不依赖中断/PIT)
; ---------------------------------------------------------------------------
smp_delay_tsc:
    push rdx
    push r8
    rdtsc
    shl rdx, 32
    or rax, rdx
    add rax, rdi
    mov r8, rax
.lp:
    rdtsc
    shl rdx, 32
    or rax, rdx
    cmp rax, r8
    jb .lp
    pop r8
    pop rdx
    ret

; ============================================================================
;  cmd_smp: shell `smp` — 打印在线 CPU 数 + AP 的 APIC ID
; ============================================================================
cmd_smp:
    push rax
    push rbx
    push rsi
    lea rsi, [msg_smp]
    call con_print
    mov rax, [smp_online]
    inc rax
    call con_print_dec64
    lea rsi, [msg_smp_cpu]
    call con_print
    xor ebx, ebx
.list:
    cmp ebx, 256
    jae .list_done
    cmp byte [smp_flags + rbx], 0
    je .skip
    mov eax, ebx
    call con_print_dec64
    lea rsi, [msg_smp_sp]
    call con_print
.skip:
    inc ebx
    jmp .list
.list_done:
    lea rsi, [msg_smp_zero]
    cmp qword [smp_online], 0
    jne .nl
    call con_print
.nl:
    call con_newline
    ; ---- per-CPU 块摘要(在线核)----
    xor ebx, ebx
.pc_loop:
    cmp ebx, PERCPU_MAX
    jae .pc_done
    mov eax, ebx
    shl eax, PERCPU_SHIFT
    lea rdi, [per_cpu]
    add rdi, rax
    cmp qword [rdi + PERCPU_ONLINE], 0
    je .pc_skip
    lea rsi, [msg_smp_pc]
    call con_print
    mov eax, ebx
    call con_print_dec64
    lea rsi, [msg_smp_pclapic]
    call con_print
    mov eax, ebx
    shl eax, PERCPU_SHIFT
    lea rdi, [per_cpu]
    add rdi, rax
    mov rax, [rdi + PERCPU_LAPIC]
    call con_print_dec64
    lea rsi, [msg_smp_pcon]
    call con_print
    call con_newline
.pc_skip:
    inc ebx
    jmp .pc_loop
.pc_done:
    ; ---- 压测:所有核并发 lock inc + 自旋锁保护计数 ----
    call smp_stress
    ; ---- 锁统计 ----
    lea rsi, [msg_smp_locks]
    call con_print
    mov rax, [smp_lock_acquires]
    call con_print_dec64
    lea rsi, [msg_smp_cont]
    call con_print
    mov rax, [smp_lock_contended]
    call con_print_dec64
    call con_newline
    pop rsi
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  smp_stress: BSP 与所有在线 AP 各做 smp_n 次:
;    (1) lock inc qword [smp_counter]       (原子,应精确 == (1+AP)*n)
;    (2) 自旋锁保护下 inc qword [smp_locked] (普通 RMW,应同样精确)
;    最后与 expected 比较打印 PASS/FAIL
; ---------------------------------------------------------------------------
smp_stress:
    push rax
    push rcx
    push rdi
    push r8
    mov qword [smp_counter], 0
    mov qword [smp_locked], 0
    mov qword [smp_ap_done], 0
    mov byte [smp_go], 1
    call smp_kick_all               ; 叫醒 AP 的调度器 idle
    ; BSP: lock inc 部分
    mov rcx, [smp_n]
.bsp_atom:
    lock inc qword [smp_counter]
    dec rcx
    jnz .bsp_atom
    ; BSP: 自旋锁部分
    mov rcx, [smp_n]
.bsp_lock:
    lea rdi, [smp_lock]
    call smp_spin_lock
    inc qword [smp_locked]
    lea rdi, [smp_lock]
    call smp_spin_unlock
    dec rcx
    jnz .bsp_lock
    ; 等 AP 全部完成
.wait_ap:
    mov rax, [smp_ap_done]
    cmp rax, [smp_online]
    jae .ap_ready
    pause
    jmp .wait_ap
.ap_ready:
    mov byte [smp_go], 0           ; 放 AP 回等待态
    ; 期望值 = (1 + AP 数) * n
    mov r8, [smp_online]
    inc r8
    mov rax, r8
    mul qword [smp_n]
    mov r8, rax                    ; expected
    ; 打印
    lea rsi, [msg_smp_st]
    call con_print
    mov rax, [smp_counter]
    call con_print_dec64
    lea rsi, [msg_smp_lk]
    call con_print
    mov rax, [smp_locked]
    call con_print_dec64
    lea rsi, [msg_smp_exp]
    call con_print
    mov rax, r8
    call con_print_dec64
    mov rax, [smp_counter]
    cmp rax, r8
    jne .fail
    mov rax, [smp_locked]
    cmp rax, r8
    jne .fail
    lea rsi, [msg_smp_pass]
    call con_print
    jmp .done
.fail:
    lea rsi, [msg_smp_fail]
    call con_print
.done:
    pop r8
    pop rdi
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  smp_spin_lock: rdi=锁地址(0=空闲,1=占用);用 xchg 的隐式 lock 前缀
; ---------------------------------------------------------------------------
smp_spin_lock:
    mov al, 1
.l:
    xchg al, [rdi]
    test al, al
    jz .got
    pause
    lock inc qword [smp_lock_contended]
    jmp .l
.got:
    lock inc qword [smp_lock_acquires]
    ret

smp_spin_unlock:
    mov byte [rdi], 0
    ret

; ---------------------------------------------------------------------------
;  smp_lock_irqsave: rdi=锁地址 → rax=进入前的 RFLAGS;返回时 IF=0
;    pushfq; cli; 自旋取锁;保留所有其他寄存器
; ---------------------------------------------------------------------------
smp_lock_irqsave:
    pushfq
    cli
    push rax
    mov al, 1
.l:
    xchg al, [rdi]
    test al, al
    jz .got
    pause
    lock inc qword [smp_lock_contended]
    jmp .l
.got:
    lock inc qword [smp_lock_acquires]
    pop rax
    pop rax                        ; rax = 保存的 RFLAGS
    ret

; ---------------------------------------------------------------------------
;  smp_unlock_irqrestore: rdi=锁地址, rax=smp_lock_irqsave 返回的 RFLAGS
; ---------------------------------------------------------------------------
smp_unlock_irqrestore:
    mov byte [rdi], 0
    push rax
    popfq
    ret

; ---------------------------------------------------------------------------
;  cmd_cpu: shell `cpu` — 通过 GS 基址读取当前核的 per-CPU 块
; ---------------------------------------------------------------------------
cmd_cpu:
    push rax
    push rsi
    push rdi
    lea rsi, [msg_cpu]
    call con_print
    mov rax, [gs:PERCPU_INDEX]
    call con_print_dec64
    lea rsi, [msg_cpu_lapic]
    call con_print
    mov rax, [gs:PERCPU_LAPIC]
    call con_print_dec64
    lea rsi, [msg_cpu_online]
    call con_print
    mov rax, [gs:PERCPU_ONLINE]
    call con_print_dec64
    lea rsi, [msg_cpu_stack]
    call con_print
    mov eax, [gs:PERCPU_STACK]
    call con_print_hex32
    lea rsi, [msg_cpu_cur]
    call con_print
    mov eax, [gs:PERCPU_CUR]
    call con_print_hex32
    lea rsi, [msg_cpu_ticks]
    call con_print
    mov rax, [gs:PERCPU_TICKS]
    call con_print_dec64
    call con_newline
    lea rsi, [msg_cpu_locks]
    call con_print
    mov rax, [smp_lock_acquires]
    call con_print_dec64
    lea rsi, [msg_cpu_cont]
    call con_print
    mov rax, [smp_lock_contended]
    call con_print_dec64
    call con_newline
    pop rdi
    pop rsi
    pop rax
    ret

; ============================================================================
;  数据
; ============================================================================
align 8
smp_online   dq 0
smp_flags    times 256 db 0
smp_go       db 0              ; 0=AP 等待; 1=开始压测
align 8
smp_n        dq 20000          ; 每核迭代次数
smp_counter  dq 0              ; lock inc 原子计数器
smp_locked   dq 0              ; 自旋锁保护的普通计数器
smp_ap_done  dq 0              ; 完成压测的 AP 数
smp_lock     db 0              ; 自旋锁(压测用)
con_lock     db 0              ; 控制台输出锁
fs_lock      db 0              ; FAT / 文件系统锁
sched_lock   db 0              ; 调度器锁
align 8
smp_lock_acquires  dq 0        ; 成功取锁次数(全部锁)
smp_lock_contended dq 0        ; 自旋等待次数
name_smp     db 'smp', 0
name_cpu     db 'cpu', 0
msg_smp      db 'smp: ', 0
msg_smp_cpu  db ' CPU(s) online; APs: ', 0
msg_smp_sp   db ' ', 0
msg_smp_zero db 'BSP only', 0
msg_smp_pc   db 'smp percpu: idx=', 0
msg_smp_pclapic db ' lapic=', 0
msg_smp_pcon db ' online=1', 0
msg_smp_locks db 'smp locks: acquired=', 0
msg_smp_cont db ' contended=', 0
msg_smp_st   db 'smp stress: atomic=', 0
msg_smp_lk   db ' locked=', 0
msg_smp_exp  db ' expected=', 0
msg_smp_pass db ' (PASS)', 10, 0
msg_smp_fail db ' (FAIL)', 10, 0
msg_cpu      db 'cpu: id=', 0
msg_cpu_lapic db ' lapic=', 0
msg_cpu_online db ' online=', 0
msg_cpu_stack db ' stack=', 0
msg_cpu_cur  db ' cur=', 0
msg_cpu_ticks db ' ticks=', 0
msg_cpu_locks db 'cpu locks: acquired=', 0
msg_cpu_cont db ' contended=', 0

; ============================================================================
;  AP trampoline(复制到 0x8000 执行;内部只用固定绝对地址,与链接地址无关)
;  0x8000: 实模式入口 → 32 位保护模式 → 长模式 → 各 AP 的 hlt 循环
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
    or eax, 1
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
    ; 载入 BSP 保存的 EFER(含 LME/NXE/SCE)
    mov eax, [T(tramp_state)+24]
    mov edx, [T(tramp_state)+28]
    mov ecx, 0xC0000080
    wrmsr
    ; CR4(PAE) / CR3 / CR0(PG|PE|WP...)
    mov eax, [T(tramp_state)+8]
    mov cr4, eax
    mov eax, [T(tramp_state)+16]
    mov cr3, eax
    mov eax, [T(tramp_state)+0]
    mov cr0, eax
    ; 64 位 GDT + 远跳进长模式
    lgdt [k64_gdt_desc]
    jmp dword 0x08:T(tramp_lm64)

[bits 64]
tramp_lm64:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    ; APIC ID = LAPIC 0xFEE00020 >> 24
    mov rbx, 0xFEE00020
    mov eax, [rbx]
    shr eax, 24
    mov r9d, eax                    ; r9d = APIC ID
    ; 选自身栈:ap_stacks + (id&7)*8KiB + 8KiB
    and eax, 7
    shl eax, 13
    mov rcx, ap_stacks
    add rcx, rax
    add rcx, AP_STACK_SIZE
    mov rsp, rcx
    xor rbp, rbp
    ; 载入 IDT
    mov rax, idt_desc
    lidt [rax]
    ; ---- per-CPU 块(按 LAPIC ID & 7 索引)+ GS 基址 ----
    mov r10d, r9d
    and r10d, 7                     ; per-CPU 索引
    mov eax, r10d
    shl eax, PERCPU_SHIFT
    mov rcx, per_cpu
    add rcx, rax                    ; rcx = 本核 per-CPU 块地址
    mov [rcx + PERCPU_INDEX], r10
    mov [rcx + PERCPU_LAPIC], r9
    mov [rcx + PERCPU_STACK], rsp
    mov qword [rcx + PERCPU_TICKS], 0
    mov qword [rcx + PERCPU_CUR], 0
    mov qword [rcx + PERCPU_ONLINE], 1
    mov [rcx + PERCPU_SELF], rcx
    mov rax, rcx
    mov rdx, rax
    shr rdx, 32
    mov ecx, 0xC0000101             ; IA32_GS_BASE
    wrmsr
    ; 置在线标志 + 计数
    mov rax, smp_flags
    mov byte [rax + r9], 1
    lock inc qword [smp_online]
    ; ---- 打开本核 LAPIC SVR + 屏蔽本核 LINT0(避免 PIC 中断落到 AP)----
    mov rax, 0xFEE00000
    mov dword [rax + 0xF0], 0x1FF
    mov dword [rax + 0x350], 0x00010000
    ; ---- 建本核 TSS(绝对调用:trampoline 在 0x8000)并进调度器 idle ----
    mov rax, tss_init_ap
    call rax
    ; 每个 CPU 的 STAR/LSTAR/SFMASK 是独立 MSR:必须逐核初始化,
    ; 否则 AP 上的 syscall 会跳到 LSTAR=0,ring3 在 AP 上立刻异常。
    mov rax, ksc_init
    call rax
    mov rax, sched_ap_start
    call rax
.ap_halt:
    cli
    hlt
    jmp .ap_halt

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
    dq 0        ; cr0
    dq 0        ; cr4
    dq 0        ; cr3
    dd 0        ; efer_lo
    dd 0        ; efer_hi
smp_tramp_end:

; ---- AP 栈与在线标志(放 .bss,不占 K64.BIN 体积)----
section .bss
align 16
ap_stacks   resb 8 * AP_STACK_SIZE
align 16
per_cpu     resb PERCPU_MAX * PERCPU_SIZE
section .text
