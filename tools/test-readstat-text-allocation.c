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

/* Exercise the bundled allocator, including its destructive size-limit
 * failures. Track its underlying allocations for fault injection and ownership
 * checks; linked dependencies retain their ordinary allocator. */
#define readstat_malloc test_readstat_malloc
#define readstat_calloc test_readstat_calloc
#define readstat_realloc test_readstat_realloc
#define malloc tracked_malloc
#define realloc tracked_realloc
#define free tracked_free
#include "../src/readstat/readstat_malloc.c"
#undef realloc
#undef malloc
#include "../src/readstat/sas/readstat_sas7bdat_read.c"
#undef free
#undef readstat_realloc
#undef readstat_calloc
#undef readstat_malloc

static void check_scratch_reuse(void) {
    sas7bdat_ctx_t ctx = {0};
    ctx.max_col_width = 8;
    assert(sas7bdat_reserve_scratch(&ctx) == READSTAT_OK);
    assert(ctx.scratch_buffer_len == 33);
    char *original = ctx.scratch_buffer;
    int before = allocation_count;
    for (int i = 0; i < 100; ++i)
        assert(sas7bdat_reserve_scratch(&ctx) == READSTAT_OK);
    assert(allocation_count == before && ctx.scratch_buffer == original);
    ctx.max_col_width = 16;
    fail_at = allocation_count + 1;
    assert(sas7bdat_reserve_scratch(&ctx) == READSTAT_ERROR_MALLOC);
    assert(ctx.scratch_buffer == original && ctx.scratch_buffer_len == 33);
    fail_at = 0;
    assert(sas7bdat_reserve_scratch(&ctx) == READSTAT_OK);
    assert(ctx.scratch_buffer_len == 65);
    original = ctx.scratch_buffer;
    ctx.max_col_width = MAX_MALLOC_SIZE;
    assert(sas7bdat_reserve_scratch(&ctx) == READSTAT_ERROR_MALLOC);
    assert(ctx.scratch_buffer == original && ctx.scratch_buffer_len == 65);
    tracked_free(ctx.scratch_buffer);
}

static void check_allocator_limit_contract(void) {
    void *ptr = test_readstat_malloc(1);
    int slot = tracked_index(ptr);
    assert(test_readstat_realloc(ptr, MAX_MALLOC_SIZE + 1) == NULL);
    assert(tracked_ptrs[slot] == NULL);
}

static void check_array_limit(void) {
    size_t capacity = MAX_MALLOC_SIZE / sizeof(char *);
    if (capacity > MAX_MALLOC_SIZE / sizeof(size_t))
        capacity = MAX_MALLOC_SIZE / sizeof(size_t);
    assert(capacity < INT_MAX);
    fail_at = 0;
    sas7bdat_ctx_t *ctx = tracked_malloc(sizeof(*ctx));
    memset(ctx, 0, sizeof(*ctx));
    ctx->subheader_signature_size = 4;
    ctx->text_blob_count = capacity - 1;
    ctx->text_blobs = test_readstat_malloc((capacity - 1) * sizeof(char *));
    ctx->text_blob_lengths = test_readstat_malloc((capacity - 1) * sizeof(size_t));
    memset(ctx->text_blobs, 0, (capacity - 1) * sizeof(char *));
    memset(ctx->text_blob_lengths, 0, (capacity - 1) * sizeof(size_t));
    ctx->text_blobs[0] = test_readstat_malloc(4);
    memcpy(ctx->text_blobs[0], "old", 4);
    ctx->text_blob_lengths[0] = 4;

    char text[24] = {0};
    uint16_t remainder = sizeof(text) - 12;
    memcpy(text + 4, &remainder, sizeof(remainder));
    memcpy(text + 8, "metadata", 8);
    assert(sas7bdat_parse_column_text_subheader(text, sizeof(text), ctx) == READSTAT_OK);
    assert(ctx->text_blob_count == capacity);
    char **blobs = ctx->text_blobs;
    size_t *lengths = ctx->text_blob_lengths;
    int blobs_slot = tracked_index(blobs);
    int lengths_slot = tracked_index(lengths);
    int allocations = allocation_count;
    for (int retry = 0; retry < 2; retry++) {
        assert(sas7bdat_parse_column_text_subheader(text, sizeof(text), ctx) == READSTAT_ERROR_MALLOC);
        assert(allocation_count == allocations);
        assert(ctx->text_blob_count == capacity);
        assert(ctx->text_blobs == blobs && tracked_ptrs[blobs_slot] == blobs);
        assert(ctx->text_blob_lengths == lengths && tracked_ptrs[lengths_slot] == lengths);
        assert(ctx->text_blob_lengths[0] == 4);
        assert(memcmp(ctx->text_blobs[0], "old", 4) == 0);
        assert(ctx->text_blob_lengths[capacity - 1] == sizeof(text) - 4);
        assert(memcmp(ctx->text_blobs[capacity - 1], text + 4, sizeof(text) - 4) == 0);
    }
    sas7bdat_ctx_free(ctx);
    for (int i = 0; i < 16; i++) assert(tracked_ptrs[i] == NULL);
}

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
    check_allocator_limit_contract();
    check_scratch_reuse();
    check_array_limit();
    for (int existing = 0; existing <= 2; existing++)
        for (int failure = 0; failure <= 3; failure++)
            for (int retry = 0; retry <= 1; retry++)
                check_case(existing, failure, retry);
    puts("Allocator-limit boundary and 24 allocation/cleanup cases passed");
    return 0;
}
