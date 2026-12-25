// mpak C++ reader example: verify a .mpak file and read values by path.
//
// Build:  g++ -std=c++17 -O2 -Wall -Wextra main.cpp -lz -o mpak_cpp_example
// Usage:  ./mpak_cpp_example <file.mpak> [path ...]
// With no paths, lists every path. Exit code 0 on success, 1 on error.
#include <cstdio>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#include "mpak_reader.hpp"

namespace {

std::string hex_encode(const std::vector<uint8_t>& data) {
  static const char* digits = "0123456789abcdef";
  std::string out;
  for (uint8_t b : data) {
    out += digits[b >> 4];
    out += digits[b & 0xF];
  }
  return out;
}

// Mirrors the MoonBit CLI `format_value` output.
std::string format_value(const mpak::Value& v) {
  switch (v.type) {
    case mpak::Type::None:
      return "(none)";
    case mpak::Type::Integer:
      return std::to_string(v.integer);
    case mpak::Type::Real: {
      std::ostringstream oss;
      oss << v.real;
      return oss.str();
    }
    case mpak::Type::Str:
      return v.str;
    case mpak::Type::Vector:
      return "(" + std::to_string(v.vec_x) + ", " +
             std::to_string(v.vec_y) + ")";
    case mpak::Type::Bitmap:
      return "bitmap " + std::to_string(v.bytes.size()) + " bytes: " +
             hex_encode(v.bytes);
    case mpak::Type::Audio:
      return "audio " + std::to_string(v.bytes.size()) + " bytes: " +
             hex_encode(v.bytes);
  }
  return "(none)";
}

}  // namespace

int main(int argc, char** argv) {
  if (argc < 2) {
    std::cerr << "usage: " << argv[0] << " <file.mpak> [path ...]\n";
    return 1;
  }
  std::ifstream in(argv[1], std::ios::binary);
  if (!in) {
    std::cerr << "error: cannot read " << argv[1] << "\n";
    return 1;
  }
  std::vector<uint8_t> data((std::istreambuf_iterator<char>(in)),
                            std::istreambuf_iterator<char>());
  try {
    const mpak::Archive archive = mpak::Archive::parse(data);
    std::cout << "ok: " << argv[1] << " (v" << archive.version() << ", "
              << archive.node_count() << " nodes, "
              << (archive.is_compressed() ? "zlib" : "stored") << ", "
              << (archive.has_persisted_index() ? "persisted index"
                                                : "built index")
              << ", crc verified)\n";
    if (argc == 2) {
      for (const std::string& path : archive.paths()) {
        if (!path.empty()) std::cout << path << "\n";
      }
      return 0;
    }
    for (int i = 2; i < argc; ++i) {
      const auto value = archive.get(argv[i]);
      if (!value) {
        std::cerr << "error: path not found: " << argv[i] << "\n";
        return 1;
      }
      std::cout << argv[i] << " = " << format_value(*value) << "\n";
    }
    return 0;
  } catch (const std::exception& e) {
    std::cerr << "error: " << e.what() << "\n";
    return 1;
  }
}
