; ============================================================================
;  KKernel x86-64 — TSS / 多线程 / 抢占 / 阻塞
;
;  单核协作+抢占的极简调度器:
;    - 固定 8 个 TCB,每个线程一个静态内核栈(8 KiB)
;    - PIT 100 Hz 的 IRQ0 里调 sched_tick:先唤醒到期睡眠线程,再决定是否抢占
;    - 线程状态:0=空 1=就绪 2=运行 3=阻塞 4=睡眠
;    - sched_new(rsi=入口, rdx=名字) 建线程;入口函数返回前必须调 sched_exit
;    - sched_sleep(rdi=毫秒) 阻塞当前线程,SIT 到期后由 tick 唤醒
;    - TSS 供 ring3 中断栈切换用(见 ksc.asm);GDT 的 TSS 描述符在这里填
;    - 共享状态(tcb_tab/sched_cur/sched_count)由 sched_lock 保护(关中断自旋锁);
;      sched_schedule 在切栈前释放锁(M16-3,见 smp.asm)
;
;  TCB 每项 40 字节:
;    +0  rsp(挂起时的内核栈指针)   +8  state
;    +16 wake_tick(绝对 tick)      +24 kstack_top(用户态中断/系统调用用)
;    +32 name 指针
; ============================================================================

SCHED_MAX       equ 8
SCHED_STACK_SZ  equ 8192

ST_FREE         equ 0
ST_READY        equ 1
ST_RUN          equ 2
ST_BLOCK        equ 3
ST_SLEEP        equ 4

; ---------------------------------------------------------------------------
;  sched_init:清 TCB,main 线程占 0 号;填 TSS/GDT 并 ltr
; ---------------------------------------------------------------------------
sched_init:
    push rdi
    push rcx
    push rax
    ; 清 TCB 表(8*40 = 320 字节)
    lea rdi, [tcb_tab]
    xor eax, eax
    mov ecx, 320 / 4
    rep stosd
    ; tcb[0] = 当前执行的 main 线程
    lea rdi, [tcb_tab]
    mov dword [rdi + 8], ST_RUN
    lea rax, [str_thr_main]
    mov [rdi + 32], rax
    mov [sched_cur], rdi
    mov dword [sched_count], 1
    call tss_init
    pop rax
    pop rcx
    pop rdi
    ret

; ---------------------------------------------------------------------------
;  tss_init:清 TSS,写 GDT 的 TSS 描述符(0x28),重载 GDTR,ltr
; ---------------------------------------------------------------------------
tss_init:
    push rdi
    push rcx
    push rax
    push rbx
    push r8
    ; 清 128 字节 TSS
    lea rdi, [tss_area]
    xor eax, eax
    mov ecx, 128 / 4
    rep stosd
    ; iomap_base = 104(不装位图,> limit=103)
    mov word [tss_area + 102], 104
    ; TSS 描述符放到 GDT 0x28
    lea r8, [tss_area]
    lea rbx, [k64_gdt + 0x28]
    mov word [rbx + 0], 103         ; limit 15:0
    mov ax, r8w
    mov [rbx + 2], ax               ; base 15:0
    mov rax, r8
    shr rax, 16
    mov [rbx + 4], al               ; base 23:16
    mov byte [rbx + 5], 0x89        ; type=9(64 位 TSS),P=1,DPL=0
    mov byte [rbx + 6], 0x00        ; limit 19:16=0, flags=0
    shr rax, 8
    mov [rbx + 7], al               ; base 31:24
    mov rax, r8
    shr rax, 32
    mov [rbx + 8], rax              ; base 63:32(+保留)
    ; 重载 GDTR 并加载任务寄存器
    lgdt [k64_gdt_desc]
    mov ax, 0x28
    ltr ax
    pop r8
    pop rbx
    pop rax
    pop rcx
    pop rdi
    ret

; ---------------------------------------------------------------------------
;  tss_set_rsp0:rdi = ring3 中断/异常时用的内核栈顶
; ---------------------------------------------------------------------------
tss_set_rsp0:
    mov [tss_area + 4], rdi
    ret

; ---------------------------------------------------------------------------
;  sched_new:rsi = 入口函数, rdx = 名字 → eax=0 成功 / -1 满了
; ---------------------------------------------------------------------------
sched_new:
    push rbx
    push rcx
    push rdi
    push r8
    push r9
    mov r8, rsi                     ; 入口
    mov r9, rdx                     ; 名字
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    push rax                        ; 保存 RFLAGS
    ; 找空 TCB
    lea rbx, [tcb_tab]
    xor ecx, ecx
.find:
    cmp dword [rbx + 8], ST_FREE
    je .found
    add rbx, 40
    inc ecx
    cmp ecx, SCHED_MAX
    jb .find
    mov r9d, -1
    jmp .out
.found:
    ; 计算该线程栈顶 = tstacks + (ecx+1)*8192
    mov rax, rcx
    shl rax, 13
    lea rdi, [tstacks]
    add rdi, rax
    add rdi, SCHED_STACK_SZ
    mov [rbx + 24], rdi             ; kstack_top
    ; 构造初始栈(供 sched_switch 恢复):
    ;   [saved+0]=rbx [saved+8]=rbp [saved+16]=r12 [saved+24]=r13
    ;   [saved+32]=r14 [saved+40]=r15 [saved+48]=入口
    sub rdi, 56
    mov qword [rdi + 0], 0
    mov qword [rdi + 8], 0
    mov qword [rdi + 16], 0
    mov qword [rdi + 24], 0
    mov qword [rdi + 32], 0
    mov qword [rdi + 40], 0
    mov [rdi + 48], r8
    mov [rbx + 0], rdi              ; 挂起 rsp
    mov dword [rbx + 8], ST_READY
    mov dword [rbx + 16], 0
    mov [rbx + 32], r9              ; 名字
    inc dword [sched_count]
    xor r9d, r9d
.out:
    pop rax                         ; RFLAGS
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    mov eax, r9d                    ; 0 / -1
    pop r9
    pop r8
    pop rdi
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  sched_switch:rdi = &prev->rsp, rsi = next->rsp
;  保存本线程的 callee-saved 寄存器到它的栈,切到目标栈,恢复并返回
; ---------------------------------------------------------------------------
sched_switch:
    push r15
    push r14
    push r13
    push r12
    push rbp
    push rbx
    mov [rdi], rsp
    mov rsp, rsi
    pop rbx
    pop rbp
    pop r12
    pop r13
    pop r14
    pop r15
    sti
    ret

; ---------------------------------------------------------------------------
;  sched_schedule:环形找下一个 READY(当前线程若 READY 且无更好选择就继续跑)
;  调用前调用者已把当前线程置成 READY/BLOCK/SLEEP/FREE
; ---------------------------------------------------------------------------
sched_schedule:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    push rax                        ; 保存 RFLAGS
    ; 当前槽位索引 = (sched_cur - tcb_tab)/40
    mov rax, [sched_cur]
    lea r8, [tcb_tab]
    sub rax, r8
    xor edx, edx
    mov rbx, 40
    div rbx
    mov r9, rax                     ; cur index
    mov rcx, 1                      ; 从 +1 开始扫
.scan:
    mov r10, r9
    add r10, rcx
    and r10, SCHED_MAX - 1
    mov rax, r10
    imul rax, 40
    lea r11, [tcb_tab]
    add r11, rax
    cmp dword [r11 + 8], ST_READY
    je .chosen
    inc rcx
    cmp rcx, SCHED_MAX
    jb .scan
    ; 没别的线程:当前是 READY 就继续跑它,否则直接返回
    mov rax, [sched_cur]
    cmp dword [rax + 8], ST_READY
    jne .restore
    mov r11, rax
.chosen:
    cmp r11, [sched_cur]
    je .restore
    ; 切到 r11
    mov r12, [sched_cur]            ; prev
    mov r13, [r11 + 0]              ; next->rsp
    mov [sched_cur], r11
    mov dword [r11 + 8], ST_RUN
    mov [gs:PERCPU_CUR], r11        ; per-CPU 当前线程
    ; 先释放 sched_lock 再切换(绝不能持锁切栈);保持 IF=0 直到切完,
    ; 目标线程的 sched_switch 会 sti,本线程恢复后再 popfq 还原进入时的 IF。
    lea rdi, [sched_lock]
    call smp_spin_unlock
    mov rdi, r12                    ; &prev[0] = &prev->rsp
    mov rsi, r13
    call sched_switch
    ; 被切回:锁已由切走者释放,恢复本线程进入调度器时的 IF
    pop rax
    push rax
    popfq
    jmp .done
.restore:
    ; 回到本线程:当前就是自己,状态置 RUN
    mov rax, [sched_cur]
    mov dword [rax + 8], ST_RUN
    pop rax
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  sched_yield:让出 CPU
; ---------------------------------------------------------------------------
sched_yield:
    push rax
    push rdx
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    mov rdx, rax                    ; RFLAGS
    mov rax, [sched_cur]
    cmp dword [rax + 8], ST_RUN
    jne .skip
    mov dword [rax + 8], ST_READY
    mov rax, rdx
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    call sched_schedule
    jmp .out
.skip:
    mov rax, rdx
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
.out:
    pop rdx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  sched_sleep:rdi = 毫秒(阻塞);tick 到期后由 sched_tick 唤醒
; ---------------------------------------------------------------------------
sched_sleep:
    push rbx
    push rcx
    push rdx
    push r8
    ; ms/10 + ticks + 1
    mov rax, rdi
    xor edx, edx
    mov rcx, 10
    div rcx
    add rax, [ticks]
    inc rax
    mov r8, rax                     ; 唤醒 tick
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    mov rdx, rax                    ; RFLAGS
    mov rbx, [sched_cur]
    mov [rbx + 16], r8
    mov dword [rbx + 8], ST_SLEEP
    mov rax, rdx
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    call sched_schedule
    pop r8
    pop rdx
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  sched_block:阻塞当前线程(等别人 wake)
; ---------------------------------------------------------------------------
sched_block:
    push rax
    push rdx
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    mov rdx, rax                    ; RFLAGS
    mov rax, [sched_cur]
    mov dword [rax + 8], ST_BLOCK
    mov rax, rdx
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    call sched_schedule
    pop rdx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  sched_wake:rdi = TCB 指针;若在睡眠/阻塞中则置就绪
; ---------------------------------------------------------------------------
sched_wake:
    push rdi
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    pop rdi
    push rax                        ; RFLAGS
    cmp dword [rdi + 8], ST_SLEEP
    je .wake
    cmp dword [rdi + 8], ST_BLOCK
    jne .out
.wake:
    mov dword [rdi + 8], ST_READY
.out:
    pop rax
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    ret

; ---------------------------------------------------------------------------
;  sched_tick:IRQ0 里调用;唤醒到期睡眠线程 + 抢占
; ---------------------------------------------------------------------------
sched_tick:
    push rbx
    push rcx
    push rdx
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    mov rdx, rax                    ; RFLAGS
    ; 唤醒到期睡眠线程
    lea rbx, [tcb_tab]
    mov ecx, SCHED_MAX
.wake_loop:
    cmp dword [rbx + 8], ST_SLEEP
    jne .next
    mov rax, [ticks]
    cmp rax, [rbx + 16]
    jb .next
    mov dword [rbx + 8], ST_READY
.next:
    add rbx, 40
    loop .wake_loop
    mov rax, rdx
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    ; 只唤醒,不抢占。
    ; 从 IRQ 处理里直接换栈很危险:被换出的线程恢复后 IF 仍是 0
    ; (IF 是 CPU 状态,不在 sched_switch 保存的上下文里),它的 hlt 就再也醒不过来。
    ; 内核线程之间靠 yield/sleep 协作切换,由调用方在正常上下文里让出。
    pop rdx
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  sched_exit:结束当前线程(不返回)
; ---------------------------------------------------------------------------
sched_exit:
    push rax
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    push rax                        ; RFLAGS
    mov rax, [sched_cur]
    mov dword [rax + 8], ST_FREE
    dec dword [sched_count]
    pop rax
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    pop rax
    ; 没有可运行线程时不能 cli+hlt 卡死:开中断空转,让定时器把睡眠线程叫醒
.idle:
    call sched_schedule
    sti
    hlt
    jmp .idle

; ---------------------------------------------------------------------------
;  sched_current:返回当前 TCB 指针
; ---------------------------------------------------------------------------
sched_current:
    push rcx
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    mov rcx, rax                    ; RFLAGS
    mov rax, [sched_cur]
    push rax                        ; 返回值
    mov rax, rcx
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    pop rax
    pop rcx
    ret

; ---------------------------------------------------------------------------
;  sched_count_ready:返回 READY/RUN 线程数(调试用)
; ---------------------------------------------------------------------------
sched_count_ready:
    push rbx
    push rcx
    push rdx
    lea rdi, [sched_lock]
    call smp_lock_irqsave
    push rax                        ; RFLAGS
    xor eax, eax
    lea rbx, [tcb_tab]
    mov ecx, SCHED_MAX
.loop:
    cmp dword [rbx + 8], ST_READY
    je .inc
    cmp dword [rbx + 8], ST_RUN
    jne .next
.inc:
    inc eax
.next:
    add rbx, 40
    loop .loop
    mov edx, eax                    ; 结果
    pop rax
    lea rdi, [sched_lock]
    call smp_unlock_irqrestore
    mov eax, edx
    pop rdx
    pop rcx
    pop rbx
    ret

; ===========================================================================
;  多线程测试(mt 命令)
; ===========================================================================
mt_done    dd 0

mt_thread_a:
    mov r12, 6
.a_loop:
    lea rsi, [msg_mt_a]
    call con_print
    call sched_yield
    dec r12
    jnz .a_loop
    inc dword [mt_done]
    call sched_exit

mt_thread_b:
    mov r12, 6
.b_loop:
    lea rsi, [msg_mt_b]
    call con_print
    call sched_yield
    dec r12
    jnz .b_loop
    inc dword [mt_done]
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
    inc dword [mt_done]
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
;  数据
; ===========================================================================
align 16
tcb_tab     times SCHED_MAX * 40 db 0
sched_cur   dq 0
sched_count dd 0

str_thr_main db 'main', 0
str_thr_a    db 'mt-a', 0
str_thr_b    db 'mt-b', 0
str_thr_c    db 'mt-c', 0

msg_mt_a     db 'A', 0
msg_mt_b     db 'B', 0
msg_mt_c     db 'C', 0
msg_mt_start db 10, 'mt: 3 threads started (A/B yield, C sleeps)...', 10, 0
msg_mt_done  db 'mt: all threads finished.', 10, 0


; ===========================================================================
;  BSS(不占 K64.BIN 体积;K64 加载器只读文件内容,这些是纯内存区)
; ===========================================================================
section .bss
align 16
tstacks     resb SCHED_MAX * SCHED_STACK_SZ
tss_area    resb 128

section .text
