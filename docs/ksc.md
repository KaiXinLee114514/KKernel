[简体中文](zh-CN/ksc.md)

# KSC — the KKernel system-call interface (design draft, v0.1)

> **Status: design draft v0.1; the first code exists.** The 32-bit kernel keeps its frozen
> `int 0x30` API (`docs/programs.md`); new interfaces are designed for the **64-bit** side and
> for the future user mode. This document is the contract between programs and the kernel:
> syscall numbers, calling convention, error values and the roadmap.
>
> **Implemented so far (K2 bring-up, `kernel64/ksc.asm`):** TSS + ring3 entry (`ring3` demo
> runs a raw syscall program), `syscall`/`sysretq` via `EFER.SCE`/`STAR`/`LSTAR`/`SFMASK`
> with the **first dispatcher version**: `1`=write(fd, buf, len) (fd 1/2, user-buffer
> validation, returns the count or `-EBADF` resp. `-EFAULT`), `39`=getpid, `60`=exit(code),
> `0x400`=sleep(ms) extension, unknown numbers `-ENOSYS`; interrupt-safe return (`cli` before
> switching to the user stack), user page mapped with U/S at PML4/PDPT/PD levels, and CPL3
> faults kill only the user thread. **Gotcha fixed during bring-up:** `STAR[47:32]` must be the kernel CS
> (`0x08 << 32`); a wrong shift makes `syscall` load `CS=0`/`SS=8` (AMD does not validate the
> selector — it "works" until an `iretq` later checks it and raises #GP). Per-process page
> tables, more syscalls, `errno`, `vDSO` and the async ring are still open (K3–K5).

## 1. Why not `int 0x30` anymore

`int 0x30` is a late-1980s style interface: a software interrupt that masks interrupts (`IF=0`),
has no fast return path and forces every argument into 32-bit registers. On x86-64 the modern
mechanism is the **`syscall` / `sysret` pair** (AMD64 "fast system call", 1990s and still what
Linux, Windows and every BSD use): one instruction in, one instruction out, no IDT gate, and a
dedicated entry point configured via MSRs. It is the right base for the 64-bit kernel.

Two separate layers are planned:

1. **Kernel-side C runtime** (works today, ring 0): C modules call a **service table of function
   pointers** (`struct kkc_services`), exactly like `extensions/tls/` passes the BearSSL module its
   TCP/print callbacks. No interrupt, no mode switch, fully type-checked by the compiler.
2. **User-mode system calls** (after the 64-bit kernel grows ring 3, a TSS and per-process page
   tables): programs run C against the KSC ABI below.

## 2. The KSC ABI (user mode, future)

| Item | Value |
|---|---|
| Instruction | `syscall` (`0F 05`) — entry at `MSR_LSTAR`, flags masked by `MSR_SFMASK` (`IF`, `DF`, `TF`) |
| Return | `sysretq` for the fast path (`RCX` = return RIP, `R11` = return RFLAGS); `iretq` when the full 5-word frame is needed (signals, single-step) |
| Syscall number | `rax` — 64-bit |
| Arguments | `rdi`, `rsi`, `rdx`, `r10`, `r8`, `r9` (Linux/System V order; `r10` because `rcx` is clobbered by `syscall`) |
| Return value | `rax` ≥ 0 = result (fd, byte count, 0 …); `rax < 0` = `-errno` (`EPERM`, `EINVAL`, `EFAULT`, …) |
| Clobbers | `rcx`, `r11`, memory; everything else preserved |
| Stack | kernel stack from the TSS `rsp0` slot; user `rsp` saved in the trap frame |

**Number ranges** (Linux-compatible where it is cheap, custom where it is not):

| Range | Owner |
|---|---|
| `0–99` | Linux x86-64 number-compatible core (so existing knowledge/constants port over): `0 read`, `1 write`, `2 openat`, `3 close`, `8 lseek`, `9 mmap`, `12 brk`, `39 getpid`, `60 exit`, `96 gettimeofday` (vDSO fast path), … |
| `100–0x3FF` | reserved (future POSIX-ish expansion: signals, poll/eventfd, stat/xattr, sockets) |
| `0x400–0x4FF` | **KKernel extensions**: `0x400` K2NL register/commit, `0x410` UI/window ops, `0x420` async event ring, `0x430+` device-specific |
| `0x500+` | never allocated; keep the gap for ABI revisions |

**Modern design rules baked in from day one:**

- *fd table, not paths*: `openat` returns an integer fd owned by the process; paths are only
  arguments. (The 32-bit kernel is path-based; that is exactly what we do not want to copy.)
- *64-bit types everywhere*: `off_t`, `size_t`, pointers are 64-bit.
- *vDSO page* (later): a kernel-mapped read-only page with `gettimeofday`/`clock_gettime`/`ticks`
  and the syscall ENTRY pointer, so time-only loops never trap.
- *Async event ring* (later): an io_uring-style shared ring for non-blocking I/O; the kernel
  posts completions, the program reaps them without one syscall per operation.
- *Restartable calls*: blocking syscalls return `-EINTR` and restart when the kernel decides to
  deliver a signal, never partially consume a request.

## 3. Kernel-side C runtime (what can be built now)

`kernel64/` currently has no user mode (ring 0 only, single-threaded, no TSS). Before KSC can be
used by programs, it needs a C runtime. Planned pieces:

| Piece | Purpose |
|---|---|
| `kernel64/kkc.c` + `kkc.asm` | `struct kkc_services` (print, print_hex, ticks, rtc, fat read/write, console, panic, kmalloc) and the C entry glue |
| `lib64/` | freestanding mini-libc for 64-bit (`mem*`, `str*`, `printf` subset, `errno`, `qsort`, …), same C sources as `lib/minic.c` where possible |
| build glue | `make k64c` compiles `kkc.c` + `lib64` into the 64-bit image, C modules linked as flat blobs or compiled into `K64.BIN` |
| first C module | re-implement one small FS path in C (e.g. `ls` entry formatting) next to the assembly, compare byte-for-byte, then grow |

The C runtime **does not depend on KSC** — it calls the service table. KSC is added when ring 3
exists; until then syscalls are not needed and are not implemented (no dead half-interface).

## 4. Migration / milestones

- **K0 (now)**: this design doc. 32-bit side unchanged; `int 0x30` frozen.
- **K1**: 64-bit freestanding C runtime + service table + one C module (no mode switch).
- **K2**: 64-bit ring 3 (GDT user segments, TSS + `rsp0`, per-process PML4, `iretq` into C
  program), cooperative scheduler first.
- **K3**: `syscall`/`sysretq` entry (MSR setup, entry stub, `syscall` dispatch table), KSC v0.1
  with `write`, `exit`, `getpid`, `clock_gettime`, K2NL extension.
- **K4**: fd table + `openat/read/write/close/lseek`, vDSO page.
- **K5**: async event ring, signals, more device syscalls.

## 5. Open questions

- Own number table entirely, or keep the Linux-compatible `0–99` subset? (Current draft keeps it;
  it costs nothing and buys familiarity.)
- Should the 32-bit `int 0x30` ever gain a `sysenter` fast path, or stay frozen forever?
- vDSO placement: fixed address chosen by the kernel (e.g. `0x0000_7FFF_FFFF_F000`) or exposed via
  an auxiliary vector?
