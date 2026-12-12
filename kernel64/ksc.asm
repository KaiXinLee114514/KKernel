; ============================================================================
;  KKernel x86-64 — KSC 系统调用(引导版) + ring3 用户态演示
;
;  这是 docs/ksc.md 里"现代接口"的第一个落地点:syscall/sysretq,而不是 int 0x30。
;
;  - ksc_init:EFER.SCE=1,STAR = (user_cs_base<<48)|(kernel_cs<<32),
;             LSTAR = syscall_entry,SFMASK = IF|TF|DF
;  - 用户程序通过 `syscall` 进来,rax=调用号:
;        1 = write(char rdi)  2 = sleep(ms rdi)  3 = exit
;        4 = getpid           5 = write_str(rsi 用户态字符串)
;    返回 rax(负数表示错误,本引导版只返回 0/-1)
;  - 进入 ring3 前把 0x04000000 的 2 MiB 大页 PDE 打上 U/S 位,
;    用户代码贴到 0x04000000,用户栈顶 0x041FF000;
;    TSS.rsp0 指向用户线程的内核栈顶,供 ring3 中断/异常切换栈用。
;  - 单用户线程演示:用户程序打印 "R" "3"、睡 1 秒、打印 "G"、exit;
;    `ring3` 命令在 shell 线程里等它结束。
; ============================================================================

MSR_EFER        equ 0xC0000080
MSR_STAR        equ 0xC0000081
MSR_LSTAR       equ 0xC0000082
MSR_SFMASK      equ 0xC0000084

USER_CODE       equ 0x04000000
USER_STACK_TOP  equ 0x041FF000
USER_END        equ 0x04200000

; ---------------------------------------------------------------------------
;  ksc_init:配置 syscall MSR
; ---------------------------------------------------------------------------
ksc_init:
    push rax
    push rcx
    push rdx
    ; EFER.SCE = 1
    mov ecx, MSR_EFER
    rdmsr
    or eax, 1
    wrmsr
    ; STAR:高 16 位 = 用户 CS 基址 0x10,bits47:32 = 内核 CS 0x08
    ; wrmsr 的 edx=high32 eax=low32;STAR = (0x10<<48)|(0x08<<32) = 0x0010000800000000
    xor eax, eax
    mov rdx, 0x00100008
    mov ecx, MSR_STAR
    wrmsr
    ; LSTAR = syscall_entry
    lea rax, [syscall_entry]
    mov rdx, rax
    shr rdx, 32
    mov ecx, MSR_LSTAR
    wrmsr
    ; SFMASK = IF|TF|DF
    mov eax, 0x700
    xor edx, edx
    mov ecx, MSR_SFMASK
    wrmsr
    pop rdx
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  syscall_entry:ring3 → ring0(不进 IDT,靠 LSTAR)
;  进入时:rax=号,rdi/rsi/rdx/r10/r8/r9=参数,rcx=用户 RIP,r11=用户 RFLAGS
; ---------------------------------------------------------------------------
syscall_entry:
    cli
    ; 保存用户栈,切到当前线程的内核栈
    mov [cpu_ursp], rsp
    mov rsp, [cpu_krsp]
    ; 压一个"可恢复的帧":用户 rsp/rip/rflags + callee 寄存器
    push qword [cpu_ursp]
    push rcx
    push r11
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    ; 调分发(rax=号,其余参数原样)
    call ksc_dispatch
    mov [cpu_ret], rax
    ; 恢复
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    pop r11
    pop rcx
    pop rdx                        ; 用户 rsp(先弹到 rdx,再搬到 rsp)
    cli                            ; 切到用户栈前关中断,避免 IRQ 压到用户栈上
    mov rsp, rdx
    mov rax, [cpu_ret]
    ; sysretq(NASM 2.16 的 bin 输出不认这个助记符,手写 REX.W + 0F 07)
    db 0x48, 0x0F, 0x07

; ---------------------------------------------------------------------------
;  ksc_dispatch:rax=调用号,rdi/rsi/rdx/r10/r8/r9=参数 → rax=返回值
; ---------------------------------------------------------------------------
ksc_dispatch:
    ; KSC v0.1:1=write(fd,buf,len) 39=getpid 60=exit(code) 0x400=sleep(ms)
    ; 返回值:rax >= 0 成功;rax < 0 = -errno
    cmp rax, 1
    je .write
    cmp rax, 39
    je .getpid
    cmp rax, 60
    je .exit
    cmp rax, 0x400
    je .sleep
    mov rax, -38                    ; -ENOSYS
    ret

.write:                             ; rdi=fd, rsi=buf, rdx=len
    cmp rdi, 1
    je .w_ok
    cmp rdi, 2
    je .w_ok
    mov rax, -9                     ; -EBADF
    ret
.w_ok:
    mov r8, rsi
    mov r9, rdx
    cmp rsi, USER_CODE
    jb .w_efault
    lea rax, [rsi + rdx]
    cmp rax, USER_END
    ja .w_efault
.w_loop:
    test r9, r9
    jz .w_done
    movzx eax, byte [r8]
    call con_putc
    inc r8
    dec r9
    jmp .w_loop
.w_done:
    mov rax, rdx
    ret
.w_efault:
    mov rax, -14                    ; -EFAULT
    ret

.getpid:
    mov eax, 1
    ret

.sleep:                             ; rdi=毫秒(0..60000)
    cmp rdi, 100
    jbe .sl_zero
    cmp rdi, 60000
    jbe .sl_ok
    mov rdi, 60000
.sl_ok:
    call sched_sleep
.sl_zero:
    xor eax, eax
    ret

.exit:                              ; rdi=退出码(暂不向外传递)
    lea rsi, [msg_ring3_exit]
    call con_print
    mov dword [ring3_done], 1
    mov rdi, [ring3_waiter]
    test rdi, rdi
    jz .no_waiter
    call sched_wake
.no_waiter:
    call sched_exit                 ; 不返回
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  user_thread_entry:新线程的 ring0 入口 → iretq 进 ring3
; ---------------------------------------------------------------------------
user_thread_entry:
    ; 取本线程 TCB → 内核栈顶
    call sched_current
    mov rdi, [rax + 24]
    call tss_set_rsp0
    mov [cpu_krsp], rdi
    ; 构造 iretq 帧
    push qword 0x1B                ; SS = 用户数据 RPL3
    push qword USER_STACK_TOP
    push qword 0x202               ; RFLAGS: IF=1
    push qword 0x23                ; CS = 用户代码 RPL3
    push qword USER_CODE
    iretq

; ---------------------------------------------------------------------------
;  user_map_page:把 0x04000000 起的 2 MiB 大页 PDE 打上 U/S,让 ring3 能访问
; ---------------------------------------------------------------------------
user_map_page:
    push rax
    push rbx
    push rcx
    mov rax, cr3
    and rax, ~0xFFF
    or qword [rax], 0x4            ; PML4[0] 也要 U/S(否则用户态在最顶层就 page fault)
    mov rbx, [rax]                 ; PML4[0] → PDPT 物理地址
    and rbx, ~0xFFF
    or qword [rbx], 0x4            ; PDPT[0] 也要 U/S
    mov rbx, [rbx]                 ; PDPT[0] → PD 物理地址
    and rbx, ~0xFFF
    or qword [rbx + 32*8], 0x4     ; PD[32] 对应 0x04000000,加 U/S
    mov rax, cr3
    mov cr3, rax                   ; 刷 TLB
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  cmd_ring3:启动 ring3 演示并等待
; ---------------------------------------------------------------------------
cmd_ring3:
    push rbx
    push rcx
    cmp dword [ring3_running], 0
    jne .busy
    mov dword [ring3_done], 0
    mov dword [ring3_running], 1
    ; 用户页可访问 + 贴用户程序
    call user_map_page
    lea rsi, [user_prog]
    mov rdi, USER_CODE
    mov rcx, user_prog_end - user_prog
    rep movsb
    ; 记下等待者(当前 shell 线程)
    call sched_current
    mov [ring3_waiter], rax
    ; 建用户线程
    lea rsi, [user_thread_entry]
    lea rdx, [str_ring3]
    call sched_new
    lea rsi, [msg_ring3_start]
    call con_print
    ; 每 100ms 看一次,最多 5 秒
    mov ecx, 50
.wait:
    cmp dword [ring3_done], 0
    jne .done
    push rcx
    mov rdi, 100
    call sched_sleep
    pop rcx
    dec ecx
    jnz .wait
.done:
    mov dword [ring3_running], 0
    cmp dword [ring3_done], 0
    jne .ok
    lea rsi, [msg_ring3_timeout]
    call con_print
    jmp .out
.ok:
    lea rsi, [msg_ring3_ok]
    call con_print
    ; ring3 结束后把 TSS.rsp0 指回当前(内核)线程的栈顶,
    ; 否则 rsp0 还指着已被回收的用户线程内核栈。
    call sched_current
    mov rdi, [rax + 24]
    call tss_set_rsp0
.out:
    pop rcx
    pop rbx
    ret
.busy:
    lea rsi, [msg_ring3_busy]
    call con_print
    pop rcx
    pop rbx
    ret

; ===========================================================================
;  用户程序(机器码,贴到 0x04000000)
;  R → 3 → sleep(1000) → G → exit
; ===========================================================================
%macro USYSCALL 0
    db 0x0F, 0x05                   ; syscall(NASM bin 输出不认 sys* 助记符)
%endmacro

user_prog:
    ; write(1, "R", 1)
    mov rax, 1
    mov rdi, 1
    lea rsi, [rel ustr_R]
    mov rdx, 1
    USYSCALL
    ; write(1, "3", 1)
    mov rax, 1
    mov rdi, 1
    lea rsi, [rel ustr_3]
    mov rdx, 1
    USYSCALL
    ; sleep(1000ms) — KSC 扩展 0x400
    mov rax, 0x400
    mov rdi, 1000
    USYSCALL
    ; write(1, "G", 1)
    mov rax, 1
    mov rdi, 1
    lea rsi, [rel ustr_G]
    mov rdx, 1
    USYSCALL
    ; getpid() → 打印数字
    mov rax, 39
    USYSCALL
    add al, '0'
    mov [rel ubuf], al
    mov rax, 1
    mov rdi, 1
    lea rsi, [rel ubuf]
    mov rdx, 1
    USYSCALL
    ; write(99,"E",1) 应失败 -EBADF;确认是 -9 再打一个 E
    mov rax, 1
    mov rdi, 99
    lea rsi, [rel ustr_E]
    mov rdx, 1
    USYSCALL
    cmp rax, -9
    jne .skip_e
    mov rax, 1
    mov rdi, 1
    lea rsi, [rel ustr_E]
    mov rdx, 1
    USYSCALL
.skip_e:
    ; exit(0)
    mov rax, 60
    xor rdi, rdi
    USYSCALL
    jmp $
ustr_R: db 'R'
ustr_3: db '3'
ustr_G: db 'G'
ustr_E: db 'E'
ubuf:   db 0
user_prog_end:

; ===========================================================================
;  数据
; ===========================================================================
align 8
cpu_krsp        dq 0        ; syscall 进入时切到的内核栈顶
cpu_ursp        dq 0        ; 保存用户 rsp
cpu_ret         dq 0        ; syscall 返回值
ring3_done      dd 0
ring3_running   dd 0
align 8
ring3_waiter    dq 0

str_ring3       db 'ring3', 0
msg_ring3_start db 'ring3: entering user mode (syscall R -> 3 -> sleep -> G -> exit)...', 10, 0
msg_ring3_ok    db 'ring3: user program exited, back in the shell.', 10, 0
msg_ring3_exit  db '[ring3] exit, returning to kernel', 10, 0
msg_ring3_timeout db 'ring3: TIMEOUT waiting for user thread!', 10, 0
msg_ring3_busy  db 'ring3: already running', 10, 0
