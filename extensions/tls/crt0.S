/* KKernel C 模块入口：内核加载 flat 映像到 0x00800000 后 call 0x00800000。
 * ABI: 调用方 push 服务表指针后 call；本函数清零 .bss，再调 tls_main(services)。*/
    .section .text
    .globl _start
_start:
    movl 4(%esp), %eax
    movl %eax, %edx          /* 保存 services 到 edx(清 bss 会清 eax 周边) */
    movl $__bss_start, %edi
    movl $__bss_end, %ecx
    subl %edi, %ecx
    xorl %eax, %eax
    rep stosb
    pushl %edx
    call tls_main
    addl $4, %esp
    ret
