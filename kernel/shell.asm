; ============================================================================
;  KKernel — 那个很土的 shell
;
;  能干的:
;      help            列出命令
;      echo <文字>     把文字打回来
;      clear           清屏
;      info            系统信息(CR0/CR3/IDT/段寄存器/读盘方式...)
;      debug <什么>    诊断/自检:page / pmem / pmap / pumap / ptest / fault
;                      (演示类命令都收在这条下面;中文演示在磁盘程序 UTF8.BIN)
;      reboot          重启(通过 8042 键盘控制器)
;      ls              列 FAT16 根目录
;      cat <文件>      把一个文本文件(UTF-8)打出来,中文能直接看
;      write <文件> <内容>  写文件(创建或覆盖,真的落到磁盘上)
;      run <文件>      把程序从磁盘读进内存跑(.BIN,平铺二进制)
;
;  注意:键盘直接给字节,没有输入法 —— 命令行本身只能打 ASCII。
;  想看中文就用 cat(文件里存的是 UTF-8),或者让程序自己打(run UTF8)。
;
;  结构:读一行(shell_readline)→ 切成"命令 + 参数"(shell_execute)→ 查表跳转。
;  多 shell:4 条 shell 各是一条内核线程(见 shell_main / shell_switch_to),
;  Ctrl+←/→ 在键盘中断里换手,活动的那条才读键盘;换过去会重画半行。
;  行编辑只有退格和回车 —— 光标键要先处理 0xE0 前缀,留给你自己加。
; ============================================================================

SHELL_LINE_MAX equ 100       ; 单行最多 100 字节(TCC 链接命令行 81 字节也放得下)

SH_MAX         equ 4                    ; 一共几条 shell(每条 = 一条内核线程,0 号就是主线程)
SH_BUF_SZ      equ SHELL_LINE_MAX + 4   ; 每条 shell 备份一整个输入缓冲(多留几字节放结尾 0)
SH_DIR_SZ      equ 64                   ; 和 cwd_str 一样大

; ---------------------------------------------------------------------------
;  shell_main:打招呼 → 循环(等轮到我 → 提示符 → 读一行 → 执行)
;
;  多 shell:每条 shell 就是一条内核线程,入口都是这里。键盘归谁由 [sh_active]
;  说了算(Ctrl+←/→ 或 shell <n> 改它)。没轮到的线程在下面 hlt 睡着;被切过去
;  的时候状态由中断装好,醒来的这条只负责把标题 / 提示符 / 没敲完的半行重画一遍。
; ---------------------------------------------------------------------------
shell_main:
    cmp dword [sched_cur], 0            ; 欢迎词只让 1 号 shell 打
    jne .loop
    mov al, 10
    call term_putc
    mov al, COL_HEADER
    call term_set_color
    mov esi, msg_shell_hello
    call term_print

.loop:
    ; ---- 等轮到我:不是活动 shell 就睡着,让中断把 CPU 收走 ----
    mov eax, [sched_cur]
    cmp eax, [sh_active]
    je .mine
    hlt
    jmp .loop

.mine:
    ; ---- 刚被切过来:印标题 + 提示符,再把没敲完的那半行恢复出来 ----
    cmp dword [sh_switch_flag], 0
    je .fresh
    mov dword [sh_switch_flag], 0
    mov al, 10
    call term_putc                        ; 先换行:标题别接在上一条 shell 的半行后面
    mov al, COL_HEADER
    call term_set_color
    mov esi, msg_sh_switch
    call term_print
    mov eax, [sh_active]
    inc eax
    call term_print_dec
    mov esi, msg_sh_switch2
    call term_print
    call shell_print_prompt
    mov esi, shell_buf                  ; 恢复出来的半行(备份时补过结尾 0)
    call term_print
    call shell_readline_resume
    jmp .after_line
.fresh:
    call shell_print_prompt
    call shell_readline
.after_line:
    ; ---- 读到的这行还是我的吗?中途被换走就丢掉,回上面接着等 ----
    mov eax, [sched_cur]
    cmp eax, [sh_active]
    jne .loop
    call shell_execute
    ; KR²NL:命令输出登记了可交互项就进菜单(菜单里执行 action 会再用 shell_buf)
    call k2nl_maybe_menu
    ; 这行已经执行完了,清掉:换回来时不该把上一条命令重新印出来
    ; (不清的话提示符后面挂着一截旧命令,接着打字就串成怪命令 —— 踩过)
    mov dword [shell_len], 0
    mov byte [shell_buf], 0
    jmp .loop

; ---------------------------------------------------------------------------
;  shell_print_prompt:活动 shell 的提示符
;
;  样式放在 [sh_style] 里(0 = 朴素,1 = 萌,2 = DOS,3 = C64,4 = 颜文字):
;     0:  >            2:  C:\>
;     1:  かいかーねる>  3:  READY.   (C64 BASIC 那味儿)
;     4:  (・ω・)>      颜文字:命令报错时脸会变 (；ω；),下一次输入再恢复
;  用 `style` 命令现场切换,或者在 RC.CONF 里写 style = moe 让它开机就生效
;  (见 shell_apply_rc_style)。多 shell 的编号在朴素/萌/颜文字样式里照旧带出来。
; ---------------------------------------------------------------------------
shell_print_prompt:
    pushad
    call shell_job_scan                    ; 提示符前收尸:打印 [n] done / stopped
    cmp dword [sh_style], 4
    je .kao
    cmp dword [sh_style], 3
    je .c64
    cmp dword [sh_style], 2
    je .dos
    cmp dword [sh_style], 1
    je .moe

    ; ---- 0:朴素 ----
    mov al, COL_HEADER
    call term_set_color
    cmp byte [cwd_str], 0
    je .p_arrow
    mov esi, cwd_str
    call term_print
.p_arrow:
    mov eax, [sh_active]
    test eax, eax
    jz .p_mark
    inc eax
    call term_print_dec
.p_mark:
    mov esi, msg_prompt
    call term_print
    jmp .done

.moe:
    mov al, 0x0D                       ; 亮粉
    call term_set_color
    mov esi, msg_prompt_moe
    call term_print
    cmp byte [cwd_str], 0
    je .m_num
    mov esi, cwd_str
    call term_print
.m_num:
    mov eax, [sh_active]
    test eax, eax
    jz .m_mark
    inc eax
    call term_print_dec
.m_mark:
    mov esi, msg_prompt
    call term_print
    jmp .done

.kao:
    mov eax, [sh_kao_err]
    mov dword [sh_kao_err], 0          ; 每次画提示符都恢复好心情
    test eax, eax
    jnz .k_sad
    mov al, 0x0E                       ; 亮黄
    call term_set_color
    mov esi, msg_prompt_kao
    call term_print
    jmp .k_tail
.k_sad:
    mov al, 0x0C                       ; 亮红
    call term_set_color
    mov esi, msg_prompt_kao_sad
    call term_print
.k_tail:
    cmp byte [cwd_str], 0
    je .k_num
    mov esi, cwd_str
    call term_print
.k_num:
    mov eax, [sh_active]
    test eax, eax
    jz .k_mark
    inc eax
    call term_print_dec
.k_mark:
    mov esi, msg_prompt
    call term_print
    jmp .done

.dos:
    mov al, COL_HEADER
    call term_set_color
    mov esi, msg_prompt_dos
    call term_print
    cmp byte [cwd_str], 0
    je .d_mark
    mov esi, cwd_str
    call term_print
.d_mark:
    mov esi, msg_prompt_dos_end
    call term_print
    jmp .done

.c64:
    mov al, COL_OK
    call term_set_color
    mov esi, msg_prompt_c64
    call term_print

.done:
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  shell_apply_rc_style:开机时按 RC.CONF 的 style 设一次(没写就保持朴素)
; ---------------------------------------------------------------------------
shell_apply_rc_style:
    pushad
    mov esi, key_style
    call rc_get
    test eax, eax
    jz .out
    mov esi, eax
    ; 值可能带引号/空格,直接按前缀比:mo->1 / do->2 / c6->3 / pl->0
    mov al, [esi]
    cmp al, 'm'
    je .moe
    cmp al, 'M'
    je .moe
    cmp al, 'd'
    je .dos
    cmp al, 'D'
    je .dos
    cmp al, 'c'
    je .c64
    cmp al, 'C'
    je .c64
    cmp al, 'k'
    je .kao
    cmp al, 'K'
    je .kao
    jmp .out
.moe:
    mov dword [sh_style], 1
    jmp .out
.dos:
    mov dword [sh_style], 2
    jmp .out
.c64:
    mov dword [sh_style], 3
    jmp .out
.kao:
    mov dword [sh_style], 4
.out:
    popad
    ret

; ---------------------------------------------------------------------------
;  shell_msg_nofile:"文件找不到"。朴素样式一行;萌样式换成一句吐槽
; ---------------------------------------------------------------------------
shell_msg_nofile:
    pushad
    mov dword [sh_kao_err], 1          ; 颜文字提示符:记一笔"刚出过错"
    mov al, COL_ERR
    call term_set_color
    cmp dword [sh_style], 1
    jne .plain
    mov esi, msg_no_file_moe
    call term_print
    jmp .out
.plain:
    mov esi, msg_no_file
    call term_print
.out:
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  shell_switch_to:把键盘交给 eax 号 shell(0..SH_MAX-1)
;
;  这是**在键盘中断里**跑的,所以绝对不能打印、不能阻塞:
;    1. 把当前活动 shell 的 输入缓冲 / 长度 / 当前目录 备份进它自己的格子
;    2. 改 [sh_active],并把新活动 shell 的那份装回全局
;       (立刻装:连按两下 Ctrl+→ 也不会把状态串到别人身上)
;    3. 立 [sh_switch_flag]:它醒来时知道要重画
;    4. 往键盘缓冲塞一个 0x00 —— 还在 kbd_getchar 里睡着的那条会被叫醒,
;       醒来先看"我还是活动的吗",不是就回主循环接着睡(0x00 是控制字符,行编辑会丢)
; ---------------------------------------------------------------------------
shell_switch_to:
    cmp eax, [sh_active]
    je .done                            ; 本来就归它
    pushad
    mov [sh_target], eax

    ; ---- 1) 备份当前活动 shell ----
    mov ebx, [sh_active]
    mov edi, ebx
    imul edi, SH_BUF_SZ
    add edi, sh_nbuf
    mov esi, shell_buf
    mov ecx, SHELL_LINE_MAX
    rep movsb
    mov byte [edi], 0                   ; 槽比行大 4 字节,顺手补上结尾
    mov eax, [shell_len]
    mov [sh_nlen + ebx * 4], eax
    mov edi, ebx
    imul edi, SH_DIR_SZ
    add edi, sh_ndir
    mov esi, cwd_str
    mov ecx, SH_DIR_SZ
    rep movsb

    ; ---- 2) 换主人,把它的状态装回全局 ----
    mov eax, [sh_target]
    mov [sh_active], eax
    mov ebx, eax
    mov esi, ebx
    imul esi, SH_BUF_SZ
    add esi, sh_nbuf
    mov edi, shell_buf
    mov ecx, SHELL_LINE_MAX
    rep movsb
    mov eax, [sh_nlen + ebx * 4]
    mov [shell_len], eax
    mov esi, ebx
    imul esi, SH_DIR_SZ
    add esi, sh_ndir
    mov edi, cwd_str
    mov ecx, SH_DIR_SZ
    rep movsb
    mov dword [sh_switch_flag], 1
    mov eax, EV_SHELL                   ; 事件账本:换 shell 了(rc log 里能看到)
    mov ebx, [sh_target]
    call evt_log

    ; ---- 3) 叫醒可能正睡在 kbd_getchar 里的那条 ----
    xor al, al
    call kbd_push
    popad
.done:
    ret

; ---------------------------------------------------------------------------
;  shell_switch_step:al = ±1 → 从当前这条往前/往后挪一条(热键用)
; ---------------------------------------------------------------------------
shell_switch_step:
    movsx eax, al
    add eax, [sh_active]
    and eax, SH_MAX - 1                 ; SH_MAX 是 2 的幂,直接绕圈
    jmp shell_switch_to

; ---------------------------------------------------------------------------
;  shell_spawn_extra:开机时再起 SH_MAX-1 条 shell 线程(0 号就是主线程)
; ---------------------------------------------------------------------------
shell_spawn_extra:
    pushad
    mov ebp, 1
.next:
    cmp ebp, SH_MAX
    jae .done
    mov eax, shell_main
    mov ebx, sh_names
    mov ebx, [ebx + ebp * 4]
    call sched_spawn
    jc .done                            ; 页池空了就只能少起几条
    ; ★ 记下它的出生地(0 号主 shell)。sched_spawn 会冲掉寄存器,所以先从 ebp 取。
    ;   ⚠️ `sched_cur` 是内存变量,不是函数 —— `call sched_cur` 会跳进数据区
    ;   (EIP 落在 sched_cur 自己的存储上,CR2=0x38000004 页错误 panic)(踩过)。
    mov ecx, [sched_cur]
    imul eax, TCB_SIZE
    add eax, tcb_table
    mov [eax + TCB_OWNER], ecx
    ; 登录身份跟着继承(最小多用户;登录在 shell_spawn_extra 之前)
    mov ecx, [login_uid]
    mov [eax + TCB_UID], ecx
    mov ecx, [login_gid]
    mov [eax + TCB_GID], ecx
    ; B:每条 shell 线程都属于 shell 自己的进程组/会话
    mov dword [eax + TCB_PGRP], SHELL_PGRP
    mov dword [eax + TCB_SID], SHELL_SID
    inc ebp
    jmp .next
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_shell:不带参数 → 列一下;带编号 → 直接跳过去
; ---------------------------------------------------------------------------
cmd_shell:
    pushad
    call strip_name
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .list
    call parse_dec
    jc .usage
    cmp eax, 1
    jb .usage
    cmp eax, SH_MAX
    ja .usage
    dec eax
    cmp eax, [sh_active]
    je .same
    ; 这条命令本身已经用掉了,先清掉,免得备份进我的格子再被印出来
    mov dword [shell_len], 0
    mov byte [shell_buf], 0
    call shell_switch_to                ; 交出去:这条马上会回主循环睡着
    popad
    ret
.same:
    mov al, COL_HEADER
    call term_set_color
    mov esi, msg_shell_same
    call term_print
    popad
    ret
.list:
    mov al, COL_HEADER
    call term_set_color
    mov esi, msg_shell_list
    call term_print
    mov eax, SH_MAX
    call term_print_dec
    mov esi, msg_shell_list2
    call term_print
    mov eax, [sh_active]
    inc eax
    call term_print_dec
    mov esi, msg_shell_list3
    call term_print
    xor ebp, ebp
.row:
    cmp ebp, SH_MAX
    jae .rows_done
    mov al, COL_NORMAL
    call term_set_color
    mov esi, msg_shell_row
    call term_print
    mov eax, ebp
    inc eax
    call term_print_dec
    mov esi, msg_shell_row2
    call term_print
    mov eax, ebp
    call sched_name
    call term_print
    mov al, COL_HEADER
    call term_set_color
    cmp ebp, [sh_active]
    jne .row_next
    mov esi, msg_shell_active
    call term_print
.row_next:
    mov al, 10
    call term_putc
    inc ebp
    jmp .row
.rows_done:
    mov al, COL_NORMAL
    call term_set_color
    mov esi, msg_shell_hint
    call term_print
    popad
    ret
.usage:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_shell_usage
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  shell_readline:读一行到 shell_buf(带退格),回车结束
; ---------------------------------------------------------------------------
shell_readline:
    mov dword [shell_len], 0
; ---------------------------------------------------------------------------
;  shell_readline_resume:接着编辑已经躺在 shell_buf 里的那半行(换回来时用)
; ---------------------------------------------------------------------------
shell_readline_resume:
    mov al, COL_NORMAL
    call term_set_color
.next:
    ; ---- 中途被换走了?这一行就不归我了:立刻退出,别碰全局状态 ----
    ;      (全局的 shell_buf/shell_len 此刻已经是新活动 shell 的了)
    mov eax, [sched_cur]
    cmp eax, [sh_active]
    jne .yield
    call shell_wait_key                   ; 只为活动 shell 等键(见上面的说明)
    ; ---- 输入法:Shift 单独按一下 = 中英切换 ----
    ;      ★ 先于"挑候选"判断:否则选字过程中按 Shift 会被吃掉,
    ;      人卡在候选模式里出不来(测试里表现为整段后续用例连环失败)。
    cmp al, KBD_IME_TOGGLE
    je .ime_toggle
    ; ---- 输入法:正在挑候选 → 所有键都先交给它 ----
    cmp dword [ime_state], 1
    je .ime_picking
    ; ---- 中文状态:a-z 敲的是拼音,不进命令行 ----
    cmp dword [ime_on], 0
    je .plain_key
    cmp dword [ime_ok], 0
    je .plain_key
    cmp al, 'a'
    jb .ime_maybe_open
    cmp al, 'z'
    jbe .ime_letter
.ime_maybe_open:
    cmp dword [ime_len], 0
    je .plain_key
    cmp al, 32                            ; 空格 = 出候选
    je .ime_open
    cmp al, 13                            ; 回车 = 出候选再选
    je .ime_open
.plain_key:
    cmp al, 13                            ; Enter
    je .done
    cmp al, 8                             ; Backspace
    je .backspace
    cmp al, 3                             ; Ctrl-C:中断当前输入行(tty 的 ISIG)
    je .ctrlc
    cmp al, 32                            ; 其它控制字符先不管
    jb .next
    cmp al, 0x80                          ; ≥0x80 = 多字节 UTF-8 的首字节
    jae .multibyte
    cmp dword [shell_len], SHELL_LINE_MAX - 1
    jae .next                             ; 满了就丢(不给它撑爆的机会)
    mov ebx, [shell_len]
    mov [shell_buf + ebx], al
    inc dword [shell_len]
    call term_putc                        ; 回显
    jmp .next
.multibyte:
    call shell_read_mb                    ; 中文/日文/韩文/emoji:整串一起收、一起画
    jmp .next

; ---------------------------------------------------------------------------
;  输入法(拼音单字)—— 真正的实现在 kernel/ime.asm,这里只管"分键":
;      Shift 单独按  切中英
;      a-z           敲拼音(回车/空格 出候选)
;      数字 1-9      选当前页对应的候选
;      空格 / 回车   选当前页第 1 个
;      , / .         上一页 / 下一页(候选多于一页时;方向键是 ESC 前缀,不可靠)
;      Esc           取消(退格也取消)
; ---------------------------------------------------------------------------
.ime_letter:
    mov ebx, [ime_len]
    cmp ebx, IME_BUF_MAX - 1
    jae .next
    mov [ime_buf + ebx], al
    inc dword [ime_len]
    mov ebx, [ime_len]
    mov byte [ime_buf + ebx], 0
    call term_putc
    jmp .next

.ime_open:
    mov esi, ime_buf
    call ime_begin
    test eax, eax
    jz .ime_none
    mov dword [ime_state], 1
    call ime_show
    jmp .next

.ime_none:
    call ime_abort                      ; 擦掉行尾拼音,免得屏幕残留
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_ime_none
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    jmp .next

.ime_toggle:
    call ime_abort                      ; 收悬浮条 + 擦掉没上屏的拼音回显
    mov eax, [ime_on]
    xor eax, 1
    mov [ime_on], eax
    mov dword [ime_state], 0
    jmp .next

.ime_picking:
    movzx eax, al
    cmp eax, '1'
    jb .ime_pick_special
    cmp eax, '9'
    ja .ime_pick_special
    sub eax, '0'
    dec eax
    add eax, [ime_win]
    cmp eax, [ime_count]                  ; 最后一页不满 9 个:超出的数字键当没按
    jae .next
    call ime_pick
    jmp .ime_pick_done
.ime_pick_special:
    cmp al, 32                            ; 空格 = 选本页第 1 个
    je .ime_pick_sel
    cmp al, 13                            ; 回车 = 选本页第 1 个
    je .ime_pick_sel
    cmp al, ','                           ; , = 上一页
    je .ime_pick_prev
    cmp al, '.'                           ; . = 下一页
    je .ime_pick_next
    cmp al, 8                             ; 退格 = 取消
    je .ime_cancel
    cmp al, 0x1B                          ; Esc = 取消
    je .ime_pick_esc
    jmp .next
.ime_pick_sel:
    mov eax, [ime_win]                    ; 本页第 1 个
    call ime_pick
    jmp .ime_pick_done
.ime_pick_prev:
    call ime_page_prev
    jmp .next
.ime_pick_next:
    call ime_page_next
    jmp .next
.ime_pick_esc:
    ; 旧版在这里等 ESC 后跟的 0x83/0x84(左右键)。方向键前缀在 shell 里不可靠,
    ; 翻页改用 ,/. 了,这边就当纯 Esc:把可能残留的第二字节吃掉再取消。
    call kbd_avail
    test eax, eax
    jz .ime_cancel
    push eax
    call shell_wait_key
    pop eax
.ime_cancel:
    call ime_cancel                     ; 收条 + 擦拼音回显(悬浮条不在时内部退化成换行)
    jmp .ime_pick_done
.ime_pick_done:
    mov dword [ime_state], 0
    call ime_reset
    jmp .next

.ctrlc:
    ; Ctrl-C:清掉当前输入行,回显 ^C 后换行(和真终端一个手感)
    mov dword [shell_len], 0
    mov byte [shell_buf], 0
    mov al, '^'
    call term_putc
    mov al, 'C'
    call term_putc
    jmp .done

.backspace:
    cmp dword [shell_len], 0
    je .next
    ; 从尾巴往前跳过"续字节"(0x80~0xBF):一个汉字三个字节必须一起删,
    ; 只删一个字节的话缓冲区里会剩半个序列,下次重画就成方块了(踩过)
    mov ecx, [shell_len]
    dec ecx
.skip_cont:
    cmp ecx, 0
    jbe .cut
    mov al, [shell_buf + ecx]
    and al, 0xC0
    cmp al, 0x80
    jne .cut
    dec ecx
    jmp .skip_cont
.cut:
    mov ebx, ecx                          ; ebx = 这个字符的第一个字节
    mov eax, [shell_len]
    sub eax, ebx                          ; eax = 它占了几个字节
    mov [shell_len], ebx
    mov byte [shell_buf + ebx], 0
    ; 屏幕上按宽度擦:ASCII 1 格,多字节按 2 格(字库里的都是宽字形)
    cmp eax, 1
    jne .erase_wide
    mov al, 8
    call term_putc
    mov al, ' '
    call term_putc
    mov al, 8
    call term_putc
    jmp .next
.erase_wide:
    mov al, 8
    call term_putc
    mov al, 8
    call term_putc
    mov al, ' '
    call term_putc
    mov al, ' '
    call term_putc
    mov al, 8
    call term_putc
    mov al, 8
    call term_putc
    jmp .next

.yield:
    ret                                 ; 换 shell 了:缓冲区现在是别人的,直接走

.done:
    mov ebx, [shell_len]
    mov byte [shell_buf + ebx], 0         ; 补个结尾,方便当字符串用
    mov al, 10
    call term_putc
    ret

; ---------------------------------------------------------------------------
;  shell_read_mb:al = UTF-8 首字节 → 把这个字符整个收进 shell_buf 并回显
;
;  为什么不能像 ASCII 那样一个字节一个字节画:一个汉字是 3 个字节,
;  分开画的话每个字节都单独解码,全都不合法 → 屏幕上三个"缺字形方块"
;  (Alt 码位输入打中文时一眼就能看见)。所以这里按首字节算出长度,把整串
;  一起交给 term_print(它认 UTF-8,会画出真正的字形、也会按宽度推进光标)。
; ---------------------------------------------------------------------------
shell_read_mb:
    push eax
    push ebx
    push ecx
    push edx
    mov [mb_first], al                    ; 首字节(别留在 bl 里:下面要用 ebx)
    movzx eax, al
    mov ebx, 1                            ; 先当单字节(不认识的字节就原样画)
    cmp al, 0xC0
    jb .have_len
    mov ebx, 2
    cmp al, 0xE0
    jb .have_len
    mov ebx, 3
    cmp al, 0xF0
    jb .have_len
    mov ebx, 4
.have_len:
    ; ⚠ 长度必须放内存里:kbd_getchar 会冲掉 ecx(踩过,结果画出来是两个方块)
    mov [mb_len], ebx
    mov eax, [shell_len]
    add eax, ebx
    cmp eax, SHELL_LINE_MAX - 1
    jae .done                            ; 放不下就整个丢掉
    mov eax, [shell_len]
    mov dl, [mb_first]
    mov [shell_buf + eax], dl
    inc dword [shell_len]
    mov dword [mb_got], 1                 ; 已经收进来几个字节
.more:
    mov eax, [mb_got]
    cmp eax, [mb_len]
    jae .echo
    call shell_wait_key                   ; 续字节(Alt 码位输入是一次性推进来的)
    mov ecx, [sched_cur]                  ; 收到一半被换走了:这个字符就不要了
    cmp ecx, [sh_active]
    jne .done
    mov ebx, [shell_len]
    mov [shell_buf + ebx], al
    inc dword [shell_len]
    inc dword [mb_got]
    jmp .more

.echo:
    mov ebx, [shell_len]
    sub ebx, [mb_len]                     ; 这个字符在缓冲里的起点
    mov eax, [mb_len]
    mov byte [shell_buf + ebx + eax], 0   ; 临时收尾(在 len 之外,不影响数据)
    lea esi, [shell_buf + ebx]
    call term_print
.done:
    pop edx
    pop ecx
    pop ebx
    pop eax
    ret

; ---------------------------------------------------------------------------
;  shell_wait_key:等一个字符 —— 但只为"当前活动的那条 shell"等
;   · 不是活动 shell   → 立刻返回(al = 0,调用方查了活动状态就会走人)
;   · 是活动的,但没键 → hlt 睡着(定时器一响就醒,绝不会卡死在一个键上)
;   · 有键             → 才真的调 kbd_getchar 取走
;  为什么要自己包一层:如果让非活动 shell 睡在 kbd_getchar 内部的 hlt 上,
;  它会跟活动 shell 抢"叫醒用的那个字节",抢到就继续在里面等键 —— 结果
;  换回来时不重画提示符,还会把本该给别人的按键吃掉(踩过)。
; ---------------------------------------------------------------------------
shell_wait_key:
    mov eax, [sched_cur]
    cmp eax, [sh_active]
    jne .gone
    call kbd_avail
    test eax, eax
    jz .sleep
    call kbd_getchar                      ; 确实有货,取了就走,不会卡在里面
    push eax
    mov eax, [sched_cur]                  ; 取键那一瞬间被换走?这个键就不要了,
    cmp eax, [sh_active]                  ; 免得写进别人的行缓冲(窗口极窄但真会发生)
    pop eax
    jne .drop
    ret
.sleep:
    call usb_hotplug_task                 ; 线程上下文: USB 热插拔/枚举
    call fb_flush                         ; ★ 等键之前把行缓冲刷上屏
    hlt                                   ; 键盘/定时器中断都会把这里叫醒
    jmp shell_wait_key
.gone:
.drop:
    xor al, al
    ret

; ---------------------------------------------------------------------------
;  shell_execute:把 shell_buf 切成命令 + 参数
; ---------------------------------------------------------------------------
shell_execute:
    ; ---- 先扫一眼有没有管道符 '|';有就走管道执行器 ----
    push esi
    mov esi, shell_buf
.pipe_scan:
    mov al, [esi]
    test al, al
    jz .pipe_none
    cmp al, '|'
    je .pipe_yes
    inc esi
    jmp .pipe_scan
.pipe_yes:
    pop esi
    call shell_pipe_execute
    ret
.pipe_none:
    pop esi
shell_execute_plain:
    ; ---- 跳过开头的空格 ----
    mov esi, shell_buf
.skip:
    cmp byte [esi], ' '
    jne .have_start
    inc esi
    jmp .skip
.have_start:
    cmp byte [esi], 0                     ; 空行 → 什么都不做
    je .ret

    ; ---- 找命令词的结尾 ----
    mov edi, esi                          ; edi = 命令词开头
.find_end:
    mov al, [esi]
    test al, al
    jz .end_found
    cmp al, ' '
    je .end_found
    inc esi
    jmp .find_end
.end_found:
    mov ecx, esi
    sub ecx, edi                          ; ecx = 命令词长度
    mov [cmd_len], ecx

    ; ---- 参数从哪开始(跳过命令词后的空格) ----
.arg_skip:
    cmp byte [esi], ' '
    jne .arg_ready
    inc esi
    jmp .arg_skip
.arg_ready:
    mov [cmd_arg], esi

    ; ---- 拿命令词去表里对名字 ----
    mov ebx, cmd_table
.try:
    mov edx, [ebx]                        ; edx = 命令名字符串
    test edx, edx
    jz .unknown                           ; 表尾 → 不认识
    mov esi, edi
    mov ecx, [cmd_len]
    call str_eq                           ; eax = 1 相同
    test eax, eax
    jnz .run
    add ebx, 8                            ; 下一项:名字 + 处理函数
    jmp .try
.run:
    ; A4:文件系统类命令先上 fs 锁(多个 shell 线程同时碰 FAT/ATA 会互相踩)。
    ; 命令里面会打印 → 持有 fs 锁再拿 console 锁,顺序是允许的。
    mov [disp_word], edi
    mov [disp_len], ecx
    mov eax, [ebx + 4]
    mov [disp_handler], eax
    call shell_fs_enter                   ; eax = 1 → 结束时 shell_fs_leave
    mov [disp_locked], eax
    mov eax, [fat_dir]                    ; 命令把 cwd 借去用(fat_path 会一层层进去)
    mov [saved_dir], eax
    call dword [disp_handler]
    mov eax, [saved_dir]                  ; 用完还回来;cd 会改写 saved_dir
    mov [fat_dir], eax
    cmp dword [disp_locked], 0
    je .run_nofs
    call fs_unlock
.run_nofs:
    jmp .ret
.unknown:
    ; ---- 先问 SYS/CMD.CONF:有没有用户自定义命令(cmdconf.asm) ----
    call cmdconf_exec
    test eax, eax
    jnz .ret
    mov dword [sh_kao_err], 1          ; 颜文字提示符:记一笔"刚出过错"
    mov al, COL_ERR
    call term_set_color
    cmp dword [sh_style], 1
    jne .unknown_plain
    mov esi, msg_shell_unknown_moe
    call term_print
    jmp .unknown_name
.unknown_plain:
    mov esi, msg_shell_unknown
    call term_print
.unknown_name:
    mov esi, shell_buf
    call term_print
    mov al, 10
    call term_putc
    mov al, COL_NORMAL
    call term_set_color
.ret:
    ret

; ---------------------------------------------------------------------------
;  shell_fs_enter:当前命令是不是"碰文件系统"的?是 → 加 fs 锁并返回 eax=1
;   (ls/cat/write/cp/mv/rm/mkdir/rmdir/cd/info/rc 都要读写 FAT 全局状态)
; ---------------------------------------------------------------------------
shell_fs_enter:
    push ebx
    mov ebx, fs_cmd_names
.loop:
    mov edx, [ebx]
    test edx, edx
    jz .no
    mov esi, [disp_word]
    mov ecx, [disp_len]
    call str_eq
    test eax, eax
    jnz .yes
    add ebx, 4
    jmp .loop
.yes:
    call fs_lock
    mov eax, 1
    pop ebx
    ret
.no:
    xor eax, eax
    pop ebx
    ret

; ---------------------------------------------------------------------------
;  shell_pipe_execute:把 shell_buf 里的 "A | B | C" 拆段顺序执行
;
;  语义:生产者程序的输出(API0/1/3/13 + term_print)在管道里被内核捕获成
;  字节流(pipe.asm 的 pipe_capture_*),跑完后作为下一段的 stdin(程序用
;  int 0x30 功能 17 读)。管道的捕获缓冲是全局的,所以同一时刻只允许一条
;  管道在跑(别的 shell 再开管道会报忙)—— 这是 Phase 1 的限制,但数据语义
;  跟 Unix 管道一致。
;
;  限制:最多 4 段;每段可以是内建命令,也可以是 run PROG;
;        缓冲从页池现借现还(16 页/4 页/1 页逐级降,越多段需要越多块)。
; ---------------------------------------------------------------------------
shell_pipe_execute:
    pushad
    cmp dword [pipe_buf0], 0
    jne .busy
    ; ---- 拆段:按 '|' 切成 0 结尾的段,拷进 pipe_stage_buf ----
    mov esi, shell_buf
    mov edi, pipe_stage_buf
    xor ecx, ecx                        ; ecx = 段数
.split_skip:
    cmp byte [esi], ' '                 ; 跳过段首空格
    jne .split_start
    inc esi
    jmp .split_skip
.split_start:
    cmp byte [esi], 0
    je .split_done
    cmp ecx, 4
    jae .too_many
    mov [pipe_stage_ptrs + ecx*4], edi
    inc ecx
.split_copy:
    mov al, [esi]
    test al, al
    jz .split_done
    cmp al, '|'
    je .split_bar
    mov [edi], al
    inc edi
    inc esi
    jmp .split_copy
.split_bar:
    inc esi
    ; 去掉段尾空格(否则 cat 的参数会带上尾巴)
    mov edx, ecx
    dec edx
    mov eax, [pipe_stage_ptrs + edx*4]
.trim_tail:
    cmp edi, eax
    jbe .trim_done
    cmp byte [edi - 1], ' '
    jne .trim_done
    dec edi
    jmp .trim_tail
.trim_done:
    mov byte [edi], 0
    inc edi
    jmp .split_skip
.split_done:
    mov byte [edi], 0
    mov [pipe_nstage], ecx
    cmp ecx, 2
    jb .empty
    ; ---- 检查空段 ----
    xor ebx, ebx
.check_stage:
    cmp ebx, ecx
    jae .check_ok
    mov esi, [pipe_stage_ptrs + ebx*4]
    cmp byte [esi], 0
    je .empty
    inc ebx
    jmp .check_stage
.check_ok:
    ; ---- 借缓冲:16 页(64KB) → 4 页 → 1 页 ----
    mov ecx, 16
    call pmem_alloc_pages
    test eax, eax
    jnz .got16
    mov ecx, 4
    call pmem_alloc_pages
    test eax, eax
    jnz .got4
    mov ecx, 1
    call pmem_alloc_pages
    test eax, eax
    jz .nomem
    mov dword [pipe_buf_pages], 1
    jmp .have0
.got4:
    mov dword [pipe_buf_pages], 4
    jmp .have0
.got16:
    mov dword [pipe_buf_pages], 16
.have0:
    mov [pipe_buf0], eax
    mov ecx, [pipe_buf_pages]
    shl ecx, 12
    mov [pipe_buf_size], ecx
    ; 三段以上:第二块
    cmp dword [pipe_nstage], 2
    jbe .alloc_done
    mov ecx, [pipe_buf_pages]
    call pmem_alloc_pages
    test eax, eax
    jz .nomem2
    mov [pipe_buf1], eax
    jmp .alloc_done
.nomem2:
    mov eax, [pipe_buf0]
    mov ecx, [pipe_buf_pages]
    call pmem_free_pages
    mov dword [pipe_buf0], 0
    jmp .nomem
.alloc_done:
    mov dword [pipe_active], 1
    mov dword [pipe_prev_buf], 0
    mov dword [pipe_prev_len], 0
    mov dword [pipe_trunc_any], 0
    mov dword [pipe_stage_idx], 0
.stage_loop:
    mov eax, [pipe_stage_idx]
    cmp eax, [pipe_nstage]
    jae .stages_done
    ; ---- 输入:上一段的输出 ----
    test eax, eax
    jz .no_input
    mov eax, [pipe_prev_buf]
    mov ecx, [pipe_prev_len]
    call pipe_in_set
    jmp .have_input
.no_input:
    mov dword [pipe_in_on], 0
.have_input:
    ; ---- 输出:不是最后一段就捕获到缓冲 ----
    mov eax, [pipe_stage_idx]
    inc eax
    cmp eax, [pipe_nstage]
    jae .last_stage
    mov eax, [pipe_stage_idx]
    test eax, 1
    jnz .out_b1
    mov eax, [pipe_buf0]
    jmp .out_set
.out_b1:
    mov eax, [pipe_buf1]
.out_set:
    mov ecx, [pipe_buf_size]
    call pipe_out_begin
    jmp .run_stage
.last_stage:
    mov dword [pipe_capture_on], 0
.run_stage:
    ; ---- 把这一段的文本拷回 shell_buf,走普通命令路径 ----
    mov eax, [pipe_stage_idx]
    mov esi, [pipe_stage_ptrs + eax*4]
    mov edi, shell_buf
    mov ecx, SHELL_LINE_MAX - 1
.copy_stage:
    lodsb
    stosb
    test al, al
    jz .copied
    dec ecx
    jnz .copy_stage
    mov byte [edi], 0
.copied:
    call shell_execute_plain            ; ★ 注意:这里会改 ebx/ecx/esi/edi,段号从内存重读
    ; ---- 收尾本段 ----
    cmp dword [pipe_capture_on], 0
    je .next_stage
    call pipe_out_end                   ; eax = 长度, edx = 1 表示截断
    mov [pipe_prev_len], eax
    test edx, edx
    jz .prev_ok
    mov dword [pipe_trunc_any], 1
.prev_ok:
    mov eax, [pipe_stage_idx]
    test eax, 1
    jnz .prev_b1
    mov eax, [pipe_buf0]
    jmp .prev_store
.prev_b1:
    mov eax, [pipe_buf1]
.prev_store:
    mov [pipe_prev_buf], eax
.next_stage:
    mov dword [pipe_in_on], 0
    inc dword [pipe_stage_idx]
    jmp .stage_loop
.stages_done:
    ; ---- 有截断就提示 ----
    cmp dword [pipe_trunc_any], 0
    je .free_buffers
    mov esi, msg_pipe_trunc
    call term_print
.free_buffers:
    mov eax, [pipe_buf0]
    test eax, eax
    jz .free1
    mov ecx, [pipe_buf_pages]
    call pmem_free_pages
.free1:
    mov eax, [pipe_buf1]
    test eax, eax
    jz .all_done
    mov ecx, [pipe_buf_pages]
    call pmem_free_pages
.all_done:
    mov dword [pipe_buf0], 0
    mov dword [pipe_buf1], 0
    jmp .reset_and_out
.empty:
    mov esi, msg_pipe_empty
    call term_print
    jmp .reset_and_out
.too_many:
    mov esi, msg_pipe_many
    call term_print
    jmp .reset_and_out
.nomem:
    mov esi, msg_pipe_nomem
    call term_print
    jmp .reset_and_out
.busy:
    mov esi, msg_pipe_busy
    call term_print
.reset_and_out:
    mov dword [pipe_active], 0
    call pipe_reset
    popad
    ret

; ---------------------------------------------------------------------------
;  str_eq:esi = 一个词,ecx = 词长,edx = 以 0 结尾的命令名 → eax = 1/0
; ---------------------------------------------------------------------------
str_eq:
    push esi
    push edi
    push ecx
    push ebx                              ; 调用者拿 ebx 当命令表指针,别毁它
    mov edi, edx
.next:
    test ecx, ecx                         ; 词读完了
    jz .tail
    mov al, [esi]
    mov bl, [edi]
    test bl, bl                           ; 名字先到头 → 不相等
    jz .no
    cmp al, bl
    jne .no
    inc esi
    inc edi
    dec ecx
    jmp .next
.tail:
    cmp byte [edi], 0                     ; 名字也必须正好到头
    jne .no
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    pop ebx
    pop ecx
    pop edi
    pop esi
    ret

; ---------------------------------------------------------------------------
;  str_prefix:esi 指向的字符串是否以 edx(以 0 结尾)为前缀
;    出:eax = 1/0
;  给 "fork nowait ..." 这种可选词用:str_eq 要求整词相等,它不认后面的参数。
; ---------------------------------------------------------------------------
str_prefix:
    push esi
    push edi
    mov edi, edx
.loop:
    mov al, [edi]
    test al, al
    jz .yes
    cmp al, [esi]
    jne .no
    inc esi
    inc edi
    jmp .loop
.yes:
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    pop edi
    pop esi
    ret

; ===========================================================================
;  各个命令
; ===========================================================================

cmd_help:
    mov esi, msg_help
    call term_print
    call cmdconf_help                     ; CMD.CONF 里的自定义命令
    ret

; ---------------------------------------------------------------------------
;  cmd_gnumeme:隐藏彩蛋(故意不写进 help / README / 测试)
;    用法:gnumeme emacsos|hurd|attwarning|minixisshit|fuckyousysd
;  纯娱乐:没有真功能,不碰文件系统、不碰网络,不会 panic 真系统。
; ---------------------------------------------------------------------------
cmd_gnumeme:
    pushad
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .usage

    ; ---- 取第一个词的长度(到空格/串尾) ----
    mov edi, esi
    xor ecx, ecx
.len:
    mov al, [edi]
    test al, al
    jz .got
    cmp al, ' '
    je .got
    inc edi
    inc ecx
    jmp .len
.got:
    mov [gm_len], ecx

    mov esi, [cmd_arg]
    mov ecx, [gm_len]
    mov edx, gm_w_emacsos
    call str_eq
    test eax, eax
    jnz .emacsos

    mov esi, [cmd_arg]
    mov ecx, [gm_len]
    mov edx, gm_w_hurd
    call str_eq
    test eax, eax
    jnz .hurd

    mov esi, [cmd_arg]
    mov ecx, [gm_len]
    mov edx, gm_w_attwarning
    call str_eq
    test eax, eax
    jnz .attwarning

    mov esi, [cmd_arg]
    mov ecx, [gm_len]
    mov edx, gm_w_minixisshit
    call str_eq
    test eax, eax
    jnz .minix

    mov esi, [cmd_arg]
    mov ecx, [gm_len]
    mov edx, gm_w_fuckyousysd
    call str_eq
    test eax, eax
    jnz .sysd

    mov esi, [cmd_arg]
    mov ecx, [gm_len]
    mov edx, gm_w_icantcompile
    call str_eq
    test eax, eax
    jnz .icantcompile

    mov esi, [cmd_arg]
    mov ecx, [gm_len]
    mov edx, gm_w_linuxdist
    call str_eq
    test eax, eax
    jnz .linuxdist

    mov esi, [cmd_arg]
    mov ecx, [gm_len]
    mov edx, gm_w_myarchdead
    call str_eq
    test eax, eax
    jnz .myarchdead

.usage:
    mov esi, msg_gm_usage
    call term_print
    popad
    ret

.emacsos:
    mov esi, msg_gm_emacsos
    call term_print
    popad
    ret

.hurd:
    mov esi, msg_gm_hurd
    call term_print
    mov ecx, TICK_HZ * 2                  ; 停两秒,假装是 panic
    call pit_wait_ticks
    popad
    ret

.attwarning:
    mov dword [gm_count], 5
.cd:
    mov esi, msg_gm_att_cd
    call term_print
    mov eax, [gm_count]
    call term_print_dec
    mov ecx, TICK_HZ
    call pit_wait_ticks
    dec dword [gm_count]
    jnz .cd
    mov esi, msg_gm_att_body
    call term_print
    popad
    ret

.minix:
    mov esi, msg_gm_minix
    call term_print
    popad
    ret

.sysd:
    mov esi, msg_gm_sysd
    call term_print
    popad
    ret

.icantcompile:
    mov esi, msg_gm_icant
    call term_print
    popad
    ret

.linuxdist:
    mov esi, msg_gm_distros
    call term_print
    popad
    ret

.myarchdead:
    mov esi, msg_gm_arch_p1
    call term_print
    mov ecx, TICK_HZ
    call pit_wait_ticks
    mov esi, msg_gm_arch_p2
    call term_print
    popad
    ret
; ---------------------------------------------------------------------------
;  debug <what>:诊断/自检类命令都收在这一条下面
;  子命令的实现原样复用(它们都从 [cmd_arg] 读参数),所以先把 [cmd_arg] 挪到
;  子命令后面那截再尾调用过去 —— 它们看到的参数和以前单敲时一样:
;      debug page 0x400000   → cmd_page 拿到的是 "0x400000"
;      debug pmem            → cmd_pmem 拿到空串(它本来也不看参数)
; ---------------------------------------------------------------------------
cmd_debug:
    push esi
    push edi
    push ecx
    push ebx
    mov esi, [cmd_arg]
    cmp byte [esi], 0                   ; 光敲 debug → 列用法
    je .usage

    mov edi, esi                        ; edi = 子命令词开头
.find_end:
    mov al, [esi]
    test al, al
    jz .end_found
    cmp al, ' '
    je .end_found
    inc esi
    jmp .find_end
.end_found:
    mov ecx, esi
    sub ecx, edi                        ; ecx = 子命令词长
.arg_skip:
    cmp byte [esi], ' '                 ; 参数从后面的空格之后开始
    jne .arg_ready
    inc esi
    jmp .arg_skip
.arg_ready:
    mov [dbg_arg], esi                  ; 先存好:下面每比一次都要重设 esi
    mov esi, edi
    mov edx, n_page
    call str_eq
    test eax, eax
    jnz .page
    mov esi, edi
    mov edx, n_pmem
    call str_eq
    test eax, eax
    jnz .pmem
    mov esi, edi
    mov edx, n_pmap
    call str_eq
    test eax, eax
    jnz .pmap
    mov esi, edi
    mov edx, n_pumap
    call str_eq
    test eax, eax
    jnz .pumap
    mov esi, edi
    mov edx, n_ptest
    call str_eq
    test eax, eax
    jnz .ptest
    mov esi, edi
    mov edx, n_fault
    call str_eq
    test eax, eax
    jnz .fault
    jmp .usage

.page:
    mov eax, cmd_page
    jmp .go
.pmem:
    mov eax, cmd_pmem
    jmp .go
.pmap:
    mov eax, cmd_pmap
    jmp .go
.pumap:
    mov eax, cmd_pumap
    jmp .go
.ptest:
    mov eax, cmd_ptest
    jmp .go
.fault:
    mov eax, cmd_fault
.go:
    mov ecx, [dbg_arg]                  ; 把参数挪到子命令处理函数看的地方
    mov [cmd_arg], ecx
    pop ebx
    pop ecx
    pop edi
    pop esi
    jmp eax                             ; 尾调用:它的 ret 直接回 shell_execute
.usage:
    mov esi, msg_debug_usage
    call term_print
    pop ebx
    pop ecx
    pop edi
    pop esi
    ret


; ---------------------------------------------------------------------------
;  ls:列根目录
; ---------------------------------------------------------------------------
; ---------------------------------------------------------------------------
;  cd <目录>:换当前目录(不带参数或 / = 回根目录,.. = 上一层)
;  命令跑完后 shell 会把 fat_dir 还原成 saved_dir,所以 cd 要把新目录写进 saved_dir
; ---------------------------------------------------------------------------
cmd_cd:
    cmp byte [fat_ok], 0
    je cmd_ls.nomount
    mov esi, [cmd_arg]
    call strip_name
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .root
    cmp byte [esi], '/'
    je .abs
    ; ---- ".." → 父目录 ----
    cmp byte [esi], '.'
    jne .rel
    cmp byte [esi + 1], '.'
    jne .rel
    cmp byte [esi + 2], 0
    jne .rel
    call fat_dotdot
    mov [saved_dir], eax
    call cwd_pop
    ret
.abs:
    inc esi
    cmp byte [esi], 0
    je .root
    mov [cmd_arg], esi                    ; "/DOCS" → 从根开始找 "DOCS"
    mov dword [saved_dir], 0
    mov dword [fat_dir], 0
    mov byte [cwd_str], 0
    jmp .rel
.root:
    mov dword [saved_dir], 0
    mov dword [fat_dir], 0
    mov byte [cwd_str], 0
    ret
.rel:
    mov esi, [cmd_arg]
    call fat_path                         ; 中间几层先进去
    jc .nofound
    cmp byte [eax], 0
    je .joined                            ; 路径以 / 收尾:已经站在里面了
    mov esi, eax
    call fat_chdir                        ; 最后一层
    jc .nofound
.joined:
    mov esi, [cmd_arg]
    call cwd_push
    mov eax, [fat_dir]
    mov [saved_dir], eax
    ret
.nofound:
    mov dword [saved_dir], 0
    mov dword [fat_dir], 0
    mov byte [cwd_str], 0
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_no_dir
    call term_print
    ret

; --- cwd_str 末尾接上一段(esi 指向那段名字) ---
cwd_push:
    push esi
    push edi
    push ecx
    mov edi, cwd_str
.cp_end:
    cmp byte [edi], 0
    je .cp_at_end
    inc edi
    jmp .cp_end
.cp_at_end:
    cmp edi, cwd_str
    je .cp_copy
    mov byte [edi], '/'
    inc edi
.cp_copy:
    mov ecx, 48
.cp_loop:
    lodsb
    test al, al
    jz .cp_done
    cmp al, ' '
    je .cp_done
    cmp al, '/'
    je .cp_done                           ; 尾巴上的斜杠不要
    mov [edi], al
    inc edi
    dec ecx
    jnz .cp_loop
.cp_done:
    mov byte [edi], 0
    pop ecx
    pop edi
    pop esi
    ret

; --- cwd_str 去掉最后一节(cd .. 用) ---
cwd_pop:
    push eax
    push ebx
    mov ebx, cwd_str
    mov eax, ebx
.cpop_scan:
    cmp byte [eax], 0
    je .cpop_cut
    cmp byte [eax], '/'
    jne .cpop_next
    mov ebx, eax                          ; 记住最后一个斜杠
.cpop_next:
    inc eax
    jmp .cpop_scan
.cpop_cut:
    mov byte [ebx], 0
    pop ebx
    pop eax
    ret

; ---------------------------------------------------------------------------
;  mkdir <目录>:建目录
; ---------------------------------------------------------------------------
cmd_mkdir:
    cmp byte [fat_ok], 0
    je cmd_ls.nomount
    mov esi, [cmd_arg]
    call strip_name
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .usage
    call fat_path                         ; 支持 mkdir A/B
    jc .fail
    cmp byte [eax], 0
    je .fail
    mov esi, eax
    call fat_mkdir
    test eax, eax
    jnz .fail
    mov al, COL_OK
    call term_set_color
    mov esi, msg_mkdir_ok
    call term_print
    mov esi, [cmd_arg]
    call term_print
    mov al, 10
    call term_putc
    ret
.usage:
    mov esi, msg_mkdir_use
    call term_print
    ret
.fail:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_mkdir_bad
    call term_print
    ret

; ---------------------------------------------------------------------------
;  rmdir <目录>:删空目录
; ---------------------------------------------------------------------------
cmd_rmdir:
    cmp byte [fat_ok], 0
    je cmd_ls.nomount
    mov esi, [cmd_arg]
    call strip_name
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .usage
    call fat_path
    jc .fail
    cmp byte [eax], 0
    je .fail
    mov esi, eax
    call fat_rmdir
    test eax, eax
    jz .ok
    cmp eax, -2
    je .notempty
.fail:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_rmdir_bad
    call term_print
    ret
.notempty:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_rmdir_notempty
    call term_print
    ret
.ok:
    mov al, COL_OK
    call term_set_color
    mov esi, msg_rmdir_ok
    call term_print
    mov esi, [cmd_arg]
    call term_print
    mov al, 10
    call term_putc
    ret
.usage:
    mov esi, msg_rmdir_use
    call term_print
    ret

; ---------------------------------------------------------------------------
;  rm <文件>:删文件(目录要用 rmdir)
; ---------------------------------------------------------------------------
cmd_rm:
    cmp byte [fat_ok], 0
    je cmd_ls.nomount
    mov esi, [cmd_arg]
    call strip_name
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .usage
    call fat_path                         ; 支持 rm A/B.TXT
    jc .fail
    cmp byte [eax], 0
    je .fail
    mov esi, eax
    call fat_unlink
    test eax, eax
    jz .ok
    cmp eax, -2
    je .isdir
.fail:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_rm_bad
    call term_print
    ret
.isdir:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_rm_isdir
    call term_print
    ret
.ok:
    mov al, COL_OK
    call term_set_color
    mov esi, msg_rm_ok
    call term_print
    mov esi, [cmd_arg]
    call term_print
    mov al, 10
    call term_putc
    ret
.usage:
    mov esi, msg_rm_use
    call term_print
    ret

cmd_ls:
    cmp byte [fat_ok], 0
    je .nomount
    mov esi, [cmd_arg]
    call strip_name
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .list                            ; 没参数:列当前目录
    call fat_path                       ; 前面的目录先进去,剩最后一截
    jc .nofound
    cmp byte [eax], 0
    je .list                            ; 路径以 / 收尾,已经站在里面了
    mov esi, eax
    call fat_chdir                      ; 最后一截也当目录进
    jc .nofound
.list:
    call k2nl_reset
    call fat_list
    ret
.nofound:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_no_dir
    call term_print
    ret
.nomount:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_no_fat
    call term_print
    ret

; ---------------------------------------------------------------------------
;  cat <文件>:把文件内容原样打出来(UTF-8 文本可以直接看)
; ---------------------------------------------------------------------------
cmd_cat:
    cmp byte [fat_ok], 0
    je cmd_ls.nomount
    mov esi, [cmd_arg]
    call strip_name                    ; 去掉尾巴上的空格
    ; ---- 先问 /DEV:虚拟设备不占磁盘,读的是内存里现做的数据 ----
    mov esi, [cmd_arg]
    call dev_lookup
    test eax, eax
    jnz .device
    mov esi, [cmd_arg]
    ; ---- 支持路径:DOCS/NOTE.TXT 这样先把前面的目录一层层进去 ----
    call fat_path
    jc .notfound
    mov esi, eax                        ; 剩下的那截才是文件名
    mov [cat_name_ptr], eax             ; 读的时候也要用这一截,别又拿整条路径
    call fat_stat                       ; 先看大小:缓冲区只到 PROG_ARG_ADDR 为止
    cmp eax, -1
    je .notfound
    cmp eax, FILE_MAX
    ja .toobig
    mov esi, [cat_name_ptr]
    mov edi, FILE_BUF
    call fat_read_file
    cmp eax, -1
    je .notfound
    mov [file_size], eax
    mov esi, FILE_BUF
    call term_print                     ; 内容是 UTF-8,term_print 直接吃
    cmp byte [FILE_BUF + 0], 0          ; 空文件就算了
    jne .newline
    ret
.newline:
    mov al, 10
    call term_putc
    ret
.toobig:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_file_toobig
    call term_print
    ret
.device:
    ; eax = 设备表项;读函数在 +4
    mov edx, [eax + 4]
    test edx, edx
    jz .dev_noread
    mov edi, FILE_BUF
    mov ecx, FILE_MAX
    call edx                            ; eax = 读到的字节数 / -1
    cmp eax, -1
    je .notfound
    test eax, eax
    jz .dev_empty                       ; 读了 0 字节(如 /dev/null):什么都不打
    mov [file_size], eax
    ; 设备给的是"裸字节",补个 0 再 print,免得把缓冲区里上一次的内容也打出来
    cmp eax, FILE_MAX
    jae .dev_print
    mov byte [FILE_BUF + eax], 0
.dev_print:
    mov esi, FILE_BUF
    call term_print
    mov al, 10
    call term_putc
    ret
.dev_empty:
    ret
.dev_noread:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_dev_noread
    call term_print
    ret
.notfound:
    call shell_msg_nofile
    ret

; ---------------------------------------------------------------------------
;  path_exists:esi = 路径 → eax = 1 存在 / 0 不存在
;    路径按当前 [fat_dir] 解析(和 cmd_cat/cmd_write 一样,不清根);
;    查完把 [fat_dir] 还原 —— 调用方多半还要接着用原来的目录。
; ---------------------------------------------------------------------------
path_exists:
    push ebx
    push ecx
    push edx
    push esi
    push edi
    push ebp
    mov ebp, [fat_dir]
    call fat_path
    jc .no
    mov esi, eax
    cmp byte [esi], 0
    je .no                              ; "DOCS/" 这种尾巴是目录,不算文件
    call fat_stat
    cmp eax, -1
    je .no
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    mov [fat_dir], ebp
    pop ebp
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    ret

; ---------------------------------------------------------------------------
;  shell_read_name:edi = 缓冲 → 读一行文件名(回显、退格、Enter 结束)
;    · 只收可打印 ASCII,最长 [ow_max] 个字符
;    · Esc / 空行 / 等待期间 shell 被切走 → eax = 0(取消)
;    → eax = 1,缓冲区以 0 结尾
; ---------------------------------------------------------------------------
shell_read_name:
    push ebx
    push ecx
    push edx
    push edi
    mov dword [rn_len], 0
.loop:
    call shell_wait_key
    test al, al
    jz .cancel
    cmp al, 13
    je .enter
    cmp al, 8
    je .back
    cmp al, 27
    je .cancel
    cmp al, 32
    jb .loop
    cmp al, 0x7E
    ja .loop
    mov ecx, [rn_len]
    cmp ecx, [ow_max]
    jae .loop
    mov [edi + ecx], al
    inc dword [rn_len]
    call term_putc
    jmp .loop
.back:
    mov ecx, [rn_len]
    test ecx, ecx
    jz .loop
    dec ecx
    mov [rn_len], ecx
    mov al, 8
    call term_putc
    mov al, ' '
    call term_putc
    mov al, 8
    call term_putc
    jmp .loop
.enter:
    mov ecx, [rn_len]
    test ecx, ecx
    jz .cancel
    mov byte [edi + ecx], 0
    mov al, 10
    call term_putc
    mov eax, 1
    jmp .out
.cancel:
    xor eax, eax
.out:
    pop edi
    pop edx
    pop ecx
    pop ebx
    ret

; ---------------------------------------------------------------------------
;  shell_ask_overwrite:目标已存在时问 R / D / O
;    esi = 目标路径(相对当前 [fat_dir]);edi = 读新名字的缓冲;
;    eax = 新名字最长多少字符(不含结尾 0)
;    → eax = 1 继续写(最终名字在 edx)/ 0 放弃 / 2 shell 被切走(静默退出)
;    · 管道里不问:保持原来的覆盖行为,别打乱数据流
;    · /DEV 由调用方先分走,不会走到这里
;    · R 给的新名字也撞名 → 接着问
; ---------------------------------------------------------------------------
shell_ask_overwrite:
    push ebx
    push ecx
    push esi
    push edi
    push ebp
    mov [ow_name], esi
    mov [ow_buf], edi
    mov [ow_max], eax
    cmp dword [pipe_active], 0
    jne .yes
.check:
    mov esi, [ow_name]
    call path_exists
    test eax, eax
    jz .yes
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_same_name
    call term_print
    call shell_wait_key
    mov bl, al
    test bl, bl
    jnz .have_key
    mov eax, [sched_cur]                ; 0 = 等键时被换走了
    cmp eax, [sh_active]
    jne .abort
    jmp .check
.have_key:
    mov al, 10
    call term_putc
    cmp bl, 'o'
    je .yes
    cmp bl, 'O'
    je .yes
    cmp bl, 'd'
    je .no
    cmp bl, 'D'
    je .no
    cmp bl, 27
    je .no
    cmp bl, 'r'
    je .rename
    cmp bl, 'R'
    je .rename
    jmp .check                          ; 别的键:重新问
.rename:
    mov al, COL_NORMAL
    call term_set_color
    mov esi, msg_new_name
    call term_print
    mov edi, [ow_buf]
    call shell_read_name
    test eax, eax
    jnz .have_name
    mov eax, [sched_cur]
    cmp eax, [sh_active]
    jne .abort
    jmp .no                             ; Esc / 空行 = 不写
.have_name:
    mov eax, [ow_buf]
    mov [ow_name], eax
    jmp .check                          ; 新名字也可能撞名
.yes:
    mov edx, [ow_name]
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
    xor edx, edx
    jmp .out
.abort:
    mov eax, 2
    xor edx, edx
.out:
    pop ebp
    pop edi
    pop esi
    pop ecx
    pop ebx
    ret

; ===========================================================================
;  grep:内建搜索命令(32 位 kernel 内置;不进 ring 3)
;    grep <模式> <文件...>      直接读 FAT 文件逐行匹配
;    cat X | grep <模式>        从管道 stdin 读
;  命中行打印 "文件:行: 内容" 并登记 KR²NL 的 FILE_LINE 条目(Enter 展开上下文)。
; ===========================================================================
cmd_grep:
    cmp byte [fat_ok], 0
    je .nomount
    mov esi, [cmd_arg]
    call grep_skip_sp
    cmp byte [esi], 0
    je .usage
    ; ---- 模式 ----
    mov edi, grep_pattern
    mov ecx, 63
    call grep_copy_token
    mov dword [grep_pat_ptr], grep_pattern
    mov [grep_argp], esi
    ; ---- 保存当前目录,所有文件都相对它解析 ----
    mov eax, [fat_dir]
    mov [grep_orig_dir], eax
    mov dword [grep_hits], 0
    cmp byte [esi], 0
    je .stdin
.file_loop:
    mov esi, [grep_argp]
    mov edi, grep_name
    mov ecx, 68
    call grep_copy_token
    mov [grep_argp], esi
    mov esi, grep_name
    call grep_do_file
    mov esi, [grep_argp]
    call grep_skip_sp
    cmp byte [esi], 0
    jne .file_loop
    jmp .finish
.stdin:
    mov edi, FILE_BUF
    mov ecx, FILE_MAX
    call pipe_read
    test eax, eax
    jle .noinput
    mov dword [grep_cur_name], msg_grep_stdin
    mov esi, FILE_BUF
    mov ecx, eax
    call grep_scan_buffer
.finish:
    mov eax, [grep_orig_dir]
    mov [fat_dir], eax
    cmp dword [grep_hits], 0
    je .nomatch
    call k2nl_commit
    jmp .done
.nomatch:
    mov al, COL_NORMAL
    call term_set_color
    mov esi, msg_grep_nomatch
    call term_print
.done:
    ret
.usage:
    mov esi, msg_grep_usage
    call term_print
    ret
.noinput:
    mov esi, msg_grep_noinput
    call term_print
    ret
.nomount:
    jmp cmd_ls.nomount

; ---- grep_do_file:esi = 文件名(相对当前目录)----
grep_do_file:
    pushad
    mov eax, [grep_orig_dir]
    mov [fat_dir], eax
    mov esi, esi
    call fat_path
    jc .notfound
    mov esi, eax
    call fat_stat
    cmp eax, -1
    je .notfound
    cmp eax, FILE_MAX
    ja .toobig
    mov esi, esi
    mov edi, FILE_BUF
    call fat_read_file
    cmp eax, -1
    je .notfound
    mov esi, FILE_BUF
    mov ecx, eax
    call grep_scan_buffer
    jmp .done
.toobig:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_file_toobig
    call term_print
    jmp .done
.notfound:
    call shell_msg_nofile
.done:
    popad
    ret

; ---- grep_scan_buffer:esi = 缓冲, ecx = 字节数(逐行扫)----
grep_scan_buffer:
    pushad
    mov eax, esi
    add eax, ecx
    mov [grep_buf_end], eax
    mov [grep_cur_line], esi
    mov dword [grep_line_no], 0
.scan:
    mov edi, [grep_cur_line]
    cmp edi, [grep_buf_end]
    jae .done
.find_nl:
    cmp edi, [grep_buf_end]
    jae .last_line
    cmp byte [edi], 10
    je .got_nl
    inc edi
    jmp .find_nl
.got_nl:
    inc dword [grep_line_no]
    mov esi, [grep_cur_line]
    mov edx, edi
    call grep_try_line
    lea eax, [edi + 1]
    mov [grep_cur_line], eax
    jmp .scan
.last_line:
    inc dword [grep_line_no]
    mov esi, [grep_cur_line]
    mov edx, [grep_buf_end]
    call grep_try_line
.done:
    popad
    ret

; ---- grep_try_line:esi = 行首, edx = 行尾(不含)----
grep_try_line:
    pushad
    cmp esi, edx
    je .done                            ; 空行:模式非空,不可能命中
    mov edi, [grep_pat_ptr]
    call grep_strstr_rng
    test eax, eax
    jz .done
    inc dword [grep_hits]
    ; ---- label = "名字:行: 内容" ----
    mov esi, [grep_cur_name]
    mov edi, grep_label
    xor ecx, ecx
.cn:
    mov al, [esi + ecx]
    test al, al
    jz .cn_done
    cmp ecx, 36
    jae .cn_done
    mov [edi + ecx], al
    inc ecx
    jmp .cn
.cn_done:
    add edi, ecx
    mov byte [edi], ':'
    inc edi
    mov eax, [grep_line_no]
    call grep_u32_to_dec
    mov byte [edi], ':'
    inc edi
    mov byte [edi], ' '
    inc edi
    ; ---- 行内容(截断) ----
    mov ecx, edi
    sub ecx, grep_label
    mov ebx, GREP_LABEL_MAX - 1
    sub ebx, ecx
    mov esi, [grep_cur_line]
.lcopy:
    cmp esi, edx
    jae .lcopy_done
    test ebx, ebx
    jz .lcopy_done
    mov al, [esi]
    mov [edi], al
    inc esi
    inc edi
    dec ebx
    jmp .lcopy
.lcopy_done:
    mov byte [edi], 0
    ; ---- action = "名字" + 0x01 + 行号 ----
    mov esi, [grep_cur_name]
    mov edi, grep_action
    xor ecx, ecx
.ac:
    mov al, [esi + ecx]
    test al, al
    jz .ac_done
    cmp ecx, 40
    jae .ac_done
    mov [edi + ecx], al
    inc ecx
    jmp .ac
.ac_done:
    add edi, ecx
    mov byte [edi], 1
    inc edi
    mov eax, [grep_line_no]
    call grep_u32_to_dec
    mov byte [edi], 0
    ; ---- 打印 + KR²NL 登记(关了就只打印)----
    call k2nl_rc_enabled
    test eax, eax
    jz .plain
    call k2nl_item_begin
    mov al, COL_NORMAL
    call term_set_color
    mov esi, grep_label
    call term_print
    mov eax, GREP_TYPE_FILE_LINE
    mov esi, grep_label
    mov edi, grep_action
    call k2nl_add
    mov al, 10
    call term_putc
    jmp .done
.plain:
    mov al, COL_NORMAL
    call term_set_color
    mov esi, grep_label
    call term_print
    mov al, 10
    call term_putc
.done:
    popad
    ret

; ---- grep_strstr_rng:esi = 起点, edx = 终点(不含), edi = 模式 → eax = 指针或 0 ----
grep_strstr_rng:
    push ebx
    push ecx
    push edx
    push esi
    push edi
    cmp byte [edi], 0
    je .hit_start
.outer:
    cmp esi, edx
    jae .no
    mov ebx, esi
    mov ecx, edi
.inner:
    mov al, [ecx]
    test al, al
    jz .found
    cmp ebx, edx
    jae .next
    cmp byte [ebx], al
    jne .next
    inc ebx
    inc ecx
    jmp .inner
.next:
    inc esi
    jmp .outer
.found:
    mov eax, esi
    jmp .out
.hit_start:
    mov eax, esi
    jmp .out
.no:
    xor eax, eax
.out:
    pop edi
    pop esi
    pop edx
    pop ecx
    pop ebx
    ret

; ---- grep_copy_token:esi = 源, edi = 目标, ecx = 上限 → esi 移到下一段 ----
grep_copy_token:
    push eax
    push edx
    push edi
    mov edx, ecx
    call grep_skip_sp
    xor ecx, ecx
.cp:
    mov al, [esi]
    test al, al
    jz .cp_done
    cmp al, ' '
    je .cp_done
    cmp ecx, edx
    jae .cp_skip
    mov [edi + ecx], al
    inc ecx
.cp_skip:
    inc esi
    jmp .cp
.cp_done:
    mov byte [edi + ecx], 0
    call grep_skip_sp
    pop edi
    pop edx
    pop eax
    ret

; ---- grep_skip_sp:esi 跳过空格 ----
grep_skip_sp:
    cmp byte [esi], ' '
    jne .done
    inc esi
    jmp grep_skip_sp
.done:
    ret

; ---- grep_u32_to_dec:eax = 数, edi = 目标 → edi 前进(不写 0)----
grep_u32_to_dec:
    push eax
    push ebx
    push ecx
    push edx
    mov ebx, 10
    xor ecx, ecx
    test eax, eax
    jnz .div
    mov byte [edi], '0'
    inc edi
    jmp .done
.div:
    xor edx, edx
    div ebx
    push edx
    inc ecx
    test eax, eax
    jnz .div
.pop:
    pop eax
    add al, '0'
    mov [edi], al
    inc edi
    dec ecx
    jnz .pop
.done:
    pop edx
    pop ecx
    pop ebx
    pop eax
    ret

; ---------------------------------------------------------------------------
;  write <文件> <内容>:写文件(创建或覆盖;撞名先问 R/D/O)
; ---------------------------------------------------------------------------
cmd_write:
    cmp byte [fat_ok], 0
    je cmd_ls.nomount
    ; 先把文件名从参数里切出来(到空格为止),再写内容
    mov esi, [cmd_arg]
    mov edi, name_buf
    xor ecx, ecx
.copy_name:
    lodsb
    test al, al
    jz .empty
    cmp al, ' '
    je .name_done
    mov [edi], al
    inc edi
    inc ecx
    cmp ecx, 60                         ; 8.3 是 12 个字符,但带上目录就长了(PP_MAX=64)(含点)
    jb .copy_name
.name_done:
    mov byte [edi], 0
    ; 跳过空格,内容从这里开始
.skip:
    lodsb
    test al, al
    jz .no_content
    cmp al, ' '
    je .skip
    dec esi                             ; 退回这个字符
    mov edi, esi                        ; 内容是 UTF-8,原样写
    call strlen
    mov ecx, eax
    mov esi, name_buf                   ; 先问 /DEV:虚拟设备不走磁盘
    call dev_lookup
    test eax, eax
    jnz .device_write
    ; ---- 目标是目录?拒绝(否则 shell_ask_overwrite 把目录当文件,选 O 会覆盖坏) ----
    mov esi, name_buf
    call path_exists
    test eax, eax
    jz .not_a_dir
    test dword [fat_stat_attr], 0x10
    jz .not_a_dir
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_write_isdir
    call term_print
    ret
.not_a_dir:
    ; ---- 磁盘文件已存在?先问 R/D/O(设备在上面已分走,管道里不问) ----
    push edi                            ; edi = 内容指针,提问要拿它当参数用
    push ecx                            ; ecx = 内容长度
    mov eax, 63                         ; name_buf 是 64B,最多 63 个字符
    mov esi, name_buf
    mov edi, name_buf
    call shell_ask_overwrite
    pop ecx
    pop edi
    cmp eax, 1
    je .do_write
    cmp eax, 2
    je .quiet
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_not_written
    call term_print
.quiet:
    ret
.do_write:
    mov esi, name_buf                   ; 支持子目录路径:先解析 DOCS/ 这样的前缀
    call fat_path                       ; (fat_path 保留 edi/ecx,只改 eax)
    jc .failed
    mov esi, eax                        ; 剩下这截才是文件名
    call fat_write_file
    cmp eax, -1
    je .failed
.wrote:
    mov al, COL_OK
    call term_set_color
    mov esi, msg_wrote
    call term_print
    mov esi, name_buf
    call term_print
    mov al, 10
    call term_putc
    ret
.empty:
.no_content:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_write_usage
    call term_print
    ret
.device_write:
    mov edx, [eax + 8]                  ; 设备写函数在 +8
    test edx, edx
    jz .dev_nowrite
    mov esi, edi                        ; 数据指针(edi 一直是内容开头)
    call edx                            ; eax = 0 成功 / -1 失败
    cmp eax, -1
    je .failed
    jmp .wrote
.dev_nowrite:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_dev_nowrite
    call term_print
    ret
.failed:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_write_fail
    call term_print
    ret


; ---------------------------------------------------------------------------
;  cp <源> <目标> / mv <源> <目标>
;    cp:把源文件整份读进 FILE_BUF 再写到目标(上限 60 KiB,够放源码/文本/小盘);
;        目标以 / 收尾、或者本身是个已存在的目录 → 拷进那个目录,名字不变。
;    mv:cp + 删源(= FAT 上"改名/移动"的 MVP:数据多搬一遍,但长文件名/跨目录都
;        自动沿用 fat_write_file 的 LFN 逻辑)。源是目录时拒绝(没有递归复制)。
; ---------------------------------------------------------------------------
cmd_cp:
    mov byte [cp_is_mv], 0
    jmp shell_copy_move

cmd_mv:
    mov byte [cp_is_mv], 1
    jmp shell_copy_move

shell_copy_move:
    cmp byte [fat_ok], 0
    je cmd_ls.nomount

    ; ---- 第一个词 = 源 ----
    mov esi, [cmd_arg]
    call arg_word
    jc .usage
    mov esi, eax
    mov edi, name_buf
    rep movsb
    mov byte [edi], 0

    ; ---- 第二个词 = 目标(esi 现在停在第一个词后的空格/结尾) ----
    call arg_word
    jc .usage
    mov esi, eax
    mov edi, dst_buf
    rep movsb
    mov byte [edi], 0

    ; ---- 源和目标字面相同?犯不着拷 ----
    mov esi, name_buf
    mov edi, dst_buf
    call str_same_path
    test eax, eax
    jnz .same

    ; ---- 记下用户当前目录(后面解析目标路径要回到这里) ----
    mov eax, [fat_dir]
    mov [cp_saved_dir], eax

    ; ---- 读源文件 ----
    mov esi, name_buf
    call fat_path
    jc .fail
    mov [cp_src_last], eax
    ; 源是目录?(能 chdir 进去就是目录;失败时 fat_dir 不变)
    mov esi, eax
    call fat_chdir
    jnc .isdir
    mov esi, [cp_src_last]
    call fat_stat
    cmp eax, -1
    je .fail
    cmp eax, FILE_MAX
    ja .toobig
    mov esi, [cp_src_last]
    mov edi, FILE_BUF
    call fat_read_file
    cmp eax, -1
    je .fail
    mov [cp_len], eax

    ; ---- 回用户目录,再解析目标 ----
    mov eax, [cp_saved_dir]
    mov [fat_dir], eax
    mov esi, dst_buf
    call fat_path
    jc .fail
    mov ebx, eax
    cmp byte [ebx], 0
    je .dst_dir                       ; 目标路径以 / 收尾:已经站在目录里
    mov esi, ebx
    call fat_chdir
    jc .dst_file                      ; 不是目录 → 当普通文件名
.dst_dir:
    mov esi, name_buf                 ; 目录内:用源文件的本名
    call base_name
    mov [cp_dst_last], eax
    mov byte [cp_dst_is_dir], 1
    jmp .dst_go
.dst_file:
    mov [cp_dst_last], ebx
    mov byte [cp_dst_is_dir], 0
.dst_go:
    ; ---- 最终名字先抄到稳定缓冲:下面查存在性会走 fat_path,path_buf 会被重写 ----
    mov esi, [cp_dst_last]
    mov edi, cp_dst_name
    mov ecx, 127
    call copy_str_n
    mov dword [cp_dst_last], cp_dst_name
    mov dword [cp_dst_disp], dst_buf   ; 没改名时提示里照旧显示用户原话
    ; ---- 目标已存在?先问 R/D/O(管道里不问) ----
    mov eax, 127
    mov esi, cp_dst_name
    mov edi, cp_new_name
    call shell_ask_overwrite
    cmp eax, 1
    je .dst_have
    mov ebx, eax
    mov eax, [cp_saved_dir]
    mov [fat_dir], eax
    cmp ebx, 2
    je .dst_quiet
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_not_written
    call term_print
.dst_quiet:
    ret
.dst_have:
    mov [cp_dst_last], edx
    cmp edx, cp_dst_name
    je .dst_write                      ; 没改名:原样写
    ; ---- R 给的新名字只能是单个文件名:fat_write_file 只接一段 ----
    mov esi, edx
.dst_sep:
    mov al, [esi]
    test al, al
    jz .dst_renamed
    cmp al, '/'
    je .dst_badname
    cmp al, 0x5C
    je .dst_badname
    inc esi
    jmp .dst_sep
.dst_badname:
    mov eax, [cp_saved_dir]
    mov [fat_dir], eax
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_cp_newname
    call term_print
    ret
.dst_renamed:
    call cp_update_dst                 ; 只改成功提示里显示的目标
.dst_write:
    mov esi, [cp_dst_last]
    mov edi, FILE_BUF
    mov ecx, [cp_len]
    call fat_write_file
    cmp eax, -1
    je .fail

    ; ---- mv:复制成功后删掉源(跨目录也成立:在 FAT 里就是目录项搬家) ----
    cmp byte [cp_is_mv], 0
    je .success
    mov eax, [cp_saved_dir]
    mov [fat_dir], eax
    mov esi, name_buf
    call fat_path
    jc .mv_copy_only
    mov esi, eax
    call fat_unlink
    cmp eax, 0
    jne .mv_copy_only

.success:
    mov eax, [cp_saved_dir]
    mov [fat_dir], eax
    mov al, COL_OK
    call term_set_color
    mov esi, msg_cp_ok
    cmp byte [cp_is_mv], 0
    je .p_ok
    mov esi, msg_mv_ok
.p_ok:
    call term_print
    mov esi, name_buf
    call term_print
    mov esi, msg_cp_arrow
    call term_print
    mov esi, [cp_dst_disp]
    call term_print
    mov al, 10
    call term_putc
    ret

.mv_copy_only:
    mov eax, [cp_saved_dir]
    mov [fat_dir], eax
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_mv_unlink_fail
    call term_print
    ret

.usage:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_cp_use
    cmp byte [cp_is_mv], 0
    je .u_use
    mov esi, msg_mv_use
.u_use:
    call term_print
    ret

.same:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_cp_same
    call term_print
    ret

.isdir:
    mov eax, [cp_saved_dir]
    mov [fat_dir], eax
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_cp_isdir
    call term_print
    ret

.toobig:
    mov eax, [cp_saved_dir]
    mov [fat_dir], eax
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_cp_toobig
    call term_print
    ret

.fail:
    mov eax, [cp_saved_dir]
    mov [fat_dir], eax
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_cp_fail
    cmp byte [cp_is_mv], 0
    je .f_msg
    mov esi, msg_mv_fail
.f_msg:
    call term_print
    ret

; ---------------------------------------------------------------------------
;  copy_str_n:esi → edi,最多 ecx 个字符,结尾补 0(edi 的缓冲区要够 +1)
; ---------------------------------------------------------------------------
copy_str_n:
    push eax
    push ecx
.copy:
    test ecx, ecx
    jz .end
    mov al, [esi]
    test al, al
    jz .end
    mov [edi], al
    inc esi
    inc edi
    dec ecx
    jmp .copy
.end:
    mov byte [edi], 0
    pop ecx
    pop eax
    ret

; ---------------------------------------------------------------------------
;  cp_update_dst:改名写成功后,把成功提示里的目标拼出来(只影响显示)
;    原输入 "DOCS/"      → "DOCS/NEW.TXT"
;    原输入 "OLD.TXT"    → "NEW.TXT"
;    原输入 "DOCS/OLD.TXT" → "DOCS/NEW.TXT"
;    结果放 cp_display_buf(128B),并改 [cp_dst_disp]。
; ---------------------------------------------------------------------------
cp_update_dst:
    push eax
    push ecx
    push edx
    push esi
    push ebx
    push edi
    mov edi, cp_display_buf
    lea edx, [edi + 127]                ; 最后一个字节留给结尾 0
    mov esi, dst_buf
    cmp byte [cp_dst_is_dir], 0
    je .file
    ; ---- 目标是目录:原样抄,末尾没 / 就补一个 ----
.dir_copy:
    mov al, [esi]
    test al, al
    jz .dir_end
    cmp edi, edx
    jae .done
    mov [edi], al
    inc edi
    inc esi
    jmp .dir_copy
.dir_end:
    cmp edi, cp_display_buf
    je .dir_slash                       ; 空目标(正常到不了)
    cmp byte [edi - 1], '/'
    je .dir_name
    cmp byte [edi - 1], 0x5C
    je .dir_name
.dir_slash:
    cmp edi, edx
    jae .done
    mov byte [edi], '/'
    inc edi
    jmp .dir_name
.file:
    ; ---- 目标是文件:只抄最后一个分隔符之前的前缀,再拼新名字 ----
    mov ebx, dst_buf                    ; ebx = 前缀抄到哪(默认一个字符都不抄)
.file_scan:
    mov al, [esi]
    test al, al
    jz .file_copy
    cmp al, '/'
    je .file_sep
    cmp al, 0x5C
    jne .file_next
.file_sep:
    lea ebx, [esi + 1]
.file_next:
    inc esi
    jmp .file_scan
.file_copy:
    mov esi, dst_buf
.fc_loop:
    cmp esi, ebx
    jae .file_name
    cmp edi, edx
    jae .done
    mov al, [esi]
    mov [edi], al
    inc esi
    inc edi
    jmp .fc_loop
.dir_name:
.file_name:
    mov esi, [cp_dst_last]              ; 最终名字(可能是 R 读进来的)
.fn_loop:
    mov al, [esi]
    test al, al
    jz .done
    cmp edi, edx
    jae .done
    mov [edi], al
    inc esi
    inc edi
    jmp .fn_loop
.done:
    mov byte [edi], 0
    mov dword [cp_dst_disp], cp_display_buf
    pop edi
    pop ebx
    pop esi
    pop edx
    pop ecx
    pop eax
    ret

; ---------------------------------------------------------------------------
;  arg_word:esi = 参数串 → CF=1(没词了);否则 eax = 词起点, ecx = 词长,
;  esi 前进到词后的空格或结尾。cp/mv 用它切两个参数。
; ---------------------------------------------------------------------------
arg_word:
    push edx
.skip:
    mov al, [esi]
    test al, al
    jz .none
    cmp al, ' '
    jne .start
    inc esi
    jmp .skip
.start:
    mov eax, esi
    xor ecx, ecx
.scan:
    mov dl, [esi]
    test dl, dl
    jz .end
    cmp dl, ' '
    je .end
    inc esi
    inc ecx
    jmp .scan
.end:
    pop edx
    clc
    ret
.none:
    pop edx
    stc
    ret

; ---------------------------------------------------------------------------
;  base_name:esi = 路径 → eax = 最后一段(文件名)的指针
; ---------------------------------------------------------------------------
base_name:
    push esi
    mov eax, esi
.loop:
    mov dl, [esi]
    test dl, dl
    jz .done
    cmp dl, '/'
    je .sep
    cmp dl, 0x5C
    je .sep
.cont:
    inc esi
    jmp .loop
.sep:
    lea eax, [esi + 1]
    jmp .cont
.done:
    pop esi
    ret

; ---------------------------------------------------------------------------
;  str_same_path:esi / edi 两条 0 结尾串 → eax = 1 相同 / 0 不同
; ---------------------------------------------------------------------------
str_same_path:
    push esi
    push edi
.loop:
    mov al, [esi]
    mov ah, [edi]
    cmp al, ah
    jne .no
    test al, al
    jz .yes
    inc esi
    inc edi
    jmp .loop
.yes:
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    pop edi
    pop esi
    ret

; ---------------------------------------------------------------------------
;  run <文件>:把程序读进 PROG_ADDR(暂存区)→ 再拷进**本线程自己的**镜像暂存区
;             → 建一套空的程序地址空间 → 切 CR3 跑 → 跑完把页全还给页池
;  名字不带点就自动补 .BIN(所以 run HELLO 和 run HELLO.BIN 一样)
;
;  ★ 现在程序是**按需分页**:文件读完先拷进页池里属于这条线程的暂存区(连续页),
;    程序第一次碰某一页时才从页池拿页、把那一页从自己的暂存区拷过去。
;    HELLO.BIN 这种小程序实际只拿走 1 页镜像,不再一上来就占 208 页(见 paging.asm)。
;    ★ 为什么要多这一步拷贝:PROG_ADDR(0x120000)是全系统共用的装载区,别的
;      shell 再 run 一个程序就会把它盖掉;而正在跑的程序可能还有没碰到的镜像页。
;      每条线程各留一份,按需分页才有正确的来源。
;
;  ★ 加载地址为什么是 0x120000 而不是看起来更顺眼的 0x300000:
;    完整字库是读到 0x200000 的,1.8 MB 一直铺到 0x3BE600 ——
;    0x300000 正好落在字库的**点阵数据中间**!程序一载入就把几个汉字的点阵改掉了
;    (实测被踩掉的是 U+BF11~U+BF16 六个谚文字,屏幕上那几个字会变成花屏)。
;    现在选 0x120000:上有 FILE_BUF(0x110000),下有字库(0x200000),
;    镜像窗口只有 384 KiB,程序再大就直接拒绝(见 PROG_MAX_SIZE;字库现在运行时
;    搬到恒等映射顶部了,这个静态上限只是保守值)。
; ---------------------------------------------------------------------------
; ===========================================================================
;  作业表(Phase B):shell 记住自己 fork 出去、还没收尸的后台/停止子进程
;    状态:0=空 1=Running 2=Stopped 3=Done(jobs 里显示一次后清掉);id 单调递增
;    表是全局的(4 条 shell 共享),上限 SH_JOBS;满了打印 "jobs: table full"。
;    后台进程读 tty 的策略见 kernel/jobctl.asm 的 jobctl_key_allowed(给 EOF)。
; ===========================================================================
; shell_job_add:登记作业。入:eax=pid, ebx=pgrp, esi=名字;出:eax=id,-1=表满
shell_job_add:
    pushad
    mov [jb_pid], eax
    mov [jb_pgrp], ebx
    mov [jb_name], esi
    xor ecx, ecx
.find:
    cmp ecx, SH_JOBS
    jae .full
    cmp dword [job_state + ecx*4], 0
    je .got
    inc ecx
    jmp .find
.got:
    mov [jb_slot], ecx
    mov eax, [job_next]
    mov [jb_id], eax
    inc dword [job_next]
    mov [job_id + ecx*4], eax
    mov eax, [jb_pid]
    mov [job_pid + ecx*4], eax
    mov eax, [jb_pgrp]
    mov [job_pgrp + ecx*4], eax
    mov dword [job_state + ecx*4], 1
    mov edi, ecx
    shl edi, 4
    add edi, job_name
    mov esi, [jb_name]
    mov ecx, 15
.name:
    mov al, [esi]
    test al, al
    jz .name_done
    mov [edi], al
    inc esi
    inc edi
    dec ecx
    jnz .name
.name_done:
    mov byte [edi], 0
    mov eax, [jb_id]
    mov [jb_ret], eax
    jmp .out
.full:
    mov dword [jb_ret], -1
.out:
    popad
    mov eax, [jb_ret]
    ret

; shell_job_find:按 id 找槽。入:eax=id;出:eax=槽号 / -1
shell_job_find:
    pushad
    mov [jb_id], eax
    xor ecx, ecx
.loop:
    cmp ecx, SH_JOBS
    jae .none
    cmp dword [job_state + ecx*4], 0
    je .next
    mov eax, [jb_id]
    cmp [job_id + ecx*4], eax
    jne .next
    mov [jb_ret], ecx
    jmp .out
.next:
    inc ecx
    jmp .loop
.none:
    mov dword [jb_ret], -1
.out:
    popad
    mov eax, [jb_ret]
    ret

; shell_job_last:最近一个作业(按 id 最大)的槽号。出:eax=槽号 / -1
shell_job_last:
    pushad
    mov dword [jb_ret], -1
    mov dword [jb_id], 0
    xor ecx, ecx
.loop:
    cmp ecx, SH_JOBS
    jae .out
    cmp dword [job_state + ecx*4], 0
    je .next
    mov eax, [job_id + ecx*4]
    cmp eax, [jb_id]
    jbe .next
    mov [jb_id], eax
    mov [jb_ret], ecx
.next:
    inc ecx
    jmp .loop
.out:
    popad
    mov eax, [jb_ret]
    ret

; shell_job_notify_prefix:按 [jb_slot] 打印 "[<id>]"
shell_job_notify_prefix:
    pushad
    mov al, COL_OK
    call term_set_color
    mov al, '['
    call term_putc
    mov ecx, [jb_slot]
    mov eax, [job_id + ecx*4]
    call term_print_dec
    mov al, ']'
    call term_putc
    popad
    ret

; shell_job_notify_done / _stopped:按 [jb_slot] 打印通知
shell_job_notify_done:
    pushad
    call shell_job_notify_prefix
    mov al, COL_HEADER
    call term_set_color
    mov esi, msg_job_done
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

shell_job_notify_stopped:
    pushad
    call shell_job_notify_prefix
    mov al, COL_HEADER
    call term_set_color
    mov esi, msg_job_stopped
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; shell_job_table_full:统一的 "jobs: table full" 报错
shell_job_table_full:
    pushad
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_jobs_full
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; shell_job_scan:提示符前扫一遍作业,收尸 + 通知(done / stopped)
shell_job_scan:
    pushad
    mov dword [jb_slot], 0
.loop:
    mov ecx, [jb_slot]
    cmp ecx, SH_JOBS
    jae .out
    mov eax, [job_state + ecx*4]
    test eax, eax
    jz .next
    cmp eax, 3
    je .next                            ; Done:留给 jobs 显示
    cmp eax, 2
    je .next                            ; 已经是 Stopped:不重复查/报
    mov eax, [job_pid + ecx*4]
    mov ebx, WT_WNOHANG | WT_WUNTRACED
    call process_wait2
    cmp eax, 0
    je .event
    cmp eax, -1
    jne .next
    ; 子进程已不在(被别的路径收掉了):静默清槽
    mov ecx, [jb_slot]
    mov dword [job_state + ecx*4], 0
    jmp .next
.event:
    mov ecx, [jb_slot]
    call process_wait_status_get
    cmp eax, 1
    je .stopped
    mov dword [job_state + ecx*4], 3    ; 3 = Done
    call shell_job_notify_done
    jmp .next
.stopped:
    mov dword [job_state + ecx*4], 2    ; 2 = Stopped
    call shell_job_notify_stopped
.next:
    inc dword [jb_slot]
    jmp .loop
.out:
    popad
    ret

; cmd_jobs:列出作业;Done 的显示一次后清掉
cmd_jobs:
    call shell_job_scan
    mov dword [jb_count], 0
    mov dword [jb_slot], 0
.count:
    mov ecx, [jb_slot]
    cmp ecx, SH_JOBS
    jae .count_done
    cmp dword [job_state + ecx*4], 0
    je .count_next
    inc dword [jb_count]
.count_next:
    inc dword [jb_slot]
    jmp .count
.count_done:
    cmp dword [jb_count], 0
    jne .list_start
    mov al, COL_NORMAL
    call term_set_color
    mov esi, msg_jobs_empty
    call term_print
    ret
.list_start:
    mov dword [jb_slot], 0
.list:
    mov ecx, [jb_slot]
    cmp ecx, SH_JOBS
    jae .out
    mov eax, [job_state + ecx*4]
    test eax, eax
    jz .next
    ; "[id] "
    mov al, COL_OK
    call term_set_color
    mov al, '['
    call term_putc
    mov ecx, [jb_slot]
    mov eax, [job_id + ecx*4]
    call term_print_dec
    mov al, ']'
    call term_putc
    mov al, ' '
    call term_putc
    ; 状态名
    mov al, COL_NORMAL
    call term_set_color
    mov ecx, [jb_slot]
    mov eax, [job_state + ecx*4]
    cmp eax, 1
    je .st_run
    cmp eax, 2
    je .st_stop
    mov esi, msg_job_state_done
    jmp .st_have
.st_run:
    mov esi, msg_job_state_run
    jmp .st_have
.st_stop:
    mov esi, msg_job_state_stop
.st_have:
    call term_print
    ; pid / pgrp / 名字
    mov esi, msg_jobs_pid
    call term_print
    mov ecx, [jb_slot]
    mov eax, [job_pid + ecx*4]
    call term_print_dec
    mov esi, msg_jobs_pgrp
    call term_print
    mov ecx, [jb_slot]
    mov eax, [job_pgrp + ecx*4]
    call term_print_dec
    mov esi, msg_jobs_gap
    call term_print
    mov ecx, [jb_slot]
    shl ecx, 4
    add ecx, job_name
    mov esi, ecx
    call term_print
    mov al, 10
    call term_putc
    ; Done 显示过一次就清掉
    mov ecx, [jb_slot]
    cmp dword [job_state + ecx*4], 3
    jne .next
    mov dword [job_state + ecx*4], 0
.next:
    inc dword [jb_slot]
    jmp .list
.out:
    mov al, COL_NORMAL
    call term_set_color
    ret

; shell_job_find_arg:从 [cmd_arg] 解析作业号(fg / fg %3 / fg 3;空=最近一个)
;   出:eax=槽号 / -1
shell_job_find_arg:
    pushad
    mov esi, [cmd_arg]
.skip:
    cmp byte [esi], ' '
    jne .pct
    inc esi
    jmp .skip
.pct:
    cmp byte [esi], '%'
    jne .digit
    inc esi
.digit:
    mov al, [esi]
    cmp al, '0'
    jb .empty
    cmp al, '9'
    ja .empty
    xor eax, eax
.parse:
    movzx edx, byte [esi]
    sub edx, '0'
    imul eax, eax, 10
    add eax, edx
    inc esi
    mov dl, [esi]
    cmp dl, '0'
    jb .got
    cmp dl, '9'
    ja .got
    jmp .parse
.got:
    call shell_job_find
    mov [jb_ret], eax
    jmp .out
.empty:
    call shell_job_last
    mov [jb_ret], eax
.out:
    popad
    mov eax, [jb_ret]
    ret

; cmd_fg:把(停住的)作业拉回前台:恢复、tty 前台交给它的进程组、等它
cmd_fg:
    call shell_job_find_arg
    cmp eax, -1
    jne .go
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_fg_nosuch
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    ret
.go:
    mov [jb_slot], eax
    mov ecx, eax
    cmp dword [job_state + ecx*4], 2
    jne .no_cont
    mov eax, [job_pid + ecx*4]
    mov ebx, 0x00040000                 ; super:cont:0
    call process_signal_send_kernel
.no_cont:
    mov ecx, [jb_slot]
    mov dword [job_state + ecx*4], 1    ; 1 = Running
    mov eax, [job_pgrp + ecx*4]
    call tty_setpgrp
.wait:
    mov ecx, [jb_slot]
    mov eax, [job_pid + ecx*4]
    mov ebx, WT_WUNTRACED
    call process_wait2
    mov ecx, [jb_slot]
    call process_wait_status_get
    cmp eax, 1
    je .stopped
    ; 退出:通知 done、清槽、前台还给 shell
    mov eax, SHELL_PGRP
    call tty_setpgrp
    mov ecx, [jb_slot]
    mov dword [job_state + ecx*4], 0
    call shell_job_notify_done
    ret
.stopped:
    mov dword [job_state + ecx*4], 2
    mov eax, SHELL_PGRP
    call tty_setpgrp
    call shell_job_notify_stopped
    ret

; cmd_bg:让停住的作业在后台继续
cmd_bg:
    call shell_job_find_arg
    cmp eax, -1
    jne .go
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_bg_nosuch
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    ret
.go:
    mov [jb_slot], eax
    mov ecx, eax
    cmp dword [job_state + ecx*4], 1
    je .running
    mov eax, [job_pid + ecx*4]
    mov ebx, 0x00040000                 ; super:cont:0
    call process_signal_send_kernel
    mov ecx, [jb_slot]
    mov dword [job_state + ecx*4], 1    ; 1 = Running
    call shell_job_notify_prefix
    mov al, ' '
    call term_putc
    mov ecx, [jb_slot]
    mov eax, [job_pid + ecx*4]
    call term_print_dec
    mov al, 10
    call term_putc
    ret
.running:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_bg_already
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    ret

; ===========================================================================
;  run <文件> [参数]:把程序作为**前台子进程**跑
;
;  Phase B 起,run 不再是"shell 线程自己 iret 进 ring3",而是:
;    1) shell 解析名字/参数(全局缓冲,loader_lock 串起来),先 stat 一遍;
;    2) 申请一页"作业载荷"(名字 + 参数),shell fork 一个内核线程(proc_exec_child2);
;    3) 子线程调 process_exec 读文件/建空间/进 ring3,shell 自己 wait;
;    4) 子进程退出时 process_exit → 唤醒父 shell;父 shell 按快照打印收摊信息
;       (文案与 Phase A 的 cmd_run.after_prog 完全一致,hd 回归照旧认)。
;
;  为什么这么改:程序跑在自己的进程里,^C/^Z/后台才杀得掉、停得住;shell 线程
;  在程序跑的时候也能继续响应(中断里转到别的 shell)。
;  名字不带点就自动补 .BIN(所以 run HELLO 和 run HELLO.BIN 一样)。
; ===========================================================================
cmd_run:
    cmp byte [fat_ok], 0
    je cmd_ls.nomount
    ; 程序里的文件接口是相对 **shell 的 cwd** 的:找程序时 fat_path 会 chdir,
    ; 先记下来,读完/校验完再还回去。
    mov eax, [fat_dir]
    mov [cmd_saved_dir], eax
    ; ---- 装载锁:解析/prog 名字校验/建 bundle/spawn 这一段用的都是全局缓冲 ----
    call loader_lock
    mov dword [run_background], 0
    ; ★ 这里**不能**调 strip_name(它会把第一个空格改 0,参数就没了)
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .usage_locked                   ; 光敲 run 就说说程序怎么写
    mov dword [PROG_ARG_ADDR], 0
    mov byte [PROG_ARG_STR], 0
    ; 名字抄进 name_buf(到空格/结尾停),顺便看有没有带 '.'
    mov edi, name_buf
    xor ecx, ecx
    xor edx, edx
.cpy:
    lodsb
    test al, al
    jz .copied
    cmp al, ' '
    je .args
    cmp al, '.'
    jne .cpy_store
    mov edx, 1
.cpy_store:
    mov [edi], al
    inc edi
    inc ecx
    cmp ecx, 60
    jb .cpy
    mov byte [edi], 0
    jmp .copied
.args:
    ; 名字到空格为止,后面是给程序的参数
    mov byte [edi], 0
    push edx
    push edi
.skip_sp:
    cmp byte [esi], ' '
    jne .copy_args
    inc esi
    jmp .skip_sp
.copy_args:
    mov edi, PROG_ARG_STR
    mov ecx, PROG_ARG_MAX - 1
.loop_args:
    lodsb
    test al, al
    jz .args_done
    mov [edi], al
    inc edi
    dec ecx
    jnz .loop_args
.args_done:
    mov byte [edi], 0
    mov dword [PROG_ARG_ADDR], 'JARG'
    pop edi
    pop edx
.copied:
    test edx, edx
    jnz .have_name
    ; 没写扩展名就补 .BIN
    mov byte [edi], '.'
    mov byte [edi + 1], 'B'
    mov byte [edi + 2], 'I'
    mov byte [edi + 3], 'N'
    mov byte [edi + 4], 0
.have_name:
    ; ---- 参数末尾的 '&' = 后台作业(POSIX shell 的 & 一个意思) ----
    mov esi, PROG_ARG_STR
    xor ecx, ecx
.bg_len:
    cmp byte [esi + ecx], 0
    je .bg_trim
    inc ecx
    jmp .bg_len
.bg_trim:
    test ecx, ecx
    jz .bg_done
    dec ecx
.bg_trim2:
    cmp byte [esi + ecx], ' '
    jne .bg_last
    mov byte [esi + ecx], 0
    test ecx, ecx
    jz .bg_done
    dec ecx
    jmp .bg_trim2
.bg_last:
    cmp byte [esi + ecx], '&'
    jne .bg_done
    mov dword [run_background], 1
    mov byte [esi + ecx], 0
    test ecx, ecx
    jz .bg_done
.bg_trim3:
    dec ecx
    cmp byte [esi + ecx], ' '
    jne .bg_done
    mov byte [esi + ecx], 0
    test ecx, ecx
    jnz .bg_trim3
.bg_done:
    ; ---- 先校验一遍(只 stat,不读文件):找不到/太大还是老的文案 ----
    call fs_lock
    call run_lookup                    ; eax = 大小,-1 = 没找到
    push eax                           ; run_restore_dir/fs_unlock 会踩 eax,先存
    call run_restore_dir
    call fs_unlock
    pop eax
    cmp eax, -1
    je .notfound
    cmp eax, (SPACE_IMG_PAGES - 1) * 4096
    ja .toobig
    mov [run_prog_size], eax
    ; ---- 作业载荷:一页,偏移 0 = 名字(≤63B),偏移 64 = 参数(≤2048B) ----
    mov ecx, 1                          ; ★ pmem_alloc_pages 的页数在 ecx(这里曾误写 eax,按残留 ecx 分配,泄漏 53 页)
    call pmem_alloc_pages
    test eax, eax
    jz .nomem
    mov [run_bundle], eax
    ; 名字
    mov esi, name_buf
    mov edi, eax
.bn_copy:
    lodsb
    stosb
    test al, al
    jz .bn_done
    mov ecx, [run_bundle]
    add ecx, 62
    cmp edi, ecx
    jb .bn_copy
    mov byte [edi], 0
    mov byte [edi + 1], 0
.bn_done:
    ; 参数
    mov edi, [run_bundle]
    add edi, 64
    mov esi, PROG_ARG_STR
    mov ecx, PROG_ARG_MAX - 1
.ar_copy:
    lodsb
    stosb
    test al, al
    jz .ar_done
    dec ecx
    jnz .ar_copy
    mov byte [edi], 0
.ar_done:
    ; ---- cli:spawn 子线程 + 挂载荷/进程组,别让子进程先跑起来 ----
    pushfd
    cli
    mov eax, proc_exec_child2
    mov ebx, nm_child
    call process_spawn_kernel
    jc .spawn_fail
    ; process_spawn_kernel 返回的是**槽号**(TCB 下标),pid = 槽号 + 1
    mov [run_slot], eax
    mov edx, eax
    imul edx, TCB_SIZE
    add edx, tcb_table
    ; 作业载荷(名字+参数)
    mov ecx, [run_bundle]
    mov [edx + TCB_EXECBUF], ecx
    ; pid 才是 shell/进程表/进程组认的数
    mov ecx, eax
    inc ecx
    mov [run_child], ecx
    ; 建新进程组(组长 = 子进程自己)、同会话
    mov [edx + TCB_PGRP], ecx
    mov dword [edx + TCB_SID], SHELL_SID
    popfd
    call loader_unlock
    ; ---- 后台作业(POSIX 的 run X &):登记作业表,立刻回提示符 ----
    ;   管道里的 run 不走后台(pipe_active != 0 时一律按前台顺序跑)。
    cmp dword [pipe_active], 0
    jne .fg_start
    cmp dword [run_background], 0
    je .fg_start
    mov eax, [run_child]
    mov ebx, [run_child]
    mov esi, name_buf
    call shell_job_add
    cmp eax, -1
    je .bg_full
    mov [job_added], eax
    mov al, COL_OK
    call term_set_color
    mov al, '['
    call term_putc
    mov eax, [job_added]
    call term_print_dec
    mov esi, msg_bg_sep
    call term_print
    mov eax, [run_child]
    call term_print_dec
    mov al, 10
    call term_putc
    mov al, COL_NORMAL
    call term_set_color
    ret
.bg_full:
    ; 作业表满:把刚起的作业杀掉,报错回提示符
    mov eax, [run_child]
    mov ebx, 0x00010000                 ; super:kill:0
    call process_signal_send_kernel
    call shell_job_table_full
    ret
    ; ---- 前台作业:tty 认它,shell 等它(退出 / 被信号停住) ----
.fg_start:
    mov eax, [run_child]
    call tty_setpgrp
.wait_loop:
    mov eax, [run_child]
    mov ebx, WT_WUNTRACED
    call process_wait2
    call process_wait_status_get
    cmp eax, 1
    jne .wait_done
    ; ---- 被 ^Z 停住:登记为 Stopped 作业,前台还给 shell,回提示符 ----
    mov eax, SHELL_PGRP
    call tty_setpgrp
    mov eax, [run_child]
    mov ebx, [run_child]
    mov esi, name_buf
    call shell_job_add
    cmp eax, -1
    je .stopped_full
    mov [job_added], eax
    mov ecx, eax
    mov dword [job_state + ecx*4], 2     ; 2 = Stopped
    mov [jb_slot], ecx
    call shell_job_notify_stopped
    ret
.stopped_full:
    ; 作业表满:恢复它再杀掉,别把 shell 挂住
    call shell_job_table_full
    mov eax, [run_child]
    mov ebx, 0x00040000                 ; super:cont:0
    call process_signal_send_kernel
    mov eax, [run_child]
    mov ebx, 0x00010000                 ; super:kill:0
    call process_signal_send_kernel
    jmp .wait_loop
.wait_done:
    ; 前台组还给 shell
    mov eax, SHELL_PGRP
    call tty_setpgrp
    ; 收尸统计快照到本 shell 的局部(现在是**当前线程 TCB** 的字段,线程私有;
    ; 别的 shell 的 wait 盖不掉 —— Phase D wait-race)
    push edi
    lea edi, [run_last_freed]
    call process_last_snapshot
    pop edi
    jmp cmd_run_after_prog
.spawn_fail:
    popfd
    call run_free_bundle
    jmp .nomem
.notfound:
    call loader_unlock
    call shell_msg_nofile
    ret
.toobig:
    call loader_unlock
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_prog_toobig
    call term_print
    ret
.nomem:
    call loader_unlock
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_space_nomem
    call term_print
    ret
.usage_locked:
    call loader_unlock
.usage:
    mov al, COL_NORMAL
    call term_set_color
    mov esi, api_usage
    call term_print
    ret

; run_lookup:按 name_buf 找程序(先原路径,再 BIN/ 兜底),返回 eax = 文件大小 / -1
;   进来时已经拿着 fs_lock;fat_dir 可能被改,调用方用 run_restore_dir 还原。
run_lookup:
    mov dword [run_try_bin], 0
.try_path:
    mov esi, name_buf
    cmp dword [run_try_bin], 0
    je .resolve
    mov dword [fat_dir], 0
    mov esi, name_buf
    mov edi, run_path_buf
    mov al, 'B'
    stosb
    mov al, 'I'
    stosb
    mov al, 'N'
    stosb
    mov al, '/'
    stosb
    mov ecx, 63
.copy_alt:
    lodsb
    stosb
    test al, al
    jz .alt_ready
    dec ecx
    jnz .copy_alt
    mov byte [edi], 0
.alt_ready:
    mov esi, run_path_buf
.resolve:
    call fat_path
    jc .retry_bin
    mov [prog_name_ptr], eax
    mov esi, eax
    call fat_stat
    cmp eax, -1
    je .retry_bin
    ret
.retry_bin:
    cmp dword [run_try_bin], 0
    jne .missing
    mov dword [run_try_bin], 1
    jmp .try_path
.missing:
    mov eax, -1
    ret

; run_restore_dir:把 fat_dir 还给 shell 的 cwd
run_restore_dir:
    mov eax, [cmd_saved_dir]
    mov [fat_dir], eax
    ret

; run_free_bundle:释放作业载荷页(只在 spawn 失败等路上用;正常时子进程 exec 后释放)
run_free_bundle:
    mov eax, [run_bundle]
    test eax, eax
    jz .out
    mov ecx, 1
    call pmem_free_pages
    mov dword [run_bundle], 0
.out:
    ret

; ===========================================================================
;  .after_prog:前台作业跑完/被杀之后的收摊信息
;  这些数字都是 process_wait2 在收尸前从子进程 TCB 上快照下来的(proc_last_*),
;  格式与 Phase A 的 cmd_run.after_prog 逐字一致(test-hd-font/test-hd32 认它们)。
; ===========================================================================
.after_prog:
cmd_run_after_prog:
    cmp dword [pipe_active], 0
    jne .ap_quiet
    mov al, 10
    call term_putc
.ap_quiet:
    cmp dword [pipe_active], 0
    jne .ap_quiet2
    mov al, COL_OK
    mov esi, msg_prog_done
    cmp dword [run_last_runstat], 0
    je .done_msg
    mov al, COL_ERR
    mov esi, msg_prog_killed
.done_msg:
    call term_set_color
    call term_print
    mov al, COL_OK
    call term_set_color
    mov esi, msg_space_gone
    call term_print
    mov eax, [run_last_freed]
    call term_print_dec
    mov esi, msg_space_back
    call term_print
    mov al, 10
    call term_putc
    ; ---- 按需分页的账 ----
    mov al, COL_HEADER
    call term_set_color
    mov esi, msg_demand
    call term_print
    mov eax, [run_last_pfrun]
    call term_print_dec
    mov esi, msg_demand_split
    call term_print
    mov eax, [run_last_pfimg]
    call term_print_dec
    mov esi, msg_demand_and
    call term_print
    mov eax, [run_last_pfheap]
    call term_print_dec
    mov esi, msg_demand_first
    call term_print
    mov eax, [run_last_firstpa]
    call term_print_hex
    mov al, 10
    call term_putc
    mov al, COL_NORMAL
    call term_set_color
.ap_quiet2:
    mov eax, EV_PROG_EXIT
    mov ebx, [run_last_pfrun]
    call evt_log
    ret

; ---------------------------------------------------------------------------
;  loader_lock / loader_unlock:把"装载一个程序"这一段串起来
;  PROG_ADDR 暂存区、PROG_ARG_STR、name_buf、prog_size 还是全局的 —— 两条
;  shell 同时 run 会把对方的文件/参数踩掉。注意这不是"只许一个程序跑":
;  iret 进 ring 3 之前就放锁,程序本身照样并行。
;  等锁用 hlt:让出 CPU,别的线程继续跑(单核上自旋只会白烧)。
; ---------------------------------------------------------------------------
loader_lock:
    mov al, 1
.retry:
    xchg byte [loader_busy], al         ; xchg 带 lock 前缀,单字节也原子
    test al, al
    jz .got
    hlt                                 ; 等下一次中断;醒来再试
    mov al, 1
    jmp .retry
.got:
    ret

loader_unlock:
    mov byte [loader_busy], 0
    ret

; strip_name:把 [cmd_arg] 尾巴上的空格改成 0(顺便去掉换行)
strip_name:
    push eax
    push esi
    mov esi, [cmd_arg]
.next:
    mov al, [esi]
    test al, al
    jz .done
    cmp al, ' '
    je .cut
    inc esi
    jmp .next
.cut:
    mov byte [esi], 0
.done:
    pop esi
    pop eax
    ret

; strlen:esi → eax(不含结尾 0)
strlen:
    push esi
    xor eax, eax
.loop:
    cmp byte [esi], 0
    je .done
    inc esi
    inc eax
    jmp .loop
.done:
    pop esi
    ret

cmd_echo:
    mov esi, [cmd_arg]
    call term_print
    mov al, 10
    call term_putc
    ret

cmd_clear:
    call term_clear
    ret

cmd_info:
    mov esi, msg_info_head
    call term_print

    ; ---- 读盘方式 / 内核区 ----
    mov esi, msg_info_disk
    call term_print
    cmp dword [boot_mode], 0
    je .chs
    mov esi, msg_disk_lba
    jmp .d1
.chs:
    mov esi, msg_disk_chs
.d1:
    call term_print

    mov esi, msg_info_kernel
    call term_print
    mov eax, kmain
    call term_print_hex
    ; 内核区大小/起始 LBA 都从 BOOTINFO 来(boot_sectors/boot_lba 是 kmain 抄的)——
    ; 这里以前写死 "+32 KiB (64 sectors)",KERNEL_SECTS 改成 256 以后就一直显示错数字。
    mov esi, msg_info_kernel_plus
    call term_print
    mov eax, [boot_sectors]
    shr eax, 1                          ; 扇区 × 512 B ÷ 1024 = KiB
    call term_print_dec
    mov esi, msg_info_kernel_kib
    call term_print
    mov eax, [boot_sectors]
    call term_print_dec
    mov esi, msg_info_kernel_sect
    call term_print
    mov eax, [boot_lba]
    call term_print_dec
    mov esi, msg_info_kernel_end
    call term_print

    ; ---- 控制寄存器 ----
    mov esi, msg_info_cr0
    call term_print
    mov eax, cr0
    call term_print_hex
    mov esi, msg_info_cr3
    call term_print
    mov eax, cr3
    call term_print_hex
    mov al, 10
    call term_putc

    mov esi, msg_info_cr2
    call term_print
    mov eax, cr2
    call term_print_hex
    mov esi, msg_info_cr4
    call term_print
    mov eax, cr4
    call term_print_hex
    mov al, 10
    call term_putc

    ; ---- IDT 的基址和限长(sidt 把它写到内存里)----
    sidt [idtr_buf]
    mov esi, msg_info_idt
    call term_print
    mov eax, [idtr_buf + 2]               ; 基址
    call term_print_hex
    mov esi, msg_info_idt2
    call term_print
    movzx eax, word [idtr_buf]            ; 限长
    call term_print_hex
    mov esi, msg_info_idt3
    call term_print

    ; ---- 段寄存器 ----
    mov esi, msg_info_seg
    call term_print
    xor eax, eax
    mov ax, cs
    call term_print_hex
    mov esi, msg_info_seg2
    call term_print
    mov ax, ds
    movzx eax, ax
    call term_print_hex
    mov esi, msg_info_seg3
    call term_print

    ; ---- 页表 ----
    mov esi, msg_info_page
    call term_print
    ret

cmd_page:
    mov esi, [cmd_arg]
    call parse_hex                        ; eax = 地址,CF=1 表示没解析出
    jnc .ok
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_page_usage
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    ret
.ok:
    mov [page_va], eax
    mov esi, msg_page_va
    call term_print
    mov eax, [page_va]
    call term_print_hex
    mov al, 10
    call term_putc

    ; ---- 第一级:页目录 ----
    mov eax, [page_va]
    shr eax, 22                           ; 页目录索引(高 10 位)
    and eax, 0x3FF
    mov [page_pde_idx], eax
    mov esi, msg_page_pde
    call term_print
    call term_print_hex
    mov esi, msg_page_lbracket
    call term_print
    call term_print_dec
    mov esi, msg_page_rbracket
    call term_print
    mov esi, msg_page_equals
    call term_print

    mov ebx, cr3                          ; 页目录的物理地址
    mov eax, [page_pde_idx]
    mov eax, [ebx + eax * 4]              ; PDE
    mov [page_pde], eax
    call term_print_hex
    test eax, 1                           ; bit0 P
    jz .no_pde
    mov esi, msg_page_present
    call term_print
    test eax, 2
    jz .pde_ro
    mov esi, msg_page_writable
    jmp .pde_flags_done
.pde_ro:
    mov esi, msg_page_readonly
.pde_flags_done:
    call term_print
    mov al, 10
    call term_putc

    ; ---- 第二级:页表 ----
    mov eax, [page_pde]
    and eax, 0xFFFFF000                   ; 页表物理地址
    mov ebx, eax
    mov eax, [page_va]
    shr eax, 12
    and eax, 0x3FF                        ; 页表索引(中间 10 位)
    mov [page_pte_idx], eax
    mov esi, msg_page_pte
    call term_print
    call term_print_hex
    mov esi, msg_page_lbracket
    call term_print
    call term_print_dec
    mov esi, msg_page_rbracket
    call term_print
    mov esi, msg_page_equals
    call term_print
    mov eax, [page_pte_idx]
    mov eax, [ebx + eax * 4]              ; PTE
    call term_print_hex
    test eax, 1
    jz .no_pte
    mov esi, msg_page_present
    call term_print
    mov al, 10
    call term_putc

    ; ---- 翻译结果:物理地址 ----
    and eax, 0xFFFFF000
    mov ebx, [page_va]
    and ebx, 0xFFF                        ; 页内偏移(低 12 位)
    add eax, ebx
    mov esi, msg_page_phys
    call term_print
    call term_print_hex
    mov al, 10
    call term_putc
    ret

.no_pde:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_page_npde
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    ret
.no_pte:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_page_npte
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    ret

; ---------------------------------------------------------------------------
;  pmem:看一眼物理页池(位图分配器,细节在 kernel/pmem.asm)
; ---------------------------------------------------------------------------
cmd_pmem:
    mov esi, msg_pmem_head
    call term_print
    mov esi, msg_pmem_pool
    call term_print
    mov eax, [pmem_start]
    call term_print_hex
    mov esi, msg_pmem_dash
    call term_print
    mov eax, [pmem_end]
    call term_print_hex
    mov esi, msg_pmem_lparen
    call term_print
    mov eax, [pmem_end]
    sub eax, [pmem_start]
    shr eax, 20
    call term_print_dec
    mov esi, msg_pmem_mib
    call term_print

    mov esi, msg_pmem_total
    call term_print
    mov eax, [pmem_total]
    call term_print_dec
    mov esi, msg_pmem_pages
    call term_print

    mov esi, msg_pmem_used
    call term_print
    mov eax, [pmem_alloced]
    call term_print_dec
    mov esi, msg_pmem_free_lbl
    call term_print
    mov eax, [pmem_free_count]
    call term_print_dec
    mov esi, msg_pmem_pages_end
    call term_print

    mov esi, msg_pmem_hi
    call term_print
    mov eax, [pmem_hi]
    call term_print_hex
    mov esi, msg_pmem_bitmap
    call term_print
    mov eax, PMEM_BITMAP
    call term_print_hex
    mov al, 10
    call term_putc
    ret

; ---------------------------------------------------------------------------
;  meminfo:物理页池 + swap 的全景(Phase C 新增;测试也认这一行)
; ---------------------------------------------------------------------------
cmd_meminfo:
    mov esi, msg_meminfo_head
    call term_print
    mov esi, msg_meminfo_pool
    call term_print
    mov eax, [pmem_total]
    call term_print_dec
    mov esi, msg_meminfo_total
    call term_print
    mov eax, [pmem_free_count]
    call term_print_dec
    mov esi, msg_meminfo_free
    call term_print
    mov esi, msg_meminfo_swap
    call term_print
    mov eax, [swap_slots_total]
    call term_print_dec
    mov esi, msg_meminfo_slots
    call term_print
    mov eax, [swap_slots_used]
    call term_print_dec
    mov esi, msg_meminfo_used
    call term_print
    mov esi, msg_meminfo_io
    call term_print
    mov eax, [swap_out_count]
    call term_print_dec
    mov esi, msg_meminfo_out
    call term_print
    mov eax, [swap_in_count]
    call term_print_dec
    mov esi, msg_meminfo_in
    call term_print
    ret

; ---------------------------------------------------------------------------
;  swap:swap 区状态(Phase C;--swap 测试读这一行)
; ---------------------------------------------------------------------------
cmd_swap:
    mov esi, msg_swap_head
    call term_print
    cmp dword [swap_enabled], 0
    jne .on
    mov esi, msg_swap_off
    call term_print
    ret
.on:
    ; 单行输出方便 --swap 测试断言:swap: enabled total=4096 used=0 out=0 in=0
    mov esi, msg_swap_on
    call term_print
    mov eax, [swap_slots_total]
    call term_print_dec
    mov esi, msg_swap_used_lbl
    call term_print
    mov eax, [swap_slots_used]
    call term_print_dec
    mov esi, msg_swap_out_lbl
    call term_print
    mov eax, [swap_out_count]
    call term_print_dec
    mov esi, msg_swap_in_lbl
    call term_print
    mov eax, [swap_in_count]
    call term_print_dec
    mov esi, msg_swap_end
    call term_print
    ret

; ---------------------------------------------------------------------------
;  pmap <va>:从页池拿一页映到虚拟地址 va —— 页表不存在就现建一张(动态建表)
; ---------------------------------------------------------------------------
cmd_pmap:
    mov esi, [cmd_arg]
    call parse_hex
    jnc .ok
    mov esi, msg_pmap_usage
    jmp .err
.ok:
    test eax, 0xFFF                     ; 得 4 KiB 对齐
    jnz .bad
    mov [pmap_va], eax
    call pmem_alloc
    test eax, eax
    jz .bad                              ; 页池空了
    mov [pmap_pa], eax
    mov ebx, eax
    mov eax, [pmap_va]
    mov ecx, PAGE_P | PAGE_RW
    call paging_map
    jc .bad
    mov esi, msg_pmap_head
    call term_print
    mov eax, [pmap_va]
    call term_print_hex
    mov esi, msg_pmap_arrow
    call term_print
    mov eax, [pmap_pa]
    call term_print_hex
    mov esi, msg_pmap_ok
    call term_print
    ret
.bad:
    mov esi, msg_pmap_bad
.err:
    mov al, COL_ERR
    call term_set_color
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    ret

; ---------------------------------------------------------------------------
;  pumap <va>:解掉映射,把那页还回页池(对 pmap 用)
; ---------------------------------------------------------------------------
cmd_pumap:
    mov esi, [cmd_arg]
    call parse_hex
    jnc .ok
    mov esi, msg_pumap_usage
    jmp .err
.ok:
    call paging_unmap                   ; eax = 原来映到的物理地址(0 = 没映)
    test eax, eax
    jz .none
    mov [pmap_pa], eax
    call pmem_free                      ; 还给页池(不是池里的会被拒,无所谓)
    mov esi, msg_pumap_head
    call term_print
    mov eax, [pmap_pa]
    call term_print_hex
    mov esi, msg_pumap_done
    call term_print
    ret
.none:
    mov esi, msg_pumap_none
.err:
    mov al, COL_ERR
    call term_set_color
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    ret

; ---------------------------------------------------------------------------
;  ptest:动态建表 + 页池的自动测试(跑完自己收拾干净,不留泄漏)
;    1. 记下页池空闲页数
;    2. 分配两页,映到 16 MiB 处 —— 那里本来连页表都没有,必须现建
;    3. 通过**虚拟地址**写,通过**物理地址**读:是同一个页才读得到
;    4. 解映射 + 归还,空闲页数必须回到开头(顺带验证页表被回收)
; ---------------------------------------------------------------------------
PTEST_VA    equ 0x01000000             ; 16 MiB:恒等映射之外,页目录第 4 项本来是空的
PTEST_MAGIC  equ 0x5A5A1234            ; 写进去的标记值
PTEST_MAGIC2 equ 0xC3C3ABCD

cmd_ptest:
    mov esi, msg_ptest_head
    call term_print
    mov eax, [pmem_free_count]
    mov [ptest_free0], eax
    mov esi, msg_ptest_free0
    call term_print
    call term_print_dec
    mov al, 10
    call term_putc

    ; ---- 1) 从页池拿两页 ----
    call pmem_alloc
    test eax, eax
    jz .fail_alloc
    mov [ptest_pa0], eax
    call pmem_alloc
    test eax, eax
    jz .fail_alloc
    mov [ptest_pa1], eax
    mov esi, msg_ptest_alloc
    call term_print
    mov eax, [ptest_pa0]
    call term_print_hex
    mov al, ' '
    call term_putc
    mov eax, [ptest_pa1]
    call term_print_hex
    mov al, 10
    call term_putc

    ; ---- 2) 映射到虚拟 16 MiB(页表要现建)----
    mov eax, PTEST_VA
    mov ebx, [ptest_pa0]
    mov ecx, PAGE_P | PAGE_RW
    call paging_map
    jc .fail_map
    mov eax, PTEST_VA + 4096
    mov ebx, [ptest_pa1]
    mov ecx, PAGE_P | PAGE_RW
    call paging_map
    jc .fail_map
    mov esi, msg_ptest_map
    call term_print

    ; ---- 3) 虚拟地址写 → 物理地址读 ----
    mov eax, PTEST_VA
    mov ebx, PTEST_MAGIC
    mov [eax], ebx
    mov eax, [ptest_pa0]
    mov eax, [eax]
    cmp eax, PTEST_MAGIC
    jne .fail_rw
    mov eax, PTEST_VA + 4096
    mov ebx, PTEST_MAGIC2
    mov [eax], ebx
    mov eax, [ptest_pa1]
    mov eax, [eax]
    cmp eax, PTEST_MAGIC2
    jne .fail_rw
    mov esi, msg_ptest_rw
    call term_print

    ; ---- 4) translate 对得上,而且虚拟 != 物理 ----
    mov eax, PTEST_VA
    call paging_translate
    cmp eax, [ptest_pa0]
    jne .fail_tr
    mov esi, msg_ptest_xlate
    call term_print
    mov eax, PTEST_VA
    call term_print_hex
    mov esi, msg_ptest_arrow
    call term_print
    mov eax, [ptest_pa0]
    call term_print_hex
    mov esi, msg_ptest_ne
    call term_print

    ; ---- 5) 收拾干净 ----
    mov eax, PTEST_VA
    call paging_unmap
    call pmem_free                       ; unmap 返回的旧物理地址就在 eax 里
    mov eax, PTEST_VA + 4096
    call paging_unmap
    call pmem_free
    mov esi, msg_ptest_free1
    call term_print
    mov eax, [pmem_free_count]
    call term_print_dec
    mov esi, msg_ptest_slash
    call term_print
    mov eax, [ptest_free0]
    call term_print_dec
    mov esi, msg_ptest_pages
    call term_print
    mov eax, [pmem_free_count]
    cmp eax, [ptest_free0]
    jne .fail_leak
    mov eax, PTEST_VA                    ; 解映射之后不该再能翻译出来
    call paging_translate
    test eax, eax
    jnz .fail_leak

    mov al, COL_OK
    call term_set_color
    mov esi, msg_ptest_pass
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    ret

.fail_alloc:
    mov esi, msg_ptest_fail_alloc
    jmp .err
.fail_map:
    mov esi, msg_ptest_fail_map
    jmp .err
.fail_rw:
    mov esi, msg_ptest_fail_rw
    jmp .err
.fail_tr:
    mov esi, msg_ptest_fail_tr
    jmp .err
.fail_leak:
    mov esi, msg_ptest_fail_leak
.err:
    push esi
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_ptest_fail_pre
    call term_print
    pop esi
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    ret

; 故意踩没映射的地址 → 14 号页错误,panic 屏里会打出 CR2
cmd_fault:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_fault
    call term_print
    mov eax, [0x20000000]                 ; 512 MiB:恒等映射(封顶 256 MiB)之外,页目录里没这一项
    ret                                   ; 走不到这里

; 重启:传统做法是让 8042 键盘控制器拉复位线(0xFE)
cmd_reboot:
    mov esi, msg_reboot
    call term_print
    mov al, 0xFE
    out 0x64, al
    ; 万一 8042 不理我们,就三重故障自杀:空 IDT + 故意中断
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_reboot_fail
    call term_print
    cli
    lidt [empty_idt]
    int 0x20
    hlt                                   ; 真到这儿就只能拔电了

; ---------------------------------------------------------------------------
;  cmd_uptime:开机以来过了多久 —— 数的是 PIT 的心跳(tick),不是墙钟
; ---------------------------------------------------------------------------
cmd_uptime:
    call pit_get_ticks                    ; eax = tick 数
    mov ebx, eax                          ; 留着待会儿还要再打一遍
    xor edx, edx
    mov ecx, TICK_HZ
    div ecx                               ; eax = 秒,edx = 不到一秒的零头
    mov esi, msg_uptime_1
    call term_print
    call term_print_dec                   ; 秒数
    mov esi, msg_uptime_2
    call term_print
    mov eax, ebx
    call term_print_dec                   ; tick 数(100 Hz:一秒一百个)
    mov esi, msg_uptime_3
    call term_print
    ret

; ---------------------------------------------------------------------------
;  cmd_date:读 CMOS 时钟 —— 日期 / 时间 / 星期
;  和 uptime 不是一回事:uptime 数的是"开机后过了多久",date 读的是"现在几点"
;     date          完整:YYYY-MM-DD HH:MM:SS 星期X + 一行当前模式
;     date ymd      2026-10-07
;     date mdy      10/07/2026(月/日/年)
;     date dmy      07/10/2026(日/月/年)
;     date time     11:00:24
; ---------------------------------------------------------------------------
cmd_date:
    call rtc_get
    mov esi, [cmd_arg]
    call strip_name                       ; 参数去尾空格(顺手把换行干掉)
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .full                              ; 裸 date:老样子

    ; 量一下这个词多长,喂给 str_eq
    mov edi, esi
    xor ecx, ecx
.len:
    cmp byte [edi], 0
    je .len_done
    inc edi
    inc ecx
    jmp .len
.len_done:
    mov edx, n_fmt_ymd
    call str_eq
    test eax, eax
    jnz .ymd
    mov esi, [cmd_arg]
    mov edx, n_fmt_mdy
    call str_eq
    test eax, eax
    jnz .mdy
    mov esi, [cmd_arg]
    mov edx, n_fmt_dmy
    call str_eq
    test eax, eax
    jnz .dmy
    mov esi, [cmd_arg]
    mov edx, n_fmt_time
    call str_eq
    test eax, eax
    jnz .time
    jmp .usage

.ymd:
    call rtc_print_ymd
    jmp .newline
.mdy:
    call rtc_print_mdy
    jmp .newline
.dmy:
    call rtc_print_dmy
    jmp .newline
.time:
    call rtc_print_hms
.newline:
    mov al, 10
    call term_putc
    ret

.full:
    call rtc_print_time
    call rtc_print_state
    ret

.usage:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_date_usage
    call term_print
    mov esi, [cmd_arg]
    call term_print
    mov esi, msg_date_usage_end
    call term_print
    mov al, 10
    call term_putc
    mov al, COL_NORMAL
    call term_set_color
    ret

; ---------------------------------------------------------------------------
;  cmd_sleep:睡 <秒> —— 等 PIT 的 tick,期间 hlt,不烧 CPU
;  上限 3600 秒:玩具归玩具,别让人一条命令把机器睡死过去
; ---------------------------------------------------------------------------
cmd_sleep:
    call parse_dec
    jc .usage
    cmp eax, 3600
    ja .too_long
    mov ecx, TICK_HZ
    mul ecx                               ; eax = 要等几个 tick
    mov [sleep_want], eax
    call pit_get_ticks
    mov [sleep_from], eax
    mov ecx, [sleep_want]
    call pit_wait_ticks
    call pit_get_ticks
    sub eax, [sleep_from]                 ; 实际等了几个 tick
    mov ebx, eax
    mov esi, msg_sleep_done
    call term_print
    mov eax, [sleep_want]
    xor edx, edx
    mov ecx, TICK_HZ
    div ecx                               ; 要的秒数
    call term_print_dec
    mov esi, msg_sleep_mid
    call term_print
    mov eax, ebx
    call term_print_dec                   ; 实际 tick 数(通常会多 0~1 个:hlt 的边界)
    mov esi, msg_sleep_tail
    call term_print
    ret
.usage:
    mov esi, msg_sleep_usage
    call term_print
    ret
.too_long:
    mov esi, msg_sleep_long
    call term_print
    ret

; ---------------------------------------------------------------------------
;  cmd_ps:列出所有线程(0 号是 shell 自己)
;  数字直接读调度器的 TCB:ticks = 它一共拿到过几个 tick,runs = 被调度上去过
;  几次 —— 两个都在涨,就说明这个线程真的在跑(不只是"存在")。
;  循环下标放在内存里:term_print / term_print_dec 会碰寄存器,不能指望 edi 活下来。
; ---------------------------------------------------------------------------
cmd_ps:
    pushad
    mov al, COL_HEADER
    call term_set_color
    mov esi, msg_ps_head
    call term_print
    mov eax, [sched_live]
    call term_print_dec
    mov esi, msg_ps_head2
    call term_print
    mov eax, SCHED_MAX
    call term_print_dec
    mov esi, msg_ps_head3
    call term_print
    mov eax, [sched_ticks]
    call term_print_dec
    mov esi, msg_ps_head4
    call term_print
    mov al, COL_NORMAL
    call term_set_color

    mov dword [ps_i], 0
.next:
    mov eax, [ps_i]
    cmp eax, SCHED_MAX
    jae .done
    imul eax, TCB_SIZE
    add eax, tcb_table
    mov edx, eax
    cmp dword [edx + TCB_STATE], ST_EMPTY
    je .skip

    ; ---- pid ----
    mov esi, msg_ps_pid
    call term_print
    mov eax, [ps_i]
    inc eax
    call term_print_dec
    ; ---- 父 pid ----
    mov esi, msg_ps_ppid
    call term_print
    mov eax, [ps_i]
    imul eax, TCB_SIZE
    add eax, tcb_table
    mov eax, [eax + TCB_PARENT]
    call term_print_dec
    ; ---- 状态 ----
    mov esi, msg_ps_space
    call term_print
    mov eax, [ps_i]
    imul eax, TCB_SIZE
    add eax, tcb_table
    mov eax, [eax + TCB_STATE]
    call process_status_name
    call term_print
    ; ---- 名字 ----
    mov esi, msg_ps_space
    call term_print
    mov eax, [ps_i]
    imul eax, TCB_SIZE
    add eax, tcb_table
    mov esi, [eax + TCB_NAME]
    call term_print
    ; ---- ticks / runs ----
    mov esi, msg_ps_ticks
    call term_print
    mov eax, [ps_i]
    imul eax, TCB_SIZE
    add eax, tcb_table
    mov eax, [eax + TCB_TICKS]
    call term_print_dec
    mov esi, msg_ps_runs
    call term_print
    mov eax, [ps_i]
    imul eax, TCB_SIZE
    add eax, tcb_table
    mov eax, [eax + TCB_RUNS]
    call term_print_dec
    ; ---- 优先级 ----
    mov esi, msg_ps_prio
    call term_print
    mov eax, [ps_i]
    imul eax, TCB_SIZE
    add eax, tcb_table
    mov eax, [eax + TCB_PRIO]
    call term_print_dec
    ; 正在跑 ring 3 程序的线程标一下
    mov eax, [ps_i]
    imul eax, TCB_SIZE
    add eax, tcb_table
    cmp dword [eax + TCB_SP_RUNNING], 0
    je .no_prog
    mov esi, msg_ps_prog
    call term_print
.no_prog:
    mov al, 10
    call term_putc
.skip:
    inc dword [ps_i]
    jmp .next
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_prio:prio                 看当前线程的 pid / 优先级
;           prio <pid> <0-15>   改某个线程的优先级(cli 里改,IRQ 安全)
;  0 最高,15 最低;shell / 普通线程默认 8,idle 用 15。
; ---------------------------------------------------------------------------
cmd_prio:
    pushad
    mov esi, [cmd_arg]
.skp:
    cmp byte [esi], ' '
    jne .chk
    inc esi
    jmp .skp
.chk:
    cmp byte [esi], 0
    je .show
    ; ---- 第一个参数:pid ----
    call parse_dec
    jc .usage
    mov [pr_id], eax
    ; 跳到第一个数字后面,找第二个参数
    mov esi, [cmd_arg]
.skp0:
    cmp byte [esi], ' '
    jne .digits
    inc esi
    jmp .skp0
.digits:
    cmp byte [esi], '0'
    jb .after_digits
    cmp byte [esi], '9'
    ja .after_digits
    inc esi
    jmp .digits
.after_digits:
.skp1:
    cmp byte [esi], ' '
    jne .second
    inc esi
    jmp .skp1
.second:
    cmp byte [esi], 0
    je .show_id
    ; 解析第二个数:临时把它当成命令参数头,喂给 parse_dec
    mov eax, [cmd_arg]
    mov [pr_save_arg], eax
    mov [cmd_arg], esi
    call parse_dec
    mov ecx, eax                        ; 新优先级
    mov eax, [pr_save_arg]
    mov [cmd_arg], eax
    jc .usage
    mov [pr_val], ecx
    mov eax, [pr_id]
    test eax, eax
    jz .bad_pid
    cmp eax, SCHED_MAX
    ja .bad_pid
    dec eax
    call sched_setprio                  ; eax=槽号,ecx=prio → eax=0/-1
    test eax, eax
    jnz .bad_pid
    mov al, COL_OK
    call term_set_color
    mov esi, msg_prio_set
    call term_print
    mov eax, [pr_id]
    call term_print_dec
    mov esi, msg_prio_set2
    call term_print
    mov eax, [pr_val]
    call term_print_dec
    mov al, 10
    call term_putc
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret
.show_id:
    ; 只给了 pid:打印它的优先级
    mov eax, [pr_id]
    test eax, eax
    jz .bad_pid
    cmp eax, SCHED_MAX
    ja .bad_pid
    dec eax
    mov [pr_val], eax
    mov esi, msg_prio_pid
    call term_print
    mov eax, [pr_id]
    call term_print_dec
    mov esi, msg_prio_is
    call term_print
    mov eax, [pr_val]
    call sched_getprio
    cmp eax, -1
    je .bad_pid
    call term_print_dec
    mov al, 10
    call term_putc
    popad
    ret
.show:
    mov esi, msg_prio_pid
    call term_print
    mov eax, [sched_cur]
    inc eax
    call term_print_dec
    mov esi, msg_prio_is
    call term_print
    mov eax, [sched_cur]
    call sched_getprio
    call term_print_dec
    mov al, 10
    call term_putc
    popad
    ret
.bad_pid:
    mov esi, msg_prio_bad
    jmp .err
.usage:
    mov esi, msg_prio_usage
.err:
    mov al, COL_ERR
    call term_set_color
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_fork:起一个子进程(父进程是当前 shell)
;    fork                内核演示子进程:睡 100 tick,带退出码 7 走,父进程等它
;    fork nowait         同上,但命令立刻返回(留给 ps / kill 观察)
;    fork <程序>         子进程 exec 这个程序,父进程等它退出
;    fork nowait <程序>  同上,不等
;
;  和 spawn 的区别:spawn 起的是"兄弟线程",fork 起的是"孩子"——
;  TCB_PARENT 指向父 pid,退出后不会立刻消失,而是变 ZOMBIE 等父进程 wait
;  收走退出码和槽。fork <程序> 的子进程会先 exec 再进 ring 3,用的是它自己
;  新建的地址空间(父进程的地址空间一点没动)。
; ---------------------------------------------------------------------------
cmd_fork:
    pushad
    mov dword [fork_nowait], 0
    mov dword [fork_prog], 0
    mov esi, [cmd_arg]
.skip:
    cmp byte [esi], ' '
    jne .args
    inc esi
    jmp .skip
.args:
    cmp byte [esi], 0
    je .demo
    mov edx, n_nowait
    call str_prefix
    test eax, eax
    jz .prog
    mov dword [fork_nowait], 1
    add esi, 6
.skip2:
    cmp byte [esi], ' '
    jne .args2
    inc esi
    jmp .skip2
.args2:
    cmp byte [esi], 0
    je .demo
.prog:
    mov [fork_prog], esi
    ; 名字抄进自己的缓冲区:子进程可能在这条命令返回之后才真正 exec,
    ; 而 shell 的命令行缓冲区会被下一条命令覆盖。
    mov esi, [fork_prog]
    mov edi, fork_name
    mov ecx, 60
.copy_name:
    lodsb
    test al, al
    jz .name_done
    stosb
    dec ecx
    jnz .copy_name
.name_done:
    mov byte [edi], 0
    mov dword [proc_exec_name], fork_name
    mov eax, proc_exec_child
    mov ebx, nm_exec
    call process_spawn_kernel
    jc .full
    mov [fork_child], eax
    mov esi, msg_fork_pid
    jmp .report
.demo:
    mov eax, proc_demo_child
    mov ebx, nm_demo
    call process_spawn_kernel
    jc .full
    mov [fork_child], eax
    mov esi, msg_fork_pid
.report:
    mov al, COL_OK
    call term_set_color
    call term_print
    mov eax, [fork_child]
    inc eax
    call term_print_dec
    mov esi, msg_fork_started
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    cmp dword [fork_nowait], 0
    jne .done

    ; ---- 父进程等这个娃:没变成僵尸就睡一小会儿再看 ----
    mov dword [fork_tries], 3000
.wait_loop:
    mov eax, [fork_child]
    inc eax
    call process_wait
    cmp eax, -1
    jne .reaped
    mov ecx, 5
    call pit_wait_ticks
    dec dword [fork_tries]
    jnz .wait_loop
    mov esi, msg_fork_timeout
    jmp .print_line
.reaped:
    mov [fork_code], eax
    mov esi, msg_wait_pid
    call term_print
    call process_last_child_get
    call term_print_dec
    mov esi, msg_wait_code
    call term_print
    mov eax, [fork_code]
    call term_print_dec
    mov esi, msg_line_end
.print_line:
    call term_print
.done:
    popad
    ret
.full:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_fork_full
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_wait:回收任意一个僵尸子进程(或者 wait <pid> 指定一个)
;  退出码由子进程 exit(code) 或"被信号杀死"(128+9)决定。
; ---------------------------------------------------------------------------
cmd_wait:
    pushad
    mov esi, [cmd_arg]
.skp:
    cmp byte [esi], ' '
    jne .arg
    inc esi
    jmp .skp
.arg:
    cmp byte [esi], 0
    je .any
    call parse_dec
    jc .usage
    jmp .do
.any:
    mov eax, -1
.do:
    call process_wait
    cmp eax, -1
    je .none
    mov [fork_code], eax
    mov al, COL_OK
    call term_set_color
    mov esi, msg_wait_pid
    call term_print
    call process_last_child_get
    call term_print_dec
    mov esi, msg_wait_code
    call term_print
    mov eax, [fork_code]
    call term_print_dec
    mov esi, msg_line_end
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret
.none:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_wait_none
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret
.usage:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_wait_usage
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_spawn:起一个演示线程 —— spawn / spawn alpha / spawn beta
;  不带参数时 alpha、beta 轮流起,这样两条命令就能看到"两个东西同时在跑"。
; ---------------------------------------------------------------------------
cmd_spawn:
    pushad
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .default
    mov edi, esi                          ; 参数词开头
    xor ecx, ecx
.len:
    cmp byte [esi], 0
    je .len_done
    cmp byte [esi], ' '
    je .len_done
    inc esi
    inc ecx
    jmp .len
.len_done:
    test ecx, ecx
    jz .default                           ; 只有空格也当没参数
    mov esi, edi
    mov edx, n_alpha
    call str_eq
    test eax, eax
    jnz .alpha
    mov esi, edi
    mov edx, n_beta
    call str_eq
    test eax, eax
    jnz .beta
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_spawn_usage
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret
.default:
    cmp dword [sched_next_demo], 0
    jne .beta
.alpha:
    mov eax, thread_alpha
    mov ebx, n_alpha
    mov dword [sched_next_demo], 1
    jmp .do
.beta:
    mov eax, thread_beta
    mov ebx, n_beta
    mov dword [sched_next_demo], 0
.do:
    call sched_spawn
    jc .full
    ; ★ 新线程记下自己出生在哪条 shell 上(ps / 归属显示用;地址空间的收摊
    ;   靠 sched_kill 抄进 kill_space 的那份 TCB 快照)。
    ;   ⚠️ `sched_cur` 是**内存里的一个变量**(dd),不是函数 —— 写成 `call sched_cur`
    ;   就是往数据区里跳:CPU 在那儿执行零字节,一路跑过 sched_live / sched_ticks,
    ;   最后 EIP=0x1D1BA(正好落在 sched_cur 自己的存储上)、CR2=0x38000004 页错误 panic(踩过)。
    mov eax, [sched_cur]
    mov ebx, [spawn_id]
    imul ebx, TCB_SIZE
    add ebx, tcb_table
    mov [ebx + TCB_OWNER], eax
    mov eax, [spawn_id]
    mov al, COL_OK
    call term_set_color
    mov esi, msg_spawn_ok
    call term_print
    mov eax, [spawn_id]
    call term_print_dec
    mov esi, msg_spawn_lp
    call term_print
    mov eax, [spawn_id]
    call sched_name
    call term_print
    mov esi, msg_spawn_rp
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret
.full:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_spawn_full
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  cmd_kill:kill <线程号>
;    · >= SH_MAX 的内核线程:直接杀掉,栈和它当时占着的地址空间一起还给页池
;    · 0..SH_MAX-1 是 shell 线程:**线程本身不能杀**(键盘挂在它们身上),
;      但它正在跑的程序可以杀 —— 给它打一个 KILLREQ 标记,它下一次被定时器
;      打断时在**自己的栈上**收摊(见 pit.asm 的 irq0_stub),页照样还回池子。
; ---------------------------------------------------------------------------
cmd_kill:
    pushad
    call parse_dec
    jc .usage
    mov [kill_id], eax

    ; ---- 找信号参数:pid 后面还有东西就当 "<权限类>:<动作>:<级别>" ----
    mov esi, [cmd_arg]
.skp:
    cmp byte [esi], ' '
    jne .digits
    inc esi
    jmp .skp
.digits:
    cmp byte [esi], '0'
    jb .digits_done
    cmp byte [esi], '9'
    ja .digits_done
    inc esi
    jmp .digits
.digits_done:
.skp2:
    cmp byte [esi], ' '
    jne .sig
    inc esi
    jmp .skp2
.sig:
    cmp byte [esi], 0
    je .default_sig
    call signal_parse
    jc .usage
    jmp .have_sig
.default_sig:
    ; 没写信号 = super:kill:0(高 8 位权限类 0,中 8 位动作 kill=1,低 16 位级别 0)
    mov eax, 0x00010000
    xor ebx, ebx
    mov ecx, 1
    xor edx, edx
.have_sig:
    mov [ks_sig], eax
    mov [ks_class], ebx
    mov [ks_action], ecx
    mov [ks_level], edx

    ; ---- 目标检查 ----
    mov eax, [kill_id]
    test eax, eax
    jz .pid0
    cmp eax, SCHED_MAX
    ja .none
    dec eax
    imul eax, TCB_SIZE
    add eax, tcb_table
    cmp dword [eax + TCB_STATE], ST_EMPTY
    je .none
    cmp dword [eax + TCB_STATE], ST_ZOMBIE
    je .zombie
    mov eax, [kill_id]
    mov ebx, [sched_cur]
    inc ebx
    cmp eax, ebx
    je .self

    ; ---- 把解析结果打出来:权限类 / 动作 / 级别 ----
    mov esi, msg_kill_sig
    call term_print
    mov eax, [ks_class]
    mov esi, [sig_class_strs + eax * 4]
    call term_print
    mov al, ':'
    call term_putc
    mov eax, [ks_action]
    mov esi, [sig_action_strs + eax * 4]
    call term_print
    mov al, ':'
    call term_putc
    mov eax, [ks_level]
    call term_print_dec
    mov esi, msg_kill_sig2
    call term_print
    mov eax, [ks_class]
    call term_print_dec
    mov esi, msg_kill_sig3
    call term_print
    mov eax, [ks_action]
    call term_print_dec
    mov esi, msg_kill_sig4
    call term_print
    mov eax, [ks_level]
    call term_print_dec
    mov esi, msg_kill_sig5
    call term_print

    ; ---- 发送(默认动作由 process_signal_send 执行)----
    mov eax, [kill_id]
    mov ebx, [ks_sig]
    call process_signal_send
    test eax, eax
    jz .sent
    mov esi, msg_kill_shell              ; 最常见:shell 线程没在跑程序
    jmp .err
.sent:
    mov al, COL_OK
    call term_set_color
    mov esi, msg_kill_done
    call term_print
    mov eax, [kill_id]
    call term_print_dec
    mov esi, msg_kill_done2
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret
.zombie:
    mov esi, msg_kill_zombie
    jmp .err
.self:
    mov esi, msg_kill_self
    jmp .err
.pid0:
    mov esi, msg_kill_pid0
    jmp .err
.none:
    mov esi, msg_kill_none
.err:
    mov al, COL_ERR
    call term_set_color
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret
.usage:
    mov esi, msg_kill_usage
    jmp .err

; ---------------------------------------------------------------------------
;  parse_hex:把 [cmd_arg] 当十六进制数解析(可以带 0x),返 eax + CF
; ---------------------------------------------------------------------------
parse_hex:
    push esi
    push ebx
    push ecx
    mov esi, [cmd_arg]
    ; 允许前缀 0x
    cmp byte [esi], '0'
    jne .digits
    mov al, [esi + 1]
    or  al, 0x20                          ; 小写化
    cmp al, 'x'
    jne .digits
    add esi, 2
.digits:
    xor eax, eax
    xor ecx, ecx                          ; 数字位数
.next:
    mov bl, [esi]
    test bl, bl
    jz .end
    cmp bl, ' '
    je .end
    ; 转数值
    cmp bl, '0'
    jb .bad
    cmp bl, '9'
    jbe .digit
    or  bl, 0x20
    cmp bl, 'a'
    jb .bad
    cmp bl, 'f'
    ja .bad
    sub bl, 'a' - 10
    jmp .accum
.digit:
    sub bl, '0'
.accum:
    shl eax, 4
    movzx ebx, bl
    add eax, ebx
    inc ecx
    cmp ecx, 8                            ; 32 位了,再长就溢出了
    ja .bad
    inc esi
    jmp .next
.end:
    test ecx, ecx
    jz .bad                               ; 一个数字都没有
    clc
    jmp .out
.bad:
    stc
.out:
    pop ecx
    pop ebx
    pop esi
    ret

; ---------------------------------------------------------------------------
;  parse_dec:把 [cmd_arg] 当十进制数解析,返 eax + CF(CF=1 = 不是个合法的数)
;  和 parse_hex 是一对:只认无符号十进制,溢出就报错(不悄悄回绕)
; ---------------------------------------------------------------------------
parse_dec:
    push esi
    push ebx
    push ecx
    mov esi, [cmd_arg]
    xor eax, eax
    xor ecx, ecx                          ; 数字位数
.next:
    mov bl, [esi]
    test bl, bl
    jz .end
    cmp bl, ' '
    je .end
    cmp bl, '0'
    jb .bad
    cmp bl, '9'
    ja .bad
    ; ⚠ 别把刚取到的数字存在 bl 里然后 mov ebx, 10 —— 那样数字会被冲掉
    ;   (踩过:sleep 2 睡成了 10 秒)。先乘 10,再回读字符取数字。
    mov ebx, 10
    mul ebx                               ; eax = eax×10,高位落在 edx
    test edx, edx
    jnz .bad                              ; 乘 10 就溢出了 → 这个数根本放不下
    movzx ebx, byte [esi]
    sub ebx, '0'
    add eax, ebx
    inc ecx
    cmp ecx, 10
    ja .bad
    inc esi
    jmp .next
.end:
    test ecx, ecx
    jz .bad                               ; 一个数字都没有
    clc
    jmp .out
.bad:
    stc
.out:
    pop ecx
    pop ebx
    pop esi
    ret

; ---------------------------------------------------------------------------
;  命令表:名字 + 处理函数(名字为 0 表示表尾)
; ---------------------------------------------------------------------------
n_help   db 'help', 0
n_echo   db 'echo', 0
n_debug  db 'debug', 0
n_ls     db 'ls', 0
n_cat    db 'cat', 0
n_grep   db 'grep', 0
n_write  db 'write', 0
n_cp     db 'cp', 0
n_mv     db 'mv', 0
n_run    db 'run', 0
n_clear  db 'clear', 0
n_info   db 'info', 0
n_smp    db 'smp', 0
n_page   db 'page', 0
n_cd     db 'cd', 0
n_mkdir  db 'mkdir', 0
n_rmdir  db 'rmdir', 0
n_rm     db 'rm', 0
n_fault  db 'fault', 0
n_reboot db 'reboot', 0
n_pmem   db 'pmem', 0
n_meminfo db 'meminfo', 0
n_swap   db 'swap', 0
n_start64 db 'start64', 0
n_pmap   db 'pmap', 0
n_pumap  db 'pumap', 0
n_ptest  db 'ptest', 0
n_uptime db 'uptime', 0
n_sleep  db 'sleep', 0
n_date   db 'date', 0
n_pci    db 'pci', 0
n_usb    db 'usb', 0
n_usbdisk db 'usbdisk', 0
n_net    db 'net', 0
n_arp    db 'arp', 0
n_ping   db 'ping', 0
n_tcp    db 'tcp', 0
n_ip     db 'ip', 0
n_browse db 'browse', 0
n_links  db 'links', 0
n_follow db 'follow', 0
n_view   db 'view', 0
n_tls    db 'tls', 0
n_insecure db 'insecure', 0
n_dhcp   db 'dhcp', 0
n_dns    db 'dns', 0
n_shell  db 'shell', 0
n_ps     db 'ps', 0
n_fork   db 'fork', 0
n_wait   db 'wait', 0
n_nowait db 'nowait', 0
n_spawn  db 'spawn', 0
n_kill   db 'kill', 0
n_rc     db 'rc', 0
n_prio   db 'prio', 0
n_jobs   db 'jobs', 0
n_fg     db 'fg', 0
n_bg     db 'bg', 0
n_fmt_ymd  db 'ymd', 0
n_fmt_mdy  db 'mdy', 0
n_fmt_dmy  db 'dmy', 0
n_fmt_time db 'time', 0
n_style    db 'style', 0
n_style_plain db 'plain', 0
n_gnumeme  db 'gnumeme', 0
n_style_moe   db 'moe', 0
n_style_dos   db 'dos', 0
n_style_c64   db 'c64', 0
n_style_kao   db 'kao', 0
msg_date_usage db 'date: unknown format, try ymd / mdy / dmy / time (got: ', 0
msg_date_usage_end db ')', 0

; ---------------------------------------------------------------------------
;  cmd_style:看/切换提示符样式(style / style plain|moe|dos|c64|kao)
; ---------------------------------------------------------------------------
cmd_style:
    mov esi, [cmd_arg]
    call strip_name
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .show

    mov edi, esi
    xor ecx, ecx
.len:
    cmp byte [edi], 0
    je .len_done
    inc edi
    inc ecx
    jmp .len
.len_done:
    mov edx, n_style_plain
    call str_eq
    test eax, eax
    jnz .set_plain
    mov esi, [cmd_arg]
    mov edx, n_style_moe
    call str_eq
    test eax, eax
    jnz .set_moe
    mov esi, [cmd_arg]
    mov edx, n_style_dos
    call str_eq
    test eax, eax
    jnz .set_dos
    mov esi, [cmd_arg]
    mov edx, n_style_c64
    call str_eq
    test eax, eax
    jnz .set_c64
    mov esi, [cmd_arg]
    mov edx, n_style_kao
    call str_eq
    test eax, eax
    jnz .set_kao
    jmp .usage

.set_plain:
    mov dword [sh_style], 0
    jmp .ok
.set_moe:
    mov dword [sh_style], 1
    jmp .ok
.set_dos:
    mov dword [sh_style], 2
    jmp .ok
.set_c64:
    mov dword [sh_style], 3
    jmp .ok
.set_kao:
    mov dword [sh_style], 4
    jmp .ok
.ok:
    mov al, COL_OK
    call term_set_color
    mov esi, msg_style_cur
    call term_print
    mov eax, [sh_style]
    mov esi, [style_names + eax*4]
    call term_print
    mov esi, msg_style_set
    call term_print
    call shell_print_prompt
    mov al, 10
    call term_putc
    mov al, COL_NORMAL
    call term_set_color
    ret

.show:
    mov al, COL_HEADER
    call term_set_color
    mov esi, msg_style_cur
    call term_print
    mov eax, [sh_style]
    mov esi, [style_names + eax*4]
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    mov esi, msg_style_list
    call term_print
    ret

.usage:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_style_usage
    call term_print
    ret

; ---- A4:哪些命令碰文件系统(分派时自动加 fs 锁)----
fs_cmd_names    dd n_ls, n_cat, n_grep, n_write, n_cp, n_mv, n_rm, n_mkdir, n_rmdir
                dd n_start64
                dd n_cd, n_info, 0
; ★ rc 不在这里:rc start 要 fork/exec 子进程,子进程 exec 时会拿 fs 锁,
;   外层若还捏着 fs 锁就会父等子、子等父死锁(2026-11-22 回归 hang 的根因)。
;   rc 自己碰 FAT 的路径(rc_load)内部自行加锁。
disp_word       dd 0                    ; 分派时暂存:命令词指针
disp_len        dd 0                    ; 命令词长度
disp_handler    dd 0                    ; 命令处理函数
disp_locked     dd 0                    ; 1 = 已经加了 fs 锁

cmd_table:
    dd n_help,   cmd_help
    dd n_echo,   cmd_echo
    dd n_ls,     cmd_ls
    dd n_cd,     cmd_cd
    dd n_mkdir,  cmd_mkdir
    dd n_rmdir,  cmd_rmdir
    dd n_rm,     cmd_rm
    dd n_cat,    cmd_cat
    dd n_grep,   cmd_grep
    dd n_write,  cmd_write
    dd n_cp,     cmd_cp
    dd n_mv,     cmd_mv
    dd n_run,    cmd_run
    dd n_clear,  cmd_clear
    dd n_info,   cmd_info
    dd n_debug,  cmd_debug
    dd n_reboot, cmd_reboot
    dd n_uptime, cmd_uptime
    dd n_sleep,  cmd_sleep
    dd n_date,   cmd_date
    dd n_style,  cmd_style
    dd n_pci,    cmd_pci
    dd n_usb,    cmd_usb
    dd n_usbdisk, cmd_usbdisk
    dd n_net,    cmd_net
    dd n_arp,    cmd_arp
    dd n_ping,   cmd_ping
    dd n_tcp,    cmd_tcp
    dd n_ip,     cmd_ip
    dd n_browse, cmd_browse
    dd n_links,  cmd_links
    dd n_follow, cmd_follow
    dd n_view,   cmd_view
    dd n_tls,    cmd_tls
    dd n_insecure, cmd_insecure
    dd n_dhcp,   cmd_dhcp
    dd n_dns,    cmd_dns
    dd n_shell,  cmd_shell
    dd n_ps,     cmd_ps
    dd n_fork,   cmd_fork
    dd n_wait,   cmd_wait
    dd n_spawn,  cmd_spawn
    dd n_kill,   cmd_kill
    dd n_rc,     cmd_rc
    dd n_tty,    cmd_tty
    dd n_whoami, cmd_whoami
    dd n_su,     cmd_su
    dd n_login,  cmd_login
    dd n_prio,   cmd_prio
    dd n_jobs,   cmd_jobs
    dd n_fg,     cmd_fg
    dd n_bg,     cmd_bg
    dd n_meminfo, cmd_meminfo
    dd n_swap,   cmd_swap
    dd n_start64, cmd_start64
    dd n_smp,    cmd_smp
    dd n_gnumeme, cmd_gnumeme
    dd 0, 0

; ---------------------------------------------------------------------------
;  shell_reset_cwd:FAT 换设备/重新挂载后(usbdisk mount/umount)把当前目录重置到根
;  saved_dir 一定要清:命令分发器每执行一条命令都会把 fat_dir 借出去再还回来,
;  不清的话下一条命令会把旧设备的目录簇"还给"新文件系统。
; ---------------------------------------------------------------------------
shell_reset_cwd:
    mov dword [fat_dir], 0
    mov byte [cwd_str], 0
    mov dword [saved_dir], 0
    ret

; ---------------------------------------------------------------------------
;  数据
; ---------------------------------------------------------------------------
msg_shell_hello db 'type "help" for commands.', 10, 0
msg_prompt      db '> ', 0
cwd_str         times 64 db 0          ; 当前目录(cd 用,空 = 根)
saved_dir       dd 0                   ; 命令借用目录时的"还回去"的值
dbg_arg         dd 0                   ; debug 子命令后面那截参数的指针
ps_i            dd 0                   ; ps 的循环下标(调用会碰寄存器,只能放内存)
pr_id           dd 0                   ; cmd_prio 的临时
pr_val          dd 0
pr_save_arg     dd 0
fork_nowait     dd 0                   ; fork 命令:1 = 不等子进程
fork_prog       dd 0                   ; fork 命令:参数里的程序名指针
fork_child      dd 0                   ; 刚 fork 出来的槽号
fork_code       dd 0                   ; wait 收到的退出码
fork_tries      dd 0                   ; fork 等子进程的上限(5 tick 一轮)
fork_name       times 64 db 0          ; 程序名副本(子进程 exec 时来拿)
ks_sig          dd 0                   ; kill 解析出的 signal_t
ks_class        dd 0
ks_action       dd 0
ks_level        dd 0
spawn_id        dd 0                   ; 刚起的线程号
kill_id         dd 0                   ; 要杀的线程号
kill_name       dd 0                   ; 杀之前先记下的名字
kill_freed      dd 0                   ; 顺手收摊时还回去的页数
msg_mkdir_ok    db 'created directory ', 0
msg_mkdir_bad   db 'mkdir failed (already exists or disk full)', 10, 0
msg_mkdir_use   db 'usage: mkdir <dir>', 10, 0
msg_rmdir_ok    db 'removed directory ', 0
msg_rmdir_bad   db 'rmdir failed (not found or not a directory)', 10, 0
msg_rmdir_notempty db 'rmdir failed (directory not empty)', 10, 0
msg_rmdir_use   db 'usage: rmdir <dir>', 10, 0
msg_rm_ok       db 'removed ', 0
msg_rm_bad      db 'rm failed (no such file; use rmdir for directories)', 10, 0
msg_rm_isdir    db 'rm: that is a directory, use rmdir', 10, 0
msg_rm_use      db 'usage: rm <file>', 10, 0
msg_shell_unknown db 'unknown command: ', 0
msg_shell_unknown_moe db '(ﾟーﾟ;) ん? そんなコマンド知らない... ', 0
msg_no_file_moe  db '(ﾟーﾟ) あれ? file がないよ... disk-tan が食べちゃった? (file not found)', 10, 0

; ---- 提示符样式(style 命令 / RC.CONF 的 style 键)----
sh_style        dd 4                     ; 0=朴素 1=萌 2=DOS 3=C64 4=颜文字(默认);RC.CONF 的 style 键可覆盖
sh_kao_err      dd 0                     ; 颜文字样式:上次命令是否报错(画完提示符清 0)
style_names     dd n_style_plain, n_style_moe, n_style_dos, n_style_c64, n_style_kao
msg_prompt_moe      db 'かいかーねる', 0
msg_prompt_dos      db 'C:\', 0
msg_prompt_dos_end  db '> ', 0
msg_prompt_c64      db 'READY.', 10, 0
msg_prompt_kao      db '(・ω・)', 0
msg_prompt_kao_sad  db '(；ω；)', 0
msg_style_cur       db 'prompt style: ', 0
msg_style_list      db '   (style plain|moe|dos|c64|kao 换样式,默认 kao;RC.CONF 里写 style = moe 开机生效)', 10, 0
msg_style_set       db ' -> ', 0
msg_style_usage     db 'style: usage style plain|moe|dos|c64|kao', 10, 0
key_style           db 'style', 0
msg_fault       db 'touching an unmapped address on purpose...', 10, 0
msg_reboot      db 'rebooting...', 10, 0
msg_reboot_fail db '8042 did not reset, trying triple fault...', 10, 0

msg_uptime_1    db 'up ', 0
msg_uptime_2    db ' s (', 0
msg_uptime_3    db ' ticks at 100 Hz)', 10, 0
msg_sleep_done  db 'slept ', 0
msg_sleep_mid   db ' s (', 0
msg_sleep_tail  db ' ticks)', 10, 0
msg_sleep_usage db 'usage: sleep <seconds>, e.g. sleep 2 (max 3600)', 10, 0
msg_sleep_long  db 'sleep: too long (max 3600 seconds)', 10, 0

msg_debug_usage db 'usage: debug <what>  (what = page / pmem / pmap / pumap / ptest / fault)', 10, 0
msg_sh_switch   db '--- shell ', 0
msg_sh_switch2  db ' ---', 10, 0
msg_shell_list  db 'shells: ', 0
msg_shell_list2 db ' (you are in shell ', 0
msg_shell_list3 db ')', 10, 0
msg_shell_row   db '  [', 0
msg_shell_row2  db '] ', 0
msg_shell_active db '   <- keyboard here', 0
msg_shell_hint  db 'Ctrl+Left / Ctrl+Right switches, or: shell <n>', 10, 0
msg_shell_same  db 'already here', 10, 0
msg_shell_usage db 'usage: shell [1-4]  (no argument = list them)', 10, 0
msg_kill_shell  db 'kill: cannot signal a shell thread (it runs no program, or the pid is wrong)', 10, 0
msg_ps_head    db 'ps: ', 0
msg_ps_head2   db ' alive / ', 0
msg_ps_head3   db ' slots, scheduled ticks ', 0
msg_ps_head4   db 10, 0
msg_ps_id      db '  [', 0
msg_ps_name    db '] ', 0
msg_ps_ticks   db '  ticks=', 0
msg_ps_runs    db '  runs=', 0
msg_ps_prio    db '  prio=', 0
msg_ps_prog    db '  *prog', 0            ; 这条线程正在跑 ring3 程序
msg_prio_usage  db 'prio: usage: prio | prio <pid> <0-15>', 13, 10, 0
msg_prio_set    db 'prio: pid ', 0
msg_prio_set2   db ' prio -> ', 0
msg_prio_pid    db 'prio: pid ', 0
msg_prio_is     db ' prio = ', 0
msg_prio_bad    db 'prio: no such thread', 13, 10, 0
msg_ps_pid     db '  pid ', 0
msg_ps_ppid    db ' ppid ', 0
msg_ps_space   db ' ', 0
msg_fork_pid   db 'fork: child pid ', 0
msg_fork_started db ' started', 10, 0
msg_fork_full  db 'fork: no free process slot / out of memory', 10, 0
msg_fork_timeout db 'fork: child did not exit yet, gave up waiting', 10, 0
msg_wait_pid   db 'wait: child pid ', 0
msg_wait_code  db ' exited with code ', 0
msg_wait_none  db 'wait: no zombie child', 10, 0
msg_wait_usage db 'usage: wait [pid]', 10, 0
msg_line_end   db 10, 0
msg_spawn_ok   db 'spawned thread ', 0
msg_spawn_lp   db ' (', 0
msg_spawn_rp   db ')', 10, 0
msg_spawn_full db 'spawn: no free thread slot / out of physical pages', 10, 0
msg_spawn_usage db 'usage: spawn [alpha|beta]  (no arg = alpha, then beta)', 10, 0
msg_kill_sig   db 'kill: signal ', 0
msg_kill_sig2  db ' (class ', 0
msg_kill_sig3  db ', action ', 0
msg_kill_sig4  db ', level ', 0
msg_kill_sig5  db ')', 10, 0
msg_kill_done  db 'kill: pid ', 0
msg_kill_done2 db ' signalled', 10, 0
msg_kill_self  db 'kill: cannot kill the shell you are typing on', 10, 0
msg_kill_none  db 'kill: no such process', 10, 0
msg_kill_pid0  db 'kill: cannot kill pid 0 (pids start at 1; see ps)', 10, 0
msg_kill_zombie db 'kill: that process is already a zombie (use wait)', 10, 0
msg_kill_usage db 'usage: kill <pid> [<class>:<action>:<level>]  e.g. kill 5 super:kill:0', 10, 0


; ---- gnumeme 彩蛋专用数据(不进 help) ----
gm_len   dd 0
gm_count dd 0
gm_w_emacsos     db 'emacsos', 0
gm_w_hurd        db 'hurd', 0
gm_w_attwarning  db 'attwarning', 0
gm_w_minixisshit db 'minixisshit', 0
gm_w_fuckyousysd db 'fuckyousysd', 0

msg_gm_usage db 'gnumeme: hidden easter eggs (not in help, on purpose)', 10,
             db '  emacsos | hurd | attwarning | minixisshit | fuckyousysd', 10,
             db '  icantcompile | linuxdist | myarchdead', 10, 0

msg_gm_emacsos db 27, '[36m', 10
    db '  _____ __  __    _    ____  ____  ', 10
    db ' | ____|  \/  |  / \  / ___|/ ___| ', 10
    db ' |  _| | |\/| | / _ \| |   \___ \ ', 10
    db ' | |___| |  | |/ ___ \ |___ ___) |', 10
    db ' |_____|_|  |_/_/   \_\____|____/ ', 10
    db 27, '[0m', 10
    db '        (GNU/Emacs inside — the OS, not the editor)', 10
    db '        booting lisp machine... C-x C-c to shut down the computer', 10, 0

msg_gm_hurd db '*** ', 27, '[1;31m', 'KERNEL PANIC', 27, '[0m', ' ***', 10
    db '  Reason: Loser than the Linux', 10
    db '  Fatal exception: none — it is not even a kernel.', 10, 10
    db '  The GNU Hurd is not a kernel, it is a herd of servers.', 10
    db '  The system has been halted.', 10
    db '  (just kidding — the Hurd never actually started anyway)', 10, 0

msg_gm_att_cd db 13, 27, '[1;33m', 'AT&T legal notice arriving in ', 27, '[0m', 0

msg_gm_att_body db 10, 27, '[1;33m'
    db '+-------------------------------------------------------------+', 10
    db '|  AT&T BELL LABORATORIES - LEGAL DEPARTMENT                   |', 10
    db '|                                                             |', 10
    db '|  Unauthorized use of UNIX source code has been detected.    |', 10
    db '|  Your PID 1 is now the property of Bell Labs.               |', 10
    db '|  Please remit $100,000 in postage stamps to Murray Hill, NJ.|', 10
    db '+-------------------------------------------------------------+', 10
    db 27, '[0m', 0

msg_gm_minix db 27, '[1;32m', '> rm -rf /usr/src/minix', 27, '[0m', 10
    db 'deleting minix.............................. done', 10
    db "deleting Tanenbaum's lecture on microkernels... done", 10
    db 'replacing with Linux 0.01................... done', 10
    db 'recompiling the world....................... done', 10, 10
    db 'note: linux always better than it cuz itz aint for daily', 10, 0

msg_gm_sysd db 27, '[1;31m', 'Systemd is NOT KISS at ALL!', 27, '[0m', 10
    db '( btw, I use Arch )', 10, 10
    db 'systemd: reached target BlameUsers.service in 1.2s', 10
    db 'systemd: 214 services started before your login shell', 10
    db 'systemd: reboot is not a command, it is a lifestyle', 10, 0


gm_w_icantcompile db 'icantcompile', 0
gm_w_linuxdist    db 'linuxdist', 0
gm_w_myarchdead   db 'myarchdead', 0

msg_gm_icant db '$ gcc hello.c -o hello', 10
    db "hello.c:1:10: ", 27, '[1;31m', 'fatal error', 27, '[0m', ': windows.h: No such file or directory', 10
    db ' #include <windows.h>', 10
    db '          ^~~~~~~~~~~', 10
    db 'compilation terminated.', 10
    db "P.S. the developers will kill you when you're making a ELF application", 10, 0

msg_gm_distros db 'Linux distro tier list:', 10
    db 27, '[1;36m', '  Noob              ', 27, '[0m', ': Ubuntu, Mint', 10
    db 27, '[1;33m', '  Old guy           ', 27, '[0m', ': Debian, Fedora, Red Hat', 10
    db 27, '[1;35m', '  Unknown Meme Joker', 27, '[0m', ': !!! I USE ARCH BTW !!! (NOT SYSTEMD)', 10, 0

msg_gm_arch_p1 db '$ sudo pacman -Syu', 10
    db "[sudo] Admin's password: ", 10
    db ':: Synchronizing package databases...', 10
    db ':: Starting full system upgrade...', 10, 10
    db 27, '[1;31m', '*** KERNEL PANIC ***', 27, '[0m', 10
    db 'Kernel panic - not syncing: Attempted to kill init!', 10
    db 'CPU: 0 PID: 1 Comm: pacman Not tainted 6.9.0-arch1-1', 10, 0

msg_gm_arch_p2 db 10, 'grub> ', 10
    db '( that is why I dont use arch for devs )', 10, 0

msg_help db \
    'help          show this list', 10, \
    'echo <text>   print the text back', 10, \
    'clear         clear the screen', 10, \
    'info          CPU / paging / IDT info', 10, \
    'debug <what>  diagnostics: page / pmem / pmap / pumap / ptest / fault', 10, \
    'uptime        how long the PIT has been ticking', 10, \
    'smp           SMP status: online CPUs / APIC IDs + concurrency stress', 10, \
    'sleep <sec>   sleep N seconds (hlt while waiting, max 3600)', 10, \
    'date [fmt]    read the CMOS clock: no arg = full, or ymd / mdy / dmy / time', 10, \
    'style [name]  prompt style: plain / moe / dos / c64 / kao(颜文字,默认) (RC.CONF: style = kao)', 10, \
    'pci [b:s.f]   list the PCI devices on bus 0, or show one in detail', 10, \
    'usb           UHCI controller / ports / USB keyboard status', 10, \
    'usbdisk       USB mass storage (read-only): info / read <lba> / hexdump <lba> / mbr / sense', 10, \
    'net           Intel e1000 NIC: BAR / MAC / link / RX-TX ring status', 10, \
    'arp           broadcast an ARP request for the gateway (10.0.2.2) and show the reply', 10, \
    'ping [a.b.c.d] send 3 ICMP echo requests (default: gateway 10.0.2.2)', 10, \
    'ip            show IPv4 config (ip/mask/gw/dns) and the ARP cache table', 10, \
    'tcp <ip>[:p]  open a TCP connection, send an HTTP/1.0 GET and print the response header', 10, \
    'browse <url>  fetch an HTTP page and render its HTML as plain text (browser core)', 10, \
    'links         list the links collected from the last rendered page', 10, \
    'follow <n>    open link #n from the last rendered page (absolute/relative href)', 10, \
    'view <url>    full-screen interactive browser: scroll, follow links, back (q quits)', 10, \
    'tls           load the C TLS module and run its self-test (M11 C module ABI)', 10, \
    'insecure [on|off]  HTTPS certificate check override: on = unsafe(no verify), off = verify', 10, \
    'dhcp          run the DHCP client (DISCOVER/OFFER/REQUEST/ACK) and show the lease', 10, \
    'dns <name>    resolve a host name to an IPv4 address via DNS (10.0.2.3:53)', 10, \
    'tty           console TTY: state / on / off (ANSI) / ascii / utf8 / esc (ESC demo)', 10, \
    'whoami        print the current login user and uid', 10, \
    'su <user>     switch user (super only; no password prompt)', 10, \
    'login         log in again (asks user name and password)', 10, \
    'ps            list processes (pid / ppid / state / name / ticks / runs)', 10, \
    'fork [nowait] [prog]  fork a child (demo child, or run a program in the child)', 10, \
    'wait [pid]    reap a zombie child and print its exit code', 10, \
    'spawn [who]   start a demo kernel thread (no arg = alpha, then beta)', 10, \
    'prio [pid] [0-15]  show or set a thread priority (0 = highest, 15 = lowest)', 10, \
    'jobs          list background jobs (Running / Stopped / Done)', 10, \
    'fg [%n]       bring a stopped job back to the foreground', 10, \
    'bg [%n]       resume a stopped job in the background', 10, \
    'meminfo       memory overview: physical page pool + swap slots', 10, \
    'swap          swap status: enabled / total / used / swapout / swapin', 10, \
    'start64       load BIN/K64.BIN and jump into the 64-bit kernel (long mode)', 10, \
    'kill <pid> [class:action:level]  signal a process (default super:kill:0)', 10, \
    'shell [n]     list the 4 shells, or jump to one (Ctrl+Left / Ctrl+Right)', 10, \
    'rc <what>     rc.conf: list / get KEY / start N / log / reload (event log)', 10, \
    'reboot        restart the machine', 10, \
    'ls            list files on the FAT16 disk', 10, \
    'mkdir <d>     create a directory', 10, \
    'rmdir <d>     remove an empty directory', 10, \
    'rm <file>     delete a file (directories: use rmdir)', 10, \
    'cat <file>    print a text file (UTF-8; /DEV: cat DEV/RTC)', 10, \
    'grep <pat> [f] search lines; pipes: cat F | grep pat  (built-in)', 10, \
    'write <f> <t> create/overwrite a file (/DEV: write DEV/CON hi)', 10, \
    '              exists? R rename / D do not write / O overwrite', 10, \
    'cp <src> <dst> copy a file (dst DIR/ copies into that directory)', 10, \
    'mv <src> <dst> move a file (copy + delete; long names & subdirs supported)', 10, \
    '              cp/mv: destination exists? same R/D/O prompt', 10, \
    'run <file>    run a program from disk (.BIN; bare "run" = the ABI)', 10, \
    'pipe: A | B   把 A 的输出接给 B 的 stdin(最多 4 段;顺序执行)', 10, \
    '              例: cat DOCS/README.TXT | run WC / ls BIN | run GREP HELLO', 10, \
    '              工具: WC(数行/词/字节) UPPER GREP <子串> HEAD [行数]', 10, \
    '              devices: cat DEV/DEVICES lists /DEV', 10, \
    '              demo texts: cat DOCS/ZH.TXT / DOCS/EN.TXT / DOCS/JPKR.TXT', 10, 0

msg_info_head    db '--- KKernel info ---', 10, 0
msg_info_disk    db 'boot disk   : ', 0
msg_info_kernel  db 'kernel      : ', 0
msg_info_kernel_plus db ' .. +', 0
msg_info_kernel_kib  db ' KiB (', 0
msg_info_kernel_sect db ' sectors from LBA ', 0
msg_info_kernel_end  db ')', 10, 0
msg_info_cr0     db 'CR0 = ', 0
msg_info_cr3     db '   CR3 = ', 0
msg_info_cr2     db 'CR2 = ', 0
msg_info_cr4     db '   CR4 = ', 0
msg_info_idt     db 'IDT         : base = ', 0
msg_info_idt2    db '   limit = ', 0
msg_info_idt3    db '  (256 vectors)', 10, 0
msg_info_seg     db 'segments    : CS = ', 0
msg_info_seg2    db '   DS = ', 0
msg_info_seg3    db '  (flat: base 0, limit 4 GiB)', 10, 0
msg_info_page    db 'paging      : identity 0..16 MiB + VBE LFB high window', 10, \
                    '              page pool 0x00400000-0x00FFFFFF (debug pmem / debug ptest)', 10, \
                    '              CR0.PG = 1 (bit31), CR4.PSE = 0 (4 KiB pages)', 10, 0

msg_page_usage   db 'usage: debug page <hex address>, e.g. debug page 0x400000', 10, 0
msg_page_va      db 'virtual      = ', 0
msg_page_pde     db 'PDE index    = ', 0
msg_page_pte     db 'PTE index    = ', 0
msg_page_equals  db ' = ', 0
msg_page_lbracket db ' [', 0
msg_page_rbracket db ']', 0
msg_page_present db '  present', 0
msg_page_writable db ' + writable', 0
msg_page_readonly db ' + read-only', 0
msg_page_npde    db '  PDE not present -> would page-fault', 10, 0
msg_page_npte    db '  PTE not present -> would page-fault', 10, 0
msg_page_phys    db 'physical     = ', 0

; ---- pmem / pmap / pumap / ptest ----
msg_meminfo_head db '--- meminfo ---', 10, 0
msg_meminfo_pool db 'pool        : ', 0
msg_meminfo_total db ' pages total, ', 0
msg_meminfo_free db ' free', 10, 0
msg_meminfo_swap db 'swap        : ', 0
msg_meminfo_slots db ' slots total, ', 0
msg_meminfo_used db ' used', 10, 0
msg_meminfo_io   db 'swap i/o    : ', 0
msg_meminfo_out  db ' out, ', 0
msg_meminfo_in   db ' in', 10, 0
msg_swap_head    db 'swap: ', 0
msg_swap_off     db 'disabled (no KSWP header on this disk)', 10, 0
msg_swap_on      db 'enabled total=', 0
msg_swap_used_lbl db ' used=', 0
msg_swap_out_lbl db ' out=', 0
msg_swap_in_lbl  db ' in=', 0
msg_swap_end     db 10, 0
msg_pmem_head    db '--- pmem: physical page pool ---', 10, 0
msg_pmem_pool    db 'pool        : ', 0
msg_pmem_dash    db ' - ', 0
msg_pmem_lparen  db '  (', 0
msg_pmem_mib     db ' MiB)', 10, 0
msg_pmem_total   db 'pages       : ', 0
msg_pmem_pages   db ' total (4 KiB each)', 10, 0
msg_pmem_used    db 'used        : ', 0
msg_pmem_free_lbl db '   free: ', 0
msg_pmem_pages_end db ' pages', 10, 0
msg_pmem_hi      db 'highest ever: ', 0
msg_pmem_bitmap  db '   bitmap @ ', 0

msg_pmap_usage   db 'usage: debug pmap <hex virtual address, 4 KiB aligned>, e.g. debug pmap 0x8000000', 10, 0
msg_pmap_head    db 'mapped ', 0
msg_pmap_arrow   db ' -> physical ', 0
msg_pmap_ok      db '  (page table created on demand; check with: debug page <va>)', 10, 0
msg_pmap_bad     db 'pmap failed (pool empty, or address not 4 KiB aligned)', 10, 0

msg_pumap_usage  db 'usage: debug pumap <hex virtual address>', 10, 0
msg_pumap_head   db 'unmapped, gave back ', 0
msg_pumap_done   db '  (page returned to the pool; empty page table recycled)', 10, 0
msg_pumap_none   db 'pumap: that address was not mapped', 10, 0

msg_ptest_head   db '--- ptest: dynamic page tables + page pool ---', 10, 0
msg_ptest_free0  db 'pool free before : ', 0
msg_ptest_alloc  db 'got two pages    : ', 0
msg_ptest_map    db 'mapped them at 0x1000000 (page table built on demand)', 10, 0
msg_ptest_rw     db 'write via virtual, read via physical: OK', 10, 0
msg_ptest_xlate  db 'translate ', 0
msg_ptest_arrow  db ' -> ', 0
msg_ptest_ne     db '   (virtual != physical)', 10, 0
msg_ptest_free1  db 'pool free after  : ', 0
msg_ptest_slash  db ' / ', 0
msg_ptest_pages  db ' pages', 10, 0
msg_ptest_pass   db 'ptest: all good (page table and both pages returned, no leak)', 10, 0
msg_ptest_fail_pre      db 'ptest FAILED: ', 0
msg_ptest_fail_alloc    db 'could not allocate pages from the pool', 10, 0
msg_ptest_fail_map      db 'paging_map failed', 10, 0
msg_ptest_fail_rw       db 'value written via virtual address not seen at the physical address', 10, 0
msg_ptest_fail_tr       db 'paging_translate does not match the allocated page', 10, 0
msg_ptest_fail_leak     db 'pool did not return to its starting count (leak) or unmap left it translatable', 10, 0

msg_no_fat      db 'no FAT16 filesystem (boot from the hard-disk image)', 10, 0
msg_no_file     db 'file not found', 10, 0
msg_no_dir      db 'not a directory', 10, 0
msg_wrote       db 'wrote ', 0
msg_write_usage db 'usage: write <name> <text>', 10, 0
msg_write_fail  db 'write failed (disk full?)', 10, 0
msg_running     db 'running ', 0
msg_run_stopped db 'job stopped (no job control yet: resuming then killing it)', 10, 0
msg_bg_sep      db '] ', 0
msg_jobs_empty  db 'jobs: no jobs', 10, 0
msg_jobs_full   db 'jobs: table full', 10, 0
msg_job_done    db ' done', 10, 0
msg_job_stopped db '+ stopped', 10, 0
msg_job_state_run  db 'Running', 0
msg_job_state_stop db 'Stopped', 0
msg_job_state_done db 'Done', 0
msg_jobs_pid    db ' pid=', 0
msg_jobs_pgrp   db ' pgrp=', 0
msg_jobs_gap    db '  ', 0
msg_fg_nosuch   db 'fg: no such job', 10, 0
msg_bg_nosuch   db 'bg: no such job', 10, 0
msg_bg_already  db 'bg: job already running', 10, 0
msg_prog_done   db 'program returned to the shell', 10, 0
msg_prog_killed db 'program was killed, the kernel is fine', 10, 0
msg_prog_toobig db 'program too big for the load area', 10, 0
msg_space_head  db 'address space: CR3 = ', 0
msg_space_tail  db '  (own page directory + demand paging)', 10, 0
msg_space_gone  db 'address space destroyed: ', 0
msg_space_back  db ' page(s) back to the pool', 0
msg_demand      db 'demand paging: ', 0
msg_demand_split db ' page(s) faulted in (image ', 0
msg_demand_and  db ' + heap ', 0
msg_demand_first db '), first page ', 0
msg_space_nomem db 'no free physical pages: cannot build an address space for the program', 10, 0
msg_file_toobig db 'file too big to print (over 60 KiB)', 10, 0
msg_dev_noread  db 'device is not readable', 10, 0
msg_dev_nowrite db 'device is not writable (cat/write 方向不支持)', 10, 0

; ---- 管道(pipe) ----
pipe_stage_ptrs times 8 dd 0            ; 每段命令在 pipe_stage_buf 里的起点
pipe_stage_idx  dd 0                    ; 当前执行到第几段
pipe_nstage     dd 0                    ; 段数
pipe_buf0       dd 0                    ; 管道缓冲块 0
pipe_buf1       dd 0                    ; 管道缓冲块 1(三段以上)
pipe_buf_pages  dd 0                    ; 每块页数(16/4/1)
pipe_buf_size   dd 0                    ; 每块字节数
pipe_prev_buf   dd 0
pipe_prev_len   dd 0
pipe_trunc_any  dd 0
pipe_stage_buf  times 256 db 0          ; 拆出来的各段文本(4 段 × 64B)
msg_pipe_empty  db 'pipe: empty command in the pipeline', 10, 0
msg_pipe_many   db 'pipe: too many stages (max 4)', 10, 0
msg_pipe_nomem  db 'pipe: not enough free pages for pipe buffers', 10, 0
msg_pipe_trunc  db 'pipe: output truncated (buffer full)', 10, 0
msg_pipe_busy   db 'pipe: another pipeline is still running', 10, 0

PROG_ADDR      equ 0x120000             ; 程序加载地址(progs/*.asm 里的 ORG 要和它一致)
PROG_MAX_SIZE  equ FONT_LOAD_ADDR - PROG_ADDR
                                        ; 0xE0000 = 896 KB 保守值(实际镜像窗口 384 KiB)
FILE_BUF       equ 0x110000             ; cat 用的文件缓冲(1 MiB 往上,别压到字库)
FILE_MAX       equ PROG_ARG_ADDR - FILE_BUF
                                        ; 0xF000 = 60 KB:再往上就是程序参数块(0x11F000)

name_buf   times 64 db 0              ; 名字里可能带目录(DOCS/NOTE.TXT),留宽一点
run_path_buf times 72 db 0             ; run 的 PATH 兜底用:拼出 "BIN/<name>"
run_try_bin dd 0                       ; run 的 PATH 兜底状态:0=还没试 /BIN,1=试过了
cmd_saved_dir dd 0                      ; cmd_run 进来时 shell 的 [fat_dir],跑程序前还回去
run_bundle     dd 0                     ; 作业载荷页(名字+参数),spawn 时挂给子进程
run_child      dd 0                     ; 前台作业子进程 pid(槽号+1)
run_slot       dd 0                     ; run 起的子进程 pid
run_prog_size  dd 0                     ; 校验后的程序大小
run_last_freed dd 0                     ; 收尸快照:还回去的页数
run_last_runstat dd 0                   ; 收尸快照:0 正常退出 / 1 被内核干掉
run_last_pfrun dd 0
run_last_pfimg dd 0
run_last_pfheap dd 0
run_last_firstpa dd 0
run_background dd 0                     ; 1 = 这次 run 是后台作业(参数末尾带 &)
job_added      dd 0                     ; 刚登记的作业 id

; ---- 后台作业表(Phase B) ----
SH_JOBS equ 16                          ; 作业表上限(满了打印 "jobs: table full")
job_id     times SH_JOBS dd 0
job_pid    times SH_JOBS dd 0
job_pgrp   times SH_JOBS dd 0
job_state  times SH_JOBS dd 0           ; 0=空 1=Running 2=Stopped 3=Done
job_name   times SH_JOBS * 16 db 0
job_next   dd 1
jb_pid     dd 0
jb_pgrp    dd 0
jb_name    dd 0
jb_slot    dd 0
jb_ret     dd 0
jb_id      dd 0
jb_count   dd 0
prog_name_ptr dd 0                      ; run 用的:去掉目录部分之后的程序名
prog_size   dd 0                        ; run 用的:程序文件多大(按它往私有页里拷)
prog_entry  dd 0                        ; run 用的:进 ring 3 的入口(平铺=0x120000, ELF 用 e_entry)
stage_pages dd 0                        ; 这次镜像暂存区占几页(pmem_alloc_pages 要连续页数)
loader_busy db 0                        ; 装载锁:1 = 某条线程正在读文件/建空间
                                        ; ★ 只锁"装载"这一段,程序跑起来之前就放开 ——
                                        ;   两条 shell 各跑各的程序,不互相排队。
                                        ;   (run_esp / run_status / 收摊页数都在 TCB 里)
cat_name_ptr dd 0                       ; cat 用的:去掉目录部分之后的文件名
file_size  dd 0

; ---- grep(内建命令)状态 ----
GREP_LABEL_MAX equ 90
GREP_TYPE_FILE_LINE equ 2               ; 与 k2nl.asm 的 K2NL_TYPE_FILE_LINE 一致
grep_pattern times 64 db 0
grep_name    times 72 db 0
grep_label   times GREP_LABEL_MAX+8 db 0
grep_action  times 80 db 0
grep_pat_ptr   dd 0
grep_argp      dd 0
grep_cur_name  dd grep_name
grep_line_no   dd 0
grep_hits      dd 0
grep_orig_dir  dd 0
grep_buf_end   dd 0
grep_cur_line  dd 0
msg_grep_usage db 'grep <pattern> [file...]  (or: cat FILE | grep <pattern>)', 10, 0
msg_grep_nomatch db 'grep: no matches', 10, 0
msg_grep_noinput db 'grep: no input (give a file, or pipe into it)', 10, 0
msg_grep_stdin db '(stdin)', 0

cp_is_mv   db 0
cp_saved_dir dd 0
cp_src_last  dd 0
cp_dst_last  dd 0
cp_len       dd 0
dst_buf      times 128 db 0
cp_dst_name    times 128 db 0          ; 目标本名(查存在性前先抄稳:path_buf 会被 fat_path 覆盖)
cp_new_name    times 128 db 0          ; R 读进来的新名字
cp_display_buf times 128 db 0          ; 改名后成功提示里显示的目标
cp_dst_disp    dd dst_buf              ; 成功提示显示哪个串(默认用户原话)
cp_dst_is_dir  db 0                    ; 目标是目录(1)还是文件(0)
ow_name        dd 0                    ; 撞名提问:当前在查的路径
ow_buf         dd 0                    ; 撞名提问:读新名字的缓冲
ow_max         dd 63                   ; 读新名字的长度上限
rn_len         dd 0                    ; shell_read_name 已读字符数(kbd_getchar 会冲掉 ecx)
msg_cp_ok       db 'copied ', 0
msg_mv_ok       db 'moved ', 0
msg_cp_arrow    db ' -> ', 0
msg_cp_use      db 'usage: cp <src> <dst>   (dst DIR/ = copy into that directory)', 10, 0
msg_mv_use      db 'usage: mv <src> <dst>   (dst DIR/ = move into that directory)', 10, 0
msg_cp_same     db 'cp/mv: source and destination are the same', 10, 0
msg_cp_isdir    db 'cp/mv: source is a directory (copying directories is not supported)', 10, 0
msg_cp_toobig   db 'cp/mv: file too big (max 60 KiB, the copy buffer is FILE_BUF)', 10, 0
msg_cp_fail     db 'cp: failed (not found / disk full / bad name?)', 10, 0
msg_mv_fail     db 'mv: failed (not found / disk full / bad name?)', 10, 0
msg_mv_unlink_fail db 'mv: copy done, but could not remove the source', 10, 0

; ---- 撞名提示(R/D/O) ----
msg_same_name   db "Found file with same filename. Rename / Don't write / Overwrite? (R/D/O) ", 0
msg_new_name    db 'new name: ', 0
msg_not_written db 'not written.', 10, 0
msg_write_isdir db 'write: target is a directory', 10, 0
msg_cp_newname  db 'cp/mv: new name must be a plain filename (no directory)', 10, 0

; ---- 多 shell:每条自己的状态格子 + 两个全局 ----
;  全局的 shell_buf / shell_len / cwd_str 永远是"当前活动 shell 的",换手时由
;  shell_switch_to(键盘中断里)整份搬进 / 搬出下面这些格子。
sh_active      dd 0                     ; 键盘现在归哪条 shell(线程号)
sh_switch_flag dd 0                     ; 1 = 刚换过来,醒来要重画标题和半行
sh_target      dd 0                     ; shell_switch_to 的临时变量
                                        ; (谁在跑程序?看 TCB_SP_RUNNING,不再有全局 owner)
sh_nbuf        times SH_MAX * SH_BUF_SZ db 0
sh_nlen        times SH_MAX dd 0
sh_ndir        times SH_MAX * SH_DIR_SZ db 0
nm_sh2         db 'shell2', 0
nm_sh3         db 'shell3', 0
nm_sh4         db 'shell4', 0
sh_names       dd nm_main, nm_sh2, nm_sh3, nm_sh4

shell_buf  times SHELL_LINE_MAX db 0
shell_len  dd 0
mb_len     dd 0                       ; 正在收的多字节 UTF-8 字符占几个字节
mb_got     dd 0                       ; 已经收进来几个字节
mb_first   db 0                       ; 这个字符的首字节
cmd_len    dd 0
cmd_arg    dd 0
sleep_want dd 0                          ; sleep 要等几个 tick
sleep_from dd 0                          ; sleep 开始时的 tick 数

page_va      dd 0
page_pde     dd 0
page_pde_idx dd 0
pmap_va      dd 0                      ; pmap / pumap 的虚拟地址
pmap_pa      dd 0                      ; 对应的物理页
ptest_pa0    dd 0                      ; ptest 临时用的两页
ptest_pa1    dd 0
ptest_free0  dd 0                      ; ptest 开始前的空闲页数(用来对比有没有泄漏)
page_pte_idx dd 0

idtr_buf   times 6 db 0
empty_idt  dw 0
           dd 0

; ---------------------------------------------------------------------------
;  run_resume_kernel:程序"退出"的统一落脚点(api_exit / prog_kill_from_fault 跳过来)
;  进来时:esp 已经换回 cmd_run 在进 ring 3 前存下的内核栈,段寄存器/CR3 也都换回来了
;  —— 所以这里只剩"关掉按需分页开关 + popad 恢复 cmd_run 的寄存器现场"。
;  放在文件最后,是为了不和 cmd_run 里的局部标签抢 nasm 的前缀。
; ---------------------------------------------------------------------------
run_resume_kernel:
    call space_deactivate               ; 关按需分页 + 换回内核页目录
    ; fork 出来的子进程没有"回 shell"这回事:它的退出码留给父进程 wait,
    ; 自己转成僵尸。崩溃(prog_kill_from_fault 置了 RUNSTAT)按 128+9 记。
    mov edx, [space_cur]
    cmp dword [edx + TCB_PARENT], 0
    je .to_shell
    mov eax, 0
    cmp dword [edx + TCB_SP_RUNSTAT], 0
    je .child_exit
    mov eax, 128 + 9
.child_exit:
    call process_exit
.to_shell:
    ; ★ 必须补这一句:程序是**走中断门**进来的(int 0x30、或者 14 号页错误),
    ;   中断门硬件会把 IF 清 0;而这条返回路是 `jmp` 不是 `iret`,没人替我们恢复 IF。
    ;   不补的话,shell 回来以后 IF=0:定时器和键盘的中断全被压着(8259 那边 irr=03 挂着、
    ;   没人来取),`hlt` 一进去就永远醒不过来 —— 表现出来就是"跑完一个程序整台机器死了",
    ;   连 4 条 shell 都跟着没反应。踩过一次,别删。
    sti
    popad                               ; 恢复 cmd_run 开头 pushad 的现场
    jmp cmd_run_after_prog
