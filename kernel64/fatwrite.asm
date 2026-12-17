; ============================================================================
;  KKernel x86-64 — FAT16 读写扩展(写入/删除/建目录/复制)
;
;  在 kernel64/fat.asm 的只读驱动之上补:
;    · ata_write_sector(kernel64/ata.asm)
;    · FAT 表项改写 + 簇分配/释放
;    · 目录项分配(根目录 + 一层子目录)、0x00/0xE5 槽位复用
;    · fat_write_file / fat_read_file / fat_delete_file / fat_mkdir /
;      fat_rmdir / fat_dir_empty / fat_zero_cluster
;
;  约定:
;    · 路径:8.3 名,可带一层 '/' 子目录(与 fat_lookup 一致)
;    · 写文件:先释放旧簇链再重新分配(不原地覆盖)
;    · mkdir 建出的目录带 "." / ".." 两个目录项
;    · 所有数据缓冲复用 start.asm 的 sector_buf / fat_buf / file_buf
; ============================================================================

; ---------------------------------------------------------------------------
;  fat_flush_fat_sector:r8d = 簇号 → 把该簇所在 FAT 扇区写回磁盘
; ---------------------------------------------------------------------------
fat_flush_fat_sector:
    push rax
    push rdx
    push rdi
    mov eax, r8d
    shl eax, 1
    mov edi, eax
    and edi, 0xFFFFFE00             ; 扇区基址在 fat_buf 内的偏移
    shr eax, 9
    add eax, [fat_fat_lba]
    lea rdi, [fat_buf + rdi]
    call ata_write_sector
    pop rdi
    pop rdx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  fat_set_entry:eax = 簇号,edx = 值 → 写 fat_buf 并刷新对应扇区
; ---------------------------------------------------------------------------
fat_set_entry:
    push rax
    push rcx
    push rdx
    push r8
    cmp eax, 2
    jb .out
    mov ecx, eax
    shl ecx, 1
    cmp ecx, [fat_buf_len]
    jae .out
    mov [fat_buf + rcx], dx
    mov r8d, eax
    call fat_flush_fat_sector
.out:
    pop r8
    pop rdx
    pop rcx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  fat_alloc_cluster → eax = 新簇号(标记 0xFFFF 并落盘),0xFFFF = 没有空间
; ---------------------------------------------------------------------------
fat_alloc_cluster:
    push rcx
    push rdx
    push r8
    mov eax, 2
.loop:
    cmp eax, 0xFFF0
    jae .full
    mov ecx, eax
    shl ecx, 1
    cmp ecx, [fat_buf_len]
    jae .full
    cmp word [fat_buf + rcx], 0
    jne .next
    mov edx, 0xFFFF
    mov [fat_buf + rcx], dx
    mov r8d, eax
    push rax
    call fat_flush_fat_sector
    pop rax
    clc
    jmp .out
.next:
    inc eax
    jmp .loop
.full:
    mov eax, 0xFFFF
    stc
.out:
    pop r8
    pop rdx
    pop rcx
    ret

; ---------------------------------------------------------------------------
;  fat_free_chain:eax = 簇链首 → 释放整条链(置 0)
; ---------------------------------------------------------------------------
fat_free_chain:
    push rax
    push rbx
    push rdx
    mov ebx, eax
.loop:
    cmp ebx, 0xFFFF
    jae .done
    mov eax, ebx
    call fat_next_cluster
    mov edx, eax
    mov eax, ebx
    push rdx
    xor edx, edx
    call fat_set_entry
    pop rdx
    mov ebx, edx
    jmp .loop
.done:
    pop rdx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  fat_zero_cluster:eax = 簇号 → 该簇所有扇区写 0
; ---------------------------------------------------------------------------
fat_zero_cluster:
    push rax
    push rbx
    push rcx
    push rdx
    push rdi
    push r8
    mov ebx, eax
    mov eax, ebx
    sub eax, 2
    movzx ecx, byte [fat_sec_per_clus]
    imul eax, ecx
    add eax, [fat_data_lba]
    mov r8d, eax
    movzx ecx, byte [fat_sec_per_clus]
.sec:
    test ecx, ecx
    jz .done
    push rcx
    lea rdi, [sector_buf]
    mov ecx, 128
    xor eax, eax
    cld
    rep stosd
    mov eax, r8d
    lea rdi, [sector_buf]
    call ata_write_sector
    pop rcx
    jc .done
    inc r8d
    dec ecx
    jmp .sec
.done:
    pop r8
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  fat_dir_find_free:eax = 目录首簇(0=根目录) → 找空目录项
;    成功:CF=0,[fat_free_lba]=扇区 LBA,[fat_free_off]=项偏移,
;          [fat_free_marker]=0(0x00 结束标记)/1(0xE5 已删)
;    失败:CF=1
; ---------------------------------------------------------------------------
fat_dir_find_free:
    push rax
    push rbx
    push rcx
    push rdx
    push rdi
    push r8
    push r9
    mov [fat_tmp_dir], eax
    test eax, eax
    jnz .subdir
    ; ---- 根目录 ----
    movzx eax, word [fat_root_entries]
    shl eax, 5
    add eax, 511
    shr eax, 9
    mov r9d, eax
    xor ebx, ebx
.root_loop:
    cmp ebx, r9d
    jae .fail
    mov eax, [fat_root_lba]
    add eax, ebx
    mov r8d, eax
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .fail
    call .scan
    jnc .found
    inc ebx
    jmp .root_loop
.subdir:
    mov ebx, [fat_tmp_dir]
.cluster_loop:
    cmp ebx, 0xFFFF
    jae .fail
    mov eax, ebx
    sub eax, 2
    movzx ecx, byte [fat_sec_per_clus]
    imul eax, ecx
    add eax, [fat_data_lba]
    mov r8d, eax
    movzx r9d, byte [fat_sec_per_clus]
.sector_loop:
    test r9d, r9d
    jz .next_cluster
    mov eax, r8d
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .fail
    call .scan
    jnc .found
    inc r8d
    dec r9d
    jmp .sector_loop
.next_cluster:
    mov eax, ebx
    call fat_next_cluster
    mov ebx, eax
    jmp .cluster_loop
.found:
    mov [fat_free_lba], r8d
    clc
    jmp .out
.fail:
    stc
.out:
    pop r9
    pop r8
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret
; ---- 扫一个扇区:CF=0 找到(偏移在 ecx)----
.scan:
    xor ecx, ecx
.entry:
    cmp ecx, 512
    jae .scan_none
    mov al, [sector_buf + rcx]
    test al, al
    jz .scan_zero
    cmp al, 0xE5
    je .scan_used
.next:
    add ecx, 32
    jmp .entry
.scan_zero:
    mov byte [fat_free_marker], 0
    jmp .scan_hit
.scan_used:
    mov byte [fat_free_marker], 1
.scan_hit:
    mov [fat_free_off], ecx
    clc
    ret
.scan_none:
    stc
    ret

; ---------------------------------------------------------------------------
;  fat_add_entry:在目录里新建 8.3 目录项
;    eax=目录首簇(0=根),rsi=8.3 名,dl=属性,ebx=首簇,ebp=文件大小
; ---------------------------------------------------------------------------
fat_add_entry:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    mov [fat_tmp_attr], dl
    mov [fat_tmp_start], ebx
    mov [fat_tmp_size], ebp
    mov [fat_tmp_dir], eax
    call fat_make_name
    mov eax, [fat_tmp_dir]
    call fat_dir_find_free
    jc .fail
    mov eax, [fat_free_lba]
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .fail
    mov r8d, [fat_free_off]
    cmp byte [fat_free_marker], 0
    jne .no_zero
    lea rdi, [sector_buf + r8]
    mov ecx, 512
    sub ecx, r8d
    xor al, al
    cld
    rep stosb
.no_zero:
    xor r9d, r9d
.cp_name:
    cmp r9d, 11
    jae .name_done
    mov al, [fat_namebuf + r9]
    mov [sector_buf + r8 + r9], al
    inc r9d
    jmp .cp_name
.name_done:
    mov al, [fat_tmp_attr]
    mov [sector_buf + r8 + 11], al
    mov eax, [fat_tmp_start]
    mov [sector_buf + r8 + 26], ax
    mov eax, [fat_tmp_size]
    mov [sector_buf + r8 + 28], eax
    mov eax, [fat_free_lba]
    lea rdi, [sector_buf]
    call ata_write_sector
    jc .fail
    clc
    jmp .out
.fail:
    stc
.out:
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
;  ; ---------------------------------------------------------------------------
;  ; ---------------------------------------------------------------------------
;  fat_resolve_parent:rsi = 路径 → CF=0: eax=父目录首簇(0=根), 叶子名在 fat_path_b
;  支持任意层级:A/B/C/FILE.TXT(逐段 fat_find_in_dir 下钻)。
;  注意:fat_find_in_dir 会改写调用者寄存器,路径游标/当前目录放在
;  fat_rp_cur / fat_rp_dir 内存里跨调用保存。
; ---------------------------------------------------------------------------
fat_resolve_parent:
    push rsi
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    mov [fat_rp_cur], rsi
    mov dword [fat_rp_dir], 0       ; 根目录
.comp_loop:
    mov r8, [fat_rp_cur]
.skip_slash:
    cmp byte [r8], '/'
    jne .no_lead
    inc r8
    mov [fat_rp_cur], r8
    jmp .skip_slash
.no_lead:
    cmp byte [r8], 0
    je .fail
    lea rdi, [fat_path_a]
    xor ecx, ecx
.copy_comp:
    mov al, [r8]
    test al, al
    jz .last_comp
    cmp al, '/'
    je .more_comp
    cmp ecx, 12
    jae .fail                       ; 组件太长(8.3 上限)
    mov [rdi + rcx], al
    inc rcx
    inc r8
    jmp .copy_comp
.more_comp:
    mov byte [rdi + rcx], 0
    inc r8
    mov [fat_rp_cur], r8
    mov eax, [fat_rp_dir]
    lea rsi, [fat_path_a]
    call fat_find_in_dir
    jc .fail
    mov al, [fat_lookup_attr]
    test al, 0x10
    jz .fail
    mov eax, [fat_found_clus]
    mov [fat_rp_dir], eax
    jmp .comp_loop
.last_comp:
    mov byte [rdi + rcx], 0
    lea rsi, [fat_path_a]
    lea rdi, [fat_path_b]
    xor ecx, ecx
.copy_leaf:
    mov al, [rsi + rcx]
    mov [rdi + rcx], al
    inc ecx
    test al, al
    jnz .copy_leaf
    mov eax, [fat_rp_dir]
    clc
    jmp .out
.fail:
    stc
.out:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    pop rsi
    ret

; ---------------------------------------------------------------------------
;  fat_read_file:rsi=路径,rdi=缓冲,ecx=上限 → CF=0 时 eax=字节数;CF=1 失败
; ---------------------------------------------------------------------------
fat_read_file_u:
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
    mov [fat_tmp_data], rdi
    mov [fat_tmp_len], ecx
    call fat_lookup
    jc .fail
    mov al, [fat_lookup_attr]
    test al, 0x10
    jnz .fail
    mov ebx, [fat_found_clus]
    mov ebp, edx
    cmp ebp, [fat_tmp_len]
    jbe .len_ok
    mov ebp, [fat_tmp_len]
.len_ok:
    xor r10d, r10d
    cmp dword [fat_found_clus], 0
    je .done
.read_cluster:
    cmp ebx, 0xFFFF
    jae .done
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
    cmp r10d, ebp
    jae .done
    mov eax, r11d
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .fail
    mov ecx, 512
    mov eax, ebp
    sub eax, r10d
    cmp ecx, eax
    jbe .copy_ok
    mov ecx, eax
.copy_ok:
    mov edx, ecx
    lea rsi, [sector_buf]
    mov rdi, [fat_tmp_data]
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
.done:
    mov eax, r10d
    clc
    jmp .out
.fail:
    stc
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
    ret

; ---------------------------------------------------------------------------
;  fat_write_file:rsi=路径,rdi=数据,ecx=长度 → CF=0 成功
; ---------------------------------------------------------------------------
fat_write_file_u:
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
    mov [fat_tmp_data], rdi
    mov [fat_tmp_len], ecx
    mov [fat_tmp_raw], rsi
    call fat_resolve_parent
    jc .fail
    mov [fat_tmp_dir], eax
    ; ---- 已存在? ----
    lea rsi, [fat_path_b]
    mov eax, [fat_tmp_dir]
    call fat_find_in_dir
    jc .create_new
    mov al, [fat_lookup_attr]
    test al, 0x10
    jnz .fail
    mov eax, [fat_found_lba]
    mov [fat_tmp_entry_lba], eax
    mov eax, [fat_found_off]
    mov [fat_tmp_entry_off], eax
    mov eax, [fat_found_clus]
    test eax, eax
    jz .write_data
    call fat_free_chain
    jmp .write_data
.create_new:
    mov eax, [fat_tmp_dir]
    call fat_dir_find_free
    jc .fail
    mov eax, [fat_free_lba]
    mov [fat_tmp_entry_lba], eax
    mov eax, [fat_free_off]
    mov [fat_tmp_entry_off], eax
    lea rsi, [fat_path_b]
    mov eax, [fat_tmp_dir]
    mov dl, 0x20
    xor ebx, ebx
    xor ebp, ebp
    call fat_add_entry
    jc .fail
.write_data:
    mov dword [fat_tmp_first], 0
    mov ecx, [fat_tmp_len]
    test ecx, ecx
    jz .patch_entry
    ; ---- 第一簇 ----
    call fat_alloc_cluster
    cmp eax, 0xFFFF
    je .fail
    mov [fat_tmp_first], eax
    mov ebx, eax
    mov r9d, [fat_tmp_len]
    mov rsi, [fat_tmp_data]
.cluster_loop:
    mov eax, ebx
    sub eax, 2
    movzx ecx, byte [fat_sec_per_clus]
    imul eax, ecx
    add eax, [fat_data_lba]
    mov [fat_tmp_lba], eax
    movzx r10d, byte [fat_sec_per_clus]
.sector_loop:
    test r10d, r10d
    jz .next_cluster
    lea rdi, [sector_buf]
    mov ecx, 128
    xor eax, eax
    cld
    rep stosd
    test r9d, r9d
    jz .flush_sector
    mov ecx, r9d
    cmp ecx, 512
    jbe .cnt_ok
    mov ecx, 512
.cnt_ok:
    mov edx, ecx
    lea rdi, [sector_buf]
    cld
    rep movsb
    sub r9d, edx
.flush_sector:
    mov eax, [fat_tmp_lba]
    lea rdi, [sector_buf]
    call ata_write_sector
    jc .fail
    inc dword [fat_tmp_lba]
    dec r10d
    jmp .sector_loop
.next_cluster:
    test r9d, r9d
    jz .patch_entry
    call fat_alloc_cluster
    cmp eax, 0xFFFF
    je .fail
    mov edx, eax
    push rdx
    mov eax, ebx
    call fat_set_entry
    pop rdx
    mov ebx, edx
    jmp .cluster_loop
.patch_entry:
    mov eax, [fat_tmp_entry_lba]
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .fail
    mov ecx, [fat_tmp_entry_off]
    mov eax, [fat_tmp_first]
    mov [sector_buf + rcx + 26], ax
    mov eax, [fat_tmp_len]
    mov [sector_buf + rcx + 28], eax
    mov eax, [fat_tmp_entry_lba]
    lea rdi, [sector_buf]
    call ata_write_sector
    jc .fail
    clc
    jmp .out
.fail:
    stc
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

; ---------------------------------------------------------------------------
;  fat_delete_file:rsi=路径 → 删除文件(目录用 fat_rmdir)
; ---------------------------------------------------------------------------
fat_delete_file_u:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    mov [fat_tmp_raw], rsi
    call fat_resolve_parent
    jc .fail
    mov [fat_tmp_dir], eax
    lea rsi, [fat_path_b]
    mov eax, [fat_tmp_dir]
    call fat_find_in_dir
    jc .fail
    mov al, [fat_lookup_attr]
    test al, 0x10
    jnz .fail
    mov eax, [fat_found_clus]
    test eax, eax
    jz .mark
    call fat_free_chain
.mark:
    mov eax, [fat_found_lba]
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .fail
    mov ecx, [fat_found_off]
    mov byte [sector_buf + rcx], 0xE5
    mov eax, [fat_found_lba]
    lea rdi, [sector_buf]
    call ata_write_sector
    jc .fail
    clc
    jmp .out
.fail:
    stc
.out:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  fat_dir_empty:eax=目录首簇 → CF=0 空目录 / CF=1 非空或出错
; ---------------------------------------------------------------------------
fat_dir_empty_u:
    push rax
    push rbx
    push rcx
    push rdx
    push rdi
    push r8
    push r9
    mov ebx, eax
.cluster_loop:
    cmp ebx, 0xFFFF
    jae .empty
    mov eax, ebx
    sub eax, 2
    movzx ecx, byte [fat_sec_per_clus]
    imul eax, ecx
    add eax, [fat_data_lba]
    mov r8d, eax
    movzx r9d, byte [fat_sec_per_clus]
.sector_loop:
    test r9d, r9d
    jz .next_cluster
    mov eax, r8d
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .not_empty
    xor ecx, ecx
.entry:
    cmp ecx, 512
    jae .next_sector
    mov al, [sector_buf + rcx]
    test al, al
    jz .empty
    cmp al, 0xE5
    je .next
    cmp al, '.'
    je .next
    mov dl, [sector_buf + rcx + 11]
    mov al, dl
    and al, 0x3F
    cmp al, 0x0F
    je .next
    test dl, 0x08
    jnz .next
    jmp .not_empty
.next:
    add ecx, 32
    jmp .entry
.next_sector:
    inc r8d
    dec r9d
    jmp .sector_loop
.next_cluster:
    mov eax, ebx
    call fat_next_cluster
    mov ebx, eax
    jmp .cluster_loop
.empty:
    clc
    jmp .out
.not_empty:
    stc
.out:
    pop r9
    pop r8
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  fat_mkdir:rsi=路径 → 建目录(带 . / .. 项)
; ---------------------------------------------------------------------------
fat_mkdir_u:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push rbp
    push r8
    push r9
    mov [fat_tmp_raw], rsi
    call fat_resolve_parent
    jc .fail
    mov [fat_tmp_dir], eax
    lea rsi, [fat_path_b]
    mov eax, [fat_tmp_dir]
    call fat_find_in_dir
    jnc .fail
    call fat_alloc_cluster
    cmp eax, 0xFFFF
    je .fail
    mov [fat_tmp_first], eax
    mov ebx, eax
    call fat_zero_cluster
    ; ---- 写 "." / ".." 项 ----
    mov eax, ebx
    sub eax, 2
    movzx ecx, byte [fat_sec_per_clus]
    imul eax, ecx
    add eax, [fat_data_lba]
    mov [fat_tmp_lba], eax
    lea rdi, [sector_buf]
    mov ecx, 128
    xor eax, eax
    cld
    rep stosd
    mov byte [sector_buf + 0], '.'
    mov ecx, 1
.dot1:
    cmp ecx, 11
    jae .dot1_done
    mov byte [sector_buf + rcx], ' '
    inc ecx
    jmp .dot1
.dot1_done:
    mov byte [sector_buf + 11], 0x10
    mov eax, [fat_tmp_first]
    mov [sector_buf + 26], ax
    mov byte [sector_buf + 32], '.'
    mov byte [sector_buf + 33], '.'
    mov ecx, 2
.dot2:
    cmp ecx, 11
    jae .dot2_done
    mov byte [sector_buf + 32 + rcx], ' '
    inc ecx
    jmp .dot2
.dot2_done:
    mov byte [sector_buf + 32 + 11], 0x10
    mov eax, [fat_tmp_dir]
    mov [sector_buf + 32 + 26], ax
    mov eax, [fat_tmp_lba]
    lea rdi, [sector_buf]
    call ata_write_sector
    jc .fail
    ; ---- 父目录项 ----
    lea rsi, [fat_path_b]
    mov eax, [fat_tmp_dir]
    mov dl, 0x10
    mov ebx, [fat_tmp_first]
    xor ebp, ebp
    call fat_add_entry
    jc .fail
    clc
    jmp .out
.fail:
    stc
.out:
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

; ---------------------------------------------------------------------------
;  fat_rmdir:rsi=路径 → 删除空目录
; ---------------------------------------------------------------------------
fat_rmdir_u:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    mov [fat_tmp_raw], rsi
    call fat_resolve_parent
    jc .fail
    mov [fat_tmp_dir], eax
    lea rsi, [fat_path_b]
    mov eax, [fat_tmp_dir]
    call fat_find_in_dir
    jc .fail
    mov al, [fat_lookup_attr]
    test al, 0x10
    jz .fail
    mov eax, [fat_found_clus]
    test eax, eax
    jz .fail
    call fat_dir_empty_u
    jc .fail
    mov eax, [fat_found_clus]
    call fat_free_chain
    mov eax, [fat_found_lba]
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .fail
    mov ecx, [fat_found_off]
    mov byte [sector_buf + rcx], 0xE5
    mov eax, [fat_found_lba]
    lea rdi, [sector_buf]
    call ata_write_sector
    jc .fail
    clc
    jmp .out
.fail:
    stc
.out:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  对外 FAT 修改入口:统一套 fs_lock(见 fat.asm 的 FAT_LOCK_WRAP)
; ---------------------------------------------------------------------------
FAT_LOCK_WRAP fat_read_file, fat_read_file_u
FAT_LOCK_WRAP fat_write_file, fat_write_file_u
FAT_LOCK_WRAP fat_delete_file, fat_delete_file_u
FAT_LOCK_WRAP fat_dir_empty, fat_dir_empty_u
FAT_LOCK_WRAP fat_mkdir, fat_mkdir_u
FAT_LOCK_WRAP fat_rmdir, fat_rmdir_u
