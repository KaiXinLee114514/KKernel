#!/usr/bin/env python3
"""
gen_ca_anchors.py —— 从系统 CA 根证书 bundle 生成 BearSSL 信任锚 C 源文件。

用法:
    python3 gen_ca_anchors.py [ca-certificates.crt] [输出文件]

默认输入 /etc/ssl/certs/ca-certificates.crt,默认输出同目录 ca_anchors.c。

生成内容:
    const br_x509_trust_anchor br_x509_trust_anchors[];
    const size_t br_x509_trust_anchors_num;

每个锚 = Subject DN 的 DER 字节 + 公钥(RSA 的 n/e 或 EC 的曲线/点)。
DN 直接从证书 DER 里原样切出来(不重新编码,保证与链上 issuer 的哈希一致)。
只依赖 Python 标准库,不需要 cryptography。
"""

import base64
import sys
import os

DEFAULT_IN = "/etc/ssl/certs/ca-certificates.crt"
DEFAULT_OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ca_anchors.c")

# ---------- 极简 DER ----------

def tlv(buf, off):
    """解析一个 TLV:返回 (tag, content_off, content_len, next_off)"""
    tag = buf[off]
    off += 1
    b = buf[off]
    off += 1
    if b & 0x80:
        n = b & 0x7F
        ln = 0
        for _ in range(n):
            ln = (ln << 8) | buf[off]
            off += 1
        return tag, off, ln, off + ln
    return tag, off, b, off + b


def children(buf, off, end):
    """遍历一个 SEQUENCE 内容区的直接子 TLV,返回 [(tag, content_off, len, tlv_off)]"""
    out = []
    while off < end:
        tag, coff, clen, noff = tlv(buf, off)
        out.append((tag, coff, clen, off))
        off = noff
    return out


def parse_cert(der):
    """解析证书 DER,返回 (subject_dn_der, keytype, key_info) 或 None"""
    now = 0
    tag, coff, clen, end = tlv(der, now)
    if tag != 0x30:
        return None
    # Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }
    cert = children(der, coff, coff + clen)
    if len(cert) < 3:
        return None
    tbs_tag, tbs_coff, tbs_clen, _ = cert[0]
    tbs = children(der, tbs_coff, tbs_coff + tbs_clen)
    i = 0
    if tbs and tbs[0][0] == 0xA0:      # [0] version
        i = 1
    # serial, sigalg, issuer, validity, subject, spki
    if i + 5 >= len(tbs):
        return None
    subj = tbs[i + 4]
    spki = tbs[i + 5]
    # 重新切出完整 Subject TLV(含 tag/len):信任锚里存 DN 的 DER,必须原样,
    # 不能重新编码(否则与 issuer 的字节比较对不上)。
    _, _, _, subj_next = tlv(der, subj[3])
    subj_der = bytes(der[subj[3]:subj_next])

    # SubjectPublicKeyInfo ::= SEQUENCE { algorithm, subjectPublicKey BIT STRING }
    if spki[0] != 0x30:
        return None
    sp = children(der, spki[1], spki[1] + spki[2])
    if len(sp) < 2 or sp[1][0] != 0x03:
        return None
    alg = sp[0]
    alg_children = children(der, alg[1], alg[1] + alg[2])
    if not alg_children or alg_children[0][0] != 0x06:
        return None
    alg_oid = bytes(der[alg_children[0][1] : alg_children[0][1] + alg_children[0][2]])
    # BIT STRING: 第 1 字节是 unused bits
    bs_off = sp[1][1] + 1
    bs_len = sp[1][2] - 1
    key_der = bytes(der[bs_off:bs_off + bs_len])

    RSA_OID = bytes.fromhex("2a864886f70d010101")      # 1.2.840.113549.1.1.1
    EC_OID = bytes.fromhex("2a8648ce3d0201")            # 1.2.840.10045.2.1
    if alg_oid == RSA_OID:
        # key_der = RSAPublicKey ::= SEQUENCE { n INTEGER, e INTEGER }
        t, c, l, _ = tlv(key_der, 0)
        if t != 0x30:
            return None
        parts = children(key_der, c, c + l)
        if len(parts) < 2 or parts[0][0] != 0x02 or parts[1][0] != 0x02:
            return None
        n = bytes(key_der[parts[0][1]:parts[0][1] + parts[0][2]])
        e = bytes(key_der[parts[1][1]:parts[1][1] + parts[1][2]])
        return subj_der, "RSA", (n, e)
    if alg_oid == EC_OID:
        if len(alg_children) < 2 or alg_children[1][0] != 0x06:
            return None
        curve_oid = bytes(der[alg_children[1][1] : alg_children[1][1] + alg_children[1][2]])
        curves = {
            bytes.fromhex("2a8648ce3d030107"): 23,   # prime256v1
            bytes.fromhex("2b81040022"): 24,          # secp384r1
            bytes.fromhex("2b81040023"): 25,          # secp521r1
        }
        curve = curves.get(curve_oid)
        if curve is None:
            return None
        q = key_der  # 已是 uncompressed point(0x04 || X || Y)
        if not q or q[0] != 0x04:
            return None
        return subj_der, "EC", (curve, q)
    return None


def load_pem_bundle(path):
    certs = []
    with open(path, "r", errors="ignore") as f:
        in_cert = False
        b64 = []
        for line in f:
            line = line.strip()
            if line == "-----BEGIN CERTIFICATE-----":
                in_cert = True
                b64 = []
            elif line == "-----END CERTIFICATE-----":
                in_cert = False
                try:
                    certs.append(base64.b64decode("".join(b64)))
                except Exception:
                    pass
            elif in_cert:
                b64.append(line)
    return certs


def c_bytes(data):
    return "{" + ",".join(str(b) for b in data) + "}"


def main():
    src = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_IN
    out = sys.argv[2] if len(sys.argv) > 2 else DEFAULT_OUT
    ders = load_pem_bundle(src)
    anchors = []
    skipped = 0
    for der in ders:
        r = parse_cert(der)
        if r is None:
            skipped += 1
            continue
        anchors.append(r)

    lines = []
    lines.append("/* 自动生成: extensions/tls/gen_ca_anchors.py")
    lines.append(" * 来源: %s (%d 个证书, 跳过 %d)" % (src, len(ders), skipped))
    lines.append(" * 不要手改,重新生成即可。 */")
    lines.append('#include "bearssl.h"')
    lines.append("")
    for idx, (dn, kt, ki) in enumerate(anchors):
        lines.append("static const unsigned char ca_%d_dn[] = %s;" % (idx, c_bytes(dn)))
        if kt == "RSA":
            n, e = ki
            lines.append("static const unsigned char ca_%d_n[] = %s;" % (idx, c_bytes(n)))
            lines.append("static const unsigned char ca_%d_e[] = %s;" % (idx, c_bytes(e)))
        else:
            curve, q = ki
            lines.append("static const unsigned char ca_%d_q[] = %s;" % (idx, c_bytes(q)))

    lines.append("")
    lines.append("const br_x509_trust_anchor br_x509_trust_anchors[] = {")
    for idx, (dn, kt, ki) in enumerate(anchors):
        if kt == "RSA":
            key = "{ BR_KEYTYPE_RSA, { .rsa = { (unsigned char *)ca_%d_n, sizeof ca_%d_n, (unsigned char *)ca_%d_e, sizeof ca_%d_e } } }" % (idx, idx, idx, idx)
        else:
            curve, q = ki
            key = "{ BR_KEYTYPE_EC, { .ec = { %d, (unsigned char *)ca_%d_q, sizeof ca_%d_q } } }" % (curve, idx, idx)
        lines.append("    { { (unsigned char *)ca_%d_dn, sizeof ca_%d_dn }, BR_X509_TA_CA, %s }," % (idx, idx, key))
    lines.append("};")
    lines.append("")
    lines.append("const size_t br_x509_trust_anchors_num =")
    lines.append("    sizeof(br_x509_trust_anchors) / sizeof(br_x509_trust_anchors[0]);")
    lines.append("")
    with open(out, "w") as f:
        f.write("\n".join(lines))
    print("生成 %s: %d 个信任锚 (跳过 %d 个证书)" % (out, len(anchors), skipped))


if __name__ == "__main__":
    main()
