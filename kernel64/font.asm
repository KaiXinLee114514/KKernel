; ============================================================================
;  KKernel x86-64 — Unifont CJK 字库加载(中文显示的地基)
;
;  32 位内核启动时把磁盘上的完整 Unifont 读进内存(kernel/fontdisk.asm);
;  64 位内核同样处理 —— K64.BIN 有 128 KiB 上限,1.8 MB 的 4.2 万字库不可能
;  编进去,只能在启动时读:
;
;      LBA 2047    描述块:'JFD1' + 字库 LBA(u32@4) + 扇区数(u32@8) + 字节数(u32@12)
;      LBA 2048 起 字库本体,KKF0 格式
;
;  读进 FONT_MEM(0x03200000):32 位侧把 0-124 MiB 恒等映射好了,而长模式要求
;  ≥64 MiB RAM,这个地址稳。读不成也没关系:font_ok=0,控制台退化成纯 ASCII。
; ============================================================================

FONT_DESC_LBA    equ 2047
FONT_MEM         equ 0x03200000
FONT_MAX_SECTORS equ (2 * 1024 * 1024 / 512)    ; 字库上限 2 MiB

; ---------------------------------------------------------------------------
;  font_load:从启动盘读完整字库。置 font_ok / font_base / font_count。
;  失败不拦启动(返回后 font_ok=0,中文画成 '?')。
; ---------------------------------------------------------------------------
font_load:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    mov byte [font_ok], 0
    mov qword [font_base], 0
    mov dword [font_count], 0

    ; ---- 1) 读描述块 ----
    mov eax, FONT_DESC_LBA
    lea rdi, [sector_buf]
    call ata_read_sector
    jc .fail
    lea rsi, [sector_buf]
    cmp dword [rsi], 0x3144464A         ; 'JFD1'
    jne .fail
    mov ebx, [rsi + 4]                  ; 字库起始 LBA
    mov ecx, [rsi + 8]                  ; 扇区数
    test ecx, ecx
    jz .fail
    cmp ecx, FONT_MAX_SECTORS
    ja .fail

    ; ---- 2) 一个扇区一个扇区地搬(PIO 单扇区,VBox 上多扇区不可靠) ----
    mov edi, FONT_MEM
.read_loop:
    mov eax, ebx
    call ata_read_sector
    jc .fail
    add rdi, 512
    inc ebx
    dec ecx
    jnz .read_loop

    ; ---- 3) 校验 KKF0 头 ----
    mov rsi, FONT_MEM
    cmp dword [rsi], 0x30464B4B         ; 'KKF0'
    jne .fail
    mov eax, [rsi + 8]                  ; 字形数
    mov [font_count], eax
    mov qword [font_base], FONT_MEM
    mov byte [font_ok], 1
    jmp .done
.fail:
    mov byte [font_ok], 0
    mov qword [font_base], 0
.done:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; ---------------------------------------------------------------------------
;  font_glyph:eax = Unicode 码位 → eax = 点阵地址(0=没找到),ecx = 宽(8/16)
;  表按码位升序,二分查找;表项 12 字节:cp u32 / w u8 / h u8 / pad u16 / off u32
;  (KKF0 格式见 font/README.md)
; ---------------------------------------------------------------------------
font_glyph:
    push rbx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    mov r8d, eax                        ; 想要的码位
    cmp byte [font_ok], 0
    je .miss
    mov rbx, [font_base]
    mov r9d, [rbx + 8]                  ; 字形数
    xor ecx, ecx                        ; lo
    mov edx, r9d                        ; hi(不含)
.find:
    cmp ecx, edx
    jae .miss
    mov eax, edx
    sub eax, ecx
    shr eax, 1
    add eax, ecx                        ; mid
    mov edi, eax
    imul edi, 12
    lea rsi, [rbx + 16]
    add rsi, rdi                        ; → 表项
    mov r11d, [rsi]                     ; 该项码位
    cmp r11d, r8d
    je .hit
    jb .right
    mov edx, eax                        ; 往左半区找
    jmp .find
.right:
    lea ecx, [eax + 1]
    jmp .find
.hit:
    movzx ecx, byte [rsi + 4]           ; 宽(只有 8 和 16)
    cmp ecx, 8
    jb .miss
    cmp ecx, 16
    ja .miss
    mov eax, [rsi + 8]                  ; 点阵偏移(相对数据区)
    mov edx, [rbx + 12]                 ; 数据区偏移
    add eax, edx
    add rax, rbx                        ; 绝对地址
    jmp .out
.miss:
    xor eax, eax
    xor ecx, ecx
.out:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rbx
    ret
