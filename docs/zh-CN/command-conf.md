[English](../command-conf.md)

# SYS/CMD.CONF —— 用户自定义 shell 命令

`SYS/CMD.CONF` 让你**不用重编内核**就能给 shell 加命令或给程序起别名。
它和 `SYS/RC.CONF` 一样放在内核的 FAT16 磁盘上；内核开机时读它，运行中执行
`rc reload` 会把两个配置文件一起重新读一遍。

## 格式

和 `RC.CONF` 一样的 `key=value` 行格式:空行和 `#` 注释会被忽略,值可以带双引号。

```ini
# cmd.<名字>.<字段> = 值

cmd.hello.syntax  = hello,hi
cmd.hello.target  = BIN/HELLO.BIN
cmd.hello.args    = ${rest}

cmd.greet.syntax  = greet
cmd.greet.execute = echo 你好,这是 CMD.CONF 里的自定义命令

cmd.rb.syntax     = rb
cmd.rb.execute    = echo 三秒后重启...; sleep 3; reboot
```

| 字段 | 含义 |
|---|---|
| `syntax` | 逗号分隔的触发词。每一项可以带空格,所以 `git commit` 这种两词命令也合法 |
| `target` | 要运行的程序(路径相对当前目录)。走的是普通 `run` 那条路:独立地址空间、ring 3、按需分页 |
| `args` | 传给 `target` 的参数模板。`${rest}` 展开成你输入的其余参数;模板里没有 `${rest}` 时,其余参数自动追加到末尾 |
| `execute` | 不跑程序,直接执行 shell 命令。多条命令用 `;` 分隔(宏) |

一条命令至少要写 `target` 或 `execute` 才有意义。

## 分派流程

1. shell 先查内置命令表;内置命令永远优先 —— 无法覆盖 `help`、`echo`、`ls` 等。
2. 内置表没命中时才问 `CMD.CONF` 表(`kernel/shell.asm` 的 `.unknown` 分支)。
3. `target` 条目会被拼成 `run <target> <args>` 再交回 shell 执行。
4. `execute` 条目按 `;` 拆开,每一段交给 shell 执行。
5. `help` 会在内置命令列表之后列出所有自定义命令。

限制:最多 32 条命令、整个文件最多 4 KiB、递归深度 3
(`execute` 宏里可以再调用别的自定义命令,但不能无限套娃)。

## 匹配规则

* 大小写不敏感。
* 触发词必须以词边界结束(空格、Tab 或行尾)。
* 多条都能匹配时,表里靠前的(文件里先出现的)生效。
* 一个名字由第一条 `cmd.<名字>.*` 行创建,后续行往里填字段。

## 不重启就生效

从 shell 写配置文件:

```text
write SYS/CMD.CONF cmd.hello.syntax = hello,hi
```

但 `write` 是整文件覆盖,常规做法还是在宿主机侧改 `SYS/CMD.CONF`
(挂载磁盘镜像),或者改仓库里的示例再重建镜像,然后执行:

```text
rc reload
```

`rc reload` 会一次性重读 `SYS/RC.CONF` 和 `SYS/CMD.CONF`,并打印命令条数。

## 会话示例

```text
(・ω・)> hello
Hello from HELLO.BIN - I was loaded from the FAT16 disk!
program returned to the shell
(・ω・)> greet
你好,这是 CMD.CONF 里的自定义命令
(・ω・)> help
... 内置命令列表 ...
自定义命令(SYS/CMD.CONF):
  hello,hi  ->  run BIN/HELLO.BIN
  greet  ->  shell 宏
```

## 提示与坑

* 磁盘里的文件名是 `SYS/CMD.CONF`(和 `SYS/RC.CONF` 同款命名)。
* 条目要短;整个文件必须能塞进内核 4 KiB 的静态缓冲。
* `execute` 宏在当前 shell 里跑,输出直接进控制台,不追踪退出状态。
* 自定义命令故意排在内置命令之后:这样 `CMD.CONF` 写坏了也不会把 shell 搞死。
* 没有 `CMD.CONF` 不算错误 —— 内核静默地只用内置命令。

## 参见

* [rc-conf.md](rc-conf.md) —— `SYS/RC.CONF` 的键、服务和事件账本
* [programs.md](programs.md) —— 怎么写能被 `run` 加载的程序
* `kernel/cmdconf.asm` —— 实现(解析器 + 分派)
* `progs/CMD.CONF` —— 会打进磁盘镜像的示例文件
