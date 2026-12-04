#include "../src/native-buffers.h"
#include <cassert>
#include <thread>

struct Batch {
    size_t bytes;
    explicit Batch(size_t n) : bytes(n) {}
    size_t capacity_bytes() const noexcept { return bytes; }
};

int main() {
    sas_native::TextOffsets offsets;
    offsets.reset();
    offsets.push_back(0);
    offsets.push_back(9);
    assert(!offsets.wide() && offsets.narrow_data()[2] == 9);
    const size_t large = static_cast<size_t>(INT32_MAX) + 1;
    offsets.push_back(large);
    assert(offsets.wide() && offsets.size() == 4 && offsets[1] == 0 &&
           offsets[2] == 9 && offsets[3] == large);
    offsets.push_back(large + 1);
    assert(offsets[4] == large + 1);
    offsets.reset();
    assert(!offsets.wide() && offsets.size() == 1 && offsets[0] == 0);
    size_t bytes = std::numeric_limits<size_t>::max() - 3;
    sas_native::add_capacity(bytes, 2, 4);
    assert(bytes == std::numeric_limits<size_t>::max());

    using Pool = sas_native::BatchPool<Batch>;
    auto pool = std::make_shared<Pool>(100);
    auto a = pool->acquire(40);
    auto b = pool->acquire(40);
    auto c = pool->acquire(40);
    Batch* original = a.get();
    // Two independent Arrow children can keep the same batch alive.
    std::shared_ptr<const void> child1 = a, child2 = a;
    a.reset();
    child1.reset();
    assert(pool->snapshot().cached == 0);
    std::thread release([&] { child2.reset(); });
    release.join();
    assert(pool->snapshot().cached == 1 && pool->snapshot().bytes == 40);
    auto reused = pool->acquire(40);
    assert(reused.get() == original && pool->snapshot().reused == 1);
    reused.reset();
    b.reset();
    c.reset();
    assert(pool->snapshot().cached == 2 && pool->snapshot().bytes == 80 &&
           pool->snapshot().dropped == 1);
    auto retained = pool->acquire(40);
    retained->bytes = 101;
    retained.reset();
    assert(pool->snapshot().cached == 1 && pool->snapshot().dropped == 2);
    auto late = pool->acquire(40);
    auto late2 = pool->acquire(40);
    pool->close();
    late.reset();
    assert(pool->snapshot().cached == 0 && pool->snapshot().bytes == 0 &&
           pool->snapshot().dropped == 3);
    std::weak_ptr<Pool> weak = pool;
    pool.reset();
    assert(weak.expired());
    assert(late2->bytes == 40);
    late2.reset(); // Safe after the entire pool has been destroyed.
}
