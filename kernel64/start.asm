; ============================================================================
;  KKernel x86-64 — 64 位内核入口(K64.BIN,由 32 位内核加载到物理 0x03010000)
;
;  32 位内核的 start64 命令会:
;    1) 检查 CPUID 支持长模式(PAE + LM)
;    2) 把 BIN/K64.BIN 读进物理 0x03010000(最多 128 KiB)
;    3) 在 0x0300F000 填一张 boot_info(magic 'K64I')
;    4) 在 0x03000000 建 PML4/PDPT/PD(0-1GiB 2MiB 大页 + 0xC0000000-0xFFFFFFFF 覆盖 LFB)
;    5) 打开 PAE / EFER.LME / CR0.PG,远跳到 0x03010000
;
;  这是**单向**旅程:64 位内核不再回 32 位(MVP 不做 start32)。
;  32 位内核的实时状态(进程/文件系统/shell)都不会带过来 —— 64 位内核
;  是另一个"从零开始"的小系统,只是借用了 VBE 帧缓冲和 E820 信息。
;
;  本文件按 [ORG 0x03010000] 平铺,构建产物就是可以直接跳进来执行的镜像。
; ============================================================================

[BITS 64]
[ORG 0x03010000]

BOOT_INFO64 equ 0x0300F000      ; 32 位侧填的 boot_info
K64I_MAGIC  equ 0x4934364B      ; 'K64I'(小端)
FILE_MAX    equ 262144          ; 大文件缓冲/单个文件上限(256 KiB,放 .bss 不占 K64.BIN)

; ---- per-CPU 块(8 项 × 128 字节,放 smp.asm 的 .bss;GS 基址指向本核项)----
PERCPU_MAX     equ 8
PERCPU_SHIFT   equ 7                 ; 128 = 1 << 7
PERCPU_SIZE    equ 128
PERCPU_INDEX   equ 0                 ; qword: per-CPU 索引
PERCPU_LAPIC   equ 8                 ; qword: LAPIC ID
PERCPU_STACK   equ 16                ; qword: 栈顶指针
PERCPU_TICKS   equ 24                ; qword: 本核定时器 tick
PERCPU_CUR     equ 32                ; qword: 当前线程 TCB 指针
PERCPU_ONLINE  equ 40                ; qword: 1=在线
PERCPU_SELF    equ 48                ; qword: 本块线性地址
PERCPU_TSS     equ 56                ; qword: 本核 TSS 指针
PERCPU_KSTACK  equ 64                ; qword: 本核当前线程内核栈顶
PERCPU_URSP    equ 72                ; qword: syscall 保存的用户 rsp
PERCPU_RESCHED equ 80                ; qword: 收到 resched IPI 标志
PERCPU_IDLE    equ 88                ; qword: 空闲计数(统计用)
PERCPU_IPIS    equ 96                ; qword: 收到的 resched IPI 数

; 颜色(BGR0 32bpp:0x00RRGGBB)
CON_COLOR_WHITE equ 0x00FFFFFF
CON_COLOR_GREEN equ 0x0000FF00
CON_COLOR_RED   equ 0x00FF0000

; ---------------------------------------------------------------------------
;  入口:重新装 GDT、校验 boot_info、初始化、进 shell
; ---------------------------------------------------------------------------
k64_entry:
    cli
    ; ---- 用 64 位 GDT 重载 CS(32 位侧跳过来时用的还是那边的 GDT)----
    lgdt [k64_gdt_desc]
    push qword 0x08
    mov rax, k64_cs_ok
    push rax
    retfq

k64_cs_ok:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax

    ; ---- 校验 boot_info ----
    mov rbx, BOOT_INFO64
    mov eax, [rbx]
    cmp eax, K64I_MAGIC
    jne k64_bad_magic

    ; ---- 换自己的栈(32 位侧在 boot_info+48 填的 64 位栈顶)----
    mov rsp, [rbx + 48]
    xor rbp, rbp

    ; ---- 把 boot_info 抄进本地变量 ----
    mov eax, [rbx + 4]
    mov [lfb_phys], eax
    mov eax, [rbx + 8]
    mov [lfb_pitch], eax
    mov eax, [rbx + 12]
    mov [lfb_width], eax
    mov eax, [rbx + 16]
    mov [lfb_height], eax
    mov eax, [rbx + 20]
    mov [lfb_bpp], eax
    mov eax, [rbx + 28]
    mov [e820_count], eax
    mov eax, [rbx + 32]
    mov [ram_top], eax
    mov eax, [rbx + 36]
    mov [k64_phys], eax
    mov eax, [rbx + 40]
    mov [k64_size], eax

    ; ---- 控制台 ----
    call con_init

    ; ---- 中文字库:从启动盘读完整 Unifont(读不到就只显示 ASCII)----
    call font_load
    mov dword [con_fg], CON_COLOR_GREEN
    cmp byte [font_ok], 0
    je .font_ascii
    lea rsi, [msg_font_ok]
    call con_print
    mov eax, [font_count]
    call con_print_dec32
    lea rsi, [msg_font_glyphs]
    call con_print
    jmp .font_done
.font_ascii:
    lea rsi, [msg_font_ascii]
    call con_print
.font_done:
    mov dword [con_fg], CON_COLOR_WHITE
    lea rsi, [msg_zh_demo]
    call con_print

    ; ---- 中断 / 定时器 / 键盘 ----
    call idt_init
    call pic_remap
    call pit_init
    call kbd_drain
    call sched_init
    call ksc_init

    ; ---- 横幅 ----
    mov dword [con_fg], CON_COLOR_GREEN
    lea rsi, [msg_banner]
    call con_print
    call con_show_bootinfo

    ; ---- FAT16 只读(ls / cat)----
    call fat_init
    jc .fat_fail
    mov dword [con_fg], CON_COLOR_GREEN
    lea rsi, [msg_fat_ok]
    call con_print
    mov eax, [fat_root_lba]
    call con_print_hex32
    lea rsi, [msg_fat_data]
    call con_print
    mov eax, [fat_data_lba]
    call con_print_hex32
    call con_newline
    jmp .fat_done
.fat_fail:
    mov dword [con_fg], CON_COLOR_RED
    lea rsi, [msg_fat_fail]
    call con_print
    mov dword [con_fg], CON_COLOR_WHITE
.fat_done:
    mov dword [con_fg], CON_COLOR_WHITE

    call ime_init
    call smp_init
    sti
    jmp shell_main

k64_bad_magic:
    mov dword [con_fg], CON_COLOR_RED
    lea rsi, [msg_bad_magic]
    call con_print
.hang:
    cli
    hlt
    jmp .hang

; ---------------------------------------------------------------------------
;  各模块
; ---------------------------------------------------------------------------
%include "kernel64/console.asm"
%include "kernel64/idt.asm"
%include "kernel64/sched.asm"
%include "kernel64/ksc.asm"
%include "kernel64/ata.asm"
%include "kernel64/font.asm"
%include "kernel64/fat.asm"
%include "kernel64/fatwrite.asm"
%include "kernel64/shell.asm"
%include "kernel64/fatcmd.asm"
%include "kernel64/ime.asm"
%include "kernel64/vi.asm"
%include "kernel64/gui.asm"
%include "kernel64/smp.asm"

; ===========================================================================
;  数据
; ===========================================================================
align 16
; ---- 64 位 GDT:0x08 内核代码 / 0x10 内核数据 / 0x18 用户数据(DPL3)
;      / 0x20 用户代码(DPL3) / 0x28 起每核一个 TSS 描述符(8 核 × 16 字节,
;      运行时由 sched.asm 填) ----
k64_gdt:
    dq 0x0000000000000000
    dq 0x00AF9A000000FFFF
    dq 0x00CF92000000FFFF
    dq 0x00CFF2000000FFFF
    dq 0x00AFFA000000FFFF
    times 16 dq 0
k64_gdt_end:
k64_gdt_desc:
    dw k64_gdt_end - k64_gdt - 1
    dq k64_gdt

; ---- boot_info 抄来的信息 ----
lfb_phys    dd 0
lfb_pitch   dd 0
lfb_width   dd 0
lfb_height  dd 0
lfb_bpp     dd 0
e820_count  dd 0
ram_top     dd 0
k64_phys    dd 0
k64_size    dd 0

; ---- 控制台状态 ----
con_cols    dd 0
con_rows    dd 0
con_row     dd 0
con_col     dd 0
con_fg      dd 0x00FFFFFF
con_num_buf times 32 db 0
con_hex_buf times 12 db 0
con_hexdigits db '0123456789ABCDEF'
con_utf8_rem dd 0
con_utf8_cp  dd 0
con_last_wide dd 0

; ---- Unifont(启动时从盘上读进来的完整字库) ----
font_ok     db 0
align 8
font_base   dq 0
font_count  dd 0

; ---- IDT ----
align 16
idt_table:
    times 256 * 16 db 0
idt_desc:
    dw 256 * 16 - 1
    dq idt_table

; ---- 键盘 ----
kbd_buf     times 256 dw 0
kbd_head    dd 0
kbd_tail    dd 0
kbd_shift   db 0
kbd_skip    db 0
kbd_ext     db 0
kbd_shift_down db 0
kbd_shift_used db 0
align 8
ticks       dq 0

; ---- FAT16(只读)状态 ----
fat_ok          db 0
fat_sec_per_clus db 0
fat_reserved    dw 0
fat_num_fats    db 0
fat_root_entries dw 0
fat_size        dw 0
fat_root_lba    dd 0
fat_data_lba    dd 0
fat_buf_len     dd 0
fat_lookup_attr db 0
fat_cur_name    dq 0
fat_scan_dir    dd 0
fat_found_clus  dd 0
fat_found_size  dd 0
; ---- FAT16 读写扩展状态 ----
fat_fat_lba     dd 0
fat_found_lba   dd 0
fat_found_off   dd 0
fat_free_lba    dd 0
fat_free_off    dd 0
fat_free_marker db 0
fat_tmp_attr    db 0
fat_tmp_start   dd 0
fat_tmp_size    dd 0
fat_tmp_dir     dd 0
fat_tmp_data    dq 0
fat_tmp_len     dd 0
fat_tmp_raw     dq 0
fat_tmp_first   dd 0
fat_tmp_lba     dd 0
fat_tmp_entry_lba dd 0
fat_tmp_entry_off dd 0
fat_cmd_name    times 13 db 0
fat_cmd_name2   times 13 db 0
fat_cmd_text    dq 0
fat_cmd_len     dd 0
rtc_sec         db 0
rtc_min         db 0
rtc_hour        db 0
rtc_day         db 0
rtc_mon         db 0
rtc_year        db 0
rtc_cent        db 0
fat_path_a      times 13 db 0
fat_path_b      times 13 db 0
fat_rp_cur      dq 0            ; fat_resolve_parent 路径游标
fat_rp_dir      dd 0            ; fat_resolve_parent 当前目录首簇
; ---- FAT16(只读)缓冲区:一个当前扇区 + FAT 表副本 + 文件内容 ----
align 16
sector_buf      times 512 db 0
align 16
fat_buf         times 16384 db 0
fat_namebuf     times 11 db ' '

; ---- shell ----
sh_line     times 256 db 0
sh_len      dd 0
vendor_buf  times 16 db 0

; ---- 扫描码映射(set 1;0 = 忽略)----
kb_map_lower:
    db 0, 27, '1','2','3','4','5','6','7','8','9','0','-','=',8,9   ; 00-0F
    db 'q','w','e','r','t','y','u','i','o','p','[',']',10,0        ; 10-1D
    db 'a','s','d','f','g','h','j','k','l',';',0x27,'`'           ; 1E-29
    db 0,'\','z','x','c','v','b','n','m',',','.','/'               ; 2A-35
    db 0,'*',0,' '                                                 ; 36-39
    times 0x80 - 0x3A db 0
; ---- 扩展键映射(E0 前缀之后的扫描码 → 0x100+ 键码)----
kb_ext_map:
    times 0x1C db 0
    db 13                                ; 1C 小键盘回车
    times 0x47 - 0x1D db 0
    db 5                                 ; 47 Home(键码 0x105)
    db 1                                 ; 48 Up(0x101)
    db 8                                 ; 49 PgUp(0x108)
    db 0                                 ; 4A
    db 3                                 ; 4B Left(0x103)
    db 0                                 ; 4C
    db 4                                 ; 4D Right(0x104)
    db 0                                 ; 4E
    db 6                                 ; 4F End(0x106)
    db 2                                 ; 50 Down(0x102)
    db 9                                 ; 51 PgDn(0x109)
    db 0                                 ; 52
    db 7                                 ; 53 Del(0x107)
    times 0x80 - 0x54 db 0
kb_map_shift:
    db 0, 27, '!','@','#','$','%','^','&','*','(',')','_','+',8,9   ; 00-0F
    db 'Q','W','E','R','T','Y','U','I','O','P','{','}',10,0        ; 10-1D
    db 'A','S','D','F','G','H','J','K','L',':','"','~'             ; 1E-29
    db 0,'|','Z','X','C','V','B','N','M','<','>','?'               ; 2A-35
    db 0,'*',0,' '                                                 ; 36-39
    times 0x80 - 0x3A db 0

; ---- 消息 ----
msg_banner    db 'KKernel x86-64', 10, 'long mode: enabled', 10, 0
msg_font_ok   db 'font: VGA437 8x16 (ASCII) + Unifont, glyphs=', 0
msg_font_glyphs db ' (from disk)', 10, 0
msg_font_ascii db 'font: VGA437 8x16 only (no CJK font on disk)', 10, 0
msg_zh_demo   db '中文显示: 你好,世界!', 10, 0
msg_bad_magic db 'k64: bad boot_info magic', 10, 0
msg_prompt    db 'k64> ', 0
msg_unknown   db 'unknown command: ', 0
msg_ticks     db 'ticks: ', 0
msg_reboot    db 'reboot: byebye', 10, 0
msg_help      db 'k64 commands:', 10,
              db '  help   - this message', 10,
              db '  info   - CPU / paging / memory / LFB info', 10,
              db '  echo   - echo <text>', 10,
              db '  clear  - clear the screen', 10,
              db '  ticks  - PIT tick count (100 Hz)', 10,
              db '  ls     - list root directory (FAT16)', 10,
              db '  cat F  - print file F (8.3 name, e.g. cat README.TXT)', 10,
              db '  write F T - write text T to file F (creates/replaces)', 10,
              db '  touch F   - create an empty file', 10,
              db '  mkdir D   - create a directory (one level)', 10,
              db '  rm F      - delete a file', 10,
              db '  rmdir D   - delete an empty directory', 10,
              db '  cp S D    - copy file S to D', 10,
              db '  date      - read CMOS RTC clock', 10,
              db '  mt        - multithreading demo (yield/sleep/block)', 10,
              db '  ring3     - enter ring3 user mode via syscall (R 3 . G)', 10,
              db '  vi F      - VI-like editor (Shift toggles pinyin IME)', 10,
              db '  gui       - graphical desktop (mouse+windows, Esc exits)', 10,
              db '  smp       - SMP status (online CPUs / APIC IDs)', 10,
              db '  smpmt     - SMP threads demo (2 threads on 2 CPUs)', 10,
              db '  ring3mt   - two ring3 user threads on two CPUs', 10,
              db '  cpu       - current CPU per-CPU block (via GS base)', 10,
              db '  reboot - reboot the machine', 10, 0
msg_fat_ok    db 'FAT16: mounted, root LBA=', 0
msg_fat_data  db ' data LBA=', 0
msg_fat_fail  db 'FAT16: not found (ls/cat disabled)', 10, 0
msg_ls_hdr    db 'ls:', 10, 0
msg_fs_not    db 'fat: filesystem not mounted', 10, 0
msg_notfound  db 'cat: not found: ', 0
msg_is_dir    db 'cat: is a directory: ', 0
msg_truncated db '... (truncated at 32 KiB)', 10, 0
msg_two_spaces db '  ', 0
msg_dir_tag   db '    <DIR>', 0
msg_cat_usage db 'cat: usage: cat <file>  (e.g. cat README.TXT)', 10, 0
msg_info      db 'info:', 10, 0
msg_bi_cpu    db '  CPU: ', 0
msg_bi_cr0    db '  CR0=', 0
msg_bi_cr4    db ' CR4=', 0
msg_bi_efer   db ' EFER=', 0
msg_info_pae  db '  PAE=', 0
msg_info_lme  db ' LME=', 0
msg_bi_ram    db '  RAM: ', 0
msg_bi_mib    db ' MiB, E820 entries: ', 0
msg_bi_e820   db ' E820 entries', 0
msg_bi_lfb    db '  LFB: ', 0
msg_bi_space  db ' ', 0
msg_bi_img    db '  K64: ', 0
msg_bi_size   db ', ', 0
msg_bi_bytes  db ' bytes', 0
msg_info_ticks db '  ticks: ', 0
msg_exc       db 'EXCEPTION #', 0
msg_exc_err   db ' err=', 0
msg_exc_rip   db ' rip=', 0
msg_exc_cs    db ' cs=', 0
msg_exc_stop  db 'kernel stopped.', 10, 0

name_help     db 'help', 0
name_info     db 'info', 0
name_echo     db 'echo', 0
name_clear    db 'clear', 0
name_ticks    db 'ticks', 0
name_reboot   db 'reboot', 0
name_ls       db 'ls', 0
name_cat      db 'cat', 0
name_write    db 'write', 0
name_touch    db 'touch', 0
name_mkdir    db 'mkdir', 0
name_rm       db 'rm', 0
name_rmdir    db 'rmdir', 0
name_cp       db 'cp', 0
name_date     db 'date', 0
name_mt       db 'mt', 0
name_smpmt    db 'smpmt', 0
name_ring3    db 'ring3', 0
name_ring3mt  db 'ring3mt', 0
name_vi       db 'vi', 0
name_gui      db 'gui', 0

; ---- FAT16 写命令消息 ----
msg_write_usage  db 'write: usage: write <file> <text>', 10, 0
msg_write_usage2 db 'write: usage: write <file> <text>', 10, 0
msg_write_ok     db 'write: OK ', 0
msg_touch_usage  db 'touch: usage: touch <file>', 10, 0
msg_touch_usage2 db 'touch: usage: touch <file>', 10, 0
msg_touch_ok     db 'touch: OK ', 0
msg_mkdir_usage  db 'mkdir: usage: mkdir <dir>', 10, 0
msg_mkdir_ok     db 'mkdir: created ', 0
msg_rm_usage     db 'rm: usage: rm <file>', 10, 0
msg_rm_ok        db 'rm: removed ', 0
msg_rmdir_usage  db 'rmdir: usage: rmdir <dir>', 10, 0
msg_rmdir_ok     db 'rmdir: removed ', 0
msg_cp_usage     db 'cp: usage: cp <src> <dst>', 10, 0
msg_cp_ok        db 'cp: ', 0
msg_cp_arrow     db ' -> ', 0
msg_cmd_fail     db 'failed: ', 0
msg_date         db 'date: ', 0
msg_dash         db '-', 0
msg_space        db ' ', 0
msg_colon        db ':', 0

; ---- 8×16 ASCII 字模:经典 VGA437 点阵(从 VGA option ROM 提取)----
; 256 个字符 × 16 字节,ASCII 0x20-0x7E 直接用
align 16
vga437_8x16:
    incbin "kernel64/vga437.bin"

; ---- 大文件缓冲:放 .bss(不写入 K64.BIN,BIN 体积不涨)----
section .bss
align 16
file_buf        resb FILE_MAX
