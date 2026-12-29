#include <pthread.h>
#include <stdlib.h>
#include "jsondec_dbn.h"

#define POOL_BYTES (8 << 20)

/* One key shared by all readers, one lazily allocated pool per thread.
   pthreads calls free on the thread's pool when that thread exits. */
static pthread_once_t pool_once = PTHREAD_ONCE_INIT;
static pthread_key_t pool_key;
static int pool_key_error;

static void create_pool_key(void) {
    pool_key_error = pthread_key_create(&pool_key, free);
}

static void *thread_pool(void) {
    if (pthread_once(&pool_once, create_pool_key) != 0 || pool_key_error)
        return NULL;
    void *pool = pthread_getspecific(pool_key);
    if (pool) return pool;

    pool = malloc(POOL_BYTES);
    if (!pool) return NULL;
    if (pthread_setspecific(pool_key, pool) != 0) {
        free(pool);
        return NULL;
    }
    return pool;
}

int dbn_frame_read(dbn_frame *f, const char *frame, size_t len) {
    yyjson_alc alc;
    void *pool = thread_pool();
    if (!pool) return 0;
    yyjson_alc_pool_init(&alc, pool, POOL_BYTES);
    f->doc = yyjson_read_opts((char *)frame, len, 0, &alc, NULL);
    f->root = f->doc ? yyjson_doc_get_root(f->doc) : NULL;
    return f->doc != NULL;
}
