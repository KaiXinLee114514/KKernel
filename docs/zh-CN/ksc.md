[English](../ksc.md)

# KSC —— KKernel 系统调用接口（设计草案 v0.1）

> **当前状态：设计草案 v0.1，已有第一批代码。** 32 位内核保留冻结的 `int 0x30` 接口（见
> `docs/programs.md`）；新接口面向 **64 位**内核和将来的用户态。本文是程序与内核之间的契约：
> 调用号、调用约定、错误值以及路线图。
>
> **已实现部分（K2 起步，`kernel64/ksc.asm`）**：TSS + ring3 入口（`ring3` 演示跑原生 syscall
> 程序 `write`/`sleep`/`exit`），`syscall`/`sysretq` 用 `EFER.SCE`/`STAR`/`LSTAR`/`SFMASK`
> 配好，第一版分发器（`1`=write(fd,buf,len)：fd 1/2、用户缓冲校验、返回字节数或 `-EBADF`/`-EFAULT`；
> `39`=getpid；`60`=exit(code)；`0x400`=sleep(ms) 扩展；未知号 `-ENOSYS`），中断安全返回
> （切用户栈前 `cli`），用户页在 PML4/PDPT/PD 每一级都置 U/S，CPL3 异常只杀当前用户线程。
> **踩过的坑**：`STAR[47:32]` 必须是内核 CS（`0x08 << 32`），位移写错会让 `syscall` 加载
> `CS=0`/`SS=8`（AMD 不校验选择子，直到后面 `iretq` 校验时才 #GP）。每进程页表、更多系统调用、
> errno、vDSO、异步环仍待做（K3–K5）。

## 1. 为什么不再用 `int 0x30`

`int 0x30` 是 1980 年代末风格的接口：软件中断、进入即关中断（`IF=0`）、没有快速返回路径，
并且所有参数都得挤进 32 位寄存器。x86-64 上的现代机制是 **`syscall` / `sysret`**（AMD64
"fast system call"，90 年代沿用至今，Linux/Windows/各 BSD 都在用）：一条指令进、一条指令出，
不经过 IDT 门，入口地址通过 MSR 配置。这正是 64 位内核应该用的基础。

计划分两层：

1. **内核侧 C 运行时**（现在就能用，ring 0）：C 模块通过 **函数指针服务表**
   （`struct kkc_services`）接内核，和 `extensions/tls/` 给 BearSSL 传 TCP/打印回调的方式
   一样——不进中断、不切模式，由编译器做类型检查。
2. **用户态系统调用**（等 64 位内核有了 ring 3、TSS 和每进程页表之后）：程序按下面的 KSC
   ABI 调用。

## 2. KSC ABI（面向未来的用户态）

| 项目 | 约定 |
|---|---|
| 指令 | `syscall`（`0F 05`）——入口在 `MSR_LSTAR`，标志位由 `MSR_SFMASK` 屏蔽（`IF`、`DF`、`TF`） |
| 返回 | 快速路径用 `sysretq`（`RCX`=返回 RIP，`R11`=返回 RFLAGS）；需要完整 5 字帧时用 `iretq`（信号、单步） |
| 调用号 | `rax`（64 位） |
| 参数 | `rdi`、`rsi`、`rdx`、`r10`、`r8`、`r9`（Linux/System V 顺序；`r10` 是因为 `syscall` 会覆盖 `rcx`） |
| 返回值 | `rax` ≥ 0 = 结果（fd、字节数、0 …）；`rax < 0` = `-errno`（`EPERM`、`EINVAL`、`EFAULT` …） |
| 破坏的寄存器 | `rcx`、`r11`、内存；其余保持 |
| 栈 | 内核栈用 TSS 的 `rsp0` 槽；用户 `rsp` 保存在陷阱帧里 |

**调用号分段**（便宜的地方对齐 Linux，不便宜的地方自定）：

| 区段 | 归属 |
|---|---|
| `0–99` | 与 Linux x86-64 编号兼容的核心调用（让现有知识/常量直接可用）：`0 read`、`1 write`、`2 openat`、`3 close`、`8 lseek`、`9 mmap`、`12 brk`、`39 getpid`、`60 exit`、`96 gettimeofday`（vDSO 快速路径）…… |
| `100–0x3FF` | 预留（将来的类 POSIX 扩展：信号、poll/eventfd、stat/xattr、socket） |
| `0x400–0x4FF` | **KKernel 扩展**：`0x400` K2NL 登记/提交、`0x410` UI/窗口操作、`0x420` 异步事件环、`0x430+` 设备相关 |
| `0x500+` | 永不分配；为 ABI 修订保留空档 |

**一开始就写进规则的现代设计：**

- *fd 表而非路径*：`openat` 返回进程拥有的整数 fd，路径只是参数。（32 位内核是路径式接口，
  这正是不能照抄的地方。）
- *全程 64 位类型*：`off_t`、`size_t`、指针都是 64 位。
- *vDSO 页*（后续）：内核映射的只读页，含 `gettimeofday`/`clock_gettime`/`ticks` 和 syscall
  入口指针；只问时间的循环永不陷入内核。
- *异步事件环*（后续）：io_uring 风格共享环，内核投递完成事件，程序批量收割，不用一操作一陷入。
- *可重启调用*：阻塞调用返回 `-EINTR` 并在内核决定投递信号后重启，绝不半消费请求。

## 3. 内核侧 C 运行时（现在就能做）

`kernel64/` 目前没有用户态（仅 ring 0、单线程、无 TSS）。KSC 给程序用之前，先要有 C 运行时。
计划组件：

| 组件 | 作用 |
|---|---|
| `kernel64/kkc.c` + `kkc.asm` | `struct kkc_services`（print、print_hex、ticks、rtc、FAT 读写、控制台、panic、kmalloc）以及 C 入口胶水 |
| `lib64/` | 64 位 freestanding mini-libc（`mem*`、`str*`、`printf` 子集、`errno`、`qsort` 等），尽量复用 `lib/minic.c` 的 C 源码 |
| 构建 | `make k64c` 把 `kkc.c` + `lib64` 编进 64 位镜像；C 模块以平铺 blob 方式链接或直接编入 `K64.BIN` |
| 第一个 C 模块 | 用 C 重写一小段 FS 逻辑（如 `ls` 的条目格式化），与汇编版逐字节对比，再逐步扩大 |

C 运行时 **不依赖 KSC**——它调服务表。等 ring 3 出现后再加 KSC；在那之前不实现系统调用
（不写半死的接口）。

## 4. 路线图

- **K0（现在）**：本文档。32 位侧不动，`int 0x30` 冻结。
- **K1**：64 位 freestanding C 运行时 + 服务表 + 第一个 C 模块（不切模式）。
- **K2**：64 位 ring 3（GDT 用户段、TSS + `rsp0`、每进程 PML4、`iretq` 进入 C 程序），先协作式调度。
- **K3**：`syscall`/`sysretq` 入口（MSR 配置、入口桩、调用分发表），KSC v0.1 提供
  `write`、`exit`、`getpid`、`clock_gettime`、K2NL 扩展。
- **K4**：fd 表 + `openat/read/write/close/lseek`、vDSO 页。
- **K5**：异步事件环、信号、更多设备调用。

## 5. 待定问题

- 完全自己定编号，还是保留 Linux 兼容的 `0–99` 子集？（当前草案保留，成本为零还换来熟悉度。）
- 32 位 `int 0x30` 是否要给个 `sysenter` 快速路径，还是永远冻结？
- vDSO 放哪：内核选固定地址（如 `0x0000_7FFF_FFFF_F000`），还是通过 auxiliary vector 暴露？
