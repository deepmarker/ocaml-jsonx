/* The runtime of the readers `jsondec_gen gen-dbn` generates: a frame parsed
   once, and what a generated reader needs to turn the values it finds into DBN
   records. Hand-written and small on purpose, so that what a generated reader
   does is in its own text, and what every reader does the same is here.

   The record layouts are declared from the DBN spec (the dbn crate) with their
   sizes asserted. dbn-c's generated header exports only the types its API
   reaches, which leaves these out. */

#ifndef JSONDEC_DBN_H
#define JSONDEC_DBN_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <yyjson.h>

#ifdef __cplusplus
extern "C" {
#endif

/* One frame, parsed. Valid until the next [dbn_frame_read]: every reader's
   strings point into it. */
typedef struct {
    yyjson_doc *doc;
    yyjson_val *root;
} dbn_frame;

/* 1 if [frame] is a JSON document, 0 if it is not. The document is built in a
   thread-local pool that is reused by the next read on the same thread, so a
   read allocates nothing. */
int dbn_frame_read(dbn_frame *f, const char *frame, size_t len);

/* What the lane knows once it has the symbol. */
typedef struct {
    uint16_t publisher_id;
    uint32_t instrument_id;
    int qty_scale; /* a size is scaled by 10^qty_scale */
    int64_t ts_recv; /* nanoseconds since the epoch */
} dbn_ids;

typedef struct {
    uint8_t length; /* in 4-byte words */
    uint8_t rtype;
    uint16_t publisher_id;
    uint32_t instrument_id;
    uint64_t ts_event;
} dbn_header;

typedef struct {
    dbn_header hd;
    uint64_t order_id;
    int64_t price;
    uint32_t size;
    uint8_t flags;
    uint8_t channel_id;
    char action;
    char side;
    uint64_t ts_recv;
    int32_t ts_in_delta;
    uint32_t sequence;
} dbn_mbo;

typedef struct {
    dbn_header hd;
    int64_t price;
    uint32_t size;
    char action;
    char side;
    uint8_t flags;
    uint8_t depth;
    uint64_t ts_recv;
    int32_t ts_in_delta;
    uint32_t sequence;
} dbn_trade;

typedef struct {
    dbn_trade t; /* the leading fields are a trade's */
    int64_t bid_px;
    int64_t ask_px;
    uint32_t bid_sz;
    uint32_t ask_sz;
    uint32_t bid_ct;
    uint32_t ask_ct;
} dbn_mbp1;

_Static_assert(sizeof(dbn_header) == 16, "header");
_Static_assert(sizeof(dbn_mbo) == 56 && offsetof(dbn_mbo, sequence) == 52, "mbo");
_Static_assert(sizeof(dbn_trade) == 48 && offsetof(dbn_trade, sequence) == 44, "trade");
_Static_assert(sizeof(dbn_mbp1) == 80 && offsetof(dbn_mbp1, bid_px) == 48, "mbp1");

enum { DBN_RTYPE_MBP0 = 0x00, DBN_RTYPE_MBP1 = 0x01, DBN_RTYPE_MBO = 0xa0 };
enum { DBN_F_LAST = 1 << 7, DBN_F_TOB = 1 << 6, DBN_F_SNAPSHOT = 1 << 5, DBN_F_MBP = 1 << 4 };

/* DBN's undefined price: a quote with no level on a side. */
#define DBN_PRICE_UNDEF INT64_MAX

#define DBN_PRICE_SCALE 9
#define DBN_MAX_SIZE 0xFFFFFFFFLL
#define DBN_INT53 9007199254740991LL

/* The path helpers pass a missing value through, so a path is one
   expression and a miss anywhere on it is a NULL at the end. */
static inline yyjson_val *dbn_obj(yyjson_val *v, const char *key) {
    return v ? yyjson_obj_get(v, key) : NULL;
}

static inline yyjson_val *dbn_idx(yyjson_val *v, size_t i) {
    return v ? yyjson_arr_get(v, i) : NULL;
}

/* An integer the venue sent as one, exactly, within what a double holds. */
static inline int dbn_int(yyjson_val *v, int64_t *out) {
    if (!v || !yyjson_is_int(v)) return 0;
    if (yyjson_is_uint(v)) {
        uint64_t u = unsafe_yyjson_get_uint(v);
        if (u > (uint64_t)DBN_INT53) return 0;
        *out = (int64_t)u;
        return 1;
    }
    int64_t x = unsafe_yyjson_get_sint(v);
    if (x < -DBN_INT53 || x > DBN_INT53) return 0;
    *out = x;
    return 1;
}

/* A non-negative integer the venue sent as a string of decimal digits. */
static inline int dbn_digits(yyjson_val *v, int64_t *out) {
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

/* Milliseconds as nanoseconds. A frame stamped beyond the year 2286 is not a
   timestamp. */
static inline int dbn_ms(yyjson_val *v, int64_t *ns) {
    int64_t ms;
    if (!dbn_int(v, &ms) || ms < 0 || ms >= 10000000000000LL) return 0;
    *ns = ms * 1000000LL;
    return 1;
}

/* The same, from a string of digits. */
static inline int dbn_ms_digits(yyjson_val *v, int64_t *ns) {
    int64_t ms;
    if (!dbn_digits(v, &ms) || ms >= 10000000000000LL) return 0;
    *ns = ms * 1000000LL;
    return 1;
}

static inline int dbn_str_is(yyjson_val *v, const char *s) {
    return v && yyjson_equals_str(v, s);
}

static inline uint32_t dbn_u32(int64_t x) { return (uint32_t)(x % 4294967296LL); }

/* The receive time less [ts], low 32 bits, as DBN's signed [ts_in_delta]. */
static inline int32_t dbn_delta(const dbn_ids *ids, int64_t ts) {
    return (int32_t)(uint32_t)(uint64_t)(ids->ts_recv - ts);
}

static const int64_t dbn_pow10[19] = {
    1LL, 10LL, 100LL, 1000LL, 10000LL, 100000LL, 1000000LL, 10000000LL,
    100000000LL, 1000000000LL, 10000000000LL, 100000000000LL, 1000000000000LL,
    10000000000000LL, 100000000000000LL, 1000000000000000LL,
    10000000000000000LL, 100000000000000000LL, 1000000000000000000LL};

/* A decimal string as mantissa and exponent; 0 if it is not one or the
   mantissa overflows. */
static inline int dbn_decimal(const char *s, size_t len, int64_t *m, int *e) {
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
static inline int dbn_scaled(int64_t m, int e, int scale, int64_t *out) {
    int k = scale + e;
    if (k >= 0) {
        if (k > 18) return m == 0 ? (*out = 0, 1) : 0;
        int64_t p = dbn_pow10[k];
        if (m > INT64_MAX / p || m < -(INT64_MAX / p)) return 0;
        *out = m * p;
    } else {
        if (-k > 18) { *out = 0; return 1; }
        int64_t p = dbn_pow10[-k], q = m / p, r = m % p;
        if (r >= 0) *out = (2 * r >= p) ? q + 1 : q;
        else *out = (-2 * r > p) ? q - 1 : q;
    }
    return 1;
}

/* A price: a decimal string, scaled by 1e9. */
static inline int dbn_price(yyjson_val *v, int64_t *out) {
    int64_t m;
    int e;
    return v && yyjson_is_str(v)
           && dbn_decimal(yyjson_get_str(v), yyjson_get_len(v), &m, &e)
           && dbn_scaled(m, e, DBN_PRICE_SCALE, out);
}

/* A size: a decimal string, as its absolute value scaled by the instrument's
   scale, capped to what a u32 holds. */
static inline int dbn_size(yyjson_val *v, int qty_scale, uint32_t *out) {
    int64_t m, s;
    int e;
    if (!v || !yyjson_is_str(v)
        || !dbn_decimal(yyjson_get_str(v), yyjson_get_len(v), &m, &e)
        || !dbn_scaled(m < 0 ? -m : m, e, qty_scale, &s))
        return 0;
    *out = (uint32_t)(s > DBN_MAX_SIZE ? DBN_MAX_SIZE : s);
    return 1;
}

static inline void dbn_header_put(dbn_header *hd, const dbn_ids *ids, size_t size,
                                  uint8_t rtype, int64_t ts_evt) {
    hd->length = (uint8_t)(size / 4);
    hd->rtype = rtype;
    hd->publisher_id = ids->publisher_id;
    hd->instrument_id = ids->instrument_id;
    hd->ts_event = (uint64_t)ts_evt;
}

static inline uint8_t *dbn_put_trade(uint8_t *out, const dbn_ids *ids, int64_t ts_evt,
                                     int64_t price, uint32_t sz, char side,
                                     uint32_t sequence, int32_t ts_in_delta) {
    dbn_trade r;
    memset(&r, 0, sizeof r);
    dbn_header_put(&r.hd, ids, sizeof r, DBN_RTYPE_MBP0, ts_evt);
    r.price = price;
    r.size = sz;
    r.action = 'T';
    r.side = side;
    r.ts_recv = (uint64_t)ids->ts_recv;
    r.ts_in_delta = ts_in_delta;
    r.sequence = sequence;
    memcpy(out, &r, sizeof r);
    return out + sizeof r;
}

/* A top-of-book quote: a change on no side, flagged top of book, holding both
   sides' best level. */
static inline uint8_t *dbn_put_quote(uint8_t *out, const dbn_ids *ids, int64_t ts_evt,
                                     int64_t bid_px, int64_t ask_px, uint32_t bid_sz,
                                     uint32_t ask_sz, uint32_t bid_ct, uint32_t ask_ct,
                                     uint32_t sequence, int32_t ts_in_delta) {
    dbn_mbp1 r;
    memset(&r, 0, sizeof r);
    dbn_header_put(&r.t.hd, ids, sizeof r, DBN_RTYPE_MBP1, ts_evt);
    r.t.price = DBN_PRICE_UNDEF;
    r.t.action = 'M';
    r.t.side = 'N';
    r.t.flags = DBN_F_LAST | DBN_F_TOB;
    r.t.ts_recv = (uint64_t)ids->ts_recv;
    r.t.ts_in_delta = ts_in_delta;
    r.t.sequence = sequence;
    r.bid_px = bid_px;
    r.ask_px = ask_px;
    r.bid_sz = bid_sz;
    r.ask_sz = ask_sz;
    r.bid_ct = bid_ct;
    r.ask_ct = ask_ct;
    memcpy(out, &r, sizeof r);
    return out + sizeof r;
}

/* A book row. What belongs to the whole message (the event time, the ids, the
   transit) is not known when the first row is written, so [dbn_rows_finish]
   puts it on every row once the last is. */
static inline uint8_t *dbn_put_row(uint8_t *out, const dbn_ids *ids, char action,
                                   char side, int64_t price, uint32_t sz) {
    dbn_mbo r;
    memset(&r, 0, sizeof r);
    dbn_header_put(&r.hd, ids, sizeof r, DBN_RTYPE_MBO, 0);
    r.price = price;
    r.size = sz;
    r.flags = DBN_F_MBP;
    r.action = action;
    r.side = side;
    r.ts_recv = (uint64_t)ids->ts_recv;
    memcpy(out, &r, sizeof r);
    return out + sizeof r;
}

static inline void dbn_rows_finish(uint8_t *first, uint8_t *last, int64_t ts_evt,
                                   uint64_t order_id, uint32_t sequence,
                                   int32_t ts_in_delta, int snapshot) {
    for (uint8_t *p = first; p < last; p += sizeof(dbn_mbo)) {
        dbn_mbo r;
        memcpy(&r, p, sizeof r);
        r.hd.ts_event = (uint64_t)ts_evt;
        r.order_id = order_id;
        r.sequence = sequence;
        r.ts_in_delta = ts_in_delta;
        if (snapshot) r.flags |= DBN_F_SNAPSHOT;
        if (p + sizeof(dbn_mbo) == last) r.flags |= DBN_F_LAST;
        memcpy(p, &r, sizeof r);
    }
}

#ifdef __cplusplus
}
#endif

#endif
