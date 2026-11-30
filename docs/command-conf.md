[简体中文](zh-CN/command-conf.md)

# SYS/CMD.CONF — user-defined shell commands

`SYS/CMD.CONF` lets you add or alias shell commands **without rebuilding the kernel**.
It lives on the kernel's FAT16 disk next to `SYS/RC.CONF`; the kernel reads it at boot,
and `rc reload` reloads both files at runtime.

## Format

Same `key=value` line format as `RC.CONF`: blank lines and `#` comments are ignored,
values may be wrapped in double quotes.

```ini
# cmd.<name>.<field> = value

cmd.hello.syntax  = hello,hi
cmd.hello.target  = BIN/HELLO.BIN
cmd.hello.args    = ${rest}

cmd.greet.syntax  = greet
cmd.greet.execute = echo hello from CMD.CONF

cmd.rb.syntax     = rb
cmd.rb.execute    = echo rebooting in 3s...; sleep 3; reboot
```

| Field | Meaning |
|---|---|
| `syntax` | comma-separated trigger words. An item may contain spaces, so `git commit` is a valid command |
| `target` | program to run (path relative to the current directory). Runs through the normal `run` path: own address space, ring 3, demand paging |
| `args` | argument template for `target`. `${rest}` expands to the rest of the typed command line; if the template has no `${rest}`, the rest is appended automatically |
| `execute` | run shell commands instead of a program. Several commands can be separated with `;` (macros) |

At least one of `target` / `execute` is required for a command to do anything.

## How dispatch works

1. The shell first looks in its built-in command table. Built-in commands always win —
   you cannot shadow `help`, `echo`, `ls`, ...
2. If nothing matches, the shell asks the `CMD.CONF` table (`kernel/shell.asm` → `.unknown`).
3. A `target` entry is turned into `run <target> <args>` and handed back to the shell.
4. An `execute` entry is split on `;` and each piece is executed by the shell.
5. `help` prints the custom commands after the built-in list.

Limits: at most 32 entries, at most 4 KiB for the whole file, recursion depth 3
(`execute` entries may call other custom commands, but not infinitely).

## Matching rules

* Matching is case-insensitive.
* The trigger must end on a word boundary (space, tab, or end of line).
* If several entries could match, the first entry in the table (file order) wins.
* A name is created by its first `cmd.<name>.*` line; later lines fill in fields.

## Adding commands without rebooting

From the shell:

```text
write SYS/CMD.CONF cmd.hello.syntax = hello,hi
```

But `write` replaces the whole file, so the usual way is to edit `SYS/CMD.CONF`
from the host side (mount the disk image) or keep a copy in the repo and rebuild the
image, then run:

```text
rc reload
```

`rc reload` re-reads `SYS/RC.CONF` and `SYS/CMD.CONF` in one go and prints the command count.

## Example session

```text
(・ω・)> hello
Hello from HELLO.BIN - I was loaded from the FAT16 disk!
program returned to the shell
(・ω・)> greet
hello from CMD.CONF
(・ω・)> help
... built-in list ...
自定义命令(SYS/CMD.CONF):
  hello,hi  ->  run BIN/HELLO.BIN
  greet  ->  shell 宏
```

## Tips and pitfalls

* The disk file name is `SYS/CMD.CONF` (same style as `SYS/RC.CONF`).
* Keep entries short; the whole file must fit in a 4 KiB kernel buffer.
* `execute` macros run in the current shell, so their output lands in the console
  and their exit status is not tracked.
* Custom commands are intentionally lower priority than built-ins: this keeps a
  broken `CMD.CONF` from bricking the shell.
* A missing `CMD.CONF` is not an error — the kernel silently keeps only built-ins.

## See also

* [rc-conf.md](rc-conf.md) — `SYS/RC.CONF` keys, services and the event log
* [programs.md](programs.md) — writing programs that `run` can load
* `kernel/cmdconf.asm` — the implementation (parser + dispatch)
* `progs/CMD.CONF` — the example file that ships in the disk image
