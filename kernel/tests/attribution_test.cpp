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

void version_two_execution() {
    const std::string header = "V\t2\t25\tUSD\t1100\t1150\n";
    const std::vector<std::string> rows = {
        "T\tA\ts\ta\tbuy\t2\t107\t100\t3\t1000\t1040\t1100\n",
        "P\tB\ts\ta\t0\t0\t50\n",
        "Q\tA\tz\t900\t99\ttape\n",
        "Q\tA\t" u8"\u00e9" "\t900\t100\tfeed\"\\\n",
        "T\tB\ts\ta\tmismatch\t-3\t55\t60\t-2\t1000\t1050\t1100\n",
        "Q\tA\tarrive\t1010\t103\ttape\n",
        "Q\tA\tfuture\t1041\t900\ttape\n",
        "Q\tA\tatfill\t1100\t999\ttape\n",
        "Q\tA\tfirst\t1101\t108\ttape\n",
        "Q\tA\tthousand\t2000\t104\ttape\n",
        "Q\tA\tstale\t5999\t150\ttape\n",
        "Q\tA\ttoo-late\t6101\t150\ttape\n",
        "Q\tB\twrong\t1000\t62\ttape\n",
        "Q\tB\tfutureB\t1051\t63\ttape\n",
        "Q\tB\tb100\t1190\t49\ttape\n",
        "Q\tB\tb1000\t2000\t57\ttape\n",
        "Q\tB\tb5000\t6000\t55\ttape\n",
        "P\tA\ts\ta\t0\t0\t110\n",
        "P\tC\ts\ta\t0\t0\t10\n",
        "T\tC\ts\ta\tstale\t1\t9\t10\t0\t1000\t1010\t1100\n",
        "Q\tC\told\t899\t50\ttape\n",
        "Q\tC\tfill-equal\t1100\t300\ttape\n",
        "P\tD\ts\ta\t0\t0\t125\n",
        "T\tD\ts\ta\tsell\t-5\t125\t130\t0\t1000\t1010\t1100\n",
        "Q\tD\td-dec\t1000\t130\ttape\n",
        "Q\tD\td-arr\t1010\t127\ttape\n"
    };
    const auto execute = [&](const std::vector<std::string>& records) {
        auto input = header;
        for (const auto& row : records) input += row;
        return run(input);
    };
    const auto result = execute(rows);
    has(result, R"("calculation_version":"2","currency":"USD","reporting_period":{"start_ms":1100,"end_ms":1150},"recorded_pnl":25,"explained_pnl":21,"residual":4)");
    has(result, R"("components":{"position_pnl":0,"signal_pnl":75,"execution_pnl":-53,"fees":1,"net_execution_pnl":-54,"explained_pnl":21})");
    has(result, R"("decision_ms":1000,"arrival_ms":1040,"fill_ms":1100,"decision_quote":{"status":"ok","quote":{"quote_id":")"
                u8"\u00e9" R"(","time_ms":900,"price":100,"source":"feed\"\\"}},)"
                R"("arrival_quote":{"status":"ok","quote":{"quote_id":"arrive","time_ms":1010,"price":103,"source":"tape"}},)"
                R"("decision_to_arrival_pnl":-6,"arrival_to_fill_pnl":-8,"unattributed_execution_pnl":0,"markouts":{)"
                R"("100":{"status":"ok","quote":{"quote_id":"first","time_ms":1101,"price":108,"source":"tape"},"pnl":2},)"
                R"("1000":{"status":"ok","quote":{"quote_id":"thousand","time_ms":2000,"price":104,"source":"tape"},"pnl":-6},)"
                R"("5000":{"status":"stale","quote":{"quote_id":"stale","time_ms":5999,"price":150,"source":"tape"},"pnl":null}})");
    has(result, R"("decision_quote":{"status":"mismatch","quote":{"quote_id":"wrong","time_ms":1000,"price":62,"source":"tape"}},)"
                R"("arrival_quote":{"status":"ok","quote":{"quote_id":"wrong","time_ms":1000,"price":62,"source":"tape"}},)"
                R"("decision_to_arrival_pnl":null,"arrival_to_fill_pnl":null,"unattributed_execution_pnl":-15,"markouts":{)"
                R"("100":{"status":"ok","quote":{"quote_id":"b100","time_ms":1190,"price":49,"source":"tape"},"pnl":18},)"
                R"("1000":{"status":"ok","quote":{"quote_id":"b1000","time_ms":2000,"price":57,"source":"tape"},"pnl":-6},)"
                R"("5000":{"status":"ok","quote":{"quote_id":"b5000","time_ms":6000,"price":55,"source":"tape"},"pnl":0}})");
    has(result, R"("decision_quote":{"status":"stale","quote":{"quote_id":"old","time_ms":899,"price":50,"source":"tape"}},)"
                R"("arrival_quote":{"status":"stale","quote":{"quote_id":"old","time_ms":899,"price":50,"source":"tape"}},)"
                R"("decision_to_arrival_pnl":null,"arrival_to_fill_pnl":null,"unattributed_execution_pnl":1,"markouts":{)"
                R"("100":{"status":"missing","quote":null,"pnl":null},"1000":{"status":"missing","quote":null,"pnl":null},"5000":{"status":"missing","quote":null,"pnl":null}})");
    has(result, R"("decision_to_arrival_pnl":-15,"arrival_to_fill_pnl":-10,"unattributed_execution_pnl":0)");
    has(result, R"("execution_attribution":{"decision_to_arrival_pnl":-21,"arrival_to_fill_pnl":-18,"unattributed_execution_pnl":-14,"covered_quantity":7,"uncovered_quantity":4},)"
                R"("markouts":{"100":{"pnl":20,"covered_quantity":5,"missing_quantity":6,"stale_quantity":0},)"
                R"("1000":{"pnl":-12,"covered_quantity":5,"missing_quantity":6,"stale_quantity":0},)"
                R"("5000":{"pnl":0,"covered_quantity":3,"missing_quantity":6,"stale_quantity":2}})");

    auto permuted = rows;
    std::mt19937 random(7235);
    for (int i = 0; i < 30; ++i) {
        std::shuffle(permuted.begin(), permuted.end(), random);
        require(execute(permuted) == result, "v2 row permutation changed JSON");
    }
    const auto missing = run(header + "P\tA\ts\ta\t0\t0\t10\nT\tA\ts\ta\tf\t1\t9\t10\t0\t900\t1050\t1100\n"
                             "Q\tB\tother\t900\t10\ttape\nQ\tA\tarrival\t950\t10\ttape\n");
    has(missing, R"("decision_quote":{"status":"missing","quote":null},"arrival_quote":{"status":"ok","quote":{"quote_id":"arrival","time_ms":950,"price":10,"source":"tape"}})");
    has(missing, R"("100":{"pnl":0,"covered_quantity":0,"missing_quantity":1,"stale_quantity":0})");
    const auto stale_arrival = run(header + "P\tA\ts\ta\t0\t0\t10\nT\tA\ts\ta\tf\t1\t9\t10\t0\t900\t1001\t1100\n"
                                   "Q\tA\tdecision\t900\t10\ttape\n");
    has(stale_arrival, R"("decision_quote":{"status":"ok","quote":{"quote_id":"decision","time_ms":900,"price":10,"source":"tape"}},)"
                       R"("arrival_quote":{"status":"stale","quote":{"quote_id":"decision","time_ms":900,"price":10,"source":"tape"}},)"
                       R"("decision_to_arrival_pnl":null,"arrival_to_fill_pnl":null,"unattributed_execution_pnl":1)");
}

void version_two_validation() {
    const std::string header = "V\t2\t0\tUSD\t1000\t1101\n";
    const std::string p = "P\tA\ts\ta\t0\t0\t0\n";
    const std::string t = "T\tA\ts\ta\tf\t1\t0\t0\t0\t";
    for (const auto& currency : {"usd", "US", "USDD", "US1", " USD", "U\xe2\x82\xac"}) {
        rejects("V\t2\t0\t" + std::string(currency) + "\t0\t1\n", "currency");
    }
    for (const auto& period : {"-1\t1", "0\t0", "1\t0", "0\t-1"})
        rejects("V\t2\t0\tUSD\t" + std::string(period) + "\n", "reporting period");
    rejects("V\t2\t0\tUSD\t0\t9223372036854775808\n", "integer");
    rejects(header + t + "1000\t1000\t1000\n", "no matching position");
    rejects(header + p + t + "0\t0\n", "12 fields");
    for (const auto& times : {"-1\t0\t1000", "1\t0\t1000", "0\t1001\t1000"})
        rejects(header + p + t + times + "\n", "decision_ms <= arrival_ms <= fill_ms");
    for (const auto& times : {"0\t0\t999", "0\t0\t1101"})
        rejects(header + p + t + times + "\n", "outside the reporting period");
    rejects(header + p + t + "0\t0\t1.0\n", "integer");
    rejects(header + "Q\tA\tq\t-1\t0\ttape\n", "time_ms must be nonnegative");
    rejects(header + "Q\tA\tq\t0\t-1\ttape\n", "price must be nonnegative");
    rejects(header + "Q\tA\tq\tx\t0\ttape\n", "integer");
    rejects(header + "Q\tA\tq\t0\t0\n", "6 fields");
    rejects(header + "Q\tA\tq\t0\t0\ttape\textra\n", "field count");
    rejects(header + "Q\tA\tq\t0\t0\ttape\nQ\tB\tq\t1\t0\tother\n", "duplicate quote_id");
    rejects(header + "Q\tA\t\xc0\xaf\t0\t0\ttape\n", "UTF-8");
    rejects(header + "Q\tA\tq\t0\t0\t\xb0\n", "UTF-8");
    rejects(header + "Q\tA\tq\t0\t0\t\n", "empty identifier");
    rejects("V\t1\t0\nQ\tA\tq\t0\t0\ttape\n", "unknown record type");
    has(run(header + p + t + "+0\t-00\t+001000\n"), R"("decision_ms":0,"arrival_ms":0,"fill_ms":1000)");
    has(run(header + "Q\tA\tq\t0\t0\tfeed" u8"\u202e" "\n" + p + t + "0\t0\t1000\n"),
        R"("source":"feed\u202e")");

    std::string many_quotes = header;
    for (std::size_t i = 0; i < pnltrace::max_rows; ++i)
        many_quotes += "Q\tA\tq" + std::to_string(i) + "\t0\t0\ttape\n";
    has(run(many_quotes), R"("fills":[],"execution_attribution":{"decision_to_arrival_pnl":0,"arrival_to_fill_pnl":0,"unattributed_execution_pnl":0,"covered_quantity":0,"uncovered_quantity":0})");
    rejects(many_quotes + p, "row count limit");

    std::string sized = header;
    for (std::size_t i = 0; sized.size() < pnltrace::max_input_bytes; ++i) {
        const auto size = std::min(pnltrace::max_record_bytes + 1, pnltrace::max_input_bytes - sized.size());
        const auto prefix = "Q\tA\tq" + std::to_string(i) + "\t";
        sized += prefix + std::string(size - prefix.size() - 5, '0') + "\t0\tx\n";
    }
    require(sized.size() == pnltrace::max_input_bytes, "incorrect v2 byte-limit fixture");
    has(run(sized), R"("explained_pnl":0)");
    sized.insert(sized.size() - 5, "0");
    rejects(sized, "input byte limit");
}

void version_two_arithmetic() {
    const std::string p = "P\tA\ts\ta\t0\t0\t0\n";
    const std::string header = "V\t2\t0\tUSD\t0\t200\n";
    const std::string high = "9223372036854775807", low = "-9223372036854775808";
    const std::string times = "\t100\t101\t102\n";
    const std::string close_high = "P\tA\ts\ta\t0\t0\t" + high + "\n";
    const std::string split_quotes = "Q\tA\tdecision\t100\t" + high + "\ttape\nQ\tA\tarrival\t101\t0\ttape\n";
    const auto high_reference = [&](const std::string& id, const std::string& quantity) {
        return "T\tA\ts\ta\t" + id + "\t" + quantity + "\t" + high + "\t" + high + "\t0" + times;
    };
    // The unsplit legacy leg is zero. The two quote-backed legs can overflow separately.
    rejects(header + close_high + split_quotes + high_reference("a", "2"), "overflow in multiplication");
    rejects(header + close_high + split_quotes + high_reference("a", "1") + high_reference("b", "1"), "overflow in addition");
    rejects(header + p + "T\tA\ts\ta\tf\t" + low + "\t0\t0\t0" + times, "overflow in subtraction");
    has(run("V\t1\t0\n" + p + "T\tA\ts\ta\tf\t" + low + "\t0\t0\t0\n"), "\"closing_quantity\":" + low);
    rejects(header + p + "T\tA\ts\ta\ta\t" + high + "\t0\t0\t0" + times +
            "T\tA\ts\ta\tb\t-1\t0\t0\t0" + times, "overflow in addition");
    rejects(header + p + "T\tA\ts\ta\tf\t2\t0\t0\t0" + times +
            "Q\tA\tlarge\t202\t" + high + "\ttape\n", "overflow in multiplication");
    rejects(header + p + "P\tB\ts\ta\t0\t0\t0\nT\tA\ts\ta\ta\t1\t0\t0\t0" + times +
            "T\tB\ts\ta\tb\t1\t0\t0\t0" + times + "Q\tA\tlarge\t202\t" + high +
            "\ttape\nQ\tB\tlast\t202\t1\ttape\n", "overflow in addition");
    // Markout coverage can overflow even with separate, representable execution buckets.
    rejects(header + p + "P\tB\ts\ta\t0\t0\t0\nT\tA\ts\ta\ta\t" + high + "\t0\t0\t0" + times +
            "T\tB\ts\ta\tb\t1\t0\t0\t0" + times + "Q\tA\tcovered\t100\t0\ttape\n"
            "Q\tA\tma\t202\t0\ttape\nQ\tB\tmb\t202\t0\ttape\n", "overflow in addition");

    const auto extreme = "V\t2\t0\tUSD\t0\t" + high + "\n" + p;
    rejects(extreme + "T\tA\ts\ta\tf\t1\t0\t0\t0\t0\t0\t9223372036854770808\n", "too large");
    const auto result = run(extreme + "T\tA\ts\ta\tf\t1\t0\t0\t0\t0\t0\t9223372036854770807\n"
                            "Q\tA\tlast\t" + high + "\t1\ttape\n");
    has(result, R"("5000":{"status":"ok","quote":{"quote_id":"last","time_ms":9223372036854775807,"price":1,"source":"tape"},"pnl":1})");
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
        version_two_execution(); version_two_validation(); version_two_arithmetic();
        std::cout << checks << " checks passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "test failure: " << error.what() << '\n';
        return 1;
    }
}
