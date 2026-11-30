; ===========================================================================
;  cmdconf.asm — SYS/CMD.CONF:让用户自己加 shell 命令(不用重编内核)
;
;  文件格式(和 RC.CONF 一样是 key=value 行;空行/# 注释忽略):
;
;    cmd.<名字>.syntax  = 触发词,逗号分隔(可以带空格 → 多词命令)
;    cmd.<名字>.target  = 要运行的程序(ELF/BIN 的路径;支持 args 模板)
;    cmd.<名字>.args    = 传给程序的参数模板(${rest} = 用户输入的其余参数)
;    cmd.<名字>.execute = 直接执行一条 shell 命令(';' 分隔多条)
;
;  例:
;    cmd.hello.syntax = hello,hi
;    cmd.hello.target = BIN/HELLO.BIN
;    cmd.hello.args   = ${rest}
;    cmd.rb.syntax    = rb
;    cmd.rb.execute   = echo 三秒后重启...; sleep 3; reboot
;
;  工作方式:
;    · shell 的命令词在 cmd_table 里找不到时,先到这里查(见 shell.asm .unknown)
;    · 命中 target → 拼出 "run <target> <args>" 再交给 shell 跑
;    · 命中 execute → 按 ';' 拆开逐条交给 shell 跑
;    · help 会列出所有自定义命令
;    · 递归深度上限 CMD_MAX_DEPTH(3),防止命令自己调用自己无限套娃
;
;  ★ 解析方式和 rc.asm 一样:整个文件读进静态缓冲后就地拆 key=value,
;    key/value 都只是缓冲里的指针 —— 不额外分配内存。
; ===========================================================================

CMD_MAX       equ 32                     ; 最多这么多条自定义命令
CMD_BUF_MAX   equ 4096                   ; CMD.CONF 最大 4 KiB
CMD_LINE_MAX  equ 256                    ; 拼出来的命令 / 宏的单段上限
CMD_DEPTH     equ 3                      ; 递归深度上限
CMD_ENT_SIZE  equ 20                     ; name/syntax/target/args/execute 五个指针

; ---------------------------------------------------------------------------
;  cmdconf_load:读 SYS/CMD.CONF → 解析 → 打一行开机日志
;                文件不存在也正常(就当没配置)
; ---------------------------------------------------------------------------
cmdconf_load:
    pushad
    call fs_lock
    mov eax, [fat_dir]                  ; 读完要把"当前目录"还给 shell
    mov [cmdconf_saved_dir], eax
    mov dword [cmdconf_count], 0
    mov dword [cmdconf_ok], 0
    mov dword [fat_dir], 0
    mov esi, cmdconf_fname
    call fat_path
    jc .no_file
    mov esi, eax
    mov edi, cmdconf_buf
    call fat_read_file
    cmp eax, -1
    je .no_file
    cmp eax, CMD_BUF_MAX
    jae .no_file                        ; 太大:不解析(防御)
    mov [cmdconf_len], eax
    mov dword [cmdconf_ok], 1
    call cmdconf_parse
    mov al, COL_NORMAL
    call term_set_color
    mov esi, msg_cmdconf_head
    call term_print
    mov eax, [cmdconf_count]
    call term_print_dec
    mov esi, msg_cmdconf_tail
    call term_print
    jmp .done
.no_file:
    ; 没有 CMD.CONF 不报错:内核内置命令照常
.done:
    mov eax, [cmdconf_saved_dir]
    mov [fat_dir], eax
    call fs_unlock
    popad
    ret

; ---------------------------------------------------------------------------
;  cmdconf_parse:就地解析 cmdconf_buf 里的 key=value
;    · 逐行:跳过空行/空白/`#` 注释
;    · 找 '=';key 两侧空白去掉;value 两侧空白去掉(可带双引号)
;    · 交给 cmdconf_process:cmd.<名字>.<字段> → 填表
; ---------------------------------------------------------------------------
cmdconf_parse:
    pushad
    mov esi, cmdconf_buf
    mov edi, [cmdconf_len]
    add edi, cmdconf_buf
.next_line:
    cmp esi, edi
    jae .done
.lskip:
    cmp esi, edi
    jae .done
    mov al, [esi]
    cmp al, ' '
    je .lskip1
    cmp al, 9
    je .lskip1
    jmp .check
.lskip1:
    inc esi
    jmp .lskip
.check:
    cmp al, '#'
    je .skip_eol
    cmp al, 10
    je .skip_eol
    cmp al, 13
    je .skip_eol
    mov [cmdconf_kstart], esi
.find_nl:
    cmp esi, edi
    jae .eol_ff
    mov al, [esi]
    cmp al, 10
    je .eol
    inc esi
    jmp .find_nl
.eol:
    mov byte [esi], 0
    inc esi
    jmp .line_ready
.eol_ff:
    mov byte [esi], 0
.line_ready:
    mov [cmdconf_next], esi
    mov esi, [cmdconf_kstart]
.find_eq:
    mov al, [esi]
    test al, al
    jz .bad_line
    cmp al, '='
    je .have_eq
    inc esi
    jmp .find_eq
.bad_line:
    mov esi, [cmdconf_next]
    jmp .next_line
.have_eq:
    mov byte [esi], 0
    mov ebx, esi
.trim_key:
    cmp ebx, [cmdconf_kstart]
    jbe .key_done
    mov al, [ebx - 1]
    cmp al, ' '
    je .trim_key1
    cmp al, 9
    je .trim_key1
    jmp .key_done
.trim_key1:
    mov byte [ebx - 1], 0
    dec ebx
    jmp .trim_key
.key_done:
    inc esi
.val_lead:
    mov al, [esi]
    cmp al, ' '
    je .val_lead1
    cmp al, 9
    je .val_lead1
    jmp .val_start
.val_lead1:
    inc esi
    jmp .val_lead
.val_start:
    mov [cmdconf_vstart], esi
    mov ebx, esi
.trim_val:
    mov al, [ebx]
    test al, al
    jz .val_trimmed
    inc ebx
    jmp .trim_val
.val_trimmed:
    cmp ebx, [cmdconf_vstart]
    jbe .val_quotes
    mov al, [ebx - 1]
    cmp al, ' '
    je .trim_val1
    cmp al, 9
    je .trim_val1
    jmp .val_quotes
.trim_val1:
    mov byte [ebx - 1], 0
    dec ebx
    jmp .val_trimmed
.val_quotes:
    mov esi, [cmdconf_vstart]
    cmp byte [esi], '"'
    jne .proc
    inc esi
    mov [cmdconf_vstart], esi
.qscan:
    cmp byte [esi], 0
    je .proc
    cmp byte [esi], '"'
    je .qdel
    inc esi
    jmp .qscan
.qdel:
    mov byte [esi], 0
.proc:
    mov esi, [cmdconf_kstart]
    call cmdconf_process
    mov esi, [cmdconf_next]
    jmp .next_line
.skip_eol:
    cmp esi, edi
    jae .done
    mov al, [esi]
    inc esi
    cmp al, 10
    jne .skip_eol
    jmp .next_line
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  cmdconf_process:处理一条 cmd.<名字>.<字段> = <值>
;    esi = key 字符串(已经 0 结尾),值在 [cmdconf_vstart]
; ---------------------------------------------------------------------------
cmdconf_process:
    pushad
    mov esi, [cmdconf_kstart]
    ; ---- 前缀必须是 cmd.(大小写不敏感) ----
    mov edx, msg_prefix_cmd
    call cmdconf_starts
    test eax, eax
    jz .out
    ; esi 现在指向 "cmd." 之后
    mov [cmdconf_namestart], esi
.find_dot:
    mov al, [esi]
    test al, al
    jz .out
    cmp al, '.'
    je .have_dot
    inc esi
    jmp .find_dot
.have_dot:
    mov byte [esi], 0                   ; 名字到此为止
    inc esi                             ; esi = 字段名
    mov [cmdconf_field], esi
    ; ---- 找/加一条表项 ----
    mov esi, [cmdconf_namestart]
    call cmdconf_find
    test eax, eax
    jnz .have_entry
    mov esi, [cmdconf_namestart]
    call cmdconf_add
    test eax, eax
    jz .out                             ; 表满
.have_entry:
    mov [cmdconf_entry], eax
    mov ebx, eax
    ; ---- 字段名匹配 ----
    mov esi, [cmdconf_field]
    mov edx, msg_f_syntax
    call cmdconf_eq
    test eax, eax
    jnz .f_syntax
    mov esi, [cmdconf_field]
    mov edx, msg_f_target
    call cmdconf_eq
    test eax, eax
    jnz .f_target
    mov esi, [cmdconf_field]
    mov edx, msg_f_args
    call cmdconf_eq
    test eax, eax
    jnz .f_args
    mov esi, [cmdconf_field]
    mov edx, msg_f_execute
    call cmdconf_eq
    test eax, eax
    jnz .f_execute
    jmp .out
.f_syntax:
    mov eax, [cmdconf_vstart]
    mov [ebx + 4], eax
    jmp .out
.f_target:
    mov eax, [cmdconf_vstart]
    mov [ebx + 8], eax
    jmp .out
.f_args:
    mov eax, [cmdconf_vstart]
    mov [ebx + 12], eax
    jmp .out
.f_execute:
    mov eax, [cmdconf_vstart]
    mov [ebx + 16], eax
.out:
    popad
    ret

; ---------------------------------------------------------------------------
;  cmdconf_find:esi = 名字(C 字符串)→ eax = 表项指针,0 = 没有
; ---------------------------------------------------------------------------
cmdconf_find:
    push ebx
    push ecx
    push esi
    push edi
    mov ebx, cmdconf_table
    mov ecx, [cmdconf_count]
.loop:
    test ecx, ecx
    jz .no
    mov edi, [ebx]                      ; 表项名字指针
    test edi, edi
    jz .next
    push esi
.cmp:
    mov al, [esi]
    mov ah, [edi]
    cmp al, ah
    jne .mismatch
    test al, al
    jz .yes
    inc esi
    inc edi
    jmp .cmp
.mismatch:
    pop esi
.next:
    add ebx, CMD_ENT_SIZE
    dec ecx
    jmp .loop
.no:
    xor eax, eax
    jmp .out
.yes:
    pop esi
    mov eax, ebx
.out:
    pop edi
    pop esi
    pop ecx
    pop ebx
    ret

; ---------------------------------------------------------------------------
;  cmdconf_add:esi = 名字 → eax = 新表项指针(字段全 0),0 = 表满
; ---------------------------------------------------------------------------
cmdconf_add:
    push ebx
    push ecx
    push edi
    mov eax, [cmdconf_count]
    cmp eax, CMD_MAX
    jae .full
    mov ebx, cmdconf_table
    imul eax, CMD_ENT_SIZE
    add ebx, eax
    ; 清空表项
    mov edi, ebx
    mov ecx, CMD_ENT_SIZE
.clear:
    mov byte [edi], 0
    inc edi
    loop .clear
    ; 名字指针指向配置缓冲(它一直有效)
    mov [ebx], esi
    inc dword [cmdconf_count]
    mov eax, ebx
    jmp .out
.full:
    xor eax, eax
.out:
    pop edi
    pop ecx
    pop ebx
    ret

; ---------------------------------------------------------------------------
;  cmdconf_starts:esi = 字符串,edx = 前缀 → eax=1 是前缀(大小写不敏感),
;                 返回时 esi 指向前缀之后
; ---------------------------------------------------------------------------
cmdconf_starts:
    push ebx
.cmp:
    mov al, [edx]
    test al, al
    jz .yes
    mov bl, [esi]
    call cmdconf_lower_al
    mov bh, al                          ; bh = 小写(前缀字符)
    mov al, bl
    call cmdconf_lower_al
    cmp al, bh
    jne .no
    inc esi
    inc edx
    jmp .cmp
.yes:
    mov eax, 1
    pop ebx
    ret
.no:
    xor eax, eax
    pop ebx
    ret

; ---------------------------------------------------------------------------
;  cmdconf_eq:esi/edx = 两个 C 字符串,大小写不敏感全等 → eax=1
; ---------------------------------------------------------------------------
cmdconf_eq:
    call cmdconf_starts
    test eax, eax
    jz .out
    cmp byte [esi], 0
    jne .no
    ret                                 ; eax 还是 1
.no:
    xor eax, eax
.out:
    ret

; al 里的字母变小写(只处理 A-Z)
cmdconf_lower_al:
    cmp al, 'A'
    jb .out
    cmp al, 'Z'
    ja .out
    add al, 32
.out:
    ret

; ---------------------------------------------------------------------------
;  cmdconf_match:esi = shell 输入行 → 命中则 eax = 表项指针,ebx = 参数起点
; ---------------------------------------------------------------------------
cmdconf_match:
    push ecx
    push edx
    push esi
    push edi
    push ebp
    mov edi, esi
    ; 跳过行首空格
.trimline:
    mov al, [edi]
    cmp al, ' '
    je .tl1
    cmp al, 9
    je .tl1
    jmp .tl_done
.tl1:
    inc edi
    jmp .trimline
.tl_done:
    mov ebp, cmdconf_table
    mov ecx, [cmdconf_count]
.entry:
    test ecx, ecx
    jz .nomatch
    dec ecx
    mov esi, [ebp + 4]                  ; syntax 串
    test esi, esi
    jz .next_entry
.item:
    ; ---- 跳过项首空格 ----
.itrim:
    mov al, [esi]
    cmp al, ' '
    je .itrim1
    cmp al, 9
    je .itrim1
    jmp .item_start
.itrim1:
    inc esi
    jmp .itrim
.item_start:
    cmp byte [esi], 0
    je .next_entry
    cmp byte [esi], ','
    je .item_commma
    ; ---- 逐字符和输入行比较 ----
    mov [cmdconf_lcur], edi
.cmp:
    mov edx, esi
    mov al, [edx]
    cmp al, ','
    je .cmp_end
    test al, al
    je .cmp_end
    mov edx, [cmdconf_lcur]
    mov ah, [edx]
    ; 两边都转小写比较
    push eax
    call cmdconf_lower_al
    mov ah, al
    mov al, [edx]
    call cmdconf_lower_al
    cmp ah, al
    pop eax
    jne .mismatch
    inc esi
    inc dword [cmdconf_lcur]
    jmp .cmp
.cmp_end:
    ; 命令词必须到边界:行尾 / 空格 / Tab
    mov edx, [cmdconf_lcur]
    mov al, [edx]
    test al, al
    jz .match
    cmp al, ' '
    je .match
    cmp al, 9
    je .match
.mismatch:
    ; 跳过这一项,试下一个逗号
.adv:
    mov al, [esi]
    test al, al
    jz .next_entry
    cmp al, ','
    je .after_comma
    inc esi
    jmp .adv
.after_comma:
    inc esi
    jmp .item
.item_commma:
    inc esi
    jmp .item
.match:
    ; 跳过输入行里剩下的空格 → ebx = 参数起点
    mov edx, [cmdconf_lcur]
.skip_arg:
    mov al, [edx]
    cmp al, ' '
    je .sa1
    cmp al, 9
    je .sa1
    jmp .m_done
.sa1:
    inc edx
    jmp .skip_arg
.m_done:
    mov eax, ebp
    mov ebx, edx
    pop ebp
    pop edi
    pop esi
    pop edx
    pop ecx
    ret
.next_entry:
    add ebp, CMD_ENT_SIZE
    jmp .entry
.nomatch:
    xor eax, eax
    pop ebp
    pop edi
    pop esi
    pop edx
    pop ecx
    ret

; ---------------------------------------------------------------------------
;  cmdconf_exec:shell 命令找不到时调它
;                返回 eax=1 表示"命中了,已经处理";0 = 没配置,让 shell 报错
; ---------------------------------------------------------------------------
cmdconf_exec:
    pushad
    cmp dword [cmdconf_count], 0
    je .no
    mov eax, [cmdconf_depth]
    cmp eax, CMD_DEPTH
    jae .no
    mov esi, shell_buf
    call cmdconf_match
    test eax, eax
    jz .no
    mov [cmdconf_entry], eax
    mov [cmdconf_rest], ebx
    ; 这条命令拼到"当前深度专用"的缓冲里,避免嵌套时互相踩
    mov eax, [cmdconf_depth]
    imul eax, CMD_LINE_MAX
    lea edi, [cmdconf_lines]
    add edi, eax
    mov [cmdconf_dst], edi
    mov ebx, [cmdconf_entry]
    mov esi, [ebx + 8]                  ; target?
    test esi, esi
    jz .use_execute
    ; ---- 拼 "run <target> <args>" ----
    mov esi, msg_run_prefix
    call cmdconf_copy
    mov ebx, [cmdconf_entry]
    mov esi, [ebx + 8]
    call cmdconf_copy
    mov al, ' '
    mov [edi], al
    inc edi
    mov ebx, [cmdconf_rest]
    mov esi, [cmdconf_entry]
    mov esi, [esi + 12]                 ; args 模板(可能 0)
    call cmdconf_append_args
    jmp .run_line
.use_execute:
    mov ebx, [cmdconf_entry]
    mov esi, [ebx + 16]
    test esi, esi
    jz .no
    call cmdconf_copy
.run_line:
    mov edi, [cmdconf_dst]
    call cmdconf_run_line
    popad
    mov eax, 1                          ; ★ 必须在 popad 之后,否则会被恢复成旧值
    ret
.no:
    popad
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
;  cmdconf_append_args:edi = 目标,esi = 参数模板(可为 0),ebx = ${rest}
;    模板里 ${rest} 替换成用户输入;模板没有 ${rest} 时把 rest 追加到末尾
; ---------------------------------------------------------------------------
cmdconf_append_args:
    pushad
    mov dword [cmdconf_has_rest], 0
    test esi, esi
    jz .add_rest
.tmpl:
    mov al, [esi]
    test al, al
    jz .tmpl_done
    ; 看是不是 ${rest}(大小写不敏感)
    cmp al, '$'
    jne .copy_one
    mov al, [esi + 1]
    cmp al, '{'
    jne .copy_one
    ; 比较 "${rest}" 七个字符
    mov edx, msg_rest_pat
    push esi
    add esi, 1                          ; 从 '{' 开始比 "{rest}"
    call cmdconf_starts
    pop esi
    test eax, eax
    jz .copy_one
    add esi, 7                          ; 跳过 ${rest}
    mov ecx, [cmdconf_rest]
    mov byte [cmdconf_has_rest], 1
.subst:
    mov al, [ecx]
    test al, al
    jz .tmpl
    mov [edi], al
    inc ecx
    inc edi
    jmp .subst
.copy_one:
    mov al, [esi]
    mov [edi], al
    inc esi
    inc edi
    jmp .tmpl
.tmpl_done:
    cmp dword [cmdconf_has_rest], 0
    jne .out
.add_rest:
    mov ecx, [cmdconf_rest]
    cmp byte [ecx], 0
    je .out
    ; 先补空格再补 rest
    mov al, ' '
    mov [edi], al
    inc edi
.add_rest_loop:
    mov al, [ecx]
    test al, al
    jz .out
    mov [edi], al
    inc ecx
    inc edi
    jmp .add_rest_loop
.out:
    mov byte [edi], 0                   ; 收尾(模板太长时会被截断,这里只保证 0)
    popad
    ret

; ---------------------------------------------------------------------------
;  cmdconf_run_line:edi = 命令缓冲 → 按 ';' 拆段,逐段交给 shell
;    每段跑之前 [cmdconf_depth] += 1(嵌套上限),跑完 -= 1
; ---------------------------------------------------------------------------
cmdconf_run_line:
    pushad
    mov [cmdconf_seg], edi
.loop:
    mov esi, [cmdconf_seg]
.skip:
    mov al, [esi]
    test al, al
    jz .done
    cmp al, ';'
    je .skip1
    cmp al, ' '
    je .skip1
    cmp al, 9
    je .skip1
    jmp .seg
.skip1:
    inc esi
    mov [cmdconf_seg], esi
    jmp .loop
.seg:
    ; ---- 把这一段抄进 shell_buf(去掉行尾空格) ----
    mov edi, shell_buf
    mov ecx, SHELL_LINE_MAX - 1
.copy:
    mov al, [esi]
    test al, al
    jz .copy_done
    cmp al, ';'
    je .copy_done
    mov [edi], al
    inc esi
    inc edi
    dec ecx
    jnz .copy
.copy_done:
    mov byte [edi], 0
    mov [cmdconf_seg], esi
    ; 削行尾空格
.trim:
    cmp edi, shell_buf
    jbe .trim_done
    mov al, [edi - 1]
    cmp al, ' '
    je .trim1
    cmp al, 9
    je .trim1
    jmp .trim_done
.trim1:
    dec edi
    mov byte [edi], 0
    jmp .trim
.trim_done:
    inc dword [cmdconf_depth]
    call shell_execute_plain
    dec dword [cmdconf_depth]
    mov esi, [cmdconf_seg]
    cmp byte [esi], 0
    je .done
    jmp .loop
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  cmdconf_help:help 命令用,列出 CMD.CONF 里的所有自定义命令
; ---------------------------------------------------------------------------
cmdconf_help:
    pushad
    cmp dword [cmdconf_count], 0
    je .done
    mov al, COL_NORMAL
    call term_set_color
    mov esi, msg_help_head
    call term_print
    mov ebx, cmdconf_table
    mov ecx, [cmdconf_count]
.loop:
    test ecx, ecx
    jz .done
    dec ecx
    mov esi, [ebx + 4]                  ; syntax
    test esi, esi
    jz .next
    mov esi, msg_help_indent
    call term_print
    mov esi, [ebx + 4]
    call term_print
    mov esi, msg_help_arrow
    call term_print
    mov esi, [ebx + 16]                 ; execute?
    test esi, esi
    jz .show_target
    mov esi, msg_help_exec
    call term_print
    jmp .next
.show_target:
    mov esi, [ebx + 8]
    test esi, esi
    jz .next
    mov esi, msg_help_run
    call term_print
    mov esi, [ebx + 8]
    call term_print
.next:
    mov al, 10
    call term_putc
    add ebx, CMD_ENT_SIZE
    jmp .loop
.done:
    popad
    ret

; ---------------------------------------------------------------------------
;  cmdconf_copy:esi = 源字符串 → edi 处,复制并推进 edi(不写结尾 0)
; ---------------------------------------------------------------------------
cmdconf_copy:
    push eax
.loop:
    mov al, [esi]
    test al, al
    jz .done
    mov [edi], al
    inc esi
    inc edi
    jmp .loop
.done:
    pop eax
    ret

; ===========================================================================
;  数据
; ===========================================================================
cmdconf_ok          dd 0
cmdconf_len         dd 0
cmdconf_count       dd 0
cmdconf_depth       dd 0
cmdconf_saved_dir   dd 0
cmdconf_kstart      dd 0
cmdconf_vstart      dd 0
cmdconf_namestart   dd 0
cmdconf_field       dd 0
cmdconf_entry       dd 0
cmdconf_rest        dd 0
cmdconf_next      dd 0
cmdconf_dst         dd 0
cmdconf_seg         dd 0
cmdconf_lcur        dd 0
cmdconf_has_rest    dd 0

; 表项布局: name / syntax / target / args / execute
align 4
cmdconf_table times CMD_MAX * CMD_ENT_SIZE db 0
cmdconf_lines times CMD_DEPTH * CMD_LINE_MAX db 0
align 4
cmdconf_buf times CMD_BUF_MAX db 0

cmdconf_fname   db 'SYS/CMD.CONF', 0
msg_prefix_cmd  db 'cmd.', 0
msg_f_syntax    db 'syntax', 0
msg_f_target    db 'target', 0
msg_f_args      db 'args', 0
msg_f_execute   db 'execute', 0
msg_rest_pat    db '{rest}', 0
msg_run_prefix  db 'run ', 0

msg_cmdconf_head db 'cmdconf: ', 0
msg_cmdconf_tail db ' custom command(s) from SYS/CMD.CONF', 10, 0
msg_help_head    db '自定义命令(SYS/CMD.CONF):', 10, 0
msg_help_indent  db '  ', 0
msg_help_arrow   db '  ->  ', 0
msg_help_exec    db 'shell 宏', 0
msg_help_run     db 'run ', 0
