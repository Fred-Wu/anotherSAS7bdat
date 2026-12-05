// Standalone test: c++ -std=c++17 -Wall -Wextra -Werror tools/test-numeric-transfer.cpp -o /tmp/test-transfer
#include "../src/numeric-transfer.h"
#include <cassert>
#include <cstdint>
#include <cstring>
#include <limits>
struct Batch { int rows; };
struct Slice { const Batch* batch; int begin, end; };
struct Delivery { std::vector<Slice> slices; int rows; };
int main() {
    Batch batch{9}, tail{3};
    assert(sas_arrow::whole_batch(Delivery{{{&batch, 0, 9}}, 9}));
    assert(sas_arrow::whole_batch(Delivery{{{&tail, 0, 3}}, 3}));
    assert(!sas_arrow::whole_batch(Delivery{{{&batch, 1, 9}}, 8}));
    assert(!sas_arrow::whole_batch(Delivery{{{&batch, 0, 3}}, 3}));
    assert(!sas_arrow::whole_batch(Delivery{{{&batch, 0, 9}, {&tail, 0, 3}}, 12}));
    std::vector<double> source{0.0, -0.0, 1.25, -1.25,
        std::numeric_limits<double>::infinity(),
        -std::numeric_limits<double>::infinity(),
        std::numeric_limits<double>::denorm_min(),
        std::numeric_limits<double>::max(), 0.0};
    const uint64_t missing = 0x7ff00061000007a2ULL;
    std::memcpy(&source.back(), &missing, sizeof(missing));
    source.reserve(32);
    const auto original = source;
    const double* address = source.data();
    const auto capacity = source.capacity();
    std::vector<double> destination;
    const void* slot = nullptr;
    sas_arrow::NumericTransfer transfer{0, address, source.size(), &destination, &slot};
    sas_arrow::validate_numeric_transfer(transfer, source, source.size());
    auto invalid = transfer;
    invalid.expected_rows++;
    bool threw = false;
    try { sas_arrow::validate_numeric_transfer(invalid, source, source.size()); }
    catch (const std::logic_error&) { threw = true; }
    assert(threw && source.data() == address && destination.empty());
    sas_arrow::commit_numeric_transfer(transfer, source);
    assert(source.empty() && source.capacity() == 0);
    assert(destination.data() == address && slot == address);
    assert(destination.capacity() == capacity);
    assert(std::memcmp(destination.data(), original.data(), original.size() * sizeof(double)) == 0);
    source.assign(1000, 999);
    assert(std::memcmp(destination.data(), original.data(), original.size() * sizeof(double)) == 0);
}
