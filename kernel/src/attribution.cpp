#include "pnltrace/attribution.hpp"

#include <algorithm>
#include <array>
#include <charconv>
#include <cstdint>
#include <istream>
#include <iterator>
#include <limits>
#include <locale>
#include <map>
#include <optional>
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
constexpr std::array<Int, 3> markout_horizons{100, 1000, 5000};
constexpr Int maximum_quote_age = 100;

struct Quote {
    std::string id;
    Int time, price;
    std::string source;
};
using InstrumentQuotes = std::vector<Quote>;

enum class QuoteStatus { ok, missing, stale, mismatch };
struct QuoteMatch {
    QuoteStatus status = QuoteStatus::missing;
    const Quote* evidence = nullptr;
};
struct Markout {
    QuoteMatch match;
    std::optional<Int> pnl;
};
struct ExecutionDetails {
    Int decision_time = 0, arrival_time = 0, fill_time = 0;
    QuoteMatch decision, arrival;
    std::optional<Int> decision_to_arrival, arrival_to_fill;
    Int unattributed = 0;
    std::array<Markout, markout_horizons.size()> markouts{};
};
struct Fill {
    Key key;
    std::string id;
    Int quantity = 0, price = 0, reference = 0, fee = 0;
    Components components;
    ExecutionDetails execution;
};
struct MarkoutTotals {
    Int pnl = 0, covered = 0, missing = 0, stale = 0;
};
struct ExecutionTotals {
    Int decision_to_arrival = 0, arrival_to_fill = 0, unattributed = 0;
    Int covered = 0, uncovered = 0;
    std::array<MarkoutTotals, markout_horizons.size()> markouts{};
};
struct ReportingPeriod {
    Int start, end;
    std::string currency;
};

QuoteMatch match_quote(const InstrumentQuotes& quotes, Int target, Int after = -1) {
    // The caller sorts ties by quote ID, so the final quote at the latest
    // eligible timestamp also has the highest bytewise ID at that timestamp.
    const auto upper = std::upper_bound(quotes.begin(), quotes.end(), target,
                                        [](Int time, const Quote& q) { return time < q.time; });
    if (upper == quotes.begin()) return {};
    const auto& selected = *std::prev(upper);
    if (selected.time <= after) return {};
    const auto status = sub(target, selected.time) > maximum_quote_age ? QuoteStatus::stale : QuoteStatus::ok;
    return {status, &selected};
}

void attribute_execution(Fill& fill, const InstrumentQuotes& quotes, ExecutionTotals& totals) {
    auto& execution = fill.execution;
    const auto quantity = fill.quantity < 0 ? sub(0, fill.quantity) : fill.quantity;
    execution.decision = match_quote(quotes, execution.decision_time);
    execution.arrival = match_quote(quotes, execution.arrival_time);
    if (execution.decision.status == QuoteStatus::ok && execution.decision.evidence->price != fill.reference)
        execution.decision.status = QuoteStatus::mismatch;
    if (execution.decision.status == QuoteStatus::ok && execution.arrival.status == QuoteStatus::ok) {
        const auto arrival_price = execution.arrival.evidence->price;
        execution.decision_to_arrival = mul(fill.quantity, sub(fill.reference, arrival_price));
        execution.arrival_to_fill = mul(fill.quantity, sub(arrival_price, fill.price));
        totals.decision_to_arrival = add(totals.decision_to_arrival, *execution.decision_to_arrival);
        totals.arrival_to_fill = add(totals.arrival_to_fill, *execution.arrival_to_fill);
        totals.covered = add(totals.covered, quantity);
    } else {
        execution.unattributed = fill.components.execution;
        totals.unattributed = add(totals.unattributed, execution.unattributed);
        totals.uncovered = add(totals.uncovered, quantity);
    }

    for (std::size_t i = 0; i < markout_horizons.size(); ++i) {
        auto& markout = execution.markouts[i];
        auto& total = totals.markouts[i];
        const auto target = add(execution.fill_time, markout_horizons[i]);
        markout.match = match_quote(quotes, target, execution.fill_time);
        if (markout.match.status == QuoteStatus::ok) {
            markout.pnl = mul(fill.quantity, sub(markout.match.evidence->price, fill.price));
            total.pnl = add(total.pnl, *markout.pnl);
            total.covered = add(total.covered, quantity);
        } else if (markout.match.status == QuoteStatus::stale) {
            total.stale = add(total.stale, quantity);
        } else {
            total.missing = add(total.missing, quantity);
        }
    }
}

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

const char* status_name(QuoteStatus status) {
    switch (status) {
    case QuoteStatus::ok: return "ok";
    case QuoteStatus::missing: return "missing";
    case QuoteStatus::stale: return "stale";
    case QuoteStatus::mismatch: return "mismatch";
    }
    fail("unknown quote status");
}
void write_quote_match(std::ostream& out, const QuoteMatch& match) {
    out << "\"status\":\"" << status_name(match.status) << "\",\"quote\":";
    if (const auto* evidence = match.evidence) {
        out << "{\"quote_id\":" << quote(evidence->id) << ",\"time_ms\":" << evidence->time
            << ",\"price\":" << evidence->price << ",\"source\":" << quote(evidence->source) << '}';
    } else {
        out << "null";
    }
}
void write_optional_int(std::ostream& out, const std::optional<Int>& value) {
    if (value) out << *value;
    else out << "null";
}
void write_execution_details(std::ostream& out, const ExecutionDetails& execution) {
    out << ",\"decision_ms\":" << execution.decision_time << ",\"arrival_ms\":" << execution.arrival_time
        << ",\"fill_ms\":" << execution.fill_time << ",\"decision_quote\":{";
    write_quote_match(out, execution.decision);
    out << "},\"arrival_quote\":{";
    write_quote_match(out, execution.arrival);
    out << "},\"decision_to_arrival_pnl\":";
    write_optional_int(out, execution.decision_to_arrival);
    out << ",\"arrival_to_fill_pnl\":";
    write_optional_int(out, execution.arrival_to_fill);
    out << ",\"unattributed_execution_pnl\":" << execution.unattributed << ",\"markouts\":{";
    for (std::size_t i = 0; i < markout_horizons.size(); ++i) {
        if (i != 0) out << ',';
        const auto& markout = execution.markouts[i];
        out << '"' << markout_horizons[i] << "\":{";
        write_quote_match(out, markout.match);
        out << ",\"pnl\":";
        write_optional_int(out, markout.pnl);
        out << '}';
    }
    out << '}';
}
void write_execution_totals(std::ostream& out, const ExecutionTotals& totals) {
    out << ",\"execution_attribution\":{\"decision_to_arrival_pnl\":" << totals.decision_to_arrival
        << ",\"arrival_to_fill_pnl\":" << totals.arrival_to_fill
        << ",\"unattributed_execution_pnl\":" << totals.unattributed
        << ",\"covered_quantity\":" << totals.covered << ",\"uncovered_quantity\":" << totals.uncovered
        << "},\"markouts\":{";
    for (std::size_t i = 0; i < markout_horizons.size(); ++i) {
        if (i != 0) out << ',';
        const auto& markout = totals.markouts[i];
        out << '"' << markout_horizons[i] << "\":{\"pnl\":" << markout.pnl
            << ",\"covered_quantity\":" << markout.covered << ",\"missing_quantity\":" << markout.missing
            << ",\"stale_quantity\":" << markout.stale << '}';
    }
    out << '}';
}
}

std::string attribute(std::istream& input) {
    std::map<Key, Position> positions;
    std::map<std::string, std::pair<Int, Int>> instrument_marks;
    std::map<std::pair<Key, std::string>, Fill> fills;
    std::set<std::string> fill_ids, quote_ids;
    std::map<std::string, InstrumentQuotes> quote_book;
    std::optional<ReportingPeriod> reporting_period;
    Int recorded = 0;
    std::string line;
    std::size_t line_number = 0;
    std::size_t input_bytes = 0;
    bool trades_started = false;
    while (read_record(input, line, input_bytes, line_number)) {
        ++line_number;
        try {
            if (line_number == 1) {
                if (line.compare(0, 4, "V\t2\t") == 0) {
                    const auto fields = split(line, 6);
                    if (fields.size() != 6) fail("expected V<TAB>2<TAB>recorded_pnl<TAB>currency<TAB>start_ms<TAB>end_ms");
                    recorded = integer(fields[2]);
                    const auto& currency = fields[3];
                    if (currency.size() != 3 ||
                        !std::all_of(currency.begin(), currency.end(), [](char c) { return c >= 'A' && c <= 'Z'; }))
                        fail("currency must be three uppercase ASCII letters");
                    const auto start = integer(fields[4]);
                    const auto end = integer(fields[5]);
                    if (start < 0 || start >= end) fail("reporting period requires 0 <= start_ms < end_ms");
                    reporting_period = ReportingPeriod{start, end, currency};
                } else {
                    const auto fields = split(line, 3);
                    if (fields.size() != 3 || fields[0] != "V" || fields[1] != "1") fail("expected V<TAB>1<TAB>recorded_pnl");
                    recorded = integer(fields[2]);
                }
                continue;
            }
            const auto allowed = line.compare(0, 2, "P\t") == 0 ? 7U :
                                 line.compare(0, 2, "T\t") == 0 ? (reporting_period ? 12U : 9U) :
                                 reporting_period && line.compare(0, 2, "Q\t") == 0 ? 6U : 1U;
            const auto fields = split(line, allowed);
            if (fields[0] == "P") {
                if (fields.size() != 7) fail("position requires 7 fields");
                if (!reporting_period && trades_started) fail("positions must precede trades");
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
                if (fields.size() != (reporting_period ? 12U : 9U))
                    fail(reporting_period ? "trade requires 12 fields" : "trade requires 9 fields");
                trades_started = true;
                Fill fill;
                fill.key = key_from(fields);
                if (!reporting_period && positions.find(fill.key) == positions.end()) fail("trade has no matching position");
                identifier(fields[4]);
                fill.id = fields[4];
                fill.quantity = integer(fields[5]);
                fill.price = integer(fields[6]);
                fill.reference = integer(fields[7]);
                fill.fee = integer(fields[8]);
                if (fill.quantity == 0) fail("fill quantity must be nonzero");
                if (fill.price < 0 || fill.reference < 0) fail("prices must be nonnegative");
                if (!fill_ids.insert(fill.id).second) fail("duplicate fill_id");
                if (reporting_period) {
                    auto& execution = fill.execution;
                    execution.decision_time = integer(fields[9]);
                    execution.arrival_time = integer(fields[10]);
                    execution.fill_time = integer(fields[11]);
                    if (execution.decision_time < 0 || execution.decision_time > execution.arrival_time ||
                        execution.arrival_time > execution.fill_time)
                        fail("trade requires 0 <= decision_ms <= arrival_ms <= fill_ms");
                    if (execution.fill_time < reporting_period->start || execution.fill_time >= reporting_period->end)
                        fail("fill_ms is outside the reporting period");
                    if (execution.fill_time > high - markout_horizons.back())
                        fail("fill_ms is too large for markout horizons");
                }
                fills.emplace(std::make_pair(fill.key, fill.id), fill);
            } else if (reporting_period && fields[0] == "Q") {
                if (fields.size() != 6) fail("quote requires 6 fields");
                identifier(fields[1]);
                identifier(fields[2]);
                const auto time = integer(fields[3]);
                const auto price = integer(fields[4]);
                identifier(fields[5]);
                if (time < 0) fail("quote time_ms must be nonnegative");
                if (price < 0) fail("quote price must be nonnegative");
                if (!quote_ids.insert(fields[2]).second) fail("duplicate quote_id");
                quote_book[fields[1]].push_back(Quote{fields[2], time, price, fields[5]});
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
    for (auto& entry : quote_book) {
        auto& quotes = entry.second;
        std::sort(quotes.begin(), quotes.end(), [](const Quote& a, const Quote& b) {
            return std::tie(a.time, a.id) < std::tie(b.time, b.id);
        });
    }
    const InstrumentQuotes no_quotes;
    ExecutionTotals execution_totals;
    for (auto& entry : fills) {
        auto& f = entry.second;
        const auto position = positions.find(f.key);
        if (position == positions.end()) fail("trade has no matching position");
        auto& p = position->second;
        f.components.signal = mul(f.quantity, sub(p.close_mark, f.reference));
        f.components.execution = mul(f.quantity, sub(f.reference, f.price));
        f.components.fees = f.fee;
        // Validate every row's net values even when later rows offset them.
        (void)f.components.explained();
        p.components.accumulate(f.components);
        p.closing = add(p.closing, f.quantity);
        if (reporting_period) {
            const auto quotes = quote_book.find(std::get<0>(f.key));
            attribute_execution(f, quotes == quote_book.end() ? no_quotes : quotes->second, execution_totals);
        }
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
    out << "{\"calculation_version\":\"" << (reporting_period ? '2' : '1') << '"';
    if (reporting_period) {
        out << ",\"currency\":" << quote(reporting_period->currency) << ",\"reporting_period\":{\"start_ms\":"
            << reporting_period->start << ",\"end_ms\":" << reporting_period->end << '}';
    }
    out << ",\"recorded_pnl\":" << recorded << ",\"explained_pnl\":" << explained << ",\"residual\":" << residual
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
        if (reporting_period) write_execution_details(out, f.execution);
        out << '}';
    }
    out << ']';
    if (reporting_period) write_execution_totals(out, execution_totals);
    out << '}';
    return out.str();
}
}
