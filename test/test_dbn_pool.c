/* Run with make test-dbn-pool. Each worker must release its pool on exit
   without invalidating the frame on the calling thread. */
#include <assert.h>
#include <pthread.h>
#include "jsondec_dbn.h"

static void *read_frames(void *arg) {
    (void)arg;
    dbn_frame f;
    int64_t n;
    assert(dbn_frame_read(&f, "1", 1));
    assert(dbn_frame_read(&f, "2", 1));
    assert(dbn_int(f.root, &n) && n == 2);
    return NULL;
}

int main(void) {
    dbn_frame f;
    assert(dbn_frame_read(&f, "42", 2));
    for (int i = 0; i < 4; ++i) {
        pthread_t thread;
        int64_t n;
        assert(pthread_create(&thread, NULL, read_frames, NULL) == 0);
        assert(pthread_join(thread, NULL) == 0);
        assert(dbn_int(f.root, &n) && n == 42);
    }
    return 0;
}
