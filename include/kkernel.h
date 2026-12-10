/* ============================================================================
 *  KKernel — 给 C 程序用的头文件
 *
 *  程序怎么跟内核说话?还是那扇门:int 0x30(见 kernel/api.asm)。
 *  汇编里要自己搬寄存器,C 里就包成一组 static inline 函数,用起来像普通函数调用:
 *
 *      #include "kkernel.h"
 *      int main(void) { j_print("hello from C\n"); return 0; }
 *
 *  ── 编译(不用找交叉编译器,普通 gcc 就行)───────────────────────────────
 *      gcc -m32 -std=gnu89 -ffreestanding -fno-pic -fno-stack-protector \
 *          -fno-asynchronous-unwind-tables -fno-builtin -nostdlib \
 *          -Iinclude -c prog.c -o prog.o
 *      ld -m elf_i386 -T lib/kkernel.ld lib/crt0.o prog.o lib/minic.o -o PROG.BIN
 *
 *  (Makefile 里已经写好了,`make` 会自己编 progs 目录下的 .c)
 *
 *  ── 内存约定 ────────────────────────────────────────────────────────────
 *      0x120000            程序被读到这里(所以链接地址就是它,-T lib/kkernel.ld)
 *      0x120000..0x17EFFF  程序镜像(代码 + 只读数据 + 已初始化数据,约 380 KB)
 *      0x17F000            弹床页(内核放的):程序 `ret` 回到这儿,里面就一条
 *                          "退出"系统调用 —— 所以汇编程序结尾照旧写 ret 就行
 *      0x180000..堆顶-1     堆(malloc 从这儿切):大小**看机器内存/字库位置**——
 *                          -m128 约 2.1 MB、-m16 约 2.1 MB、-m8 约 0.5 MB;
 *                          确切边界用 j_heap_end() 查(堆顶 = 参数页地址)
 *      堆顶-0x2000          参数页:`j_arg()` 返回的字符串就在这一页里
 *      堆顶-0x1000          用户栈(一页 4092 字节,用了就没了)
 *      (字库/字库临时缓冲:运行时放在恒等映射顶部 ident-2 MiB 的槽里,不再固定 0x200000)
 *      0x400000..ident     内核物理页池(上界按 RAM 自适应,最大 252 MiB;
 *                          页表/动态映射从这里发)—— 也别碰
 *      注:0~16 MiB 是恒等映射(虚拟地址 = 物理地址),所以指针就是物理地址;
 *          但上面那两块(镜像 + 堆)是**每程序私有页**,而且是**按需分页**的:
 *          ── 而且程序是跑在 **ring 3(用户态)** 的:上面这些页的页表项带 U/S 位,
 *          内核自己的页没有,所以你**碰不到内核内存**(碰了就是页错误,程序被
 *          干净干掉、内核接着用);`hlt` / `cli` / `sti` / `in` / `out` 这类特权
 *          指令也不能用(执行到就 #GP)。想跟内核说话只有 `int $0x30` 这一条门。
 *          `run` 时内核只建好一套空页表,这 208 页一页都不给 —— 你碰到哪一页,
 *          14 号页错误才现从页池拿一页、清零、填表(`iret` 重执行那条指令,
 *          程序感觉不到)。跑完把这些页连页表一起归还。所以你看到的虚拟地址固定,
 *          物理位置每次都不一样,而且**没碰过的内存不占物理页**。
 *
 *  ── 寄存器约定(内核保证)──────────────────────────────────────────────
 *      调用后:eax / ebx / esi 是返回值,ecx / edx / edi / ebp 保证不变
 * ==========================================================================*/
#ifndef KKERNEL_H
#define KKERNEL_H

/* ---- 基本类型:裸机环境没有 libc 的头,自己定 ---- */
typedef unsigned char  u8;
typedef unsigned short u16;
typedef unsigned int   u32;
typedef signed int     i32;

#define NULL ((void *)0)
typedef unsigned int size_t;

/* ---- 屏幕/内存布局常量(和 docs/programs.md 一致)---- */
#define KK_HEAP_START 0x180000u
/* 堆末尾(参数页地址)是运行时值:用 j_heap_end() 查;这个宏只当兜底(旧默认值) */
#define KK_HEAP_END   0x1EE000u

/* ---- 颜色:和文本模式一个规矩(低 4 位 = 前景)---- */
#define KK_BLACK   0x00
#define KK_BLUE    0x01
#define KK_GREEN   0x02
#define KK_CYAN    0x03
#define KK_RED     0x04
#define KK_MAGENTA 0x05
#define KK_BROWN   0x06
#define KK_GREY    0x07
#define KK_DGREY   0x08
#define KK_LBLUE   0x09
#define KK_LGREEN  0x0A
#define KK_LCYAN   0x0B
#define KK_LRED    0x0C
#define KK_LMAGENTA 0x0D
#define KK_YELLOW  0x0E
#define KK_WHITE   0x0F

/* ---- 扩展键(eax=10 的返回值里 0x100 以上的部分)---- */
#define KK_KEY_UP    0x101
#define KK_KEY_DOWN  0x102
#define KK_KEY_LEFT  0x103
#define KK_KEY_RIGHT 0x104
#define KK_KEY_HOME  0x105
#define KK_KEY_END   0x106
#define KK_KEY_DEL   0x107
#define KK_KEY_PGUP  0x108
#define KK_KEY_PGDN  0x109

/* ==========================================================================
 *  int 0x30 的包装
 *  ★ 约束里的 "b"/"S"/"D" 分别是 ebx/esi/edi。用 ebx 当寄存器得配合 -fno-pic
 *    (位置无关代码要拿 ebx 当 GOT 指针),这也是上面编译参数里 -fno-pic 的原因。
 * ==========================================================================*/
#define KK_SYSCALL0(fn, ret) \
    __asm__ volatile("int $0x30" : "=a"(ret) : "a"(fn) : "memory")

/* 0:打印 UTF-8 字符串(0 结尾) */
static inline void j_print(const char *s)
{
    __asm__ volatile("int $0x30" : : "a"(0), "S"(s) : "memory");
}

/* 1:打印十进制 */
static inline void j_print_dec(i32 v)
{
    __asm__ volatile("int $0x30" : : "a"(1), "b"(v) : "memory");
}

/* 2:打印十六进制(自动带 0x) */
static inline void j_print_hex(u32 v)
{
    __asm__ volatile("int $0x30" : : "a"(2), "b"(v) : "memory");
}

/* 3:按 Unicode 码位打印一个字符(汉字也行) */
static inline void j_print_cp(u32 cp)
{
    __asm__ volatile("int $0x30" : : "a"(3), "b"(cp) : "memory");
}

/* 4:设颜色(参数是属性字节) */
static inline void j_color(int attr)
{
    __asm__ volatile("int $0x30" : : "a"(4), "b"(attr) : "memory");
}

/* 5:等一个按键 → ASCII(方向键会被跳过) */
static inline int j_getchar(void)
{
    int r;
    KK_SYSCALL0(5, r);
    return r;
}

/* 6:清屏 */
static inline void j_clrscr(void)
{
    __asm__ volatile("int $0x30" : : "a"(6) : "memory");
}

/* 7:读文件 → 字节数,-1 = 打不开 */
static inline int j_readfile(const char *name, void *buf, int max)
{
    int r;
    __asm__ volatile("int $0x30" : "=a"(r)
                     : "a"(7), "S"(name), "D"(buf), "c"(max)
                     : "memory");
    return r;
}

/* 8:写文件 → 0 成功,-1 失败 */
static inline int j_writefile(const char *name, const void *data, int len)
{
    int r;
    __asm__ volatile("int $0x30" : "=a"(r)
                     : "a"(8), "S"(name), "D"(data), "c"(len)
                     : "memory");
    return r;
}

/* 9:定位光标(行/列,从 0 起) */
static inline void j_setcursor(int row, int col)
{
    __asm__ volatile("int $0x30" : : "a"(9), "b"(row), "c"(col) : "memory");
}

/* 10:等一个键事件 → ASCII,或 0x100+编号(方向键那一家) */
static inline int j_getkey(void)
{
    int r;
    KK_SYSCALL0(10, r);
    return r;
}

/* 11:屏幕尺寸 → 列数(返回),行数写进 *rows */
static inline int j_screensize(int *rows)
{
    int cols, rws;
    __asm__ volatile("int $0x30" : "=a"(cols), "=b"(rws) : "a"(11) : "memory");
    if (rows)
        *rows = rws;
    return cols;
}

/* 16:取堆末尾 —— 返回参数页地址(= 堆可用区末尾 + 1);堆起点固定 KK_HEAP_START,
 *     大小随机器内存与字库位置变(见上面内存约定)。 */
static inline u32 j_heap_end(void)
{
    u32 r;
    __asm__ volatile("int $0x30" : "=a"(r) : "a"(16) : "memory");
    return r;
}

/* 12:取程序参数(run PROG 参数)—— 内核会把参数拷到你自己的参数页(堆顶-0x2000),返回的就是那儿的地址 */
static inline const char *j_arg(void)
{
    const char *p;
    __asm__ volatile("int $0x30" : "=S"(p) : "a"(12) : "memory");
    return p;
}

/* 17:读 stdin(管道输入)—— 只有出现在 "A | run PROG" 的右半边才有数据;
 *     普通 run PROG 时返回 0(EOF)。返回读到的字节数(0 = 没有更多数据)。
 *     edi = 缓冲区,ecx = 最多读多少(内核保证 ecx/edx/edi/ebp 不变) */
static inline int j_pipe_read(char *buf, int max)
{
    int n;
    __asm__ volatile("int $0x30" : "=a"(n)
                     : "a"(17), "D"(buf), "c"(max)
                     : "memory");
    return n;
}

/* 信号三元组 <权限类>:<动作>:<级别> 的编码助手(super=0/system=1/user=2;
 * 动作 kill=1/term=2/stop=3/cont=4/intr=5/usr=6;级别 0 最高、3 提示级) */
#define KK_SIG(class, action, level) \
    ((((class) & 0xFF) << 24) | (((action) & 0xFF) << 16) | ((level) & 0xFFFF))

/* 18:fork() —— 复制当前进程(写时复制)。
 *     父进程返回子进程 pid(>=1),子进程返回 0;失败返回 -1。
 *     子进程从 int 0x30 的下一条指令继续,和父进程长得一模一样。 */
static inline int j_fork(void)
{
    int r;
    KK_SYSCALL0(18, r);
    return r;
}

/* 19:wait(pid) —— 等一个僵尸子进程并收回它的槽,返回退出码。
 *     pid = -1 表示任意子进程;没有可收的子进程时返回 -1。
 *     (内核不等,由调用者自己让出 CPU:shell 命令和测试程序会 sleep 着轮询) */
static inline int j_wait(int pid)
{
    int r;
    __asm__ volatile("int $0x30" : "=a"(r)
                     : "a"(19), "b"(pid)
                     : "memory");
    return r;
}

/* 20:exit(code) —— 子进程退出:变成僵尸,退出码留给父进程 wait;不返回 */
static inline void j_exit_code(int code)
{
    __asm__ volatile("int $0x30" : : "a"(20), "b"(code) : "memory");
    for (;;)
        ;
}

/* 21:getpid() —— 当前进程号(1..16;shell 线程是 1..4) */
static inline int j_getpid(void)
{
    int r;
    KK_SYSCALL0(21, r);
    return r;
}

/* 22:signal_send(pid, sig) —— 发一个信号(sig 用 KK_SIG 拼),0 成功 / -1 失败。
 *     本阶段不做发送方权限校验:super/system/user 只是编码。 */
static inline int j_signal_send(int pid, int sig)
{
    int r;
    __asm__ volatile("int $0x30" : "=a"(r)
                     : "a"(22), "b"(pid), "c"(sig)
                     : "memory");
    return r;
}

/* 23:signal_block(mask) —— 设置当前进程的屏蔽位图(bit = 动作号),返回旧位图。
 *     级别 2/3 的信号被屏蔽后只留在 pending 里;级别 0/1 不可屏蔽。 */
static inline int j_signal_block(int mask)
{
    int r;
    __asm__ volatile("int $0x30" : "=a"(r)
                     : "a"(23), "b"(mask)
                     : "memory");
    return r;
}

/* 24:setprio(prio) —— 改当前线程优先级(0 最高、15 最低;shell 默认 8)→ 0/-1 */
static inline int j_setprio(int prio)
{
    int r;
    __asm__ volatile("int $0x30" : "=a"(r)
                     : "a"(24), "b"(prio)
                     : "memory");
    return r;
}

/* 25:getprio() —— 当前线程优先级(0 最高、15 最低) */
static inline int j_getprio(void)
{
    int r;
    KK_SYSCALL0(25, r);
    return r;
}

/* 26:sleep(ms) —— 当前线程睡眠 ms 毫秒(100 Hz 定时器叫醒,不是忙等);
 *     0 = 正常睡醒。测试程序用它制造"睡眠 → 定时器唤醒"的现场。 */
static inline void j_sleep(int ms)
{
    __asm__ volatile("int $0x30" : : "a"(26), "b"(ms) : "memory");
}

/* 31:要一块大匿名内存(页对齐)→ 返回基址;0 = 失败。
 * 第一次访问才补物理页;物理内存不够时内核把冷页换出到 swap 区(Phase C)。 */
static inline void *j_anon_alloc(int size)
{
    int r;
    __asm__ volatile("int $0x30" : "=a"(r)
                     : "a"(31), "b"(size)
                     : "memory");
    return (void *)(unsigned int)r;
}

/* 13:在指定位置画一串字(不滚屏、不动光标)→ 占了几格 */
static inline int j_puts_at(const char *s, int row, int col, int maxcells)
{
    int r;
    __asm__ volatile("int $0x30" : "=a"(r)
                     : "a"(13), "S"(s), "b"(row), "c"(col), "d"(maxcells)
                     : "memory");
    return r;
}

/* 14:蜂鸣器:响 freq_hz 赫兹、持续 ms 毫秒(freq_hz <= 0 = 静音等 ms,当 sleep 用) */
static inline void j_beep(int freq_hz, int ms)
{
    __asm__ volatile("int $0x30" : : "a"(14), "b"(freq_hz), "c"(ms) : "memory");
}

/* 读 TSC(时间戳计数器)。rdtsc 不是特权指令,ring 3 里也能直接执行,
 * 所以不用占用一个 int 0x30 功能号。返回值把高低 32 位混了一下,
 * 低 32 位单独读请用 j_rdtsc_lo()。 */
static inline u32 j_rdtsc_lo(void)
{
    u32 lo, hi;
    __asm__ volatile("rdtsc" : "=a"(lo), "=d"(hi));
    (void)hi;
    return lo;
}

static inline unsigned long long j_rdtsc(void)
{
    u32 lo, hi;
    __asm__ volatile("rdtsc" : "=a"(lo), "=d"(hi));
    return ((unsigned long long)hi << 32) | lo;
}

/* ---- KR²NL 可交互输出(M14b)----
 * 用法(模式 1 —— 内核组件自己拼文本):
 *     j_k2nl_begin();
 *     for (...) {
 *         j_k2nl_item_begin();          // 先标记这一行的起点
 *         j_print("foo.txt");           // 把这一行打印出来
 *         j_print("\n");                // 行尾可以在这里打,也可以最后统一
 *         j_k2nl_add(K2NL_TYPE_CMD, "foo.txt", "cat foo.txt");
 *     }
 *     j_k2nl_commit();                  // 进菜单(↑↓/Enter/q)
 *
 * 模式 2 —— 文件命中行(grep):类型 FILE_LINE,action 用 "文件\x01行号",
 *   Enter 时内核自己把文件读出来、显示命中行前后两行(不用外部命令)。
 * 标签(label)应当就是打印在屏幕上的那串文本 —— 菜单高亮时按它原样重画。
 */
#define K2NL_TYPE_TEXT      0
#define K2NL_TYPE_CMD       1
#define K2NL_TYPE_FILE_LINE 2

/* 32:开始一个可交互输出块(清空登记表) */
static inline void j_k2nl_begin(void)
{
    int r;
    KK_SYSCALL0(32, r);
}

/* 33:标记下一个条目的起点(先调它,再打印这一行) */
static inline void j_k2nl_item_begin(void)
{
    int r;
    KK_SYSCALL0(33, r);
}

/* 34:登记一个条目:type = K2NL_TYPE_*,label = 屏幕上的文本,action = 动作 */
static inline void j_k2nl_add(int type, const char *label, const char *action)
{
    int r;
    __asm__ volatile("int $0x30" : "=a"(r)
                     : "a"(34), "b"(type), "S"(label), "D"(action)
                     : "memory");
}

/* 35:提交并进入菜单(没有条目或 RC 里 k2nl = off 时什么都不做) */
static inline void j_k2nl_commit(void)
{
    int r;
    KK_SYSCALL0(35, r);
}

/* ---- 小小工具 ---- */
static inline void j_newline(void)
{
    j_print("\n");
}

static inline void j_exit(const char *msg)
{
    j_clrscr();
    j_color(KK_GREY);
    if (msg)
        j_print(msg);
}

#endif /* KKERNEL_H */
