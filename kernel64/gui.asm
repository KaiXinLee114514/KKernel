; ============================================================================
;  KKernel x86-64 — 图形界面(GUI): PS/2 鼠标 + 帧缓冲绘制 + 窗口管理
;
;  G1: 桌面(渐变壁纸) + 任务栏 + 开始菜单 + 可拖动/关闭/置顶的窗口 + 鼠标指针
;      - 进入:`gui`(shell); 退出:Esc / 开始菜单「退出 GUI」
;      - 鼠标: PS/2(i8042, IRQ12); 键盘: 复用 kbd_getc(IRQ1)
;      - 渲染: 画到 0x04000000 后备缓冲 → 整屏 blit → 叠加光标
; ============================================================================

[bits 64]

GUI_BACK       equ 0x04000000
GUI_TASKBAR_H  equ 34
GUI_WIN_SZ     equ 40
GUI_NWIN       equ 6
GUI_CUR_H      equ 18
GUI_CUR_W      equ 12

; 颜色 0x00RRGGBB(BGR0 32bpp 小端 = 0x00RRGGBB 按 dword 写)
GUI_DESK_TOP   equ 0x0A3A6E
GUI_DESK_BOT   equ 0x57B7E8
GUI_TB_TOP     equ 0x123F6E
GUI_TB_BOT     equ 0x0A263F
GUI_TB_LINE    equ 0x6FC3FF
GUI_START_TOP  equ 0x2E86C8
GUI_START_BOT  equ 0x145A96
GUI_TB_BTN_TOP equ 0x1E5A8E
GUI_TB_BTN_BOT equ 0x0E3050
GUI_TB_BTN_ALT1 equ 0x2E6DB5
GUI_TB_BTN_ALT2 equ 0x1B4C80
GUI_WIN_BORDER equ 0x5FA8E8
GUI_WIN_BG     equ 0x101820
GUI_TITLE_ACT1 equ 0x2E6DB5
GUI_TITLE_ACT2 equ 0x5AA9E8
GUI_TITLE_INA1 equ 0x33465A
GUI_TITLE_INA2 equ 0x51677E
GUI_TEXT       equ 0xE6EEF5
GUI_TEXT_DIM   equ 0xA9C4DC
GUI_ACCENT     equ 0x6FD3FF
GUI_CLOSE      equ 0xE81123
GUI_MENU_BG    equ 0x0E1B2B
GUI_MENU_HL    equ 0x1F4E7A
GUI_SHADOW     equ 0x00101820

section .text

; ===========================================================================
;  入口:gui_run — 进入 GUI 事件循环(Esc 或开始菜单退出,回到 shell)
; ===========================================================================
gui_run:
    push rbx
    push r12
    push r13
    push r14
    push r15
    call kbd_drain
    call gui_mouse_init
    call gui_state_reset
    call gui_rtc_update
    mov dword [gui_dirty], 1
.loop:
    hlt
    ; ---- 键盘:Esc 退出,其余忽略 ----
.kb:
    call kbd_getc
    jc .nokb
    cmp eax, 0x1B
    je .exit
    jmp .kb
.nokb:
    call gui_mouse_poll
    call gui_rtc_tick
    cmp dword [gui_dirty], 0
    je .loop
    mov dword [gui_dirty], 0
    call gui_render
    jmp .loop
.exit:
    mov dword [gui_dirty], 0
    call con_clear
    mov dword [con_row], 0
    mov dword [con_col], 0
    mov dword [con_fg], 0x00FFFFFF
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ===========================================================================
;  状态复位
; ===========================================================================
gui_state_reset:
    push rax
    push rcx
    push rdi
    mov dword [mouse_buttons], 0
    mov dword [gui_last_btn], 0
    mov dword [gui_m_pkt], 0
    mov dword [gui_drag], -1
    mov dword [gui_menu], 0
    mov dword [gui_dirty], 0
    mov dword [gui_last_sec], -1
    mov eax, [lfb_width]
    shr eax, 1
    mov [mouse_x], eax
    mov eax, [lfb_height]
    shr eax, 1
    mov [mouse_y], eax
    mov [gui_last_mx], eax
    ; z-order = 0..5
    xor ecx, ecx
.z:
    mov [gui_z + rcx], cl
    inc ecx
    cmp ecx, GUI_NWIN
    jb .z
    ; 默认打开的窗口
    mov dword [gui_wins + 0*GUI_WIN_SZ + 32], 1    ; About
    mov dword [gui_wins + 1*GUI_WIN_SZ + 32], 0    ; Clock (关闭)
    mov dword [gui_wins + 2*GUI_WIN_SZ + 32], 1    ; System
    mov dword [gui_wins + 3*GUI_WIN_SZ + 32], 1    ; Notes
    pop rdi
    pop rcx
    pop rax
    ret

; ===========================================================================
;  PS/2 鼠标初始化(i8042)
; ===========================================================================
gui_i8042_waitw:
    push rcx
    mov ecx, 60000
.w:
    in al, 0x64
    test al, 2
    jz .ok
    loop .w
.ok:
    pop rcx
    ret

gui_i8042_cmd:                 ; al = cmd byte to 0x64
    push rax
    call gui_i8042_waitw
    pop rax
    out 0x64, al
    ret

gui_i8042_data:                ; al = data byte to 0x60
    push rax
    call gui_i8042_waitw
    pop rax
    out 0x60, al
    ret

gui_i8042_read:                ; al = byte from 0x60(等 OBF)
    push rcx
    mov ecx, 60000
.r:
    in al, 0x64
    test al, 1
    jnz .ok
    loop .r
    xor eax, eax
    pop rcx
    ret
.ok:
    in al, 0x60
    pop rcx
    ret

gui_i8042_read_nb:             ; 有数据就读到 al,CF=0;否则 CF=1
    in al, 0x64
    test al, 1
    jz .none
    in al, 0x60
    clc
    ret
.none:
    stc
    ret

gui_i8042_aux:                 ; al = byte to aux(0xD4 + data)
    push rax
    push rbx
    mov bl, al
    mov al, 0xD4
    call gui_i8042_cmd
    mov al, bl
    call gui_i8042_data
    pop rbx
    pop rax
    ret

gui_mouse_init:
    push rax
    push rbx
    push rcx
    ; 禁用两设备口
    mov al, 0xAD
    call gui_i8042_cmd
    mov al, 0xA7
    call gui_i8042_cmd
    ; 清输出缓冲
    mov ecx, 8
.clr:
    call gui_i8042_read_nb
    jnc .clr
    ; 使能 aux 口
    mov al, 0xA8
    call gui_i8042_cmd
    ; 重新使能键盘口(前面 0xAD 关了它,否则 GUI 里 Esc/退出后 shell 键盘全死)
    mov al, 0xAE
    call gui_i8042_cmd
    ; 读配置:开 IRQ12、清 mouse clock disable(bit5)
    mov al, 0x20
    call gui_i8042_cmd
    call gui_i8042_read
    mov bl, al
    or  bl, 0x43                  ; bit0=键盘 IRQ1, bit1=鼠标 IRQ12, bit6=scancode 翻译 都开
    and bl, 0xCF                  ; 清 bit4/bit5(键盘/鼠标 clock disable)
    mov al, 0x60
    call gui_i8042_cmd
    mov al, bl
    call gui_i8042_data
    ; 默认设置 + 使能数据报告
    mov al, 0xF6
    call gui_i8042_aux
    mov al, 0xF4
    call gui_i8042_aux
    ; 清 ACK 等残留
    mov ecx, 8
.drain:
    call gui_i8042_read_nb
    jnc .drain
    pop rcx
    pop rbx
    pop rax
    ret

; ===========================================================================
;  鼠标 IRQ12 字节处理:al = 一个字节(状态机拼 3 字节)
; ===========================================================================
gui_mouse_byte:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    movzx ebx, al
    mov eax, [gui_m_pkt]
    cmp eax, 0
    jne .store
    test bl, 0x08
    jz .done                  ; 首字节 bit3 必须为 1
.store:
    mov [gui_m_buf + rax], bl
    inc eax
    mov [gui_m_pkt], eax
    cmp eax, 3
    jb .done
    ; ---- 解析 3 字节 ----
    mov dword [gui_m_pkt], 0
    movzx eax, byte [gui_m_buf]        ; b0
    movzx ecx, byte [gui_m_buf + 1]    ; dx
    movzx edx, byte [gui_m_buf + 2]    ; dy
    mov ebx, ecx
    test eax, 0x10
    jz .xs
    sub ebx, 256
.xs:
    mov ecx, [mouse_x]
    add ecx, ebx
    test ecx, ecx
    jns .x1
    xor ecx, ecx
.x1:
    mov ebx, [lfb_width]
    dec ebx
    cmp ecx, ebx
    jle .x2
    mov ecx, ebx
.x2:
    mov [mouse_x], ecx
    mov ebx, edx
    test eax, 0x20
    jz .ys
    sub ebx, 256
.ys:
    mov ecx, [mouse_y]
    sub ecx, ebx
    test ecx, ecx
    jns .y1
    xor ecx, ecx
.y1:
    mov ebx, [lfb_height]
    dec ebx
    cmp ecx, ebx
    jle .y2
    mov ecx, ebx
.y2:
    mov [mouse_y], ecx
    and eax, 0x07
    mov [mouse_buttons], eax
    mov dword [gui_dirty], 1
.done:
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ===========================================================================
;  绘制基础:gui_pixel / gui_fill_rect / gui_grad_v / gui_glyph / gui_text
;  (坐标/宽高/颜色都在全局,函数自己保存寄存器)
; ===========================================================================
gui_pixel:                     ; edi=x, esi=y, edx=color
    push rax
    push rdi
    push rsi
    test edi, edi
    js .done
    test esi, esi
    js .done
    cmp edi, [lfb_width]
    jge .done
    cmp esi, [lfb_height]
    jge .done
    mov eax, esi
    imul eax, [lfb_pitch]
    shl edi, 2
    add eax, edi
    mov edi, GUI_BACK
    add edi, eax
    mov [rdi], edx
.done:
    pop rsi
    pop rdi
    pop rax
    ret

gui_fill_rect:                 ; edi=x, esi=y, edx=w, ecx=h, r8d=color
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    ; clip left
    test edi, edi
    jns .xok
    mov eax, edi
    neg eax
    add edx, eax
    xor edi, edi
.xok:
    ; clip top
    test esi, esi
    jns .yok
    mov eax, esi
    neg eax
    add ecx, eax
    xor esi, esi
.yok:
    test edx, edx
    jle .done
    test ecx, ecx
    jle .done
    ; clip right
    mov eax, edi
    add eax, edx
    mov ebx, [lfb_width]
    cmp eax, ebx
    jle .rok
    sub ebx, edi
    mov edx, ebx
.rok:
    ; clip bottom
    mov eax, esi
    add eax, ecx
    mov ebx, [lfb_height]
    cmp eax, ebx
    jle .bok
    sub ebx, esi
    mov ecx, ebx
.bok:
    test edx, edx
    jle .done
    test ecx, ecx
    jle .done
    ; dest
    mov eax, esi
    imul eax, [lfb_pitch]
    mov ebx, edi
    shl ebx, 2
    add eax, ebx
    mov edi, GUI_BACK
    add edi, eax
    mov eax, r8d
    mov ebx, [lfb_pitch]
    mov esi, edx
    shl esi, 2
    sub ebx, esi               ; row gap
    cld
.row:
    push rcx
    mov ecx, edx
    rep stosd
    pop rcx
    add edi, ebx
    dec ecx
    jnz .row
.done:
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; gui_grad_v: edi=x, esi=y, edx=w, ecx=h, r8d=top, r9d=bottom
gui_grad_v:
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
    push r12
    push r13
    mov [gui_gx], edi
    mov [gui_gy], esi
    mov [gui_gw], edx
    mov [gui_gh], ecx
    mov [gui_gt], r8d
    mov [gui_gb], r9d
    xor ebx, ebx                ; i = 0
.row:
    ; t = i*256/(h-1)
    mov eax, ebx
    shl eax, 8
    mov ecx, [gui_gh]
    dec ecx
    jz .t0
    xor edx, edx
    div ecx
    jmp .tg
.t0:
    xor eax, eax
.tg:
    mov r10d, eax               ; t
    ; r
    mov eax, [gui_gb]
    shr eax, 16
    and eax, 0xFF
    mov edx, [gui_gt]
    shr edx, 16
    and edx, 0xFF
    sub eax, edx
    imul eax, r10d
    sar eax, 8
    add eax, edx
    mov r11d, eax
    shl r11d, 16
    ; g
    mov eax, [gui_gb]
    shr eax, 8
    and eax, 0xFF
    mov edx, [gui_gt]
    shr edx, 8
    and edx, 0xFF
    sub eax, edx
    imul eax, r10d
    sar eax, 8
    add eax, edx
    shl eax, 8
    or r11d, eax
    ; b
    mov eax, [gui_gb]
    and eax, 0xFF
    mov edx, [gui_gt]
    and edx, 0xFF
    sub eax, edx
    imul eax, r10d
    sar eax, 8
    add eax, edx
    or r11d, eax
    ; fill_rect(gx, gy+i, gw, 1, color)
    mov edi, [gui_gx]
    mov esi, [gui_gy]
    add esi, ebx
    mov edx, [gui_gw]
    mov ecx, 1
    mov r8d, r11d
    call gui_fill_rect
    inc ebx
    cmp ebx, [gui_gh]
    jb .row
    pop r13
    pop r12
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

; gui_glyph: eax=字形地址, ecx=宽(8/16); 画到 [gui_tx],[gui_ty], 颜色 [gui_tc]
gui_glyph:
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
    mov r8, rax
    mov r9d, ecx
    shr r9d, 3                  ; bytes/row (1|2)
    mov eax, [gui_ty]
    imul eax, [lfb_pitch]
    mov edx, [gui_tx]
    shl edx, 2
    add eax, edx
    mov edi, GUI_BACK
    add edi, eax
    mov r11d, 16                ; rows
.row:
    push rdi
    xor ecx, ecx                ; byte idx
.byte:
    movzx edx, byte [r8 + rcx]
    mov r10d, 0x80
    mov ebx, 8
.bit:
    xor eax, eax
    test dl, r10b
    jz .z
    mov eax, [gui_tc]
.z:
    mov [rdi], eax
    add rdi, 4
    shr r10b, 1
    dec ebx
    jnz .bit
    inc ecx
    cmp ecx, r9d
    jb .byte
    pop rdi
    add r8, r9
    mov eax, [lfb_pitch]
    add rdi, rax
    dec r11d
    jnz .row
    ; x += width
    mov eax, r9d
    shl eax, 3
    add [gui_tx], eax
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

; gui_text: edi=x, esi=y, rdx=UTF-8 串, ecx=color
gui_text:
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
    mov [gui_tx], edi
    mov [gui_ty], esi
    mov [gui_tc], ecx
    mov r11, rdx
.loop:
    movzx eax, byte [r11]
    test eax, eax
    jz .done
    inc r11
    cmp eax, 0x80
    jb .ascii
    ; UTF-8 解码
    cmp eax, 0xE0
    jb .two
    cmp eax, 0xF0
    jb .three
    and eax, 0x07
    shl eax, 6
    movzx ebx, byte [r11]
    and ebx, 0x3F
    or eax, ebx
    inc r11
    shl eax, 6
    movzx ebx, byte [r11]
    and ebx, 0x3F
    or eax, ebx
    inc r11
    shl eax, 6
    movzx ebx, byte [r11]
    and ebx, 0x3F
    or eax, ebx
    inc r11
    jmp .cp
.two:
    and eax, 0x1F
    shl eax, 6
    movzx ebx, byte [r11]
    and ebx, 0x3F
    or eax, ebx
    inc r11
    jmp .cp
.three:
    and eax, 0x0F
    shl eax, 6
    movzx ebx, byte [r11]
    and ebx, 0x3F
    or eax, ebx
    inc r11
    shl eax, 6
    movzx ebx, byte [r11]
    and ebx, 0x3F
    or eax, ebx
    inc r11
.cp:
    cmp eax, 0x80
    jb .ascii
    call font_glyph             ; eax=cp → eax=addr, ecx=宽
    test eax, eax
    jnz .drawg
    mov eax, '?'
    mov ecx, 8
    lea rbx, [vga437_8x16]
    mov edx, eax
    shl edx, 4
    add rbx, rdx
    mov eax, ebx
    jmp .drawg
.ascii:
    mov ebx, eax
    shl ebx, 4
    lea rax, [vga437_8x16]
    add rax, rbx
    mov ecx, 8
.drawg:
    call gui_glyph
    jmp .loop
.done:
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

; ===========================================================================
;  整屏 blit 到 LFB + 光标
; ===========================================================================
gui_blit_all:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    mov esi, GUI_BACK
    mov edi, [lfb_phys]
    mov ebx, [lfb_height]
    cld
.row:
    mov ecx, [lfb_width]
    rep movsd
    mov eax, [lfb_pitch]
    mov edx, [lfb_width]
    shl edx, 2
    sub eax, edx
    add esi, eax
    add edi, eax
    dec ebx
    jnz .row
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; gui_draw_cursor: 把箭头画到 LFB(黑描边+白填充,偏移法)
gui_draw_cursor:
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
    mov r8d, [mouse_x]
    mov r9d, [mouse_y]
    ; pass 0 = black(offset +1,+1), pass 1 = white(offset 0,0)
    xor r10d, r10d              ; pass
.pass:
    xor ebx, ebx                ; row
.row:
    cmp ebx, GUI_CUR_H
    jae .next_pass
    mov eax, r9d
    add eax, ebx
    test r10d, r10d
    jz .noyoff
    inc eax
.noyoff:
    cmp eax, [lfb_height]
    jae .next_pass
    imul eax, [lfb_pitch]
    mov edx, r8d
    test r10d, r10d
    jz .noxoff
    inc edx
.noxoff:
    shl edx, 2
    add eax, edx
    mov edi, [lfb_phys]
    add edi, eax
    movzx esi, word [gui_cur_mask + rbx*2]
    xor ecx, ecx                ; col
.col:
    cmp ecx, GUI_CUR_W
    jae .nextrow
    mov edx, 15
    sub edx, ecx
    bt esi, edx
    jnc .nextcol
    ; bounds
    mov eax, r8d
    add eax, ecx
    test r10d, r10d
    jz .xok
    inc eax
.xok:
    cmp eax, [lfb_width]
    jae .nextcol
    mov eax, 0x00121212         ; black-ish
    test r10d, r10d
    jz .pix
    mov eax, 0x00FFFFFF         ; white
.pix:
    push rdi
    mov edx, ecx
    shl edx, 2
    test r10d, r10d
    jz .noadd
    add edx, 4
.noadd:
    add edi, edx
    mov [rdi], eax
    pop rdi
.nextcol:
    inc ecx
    jmp .col
.nextrow:
    inc ebx
    jmp .row
.next_pass:
    inc r10d
    cmp r10d, 2
    jb .pass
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

; ===========================================================================
;  窗口管理
; ===========================================================================
; gui_raise: edi = 窗口号 → 置顶
gui_raise:
    push rax
    push rcx
    push rdx
    mov eax, edi
    xor ecx, ecx
.find:
    cmp ecx, GUI_NWIN
    jae .done
    movzx edx, byte [gui_z + rcx]
    cmp edx, eax
    je .found
    inc ecx
    jmp .find
.found:
.shift:
    cmp ecx, GUI_NWIN-1
    jae .put
    movzx edx, byte [gui_z + rcx + 1]
    mov [gui_z + rcx], dl
    inc ecx
    jmp .shift
.put:
    mov [gui_z + GUI_NWIN-1], al
    mov dword [gui_dirty], 1
.done:
    pop rdx
    pop rcx
    pop rax
    ret

; gui_open_win: edi = 窗口号 → 打开+置顶
gui_open_win:
    push rax
    mov eax, edi
    imul eax, GUI_WIN_SZ
    mov dword [gui_wins + rax + 32], 1
    call gui_raise
    mov dword [gui_dirty], 1
    pop rax
    ret

; gui_draw_win: edi = 窗口号
gui_draw_win:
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
    mov eax, edi
    imul eax, GUI_WIN_SZ
    lea rsi, [gui_wins]
    add rsi, rax
    cmp dword [rsi + 32], 0
    je .done
    mov [gui_wp], rsi
    mov [gui_wi], edi
    mov eax, [rsi + 0]
    mov [gui_wx], eax
    mov eax, [rsi + 4]
    mov [gui_wy], eax
    mov eax, [rsi + 8]
    mov [gui_ww], eax
    mov eax, [rsi + 12]
    mov [gui_wh], eax
    ; 阴影
    mov edi, [gui_wx]
    add edi, 5
    mov esi, [gui_wy]
    add esi, 5
    mov edx, [gui_ww]
    mov ecx, [gui_wh]
    mov r8d, GUI_SHADOW
    call gui_fill_rect
    ; 背景
    mov edi, [gui_wx]
    mov esi, [gui_wy]
    mov edx, [gui_ww]
    mov ecx, [gui_wh]
    mov r8d, GUI_WIN_BG
    call gui_fill_rect
    ; 边框 4 条
    mov edi, [gui_wx]
    mov esi, [gui_wy]
    mov edx, [gui_ww]
    mov ecx, 1
    mov r8d, GUI_WIN_BORDER
    call gui_fill_rect
    mov edi, [gui_wx]
    mov esi, [gui_wy]
    add esi, [gui_wh]
    dec esi
    mov edx, [gui_ww]
    mov ecx, 1
    mov r8d, GUI_WIN_BORDER
    call gui_fill_rect
    mov edi, [gui_wx]
    mov esi, [gui_wy]
    mov edx, 1
    mov ecx, [gui_wh]
    mov r8d, GUI_WIN_BORDER
    call gui_fill_rect
    mov edi, [gui_wx]
    add edi, [gui_ww]
    dec edi
    mov esi, [gui_wy]
    mov edx, 1
    mov ecx, [gui_wh]
    mov r8d, GUI_WIN_BORDER
    call gui_fill_rect
    ; 标题栏: 是否活动窗口(gui_z[5]==idx)
    movzx eax, byte [gui_z + GUI_NWIN-1]
    cmp eax, [gui_wi]
    jne .inactive
    mov r8d, GUI_TITLE_ACT1
    mov r9d, GUI_TITLE_ACT2
    jmp .titlebar
.inactive:
    mov r8d, GUI_TITLE_INA1
    mov r9d, GUI_TITLE_INA2
.titlebar:
    mov edi, [gui_wx]
    add edi, 1
    mov esi, [gui_wy]
    add esi, 1
    mov edx, [gui_ww]
    sub edx, 2
    mov ecx, 22
    call gui_grad_v
    ; 标题文字
    mov rsi, [gui_wp]
    mov rdx, [rsi + 16]
    mov edi, [gui_wx]
    add edi, 8
    mov esi, [gui_wy]
    add esi, 5
    mov ecx, 0x00FFFFFF
    call gui_text
    ; 关闭按钮(X)
    mov edi, [gui_wx]
    add edi, [gui_ww]
    sub edi, 22
    mov esi, [gui_wy]
    add esi, 4
    mov edx, 18
    mov ecx, 18
    mov r8d, GUI_CLOSE
    call gui_fill_rect
    ; 画 X: 两条对角线
    xor ebx, ebx
.xloop:
    cmp ebx, 10
    jae .xdone
    mov edi, [gui_wx]
    add edi, [gui_ww]
    sub edi, 18
    add edi, ebx
    mov esi, [gui_wy]
    add esi, 8
    add esi, ebx
    mov edx, 0x00FFFFFF
    call gui_pixel
    mov edi, [gui_wx]
    add edi, [gui_ww]
    sub edi, 9
    sub edi, ebx
    mov esi, [gui_wy]
    add esi, 8
    add esi, ebx
    mov edx, 0x00FFFFFF
    call gui_pixel
    inc ebx
    jmp .xloop
.xdone:
    ; 内容区: kind = [win + 36]
    mov rsi, [gui_wp]
    mov eax, [rsi + 36]
    cmp eax, 1
    je .clockbody
    ; 文本行
    mov rbx, [rsi + 24]
    test rbx, rbx
    jz .done
    mov r9d, [gui_wy]
    add r9d, 34
.lines:
    mov rdx, [rbx]
    test rdx, rdx
    jz .done
    mov edi, [gui_wx]
    add edi, 12
    mov esi, r9d
    mov ecx, GUI_TEXT
    call gui_text
    add r9d, 19
    add rbx, 8
    jmp .lines
.clockbody:
    mov edi, [gui_wx]
    add edi, 26
    mov esi, [gui_wy]
    add esi, 50
    lea rdx, [gui_clock_buf]
    mov ecx, GUI_ACCENT
    call gui_text
    mov edi, [gui_wx]
    add edi, 26
    mov esi, [gui_wy]
    add esi, 84
    lea rdx, [gui_date_buf]
    mov ecx, GUI_TEXT_DIM
    call gui_text
    mov edi, [gui_wx]
    add edi, 26
    mov esi, [gui_wy]
    add esi, 112
    lea rdx, [gui_str_clockhint]
    mov ecx, GUI_TEXT
    call gui_text
.done:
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

; ===========================================================================
;  任务栏 / 开始菜单 / 渲染
; ===========================================================================
gui_draw_taskbar:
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
    ; 背景
    mov edi, 0
    mov esi, [lfb_height]
    sub esi, GUI_TASKBAR_H
    mov edx, [lfb_width]
    mov ecx, GUI_TASKBAR_H
    mov r8d, GUI_TB_TOP
    mov r9d, GUI_TB_BOT
    call gui_grad_v
    ; 顶线
    mov edi, 0
    mov esi, [lfb_height]
    sub esi, GUI_TASKBAR_H
    mov edx, [lfb_width]
    mov ecx, 2
    mov r8d, GUI_TB_LINE
    call gui_fill_rect
    ; 开始按钮
    mov edi, 6
    mov esi, [lfb_height]
    sub esi, GUI_TASKBAR_H
    add esi, 4
    mov edx, 86
    mov ecx, 26
    mov r8d, GUI_START_TOP
    mov r9d, GUI_START_BOT
    call gui_grad_v
    ; 开始按钮 4 色旗
    mov ebx, 0
.flag:
    cmp ebx, 4
    jae .flag_done
    mov edi, 14
    mov esi, [lfb_height]
    sub esi, GUI_TASKBAR_H
    add esi, 11
    mov eax, ebx
    and eax, 1
    imul eax, 8
    add edi, eax
    shr eax, 1
    mov eax, ebx
    shr eax, 1
    imul eax, 8
    add esi, eax
    mov edx, 7
    mov ecx, 7
    lea rax, [gui_flag_colors]
    mov r8d, [rax + rbx*4]
    call gui_fill_rect
    inc ebx
    jmp .flag
.flag_done:
    mov edi, 34
    mov esi, [lfb_height]
    sub esi, GUI_TASKBAR_H
    add esi, 10
    lea rdx, [gui_str_start]
    mov ecx, 0x00FFFFFF
    call gui_text
    ; 窗口按钮
    xor ebx, ebx               ; i
    xor r10d, r10d             ; k(已开窗口计数)
.btnloop:
    cmp ebx, GUI_NWIN
    jae .btndone
    mov eax, ebx
    imul eax, GUI_WIN_SZ
    cmp dword [gui_wins + rax + 32], 0
    je .btnnext
    ; x0 = 100 + k*140, y = h-30, w=132,h=24
    mov edi, r10d
    imul edi, 140
    add edi, 100
    mov esi, [lfb_height]
    sub esi, GUI_TASKBAR_H
    add esi, 5
    mov edx, 132
    mov ecx, 24
    ; 是否活动窗口
    movzx eax, byte [gui_z + GUI_NWIN-1]
    cmp eax, ebx
    jne .btn_inact
    mov r8d, GUI_TB_BTN_ALT1
    mov r9d, GUI_TB_BTN_ALT2
    jmp .btn_grad
.btn_inact:
    mov r8d, GUI_TB_BTN_TOP
    mov r9d, GUI_TB_BTN_BOT
.btn_grad:
    call gui_grad_v
    ; 标题文字(截断: 最多 12 个 ASCII 宽? 简单直接画)
    mov eax, ebx
    imul eax, GUI_WIN_SZ
    lea rsi, [gui_wins]
    add rsi, rax
    mov rdx, [rsi + 16]
    mov edi, r10d
    imul edi, 140
    add edi, 108
    mov esi, [lfb_height]
    sub esi, GUI_TASKBAR_H
    add esi, 9
    mov ecx, 0x00FFFFFF
    call gui_text
    inc r10d
.btnnext:
    inc ebx
    jmp .btnloop
.btndone:
    ; 时钟
    mov edi, [lfb_width]
    sub edi, 76
    mov esi, [lfb_height]
    sub esi, GUI_TASKBAR_H
    add esi, 10
    lea rdx, [gui_clock_buf]
    mov ecx, 0x00FFFFFF
    call gui_text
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

; gui_draw_menu: 开始菜单
gui_draw_menu:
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
    cmp dword [gui_menu], 0
    je .done
    mov eax, [lfb_height]
    sub eax, GUI_TASKBAR_H + 150
    mov [gui_menuy], eax
    ; 阴影+面板
    mov edi, 8
    mov esi, [gui_menuy]
    add esi, 5
    mov edx, 204
    mov ecx, 150
    mov r8d, GUI_SHADOW
    call gui_fill_rect
    mov edi, 4
    mov esi, [gui_menuy]
    mov edx, 204
    mov ecx, 150
    mov r8d, GUI_MENU_BG
    call gui_fill_rect
    ; 边框
    mov edi, 4
    mov esi, [gui_menuy]
    mov edx, 204
    mov ecx, 2
    mov r8d, GUI_WIN_BORDER
    call gui_fill_rect
    ; 顶部标题
    mov edi, 16
    mov esi, [gui_menuy]
    add esi, 8
    lea rdx, [gui_str_menu_hdr]
    mov ecx, GUI_ACCENT
    call gui_text
    ; 4 个菜单项
    xor ebx, ebx
.item:
    cmp ebx, 4
    jae .done
    mov r10d, [gui_menuy]
    add r10d, 8
    mov eax, ebx
    imul eax, 34
    add r10d, eax               ; iy
    ; 悬停高亮
    mov eax, [mouse_x]
    cmp eax, 12
    jl .nohl
    cmp eax, 196
    jg .nohl
    mov eax, [mouse_y]
    cmp eax, r10d
    jl .nohl
    mov ecx, r10d
    add ecx, 30
    cmp eax, ecx
    jg .nohl
    mov edi, 12
    mov esi, r10d
    mov edx, 184
    mov ecx, 30
    mov r8d, GUI_MENU_HL
    call gui_fill_rect
.nohl:
    ; 文字
    lea rax, [gui_menu_items]
    mov rdx, [rax + rbx*8]
    mov edi, 26
    mov esi, r10d
    add esi, 7
    mov ecx, GUI_TEXT
    call gui_text
    inc ebx
    jmp .item
.done:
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

; gui_render: 全屏重绘
gui_render:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    ; 壁纸
    xor edi, edi
    xor esi, esi
    mov edx, [lfb_width]
    mov ecx, [lfb_height]
    sub ecx, GUI_TASKBAR_H
    mov r8d, GUI_DESK_TOP
    mov r9d, GUI_DESK_BOT
    call gui_grad_v
    ; 水印
    mov edi, [lfb_width]
    sub edi, 300
    mov esi, [lfb_height]
    sub esi, 210
    lea rdx, [gui_str_wm]
    mov ecx, 0x2E6FA8
    call gui_text
    mov edi, [lfb_width]
    sub edi, 300
    mov esi, [lfb_height]
    sub esi, 185
    lea rdx, [gui_str_wm2]
    mov ecx, 0x2E6FA8
    call gui_text
    ; 任务栏
    call gui_draw_taskbar
    ; 开始菜单
    call gui_draw_menu
    ; 窗口(按 z 序)
    xor ebx, ebx
.wl:
    cmp ebx, GUI_NWIN
    jae .wdone
    movzx edi, byte [gui_z + rbx]
    call gui_draw_win
    inc ebx
    jmp .wl
.wdone:
    call gui_blit_all
    call gui_draw_cursor
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ===========================================================================
;  RTC 时钟/日期(供窗口与任务栏)
; ===========================================================================
gui_rtc_reg:                   ; al=reg → al
    push rdx
    mov dx, 0x70
    out dx, al
    mov dx, 0x71
    in al, dx
    pop rdx
    ret

gui_rtc_get:                   ; al=reg → eax=二进制值
    push rbx
    call gui_rtc_reg
    movzx eax, al
    test byte [gui_rtcb], 0x04
    jnz .bin
    call rtc_bcd
.bin:
    pop rbx
    ret

gui_2dig:                      ; edi=ptr, eax=0..99
    push rax
    push rbx
    push rcx
    push rdx
    push rdi
    mov ecx, 10
    xor edx, edx
    div ecx
    add al, '0'
    add dl, '0'
    mov [rdi], al
    mov [rdi+1], dl
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

gui_4dig:                      ; edi=ptr, eax=0..9999
    push rax
    push rbx
    push rcx
    push rdx
    push rdi
    mov ebx, 1000
    xor edx, edx
    div ebx
    add al, '0'
    mov [rdi], al
    inc rdi
    mov eax, edx
    mov ebx, 100
    xor edx, edx
    div ebx
    add al, '0'
    mov [rdi], al
    inc rdi
    mov eax, edx
    mov ebx, 10
    xor edx, edx
    div ebx
    add al, '0'
    mov [rdi], al
    inc rdi
    mov eax, edx
    add al, '0'
    mov [rdi], al
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

gui_rtc_update:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    mov al, 0x0B
    call gui_rtc_reg
    mov [gui_rtcb], al
    mov al, 0x00
    call gui_rtc_get
    mov [gui_rs], eax
    mov al, 0x02
    call gui_rtc_get
    mov [gui_rm], eax
    ; 时(处理 12/24 小时)
    mov al, 0x04
    call gui_rtc_reg
    movzx ebx, al
    mov ecx, ebx
    and ecx, 0x80               ; PM 位
    and ebx, 0x7F
    test byte [gui_rtcb], 0x04
    jnz .hbin
    mov al, bl
    call rtc_bcd
    mov ebx, eax
.hbin:
    test byte [gui_rtcb], 0x02  ; 24h?
    jnz .h24
    cmp ebx, 12
    jb .h12
    sub ebx, 12
.h12:
    test ecx, 0x80
    jz .h24
    add ebx, 12
.h24:
    mov [gui_rh], ebx
    ; 日/月/年/世纪
    mov al, 0x07
    call gui_rtc_get
    mov [gui_rd], eax
    mov al, 0x08
    call gui_rtc_get
    mov [gui_rmon], eax
    mov al, 0x09
    call gui_rtc_get
    mov [gui_ry], eax
    mov al, 0x32
    call gui_rtc_reg
    movzx eax, al
    test byte [gui_rtcb], 0x04
    jnz .cbin
    call rtc_bcd
.cbin:
    test eax, eax
    jnz .cok
    mov eax, 20
.cok:
    cmp eax, 19
    jb .c20
    cmp eax, 22
    jb .cuse
.c20:
    mov eax, 20
.cuse:
    mov [gui_rc], eax
    ; 格式化时间 HH:MM:SS
    lea rdi, [gui_clock_buf]
    mov eax, [gui_rh]
    call gui_2dig
    add rdi, 2
    mov byte [rdi], ':'
    inc rdi
    mov eax, [gui_rm]
    call gui_2dig
    add rdi, 2
    mov byte [rdi], ':'
    inc rdi
    mov eax, [gui_rs]
    call gui_2dig
    mov byte [rdi+2], 0
    ; 格式化日期 YYYY-MM-DD
    lea rdi, [gui_date_buf]
    mov eax, [gui_rc]
    mov ebx, 100
    imul eax, ebx
    add eax, [gui_ry]
    call gui_4dig
    add rdi, 4
    mov byte [rdi], '-'
    inc rdi
    mov eax, [gui_rmon]
    call gui_2dig
    add rdi, 2
    mov byte [rdi], '-'
    inc rdi
    mov eax, [gui_rd]
    call gui_2dig
    mov byte [rdi+2], 0
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

gui_rtc_tick:
    push rax
    push rcx
    push rdx
    mov rax, [ticks]
    mov ecx, 100
    xor edx, edx
    div rcx
    cmp rax, [gui_last_sec]
    je .no
    mov [gui_last_sec], rax
    call gui_rtc_update
    mov dword [gui_dirty], 1
.no:
    pop rdx
    pop rcx
    pop rax
    ret

; ===========================================================================
;  鼠标事件轮询: 按键边沿 → 点击; 拖动; 更新 dirty
; ===========================================================================
gui_mouse_poll:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    mov eax, [mouse_buttons]
    and eax, 7
    mov ebx, [gui_last_btn]
    mov ecx, eax
    xor ecx, ebx
    test ecx, ecx
    jz .no_change
    ; 左键按下?
    test eax, 1
    jz .no_press
    call gui_click_at
.no_press:
    mov eax, [mouse_buttons]
    and eax, 7
    test eax, 1
    jnz .no_change
    mov dword [gui_drag], -1
.no_change:
    mov eax, [mouse_buttons]
    and eax, 7
    mov [gui_last_btn], eax
    ; 正在拖动?
    mov eax, [gui_drag]
    cmp eax, -1
    je .not_drag
    imul eax, GUI_WIN_SZ
    lea rsi, [gui_wins]
    add rsi, rax
    mov eax, [mouse_x]
    sub eax, [gui_drag_dx]
    test eax, eax
    jns .xok
    xor eax, eax
.xok:
    mov [rsi], eax
    mov eax, [mouse_y]
    sub eax, [gui_drag_dy]
    test eax, eax
    jns .yok
    xor eax, eax
.yok:
    mov [rsi+4], eax
    mov dword [gui_dirty], 1
.not_drag:
    ; 位置变化 → 重绘
    mov eax, [mouse_x]
    cmp eax, [gui_last_mx]
    jne .dirty
    mov eax, [mouse_y]
    cmp eax, [gui_last_my]
    je .done
.dirty:
    mov eax, [mouse_x]
    mov [gui_last_mx], eax
    mov eax, [mouse_y]
    mov [gui_last_my], eax
    mov dword [gui_dirty], 1
.done:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; gui_click_at: 用 [mouse_x],[mouse_y] 处理左键点击
gui_click_at:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    mov r8d, [mouse_x]
    mov r9d, [mouse_y]
    ; ---- 1) 菜单开着? ----
    cmp dword [gui_menu], 0
    je .not_menu
    mov eax, [lfb_height]
    sub eax, GUI_TASKBAR_H + 150
    mov r10d, eax               ; menuy
    mov eax, r10d
    add eax, 150
    cmp r9d, r10d
    jl .menu_close
    cmp r9d, eax
    jg .menu_close
    cmp r8d, 4
    jl .menu_close
    cmp r8d, 208
    jg .menu_close
    ; item = (my - menuy - 8) / 34
    mov eax, r9d
    sub eax, r10d
    sub eax, 8
    js .menu_close
    xor edx, edx
    mov ecx, 34
    div ecx
    cmp edx, 30
    jae .menu_close
    cmp eax, 4
    jae .menu_close
    ; 0..3
    cmp eax, 0
    je .it_about
    cmp eax, 1
    je .it_clock
    cmp eax, 2
    je .it_sys
    ; exit
    mov dword [gui_menu], 0
    mov dword [gui_exit_req], 1
    ; 用 Esc 等效: 直接设置退出标志由调用方处理? 这里只设标志, 由 gui_run 轮询
    ; 简单起见: 把 'Esc' 键码塞进键盘缓冲
    mov ax, 0x1B
    call kbd_put
    jmp .done
.it_about:
    mov edi, 0
    call gui_open_win
    jmp .menu_close
.it_clock:
    mov edi, 1
    call gui_open_win
    jmp .menu_close
.it_sys:
    mov edi, 2
    call gui_open_win
    jmp .menu_close
.menu_close:
    mov dword [gui_menu], 0
    mov dword [gui_dirty], 1
    jmp .done
.not_menu:
    ; ---- 2) 任务栏? ----
    mov eax, [lfb_height]
    sub eax, GUI_TASKBAR_H
    cmp r9d, eax
    jl .not_tb
    ; 开始按钮 x 6..92
    cmp r8d, 6
    jl .done
    cmp r8d, 92
    jg .tb_win
    mov dword [gui_menu], 1
    mov dword [gui_dirty], 1
    jmp .done
.tb_win:
    xor ebx, ebx                ; k
    xor r10d, r10d              ; i
.tb_loop:
    cmp r10d, GUI_NWIN
    jae .done
    mov eax, r10d
    imul eax, GUI_WIN_SZ
    cmp dword [gui_wins + rax + 32], 0
    je .tb_next
    ; 按钮 k: x0=100+k*140
    mov ecx, ebx
    imul ecx, 140
    add ecx, 100
    cmp r8d, ecx
    jl .tb_next
    lea edx, [ecx + 132]
    cmp r8d, edx
    jg .tb_next
    mov edi, r10d
    call gui_open_win
    jmp .done
.tb_next:
    mov eax, r10d
    imul eax, GUI_WIN_SZ
    cmp dword [gui_wins + rax + 32], 0
    je .tb_next2
    inc ebx
.tb_next2:
    inc r10d
    jmp .tb_loop
.not_tb:
    ; ---- 3) 窗口: 从最上层往下找 ----
    mov ebx, GUI_NWIN-1
.win_scan:
    cmp ebx, 0
    jl .win_none
    movzx edi, byte [gui_z + rbx]
    mov eax, edi
    imul eax, GUI_WIN_SZ
    lea rsi, [gui_wins]
    add rsi, rax
    cmp dword [rsi + 32], 0
    je .win_prev
    ; 命中测试
    mov eax, [rsi + 0]
    cmp r8d, eax
    jl .win_prev
    add eax, [rsi + 8]
    cmp r8d, eax
    jg .win_prev
    mov eax, [rsi + 4]
    cmp r9d, eax
    jl .win_prev
    add eax, [rsi + 12]
    cmp r9d, eax
    jg .win_prev
    ; 关闭按钮?
    mov eax, [rsi + 0]
    add eax, [rsi + 8]
    sub eax, 22
    cmp r8d, eax
    jl .win_title
    mov eax, [rsi + 4]
    add eax, 26
    cmp r9d, eax
    jg .win_title
    mov dword [rsi + 32], 0
    mov dword [gui_drag], -1
    mov dword [gui_dirty], 1
    jmp .done
.win_title:
    mov eax, [rsi + 4]
    add eax, 24
    cmp r9d, eax
    jg .win_body
    ; 开始拖动
    mov [gui_drag], edi
    mov eax, r8d
    sub eax, [rsi + 0]
    mov [gui_drag_dx], eax
    mov eax, r9d
    sub eax, [rsi + 4]
    mov [gui_drag_dy], eax
.win_body:
    call gui_raise
    jmp .done
.win_prev:
    dec ebx
    jmp .win_scan
.win_none:
.done:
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

; ===========================================================================
;  数据
; ===========================================================================
align 8
gui_str_wm    db 'KKernel x86-64', 0
gui_str_wm2   db 'GUI · M1', 0
gui_str_start db '开始', 0
gui_str_menu_hdr db 'KKernel', 0
gui_str_clockhint db '系统时间', 0
gui_flag_colors:
    dd 0x00E74C3C, 0x002ECC71, 0x004A9AD8, 0x00F1C40F

align 8
gui_menu_items:
    dq gui_mi_0, gui_mi_1, gui_mi_2, gui_mi_3
gui_mi_0 db '关于 KKernel', 0
gui_mi_1 db '时钟', 0
gui_mi_2 db '系统信息', 0
gui_mi_3 db '退出 GUI', 0

align 8
gtitle0 db '关于 KKernel', 0
gtitle1 db '时钟', 0
gtitle2 db '系统信息', 0
gtitle3 db '操作提示', 0
g0l1 db 'KKernel x86-64 GUI', 0
g0l2 db '64 位内核 · FAT16 · 调度', 0
g0l3 db '图形 · 鼠标 · 窗口', 0
g0l4 db '© 2026 Kai. All Rights Reserved.', 0
gbody0:
    dq g0l1, g0l2, g0l3, g0l4, 0
g2l1 db 'CPU : x86-64 long mode', 0
g2l2 db 'RAM : 128 MiB', 0
g2l3 db 'LFB : 800x600x32', 0
g2l4 db 'FAT16: mounted', 0
g2l5 db 'HZ  : 100 ticks/s', 0
gbody2:
    dq g2l1, g2l2, g2l3, g2l4, g2l5, 0
g3l1 db '拖动标题栏移动窗口', 0
g3l2 db '点关闭按钮或右上角 X', 0
g3l3 db '开始菜单: 打开窗口/退出', 0
g3l4 db '按 Esc 退出 GUI', 0
gbody3:
    dq g3l1, g3l2, g3l3, g3l4, 0

align 8
; 窗口表: +0 x, +4 y, +8 w, +12 h, +16 标题(dq), +24 body(dq), +32 open, +36 kind(0=文本,1=时钟)
gui_wins:
    dd 250, 120, 330, 200
    dq gtitle0
    dq gbody0
    dd 1, 0
    dd 560, 150, 210, 160
    dq gtitle1
    dq 0
    dd 0, 1
    dd 110, 280, 330, 190
    dq gtitle2
    dq gbody2
    dd 1, 0
    dd 470, 360, 300, 150
    dq gtitle3
    dq gbody3
    dd 1, 0
    dd 0, 0, 200, 120
    dq gtitle0
    dq 0
    dd 0, 0
    dd 0, 0, 200, 120
    dq gtitle0
    dq 0
    dd 0, 0

gui_z db 4, 5, 1, 0, 2, 3

; 指针箭头 12x18 (bit15 = 最左列)
gui_cur_mask:
    dw 0x8000, 0xC000, 0xA000, 0x9000, 0x8800, 0x8400, 0x8200, 0x8100
    dw 0x8080, 0x8040, 0x8020, 0x83F0, 0x9200, 0x8A00, 0x8600, 0x8200
    dw 0x8200, 0x8100

align 4
mouse_x       dd 0
mouse_y       dd 0
mouse_buttons dd 0
gui_m_pkt     dd 0
gui_m_buf     times 4 db 0
gui_last_btn  dd 0
gui_last_mx   dd 0
gui_last_my   dd 0
gui_dirty     dd 0
gui_menu      dd 0
gui_drag      dd -1
gui_drag_dx   dd 0
gui_drag_dy   dd 0
gui_exit_req  dd 0
gui_last_sec  dq -1
gui_gx        dd 0
gui_gy        dd 0
gui_gw        dd 0
gui_gh        dd 0
gui_gt        dd 0
gui_gb        dd 0
gui_tx        dd 0
gui_ty        dd 0
gui_tc        dd 0
gui_tmp       dd 0
gui_wx        dd 0
gui_wy        dd 0
gui_ww        dd 0
gui_wh        dd 0
gui_wi        dd 0
gui_wp        dq 0
gui_menuy     dd 0
gui_rs        dd 0
gui_rm        dd 0
gui_rh        dd 0
gui_rd        dd 0
gui_rmon      dd 0
gui_ry        dd 0
gui_rc        dd 0
gui_rtcb      dd 0
gui_clock_buf times 12 db 0
gui_date_buf  times 12 db 0
