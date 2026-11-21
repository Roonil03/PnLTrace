#include "pnltrace/attribution.hpp"

#include <algorithm>
#include <cstdint>
#include <iostream>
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
}

int main() {
    try {
        golden(); economics(); malformed(); boundaries(); permutation_and_conservation();
        std::cout << checks << " checks passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "test failure: " << error.what() << '\n';
        return 1;
    }
}
