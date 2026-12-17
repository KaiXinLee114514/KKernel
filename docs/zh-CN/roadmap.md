[English](../roadmap.md)

# 路线图与待办

> 原为 README §10–§11。

## 下一步:该玩点啥

**刚刚落地:KR²NL 可交互输出(M14a)** —— 普通命令现在可以把输出行交给 shell 变成一个可选菜单:`ls` 照旧打印列表(命名/宽度不变),随后进入菜单(`KR²NL: N 项` 提示行),↑/↓(或 `k`/`j`/`Tab`)移动高亮,Enter 执行该条动作(目录 `cd`、文件 `cat`、`.BIN` `run`),`q`/Esc 回到提示符。这是**整个终端级**的原语:内核维护一张带屏幕位置的小条目表(`kernel/k2nl.asm`),任何内核组件都能当场登记链接;用户程序稍后会通过 `int 0x30` 扩展拿到同一套能力(M14b)。没登记时输出照旧;`RC.CONF` 里 `k2nl = off` 可整个关掉。**刚刚落地:KR²NL M14b** —— 用户程序可以通过 `int 0x30` 32–35 登记条目(`include/kkernel.h` 里的 `j_k2nl_begin` / `j_k2nl_item_begin` / `j_k2nl_add` / `j_k2nl_commit`);`run GREP <子串> <文件...>` 现在会扫描文件、把每条命中登记成 `FILE_LINE` 条目,Enter 由内核读出文件并展开命中行 ±2 行上下文。接下来:`k2nl.file()` 目录浏览器、`k2nl.embbedc()`(用系统内 TCC 编一段 C)、内嵌变量(M15)。

**刚刚落地:PCI 总线枚举** —— `pci` 一条命令把机器上的设备全列出来(厂商:设备号、类别名、中断号),
`pci 0:1.2` 看单台设备详情;QEMU 上正好一次看全:IDE、USB(UHCI)、显卡、网卡
(见 [docs/pci.md](../pci.md))。**这是给 USB 铺的路** —— 想读 USB 键盘,得先知道
USB 控制器在哪、它的寄存器窗口(那个 I/O BAR)开在哪儿。

**再往下:网络** —— e1000 网卡驱动 + ARP + IPv4/ICMP + UDP/DHCP/DNS + TCP 客户端 + 文本浏览器落地:
PCI 找卡、把 BAR0 映射到 `0xD0000000`、RX/TX 描述符环轮询收发;ARP 缓存 4 项、
IPv4 收发包与校验和、ICMP `ping`;UDP 数据报和 DHCP 客户端(从 10.0.2.2 租地址)、
DNS 查 A 记录;TCP 三次握手、按段收发、FIN 关闭(见 [docs/net.md](../net.md))。
shell 里 `net` 看网卡、`arp` 问网关、`ping 10.0.2.2` 三发三收、`ip` 看地址/掩码/
网关/DNS、`dhcp` 跑租约、`dns example.com` 查解析、`tcp 10.0.2.100 8080` 抓一个
HTTP 响应;再往上 `browse 10.0.2.100 8080` 就是一个文本浏览器内核——HTTP/1.0
请求 + HTML→文本渲染(剥标签、跳 script/style、解实体、78 列折行),还能收集页内
链接(`links`)用 `follow <n>` 顺着点,并自动跟随 HTTP 302 重定向;更往前一步是
**交互式浏览器 `view <url>`**:全屏重画、方向键滚动、Tab/左右选链接、回车打开、
`u` 后退、`q` 退出,自带状态栏和返回历史,lynx/links 风格的目标;它还能认
**表单输入框**:表格里回车进输入框(←/→/Home/End/Delete 行编辑,Shift 切中文
拼音输入法),回车按 GET 提交结果(`view 10.0.2.100 8080/search`)。后续增强:
HTTPS/TLS 也已落地:M11 打通 `https://` 取页,M12 补上完整证书链验证(`br_x509_minimal` + 148 个内置信任锚,主机名与有效期对着 RTC 校验,坏证书会被拒绝并打印原因)。后续:TCP 重传/窗口、DNS 缓存、浏览器前进历史、POST 表单。

再往前是 **ring 3 用户态 + rc.conf 服务/事件库** —— 程序跑在 CPL=3,内核的页它碰不到,碰了就死、内核不慌
(见 [架构文档](architecture.md)「程序跑在 ring 3」)。再往前是**多 shell**:4 条 shell 各是一条内核线程,
`Ctrl+←/→` 在键盘中断里换焦点,一条卡在 `run HANG` 里时另一条照样能干活(见 [架构文档](architecture.md)「多 shell」)。
再往前一步是内核线程 + 抢占式轮转(PIT 的 IRQ0 里存现场、换栈,`ps`/`spawn`/`kill`)
和 `date`(读 CMOS 实时时钟)。

往下可以挑的:
- **闪烁光标**:现在光标常亮,有了 100 Hz 的 tick,在 `pit_irq` 里翻转一下就行(还没做)
- **`settime`**:往 CMOS 写时间(得先关 NMI 位、还得避开时钟更新,见
  [docs/known-issues.md](../known-issues.md) 第 8 节)
- **每个线程一套地址空间**:ring 3 有了,但地址空间那套状态还是全局的(一次只让一条
  shell 跑程序),`space_*` 得挂到线程上才能同时跑几个进程
- **rc.conf 的下一层**:`RC.CONF`(key=value)已经能管「开机跑哪些程序」和事件账本了
  (见 [docs/rc-conf.md](../rc-conf.md));还没有依赖关系(`after=` / `requires=`)、
  没有 `stop`(服务是跑一遍就走的程序)、没有失败重试

## M16:SMP 计划表(K64 M16-1..5 + 32 位 P0 已完成;M16-7 部分完成)

64 位内核(`K64`)的 M16-1..M16-5 已完成(每核数据/锁、IPI 驱动调度、多核 ring 3);M16-7 留给 32 位内核。完整计划如下,每落地一步就更新状态。

| 阶段 | 目标 | 主要内容 | 验收 | 状态 |
|---|---|---|---|---|
| M16-0 | 准备 | 源码备份;通读 `start.asm`/`idt.asm`/`sched.asm`/`x64.asm`/`qemu_test.py` | — | 已完成 |
| M16-1 | AP 上线 | LAPIC 使能(MMIO `0xFEE00000`)、盲发 INIT-SIPI-SIPI(APIC ID 1..8)、`0x8000` AP trampoline(实→32→64 位)、每核栈(.bss)、`smp` 命令 | `-smp 2` 输出 `smp: 2 CPU(s) online; APs: 1` | 已完成(`bfc0ee7`) |
| M16-2 | AP 真并发 | AP 等 `smp_go`;每核 20000 次 `lock inc` + 20000 次自旋锁(xchg)自增;`smp stress: atomic=… locked=… expected=… (PASS)`;`smp_spin_lock/unlock` | `-smp 2` → `atomic=40000 locked=40000 … (PASS)`;`-smp 4` → `80000` | 已完成(`338d3c1`) |
| M16-3 | per-CPU + 内核锁 | GS 基址 MSR → per-CPU 块(id、LAPIC ID、栈、tick、当前线程);console/FAT/调度器/页分配器加自旋锁;`cpu` 命令 | 多核压测下 shell/FAT 不撕裂;可查看锁统计 | 已完成(`500f8e5`) |
| M16-4 | IPI + 每核调度 | IPI resched(LAPIC ICR 目的地简写"除自己外全部",向量 `0x40`)、共享运行队列 + 每核 current/idle TCB(work stealing,无亲和性)、AP 进调度器 idle 循环、`smpmt` 两线程屏障/汇聚;`mt` 仍正常 | 两核各跑内核线程并正确汇聚(`smpmt: done=2 cpu_mask=<至少 2 位> (PASS)`) | 已完成(`b1f04e6`) |
| M16-5 | 用户态多核 | per-CPU TSS(GDT `0x28 + cpu*16`,每个 AP 各自 `ltr`)+ 每线程 8 KiB 内核栈与每核 TSS.rsp0、AP 上 `ksc_init`(STAR/LSTAR/SFMASK 是每核独立 MSR)、ring 3 上 AP、`ring3mt` 两个并发用户线程 | `ring3` 在任意核上能跑;`ring3mt: done=2 cpu_mask=<至少 2 位> (PASS)`;test-k64 断言 | 已完成(`b1f04e6`) |
| M16-6 | 32 位内核 P0 | 32 位 `smp.asm`:`paging_map` 映 LAPIC、INIT-SIPI-SIPI、32 位 AP trampoline(共享 BSP 页表/GDT)、`smp` 命令 + 压测;PIC/PIT 不动 | `qemu-system-i386 -smp 2` → `smp: 2 CPU(s) online; APs: 1` + PASS | 已完成(`3ea6063`) |
| M16-7 | 32 位内核 P1 | PIC/PIT → LAPIC/IOAPIC;per-CPU GDT/TSS/当前任务;IPI;每核 runqueue;调度器/进程表/FAT/console/USB/网络加锁 | 32 位 `-smp 2` 下多进程/多 shell 正常 | **部分完成**(`d0b3e57`):IOAPIC IRQ0/IRQ1→BSP + PIC 屏蔽、per-CPU GDT/TSS/current、IPI 0x40、AP `IF=1` idle/hlt + IPI 唤醒压测、测试/文档;**剩余**:每核 runqueue + AP 调度循环、AP 上 ring 3、TLB shootdown、调度器/进程表/FAT/console/USB/网络锁 |
M16-3 起要记住的锁顺序:console → scheduler → FAT(禁止反向);IRQ 上下文里取的锁要能防普通上下文持锁(用关中断/恢复辅助)。`K64.BIN` 保持在 128 KiB 加载上限以内。

## 还没做的(想练手就从这里挑)

- **长文件名(VFAT)**:`rm` / `rmdir` / `mkdir` / 子目录现在都能用了,
  但名字还是 8.3(短名);VFAT 长名是另一套目录项编码,值得单独做一轮
- **程序里的删除**:`rm` 是 shell 命令,`mini-libc` 里还没有 `remove()`
  (所以编辑器存盘只能覆盖同名文件,删不掉旧的)
- ~~保护程序搞坏内核~~:已经做了(ring 3 + TSS + U/S 位,见 [架构文档](architecture.md))—— 下一步是让内核窗口
  彻底不出现在程序页目录里(现在还是拷一份内核页目录,只是 U/S=0)
- ~~虚拟内存的下一层~~:按需分页、**写时复制(fork)**、**swap 页置换**、
  **用户栈自动增长**、**大匿名堆 + `anon_alloc`** 都已经做了(见
  [架构文档](architecture.md) 的 swap 一节);还剩 **swap 压缩 / 持久化 / 每进程配额**,
  以及"窗口里的空洞也会给页"这个按访问给页的优化
- **多 shell 的下一层**:现在**一次只让一条 shell 跑程序**(地址空间那套状态还是全局的),
  被 `kill` 掉的线程也不会回收地址空间(见 [docs/known-issues.md](../known-issues.md) 第 9 节)。
  想让 4 条 shell 同时跑程序,得把 `space_*` 挂到线程上,再给线程加"退出时清理"
- **真并发管道**:现在是「先跑完 A 再喂 B」的顺序缓冲管道(见 [docs/pipes.md](../pipes.md)),
  缓冲从页池借、跑完就还;要像 Unix 那样边写边读(流式大输出、`tail -f` 那种),
  得先让调度器能同时跑多个 ring 3 程序(每任务一套地址空间)+ 管道的阻塞/唤醒原语
- **调度器的下一层**:优先级调度、阻塞唤醒、锁(A3/A4)已经做了;剩下的还是线程共用
  一个地址空间、也还是内核态;要往"真进程"走就得动 ring 3 + TSS + 每线程一套页目录
  (上面那条)
- **闪烁光标**:有定时器就能做(现在光标是常亮的;`pit_irq` 里翻转一下就行)
- **`sleep` 的更细粒度**:现在按秒睡(tick 粒度已经到 10 ms,只是 shell 只认整秒)
- **ELF 加载**:现在程序是平铺二进制读到固定地址(没有段、没有重定位),也不会
  按程序要多少给多少地长大;`malloc` 已经有了(迷你 libc 里那个),但堆就固定那么大
- **USB**:PCI 枚举已经能看见 QEMU 的 UHCI 控制器(00:01.2,BAR4 = I/O `0xC040`)和一台
  e1000 网卡了;按图上这条路走是 **UHCI 初始化 → EP0 控制传输 → HID 键盘 → EHCI + 大容量存储**
  (为什么按这个顺序、每步会踩什么,写在 [docs/pci.md](../pci.md) 结尾)
- **鼠标(IRQ12)**:PS/2 鼠标比键盘多几个坑(要发命令、读 3 字节包)
- **`date` 只能读不能写 / 不知道时区**:没有 `settime`(往 CMOS 写得先关 NMI 位、
  还得避开时钟更新,见 [docs/known-issues.md](../known-issues.md) 第 8 节);
  打出来的就是 CMOS 里的原始数字,不做时区换算
- **多软盘版(mfd)**:软盘这条线已经"退休"了,但真要复古到底,可以做成
  **一张盘一个角色**的老式发行版(像 DOS 时代装个软件要"请插入第 2 张盘"):
  1.44 MB 一张 = 2880 扇区,内核 256 KiB 就吃掉 512 扇区,预算得掐着算。
  它是**在软盘版的基础上改**的(复用 `boot/boot.asm` 那条 CHS 读盘路径,不另起炉灶)。
  盘的角色(标签写在每张盘的 0 号扇区里,和 `MFLP` 魔数、盘号一起):

  | 盘 | 标签 | 放什么 | 现在有多大 |
  |----|------|--------|-----------|
  | 1 | `minimal system` | 引导扇区 + stub + 内核(含 416 字形内置子集),开机直接进 shell | 128 KiB |
  | 2 | `disk read/write` | FAT12/16 读写 + 程序盘(HELLO/COUNT/CALC/TOUCH/EDIT/VI/PLAY)+ 演示文本(ZH/EN/JPKR)+ `RC.CONF` | ~110 KiB |
  | 3 | `more characters (1/2)` | 完整字库 `full-kkf.bin` 的前一半(1 张软盘塞不下 1.8 MB) | ~893 KiB |
  | 4 | `more characters (2/2)` | 完整字库的后一半 | ~893 KiB |
  | 5 | `add-ons` | 以后加的东西(播放器/游戏/演示程序),也可以继续往后编号 | 余量 |

  难点不在读盘(ATA/CHS 那套现成的),在**换盘**:提示"请插入第 2 张盘"之后
  要能发现介质已经换了 —— BIOS `INT 13h AH=16h` 的换盘检测不可靠,通常得靠
  "读 0 号扇区、验 `MFLP` 魔数和盘号"这种土办法;换错了要提示"这张是
  `more characters (2/2)`,不是我要的"。`make mfd` 一次生成 disk1..5 五张
  镜像,QEMU 里可以用 monitor 的 `change floppy0` 手动换盘来试
- **x86_64(长模式)**:现在是 32 位保护模式,全部 12.7k 行汇编都是 32 位的。
  上 64 位不是"把寄存器改宽"就行,是一次**重写**:PAE + 4 级页表(PML4/PDPT/PD/PT)、
  长模式 GDT/TSS + IST、IDT 门格式、`pusha/popa` 没有了、调用约定换成
  SysV(前 6 个参数走 rdi/rsi/rdx/rcx/r8/r9)、结构体尺寸翻倍(TCB/BOOTINFO/目录项指针)、
  程序和 libc 也得重新编成 64 位。建议**不要就地改**,另开一棵树(分支或新目录)
  按里程碑往上爬:①引导进长模式并打印 → ②中断/键盘 → ③分页 + 堆 → ④FAT16 读
  → ⑤ring 3 → ⑥调度器。老树留着当"能跑的演示",新树慢慢追
- **从磁盘读内核**:现在内核还是引导扇区按固定 LBA 读的,没有"从文件系统加载内核"
