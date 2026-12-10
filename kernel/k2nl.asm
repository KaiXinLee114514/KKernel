; ============================================================================
;  k2nl.asm —— KR²NL:可交互输出(内核组件 / 用户程序共用的链接层)
;
;  用途:命令在输出时登记"可执行项"(文件名 → cat/cd/run 等),命令结束
;        若登记了东西,就进入菜单模式:方向键选择、Enter 执行、q 退出。
;  约束:只在 shell 线程上下文使用;k2nl_menu 会阻塞等键盘(和 view 一样)。
;        普通输出完全不变;RC.CONF 里写 `k2nl = off` 可整体关掉。
;
;  M14b:用户程序也能登记条目 —— 走 int 0x30 32(k2nl_begin)/33(k2nl_item_begin)/
;        34(k2nl_add)/35(k2nl_commit),见 kernel/api.asm 与 include/kkernel.h。
;        类型 FILE_LINE(2)的 action 是 "<文件名>\x01<行号>",Enter 时由内核
;        读出文件、显示命中行附近几行(上下文展开),不需要外部命令。
;
;  条目结构(12 字节):
;      +0 row(1) +1 col(1) +2 width(1) +3 type(1)
;      +4 label(4) +8 action(4)     ← 指向 k2nl_pool 里的拷贝
; ============================================================================

K2NL_MAX        equ 32
K2NL_POOL_SIZE  equ 6144
K2NL_ENT_SIZE   equ 16

K2NL_E_ROW      equ 0
K2NL_E_COL      equ 1
K2NL_E_W        equ 2
K2NL_E_TYPE     equ 3
K2NL_E_LABEL    equ 4
K2NL_E_ACT      equ 8
K2NL_E_LINE     equ 12

K2NL_TYPE_TEXT  equ 0
K2NL_TYPE_CMD   equ 1
K2NL_TYPE_FILE_LINE equ 2

; ---------------------------------------------------------------------------
;  数据
; ---------------------------------------------------------------------------
k2nl_count      dd 0
k2nl_sel        dd 0
k2nl_pool_used  dd 0
k2nl_tmp_row    dd 0
k2nl_tmp_col    dd 0
k2nl_tmp_type   dd 0
k2nl_tmp_lab    dd 0
k2nl_tmp_act    dd 0
k2nl_tmp_line   dd 0
k2nl_draw_idx   dd 0
k2nl_draw_col   db COL_NORMAL
k2nl_ls_name    times 96 db 0
k2nl_ls_act     times 96 db 0
k2nl_ents       times K2NL_MAX * K2NL_ENT_SIZE db 0
k2nl_pool       times K2NL_POOL_SIZE db 0

msg_k2nl_rc_key db 'k2nl', 0
msg_k2nl_hint   db 10, 27, '[36m', 'KR', 0xC2, 0xB2, 'NL: ', 27, '[0m', 0
msg_k2nl_items2 db ' items  ', 27, '[1;33m', '<up/down>', 27, '[0m', ' select  '
                db 27, '[1;33m', '<Enter>', 27, '[0m', ' open  '
                db 27, '[1;33m', 'q', 27, '[0m', ' quit', 0

; ---------------------------------------------------------------------------
;  k2nl_reset:清空登记表(池也重置)
; ---------------------------------------------------------------------------
k2nl_reset:
    mov dword [k2nl_count], 0
    mov dword [k2nl_pool_used], 0
    ret

; ---------------------------------------------------------------------------
;  k2nl_rc_enabled:eax = 1 启用 / 0 关闭(RC.CONF: k2nl = off/no/0/false)
; ---------------------------------------------------------------------------
k2nl_rc_enabled:
    push esi
    push ebx
    mov esi, msg_k2nl_rc_key
    call rc_get
    pop ebx
    pop esi
    test eax, eax
    jz .on
    mov bl, [eax]
    or bl, 0x20
    cmp bl, 'o'
    je .check_second
    cmp bl, '0'
    je .off
    cmp bl, 'n'
    je .off
    cmp bl, 'f'
    je .off
    jmp .on
.check_second:
    mov bl, [eax+1]
    or bl, 0x20
    cmp bl, 'f'                         ; off
    je .off
    jmp .on
.off:
    xor eax, eax
    ret
.on:
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
;  k2nl_item_begin:记录"一个条目在屏幕上开始的位置"
; ---------------------------------------------------------------------------
k2nl_item_begin:
    push eax
    call tty_get_row
    mov [k2nl_tmp_row], eax
    call tty_get_col
    mov [k2nl_tmp_col], eax
    mov eax, [term_line_abs]            ; 菜单里按累计行号反算屏上行
    mov [k2nl_tmp_line], eax
    pop eax
    ret

; ---------------------------------------------------------------------------
;  k2nl_add:eax = type,esi = label,edi = action(可为 0)
;           用 k2nl_item_begin 记录的起点算宽度并登记
; ---------------------------------------------------------------------------
k2nl_add:
    pushad
    cmp dword [k2nl_count], K2NL_MAX
    jae .full
    mov [k2nl_tmp_type], eax
    ; 池余量不够放一对 label+action(最多 64+64)就放弃这一项,别溢出
    mov eax, [k2nl_pool_used]
    cmp eax, K2NL_POOL_SIZE - 130
    jae .full

    ; ---- label 拷进池 ----
    mov edx, [k2nl_pool_used]
    mov ebx, k2nl_pool
    add ebx, edx
    mov [k2nl_tmp_lab], ebx
    mov ecx, 0
.cp_lab:
    cmp ecx, 63
    jae .cp_lab_done
    mov al, [esi + ecx]
    test al, al
    jz .cp_lab_done
    mov [ebx + ecx], al
    inc ecx
    jmp .cp_lab
.cp_lab_done:
    mov byte [ebx + ecx], 0
    lea edx, [ecx + 1]
    add [k2nl_pool_used], edx
    mov eax, 254                        ; 池快满了就不再拷 action
    cmp [k2nl_pool_used], eax
    jae .no_act

    ; ---- action 拷进池 ----
    test edi, edi
    jz .no_act
    mov edx, [k2nl_pool_used]
    mov ebx, k2nl_pool
    add ebx, edx
    mov [k2nl_tmp_act], ebx
    mov ecx, 0
.cp_act:
    cmp ecx, 63
    jae .cp_act_done
    mov al, [edi + ecx]
    test al, al
    jz .cp_act_done
    mov [ebx + ecx], al
    inc ecx
    jmp .cp_act
.cp_act_done:
    mov byte [ebx + ecx], 0
    lea edx, [ecx + 1]
    add [k2nl_pool_used], edx
    jmp .store
.no_act:
    mov dword [k2nl_tmp_act], 0

.store:
    ; ---- 填表项 ----
    mov eax, [k2nl_count]
    imul eax, K2NL_ENT_SIZE
    add eax, k2nl_ents
    mov edx, [k2nl_tmp_row]
    mov [eax + K2NL_E_ROW], dl
    mov edx, [k2nl_tmp_col]
    mov [eax + K2NL_E_COL], dl
    mov ecx, [k2nl_tmp_type]
    mov [eax + K2NL_E_TYPE], cl
    mov ecx, [k2nl_tmp_lab]
    mov [eax + K2NL_E_LABEL], ecx
    mov ecx, [k2nl_tmp_act]
    mov [eax + K2NL_E_ACT], ecx
    mov ecx, [k2nl_tmp_line]
    mov [eax + K2NL_E_LINE], ecx
    ; 宽度 = 当前列 - 起点列
    push eax
    call tty_get_col
    pop edx
    sub eax, [k2nl_tmp_col]
    cmp eax, 0
    jg .w_ok
    mov eax, 1
    cmp eax, 255
    jbe .w_ok
    mov eax, 255
.w_ok:
    mov [edx + K2NL_E_W], al
    inc dword [k2nl_count]
.full:
    popad
    ret

; ---------------------------------------------------------------------------
;  k2nl_ls_commit:fat_list 每打(登记)完一个文件后调用
;    esi = FAT_BUF 里的短目录项, eax = attr
;    用显示名(label 已在 k2nl_ls_name) + 8.3 短名(拼 action,避免空格)登记
; ---------------------------------------------------------------------------
k2nl_ls_commit:
    pushad
    mov [k2nl_tmp_attr], eax
    call k2nl_rc_enabled
    test eax, eax
    jz .done
    cmp dword [k2nl_count], K2NL_MAX
    jae .done

    ; ---- 1) 8.3 短名 → k2nl_ls_short ----
    mov edi, k2nl_ls_short
    mov edx, 8
.trim_n:
    test edx, edx
    jz .name
    mov al, [esi + edx - 1]
    cmp al, ' '
    jne .name
    dec edx
    jmp .trim_n
.name:
    xor ecx, ecx
.name_loop:
    cmp ecx, edx
    jae .name_end
    mov al, [esi + ecx]
    cmp al, ' '
    je .name_end
    mov [edi], al
    inc edi
    inc ecx
    jmp .name_loop
.name_end:
    mov edx, 3
.trim_ext:
    test edx, edx
    jz .ext
    mov al, [esi + 8 + edx - 1]
    cmp al, ' '
    jne .ext
    dec edx
    jmp .trim_ext
.ext:
    test edx, edx
    jz .ext_done
    mov al, '.'
    mov [edi], al
    inc edi
    xor ecx, ecx
.ext_loop:
    cmp ecx, edx
    jae .ext_done
    mov al, [esi + 8 + ecx]
    cmp al, ' '
    je .ext_done
    mov [edi], al
    inc edi
    inc ecx
    jmp .ext_loop
.ext_done:
    mov byte [edi], 0

    ; ---- 2) 选前缀:目录 cd / .BIN run / 其他 cat ----
    mov edi, msg_k2nl_cat
    test dword [k2nl_tmp_attr], 0x10
    jnz .dir
    mov esi, k2nl_ls_short
    call k2nl_strlen
    cmp eax, 4
    jb .prefix
    mov esi, k2nl_ls_short
    add esi, eax
    sub esi, 4
    mov al, [esi]
    or al, 0x20
    cmp al, '.'
    jne .prefix
    mov al, [esi + 1]
    or al, 0x20
    cmp al, 'b'
    jne .prefix
    mov al, [esi + 2]
    or al, 0x20
    cmp al, 'i'
    jne .prefix
    mov al, [esi + 3]
    or al, 0x20
    cmp al, 'n'
    jne .prefix
    mov edi, msg_k2nl_run
    jmp .prefix
.dir:
    mov edi, msg_k2nl_cd

.prefix:
    ; ---- 3) action = 前缀 + 短名,写进 k2nl_ls_act ----
    mov esi, edi
    mov edi, k2nl_ls_act
.copy_pfx:
    mov al, [esi]
    test al, al
    jz .pfx_done
    mov [edi], al
    inc esi
    inc edi
    jmp .copy_pfx
.pfx_done:
    mov esi, k2nl_ls_short
.copy_name:
    mov al, [esi]
    mov [edi], al
    inc esi
    inc edi
    test al, al
    jnz .copy_name

    ; ---- 4) 登记 ----
    mov eax, K2NL_TYPE_CMD
    mov esi, k2nl_ls_name
    mov edi, k2nl_ls_act
    call k2nl_add
.done:
    popad
    ret

k2nl_tmp_attr    dd 0
k2nl_ls_short    times 20 db 0

msg_k2nl_cat db 'cat ', 0
msg_k2nl_cd  db 'cd ', 0
msg_k2nl_run db 'run ', 0

; ---------------------------------------------------------------------------
;  k2nl_strlen:esi = 串 → eax = 长度(不含结尾 0)
; ---------------------------------------------------------------------------
k2nl_strlen:
    xor eax, eax
.loop:
    cmp byte [esi + eax], 0
    je .done
    inc eax
    jmp .loop
.done:
    ret

; ---------------------------------------------------------------------------
;  k2nl_draw:重画一个条目标签,eax = 条目号,cl = 颜色
; ---------------------------------------------------------------------------
k2nl_draw:
    pushad
    mov [k2nl_draw_idx], eax
    mov [k2nl_draw_col], cl
    imul eax, K2NL_ENT_SIZE
    add eax, k2nl_ents
    mov [k2nl_draw_ent], eax
    ; ---- 物理行 = (屏高-1) - (当前累计行 - 该项的累计行) ----
    mov edx, [term_line_abs]
    sub edx, [eax + K2NL_E_LINE]        ; 打过多少行"之后"
    cmp edx, 0
    jl .off                             ; 还没出现?(不该发生)
    mov eax, [tty_rows]
    dec eax
    sub eax, edx
    js .off                             ; 已滚出屏幕顶部
    mov [k2nl_draw_row], eax
    mov eax, [k2nl_draw_ent]
    movzx ebx, byte [eax + K2NL_E_COL]
    mov eax, [k2nl_draw_row]
    call tty_set_rowcol
    mov eax, [k2nl_draw_ent]
    mov al, [k2nl_draw_col]
    call term_set_color
    call k2nl_clear_eol
    mov eax, [k2nl_draw_ent]
    mov esi, [eax + K2NL_E_LABEL]
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    jmp .done
.off:
.done:
    popad
    ret

k2nl_draw_ent   dd 0
k2nl_draw_row   dd 0

; ---------------------------------------------------------------------------
;  k2nl_goto_bottom:把光标挪到屏幕最后一行(空行;必要时滚屏)
; ---------------------------------------------------------------------------
k2nl_goto_bottom:
    push eax
    push ebx
    call tty_get_row
    mov ebx, [tty_rows]
    dec ebx
    cmp eax, ebx
    jae .done
    sub ebx, eax
.loop:
    push ebx
    mov al, 10
    call term_putc
    pop ebx
    dec ebx
    jnz .loop
.done:
    pop ebx
    pop eax
    ret

; ---------------------------------------------------------------------------
;  k2nl_maybe_menu:登记了条目就进菜单(由 shell 主循环在 shell_execute 之后调)
; ---------------------------------------------------------------------------
k2nl_maybe_menu:
    cmp dword [k2nl_count], 0
    je .ret
    call k2nl_menu
    call k2nl_reset
.ret:
    ret

; ---------------------------------------------------------------------------
;  k2nl_menu:交互模式
;    ↑/↓(或 k/j/Tab) 选择,Enter 执行,q/ESC 退出
; ---------------------------------------------------------------------------
k2nl_menu:
    pushad
    call k2nl_print_hint
    ; ---- 初始高亮 ----
    mov dword [k2nl_sel], 0
    mov eax, 0
    mov cl, 0x0E
    call k2nl_draw
.loop:
    call kbd_getkey
    cmp eax, 0x101
    je .up
    cmp eax, 0x102
    je .down
    cmp eax, 'k'
    je .up
    cmp eax, 'j'
    je .down
    cmp eax, 9
    je .down
    cmp eax, 13
    je .enter
    cmp eax, 'q'
    je .quit
    cmp eax, 27
    je .quit
    jmp .loop
.up:
    mov eax, [k2nl_sel]
    mov cl, COL_NORMAL
    call k2nl_draw
    dec dword [k2nl_sel]
    jns .up_ok
    mov eax, [k2nl_count]
    dec eax
    mov [k2nl_sel], eax
.up_ok:
    mov eax, [k2nl_sel]
    mov cl, 0x0E
    call k2nl_draw
    jmp .loop
.down:
    mov eax, [k2nl_sel]
    mov cl, COL_NORMAL
    call k2nl_draw
    inc dword [k2nl_sel]
    mov eax, [k2nl_sel]
    cmp eax, [k2nl_count]
    jb .down_ok
    mov dword [k2nl_sel], 0
.down_ok:
    mov eax, [k2nl_sel]
    mov cl, 0x0E
    call k2nl_draw
    jmp .loop
.enter:
    mov eax, [k2nl_sel]
    mov cl, COL_NORMAL
    call k2nl_draw
    ; ---- 取条目 ----
    mov eax, [k2nl_sel]
    imul eax, K2NL_ENT_SIZE
    add eax, k2nl_ents
    mov [k2nl_exp_ent], eax
    mov cl, [eax + K2NL_E_TYPE]
    cmp cl, K2NL_TYPE_FILE_LINE
    je .expand
    ; ---- 命令类:把 action 拷进 shell_buf 并执行 ----
    mov esi, [eax + K2NL_E_ACT]
    test esi, esi
    jz .quit
    mov edi, shell_buf
    xor ecx, ecx
.copy:
    mov al, [esi + ecx]
    mov [edi + ecx], al
    test al, al
    jz .copied
    inc ecx
    cmp ecx, 250
    jb .copy
    mov byte [edi + 250], 0
.copied:
    call k2nl_goto_bottom
    mov al, 10
    call term_putc
    call shell_execute
    jmp .done
.expand:
    mov eax, [k2nl_exp_ent]
    call k2nl_expand
    ; 展开像 cat 一样往后打了内容:重画提示行与当前高亮,继续选
    call k2nl_print_hint
    mov eax, [k2nl_sel]
    mov cl, 0x0E
    call k2nl_draw
    jmp .loop
.quit:
    call k2nl_goto_bottom
    mov al, 10
    call term_putc
.done:
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ============================================================================
;  M14b —— 用户程序接口(int 0x30 32/33/34/35 的内核侧实现)
; ============================================================================

; ---------------------------------------------------------------------------
;  k2nl_clear_eol:发 ANSI "清到行尾"(光标不动),清掉上一次输出留下的残字
; ---------------------------------------------------------------------------
k2nl_clear_eol:
    push eax
    mov al, 27
    call term_putc
    mov al, '['
    call term_putc
    mov al, 'K'
    call term_putc
    pop eax
    ret

; ---------------------------------------------------------------------------
;  k2nl_print_hint:先滚到能看见的地方,再打印提示行(菜单与展开后重画共用)
; ---------------------------------------------------------------------------
k2nl_print_hint:
    pushad
    mov al, 10
    call term_putc
    call tty_get_row
    mov ebx, [tty_rows]
    sub ebx, 3
    cmp eax, ebx
    jb .hint
    mov ecx, 3
.scroll:
    mov al, 10
    call term_putc
    dec ecx
    jnz .scroll
.hint:
    mov esi, msg_k2nl_hint
    call term_print
    mov eax, [k2nl_count]
    call term_print_dec
    mov esi, msg_k2nl_items2
    call term_print
    call k2nl_clear_eol
    mov al, 10
    call term_putc
    popad
    ret

; ---------------------------------------------------------------------------
;  k2nl_commit:用户程序登记完条目后调用 —— 有东西且没被 RC 关掉就进菜单
; ---------------------------------------------------------------------------
k2nl_commit:
    pushad
    call k2nl_rc_enabled
    test eax, eax
    jz .reset
    cmp dword [k2nl_count], 0
    je .reset
    call k2nl_menu
.reset:
    call k2nl_reset
    popad
    ret

; ---------------------------------------------------------------------------
;  k2nl_expand:展开一个 FILE_LINE 条目(内核自己读文件并显示命中行上下文)
;    eax = 条目地址;action = "<文件名>\x01<行号>"
; ---------------------------------------------------------------------------
k2nl_expand:
    pushad
    mov [k2nl_exp_ent], eax
    mov esi, [eax + K2NL_E_ACT]
    test esi, esi
    jz .done
    ; ---- 拆 path 和行号 ----
    mov edi, k2nl_exp_path
    xor ecx, ecx
.split:
    mov al, [esi]
    test al, al
    jz .split_no_line
    cmp al, 1
    je .split_line
    cmp ecx, 70
    jae .split_skip
    mov [edi + ecx], al
    inc ecx
.split_skip:
    inc esi
    jmp .split
.split_no_line:
    mov dword [k2nl_exp_line], 0
    jmp .split_end
.split_line:
    inc esi
    xor eax, eax
.num:
    mov dl, [esi]
    cmp dl, '0'
    jb .num_done
    cmp dl, '9'
    ja .num_done
    imul eax, eax, 10
    movzx edx, dl
    sub edx, '0'
    add eax, edx
    inc esi
    jmp .num
.num_done:
    mov [k2nl_exp_line], eax
.split_end:
    mov byte [edi + ecx], 0
    ; ---- 读文件(记下当前目录,读完还回来)----
    mov eax, [fat_dir]
    mov [k2nl_exp_dir], eax
    mov esi, k2nl_exp_path
    call fat_path
    jc .notfound_unlocked
    mov [k2nl_exp_name], eax
    call fs_lock
    mov esi, [k2nl_exp_name]
    call fat_stat
    cmp eax, -1
    je .readfail
    cmp eax, FILE_MAX
    ja .readfail
    mov [k2nl_exp_size], eax
    mov esi, [k2nl_exp_name]
    mov edi, FILE_BUF
    call fat_read_file
    call fs_unlock
    mov eax, [k2nl_exp_dir]
    mov [fat_dir], eax
    cmp dword [k2nl_exp_size], 0
    je .notfound_unlocked
    ; 缓冲区尾部补 0(最后一行的 term_print)
    mov eax, [k2nl_exp_size]
    cmp eax, FILE_MAX
    jae .hdr
    mov byte [FILE_BUF + eax], 0
.hdr:
    ; ---- 头部: --- path:line --- ----
    mov al, 10
    call term_putc
    mov esi, msg_k2nl_exp_hdr
    call term_print
    mov esi, k2nl_exp_path
    call term_print
    mov esi, msg_k2nl_exp_colon
    call term_print
    mov eax, [k2nl_exp_line]
    call term_print_dec
    mov esi, msg_k2nl_exp_tail
    call term_print
    call k2nl_clear_eol
    mov al, 10
    call term_putc
    ; ---- 窗口:命中行 ±2 ----
    mov eax, [k2nl_exp_line]
    cmp eax, 2
    jbe .win0_one
    sub eax, 2
    jmp .win0_set
.win0_one:
    mov eax, 1
.win0_set:
    mov [k2nl_exp_win0], eax
    mov eax, [k2nl_exp_line]
    add eax, 2
    mov [k2nl_exp_win1], eax
    mov dword [k2nl_exp_curline], 1
    mov dword [k2nl_exp_i], 0
.scan:
    mov ecx, [k2nl_exp_i]
    cmp ecx, [k2nl_exp_size]
    jae .scan_done
    ; 行起点 = 当前 i
    mov [k2nl_exp_ls], ecx
.find_eol:
    mov ecx, [k2nl_exp_i]
    cmp ecx, [k2nl_exp_size]
    jae .eol_found
    cmp byte [FILE_BUF + ecx], 10
    je .eol_found
    inc dword [k2nl_exp_i]
    jmp .find_eol
.eol_found:
    ; 是否在窗口内?
    mov eax, [k2nl_exp_curline]
    cmp eax, [k2nl_exp_win0]
    jb .skip
    cmp eax, [k2nl_exp_win1]
    ja .skip
    ; 行号标记
    mov ecx, [k2nl_exp_curline]
    mov al, ' '
    cmp ecx, [k2nl_exp_line]
    jne .marker
    mov al, '>'
.marker:
    call term_putc
    mov eax, [k2nl_exp_curline]
    call term_print_dec
    mov al, ':'
    call term_putc
    ; 行内容(把换行临时换成 0 再 term_print)
    mov ecx, [k2nl_exp_i]
    mov al, [FILE_BUF + ecx]
    mov [k2nl_exp_ch], al
    mov byte [FILE_BUF + ecx], 0
    mov esi, FILE_BUF
    add esi, [k2nl_exp_ls]
    call term_print
    mov ecx, [k2nl_exp_i]
    mov al, [k2nl_exp_ch]
    mov [FILE_BUF + ecx], al
    call k2nl_clear_eol
    mov al, 10
    call term_putc
.skip:
    ; 跳过换行符
    mov ecx, [k2nl_exp_i]
    cmp ecx, [k2nl_exp_size]
    jae .scan_done
    inc dword [k2nl_exp_i]
    inc dword [k2nl_exp_curline]
    jmp .scan
.scan_done:
    mov al, 10
    call term_putc
    mov esi, msg_k2nl_exp_any
    call term_print
    call k2nl_clear_eol
    call kbd_getkey
    jmp .done
.readfail:
    call fs_unlock
    mov eax, [k2nl_exp_dir]
    mov [fat_dir], eax
.notfound_unlocked:
    mov al, COL_ERR
    call term_set_color
    mov esi, msg_k2nl_exp_err
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    call kbd_getkey
    jmp .done
.done:
    popad
    ret

; M14b 用的数据
k2nl_exp_ent    dd 0
k2nl_exp_name   dd 0
k2nl_exp_dir    dd 0
k2nl_exp_size   dd 0
k2nl_exp_line   dd 0
k2nl_exp_i      dd 0
k2nl_exp_ls     dd 0
k2nl_exp_curline dd 0
k2nl_exp_win0   dd 0
k2nl_exp_win1   dd 0
k2nl_exp_ch     db 0
k2nl_exp_path   times 80 db 0

msg_k2nl_exp_hdr   db '--- ', 0
msg_k2nl_exp_colon db ':', 0
msg_k2nl_exp_tail  db ' ---', 0
msg_k2nl_exp_any   db '-- any key to return --', 0
msg_k2nl_exp_err   db 'k2nl: cannot read file', 10, 0
