; ============================================================================
;  KKernel x86-64 — FAT16 只读驱动 + ls / cat
;
;  从 32 位侧带过来的经验:
;    · FAT16 分区固定从 LBA 6144 开始(见 kernel/fat.asm 与 Makefile 里
;      tools/mkfat.py 的参数),BPB 字段运行时解析,不硬编码簇/目录位置。
;    · 只支持根目录 + 一层子目录路径(如 DOCS/README.TXT)、8.3 短名、只读。
;      这是 Phase 1 的"能看文件"目标,不是完整 VFS。
;    · ATA 读一律单扇区(ata_read_sector),原因见 kernel64/ata.asm 顶部。
;
;  入口:
;    fat_init   —— 挂载:校验 BPB,把 FAT 表读进 fat_buf
;    fat_ls     —— 列根目录
;    fat_cat    —— cat <文件>(rsi = 名字,8.3,大小写都行,可带一层目录)
; ============================================================================

FAT_PART_LBA equ 6144                   ; FAT16 分区起始扇区(tools/mkfat.py 的参数)

; ---------------------------------------------------------------------------
;  fat_init:解析 BPB、读 FAT 表。返回 CF=0 成功 / CF=1 不是 FAT16 或读盘失败
; ---------------------------------------------------------------------------
fat_init:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8

    mov byte [fat_ok], 0

    ; ---- 读分区引导扇区 ----
    mov eax, FAT_PART_LBA
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .fail
    cmp word [sector_buf + 510], 0xAA55
    jne .fail
    cmp word [sector_buf + 11], 512     ; bytes/sector
    jne .fail

    ; ---- 从 BPB 抠参数 ----
    movzx eax, byte [sector_buf + 13]   ; sectors/cluster
    test eax, eax
    jz .fail
    mov [fat_sec_per_clus], al
    movzx eax, word [sector_buf + 14]   ; reserved sectors
    mov [fat_reserved], ax
    movzx eax, byte [sector_buf + 16]   ; number of FATs
    test eax, eax
    jz .fail
    mov [fat_num_fats], al
    movzx eax, word [sector_buf + 17]   ; root entries
    test eax, eax
    jz .fail
    mov [fat_root_entries], ax
    movzx eax, word [sector_buf + 22]   ; FAT size(FAT16)
    test eax, eax
    jz .fail                            ; FAT12/FAT32 不归我们管
    mov [fat_size], ax

    ; ---- FAT 表起始 LBA = 分区 + 保留扇区 ----
    mov eax, FAT_PART_LBA
    movzx ecx, word [fat_reserved]
    add eax, ecx
    mov [fat_fat_lba], eax

    ; ---- root_lba = part + reserved + num_fats * fat_size ----
    mov eax, FAT_PART_LBA
    movzx ecx, word [fat_reserved]
    add eax, ecx
    movzx ecx, byte [fat_num_fats]
    movzx edx, word [fat_size]
    imul ecx, edx
    add eax, ecx
    mov [fat_root_lba], eax

    ; ---- data_lba = root_lba + 根目录占的扇区数 ----
    movzx eax, word [fat_root_entries]
    shl eax, 5                          ; 每项 32 字节
    add eax, 511
    shr eax, 9                          ; 向上取整到扇区
    add eax, [fat_root_lba]
    mov [fat_data_lba], eax

    ; ---- 把 FAT 表整个读进 fat_buf(8 MB 分区 = 32 扇区 = 16 KiB)----
    mov eax, FAT_PART_LBA
    movzx ecx, word [fat_reserved]
    add eax, ecx
    mov r8d, eax                        ; 当前 LBA
    xor ecx, ecx                        ; 已读扇区数
    lea rdi, [fat_buf]
.read_fat:
    movzx edx, word [fat_size]
    cmp ecx, edx
    jae .fat_done
    mov eax, r8d
    call ata_read_sector
    jc .fail
    add rdi, 512
    inc r8d
    inc ecx
    jmp .read_fat
.fat_done:
    movzx eax, word [fat_size]
    shl eax, 9
    mov [fat_buf_len], eax
    mov byte [fat_ok], 1
    clc
    jmp .out
.fail:
    stc
.out:
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  fat_next_cluster:eax = 簇号 → eax = 下一簇(0xFFF8 以上算结束,返回 0xFFFF)
; ---------------------------------------------------------------------------
fat_next_cluster:
    push rbx
    push rdx
    mov ebx, eax
    shl eax, 1                          ; FAT16:FAT[簇号] 是 2 字节
    cmp eax, [fat_buf_len]
    jae .end
    mov edx, eax
    movzx eax, word [fat_buf + rdx]
    cmp eax, 0xFFF8
    jb .out
.end:
    mov eax, 0xFFFF
.out:
    pop rdx
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  fat_make_name:rsi = 名字 → fat_namebuf 填成 8.3(大写,空格补)
; ---------------------------------------------------------------------------
fat_make_name:
    push rax
    push rcx
    push rdi
    push rsi
    lea rdi, [fat_namebuf]
    mov ecx, 11
.blank:
    mov byte [rdi], ' '
    inc rdi
    dec ecx
    jnz .blank
    lea rdi, [fat_namebuf]
    xor ecx, ecx
.base:
    mov al, [rsi]
    test al, al
    jz .done
    cmp al, '.'
    je .ext
    cmp al, 'a'
    jb .store
    cmp al, 'z'
    ja .store
    sub al, 32
.store:
    cmp ecx, 8
    jae .base_next
    mov [rdi + rcx], al
.base_next:
    inc ecx
    inc rsi
    jmp .base
.ext:
    inc rsi
    lea rdi, [fat_namebuf + 8]
    xor ecx, ecx
.ext_loop:
    mov al, [rsi]
    test al, al
    jz .done
    cmp al, 'a'
    jb .ext_store
    cmp al, 'z'
    ja .ext_store
    sub al, 32
.ext_store:
    cmp ecx, 3
    jae .ext_next
    mov [rdi + rcx], al
.ext_next:
    inc ecx
    inc rsi
    jmp .ext_loop
.done:
    pop rsi
    pop rdi
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  fat_scan_sector:扫 sector_buf 里的 16 个目录项,和 fat_namebuf 比
;  返回 eax = 0 继续 / 1 找到(结果在 fat_found_* + fat_lookup_attr)/ 2 目录结束
; ---------------------------------------------------------------------------
fat_scan_sector:
    push rcx
    push rsi
    push r8
    xor ecx, ecx
.entry:
    cmp ecx, 512
    jae .cont
    mov al, [sector_buf + rcx]
    test al, al
    jz .end
    cmp al, 0xE5
    je .next
    mov r8b, [sector_buf + rcx + 11]
    mov al, r8b
    and al, 0x3F
    cmp al, 0x0F
    je .next                             ; 长文件名项
    test r8b, 0x08
    jnz .next                            ; 卷标
    xor esi, esi
.cmp:
    cmp esi, 11
    jae .found
    mov al, [sector_buf + rcx + rsi]
    cmp al, [fat_namebuf + rsi]
    jne .next
    inc esi
    jmp .cmp
.found:
    mov [fat_lookup_attr], r8b
    mov [fat_found_off], ecx
    movzx eax, word [sector_buf + rcx + 26]
    mov [fat_found_clus], eax
    mov eax, [sector_buf + rcx + 28]
    mov [fat_found_size], eax
    mov eax, 1
    jmp .out
.next:
    add ecx, 32
    jmp .entry
.cont:
    xor eax, eax
    jmp .out
.end:
    mov eax, 2
.out:
    pop r8
    pop rsi
    pop rcx
    ret

; ---------------------------------------------------------------------------
;  fat_find_in_dir:eax = 目录首簇(0 = 根目录),rsi = 名字 → 在目录里找
;  返回 CF=0: eax=首簇, edx=大小, r8b=属性(目录大小记 0);CF=1: 没找到
; ---------------------------------------------------------------------------
fat_find_in_dir:
    push rbx
    push rbp
    push r9
    push r10
    mov [fat_scan_dir], eax
    call fat_make_name
    cmp dword [fat_scan_dir], 0
    jne .subdir

    ; ---- 根目录:固定扇区区 ----
    movzx eax, word [fat_root_entries]
    shl eax, 5
    add eax, 511
    shr eax, 9
    mov ebp, eax
    xor ebx, ebx
.root_loop:
    cmp ebx, ebp
    jae .not_found
    mov eax, [fat_root_lba]
    add eax, ebx
    mov [fat_found_lba], eax
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .not_found
    call fat_scan_sector
    cmp eax, 1
    je .found
    cmp eax, 2
    je .not_found
    inc ebx
    jmp .root_loop

    ; ---- 子目录:顺着簇链读 ----
.subdir:
    mov ebx, [fat_scan_dir]
.cluster_loop:
    cmp ebx, 0xFFFF
    jae .not_found
    mov eax, ebx
    sub eax, 2
    movzx ecx, byte [fat_sec_per_clus]
    imul eax, ecx
    add eax, [fat_data_lba]
    mov r10d, eax
    movzx r9d, byte [fat_sec_per_clus]
.sector_loop:
    test r9d, r9d
    jz .next_cluster
    mov eax, r10d
    mov [fat_found_lba], eax
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .not_found
    call fat_scan_sector
    cmp eax, 1
    je .found
    cmp eax, 2
    je .not_found
    inc r10d
    dec r9d
    jmp .sector_loop
.next_cluster:
    mov eax, ebx
    call fat_next_cluster
    mov ebx, eax
    jmp .cluster_loop

.found:
    mov eax, [fat_found_clus]
    mov edx, [fat_found_size]
    mov r8b, [fat_lookup_attr]
    clc
    jmp .out
.not_found:
    xor eax, eax
    xor edx, edx
    stc
.out:
    pop r10
    pop r9
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
;  fat_lookup:rsi = "FILE" / "DIR/FILE" / "A/B/C/FILE"(任意层级)
;  返回 CF=0: eax=首簇, edx=大小, r8b=属性;CF=1: 没找到
; ---------------------------------------------------------------------------
fat_lookup:
    push rsi
    push rdi
    push rcx
    push r11
    mov r11, rsi                    ; 保存路径(父目录解析后要重找叶子)
    call fat_resolve_parent         ; → eax=父目录首簇, fat_path_b=叶子
    jc .fail
    mov r10d, eax                   ; 父目录首簇
    mov eax, r10d
    lea rsi, [fat_path_b]
    call fat_find_in_dir
    jc .fail
    mov eax, [fat_found_clus]
    mov edx, [fat_found_size]
    mov r8b, [fat_lookup_attr]
    clc
    jmp .out
.fail:
    stc
.out:
    pop r11
    pop rcx
    pop rdi
    pop rsi
    ret

; ---------------------------------------------------------------------------
;  fat_print_name:rcx = 根目录项在 sector_buf 里的偏移 → 打印 8.3 名
; ---------------------------------------------------------------------------
fat_print_name:
    push rax
    push rcx
    push rsi
    push r8
    mov r8, rcx
    xor esi, esi
.base:
    cmp esi, 8
    jae .ext_check
    mov al, [sector_buf + r8 + rsi]
    cmp al, ' '
    je .ext_check
    call con_putc
    inc esi
    jmp .base
.ext_check:
    mov al, [sector_buf + r8 + 8]
    cmp al, ' '
    je .done
    mov al, '.'
    call con_putc
    xor esi, esi
.ext:
    cmp esi, 3
    jae .done
    mov al, [sector_buf + r8 + 8 + rsi]
    cmp al, ' '
    je .done
    call con_putc
    inc esi
    jmp .ext
.done:
    pop r8
    pop rsi
    pop rcx
    pop rax
    ret


; ---------------------------------------------------------------------------
;  FAT_LOCK_WRAP:给对外 FAT 入口套 fs_lock(关中断自旋锁,保存/恢复 eax 与 CF)
;  %1 = 公开入口, %2 = 内部函数体(_u 结尾)。内部实现之间调用 _u 版本,
;  这样一把锁只取一次,不会递归死锁。
;  锁次序:fs_lock → con_lock(FAT 内部会打印);控制台路径绝不回调 FAT。
; ---------------------------------------------------------------------------
%macro FAT_LOCK_WRAP 2
%1:
    push rdi
    push rsi
    push rcx
    push rdx
    push r8
    push r9
    lea rdi, [fs_lock]
    call smp_lock_irqsave
    push rax                        ; 锁前 RFLAGS
    mov rdi, [rsp+48]
    mov rsi, [rsp+40]
    mov rcx, [rsp+32]
    mov rdx, [rsp+24]
    call %2
    mov r8d, eax                    ; 返回值
    pushfq
    pop r9                          ; 函数体输出的 CF
    pop rax                         ; 锁前 RFLAGS
    lea rdi, [fs_lock]
    call smp_unlock_irqrestore
    mov eax, r8d
    bt r9, 0                        ; 恢复 CF(不碰其他标志)
    pop r9
    pop r8
    pop rdx
    pop rcx
    pop rsi
    pop rdi
    ret
%endmacro

; ---------------------------------------------------------------------------
;  fat_ls:列根目录
; ---------------------------------------------------------------------------
FAT_LOCK_WRAP fat_ls, fat_ls_u
fat_ls_u:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push rbp
    push r8
    cmp byte [fat_ok], 0
    je .not_mounted

    lea rsi, [msg_ls_hdr]
    call con_print

    movzx eax, word [fat_root_entries]
    shl eax, 5
    add eax, 511
    shr eax, 9
    mov ebp, eax
    xor ebx, ebx
.sector:
    cmp ebx, ebp
    jae .done
    mov eax, [fat_root_lba]
    add eax, ebx
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .done
    xor ecx, ecx
.entry:
    cmp ecx, 512
    jae .next_sector
    mov al, [sector_buf + rcx]
    test al, al
    jz .done
    cmp al, 0xE5
    je .next_entry
    mov r8b, [sector_buf + rcx + 11]
    mov al, r8b
    and al, 0x3F
    cmp al, 0x0F
    je .next_entry
    test r8b, 0x08
    jnz .next_entry
    call fat_print_name
    test r8b, 0x10
    jnz .dir
    lea rsi, [msg_two_spaces]
    call con_print
    mov eax, [sector_buf + rcx + 28]
    call con_print_dec32
    jmp .newline
.dir:
    lea rsi, [msg_dir_tag]
    call con_print
.newline:
    call con_newline
.next_entry:
    add ecx, 32
    jmp .entry
.next_sector:
    inc ebx
    jmp .sector
.done:
    jmp .out
.not_mounted:
    lea rsi, [msg_fs_not]
    call con_print
.out:
    pop r8
    pop rbp
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  fat_cat:rsi = 文件名(可带一层目录) → 打印文件内容(最多 32 KiB)
; ---------------------------------------------------------------------------
FAT_LOCK_WRAP fat_cat, fat_cat_u
fat_cat_u:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push rbp
    push r8
    push r9
    push r10
    push r11
    mov [fat_cur_name], rsi

    cmp byte [fat_ok], 0
    je .not_mounted

    call fat_lookup
    jc .not_found
    mov r8b, [fat_lookup_attr]
    test r8b, 0x10
    jnz .is_dir
    test eax, eax
    jz .empty                           ; 空文件(0 字节)
    mov ebx, eax                        ; 当前簇
    mov ebp, edx                        ; 文件大小
    xor r10d, r10d                      ; 已读字节
.read_cluster:
    cmp ebx, 0xFFFF
    jae .read_done
    ; 簇起始 LBA
    mov eax, ebx
    sub eax, 2
    movzx ecx, byte [fat_sec_per_clus]
    imul eax, ecx
    add eax, [fat_data_lba]
    mov r11d, eax
    movzx r9d, byte [fat_sec_per_clus]
.sector_loop:
    test r9d, r9d
    jz .next_cluster
    cmp r10d, FILE_MAX
    jae .read_done
    mov eax, r11d
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .read_done
    ; 拷贝本扇区(最多到 file_buf 剩余 / 文件剩余)
    mov eax, FILE_MAX
    sub eax, r10d
    mov ecx, 512
    cmp ecx, eax
    jbe .copy_cap
    mov ecx, eax
.copy_cap:
    mov eax, ebp
    sub eax, r10d
    jbe .read_done
    cmp ecx, eax
    jbe .copy
    mov ecx, eax
.copy:
    test ecx, ecx
    jz .read_done
    mov edx, ecx
    lea rsi, [sector_buf]
    lea rdi, [file_buf]
    add rdi, r10
    cld
    rep movsb
    add r10d, edx
    inc r11d
    dec r9d
    jmp .sector_loop
.next_cluster:
    mov eax, ebx
    call fat_next_cluster
    mov ebx, eax
    jmp .read_cluster
.read_done:
    ; ---- 打印内容 ----
    xor esi, esi
.print:
    cmp esi, r10d
    jae .print_done
    mov al, [file_buf + rsi]
    cmp al, 10
    je .put
    cmp al, 13
    je .skip
    cmp al, 9
    jne .chk
    mov al, ' '
    jmp .put
.chk:
    cmp al, 0x20
    jae .put
    mov al, '.'
.put:
    call con_putc
.skip:
    inc esi
    jmp .print
.print_done:
    test r10d, r10d
    jz .nl
    mov eax, r10d
    dec eax
    cmp byte [file_buf + rax], 10
    je .trunc
.nl:
    call con_newline
.trunc:
    cmp ebp, FILE_MAX
    jbe .out
    lea rsi, [msg_truncated]
    call con_print
    jmp .out

.not_mounted:
    lea rsi, [msg_fs_not]
    call con_print
    jmp .out
.not_found:
    lea rsi, [msg_notfound]
    call con_print
    mov rsi, [fat_cur_name]
    call con_print
    call con_newline
    jmp .out
.is_dir:
    lea rsi, [msg_is_dir]
    call con_print
    mov rsi, [fat_cur_name]
    call con_print
    call con_newline
    jmp .out
.empty:
    call con_newline
.out:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rbp
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret
