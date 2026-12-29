#include <stdlib.h>
#include "jsondec_dbn.h"

#define POOL_BYTES (8 << 20)

static _Thread_local char *pool;

int dbn_frame_read(dbn_frame *f, const char *frame, size_t len) {
    yyjson_alc alc;
    if (!pool) pool = malloc(POOL_BYTES);
    if (!pool) return 0;
    yyjson_alc_pool_init(&alc, pool, POOL_BYTES);
    f->doc = yyjson_read_opts((char *)frame, len, 0, &alc, NULL);
    f->root = f->doc ? yyjson_doc_get_root(f->doc) : NULL;
    return f->doc != NULL;
}
