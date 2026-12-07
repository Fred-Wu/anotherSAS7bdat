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
    assert(converter_calls == before);

    check_value(readstat_convert, converter, "", 0, "", 0);
    check_value(readstat_convert, converter, "        ", 8, "", 0);
    check_value(readstat_convert, converter, "\0\0", 2, "", 0);
    check_value(readstat_convert, converter, " \0 \0", 4, "", 0);
    check_value(readstat_convert_notrim, converter, "", 0, "", 0);
    check_value(readstat_convert_notrim, converter, "\0\0", 2, "", 0);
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

int main(void) {
    iconv_t converter = iconv_open("UTF-8", "ISO-8859-1");
    assert(converter != (iconv_t)-1);

    check_empty(converter);
    check_empty((iconv_t)0);
    check_callbacks(converter);
    check_callbacks((iconv_t)0);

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
