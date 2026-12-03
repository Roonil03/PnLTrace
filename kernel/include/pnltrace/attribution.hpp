#pragma once

#include <iosfwd>
#include <cstddef>
#include <string>

namespace pnltrace {
inline constexpr std::size_t max_input_bytes = 1'048'576;
inline constexpr std::size_t max_record_bytes = 4096;
inline constexpr std::size_t max_rows = 10'000;
inline constexpr std::size_t max_identifier_bytes = 256;
// Throws std::runtime_error for invalid input or checked signed 64-bit overflow.
// Monetary values in both input and output are integral cents.
std::string attribute(std::istream& input);
}
