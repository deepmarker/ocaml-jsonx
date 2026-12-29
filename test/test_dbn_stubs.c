#include <stdint.h>
#include <string.h>

#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>

#include <jsondec_dbn.h>

value test_dbn_int(value s)
{
    CAMLparam1(s);
    dbn_frame f;
    int64_t out = 0;
    if (!dbn_frame_read(&f, String_val(s), caml_string_length(s)))
        CAMLreturn(Val_none);
    if (!dbn_int(f.root, &out))
        CAMLreturn(Val_none);
    CAMLreturn(caml_alloc_some(caml_copy_int64(out)));
}

/* Exercises dbn_rows_finish on a buffer offset by [offset] bytes (not 8-byte
   aligned) and on an empty range [first == last]. Returns 1 if every patched
   field and flag matches. */
value test_dbn_rows_finish_unaligned(value v_offset)
{
    CAMLparam1(v_offset);
    size_t offset = (size_t)Long_val(v_offset);
    uint8_t raw[sizeof(dbn_mbo) * 2 + 16];
    memset(raw, 0xA5, sizeof raw);

    uint8_t *base = raw + offset;
    dbn_ids ids = {
        .publisher_id = 7,
        .instrument_id = 42,
        .qty_scale = 8,
        .ts_recv = 1700000000500000000LL,
    };

    /* Empty range must not touch memory before [first]. */
    dbn_rows_finish(base, base, 1, 2, 3, 4, 1);
    for (size_t i = 0; i < sizeof raw; i++) {
        if (raw[i] != 0xA5)
            CAMLreturn(Val_false);
    }

    uint8_t *p = base;
    p = dbn_put_row(p, &ids, 'A', 'B', 100000000000LL, 500);
    p = dbn_put_row(p, &ids, 'A', 'A', 101000000000LL, 750);
    dbn_rows_finish(base, p, 1700000000000000000LL, 999ULL, 123U, 500000000, 1);

    dbn_mbo r0, r1;
    memcpy(&r0, base, sizeof r0);
    memcpy(&r1, base + sizeof r0, sizeof r1);

    int ok =
        r0.hd.ts_event == 1700000000000000000ULL &&
        r0.order_id == 999ULL &&
        r0.sequence == 123U &&
        r0.ts_in_delta == 500000000 &&
        r0.flags == (DBN_F_MBP | DBN_F_SNAPSHOT) &&
        r1.hd.ts_event == 1700000000000000000ULL &&
        r1.order_id == 999ULL &&
        r1.sequence == 123U &&
        r1.ts_in_delta == 500000000 &&
        r1.flags == (DBN_F_MBP | DBN_F_SNAPSHOT | DBN_F_LAST);

    CAMLreturn(Val_bool(ok));
}
