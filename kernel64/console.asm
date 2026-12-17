; ============================================================================
;  KKernel x86-64 — LFB 控制台(UTF-8 / ASCII + Unifont 汉字)
;
;  直接往 VBE 线性帧缓冲里画像素。没有文本模式可用 —— 进了长模式以后
;  BIOS/VGA 文本模式都没了。
;
;  字形来源(和 32 位图形终端保持"一个味道"):
;    ASCII 0x20-0x7E  内核自带的 8×16 VGA437 点阵(经典 BIOS 字体,
;                     提取自 VGA option ROM,存在 kernel64/vga437.bin)
;    其余 Unicode      启动时从磁盘读进内存的完整 Unifont 字库
;                     (1.8 MB / 42k 字形,见 kernel64/font.asm);
;                     16 像素宽的汉字占两格
;
;  状态变量在 start.asm 的数据段:
;    lfb_phys/lfb_pitch/lfb_width/lfb_height  boot_info 抄来的帧缓冲参数
;    con_cols/con_rows/con_row/con_col/con_fg  光标、尺寸、前景色
;    con_utf8_rem/con_utf8_cp/con_last_wide   UTF-8 解码中间状态、上一字宽
; ============================================================================

; ---------------------------------------------------------------------------
;  控制台锁:所有对外的 con_* 输出入口都在这里取 con_lock(关中断的自旋锁),
;  内部实现统一走 con_*_u(不取锁)。这样 con_print → con_putc → con_newline
;  这类调用链不会重复取锁;IRQ 处理程序不在持锁期间运行(锁内部 cli)。
;  约定:持 con_lock 时不得调用任何对外的 con_* 入口。
; ---------------------------------------------------------------------------
%macro CON_LOCK_WRAP 1
    push rax
    push rdi
    lea rdi, [con_lock]
    call smp_lock_irqsave
    push rax
    mov rax, [rsp + 16]
    call %1
    pop rax
    lea rdi, [con_lock]
    call smp_unlock_irqrestore
    pop rdi
    pop rax
    ret
%endmacro

; ---------------------------------------------------------------------------
;  con_init:算行列数、清屏
; ---------------------------------------------------------------------------
con_init:
    push rax
    push rdi
    push rcx
    mov eax, [lfb_width]
    shr eax, 3
    mov [con_cols], eax
    mov eax, [lfb_height]
    shr eax, 4
    mov [con_rows], eax
    mov dword [con_fg], CON_COLOR_WHITE
    mov dword [con_utf8_rem], 0
    mov dword [con_utf8_cp], 0
    mov dword [con_last_wide], 0
    pop rcx
    pop rdi
    pop rax
    jmp con_clear

; ---------------------------------------------------------------------------
;  con_clear:整屏涂黑,光标回左上角
; ---------------------------------------------------------------------------
con_clear:
    CON_LOCK_WRAP con_clear_u
con_clear_u:
    push rax
    push rdi
    push rcx
    mov edi, [lfb_phys]
    mov eax, [lfb_width]
    imul eax, [lfb_height]
    mov ecx, eax
    xor eax, eax
    cld
    rep stosd
    mov dword [con_row], 0
    mov dword [con_col], 0
    pop rcx
    pop rdi
    pop rax
    ret

; ---------------------------------------------------------------------------
;  con_putc:al = 一个 UTF-8 字节(10=换行,8=退格,13 忽略)
;  多字节序列在这里攒成一个码位,再交给 con_putcp 去画。
; ---------------------------------------------------------------------------
con_putc:
    CON_LOCK_WRAP con_putc_u
con_putc_u:
    cmp al, 10
    je con_newline_u
    cmp al, 13
    je .ret
    cmp al, 8
    je con_backspace_u
    test al, al
    jz .ret

    test al, 0x80
    jz .ascii
    cmp al, 0xC0
    jb .cont                        ; 10xxxxxx = 续字节
    ; ---- 首字节:记下还要几个续字节 ----
    cmp al, 0xE0
    jb .two
    cmp al, 0xF0
    jb .three
    cmp al, 0xF8
    jb .four
    jmp .bad
.two:
    mov dword [con_utf8_rem], 1
    movzx eax, al
    and eax, 0x1F
    jmp .first
.three:
    mov dword [con_utf8_rem], 2
    movzx eax, al
    and eax, 0x0F
    jmp .first
.four:
    mov dword [con_utf8_rem], 3
    movzx eax, al
    and eax, 0x07
.first:
    mov [con_utf8_cp], eax
    ret
.cont:
    cmp dword [con_utf8_rem], 0
    je .bad
    movzx eax, al
    and eax, 0x3F
    mov edx, [con_utf8_cp]
    shl edx, 6
    or edx, eax
    mov [con_utf8_cp], edx
    dec dword [con_utf8_rem]
    jnz .ret
    mov eax, [con_utf8_cp]
    jmp con_putcp
.bad:
    mov dword [con_utf8_rem], 0
    mov eax, '?'
    jmp con_putcp
.ascii:
    movzx eax, al
    jmp con_putcp
.ret:
    ret

; ---------------------------------------------------------------------------
;  con_putcp:eax = Unicode 码位 → 画到光标处
;  ASCII 走 VGA437 8×16;其余码位查 Unifont,16 像素宽的汉字占两格。
; ---------------------------------------------------------------------------
con_putcp:
    cmp eax, 0x20
    jb .space
    cmp eax, 0x7F
    jb con_put_ascii
    je .space
    push rax
    call font_glyph                 ; eax = 点阵(0=没有), ecx = 宽
    test eax, eax
    jz .miss
    call con_putglyph
    pop rax
    ret
.miss:
    pop rax
    mov eax, '?'
    jmp con_put_ascii
.space:
    mov eax, ' '
    jmp con_put_ascii

; ---------------------------------------------------------------------------
;  con_put_ascii:al = 可打印 ASCII(0x20-0x7E),8×16 VGA437 点阵
; ---------------------------------------------------------------------------
con_put_ascii:
    push rbx
    push rsi
    push rdi
    push rcx
    push rdx
    push r8

    ; ---- 字形指针 = vga437_8x16 + ch*16 ----
    movzx eax, al
    shl eax, 4
    lea rsi, [vga437_8x16]
    add rsi, rax

    ; ---- 光标已经出界就先换行 ----
    mov eax, [con_col]
    cmp eax, [con_cols]
    jl .have_pos
    call con_newline_u
.have_pos:

    ; ---- 目标地址 = lfb + row*16*pitch + col*8*4 ----
    mov eax, [con_row]
    shl eax, 4                      ; 行号 → 像素行(每字符 16 像素高)
    imul eax, [lfb_pitch]
    mov edx, [con_col]
    shl edx, 5                    ; *8 像素 *4 字节 = *32
    add eax, edx
    mov edi, [lfb_phys]
    add edi, eax

    ; ---- 16 行 × 8 列像素 ----
    mov ecx, 16
.row_loop:
    mov bl, [rsi]
    mov r8d, 0x80
    xor edx, edx
.pix_loop:
    xor eax, eax
    test bl, r8b
    jz .zero
    mov eax, [con_fg]
.zero:
    mov [rdi + rdx * 4], eax
    shr r8b, 1
    inc edx
    cmp edx, 8
    jb .pix_loop
    mov eax, [lfb_pitch]
    add rdi, rax
    inc rsi
    dec ecx
    jnz .row_loop

    ; ---- 光标前进 ----
    mov dword [con_last_wide], 0
    inc dword [con_col]
    mov eax, [con_col]
    cmp eax, [con_cols]
    jl .done
    call con_newline_u
.done:
    pop r8
    pop rdx
    pop rcx
    pop rdi
    pop rsi
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  con_putglyph:eax = 点阵地址,ecx = 宽(8/16) → 画到光标处并前进
; ---------------------------------------------------------------------------
con_putglyph:
    push rbx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    mov rsi, rax                    ; 点阵
    mov r9d, ecx
    shr r9d, 3                      ; 占几格(1 或 2)

    ; ---- 折行检查 ----
    mov eax, [con_col]
    add eax, r9d
    cmp eax, [con_cols]
    jle .fits
    call con_newline_u
.fits:

    ; ---- 目标地址 = lfb + row*16*pitch + col*8*4 ----
    mov eax, [con_row]
    shl eax, 4
    imul eax, [lfb_pitch]
    mov edi, [con_col]
    shl edi, 5
    add eax, edi
    mov edi, [lfb_phys]
    add edi, eax

    ; ---- 16 行;每行 1 或 2 个字节(左 8 列 / 右 8 列) ----
    mov r10d, 16
.row_loop:
    movzx ecx, byte [rsi]
    mov r8d, 0x80
    xor ebx, ebx
.pix8:
    xor eax, eax
    test cl, r8b
    jz .zero8
    mov eax, [con_fg]
.zero8:
    mov [rdi + rbx * 4], eax
    shr r8b, 1
    inc ebx
    cmp ebx, 8
    jb .pix8
    cmp r9d, 2
    jb .next_row
    movzx ecx, byte [rsi + 1]
    mov r8d, 0x80
    xor ebx, ebx
.pix8r:
    xor eax, eax
    test cl, r8b
    jz .zero8r
    mov eax, [con_fg]
.zero8r:
    mov [rdi + 32 + rbx * 4], eax
    shr r8b, 1
    inc ebx
    cmp ebx, 8
    jb .pix8r
.next_row:
    add rsi, r9
    mov eax, [lfb_pitch]
    add rdi, rax
    dec r10d
    jnz .row_loop

    ; ---- 光标前进 ----
    mov eax, r9d
    dec eax
    mov [con_last_wide], eax
    add [con_col], r9d
    mov eax, [con_col]
    cmp eax, [con_cols]
    jl .done
    call con_newline_u
.done:
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  con_newline:光标到下一行行首,到底了就滚屏
; ---------------------------------------------------------------------------
con_newline:
    CON_LOCK_WRAP con_newline_u
con_newline_u:
    push rax
    push rdi
    push rcx
    mov dword [con_col], 0
    inc dword [con_row]
    mov eax, [con_row]
    cmp eax, [con_rows]
    jl .done
    call con_scroll
    mov eax, [con_rows]
    dec eax
    mov [con_row], eax
.done:
    pop rcx
    pop rdi
    pop rax
    ret

; ---------------------------------------------------------------------------
;  con_scroll:整体上移一行,最后一行涂黑
; ---------------------------------------------------------------------------
con_scroll:
    push rax
    push rsi
    push rdi
    push rcx
    mov esi, [lfb_phys]
    mov eax, [lfb_pitch]
    shl eax, 4
    add esi, eax                    ; 源 = 第二文本行(16 像素行)
    mov edi, [lfb_phys]             ; 目标 = 第一行
    mov eax, [con_rows]
    dec eax
    shl eax, 4
    imul eax, [lfb_pitch]
    shr eax, 2                      ; 字节数 → dword 数
    mov ecx, eax
    cld
    rep movsd
    ; 最后一行涂黑(16 像素行)
    mov edi, [lfb_phys]
    mov eax, [con_rows]
    dec eax
    shl eax, 4
    imul eax, [lfb_pitch]
    add edi, eax
    mov eax, [lfb_pitch]
    shl eax, 4
    shr eax, 2
    mov ecx, eax
    xor eax, eax
    rep stosd
    pop rcx
    pop rdi
    pop rsi
    pop rax
    ret

; ---------------------------------------------------------------------------
;  con_backspace:退一格(宽字退两格)并擦掉
; ---------------------------------------------------------------------------
con_backspace:
    CON_LOCK_WRAP con_backspace_u
con_backspace_u:
    push rax
    push rcx
    mov ecx, [con_last_wide]
    inc ecx                         ; 要擦几格(1 或 2)
    cmp dword [con_col], 0
    jne .same_line
    cmp dword [con_row], 0
    je .done
    dec dword [con_row]
    mov eax, [con_cols]
    dec eax
    mov [con_col], eax
    mov dword [con_last_wide], 0
    mov ecx, 1
    jmp .erase
.same_line:
    mov eax, [con_col]
    cmp eax, ecx
    jae .ok
    mov ecx, eax                    ; 兜底:别越过行首
    test ecx, ecx
    jz .done
.ok:
    sub [con_col], ecx
.erase:
    call con_clear_cells
    mov dword [con_last_wide], 0
.done:
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  con_clear_cells:ecx = 格数(1/2),从光标处向右擦掉
; ---------------------------------------------------------------------------
con_clear_cells:
    push rax
    push rcx
    push rdi
    push r8
    push r9
    mov r8d, ecx
    shl r8d, 3                      ; 每行像素数 = 格数*8(= dword 数)
    mov eax, [con_row]
    shl eax, 4
    imul eax, [lfb_pitch]
    mov ecx, [con_col]
    shl ecx, 5
    add eax, ecx
    mov edi, [lfb_phys]
    add edi, eax
    mov r9d, 16
.row:
    xor eax, eax
    mov ecx, r8d
    rep stosd
    mov eax, [lfb_pitch]
    add rdi, rax
    dec r9d
    jnz .row
    pop r9
    pop r8
    pop rdi
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  con_print:rsi = 0 结尾字符串
; ---------------------------------------------------------------------------
con_print:
    CON_LOCK_WRAP con_print_u
con_print_u:
    push rsi
    push rax
.loop:
    mov al, [rsi]
    test al, al
    jz .done
    call con_putc_u
    inc rsi
    jmp .loop
.done:
    pop rax
    pop rsi
    ret

; ---------------------------------------------------------------------------
;  con_print_dec32:eax = 无符号数,打十进制
; ---------------------------------------------------------------------------
con_print_dec32:
    CON_LOCK_WRAP con_print_dec32_u
con_print_dec32_u:
    push rbx
    push rcx
    push rdx
    push rsi
    lea rsi, [con_num_buf + 20]
    mov byte [rsi], 0
    mov ebx, 10
    mov ecx, eax
.loop:
    mov eax, ecx
    xor edx, edx
    div ebx
    mov ecx, eax
    add dl, '0'
    dec rsi
    mov [rsi], dl
    test ecx, ecx
    jnz .loop
    call con_print_u
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  con_print_dec64:rax = 无符号 64 位数,打十进制(ticks 用)
; ---------------------------------------------------------------------------
con_print_dec64:
    CON_LOCK_WRAP con_print_dec64_u
con_print_dec64_u:
    push rbx
    push rcx
    push rdx
    push rsi
    lea rsi, [con_num_buf + 28]
    mov byte [rsi], 0
    mov ebx, 10
    mov rcx, rax
.loop:
    mov rax, rcx
    xor edx, edx
    div rbx
    mov rcx, rax
    add dl, '0'
    dec rsi
    mov [rsi], dl
    test rcx, rcx
    jnz .loop
    call con_print_u
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  con_print_hex32:eax = 32 位数,打 0xXXXXXXXX
; ---------------------------------------------------------------------------
con_print_hex32:
    CON_LOCK_WRAP con_print_hex32_u
con_print_hex32_u:
    push rbx
    push rcx
    push rdx
    push rsi
    mov ebx, eax
    lea rsi, [con_hex_buf]
    mov byte [rsi], '0'
    mov byte [rsi + 1], 'x'
    add rsi, 2
    mov ecx, 8
.loop:
    rol ebx, 4
    mov edx, ebx
    and edx, 0x0F
    mov dl, [con_hexdigits + rdx]
    mov [rsi], dl
    inc rsi
    dec ecx
    jnz .loop
    mov byte [rsi], 0
    lea rsi, [con_hex_buf]
    call con_print_u
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  con_show_bootinfo:开机横幅下面的那几行
; ---------------------------------------------------------------------------
con_show_bootinfo:
    push rax
    push rsi
    ; LFB 一行
    mov dword [con_fg], CON_COLOR_GREEN
    lea rsi, [msg_bi_lfb]
    call con_print
    mov eax, [lfb_phys]
    call con_print_hex32
    lea rsi, [msg_bi_space]
    call con_print
    mov eax, [lfb_width]
    call con_print_dec32
    mov al, 'x'
    call con_putc
    mov eax, [lfb_height]
    call con_print_dec32
    mov al, 'x'
    call con_putc
    mov eax, [lfb_bpp]
    call con_print_dec32
    call con_newline
    ; 内存一行
    lea rsi, [msg_bi_ram]
    call con_print
    mov eax, [ram_top]
    shr eax, 20
    call con_print_dec32
    lea rsi, [msg_bi_mib]
    call con_print
    mov eax, [e820_count]
    call con_print_dec32
    call con_newline
    ; 镜像一行
    lea rsi, [msg_bi_img]
    call con_print
    mov eax, [k64_phys]
    call con_print_hex32
    lea rsi, [msg_bi_size]
    call con_print
    mov eax, [k64_size]
    call con_print_dec32
    lea rsi, [msg_bi_bytes]
    call con_print
    call con_newline
    mov dword [con_fg], CON_COLOR_WHITE
    pop rsi
    pop rax
    ret

; ---------------------------------------------------------------------------
;  con_gotoxy:eax = 行(0 起), ebx = 列(0 起);越界自动 clamp。
; ---------------------------------------------------------------------------
con_gotoxy:
    CON_LOCK_WRAP con_gotoxy_u
con_gotoxy_u:
    push rcx
    test eax, eax
    jns .row_ok
    xor eax, eax
.row_ok:
    cmp eax, [con_rows]
    jl .row_ok2
    mov eax, [con_rows]
    dec eax
.row_ok2:
    test ebx, ebx
    jns .col_ok
    xor ebx, ebx
.col_ok:
    cmp ebx, [con_cols]
    jl .col_ok2
    mov ebx, [con_cols]
    dec ebx
.col_ok2:
    mov [con_row], eax
    mov [con_col], ebx
    pop rcx
    ret

; ---------------------------------------------------------------------------
;  con_getpos:→ eax = 行, ebx = 列
; ---------------------------------------------------------------------------
con_getpos:
    mov eax, [con_row]
    mov ebx, [con_col]
    ret

; ---------------------------------------------------------------------------
;  con_underline:在当前光标格底部画 2 像素底线(编辑器光标用)
; ---------------------------------------------------------------------------
con_underline:
    CON_LOCK_WRAP con_underline_u
con_underline_u:
    push rax
    push rdx
    push rdi
    mov eax, [con_row]
    shl eax, 4
    add eax, 14
    imul eax, [lfb_pitch]
    mov edx, [con_col]
    shl edx, 5
    add eax, edx
    mov edi, [lfb_phys]
    add edi, eax
    mov eax, [con_fg]
    mov [rdi + 0], eax
    mov [rdi + 4], eax
    mov [rdi + 8], eax
    mov [rdi + 12], eax
    mov [rdi + 16], eax
    mov [rdi + 20], eax
    mov [rdi + 24], eax
    mov [rdi + 28], eax
    mov edx, [lfb_pitch]
    add edi, edx
    mov [rdi + 0], eax
    mov [rdi + 4], eax
    mov [rdi + 8], eax
    mov [rdi + 12], eax
    mov [rdi + 16], eax
    mov [rdi + 20], eax
    mov [rdi + 24], eax
    mov [rdi + 28], eax
    pop rdi
    pop rdx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  con_clear_line:清当前整行(光标置行首)
; ---------------------------------------------------------------------------
con_clear_line:
    CON_LOCK_WRAP con_clear_line_u
con_clear_line_u:
    push rax
    push rbx
    push rcx
    mov eax, [con_row]
    xor ebx, ebx
    call con_gotoxy_u
    mov ecx, [con_cols]
    call con_clear_cells
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  con_clear_eol:清光标到行尾
; ---------------------------------------------------------------------------
con_clear_eol:
    CON_LOCK_WRAP con_clear_eol_u
con_clear_eol_u:
    push rcx
    mov ecx, [con_cols]
    sub ecx, [con_col]
    jle .done
    call con_clear_cells
.done:
    pop rcx
    ret
