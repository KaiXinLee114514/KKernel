; ============================================================================
;  KKernel x86-64 — TSS / 多线程 / 抢占 / 阻塞(SMP:共享运行队列 + 每核 idle)
;
;  M16-4 之后的调度器:
;    - 8 个普通线程槽(TCB 0..7)+ 每核一个 idle TCB(TCB 8+cpu,共 8 个)
;    - 共享运行队列:所有核都在 sched_lock 保护下从同一张 TCB 表里抢 READY 线程
;    - 每个核的当前线程放在 per-CPU 块 gs:[PERCPU_CUR];TCB.CPU 记录当前执行核,
;      READY/BLOCK/SLEEP/FREE 线程的 CPU=-1(可被任意核抢走),RUN 线程不会被别的核抢
;    - 状态切换在 sched_switch 里"保存完 rsp 之后、持 sched_lock 时"完成,
;      再把锁释放掉才切栈(绝不持锁运行新线程)
;    - AP 的 idle TCB 一开始由 sched_ap_start 装入;空闲时 sti; hlt 等 IPI
;    - PIT IRQ0(BSP)里的 sched_tick 唤醒到期睡眠线程并把其它核踢醒(IPI 0x40)
;    - TSS 每核一份(GDT 0x28 + cpu*16),TSS.rsp0 / PERCPU_KSTACK 每次切换时更新
;
;  TCB 每项 64 字节:
;    +0  rsp(挂起时的内核栈指针)   +8  state(dword)   +12 cpu(dword, -1=无主)
;    +16 wake_tick(绝对 tick)      +24 kstack_top(用户态中断/系统调用用)
;    +32 name 指针                 +40 user_rip        +48 user_rsp
; ============================================================================

SCHED_MAX       equ 8                 ; 普通线程槽数
SCHED_CPUS      equ 8                 ; 最多核数(per-CPU idle TCB 数)
SCHED_IDLE_BASE equ 8
SCHED_TOTAL     equ 16
TCB_SIZE        equ 64
TCB_RSP         equ 0
TCB_STATE       equ 8
TCB_CPU         equ 12
TCB_WAKE        equ 16
TCB_KSTACK      equ 24
TCB_NAME        equ 32
TCB_URIP        equ 40
TCB_URSP        equ 48

SCHED_STACK_SZ  equ 8192

ST_FREE         equ 0
ST_READY        equ 1
ST_RUN          equ 2
ST_BLOCK        equ 3
ST_SLEEP        equ 4

; ---------------------------------------------------------------------------
;  sched_init:清 TCB,main 线程占 0 号,初始化每核 idle TCB;填 TSS/GDT 并 ltr
; ---------------------------------------------------------------------------
sched_init:
    push rdi
    push rsi
    push rcx
    push rdx
    push rax
    cld
    ; 清 TCB 表(16*64 = 1024 字节)
    lea rdi, [tcb_tab]
    xor eax, eax
    mov ecx, (SCHED_TOTAL * TCB_SIZE) / 4
    rep stosd
    ; tcb[0] = 当前执行的 main 线程(BSP)
    lea rdi, [tcb_tab]
    mov dword [rdi + TCB_STATE], ST_RUN
    mov dword [rdi + TCB_CPU], 0
    lea rax, [str_thr_main]
    mov [rdi + TCB_NAME], rax
    mov rax, rsp
    mov [rdi + TCB_KSTACK], rax
    ; per_cpu[0] 的 CUR/KSTACK(GS 基址在 smp_init 里才设置,这里先写内存)
    lea rax, [per_cpu]
    mov [rax + PERCPU_CUR], rdi
    mov rdx, [rdi + TCB_KSTACK]
    mov [rax + PERCPU_KSTACK], rdx
    mov dword [sched_count], 1
    ; ---- 每核 idle TCB:一个全新上下文(入口 sched_idle_thread)----
    xor ecx, ecx
.idle_loop:
    mov eax, ecx
    add eax, SCHED_IDLE_BASE
    shl eax, 6                      ; idx * TCB_SIZE
    lea rdi, [tcb_tab]
    add rdi, rax
    ; 栈顶 = tstacks + (idx+1)*8192
    mov eax, ecx
    add eax, SCHED_IDLE_BASE
    inc eax
    shl rax, 13
    lea rdx, [tstacks]
    add rdx, rax
    mov [rdi + TCB_KSTACK], rdx
    sub rdx, 56
    mov qword [rdx + 0], 0
    mov qword [rdx + 8], 0
    mov qword [rdx + 16], 0
    mov qword [rdx + 24], 0
    mov qword [rdx + 32], 0
    mov qword [rdx + 40], 0
    lea rax, [sched_idle_thread]
    mov [rdx + 48], rax
    mov [rdi + TCB_RSP], rdx
    mov dword [rdi + TCB_STATE], ST_READY
    mov dword [rdi + TCB_CPU], ecx
    lea rax, [str_thr_idle]
    mov [rdi + TCB_NAME], rax
    inc ecx
    cmp ecx, SCHED_CPUS
    jb .idle_loop
    call tss_init
    pop rax
    pop rdx
    pop rcx
    pop rsi
    pop rdi
    ret

; ---------------------------------------------------------------------------
;  tss_init:清 8 份 TSS,在 GDT 0x28 处填 8 个 16 字节 TSS 描述符(每核一个),
;            重载 GDTR 并给 BSP ltr(0x28)
; ---------------------------------------------------------------------------
tss_init:
    push rdi
    push rsi
    push rcx
    push rax
    push rbx
    push r8
    cld
    lea rdi, [tss_tab]
    xor eax, eax
    mov ecx, (SCHED_CPUS * 128) / 4
    rep stosd
    xor ecx, ecx
.loop:
    ; r8 = &tss_tab[cpu]
    mov eax, ecx
    shl eax, 7
    lea r8, [tss_tab]
    add r8, rax
    mov word [r8 + 102], 104        ; iomap_base(不装位图)
    ; rbx = &k64_gdt[5 + cpu*2] = k64_gdt + 0x28 + cpu*16
    mov eax, ecx
    shl eax, 4
    lea rbx, [k64_gdt + 0x28]
    add rbx, rax
    mov word [rbx + 0], 103         ; limit 15:0
    mov ax, r8w
    mov [rbx + 2], ax
    mov rax, r8
    shr rax, 16
    mov [rbx + 4], al
    mov byte [rbx + 5], 0x89        ; type=9(64 位 TSS),P=1,DPL=0
    mov byte [rbx + 6], 0x00
    shr rax, 8
    mov [rbx + 7], al
    mov rax, r8
    shr rax, 32
    mov [rbx + 8], rax
    inc ecx
    cmp ecx, SCHED_CPUS
    jb .loop
    lgdt [k64_gdt_desc]
    mov ax, 0x28
    ltr ax
    ; BSP 的 per-CPU TSS 指针 + 默认 rsp0(先直接写 per_cpu[0],此时还没设 GS)
    lea rax, [tss_tab]
    mov [per_cpu + PERCPU_TSS], rax
    mov rdx, [tcb_tab + TCB_KSTACK]
    mov [rax + 4], rdx              ; BSP TSS.rsp0 = main 线程栈顶
    pop r8
    pop rbx
    pop rax
    pop rcx
    pop rsi
    pop rdi
    ret

; ---------------------------------------------------------------------------
;  tss_init_ap:AP 从 trampoline 调用(GS 已就绪) — 设置自己的 TSS 指针并 ltr
;              选择子 = 0x28 + cpu*16
; ---------------------------------------------------------------------------
tss_init_ap:
    push rax
    push rcx
    push rdx
    mov ecx, [gs:PERCPU_INDEX]
    mov eax, ecx
    shl eax, 7
    lea rdx, [tss_tab]
    add rdx, rax
    mov [gs:PERCPU_TSS], rdx
    mov word [rdx + 102], 104
    shl ecx, 4
    add ecx, 0x28
    ltr cx
    pop rdx
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  tss_set_rsp0:rdi = ring3 中断/异常时用的内核栈顶(当前核的 TSS)
; ---------------------------------------------------------------------------
tss_set_rsp0:
    mov rax, [gs:PERCPU_TSS]
    mov [rax + 4], rdi
    mov [gs:PERCPU_KSTACK], rdi
    ret

; ---------------------------------------------------------------------------
;  sched_new:rsi = 入口函数, rdx = 名字 → eax=0 成功 / -1 满了
; ---------------------------------------------------------------------------
sched_new:
    mov r8, rsi                     ; kernel 入口
    mov r9, rdx                     ; 名字
    xor r10d, r10d                  ; user_rip
    xor r11d, r11d                  ; user_rsp
    jmp sched_new_common

; ---------------------------------------------------------------------------
;  sched_new_user:rsi = 用户 RIP, rdx = 用户 RSP, rcx = 名字 → eax=0 / -1
;  线程内核入口固定为 user_thread_entry(iretq 进 ring3)
; ---------------------------------------------------------------------------
sched_new_user:
    mov r10, rsi
    mov r11, rdx
    mov r9, rcx
    lea r8, [user_thread_entry]
    jmp sched_new_common

; ---------------------------------------------------------------------------
;  sched_new_common:r8=内核入口 r9=名字 r10=user_rip r11=user_rsp → eax=0/-1
; ---------------------------------------------------------------------------
sched_new_common:
    push rbx
    push rcx
    push rdi
    push r8
    push r9
    push r10
    push r11
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    push rax                        ; 保存 RFLAGS
    lea rbx, [tcb_tab]
    xor ecx, ecx
.find:
    cmp dword [rbx + TCB_STATE], ST_FREE
    je .found
    add rbx, TCB_SIZE
    inc ecx
    cmp ecx, SCHED_MAX
    jb .find
    pop rax
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    mov eax, -1
    jmp .out
.found:
    ; 栈顶 = tstacks + (ecx+1)*8192
    mov rax, rcx
    inc rax
    shl rax, 13
    lea rdx, [tstacks]
    add rdx, rax
    mov [rbx + TCB_KSTACK], rdx
    ; 初始栈:6 个 callee-saved + 入口
    sub rdx, 56
    mov qword [rdx + 0], 0
    mov qword [rdx + 8], 0
    mov qword [rdx + 16], 0
    mov qword [rdx + 24], 0
    mov qword [rdx + 32], 0
    mov qword [rdx + 40], 0
    mov [rdx + 48], r8
    mov [rbx + TCB_RSP], rdx
    mov dword [rbx + TCB_STATE], ST_READY
    mov dword [rbx + TCB_CPU], -1
    mov qword [rbx + TCB_WAKE], 0
    mov [rbx + TCB_NAME], r9
    mov [rbx + TCB_URIP], r10
    mov [rbx + TCB_URSP], r11
    inc dword [sched_count]
    pop rax
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    ; 把其它核踢醒,让空闲 AP 来抢新线程
    call smp_kick_all
    xor eax, eax
.out:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  sched_switch:rdi=prev TCB, rsi=next TCB, edx=prev 离开 RUN 后的状态
;    进入时 sched_lock 已被持有且 IF=0;把 prev 的 rsp 存好并改好 prev 状态后
;    释放 sched_lock,再切到 next 栈;next 的 sched_switch 会 sti 并 ret。
; ---------------------------------------------------------------------------
sched_switch:
    push r15
    push r14
    push r13
    push r12
    push rbp
    push rbx
    mov [rdi + TCB_RSP], rsp
    ; ---- prev 状态迁移(仍在 sched_lock 保护下)----
    lea rax, [tcb_tab + SCHED_MAX * TCB_SIZE]
    cmp rdi, rax
    jae .prev_idle
    mov dword [rdi + TCB_CPU], -1
    cmp edx, ST_FREE
    jne .not_free
    dec dword [sched_count]
.not_free:
    mov [rdi + TCB_STATE], edx
    jmp .prev_done
.prev_idle:
    mov dword [rdi + TCB_STATE], ST_READY
.prev_done:
    ; 释放 sched_lock(保持 IF=0,新线程的 sti 在最后)
    mov byte [sched_lock], 0
    mov rsp, [rsi + TCB_RSP]
    pop rbx
    pop rbp
    pop r12
    pop r13
    pop r14
    pop r15
    sti
    ret

; ---------------------------------------------------------------------------
;  sched_schedule:edi = 当前线程离开 RUN 后的目标状态(READY/BLOCK/SLEEP/FREE)
;    共享运行队列:在 sched_lock 下从当前槽位之后环形扫描 READY 且无主的普通
;    线程;没有就切到本核 idle TCB。切栈/状态迁移见 sched_switch。
; ---------------------------------------------------------------------------
sched_schedule:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi                   ; 目标状态
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    push rax                        ; 保存 RFLAGS
    mov r13, [gs:PERCPU_CUR]        ; prev TCB
    mov r14d, [gs:PERCPU_INDEX]     ; 本核索引
    ; 扫描起点:prev 是普通线程则从它的下一槽开始;idle 则从 0
    xor ecx, ecx
    lea rax, [tcb_tab + SCHED_MAX * TCB_SIZE]
    cmp r13, rax
    jae .start_ok
    mov rax, r13
    lea rdx, [tcb_tab]
    sub rax, rdx
    shr rax, 6                      ; /64
    lea ecx, [eax + 1]
    and ecx, SCHED_MAX - 1
.start_ok:
    xor ebx, ebx                    ; next = NULL
    mov r10d, ecx                   ; idx
    mov r11d, SCHED_MAX             ; 最多看 8 个
.scan:
    mov eax, r10d
    shl eax, 6
    lea rdx, [tcb_tab]
    add rdx, rax
    cmp dword [rdx + TCB_STATE], ST_READY
    jne .scan_next
    cmp dword [rdx + TCB_CPU], -1
    jne .scan_next
    mov rbx, rdx
    jmp .scan_done
.scan_next:
    inc r10d
    cmp r10d, SCHED_MAX
    jb .no_wrap
    xor r10d, r10d
.no_wrap:
    dec r11d
    jnz .scan
.scan_done:
    test rbx, rbx
    jz .no_normal
    ; 认领 next
    mov dword [rbx + TCB_STATE], ST_RUN
    mov [rbx + TCB_CPU], r14d
    mov r15, rbx
    jmp .got_next
.no_normal:
    ; 没有别的普通线程:若 prev 是普通线程且只是 yield,就继续跑它
    lea rax, [tcb_tab + SCHED_MAX * TCB_SIZE]
    cmp r13, rax
    jae .no_normal_idle
    cmp r12d, ST_READY
    je .stay
.no_normal_idle:
    ; 选本核 idle TCB
    mov eax, r14d
    add eax, SCHED_IDLE_BASE
    shl eax, 6
    lea r15, [tcb_tab]
    add r15, rax
    cmp r15, r13
    je .stay_idle
    mov dword [r15 + TCB_STATE], ST_RUN
    mov [r15 + TCB_CPU], r14d
    jmp .got_next
.stay_idle:
    mov dword [r13 + TCB_STATE], ST_RUN
.stay:
    pop rax
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.got_next:
    ; 更新本核当前线程 / 内核栈顶 / TSS.rsp0
    mov [gs:PERCPU_CUR], r15
    mov rax, [r15 + TCB_KSTACK]
    mov [gs:PERCPU_KSTACK], rax
    mov [gs:PERCPU_STACK], rax
    mov rdx, [gs:PERCPU_TSS]
    mov [rdx + 4], rax
    mov rdi, r13                    ; prev
    mov rsi, r15                    ; next
    mov edx, r12d                   ; prev 目标状态
    call sched_switch
    ; 被切回:锁/栈都由切走者处理完毕,恢复进入调度器前的 IF
    popfq
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  sched_idle_thread:每核 idle TCB 的入口(新上下文栈上的 ret 目标)
;    空闲时 IF=0 进 sched_schedule(没活就回到这里)然后 sti; hlt 等中断/IPI。
;    AP 的 idle 还负责响应 BSP 的 `smp` 压测(smp_go)。
; ---------------------------------------------------------------------------
sched_idle_thread:
    sti
.loop:
    cli
    mov eax, [gs:PERCPU_INDEX]
    test eax, eax
    jz .no_stress
    cmp byte [smp_go], 0
    je .no_stress
    call smp_ap_stress
.no_stress:
    mov edi, ST_READY
    call sched_schedule
    sti
    hlt
    jmp .loop

; ---------------------------------------------------------------------------
;  sched_ap_start:AP 初始化完后从 trampoline 跳进来(IF=0, GS 就绪)
;    把本核 idle TCB 设为当前,释放锁后直接装入它的初始上下文并返回其入口。
;    不返回(控制流进入 sched_idle_thread)。
; ---------------------------------------------------------------------------
sched_ap_start:
    cli
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    mov r14d, [gs:PERCPU_INDEX]
    mov eax, r14d
    add eax, SCHED_IDLE_BASE
    shl eax, 6
    lea r15, [tcb_tab]
    add r15, rax
    mov dword [r15 + TCB_STATE], ST_RUN
    mov [r15 + TCB_CPU], r14d
    mov [gs:PERCPU_CUR], r15
    mov rax, [r15 + TCB_KSTACK]
    mov [gs:PERCPU_KSTACK], rax
    mov [gs:PERCPU_STACK], rax
    mov rdx, [gs:PERCPU_TSS]
    mov [rdx + 4], rax
    mov byte [sched_lock], 0
    mov rsp, [r15 + TCB_RSP]
    pop rbx
    pop rbp
    pop r12
    pop r13
    pop r14
    pop r15
    sti
    ret

; ---------------------------------------------------------------------------
;  sched_yield:让出 CPU(目标状态 READY;同核没别的线程就直接继续)
; ---------------------------------------------------------------------------
sched_yield:
    mov edi, ST_READY
    call sched_schedule
    ret

; ---------------------------------------------------------------------------
;  sched_sleep:rdi = 毫秒(阻塞);tick 到期后由 sched_tick 唤醒
; ---------------------------------------------------------------------------
sched_sleep:
    push rax
    push rcx
    push rdx
    ; 唤醒 tick = ms/10 + ticks + 1
    mov rax, rdi
    xor edx, edx
    mov rcx, 10
    div rcx
    add rax, [ticks]
    inc rax
    mov rdx, [gs:PERCPU_CUR]
    mov [rdx + TCB_WAKE], rax
    mov edi, ST_SLEEP
    call sched_schedule
    pop rdx
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  sched_block:阻塞当前线程(等别人 wake)
; ---------------------------------------------------------------------------
sched_block:
    mov edi, ST_BLOCK
    call sched_schedule
    ret

; ---------------------------------------------------------------------------
;  sched_wake:rdi = TCB 指针;若在睡眠/阻塞中则置就绪,并踢醒其它核
; ---------------------------------------------------------------------------
sched_wake:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    push rax                        ; 保存 RFLAGS
    xor r13d, r13d
    mov eax, [r12 + TCB_STATE]
    cmp eax, ST_SLEEP
    je .wake
    cmp eax, ST_BLOCK
    jne .nowake
.wake:
    cmp dword [r12 + TCB_CPU], -1
    jne .nowake
    mov dword [r12 + TCB_STATE], ST_READY
    mov r13d, 1
.nowake:
    pop rax
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    test r13d, r13d
    jz .out
    call smp_kick_all
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  sched_tick:由 BSP 的 PIT IRQ0 调用(IF=0);唤醒到期睡眠线程,并踢醒其它核
; ---------------------------------------------------------------------------
sched_tick:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    push rax
    xor r13d, r13d                  ; woke 标志
    mov r12, [ticks]
    xor ecx, ecx
.scan:
    mov eax, ecx
    shl eax, 6
    lea rdx, [tcb_tab]
    add rdx, rax
    cmp dword [rdx + TCB_STATE], ST_SLEEP
    jne .next
    cmp dword [rdx + TCB_CPU], -1
    jne .next
    mov rax, [rdx + TCB_WAKE]
    cmp r12, rax
    jb .next
    mov dword [rdx + TCB_STATE], ST_READY
    mov r13d, 1
.next:
    inc ecx
    cmp ecx, SCHED_MAX
    jb .scan
    pop rax
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    test r13d, r13d
    jz .out
    call smp_kick_all
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  sched_exit:退出当前线程(不返回;由 sched_switch 减 sched_count)
; ---------------------------------------------------------------------------
sched_exit:
    mov edi, ST_FREE
    call sched_schedule
.hang:
    cli
    hlt
    jmp .hang

; ---------------------------------------------------------------------------
;  sched_current:返回当前线程 TCB 指针(不需要锁:只有本核会改 gs:CUR)
; ---------------------------------------------------------------------------
sched_current:
    mov rax, [gs:PERCPU_CUR]
    ret

; ---------------------------------------------------------------------------
;  sched_count_ready:返回普通线程中 READY+RUN 的数量(锁内统计)
; ---------------------------------------------------------------------------
sched_count_ready:
    push rbx
    push rcx
    push rdx
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    push rax
    xor r8d, r8d
    xor ecx, ecx
.loop:
    mov edx, ecx
    shl edx, 6
    lea rbx, [tcb_tab]
    add rbx, rdx
    mov edx, [rbx + TCB_STATE]
    cmp edx, ST_READY
    je .cnt
    cmp edx, ST_RUN
    jne .next
.cnt:
    inc r8d
.next:
    inc ecx
    cmp ecx, SCHED_MAX
    jb .loop
    pop rax
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    mov eax, r8d
    pop rdx
    pop rcx
    pop rbx
    ret

; ===========================================================================
;  mt 演示线程(A/B yield 6 次,C sleep 3 次)
; ===========================================================================
mt_thread_a:
    mov r12, 6
.a_loop:
    lea rsi, [msg_mt_a]
    call con_print
    call sched_yield
    dec r12
    jnz .a_loop
    lock inc dword [mt_done]
    call sched_exit

mt_thread_b:
    mov r12, 6
.b_loop:
    lea rsi, [msg_mt_b]
    call con_print
    call sched_yield
    dec r12
    jnz .b_loop
    lock inc dword [mt_done]
    call sched_exit

mt_thread_c:
    mov r12, 3
.c_loop:
    lea rsi, [msg_mt_c]
    call con_print
    mov rdi, 300
    call sched_sleep
    dec r12
    jnz .c_loop
    lock inc dword [mt_done]
    call sched_exit

; ---------------------------------------------------------------------------
;  cmd_mt:建 3 个线程跑演示,等它们结束
; ---------------------------------------------------------------------------
cmd_mt:
    push rbx
    push rcx
    mov dword [mt_done], 0
    lea rsi, [mt_thread_a]
    lea rdx, [str_thr_a]
    call sched_new
    lea rsi, [mt_thread_b]
    lea rdx, [str_thr_b]
    call sched_new
    lea rsi, [mt_thread_c]
    lea rdx, [str_thr_c]
    call sched_new
    lea rsi, [msg_mt_start]
    call con_print
    ; 等三个线程都结束(每 100ms 看一次,最多 5 秒)
    mov ecx, 50
.wait:
    cmp dword [mt_done], 3
    jae .done
    push rcx
    mov rdi, 100
    call sched_sleep
    pop rcx
    dec ecx
    jnz .wait
.done:
    lea rsi, [msg_mt_done]
    call con_print
    pop rcx
    pop rbx
    ret

; ===========================================================================
;  smpmt 演示:两个线程在两个核上同时跑(barrier 证明并发),都结束后打印
; ===========================================================================
smpmt_thread:
    ; 记录自己跑在哪个核:mask |= 1 << cpu
    mov ecx, [gs:PERCPU_INDEX]
    mov eax, 1
    shl rax, cl
    lock or qword [smpmt_mask], rax
    lock inc dword [smpmt_started]
    ; 等另一个线程也到 barrier(最多约 1e9 TSC 周期,约 0.5 秒)
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r14, rax
    mov rax, 1000000000
    add r14, rax
.wait:
    cmp dword [smpmt_started], 2
    jae .go
    rdtsc
    shl rdx, 32
    or rax, rdx
    cmp rax, r14
    jb .wait
.go:
    ; 两个线程重叠做一点原子工作
    mov r12d, 10000
.work:
    lock inc qword [smpmt_work]
    dec r12d
    jnz .work
    lock inc dword [smpmt_done]
    call sched_exit

; ---------------------------------------------------------------------------
;  cmd_smpmt:创建两个 smpmt 线程,等 done==2 后打印 cpu 覆盖 mask
; ---------------------------------------------------------------------------
cmd_smpmt:
    push rbx
    push rcx
    mov dword [smpmt_started], 0
    mov dword [smpmt_done], 0
    mov qword [smpmt_mask], 0
    mov qword [smpmt_work], 0
    lea rsi, [smpmt_thread]
    lea rdx, [str_thr_sa]
    call sched_new
    lea rsi, [smpmt_thread]
    lea rdx, [str_thr_sb]
    call sched_new
    lea rsi, [msg_smpmt_start]
    call con_print
    mov ecx, 50
.wait:
    cmp dword [smpmt_done], 2
    jae .done
    push rcx
    mov rdi, 100
    call sched_sleep
    pop rcx
    dec ecx
    jnz .wait
.done:
    lea rsi, [msg_smpmt_done]
    call con_print
    mov eax, [smpmt_done]
    call con_print_dec32
    lea rsi, [msg_smpmt_cpu]
    call con_print
    mov rax, [smpmt_mask]
    call con_print_dec64
    cmp dword [smpmt_done], 2
    jne .fail
    ; 至少覆盖两个不同的 CPU(不要求恰好是 CPU0/CPU1,4 核时可能在 1/3 上)
    mov rax, [smpmt_mask]
    test rax, rax
    jz .fail
    lea rcx, [rax - 1]
    test rax, rcx
    jz .fail
    lea rsi, [msg_smpmt_pass]
    jmp .print
.fail:
    lea rsi, [msg_smpmt_fail]
.print:
    call con_print
    pop rcx
    pop rbx
    ret

; ===========================================================================
;  数据
; ===========================================================================
align 16
tcb_tab     times SCHED_TOTAL * TCB_SIZE db 0
sched_count dd 0

str_thr_main db 'main', 0
str_thr_idle db 'idle', 0
str_thr_a    db 'mt-a', 0
str_thr_b    db 'mt-b', 0
str_thr_c    db 'mt-c', 0
str_thr_sa   db 'smpmt-a', 0
str_thr_sb   db 'smpmt-b', 0

mt_done      dd 0
align 8
smpmt_started dd 0
smpmt_done    dd 0
align 8
smpmt_mask    dq 0
smpmt_work    dq 0

msg_mt_a     db 'A', 0
msg_mt_b     db 'B', 0
msg_mt_c     db 'C', 0
msg_mt_start db 10, 'mt: 3 threads started (A/B yield, C sleeps)...', 10, 0
msg_mt_done  db 'mt: all threads finished.', 10, 0
msg_smpmt_start db 'smpmt: 2 threads across CPUs (barrier)...', 10, 0
msg_smpmt_done  db 'smpmt: done=', 0
msg_smpmt_cpu   db ' cpu_mask=', 0
msg_smpmt_pass  db ' (PASS)', 10, 0
msg_smpmt_fail  db ' (FAIL)', 10, 0

; ===========================================================================
;  BSS(不占 K64.BIN 体积;K64 加载器只读文件内容,这些是纯内存区)
; ===========================================================================
section .bss
align 16
tstacks     resb SCHED_TOTAL * SCHED_STACK_SZ
align 16
tss_tab     resb SCHED_CPUS * 128

section .text
