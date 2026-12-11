; ============================================================================
;  KKernel x86-64 — ATA(IDE)PIO 驱动(只读,单扇区)
;
;  和 32 位侧 kernel/ata.asm 同一套端口/时序,但:
;    · LBA28、主盘、只读(命令 0x20 READ SECTORS)
;    · **一次只读一个扇区** —— VirtualBox 的 PIO 多扇区实现不可靠
;      (见 docs/known-issues.md 第 2 条:多扇区命令会卡在某个扇区上等
;      不到 DRQ,驱动器还挂着没传完的数据,下一次读就把旧数据当新数据),
;      64 位这边一开始就按"笨但正确"的单扇区来。
; ============================================================================

ATA_DATA    equ 0x1F0
ATA_SECCNT  equ 0x1F2
ATA_LBA_LO  equ 0x1F3
ATA_LBA_MID equ 0x1F4
ATA_LBA_HI  equ 0x1F5
ATA_DRIVE   equ 0x1F6
ATA_STATUS  equ 0x1F7
ATA_CMD     equ 0x1F7

ATA_SR_BSY  equ 0x80                    ; 忙
ATA_SR_DRQ  equ 0x08                    ; 数据就绪
ATA_SR_ERR  equ 0x01                    ; 出错

ATA_TIMEOUT equ 0x000FFFFF

; ---------------------------------------------------------------------------
;  ata_delay400:约 400ns(读四次状态口)
; ---------------------------------------------------------------------------
ata_delay400:
    push rax
    push rdx
    mov dx, ATA_STATUS
    in  al, dx
    in  al, dx
    in  al, dx
    in  al, dx
    pop rdx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  ata_wait_ready:等 BSY 清;CF=1 = 超时
; ---------------------------------------------------------------------------
ata_wait_ready:
    push rax
    push rcx
    push rdx
    mov ecx, ATA_TIMEOUT
.loop:
    mov dx, ATA_STATUS
    in  al, dx
    test al, ATA_SR_BSY
    jz .ok
    loop .loop
    pop rdx
    pop rcx
    pop rax
    stc
    ret
.ok:
    pop rdx
    pop rcx
    pop rax
    clc
    ret

; ---------------------------------------------------------------------------
;  ata_wait_drq:等 DRQ;顺带查 ERR。CF=1 = 出错/超时
; ---------------------------------------------------------------------------
ata_wait_drq:
    push rax
    push rcx
    push rdx
    mov ecx, ATA_TIMEOUT
.loop:
    mov dx, ATA_STATUS
    in  al, dx
    test al, ATA_SR_ERR
    jnz .fail
    test al, ATA_SR_DRQ
    jnz .ok
    loop .loop
.fail:
    pop rdx
    pop rcx
    pop rax
    stc
    ret
.ok:
    pop rdx
    pop rcx
    pop rax
    clc
    ret

; ---------------------------------------------------------------------------
;  ata_read_sector:eax = LBA28,rdi = 512 字节目标缓冲区
;  返回 CF=0 成功 / CF=1 失败;除标志位外寄存器全保留。
; ---------------------------------------------------------------------------
ata_read_sector:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    mov ebx, eax                        ; 保存 LBA

    call ata_delay400
    call ata_wait_ready
    jc .fail

    ; ---- 选盘 + LBA 高 4 位(0xE0 = 主盘 LBA 模式)----
    mov dx, ATA_DRIVE
    mov eax, ebx
    shr eax, 24
    and al, 0x0F
    or  al, 0xE0
    out dx, al
    call ata_delay400

    ; ---- 扇区数 = 1 ----
    mov dx, ATA_SECCNT
    mov al, 1
    out dx, al

    ; ---- LBA 低 / 中 / 高 ----
    mov dx, ATA_LBA_LO
    mov eax, ebx
    out dx, al
    mov dx, ATA_LBA_MID
    mov eax, ebx
    shr eax, 8
    out dx, al
    mov dx, ATA_LBA_HI
    mov eax, ebx
    shr eax, 16
    out dx, al

    ; ---- 命令:READ SECTORS ----
    mov dx, ATA_CMD
    mov al, 0x20
    out dx, al

    call ata_delay400
    call ata_wait_drq
    jc .fail

    ; ---- 从数据口搬 256 个 16 位 = 512 字节 ----
    mov rcx, 256
    mov dx, ATA_DATA
    cld
    rep insw                            ; 目标 = rdi(已保存,结束后恢复)

    call ata_delay400
    call ata_wait_ready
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
;  ata_write_sector:eax = LBA28,rdi = 512 字节源缓冲区
;  返回 CF=0 成功 / CF=1 失败;除标志位外寄存器全保留。
;  (0x30 WRITE SECTORS;多扇区不用,理由同顶部注释)
; ---------------------------------------------------------------------------
ata_write_sector:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    mov ebx, eax                        ; 保存 LBA

    call ata_delay400
    call ata_wait_ready
    jc .fail

    mov dx, ATA_DRIVE
    mov eax, ebx
    shr eax, 24
    and al, 0x0F
    or  al, 0xE0
    out dx, al
    call ata_delay400

    mov dx, ATA_SECCNT
    mov al, 1
    out dx, al

    mov dx, ATA_LBA_LO
    mov eax, ebx
    out dx, al
    mov dx, ATA_LBA_MID
    mov eax, ebx
    shr eax, 8
    out dx, al
    mov dx, ATA_LBA_HI
    mov eax, ebx
    shr eax, 16
    out dx, al

    mov dx, ATA_CMD
    mov al, 0x30                        ; WRITE SECTORS
    out dx, al

    call ata_delay400
    call ata_wait_drq
    jc .fail

    mov rsi, rdi                        ; 源缓冲
    mov rcx, 256
    mov dx, ATA_DATA
    cld
    rep outsw

    call ata_delay400
    call ata_wait_ready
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
