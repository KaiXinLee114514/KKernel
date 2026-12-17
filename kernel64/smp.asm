; ============================================================================
;  KKernel x86-64 — SMP(对称多处理)最小实现:
;    BSP 通过 xAPIC(MMIO 0xFEE00000, 已在恒等映射区)INIT-SIPI-SIPI 拉起 AP;
;    AP 从 0x8000 的实模式 trampoline 进入长模式,跑各自的 hlt 循环并置在线标志。
;    不解析 ACPI MADT:盲发 APIC ID 1..SMP_MAX_AP,谁来报到算谁。
;  入口:
;    smp_init   — 内核初始化时调用(IF=0)
;    cmd_smp    — shell `smp` 命令:打印在线 CPU 数与 APIC ID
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
    pop rsi
    pop rbx
    pop rax
    ret

; ============================================================================
;  数据
; ============================================================================
align 8
smp_online   dq 0
smp_flags    times 256 db 0
name_smp     db 'smp', 0
msg_smp      db 'smp: ', 0
msg_smp_cpu  db ' CPU(s) online; APs: ', 0
msg_smp_sp   db ' ', 0
msg_smp_zero db 'BSP only', 0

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
    mov edx, eax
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
    ; 置在线标志 + 计数
    mov rax, smp_flags
    mov byte [rax + rdx], 1
    lock inc qword [smp_online]
.halt:
    cli
    hlt
    jmp .halt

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
section .text
