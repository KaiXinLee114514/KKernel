; ============================================================================
;  KKernel x86-64 — 最小 shell
;
;  命令:help / info / echo <text> / clear / ticks / ls / cat <file> / reboot
;  输入靠 IRQ1 键盘中断把字符塞进环形缓冲,主循环 hlt 等键。
; ============================================================================

; ---------------------------------------------------------------------------
;  shell_main:提示符 → 读一行 → 执行
; ---------------------------------------------------------------------------
shell_main:
.loop:
    mov dword [con_fg], CON_COLOR_GREEN
    lea rsi, [msg_prompt]
    call con_print
    mov dword [con_fg], CON_COLOR_WHITE
    mov dword [sh_len], 0
.line:
    hlt
    call kbd_getc
    jc .line
    cmp eax, 0x100
    jae .line
    cmp al, 10
    je .enter
    cmp al, 8
    je .backspace
    cmp al, 32
    jb .line
    cmp al, 127
    jae .line
    mov ecx, [sh_len]
    cmp ecx, 250
    jae .line
    mov [sh_line + rcx], al
    inc dword [sh_len]
    call con_putc
    jmp .line
.backspace:
    mov ecx, [sh_len]
    test ecx, ecx
    jz .line
    dec ecx
    mov [sh_len], ecx
    mov al, 8
    call con_putc
    jmp .line
.enter:
    mov al, 10
    call con_putc
    mov ecx, [sh_len]
    mov byte [sh_line + rcx], 0
    call shell_execute
    jmp .loop

; ---------------------------------------------------------------------------
;  shell_execute:解析并执行 sh_line
; ---------------------------------------------------------------------------
shell_execute:
    push rbx
    push rsi
    push rdi
    lea rsi, [sh_line]
.skip_sp:
    cmp byte [rsi], ' '
    jne .have_cmd
    inc rsi
    jmp .skip_sp
.have_cmd:
    cmp byte [rsi], 0
    je .done
    mov rbx, rsi                    ; 命令词起点
.find_end:
    mov al, [rsi]
    test al, al
    jz .no_args
    cmp al, ' '
    je .end_word
    inc rsi
    jmp .find_end
.end_word:
    mov byte [rsi], 0               ; 截断命令词
    inc rsi
.skip_sp2:
    cmp byte [rsi], ' '
    jne .dispatch
    inc rsi
    jmp .skip_sp2
.no_args:
    xor esi, esi
.dispatch:
    lea rdi, [name_help]
    call str_eq64
    test eax, eax
    jnz .help
    lea rdi, [name_info]
    call str_eq64
    test eax, eax
    jnz .info
    lea rdi, [name_echo]
    call str_eq64
    test eax, eax
    jnz .echo
    lea rdi, [name_clear]
    call str_eq64
    test eax, eax
    jnz .clear
    lea rdi, [name_ticks]
    call str_eq64
    test eax, eax
    jnz .ticks
    lea rdi, [name_reboot]
    call str_eq64
    test eax, eax
    jnz .reboot
    lea rdi, [name_ls]
    call str_eq64
    test eax, eax
    jnz .ls
    lea rdi, [name_cat]
    call str_eq64
    test eax, eax
    jnz .cat
    lea rdi, [name_write]
    call str_eq64
    test eax, eax
    jnz .write
    lea rdi, [name_touch]
    call str_eq64
    test eax, eax
    jnz .touch
    lea rdi, [name_mkdir]
    call str_eq64
    test eax, eax
    jnz .mkdir
    lea rdi, [name_rm]
    call str_eq64
    test eax, eax
    jnz .rm
    lea rdi, [name_rmdir]
    call str_eq64
    test eax, eax
    jnz .rmdir
    lea rdi, [name_cp]
    call str_eq64
    test eax, eax
    jnz .cp
    lea rdi, [name_date]
    call str_eq64
    test eax, eax
    jnz .date
    lea rdi, [name_vi]
    call str_eq64
    test eax, eax
    jnz .vi
    lea rdi, [name_mt]
    call str_eq64
    test eax, eax
    jnz .mt
    lea rdi, [name_ring3]
    call str_eq64
    test eax, eax
    jnz .ring3
    lea rdi, [name_smpmt]
    call str_eq64
    test eax, eax
    jnz .smpmt
    lea rdi, [name_ring3mt]
    call str_eq64
    test eax, eax
    jnz .ring3mt
    lea rdi, [name_gui]
    call str_eq64
    test eax, eax
    jnz .gui
    lea rdi, [name_smp]
    call str_eq64
    test eax, eax
    jnz .smp
    lea rdi, [name_cpu]
    call str_eq64
    test eax, eax
    jnz .cpu
    ; ---- 未知命令 ----
    lea rsi, [msg_unknown]
    call con_print
    mov rsi, rbx
    call con_print
    call con_newline
    jmp .done

.help:
    lea rsi, [msg_help]
    call con_print
    jmp .done
.echo:
    test rsi, rsi
    jz .echo_nl
    mov rsi, rsi
    call con_print
.echo_nl:
    call con_newline
    jmp .done
.clear:
    call con_clear
    jmp .done
.ticks:
    lea rsi, [msg_ticks]
    call con_print
    mov rax, [ticks]
    call con_print_dec64
    call con_newline
    jmp .done
.reboot:
    lea rsi, [msg_reboot]
    call con_print
    mov dx, 0xCF9
    mov al, 0x06
    out dx, al
    mov al, 0x0E
    out dx, al
.halt:
    cli
    hlt
    jmp .halt

.ls:
    call fat_ls
    jmp .done
.cat:
    test rsi, rsi
    jz .cat_usage
    call fat_cat
    jmp .done
.cat_usage:
    lea rsi, [msg_cat_usage]
    call con_print
    jmp .done

.write:
    call cmd_write
    jmp .done
.touch:
    call cmd_touch
    jmp .done
.mkdir:
    call cmd_mkdir
    jmp .done
.rm:
    call cmd_rm
    jmp .done
.rmdir:
    call cmd_rmdir
    jmp .done
.cp:
    call cmd_cp
    jmp .done
.date:
    call cmd_date
    jmp .done

.vi:
    call cmd_vi
    jmp .done

.mt:
    call cmd_mt
    jmp .done

.smpmt:
    call cmd_smpmt
    jmp .done

.ring3:
    call cmd_ring3
    jmp .done

.ring3mt:
    call cmd_ring3mt
    jmp .done

.gui:
    call gui_run
    jmp .done
.smp:
    call cmd_smp
    jmp .done

.cpu:
    call cmd_cpu
    jmp .done
.info:
    lea rsi, [msg_info]
    call con_print
    ; CPU 厂商(CPUID leaf 0:EBX,EDX,ECX 拼 12 字节)
    lea rsi, [msg_bi_cpu]
    call con_print
    xor eax, eax
    cpuid
    mov [vendor_buf + 0], ebx
    mov [vendor_buf + 4], edx
    mov [vendor_buf + 8], ecx
    mov byte [vendor_buf + 12], 0
    lea rsi, [vendor_buf]
    call con_print
    call con_newline
    ; CR0 / CR4 / EFER
    lea rsi, [msg_bi_cr0]
    call con_print
    mov rax, cr0
    call con_print_hex32
    lea rsi, [msg_bi_cr4]
    call con_print
    mov rax, cr4
    call con_print_hex32
    lea rsi, [msg_bi_efer]
    call con_print
    mov ecx, 0xC0000080
    rdmsr
    call con_print_hex32
    call con_newline
    ; PAE / LME
    lea rsi, [msg_info_pae]
    call con_print
    mov rax, cr4
    shr eax, 5
    and eax, 1
    call con_print_dec32
    lea rsi, [msg_info_lme]
    call con_print
    mov ecx, 0xC0000080
    rdmsr
    shr eax, 8
    and eax, 1
    call con_print_dec32
    call con_newline
    ; 内存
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
    ; 显示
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
    ; 本镜像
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
    ; 时钟
    lea rsi, [msg_info_ticks]
    call con_print
    mov rax, [ticks]
    call con_print_dec64
    call con_newline
    jmp .done

.done:
    pop rdi
    pop rsi
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  str_eq64:rdi 与 rbx 两个 0 结尾字符串比较 → eax=1 相等 / 0 不等
; ---------------------------------------------------------------------------
str_eq64:
    push rdi
    push rbx
.loop:
    mov al, [rdi]
    mov cl, [rbx]
    cmp al, cl
    jne .no
    test al, al
    jz .yes
    inc rdi
    inc rbx
    jmp .loop
.no:
    xor eax, eax
    jmp .out
.yes:
    mov eax, 1
.out:
    pop rbx
    pop rdi
    ret

; ---------------------------------------------------------------------------
;  键盘环形缓冲:每个键一个 WORD(ASCII 0..127 / 特殊键 0x100+)
; ---------------------------------------------------------------------------
;  kbd_put:ax = 键码 → 环形缓冲(满了就丢)
; ---------------------------------------------------------------------------
kbd_put:
    push rbx
    push rcx
    movzx ecx, ax
    mov eax, [kbd_tail]
    mov ebx, eax
    inc ebx
    and ebx, 0xFF
    cmp ebx, [kbd_head]
    je .done
    mov [kbd_buf + rax * 2], cx
    mov [kbd_tail], ebx
.done:
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  kbd_getc:取一个键码 → eax;CF=1 表示没有(CF=0 表示取到了)
; ---------------------------------------------------------------------------
kbd_getc:
    mov eax, [kbd_head]
    cmp eax, [kbd_tail]
    je .empty
    push rbx
    push rdx
    mov ebx, eax
    lea edx, [eax + 1]
    and edx, 0xFF
    mov [kbd_head], edx
    movzx eax, word [kbd_buf + rbx * 2]
    pop rdx
    pop rbx
    clc
    ret
.empty:
    stc
    ret

; ---------------------------------------------------------------------------
;  kbd_translate:al = set1 扫描码 → eax = 键码(0 = 忽略)
;    ASCII 0..127;特殊键 0x101..0x109;0x110 = 单独按一下 Shift(切输入法)
; ---------------------------------------------------------------------------
kbd_translate:
    cmp al, 0xE0
    je .ext_pref
    cmp al, 0xE1
    je .ext_pref2
    cmp byte [kbd_ext], 0
    jne .ext_map
    cmp al, 0x2A
    je .shift_on
    cmp al, 0x36
    je .shift_on
    cmp al, 0xAA
    je .shift_off
    cmp al, 0xB6
    je .shift_off
    test al, 0x80
    jnz .none
    cmp byte [kbd_shift_down], 0
    je .map
    mov byte [kbd_shift_used], 1
.map:
    lea rbx, [kb_map_lower]
    cmp byte [kbd_shift], 0
    je .lookup
    lea rbx, [kb_map_shift]
.lookup:
    movzx eax, al
    cmp eax, 0x7F
    ja .none
    movzx eax, byte [rbx + rax]
    ret
.shift_on:
    mov byte [kbd_shift], 1
    mov byte [kbd_shift_down], 1
    mov byte [kbd_shift_used], 0
    xor eax, eax
    ret
.shift_off:
    mov byte [kbd_shift], 0
    cmp byte [kbd_shift_down], 0
    je .none
    mov byte [kbd_shift_down], 0
    cmp byte [kbd_shift_used], 0
    jne .none
    mov eax, 0x110
    ret
.ext_pref:
    mov byte [kbd_ext], 1
    xor eax, eax
    ret
.ext_pref2:
    mov byte [kbd_ext], 2
    xor eax, eax
    ret
.ext_map:
    cmp byte [kbd_ext], 2
    je .ext_done
    mov byte [kbd_ext], 0
    test al, 0x80
    jnz .none
    movzx eax, al
    lea rbx, [kb_ext_map]
    movzx eax, byte [rbx + rax]
    test eax, eax
    jz .none
    add eax, 0x100
    ret
.ext_done:
    mov byte [kbd_ext], 0
.none:
    xor eax, eax
    ret
