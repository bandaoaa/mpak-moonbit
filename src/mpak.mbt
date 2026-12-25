/// MPAK: 面向游戏资源树的二进制打包格式（MoonBit 实现）。
///
/// 节点类型与客户端 `nl::node::type` 一一对应：
/// none / integer / real / string / vector / bitmap / audio。
/// 运行时按路径（如 `info/effect/path`）读取，查找走二分搜索；
/// 整包带 CRC32，损坏字节可检出。
///
/// 二进制布局（全部小端）：
///   header : magic "MPAK", u16 version, u16 flags,
///            u32 node_count, u32 string_count,
///            u32 nodes_offset, u32 strings_offset, u32 blob_offset,
///            u32 crc32
///   nodes  : node_count 条定长记录，每条 24 字节：
///            u32 name_string_id, u8 type, u8 reserved(0), u16 child_count,
///            u32 first_child_index, u32 blob_offset, i64 payload
///            payload 存 integer / vector 打包值 / real 的 IEEE754 位模式；
///            string/bitmap/audio 时 payload 为 blob 中的字节长度，
///            blob_offset 为其在（解压后）blob 中的起始位置；
///            其余类型 blob_offset 必须为 0。
///   strings: string_count 条 (u32 offset, u32 length)，指向 blob 中的
///            驻留节点名（去重）。
///   index  : 仅 v2 且 flags bit1 置位时存在，紧跟 strings 之后、
///            blob 之前；node_count 条记录，每条 12 字节：
///            u32 path_blob_offset, u32 path_length, u32 node_index。
///            路径字节存放在（解压后）blob 中，记录按路径严格升序，
///            含 root 的空路径 ""。打开时直接使用，不必遍历建索引。
///   blob   : 驻留字符串字节 + string/bitmap/audio 载荷 + 索引路径字节。
///            flags bit0 置位时 blob 段为 u32 原始长度 + zlib 压缩流；
///            未置位时为原始字节。
///
/// 子节点在 nodes 数组中连续存放（广度优先展开），子节点下标恒大于
/// 父节点下标，与客户端遍历节点树的形状一致。
///
/// 版本与兼容：
///   v1：无索引段，flags 必须为 0，blob 未压缩，
///       crc32 覆盖 header 之后全部字节。
///   v2：可带落盘索引与 zlib 压缩 blob，
///       crc32 覆盖 header 前 28 字节 + header 之后全部字节，
///       因此 header 字段被篡改也能检出。
///   本实现可读 v1 与 v2；写出 v2。压缩无收益时自动回退未压缩。
///
/// 解析硬化：parse 对所有偏移/计数做溢出安全（Int64）范围校验，
/// 校验类型标签、保留字节、字符串表、载荷范围、子节点范围、
/// 树形结构（单亲、无环、全可达、深度上限）、同级重名、空名、
/// 含 '/' 的名字、落盘索引与树的一致性；任何损坏输入都以
/// MpakError 报错，不 panic、不越界读。

///|
#derive(Eq, Debug)
pub(all) enum NodeValue {
  None
  Integer(Int64)
  Real(Double)
  Str(String)
  Vector(Int32, Int32)
  Bitmap(Bytes)
  Audio(Bytes)
}

///|
#derive(Eq, Debug)
pub(all) struct Node {
  name : String
  value : NodeValue
  children : Array[Node]
}

///|
pub fn Node::new(name : String, value : NodeValue) -> Node {
  { name, value, children: [], }
}

///|
pub fn Node::dir(name : String, children : Array[Node]) -> Node {
  { name, value: None, children, }
}

///|
#derive(Debug)
pub(all) suberror MpakError {
  BadMagic
  UnsupportedVersion(Int32)
  CrcMismatch
  Truncated
  InvalidData(String)
}

///|
/// 写出的格式版本。parse 同时接受 v1 与 v2。
pub const VERSION : Int32 = 2

///|
/// 节点树最大深度（root 为第 0 层）。超限在打包与解析时均报错，
/// 防止递归展开栈溢出。
pub const MAX_DEPTH : Int32 = 512

///|
/// 单包最大节点数。
pub const MAX_NODES : Int32 = 1000000

///|
/// 解压后 blob 最大字节数（256 MiB），防解压炸弹。
pub const MAX_BLOB_BYTES : Int32 = 268435456

///|
/// 节点名最大 UTF-8 字节数。
pub const MAX_NAME_BYTES : Int32 = 1024

///|
/// 路径最大 UTF-8 字节数。
pub const MAX_PATH_BYTES : Int32 = 65536

///|
const HEADER_SIZE : Int32 = 32

///|
const NODE_RECORD_SIZE : Int32 = 24

///|
const INDEX_RECORD_SIZE : Int32 = 12

///|
const FLAG_COMPRESSED : Int32 = 1

///|
const FLAG_INDEX : Int32 = 2

// ------------------------------------------------------------------ CRC32

///|
/// IEEE CRC32（多项式 0xEDB88320），与 zlib.crc32 一致。
pub fn crc32(data : BytesView) -> UInt32 {
  let mut crc : UInt32 = 0xFFFFFFFFU
  for byte in data {
    crc = crc ^ byte.to_uint()
    for _ in 0..<8 {
      crc = if (crc & 1U) != 0U { (crc >> 1) ^ 0xEDB88320U } else { crc >> 1 }
    }
  }
  crc ^ 0xFFFFFFFFU
}

// ------------------------------------------------------------- 小端读写

///|
fn push_u16(out : Array[Byte], v : Int32) -> Unit {
  out.push((v & 0xFF).to_byte())
  out.push(((v >> 8) & 0xFF).to_byte())
}

///|
fn push_u32(out : Array[Byte], v : Int32) -> Unit {
  for i in 0..<4 {
    out.push(((v >> (i * 8)) & 0xFF).to_byte())
  }
}

///|
fn push_i64(out : Array[Byte], v : Int64) -> Unit {
  for i in 0..<8 {
    out.push(((v >> (i * 8)) & 0xFFL).to_int().to_byte())
  }
}

///|
fn read_u16(data : BytesView, off : Int32) -> Int32 {
  data[off].to_int() | (data[off + 1].to_int() << 8)
}

///|
fn read_u32(data : BytesView, off : Int32) -> Int32 {
  let mut v = 0
  for i in 0..<4 {
    v = v | (data[off + i].to_int() << (i * 8))
  }
  v
}

///|
fn read_i64(data : BytesView, off : Int32) -> Int64 {
  let mut v : Int64 = 0L
  for i in 0..<8 {
    v = v | (data[off + i].to_int().to_int64() << (i * 8))
  }
  v
}

///|
fn type_tag(value : NodeValue) -> Int32 {
  match value {
    None => 0
    Integer(_) => 1
    Real(_) => 2
    Str(_) => 3
    Vector(_, _) => 4
    Bitmap(_) => 5
    Audio(_) => 6
  }
}

///|
/// 节点名合法性：非空、不含路径分隔符 '/' 与 NUL、长度不超限。
/// 打包与解析共用，保证写出的包一定能被读回。
fn validate_name(name : String) -> Unit raise MpakError {
  if name == "" {
    raise InvalidData("empty node name")
  }
  if @utf8.encode(name).length() > MAX_NAME_BYTES {
    raise InvalidData("node name too long")
  }
  for c in name {
    if c == '/' || c.to_int() == 0 {
      raise InvalidData("node name contains '/' or NUL: \{name}")
    }
  }
}

///|
/// 路径的规范排序：UTF-8 字节字典序。
/// 注意 MoonBit String 的 `<` 不是字节字典序，落盘索引与二分查找
/// 必须统一用本比较，否则 C++ 等其他语言读取端会不一致。
fn compare_path_bytes(a : BytesView, b : BytesView) -> Int32 {
  let n = if a.length() < b.length() { a.length() } else { b.length() }
  for i in 0..<n {
    if a[i].to_int() != b[i].to_int() {
      return if a[i].to_int() < b[i].to_int() { -1 } else { 1 }
    }
  }
  if a.length() < b.length() {
    -1
  } else if a.length() > b.length() {
    1
  } else {
    0
  }
}

///|
fn compare_paths(a : String, b : String) -> Int32 {
  compare_path_bytes(@utf8.encode(a), @utf8.encode(b))
}

///|
/// 按规范路径序原地排序索引（预编码路径字节，避免比较时反复编码）。
fn sort_index(index : Array[(String, Int32)]) -> Unit {
  let decorated : Array[(Bytes, String, Int32)] = []
  for (path, idx) in index {
    decorated.push((@utf8.encode(path), path, idx))
  }
  decorated.sort_by(fn(a, b) { compare_path_bytes(a.0, b.0) })
  for i, (_, path, idx) in decorated {
    index[i] = (path, idx)
  }
}

// ------------------------------------------------------------------ 打包

///|
/// 打包选项。默认开启压缩（无收益自动回退）与落盘路径索引。
#derive(Eq, Debug)
pub(all) struct PackOptions {
  compress : Bool
  persist_index : Bool
}

///|
pub fn PackOptions::new(
  compress~ : Bool = true,
  persist_index~ : Bool = true,
) -> PackOptions {
  { compress, persist_index, }
}

///|
pub fn PackOptions::default() -> PackOptions {
  PackOptions::new()
}

///|
/// 把节点树打包成 .mpak 字节（v2）。root 本身是第 0 个节点，
/// 路径以 root 的子节点为起点，如 `info/effect/path`。
/// 树不合法（空名、重名同级、超深、超限）时以 MpakError 报错。
pub fn pack_with(root : Node, options : PackOptions) -> Bytes raise MpakError {
  pack_impl(root, options, VERSION)
}

///|
/// 同 pack_with，使用默认选项；树不合法时 abort。
/// 需要优雅处理非法输入时请用 pack_with。
pub fn pack(root : Node) -> Bytes {
  pack_with(root, PackOptions::default()) catch {
    err => abort("mpak.pack: invalid tree: \{error_message(err)}")
  }
}

///|
/// 写出旧版 v1 格式（无索引、无压缩）。仅供兼容测试与迁移使用。
pub fn pack_legacy_v1(root : Node) -> Bytes raise MpakError {
  pack_impl(root, PackOptions::new(compress=false, persist_index=false), 1)
}

///|
fn pack_impl(
  root : Node,
  options : PackOptions,
  version : Int32,
) -> Bytes raise MpakError {
  // 广度优先展开，子节点连续存放；同时校验名字/深度/同级重名。
  let flat : Array[Node] = [root]
  let depths : Array[Int32] = [0]
  let paths : Array[String] = [""]
  let mut head = 0
  while head < flat.length() {
    let node = flat[head]
    validate_name(node.name)
    if node.children.length() > 65535 {
      raise InvalidData("too many children under \{node.name}")
    }
    if node.children.length() > 1 {
      let seen : Map[String, Bool] = Map([])
      for child in node.children {
        if seen.get(child.name) is Some(_) {
          raise InvalidData(
            "duplicate sibling name \{child.name} under \{node.name}",
          )
        }
        seen[child.name] = true
      }
    }
    for child in node.children {
      let depth = depths[head] + 1
      if depth > MAX_DEPTH {
        raise InvalidData("tree deeper than \{MAX_DEPTH}")
      }
      let path = if paths[head] == "" {
        child.name
      } else {
        paths[head] + "/" + child.name
      }
      if @utf8.encode(path).length() > MAX_PATH_BYTES {
        raise InvalidData("path too long: \{path}")
      }
      flat.push(child)
      depths.push(depth)
      paths.push(path)
      if flat.length() > MAX_NODES {
        raise InvalidData("too many nodes")
      }
    }
    head += 1
  }
  // BFS 顺序下子节点下标由累计子节点数推出。
  let first_child : Array[Int32] = []
  let mut cursor = 1
  for node in flat {
    if node.children.length() == 0 {
      first_child.push(0)
    } else {
      first_child.push(cursor)
      cursor += node.children.length()
    }
  }
  // 名字字符串驻留（intern），顺序确定。
  let strings : Array[String] = []
  let string_ids : Map[String, Int32] = Map([])
  let name_id : Array[Int32] = []
  for node in flat {
    match string_ids.get(node.name) {
      Some(id) => name_id.push(id)
      None => {
        let id = strings.length()
        strings.push(node.name)
        string_ids[node.name] = id
        name_id.push(id)
      }
    }
  }
  // blob：先放驻留字符串，再放载荷，最后（可选）放索引路径。
  let blob : Array[Byte] = []
  let str_refs : Array[(Int32, Int32)] = []
  for s in strings {
    let raw = @utf8.encode(s)
    str_refs.push((blob.length(), raw.length()))
    for b in raw {
      blob.push(b)
    }
  }
  let nodes_bin : Array[Byte] = []
  for idx, node in flat {
    let mut blob_off = 0
    let mut payload : Int64 = 0L
    match node.value {
      None => ()
      Integer(v) => payload = v
      Real(v) => payload = v.reinterpret_as_int64()
      Vector(x, y) =>
        payload = (y.to_int64() << 32) | (x.to_int64() & 0xFFFFFFFFL)
      Str(s) => {
        let raw = @utf8.encode(s)
        blob_off = blob.length()
        payload = raw.length().to_int64()
        for b in raw {
          blob.push(b)
        }
      }
      Bitmap(raw) | Audio(raw) => {
        blob_off = blob.length()
        payload = raw.length().to_int64()
        for b in raw {
          blob.push(b)
        }
      }
    }
    push_u32(nodes_bin, name_id[idx])
    nodes_bin.push(type_tag(node.value).to_byte())
    nodes_bin.push(0)
    push_u16(nodes_bin, node.children.length())
    push_u32(nodes_bin, first_child[idx])
    push_u32(nodes_bin, blob_off)
    push_i64(nodes_bin, payload)
  }
  let strings_bin : Array[Byte] = []
  for (off, len) in str_refs {
    push_u32(strings_bin, off)
    push_u32(strings_bin, len)
  }
  // 落盘索引：按路径升序，路径字节追加到 blob 尾部。
  let index_bin : Array[Byte] = []
  let persist_index = version >= 2 && options.persist_index
  if persist_index {
    let entries : Array[(String, Int32)] = [ for i, path in paths => (path, i) ]
    sort_index(entries)
    for (path, idx) in entries {
      let raw = @utf8.encode(path)
      push_u32(index_bin, blob.length())
      push_u32(index_bin, raw.length())
      push_u32(index_bin, idx)
      for b in raw {
        blob.push(b)
      }
    }
  }
  if blob.length() > MAX_BLOB_BYTES {
    raise InvalidData("blob too large")
  }
  // 压缩：zlib 流前置 u32 原始长度；无收益自动回退未压缩。
  let mut flags = 0
  if persist_index {
    flags = flags | FLAG_INDEX
  }
  let stored_blob : Array[Byte] = []
  let mut compressed = false
  if version >= 2 && options.compress {
    let zipped = @zlib.compress(Bytes::from_array(blob))
    if zipped.length() + 4 < blob.length() {
      push_u32(stored_blob, blob.length())
      for b in zipped {
        stored_blob.push(b)
      }
      compressed = true
      flags = flags | FLAG_COMPRESSED
    }
  }
  if !compressed {
    for b in blob {
      stored_blob.push(b)
    }
  }
  let nodes_off = HEADER_SIZE
  let strings_off = nodes_off + nodes_bin.length()
  let blob_off = strings_off + strings_bin.length() + index_bin.length()
  let total = blob_off.to_int64() + stored_blob.length().to_int64()
  if total > 2147483647L {
    raise InvalidData("archive too large")
  }
  let body : Array[Byte] = []
  for b in nodes_bin {
    body.push(b)
  }
  for b in strings_bin {
    body.push(b)
  }
  for b in index_bin {
    body.push(b)
  }
  for b in stored_blob {
    body.push(b)
  }
  let header : Array[Byte] = []
  for b in b"MPAK" {
    header.push(b)
  }
  push_u16(header, version)
  push_u16(header, flags)
  push_u32(header, flat.length())
  push_u32(header, strings.length())
  push_u32(header, nodes_off)
  push_u32(header, strings_off)
  push_u32(header, blob_off)
  // v1 的 crc 只覆盖 body；v2 覆盖 header 前 28 字节 + body。
  let crc = if version >= 2 {
    let covered : Array[Byte] = []
    for b in header {
      covered.push(b)
    }
    for b in body {
      covered.push(b)
    }
    crc32(Bytes::from_array(covered))
  } else {
    crc32(Bytes::from_array(body))
  }
  let out : Array[Byte] = []
  for b in header {
    out.push(b)
  }
  push_u32(out, crc.reinterpret_as_int())
  for b in body {
    out.push(b)
  }
  Bytes::from_array(out)
}

// ------------------------------------------------------------------ 读取

///|
struct RawNode {
  name : String
  tag : Int32
  child_count : Int32
  first_child : Int32
  blob_off : Int32
  payload : Int64
}

///|
/// 打开后的资源包。路径索引来自落盘索引（v2）或打开时构建（v1），
/// `get` / `get_node` 走二分搜索。
pub struct Archive {
  nodes : Array[RawNode]
  blob : Bytes
  index : Array[(String, Int32)]
  version : Int32
  compressed : Bool
  persisted_index : Bool
}

///|
/// 解析并完整校验一个 .mpak（v1 或 v2）。任何结构损坏都以
/// MpakError 报错，不 panic、不越界读。
pub fn parse(data : Bytes) -> Archive raise MpakError {
  if data.length() < HEADER_SIZE {
    raise Truncated
  }
  if data[0] != b'M' || data[1] != b'P' || data[2] != b'A' || data[3] != b'K' {
    raise BadMagic
  }
  let version = read_u16(data, 4)
  if version != 1 && version != 2 {
    raise UnsupportedVersion(version)
  }
  let flags = read_u16(data, 6)
  if version == 1 && flags != 0 {
    raise InvalidData("v1 flags must be 0")
  }
  if version == 2 && (flags | FLAG_COMPRESSED | FLAG_INDEX) != 3 {
    raise InvalidData("unknown flags \{flags}")
  }
  let compressed = (flags & FLAG_COMPRESSED) != 0
  let persisted_index = (flags & FLAG_INDEX) != 0
  let node_count = read_u32(data, 8)
  let string_count = read_u32(data, 12)
  let nodes_off = read_u32(data, 16)
  let strings_off = read_u32(data, 20)
  let blob_off = read_u32(data, 24)
  let stored_crc = read_u32(data, 28).reinterpret_as_uint()
  // 计数与偏移先做溢出安全校验，再碰任何数据。
  if node_count <= 0 || node_count > MAX_NODES {
    raise InvalidData("node count out of range")
  }
  if string_count <= 0 || string_count > node_count {
    raise InvalidData("string count out of range")
  }
  if nodes_off != HEADER_SIZE {
    raise InvalidData("nodes offset must be \{HEADER_SIZE}")
  }
  let expect_strings_off = HEADER_SIZE.to_int64() +
    node_count.to_int64() * NODE_RECORD_SIZE.to_int64()
  if strings_off.to_int64() != expect_strings_off {
    raise InvalidData("strings offset inconsistent with node count")
  }
  let index_off = expect_strings_off + string_count.to_int64() * 8L
  let expect_index_bytes = if persisted_index {
    node_count.to_int64() * INDEX_RECORD_SIZE.to_int64()
  } else {
    0L
  }
  if blob_off.to_int64() != index_off + expect_index_bytes {
    raise InvalidData("blob offset inconsistent with sections")
  }
  if blob_off > data.length() {
    raise Truncated
  }
  // CRC：v1 覆盖 body，v2 覆盖 header 前 28 字节 + body。
  let actual_crc = if version == 2 {
    let covered : Array[Byte] = []
    for i in 0..<28 {
      covered.push(data[i])
    }
    for i in HEADER_SIZE..<data.length() {
      covered.push(data[i])
    }
    crc32(Bytes::from_array(covered))
  } else {
    crc32(data[HEADER_SIZE:data.length()])
  }
  if actual_crc != stored_crc {
    raise CrcMismatch
  }
  // blob：按 flags 解压（带原始长度与上限，防解压炸弹）。
  let stored_len = data.length() - blob_off
  let blob : Bytes = if compressed {
    if stored_len < 4 {
      raise InvalidData("compressed blob too short")
    }
    let raw_len = read_u32(data, blob_off)
    if raw_len < 0 || raw_len > MAX_BLOB_BYTES {
      raise InvalidData("decompressed blob size out of range")
    }
    let raw = @zlib.decompress(
      data[blob_off + 4:data.length()],
      max_output_bytes=raw_len,
    ) catch {
      _ => raise InvalidData("blob decompress failed")
    }
    if raw.length() != raw_len {
      raise InvalidData("decompressed blob size mismatch")
    }
    raw
  } else {
    if stored_len > MAX_BLOB_BYTES {
      raise InvalidData("blob too large")
    }
    Bytes::from_array([ for i in blob_off..<data.length() => data[i] ])
  }
  let blob_len = blob.length().to_int64()
  // 字符串表：范围、UTF-8、名字合法性、去重。
  let strings : Array[String] = []
  let seen_strings : Map[String, Bool] = Map([])
  for i in 0..<string_count {
    let off = read_u32(data, strings_off + i * 8)
    let len = read_u32(data, strings_off + i * 8 + 4)
    if off < 0 ||
      len <= 0 ||
      len > MAX_NAME_BYTES ||
      off.to_int64() + len.to_int64() > blob_len {
      raise InvalidData("string ref out of blob")
    }
    let name = @utf8.decode(blob[off:off + len]) catch {
      _ => raise InvalidData("bad utf8 in string table")
    }
    validate_name(name)
    if seen_strings.get(name) is Some(_) {
      raise InvalidData("duplicate string table entry: \{name}")
    }
    seen_strings[name] = true
    strings.push(name)
  }
  // 节点记录：标签、保留字节、子节点范围、载荷范围。
  let nodes : Array[RawNode] = []
  for i in 0..<node_count {
    let base = nodes_off + i * NODE_RECORD_SIZE
    let name_id = read_u32(data, base)
    if name_id < 0 || name_id >= string_count {
      raise InvalidData("name id out of range")
    }
    let tag = data[base + 4].to_int()
    if tag < 0 || tag > 6 {
      raise InvalidData("unknown node type tag \{tag}")
    }
    if data[base + 5].to_int() != 0 {
      raise InvalidData("reserved byte must be 0")
    }
    let child_count = read_u16(data, base + 6)
    let first_child = read_u32(data, base + 8)
    let node_blob_off = read_u32(data, base + 12)
    let payload = read_i64(data, base + 16)
    if child_count == 0 {
      if first_child != 0 {
        raise InvalidData("leaf node first_child must be 0")
      }
      // BFS 布局不变量：子节点下标恒大于父节点，结构上无环。
    } else if first_child <= i ||
      first_child.to_int64() + child_count.to_int64() > node_count.to_int64() {
      raise InvalidData("child range out of bounds")
    }
    match tag {
      3 | 5 | 6 => {
        if node_blob_off < 0 ||
          payload < 0L ||
          payload > blob_len ||
          node_blob_off.to_int64() + payload > blob_len {
          raise InvalidData("payload range out of blob")
        }
        if tag == 3 {
          let _ = @utf8.decode(
            blob[node_blob_off:node_blob_off + payload.to_int()],
          ) catch {
            _ => raise InvalidData("bad utf8 in string payload")
          }
        }
      }
      _ =>
        if node_blob_off != 0 {
          raise InvalidData("blob offset must be 0 for scalar node")
        }
    }
    nodes.push({
      name: strings[name_id],
      tag,
      child_count,
      first_child,
      blob_off: node_blob_off,
      payload,
    })
  }
  // 树形校验：单亲、全可达、深度上限、同级不重名（迭代展开）。
  let parent_count : Array[Int32] = Array::make(node_count, 0)
  let depths : Array[Int32] = Array::make(node_count, 0)
  let stack : Array[Int32] = [0]
  let mut visited = 0
  while stack.length() > 0 {
    let idx = stack.pop().unwrap()
    visited += 1
    let node = nodes[idx]
    if node.child_count > 1 {
      let seen : Map[String, Bool] = Map([])
      for k in 0..<node.child_count {
        let child_name = nodes[node.first_child + k].name
        if seen.get(child_name) is Some(_) {
          raise InvalidData(
            "duplicate sibling name \{child_name} under \{node.name}",
          )
        }
        seen[child_name] = true
      }
    }
    for k in 0..<node.child_count {
      let child = node.first_child + k
      parent_count[child] += 1
      if parent_count[child] > 1 {
        raise InvalidData("node has multiple parents")
      }
      depths[child] = depths[idx] + 1
      if depths[child] > MAX_DEPTH {
        raise InvalidData("tree deeper than \{MAX_DEPTH}")
      }
      stack.push(child)
    }
  }
  if visited != node_count || parent_count[0] != 0 {
    raise InvalidData("unreachable nodes in archive")
  }
  // 路径索引：落盘则校验后直接用；否则遍历构建。
  let index : Array[(String, Int32)] = []
  if persisted_index {
    let seen_node : Array[Bool] = Array::make(node_count, false)
    let path_to_node : Map[String, Int32] = Map([])
    let mut prev_path : String? = None
    for i in 0..<node_count {
      let base = index_off.to_int() + i * INDEX_RECORD_SIZE
      let off = read_u32(data, base)
      let len = read_u32(data, base + 4)
      let node_idx = read_u32(data, base + 8)
      if node_idx < 0 || node_idx >= node_count {
        raise InvalidData("index node out of range")
      }
      if seen_node[node_idx] {
        raise InvalidData("index node repeated")
      }
      seen_node[node_idx] = true
      if off < 0 ||
        len < 0 ||
        len > MAX_PATH_BYTES ||
        off.to_int64() + len.to_int64() > blob_len {
        raise InvalidData("index path out of blob")
      }
      let path = @utf8.decode(blob[off:off + len]) catch {
        _ => raise InvalidData("bad utf8 in index path")
      }
      match prev_path {
        Some(prev) =>
          if compare_paths(prev, path) >= 0 {
            raise InvalidData("index not strictly sorted")
          }
        None => ()
      }
      prev_path = Some(path)
      path_to_node[path] = node_idx
      index.push((path, node_idx))
    }
    // 索引与树一致性：root、末段名、父路径存在且子范围包含该节点。
    match path_to_node.get("") {
      Some(0) => ()
      _ => raise InvalidData("index root entry must map \"\" to node 0")
    }
    for (path, node_idx) in index {
      if path != "" {
        let mut slash = -1
        for i in 0..<path.length() {
          if path[i].to_int() == '/'.to_int() {
            slash = i
          }
        }
        let leaf = if slash < 0 {
          path
        } else {
          path[slash + 1:path.length()].to_owned()
        }
        if leaf != nodes[node_idx].name {
          raise InvalidData("index path leaf mismatch: \{path}")
        }
        let parent_path = if slash < 0 { "" } else { path[0:slash].to_owned() }
        match path_to_node.get(parent_path) {
          Some(parent_idx) => {
            let parent = nodes[parent_idx]
            if node_idx < parent.first_child ||
              node_idx >= parent.first_child + parent.child_count {
              raise InvalidData("index parent mismatch: \{path}")
            }
          }
          None => raise InvalidData("index parent path missing: \{path}")
        }
      }
    }
  } else {
    let work : Array[(Int32, String)] = [(0, "")]
    while work.length() > 0 {
      let (idx, path) = work.pop().unwrap()
      index.push((path, idx))
      let node = nodes[idx]
      // 逆序压栈保持自然顺序（排序后顺序无关，仅为确定性）。
      let mut k = node.child_count - 1
      while k >= 0 {
        let child = node.first_child + k
        let child_path = if path == "" {
          nodes[child].name
        } else {
          path + "/" + nodes[child].name
        }
        if @utf8.encode(child_path).length() > MAX_PATH_BYTES {
          raise InvalidData("path too long")
        }
        work.push((child, child_path))
        k -= 1
      }
    }
    sort_index(index)
  }
  { nodes, blob, index, version, compressed, persisted_index, }
}

///|
fn Archive::find(self : Archive, path : String) -> Int32? {
  let target = @utf8.encode(path)
  let mut lo = 0
  let mut hi = self.index.length() - 1
  while lo <= hi {
    let mid = (lo + hi) / 2
    let key = self.index[mid].0
    let cmp = compare_path_bytes(@utf8.encode(key), target)
    if cmp == 0 {
      return Some(self.index[mid].1)
    } else if cmp < 0 {
      lo = mid + 1
    } else {
      hi = mid - 1
    }
  }
  None
}

///|
fn Archive::value_of(self : Archive, node : RawNode) -> NodeValue {
  // 载荷范围已在 parse 时完整校验，这里可直接切片。
  match node.tag {
    1 => Integer(node.payload)
    2 => Real(node.payload.reinterpret_as_double())
    3 => {
      let len = node.payload.to_int()
      Str(
        @utf8.decode(self.blob[node.blob_off:node.blob_off + len]) catch {
          _ => ""
        },
      )
    }
    4 =>
      Vector(
        (node.payload & 0xFFFFFFFFL).to_int(),
        (node.payload >> 32).to_int(),
      )
    5 => {
      let len = node.payload.to_int()
      Bitmap(
        Bytes::from_array(
          [
            for j in node.blob_off..<(node.blob_off + len) => self.blob[j]
          ],
        ),
      )
    }
    6 => {
      let len = node.payload.to_int()
      Audio(
        Bytes::from_array(
          [
            for j in node.blob_off..<(node.blob_off + len) => self.blob[j]
          ],
        ),
      )
    }
    _ => None
  }
}

///|
/// 按路径读值，如 `info/effect/path`。路径不存在返回 None。
pub fn Archive::get(self : Archive, path : String) -> NodeValue? {
  match self.find(path) {
    Some(idx) => Some(self.value_of(self.nodes[idx]))
    None => None
  }
}

///|
/// 按路径读整棵子树。深度已在 parse 时限至 MAX_DEPTH，递归安全。
pub fn Archive::get_node(self : Archive, path : String) -> Node? {
  fn build(self : Archive, idx : Int32) -> Node {
    let raw = self.nodes[idx]
    let children : Array[Node] = []
    for k in 0..<raw.child_count {
      children.push(build(self, raw.first_child + k))
    }
    { name: raw.name, value: self.value_of(raw), children, }
  }
  match self.find(path) {
    Some(idx) => Some(build(self, idx))
    None => None
  }
}

///|
/// 全部路径（已排序，含 root 的空路径 ""）。
pub fn Archive::paths(self : Archive) -> Array[String] {
  [
    for (path, _) in self.index => path
  ]
}

///|
pub fn Archive::node_count(self : Archive) -> Int32 {
  self.nodes.length()
}

///|
/// 文件格式版本（1 或 2）。
pub fn Archive::version(self : Archive) -> Int32 {
  self.version
}

///|
/// blob 是否为 zlib 压缩存储。
pub fn Archive::is_compressed(self : Archive) -> Bool {
  self.compressed
}

///|
/// 路径索引是否来自落盘索引（而非打开时构建）。
pub fn Archive::has_persisted_index(self : Archive) -> Bool {
  self.persisted_index
}

///|
/// 把 MpakError 格式化成一行可读文本，CLI 报错使用。
pub fn error_message(err : MpakError) -> String {
  match err {
    BadMagic => "bad magic (not an mpak file)"
    UnsupportedVersion(v) => "unsupported version \{v}"
    CrcMismatch => "crc mismatch (file corrupted)"
    Truncated => "file truncated"
    InvalidData(msg) => "invalid data: \{msg}"
  }
}
