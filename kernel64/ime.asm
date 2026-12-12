; ============================================================================
;  KKernel x86-64 — 简易拼音输入法(单字)
;
;  数据:SYS/PINYIN.BIN(和 32 位 kernel/ime.asm 同一个格式)
;    0     "PIME"
;    4     u32 音节个数
;    8     u32 字条目个数
;    12    音节表:每项 8 字节 ASCII(补 0)
;    ...   字条目:每项 5 字节 = u16 音节号 + 3 字节 UTF-8 汉字
;  字条目顺序 = 常用度降序,所以第一个候选就是最常用的字。
;
;  用法(编辑器/行编辑器):
;    Shift(单独按放)=切中英;中文状态敲拼音 → 空格=选第一个、
;    1-9=选第几个、','/'.'=上一页/下一页、Esc=取消、Backspace=退一个字母。
;
;  API:
;    ime_init                    开机调一次(读表)
;    ime_available               → eax = 1/0
;    ime_toggle                  → eax = 新状态(0/1)
;    ime_is_on                   → eax
;    ime_reset                   清拼写状态
;    ime_feed(al=字母)           → eax = 候选数
;    ime_backspace               → eax = 候选数
;    ime_page(eax=±1)            → eax = 候选数
;    ime_cand_count              → eax
;    ime_pick_digit(al='1'..'9') → eax = 码位(0=没有);选完自动清状态
;    ime_render(eax=行号)        画候选行(先清整行)
;    ime_clear_row(eax=行号)     清候选行
; ============================================================================

IME_DICT_ADDR  equ 0x03400000        ; 避开字库区(kernel64/font.asm FONT_MEM=0x03200000,上限 2 MiB),否则覆盖字形→中文全 '?'
IME_DICT_MAX   equ 61440
IME_CAND_PAGE  equ 9
IME_MAX_MATCH  equ 128

; ---- 数据 ----
ime_ready      db 0
ime_on         db 0
align 4
ime_nsyll      dd 0
ime_nchar      dd 0
ime_pylen      dd 0
ime_py         times 16 db 0
ime_nmatch     dd 0
ime_page_no    dd 0
ime_matches    times IME_MAX_MATCH * 4 db 0
ime_cand_buf   times 4 db 0

msg_ime_path   db 'SYS/PINYIN.BIN', 0
msg_ime_ok     db 'IME: PINYIN.BIN loaded, syllables=', 0
msg_ime_syl    db ', chars=', 0
msg_ime_fail   db 'IME: PINYIN.BIN not found (pinyin disabled)', 10, 0
msg_ime_py     db 'pinyin: ', 0
msg_ime_on     db 'IME: ON (Shift toggles)', 10, 0
msg_ime_off    db 'IME: OFF (Shift toggles)', 10, 0
msg_ime_page   db '  <,/. page ', 0
msg_ime_slash  db '/', 0
msg_ime_str    db 'IME: no PINYIN.BIN', 0

; ---------------------------------------------------------------------------
;  ime_init:读 SYS/PINYIN.BIN 到固定内存
; ---------------------------------------------------------------------------
ime_init:
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    mov byte [ime_ready], 0
    cmp byte [fat_ok], 0
    je .fail
    lea rsi, [msg_ime_path]
    mov edi, IME_DICT_ADDR
    mov ecx, IME_DICT_MAX
    call fat_read_file
    jc .fail
    cmp eax, 16
    jle .fail
    cmp eax, IME_DICT_MAX
    ja .fail
    mov esi, IME_DICT_ADDR
    cmp dword [esi], 0x454D4950
    jne .fail
    mov eax, [esi + 4]
    mov [ime_nsyll], eax
    mov eax, [esi + 8]
    mov [ime_nchar], eax
    mov byte [ime_ready], 1
    lea rsi, [msg_ime_ok]
    call con_print
    mov eax, [ime_nsyll]
    call con_print_dec32
    lea rsi, [msg_ime_syl]
    call con_print
    mov eax, [ime_nchar]
    call con_print_dec32
    call con_newline
    jmp .out
.fail:
    lea rsi, [msg_ime_fail]
    call con_print
.out:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  ime_available → eax
; ---------------------------------------------------------------------------
ime_available:
    movzx eax, byte [ime_ready]
    ret

; ---------------------------------------------------------------------------
;  ime_is_on → eax
; ---------------------------------------------------------------------------
ime_is_on:
    movzx eax, byte [ime_on]
    ret

; ---------------------------------------------------------------------------
;  ime_reset:清拼写/候选状态
; ---------------------------------------------------------------------------
ime_reset:
    mov dword [ime_pylen], 0
    mov dword [ime_nmatch], 0
    mov dword [ime_page_no], 0
    mov byte [ime_py], 0
    ret

; ---------------------------------------------------------------------------
;  ime_toggle:切中英 → eax = 新状态
; ---------------------------------------------------------------------------
ime_toggle:
    cmp byte [ime_ready], 0
    je .no
    xor byte [ime_on], 1
    call ime_reset
    movzx eax, byte [ime_on]
    ret
.no:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  ime_feed:al = 小写字母 → 追加拼音并重算 → eax = 候选数
; ---------------------------------------------------------------------------
ime_feed:
    cmp byte [ime_ready], 0
    je .zero
    mov ecx, [ime_pylen]
    cmp ecx, 15
    jae .lookup_only
    mov [ime_py + rcx], al
    inc ecx
    mov [ime_pylen], ecx
    mov byte [ime_py + rcx], 0
.lookup_only:
    call ime_lookup_all
    mov eax, [ime_nmatch]
    ret
.zero:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  ime_backspace:退一个字母 → eax = 候选数
; ---------------------------------------------------------------------------
ime_backspace:
    mov ecx, [ime_pylen]
    test ecx, ecx
    jz .zero
    dec ecx
    mov [ime_pylen], ecx
    mov byte [ime_py + rcx], 0
    call ime_lookup_all
    mov eax, [ime_nmatch]
    ret
.zero:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  ime_page:eax = ±1 → eax = 候选数
; ---------------------------------------------------------------------------
ime_page:
    push rbx
    push rdx
    mov ebx, eax
    mov eax, [ime_nmatch]
    test eax, eax
    jz .done
    ; pages = (nmatch + 8) / 9
    add eax, IME_CAND_PAGE - 1
    xor edx, edx
    mov ecx, IME_CAND_PAGE
    div ecx
    mov ecx, eax                 ; pages
    mov eax, [ime_page_no]
    add eax, ebx
    test eax, eax
    jns .no_under
    xor eax, eax
.no_under:
    cmp eax, ecx
    jl .store
    mov eax, ecx
    dec eax
.store:
    mov [ime_page_no], eax
.done:
    mov eax, [ime_nmatch]
    pop rdx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  ime_cand_count → eax
; ---------------------------------------------------------------------------
ime_cand_count:
    mov eax, [ime_nmatch]
    ret

; ---------------------------------------------------------------------------
;  ime_lookup_all:按 ime_py 重算候选表
; ---------------------------------------------------------------------------
ime_lookup_all:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    mov dword [ime_nmatch], 0
    mov dword [ime_page_no], 0
    cmp byte [ime_ready], 0
    je .out
    mov ecx, [ime_pylen]
    test ecx, ecx
    jz .out
    ; ---- 找音节号(edx) ----
    xor edx, edx
    lea rbx, [IME_DICT_ADDR + 12]
.syl_loop:
    cmp edx, [ime_nsyll]
    jae .out
    ; 比较 rbx 的 8 字节音节 与 ime_py
    xor ecx, ecx
.cmp_loop:
    mov al, [rbx + rcx]
    cmp al, [ime_py + rcx]
    jne .next_syl
    test al, al
    jz .syl_hit
    inc ecx
    cmp ecx, 8
    jb .cmp_loop
    jmp .next_syl
.next_syl:
    add rbx, 8
    inc edx
    jmp .syl_loop
.syl_hit:
    ; ---- 遍历字条目:条目基址 = dict+12+nsyll*8 ----
    mov eax, [ime_nsyll]
    shl eax, 3
    lea rdi, [IME_DICT_ADDR + 12]
    add rdi, rax
    xor ecx, ecx                 ; 条目下标
    xor r8d, r8d                 ; 命中个数
.ent_loop:
    cmp ecx, [ime_nchar]
    jae .done
    cmp r8d, IME_MAX_MATCH
    jae .done
    imul rax, rcx, 5
    movzx eax, word [rdi + rax]  ; 该条目的音节号
    cmp eax, edx
    jne .ent_next
    mov [ime_matches + r8 * 4], ecx
    inc r8d
.ent_next:
    inc ecx
    jmp .ent_loop
.done:
    mov [ime_nmatch], r8d
.out:
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  ime_pick_digit:
ime_pick_digit:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    cmp byte [ime_ready], 0
    je .no
    movzx eax, al
    sub eax, '1'
    js .no
    cmp eax, 9
    jae .no
    mov ecx, [ime_page_no]
    imul ecx, IME_CAND_PAGE
    add ecx, eax
    cmp ecx, [ime_nmatch]
    jae .no
    ; 表内条目号 = matches[idx]
    mov eax, [ime_matches + rcx * 4]
    imul rax, rax, 5
    ; 条目基址 = dict + 12 + nsyll*8 + entry*5
    mov edx, [ime_nsyll]
    shl edx, 3
    lea rdi, [IME_DICT_ADDR + 12]
    add rdi, rdx
    add rdi, rax
    add rdi, 2                   ; UTF-8 汉字字节
    movzx eax, byte [rdi]
    and eax, 0x0F
    shl eax, 12
    movzx ebx, byte [rdi + 1]
    and ebx, 0x3F
    shl ebx, 6
    or eax, ebx
    movzx ebx, byte [rdi + 2]
    and ebx, 0x3F
    or eax, ebx
    mov [ime_pick_cp], eax
    call ime_reset
    mov eax, [ime_pick_cp]
    jmp .out
.no:
    xor eax, eax
.out:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret
ime_pick_cp dd 0

; ---------------------------------------------------------------------------
;  ime_char_ptr:eax = 候选序号(0 起) → rax = 表内 UTF-8 指针(3 字节)
; ---------------------------------------------------------------------------
ime_char_ptr:
    push rcx
    push rdx
    mov ecx, eax
    cmp ecx, [ime_nmatch]
    jae .no
    mov eax, [ime_matches + rcx * 4]
    imul rax, rax, 5
    mov edx, [ime_nsyll]
    shl edx, 3
    lea rdi, [IME_DICT_ADDR + 12]
    add rdi, rdx
    add rdi, rax
    add rdi, 2
    mov rax, rdi
    pop rdx
    pop rcx
    ret
.no:
    xor eax, eax
    pop rdx
    pop rcx
    ret

; ---------------------------------------------------------------------------
;  ime_clear_row:eax = 行号 → 清整行
; ---------------------------------------------------------------------------
ime_clear_row:
    push rbx
    push rax
    mov ebx, 0
    call con_gotoxy
    call con_clear_line
    pop rax
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  ime_render:eax = 行号 → 画候选行
;    结构: "pinyin: ni  1.你 2.泥 3.尼 ...  ,/. page 1/11"
; ---------------------------------------------------------------------------
ime_render:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    cmp byte [ime_ready], 0
    je .clear
    cmp byte [ime_on], 0
    je .clear
    cmp dword [ime_pylen], 0
    je .clear
    ; ---- 清行 + 定位 ----
    push rax
    mov ebx, 0
    call con_gotoxy
    call con_clear_line
    pop rax
    ; ---- 拼音前缀 ----
    mov dword [con_fg], 0x00FFCC00
    lea rsi, [msg_ime_py]
    call con_print
    mov ecx, [ime_pylen]
    lea rsi, [ime_py]
.print_py:
    test ecx, ecx
    jz .cands
    mov al, [rsi]
    call con_putc
    inc rsi
    dec ecx
    jmp .print_py
.cands:
    ; ---- 候选:page*9 起,最多 9 个 ----
    mov r8d, [ime_page_no]
    imul r8d, IME_CAND_PAGE
    xor ebx, ebx                 ; 本页第几个
.cand_loop:
    cmp ebx, IME_CAND_PAGE
    jae .page_info
    mov eax, r8d
    add eax, ebx
    cmp eax, [ime_nmatch]
    jae .page_info
    ; 数字
    mov al, '1'
    add al, bl
    call con_putc
    mov al, '.'
    call con_putc
    ; 字
    mov eax, r8d
    add eax, ebx
    call ime_char_ptr
    test rax, rax
    jz .cand_sp
    mov r9, rax
    mov al, [r9]
    mov [ime_cand_buf], al
    mov al, [r9 + 1]
    mov [ime_cand_buf + 1], al
    mov al, [r9 + 2]
    mov [ime_cand_buf + 2], al
    mov al, [ime_cand_buf]
    call con_putc
    mov al, [ime_cand_buf + 1]
    call con_putc
    mov al, [ime_cand_buf + 2]
    call con_putc
.cand_sp:
    mov al, ' '
    call con_putc
    inc ebx
    jmp .cand_loop
.page_info:
    ; 页码(只有多页时显示)
    mov eax, [ime_nmatch]
    add eax, IME_CAND_PAGE - 1
    xor edx, edx
    mov ecx, IME_CAND_PAGE
    div ecx
    cmp eax, 1
    jbe .done
    lea rsi, [msg_ime_page]
    call con_print
    mov eax, [ime_page_no]
    inc eax
    call con_print_dec32
    lea rsi, [msg_ime_slash]
    call con_print
    mov eax, [ime_nmatch]
    add eax, IME_CAND_PAGE - 1
    xor edx, edx
    mov ecx, IME_CAND_PAGE
    div ecx
    call con_print_dec32
.done:
    mov dword [con_fg], 0x00FFFFFF
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret
.clear:
    call ime_clear_row
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret


