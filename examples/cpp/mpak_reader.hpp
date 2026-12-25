// mpak_reader.hpp — single-header C++ reader for the .mpak format.
//
// Reads files written by the MoonBit implementation (format v1 and v2):
//   header | nodes | strings | [index] | blob   (all little-endian)
// v2 may persist a sorted path index (flags bit1) and store the blob as
// u32 raw_length + zlib stream (flags bit0). CRC32 covers the body (v1)
// or header[0..28] + body (v2).
//
// The parser mirrors the MoonBit hardening: every offset/count is range
// checked with 64-bit arithmetic, the tree shape (single parent, all
// reachable, depth cap, no duplicate siblings), payload ranges, string
// table and persisted index consistency are validated. Any corruption
// throws std::runtime_error; nothing reads out of bounds.
//
// Dependency: zlib (-lz) for compressed blobs. Uncompressed files still
// link against it; define MPAK_NO_ZLIB to drop the dependency, in which
// case compressed files are rejected with an error.
#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>
#include <optional>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#ifndef MPAK_NO_ZLIB
#include <zlib.h>
#endif

namespace mpak {

inline constexpr int kMaxDepth = 512;
inline constexpr int64_t kMaxNodes = 1000000;
inline constexpr int64_t kMaxBlobBytes = 268435456;  // 256 MiB
inline constexpr int64_t kMaxNameBytes = 1024;
inline constexpr int64_t kMaxPathBytes = 65536;

enum class Type { None, Integer, Real, Str, Vector, Bitmap, Audio };

struct Value {
  Type type = Type::None;
  int64_t integer = 0;
  double real = 0.0;
  std::string str;
  int32_t vec_x = 0;
  int32_t vec_y = 0;
  std::vector<uint8_t> bytes;  // bitmap / audio payload
};

namespace detail {

[[noreturn]] inline void fail(const std::string& msg) {
  throw std::runtime_error("invalid mpak: " + msg);
}

inline uint16_t read_u16(const uint8_t* p) {
  return static_cast<uint16_t>(p[0] | (p[1] << 8));
}

inline uint32_t read_u32(const uint8_t* p) {
  return static_cast<uint32_t>(p[0]) |
         (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

inline int64_t read_i64(const uint8_t* p) {
  uint64_t v = 0;
  for (int i = 0; i < 8; ++i) v |= static_cast<uint64_t>(p[i]) << (i * 8);
  int64_t out;
  std::memcpy(&out, &v, sizeof(out));
  return out;
}

inline uint32_t crc32(const uint8_t* data, size_t len, uint32_t crc = 0) {
  static const std::array<uint32_t, 256> table = [] {
    std::array<uint32_t, 256> t{};
    for (uint32_t i = 0; i < 256; ++i) {
      uint32_t c = i;
      for (int k = 0; k < 8; ++k)
        c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
      t[i] = c;
    }
    return t;
  }();
  crc ^= 0xFFFFFFFFu;
  for (size_t i = 0; i < len; ++i)
    crc = table[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
  return crc ^ 0xFFFFFFFFu;
}

inline bool valid_utf8(const uint8_t* p, size_t len) {
  size_t i = 0;
  while (i < len) {
    uint8_t c = p[i];
    if (c < 0x80) {
      ++i;
      continue;
    }
    int extra;
    uint32_t cp;
    if ((c & 0xE0) == 0xC0) { extra = 1; cp = c & 0x1F; if (cp < 2) return false; }
    else if ((c & 0xF0) == 0xE0) { extra = 2; cp = c & 0x0F; }
    else if ((c & 0xF8) == 0xF0) { extra = 3; cp = c & 0x07; }
    else return false;
    if (i + extra >= len) return false;
    for (int k = 1; k <= extra; ++k) {
      uint8_t cc = p[i + k];
      if ((cc & 0xC0) != 0x80) return false;
      cp = (cp << 6) | (cc & 0x3F);
    }
    if (extra == 2 && cp < 0x800) return false;
    if (extra == 3 && (cp < 0x10000 || cp > 0x10FFFF)) return false;
    if (cp >= 0xD800 && cp <= 0xDFFF) return false;
    i += extra + 1;
  }
  return true;
}

inline void validate_name(const std::string& name) {
  if (name.empty()) fail("empty node name");
  if (static_cast<int64_t>(name.size()) > kMaxNameBytes)
    fail("node name too long");
  if (name.find('/') != std::string::npos ||
      name.find('\0') != std::string::npos)
    fail("node name contains '/' or NUL");
}

}  // namespace detail

class Archive {
 public:
  // Parse and fully validate an .mpak image. Throws std::runtime_error.
  static Archive parse(const std::vector<uint8_t>& data) {
    using namespace detail;
    constexpr size_t kHeader = 32;
    if (data.size() < kHeader) fail("file truncated");
    if (std::memcmp(data.data(), "MPAK", 4) != 0) fail("bad magic");
    const uint16_t version = read_u16(&data[4]);
    if (version != 1 && version != 2)
      fail("unsupported version " + std::to_string(version));
    const uint16_t flags = read_u16(&data[6]);
    if (version == 1 && flags != 0) fail("v1 flags must be 0");
    if (version == 2 && (flags | 1 | 2) != 3) fail("unknown flags");
    const bool compressed = (flags & 1) != 0;
    const bool persisted_index = (flags & 2) != 0;
    const int64_t node_count = read_u32(&data[8]);
    const int64_t string_count = read_u32(&data[12]);
    const int64_t nodes_off = read_u32(&data[16]);
    const int64_t strings_off = read_u32(&data[20]);
    const int64_t blob_off = read_u32(&data[24]);
    const uint32_t stored_crc = read_u32(&data[28]);
    if (node_count <= 0 || node_count > kMaxNodes)
      fail("node count out of range");
    if (string_count <= 0 || string_count > node_count)
      fail("string count out of range");
    if (nodes_off != static_cast<int64_t>(kHeader))
      fail("nodes offset must be 32");
    if (strings_off != static_cast<int64_t>(kHeader) + node_count * 24)
      fail("strings offset inconsistent with node count");
    const int64_t index_off = strings_off + string_count * 8;
    const int64_t index_bytes = persisted_index ? node_count * 12 : 0;
    if (blob_off != index_off + index_bytes)
      fail("blob offset inconsistent with sections");
    if (blob_off > static_cast<int64_t>(data.size())) fail("file truncated");
    uint32_t actual_crc;
    if (version == 2) {
      std::vector<uint8_t> covered;
      covered.reserve(28 + data.size() - kHeader);
      covered.insert(covered.end(), data.begin(), data.begin() + 28);
      covered.insert(covered.end(), data.begin() + kHeader, data.end());
      actual_crc = crc32(covered.data(), covered.size());
    } else {
      actual_crc = crc32(data.data() + kHeader, data.size() - kHeader);
    }
    if (actual_crc != stored_crc) fail("crc mismatch (file corrupted)");

    Archive ar;
    ar.version_ = version;
    ar.compressed_ = compressed;
    ar.persisted_index_ = persisted_index;

    // Blob (decompress with an explicit raw-length cap).
    const size_t stored_len = data.size() - static_cast<size_t>(blob_off);
    if (compressed) {
      if (stored_len < 4) fail("compressed blob too short");
      const int64_t raw_len = read_u32(&data[blob_off]);
      if (raw_len < 0 || raw_len > kMaxBlobBytes)
        fail("decompressed blob size out of range");
#ifdef MPAK_NO_ZLIB
      fail("compressed blob but built with MPAK_NO_ZLIB");
#else
      ar.blob_.resize(static_cast<size_t>(raw_len));
      uLongf dest_len = static_cast<uLongf>(raw_len);
      const int rc = uncompress(
          ar.blob_.data(), &dest_len, &data[blob_off + 4],
          static_cast<uLong>(stored_len - 4));
      if (rc != Z_OK || dest_len != static_cast<uLongf>(raw_len))
        fail("blob decompress failed");
#endif
    } else {
      if (static_cast<int64_t>(stored_len) > kMaxBlobBytes)
        fail("blob too large");
      ar.blob_.assign(data.begin() + blob_off, data.end());
    }
    const int64_t blob_len = static_cast<int64_t>(ar.blob_.size());

    // String table.
    std::vector<std::string> strings;
    std::unordered_set<std::string> seen_strings;
    for (int64_t i = 0; i < string_count; ++i) {
      const uint8_t* rec = &data[strings_off + i * 8];
      const int64_t off = read_u32(rec);
      const int64_t len = read_u32(rec + 4);
      if (off < 0 || len <= 0 || len > kMaxNameBytes || off + len > blob_len)
        fail("string ref out of blob");
      if (!valid_utf8(&ar.blob_[off], static_cast<size_t>(len)))
        fail("bad utf8 in string table");
      std::string name(reinterpret_cast<const char*>(&ar.blob_[off]),
                       static_cast<size_t>(len));
      validate_name(name);
      if (!seen_strings.insert(name).second)
        fail("duplicate string table entry");
      strings.push_back(std::move(name));
    }

    // Node records.
    ar.nodes_.reserve(static_cast<size_t>(node_count));
    for (int64_t i = 0; i < node_count; ++i) {
      const uint8_t* rec = &data[nodes_off + i * 24];
      Node node;
      const int64_t name_id = read_u32(rec);
      if (name_id < 0 || name_id >= string_count)
        fail("name id out of range");
      node.name = strings[static_cast<size_t>(name_id)];
      node.tag = rec[4];
      if (node.tag > 6) fail("unknown node type tag");
      if (rec[5] != 0) fail("reserved byte must be 0");
      node.child_count = read_u16(rec + 6);
      node.first_child = read_u32(rec + 8);
      node.blob_off = read_u32(rec + 12);
      node.payload = read_i64(rec + 16);
      if (node.child_count == 0) {
        if (node.first_child != 0) fail("leaf node first_child must be 0");
      } else {
        if (node.first_child <= i ||
            static_cast<int64_t>(node.first_child) + node.child_count >
                node_count)
          fail("child range out of bounds");
      }
      if (node.tag == 3 || node.tag == 5 || node.tag == 6) {
        if (node.blob_off < 0 || node.payload < 0 ||
            node.payload > blob_len ||
            static_cast<int64_t>(node.blob_off) + node.payload > blob_len)
          fail("payload range out of blob");
        if (node.tag == 3 &&
            !valid_utf8(&ar.blob_[node.blob_off],
                        static_cast<size_t>(node.payload)))
          fail("bad utf8 in string payload");
      } else if (node.blob_off != 0) {
        fail("blob offset must be 0 for scalar node");
      }
      ar.nodes_.push_back(std::move(node));
    }

    // Tree shape: single parent, all reachable, depth cap, sibling names.
    {
      std::vector<int> parent_count(static_cast<size_t>(node_count), 0);
      std::vector<int> depths(static_cast<size_t>(node_count), 0);
      std::vector<int64_t> stack{0};
      int64_t visited = 0;
      while (!stack.empty()) {
        const int64_t idx = stack.back();
        stack.pop_back();
        ++visited;
        const Node& node = ar.nodes_[static_cast<size_t>(idx)];
        if (node.child_count > 1) {
          std::unordered_set<std::string> seen;
          for (int k = 0; k < node.child_count; ++k) {
            const std::string& child_name =
                ar.nodes_[node.first_child + k].name;
            if (!seen.insert(child_name).second)
              fail("duplicate sibling name");
          }
        }
        for (int k = 0; k < node.child_count; ++k) {
          const int64_t child = node.first_child + k;
          if (++parent_count[static_cast<size_t>(child)] > 1)
            fail("node has multiple parents");
          depths[static_cast<size_t>(child)] =
              depths[static_cast<size_t>(idx)] + 1;
          if (depths[static_cast<size_t>(child)] > kMaxDepth)
            fail("tree deeper than max depth");
          stack.push_back(child);
        }
      }
      if (visited != node_count || parent_count[0] != 0)
        fail("unreachable nodes in archive");
    }

    // Path index: validate the persisted one, or build it.
    if (persisted_index) {
      std::vector<bool> seen_node(static_cast<size_t>(node_count), false);
      std::unordered_map<std::string, int64_t> path_to_node;
      std::optional<std::string> prev;
      for (int64_t i = 0; i < node_count; ++i) {
        const uint8_t* rec = &data[index_off + i * 12];
        const int64_t off = read_u32(rec);
        const int64_t len = read_u32(rec + 4);
        const int64_t node_idx = read_u32(rec + 8);
        if (node_idx < 0 || node_idx >= node_count)
          fail("index node out of range");
        if (seen_node[static_cast<size_t>(node_idx)])
          fail("index node repeated");
        seen_node[static_cast<size_t>(node_idx)] = true;
        if (off < 0 || len < 0 || len > kMaxPathBytes ||
            off + len > blob_len)
          fail("index path out of blob");
        if (!valid_utf8(&ar.blob_[off], static_cast<size_t>(len)))
          fail("bad utf8 in index path");
        std::string path(reinterpret_cast<const char*>(&ar.blob_[off]),
                         static_cast<size_t>(len));
        if (prev && !(*prev < path)) fail("index not strictly sorted");
        prev = path;
        path_to_node[path] = node_idx;
        ar.index_.emplace_back(std::move(path), node_idx);
      }
      auto root = path_to_node.find("");
      if (root == path_to_node.end() || root->second != 0)
        fail("index root entry must map \"\" to node 0");
      for (const auto& [path, node_idx] : ar.index_) {
        if (path.empty()) continue;
        const size_t slash = path.rfind('/');
        const std::string leaf =
            slash == std::string::npos ? path : path.substr(slash + 1);
        if (leaf != ar.nodes_[static_cast<size_t>(node_idx)].name)
          fail("index path leaf mismatch");
        const std::string parent_path =
            slash == std::string::npos ? "" : path.substr(0, slash);
        auto parent = path_to_node.find(parent_path);
        if (parent == path_to_node.end())
          fail("index parent path missing");
        const Node& p = ar.nodes_[static_cast<size_t>(parent->second)];
        if (node_idx < p.first_child ||
            node_idx >= static_cast<int64_t>(p.first_child) + p.child_count)
          fail("index parent mismatch");
      }
    } else {
      std::vector<std::pair<int64_t, std::string>> work{{0, ""}};
      while (!work.empty()) {
        auto [idx, path] = std::move(work.back());
        work.pop_back();
        ar.index_.emplace_back(path, idx);
        const Node& node = ar.nodes_[static_cast<size_t>(idx)];
        for (int k = node.child_count - 1; k >= 0; --k) {
          const int64_t child = node.first_child + k;
          std::string child_path =
              path.empty() ? ar.nodes_[static_cast<size_t>(child)].name
                           : path + "/" +
                                 ar.nodes_[static_cast<size_t>(child)].name;
          if (static_cast<int64_t>(child_path.size()) > kMaxPathBytes)
            fail("path too long");
          work.emplace_back(child, std::move(child_path));
        }
      }
      std::sort(ar.index_.begin(), ar.index_.end(),
                [](const auto& a, const auto& b) { return a.first < b.first; });
    }
    return ar;
  }

  std::optional<Value> get(const std::string& path) const {
    const auto it = std::lower_bound(
        index_.begin(), index_.end(), path,
        [](const std::pair<std::string, int64_t>& e, const std::string& p) {
          return e.first < p;
        });
    if (it == index_.end() || it->first != path) return std::nullopt;
    return value_of(nodes_[static_cast<size_t>(it->second)]);
  }

  std::vector<std::string> paths() const {
    std::vector<std::string> out;
    out.reserve(index_.size());
    for (const auto& e : index_) out.push_back(e.first);
    return out;
  }

  int64_t node_count() const { return static_cast<int64_t>(nodes_.size()); }
  int version() const { return version_; }
  bool is_compressed() const { return compressed_; }
  bool has_persisted_index() const { return persisted_index_; }

 private:
  struct Node {
    std::string name;
    int tag = 0;
    int child_count = 0;
    int64_t first_child = 0;
    int64_t blob_off = 0;
    int64_t payload = 0;
  };

  Value value_of(const Node& node) const {
    Value v;
    switch (node.tag) {
      case 1:
        v.type = Type::Integer;
        v.integer = node.payload;
        break;
      case 2: {
        v.type = Type::Real;
        std::memcpy(&v.real, &node.payload, sizeof(v.real));
        break;
      }
      case 3:
        v.type = Type::Str;
        v.str.assign(reinterpret_cast<const char*>(&blob_[node.blob_off]),
                     static_cast<size_t>(node.payload));
        break;
      case 4:
        v.type = Type::Vector;
        v.vec_x = static_cast<int32_t>(node.payload & 0xFFFFFFFFLL);
        v.vec_y = static_cast<int32_t>(node.payload >> 32);
        break;
      case 5:
      case 6:
        v.type = node.tag == 5 ? Type::Bitmap : Type::Audio;
        v.bytes.assign(blob_.begin() + node.blob_off,
                       blob_.begin() + node.blob_off + node.payload);
        break;
      default:
        v.type = Type::None;
        break;
    }
    return v;
  }

  std::vector<Node> nodes_;
  std::vector<uint8_t> blob_;
  std::vector<std::pair<std::string, int64_t>> index_;
  int version_ = 0;
  bool compressed_ = false;
  bool persisted_index_ = false;
};

}  // namespace mpak
