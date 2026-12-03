#include "pnltrace/attribution.hpp"

#include <charconv>
#include <cstdint>
#include <istream>
#include <limits>
#include <locale>
#include <map>
#include <set>
#include <sstream>
#include <stdexcept>
#include <string>
#include <tuple>
#include <vector>

namespace pnltrace {
namespace {
using Int = std::int64_t;
constexpr Int low = std::numeric_limits<Int>::min();
constexpr Int high = std::numeric_limits<Int>::max();

[[noreturn]] void fail(const std::string& message) { throw std::runtime_error(message); }
Int add(Int a, Int b) {
    if ((b > 0 && a > high - b) || (b < 0 && a < low - b)) fail("integer overflow in addition");
    return a + b;
}
Int sub(Int a, Int b) {
    if ((b > 0 && a < low + b) || (b < 0 && a > high + b)) fail("integer overflow in subtraction");
    return a - b;
}
Int mul(Int a, Int b) {
    if (a > 0) {
        if ((b > 0 && a > high / b) || (b < 0 && b < low / a)) fail("integer overflow in multiplication");
    } else if (a < 0) {
        if ((b > 0 && a < low / b) || (b < 0 && a < high / b)) fail("integer overflow in multiplication");
    }
    return a * b;
}

Int integer(const std::string& value) {
    if (value.empty()) fail("empty integer");
    const char* begin = value.data();
    const char* end = begin + value.size();
    if (*begin == '+') {
        ++begin;
        if (begin == end || *begin < '0' || *begin > '9') fail("invalid integer");
    }
    Int result = 0;
    const auto parsed = std::from_chars(begin, end, result);
    if (parsed.ec != std::errc{} || parsed.ptr != end) fail("invalid or out-of-range integer");
    return result;
}

// Accept Unicode identifiers, rejecting malformed UTF-8 and control characters.
void identifier(const std::string& value) {
    if (value.size() > max_identifier_bytes) fail("identifier byte limit exceeded");
    if (value.empty()) fail("empty identifier");
    for (std::size_t i = 0; i < value.size();) {
        const auto first = static_cast<unsigned char>(value[i++]);
        if (first < 0x20 || first == 0x7f) fail("control character in identifier");
        if (first < 0x80) continue;
        unsigned count = 0;
        std::uint32_t code = 0;
        std::uint32_t minimum = 0;
        if (first >= 0xc2 && first <= 0xdf) { count = 1; code = first & 0x1fU; minimum = 0x80; }
        else if (first >= 0xe0 && first <= 0xef) { count = 2; code = first & 0x0fU; minimum = 0x800; }
        else if (first >= 0xf0 && first <= 0xf4) { count = 3; code = first & 0x07U; minimum = 0x10000; }
        else fail("invalid UTF-8 identifier");
        if (value.size() - i < count) fail("invalid UTF-8 identifier");
        while (count-- > 0) {
            const auto next = static_cast<unsigned char>(value[i++]);
            if ((next & 0xc0U) != 0x80U) fail("invalid UTF-8 identifier");
            code = (code << 6U) | (next & 0x3fU);
        }
        if (code < minimum || code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) fail("invalid UTF-8 identifier");
        if (code >= 0x80 && code <= 0x9f) fail("control character in identifier");
    }
}

std::string quote(const std::string& value) {
    std::string result = "\"";
    // All callers pass identifiers already checked by identifier(). Decode only
    // to select Bidi_Control escapes; preserve every other UTF-8 byte exactly.
    constexpr char hex[] = "0123456789abcdef";
    for (std::size_t i = 0; i < value.size();) {
        const auto begin = i;
        const auto first = static_cast<unsigned char>(value[i++]);
        std::uint32_t code = first;
        unsigned count = 0;
        if (first >= 0xf0) { code = first & 0x07U; count = 3; }
        else if (first >= 0xe0) { code = first & 0x0fU; count = 2; }
        else if (first >= 0xc2) { code = first & 0x1fU; count = 1; }
        while (count > 0) {
            --count;
            code = (code << 6U) | (static_cast<unsigned char>(value[i++]) & 0x3fU);
        }

        // Unicode PropList.txt: Bidi_Control (all twelve code points).
        // https://www.unicode.org/Public/UCD/latest/ucd/PropList.txt
        if (code == 0x061c || code == 0x200e || code == 0x200f ||
            (code >= 0x202a && code <= 0x202e) || (code >= 0x2066 && code <= 0x2069)) {
            result += "\\u";
            for (int shift = 12; shift >= 0; shift -= 4) result += hex[(code >> shift) & 0x0fU];
        } else {
            if (code == '\\' || code == '"') result += '\\';
            result.append(value, begin, i - begin);
        }
    }
    return result + '"';
}

using Key = std::tuple<std::string, std::string, std::string>;
struct Components {
    Int position = 0, signal = 0, execution = 0, fees = 0;
    Int net_execution() const { return sub(execution, fees); }
    Int explained() const { return add(add(position, signal), net_execution()); }
    void accumulate(const Components& other) {
        position = add(position, other.position);
        signal = add(signal, other.signal);
        execution = add(execution, other.execution);
        fees = add(fees, other.fees);
    }
};
struct Position {
    Int opening = 0, open_mark = 0, close_mark = 0, closing = 0;
    Components components;
};
struct Fill {
    Key key;
    std::string id;
    Int quantity = 0, price = 0, reference = 0, fee = 0;
    Components components;
};

// Read at most one bounded record. Count original bytes, including terminators.
bool read_record(std::istream& input, std::string& line, std::size_t& bytes, std::size_t records) {
    line.clear();
    char c = 0;
    while (input.get(c)) {
        if (++bytes > max_input_bytes) fail("input byte limit exceeded");
        if (records > max_rows) fail("row count limit exceeded");
        if (c == '\n') {
            if (!line.empty() && line.back() == '\r') line.pop_back();
            if (line.size() > max_record_bytes) fail("record byte limit exceeded");
            return true;
        }
        line += c;
        // Permit one pending CR only if it could be part of a CRLF terminator.
        if (line.size() > max_record_bytes &&
            !(line.size() == max_record_bytes + 1 && c == '\r')) fail("record byte limit exceeded");
    }
    if (line.size() > max_record_bytes) fail("record byte limit exceeded");
    return !line.empty();
}

std::vector<std::string> split(const std::string& line, std::size_t allowed) {
    std::vector<std::string> fields;
    std::size_t begin = 0;
    while (true) {
        const auto end = line.find('\t', begin);
        if (fields.size() + 1 == allowed && end != std::string::npos)
            fail(allowed == 3 ? "expected V<TAB>1<TAB>recorded_pnl" :
                 allowed == 1 ? "unknown record type" : "record field count exceeded");
        fields.push_back(line.substr(begin, end == std::string::npos ? end : end - begin));
        if (end == std::string::npos) return fields;
        begin = end + 1;
    }
}
Key key_from(const std::vector<std::string>& fields) {
    for (std::size_t i = 1; i <= 3; ++i) identifier(fields[i]);
    return {fields[1], fields[2], fields[3]};
}
void write_key(std::ostream& out, const Key& key) {
    out << "\"instrument\":" << quote(std::get<0>(key))
        << ",\"strategy\":" << quote(std::get<1>(key))
        << ",\"signal\":" << quote(std::get<2>(key));
}
void write_components(std::ostream& out, const Components& c) {
    out << "\"position_pnl\":" << c.position << ",\"signal_pnl\":" << c.signal
        << ",\"execution_pnl\":" << c.execution << ",\"fees\":" << c.fees
        << ",\"net_execution_pnl\":" << c.net_execution()
        << ",\"explained_pnl\":" << c.explained();
}
}

std::string attribute(std::istream& input) {
    std::map<Key, Position> positions;
    std::map<std::string, std::pair<Int, Int>> instrument_marks;
    std::map<std::pair<Key, std::string>, Fill> fills;
    std::set<std::string> fill_ids;
    Int recorded = 0;
    std::string line;
    std::size_t line_number = 0;
    std::size_t input_bytes = 0;
    bool trades_started = false;
    while (read_record(input, line, input_bytes, line_number)) {
        ++line_number;
        try {
            const auto allowed = line_number == 1 ? 3U : line.compare(0, 2, "P\t") == 0 ? 7U :
                                 line.compare(0, 2, "T\t") == 0 ? 9U : 1U;
            const auto fields = split(line, allowed);
            if (line_number == 1) {
                if (fields.size() != 3 || fields[0] != "V" || fields[1] != "1") fail("expected V<TAB>1<TAB>recorded_pnl");
                recorded = integer(fields[2]);
            } else if (fields[0] == "P") {
                if (fields.size() != 7) fail("position requires 7 fields");
                if (trades_started) fail("positions must precede trades");
                const auto key = key_from(fields);
                Position position;
                position.opening = integer(fields[4]);
                position.open_mark = integer(fields[5]);
                position.close_mark = integer(fields[6]);
                if (position.open_mark < 0 || position.close_mark < 0) fail("marks must be nonnegative");
                position.closing = position.opening;
                if (!positions.emplace(key, position).second) fail("duplicate position key");
                const auto marks = std::make_pair(position.open_mark, position.close_mark);
                const auto inserted = instrument_marks.emplace(std::get<0>(key), marks);
                if (!inserted.second && inserted.first->second != marks) fail("conflicting marks for instrument");
            } else if (fields[0] == "T") {
                if (fields.size() != 9) fail("trade requires 9 fields");
                trades_started = true;
                Fill fill;
                fill.key = key_from(fields);
                if (positions.find(fill.key) == positions.end()) fail("trade has no matching position");
                identifier(fields[4]);
                fill.id = fields[4];
                fill.quantity = integer(fields[5]);
                fill.price = integer(fields[6]);
                fill.reference = integer(fields[7]);
                fill.fee = integer(fields[8]);
                if (fill.quantity == 0) fail("fill quantity must be nonzero");
                if (fill.price < 0 || fill.reference < 0) fail("prices must be nonnegative");
                if (!fill_ids.insert(fill.id).second) fail("duplicate fill_id");
                fills.emplace(std::make_pair(fill.key, fill.id), fill);
            } else fail("unknown record type");
        } catch (const std::runtime_error& error) {
            fail("line " + std::to_string(line_number) + ": " + error.what());
        }
    }
    if (input.bad() || (!input.eof() && input.fail())) fail("input read failed");
    if (line_number == 0) fail("empty input");

    // Canonical map order ensures identical output and overflow decisions for
    // equivalent files, including files with permuted position and trade rows.
    for (auto& entry : positions) {
        auto& p = entry.second;
        p.components.position = mul(p.opening, sub(p.close_mark, p.open_mark));
    }
    for (auto& entry : fills) {
        auto& f = entry.second;
        auto& p = positions.at(f.key);
        f.components.signal = mul(f.quantity, sub(p.close_mark, f.reference));
        f.components.execution = mul(f.quantity, sub(f.reference, f.price));
        f.components.fees = f.fee;
        // Validate every row's net values even when later rows offset them.
        (void)f.components.explained();
        p.components.accumulate(f.components);
        p.closing = add(p.closing, f.quantity);
    }
    Components total;
    std::map<std::pair<std::string, std::string>, Components> signals;
    for (const auto& entry : positions) {
        (void)entry.second.components.explained();
        total.accumulate(entry.second.components);
        signals[{std::get<1>(entry.first), std::get<2>(entry.first)}].accumulate(entry.second.components);
    }
    const auto explained = total.explained();
    const auto residual = sub(recorded, explained);
    std::ostringstream out;
    out.imbue(std::locale::classic());
    out << "{\"calculation_version\":\"1\",\"recorded_pnl\":" << recorded
        << ",\"explained_pnl\":" << explained << ",\"residual\":" << residual
        << ",\"components\":{";
    write_components(out, total);
    out << "},\"positions\":[";
    bool first = true;
    for (const auto& entry : positions) {
        if (!first) out << ',';
        first = false;
        out << '{';
        write_key(out, entry.first);
        const auto& p = entry.second;
        out << ",\"opening_quantity\":" << p.opening << ",\"closing_quantity\":" << p.closing
            << ",\"opening_mark\":" << p.open_mark << ",\"closing_mark\":" << p.close_mark << ',';
        write_components(out, p.components);
        out << '}';
    }
    out << "],\"signals\":[";
    first = true;
    for (const auto& entry : signals) {
        if (!first) out << ',';
        first = false;
        out << "{\"strategy\":" << quote(entry.first.first) << ",\"signal\":" << quote(entry.first.second) << ',';
        write_components(out, entry.second);
        out << '}';
    }
    out << "],\"fills\":[";
    first = true;
    for (const auto& entry : fills) {
        if (!first) out << ',';
        first = false;
        const auto& f = entry.second;
        out << '{';
        write_key(out, f.key);
        out << ",\"fill_id\":" << quote(f.id) << ",\"quantity\":" << f.quantity
            << ",\"fill_price\":" << f.price << ",\"reference_price\":" << f.reference << ',';
        write_components(out, f.components);
        out << '}';
    }
    return out.str() + "]}";
}
}
