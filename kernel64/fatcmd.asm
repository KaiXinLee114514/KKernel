; ============================================================================
;  KKernel x86-64 — FAT16 写入相关的 shell 命令
;    write <file> <text>   touch <file>   mkdir <dir>   rm <file>
;    rmdir <dir>           cp <src> <dst>  date
;  依赖 kernel64/fatwrite.asm 的读写函数。
; ============================================================================

; ---------------------------------------------------------------------------
;  cmd_skip_sp:rsi 跳过空格
; ---------------------------------------------------------------------------
cmd_skip_sp:
    mov al, [rsi]
    test al, al
    jz .done
    cmp al, ' '
    jne .done
    inc rsi
    jmp cmd_skip_sp
.done:
    ret

; ---------------------------------------------------------------------------
;  cmd_token:rsi 起点 → 跳过空格,把 token 拷到 rdi(最多 12 字节),
;  返回 rsi = token 之后的第一个非空格位置(可能是 0 结尾处)
; ---------------------------------------------------------------------------
cmd_token:
    push rbx
    push rcx
    call cmd_skip_sp
    xor ecx, ecx
.loop:
    mov al, [rsi]
    test al, al
    jz .done
    cmp al, ' '
    je .done
    cmp ecx, 12
    jae .done
    mov [rdi + rcx], al
    inc rcx
    inc rsi
    jmp .loop
.done:
    mov byte [rdi + rcx], 0
    call cmd_skip_sp
    pop rcx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  cmd_strlen:rdi = 串 → ecx = 长度(不含 0)
; ---------------------------------------------------------------------------
cmd_strlen:
    push rdi
    xor ecx, ecx
.loop:
    cmp byte [rdi], 0
    je .done
    inc rdi
    inc ecx
    jmp .loop
.done:
    pop rdi
    ret

; ---------------------------------------------------------------------------
;  cmd_need_name:rsi 解析一个名字到 fat_cmd_name
;  返回 CF=1 表示名字为空
; ---------------------------------------------------------------------------
cmd_need_name:
    lea rdi, [fat_cmd_name]
    call cmd_token
    cmp byte [fat_cmd_name], 0
    je .empty
    clc
    ret
.empty:
    stc
    ret

; ---------------------------------------------------------------------------
;  公共输出:成功/失败信息
; ---------------------------------------------------------------------------
cmd_ok:                                 ; rsi = 前缀,rdi = 名字
    call con_print
    mov rsi, rdi
    call con_print
    call con_newline
    ret
cmd_fail:
    lea rsi, [msg_cmd_fail]
    call con_print
    mov rsi, rdi
    call con_print
    call con_newline
    ret

; ---------------------------------------------------------------------------
;  cmd_write:write <file> <text>
; ---------------------------------------------------------------------------
cmd_write:
    push rsi
    push rdi
    call cmd_need_name
    jc .usage
    ; rsi 现在指向文本(可能是空)
    mov [fat_cmd_text], rsi
    mov rdi, rsi
    call cmd_strlen
    mov [fat_cmd_len], ecx
    lea rsi, [fat_cmd_name]
    cmp byte [rsi], 0
    je .usage
    mov rdi, [fat_cmd_text]
    mov ecx, [fat_cmd_len]
    call fat_write_file
    jc .fail
    lea rsi, [msg_write_ok]
    lea rdi, [fat_cmd_name]
    call cmd_ok
    jmp .out
.fail:
    lea rsi, [msg_cmd_fail]
    lea rdi, [fat_cmd_name]
    call cmd_fail
    jmp .out
.usage:
    lea rsi, [msg_write_usage2]
    call con_print
.out:
    pop rdi
    pop rsi
    ret

; ---------------------------------------------------------------------------
;  cmd_touch:touch <file> → 创建 0 字节文件
; ---------------------------------------------------------------------------
cmd_touch:
    push rsi
    push rdi
    call cmd_need_name
    jc .usage
    lea rsi, [fat_cmd_name]
    lea rdi, [cmd_zero_byte]
    xor ecx, ecx
    call fat_write_file
    jc .fail
    lea rsi, [msg_touch_ok]
    lea rdi, [fat_cmd_name]
    call cmd_ok
    jmp .out
.fail:
    lea rsi, [msg_cmd_fail]
    lea rdi, [fat_cmd_name]
    call cmd_fail
    jmp .out
.usage:
    lea rsi, [msg_touch_usage2]
    call con_print
.out:
    pop rdi
    pop rsi
    ret

; ---------------------------------------------------------------------------
;  cmd_mkdir
; ---------------------------------------------------------------------------
cmd_mkdir:
    push rsi
    push rdi
    call cmd_need_name
    jc .usage
    lea rsi, [fat_cmd_name]
    call fat_mkdir
    jc .fail
    lea rsi, [msg_mkdir_ok]
    lea rdi, [fat_cmd_name]
    call cmd_ok
    jmp .out
.fail:
    lea rsi, [msg_cmd_fail]
    lea rdi, [fat_cmd_name]
    call cmd_fail
    jmp .out
.usage:
    lea rsi, [msg_mkdir_usage]
    call con_print
.out:
    pop rdi
    pop rsi
    ret

; ---------------------------------------------------------------------------
;  cmd_rm
; ---------------------------------------------------------------------------
cmd_rm:
    push rsi
    push rdi
    call cmd_need_name
    jc .usage
    lea rsi, [fat_cmd_name]
    call fat_delete_file
    jc .fail
    lea rsi, [msg_rm_ok]
    lea rdi, [fat_cmd_name]
    call cmd_ok
    jmp .out
.fail:
    lea rsi, [msg_cmd_fail]
    lea rdi, [fat_cmd_name]
    call cmd_fail
    jmp .out
.usage:
    lea rsi, [msg_rm_usage]
    call con_print
.out:
    pop rdi
    pop rsi
    ret

; ---------------------------------------------------------------------------
;  cmd_rmdir
; ---------------------------------------------------------------------------
cmd_rmdir:
    push rsi
    push rdi
    call cmd_need_name
    jc .usage
    lea rsi, [fat_cmd_name]
    call fat_rmdir
    jc .fail
    lea rsi, [msg_rmdir_ok]
    lea rdi, [fat_cmd_name]
    call cmd_ok
    jmp .out
.fail:
    lea rsi, [msg_cmd_fail]
    lea rdi, [fat_cmd_name]
    call cmd_fail
    jmp .out
.usage:
    lea rsi, [msg_rmdir_usage]
    call con_print
.out:
    pop rdi
    pop rsi
    ret

; ---------------------------------------------------------------------------
;  cmd_cp:cp <src> <dst>
; ---------------------------------------------------------------------------
cmd_cp:
    push rsi
    push rdi
    call cmd_need_name
    jc .usage
    lea rdi, [fat_cmd_name2]
    call cmd_token
    cmp byte [fat_cmd_name2], 0
    je .usage
    ; 读源文件到 file_buf
    lea rsi, [fat_cmd_name]
    lea rdi, [file_buf]
    mov ecx, FILE_MAX
    call fat_read_file
    jc .fail
    mov [fat_cmd_len], eax
    ; 写目标文件
    lea rsi, [fat_cmd_name2]
    lea rdi, [file_buf]
    mov ecx, [fat_cmd_len]
    call fat_write_file
    jc .fail
    lea rsi, [msg_cp_ok]
    call con_print
    lea rsi, [fat_cmd_name]
    call con_print
    lea rsi, [msg_cp_arrow]
    call con_print
    lea rsi, [fat_cmd_name2]
    call con_print
    call con_newline
    jmp .out
.fail:
    lea rsi, [msg_cmd_fail]
    lea rdi, [fat_cmd_name]
    call cmd_fail
    jmp .out
.usage:
    lea rsi, [msg_cp_usage]
    call con_print
.out:
    pop rdi
    pop rsi
    ret

; ---------------------------------------------------------------------------
;  cmd_date:读 CMOS RTC → "date: YYYY-MM-DD HH:MM:SS"
;  CMOS:0=秒 2=分 4=时 7=日 8=月 9=年;0x32=世纪(部分机器有)
; ---------------------------------------------------------------------------
cmd_date:
    push rsi
    push rax
    push rbx
    push rcx
    push rdx
    mov [rtc_sec], al
    mov [rtc_min], al
    mov [rtc_hour], al
    mov [rtc_day], al
    mov [rtc_mon], al
    mov [rtc_year], al
    mov [rtc_cent], al
    ; 秒
    mov al, 0x00
    call rtc_read
    mov [rtc_sec], al
    ; 分
    mov al, 0x02
    call rtc_read
    mov [rtc_min], al
    ; 时
    mov al, 0x04
    call rtc_read
    mov [rtc_hour], al
    ; 日
    mov al, 0x07
    call rtc_read
    mov [rtc_day], al
    ; 月
    mov al, 0x08
    call rtc_read
    mov [rtc_mon], al
    ; 年
    mov al, 0x09
    call rtc_read
    mov [rtc_year], al
    ; 世纪
    mov al, 0x32
    call rtc_read
    mov [rtc_cent], al
    lea rsi, [msg_date]
    call con_print
    ; 世纪(空/0 当 20)
    mov al, [rtc_cent]
    call rtc_bcd
    cmp al, 0
    jne .cent_ok
    mov al, 20
.cent_ok:
    call cmd_print_2
    ; 年
    mov al, [rtc_year]
    call rtc_bcd
    call cmd_print_2
    lea rsi, [msg_dash]
    call con_print
    mov al, [rtc_mon]
    call rtc_bcd
    call cmd_print_2
    lea rsi, [msg_dash]
    call con_print
    mov al, [rtc_day]
    call rtc_bcd
    call cmd_print_2
    lea rsi, [msg_space]
    call con_print
    mov al, [rtc_hour]
    call rtc_bcd
    call cmd_print_2
    lea rsi, [msg_colon]
    call con_print
    mov al, [rtc_min]
    call rtc_bcd
    call cmd_print_2
    lea rsi, [msg_colon]
    call con_print
    mov al, [rtc_sec]
    call rtc_bcd
    call cmd_print_2
    call con_newline
    pop rdx
    pop rcx
    pop rbx
    pop rax
    pop rsi
    ret

; rtc_read:al = CMOS 寄存器 → al = 读到的值
rtc_read:
    push rdx
    mov dx, 0x70
    out dx, al
    mov dx, 0x71
    in  al, dx
    pop rdx
    ret

; rtc_bcd:al 的 BCD → 二进制
rtc_bcd:
    push rcx
    mov ah, al
    shr ah, 4
    and al, 0x0F
    mov cl, ah
    movzx eax, al
    movzx ecx, cl
    imul ecx, 10
    add eax, ecx
    pop rcx
    ret

; cmd_print_2:al = 0..99 → 打印两位十进制
cmd_print_2:
    push rbx
    push rcx
    push rdx
    xor ah, ah
    mov bl, 10
    div bl
    mov ch, ah
    mov cl, al
    movzx eax, cl
    call cmd_print_digit
    movzx eax, ch
    call cmd_print_digit
    pop rdx
    pop rcx
    pop rbx
    ret

cmd_print_digit:                        ; al=0..9 → 字符
    add al, '0'
    call con_putc
    ret

cmd_zero_byte db 0
