; ============================================================================
;  KKernel — 交互式网页查看器(view):把抓到的页面渲染进内存缓冲,然后在
;  文本终端里滚动查看、用方向键/Tab 选链接、回车打开、u 返回、q 退出。
;
;  页面缓冲用 pmem 分配 17 页(16 页 = 64 KiB 文本 + 1 页 = 4 KiB 行偏移表),
;  进程生命周期内只分配一次,之后反复复用。
;
;  与 net.asm 的配合:
;    - http_out_mode = 1 时,http_render 的输出改走 view_buf_put 写进缓冲;
;    - http_link_add 打印 "[n] " 前把 view_capture 置 1,view_buf_put 据此
;      记录第 n 个链接标记所在的行/列,用来高亮和跳转;
;    - 抓网页复用 http_set_url / http_visit(重定向、相对链接解析都在里面)。
; ============================================================================

VIEW_TEXT_PAGES equ 16
VIEW_TEXT_CAP   equ VIEW_TEXT_PAGES * 4096
VIEW_MAX_LINES  equ 2048

; ---------------------------------------------------------------------------
;  页面缓冲与查看器状态
; ---------------------------------------------------------------------------
view_text_ptr   dd 0                    ; 页面文本(64 KiB,行以 NUL 分隔)
view_line_ptr   dd 0                    ; 行偏移表(2048 项,每项 4 B)
view_pos        dd 0                    ; 文本写指针
view_col        dd 0                    ; 当前行已写字节数
view_nlines     dd 0                    ; 已记录的行数
view_capture    dd 0                    ; 1=下一个 '[' 记链接位置 2=已记
view_top        dd 0                    ; 屏幕第一行对应的页行号
view_sel        dd 0                    ; 当前选中的链接序号(0 起)
view_nlinks     dd 0                    ; 本页链接数
view_rows       dd 25                   ; 终端行数
view_cols       dd 80                   ; 终端列数
view_key        dd 0
view_load_url   dd 0
view_load_ret   dd 0
view_buf_ch     db 0
view_hl_row     dd 0
view_hl_col     dd 0
view_pop_ret    dd 0
view_old_ctrl   dd 0
view_vps_max    dd 0
view_vps_len    dd 0
view_vps_tail   db 0
view_link_line  times HTTP_MAX_LINKS dd 0
view_link_col   times HTTP_MAX_LINKS dd 0
view_hist_tab   times 4 * 256 db 0      ; 返回历史(4 个 URL)
view_hist_depth dd 0
view_cur_url    times 256 db 0
view_scratch    times 320 db 0
view_dec_buf    times 16 db 0

view_msg_usage  db 'usage: view <url>', 10, 0
view_msg_nopage db 'view: out of memory (page pool)', 10, 0
view_msg_fail   db 'view: cannot open that URL', 10, 0
view_msg_hist   db 'view: no history', 10, 0
view_msg_prefix db 'http://', 0
view_msg_link   db 'link ', 0
view_msg_hint   db 'up/down scroll  Tab/left/right link  Enter open  1-9 link  u back  space PgUp/PgDn  r reload  q quit', 0

; ===========================================================================
;  view_buf_put:al=渲染器要输出的字符 -> 写进页面缓冲
;    (http_out_mode=1 时被 http_emit 调用,替代 term_putc)
; ===========================================================================
view_buf_put:
    pushad
    mov [view_buf_ch], al
    mov edi, [view_text_ptr]
    test edi, edi
    jz .done
    ; ---- 链接标记捕获:遇到 '[' 的那一瞬间就是标记起点 ----
    cmp dword [view_capture], 1
    jne .not_capture
    mov eax, [http_link_count]
    test eax, eax
    jz .not_capture
    dec eax
    cmp eax, HTTP_MAX_LINKS
    jae .not_capture
    mov ecx, [view_nlines]
    dec ecx
    mov [view_link_line + eax * 4], ecx
    mov ecx, [view_col]
    mov [view_link_col + eax * 4], ecx
    mov dword [view_capture], 2
.not_capture:
    mov al, [view_buf_ch]
    cmp al, 10
    je .newline
    cmp dword [view_col], 78
    jae .done
    mov ecx, [view_pos]
    cmp ecx, VIEW_TEXT_CAP - 1
    jae .done
    mov edi, [view_text_ptr]
    add edi, ecx
    mov [edi], al
    inc dword [view_pos]
    inc dword [view_col]
    jmp .done
.newline:
    mov ecx, [view_pos]
    cmp ecx, VIEW_TEXT_CAP - 1
    jae .done
    mov edi, [view_text_ptr]
    add edi, ecx
    mov byte [edi], 0
    inc dword [view_pos]
    mov dword [view_col], 0
    mov eax, [view_nlines]
    cmp eax, VIEW_MAX_LINES - 1
    jae .done
    mov edi, [view_line_ptr]
    mov edx, [view_pos]
    mov [edi + eax * 4], edx
    inc dword [view_nlines]
.done:
    popad
    ret

; ===========================================================================
;  view_reset:开始渲染一个新页面(清空缓冲状态、链接表)
; ===========================================================================
view_reset:
    pushad
    mov dword [view_pos], 0
    mov dword [view_col], 0
    mov dword [view_nlines], 1
    mov dword [view_capture], 0
    mov edi, [view_line_ptr]
    test edi, edi
    jz .done
    mov dword [edi], 0
    mov edi, view_link_line
    mov ecx, HTTP_MAX_LINKS * 2
    xor eax, eax
    rep stosd
.done:
    popad
    ret

; ===========================================================================
;  view_finish:渲染结束,最后一行补 NUL
; ===========================================================================
view_finish:
    pushad
    mov ecx, [view_pos]
    cmp ecx, VIEW_TEXT_CAP - 1
    jae .done
    mov edi, [view_text_ptr]
    add edi, ecx
    mov byte [edi], 0
    inc dword [view_pos]
.done:
    popad
    ret

; ===========================================================================
;  view_load:esi=URL -> 抓取并渲染到缓冲 -> eax=1/0
; ===========================================================================
view_load:
    pushad
    mov [view_load_url], esi
    mov dword [http_out_mode], 1
    call view_reset
    mov esi, [view_load_url]
    call http_set_url
    test eax, eax
    jz .fail
    mov dword [http_redirects], 0
    call http_visit
    call view_finish
    mov dword [http_out_mode], 0
    call view_cur_url_build
    mov eax, [http_link_count]
    mov [view_nlinks], eax
    mov dword [view_sel], 0
    mov dword [view_top], 0
    mov dword [view_load_ret], 1
    popad
    mov eax, 1
    ret
.fail:
    mov dword [http_out_mode], 0
    popad
    xor eax, eax
    ret

; ===========================================================================
;  view_cur_url_build:用 http_last_host/port/path 拼回当前页 URL
; ===========================================================================
view_cur_url_build:
    pushad
    mov edi, view_cur_url
    mov esi, view_msg_prefix
    call http_append
    mov esi, http_last_host
    call http_append
    movzx eax, word [http_last_port]
    cmp eax, 80
    je .noport
    mov al, ':'
    stosb
    movzx eax, word [http_last_port]
    call view_append_dec
.noport:
    mov esi, http_last_path
    call http_append
    mov byte [edi], 0
    popad
    ret

; ===========================================================================
;  小工具:十进制数字/字符串追加到 edi / 清屏与定位
; ===========================================================================
view_append_dec:                        ; eax=数值, edi=目标 -> edi 前移
    push ebx
    push ecx
    push edx
    push esi
    mov ebx, 10
    xor ecx, ecx
.dig:
    xor edx, edx
    div ebx
    push edx
    inc ecx
    test eax, eax
    jnz .dig
.out:
    pop eax
    add al, '0'
    stosb
    dec ecx
    jnz .out
    pop esi
    pop edx
    pop ecx
    pop ebx
    ret

view_append_str:                        ; esi=源, edi=目标 -> edi 前移
.p:
    lodsb
    test al, al
    jz .d
    stosb
    jmp .p
.d:
    ret

; ===========================================================================
;  view_sel_visible:把选中链接所在行滚进可视区
; ===========================================================================
view_sel_visible:
    pushad
    mov eax, [view_sel]
    cmp eax, [view_nlinks]
    jae .done
    mov edi, view_link_line
    mov ecx, [edi + eax * 4]            ; 链接行
    mov edx, [view_top]
    cmp ecx, edx
    jae .check_bottom
    mov [view_top], ecx
    jmp .done
.check_bottom:
    mov eax, [view_rows]
    sub eax, 2
    add eax, edx                        ; top + 内容行数
    cmp ecx, eax
    jb .done
    mov eax, ecx
    mov ecx, [view_rows]
    sub ecx, 2
    sub eax, ecx
    inc eax
    mov [view_top], eax
.done:
    popad
    ret

; ===========================================================================
;  view_clamp_top:把 view_top 夹到 [0, max_top]
; ===========================================================================
view_clamp_top:
    push eax
    push ecx
    mov eax, [view_nlines]
    mov ecx, [view_rows]
    sub ecx, 2
    sub eax, ecx
    jns .ok
    xor eax, eax
.ok:
    cmp [view_top], eax
    jbe .done
    mov [view_top], eax
.done:
    pop ecx
    pop eax
    ret

; ===========================================================================
;  view_build_marker:eax=链接号(1 起) -> view_dec_buf 里 "[n]"
; ===========================================================================
view_build_marker:
    pushad
    mov edi, view_dec_buf
    mov byte [edi], '['
    inc edi
    cmp eax, 10
    jb .single
    xor edx, edx
    mov ecx, 10
    div ecx                             ; eax=十位, edx=个位
    add al, '0'
    stosb
    mov al, dl
    add al, '0'
    stosb
    jmp .close
.single:
    add al, '0'
    stosb
.close:
    mov byte [edi], ']'
    inc edi
    mov byte [edi], 0
    popad
    ret

; ===========================================================================
;  view_print_scratch:ecx=最多打印几个字节(超出截断) -> 打印 view_scratch
; ===========================================================================
view_print_scratch:
    pushad
    mov [view_vps_max], ecx
    mov esi, view_scratch
    xor eax, eax
.scan:
    cmp eax, [view_vps_max]
    jae .trim
    cmp byte [esi + eax], 0
    je .trim
    inc eax
    jmp .scan
.trim:
    mov [view_vps_len], eax
    mov edx, esi
    add edx, eax
    mov al, [edx]
    mov [view_vps_tail], al
    mov byte [edx], 0
    mov esi, view_scratch
    call term_print
    mov edx, view_scratch
    add edx, [view_vps_len]
    mov al, [view_vps_tail]
    mov [edx], al
    popad
    ret

; ===========================================================================
;  view_draw_status:倒数第二行状态栏(位置/链接/URL)
; ===========================================================================
view_draw_status:
    pushad
    mov edi, view_scratch
    mov byte [edi], '['
    inc edi
    mov eax, [view_top]
    inc eax
    call view_append_dec
    mov al, '/'
    stosb
    mov eax, [view_nlines]
    call view_append_dec
    mov al, ']'
    stosb
    mov al, ' '
    stosb
    cmp dword [view_nlinks], 0
    je .url
    mov esi, view_msg_link
    call view_append_str
    mov eax, [view_sel]
    inc eax
    call view_append_dec
    mov al, '/'
    stosb
    mov eax, [view_nlinks]
    call view_append_dec
    mov al, ' '
    stosb
.url:
    mov esi, view_cur_url
    call view_append_str
    mov byte [edi], 0
    mov eax, [view_rows]
    sub eax, 2
    xor ebx, ebx
    call tty_set_rowcol
    call tty_erase_line
    mov al, COL_HEADER
    call term_set_color
    mov ecx, [view_cols]
    sub ecx, 2
    call view_print_scratch
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ===========================================================================
;  view_draw_hint:最后一行按键提示
; ===========================================================================
view_draw_hint:
    pushad
    mov eax, [view_rows]
    dec eax
    xor ebx, ebx
    call tty_set_rowcol
    call tty_erase_line
    mov al, COL_OK
    call term_set_color
    mov esi, view_msg_hint
    xor eax, eax
.len:
    cmp byte [esi + eax], 0
    je .out
    inc eax
    jmp .len
.out:
    mov edi, view_scratch
    mov ecx, eax
    inc ecx
    mov esi, view_msg_hint
.cp:
    lodsb
    test al, al
    jz .cpd
    stosb
    dec ecx
    jnz .cp
.cpd:
    mov byte [edi], 0
    mov ecx, [view_cols]
    sub ecx, 2
    call view_print_scratch
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ===========================================================================
;  view_draw:整屏刷新(内容 + 选中链接高亮 + 状态 + 提示)
; ===========================================================================
view_draw:
    pushad
    call term_clear
    mov al, COL_NORMAL
    call term_set_color
    xor ebp, ebp                        ; 内容行(0 起)
.cloop:
    mov eax, [view_rows]
    sub eax, 2
    cmp ebp, eax
    jae .hl
    mov eax, [view_top]
    add eax, ebp
    cmp eax, [view_nlines]
    jae .next
    mov edi, [view_line_ptr]
    mov ecx, [edi + eax * 4]
    mov esi, [view_text_ptr]
    add esi, ecx
    mov eax, ebp
    xor ebx, ebx
    call tty_set_rowcol
    call term_print
.next:
    inc ebp
    jmp .cloop
.hl:
    ; ---- 选中链接高亮(反显重印 "[n]")----
    mov eax, [view_sel]
    cmp eax, [view_nlinks]
    jae .status
    mov edi, view_link_line
    mov ecx, [edi + eax * 4]            ; 链接行
    mov edx, [view_top]
    cmp ecx, edx
    jb .status
    mov ebx, [view_rows]
    sub ebx, 2
    add ebx, edx
    cmp ecx, ebx
    jae .status
    sub ecx, edx                        ; 屏幕行
    mov [view_hl_row], ecx
    mov ebx, [view_link_col + eax * 4]
    mov [view_hl_col], ebx
    inc eax
    call view_build_marker
    mov eax, [view_hl_row]
    mov ebx, [view_hl_col]
    call tty_set_rowcol
    mov al, 0x0E                        ; 亮黄:VBE 下 0x70 会被当成普通灰,反白不可见
    call term_set_color
    mov esi, view_dec_buf
    call term_print
    mov al, COL_NORMAL
    call term_set_color
.status:
    call view_draw_status
    call view_draw_hint
    popad
    ret

; ===========================================================================
;  view_hist_push:把当前 URL 压进返回历史(最多 4 个)
; ===========================================================================
view_hist_push:
    pushad
    mov eax, [view_hist_depth]
    cmp eax, 4
    jae .full
    shl eax, 8
    mov edi, view_hist_tab
    add edi, eax
    mov esi, view_cur_url
    call http_append
    mov byte [edi], 0
    inc dword [view_hist_depth]
.full:
    popad
    ret

; ===========================================================================
;  view_hist_pop:弹出历史 -> eax=URL 指针(0=空)
; ===========================================================================
view_hist_pop:
    pushad
    mov eax, [view_hist_depth]
    test eax, eax
    jz .empty
    dec eax
    mov [view_hist_depth], eax
    shl eax, 8
    mov edx, view_hist_tab
    add edx, eax
    mov [view_pop_ret], edx
    popad
    mov eax, [view_pop_ret]
    ret
.empty:
    popad
    xor eax, eax
    ret

; ===========================================================================
;  view_open_sel:打开当前选中的链接
; ===========================================================================
view_open_sel:
    pushad
    mov eax, [view_sel]
    cmp eax, [view_nlinks]
    jae .done
    imul eax, HTTP_LINK_SIZE
    mov esi, http_link_tab
    add esi, eax
    mov edi, http_resolved
    call http_resolve
    test eax, eax
    jz .done
    call view_hist_push
    mov esi, http_resolved
    call view_load
    call view_draw
.done:
    popad
    ret

; ===========================================================================
;  view_run:按键循环(直到 q/ESC)
; ===========================================================================
view_run:
    pushad
.keywait:
    call kbd_getkey
    cmp eax, 0x101                      ; 上
    je .up
    cmp eax, 0x102                      ; 下
    je .down
    cmp eax, 0x103                      ; 左
    je .prev_link
    cmp eax, 0x104                      ; 右
    je .next_link
    cmp eax, 0x105                      ; Home
    je .home
    cmp eax, 0x106                      ; End
    je .end
    cmp eax, 0x108                      ; PgUp
    je .pgup
    cmp eax, 0x109                      ; PgDn
    je .pgdn
    cmp eax, 9                          ; Tab
    je .next_link
    cmp eax, 13                         ; Enter
    je .enter
    cmp eax, 8                          ; Backspace
    je .back
    cmp eax, 27                         ; ESC
    je .quit
    cmp eax, 'q'
    je .quit
    cmp eax, 'u'
    je .back
    cmp eax, ' '
    je .pgdn
    cmp eax, 'b'
    je .pgup
    cmp eax, 'j'
    je .down
    cmp eax, 'k'
    je .up
    cmp eax, 'n'
    je .next_link
    cmp eax, 'p'
    je .prev_link
    cmp eax, 'r'
    je .reload
    cmp eax, 'g'
    je .home
    cmp eax, 'G'
    je .end
    cmp eax, '1'
    jb .keywait
    cmp eax, '9'
    ja .keywait
    ; ---- 数字:选第 n 个链接 ----
    sub eax, '1'
    cmp eax, [view_nlinks]
    jae .keywait
    mov [view_sel], eax
    call view_sel_visible
    call view_draw
    jmp .keywait
.up:
    cmp dword [view_top], 0
    je .keywait
    dec dword [view_top]
    call view_draw
    jmp .keywait
.down:
    call view_clamp_top
    mov eax, [view_nlines]
    mov ecx, [view_rows]
    sub ecx, 2
    sub eax, ecx
    jns .down_ok
    xor eax, eax
.down_ok:
    cmp [view_top], eax
    jae .keywait
    inc dword [view_top]
    call view_draw
    jmp .keywait
.pgdn:
    call view_clamp_top
    mov eax, [view_rows]
    sub eax, 2
    add [view_top], eax
    call view_clamp_top
    call view_draw
    jmp .keywait
.pgup:
    mov eax, [view_rows]
    sub eax, 2
    cmp [view_top], eax
    jb .pgup_zero
    sub [view_top], eax
    jmp .pgup_draw
.pgup_zero:
    mov dword [view_top], 0
.pgup_draw:
    call view_draw
    jmp .keywait
.home:
    mov dword [view_top], 0
    call view_draw
    jmp .keywait
.end:
    call view_clamp_top
    call view_draw
    jmp .keywait
.prev_link:
    cmp dword [view_nlinks], 0
    je .keywait
    cmp dword [view_sel], 0
    je .keywait
    dec dword [view_sel]
    call view_sel_visible
    call view_draw
    jmp .keywait
.next_link:
    cmp dword [view_nlinks], 0
    je .keywait
    mov eax, [view_sel]
    inc eax
    cmp eax, [view_nlinks]
    jb .next_ok
    xor eax, eax
.next_ok:
    mov [view_sel], eax
    call view_sel_visible
    call view_draw
    jmp .keywait
.enter:
    call view_open_sel
    jmp .keywait
.back:
    call view_hist_pop
    test eax, eax
    jz .no_hist
    mov esi, eax
    call view_load
    call view_draw
    jmp .keywait
.no_hist:
    mov esi, view_msg_hist
    call term_print
    jmp .keywait
.reload:
    mov esi, view_cur_url
    call view_load
    call view_draw
    jmp .keywait
.quit:
    mov dword [view_key], 1
    popad
    ret

; ===========================================================================
;  cmd_view:view <url>  交互式浏览
; ===========================================================================
cmd_view:
    pushad
    ; ---- 页面缓冲(只分配一次,长期复用)----
    cmp dword [view_text_ptr], 0
    jne .have_buf
    mov ecx, VIEW_TEXT_PAGES + 1
    call pmem_alloc_pages
    test eax, eax
    jz .nopage
    mov [view_text_ptr], eax
    mov edx, eax
    add edx, VIEW_TEXT_CAP
    mov [view_line_ptr], edx
.have_buf:
    ; ---- 终端尺寸 ----
    call term_size
    mov [view_cols], eax
    mov [view_rows], ebx
    ; ---- ANSI 解释必须打开(保存旧值)----
    mov eax, [tty_ctrl_on]
    mov [view_old_ctrl], eax
    mov dword [tty_ctrl_on], 1
    ; ---- URL ----
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .usage
    mov dword [view_hist_depth], 0
    call view_load
    test eax, eax
    jz .fail
    call view_draw
    call view_run
    ; ---- 退出:清屏、恢复颜色和 ANSI 开关 ----
    call term_clear
    mov al, COL_NORMAL
    call term_set_color
    mov eax, [view_old_ctrl]
    mov [tty_ctrl_on], eax
    popad
    ret
.usage:
    mov esi, view_msg_usage
    call term_print
    mov eax, [view_old_ctrl]
    mov [tty_ctrl_on], eax
    popad
    ret
.fail:
    mov esi, view_msg_fail
    call term_print
    mov eax, [view_old_ctrl]
    mov [tty_ctrl_on], eax
    popad
    ret
.nopage:
    mov esi, view_msg_nopage
    call term_print
    popad
    ret
