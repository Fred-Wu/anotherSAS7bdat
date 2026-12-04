#include <Rcpp.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cctype>
#include <cstring>
#include <deque>
#include <exception>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#include "arrow-export.h"
#include "native-buffers.h"

extern "C" {
#include "readstat/readstat.h"
#include "readstat/readstat_io_unistd.h"
}

namespace {

std::string text_or_empty(const char* value) { return value ? value : ""; }
double missing_value(unsigned char code);

enum class DateKind { Numeric, Date, Datetime, Time };

struct Column {
    std::string name, label, format;
    bool string;
    size_t width;
    int source_index;
    DateKind date_kind = DateKind::Numeric;
};

struct Values {
    std::vector<double> numbers;
    // Packed UTF-8 bytes and directly exportable offsets in the common case.
    std::vector<char> text;
    sas_native::TextOffsets offsets;
};

struct CallbackColumn {
    int output = -1;
    bool string = false;
    bool last = false;
};

struct Batch {
    std::vector<Values> columns;
    int rows = 0;
    uint64_t bytes = 0;
    std::vector<uint64_t> row_ends;
    explicit Batch(size_t n) : columns(n) {}

    size_t capacity_bytes() const noexcept {
        size_t bytes = sizeof(Batch);
        sas_native::add_capacity(bytes, columns.capacity(), sizeof(Values));
        sas_native::add_capacity(bytes, row_ends.capacity(), sizeof(uint64_t));
        for (const auto& values : columns) {
            sas_native::add_capacity(bytes, values.numbers.capacity(), sizeof(double));
            sas_native::add_capacity(bytes, values.text.capacity(), sizeof(char));
            values.offsets.account_capacity(bytes);
        }
        return bytes;
    }

    void reset(const std::vector<Column>& schema) {
        rows = 0;
        bytes = 0;
        row_ends.clear();
        for (size_t i = 0; i < schema.size(); ++i) {
            auto& values = columns[i];
            if (schema[i].string) {
                values.text.clear();
                values.offsets.reset();
            } else {
                values.numbers.clear();
            }
        }
    }

    void reserve(const std::vector<Column>& schema, size_t capacity,
                 const std::vector<double>& text_per_row, bool sampled, bool track_bytes) {
        if (track_bytes) row_ends.reserve(capacity);
        for (size_t i = 0; i < schema.size(); ++i) {
            auto& values = columns[i];
            if (schema[i].string) {
                values.offsets.reserve(capacity + 1);
                // The estimate retains its historical logical +1 per cell.
                double width = sampled ? (text_per_row[i] - 1) * 1.25 :
                    std::min<size_t>(schema[i].width, 64);
                values.text.reserve(static_cast<size_t>(std::ceil(capacity * width)));
            } else {
                values.numbers.reserve(capacity);
            }
        }
    }
};

struct Slice {
    const Batch* batch;
    int begin, end;
};

struct Delivery {
    std::vector<Slice> slices;
    int rows = 0;
};

// Store diagnostics by value across callbacks/threads. Rethrowing an
// exception_ptr can lose its std::exception type on mixed C++ runtimes.
struct NativeError {
    bool occurred = false;
    std::string message;

    // Called only from a catch block; even allocation failures must not unwind
    // through a ReadStat C callback or escape the worker's noexcept entry point.
    void capture() noexcept {
        occurred = true;
        try { throw; }
        catch (const std::exception& error) {
            try { message = error.what(); }
            catch (...) {}
        }
        catch (...) {}
    }

    explicit operator bool() const noexcept { return occurred; }

    [[noreturn]] void raise() const {
        throw std::runtime_error(message.empty() ? "Unknown native SAS reader error." : message);
    }
};

// Only the main thread creates/accesses R objects. The worker owns ReadStat,
// its file descriptor, and the in-progress batch. One queued batch plus one
// in-progress batch can run ahead of R. Published batches are immutable.
// Shared ownership delays recycling until every exported Arrow child has
// released its buffers. R materialisation still produces independent values.
class Reader {
public:
    const std::string path, encoding;
    const std::vector<std::string> selected_names;
    const uint64_t byte_target;
    std::vector<Column> columns;
    std::string file_encoding, table_name, file_label, compression;
    int64_t total_rows = 0;
    uint64_t delivered = 0;
    std::atomic<uint64_t> opens{0}, closes{0}, bytes_read{0}, seeks{0}, decoded{0};
    std::atomic<uint64_t> estimation_rows{0};
    std::atomic<double> estimated_row_bytes{0};
    std::atomic<bool> cancelled{false};
    bool closed = false; // Main thread only.

    Reader(std::string p, std::vector<std::string> names, std::string enc, double bytes)
        : path(std::move(p)), encoding(std::move(enc)), selected_names(std::move(names)),
          byte_target(static_cast<uint64_t>(bytes)) {
        file.fd = -1;
        // Read R's NA payload only on the main thread, before starting ReadStat.
        for (int i = 0; i < 256; ++i) missing_values[i] = missing_value(i);
    }

    ~Reader() { close(); }

    void start() { worker = std::thread(&Reader::run, this); }

    void check_interrupt() {
        try { Rcpp::checkUserInterrupt(); }
        catch (...) { close(); throw; }
    }

    void await_schema() {
        std::unique_lock<std::mutex> lock(mutex);
        wait_main(lock, [this] { return schema_ready || done; });
        if (failure) failure.raise();
        if (!schema_ready) throw std::runtime_error("SAS metadata was not available.");
    }

    Delivery next(int n) {
        std::unique_lock<std::mutex> lock(mutex);
        if (closed) throw std::runtime_error("The SAS reader is closed.");
        requested_rows = n;
        requested = true;
        cv.notify_all();
        Delivery result;
        uint64_t bytes = 0;
        size_t index = 0;
        int begin = pending_offset;
        while (result.rows < n && (!byte_target || bytes < byte_target)) {
            if (index == pending.size()) {
                wait_main(lock, [this] { return ready || done; });
                if (!ready) {
                    // Completed batches remain readable before a later error.
                    if (failure && result.rows == 0) failure.raise();
                    break;
                }
                pending.push_back(std::move(ready));
                cv.notify_all();
            }
            const Batch& batch = *pending[index];
            int end = begin + std::min(batch.rows - begin, n - result.rows);
            // Split or combine prefetched batches when n changes. The byte
            // target still ends at the first complete row that reaches it.
            if (byte_target) {
                uint64_t base = begin == 0 ? 0 : batch.row_ends[begin - 1];
                auto stop = std::lower_bound(batch.row_ends.begin() + begin,
                    batch.row_ends.begin() + end, base + byte_target - bytes);
                if (stop != batch.row_ends.begin() + end)
                    end = static_cast<int>(stop - batch.row_ends.begin()) + 1;
                bytes += batch.row_ends[end - 1] - base;
            }
            result.slices.push_back({&batch, begin, end});
            result.rows += end - begin;
            ++index;
            begin = 0;
        }
        return result;
    }

    // Only a complete single pending batch can be borrowed. No vector is
    // moved or mutated, so failed export preparation leaves delivery intact.
    std::shared_ptr<const Batch> share_complete(const Delivery& delivery) {
        std::lock_guard<std::mutex> lock(mutex);
        if (closed || cancelled.load() || delivery.rows <= 0 ||
            delivery.slices.size() != 1 || pending.empty() || pending_offset != 0)
            return {};
        const auto& slice = delivery.slices.front();
        if (slice.batch != pending.front().get() || slice.begin != 0 ||
            slice.end != slice.batch->rows || delivery.rows != slice.batch->rows)
            return {};
        return pending.front();
    }

    sas_native::BatchPool<Batch>::Snapshot pool_snapshot() const {
        return pool->snapshot();
    }

    void consume(int rows) {
        std::lock_guard<std::mutex> lock(mutex);
        delivered += rows;
        while (rows > 0) {
            int count = std::min(rows, pending.front()->rows - pending_offset);
            pending_offset += count;
            rows -= count;
            if (pending_offset == pending.front()->rows) {
                pending.pop_front();
                pending_offset = 0;
            }
        }
        cv.notify_all();
    }

    void close() noexcept {
        {
            std::lock_guard<std::mutex> lock(mutex);
            cancelled.store(true);
        }
        cv.notify_all();
        if (worker.joinable()) worker.join();
        pool->close();
        ready.reset();
        pending.clear();
        current.reset();
        closed = true;
    }

    std::string status() {
        std::lock_guard<std::mutex> lock(mutex);
        if (closed) return "closed";
        if (failure) return "error";
        return done && !ready && pending.empty() ? "eof" : "open";
    }

private:
    std::thread worker;
    std::mutex mutex;
    std::condition_variable cv;
    bool schema_ready = false, requested = false, done = false;
    int requested_rows = 0;
    int expected_columns = 0;
    std::vector<Column> source_columns;
    std::vector<CallbackColumn> callback_columns;
    std::shared_ptr<sas_native::BatchPool<Batch>> pool =
        std::make_shared<sas_native::BatchPool<Batch>>();
    std::shared_ptr<Batch> current, ready;
    // Main-thread-owned batches awaiting successful conversion, including a
    // partially delivered head. Their total size is bounded by the requested
    // chunk plus a batch when different n values require slicing or combining.
    std::deque<std::shared_ptr<Batch>> pending;
    int pending_offset = 0;
    int batch_rows = 0;
    uint64_t fixed_row_bytes = 0; // Cell estimates excluding variable-length text.
    static constexpr int sample_limit = 256;
    int sample_rows = 0, batch_sample_rows = 0;
    std::vector<uint64_t> sample_text_bytes;
    std::vector<double> text_per_row;
    double missing_values[256];
    NativeError failure, worker_error;
    std::string detail;
    unistd_io_ctx_t file;

    template<class Predicate>
    void wait_main(std::unique_lock<std::mutex>& lock, Predicate predicate) {
        while (!predicate()) {
            cv.wait_for(lock, std::chrono::milliseconds(50));
            lock.unlock();
            check_interrupt();
            lock.lock();
        }
    }

    // Never unwind a C++ exception through ReadStat's C callbacks.
    template<class Fn>
    int guard(Fn fn) noexcept {
        if (cancelled.load()) return READSTAT_HANDLER_ABORT;
        try { return fn(); }
        catch (...) {
            worker_error.capture();
            return READSTAT_HANDLER_ABORT;
        }
    }

    bool await_request(std::unique_lock<std::mutex>& lock) {
        cv.wait(lock, [this] { return requested || cancelled.load(); });
        return !cancelled.load();
    }

    void refresh_estimate() {
        double bytes = static_cast<double>(fixed_row_bytes);
        for (size_t i = 0; i < columns.size(); ++i)
            if (columns[i].string) bytes += text_per_row[i] - 1;
        estimated_row_bytes.store(bytes);
        estimation_rows.store(sample_rows);
    }

    void sample_current(int rows) {
        int added = rows - batch_sample_rows;
        if (!added) return;
        for (size_t i = 0; i < columns.size(); ++i) {
            if (columns[i].string) {
                const auto& offsets = current->columns[i].offsets;
                // Include the logical per-cell terminator in the estimate
                // even though it is no longer physically stored.
                sample_text_bytes[i] += offsets[rows] - offsets[batch_sample_rows] +
                    static_cast<uint64_t>(added);
                text_per_row[i] = static_cast<double>(sample_text_bytes[i]) / (sample_rows + added);
            }
        }
        sample_rows += added;
        batch_sample_rows = rows;
        refresh_estimate();
    }

    void finish_batch() {
        if (sample_rows < sample_limit) {
            sample_current(std::min(current->rows, batch_sample_rows + sample_limit - sample_rows));
        } else {
            // Update once per batch, using arena lengths already collected.
            // Blend the latest batch with the previous estimate to reduce churn.
            for (size_t i = 0; i < columns.size(); ++i)
                if (columns[i].string)
                    text_per_row[i] = (text_per_row[i] +
                        (static_cast<double>(current->columns[i].text.size()) +
                         current->rows) / current->rows) / 2;
            refresh_estimate();
        }
    }

    void reserve_current() {
        uint64_t remaining = static_cast<uint64_t>(total_rows) - decoded.load() + current->rows;
        size_t capacity = static_cast<size_t>(std::min<uint64_t>(remaining, batch_rows));
        bool sampled = sample_rows == sample_limit;
        if (!sampled) capacity = std::min<size_t>(capacity, sample_limit - sample_rows);
        if (byte_target) {
            double row_bytes = sampled ? estimated_row_bytes.load() :
                fixed_row_bytes + sizeof(uint64_t); // Include the row-end index when reserving.
            double fit = std::ceil(byte_target / std::max(1.0, row_bytes) * (sampled ? 1.25 : 1));
            capacity = static_cast<size_t>(std::min<double>(capacity, fit));
        }
        current->reserve(columns, capacity, text_per_row, sampled, byte_target != 0);
    }

    void prepare_batch(std::unique_lock<std::mutex>& lock) {
        batch_rows = requested_rows;
        lock.unlock();
        // The pool has its own mutex. Never acquire the Reader mutex while
        // holding the pool mutex (Arrow release may run on any thread).
        current = pool->acquire(columns.size());
        current->reset(columns);
        batch_sample_rows = 0;
        reserve_current();
    }

    int finish_schema() {
        callback_columns.resize(source_columns.size());
        if (selected_names.empty()) {
            columns = source_columns;
        } else {
            for (const auto& name : selected_names) {
                bool found = false;
                for (const auto& column : source_columns) {
                    if (column.name == name) {
                        columns.push_back(column);
                        found = true;
                        break;
                    }
                }
                if (!found) throw std::runtime_error("Unknown SAS column: " + name);
            }
        }
        int last_selected = -1;
        for (size_t i = 0; i < columns.size(); ++i) {
            callback_columns[columns[i].source_index] = {
                static_cast<int>(i), columns[i].string, false};
            last_selected = std::max(last_selected, columns[i].source_index);
            // Preserve the decoded-size estimate used by explicit byte limits.
            fixed_row_bytes += columns[i].string ? sizeof(std::string) + 1 + 72 :
                sizeof(double) + sizeof(unsigned char);
        }
        if (last_selected >= 0) callback_columns[last_selected].last = true;
        sample_text_bytes.assign(columns.size(), 0);
        text_per_row.assign(columns.size(), 1); // Logical estimate includes +1 per cell.
        std::unique_lock<std::mutex> lock(mutex);
        schema_ready = true;
        cv.notify_all();
        if (!await_request(lock)) return READSTAT_HANDLER_ABORT;
        prepare_batch(lock);
        return READSTAT_HANDLER_OK;
    }

    int publish_and_wait() {
        finish_batch();
        std::unique_lock<std::mutex> lock(mutex);
        cv.wait(lock, [this] { return !ready || cancelled.load(); });
        if (cancelled.load()) return READSTAT_HANDLER_ABORT;
        ready = std::move(current);
        cv.notify_all();
        prepare_batch(lock);
        return READSTAT_HANDLER_OK;
    }

    static int metadata_cb(readstat_metadata_t* metadata, void* context) {
        auto* self = static_cast<Reader*>(context);
        return self->guard([&] {
            self->total_rows = metadata->row_count;
            self->expected_columns = static_cast<int>(metadata->var_count);
            self->file_encoding = metadata->file_encoding ? metadata->file_encoding : "";
            self->table_name = metadata->table_name ? metadata->table_name : "";
            self->file_label = metadata->file_label ? metadata->file_label : "";
            self->compression = metadata->compression == READSTAT_COMPRESS_BINARY ? "RDC" :
                metadata->compression == READSTAT_COMPRESS_ROWS ? "RLE" : "none";
            if (self->expected_columns == 0) {
                if (self->total_rows != 0)
                    throw std::runtime_error("SAS files with rows but no columns are unsupported.");
                return self->finish_schema();
            }
            return static_cast<int>(READSTAT_HANDLER_OK);
        });
    }

    static int variable_cb(int index, readstat_variable_t* variable, const char*, void* context) {
        auto* self = static_cast<Reader*>(context);
        return self->guard([&] {
            Column col{text_or_empty(readstat_variable_get_name(variable)),
                text_or_empty(readstat_variable_get_label(variable)),
                text_or_empty(readstat_variable_get_format(variable)),
                readstat_variable_get_type_class(variable) == READSTAT_TYPE_CLASS_STRING,
                readstat_variable_get_storage_width(variable), index};
            bool keep = self->selected_names.empty();
            for (const auto& name : self->selected_names) if (name == col.name) keep = true;
            self->source_columns.push_back(std::move(col));
            if (index + 1 == self->expected_columns) {
                int result = self->finish_schema();
                if (result != READSTAT_HANDLER_OK) return result;
            }
            return static_cast<int>(keep ? READSTAT_HANDLER_OK : READSTAT_HANDLER_SKIP_VARIABLE);
        });
    }

    static int value_cb(int, readstat_variable_t* variable, readstat_value_t value, void* context) {
        auto* self = static_cast<Reader*>(context);
        return self->guard([&] {
            const auto& column = self->callback_columns.at(readstat_variable_get_index(variable));
            if (column.output < 0) return static_cast<int>(READSTAT_HANDLER_OK);
            Values& values = self->current->columns[column.output];
            if (column.string) {
                const char* text = readstat_string_value(value);
                if (!text) text = "";
                size_t length = std::strlen(text);
                if (length) values.text.insert(values.text.end(), text, text + length);
                values.offsets.push_back(values.text.size());
                if (self->byte_target) self->current->bytes += length;
            } else {
                double number;
                if (readstat_value_is_tagged_missing(value))
                    number = self->missing_values[static_cast<unsigned char>(readstat_value_tag(value))];
                else if (readstat_value_is_system_missing(value)) number = self->missing_values[1];
                else number = readstat_double_value(value);
                values.numbers.push_back(number);
            }
            if (column.last) {
                ++self->current->rows;
                if (self->byte_target) {
                    self->current->bytes += self->fixed_row_bytes;
                    self->current->row_ends.push_back(self->current->bytes);
                }
                ++self->decoded;
                if (self->sample_rows < sample_limit && self->current->rows - self->batch_sample_rows ==
                        sample_limit - self->sample_rows) {
                    self->sample_current(self->current->rows);
                    self->reserve_current();
                }
                if (self->current->rows >= self->batch_rows ||
                        (self->byte_target && self->current->bytes >= self->byte_target))
                    return self->publish_and_wait();
            }
            return static_cast<int>(READSTAT_HANDLER_OK);
        });
    }

    static void error_cb(const char* message, void* context) noexcept {
        auto* self = static_cast<Reader*>(context);
        try { self->detail = message ? message : ""; }
        catch (...) { self->worker_error.capture(); }
    }

    static int open_cb(const char* path, void* context) {
        auto* self = static_cast<Reader*>(context);
        if (self->cancelled.load()) return -1;
        int result = unistd_open_handler(path, &self->file);
        if (result != -1) ++self->opens;
        return result;
    }

    static int close_cb(void* context) {
        auto* self = static_cast<Reader*>(context);
        if (self->file.fd == -1) return 0;
        int result = unistd_close_handler(&self->file);
        self->file.fd = -1;
        ++self->closes;
        return result;
    }

    static readstat_off_t seek_cb(readstat_off_t offset, readstat_io_flags_t whence, void* context) {
        auto* self = static_cast<Reader*>(context);
        if (self->cancelled.load()) return -1;
        ++self->seeks;
        return unistd_seek_handler(offset, whence, &self->file);
    }

    static ssize_t read_cb(void* buffer, size_t length, void* context) {
        auto* self = static_cast<Reader*>(context);
        // ReadStat compares read counts with unsigned page lengths in places.
        // Report cancellation/I/O failure as a short read, never a negative
        // count that could become a huge unsigned value in that comparison.
        if (self->cancelled.load()) return 0;
        ssize_t count = unistd_read_handler(buffer, length, &self->file);
        if (count > 0) self->bytes_read.fetch_add(static_cast<uint64_t>(count));
        return count < 0 ? 0 : count;
    }

    static readstat_error_t update_cb(long, readstat_progress_handler, void*, void* context) {
        return static_cast<Reader*>(context)->cancelled.load() ? READSTAT_ERROR_USER_ABORT : READSTAT_OK;
    }

    void run() noexcept {
        NativeError error;
        try {
            std::unique_ptr<readstat_parser_t, decltype(&readstat_parser_free)>
                parser(readstat_parser_init(), readstat_parser_free);
            if (!parser) throw std::bad_alloc();
            readstat_set_io_ctx(parser.get(), this);
            readstat_set_open_handler(parser.get(), open_cb);
            readstat_set_close_handler(parser.get(), close_cb);
            readstat_set_seek_handler(parser.get(), seek_cb);
            readstat_set_read_handler(parser.get(), read_cb);
            readstat_set_update_handler(parser.get(), update_cb);
            readstat_set_metadata_handler(parser.get(), metadata_cb);
            readstat_set_variable_handler(parser.get(), variable_cb);
            readstat_set_value_handler(parser.get(), value_cb);
            readstat_set_error_handler(parser.get(), error_cb);
            if (!encoding.empty()) readstat_set_file_character_encoding(parser.get(), encoding.c_str());
            readstat_error_t result = readstat_parse_sas7bdat(parser.get(), path.c_str(), this);
            if (worker_error) worker_error.raise();
            if (result != READSTAT_OK && !cancelled.load()) {
                std::string message = readstat_error_message(result);
                if (!detail.empty()) message += ": " + detail;
                throw std::runtime_error(message);
            }
            if (!cancelled.load() && current && current->rows > 0) finish_batch();
        } catch (...) { error.capture(); }
        close_cb(this); // Also covers unexpected native exceptions.
        std::unique_lock<std::mutex> lock(mutex);
        // A failing parse never publishes a potentially incomplete current batch.
        if (!error && !cancelled.load() && current && current->rows > 0) {
            cv.wait(lock, [this] { return !ready || cancelled.load(); });
            if (!cancelled.load()) ready = std::move(current);
        }
        current.reset();
        failure = std::move(error);
        done = true;
        cv.notify_all();
    }
};

Reader& get_reader(SEXP ptr) {
    if (TYPEOF(ptr) != EXTPTRSXP || R_ExternalPtrTag(ptr) != Rf_install("anotherSAS7bdat_reader"))
        Rcpp::stop("Invalid SAS reader pointer.");
    auto* reader = static_cast<Reader*>(R_ExternalPtrAddr(ptr));
    if (!reader) Rcpp::stop("The SAS reader pointer is no longer valid (readers cannot be serialized).");
    return *reader;
}

double missing_value(unsigned char code) {
    double value = NA_REAL;
    if (code > 1) {
        // Haven-compatible tag: low byte of the upper 32-bit NA payload.
        uint64_t bits;
        std::memcpy(&bits, &value, sizeof(bits));
        bits |= static_cast<uint64_t>(std::tolower(code)) << 32;
        std::memcpy(&value, &bits, sizeof(value));
    }
    return value;
}

Rcpp::String utf8(const std::string& x) { return Rcpp::String(x.c_str(), CE_UTF8); }

std::string arrow_format(const Column& col, bool dates) {
    if (col.string) return "u";
    if (dates && col.date_kind == DateKind::Date) return "tdD";
    if (dates && col.date_kind == DateKind::Datetime) return "tsu:UTC";
    // Keep SAS times as double seconds: SAS allows negative times, values
    // beyond 24 hours and fractions that a Parquet time-of-day cannot retain.
    return "g";
}

sas_arrow::Owner<ArrowSchema> arrow_schema(Reader& reader, bool dates,
                                          const std::vector<std::string>& tags) {
    if (tags.size() != reader.columns.size()) Rcpp::stop("Invalid SAS tag-column mapping.");
    auto root = sas_arrow::schema("+s", "");
    root->flags = 0;
    sas_arrow::metadata(*root, {{"sas.table_name", reader.table_name},
        {"sas.label", reader.file_label}, {"sas.encoding", reader.file_encoding}});
    auto& storage = *static_cast<sas_arrow::SchemaStorage*>(root->private_data);
    storage.children.reserve(reader.columns.size() * 2);
    for (size_t i = 0; i < reader.columns.size(); ++i) {
        const auto& col = reader.columns[i];
        auto child = sas_arrow::schema(arrow_format(col, dates), col.name);
        std::string kind = "numeric";
        if (col.string) kind = "character";
        else if (col.date_kind == DateKind::Date) kind = "date";
        else if (col.date_kind == DateKind::Datetime) kind = "datetime";
        else if (col.date_kind == DateKind::Time) kind = "time";
        sas_arrow::metadata(*child, {{"sas.label", col.label}, {"sas.format", col.format},
            {"sas.type", kind}, {"sas.missing_tags", tags[i]},
            {"sas.units", !dates || kind == "numeric" || col.string ? "original" :
                kind == "time" ? "seconds" : kind == "date" ? "days since 1970-01-01" :
                "microseconds since 1970-01-01 UTC"}});
        storage.children.push_back(child.release());
    }
    for (size_t i = 0; i < tags.size(); ++i) {
        if (tags[i].empty()) continue;
        auto child = sas_arrow::schema("u", tags[i]);
        sas_arrow::metadata(*child, {{"sas.missing_for", reader.columns[i].name}});
        storage.children.push_back(child.release());
    }
    sas_arrow::finish(*root);
    return root;
}

struct ExportStats {
    double numeric_bytes = 0, text_bytes = 0, offset_bytes = 0, shared_columns = 0;
};

sas_arrow::Owner<ArrowArray> arrow_column(Reader& reader, const Delivery& delivery,
                                         size_t index, bool dates, bool tags,
                                         const std::shared_ptr<const Batch>& owner,
                                         ExportStats& stats) {
    auto result = sas_arrow::array(delivery.rows);
    auto& storage = *static_cast<sas_arrow::ArrayStorage*>(result->private_data);
    const auto& col = reader.columns[index];
    const auto format = tags ? "u" : arrow_format(col, dates);

    if (col.string && !tags) {
        if (owner) {
            const auto& values = owner->columns[index];
            if (values.offsets.size() != static_cast<size_t>(delivery.rows) + 1 ||
                values.offsets[0] != 0 ||
                values.offsets[delivery.rows] != values.text.size())
                throw std::logic_error("Invalid native character offsets.");
            if (!values.offsets.wide()) {
                // Each exported child carries its own lifetime reference.
                // Arrow may move or retain a child independently of the root.
                storage.native_owner = owner;
                storage.buffers = {nullptr, values.offsets.narrow_data(),
                    values.text.empty() ? "" : values.text.data()};
                sas_arrow::finish(*result);
                stats.text_bytes += static_cast<double>(values.text.size());
                stats.offset_bytes += static_cast<double>(values.offsets.size()) * sizeof(int32_t);
                ++stats.shared_columns;
                return result;
            }
        }

        // Partial or combined deliveries use a copying fallback. Native wide
        // offsets may exceed int32 even when the requested slice fits.
        size_t bytes = 0;
        for (const auto& slice : delivery.slices) {
            const auto& values = slice.batch->columns[index];
            const size_t length = values.offsets[slice.end] - values.offsets[slice.begin];
            if (length > static_cast<size_t>(INT32_MAX) - bytes)
                Rcpp::stop("A Parquet text batch exceeds 2 GiB; reduce chunk_rows.");
            bytes += length;
        }
        storage.offsets.reserve(static_cast<size_t>(delivery.rows) + 1);
        storage.offsets.push_back(0);
        storage.text.reserve(bytes);
        int dest = 0;
        for (const auto& slice : delivery.slices) {
            reader.check_interrupt();
            const auto& values = slice.batch->columns[index];
            const size_t begin = values.offsets[slice.begin];
            const size_t end = values.offsets[slice.end];
            const size_t base = storage.text.size();
            if (end != begin)
                storage.text.insert(storage.text.end(), values.text.data() + begin,
                                    values.text.data() + end);
            for (int j = slice.begin; j < slice.end; ++j, ++dest) {
                if (dest % 16384 == 0) reader.check_interrupt();
                storage.offsets.push_back(static_cast<int32_t>(
                    base + (values.offsets[j + 1] - begin)));
            }
        }
        storage.buffers = {nullptr, storage.offsets.data(),
            storage.text.empty() ? "" : storage.text.data()};
        sas_arrow::finish(*result);
        return result;
    }

    const bool borrow = owner && !tags && format == "g";
    if (borrow && owner->columns[index].numbers.size() != static_cast<size_t>(delivery.rows))
        throw std::logic_error("Invalid native numeric column length.");
    if (tags) {
        storage.offsets.reserve(static_cast<size_t>(delivery.rows) + 1);
        storage.offsets.push_back(0);
        storage.text.reserve(delivery.rows);
    } else if (format == "tdD") storage.days.resize(delivery.rows);
    else if (format == "tsu:UTC") storage.instants.resize(delivery.rows);
    else if (!borrow) storage.numbers.resize(delivery.rows);
    sas_arrow::validity(storage, delivery.rows);

    int dest = 0;
    for (const auto& slice : delivery.slices) {
        const auto& values = slice.batch->columns[index];
        for (int j = slice.begin; j < slice.end; ++j, ++dest) {
            if (dest % 16384 == 0) reader.check_interrupt();
            if (tags) {
                uint64_t bits;
                const double value = values.numbers[j];
                std::memcpy(&bits, &value, sizeof(bits));
                unsigned char tag = static_cast<unsigned char>(bits >> 32);
                if (std::isnan(value) && (tag == '_' || (tag >= 'a' && tag <= 'z'))) {
                    storage.text.push_back(static_cast<char>(tag));
                    sas_arrow::valid(storage, dest);
                } else ++result->null_count;
                storage.offsets.push_back(static_cast<int32_t>(storage.text.size()));
            } else {
                const double value = values.numbers[j];
                if (std::isnan(value)) { ++result->null_count; continue; }
                sas_arrow::valid(storage, dest);
                if (format == "tdD") {
                    const double day = value - 3653.0;
                    if (!std::isfinite(day) || day != std::floor(day) ||
                        day < INT32_MIN || day > INT32_MAX)
                        Rcpp::stop("Column '%s' contains a date that cannot be stored losslessly; use dates = FALSE.", col.name);
                    storage.days[dest] = static_cast<int32_t>(day);
                } else if (format == "tsu:UTC") {
                    const long double instant = std::round((static_cast<long double>(value) -
                        3653.0L * 86400.0L) * 1000000.0L);
                    if (!std::isfinite(instant) || instant < static_cast<long double>(INT64_MIN) ||
                        instant >= -static_cast<long double>(INT64_MIN))
                        Rcpp::stop("Column '%s' contains an out-of-range timestamp; use dates = FALSE.", col.name);
                    storage.instants[dest] = static_cast<int64_t>(instant);
                } else if (!borrow) storage.numbers[dest] = value;
            }
        }
    }
    const void* validity = result->null_count ? storage.validity.data() : nullptr;
    if (tags) storage.buffers = {validity, storage.offsets.data(),
        storage.text.empty() ? "" : storage.text.data()};
    else if (format == "tdD") storage.buffers = {validity, storage.days.data()};
    else if (format == "tsu:UTC") storage.buffers = {validity, storage.instants.data()};
    else if (borrow) {
        storage.native_owner = owner;
        storage.buffers = {validity, owner->columns[index].numbers.data()};
        stats.numeric_bytes += static_cast<double>(delivery.rows) * sizeof(double);
        ++stats.shared_columns;
    } else storage.buffers = {validity, storage.numbers.data()};
    sas_arrow::finish(*result);
    return result;
}

} // namespace

// [[Rcpp::export]]
SEXP native_open(std::string path, std::vector<std::string> columns, std::string encoding,
                 double bytes, Rcpp::Function date_kind) {
    std::unique_ptr<Reader> reader(new Reader(std::move(path), std::move(columns), std::move(encoding), bytes));
    reader->start();
    reader->await_schema();
    // The worker is waiting for its first request. Classify once on R's main
    // thread, using the same format rules as the public R interface.
    for (auto& col : reader->columns) {
        if (col.string || col.format.empty()) continue;
        std::string kind = Rcpp::as<std::string>(date_kind(col.format));
        if (kind == "date") col.date_kind = DateKind::Date;
        else if (kind == "datetime") col.date_kind = DateKind::Datetime;
        else if (kind == "time") col.date_kind = DateKind::Time;
    }
    Rcpp::XPtr<Reader> ptr(reader.get(), true, Rf_install("anotherSAS7bdat_reader"));
    reader.release();
    return ptr;
}

// [[Rcpp::export]]
SEXP native_next(SEXP ptr, int n, bool dates) {
    if (n < 1) Rcpp::stop("Chunk row limit must be positive.");
    Reader& reader = get_reader(ptr);
    Delivery delivery = reader.next(n);
    if (delivery.rows == 0) return R_NilValue;
    Rcpp::List result(reader.columns.size());
    Rcpp::CharacterVector names(reader.columns.size());
    for (size_t i = 0; i < reader.columns.size(); ++i) {
        reader.check_interrupt();
        const Column& col = reader.columns[i];
        const DateKind kind = dates ? col.date_kind : DateKind::Numeric;
        names[i] = utf8(col.name);
        Rcpp::RObject output;
        if (col.string) {
            Rcpp::CharacterVector x(Rcpp::no_init(delivery.rows));
            int dest = 0;
            for (const auto& slice : delivery.slices) {
                const Values& values = slice.batch->columns[i];
                for (int j = slice.begin; j < slice.end; ++j, ++dest) {
                    if (dest % 16384 == 0) reader.check_interrupt();
                    size_t begin = values.offsets[j];
                    size_t length = values.offsets[j + 1] - begin;
                    if (length > INT_MAX) Rcpp::stop("SAS string exceeds R's string length limit.");
                    const char* cell = length ? values.text.data() + begin : "";
                    SET_STRING_ELT(x, dest, Rf_mkCharLenCE(cell,
                        static_cast<int>(length), CE_UTF8));
                }
            }
            output = x;
        } else {
            Rcpp::NumericVector x(Rcpp::no_init(delivery.rows));
            const bool adjust = kind == DateKind::Date || kind == DateKind::Datetime;
            const double epoch_offset = kind == DateKind::Date ? 3653.0 : 3653.0 * 86400.0;
            int dest = 0;
            for (const auto& slice : delivery.slices) {
                const auto& numbers = slice.batch->columns[i].numbers;
                for (int j = slice.begin; j < slice.end;) {
                    reader.check_interrupt();
                    int count = std::min(16384, slice.end - j);
                    std::memcpy(REAL(x) + dest, numbers.data() + j, count * sizeof(double));
                    if (adjust) {
                        for (int k = 0; k < count; ++k) {
                            // Classify IEEE-754 NaNs using integer bits. A
                            // floating-point conditional can be optimized into
                            // arithmetic that quiets signalling NAs on macOS.
                            uint64_t bits;
                            std::memcpy(&bits, numbers.data() + j + k, sizeof(bits));
                            if ((bits & 0x7fffffffffffffffULL) <= 0x7ff0000000000000ULL)
                                REAL(x)[dest + k] = numbers[j + k] - epoch_offset;
                        }
                    }
                    dest += count;
                    j += count;
                }
            }
            output = x;
        }
        if (kind == DateKind::Time) {
            output.attr("units") = "secs";
            output.attr("class") = Rcpp::CharacterVector::create("hms", "difftime");
            if (!col.format.empty()) output.attr("format.sas") = utf8(col.format);
            if (!col.label.empty()) output.attr("label") = utf8(col.label);
        } else {
            if (!col.label.empty()) output.attr("label") = utf8(col.label);
            if (!col.format.empty()) output.attr("format.sas") = utf8(col.format);
            if (kind == DateKind::Date) output.attr("class") = "Date";
            else if (kind == DateKind::Datetime) {
                output.attr("class") = Rcpp::CharacterVector::create("POSIXct", "POSIXt");
                output.attr("tzone") = "UTC";
            }
        }
        result[i] = output;
    }
    result.attr("names") = names;
    result.attr("class") = "data.frame";
    result.attr("row.names") = Rcpp::IntegerVector::create(NA_INTEGER, -delivery.rows);
    if (!reader.file_label.empty()) result.attr("label") = utf8(reader.file_label);
    reader.consume(delivery.rows);
    return result;
}

// [[Rcpp::export]]
SEXP native_arrow_schema(SEXP ptr, bool dates, std::vector<std::string> tags) {
    return sas_arrow::export_schema(arrow_schema(get_reader(ptr), dates, tags));
}

// [[Rcpp::export]]
SEXP native_arrow_next(SEXP ptr, int n, bool dates, std::vector<std::string> tags,
                       bool copy_only = false) {
    if (n < 1) Rcpp::stop("Chunk row limit must be positive.");
    Reader& reader = get_reader(ptr);
    // Prepare and protect empty R handles before acquiring a delivery or
    // allocating native owners. Attaching the finished export is non-allocating.
    Rcpp::Shield<SEXP> result(sas_arrow::prepare_export());
    SEXP array_ptr = VECTOR_ELT(result, 0);
    SEXP schema_ptr = VECTOR_ELT(result, 1);
    double* diagnostics = REAL(VECTOR_ELT(result, 2));

    auto schema = arrow_schema(reader, dates, tags);
    const Delivery delivery = reader.next(n);
    if (delivery.rows == 0) return R_NilValue;
    const auto owner = copy_only ? std::shared_ptr<const Batch>{} :
        reader.share_complete(delivery);
    auto root = sas_arrow::array(delivery.rows);
    auto& storage = *static_cast<sas_arrow::ArrayStorage*>(root->private_data);
    storage.buffers = {nullptr};
    storage.children.reserve(reader.columns.size() * 2);
    ExportStats stats;
    for (size_t i = 0; i < reader.columns.size(); ++i) {
        auto child = arrow_column(reader, delivery, i, dates, false, owner, stats);
        storage.children.push_back(child.release());
    }
    // Tags and converted temporal values always use their own output buffers.
    // The immutable source is still available for tagged-missing extraction.
    for (size_t i = 0; i < tags.size(); ++i) {
        if (tags[i].empty()) continue;
        auto child = arrow_column(reader, delivery, i, false, true, owner, stats);
        storage.children.push_back(child.release());
    }
    sas_arrow::finish(*root);
    reader.check_interrupt();
    const auto pool = reader.pool_snapshot();
    diagnostics[0] = stats.numeric_bytes;
    diagnostics[1] = stats.text_bytes;
    diagnostics[2] = stats.offset_bytes;
    diagnostics[3] = stats.shared_columns;
    diagnostics[4] = static_cast<double>(pool.allocated);
    diagnostics[5] = static_cast<double>(pool.reused);
    diagnostics[6] = static_cast<double>(pool.returned);
    diagnostics[7] = static_cast<double>(pool.dropped);
    diagnostics[8] = static_cast<double>(pool.cached);
    diagnostics[9] = static_cast<double>(pool.bytes);

    reader.consume(delivery.rows);
    R_SetExternalPtrAddr(array_ptr, root.release());
    R_SetExternalPtrAddr(schema_ptr, schema.release());
    return result;
}

// [[Rcpp::export]]
void native_close(SEXP ptr) { get_reader(ptr).close(); }

// [[Rcpp::export]]
Rcpp::List native_info(SEXP ptr) {
    Reader& reader = get_reader(ptr);
    Rcpp::CharacterVector names(reader.columns.size()), types(reader.columns.size()),
        formats(reader.columns.size()), labels(reader.columns.size());
    Rcpp::NumericVector widths(reader.columns.size());
    for (size_t i = 0; i < reader.columns.size(); ++i) {
        const auto& col = reader.columns[i];
        names[i] = utf8(col.name);
        types[i] = col.string ? "character" : "double";
        formats[i] = utf8(col.format);
        labels[i] = utf8(col.label);
        widths[i] = static_cast<double>(col.width);
    }
    return Rcpp::List::create(
        Rcpp::Named("path") = utf8(reader.path), Rcpp::Named("status") = reader.status(),
        Rcpp::Named("rows_total") = static_cast<double>(reader.total_rows),
        Rcpp::Named("rows_delivered") = static_cast<double>(reader.delivered),
        Rcpp::Named("rows_decoded") = static_cast<double>(reader.decoded.load()),
        Rcpp::Named("estimation_rows") = static_cast<double>(reader.estimation_rows.load()),
        Rcpp::Named("estimated_row_bytes") = reader.estimated_row_bytes.load(),
        Rcpp::Named("compression") = reader.compression,
        Rcpp::Named("encoding") = utf8(reader.file_encoding),
        Rcpp::Named("table_name") = utf8(reader.table_name), Rcpp::Named("label") = utf8(reader.file_label),
        Rcpp::Named("columns") = Rcpp::DataFrame::create(Rcpp::Named("name") = names,
            Rcpp::Named("type") = types, Rcpp::Named("width") = widths,
            Rcpp::Named("format") = formats, Rcpp::Named("label") = labels),
        Rcpp::Named("file_opens") = static_cast<double>(reader.opens.load()),
        Rcpp::Named("file_closes") = static_cast<double>(reader.closes.load()),
        Rcpp::Named("bytes_read") = static_cast<double>(reader.bytes_read.load()),
        Rcpp::Named("seeks") = static_cast<double>(reader.seeks.load()));
}
