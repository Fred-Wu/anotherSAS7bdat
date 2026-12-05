/* Standalone fault-injection test of the actual bundled parser and cleanup.
 * See tools/test-readstat-text-allocation.R for the compiler invocation. */
#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

static void *tracked_ptrs[16];
static size_t tracked_sizes[16];
static int allocation_count, fail_at;

static int tracked_index(void *ptr) {
    for (int i = 0; i < 16; i++)
        if (tracked_ptrs[i] == ptr) return i;
    assert(!"Free or realloc of an unowned pointer");
    abort();
}

static void tracked_free(void *ptr) {
    if (!ptr) return;
    int i = tracked_index(ptr);
    tracked_ptrs[i] = NULL;
    free(ptr);
}

static void *tracked_malloc(size_t size) {
    if (++allocation_count == fail_at) return NULL;
    void *ptr = malloc(size);
    assert(ptr);
    memset(ptr, 0xa5, size); /* Do not let zero-filled new slots hide bad cleanup. */
    int i = tracked_index(NULL);
    tracked_ptrs[i] = ptr;
    tracked_sizes[i] = size;
    return ptr;
}

static void *tracked_realloc(void *ptr, size_t size) {
    void *replacement = tracked_malloc(size);
    if (!replacement) return NULL;
    if (ptr) {
        size_t old_size = tracked_sizes[tracked_index(ptr)];
        memcpy(replacement, ptr, old_size < size ? old_size : size);
        tracked_free(ptr);
    }
    return replacement;
}

/* Only allocations in the parser are redirected. Linked dependencies and
 * the test's tracking implementation retain the ordinary allocator. */
#define readstat_malloc tracked_malloc
#define readstat_realloc tracked_realloc
#define free tracked_free
#include "../src/readstat/sas/readstat_sas7bdat_read.c"
#undef free
#undef readstat_realloc
#undef readstat_malloc

static void check_case(int existing, int failure, int retry) {
    allocation_count = 0;
    fail_at = 0;
    sas7bdat_ctx_t *ctx = tracked_malloc(sizeof(*ctx));
    memset(ctx, 0, sizeof(*ctx));
    ctx->subheader_signature_size = 4;
    char text[24] = {0};
    uint16_t remainder = sizeof(text) - 12;
    memcpy(text + 4, &remainder, sizeof(remainder));
    memcpy(text + 8, "metadata", 8);
    for (int i = 0; i < existing; i++)
        assert(sas7bdat_parse_column_text_subheader(text, sizeof(text), ctx) == READSTAT_OK);
    char *first = existing ? ctx->text_blobs[0] : NULL;

    allocation_count = 0;
    fail_at = failure;
    readstat_error_t status = sas7bdat_parse_column_text_subheader(text, sizeof(text), ctx);
    assert(status == (failure ? READSTAT_ERROR_MALLOC : READSTAT_OK));
    assert(ctx->text_blob_count == existing + !failure);
    if (existing) {
        assert(ctx->text_blobs[0] == first);
        assert(ctx->text_blob_lengths[0] == sizeof(text) - 4);
        assert(memcmp(first, text + 4, sizeof(text) - 4) == 0);
    }
    if (retry) {
        fail_at = 0;
        assert(sas7bdat_parse_column_text_subheader(text, sizeof(text), ctx) == READSTAT_OK);
        assert(ctx->text_blob_count == existing + !failure + 1);
    }
    sas7bdat_ctx_free(ctx);
    for (int i = 0; i < 16; i++) assert(tracked_ptrs[i] == NULL);
}

int main(void) {
    for (int existing = 0; existing <= 2; existing++)
        for (int failure = 0; failure <= 3; failure++)
            for (int retry = 0; retry <= 1; retry++)
                check_case(existing, failure, retry);
    puts("24 allocation/cleanup cases passed");
    return 0;
}
