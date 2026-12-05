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

VIEW_TEXT_PAGES equ 32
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
view_url_home db 'about:home', 0
view_msg_prefix db 'http://', 0
view_msg_prefix_https db 'https://', 0
view_msg_link   db 'link ', 0
view_msg_hint   db 'up/down scroll  Tab/left/right link  Enter open  1-9 link  u back  space PgUp/PgDn  r reload  q quit', 0

; ---- M9/M10:输入框编辑(光标 + 输入法)用到的数据 ----
view_edit_buf    times 64 db 0
view_edit_len    dd 0
view_edit_pos    dd 0
view_edit_idx    dd 0
view_ime_on      dd 0
view_ime_state   dd 0
view_ime_ch      times 4 db 0
view_msg_edit    db 'input> ', 0
view_msg_pinyin  db '  拼音: ', 0
view_msg_kind_input  db 'input ', 0
view_msg_kind_submit db 'submit ', 0
ves_src          dd 0
ves_len          dd 0
ves_ch           dd 0
ves_chbuf        times 2 db 0
view_edit_hit    dd 0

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
;  view_load_home: 打开内置默认主页(不联网,直接渲染 mainpage.html)
;  返回 eax=1 成功
; ===========================================================================
view_load_home:
    pushad
    mov dword [http_out_mode], 1
    call view_reset
    mov dword [http_home_mode], 1
    call home_render
    call view_finish
    mov dword [http_out_mode], 0
    call view_cur_url_build
    mov eax, [http_link_count]
    mov [view_nlinks], eax
    mov dword [view_sel], 0
    mov dword [view_top], 0
    popad
    mov eax, 1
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
    cmp dword [http_home_mode], 0
    je .real_url
    mov edi, view_cur_url
    mov esi, view_url_home
    call http_append
    mov byte [edi], 0
    popad
    ret
.real_url:
    mov edi, view_cur_url
    cmp dword [http_is_https], 0
    jne .use_https
    mov esi, view_msg_prefix
    call http_append
    jmp .after_prefix
.use_https:
    mov esi, view_msg_prefix_https
    call http_append
.after_prefix:
    mov esi, http_last_host
    call http_append
    movzx eax, word [http_last_port]
    cmp dword [http_is_https], 0
    je .cmp_http
    cmp eax, 443
    je .noport
    jmp .append_port
.cmp_http:
    cmp eax, 80
    je .noport
.append_port:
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
    ; 选中标记的种类(链接不显示)
    mov eax, [view_sel]
    cmp eax, [view_nlinks]
    jae .url
    movzx eax, byte [http_link_kind + eax]
    cmp eax, HTTP_MARKER_INPUT
    je .st_input
    cmp eax, HTTP_MARKER_SUBMIT
    je .st_submit
    jmp .url
.st_input:
    mov esi, view_msg_kind_input
    call view_append_str
    mov eax, [view_sel]
    imul eax, HTTP_INPUT_NAME_MAX
    mov esi, http_input_name
    add esi, eax
    call view_append_str
    mov al, ' '
    stosb
    jmp .url
.st_submit:
    mov esi, view_msg_kind_submit
    call view_append_str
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
    call view_activate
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
;  M9/M10:输入框编辑 + 输入法(拼音)
; ===========================================================================

; ---------------------------------------------------------------------------
;  view_activate:Enter —— 按选中标记种类分派
; ---------------------------------------------------------------------------
view_activate:
    pushad
    mov eax, [view_sel]
    cmp eax, [view_nlinks]
    jae .done
    movzx eax, byte [http_link_kind + eax]
    cmp eax, HTTP_MARKER_INPUT
    je .edit
    cmp eax, HTTP_MARKER_SUBMIT
    je .submit
    call view_open_sel
    jmp .done
.edit:
    call view_edit_input
    call view_draw
    jmp .done
.submit:
    call view_submit_form
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  view_edit_insert_str:esi=源,ecx=长度 → 插入到编辑缓冲光标处,光标后移
; ---------------------------------------------------------------------------
view_edit_insert_str:
    pushad
    mov [ves_src], esi
    mov [ves_len], ecx
    ; 尾部(含 0)右移 ecx
    mov eax, [view_edit_len]
    mov ecx, eax
    sub ecx, [view_edit_pos]           ; 光标后字节数
    mov edx, ecx
    add edx, [view_edit_pos]           ; = len
    ; 从后往前拷:esi = buf+len, edi = buf+len+veclen
    mov edi, view_edit_buf
    add edi, [view_edit_len]
    add edi, [ves_len]
    mov esi, view_edit_buf
    add esi, [view_edit_len]
    inc ecx                            ; 含结尾 0
    cld
    std                                ; 从尾往前
    rep movsb
    cld
    ; 拷新字节
    mov esi, [ves_src]
    mov edi, view_edit_buf
    add edi, [view_edit_pos]
    mov ecx, [ves_len]
    rep movsb
    ; 长度和光标
    mov eax, [ves_len]
    add [view_edit_len], eax
    add [view_edit_pos], eax
    mov eax, [view_edit_len]
    mov byte [view_edit_buf + eax], 0
    popad
    ret

; ---------------------------------------------------------------------------
;  view_edit_insert_al:插入 ASCII 字符(调用通用插入)
; ---------------------------------------------------------------------------
view_edit_insert_al:
    pushad
    mov [ves_ch], al
    mov esi, ves_chbuf
    mov al, [ves_ch]
    mov [ves_chbuf], al
    mov byte [ves_chbuf + 1], 0
    mov ecx, 1
    call view_edit_insert_str
    popad
    ret

; ---------------------------------------------------------------------------
;  view_edit_del:删光标处的一个字符(UTF-8 整字符)
; ---------------------------------------------------------------------------
view_edit_del:
    pushad
    mov eax, [view_edit_pos]
    cmp eax, [view_edit_len]
    jae .done
    ; 字符起点 pos,找下一个字符起点
    mov ebx, eax
    inc ebx
.scan:
    cmp ebx, [view_edit_len]
    jae .len_ok
    mov al, [view_edit_buf + ebx]
    and al, 0xC0
    cmp al, 0x80
    jne .len_ok
    inc ebx
    jmp .scan
.len_ok:
    mov ecx, ebx
    sub ecx, [view_edit_pos]           ; 删几个字节
    ; 尾部左移
    mov esi, view_edit_buf
    add esi, ebx
    mov edi, view_edit_buf
    add edi, [view_edit_pos]
    mov eax, [view_edit_len]
    sub eax, ebx
    inc eax                            ; 含结尾 0
    cld
    rep movsb
    mov eax, ebx
    sub eax, [view_edit_pos]
    sub [view_edit_len], eax
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  view_edit_back:退格删前一个字符
; ---------------------------------------------------------------------------
view_edit_back:
    pushad
    mov eax, [view_edit_pos]
    test eax, eax
    jz .done
    ; 找前一个字符起点
    dec eax
.scan:
    test eax, eax
    jz .start_ok
    mov bl, [view_edit_buf + eax]
    and bl, 0xC0
    cmp bl, 0x80
    jne .start_ok
    dec eax
    jmp .scan
.start_ok:
    mov [view_edit_hit], eax
    ; 删 [hit, pos)
    mov esi, view_edit_buf
    add esi, [view_edit_pos]
    mov edi, view_edit_buf
    add edi, [view_edit_hit]
    mov ecx, [view_edit_len]
    sub ecx, [view_edit_pos]
    inc ecx
    cld
    rep movsb
    mov eax, [view_edit_pos]
    sub eax, [view_edit_hit]
    sub [view_edit_len], eax
    mov eax, [view_edit_hit]
    mov [view_edit_pos], eax
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  view_edit_save:把编辑缓冲写回当前输入框
; ---------------------------------------------------------------------------
view_edit_save:
    pushad
    mov eax, [view_edit_idx]
    imul eax, HTTP_INPUT_VAL_MAX
    mov edi, http_input_val
    add edi, eax
    mov esi, view_edit_buf
    mov ecx, HTTP_INPUT_VAL_MAX
    call http_copy_tok
    popad
    ret

; ---------------------------------------------------------------------------
;  view_ime_commit:把 view_ime_ch 里的 3 字节 UTF-8 插到光标处
; ---------------------------------------------------------------------------
view_ime_commit:
    pushad
    mov esi, view_ime_ch
    mov ecx, 3
    call view_edit_insert_str
    popad
    ret

; ---------------------------------------------------------------------------
;  view_edit_draw:重画编辑行(前缀 + 缓冲 + 光标下划线 + 拼音回显)
; ---------------------------------------------------------------------------
view_edit_draw:
    pushad
    mov eax, [view_rows]
    dec eax
    xor ebx, ebx
    call tty_set_rowcol
    call tty_erase_line
    mov al, COL_HEADER
    call term_set_color
    mov esi, view_msg_edit
    call term_print
    mov al, COL_OK
    call term_set_color
    mov esi, view_edit_buf
    call term_print
    ; 光标
    mov eax, [view_rows]
    dec eax
    mov ebx, [view_edit_pos]
    add ebx, 7
    call tty_set_rowcol
    mov al, '_'
    call term_putc
    ; 拼音回显
    cmp dword [ime_len], 0
    je .out
    mov al, COL_HEADER
    call term_set_color
    mov esi, view_msg_pinyin
    call term_print
    mov esi, ime_buf
    call term_print
.out:
    mov al, COL_NORMAL
    call term_set_color
    popad
    ret

; ---------------------------------------------------------------------------
;  view_submit_form:提交当前页表单(GET)→打开拼好的 URL
; ---------------------------------------------------------------------------
view_submit_form:
    pushad
    call http_form_submit
    test eax, eax
    jz .fail
    call view_hist_push
    mov esi, http_submit_url
    call view_load
    call view_draw
    jmp .done
.fail:
    mov eax, [view_rows]
    dec eax
    xor ebx, ebx
    call tty_set_rowcol
    call tty_erase_line
    mov al, COL_ERR
    call term_set_color
    mov esi, http_msg_form_none
    call term_print
    mov al, COL_NORMAL
    call term_set_color
    call view_draw
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  view_edit_input:编辑当前选中的输入框(支持光标移动 + 拼音输入法)
; ---------------------------------------------------------------------------
view_edit_input:
    pushad
    ; 初始缓冲 = 输入框当前值
    mov eax, [view_sel]
    mov [view_edit_idx], eax
    imul eax, HTTP_INPUT_VAL_MAX
    mov esi, http_input_val
    add esi, eax
    mov edi, view_edit_buf
    xor ecx, ecx
.cp:
    lodsb
    stosb
    test al, al
    jz .cpd
    inc ecx
    jmp .cp
.cpd:
    mov [view_edit_len], ecx
    mov [view_edit_pos], ecx
    mov dword [view_ime_state], 0
    call view_edit_draw
.kloop:
    call kbd_getkey
    cmp eax, KBD_IME_TOGGLE
    je .toggle
    cmp dword [view_ime_on], 0
    je .plain
    cmp dword [view_ime_state], 0
    jne .picking
    ; ---- 敲拼音 ----
    cmp eax, 'a'
    jb .ime_special
    cmp eax, 'z'
    ja .ime_special
    mov ebx, [ime_len]
    cmp ebx, IME_BUF_MAX - 1
    jae .kloop
    mov [ime_buf + ebx], al
    inc dword [ime_len]
    mov ebx, [ime_len]
    mov byte [ime_buf + ebx], 0
    call view_edit_draw
    jmp .kloop
.ime_special:
    cmp eax, 13
    jne .is_space
    cmp dword [ime_len], 0
    je .plain                          ; 没敲拼音时回车 = 提交表单
    jmp .ime_open
.is_space:
    cmp eax, 32
    je .ime_open
    cmp eax, 8
    je .ime_back
    cmp eax, 27
    je .ime_esc
    jmp .kloop
.ime_back:
    cmp dword [ime_len], 0
    je .plain
    dec dword [ime_len]
    mov ebx, [ime_len]
    mov byte [ime_buf + ebx], 0
    call view_edit_draw
    jmp .kloop
.ime_esc:
    call ime_abort
    call ime_reset
    call view_edit_draw
    jmp .kloop
.ime_open:
    mov esi, ime_buf
    call ime_begin
    test eax, eax
    jz .ime_none
    mov dword [view_ime_state], 1
    mov dword [ime_state], 1
    call ime_show
    call view_edit_draw
    jmp .kloop
.ime_none:
    call ime_abort
    call view_edit_draw
    jmp .kloop
.picking:
    cmp eax, '1'
    jb .pk_special
    cmp eax, '9'
    ja .pk_special
    sub eax, '1'
    add eax, [ime_win]
    cmp eax, [ime_count]
    jae .kloop
    call ime_char_ptr
    mov esi, eax
    mov edi, view_ime_ch
    mov ecx, 3
    cld
    rep movsb
    call view_ime_commit
    call ime_cancel
    call ime_reset
    mov dword [view_ime_state], 0
    mov dword [ime_state], 0
    call view_edit_draw
    jmp .kloop
.pk_special:
    cmp eax, 32
    je .pk_first
    cmp eax, 13
    je .pk_first
    cmp eax, ','
    je .pk_prev
    cmp eax, '.'
    je .pk_next
    cmp eax, 8
    je .pk_cancel
    cmp eax, 27
    je .pk_cancel
    jmp .kloop
.pk_first:
    mov eax, [ime_win]
    cmp eax, [ime_count]
    jae .kloop
    call ime_char_ptr
    mov esi, eax
    mov edi, view_ime_ch
    mov ecx, 3
    cld
    rep movsb
    call view_ime_commit
    call ime_cancel
    call ime_reset
    mov dword [view_ime_state], 0
    mov dword [ime_state], 0
    call view_edit_draw
    jmp .kloop
.pk_prev:
    call ime_page_prev
    call ime_show
    call view_edit_draw
    jmp .kloop
.pk_next:
    call ime_page_next
    call ime_show
    call view_edit_draw
    jmp .kloop
.pk_cancel:
    call ime_cancel
    call ime_reset
    mov dword [view_ime_state], 0
    mov dword [ime_state], 0
    call view_edit_draw
    jmp .kloop
.toggle:
    call ime_abort
    call ime_reset
    mov dword [view_ime_state], 0
    mov dword [ime_state], 0
    mov eax, [view_ime_on]
    xor eax, 1
    mov [view_ime_on], eax
    call view_edit_draw
    jmp .kloop
.plain:
    cmp eax, 0x103
    je .left
    cmp eax, 0x104
    je .right
    cmp eax, 0x105
    je .homek
    cmp eax, 0x106
    je .endk
    cmp eax, 0x107
    je .delk
    cmp eax, 8
    je .backk
    cmp eax, 13
    je .commit
    cmp eax, 27
    je .cancel
    cmp eax, 32
    jb .kloop
    cmp eax, 126
    ja .kloop
    call view_edit_insert_al
    call view_edit_draw
    jmp .kloop
.left:
    cmp dword [view_edit_pos], 0
    je .kloop
    dec dword [view_edit_pos]
    call view_edit_draw
    jmp .kloop
.right:
    mov eax, [view_edit_pos]
    cmp eax, [view_edit_len]
    jae .kloop
    inc dword [view_edit_pos]
    call view_edit_draw
    jmp .kloop
.homek:
    mov dword [view_edit_pos], 0
    call view_edit_draw
    jmp .kloop
.endk:
    mov eax, [view_edit_len]
    mov [view_edit_pos], eax
    call view_edit_draw
    jmp .kloop
.delk:
    call view_edit_del
    call view_edit_draw
    jmp .kloop
.backk:
    call view_edit_back
    call view_edit_draw
    jmp .kloop
.commit:
    call view_edit_save
    call view_submit_form
    jmp .out
.cancel:
    call ime_abort
    call ime_reset
.out:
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
    ; ---- URL(不带参数 = 内置默认主页)----
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    jne .have_url
    mov dword [view_hist_depth], 0
    call view_load_home
    test eax, eax
    jz .fail
    jmp .loaded
.have_url:
    mov dword [view_hist_depth], 0
    call view_load
    test eax, eax
    jz .fail
.loaded:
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
