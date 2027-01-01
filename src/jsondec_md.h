/* The runtime of the readers `jsondec_gen gen-md` generates: a frame parsed
   once, and what a generated reader needs to turn the values it finds into
   the integers of Coinlake's market data messages. Hand-written and small on
   purpose, so that what a generated reader does is in its own text, and what
   every reader does the same is here.

   It knows nothing of the messages themselves: a generated reader writes them
   with coinlake_md.h, of the coinlake_md library. */

#ifndef JSONDEC_MD_H
#define JSONDEC_MD_H

#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <yyjson.h>

#ifdef __cplusplus
extern "C" {
#endif

/* One frame, parsed. Valid until the next [md_frame_read]: every reader's
   strings point into it. */
typedef struct {
    yyjson_doc *doc;
    yyjson_val *root;
} md_frame;

/* 1 if [frame] is a JSON document, 0 if it is not. The document is built in a
   pool that is reused by the next read, so a read allocates nothing. *Not*
   thread safe: one pool per process. */
int md_frame_read(md_frame *f, const char *frame, size_t len);

#define MD_INT53 9007199254740991LL

/* The path helpers pass a missing value through, so a path is one
   expression and a miss anywhere on it is a NULL at the end. */
static inline yyjson_val *md_obj(yyjson_val *v, const char *key) {
    return v ? yyjson_obj_get(v, key) : NULL;
}

static inline yyjson_val *md_idx(yyjson_val *v, size_t i) {
    return v ? yyjson_arr_get(v, i) : NULL;
}

/* An integer the venue sent as one, exactly, within what a double holds. */
static inline int md_int(yyjson_val *v, int64_t *out) {
    if (!v || !yyjson_is_int(v)) return 0;
    int64_t x = yyjson_get_sint(v);
    if (x < -MD_INT53 || x > MD_INT53) return 0;
    *out = x;
    return 1;
}

/* A non-negative integer the venue sent as a string of decimal digits. */
static inline int md_digits(yyjson_val *v, int64_t *out) {
    if (!v || !yyjson_is_str(v)) return 0;
    const char *s = yyjson_get_str(v);
    size_t n = yyjson_get_len(v);
    if (n == 0 || n > 18) return 0;
    int64_t x = 0;
    for (size_t i = 0; i < n; i++) {
        if (s[i] < '0' || s[i] > '9') return 0;
        x = x * 10 + (s[i] - '0');
    }
    *out = x;
    return 1;
}

/* Milliseconds as nanoseconds, which an OCaml int must hold: a frame stamped beyond the
   year 2116 has no timestamp. */
#define MD_MAX_MS 4611686018427LL

static inline int md_ms(yyjson_val *v, int64_t *ns) {
    int64_t ms;
    if (!md_int(v, &ms) || ms < 0 || ms > MD_MAX_MS) return 0;
    *ns = ms * 1000000LL;
    return 1;
}

/* The same, from a string of digits. */
static inline int md_ms_digits(yyjson_val *v, int64_t *ns) {
    int64_t ms;
    if (!md_digits(v, &ms) || ms > MD_MAX_MS) return 0;
    *ns = ms * 1000000LL;
    return 1;
}

static inline int md_str_is(yyjson_val *v, const char *s) {
    return v && yyjson_equals_str(v, s);
}

static const int64_t md_pow10[19] = {
    1LL, 10LL, 100LL, 1000LL, 10000LL, 100000LL, 1000000LL, 10000000LL,
    100000000LL, 1000000000LL, 10000000000LL, 100000000000LL, 1000000000000LL,
    10000000000000LL, 100000000000000LL, 1000000000000000LL,
    10000000000000000LL, 100000000000000000LL, 1000000000000000000LL};

/* A decimal string as mantissa and exponent; 0 if it is not one or the
   mantissa overflows. */
static inline int md_decimal(const char *s, size_t len, int64_t *m, int *e) {
    size_t i = 0;
    int neg = 0, digits = 0, frac = -1;
    uint64_t acc = 0;
    if (i < len && s[i] == '-') { neg = 1; i++; }
    for (; i < len; i++) {
        char c = s[i];
        if (c >= '0' && c <= '9') {
            if (acc > (UINT64_MAX - 9) / 10) return 0;
            acc = acc * 10 + (uint64_t)(c - '0');
            digits++;
            if (frac >= 0) frac++;
        } else if (c == '.' && frac < 0) {
            frac = 0;
        } else {
            return 0;
        }
    }
    if (digits == 0 || frac == 0 || acc > (uint64_t)INT64_MAX) return 0;
    *m = neg ? -(int64_t)acc : (int64_t)acc;
    *e = frac < 0 ? 0 : -frac;
    return 1;
}

/* [m * 10^(scale + e)], rounding half towards +infinity; 0 on overflow. */
static inline int md_scaled(int64_t m, int e, int scale, int64_t *out) {
    int k = scale + e;
    if (k >= 0) {
        if (k > 18) return m == 0 ? (*out = 0, 1) : 0;
        int64_t p = md_pow10[k];
        if (m > INT64_MAX / p || m < -(INT64_MAX / p)) return 0;
        *out = m * p;
    } else {
        if (-k > 18) { *out = 0; return 1; }
        int64_t p = md_pow10[-k], q = m / p, r = m % p;
        if (r >= 0) *out = (2 * r >= p) ? q + 1 : q;
        else *out = (-2 * r > p) ? q - 1 : q;
    }
    return 1;
}

/* A JSON number into [out], which an absent member or a null leaves as it was. 0 for
   anything else. */
static inline int md_number(yyjson_val *v, double *out) {
    if (!v || yyjson_is_null(v)) return 1;
    if (!yyjson_is_num(v)) return 0;
    *out = yyjson_get_num(v);
    return 1;
}

/* Whether [v] is there, and not null. */
static inline int md_present(yyjson_val *v) { return v && !yyjson_is_null(v); }

/* [x * 10^scale] as the nearest integer, a half going up, as Coinlake_md.Scaled.of_float
   has it; 0 if it does not fit an OCaml int, or is not a number. */
static inline int md_scaled_number(double x, int scale, int64_t *out) {
    double p = scale >= 0 && scale <= 18 ? (double)md_pow10[scale] : pow(10., scale);
    double t = x * p;
    if (!(t > -4611686018427387904. && t < 4611686018427387904.)) return 0;
    if (t > -4503599627370496. && t < 4503599627370496.)
        /* A half added to the largest double below it makes 1. */
        t = t == 0.49999999999999994 ? 0. : floor(t + .5);
    *out = (int64_t)t;
    return 1;
}

/* The same, [absent] for a NaN. */
static inline int md_scaled_opt(double x, int scale, int64_t absent, int64_t *out) {
    if (isnan(x)) return *out = absent, 1;
    return md_scaled_number(x, scale, out);
}

/* A JSON number that must be there, scaled by 10^scale. */
static inline int md_scaled_json(yyjson_val *v, int scale, int64_t *out) {
    return v && yyjson_is_num(v) && md_scaled_number(yyjson_get_num(v), scale, out);
}

/* A price: a decimal string, scaled by 10^scale. */
static inline int md_price(yyjson_val *v, int scale, int64_t *out) {
    int64_t m;
    int e;
    return v && yyjson_is_str(v)
           && md_decimal(yyjson_get_str(v), yyjson_get_len(v), &m, &e)
           && md_scaled(m, e, scale, out);
}

/* A size: a decimal string, as its absolute value scaled by the instrument's
   scale. */
static inline int md_size(yyjson_val *v, int qty_scale, int64_t *out) {
    int64_t m;
    int e;
    return v && yyjson_is_str(v)
           && md_decimal(yyjson_get_str(v), yyjson_get_len(v), &m, &e)
           && md_scaled(m < 0 ? -m : m, e, qty_scale, out);
}

#ifdef __cplusplus
}
#endif

#endif
