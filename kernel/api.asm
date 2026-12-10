; ============================================================================
;  KKernel — 程序接口(int 0x30)
;
;  磁盘上的程序怎么跟内核说话?如果直接 `call` 内核里的函数,那函数的**绝对地址**
;  会随内核代码变化而变 —— 程序编好就作废了。所以用软中断当门:
;
;      eax = 功能号,其它寄存器放参数,`int 0x30` 进去
;
;      0  打印字符串        esi = UTF-8 字符串地址(0 结尾)
;      1  打印十进制        ebx = 数值
;      2  打印十六进制      ebx = 数值
;      3  打印一个码位      ebx = Unicode 码位(可以打中文)
;      4  设颜色            bl  = 属性字节(和文本模式一样,如 0x0A 亮绿)
;      5  等一个按键        → 返回 al = ASCII(方向键之类会被跳过)
;      6  清屏              → 光标回左上角
;      7  读文件            esi = 文件名,edi = 缓冲区,ecx = 最多读几字节
;                           → eax = 实际字节数,失败 = -1
;      8  写文件            esi = 文件名,edi = 数据,ecx = 字节数
;                           → eax = 0 成功,-1 失败(没挂载/盘满)
;      9  定位光标          ebx = 行,ecx = 列(从 0 开始,超界自动夹住)
;      10 等一个键事件      → eax = ASCII;扩展键 = 0x100+编号
;                           (1 上 2 下 3 左 4 右 5 Home 6 End 7 Del 8 PgUp 9 PgDn)
;      11 屏幕尺寸          → eax = 每行几个字符格,ebx = 几行
;      12 取程序参数        → esi = 参数字符串(`run PROG 参数` 里那截,没有就是 "")
;      13 在指定位置画字    esi = 字符串,ebx = 行,ecx = 列,edx = 最多几格
;                           → eax = 实际占几格(不滚屏,编辑器重画一行用)
;      14 蜂鸣器(嘀)       ebx = 频率 Hz,ecx = 持续毫秒(频率 <= 0 = 静音等这么久,
;                           谱子里的休止符就靠它);音高准、时值是估的,见 speaker.asm
;
;  ── KR²NL 可交互输出(M14b,见 kernel/k2nl.asm)────────────────────────
;      32 k2nl_begin  →清空登记表,开始一个"可交互输出块"
;      33 k2nl_item_begin  →标记下一个条目的起点(先调它,再打印这一行)
;      34 k2nl_add    ebx = 类型(0 文本 / 1 命令 / 2 文件行),
;                     esi = 标签(打印在屏幕上的那串,显示用),
;                     edi = 动作(类型 1 = shell 命令;类型 2 = "文件名\x01行号")
;      35 k2nl_commit  →登记完了:有条目且 RC 没关(k2nl = off)就进菜单
;                        (↑↓ 选、Enter 执行/展开、q 退出);菜单退出后清空
;
;  别的功能号会被忽略。程序直接 ret 就回到 shell,不用专门"返回"。
;
;  ── 寄存器约定(重要)────────────────────────────────────────────────────
;  返回值和参数都走寄存器,所以**返回值放哪几个寄存器,哪几个就是"调用后不保证"**:
;      eax / ebx / esi  → 可能是返回值(没有返回值时就是调用前那点残留)
;      ecx / edx / edi / ebp → 保证不变
;  这是 api_stub 里 pushad/popad 之外**特意写回去**的三个槽位:光 pushad/popad
;  的话返回值会被 popad 一起还原掉,程序永远收不到结果(这个坑很隐蔽)。
;
;  这七个是"全屏程序"最小的一套:能清屏、能定位、能画指定位置、能收方向键、
;  能读写文件、能拿参数。calculator 和 editor 就是这么写出来的(progs/)。
;
;  这样接口就"冻结"了:内核怎么改,程序的 int 0x30 永远有效。
;  程序本身用 nasm 编成平铺二进制,被 shell 的 run 命令读进 0x120000 后 call 进去,
;  所以程序里的 [ORG 0x120000] 要和 kernel/shell.asm 里的 PROG_ADDR 一致。
; ============================================================================

API_VECTOR  equ 0x30                    ; 用哪个中断号(0x20-0x2F 是硬件中断,所以挑 0x30)

; ---------------------------------------------------------------------------
;  程序参数块:`run EDIT NOTES.TXT` 里那截 "NOTES.TXT" 由 shell 写在这儿
;      +0  magic 'JARG'(4 字节;为 0 表示这次没有参数)
;      +4  参数字符串(0 结尾)
;  这块内存不在内核镜像里(镜像到 0x50000 就完了),直接借 0x11F000 这 4 KB ——
;  它在 FILE_BUF(0x110000,cat 用)之上、程序加载区 PROG_ADDR(0x120000)之下,
;  所以 cat 的大文件和程序本身都不会踩到它(cat 那边有大小上限)。
; ---------------------------------------------------------------------------
PROG_ARG_ADDR equ 0x11F000
PROG_ARG_STR  equ PROG_ARG_ADDR + 4
PROG_ARG_MAX  equ 2048                  ; 参数字符串最多这么长

; ---------------------------------------------------------------------------
;  api_stub:中断门进来的第一站。保存现场 → 分发 → 恢复 → iret
; ---------------------------------------------------------------------------
api_stub:
    pushad
    push ds
    push es
    push fs
    push gs
    ; ★ 注意:`mov ax, 0x10` 会把 EAX 的低 16 位冲掉,而 EAX 正是程序传进来的**功能号**!
    ;   一开始就是这么坏的:分发器看到的 eax 永远是 0x10(内核数据段选择子),
    ;   于是所有功能都匹配不上,程序打印不出任何东西。先把功能号挪到 EBP 暂存。
    mov ebp, eax
    mov ax, 0x10                        ; 内核数据段(平坦)
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov eax, ebp                        ; 恢复功能号
    ; ★ 功能号必须存在**本线程的栈上**,不能放全局:
    ;   本中断可能在里面睡眠(wait/getchar/sleep),此时别的线程又会进来把
    ;   全局冲掉;睡醒后再读全局就会拿错功能号/错寄存器恢复 —— 真踩过:
    ;   fork+wait 之后程序的 EBX/ESI 变成别的线程的垃圾(PRIO 第二个 wait
    ;   拿到垃圾 pid、TCC 跑 static ELF 后 shell 卡死都是这一类)。
    push eax                            ; [esp] = 本线程的功能号
    call api_dispatch
    ; 返回值写回 pushad 帧的 eax 槽。此刻 [esp]=功能号槽,往上依次是
    ; gs/fs/es/ds 四个段槽,再 +20 才是 pushad 帧基址,帧内 eax 在 +28。
    mov [esp + 20 + 28], eax
    pop edx                             ; 取回本线程的功能号(EDX 待会儿 popad 恢复)
    pop gs
    pop fs
    pop es
    pop ds
    ; ★ 只有"确实用 EBX/ESI 返回数据"的功能(11 屏幕尺寸、12 取参数)才改
    ;   pushad 帧里的槽;其余功能不写 —— popad 会自然恢复程序原值。
    cmp edx, 11
    je .wb_ebx
    cmp edx, 12
    jne .wb_done
.wb_ebx:
    mov [esp + 16], ebx                 ; pushad 帧的 ebx 槽
    mov [esp + 4], esi                  ; pushad 帧的 esi 槽
.wb_done:
    ; pushad 压栈顺序是 eax,ecx,edx,ebx,esp,ebp,esi,edi(edi 在栈顶),
    ; popad 读的是 [esp+0]=edi [esp+4]=esi ... [esp+16]=ebx ... [esp+28]=eax。
    popad
    iret

api_dispatch:
    cmp eax, 0
    je .print_str
    cmp eax, 1
    je .print_dec
    cmp eax, 2
    je .print_hex
    cmp eax, 3
    je .print_cp
    cmp eax, 4
    je .set_color
    cmp eax, 5
    je .getchar
    cmp eax, 6
    je .clear
    cmp eax, 7
    je .read_file
    cmp eax, 8
    je .write_file
    cmp eax, 9
    je .set_cursor
    cmp eax, 10
    je .getkey
    cmp eax, 11
    je .size
    cmp eax, 12
    je .get_arg
    cmp eax, 13
    je .puts_at
    cmp eax, 14
    je .beep
    cmp eax, 15
    je .exit
    cmp eax, 16
    je .meminfo
    cmp eax, 17
    je .read_pipe
    ; ---- 进程 / 信号(功能号 18-23) ----
    cmp eax, 18
    je api_h_fork
    cmp eax, 19
    je api_h_wait
    cmp eax, 20
    je api_h_exit_code
    cmp eax, 21
    je api_h_getpid
    cmp eax, 22
    je api_h_signal_send
    cmp eax, 23
    je api_h_signal_block
    ; ---- 调度(功能号 24-25):查/改当前线程优先级 ----
    cmp eax, 24
    je api_h_setprio
    cmp eax, 25
    je api_h_getprio
    cmp eax, 26
    je api_h_sleep
    ; ---- Phase B:作业控制(功能号 27-30)----
    cmp eax, 27
    je api_h_setpgid
    cmp eax, 28
    je api_h_getpgrp
    cmp eax, 29
    je api_h_tcsetpgrp
    cmp eax, 30
    je api_h_tcgetpgrp
    cmp eax, 31
    je api_h_anon_alloc
    ; ---- KR²NL 用户程序接口(M14b)----
    cmp eax, 32
    je .k2nl_begin
    cmp eax, 33
    je .k2nl_item_begin
    cmp eax, 34
    je .k2nl_add
    cmp eax, 35
    je .k2nl_commit
    ret
; ---- KR²NL(M14b):用户程序登记可交互输出 ----
.k2nl_begin:
    call k2nl_reset
    xor eax, eax
    ret
.k2nl_item_begin:
    call k2nl_item_begin
    xor eax, eax
    ret
.k2nl_add:
    mov eax, ebx                        ; 类型
    ; 用户程序的字符串指针(esi/edi)在程序内存里,内核直接按平坦地址读
    call k2nl_add
    xor eax, eax
    ret
.k2nl_commit:
    call k2nl_commit
    xor eax, eax
    ret

.print_str:
    call term_print
    ret
.print_dec:
    mov eax, ebx
    call term_print_dec
    ret
.print_hex:
    mov eax, ebx
    call term_print_hex
    ret
.print_cp:
    mov eax, ebx
    ; ---- 管道捕获:单字码位编成 UTF-8 存进管道,不画屏 ----
    cmp dword [pipe_capture_on], 0
    jne .print_cp_pipe
    call term_print_cp
    ret
.print_cp_pipe:
    call pipe_capture_cp
    ret
.set_color:
    mov al, bl
    call term_set_color
    ret
.getchar:
    ; Phase B:后台进程读 tty 直接给 EOF(简单策略;不阻塞、不抢前台输入)
    call jobctl_key_allowed
    test eax, eax
    jz .getchar_bg
    ; 记下"最近读键盘的 tick":前台作业里读键的算交互程序,^C 交给它自己
    call process_cur_tcb
    mov ecx, [pit_ticks]
    mov [eax + TCB_KBUSY], ecx
    mov dword [eax + TCB_KBWAIT], 1     ; 正阻塞等键盘:交互程序
    push eax
    call kbd_getchar                    ; 返回 al
    pop ecx
    mov dword [ecx + TCB_KBWAIT], 0
    ret
.getchar_bg:
    mov eax, 0x04                       ; Ctrl-D = EOF
    ret
.clear:
    call term_clear
    ret
; ---- 读文件:esi = 名字,edi = 缓冲区,ecx = 上限 ----
; ★ 参数不能放全局:本中断可能在 fs_lock 上睡眠,另一条线程的同类调用会把
;   全局参数冲掉(踩过:两条 shell 同时 cat/写文件时内容串、cwd 跑错目录)。
;   参数藏进**本线程 TCB**(TCB_API_*),睡醒后读到的还是自己的。
.read_file:
    call process_cur_tcb
    mov [eax + TCB_API_NAME], esi
    mov [eax + TCB_API_BUF], edi
    mov [eax + TCB_API_MAX], ecx
    mov esi, [eax + TCB_API_NAME]        ; 先问 /DEV:虚拟设备不走磁盘
    call dev_lookup
    test eax, eax
    jnz .read_dev
    call fs_lock                         ; A4:串行化 FAT/ATA 全局状态
    call process_cur_tcb
    mov ecx, [fat_dir]
    mov [eax + TCB_API_DIR], ecx         ; 记下内核当前目录:调完必须还回来
    mov esi, [eax + TCB_API_NAME]
    call fat_path                        ; 支持 DOCS/NOTE.TXT(相对当前目录)
    jc .read_fail
    mov esi, eax                         ; 剩下这截才是文件名
    call process_cur_tcb
    mov [eax + TCB_API_NAME], esi
    mov esi, [eax + TCB_API_NAME]
    call fat_stat
    cmp eax, -1
    je .read_fail
    push eax
    call process_cur_tcb
    pop ecx
    cmp ecx, [eax + TCB_API_MAX]
    ja .read_fail
    mov esi, [eax + TCB_API_NAME]
    mov edi, [eax + TCB_API_BUF]
    call fat_read_file
    cmp eax, -1
    je .read_fail
    push eax
    call process_cur_tcb
    mov ecx, [eax + TCB_API_DIR]
    mov [fat_dir], ecx
    call fs_unlock
    pop eax
    ret
.read_dev:
    mov edx, [eax + 4]
    test edx, edx
    jz .read_dev_fail
    push edx
    call process_cur_tcb
    mov edi, [eax + TCB_API_BUF]
    mov ecx, [eax + TCB_API_MAX]
    pop edx
    call edx
    ret
.read_dev_fail:
    mov eax, -1
    ret
.read_fail:
    call process_cur_tcb
    mov ecx, [eax + TCB_API_DIR]
    mov [fat_dir], ecx
    call fs_unlock
    mov eax, -1
    ret
.read_pipe:
    call pipe_read
    ret

; ---- 写文件:esi = 名字,edi = 数据,ecx = 字节数 ----
.write_file:
    call process_cur_tcb
    mov [eax + TCB_API_NAME], esi
    mov [eax + TCB_API_BUF], edi
    mov [eax + TCB_API_MAX], ecx
    mov esi, [eax + TCB_API_NAME]
    call dev_lookup
    test eax, eax
    jnz .write_dev
    call fs_lock
    call process_cur_tcb
    mov ecx, [fat_dir]
    mov [eax + TCB_API_DIR], ecx
    mov esi, [eax + TCB_API_NAME]
    call fat_path
    jc .write_fail
    mov esi, eax
    call process_cur_tcb
    mov [eax + TCB_API_NAME], esi
    mov edi, [eax + TCB_API_BUF]
    mov ecx, [eax + TCB_API_MAX]
    call fat_write_file
    cmp eax, -1
    je .write_fail
    push eax
    call process_cur_tcb
    mov ecx, [eax + TCB_API_DIR]
    mov [fat_dir], ecx
    call fs_unlock
    pop eax
    ret
.write_dev:
    mov edx, [eax + 8]
    test edx, edx
    jz .write_dev_fail
    push edx
    call process_cur_tcb
    mov esi, [eax + TCB_API_BUF]
    mov ecx, [eax + TCB_API_MAX]
    pop edx
    call edx
    ret
.write_dev_fail:
    mov eax, -1
    ret
.write_fail:
    call process_cur_tcb
    mov ecx, [eax + TCB_API_DIR]
    mov [fat_dir], ecx
    call fs_unlock
    mov eax, -1
    ret
.set_cursor:
    call term_set_cursor
    ret
.getkey:
    call jobctl_key_allowed
    test eax, eax
    jz .getkey_bg
    call process_cur_tcb
    mov ecx, [pit_ticks]
    mov [eax + TCB_KBUSY], ecx
    mov dword [eax + TCB_KBWAIT], 1     ; 正阻塞等键盘:交互程序
    push eax
    call kbd_getkey
    pop ecx
    mov dword [ecx + TCB_KBWAIT], 0
    ret
.getkey_bg:
    xor eax, eax                        ; 后台:没有按键事件
    ret
.size:
    call term_size
    ret
.get_arg:
    ; ★ ring 3 的坑:以前这里返回内核里的 PROG_ARG_STR(0x11F004),那是
    ;   supervisor only 的页 —— 程序一读就吃页错误(CHELLO.BIN 就这么崩的)。
    ;   现在返回的是装载器拷进**程序自己空间**的那一页(堆顶-0x2000 的参数页),
    ;   布局一样:前面 4 字节魔数,后面跟着以 0 结尾的字符串(没参数就是空串)。
    mov edx, [space_cur]                ; 参数页地址在**这条线程**的 TCB 里
    mov esi, [edx + TCB_SP_ARGSVA]
    add esi, 4
    ret
.puts_at:
    call term_puts_at
    ret
; ---- 蜂鸣器:ebx = 频率 Hz,ecx = 持续毫秒 ----
;  参数本来就是按 beep 要的顺序放的,直接转给驱动;ecx 是"输入"不是返回值,
;  而且 speaker_beep 会把它原样还回来,所以不影响上面那条寄存器约定。
.beep:
    call speaker_beep
    ret
; ---- 16:取堆末尾(堆起点固定 0x180000,大小随机器内存/字库位置变)----
.meminfo:
    mov edx, [space_cur]
    mov eax, [edx + TCB_SP_ARGSVA]
    ret

; ---- 退出(ring 3 的弹床页用它,不返回)----
.exit:
    jmp api_exit

api_install:
    mov eax, API_VECTOR
    mov ebx, api_stub
    call idt_install_user               ; DPL=3:ring 3 的程序也只能从这一条门进来
    ret

; ---- 18 fork():复制当前进程的地址空间(写时复制),子进程也回到 ring 3 ----
;  ebx = api_stub 的栈帧基址(那里存着程序的 pushad 现场和 iret 帧)
api_h_fork:
    lea ebx, [esp + 24]                 ; 24 = 返回地址 4 + 功能号槽 4 + 4 个段寄存器 16
    call process_fork
    ret

; ---- 19 wait(pid):等一个子进程变成僵尸,收回它的槽,返回退出码 ----
api_h_wait:
    mov eax, ebx                        ; 参数: pid,-1 表示任意子进程
    call process_wait
    ret

; ---- 20 exit(code):子进程退出,变成僵尸等父进程回收 ----
api_h_exit_code:
    mov eax, ebx                        ; 参数: 退出码
    call process_exit                   ; 不返回
    ret

; ---- 21 getpid() ----
api_h_getpid:
    call process_getpid
    ret

; ---- 22 signal_send(pid, sig):ebx=pid ecx=sig ----
api_h_signal_send:
    mov eax, ebx
    mov ebx, ecx
    call process_signal_send
    ret

; ---- 23 signal_block(mask):ebx=要屏蔽的信号位图(按动作号) ----
api_h_signal_block:
    mov eax, ebx
    call process_signal_block
    ret

; ---------------------------------------------------------------------------
;  api_h_setprio / api_h_getprio(功能号 24/25)
;    setprio(prio):ebx = 0..15(0 最高)→ eax = 0 成功 / -1 失败
;    getprio():→ eax = 当前线程优先级(0 最高,15 最低)
; ---------------------------------------------------------------------------
api_h_setprio:
    mov ecx, ebx
    mov eax, [sched_cur]
    call sched_setprio
    ret

api_h_getprio:
    mov eax, [sched_cur]
    call sched_getprio
    ret

; ---------------------------------------------------------------------------
;  api_h_sleep(功能号 26):ebx = 毫秒 → 当前线程睡这么久(0 = 正常睡醒)
;  走 sched_sleep_timeout:通道 = 当前 TCB 自己的地址(每次睡眠天然唯一),
;  100 Hz 定时器扫到时间就把线程叫醒。这是 ring 3 程序"睡眠超时"的入口。
; ---------------------------------------------------------------------------
api_h_sleep:
    mov eax, ebx                        ; 毫秒
    xor edx, edx
    mov ecx, 10                         ; 100 Hz → 10 ms/tick(api.asm 先于 pit.asm
                                        ; include,TICK_HZ 这里还不能用)
    div ecx                             ; eax = ticks
    test eax, eax
    jnz .ticks_ok
    mov eax, 1                          ; 至少睡 1 tick(10 ms)
.ticks_ok:
    mov ecx, eax                        ; ecx = ticks
    call process_cur_tcb                ; eax = 当前 TCB 指针(唯一通道)
    call sched_sleep_timeout            ; eax=chan, ecx=ticks → 1=超时
    xor eax, eax                        ; 对程序只报"睡够了"
    ret

; ---------------------------------------------------------------------------
;  Phase B:作业控制系统调用(功能号 27-30)
;    int 0x30 参数:27 setpgid(pid=ebx, pgrp=ecx), 28 getpgrp(),
;                  29 tcsetpgrp(pgrp=ebx), 30 tcgetpgrp()
;    返回值写回程序 eax(由 api_stub 统一回填)。
; ---------------------------------------------------------------------------
api_h_setpgid:
    push ebx
    push ecx
    mov eax, ebx
    mov ebx, ecx
    call process_setpgid
    pop ecx
    pop ebx
    ret

api_h_getpgrp:
    call process_getpgrp
    ret

api_h_tcsetpgrp:
    push ebx
    mov eax, ebx
    call tty_setpgrp
    pop ebx
    ret

api_h_tcgetpgrp:
    call tty_getpgrp
    ret

; ---------------------------------------------------------------------------
;  api_h_anon_alloc(功能号 31):向内核要一块大匿名内存(Phase C)
;    程序侧:j_anon_alloc(字节数) → 返回指向这块内存的指针(0 = 失败);
;    内核拿到基址后什么都不做,程序第一次碰那页时缺页现补,物理页紧张时
;    swap_alloc_frame 会先把冷页换出到 swap 区。
; ---------------------------------------------------------------------------
api_h_anon_alloc:
    mov eax, ebx                        ; 字节数
    call swap_anon_alloc
    ret


; ---------------------------------------------------------------------------
;  api_exit(功能号 15):程序说"我跑完了"
;  ring 3 的程序没法用 `ret` 回内核(栈上那个返回地址是内核的,跳不过去),
;  所以弹床页里那条 int 0x30 走这儿。把内核现场恢复成"程序还没跑"的样子
;  (esp / 段寄存器 / CR3),直接跳回 cmd_run —— 和"程序犯错被杀"同一条路。
;  不返回。
; ---------------------------------------------------------------------------
api_exit:
    mov edx, [space_cur]
    ; 有父进程 = fork 出来的子进程(或 shell 用 fork <prog> 跑起来的程序):
    ; 走进程退出,把自己标成僵尸,等父进程 wait 来收;它没有"回 shell"这回事。
    cmp dword [edx + TCB_PARENT], 0
    je .shell_prog
    mov eax, ebx                        ; 程序给的退出码
    call process_exit                   ; 不返回
.shell_prog:
    mov esp, [edx + TCB_SP_RUNESP]      ; cmd_run 进程序前存下的内核栈(每线程一份)
    mov ax, GDT_KDATA
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov eax, PD_ADDR
    mov cr3, eax                        ; 换回内核页目录(程序空间留给 cmd_run 收摊)
    jmp run_resume_kernel

; 给程序用的说明文件(裸敲 run 就能看到;progs/README.TXT 里也抄了一份)
api_usage:
    db 'KKernel program API (int 0x30)  -- eax = function', 10
    db '  0 print string   esi=utf-8    1 print decimal  ebx', 10
    db '  2 print hex      ebx          3 print codepoint ebx', 10
    db '  4 set color      bl           5 wait key       -> al', 10
    db '  6 clear screen                7 read file   esi name, edi buf, ecx max -> eax size/-1', 10
    db '  8 write file     esi name, edi data, ecx len -> eax 0/-1', 10
    db '  9 set cursor     ebx row, ecx col', 10
    db ' 10 wait key event -> eax: ascii, or 0x100+n', 10
    db '    n: 1 up 2 down 3 left 4 right 5 home 6 end 7 del 8 pgup 9 pgdn', 10
    db ' 11 screen size    -> eax cols, ebx rows', 10
    db ' 12 program arg    -> esi (run MYPROG hello 里的 hello)', 10
    db ' 13 puts at        esi str, ebx row, ecx col, edx max cells', 10
    db ' 14 beep           ebx freq hz, ecx ms (freq<=0: silent wait)', 10
    db ' 15 exit           (programs in ring 3: just `ret` does this for you)', 10
    db 10, 'Build:  nasm -f bin prog.asm -o PROG.BIN   ([BITS 32] [ORG 0x120000])', 10
    db 'Install: tools/mkfat.py build/kkernel-hd.img 6144 8 PROG.BIN=PROG.BIN', 10
    db 'Run:    run PROG          (more in progs/, docs/programs.md)', 10, 0

; ---- 程序接口用的数据 ----
api_empty   db 0                        ; "没有参数"时给程序的空字符串

; --- api_stub 的寄存器保存(Phase C:防止 EBX/ESI 被中间实现污掉)---
; (api_stub 不再用跨线程全局保存功能号,见其注释)
