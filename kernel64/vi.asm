; ============================================================================
;  KKernel x86-64 — 类 VI 编辑器(基本可用版)
;
;  命令:vi <file>    打开/新建 FAT16 文件(8.3 名)
;  模式:NORMAL(默认)/ INSERT / CMD(: 开头)
;
;  NORMAL:  h j k l / 方向键 移动; i a I A 插入; o O 新行; x 删字符;
;           dd 删整行; : 命令行
;  INSERT:  可打印字符插入; Enter 换行; Backspace 退格; Esc 回 NORMAL;
;           Shift(单独按放)切拼音;IME 用法:敲拼音→空格=首候选、1-9 选、,/. 翻页
;  CMD:     :w 保存  :q 退出  :wq / :x 保存退出  :q! 强退
;           :e <file> 打开  :w <file> 另存
; ============================================================================

VI_MAX        equ 262144          ; 256 KiB(支持大文件)
VI_TEXT_ROWS  equ 23          ; 默认值(实际按屏幕高度在 cmd_vi 里算:con_rows-2)
VI_MODE_NORMAL equ 0
VI_MODE_INSERT equ 1
VI_MODE_CMD    equ 2

section .bss
align 16
vi_buf     resb VI_MAX
vi_path    resb 64
vi_cmd     resb 80
vi_msg     resb 80
section .text

vi_len     dd 0
vi_cur     dd 0
vi_mode    dd 0
vi_topline dd 0
vi_text_rows dd 23           ; 文本区行数(状态行=vi_text_rows, 命令行=vi_text_rows+1)
vi_curline dd 0
vi_curcol  dd 0
vi_dirty   dd 0
vi_pending db 0
vi_cmdlen  dd 0
vi_quit    db 0
vi_tmp     times 8 db 0
vi_draw_idx dd 0
vi_draw_row dd 0
vi_draw_col dd 0
vi_draw_len dd 0
vi_draw_w   dd 0

msg_vi_usage  db 'vi: usage: vi <file>', 10, 0
msg_vi_new    db 'vi: new file', 10, 0
msg_vi_loaded db 'vi: loaded ', 0
msg_vi_bytes  db ' bytes', 10, 0
msg_vi_saved  db 'vi: written ', 0
msg_vi_save_err db 'vi: save failed', 10, 0
msg_vi_no_name  db 'vi: no file name (use :w <file>)', 10, 0
msg_vi_dirty  db 'vi: unsaved changes (use :q! to force)', 10, 0
msg_vi_unknown db 'vi: unknown command', 10, 0
msg_vi_noname  db '[No Name]', 0
msg_vi_dash    db '-- ', 0
msg_vi_mid     db ' -- ', 0
msg_vi_colon   db ':', 0
msg_vi_dirty2  db ' *', 0
msg_vi_mode_n  db 'NORMAL', 0
msg_vi_mode_i  db 'INSERT', 0
msg_vi_mode_c  db 'CMD', 0
msg_vi_ime_on  db '[IME ON]', 0
msg_vi_ime_off db '[IME OFF]', 0

; ---------------------------------------------------------------------------
;  vi_cur_pos:→ eax = 行号(0 起), ebx = 显示列(0 起)
; ---------------------------------------------------------------------------
vi_cur_pos:
    push rcx
    push rdx
    push rsi
    xor eax, eax
    xor ebx, ebx
    xor ecx, ecx
    mov esi, [vi_cur]
.scan:
    cmp ecx, esi
    jae .done
    movzx edx, byte [vi_buf + rcx]
    cmp edx, 10
    je .nl
    cmp edx, 0x80
    jb .ascii
    cmp edx, 0xC0
    jb .ascii              ; 续字节(异常)按 ASCII
    cmp edx, 0xE0
    jb .w2
    cmp edx, 0xF0
    jb .w3
    add ebx, 2
    add ecx, 4
    jmp .scan
.w2:
    inc ebx
    add ecx, 2
    jmp .scan
.w3:
    add ebx, 2
    add ecx, 3
    jmp .scan
.ascii:
    inc ebx
    inc ecx
    jmp .scan
.nl:
    inc eax
    xor ebx, ebx
    inc ecx
    jmp .scan
.done:
    pop rsi
    pop rdx
    pop rcx
    ret

; ---------------------------------------------------------------------------
;  vi_line_off:eax = 行号 → eax = 该行首字节偏移(-1 = 没有这行)
; ---------------------------------------------------------------------------
vi_line_off:
    push rbx
    push rcx
    push rdx
    test eax, eax
    js .no
    xor ecx, ecx
    xor edx, edx
.scan:
    cmp ecx, eax
    je .done
    cmp edx, [vi_len]
    jae .no
    movzx ebx, byte [vi_buf + rdx]
    inc edx
    cmp ebx, 10
    jne .scan
    inc ecx
    jmp .scan
.done:
    mov eax, edx
    jmp .out
.no:
    mov eax, -1
.out:
    pop rdx
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  vi_col_to_off:eax = 行号, ebx = 目标显示列
;               → eax = 字节偏移(-1), ebx = 实际列
; ---------------------------------------------------------------------------
vi_col_to_off:
    push rcx
    push rdx
    push rsi
    push rdi
    mov ecx, ebx
    mov ebx, eax
    ; line off
    mov eax, ebx
    call vi_line_off
    cmp eax, -1
    je .no
    mov esi, eax
    xor edx, edx
    mov edi, [vi_len]
.loop:
    cmp edx, ecx
    jae .done
    cmp esi, edi
    jae .done
    movzx eax, byte [vi_buf + rsi]
    cmp eax, 10
    je .done
    cmp eax, 0x80
    jb .one
    cmp eax, 0xC0
    jb .one
    cmp eax, 0xE0
    jb .two
    cmp eax, 0xF0
    jb .three
    add edx, 2
    add esi, 4
    jmp .loop
.two:
    inc edx
    add esi, 2
    jmp .loop
.three:
    add edx, 2
    add esi, 3
    jmp .loop
.one:
    inc edx
    inc esi
    jmp .loop
.done:
    mov eax, esi
    mov ebx, edx
    jmp .out
.no:
    mov eax, -1
.out:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    ret

; ---------------------------------------------------------------------------
;  vi_draw_char:按 vi_draw_idx/vi_draw_row/vi_draw_col 画一个字符
;  成功后 vi_draw_idx 前进,vi_draw_col += 显示宽;若正好是光标格则高亮+下划线
; ---------------------------------------------------------------------------
vi_draw_char:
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
    mov eax, [vi_draw_idx]
    movzx r10d, byte [vi_buf + rax]
    mov dword [vi_draw_len], 1
    mov dword [vi_draw_w], 1
    cmp r10d, 0x80
    jb .have             ; ASCII
    cmp r10d, 0xC0
    jb .have             ; 续字节(异常)按 1 字节
    cmp r10d, 0xE0
    jb .len2             ; 2 字节 UTF-8 → 宽 1
    cmp r10d, 0xF0
    jb .len3             ; 3 字节 → 宽 2
    mov dword [vi_draw_len], 4
    mov dword [vi_draw_w], 2
    jmp .have
.len2:
    mov dword [vi_draw_len], 2
    mov dword [vi_draw_w], 1
    jmp .have
.len3:
    mov dword [vi_draw_len], 3
    mov dword [vi_draw_w], 2
.have:
    ; 是光标格吗?
    mov eax, [vi_draw_row]
    cmp eax, [vi_curline]
    jne .normal
    mov eax, [vi_draw_col]
    cmp eax, [vi_curcol]
    jne .normal
    ; ---- 光标:黄色 + 底线 ----
    mov dword [con_fg], 0x0000FFFF
    call .put_bytes
    ; 底线
    mov ecx, [vi_draw_w]
    xor r9d, r9d
.under:
    mov eax, [vi_draw_row]
    mov ebx, [vi_draw_col]
    add ebx, r9d
    call con_gotoxy
    call con_underline
    inc r9d
    dec ecx
    jnz .under
    mov dword [con_fg], 0x00FFFFFF
    ; 光标回到字后
    mov eax, [vi_draw_row]
    mov ebx, [vi_draw_col]
    add ebx, [vi_draw_w]
    call con_gotoxy
    jmp .advance
.normal:
    call .put_bytes
.advance:
    mov eax, [vi_draw_len]
    add [vi_draw_idx], eax
    mov eax, [vi_draw_w]
    add [vi_draw_col], eax
    jmp .out
.put_bytes:
    mov ecx, [vi_draw_len]
    mov r9d, [vi_draw_idx]
.pb_loop:
    mov al, [vi_buf + r9]
    call con_putc
    inc r9d
    dec ecx
    jnz .pb_loop
    ret
.out:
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
;  vi_render:整屏重画
; ---------------------------------------------------------------------------
vi_render:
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
    call con_clear
    mov dword [con_fg], 0x00FFFFFF
    ; 防御:vi_len/vi_cur 若被写坏(越界/下溢),重置成安全值,避免渲染扫描越界内存
    mov eax, [vi_len]
    cmp eax, VI_MAX
    jbe .len_sane
    mov dword [vi_len], 0
    mov dword [vi_cur], 0
.len_sane:
    mov eax, [vi_cur]
    cmp eax, [vi_len]
    jbe .cur_sane
    mov eax, [vi_len]
    mov [vi_cur], eax
.cur_sane:
    ; 当前光标位置
    call vi_cur_pos
    mov [vi_curline], eax
    mov [vi_curcol], ebx
    ; 顶行滚动
    mov edx, [vi_topline]
    cmp eax, edx
    jge .chk_bottom
    mov [vi_topline], eax
.chk_bottom:
    mov edx, [vi_topline]
    add edx, [vi_text_rows]
    cmp eax, edx
    jl .rows
    mov edx, eax
    mov ecx, [vi_text_rows]
    dec ecx
    sub edx, ecx
    mov [vi_topline], edx
.rows:
    xor r10d, r10d
.row_loop:
    cmp r10d, [vi_text_rows]
    jae .status
    mov eax, [vi_topline]
    add eax, r10d
    call vi_line_off
    cmp eax, -1
    je .row_next
    ; 清行
    push rax
    mov eax, r10d
    xor ebx, ebx
    call con_gotoxy
    call con_clear_line
    pop rax
    ; 画字符
    mov [vi_draw_idx], eax
    mov dword [vi_draw_col], 0
    mov [vi_draw_row], r10d
.char_loop:
    mov eax, [vi_draw_col]
    cmp eax, [con_cols]
    jae .row_next
    mov eax, [vi_draw_idx]
    cmp eax, [vi_len]
    jae .row_next
    movzx eax, byte [vi_buf + rax]
    test eax, eax
    jz .row_next
    cmp eax, 10
    je .row_next
    call vi_draw_char
    jmp .char_loop
.row_next:
    inc r10d
    jmp .row_loop
.status:
    ; ---- 状态行 ----
    mov eax, [vi_text_rows]
    xor ebx, ebx
    call con_gotoxy
    call con_clear_line
    mov dword [con_fg], 0x0000FF00
    lea rsi, [msg_vi_dash]
    call con_print
    mov eax, [vi_mode]
    cmp eax, VI_MODE_INSERT
    je .show_ins
    cmp eax, VI_MODE_CMD
    je .show_cmd
    lea rsi, [msg_vi_mode_n]
    jmp .show_mode
.show_ins:
    lea rsi, [msg_vi_mode_i]
    jmp .show_mode
.show_cmd:
    lea rsi, [msg_vi_mode_c]
.show_mode:
    call con_print
    lea rsi, [msg_vi_mid]
    call con_print
    ; 文件名
    cmp byte [vi_path], 0
    jne .show_path
    lea rsi, [msg_vi_noname]
    call con_print
    jmp .show_pos
.show_path:
    lea rsi, [vi_path]
    call con_print
    ; dirty 标记
    cmp dword [vi_dirty], 0
    je .show_pos
    lea rsi, [msg_vi_dirty2]
    call con_print
.show_pos:
    mov al, ' '
    call con_putc
    mov eax, [vi_curline]
    inc eax
    call con_print_dec32
    mov al, ':'
    call con_putc
    mov eax, [vi_curcol]
    inc eax
    call con_print_dec32
    ; IME 状态
    cmp byte [ime_ready], 0
    je .prompt
    mov al, ' '
    call con_putc
    cmp byte [ime_on], 0
    je .ime_off
    lea rsi, [msg_vi_ime_on]
    call con_print
    jmp .prompt
.ime_off:
    lea rsi, [msg_vi_ime_off]
    call con_print
.prompt:
    ; ---- 第 24 行:命令行 / IME 候选 / 消息 ----
    mov eax, [vi_text_rows]
    inc eax
    xor ebx, ebx
    call con_gotoxy
    call con_clear_line
    mov dword [con_fg], 0x00FFFFFF
    mov eax, [vi_mode]
    cmp eax, VI_MODE_CMD
    jne .check_ime
    lea rsi, [msg_vi_colon]
    call con_print
    lea rsi, [vi_cmd]
    call con_print
    jmp .done
.check_ime:
    cmp eax, VI_MODE_INSERT
    jne .check_msg
    cmp byte [ime_ready], 0
    je .check_msg
    cmp byte [ime_on], 0
    je .check_msg
    cmp dword [ime_pylen], 0
    je .check_msg
    mov eax, [vi_text_rows]
    inc eax
    call ime_render
    jmp .done
.check_msg:
    cmp byte [vi_msg], 0
    je .done
    lea rsi, [vi_msg]
    call con_print
.done:
    mov dword [con_fg], 0x00FFFFFF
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
;  vi_insert_bytes:rsi = 源, ecx = 长度;在光标处插入
; ---------------------------------------------------------------------------
vi_insert_bytes:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    test ecx, ecx
    jz .done
    mov eax, [vi_len]
    mov edx, eax
    add edx, ecx
    cmp edx, VI_MAX
    ja .done
    mov r10, rsi                ; 源
    mov edx, ecx                ; 长度
    mov r8d, [vi_cur]
    mov r9d, [vi_len]
    ; 尾部整体后移(从后往前)
    lea rsi, [vi_buf + r9 - 1]
    lea rdi, [vi_buf + r9 - 1]
    add rdi, rdx
    mov rcx, r9
    sub rcx, r8
    jbe .tail_done
    std
    rep movsb
    cld
.tail_done:
    ; 拷贝源到插入点
    lea rdi, [vi_buf + r8]
    mov rsi, r10
    mov rcx, rdx
    rep movsb
    ; 更新状态
    mov eax, [vi_len]
    add eax, edx
    mov [vi_len], eax
    mov eax, [vi_cur]
    add eax, edx
    mov [vi_cur], eax
    mov dword [vi_dirty], 1
.done:
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  vi_insert_char:al = ASCII → 插入
; ---------------------------------------------------------------------------
vi_insert_char:
    mov [vi_tmp], al
    lea rsi, [vi_tmp]
    mov ecx, 1
    call vi_insert_bytes
    ret

; ---------------------------------------------------------------------------
;  vi_insert_cp:eax = 码位 → UTF-8 编码后插入
; ---------------------------------------------------------------------------
vi_insert_cp:
    push rbx
    push rcx
    cmp eax, 0x80
    jae .two
    mov [vi_tmp], al
    lea rsi, [vi_tmp]
    mov ecx, 1
    jmp .ins
.two:
    cmp eax, 0x800
    jae .three
    mov ebx, eax
    shr eax, 6
    or al, 0xC0
    mov [vi_tmp], al
    mov eax, ebx
    and al, 0x3F
    or al, 0x80
    mov [vi_tmp + 1], al
    lea rsi, [vi_tmp]
    mov ecx, 2
    jmp .ins
.three:
    cmp eax, 0x10000
    jae .four
    mov ebx, eax
    shr eax, 12
    or al, 0xE0
    mov [vi_tmp], al
    mov eax, ebx
    shr eax, 6
    and al, 0x3F
    or al, 0x80
    mov [vi_tmp + 1], al
    mov eax, ebx
    and al, 0x3F
    or al, 0x80
    mov [vi_tmp + 2], al
    lea rsi, [vi_tmp]
    mov ecx, 3
    jmp .ins
.four:
    mov ebx, eax
    shr eax, 18
    or al, 0xF0
    mov [vi_tmp], al
    mov eax, ebx
    shr eax, 12
    and al, 0x3F
    or al, 0x80
    mov [vi_tmp + 1], al
    mov eax, ebx
    shr eax, 6
    and al, 0x3F
    or al, 0x80
    mov [vi_tmp + 2], al
    mov eax, ebx
    and al, 0x3F
    or al, 0x80
    mov [vi_tmp + 3], al
    lea rsi, [vi_tmp]
    mov ecx, 4
.ins:
    call vi_insert_bytes
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  vi_del_range:esi = 起始偏移, ecx = 长度
; ---------------------------------------------------------------------------
vi_del_range:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    test ecx, ecx
    jz .done
    mov r8d, ecx
    mov r9d, esi
    ; 防御:start 必须 <vi_len;删除长度不得超过剩余字节(防止 vi_len 下溢)
    cmp r9d, [vi_len]
    jae .done
    mov eax, [vi_len]
    sub eax, r9d
    cmp r8d, eax
    jbe .len_ok
    mov r8d, eax
.len_ok:
    test r8d, r8d
    jz .done
    mov ebx, [vi_len]
    ; 目标 = start, 源 = start+len, 长度 = vi_len-(start+len)
    mov rdx, r9
    add rdx, r8
    cmp rdx, rbx
    jbe .ok
    mov rdx, rbx
.ok:
    sub rbx, rdx
    jbe .keep
    push rsi
    mov rdi, vi_buf
    add rdi, r9
    mov rsi, vi_buf
    add rsi, r9
    add rsi, r8
    mov rcx, rbx
    cld
    rep movsb
    pop rsi
.keep:
    mov eax, [vi_len]
    sub eax, r8d
    mov [vi_len], eax
    mov eax, [vi_cur]
    cmp eax, r9d
    jae .cur_ok
    jmp .cur_set
.cur_ok:
    sub eax, r8d
.cur_set:
    cmp eax, r9d
    jge .store
    mov eax, r9d
.store:
    cmp eax, [vi_len]
    jbe .store2
    mov eax, [vi_len]
.store2:
    mov [vi_cur], eax
    mov dword [vi_dirty], 1
.done:
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  vi_backspace:删光标前一个字符
; ---------------------------------------------------------------------------
vi_backspace:
    push rbx
    push rcx
    mov eax, [vi_cur]
    test eax, eax
    jz .done
    dec eax
    ; 跳过 UTF-8 续字节,找到字符起始
.skip:
    cmp eax, 0
    je .start
    movzx ebx, byte [vi_buf + rax]
    cmp ebx, 0x80
    jb .start
    cmp ebx, 0xC0
    jae .start
    dec eax
    jmp .skip
.start:
    mov esi, eax
    mov ecx, [vi_cur]
    sub ecx, eax
    call vi_del_range
.done:
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  vi_del_char:删光标处字符
; ---------------------------------------------------------------------------
vi_del_char:
    push rbx
    push rcx
    mov eax, [vi_cur]
    cmp eax, [vi_len]
    jae .done
    mov esi, eax
    movzx ebx, byte [vi_buf + rax]
    mov ecx, 1
    cmp ebx, 0x80
    jb .go
    cmp ebx, 0xC0
    jb .go
    cmp ebx, 0xE0
    jb .len2
    cmp ebx, 0xF0
    jb .len3
    mov ecx, 4
    jmp .go
.len2:
    mov ecx, 2
    jmp .go
.len3:
    mov ecx, 3
.go:
    call vi_del_range
.done:
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  vi_line_start / vi_line_end:光标到行首 / 行尾
; ---------------------------------------------------------------------------
vi_line_start:
    push rax
    mov eax, [vi_cur]
.loop:
    test eax, eax
    jz .set
    movzx edx, byte [vi_buf + rax - 1]
    cmp edx, 10
    je .set
    dec eax
    jmp .loop
.set:
    mov [vi_cur], eax
    pop rax
    ret

vi_line_end:
    push rax
    mov eax, [vi_cur]
.loop:
    cmp eax, [vi_len]
    jae .set
    movzx edx, byte [vi_buf + rax]
    cmp edx, 10
    je .set
    inc eax
    jmp .loop
.set:
    mov [vi_cur], eax
    pop rax
    ret

; ---------------------------------------------------------------------------
;  vi_delete_line:删整行
; ---------------------------------------------------------------------------
vi_delete_line:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    ; 行首
    mov eax, [vi_cur]
.line_start:
    test eax, eax
    jz .ls
    movzx edx, byte [vi_buf + rax - 1]
    cmp edx, 10
    je .ls
    dec eax
    jmp .line_start
.ls:
    mov esi, eax                ; 行首偏移
    ; 行尾(含换行)
    mov rbx, rax
.line_end:
    cmp rbx, [vi_len]
    jae .le
    movzx edx, byte [vi_buf + rbx]
    cmp edx, 10
    je .le
    inc rbx
    jmp .line_end
.le:
    cmp rbx, [vi_len]
    jae .no_nl
    inc rbx                     ; 连换行一起删
.no_nl:
    mov ecx, ebx
    sub ecx, esi
    mov [vi_cur], esi
    call vi_del_range
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  vi_move_left / right / up / down
; ---------------------------------------------------------------------------
vi_move_left:
    push rax
    mov eax, [vi_cur]
    test eax, eax
    jz .done
    dec eax
.skip:
    test eax, eax
    jz .set
    movzx edx, byte [vi_buf + rax]
    cmp edx, 0x80
    jb .set
    cmp edx, 0xC0
    jae .set
    dec eax
    jmp .skip
.set:
    mov [vi_cur], eax
.done:
    pop rax
    ret

vi_move_right:
    push rax
    push rdx
    mov eax, [vi_cur]
    cmp eax, [vi_len]
    jae .done
    movzx edx, byte [vi_buf + rax]
    cmp edx, 0x80
    jb .one
    cmp edx, 0xC0
    jb .one
    cmp edx, 0xE0
    jb .two
    cmp edx, 0xF0
    jb .three
    add eax, 4
    jmp .set
.two:
    add eax, 2
    jmp .set
.three:
    add eax, 3
    jmp .set
.one:
    inc eax
.set:
    cmp eax, [vi_len]
    jbe .store
    mov eax, [vi_len]
.store:
    mov [vi_cur], eax
.done:
    pop rdx
    pop rax
    ret

vi_move_up:
    push rax
    push rbx
    push rcx
    call vi_cur_pos             ; eax=行 ebx=列
    test eax, eax
    jz .done
    dec eax
    mov ecx, ebx
    call vi_col_to_off
    cmp eax, -1
    je .done
    mov [vi_cur], eax
.done:
    pop rcx
    pop rbx
    pop rax
    ret

vi_move_down:
    push rax
    push rbx
    push rcx
    call vi_cur_pos
    inc eax
    mov ecx, ebx
    call vi_col_to_off
    cmp eax, -1
    je .done
    mov [vi_cur], eax
.done:
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  vi_newline:光标处插入换行
; ---------------------------------------------------------------------------
vi_newline:
    mov byte [vi_tmp], 10
    lea rsi, [vi_tmp]
    mov ecx, 1
    call vi_insert_bytes
    ret

; ---------------------------------------------------------------------------
;  vi_save:保存到 vi_path
; ---------------------------------------------------------------------------
vi_save:
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    cmp byte [vi_path], 0
    je .noname
    lea rsi, [vi_path]
    lea rdi, [vi_buf]
    mov ecx, [vi_len]
    call fat_write_file
    jc .fail
    mov dword [vi_dirty], 0
    lea rsi, [msg_vi_saved]
    call con_print
    mov eax, [vi_len]
    call con_print_dec32
    lea rsi, [msg_vi_bytes]
    call con_print
    jmp .out
.fail:
    lea rsi, [msg_vi_save_err]
    call con_print
    jmp .out
.noname:
    lea rsi, [msg_vi_no_name]
    call con_print
.out:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  vi_load:从 rsi = 路径读取 → 更新缓冲
; ---------------------------------------------------------------------------
vi_load:
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    ; 清空缓冲
    mov dword [vi_len], 0
    mov dword [vi_cur], 0
    mov dword [vi_topline], 0
    mov dword [vi_dirty], 0
    mov byte [vi_msg], 0
    ; 拷贝路径到 vi_path
    lea rdi, [vi_path]
    xor ecx, ecx
.copy:
    mov al, [rsi]
    cmp al, ' '
    je .copy_done
    test al, al
    jz .copy_done
    cmp ecx, 63
    jae .copy_done
    cmp al, 'a'
    jb .keep
    cmp al, 'z'
    ja .keep
    sub al, 32
.keep:
    mov [rdi + rcx], al
    inc ecx
    inc rsi
    jmp .copy
.copy_done:
    mov byte [rdi + rcx], 0
    ; 读文件
    lea rsi, [vi_path]
    lea rdi, [vi_buf]
    mov ecx, VI_MAX
    call fat_read_file
    jc .newfile
    mov [vi_len], eax
    lea rsi, [msg_vi_loaded]
    call con_print
    mov eax, [vi_len]
    call con_print_dec32
    lea rsi, [msg_vi_bytes]
    call con_print
    jmp .out
.newfile:
    lea rsi, [msg_vi_new]
    call con_print
.out:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  vi_cmd_exec:执行 : 命令
; ---------------------------------------------------------------------------
vi_cmd_exec:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    lea rsi, [vi_cmd]
.skip:
    cmp byte [rsi], ' '
    jne .start
    inc rsi
    jmp .skip
.start:
    mov al, [rsi]
    test al, al
    jz .done
    cmp al, 'w'
    je .cmd_w
    cmp al, 'q'
    je .cmd_q
    cmp al, 'x'
    je .cmd_x
    cmp al, 'e'
    je .cmd_e
    jmp .unknown
.cmd_w:
    ; w / wq / w <file>
    inc rsi
    cmp byte [rsi], 0
    je .do_save
    cmp byte [rsi], 'q'
    jne .w_file
    cmp byte [rsi + 1], 0
    jne .w_file
    call vi_save
    cmp dword [vi_dirty], 0
    jne .done
    mov byte [vi_quit], 1
    jmp .done
.w_file:
    cmp byte [rsi], ' '
    jne .unknown
    ; 拷路径(:w name)
    inc rsi
    lea rdi, [vi_path]
    xor ecx, ecx
.w_copy:
    mov al, [rsi]
    test al, al
    jz .w_copy_done
    cmp al, ' '
    je .w_copy_done

    cmp ecx, 63
    jae .w_copy_done
    cmp al, 'a'
    jb .w_keep
    cmp al, 'z'
    ja .w_keep
    sub al, 32
.w_keep:
    mov [rdi + rcx], al
    inc ecx
    inc rsi
    jmp .w_copy
.w_copy_done:
    mov byte [rdi + rcx], 0
    call vi_save
    jmp .done
.do_save:
    call vi_save
    jmp .done
.cmd_q:
    inc rsi
    cmp byte [rsi], '!'
    je .do_quit
    cmp byte [rsi], 0
    jne .unknown
    cmp dword [vi_dirty], 0
    jne .dirty
    jmp .do_quit
.dirty:
    lea rsi, [msg_vi_dirty]
    call con_print
    jmp .done
.cmd_x:
    call vi_save
    cmp dword [vi_dirty], 0
    jne .done
.do_quit:
    mov byte [vi_quit], 1
    jmp .done
.cmd_e:
    inc rsi
    cmp byte [rsi], ' '
    jne .unknown
    inc rsi
    call vi_load
    jmp .done
.unknown:
    lea rsi, [msg_vi_unknown]
    call con_print
.done:
    mov dword [vi_cmdlen], 0
    mov byte [vi_cmd], 0
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  cmd_vi:shell 的 vi 命令(rsi = 参数或 0)
; ---------------------------------------------------------------------------
cmd_vi:
    ; 每次打开编辑器都把 IME 关掉(Shift 再开),避免上次会话遗留状态
    call ime_reset
    mov byte [ime_on], 0
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    mov byte [vi_quit], 0
    ; 文本区行数 = 屏幕行数-2,状态行/命令+IME 行贴屏幕最底部
    mov eax, [con_rows]
    sub eax, 2
    cmp eax, 4
    jae .rows_ok
    mov eax, 23
.rows_ok:
    mov [vi_text_rows], eax
    mov dword [vi_mode], VI_MODE_NORMAL
    mov dword [vi_dirty], 0
    mov byte [vi_pending], 0
    mov dword [vi_cmdlen], 0
    mov byte [vi_cmd], 0
    mov byte [vi_msg], 0
    test rsi, rsi
    jz .usage
    cmp byte [rsi], 0
    je .usage
    call vi_load
    call vi_render
.loop:
    hlt
    call kbd_getc
    jc .loop
    ; ---- 按模式分发 ----
    mov ecx, [vi_mode]
    cmp ecx, VI_MODE_INSERT
    je .insert
    cmp ecx, VI_MODE_CMD
    je .cmd
    jmp .normal
.normal:
    cmp eax, 0x110
    je .toggle_ime
    cmp eax, ')'
    je .noop
    cmp al, 'i'
    je .ins_here
    cmp al, 'a'
    je .ins_after
    cmp al, 'I'
    je .ins_bol
    cmp al, 'A'
    je .ins_eol
    cmp al, 'o'
    je .open_below
    cmp al, 'O'
    je .open_above
    cmp al, 'h'
    je .left
    cmp al, 'j'
    je .down
    cmp al, 'k'
    je .up
    cmp al, 'l'
    je .right
    cmp al, 'x'
    je .delc
    cmp al, 'd'
    je .pending_d
    cmp al, ':'
    je .enter_cmd
    cmp eax, 0x103
    je .left
    cmp eax, 0x102
    je .down
    cmp eax, 0x101
    je .up
    cmp eax, 0x104
    je .right
    ; 其它:清 pending
    mov byte [vi_pending], 0
    jmp .redraw
.left:
    mov byte [vi_pending], 0
    call vi_move_left
    jmp .redraw
.right:
    mov byte [vi_pending], 0
    call vi_move_right
    jmp .redraw
.up:
    mov byte [vi_pending], 0
    call vi_move_up
    jmp .redraw
.down:
    mov byte [vi_pending], 0
    call vi_move_down
    jmp .redraw
.ins_here:
    mov dword [vi_mode], VI_MODE_INSERT
    jmp .redraw
.ins_after:
    call vi_move_right
    mov dword [vi_mode], VI_MODE_INSERT
    jmp .redraw
.ins_bol:
    call vi_line_start
    mov dword [vi_mode], VI_MODE_INSERT
    jmp .redraw
.ins_eol:
    call vi_line_end
    mov dword [vi_mode], VI_MODE_INSERT
    jmp .redraw
.open_below:
    call vi_line_end
    call vi_newline
    mov dword [vi_mode], VI_MODE_INSERT
    jmp .redraw
.open_above:
    call vi_line_start
    call vi_newline
    mov dword [vi_mode], VI_MODE_INSERT
    jmp .redraw
.delc:
    mov byte [vi_pending], 0
    call vi_del_char
    jmp .redraw
.pending_d:
    cmp byte [vi_pending], 'd'
    jne .set_pending
    mov byte [vi_pending], 0
    call vi_delete_line
    jmp .redraw
.set_pending:
    mov byte [vi_pending], 'd'
    jmp .redraw
.enter_cmd:
    mov byte [vi_pending], 0
    mov dword [vi_mode], VI_MODE_CMD
    mov dword [vi_cmdlen], 0
    mov byte [vi_cmd], 0
    mov byte [vi_msg], 0
    jmp .redraw
.toggle_ime:
    call ime_toggle
    test eax, eax
    jz .ime_prints_off
    lea rsi, [msg_ime_on]
    jmp .ime_prints
.ime_prints_off:
    lea rsi, [msg_ime_off]
.ime_prints:
    call con_print
    jmp .redraw
.insert:
    cmp eax, 0x110
    je .toggle_ime
    cmp eax, 27
    je .esc_normal
    cmp eax, 8
    je .ins_backspace
    cmp eax, 10
    je .ins_enter
    ; IME 中?
    cmp byte [ime_ready], 0
    je .ins_plain
    cmp byte [ime_on], 0
    je .ins_plain
    ; 敲字母 → 喂拼音
    cmp eax, 'a'
    jb .ins_ime_other
    cmp eax, 'z'
    ja .ins_ime_other
    call ime_feed
    jmp .redraw
.ins_ime_other:
    cmp eax, ' '
    je .ime_space
    cmp eax, '1'
    jb .ins_ime_symbol
    cmp eax, '9'
    jbe .ime_digit
.ins_ime_symbol:
    cmp eax, ','
    je .ime_prev
    cmp eax, '.'
    je .ime_next
    ; 其他字符:先取消拼音组合再插入
    cmp dword [ime_pylen], 0
    je .ins_plain
    call ime_reset
    jmp .ins_plain
.ime_space:
    cmp dword [ime_nmatch], 0
    je .ins_space
    mov al, '1'
    call ime_pick_digit
    test eax, eax
    jz .redraw
    call vi_insert_cp
    jmp .redraw
.ime_digit:
    call ime_pick_digit
    test eax, eax
    jz .redraw
    call vi_insert_cp
    jmp .redraw
.ime_prev:
    mov eax, -1
    call ime_page
    jmp .redraw
.ime_next:
    mov eax, 1
    call ime_page
    jmp .redraw
.ins_plain:
    cmp eax, 32
    jb .redraw
    cmp eax, 127
    jae .redraw
    call vi_insert_char
    jmp .redraw
.ins_space:
    mov eax, ' '
    call vi_insert_char
    jmp .redraw
.ins_backspace:
    cmp byte [ime_ready], 0
    je .ins_bs_char
    cmp byte [ime_on], 0
    je .ins_bs_char
    cmp dword [ime_pylen], 0
    je .ins_bs_char
    call ime_backspace
    jmp .redraw
.ins_bs_char:
    call vi_backspace
    jmp .redraw
.ins_enter:
    call vi_newline
    jmp .redraw
.esc_normal:
    mov dword [vi_mode], VI_MODE_NORMAL
    mov byte [vi_msg], 0
    ; 取消 IME 组合
    call ime_reset
    jmp .redraw
.cmd:
    cmp eax, 27
    je .esc_normal
    cmp eax, 10
    je .cmd_enter
    cmp eax, 8
    je .cmd_backspace
    cmp eax, 32
    jb .redraw
    cmp eax, 127
    jae .redraw
    mov ecx, [vi_cmdlen]
    cmp ecx, 60
    jae .redraw
    mov [vi_cmd + rcx], al
    inc ecx
    mov [vi_cmdlen], ecx
    mov byte [vi_cmd + rcx], 0
    jmp .redraw
.cmd_enter:
    call vi_cmd_exec
    mov dword [vi_mode], VI_MODE_NORMAL
    jmp .redraw
.cmd_backspace:
    mov ecx, [vi_cmdlen]
    test ecx, ecx
    jz .redraw
    dec ecx
    mov [vi_cmdlen], ecx
    mov byte [vi_cmd + rcx], 0
    jmp .redraw
.noop:
.redraw:
    call vi_render
    cmp byte [vi_quit], 0
    je .loop
    ; 退出
    call con_clear
    mov dword [con_fg], 0x00FFFFFF
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret
.usage:
    lea rsi, [msg_vi_usage]
    call con_print
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret
