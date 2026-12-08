/* Count actual iconv calls in the bundled conversion implementation. */
#include <assert.h>
#include <iconv.h>
#include <stdio.h>
#include <string.h>

#ifndef ICONV_CONST
#define ICONV_CONST
#endif

static unsigned int converter_calls;

static size_t counted_iconv(iconv_t converter, ICONV_CONST char **src,
        size_t *src_len, char **dst, size_t *dst_len) {
    ++converter_calls;
    return iconv(converter, src, src_len, dst, dst_len);
}

/* Include the implementation so the test measures its converter calls,
 * without modifying the production API or replacing the real converter. */
#undef iconv
#define iconv counted_iconv
#include "../src/readstat/readstat_convert.c"
#undef iconv
#include "../src/readstat/sas/readstat_sas7bdat_read.c"

typedef readstat_error_t (*convert_fn)(char *, size_t, const char *, size_t, iconv_t);

static void check_value(convert_fn convert, iconv_t converter, const char *src,
        size_t src_len, const char *expected, unsigned int calls) {
    char out[32];
    memset(out, 'X', sizeof(out));
    unsigned int before = converter_calls;
    assert(convert(out, sizeof(out), src, src_len, converter) == READSTAT_OK);
    assert(strcmp(out, expected) == 0);
    assert(out[strlen(expected) + 1] == 'X');
    assert(converter_calls - before == calls);
}

static void check_empty(iconv_t converter) {
    char out = 'X';
    unsigned int before = converter_calls;
    assert(readstat_convert(&out, 0, "   ", 3, converter) ==
            READSTAT_ERROR_CONVERT_LONG_STRING);
    assert(out == 'X');
    assert(readstat_convert(&out, 1, "   ", 3, converter) == READSTAT_OK);
    assert(out == '\0');
    unsigned int calls = converter ? 1 : 0;
    assert(converter_calls == before + calls);

    /* Generic conversion is unchanged, including its zero-length iconv call. */
    check_value(readstat_convert, converter, "", 0, "", calls);
    check_value(readstat_convert, converter, "        ", 8, "", calls);
    check_value(readstat_convert, converter, "\0\0", 2, "", calls);
    check_value(readstat_convert, converter, " \0 \0", 4, "", calls);
    check_value(readstat_convert_notrim, converter, "", 0, "", calls);
    check_value(readstat_convert_notrim, converter, "\0\0", 2, "", calls);
}

/* Exercise the actual SAS cell decoder, not a surrogate predicate. */
typedef struct {
    unsigned int calls;
    readstat_type_t type;
    char text[32];
    double number;
} callback_state_t;

static int count_value(int row, readstat_variable_t *variable,
        readstat_value_t value, void *user_ctx) {
    callback_state_t *state = user_ctx;
    assert(row == 3);
    ++state->calls;
    state->type = value.type;
    if (value.type == READSTAT_TYPE_STRING) {
        assert(variable->value_string_length == strlen(value.v.string_value));
        assert(variable->value_string_length < sizeof(state->text));
        strcpy(state->text, value.v.string_value);
    } else {
        state->number = value.v.double_value;
    }
    return READSTAT_HANDLER_OK;
}

static void check_callbacks(iconv_t converter) {
    char scratch[32];
    callback_state_t state = {0};
    sas7bdat_ctx_t ctx = {0};
    readstat_variable_t variable = {0};
    col_info_t col = {0};
    ctx.scratch_buffer = scratch;
    ctx.scratch_buffer_len = sizeof(scratch);
    ctx.converter = converter;
    ctx.parsed_row_count = 3;
    ctx.little_endian = 1;
    ctx.handle.value = count_value;
    ctx.user_ctx = &state;
    col.type = variable.type = READSTAT_TYPE_STRING;
    col.width = 8;

    /* Default and last-selected-column behavior: blanks still notify. */
    unsigned int before = converter_calls;
    assert(sas7bdat_handle_data_value(&variable, &col, "        ", &ctx) == READSTAT_OK);
    assert(state.calls == 1 && strcmp(state.text, "") == 0);
    variable.skip_empty_string = 1;
    memset(scratch, 'X', sizeof(scratch));
    assert(sas7bdat_handle_data_value(&variable, &col, "        ", &ctx) == READSTAT_OK);
    assert(sas7bdat_handle_data_value(&variable, &col, " \0 \0 \0 \0", &ctx) == READSTAT_OK);
    assert(state.calls == 1 && converter_calls == before);
    assert(scratch[0] == 'X'); /* No conversion or scratch write for skipped cells. */
    assert(sas7bdat_handle_data_value(&variable, &col, "  code  ", &ctx) == READSTAT_OK);
    assert(state.calls == 2 && strcmp(state.text, "  code") == 0);
    assert(converter_calls == before + (converter ? 1 : 0));
    assert(sas7bdat_handle_data_value(&variable, &col, ".       ", &ctx) == READSTAT_OK);
    assert(state.calls == 3 && strcmp(state.text, ".") == 0);

    /* Nonzero trimmed input must still convert and notify, even if the
     * converted C string begins with NUL. Suppression uses the input length. */
    before = converter_calls;
    assert(sas7bdat_handle_data_value(&variable, &col, "\0A      ", &ctx) == READSTAT_OK);
    assert(state.calls == 4 && strcmp(state.text, "") == 0);
    assert(converter_calls == before + (converter ? 1 : 0));

    /* Suppression must not hide a destination-size or conversion error. */
    ctx.scratch_buffer_len = 0;
    assert(sas7bdat_handle_data_value(&variable, &col, "        ", &ctx) ==
            READSTAT_ERROR_CONVERT_LONG_STRING);
    assert(state.calls == 4);
    ctx.scratch_buffer_len = 1;
    assert(sas7bdat_handle_data_value(&variable, &col, "A       ", &ctx) ==
            READSTAT_ERROR_CONVERT_LONG_STRING);
    assert(state.calls == 4);
    ctx.scratch_buffer_len = sizeof(scratch);

    /* Even with the opt-in flag, zero-valued numeric cells still notify. */
    col.type = variable.type = READSTAT_TYPE_DOUBLE;
    char zero[8] = {0};
    assert(sas7bdat_handle_data_value(&variable, &col, zero, &ctx) == READSTAT_OK);
    assert(state.calls == 5 && state.type == READSTAT_TYPE_DOUBLE && state.number == 0);
}

/* Compare the SAS-only path against the unchanged generic ReadStat path,
 * using independent converter states and the exact historical C-string prefix.
 * Run blank/nonblank interleavings on both opt-in and row-end paths. */
static void compare_cell(iconv_t reference, iconv_t candidate, const char *src,
        size_t src_len, size_t capacity, int skip_empty, int expected_status) {
    char *old = malloc(capacity ? capacity : 1);
    char *now = malloc(capacity ? capacity : 1);
    assert(old && now);
    memset(old, 'X', capacity ? capacity : 1);
    memset(now, 'X', capacity ? capacity : 1);
    size_t length = SIZE_MAX;
    int expected = readstat_convert(old, capacity, src, src_len, reference);
    if (expected_status >= 0) assert(expected == expected_status);
    int actual = readstat_convert_sas_cell(now, capacity, src, src_len,
            candidate, skip_empty, &length);
    if (actual == READSTAT_CONVERT_SKIPPED_EMPTY) {
        assert(skip_empty && expected == READSTAT_OK && old[0] == '\0');
        assert(length == SIZE_MAX && now[0] == 'X');
        for (size_t i = 0; i < src_len; ++i)
            assert(src[i] == ' ' || src[i] == '\0');
    } else {
        assert(actual == expected);
        if (actual == READSTAT_OK) {
            assert(length == strlen(old));
            assert(memcmp(old, now, length + 1) == 0);
        }
    }
    free(old);
    free(now);
}

static void compare_encoding(const char *encoding, const char *value, size_t width) {
    iconv_t reference = iconv_open("UTF-8", encoding);
    iconv_t candidate = iconv_open("UTF-8", encoding);
    assert(reference != (iconv_t)-1 && candidate != (iconv_t)-1);
    for (int skip = 0; skip <= 1; ++skip) {
        compare_cell(reference, candidate, value, width, 128, skip, READSTAT_OK);
        compare_cell(reference, candidate, " \0 \0", 4, 128, skip, READSTAT_OK);
        compare_cell(reference, candidate, "", 0, 128, skip, READSTAT_OK);
        compare_cell(reference, candidate, value, width, 128, skip, READSTAT_OK);
        compare_cell(reference, candidate, ".", 1, 128, skip, READSTAT_OK);
        compare_cell(reference, candidate, " ", 1, 0, skip, READSTAT_ERROR_CONVERT_LONG_STRING);
    }
    assert(iconv_close(reference) == 0);
    assert(iconv_close(candidate) == 0);
}

static void check_unicode_and_errors(void) {
    /* Chinese, Japanese, Korean, supplementary-plane and combining text. */
    static const char utf8[] = "\xe4\xb8\xad\xe6\x96\x87"
        "\xe6\x97\xa5\xe6\x9c\xac\xed\x95\x9c\xea\xb8\x80"
        "\xf0\x9f\x98\x80" "e\xcc\x81\xc2\xa0";
    compare_encoding("UTF-8", utf8, sizeof(utf8) - 1);
    compare_encoding("GB18030", "\xd6\xd0\xce\xc4", 4);
    compare_encoding("SHIFT-JIS", "\x93\xfa\x96\x7b", 4);
    compare_encoding("CP949", "\xc7\xd1\xb1\xdb", 4);

    iconv_t reference = iconv_open("UTF-8", "UTF-8");
    iconv_t candidate = iconv_open("UTF-8", "UTF-8");
    assert(reference != (iconv_t)-1 && candidate != (iconv_t)-1);
    for (int skip = 0; skip <= 1; ++skip) {
        compare_cell(reference, candidate, "\xff", 1, 128, skip, READSTAT_ERROR_CONVERT_BAD_STRING);
        compare_cell(reference, candidate, "A\xe4\xb8", 3, 128, skip, READSTAT_OK);
        compare_cell(reference, candidate, utf8, sizeof(utf8) - 1, 1, skip, READSTAT_ERROR_CONVERT_LONG_STRING);
        compare_cell(reference, candidate, "\0A ", 3, 128, skip, READSTAT_OK);
        compare_cell(reference, candidate, " ", 1, 1, skip, READSTAT_OK);
    }
    /* Maximum SAS character width, followed by an empty cell. */
    char *wide = malloc(32767);
    assert(wide);
    memset(wide, 'A', 32767);
    compare_cell(reference, candidate, wide, 32767, 4 * 32767 + 1, 1, READSTAT_OK);
    compare_cell((iconv_t)0, (iconv_t)0, wide, 32767, 4 * 32767 + 1, 1, READSTAT_OK);
    memset(wide, ' ', 32767);
    compare_cell(reference, candidate, wide, 32767, 4 * 32767 + 1, 1, READSTAT_OK);
    free(wide);
    assert(iconv_close(reference) == 0);
    assert(iconv_close(candidate) == 0);

    /* A stateful converter must retain its shift state across skipped cells. */
    reference = iconv_open("UTF-8", "ISO-2022-JP");
    candidate = iconv_open("UTF-8", "ISO-2022-JP");
    assert(reference != (iconv_t)-1 && candidate != (iconv_t)-1);
    compare_cell(reference, candidate, "\x1b$B$\"", 5, 128, 1, READSTAT_OK);
    compare_cell(reference, candidate, "   ", 3, 128, 1, READSTAT_OK);
    compare_cell(reference, candidate, "\x24\x24", 2, 128, 1, READSTAT_OK);
    compare_cell(reference, candidate, "", 0, 128, 0, READSTAT_OK);
    compare_cell(reference, candidate, "\x1b(B" "ASCII", 8, 128, 1, READSTAT_OK);
    assert(iconv_close(reference) == 0);
    assert(iconv_close(candidate) == 0);
}

int main(void) {
    iconv_t converter = iconv_open("UTF-8", "ISO-8859-1");
    assert(converter != (iconv_t)-1);

    check_empty(converter);
    check_empty((iconv_t)0);
    check_callbacks(converter);
    check_callbacks((iconv_t)0);
    check_unicode_and_errors();

    check_value(readstat_convert, converter, "J189    ", 8, "J189", 1);
    check_value(readstat_convert, converter, "  code  ", 8, "  code", 1);
    check_value(readstat_convert, converter, "caf\xe9  ", 6, "caf\xc3\xa9", 1);
    check_value(readstat_convert_notrim, converter, "   \0", 4, "   ", 1);
    check_value(readstat_convert_notrim, converter, "A  ", 3, "A  ", 1);
    check_value(readstat_convert, (iconv_t)0, "J189    ", 8, "J189", 0);
    check_value(readstat_convert_notrim, (iconv_t)0, "   ", 3, "   ", 0);

    char out[1];
    unsigned int before = converter_calls;
    assert(readstat_convert(out, sizeof(out), "A", 1, converter) ==
            READSTAT_ERROR_CONVERT_LONG_STRING);
    assert(converter_calls == before + 1);
    assert(readstat_convert(out, sizeof(out), "A", 1, (iconv_t)0) ==
            READSTAT_ERROR_CONVERT_LONG_STRING);
    assert(converter_calls == before + 1);
    assert(iconv_close(converter) == 0);
    puts("ReadStat empty-string converter and callback bypass tests passed");
    return 0;
}
