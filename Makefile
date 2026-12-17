# ============================================================================
#  KKernel — 构建 / 运行 / 测试
#
#    make            只构建镜像
#    make run        在 QEMU 里跑(开窗口,自己看)
#    make test        无头自动化测试:裸内核 + 硬盘 + 除零 + 页错误 + 键盘 + shell + 磁盘字库/FAT16,全套都跑
#    make test-hda    裸内核镜像按 IDE 硬盘启动(EDD 读盘那条路)
#    make test-div    故意除零,看 0 号异常处理
#    make test-pgfault 故意访问没映射的地址,看 14 号页错误 + CR2
#    make test-kbd    用 monitor 的 sendkey 真按键,验证键盘中断 + 回显
#    make test-shell  真键盘输入一串命令,验证 shell 的命令/滚屏/清屏
#    make test-hd-font 硬盘镜像:字库从磁盘读、FAT16 读/写、run 跑磁盘上的程序
#                     (测完还会把镜像当块设备离线解析一遍,证明字节真落盘了)
#    make test-hd32   同一个内核 + FAT32 分区(88 MB),验证 BPB 自动认 32 位 FAT
#    make hd32        自己开窗口跑 FAT32 镜像玩
#    make div         构建"开机就除零"的镜像,自己 qemu 跑着看
#    make clean      清干净
#
#  软盘已退役(2026-12):所有镜像一律按 IDE 硬盘启动,不再走软盘 CHS 路径。
#  异常处理同理 —— 不主动踩一脚,永远不知道 IDT 装对没有。
#
#  需要: nasm、qemu-system-i386(测试)/qemu-system-x86_64(交互运行,支持 start64)、python3
#  改代码看: boot/boot.asm(引导)、kernel/*.asm(内核)
# ============================================================================

NASM    := nasm
# 字库源:子集(已入库,make font 离线可用)和完整字库(font/.cache/,不入库)
UNIFONT_HEX ?= font/unifont-subset.hex
UNIFONT_FULL ?= font/.cache/unifont_all.hex
# 磁盘字库(完整 Unifont 抽出来的字形范围):ASCII/拉丁/希腊/标点/数学/箭头/几何/各类符号(颜文字素材) + CJK + 韩文 + 全角 + 部分 Emoji
FULL_FONT_RANGES := 0x20-0x7E,0xA0-0xFF,0x2B0-0x2FF,0x370-0x3FF,0x2000-0x206F,0x2100-0x214F,0x2190-0x21FF,0x2200-0x22FF,0x2300-0x23FF,0x2500-0x257F,0x2580-0x259F,0x25A0-0x25FF,0x2600-0x26FF,0x2700-0x27BF,0x3000-0x30FF,0x3400-0x4DBF,0x4E00-0x9FFF,0xAC00-0xD7AF,0xFE30-0xFE4F,0xFE50-0xFE6F,0xFF00-0xFFEF,0xFFFD-0xFFFD,0x1F300-0x1F64F
# 交互运行默认用 x86_64 模拟器:CPU 模型支持长模式(start64 才能进 64 位内核);
# 32 位内核在 x86_64 模拟器里行为一致。测试脚本(tests/qemu_test.py)自己按用例选
# i386/x86_64,不受这里影响。
QEMU    ?= qemu-system-x86_64
QEMU_CPU ?= -cpu qemu64
BUILD   := build
.DEFAULT_GOAL := all
# 注释必须单独成行!写在同一行时,`#` 前面的空格会算进变量值,
# 值末尾的空格会把 `-drive file=$(HDIMG),format=raw` 劈成两个参数(make hd 就报
# "drive with bus=0, unit=0 (index=0) exists")。见 makefile-check 目标。
# 裸内核镜像(1.44 MB,无字库; 软盘已退役,现按 IDE 硬盘挂载)
IMG     := $(BUILD)/kkernel.img
# 硬盘镜像(16 MB,带完整字库)
HDIMG   := $(BUILD)/kkernel-hd.img
# QMP socket:`make hd` / `make hd32` 把它开在这儿,
# tools/text2alt.py --send 就靠它把中文/日文/韩文打进去(见该脚本的说明)
QMP_SOCK := $(BUILD)/qmp.sock
# RTC 给虚拟机的"现在几点":QEMU 默认 base=utc,guest 里 date 打出来会比你墙上钟少 8 小时。
# 加了这个,窗口里看到的 CMOS 时间就是你本机时间(测试台自己起 QEMU,不受影响)
RTC_ARG := -rtc base=localtime
# 给虚拟机上插一个 USB 键盘:让 pci 命令有东西可看,
# 以后 USB 驱动就靠它当第一个真设备。
# 打开机器自带的 USB 控制器(PIIX3 UHCI,落在 00:01.2),但**先不插设备**:
#   ⚠️ 两个坑都踩过:① 只写 `-device usb-kbd` 会报 "No 'usb-bus' bus found for device
#      'usb-kbd'" 直接退出(pc 机器不会自己造控制器,-usb 才会挂默认那个);
#   ② 一旦真插上 usb-kbd,QEMU 的 sendkey 就改投 USB 键盘去了 —— 窗口里
#      PS/2 键盘(我们的驱动)一个字都收不到,shell 像是死了。
#   等 USB 驱动能用了,再自己加 `-device usb-kbd` 上去看设备枚举。
USB_ARG := -usb
DIV_IMG    := $(BUILD)/kkernel-div.img

BOOT_SRC    := boot/boot.asm
KERNEL_SRCS := $(wildcard kernel/*.asm)
# 内核 incbin 了字模、%include 了映射表 —— 它们变了也必须重编内核,
# 不然 make 会说"无事可做",你改了字库却看到的还是老字模(这个坑踩过一次)
FONT_DEPS   := font/vga-font.bin font/vga-zh-map.asm font/vga-zh-strings.asm
# asm 写的程序(progs/*.asm → nasm → 平铺二进制)
PROGS       := HELLO.BIN COUNT.BIN CALC.BIN EDIT.BIN TOUCH.BIN HANG.BIN \
               RING3.BIN FAULT.BIN STACK.BIN

# ---- C 写的程序(progs/*.c):有 gcc 的多架构支持就编,没有就跳过 ----
# 为什么单独探测:gcc -m32 需要 gcc-multilib,没装的话不该让整个 make 挂掉 ——
# 汇编那部分是自足的,别人 clone 下来照样能玩。
CC          := gcc
CC_OK       := $(shell $(CC) -m32 -ffreestanding -c -x c /dev/null -o /dev/null 2>/dev/null && echo yes)
C_CFLAGS    := -m32 -std=gnu89 -ffreestanding -fno-pic -fno-stack-protector \
               -fno-asynchronous-unwind-tables -fno-builtin -nostdlib -O2 -Wall \
               -Iinclude -Ilib -Wno-unused-parameter -Wno-comment
C_LD        := ld -m elf_i386 -T lib/kkernel.ld
CRT0_OBJ    := $(BUILD)/crt0.o
MINIC_OBJ   := $(BUILD)/minic.o
# TCC 链接 ELF 用的最小 crt(见 lib/crt_tcc.asm)
CRT_TCC_OBJ := $(BUILD)/crt_tcc.o
ifeq ($(CC_OK),yes)
C_PROGS     := CHELLO.BIN PLAY.BIN RNGTEST.BIN P2TEST.BIN FPU.BIN FCALC.BIN ECHO.BIN MEMTEST.BIN IOTEST.BIN \
               WC.BIN UPPER.BIN GREP.BIN HEAD.BIN MINE.BIN FORK.BIN \
               PRIO.BIN SLEEPY.BIN CONCUR.BIN SWAPTEST.BIN RACEWAIT.BIN
else
C_PROGS     :=
endif

# 扩展:TCC(系统内 C 编译器,移植版住在 extensions/tcc)。
# 它靠宿主机 gcc -m32 交叉编译成 KKernel 平铺 BIN;kkinc/ 给 TCC 源码提供
# 一份"能糊弄过去"的 libc 头文件,真正链接的是 build/minic.o。
# 依赖:  gcc-multilib (32 位 gcc)。读 extensions/tcc/README.md。
TCCPORT    := extensions/tcc
TCCSRC     := $(TCCPORT)/src
GCC_INC    := $(shell $(CC) -print-file-name=include)
TCC_CFLAGS := -m32 -std=gnu99 -O1 -fno-strict-aliasing -fno-pic -nostdinc \
              -isystem $(GCC_INC) -I$(TCCSRC) -I$(TCCPORT)/kkinc -Iinclude -Ilib

$(BUILD)/kkmain.o: $(TCCPORT)/kkmain.c | $(BUILD)
	$(CC) $(TCC_CFLAGS) -c $< -o $@

$(BUILD)/tcc.o: $(wildcard $(TCCSRC)/*.c) $(wildcard $(TCCSRC)/*.h) | $(BUILD)
	$(CC) $(TCC_CFLAGS) -c $(TCCSRC)/tcc.c -o $@

$(BUILD)/TCC.BIN: $(BUILD)/kkmain.o $(BUILD)/tcc.o $(CRT0_OBJ) $(MINIC_OBJ)
	$(C_LD) $(CRT0_OBJ) $(BUILD)/kkmain.o $(BUILD)/tcc.o $(MINIC_OBJ) -o $@

# TCC 在系统内链接程序时用的最小 crt(elf32 目标文件,不是平铺 BIN)
$(CRT_TCC_OBJ): lib/crt_tcc.asm | $(BUILD)
	$(NASM) -f elf32 $< -o $@ -l $(BUILD)/crt_tcc.lst
	@printf '   TCC crt: %s 字节\n' "$$(stat -c %s $@)"

# 扩展:vi(STEVIE 公版 vi 克隆,现在住在 extensions/vi)。
# 默认构建**不含**它 —— 扩展是可选玩具,main 线不该被它拖住;`make ext` 才构建。
VI_OBJS     := $(addprefix $(BUILD)/vi/,$(notdir $(patsubst %.c,%.o,$(wildcard extensions/vi/*.c))))

PROG_BINS   := $(addprefix $(BUILD)/,$(PROGS) $(C_PROGS))

.PHONY: all run run-font font-full hd hd32 ext ext-img run-ext subset test makefile-check docs-check k64 test-k64 test-hda test-proc test-div test-pgfault test-kbd test-shell test-smp test-hd-font test-hd32 test-mine test-posix test-tty test-login test-sched test-jobctl test-wait-race test-swap test-usb test-usb-kbd test-usb-rw test-usb-rw32 test-usb-ehci test-usb-hotplug div font clean lst cc-check pinyin

all: $(IMG) $(HDIMG)

# 看一眼 C 工具链在不在(不在就给一句人话,而不是一堆 ld 报错)
cc-check:
	@if [ "$(CC_OK)" = "yes" ]; then \
	    echo "C 工具链: OK ($(CC) -m32),C 程序: $(if $(C_PROGS),$(C_PROGS),无)"; \
	else \
	    echo "C 工具链: 缺 32 位支持 —— C 程序会被跳过(汇编那部分不受影响)。"; \
	    echo "  Debian/Ubuntu:  sudo apt install gcc-multilib"; \
	fi

$(BUILD):
	@mkdir -p $(BUILD)

$(BUILD)/boot.bin: $(BOOT_SRC) | $(BUILD)
	$(NASM) -f bin $< -o $@ -l $(BUILD)/boot.lst
	@printf '   引导扇区: %s 字节 (必须 512)\n' "$$(stat -c %s $@)"

# USE_CUSTOM_FONT=1 时启用实验中的自定义字模(见 font/README.md)
NASM_DEFS := $(if $(USE_CUSTOM_FONT),-DUSE_CUSTOM_FONT=1)

$(BUILD)/mainpage.inc: mainpage.html tools/embed_html.py | $(BUILD)
	python3 tools/embed_html.py mainpage.html $@

$(BUILD)/kernel.bin: $(KERNEL_SRCS) $(FONT_DEPS) $(BUILD)/mainpage.inc | $(BUILD)
	$(NASM) -f bin -I kernel/ -I $(BUILD) $(NASM_DEFS) kernel/start.asm -o $@ -l $(BUILD)/kernel.lst
	@printf '   内核:     %s 字节\n' "$$(stat -c %s $@)"

# ---- 64 位内核(x86-64 Phase 1 MVP):独立的平铺镜像,被 FAT 镜像放进 BIN/K64.BIN ----
# 32 位内核的 start64 命令把它读进 0x200000 再切长模式跳过去。
# ASCII 字模用经典 VGA437 8x16(kernel64/vga437.bin,从 VGA option ROM 提取);
# 汉字字库太大放不进 K64,启动时从盘上读完整 Unifont(kernel64/font.asm)。
K64_SRCS    := $(wildcard kernel64/*.asm)

$(BUILD)/K64.BIN: $(K64_SRCS) kernel64/vga437.bin | $(BUILD)
	$(NASM) -f bin -I kernel64/ kernel64/start.asm -o $@ -l $(BUILD)/k64.lst
	@printf '   64 位内核: %s 字节\n' "$$(stat -c %s $@)"

k64: $(BUILD)/K64.BIN
	@printf '   64 位内核: %s(%s 字节)\n' "$(BUILD)/K64.BIN" "$$(stat -c %s $(BUILD)/K64.BIN)"

# ---- POSIX 转译层(P1):int 0x80 测试程序(裸汇编 ELF,i386 Linux ABI)----
#  内核侧 kernel/posix.asm 提供 int 0x80;测试程序是**真的 ELF**(和 TCC 产物一个
#  装载路径),链接地址必须从 0x120000 起(KKernel ELF 装载器的程序窗口)。
#  -n(nmagic):不要让 ld 在 0x120000 下面再塞一个映射 ELF 头的 PT_LOAD 段,
#  否则 elf_load 会往 0x11F000(内核参数块)拷东西;整个 ELF 只留一个 0x120000 起的段。
POSIX_DIR    := $(BUILD)/posix
P1_HELLO_ELF := $(POSIX_DIR)/P1_HELLO.ELF
P2_FILE_ELF  := $(POSIX_DIR)/P2_FILE.ELF
P2_BRK_ELF   := $(POSIX_DIR)/P2_BRK.ELF
P2_DATA_TXT  := $(POSIX_DIR)/P2_DATA.TXT
P3_STAT_ELF  := $(POSIX_DIR)/P3_STAT.ELF
P3_DENTS_ELF := $(POSIX_DIR)/P3_DENTS.ELF
P3_TIME_ELF  := $(POSIX_DIR)/P3_TIME.ELF
P4_FORK_ELF  := $(POSIX_DIR)/P4_FORK.ELF
P4_KILL_ELF  := $(POSIX_DIR)/P4_KILL.ELF
P4_EXEC_ELF  := $(POSIX_DIR)/P4_EXEC.ELF
LD32         := ld -m elf_i386

$(POSIX_DIR):
	@mkdir -p $(POSIX_DIR)

$(POSIX_DIR)/p1_hello.o: tools/posix/p1_hello.asm | $(POSIX_DIR)
	$(NASM) -f elf32 $< -o $@ -l $(POSIX_DIR)/p1_hello.lst

$(P1_HELLO_ELF): $(POSIX_DIR)/p1_hello.o | $(POSIX_DIR)
	$(LD32) -static -n -Ttext=0x120000 -e _start --build-id=none -o $@ $<
	@printf '   POSIX 测试程序: %s %s 字节\n' "$@" "$$(stat -c %s $@)"

$(POSIX_DIR)/p2_file.o: tools/posix/p2_file.asm | $(POSIX_DIR)
	$(NASM) -f elf32 $< -o $@ -l $(POSIX_DIR)/p2_file.lst

$(P2_FILE_ELF): $(POSIX_DIR)/p2_file.o | $(POSIX_DIR)
	$(LD32) -static -n -Ttext=0x120000 -e _start --build-id=none -o $@ $<
	@printf '   POSIX 测试程序: %s %s 字节\n' "$@" "$$(stat -c %s $@)"

$(POSIX_DIR)/p2_brk.o: tools/posix/p2_brk.asm | $(POSIX_DIR)
	$(NASM) -f elf32 $< -o $@ -l $(POSIX_DIR)/p2_brk.lst

$(P2_BRK_ELF): $(POSIX_DIR)/p2_brk.o | $(POSIX_DIR)
	$(LD32) -static -n -Ttext=0x120000 -e _start --build-id=none -o $@ $<
	@printf '   POSIX 测试程序: %s %s 字节\n' "$@" "$$(stat -c %s $@)"

# P2 测试数据:open/read 的目标文本文件(内容固定)
$(P2_DATA_TXT): | $(POSIX_DIR)
	@printf 'p2 data ok\n' > $@

$(POSIX_DIR)/p3_stat.o: tools/posix/p3_stat.asm | $(POSIX_DIR)
	$(NASM) -f elf32 $< -o $@ -l $(POSIX_DIR)/p3_stat.lst

$(P3_STAT_ELF): $(POSIX_DIR)/p3_stat.o | $(POSIX_DIR)
	$(LD32) -static -n -Ttext=0x120000 -e _start --build-id=none -o $@ $<
	@printf '   POSIX 测试程序: %s %s 字节\n' "$@" "$$(stat -c %s $@)"

$(POSIX_DIR)/p3_dents.o: tools/posix/p3_dents.asm | $(POSIX_DIR)
	$(NASM) -f elf32 $< -o $@ -l $(POSIX_DIR)/p3_dents.lst

$(P3_DENTS_ELF): $(POSIX_DIR)/p3_dents.o | $(POSIX_DIR)
	$(LD32) -static -n -Ttext=0x120000 -e _start --build-id=none -o $@ $<
	@printf '   POSIX 测试程序: %s %s 字节\n' "$@" "$$(stat -c %s $@)"

$(POSIX_DIR)/p3_time.o: tools/posix/p3_time.asm | $(POSIX_DIR)
	$(NASM) -f elf32 $< -o $@ -l $(POSIX_DIR)/p3_time.lst

$(P3_TIME_ELF): $(POSIX_DIR)/p3_time.o | $(POSIX_DIR)
	$(LD32) -static -n -Ttext=0x120000 -e _start --build-id=none -o $@ $<
	@printf '   POSIX 测试程序: %s %s 字节\n' "$@" "$$(stat -c %s $@)"

$(POSIX_DIR)/p4_fork.o: tools/posix/p4_fork.asm | $(POSIX_DIR)
	$(NASM) -f elf32 $< -o $@ -l $(POSIX_DIR)/p4_fork.lst

$(P4_FORK_ELF): $(POSIX_DIR)/p4_fork.o | $(POSIX_DIR)
	$(LD32) -static -n -Ttext=0x120000 -e _start --build-id=none -o $@ $<
	@printf '   POSIX 测试程序: %s %s 字节\n' "$@" "$$(stat -c %s $@)"

$(POSIX_DIR)/p4_kill.o: tools/posix/p4_kill.asm | $(POSIX_DIR)
	$(NASM) -f elf32 $< -o $@ -l $(POSIX_DIR)/p4_kill.lst

$(P4_KILL_ELF): $(POSIX_DIR)/p4_kill.o | $(POSIX_DIR)
	$(LD32) -static -n -Ttext=0x120000 -e _start --build-id=none -o $@ $<
	@printf '   POSIX 测试程序: %s %s 字节\n' "$@" "$$(stat -c %s $@)"

$(POSIX_DIR)/p4_exec.o: tools/posix/p4_exec.asm | $(POSIX_DIR)
	$(NASM) -f elf32 $< -o $@ -l $(POSIX_DIR)/p4_exec.lst

$(P4_EXEC_ELF): $(POSIX_DIR)/p4_exec.o | $(POSIX_DIR)
	$(LD32) -static -n -Ttext=0x120000 -e _start --build-id=none -o $@ $<
	@printf '   POSIX 测试程序: %s %s 字节\n' "$@" "$$(stat -c %s $@)"

$(BUILD)/stub.bin: kernel/stub.asm | $(BUILD)
	$(NASM) -f bin kernel/stub.asm -o $@ -l $(BUILD)/stub.lst
	@printf '   实模式stub: %s 字节\n' "$$(stat -c %s $@)"

$(IMG): $(BUILD)/boot.bin $(BUILD)/stub.bin $(BUILD)/kernel.bin tools/mkimg.py
	python3 tools/mkimg.py $(BUILD)/boot.bin $(BUILD)/stub.bin $(BUILD)/kernel.bin $(IMG)

# 硬盘镜像:多一个磁盘字库(内核启动时用 ATA PIO 读进内存)
# 磁盘上的示例程序:nasm 编成平铺二进制,再被 mkfat 塞进 FAT16 分区
$(BUILD)/%.BIN: progs/%.asm | $(BUILD)
	$(NASM) -f bin $< -o $@
	@printf '   程序: %s %s 字节\n' "$@" "$$(stat -c %s $@)"

# ---- C 程序的构建链:crt0.asm(elf32)→ 程序 → 迷你 libc → ld 出平铺二进制 ----
$(CRT0_OBJ): lib/crt0.asm | $(BUILD)
	$(NASM) -f elf32 $< -o $@

$(MINIC_OBJ): lib/minic.c lib/minic.h include/kkernel.h | $(BUILD)
	$(CC) $(C_CFLAGS) -c $< -o $@

# STEVIE 的每个源文件(注意这条要写在通用 progs/%.c 规则前面)
$(BUILD)/vi/%.o: extensions/vi/%.c lib/minic.h include/kkernel.h | $(BUILD)
	@mkdir -p $(BUILD)/vi
	$(CC) $(C_CFLAGS) -Iextensions/vi -c $< -o $@

$(BUILD)/%.o: progs/%.c include/kkernel.h lib/minic.h | $(BUILD)
	$(CC) $(C_CFLAGS) -c $< -o $@

# ★ PLAY.C 是**大写**后缀(和 progs/ 里那几个 .asm 一个命名习惯),而 gcc 看见 .C
#   会当成 C++ 编 —— 那样 -std=gnu89、隐式 void* 转换这些立刻全是错。所以这条规则
#   显式写 -x c:语言由规则定,不由后缀名说了算。
$(BUILD)/PLAY.o: progs/PLAY.C include/kkernel.h lib/minic.h | $(BUILD)
	$(CC) $(C_CFLAGS) -x c -c $< -o $@

# MINE.C 同样是大写后缀(扫雷,见 progs/MINE.C 开头的注释)
$(BUILD)/MINE.o: progs/MINE.C include/kkernel.h lib/minic.h | $(BUILD)
	$(CC) $(C_CFLAGS) -x c -c $< -o $@

# RACEWAIT.C 同样是大写后缀(Phase D wait-race 并发 wait 压力测试)
$(BUILD)/RACEWAIT.o: progs/RACEWAIT.C include/kkernel.h lib/minic.h | $(BUILD)
	$(CC) $(C_CFLAGS) -x c -c $< -o $@

$(BUILD)/%.BIN: $(BUILD)/%.o $(CRT0_OBJ) $(MINIC_OBJ) lib/kkernel.ld
	$(C_LD) $(CRT0_OBJ) $< $(MINIC_OBJ) -o $@ 2>/dev/null
	@printf '   C 程序: %s %s 字节(链接地址 0x120000)\n' "$@" "$$(stat -c %s $@)"

# vi 扩展:STEVIE 核心 + 迷你 libc + crt0(只有 `make ext` 才会构建)
$(BUILD)/VI.BIN: $(VI_OBJS) $(CRT0_OBJ) $(MINIC_OBJ) lib/kkernel.ld
	$(C_LD) $(CRT0_OBJ) $(MINIC_OBJ) $(VI_OBJS) -o $@
	@printf '   C 程序: %s %s 字节(STEVIE 移植,链接地址 0x120000)\n' "$@" "$$(stat -c %s $@)"

# 注意 progs/README.TXT、progs/NOTES.TXT 也要当依赖:改了它们镜像就得重做,
# 不然测试会拿"旧内容"去比新文件,报个莫名其妙的字节数不一致(踩过)
# 造一批小文件,用来测试目录簇链(8MB 分区 2 扇区/簇 = 32 项;"."+".."占 2 个,
# 所以 32 个文件 = 第一簇 30 项 + 第二簇 2 项,必须走簇链才列得全)
$(BUILD)/bigdir/.stamp: | $(BUILD)
	@mkdir -p $(BUILD)/bigdir
	@for i in $$(seq -w 0 31); do printf 'file %s\n' "$$i" > $(BUILD)/bigdir/f$$i.txt; done
	@touch $@

# 用 make 自己的 $(shell ...) 生成清单:以前写成 recipe 里的 shell 循环,
# 一旦 `seq`/引号在某个环境里不合适,清单就变成空的 → mkfat 收到怪名字
# (比如 BIGDIR/F.TXT),根目录里的文件全乱(踩过)。
BIGDIR_SPECS := $(foreach i,$(shell seq -w 0 31),TEST/BIGDIR/F$(i).TXT=$(BUILD)/bigdir/f$(i).txt)

# 输入法用的拼音表:常用字 + 单字读音(wordfreq 按频次排、pypinyin 取读音)。
# 需要 pypinyin/wordfreq 才有数据;装不上就生成一个空表(输入法自动关掉),不影响编译。
PINYIN_BIN := $(BUILD)/PINYIN.BIN

# 仓库里带了生成好的 progs/PINYIN.BIN(约 33 KB / 6000 常用字),没有 python 依赖也能编译。
# 想换词表:装好 pypinyin + wordfreq 后跑 `make pinyin` 重新生成再提交。
$(PINYIN_BIN): progs/PINYIN.BIN tools/mkpinyin.py | $(BUILD)
	@cp progs/PINYIN.BIN $@ 2>/dev/null || python3 tools/mkpinyin.py 6000 $@ 2>/dev/null || \
	    { echo "PINYIN.BIN: 没有词表也没有 python 依赖,生成空表(输入法会自己关掉)"; \
	      printf 'PIME\000\000\000\000\000\000\000\000' > $@; }

pinyin:
	python3 tools/mkpinyin.py 6000 progs/PINYIN.BIN

# ---------------------------------------------------------------------------
#  C 模块:SSL/TLS(extensions/tls，内核加载到 0x00800000 执行)
#  源码树里带了 BearSSL(extensions/tls/bearssl)，不依赖联网。
# ---------------------------------------------------------------------------
TLSBIN := $(BUILD)/TLS.BIN
TLS_SRCS := extensions/tls/build.sh extensions/tls/crt0.S extensions/tls/kk_libc.c \
            extensions/tls/tls_main.c extensions/tls/ca_anchors.c \
            extensions/tls/gen_ca_anchors.py extensions/tls/link.ld \
            $(wildcard extensions/tls/kkinc/*.h) $(wildcard extensions/tls/kkinc/sys/*.h)

$(TLSBIN): $(TLS_SRCS) | $(BUILD)
	BEARSSL=$(CURDIR)/extensions/tls/bearssl OUT=$(BUILD) bash extensions/tls/build.sh

# ---------------------------------------------------------------------------
#  镜像里的文件系统布局:根目录只留子目录,不再散落文件。
#  名字带 A/B/C.TXT=hostpath 就是放进子目录(mkfat 自动建父目录);
#  以 / 结尾的名字是"建一个空目录"。
#    /BIN   程序、TCC                     /LIB   .o 中间文件
#    /SYS   配置与数据(RC.CONF/拼音表)    /DOCS  文档与演示文本
#    /SRC   C 源码示例                    /TEST  测试用(大目录/长名/子目录程序)
# ---------------------------------------------------------------------------
TCCINC_FILES := $(foreach h,$(notdir $(wildcard tccinc/*.h)),INCLUDE/$(h)=tccinc/$(h))

MKFAT_FILES := BIN/ BIN/K64.BIN=$(BUILD)/K64.BIN BIN/TCC.BIN=$(BUILD)/TCC.BIN BIN/TLS.BIN=$(TLSBIN) \
	    $(foreach p,$(PROGS) $(C_PROGS),BIN/$(p)=$(BUILD)/$(p)) \
	    LIB/ LIB/CRT_TCC.O=$(CRT_TCC_OBJ) LIB/MINIC.O=$(MINIC_OBJ) \
	    SYS/ SYS/RC.CONF=progs/RC.CONF SYS/CMD.CONF=progs/CMD.CONF SYS/PINYIN.BIN=$(PINYIN_BIN) \
	    DOCS/ DOCS/README.TXT=progs/README.TXT DOCS/NOTES.TXT=progs/NOTES.TXT \
	    DOCS/ZH.TXT=progs/ZH.TXT DOCS/EN.TXT=progs/EN.TXT DOCS/JPKR.TXT=progs/JPKR.TXT \
	    DOCS/NOTE.TXT=progs/NOTES.TXT DOCS/Long_Note.txt=progs/NOTES.TXT \
	    SRC/ SRC/T1.C=progs/T1.C SRC/T2.C=progs/T2.C SRC/TCC_INC.C=progs/TCC_INC.C \
	    TEST/ TEST/HELLO.BIN=$(BUILD)/HELLO.BIN TEST/P1_HELLO.ELF=$(P1_HELLO_ELF) \
	    TEST/P2_FILE.ELF=$(P2_FILE_ELF) TEST/P2_BRK.ELF=$(P2_BRK_ELF) TEST/P2_DATA.TXT=$(P2_DATA_TXT) \
	    TEST/P3_STAT.ELF=$(P3_STAT_ELF) TEST/P3_DENTS.ELF=$(P3_DENTS_ELF) TEST/P3_TIME.ELF=$(P3_TIME_ELF) \
	    TEST/P4_FORK.ELF=$(P4_FORK_ELF) TEST/P4_KILL.ELF=$(P4_KILL_ELF) TEST/P4_EXEC.ELF=$(P4_EXEC_ELF) \
	    TEST/LONGNAME_TEST.txt=progs/README.TXT \
	    TEST/BIGDIR/ $(BIGDIR_SPECS) \
	    DEV/ DEV/README.TXT=progs/DEV_README.TXT \
	    DEV/NULL=progs/DEV_NODE.txt DEV/ZERO=progs/DEV_NODE.txt \
	    DEV/RANDOM=progs/DEV_NODE.txt DEV/RTC=progs/DEV_NODE.txt \
	    DEV/CON=progs/DEV_NODE.txt DEV/DEVICES=progs/DEV_NODE.txt \
	    MNT/ MNT/README.TXT=progs/UPDATE_SOON.txt \
	    INCLUDE/ $(TCCINC_FILES)

$(HDIMG): $(BUILD)/boot.bin $(BUILD)/stub.bin $(BUILD)/kernel.bin $(CRT_TCC_OBJ) $(MINIC_OBJ) font/full-kkf.bin \
          $(PINYIN_BIN) $(BUILD)/K64.BIN $(P1_HELLO_ELF) $(P2_FILE_ELF) $(P2_BRK_ELF) $(P2_DATA_TXT) \
          $(P3_STAT_ELF) $(P3_DENTS_ELF) $(P3_TIME_ELF) $(P4_FORK_ELF) $(P4_KILL_ELF) $(P4_EXEC_ELF) $(BUILD)/TCC.BIN $(TLSBIN) \
          $(PROG_BINS) progs/README.TXT progs/NOTES.TXT progs/RC.CONF progs/CMD.CONF progs/JPKR.TXT progs/ZH.TXT progs/EN.TXT \
          progs/DEV_README.TXT progs/DEV_NODE.txt progs/TCC_INC.C tools/mkimg.py tools/mkfat.py \
          $(wildcard tccinc/*.h) \
          $(BUILD)/bigdir/.stamp
	python3 tools/mkimg.py $(BUILD)/boot.bin $(BUILD)/stub.bin $(BUILD)/kernel.bin $(HDIMG) font/full-kkf.bin
	python3 tools/mkfat.py $(HDIMG) 6144 8 $(MKFAT_FILES)

# ---------------------------------------------------------------------------
#  TTY 向导测试镜像:和 HDIMG 一样,但 FAT 里**不放** SYS/RC.CONF ——
#  开机内核发现没有 console.ctrl / console.charset,就会启动两问向导。
#  (向导会把答案写回镜像里的 SYS/RC.CONF,所以每次测试都重建镜像。)
# ---------------------------------------------------------------------------
TTY_IMG := $(BUILD)/kkernel-tty.img
TTY_MKFAT_FILES := $(filter-out SYS/RC.CONF=progs/RC.CONF,$(MKFAT_FILES))

$(TTY_IMG): $(BUILD)/boot.bin $(BUILD)/stub.bin $(BUILD)/kernel.bin $(CRT_TCC_OBJ) $(MINIC_OBJ) font/full-kkf.bin \
          $(PINYIN_BIN) $(BUILD)/K64.BIN $(BUILD)/TCC.BIN $(TLSBIN) \
          $(PROG_BINS) progs/README.TXT progs/NOTES.TXT progs/RC.CONF progs/CMD.CONF progs/JPKR.TXT progs/ZH.TXT progs/EN.TXT \
          progs/DEV_README.TXT progs/DEV_NODE.txt progs/TCC_INC.C tools/mkimg.py tools/mkfat.py \
          $(wildcard tccinc/*.h) \
          $(BUILD)/bigdir/.stamp
	python3 tools/mkimg.py $(BUILD)/boot.bin $(BUILD)/stub.bin $(BUILD)/kernel.bin $(TTY_IMG) font/full-kkf.bin
	python3 tools/mkfat.py $(TTY_IMG) 6144 8 $(TTY_MKFAT_FILES)

hd: $(HDIMG)
	@rm -f $(QMP_SOCK)
	$(QEMU) $(QEMU_CPU) -drive file=$(HDIMG),format=raw,if=ide,index=0 -boot c -qmp unix:$(QMP_SOCK),server,nowait $(RTC_ARG) $(USB_ARG)

# ---------------------------------------------------------------------------
#  FAT32 版镜像:同一个内核(BPB 自动认 FAT16/FAT32),只是分区格式不一样。
#  FAT32 要求 ≥ 65525 个簇,8 MB 的分区凑不出来,所以镜像开到 96 MB、分区 88 MB。
# ---------------------------------------------------------------------------
HD32IMG := $(BUILD)/kkernel-hd32.img

$(HD32IMG): $(BUILD)/boot.bin $(BUILD)/stub.bin $(BUILD)/kernel.bin $(CRT_TCC_OBJ) $(MINIC_OBJ) font/full-kkf.bin progs/JPKR.TXT progs/ZH.TXT progs/EN.TXT \
            $(PINYIN_BIN) $(BUILD)/K64.BIN $(P1_HELLO_ELF) $(P2_FILE_ELF) $(P2_BRK_ELF) $(P2_DATA_TXT) \
            $(P3_STAT_ELF) $(P3_DENTS_ELF) $(P3_TIME_ELF) $(P4_FORK_ELF) $(P4_KILL_ELF) $(P4_EXEC_ELF) $(PROG_BINS) progs/README.TXT progs/NOTES.TXT progs/RC.CONF progs/CMD.CONF \
            progs/DEV_README.TXT progs/DEV_NODE.txt progs/TCC_INC.C tools/mkimg.py tools/mkfat.py \
            $(wildcard tccinc/*.h) \
            $(BUILD)/bigdir/.stamp
	python3 tools/mkimg.py $(BUILD)/boot.bin $(BUILD)/stub.bin $(BUILD)/kernel.bin $(HD32IMG) \
	    font/full-kkf.bin --disk-mb 96
	python3 tools/mkfat.py $(HD32IMG) 6144 88 --fat32 $(MKFAT_FILES)

hd32: $(HD32IMG)
	@rm -f $(QMP_SOCK)
	$(QEMU) $(QEMU_CPU) -drive file=$(HD32IMG),format=raw,if=ide,index=0 -boot c -qmp unix:$(QMP_SOCK),server,nowait $(RTC_ARG) $(USB_ARG)

# ---------------------------------------------------------------------------
#  扩展:不进默认构建/默认镜像的东西(现在就一个 vi)
#    make ext        构建所有扩展 → $(BUILD)/ext/*.BIN
#    make ext-img    做一张"默认镜像 + 扩展"的镜像
#    make run-ext    构建 + 启动那张镜像
#  加新扩展:把源码放 extensions/<名字>/,在 EXT_BINS 里加一行就行。
# ---------------------------------------------------------------------------
EXT_BINS    := $(BUILD)/VI.BIN
EXT_IMG     := $(BUILD)/kkernel-hd-ext.img

ext: $(EXT_BINS)

$(EXT_IMG): $(EXT_BINS) $(HDIMG)
	cp $(HDIMG) $@
	python3 tools/mkfat.py $@ 6144 8 $(MKFAT_FILES) $(foreach b,$(notdir $(EXT_BINS)),BIN/$(b)=$(BUILD)/$(b))

ext-img: $(EXT_IMG)

run-ext: $(EXT_IMG)
	$(QEMU) $(QEMU_CPU) -drive file=$(EXT_IMG),format=raw,if=ide,index=0 -boot c $(RTC_ARG)

test-hd32: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── FAT32 镜像:同一套内核,BPB 自动认 32 位 FAT ──"
	$(MAKE) -s -B $(HD32IMG)
	python3 -u tests/qemu_test.py $(HD32IMG) --hda --fontdisk --fat32 --font font/full-kkf.bin

# 先强制重建镜像:上一轮测试往盘里写的 TEST.TXT / NEWFILE.TXT 会留在这儿,
# 第二次跑就变成"编辑器把内容追加了一遍",测试自己就不干净了
test-hd-font: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── 硬盘镜像:磁盘字库 + FAT16 读写 + 计算器 + 编辑器 ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin

# 两个"开机就炸"的镜像:自测代码用 -D 开关才编进去,正常镜像里没有
$(BUILD)/kernel-div.bin: $(KERNEL_SRCS) $(FONT_DEPS) | $(BUILD)
	$(NASM) -f bin -I kernel/ -I $(BUILD) -DSELFTEST_FAULT=1 kernel/start.asm -o $@ -l $(BUILD)/kernel-div.lst

$(DIV_IMG): $(BUILD)/boot.bin $(BUILD)/stub.bin $(BUILD)/kernel-div.bin tools/mkimg.py
	python3 tools/mkimg.py $(BUILD)/boot.bin $(BUILD)/stub.bin $(BUILD)/kernel-div.bin $(DIV_IMG)

run: $(IMG)
	$(QEMU) $(QEMU_CPU) -drive file=$(IMG),format=raw,if=ide,index=0 -boot c $(RTC_ARG)

# 带自定义点阵字模的实验版(见 font/README.md;默认构建不启用)
run-font:
	$(MAKE) -B build/kernel.bin USE_CUSTOM_FONT=1
	$(MAKE) $(IMG)
	$(QEMU) $(QEMU_CPU) -drive file=$(IMG),format=raw,if=ide,index=0 -boot c $(RTC_ARG)

div: $(DIV_IMG)
	$(QEMU) $(QEMU_CPU) -drive file=$(DIV_IMG),format=raw,if=ide,index=0 -boot c $(RTC_ARG)

# 从上游 .hex 重新生成字模 / 映射 / 文案(需要先下 unifont 的 .hex,见 font/README.md)
# 从完整字库重新抽子集(需要先有 font/.cache/unifont_all.hex,见 font/README.md)
subset: tools/unifont2bin.py font/charset.txt font/charset-cjk.txt font/charset-extra.txt
	@test -f $(UNIFONT_FULL) || { \
	    echo "缺 $(UNIFONT_FULL) —— 从 USTC 镜像下一个:"; \
	    echo "  mkdir -p font/.cache && curl -o font/.cache/unifont_all.hex.gz \\"; \
	    echo "    https://mirrors.ustc.edu.cn/gnu/unifont/unifont-18.0.01/unifont_all-18.0.01.hex.gz"; \
	    echo "  gunzip -c font/.cache/unifont_all.hex.gz > $(UNIFONT_FULL)"; exit 1; }
	python3 tools/mkfontsubset.py $(UNIFONT_FULL) font/unifont-subset.hex font/charset-all.txt

# 从完整 Unifont .hex 重新生成磁盘字库(需要 font/.cache/unifont_all.hex,见 font/README.md)
font-full:
	@test -f $(UNIFONT_FULL) || { echo "缺 $(UNIFONT_FULL) —— 见 font/README.md 的下载说明"; exit 1; }
	python3 tools/unifont2bin.py --hex $(UNIFONT_FULL) --ranges "$(FULL_FONT_RANGES)" --out font/full-kkf.bin

font: tools/unifont2bin.py font/charset.txt font/strings.txt
	python3 tools/unifont2bin.py --hex $(UNIFONT_HEX) \
	    --vga-font font/vga-font.bin --vga-map font/vga-zh-map.asm --vga-chars-file font/charset.txt \
	    --zh-strings-in font/strings.txt --zh-strings-out font/vga-zh-strings.asm

# 防回归:变量定义里 `#` 前有空格时,那些空格会进变量值 —— 曾把 make hd 的
# `-drive file=$(HDIMG),format=raw` 劈成两个参数。注释请单独成行。
makefile-check:
	@bad=$$(grep -nE '^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*:=[^#]*[[:space:]]+#' Makefile || true); \
	if [ -n "$$bad" ]; then \
	    echo "✗ Makefile 里这些变量定义的 # 前有空格,值末尾会带空格:"; echo "$$bad"; \
	    echo "  把注释挪到单独一行,否则 shell 会把参数劈开(例如 make hd 会失败)。"; exit 1; \
	fi
	@echo "makefile-check: OK(变量定义里没有行尾空格)"

# 文档英文化一致性检查:中英成对 / 语言切换链接 / 相对链接存在 / 英文文档无残留中文段落
docs-check:
	@bash tools/check-docs.sh

test: makefile-check test-hda test-proc test-div test-pgfault test-kbd test-shell test-smp test-hd-font test-hd32 test-net test-usb test-usb-kbd test-usb-rw test-usb-rw32 test-usb-ehci test-usb-hotplug test-tty test-login test-sched test-jobctl test-wait-race test-swap test-k64 test-posix

test-net: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── 网络:Intel e1000 驱动 + ARP(net/arp 命令,QEMU user 网络)──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --net --font font/full-kkf.bin

test-usb: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── USB 大容量储存(只读裸盘):QEMU 挂一个假 U 盘 ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --usbdisk --font font/full-kkf.bin

# x86-64:start64 → 加载 BIN/K64.BIN 切长模式,64 位内核横幅/info/echo/ticks/reboot
test-k64: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── x86-64:start64 → 长模式 64 位内核(--k64)──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --k64 --font font/full-kkf.bin

test-posix: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT $(P1_HELLO_ELF) $(P2_FILE_ELF) $(P2_BRK_ELF) $(P2_DATA_TXT) $(P3_STAT_ELF) $(P3_DENTS_ELF) $(P3_TIME_ELF) $(P4_FORK_ELF) $(P4_KILL_ELF) $(P4_EXEC_ELF)
	@echo "── POSIX 转译层 P1–P4c:int 0x80 write/exit/read + 文件/brk + stat/getdents64/time + fork/getpid/wait4 + kill + execve(--posix)──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --posix --font font/full-kkf.bin

# USB 键盘自测:QEMU 只插 usb-kbd(sendkey 全部改投 USB 键盘),能登录、能敲命令才算过。
# 这台内核只有 UHCI(USB1.1 全速 12Mbps),QEMU 的 usb-kbd 就是以全速设备接进来的。
test-usb-kbd: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── USB 键盘(UHCI + HID boot):枚举 / HID 报告 / shift 打字回显 ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin --usb-kbd

# USB 上的 FAT16(U3 检查):mount → ls/cat/write/cp/mkdir/rm → umount → 重新 mount 内容还在,
# 最后在 host 侧用独立 Python FAT 解析器**离线读 U 盘镜像**,确认改动真的持久化了。
test-usb-rw: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── USB 上的 FAT16:mount/umount + 读写 U 盘 + host 侧持久化校验 ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin --usb-rw

# U3 加分项:同一个内核 + 同一个 blkdev/FAT 抽象,把 U 盘换成 FAT32 再跑一遍。
test-usb-rw32: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── USB 上的 FAT32:mount/umount + 读写 U 盘 + host 侧持久化校验 ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin --usb-rw32

# USB 2.0 EHCI:QEMU 挂 usb-ehci,高速 U 盘走 EHCI(480Mbps),键盘仍走 UHCI 保证能登录;
# 验证 usb/usbdisk 的 EHCI 枚举、FAT16 mount/读写,最后 host 侧离线读 U 盘镜像。
test-usb-ehci: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── USB 2.0 EHCI:高速 U 盘 + UHCI 键盘 + host 侧校验 ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin --usb-ehci

# EHCI 热插拔:启动时总线上什么 USB 设备都没有,运行时用 HMP device_add/device_del
# 插拔 U 盘和键盘,验证内核自动枚举/自动 umount、PS/2 回退,以及重插后盘上数据还在。
test-usb-hotplug: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── EHCI 热插拔:运行时 device_add/device_del U 盘 + 键盘 ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin --usb-hotplug

test-hda: $(IMG)
	@echo "── 作为硬盘启动(BIOS 有 LBA,应走 EDD)──"
	python3 -u tests/qemu_test.py $(IMG) --hda

# 进程地基自测:ps / fork / wait / exit / kill / 三元组信号 / FIFO 的 fork+COW
test-proc: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── 进程:fork/COW/wait/exit/ps/kill --proc ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin --proc

# TTY:两问向导(镜像里故意没有 SYS/RC.CONF)+ ANSI 控制字符 + ASCII 降级
test-tty: $(TTY_IMG) font/full-kkf.bin
	@echo "── TTY:向导 / ANSI / ASCII 降级 --tty ──"
	$(MAKE) -s -B $(TTY_IMG)
	python3 -u tests/qemu_test.py $(TTY_IMG) --hda --tty --font font/full-kkf.bin

# 最小多用户:login / whoami / su / 信号发送权限
test-login: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── 多用户:login / whoami / su / 信号权限 --login ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin --login

# 调度器 + 锁(A5):优先级 / 睡眠超时 / 用户栈增长 / 并发写盘不交错
test-sched: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── 调度器:优先级 / 睡眠超时 / 栈增长 / 并发 --sched ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin --sched

test-jobctl: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── 作业控制:fork+exec / 进程组 / jobs/fg/bg / ^C ^Z --jobctl ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin --jobctl

# Phase D(wait-race):wait 的睡眠状态/出参不再用跨线程全局。
# 两个后台实例同时 fork+wait ×50 轮(它们的父线程会同时在 process_wait2 里睡/收尸),
# 断言各自每轮都拿回自己的退出码;顺便让 shell 自己也并发扫一次作业(wait2 WNOHANG)。
test-wait-race: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── wait 竞态:两个并发实例 fork/wait ×50,退出码不串 --wait-race ──"
	$(MAKE) -s -B $(HDIMG)
	python3 -u tests/qemu_test.py $(HDIMG) --hda --fontdisk --font font/full-kkf.bin --wait-race

# ---------------------------------------------------------------------------
#  Phase C 测试:swap 镜像 = 普通 HD 镜像 + 末尾 16 MiB swap 区(KSWP 头)。
#  跑两次:
#    -m 16:物理页池 12 MiB,SWAPTEST 申请 18 MiB → 必须触发换出;
#    -m 64:对照,物理内存够 → 全程不换出(out=0)。
# ---------------------------------------------------------------------------
SWAP_IMG := $(BUILD)/kkernel-swap.img

$(SWAP_IMG): $(HDIMG) tools/mkswap.py
	python3 tools/mkswap.py $(HDIMG) $(SWAP_IMG) --size-mib 16

test-swap: $(PROG_BINS) font/full-kkf.bin progs/README.TXT progs/NOTES.TXT
	@echo "── swap:页换出/换入 + 大匿名堆 --swap ──"
	$(MAKE) -s -B $(SWAP_IMG)
	python3 -u tests/qemu_test.py $(SWAP_IMG) --hda --fontdisk --font font/full-kkf.bin --swap --mem 16
	python3 -u tests/qemu_test.py $(SWAP_IMG) --hda --fontdisk --font font/full-kkf.bin --swap-cold --mem 64

# 扫雷:PROGS 在 /BIN 里,测试只读盘,不 -B 重建(那会把整盘重做一遍)
test-mine: $(HDIMG)
	@echo "── 扫雷(MINE.BIN):菜单/棋盘/光标/旗子/退出 ──"
	python3 -u tests/qemu_test.py $(HDIMG) --hda --mine --font font/full-kkf.bin

test-div: $(DIV_IMG)
	@echo "── 故意除零(应打出 KERNEL PANIC + divide error)──"
	python3 -u tests/qemu_test.py $(DIV_IMG) --fault

test-pgfault: $(IMG)
	@echo "── shell 里敲 debug fault(应打出 page fault + CR2)──"
	python3 -u tests/qemu_test.py $(IMG) --pgfault

test-kbd: $(IMG)
	@echo "── 键盘:sendkey 打字,看屏幕回显 ──"
	python3 -u tests/qemu_test.py $(IMG) --kbd

test-shell: $(IMG)
	@echo "── shell:敲 help/info/page/echo/clear,还有滚屏 ──"
	python3 -u tests/qemu_test.py $(IMG) --shell

test-smp: $(IMG)
	@echo "── SMP:32 位内核 -smp 2,INIT-SIPI-SIPI 拉起 AP + 并发压测 ──"
	python3 -u tests/qemu_test.py $(IMG) --shell --smp

# 看反汇编: make lst 之后翻 build/*.lst
lst: $(BOOT_SRCS) $(KERNEL_SRCS) $(FONT_DEPS) | $(BUILD)
	$(NASM) -f bin $(BOOT_SRC) -o $(BUILD)/boot.bin -l $(BUILD)/boot.lst
	$(NASM) -f bin -I kernel/ -I $(BUILD) kernel/start.asm -o $(BUILD)/kernel.bin -l $(BUILD)/kernel.lst
	@echo "反汇编在 $(BUILD)/boot.lst 和 $(BUILD)/kernel.lst"

clean:
	rm -rf $(BUILD)
