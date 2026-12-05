/*
 * KKernel TLS 模块(M11)：用 BearSSL 在内核里实现 HTTPS 客户端。
 *
 * 由内核加载到 0x00800000 后 call _start(arg)：
 *   arg = struct tls_req*（含服务表 + 主机名 + 端口 + 请求/输出缓冲）
 * 服务表里的 tcp_* 直接回调内核 net.asm 的 TCP 客户端。
 *
 * 注意：这是 MVP，证书链**不验证**（noop X.509）——只用于演示/抓网页文本，
 * 不要用它传敏感数据。
 */
#include <stdint.h>
#include <string.h>
#include "bearssl.h"

struct tls_services {
    void (*print)(const char *s);
    void (*print_hex)(uint32_t v);
    uint32_t (*entropy)(void *buf, uint32_t len);
    int (*tcp_connect)(uint32_t ip, uint16_t port);
    int (*tcp_send)(const void *buf, uint32_t len);
    int (*tcp_recv)(void *buf, uint32_t cap);
};

struct tls_req {
    struct tls_services *sv;   /* +0  */
    const char *host;          /* +4  */
    const char *req;           /* +8  */
    uint32_t req_len;          /* +12 */
    uint16_t port;             /* +16 */
    uint16_t pad;              /* +18 */
    uint8_t *out;              /* +20 */
    uint32_t out_cap;          /* +24 */
    uint32_t ip;               /* +28 */
};

/* ---- BearSSL 上下文(静态区，crt0 会清零 .bss) ---- */
static br_ssl_client_context cc;
static br_x509_minimal_context xc;
static br_sslio_context ioc;
static unsigned char iobuf[BR_SSL_BUFSIZE_BIDI];

/* ---- 传输层：走内核服务表的 TCP ---- */
static int low_read(void *ctx, unsigned char *buf, size_t len) {
    struct tls_services *sv = ctx;
    /* 内核 tcp_recv 语义:>0=数据, 0=对端关闭, -1=本拍没数据(超时)。
       超时不是 EOF —— 继续等;否则 BearSSL 会把引擎置成 IO 错误后关掉。 */
    int retries = 0;
    for (;;) {
        int n = sv->tcp_recv(buf, (uint32_t)len);
        if (n > 0) {
            return n;
        }
        if (n == 0) {
            return -1;   /* 对端关闭 */
        }
        if (++retries >= 12) {
            return -1;   /* 连续 12 拍没数据,认输 */
        }
    }
}

static int low_write(void *ctx, const unsigned char *buf, size_t len) {
    struct tls_services *sv = ctx;
    if (!sv->tcp_send(buf, (uint32_t)len)) {
        return -1;
    }
    return (int)len;
}

/* ---- X.509:只解析证书拿服务器公钥，不验证信任链/有效期 ----
 * 握手需要真实的服务器公钥来验证 ServerKeyExchange 签名，所以不能完全跳过；
 * 这里用 BearSSL 公开的 br_x509_decoder 把证书 DER 解出公钥，但不做信任验证。*/
struct kk_x509 {
    const br_x509_class *vtable;      /* 必须是第一个字段 */
    br_x509_decoder_context dec;
    br_x509_pkey pkey;
    int have_pkey;
    int err;
    int cert_index;
};
static struct kk_x509 kkx509;

/* 解码器返回的 pkey 里面是指向 dec.pkey_data 的指针；后面解析 CA 链时那块
 * 缓冲会被复用，所以叶子证书的公钥必须拷到自己的缓冲里再保存。*/
static unsigned char kk_pkey_data[BR_X509_BUFSIZE_KEY];
static br_x509_pkey kk_pkey;

static void kk_store_pkey(const br_x509_pkey *pk, const unsigned char *base) {
    memcpy(kk_pkey_data, base, sizeof kk_pkey_data);
    kk_pkey.key_type = pk->key_type;
    if (pk->key_type == BR_KEYTYPE_RSA) {
        kk_pkey.key.rsa.nlen = pk->key.rsa.nlen;
        kk_pkey.key.rsa.elen = pk->key.rsa.elen;
        kk_pkey.key.rsa.n = kk_pkey_data + (size_t)(pk->key.rsa.n - base);
        kk_pkey.key.rsa.e = kk_pkey_data + (size_t)(pk->key.rsa.e - base);
    } else {
        kk_pkey.key.ec.curve = pk->key.ec.curve;
        kk_pkey.key.ec.qlen = pk->key.ec.qlen;
        kk_pkey.key.ec.q = kk_pkey_data + (size_t)(pk->key.ec.q - base);
    }
}

static void kx_start_chain(const br_x509_class **ctx, const char *server_name) {
    struct kk_x509 *c = (struct kk_x509 *)(void *)ctx;
    (void)server_name;
    c->have_pkey = 0;
    c->err = 0;
    c->cert_index = 0;
}
static void kx_start_cert(const br_x509_class **ctx, uint32_t length) {
    struct kk_x509 *c = (struct kk_x509 *)(void *)ctx;
    (void)length;
    c->cert_index++;
    br_x509_decoder_init(&c->dec, 0, 0);
}
static void kx_append(const br_x509_class **ctx, const unsigned char *buf, size_t len) {
    struct kk_x509 *c = (struct kk_x509 *)(void *)ctx;
    br_x509_decoder_push(&c->dec, buf, len);
}
static void kx_end_cert(const br_x509_class **ctx) {
    struct kk_x509 *c = (struct kk_x509 *)(void *)ctx;
    const br_x509_pkey *pk;
    c->err = br_x509_decoder_last_error(&c->dec);
    if (c->err != 0) {
        return;
    }
    pk = br_x509_decoder_get_pkey(&c->dec);
    if (pk == NULL) {
        if (c->cert_index == 1) {
            c->err = BR_ERR_X509_TRUNCATED;
        }
        return;
    }
    if (c->cert_index == 1) {
        /* 只认第一张证书(叶子证书)的公钥；后面是中间 CA 链 */
        kk_store_pkey(pk, c->dec.pkey_data);
        c->have_pkey = 1;
    }
}
static unsigned kx_end_chain(const br_x509_class **ctx) {
    struct kk_x509 *c = (struct kk_x509 *)(void *)ctx;
    return (unsigned)(c->have_pkey ? 0 : 1);
}
static const br_x509_pkey *kx_get_pkey(const br_x509_class *const *ctx, unsigned *usages) {
    struct kk_x509 *c = (struct kk_x509 *)(void *)ctx;
    if (usages != NULL) {
        *usages = BR_KEYTYPE_SIGN;
    }
    if (!c->have_pkey) {
        return NULL;
    }
    return &kk_pkey;
}

static const br_x509_class kkx509_vtable = {
    sizeof(struct kk_x509),
    kx_start_chain,
    kx_start_cert,
    kx_append,
    kx_end_cert,
    kx_end_chain,
    kx_get_pkey
};

/* ---- 主流程 ---- */
int tls_main(struct tls_req *r) {
    struct tls_services *sv = r->sv;
    uint32_t total = 0;
    unsigned char seed[32];
    int err;

    sv->print("tls: bearssl client, connecting tcp...\r\n");

    /* 1) 先建 TCP 连接(内核负责 3 次握手/ARP/DNS 已解析好 IP) */
    if (!sv->tcp_connect(r->ip, r->port)) {
        sv->print("tls: tcp connect failed\r\n");
        return -1;
    }

    /* 2) 初始化 BearSSL 客户端 */
    br_ssl_client_init_full(&cc, &xc, NULL, 0);
    /* 换掉内置 X.509 验证器：只解析证书取公钥，不验证信任链(MVP) */
    kkx509.vtable = &kkx509_vtable;
    br_ssl_engine_set_x509(&cc.eng, &kkx509.vtable);
    br_ssl_engine_set_buffer(&cc.eng, iobuf, sizeof iobuf, 1);

    /* 熵：从内核拿(简单 PRNG 种子)，注入 engine RNG */
    if (sv->entropy != NULL) {
        sv->entropy(seed, sizeof seed);
    } else {
        memset(seed, 0x5A, sizeof seed);
    }
    br_ssl_engine_inject_entropy(&cc.eng, seed, sizeof seed);

    /* 3) 客户端握手(SNI 用主机名) */
    if (!br_ssl_client_reset(&cc, r->host, 0)) {
        sv->print("tls: client reset failed\r\n");
        return -1;
    }
    br_sslio_init(&ioc, &cc.eng, low_read, sv, low_write, sv);

    sv->print("tls: sending request...\r\n");

    /* 4) 发 HTTP 请求 */
    {
        int wrc = br_sslio_write_all(&ioc, r->req, r->req_len);
        if (wrc < 0) {
            sv->print("tls: write request failed, err=");
            sv->print_hex((uint32_t)br_ssl_engine_last_error(&cc.eng));
            sv->print(", state=");
            sv->print_hex((uint32_t)br_ssl_engine_current_state(&cc.eng));
            sv->print("\r\n");
            return -1;
        }
    }
    if (br_sslio_flush(&ioc) < 0) {
        sv->print("tls: flush failed, err=");
        sv->print_hex((uint32_t)br_ssl_engine_last_error(&cc.eng));
        sv->print("\r\n");
        return -1;
    }

    sv->print("tls: reading response...\r\n");

    /* 5) 读响应正文(最多 out_cap) */
    while (total < r->out_cap) {
        int n = br_sslio_read(&ioc, r->out + total, (size_t)(r->out_cap - total));
        if (n <= 0) {
            break;   /* 对端关闭/超时/错误 */
        }
        total += (uint32_t)n;
    }

    sv->print("tls: response bytes=");
    sv->print_hex(total);
    sv->print("\r\n");

    err = br_ssl_engine_last_error(&cc.eng);
    if (total == 0 && err != 0) {
        sv->print("tls: engine error=");
        sv->print_hex((uint32_t)err);
        sv->print("\r\n");
    }
    return (int)((total == 0 && err != 0) ? -1 : total);
}
