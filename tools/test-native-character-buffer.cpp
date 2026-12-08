#include "../src/character-buffer.h"
#include <cassert>
#include <random>
#include <string>

using sas_reader::CharacterBuffer;

static void check(CharacterBuffer& buffer, const std::vector<std::string>& expected,
                  bool sparse) {
    buffer.reset(sparse);
    buffer.reserve_offsets(expected.size());
    std::string text;
    for (size_t i = 0; i < expected.size(); ++i) {
        const auto& value = expected[i];
        // Exercise both suppressed and retained empty callbacks.
        if (!value.empty() || i % 3 == 0)
            buffer.append(static_cast<int>(i), value.data(), value.size());
        text += value;
        if (i == 255) {
            buffer.fill_empty(i + 1);
            assert(buffer.offset_at(static_cast<int>(i + 1)) == text.size());
        }
    }
    buffer.fill_empty(expected.size());
    assert(std::string(buffer.text.begin(), buffer.text.end()) == text);
    size_t offset = 0, populated = 0;
    for (size_t i = 0; i < expected.size(); ++i) {
        assert(buffer.offset_at(static_cast<int>(i)) == offset);
        offset += expected[i].size();
        populated += !expected[i].empty();
    }
    assert(buffer.offset_at(static_cast<int>(expected.size())) == offset);
    if (buffer.sparse) {
        assert(buffer.positions.size() == populated);
        assert(buffer.offsets.size() == populated + 1);
        for (size_t k = 0; k < populated; ++k) {
            int row = buffer.positions[k];
            assert(!expected[row].empty());
            assert(buffer.offsets[k + 1] - buffer.offsets[k] == expected[row].size());
        }
    } else {
        assert(buffer.positions.empty());
        assert(buffer.offsets.size() == expected.size() + 1);
    }
}

int main() {
    CharacterBuffer buffer;
    check(buffer, std::vector<std::string>(1000), true);
    assert(buffer.sparse && buffer.offsets.size() == 1);
    check(buffer, std::vector<std::string>(1000, "code"), true);
    assert(!buffer.sparse);
    std::vector<std::string> mixed(1000);
    for (int i = 300; i < 900; ++i) mixed[i] = "x";
    check(buffer, mixed, true);
    assert(!buffer.sparse); // Density changes after the initial sample.
    mixed.assign(1000, "");
    mixed[0] = "a";
    mixed[999] = "b";
    check(buffer, mixed, true);
    assert(buffer.sparse && buffer.positions.size() == 2);
    std::mt19937 random(21);
    for (int trial = 0; trial < 1000; ++trial) {
        std::vector<std::string> values(random() % 900);
        unsigned density = random() % 101;
        for (auto& value : values)
            if (random() % 100 < density) value = std::string(random() % 12 + 1, 'a' + random() % 26);
        check(buffer, values, true);
        check(buffer, values, false);
    }
}
