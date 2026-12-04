#ifndef ANOTHERSAS7BDAT_NATIVE_BUFFERS_H
#define ANOTHERSAS7BDAT_NATIVE_BUFFERS_H

#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <mutex>
#include <vector>

namespace sas_native {

// Account for retained capacity, saturating instead of overflowing size_t.
inline void add_capacity(size_t& bytes, size_t count, size_t width) noexcept {
    const size_t limit = std::numeric_limits<size_t>::max();
    if (count > (limit - bytes) / width) bytes = limit;
    else bytes += count * width;
}

// Ordinary Arrow UTF-8 offsets are int32. Promote only when a native batch
// exceeds that range, so SAS-to-R is not subject to a per-column 2 GiB limit.
class TextOffsets {
    std::vector<int32_t> narrow_;
    std::vector<size_t> wide_;
public:
    bool wide() const noexcept { return !wide_.empty(); }
    size_t size() const noexcept { return wide() ? wide_.size() : narrow_.size(); }
    size_t operator[](size_t i) const noexcept {
        return wide() ? wide_[i] : static_cast<size_t>(narrow_[i]);
    }
    const int32_t* narrow_data() const noexcept { return narrow_.data(); }
    void reset() {
        wide_.clear();
        narrow_.clear();
        narrow_.push_back(0);
    }
    void reserve(size_t n) {
        if (wide()) wide_.reserve(n);
        else narrow_.reserve(n);
    }
    void push_back(size_t value) {
        if (wide()) wide_.push_back(value);
        else if (value <= static_cast<size_t>(INT32_MAX))
            narrow_.push_back(static_cast<int32_t>(value));
        else {
            wide_.assign(narrow_.begin(), narrow_.end());
            wide_.push_back(value);
            narrow_.clear();
        }
    }
    void account_capacity(size_t& bytes) const noexcept {
        add_capacity(bytes, narrow_.capacity(), sizeof(int32_t));
        add_capacity(bytes, wide_.capacity(), sizeof(size_t));
    }
};

// Only idle batches count towards the cache limit; live batches belong to
// the decoder, pending deliveries, or Arrow consumers. The custom deleter
// holds only a weak reference, so a retained Arrow child cannot keep an
// entire reader or its idle pool alive. No R objects or calls are involved.
template<class Batch>
class BatchPool : public std::enable_shared_from_this<BatchPool<Batch>> {
public:
    static constexpr size_t max_batches = 2;
    static constexpr size_t default_max_bytes = 512u * 1024u * 1024u;
    struct Snapshot {
        uint64_t allocated = 0, reused = 0, returned = 0, dropped = 0;
        size_t cached = 0, bytes = 0;
    };

    explicit BatchPool(size_t max_bytes = default_max_bytes) : limit_(max_bytes) {}

    std::shared_ptr<Batch> acquire(size_t columns) {
        std::unique_ptr<Batch> batch;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (stats_.cached) {
                const size_t i = --stats_.cached;
                stats_.bytes -= bytes_[i];
                batch = std::move(idle_[i]);
                ++stats_.reused;
            } else ++stats_.allocated;
        }
        if (!batch) batch = std::make_unique<Batch>(columns);
        std::weak_ptr<BatchPool> weak = this->shared_from_this();
        return std::shared_ptr<Batch>(batch.release(), [weak](Batch* raw) noexcept {
            if (auto pool = weak.lock()) pool->put(raw);
            else delete raw;
        });
    }

    Snapshot snapshot() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return stats_;
    }

    void close() noexcept {
        std::lock_guard<std::mutex> lock(mutex_);
        closed_ = true;
        for (auto& batch : idle_) batch.reset();
        stats_.cached = stats_.bytes = 0;
    }

private:
    void put(Batch* raw) noexcept {
        std::unique_ptr<Batch> batch(raw);
        // Release callbacks must not throw or allocate. If a lock fails,
        // destroy the batch instead of attempting to retain it.
        try {
            std::lock_guard<std::mutex> lock(mutex_);
            const size_t bytes = batch->capacity_bytes();
            if (!closed_ && stats_.cached < max_batches && bytes <= limit_ - stats_.bytes) {
                const size_t i = stats_.cached++;
                bytes_[i] = bytes;
                stats_.bytes += bytes;
                idle_[i] = std::move(batch);
                ++stats_.returned;
            } else ++stats_.dropped;
        } catch (...) {}
    }

    const size_t limit_;
    mutable std::mutex mutex_;
    bool closed_ = false;
    Snapshot stats_;
    std::array<std::unique_ptr<Batch>, max_batches> idle_{};
    std::array<size_t, max_batches> bytes_{};
};

} // namespace sas_native
#endif
