#pragma once

#include <iosfwd>
#include <string>

namespace pnltrace {
// Throws std::runtime_error for invalid input or checked signed 64-bit overflow.
// Monetary values in both input and output are integral cents.
std::string attribute(std::istream& input);
}
