#include "pnltrace/attribution.hpp"

#include <exception>
#include <fstream>
#include <iostream>

int main(int argc, char* argv[]) {
    if (argc != 2) {
        std::cerr << "usage: pnltrace-kernel <input.tsv>\n";
        return 2;
    }
    try {
        std::ifstream input(argv[1], std::ios::binary);
        if (!input) {
            std::cerr << "error: cannot open input file\n";
            return 1;
        }
        const auto result = pnltrace::attribute(input);
        std::cout << result << '\n' << std::flush;
        return std::cout ? 0 : 1;
    } catch (const std::exception& error) {
        std::cerr << "error: " << error.what() << '\n';
        return 1;
    }
}
