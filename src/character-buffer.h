#ifndef ANOTHERSAS7BDAT_CHARACTER_BUFFER_H
#define ANOTHERSAS7BDAT_CHARACTER_BUFFER_H

#include <algorithm>
#include <cstddef>
#include <vector>

namespace sas_reader {

// Sparse offsets index only populated rows. Dense offsets index every row.
// Both representations own one contiguous, length-delimited text arena.
struct CharacterBuffer {
    std::vector<char> text;
    std::vector<size_t> offsets;
    std::vector<int> positions;
    bool sparse = false;
    size_t dense_capacity = 0;

    void reset(bool use_sparse) {
        text.clear();
        offsets.clear();
        offsets.push_back(0);
        positions.clear();
        sparse = use_sparse;
        dense_capacity = 0;
    }

    void reserve_offsets(size_t capacity) {
        dense_capacity = capacity;
        if (!sparse) offsets.reserve(capacity + 1);
    }

    // In sparse mode, omitted cells need neither row positions nor offsets.
    void fill_empty(size_t rows) {
        if (!sparse && offsets.size() < rows + 1)
            offsets.resize(rows + 1, text.size());
    }

    size_t index_at(int row) const {
        return sparse ? static_cast<size_t>(std::lower_bound(positions.begin(), positions.end(), row) - positions.begin()) :
            static_cast<size_t>(row);
    }

    size_t offset_at(int row) const { return offsets[index_at(row)]; }

    void make_dense(size_t rows) {
        // Expand backwards so each compact offset is read before it can be
        // overwritten. A populated row r contributes offset r+1 in dense form.
        offsets.reserve(std::max(rows, dense_capacity) + 1);
        offsets.resize(rows + 1);
        size_t end = rows;
        for (size_t k = positions.size(); k > 0; --k) {
            const size_t first = static_cast<size_t>(positions[k - 1]) + 1;
            const size_t value = offsets[k];
            std::fill(offsets.begin() + first, offsets.begin() + end + 1, value);
            end = first - 1;
        }
        std::fill(offsets.begin(), offsets.begin() + end + 1, size_t{0});
        positions.clear();
        sparse = false;
    }

    void append(int row, const char* data, size_t length) {
        if (sparse) {
            if (!length) return;
            positions.push_back(row);
            text.insert(text.end(), data, data + length);
            offsets.push_back(text.size());
            // Use the existing 256-row sampling scale. Once more than half
            // the rows are populated, prefer dense offsets for this batch.
            if (row >= 255 && positions.size() > (static_cast<size_t>(row) + 1) / 2)
                make_dense(static_cast<size_t>(row) + 1);
        } else {
            fill_empty(row);
            text.insert(text.end(), data, data + length);
            offsets.push_back(text.size());
        }
    }
};

} // namespace sas_reader
#endif
