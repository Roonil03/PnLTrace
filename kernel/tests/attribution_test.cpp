#include "pnltrace/attribution.hpp"

#include <algorithm>
#include <cstdint>
#include <iostream>
#include <map>
#include <random>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
int checks = 0;
void require(bool condition, const std::string& description) {
    ++checks;
    if (!condition) throw std::runtime_error(description);
}
std::string run(const std::string& text) {
    std::istringstream input(text);
    return pnltrace::attribute(input);
}
void rejects(const std::string& text, const std::string& reason) {
    try { (void)run(text); }
    catch (const std::runtime_error& error) {
        require(std::string(error.what()).find(reason) != std::string::npos,
                "wrong diagnostic: " + std::string(error.what()) + "; expected " + reason);
        return;
    }
    require(false, "accepted invalid input; expected " + reason);
}
void has(const std::string& output, const std::string& fragment) {
    require(output.find(fragment) != std::string::npos, "missing JSON fragment: " + fragment);
}

void golden() {
    const auto actual = run("V\t1\t211\nP\tAAA\ttrend\tentry\t10\t100\t120\nT\tAAA\ttrend\tentry\tf1\t2\t115\t110\t3\n");
    const std::string expected =
        "{\"calculation_version\":\"1\",\"recorded_pnl\":211,\"explained_pnl\":207,\"residual\":4,"
        "\"components\":{\"position_pnl\":200,\"signal_pnl\":20,\"execution_pnl\":-10,\"fees\":3,\"net_execution_pnl\":-13,\"explained_pnl\":207},"
        "\"positions\":[{\"instrument\":\"AAA\",\"strategy\":\"trend\",\"signal\":\"entry\",\"opening_quantity\":10,\"closing_quantity\":12,\"opening_mark\":100,\"closing_mark\":120,"
        "\"position_pnl\":200,\"signal_pnl\":20,\"execution_pnl\":-10,\"fees\":3,\"net_execution_pnl\":-13,\"explained_pnl\":207}],"
        "\"signals\":[{\"strategy\":\"trend\",\"signal\":\"entry\",\"position_pnl\":200,\"signal_pnl\":20,\"execution_pnl\":-10,\"fees\":3,\"net_execution_pnl\":-13,\"explained_pnl\":207}],"
        "\"fills\":[{\"instrument\":\"AAA\",\"strategy\":\"trend\",\"signal\":\"entry\",\"fill_id\":\"f1\",\"quantity\":2,\"fill_price\":115,\"reference_price\":110,"
        "\"position_pnl\":0,\"signal_pnl\":20,\"execution_pnl\":-10,\"fees\":3,\"net_execution_pnl\":-13,\"explained_pnl\":7}]}";
    require(actual == expected, "complete golden JSON mismatch");
    auto crlf = std::string{};
    const std::string original = "V\t1\t211\nP\tAAA\ttrend\tentry\t10\t100\t120\nT\tAAA\ttrend\tentry\tf1\t2\t115\t110\t3\n";
    for (const char c : original) { if (c == '\n') crlf += '\r'; crlf += c; }
    require(run(crlf) == expected, "CRLF differs from LF");
    require(run(original.substr(0, original.size() - 1)) == expected, "final newline changes output");
}

void bidirectional_json() {
    const std::vector<std::pair<std::string, std::string>> controls = {
        {u8"\u061c", "\\u061c"}, {u8"\u200e", "\\u200e"}, {u8"\u200f", "\\u200f"},
        {u8"\u202a", "\\u202a"}, {u8"\u202b", "\\u202b"}, {u8"\u202c", "\\u202c"},
        {u8"\u202d", "\\u202d"}, {u8"\u202e", "\\u202e"}, {u8"\u2066", "\\u2066"},
        {u8"\u2067", "\\u2067"}, {u8"\u2068", "\\u2068"}, {u8"\u2069", "\\u2069"}
    };
    for (const auto& control : controls) {
        const auto id = "left" + control.first + "right";
        const auto escaped = "left" + control.second + "right";
        const auto output = run("V\t1\t0\nP\t" + id + "\t" + id + "\t" + id + "\t0\t0\t0\nT\t" +
                                id + "\t" + id + "\t" + id + "\t" + id + "\t1\t0\t0\t0\n");
        require(output.find(control.first) == std::string::npos, "raw Bidi_Control in JSON");
        for (const auto& field : {"instrument", "strategy", "signal", "fill_id"})
            has(output, std::string("\"") + field + "\":\"" + escaped + "\"");
    }
    const auto rtl = std::string(u8"\u05e9\u05dc\u05d5\u05dd \u0633\u0644\u0627\u0645");
    has(run("V\t1\t0\nP\t" + rtl + "\ts\tg\t0\t0\t0\n"), "\"instrument\":\"" + rtl + "\"");
}

void parsing_limits() {
    const auto header = std::string("V\t1\t") + std::string(pnltrace::max_record_bytes - 4, '0');
    require(run(header) == run("V\t1\t0\n"), "record limit changes result");
    require(run(header + "\r\n") == run("V\t1\t0\n"), "CRLF counts as record bytes");
    rejects(header + "0", "record byte limit");
    rejects("V\t2\t0\n" + std::string(pnltrace::max_record_bytes + 1, 'x'), "expected V");
    rejects("V\t1\t0\nP\t" + std::string(100, '\t'), "field count");
    const auto id = std::string(pnltrace::max_identifier_bytes, 'a');
    has(run("V\t1\t0\nP\t" + id + "\ts\tg\t0\t0\t0\n"), id);
    rejects("V\t1\t0\nP\t" + id + "a\ts\tg\t0\t0\t0\n", "identifier byte limit");
    std::string rows = "V\t1\t0\n";
    for (std::size_t i = 0; i < pnltrace::max_rows; ++i) rows += "P\tI" + std::to_string(i) + "\ts\tg\t0\t0\t0\n";
    has(run(rows), "\"explained_pnl\":0");
    rejects(rows + "P\textra\ts\tg\t0\t0\t0\n", "row count limit");

    std::string sized = "V\t1\t0\n";
    for (std::size_t i = 0; sized.size() < pnltrace::max_input_bytes; ++i) {
        const auto remaining = pnltrace::max_input_bytes - sized.size();
        const auto size = std::min(pnltrace::max_record_bytes + 1, remaining);
        const auto prefix = "P\tI" + std::to_string(i) + "\ts\tg\t";
        sized += prefix + std::string(size - prefix.size() - 5, '0') + "\t0\t0\n";
    }
    require(sized.size() == pnltrace::max_input_bytes, "incorrect byte-limit fixture");
    has(run(sized), "\"explained_pnl\":0");
    // One extra leading zero keeps the file valid except for its total byte count.
    sized.insert(sized.size() - 5, "0");
    rejects(sized, "input byte limit");
    const auto zeros = std::string(4000, '0');
    require(run("V\t1\t+" + zeros + "9223372036854775807") == run("V\t1\t9223372036854775807"), "leading zeros rejected");
    rejects("V\t1\t" + std::string(4000, '9'), "out-of-range integer");
}

void economics() {
    // A short position covered in full, a new long, and a fee rebate.
    const auto result = run("V\t1\t109\nP\tSHORT\ts\ta\t-5\t100\t90\nP\tLONG\ts\ta\t0\t0\t110\n"
                            "T\tSHORT\ts\ta\tcover\t5\t95\t96\t2\nT\tLONG\ts\ta\tbuy\t10\t102\t100\t-1\n");
    has(result, "\"recorded_pnl\":109,\"explained_pnl\":104,\"residual\":5");
    has(result, "\"position_pnl\":50,\"signal_pnl\":70,\"execution_pnl\":-15,\"fees\":1,\"net_execution_pnl\":-16,\"explained_pnl\":104");
    has(result, "\"opening_quantity\":-5,\"closing_quantity\":0");
    has(run("V\t1\t0\n"), "\"positions\":[],\"signals\":[],\"fills\":[]");
    has(run("V\t1\t+0\nP\tA\ts\ta\t+1\t+2\t+3\n"), "\"explained_pnl\":1,\"residual\":-1");
    has(run("V\t1\t0\nP\tA\"\\B\ts\ta\t0\t0\t0\n"), "\"instrument\":\"A\\\"\\\\B\"");
    const std::string unicode = "V\t1\t0\nP\t\xc3\xa9\ts\ta\t0\t0\t0\n";
    has(run(unicode), "\"instrument\":\"\xc3\xa9\"");
}

void malformed() {
    rejects("", "empty input");
    rejects("\n", "expected V");
    rejects("V\t2\t0\n", "expected V");
    rejects("V\t1\t0\textra\n", "expected V");
    rejects("V\t1\t0\n\n", "unknown record");
    rejects("V\t1\t0\nV\t1\t0\n", "unknown record");
    rejects("V\t1\t0\nP\tA\ts\ta\t0\t0\n", "7 fields");
    rejects("V\t1\t0\nT\tA\ts\ta\tf\t1\t1\t1\n", "9 fields");
    rejects("V\t1\t0\nP\t\ts\ta\t0\t0\t0\n", "empty identifier");
    rejects("V\t1\t0\nP\tA\ts\ta\t0\t0\t0\nP\tA\ts\ta\t0\t0\t0\n", "duplicate position");
    rejects("V\t1\t0\nT\tA\ts\ta\tf\t1\t1\t1\t0\n", "no matching position");
    const std::string prefix = "V\t1\t0\nP\tA\ts\ta\t0\t0\t0\n";
    rejects(prefix + "T\tA\ts\tb\tf\t1\t1\t1\t0\n", "no matching position");
    rejects(prefix + "T\tA\ts\ta\tf\t1\t1\t1\t0\nT\tA\ts\ta\tf\t1\t1\t1\t0\n", "duplicate fill_id");
    rejects(prefix + "T\tA\ts\ta\tf\t1\t1\t1\t0\nP\tB\ts\ta\t0\t0\t0\n", "precede trades");
    rejects("V\t1\t0\nP\tA\ts\ta\t1\t-1\t0\n", "marks must be nonnegative");
    rejects("V\t1\t0\nP\tA\ts\ta\t1\t0\t-1\n", "marks must be nonnegative");
    rejects(prefix + "T\tA\ts\ta\tf\t0\t1\t1\t0\n", "quantity must be nonzero");
    rejects(prefix + "T\tA\ts\ta\tf\t1\t-1\t1\t0\n", "prices must be nonnegative");
    rejects(prefix + "T\tA\ts\ta\tf\t1\t1\t-1\t0\n", "prices must be nonnegative");
    rejects(prefix + "P\tA\tother\ta\t0\t1\t0\n", "conflicting marks");
    rejects(prefix + "P\tA\ts\tother\t0\t0\t1\n", "conflicting marks");
    has(run(prefix + "P\tA\tother\ta\t0\t0\t0\n"), "\"residual\":0");
    rejects(prefix + "P\t\xc0\xaf\ts\ta\t0\t0\t0\n", "UTF-8");
    rejects(prefix + "P\t\xed\xa0\x80\ts\ta\t0\t0\t0\n", "UTF-8");
    rejects(prefix + "P\t\xf4\x90\x80\x80\ts\ta\t0\t0\t0\n", "UTF-8");
    rejects(prefix + "P\tA\x01\ts\ta\t0\t0\t0\n", "control character");
    for (const auto& number : {"", "+", "--1", "+-1", " 1", "1 ", "1.0", "1e2", "1x", "9223372036854775808", "-9223372036854775809"}) {
        rejects("V\t1\t" + std::string(number) + "\n", "integer");
    }
    std::istringstream bad_input("V\t1\t0\n");
    bad_input.setstate(std::ios::badbit);
    try { (void)pnltrace::attribute(bad_input); require(false, "bad stream accepted"); }
    catch (const std::runtime_error& error) { require(std::string(error.what()) == "input read failed", "bad stream diagnostic"); }
}

void boundaries() {
    has(run("V\t1\t9223372036854775807\n"), "\"residual\":9223372036854775807");
    has(run("V\t1\t-9223372036854775808\n"), "\"residual\":-9223372036854775808");
    has(run("V\t1\t-9223372036854775808\nP\tA\ts\ta\t-9223372036854775808\t0\t1\n"), "\"position_pnl\":-9223372036854775808");
    rejects("V\t1\t0\nP\tA\ts\ta\t-9223372036854775808\t1\t0\n", "overflow");
    rejects("V\t1\t0\nP\tA\ts\ta\t9223372036854775807\t0\t2\n", "overflow");
    rejects("V\t1\t0\nP\tA\ts\ta\t-9223372036854775808\t0\t2\n", "overflow");
    rejects("V\t1\t0\nP\tA\ts\ta\t2\t0\t9223372036854775807\n", "overflow");
    rejects("V\t1\t0\nP\tA\ts\ta\t2\t9223372036854775807\t0\n", "overflow");
    rejects("V\t1\t-9223372036854775808\nP\tA\ts\ta\t1\t0\t1\n", "overflow");
    rejects("V\t1\t9223372036854775807\nP\tA\ts\ta\t-1\t0\t1\n", "overflow");
    rejects("V\t1\t0\nP\tA\ts\ta\t9223372036854775807\t0\t0\nT\tA\ts\ta\tf\t1\t0\t0\t0\n", "overflow");
    rejects("V\t1\t0\nP\tA\ts\ta\t0\t0\t0\nT\tA\ts\ta\tf\t1\t0\t0\t-9223372036854775808\n", "overflow");
    rejects("V\t1\t0\nP\tA\ts\ta\t9223372036854775807\t0\t1\nP\tB\ts\ta\t1\t0\t1\n", "overflow");
}

void input_edges() {
    const std::string prefix = "V\t1\t0\nP\tA\ts\ta\t0\t0\t0\n";
    rejects("\xef\xbb\xbfV\t1\t0\n", "expected V");
    rejects("V\t1\t0\r", "integer");
    rejects(prefix + "\r\n", "unknown record");
    rejects(prefix + "T\tA\ts\ta\tf\t1\t0\t0\t0\r", "integer");
    require(run("V\t1\t-0000") == run("V\t1\t+0\r\n"), "signed zero normalization");
    // Every numeric field uses exactly the same signed decimal/int64 grammar.
    const std::vector<std::pair<std::vector<std::string>, std::vector<std::size_t>>> rows = {
        {{"V", "1", "0"}, {2}},
        {{"P", "B", "s", "a", "0", "0", "0"}, {4, 5, 6}},
        {{"T", "A", "s", "a", "f", "1", "0", "0", "0"}, {5, 6, 7, 8}}
    };
    for (const auto& record : rows) {
        for (const auto column : record.second) {
            for (const auto& bad : {"", "+", "-", "--1", "+-1", " 1", "1 ", "1.0", "1e2", "0x10", "9223372036854775808", "-9223372036854775809"}) {
                auto fields = record.first;
                fields[column] = bad;
                auto input = fields[0] == "V" ? std::string{} : prefix;
                for (std::size_t i = 0; i < fields.size(); ++i) input += (i == 0 ? "" : "\t") + fields[i];
                rejects(input + "\n", "integer");
            }
        }
    }
    for (const auto& bad : {std::string("\0", 1), std::string("\x1f"), std::string("\x7f"),
                           std::string("\xc2\x80"), std::string("\xc2\x9f"), std::string("\x80"),
                           std::string("\xe2\x82"), std::string("\xe0\x80\xaf"),
                           std::string("\xf4\x90\x80\x80"), std::string("\xed\xa0\x80")}) {
        for (std::size_t column = 1; column <= 4; ++column) {
            // Construct a matching position so malformed key IDs are not masked
            // by a missing-position diagnostic.
            std::vector<std::string> fields = {"A", "s", "a", "f"};
            fields[column - 1] = bad;
            const auto key = fields[0] + "\t" + fields[1] + "\t" + fields[2];
            const auto input = "V\t1\t0\nP\t" + key + "\t0\t0\t0\nT\t" + key + "\t" + fields[3] + "\t1\t0\t0\t0\n";
            try { (void)run(input); require(false, "accepted invalid identifier"); }
            catch (const std::runtime_error& error) {
                const auto diagnostic = std::string(error.what());
                require(diagnostic.find("UTF-8") != std::string::npos || diagnostic.find("control character") != std::string::npos,
                        "wrong identifier diagnostic: " + diagnostic);
            }
        }
    }
    has(run("V\t1\t0\nP\t \ts\ta\t0\t0\t0\nP\t\xf0\x9f\x98\x80\ts\ta\t0\t0\t0\n"), "\"instrument\":\" \"");
    rejects(prefix + "P\tB\ts\ta\t0\t0\t0\nT\tA\ts\ta\tf\t1\t0\t0\t0\nT\tB\ts\ta\tf\t1\t0\t0\t0\n", "duplicate fill_id");
}

void intermediate_overflows() {
    // Later offsets cannot rescue an overflowing canonical running total.
    const std::string max = "9223372036854775807", min = "-9223372036854775808";
    const std::string p = "V\t1\t0\nP\tA\ts\ta\t0\t0\t1\n";
    const auto fills = "T\tA\ts\ta\ta\t" + max + "\t0\t0\t0\n" +
                       "T\tA\ts\ta\tb\t1\t0\t0\t0\n" +
                       "T\tA\ts\ta\tc\t-1\t0\t0\t0\n";
    rejects(p + fills, "overflow");
    // Canonical order, rather than incoming order, controls overflow decisions.
    rejects(p + "T\tA\ts\ta\tc\t-1\t0\t0\t0\nT\tA\ts\ta\tb\t1\t0\t0\t0\nT\tA\ts\ta\ta\t" + max + "\t0\t0\t0\n", "overflow");
    rejects("V\t1\t0\nP\tA\ts\ta\t0\t0\t0\nT\tA\ts\ta\ta\t1\t0\t0\t" + max +
            "\nT\tA\ts\ta\tb\t1\t0\t0\t1\nT\tA\ts\ta\tc\t1\t0\t0\t-1\n", "overflow");
    rejects("V\t1\t0\nP\tA\ts\ta\t" + min + "\t0\t0\nT\tA\ts\ta\tf\t-1\t0\t0\t0\n", "overflow");
    // A per-fill execution/fee net can overflow even if another row offsets it.
    rejects("V\t1\t0\nP\tA\ts\ta\t0\t0\t0\nT\tA\ts\ta\ta\t-1\t" + max +
            "\t0\t-1\nT\tA\ts\ta\tb\t1\t" + max + "\t0\t1\n", "overflow");
    // Signal-only aggregation can overflow although the overall running totals fit.
    rejects("V\t1\t0\nP\tA\ts\ta\t" + max + "\t0\t1\nP\tB\tx\ta\t-1\t0\t1\nP\tC\ts\ta\t1\t0\t1\n", "overflow");
    // Intermediate position+signal overflows even when execution cancels it.
    rejects("V\t1\t0\nP\tA\ts\ta\t1\t0\t1\nT\tA\ts\ta\tf\t" + max + "\t1\t0\t0\n", "overflow");
    has(run("V\t1\t0\nP\tA\ts\ta\t" + min + "\t0\t0\n"), "\"closing_quantity\":" + min);
    has(run("V\t1\t-9223372036854775808\nP\tA\ts\ta\t0\t0\t0\nT\tA\ts\ta\tf\t1\t0\t0\t" + max + "\n"),
        "\"residual\":-1");
}

void permutation_and_conservation() {
    std::mt19937 random(81723);
    for (int trial = 0; trial < 100; ++trial) {
        std::vector<std::string> positions, trades;
        std::int64_t economic = 0;
        for (int i = 0; i < 5; ++i) {
            const auto name = "I" + std::to_string(i);
            const auto opening = static_cast<int>(random() % 201) - 100;
            const auto open_mark = static_cast<int>(random() % 500);
            const auto close = static_cast<int>(random() % 500);
            economic += opening * (close - open_mark);
            positions.push_back("P\t" + name + "\ts\ta\t" + std::to_string(opening) + "\t" + std::to_string(open_mark) + "\t" + std::to_string(close) + "\n");
            for (int j = 0; j < 4; ++j) {
                const auto draw = static_cast<int>(random() % 101) - 50;
                const auto qty = draw == 0 ? 1 : draw;
                const auto price = static_cast<int>(random() % 500);
                const auto reference = static_cast<int>(random() % 500);
                const auto fee = static_cast<int>(random() % 10) - 2;
                economic += qty * (close - price) - fee;
                trades.push_back("T\t" + name + "\ts\ta\tf" + std::to_string(i) + std::to_string(j) + "\t" + std::to_string(qty) + "\t" + std::to_string(price) + "\t" + std::to_string(reference) + "\t" + std::to_string(fee) + "\n");
            }
        }
        const auto build = [&]() {
            std::string input = "V\t1\t" + std::to_string(economic) + "\n";
            for (const auto& p : positions) input += p;
            for (const auto& t : trades) input += t;
            return run(input);
        };
        const auto canonical = build();
        has(canonical, "\"recorded_pnl\":" + std::to_string(economic) + ",\"explained_pnl\":" + std::to_string(economic) + ",\"residual\":0");
        std::shuffle(positions.begin(), positions.end(), random);
        std::shuffle(trades.begin(), trades.end(), random);
        require(build() == canonical, "permutation changed JSON");
    }
}

// Independent bounded-integer oracle: trade economics are valued directly at
// closing versus fill price, rather than derived by summing kernel components.
struct Expected {
    std::int64_t position = 0, signal = 0, execution = 0, fees = 0, economic = 0;
    void include(const Expected& row) {
        position += row.position; signal += row.signal; execution += row.execution;
        fees += row.fees; economic += row.economic;
    }
    std::string json() const {
        return "\"position_pnl\":" + std::to_string(position) +
            ",\"signal_pnl\":" + std::to_string(signal) +
            ",\"execution_pnl\":" + std::to_string(execution) +
            ",\"fees\":" + std::to_string(fees) +
            ",\"net_execution_pnl\":" + std::to_string(execution - fees) +
            ",\"explained_pnl\":" + std::to_string(economic);
    }
};

void independent_details() {
    std::mt19937 random(43671);
    for (int trial = 0; trial < 60; ++trial) {
        std::string positions, fills;
        std::vector<std::string> detail_fragments;
        std::map<std::pair<std::string, std::string>, Expected> signals;
        Expected total;
        for (int i = 0; i < 8; ++i) {
            const auto instrument = "I" + std::to_string(i);
            const auto strategy = "s" + std::to_string(i % 2);
            const auto signal = "g" + std::to_string(i % 3);
            const auto key_tsv = instrument + "\t" + strategy + "\t" + signal;
            const auto key_json = "\"instrument\":\"" + instrument + "\",\"strategy\":\"" + strategy + "\",\"signal\":\"" + signal + "\"";
            const auto opening = static_cast<int>(random() % 201) - 100;
            const auto open_mark = static_cast<int>(random() % 500);
            const auto close = static_cast<int>(random() % 500);
            auto closing = opening;
            Expected position;
            position.position = opening * (close - open_mark);
            position.economic = position.position;
            positions += "P\t" + key_tsv + "\t" + std::to_string(opening) + "\t" + std::to_string(open_mark) + "\t" + std::to_string(close) + "\n";
            for (int j = 0; j < 4; ++j) {
                const auto draw = static_cast<int>(random() % 101) - 50;
                const auto quantity = draw == 0 ? 1 : draw;
                const auto price = static_cast<int>(random() % 500);
                const auto reference = static_cast<int>(random() % 500);
                const auto fee = static_cast<int>(random() % 21) - 10;
                const auto id = "f" + std::to_string(i) + std::to_string(j);
                const Expected fill{0, quantity * (close - reference), quantity * (reference - price), fee,
                                    quantity * (close - price) - fee};
                closing += quantity;
                position.include(fill);
                fills += "T\t" + key_tsv + "\t" + id + "\t" + std::to_string(quantity) + "\t" + std::to_string(price) + "\t" + std::to_string(reference) + "\t" + std::to_string(fee) + "\n";
                detail_fragments.push_back("{" + key_json + ",\"fill_id\":\"" + id + "\",\"quantity\":" + std::to_string(quantity) +
                    ",\"fill_price\":" + std::to_string(price) + ",\"reference_price\":" + std::to_string(reference) + "," + fill.json() + "}");
            }
            detail_fragments.push_back("{" + key_json + ",\"opening_quantity\":" + std::to_string(opening) + ",\"closing_quantity\":" + std::to_string(closing) +
                ",\"opening_mark\":" + std::to_string(open_mark) + ",\"closing_mark\":" + std::to_string(close) + "," + position.json() + "}");
            signals[{strategy, signal}].include(position);
            total.include(position);
        }
        // Include nonzero positive and negative externally observed residuals.
        const auto residual = trial - 30;
        const auto recorded = total.economic + residual;
        const auto result = run("V\t1\t" + std::to_string(recorded) + "\n" + positions + fills);
        has(result, "\"recorded_pnl\":" + std::to_string(recorded) + ",\"explained_pnl\":" + std::to_string(total.economic) +
                    ",\"residual\":" + std::to_string(residual) + ",\"components\":{" + total.json() + "}");
        for (const auto& fragment : detail_fragments) has(result, fragment);
        for (const auto& signal : signals) {
            has(result, "{\"strategy\":\"" + signal.first.first + "\",\"signal\":\"" + signal.first.second + "\"," + signal.second.json() + "}");
        }
    }
    // Changing only reference prices redistributes signal/execution, preserving
    // direct trade economics, fees, closing quantities and residual.
    const auto input = "V\t1\t57\nP\tA\ts\ta\t-2\t100\t90\nT\tA\ts\ta\tf\t3\t80\t";
    const auto first = run(input + std::string("70\t-4\n"));
    const auto second = run(input + std::string("120\t-4\n"));
    for (const auto& result : {first, second}) {
        has(result, "\"explained_pnl\":54,\"residual\":3");
        has(result, "\"opening_quantity\":-2,\"closing_quantity\":1");
    }
    has(first, "\"signal_pnl\":60,\"execution_pnl\":-30");
    has(second, "\"signal_pnl\":-90,\"execution_pnl\":120");
}
}

int main() {
    try {
        golden(); bidirectional_json(); parsing_limits(); economics(); malformed(); boundaries(); input_edges(); intermediate_overflows();
        permutation_and_conservation(); independent_details();
        std::cout << checks << " checks passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "test failure: " << error.what() << '\n';
        return 1;
    }
}
