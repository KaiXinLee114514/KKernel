/* ============================================================================
 *  GREP.C — 文本搜索(两种用法)
 *
 *  1) 管道:      ls BIN | run GREP HELLO
 *                cat DOCS/README.TXT | run GREP the
 *  2) 文件(M14b): run GREP kkernel DOCS/README.TXT [更多文件...]
 *                每行命中会变成 KR²NL 可交互条目:回车在终端里展开上下文,
 *                不用再手动 cat 文件。
 *
 *  pattern 是第一个参数(不支持空格);文件模式下其余参数都当文件名。
 * ==========================================================================*/
#include <stdio.h>
#include <string.h>
#include <kkernel.h>

#define FBUF_SIZE 32768
static unsigned char fbuf[FBUF_SIZE];

/* ---- 小工具:往缓冲里追加字符串/十进制数(不用 sprintf,迷你 libc 没那东西) ---- */
static char *app(char *d, const char *s)
{
    while (*s)
        *d++ = *s++;
    *d = 0;
    return d;
}

static char *appnum(char *d, int v)
{
    char t[12];
    int i = 0, j;
    unsigned u = (unsigned)v;

    if (u == 0) {
        *d++ = '0';
        *d = 0;
        return d;
    }
    while (u) {
        t[i++] = (char)('0' + (u % 10));
        u /= 10;
    }
    for (j = i - 1; j >= 0; j--)
        *d++ = t[j];
    *d = 0;
    return d;
}

/* ---- 管道模式:原逻辑,从 stdin 找匹配行 ---- */
static int pipe_mode(const char *pat)
{
    static char line[256];
    static char chunk[128];
    int ll, n, i, got, found;

    got = 0;
    found = 0;
    ll = 0;
    for (;;) {
        n = j_pipe_read(chunk, (int)sizeof chunk);
        if (n <= 0)
            break;
        got = 1;
        for (i = 0; i < n; i++) {
            char c = chunk[i];
            if (c == '\n') {
                line[ll] = 0;
                if (strstr(line, pat)) {
                    j_print(line);
                    j_print("\n");
                    found = 1;
                }
                ll = 0;
            } else if (ll < (int)sizeof line - 1) {
                line[ll++] = c;
            }
        }
    }
    if (ll > 0) {
        line[ll] = 0;
        if (strstr(line, pat)) {
            j_print(line);
            j_print("\n");
            found = 1;
        }
    }
    if (!got) {
        j_print("GREP: no input on stdin (try: ls BIN | run GREP HELLO)\n");
        return 1;
    }
    return found ? 0 : 1;
}

/* ---- 文件模式:逐文件扫描,命中行登记成 KR²NL 条目 ---- */
static int file_mode(const char *pat, const char *files)
{
    static char line[256];
    static char label[80];
    static char action[80];
    const char *p;
    int n, i, ll, ln, found;
    char *q;

    found = 0;
    j_k2nl_begin();
    p = files;
    while (*p) {
        const char *fname;
        int fn_len;

        while (*p == ' ')
            p++;
        if (!*p)
            break;
        fname = p;
        while (*p && *p != ' ')
            p++;
        fn_len = (int)(p - fname);

        /* 文件名拷一份,后面要拼进 label/action */
        {
            static char cur[128];
            int k;
            if (fn_len > 120)
                fn_len = 120;
            for (k = 0; k < fn_len; k++)
                cur[k] = fname[k];
            cur[fn_len] = 0;

            n = j_readfile(cur, fbuf, (int)sizeof fbuf);
            if (n < 0) {
                j_print("GREP: cannot read ");
                j_print(cur);
                j_print("\n");
                continue;
            }

            ll = 0;
            ln = 0;
            for (i = 0; i <= n; i++) {
                int c = (i < n) ? (int)fbuf[i] : '\n';
                if (c == '\n') {
                    ln++;
                    line[ll] = 0;
                    if (strstr(line, pat)) {
                        /* label = "文件:行号: 内容"(和屏幕上打的一模一样) */
                        q = app(label, cur);
                        *q++ = ':';
                        *q = 0;
                        q = appnum(q, ln);
                        q = app(q, ": ");
                        {
                            char *s = line;
                            while (*s && (q - label) < 74)
                                *q++ = *s++;
                            *q = 0;
                        }
                        /* action = "文件\x01行号" */
                        q = app(action, cur);
                        *q++ = 1;
                        *q = 0;
                        q = appnum(q, ln);

                        j_k2nl_item_begin();
                        j_print(label);
                        j_k2nl_add(K2NL_TYPE_FILE_LINE, label, action);
                        j_print("\n");
                        found = 1;
                    }
                    ll = 0;
                } else if (ll < (int)sizeof line - 1) {
                    line[ll++] = (char)c;
                }
            }
        }
    }
    if (!found)
        j_print("GREP: no matches\n");
    else
        j_k2nl_commit();
    return found ? 0 : 1;
}

int main(void)
{
    char pat[64];
    const char *arg;
    const char *files;
    int pi;

    arg = j_arg();
    pi = 0;
    if (arg) {
        while (arg[pi] && arg[pi] != ' ' && pi < 63) {
            pat[pi] = arg[pi];
            pi++;
        }
    }
    pat[pi] = 0;
    if (pi == 0) {
        j_print("usage: ls BIN | run GREP <pattern>\n");
        j_print("       run GREP <pattern> <file> [file...]\n");
        return 1;
    }

    files = arg + pi;
    while (*files == ' ')
        files++;
    if (*files)
        return file_mode(pat, files);
    return pipe_mode(pat);
}
