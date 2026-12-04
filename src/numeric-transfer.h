// Native-only helpers for the prepare/commit Arrow export transaction.
// No R objects, Reader references, or allocator calls are used during commit.
#ifndef ANOTHERSAS7BDAT_NUMERIC_TRANSFER_H
#define ANOTHERSAS7BDAT_NUMERIC_TRANSFER_H

#include <cstddef>
#include <stdexcept>
#include <utility>
#include <vector>

namespace sas_arrow {

struct NumericTransfer {
    size_t column;
    const double* expected_data;
    size_t expected_rows;
    std::vector<double>* destination;
    const void** data_slot;
};

template<class Delivery>
bool whole_batch(const Delivery& delivery) noexcept {
    if (delivery.rows <= 0 || delivery.slices.size() != 1) return false;
    const auto& slice = delivery.slices.front();
    return slice.batch && slice.begin == 0 && slice.end == slice.batch->rows &&
        delivery.rows == slice.batch->rows;
}

// Validate every transfer before committing any of them. A short final batch
// is eligible; a slice or a delivery combining batches is not.
inline void validate_numeric_transfer(const NumericTransfer& transfer,
                                      const std::vector<double>& source,
                                      size_t rows) {
    if (transfer.expected_rows != rows || source.size() != rows ||
        source.data() != transfer.expected_data || !transfer.destination ||
        !transfer.data_slot || transfer.destination == &source ||
        !transfer.destination->empty() || transfer.destination->capacity() != 0) {
        throw std::logic_error("Invalid numeric Arrow buffer transfer.");
    }
}

inline void commit_numeric_transfer(const NumericTransfer& transfer,
                                    std::vector<double>& source) noexcept {
    static_assert(noexcept(source.swap(*transfer.destination)),
                  "Numeric buffer transfer must not throw.");
    transfer.destination->swap(source);
    *transfer.data_slot = transfer.destination->data();
}

} // namespace sas_arrow
#endif
