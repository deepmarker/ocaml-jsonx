/* The runtime of the readers `jsondec_gen gen-md` generates: a frame parsed
   once, and what a generated reader needs to turn the values it finds into
   Coinlake's market data messages. Hand-written and small on purpose, so that
   what a generated reader does is in its own text, and what every reader does
   the same is here.

   The messages are SBE, each preceded by its length; their schema is
   coinlake_md.xml in the exchanges repository, whose tests check these bytes
   against the codec generated from it. */

#ifndef JSONDEC_MD_H
#define JSONDEC_MD_H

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

/* What the lane knows once it has the symbol. */
typedef struct {
    uint16_t publisher_id;
    uint32_t instrument_id;
    int qty_scale; /* a size is scaled by 10^qty_scale */
    int64_t ts_recv; /* nanoseconds since the epoch */
} md_ids;

/* The layouts: a message's length (which does not count itself), the SBE
   header, the block. Written packed, as SBE lays them out. */
#pragma pack(push, 1)
typedef struct {
    uint32_t length;
    uint16_t block_length;
    uint16_t template_id;
    uint16_t schema_id;
    uint16_t version;
} md_header;

typedef struct {
    md_header hd;
    int64_t ts_event;
    int64_t ts_recv;
    int64_t px;
    int64_t qty;
    uint64_t sequence;
    int32_t ts_in_delta;
    uint32_t instrument_id;
    uint16_t publisher_id;
    int8_t px_exponent;
    int8_t qty_exponent;
    char side;
} md_trade;

typedef struct {
    md_header hd;
    int64_t ts_event;
    int64_t ts_recv;
    int64_t bid_px;
    int64_t bid_qty;
    int64_t ask_px;
    int64_t ask_qty;
    uint64_t update_id;
    uint32_t bid_count;
    uint32_t ask_count;
    int32_t ts_in_delta;
    uint32_t instrument_id;
    uint16_t publisher_id;
    int8_t px_exponent;
    int8_t qty_exponent;
} md_quote;

typedef struct {
    md_header hd;
    int64_t ts_event;
    int64_t ts_recv;
    uint64_t session_id;
    uint64_t first_update_id;
    uint64_t last_update_id;
    int32_t ts_in_delta;
    uint32_t instrument_id;
    uint32_t coverage;
    uint16_t publisher_id;
    int8_t px_exponent;
    int8_t qty_exponent;
    uint8_t origin;
    uint8_t rule;
    uint8_t flags;
    uint16_t level_length;
    uint16_t levels;
} md_book;

typedef struct {
    int64_t px;
    int64_t qty;
    char side;
} md_level;
#pragma pack(pop)

_Static_assert(sizeof(md_header) == 12, "header");
_Static_assert(sizeof(md_trade) == 12 + 53, "trade");
_Static_assert(sizeof(md_quote) == 12 + 76, "quote");
_Static_assert(sizeof(md_book) == 12 + 59 + 4, "book");
_Static_assert(sizeof(md_level) == 17, "level");

enum { MD_SCHEMA_ID = 0x4D44, MD_SCHEMA_VERSION = 2 };
enum { MD_TRADE = 2, MD_QUOTE = 3, MD_BOOK = 4 };
enum { MD_SNAPSHOT = 1 << 0 };

/* An absent price, id, count and enum: SBE's nulls. */
#define MD_NO_PRICE INT64_MIN
#define MD_NO_COUNT UINT32_MAX
#define MD_NO_ENUM 0xFF

/* A count of 65535 is the null of its type. */
#define MD_MAX_LEVELS 0xFFFE

/* A price is a multiple of 1e-9. */
#define MD_PRICE_SCALE 9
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

/* Milliseconds as nanoseconds. A frame stamped beyond the year 2286 is not a
   timestamp. */
static inline int md_ms(yyjson_val *v, int64_t *ns) {
    int64_t ms;
    if (!md_int(v, &ms) || ms < 0 || ms >= 10000000000000LL) return 0;
    *ns = ms * 1000000LL;
    return 1;
}

/* The same, from a string of digits. */
static inline int md_ms_digits(yyjson_val *v, int64_t *ns) {
    int64_t ms;
    if (!md_digits(v, &ms) || ms >= 10000000000000LL) return 0;
    *ns = ms * 1000000LL;
    return 1;
}

static inline int md_str_is(yyjson_val *v, const char *s) {
    return v && yyjson_equals_str(v, s);
}

/* The receive time less [ts], in nanoseconds, held to what an int32 can say. */
static inline int32_t md_delta(const md_ids *ids, int64_t ts) {
    int64_t d = ids->ts_recv - ts;
    return (int32_t)(d > INT32_MAX ? INT32_MAX : d < INT32_MIN ? INT32_MIN : d);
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

/* A price: a decimal string, scaled by 1e9. */
static inline int md_price(yyjson_val *v, int64_t *out) {
    int64_t m;
    int e;
    return v && yyjson_is_str(v)
           && md_decimal(yyjson_get_str(v), yyjson_get_len(v), &m, &e)
           && md_scaled(m, e, MD_PRICE_SCALE, out);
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

static inline md_header md_header_of(size_t size, size_t block, uint16_t template_id) {
    md_header hd = {(uint32_t)(size - sizeof(uint32_t)), (uint16_t)block, template_id,
                    MD_SCHEMA_ID, MD_SCHEMA_VERSION};
    return hd;
}

static inline uint8_t *md_put_trade(uint8_t *out, const md_ids *ids, int64_t ts_evt,
                                    int64_t price, int64_t qty, char side,
                                    int64_t sequence, int32_t ts_in_delta) {
    md_trade r;
    r.hd = md_header_of(sizeof r, sizeof r - sizeof r.hd, MD_TRADE);
    r.ts_event = ts_evt;
    r.ts_recv = ids->ts_recv;
    r.px = price;
    r.qty = qty;
    r.sequence = (uint64_t)sequence;
    r.ts_in_delta = ts_in_delta;
    r.instrument_id = ids->instrument_id;
    r.publisher_id = ids->publisher_id;
    r.px_exponent = -MD_PRICE_SCALE;
    r.qty_exponent = (int8_t)-ids->qty_scale;
    r.side = side;
    memcpy(out, &r, sizeof r);
    return out + sizeof r;
}

/* The best level of both sides. */
static inline uint8_t *md_put_quote(uint8_t *out, const md_ids *ids, int64_t ts_evt,
                                    int64_t bid_px, int64_t ask_px, int64_t bid_qty,
                                    int64_t ask_qty, uint32_t bid_count,
                                    uint32_t ask_count, int64_t update_id,
                                    int32_t ts_in_delta) {
    md_quote r;
    r.hd = md_header_of(sizeof r, sizeof r - sizeof r.hd, MD_QUOTE);
    r.ts_event = ts_evt;
    r.ts_recv = ids->ts_recv;
    r.bid_px = bid_px;
    r.bid_qty = bid_qty;
    r.ask_px = ask_px;
    r.ask_qty = ask_qty;
    r.update_id = (uint64_t)update_id;
    r.bid_count = bid_count;
    r.ask_count = ask_count;
    r.ts_in_delta = ts_in_delta;
    r.instrument_id = ids->instrument_id;
    r.publisher_id = ids->publisher_id;
    r.px_exponent = -MD_PRICE_SCALE;
    r.qty_exponent = (int8_t)-ids->qty_scale;
    memcpy(out, &r, sizeof r);
    return out + sizeof r;
}

static inline uint8_t *md_put_level(uint8_t *out, char side, int64_t price,
                                    int64_t qty) {
    md_level r = {price, qty, side};
    memcpy(out, &r, sizeof r);
    return out + sizeof r;
}

/* A book is its levels, then what comes ahead of them, once they are counted:
   [out] is where the message starts and [end] where its levels, which started
   at [out + sizeof(md_book)], do. What the connection knows of it (its session,
   coverage, origin and rule) is left absent, for the caller to put. Its length,
   or -1 when it holds more levels than a message can. */
static inline long md_book_finish(uint8_t *out, uint8_t *end, const md_ids *ids,
                                  int64_t ts_evt, int64_t first_id, int64_t last_id,
                                  int32_t ts_in_delta, int snapshot) {
    size_t levels = (size_t)(end - out - (long)sizeof(md_book)) / sizeof(md_level);
    md_book r;
    if (levels > MD_MAX_LEVELS) return -1;
    r.hd = md_header_of((size_t)(end - out), 59, MD_BOOK);
    r.ts_event = ts_evt;
    r.ts_recv = ids->ts_recv;
    r.session_id = 0;
    r.first_update_id = (uint64_t)first_id;
    r.last_update_id = (uint64_t)last_id;
    r.ts_in_delta = ts_in_delta;
    r.instrument_id = ids->instrument_id;
    r.coverage = MD_NO_COUNT;
    r.publisher_id = ids->publisher_id;
    r.px_exponent = -MD_PRICE_SCALE;
    r.qty_exponent = (int8_t)-ids->qty_scale;
    r.origin = MD_NO_ENUM;
    r.rule = MD_NO_ENUM;
    r.flags = snapshot ? MD_SNAPSHOT : 0;
    r.level_length = sizeof(md_level);
    r.levels = (uint16_t)levels;
    memcpy(out, &r, sizeof r);
    return (long)(end - out);
}

#ifdef __cplusplus
}
#endif

#endif
