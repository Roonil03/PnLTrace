#include "pnltrace/attribution.hpp"

#include <exception>
#include <filesystem>
#include <fstream>
#include <iostream>

#ifdef _WIN32
// Preserve the native UTF-16 command line instead of converting paths to the
// current Windows code page through narrow argv.
int wmain(int argc, wchar_t* argv[]) {
#else
int main(int argc, char* argv[]) {
#endif
    if (argc != 2) {
        std::cerr << "usage: pnltrace-kernel <input.tsv>\n";
        return 2;
    }
    try {
        std::ifstream input(std::filesystem::path(argv[1]), std::ios::binary);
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
