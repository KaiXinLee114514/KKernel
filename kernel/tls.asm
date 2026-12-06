; ---------------------------------------------------------------------------
;  tls.asm —— TLS C 模块加载器 + 内核服务表
;
;  TLS 不走汇编：C 版本(TLS.BIN)放 FAT 里，内核加载到 TLS_LOAD_ADDR 后
;  call 进去。模块是 cdecl 的 32 位平铺二进制(0x00800000 为链接基址),
;  内核通过服务表(struct tls_services)把要用的内核函数传给它:
;    print / print_hex / entropy / tcp_connect / tcp_send / tcp_recv
; ---------------------------------------------------------------------------

TLS_LOAD_ADDR  equ 0x00800000
TLS_OUT_PAGES  equ 32            ; TLS 明文输出缓冲:32 页 = 128 KiB            ; 与 extensions/tls/link.ld 的链接基址一致
TLS_RESERVE_SIZE equ 0x00080000         ; 预留 512 KiB 给模块(& 它的静态数据)

tls_loaded      dd 0
tls_size        dd 0
tls_insecure    dd 0                    ; 1 = unsafe 模式(HTTPS 不校验证书)
tls_saved_dir   dd 0
tls_plain_cap   dd 0
tls_plain_len   dd 0
tls_out_ptr     dd 0
tls_svc_ret     dd 0

; 传给 C 模块的请求结构(见 extensions/tls/tls_main.c 的 struct tls_req)
tls_req:
    dd tls_services         ; +0  services
    dd 0                    ; +4  host
    dd 0                    ; +8  req
    dd 0                    ; +12 req_len
    dw 0                    ; +16 port
    dw 0                    ; +18 pad
    dd 0                    ; +20 out
    dd 0                    ; +24 out_cap
    dd 0                    ; +28 ip
    dd 0                    ; +32 flags (bit0=1: 跳过证书验证)

tls_services:
    dd tls_svc_print
    dd tls_svc_print_hex
    dd tls_svc_entropy
    dd tls_svc_tcp_connect
    dd tls_svc_tcp_send
    dd tls_svc_tcp_recv
    dd tls_svc_time_ymd
    dd tls_svc_time_hms

tls_bin_name    db 'BIN/TLS.BIN', 0
tls_msg_loader  db 'tls: C module loaded, ', 0
tls_msg_bytes   db ' bytes', 10, 0
tls_msg_missing db 'tls: BIN/TLS.BIN not found on disk', 10, 0
tls_msg_toobig  db 'tls: BIN/TLS.BIN too large for reserved area', 10, 0
tls_msg_greet   db 'tls: calling C module...', 10, 0
tls_msg_ret     db 'tls: C module returned ', 0
tls_msg_fetch   db 'tls: handshake + fetch (this may take a few seconds)...', 10, 0
tls_msg_tls_ok  db 'tls: got ', 0
tls_msg_tls_err db 'tls: handshake/fetch failed (module error)', 10, 0
tls_msg_ready   db 'tls: module ready (HTTPS fetch is used by browse/view)', 0

; ---------------------------------------------------------------------------
;  tls_load: 把 BIN/TLS.BIN 读进 TLS_LOAD_ADDR(已预留)。
;            eax=0 失败 / 1 成功
; ---------------------------------------------------------------------------
tls_load:
    cmp dword [tls_loaded], 0
    jne .ok
    ; 先把这块内存从页池里"据为己有",防止之后 pmem_alloc 分到
    push esi
    push edi
    mov esi, TLS_LOAD_ADDR
    mov edi, TLS_LOAD_ADDR + TLS_RESERVE_SIZE
    call pmem_reserve
    pop edi
    pop esi
    ; 读文件(先 fat_path 逐段进目录:支持 BIN/TLS.BIN 这种路径)
    mov eax, [fat_dir]
    mov [tls_saved_dir], eax
    mov dword [fat_dir], 0
    mov esi, tls_bin_name
    call fat_path
    jc .fail_restore
    mov esi, eax
    mov edi, TLS_LOAD_ADDR
    call fat_read_file
    push eax
    mov eax, [tls_saved_dir]
    mov [fat_dir], eax
    pop eax
    cmp eax, -1
    je .fail_missing
    cmp eax, TLS_RESERVE_SIZE
    ja .fail_toobig
    mov [tls_size], eax
    mov dword [tls_loaded], 1
    ; 打印 "tls: C module loaded, N bytes"
    mov esi, tls_msg_loader
    call term_print
    mov eax, [tls_size]
    call term_print_dec
    mov esi, tls_msg_bytes
    call term_print
    jmp .ok
.fail_restore:
    mov eax, [tls_saved_dir]
    mov [fat_dir], eax
.fail_missing:
    mov esi, tls_msg_missing
    call term_print
    xor eax, eax
    ret
.fail_toobig:
    mov esi, tls_msg_toobig
    call term_print
    xor eax, eax
    ret
.ok:
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
;  tls_call_get: 调模块里的 https_get(见 tls_main.c 的导出函数)
;    esi=主机名指针, edx=端口, ecx=HTTP 请求指针, eax=请求长度,
;    edi=输出缓冲, ebx=输出上限
;    返回 eax=读到的明文字节数(负数=错误)
;  模块导出表固定在 TLS_LOAD_ADDR(链接脚本把它放最前面,见 _start)。
; ---------------------------------------------------------------------------
tls_call_get:
    ; 先 tls_load,再 push 参数(cdecl 从右到左)调 0x00800000 得到导出结构?
    ; 简化约定:crt0 的 _start 返回 eax=导出表指针;签名见 tls_main.c。
    ; 这里只给调试用的 hello 调用:cmd_tls
    ret

; --- 服务函数(给 C 模块回调,cdecl)-------------------------------

; void tls_svc_print(const char* s)
tls_svc_print:
    pushad
    mov esi, [esp + 32 + 4]
    call term_print
    popad
    ret

; void tls_svc_print_hex(uint32 v)
tls_svc_print_hex:
    pushad
    mov eax, [esp + 32 + 4]
    call term_print_hex
    popad
    ret

; uint32 tls_svc_entropy(void* buf, uint32 len) —— 简易熵(演示/够握手用)
tls_svc_entropy:
    pushad
    mov edi, [esp + 32 + 4]
    mov ecx, [esp + 32 + 8]
    ; 种子:pit tick ^ rtc ^ 若干内存值
    call pit_get_ticks
    mov ebx, eax
    xor ebx, 0x9E3779B9
    test ecx, ecx
    jz .done
.loop:
    mov eax, ebx
    shl eax, 13
    xor ebx, eax
    mov eax, ebx
    shr eax, 17
    xor ebx, eax
    mov eax, ebx
    shl eax, 5
    xor ebx, eax
    mov [edi], bl
    inc edi
    dec ecx
    jnz .loop
.done:
    popad
    ret

; int tls_svc_tcp_connect(uint32 ip, uint16 port) -> 1/0
tls_svc_tcp_connect:
    push ebp
    mov ebp, esp
    pushad
    mov eax, [ebp + 8]
    mov edx, [ebp + 12]
    and edx, 0xFFFF
    call tcp_connect
    mov [tls_svc_ret], eax
    popad
    mov eax, [tls_svc_ret]
    pop ebp
    ret

; int tls_svc_tcp_send(const void* buf, uint32 len) -> 1/0
tls_svc_tcp_send:
    push ebp
    mov ebp, esp
    pushad
    mov esi, [ebp + 8]
    mov ecx, [ebp + 12]
    call tcp_send
    mov [tls_svc_ret], eax
    popad
    mov eax, [tls_svc_ret]
    pop ebp
    ret

; int tls_svc_tcp_recv(void* buf, uint32 cap) -> 字节数 / 0=关闭 / -1=超时
tls_svc_tcp_recv:
    push ebp
    mov ebp, esp
    pushad
    mov esi, [ebp + 8]
    mov ecx, [ebp + 12]
    call tcp_stream_read
    mov [tls_svc_ret], eax
    popad
    mov eax, [tls_svc_ret]
    pop ebp
    ret

; uint32 tls_svc_time_ymd(void) —— (年<<16)|(月<<8)|日; 0 = RTC 不可用
; 注意:popad 会连 eax 一起恢复,所以返回值先存 tls_svc_ret,popad 之后再取。
tls_svc_time_ymd:
    pushad
    call rtc_get
    cmp byte [rtc_sane], 0
    je .bad
    mov edx, [rtc_year]                ; 四位年
    shl edx, 16
    movzx ecx, byte [rtc_mon]
    shl ecx, 8
    movzx eax, byte [rtc_day]
    or ecx, eax
    or edx, ecx
    mov [tls_svc_ret], edx
    popad
    mov eax, [tls_svc_ret]
    ret
.bad:
    mov dword [tls_svc_ret], 0
    popad
    mov eax, [tls_svc_ret]
    ret

; uint32 tls_svc_time_hms(void) —— (时<<16)|(分<<8)|秒; 0 = RTC 不可用
tls_svc_time_hms:
    pushad
    call rtc_get
    cmp byte [rtc_sane], 0
    je .bad
    movzx eax, byte [rtc_hour]
    shl eax, 16
    movzx ecx, byte [rtc_min]
    shl ecx, 8
    or eax, ecx
    movzx ecx, byte [rtc_sec]
    or eax, ecx
    mov [tls_svc_ret], eax
    popad
    mov eax, [tls_svc_ret]
    ret
.bad:
    mov dword [tls_svc_ret], 0
    popad
    mov eax, [tls_svc_ret]
    ret

; ---------------------------------------------------------------------------
;  tls_https_fetch: 用 C 模块完成一次 HTTPS 请求(明文结果放 tcp_rx_buf)
;    输入: http_host / http_port / http_req_buf / http_req_len / http_ip
;    返回: eax = 明文字节数(-1 = 失败)
; ---------------------------------------------------------------------------
tls_https_fetch:
    pushad
    call tls_load
    test eax, eax
    jz .fail
    ; 明文放独立的 pmem 缓冲(不能直接写 tcp_rx_buf —— BearSSL 读网络时
    ; 内核也正用 tcp_rx_buf 当密文暂存区,两个用途会互相覆盖)
    mov ecx, TLS_OUT_PAGES
    call pmem_alloc_pages
    test eax, eax
    jz .fail
    mov [tls_out_ptr], eax
    mov eax, TLS_OUT_PAGES * 4096
    dec eax                              ; 留 1 字节给 NUL
    mov [tls_plain_cap], eax
    ; 填请求结构
    mov eax, http_host
    mov [tls_req + 4], eax
    mov eax, http_req_buf
    mov [tls_req + 8], eax
    mov eax, [http_req_len]
    mov [tls_req + 12], eax
    mov ax, [http_port]
    mov [tls_req + 16], ax
    mov eax, [tls_out_ptr]
    mov [tls_req + 20], eax              ; out = TLS 明文缓冲
    mov eax, [tls_plain_cap]
    mov [tls_req + 24], eax              ; out_cap = 缓冲容量 - 1
    mov eax, [http_ip]
    mov [tls_req + 28], eax
    mov eax, [tls_insecure]
    and eax, 1
    mov [tls_req + 32], eax
    ; 调模块
    mov esi, tls_msg_fetch
    call term_print
    push dword tls_req
    call TLS_LOAD_ADDR
    add esp, 4
    cmp eax, -1
    je .fail
    test eax, eax
    jz .fail
    ; 长度夹到上限
    cmp eax, [tls_plain_cap]
    jbe .len_ok
    mov eax, [tls_plain_cap]
.len_ok:
    mov [tls_plain_len], eax
    ; 拷进 TCP 接收缓冲(http_visit 从那里读)
    mov ecx, eax
    mov esi, [tls_out_ptr]
    mov edi, [tcp_rx_ptr]
    cmp ecx, [tcp_rx_cap]
    jbe .cp_ok
    mov ecx, [tcp_rx_cap]
    dec ecx
.cp_ok:
    test ecx, ecx
    jz .no_copy
    rep movsb
.no_copy:
    mov eax, [tls_plain_len]
    mov edi, [tcp_rx_ptr]
    mov byte [edi + eax], 0
    mov [tcp_rx_len], eax
    mov dword [tcp_rx_fin], 1
    ; 释放 TLS 明文缓冲
    mov eax, [tls_out_ptr]
    test eax, eax
    jz .len_done
    call pmem_free
    mov dword [tls_out_ptr], 0
.len_done:
    mov esi, tls_msg_tls_ok
    call term_print
    mov eax, [tls_plain_len]
    call term_print_dec
    mov esi, tls_msg_bytes
    call term_print
    popad
    mov eax, [tls_plain_len]
    ret
.fail:
    mov eax, [tls_out_ptr]
    test eax, eax
    jz .fail_msg
    call pmem_free
    mov dword [tls_out_ptr], 0
.fail_msg:
    mov esi, tls_msg_tls_err
    call term_print
    popad
    mov eax, -1
    ret

; ---------------------------------------------------------------------------
;  cmd_tls: 调试命令,加载 C 模块并报告版本/大小
; ---------------------------------------------------------------------------
cmd_tls:
    call tls_load
    test eax, eax
    jz .done
    mov esi, tls_msg_ready
    call term_print
    mov al, 10
    call term_putc
.done:
    ret

; ---------------------------------------------------------------------------
;  cmd_insecure: shell 命令 insecure [on|off]
;    on  = HTTPS 跳过证书验证(unsafe, 仅调试用); off = 恢复完整校验
; ---------------------------------------------------------------------------
cmd_insecure:
    pushad
    mov esi, [cmd_arg]
    cmp byte [esi], 0
    je .show
    mov al, [esi]
    or al, 0x20
    cmp al, 'o'
    jne .bad
    mov al, [esi + 1]
    or al, 0x20
    cmp al, 'f'
    je .off_check
    cmp al, 'n'
    jne .bad
    ; "on"
    cmp byte [esi + 2], 0
    je .on
    cmp byte [esi + 2], ' '
    je .on
    jmp .bad
.off_check:
    cmp byte [esi + 2], 'f'
    jne .bad
    cmp byte [esi + 3], 0
    je .off
    cmp byte [esi + 3], ' '
    je .off
    jmp .bad
.on:
    mov dword [tls_insecure], 1
    mov esi, msg_inc_switch_on
    call term_print
    jmp .done
.off:
    mov dword [tls_insecure], 0
    mov esi, msg_inc_switch_off
    call term_print
    jmp .done
.show:
    cmp dword [tls_insecure], 0
    jne .show_on
    mov esi, msg_inc_status_off
    call term_print
    jmp .done
.show_on:
    mov esi, msg_inc_status_on
    call term_print
    jmp .done
.bad:
    mov esi, msg_inc_usage
    call term_print
.done:
    popad
    ret

msg_inc_switch_on  db 'insecure: unsafe mode ON (HTTPS certificate validation disabled)', 10, 0
msg_inc_switch_off db 'insecure: unsafe mode OFF (HTTPS certificate validation enabled)', 10, 0
msg_inc_status_on  db 'insecure: ON (unsafe - HTTPS certificates are NOT checked)', 10, 0
msg_inc_status_off db 'insecure: OFF (HTTPS certificates are verified)', 10, 0
msg_inc_usage      db 'usage: insecure [on|off]', 10, 0
