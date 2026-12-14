/*
 * ruijie_rsa.c - Ruijie ePortal RSAUtils.encryptedString & double URL-encoder
 *
 * Pure C99, zero external dependencies. Designed for embedded routers
 * (Padavan / OpenWrt on MIPS, ARM, or x86) where Python/Node/OpenSSL may not
 * exist or cannot reproduce Ruijie's non-standard zero-padded little-endian
 * reversed-plaintext RSA (`security.js`).
 *
 * Build examples:
 *   Native:  gcc -Os -s src/ruijie_rsa.c -o ruijie_rsa
 *   mipsel:  zig cc -target mipsel-linux-musleabi -mcpu=mips32r2 -Os -static -s src/ruijie_rsa.c -o bin/ruijie_rsa-mipsel
 *   aarch64: zig cc -target aarch64-linux-musl -Os -static -s src/ruijie_rsa.c -o bin/ruijie_rsa-aarch64
 *
 * Usage:
 *   ruijie_rsa <password> <mac_from_queryString> <modulus_hex> [exponent_hex]
 *   ruijie_rsa --enc1 <string>   # single encodeURIComponent
 *   ruijie_rsa --enc2 <string>   # double encodeURIComponent (matches login_bch.js)
 */
#include <stdio.h>
#include <stdint.h>
#include <string.h>

#define NLIMBS 68 /* 68 * 32 = 2176 bits (supports up to 1024-bit RSA products) */

typedef struct {
    uint32_t d[NLIMBS];
} bignum;

static void bn_zero(bignum *a) { memset(a, 0, sizeof(*a)); }

static int bn_cmp(const bignum *a, const bignum *b) {
    for (int i = NLIMBS - 1; i >= 0; i--) {
        if (a->d[i] != b->d[i]) return a->d[i] > b->d[i] ? 1 : -1;
    }
    return 0;
}

static void bn_sub(bignum *a, const bignum *b) {
    uint64_t borrow = 0;
    for (int i = 0; i < NLIMBS; i++) {
        uint64_t ai = a->d[i];
        uint64_t bi = (uint64_t)b->d[i] + borrow;
        if (ai >= bi) {
            a->d[i] = (uint32_t)(ai - bi);
            borrow = 0;
        } else {
            a->d[i] = (uint32_t)((1ULL << 32) + ai - bi);
            borrow = 1;
        }
    }
}

static void bn_shl1(bignum *a) {
    uint32_t carry = 0;
    for (int i = 0; i < NLIMBS; i++) {
        uint32_t next = a->d[i] >> 31;
        a->d[i] = (a->d[i] << 1) | carry;
        carry = next;
    }
}

static int bn_bitlen(const bignum *a) {
    for (int i = NLIMBS - 1; i >= 0; i--) {
        if (a->d[i]) {
            uint32_t v = a->d[i];
            int b = 0;
            while (v) { b++; v >>= 1; }
            return i * 32 + b;
        }
    }
    return 0;
}

static int hexval(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return 0;
}

static void bn_from_hex(bignum *a, const char *s) {
    bn_zero(a);
    int len = (int)strlen(s);
    int bit = 0;
    for (int i = len - 1; i >= 0; i--) {
        uint32_t v = (uint32_t)hexval(s[i]);
        int limb = bit / 32;
        int shift = bit % 32;
        if (limb < NLIMBS) a->d[limb] |= (v << shift);
        bit += 4;
    }
}

static void bn_mulmod(bignum *r, const bignum *a, const bignum *b, const bignum *m) {
    bignum acc;
    bn_zero(&acc);
    int blen = bn_bitlen(a);
    for (int i = blen - 1; i >= 0; i--) {
        bn_shl1(&acc);
        if (bn_cmp(&acc, m) >= 0) bn_sub(&acc, m);
        if ((a->d[i / 32] >> (i % 32)) & 1U) {
            uint64_t carry = 0;
            for (int j = 0; j < NLIMBS; j++) {
                uint64_t sum = (uint64_t)acc.d[j] + b->d[j] + carry;
                acc.d[j] = (uint32_t)sum;
                carry = sum >> 32;
            }
            while (bn_cmp(&acc, m) >= 0) bn_sub(&acc, m);
        }
    }
    *r = acc;
}

static void bn_powmod(bignum *r, const bignum *base, const bignum *exp, const bignum *m) {
    bignum res, b;
    bn_zero(&res);
    res.d[0] = 1;
    b = *base;
    int elen = bn_bitlen(exp);
    for (int i = 0; i < elen; i++) {
        if ((exp->d[i / 32] >> (i % 32)) & 1U) {
            bn_mulmod(&res, &res, &b, m);
        }
        bn_mulmod(&b, &b, &b, m);
    }
    *r = res;
}

static const char *DEFAULT_EXP = "10001";

static int is_uri_unreserved(unsigned char c) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) return 1;
    if (c == '-' || c == '_' || c == '.' || c == '!' || c == '~' || c == '*' || c == '\'' || c == '(' || c == ')') return 1;
    return 0;
}

static void uri_encode_once(const char *in, char *out, size_t out_sz) {
    size_t j = 0;
    for (size_t i = 0; in[i] != '\0'; i++) {
        unsigned char c = (unsigned char)in[i];
        if (is_uri_unreserved(c)) {
            if (j + 1 < out_sz) out[j++] = (char)c;
        } else {
            if (j + 3 < out_sz) {
                out[j++] = '%';
                out[j++] = "0123456789ABCDEF"[c >> 4];
                out[j++] = "0123456789ABCDEF"[c & 0xF];
            }
        }
    }
    out[j] = '\0';
}

int main(int argc, char **argv) {
    if (argc >= 3 && strcmp(argv[1], "--enc1") == 0) {
        static char b1[8192];
        uri_encode_once(argv[2], b1, sizeof(b1));
        puts(b1);
        return 0;
    }
    if (argc >= 3 && strcmp(argv[1], "--enc2") == 0) {
        static char b1[8192], b2[16384];
        uri_encode_once(argv[2], b1, sizeof(b1));
        uri_encode_once(b1, b2, sizeof(b2));
        puts(b2);
        return 0;
    }
    if (argc < 4 || !argv[3][0]) {
        fprintf(stderr, "Usage: %s <password> <mac> <modulus_hex> [exp_hex]\n", argv[0]);
        return 1;
    }
    const char *pwd = argv[1];
    const char *mac = argv[2];
    const char *mod_hex = argv[3];
    const char *exp_hex = (argc >= 5 && argv[4][0]) ? argv[4] : DEFAULT_EXP;

    char combined[512];
    snprintf(combined, sizeof(combined), "%s>%s", pwd, mac);
    int slen = (int)strlen(combined);

    uint8_t rev[512];
    memset(rev, 0, sizeof(rev));
    for (int i = 0; i < slen; i++) {
        rev[i] = (uint8_t)combined[slen - 1 - i];
    }

    bignum mod, exp;
    bn_from_hex(&mod, mod_hex);
    bn_from_hex(&exp, exp_hex);
    int m_bits = bn_bitlen(&mod);
    int chunk_size = 2 * ((m_bits + 15) / 16);
    int mod_hex_len = (m_bits + 3) / 4;
    if (chunk_size <= 0 || chunk_size > 256) return 2;

    int padded_len = slen;
    if (padded_len == 0) padded_len = chunk_size;
    while (padded_len % chunk_size != 0) padded_len++;

    for (int off = 0; off < padded_len; off += chunk_size) {
        bignum blk, crypt;
        bn_zero(&blk);
        for (int k = 0; k < chunk_size; k++) {
            uint32_t byte_val = rev[off + k];
            int limb = k / 4;
            int shift = (k % 4) * 8;
            blk.d[limb] |= (byte_val << shift);
        }
        bn_powmod(&crypt, &blk, &exp, &mod);

        if (off > 0) putchar(' ');
        for (int nib = mod_hex_len - 1; nib >= 0; nib--) {
            int bit = nib * 4;
            uint32_t v = (crypt.d[bit / 32] >> (bit % 32)) & 0xFU;
            putchar("0123456789abcdef"[v]);
        }
    }
    putchar('\n');
    return 0;
}
