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
    ; 保存用户栈,切到本核当前线程的内核栈(per-CPU,多核安全)
    mov [gs:PERCPU_URSP], rsp
    mov rsp, [gs:PERCPU_KSTACK]
    ; 压一个"可恢复的帧":用户 rsp/rip/rflags + callee 寄存器
    push qword [gs:PERCPU_URSP]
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
    mov r8, rax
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
    mov rax, r8
    ; sysretq(NASM 2.16 的 bin 输出不认这个助记符,手写 REX.W + 0F 07)
    db 0x48, 0x0F, 0x07

; ---------------------------------------------------------------------------
;  ksc_dispatch:rax=调用号,rdi/rsi/rdx/r10/r8/r9=参数 → rax=返回值
; ---------------------------------------------------------------------------
ksc_dispatch:
    ; KSC v0.1:1=write(fd,buf,len) 39=getpid 60=exit(code) 0x400=sleep(ms)
    ;           0x401=getcpu() → 当前 CPU 索引(同时记录用户态用过的核)
    ; 返回值:rax >= 0 成功;rax < 0 = -errno
    cmp rax, 1
    je .write
    cmp rax, 39
    je .getpid
    cmp rax, 60
    je .exit
    cmp rax, 0x400
    je .sleep
    cmp rax, 0x401
    je .getcpu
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

.getcpu:
    mov rdx, [gs:PERCPU_INDEX]
    mov rax, 1
    mov rcx, rdx
    shl rax, cl
    lock or qword [ring3_cpu_mask], rax
    mov rax, rdx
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
    ; 记录本用户线程所在核,退出计数 +1
    mov rdx, [gs:PERCPU_INDEX]
    mov rax, 1
    mov rcx, rdx
    shl rax, cl
    lock or qword [ring3_cpu_mask], rax
    lock inc dword [ring3_done]
    call sched_exit                 ; 不返回
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  user_thread_entry:新线程的 ring0 入口 → iretq 进 ring3
; ---------------------------------------------------------------------------
user_thread_entry:
    ; 取本线程 TCB 里的用户 RIP/RSP(内核栈顶/TSS.rsp0 已由调度器设置好)
    call sched_current
    mov r9, [rax + TCB_URIP]
    mov r10, [rax + TCB_URSP]
    ; 构造 iretq 帧
    push qword 0x1B                ; SS = 用户数据 RPL3
    push r10                       ; 用户栈顶(每线程不同)
    push qword 0x202               ; RFLAGS: IF=1
    push qword 0x23                ; CS = 用户代码 RPL3
    push r9                        ; 用户入口地址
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
    mov qword [ring3_cpu_mask], 0
    mov dword [ring3_running], 1
    ; 用户页可访问 + 贴用户程序
    call user_map_page
    lea rsi, [user_prog]
    mov rdi, USER_CODE
    mov rcx, user_prog_end - user_prog
    rep movsb
    ; 建用户线程(共享运行队列,可能在 BSP 或 AP 上跑)
    mov rsi, USER_CODE
    mov rdx, USER_STACK_TOP
    lea rcx, [str_ring3]
    call sched_new_user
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

; ---------------------------------------------------------------------------
;  cmd_ring3mt:两个 ring3 用户线程(分别贴到 0x04002000 / 0x04003000,不同
;               用户栈),在共享运行队列上由两个核同时跑,等两个都 exit。
; ---------------------------------------------------------------------------
cmd_ring3mt:
    push rbx
    push rcx
    cmp dword [ring3_running], 0
    jne .busy
    mov dword [ring3_done], 0
    mov qword [ring3_cpu_mask], 0
    mov dword [ring3_running], 1
    call user_map_page
    ; 贴两份用户程序
    lea rsi, [user_prog]
    mov rdi, USER_CODE + 0x2000
    mov rcx, user_prog_end - user_prog
    cld
    rep movsb
    lea rsi, [user_prog]
    mov rdi, USER_CODE + 0x3000
    mov rcx, user_prog_end - user_prog
    rep movsb
    ; 两个用户线程:不同入口、不同用户栈
    mov rsi, USER_CODE + 0x2000
    mov rdx, USER_STACK_TOP
    lea rcx, [str_ring3a]
    call sched_new_user
    mov rsi, USER_CODE + 0x3000
    mov rdx, USER_STACK_TOP - 0x1000
    lea rcx, [str_ring3b]
    call sched_new_user
    lea rsi, [msg_ring3mt_start]
    call con_print
    ; 最多等 10 秒(每 100ms 看一次)
    mov ecx, 100
.wait:
    cmp dword [ring3_done], 2
    jae .done
    push rcx
    mov rdi, 100
    call sched_sleep
    pop rcx
    dec ecx
    jnz .wait
.done:
    mov dword [ring3_running], 0
    lea rsi, [msg_ring3mt_done]
    call con_print
    mov eax, [ring3_done]
    call con_print_dec32
    lea rsi, [msg_ring3mt_cpu]
    call con_print
    mov rax, [ring3_cpu_mask]
    call con_print_dec64
    cmp dword [ring3_done], 2
    jne .fail
    ; 至少覆盖两个不同的 CPU(多核时可能是 1/3 等任意组合)
    mov rax, [ring3_cpu_mask]
    test rax, rax
    jz .fail
    lea rcx, [rax - 1]
    test rax, rcx
    jz .fail
    lea rsi, [msg_ring3mt_pass]
    jmp .pr
.fail:
    lea rsi, [msg_ring3mt_fail]
.pr:
    call con_print
    ; 用户线程结束后把 TSS.rsp0 指回当前内核线程栈顶
    call sched_current
    mov rdi, [rax + TCB_KSTACK]
    call tss_set_rsp0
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
;  getcpu(静默)→ R → 3 → sleep(1000) → G → exit
; ===========================================================================
%macro USYSCALL 0
    db 0x0F, 0x05                   ; syscall(NASM bin 输出不认 sys* 助记符)
%endmacro

user_prog:
    ; getcpu() — 记录本用户线程跑在哪个核(结果丢弃,不改变输出)
    mov rax, 0x401
    USYSCALL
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
ring3_done      dd 0        ; 已退出的用户线程数(原子加)
ring3_running   dd 0
align 8
ring3_cpu_mask  dq 0        ; 用户线程跑过的 CPU 位图

str_ring3       db 'ring3', 0
str_ring3a      db 'ring3-a', 0
str_ring3b      db 'ring3-b', 0
msg_ring3_start db 'ring3: entering user mode (syscall R -> 3 -> sleep -> G -> exit)...', 10, 0
msg_ring3_ok    db 'ring3: user program exited, back in the shell.', 10, 0
msg_ring3_exit  db '[ring3] exit, returning to kernel', 10, 0
msg_ring3_timeout db 'ring3: TIMEOUT waiting for user thread!', 10, 0
msg_ring3_busy  db 'ring3: already running', 10, 0
msg_ring3mt_start db 'ring3mt: 2 user threads on shared runqueue (R3G1E x2)...', 10, 0
msg_ring3mt_done  db 'ring3mt: done=', 0
msg_ring3mt_cpu   db ' cpu_mask=', 0
msg_ring3mt_pass  db ' (PASS)', 10, 0
msg_ring3mt_fail  db ' (FAIL)', 10, 0
