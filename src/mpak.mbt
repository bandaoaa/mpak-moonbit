/// MPAK: 面向游戏资源树的二进制打包格式（MoonBit 实现）。
///
/// 节点类型与客户端 `nl::node::type` 一一对应：
/// none / integer / real / string / vector / bitmap / audio。
/// 运行时按路径（如 `info/effect/path`）读取，路径索引在打开时构建，
/// 查找走二分搜索；整包带 CRC32，损坏字节可检出。
///
/// 二进制布局（全部小端）：
///   header : magic "MPAK", u16 version, u16 flags,
///            u32 node_count, u32 string_count,
///            u32 nodes_offset, u32 strings_offset, u32 blob_offset,
///            u32 crc32（覆盖 header+crc 之后的所有字节）
///   nodes  : node_count 条定长记录，每条 24 字节：
///            u32 name_string_id, u8 type, u8 reserved, u16 child_count,
///            u32 first_child_index, u32 blob_offset, i64 payload
///            payload 存 integer / vector 打包值 / real 的 IEEE754 位模式；
///            string/bitmap/audio 时 payload 为 blob 中的字节长度。
///   strings: string_count 条 (u32 offset, u32 length)，指向 blob。
///   blob   : 字符串字节 + string/bitmap/audio 载荷，未压缩（flags=0）。
///
/// 子节点在 nodes 数组中连续存放（广度优先展开），与客户端遍历
/// 节点树的形状一致。与 Python 原型的差异：原型 blob 用 zlib 压缩，
/// 本实现 v1 不压缩，flags 预留 bit0 表示压缩，后续版本再加。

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
pub const VERSION : Int32 = 1

///|
const HEADER_SIZE : Int32 = 32

///|
const NODE_RECORD_SIZE : Int32 = 24

// ------------------------------------------------------------------ CRC32

///|
/// IEEE CRC32（多项式 0xEDB88320），与 zlib.crc32 一致。
pub fn crc32(data : Bytes) -> UInt32 {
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
fn read_u16(data : Bytes, off : Int32) -> Int32 {
  data[off].to_int() | (data[off + 1].to_int() << 8)
}

///|
fn read_u32(data : Bytes, off : Int32) -> Int32 {
  let mut v = 0
  for i in 0..<4 {
    v = v | (data[off + i].to_int() << (i * 8))
  }
  v
}

///|
fn read_i64(data : Bytes, off : Int32) -> Int64 {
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

// ------------------------------------------------------------------ 打包

///|
/// 把节点树打包成 .mpak 字节。root 本身是第 0 个节点，
/// 路径以 root 的子节点为起点，如 `info/effect/path`。
pub fn pack(root : Node) -> Bytes {
  // 广度优先展开，子节点连续存放。
  let flat : Array[Node] = [root]
  let mut head = 0
  while head < flat.length() {
    for child in flat[head].children {
      flat.push(child)
    }
    head += 1
  }
  // 每个节点在 flat 中的下标（按引用位置记录 first_child）。
  // BFS 顺序下子节点下标可由累计子节点数推出，这里直接扫描定位。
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
  let name_id : Array[Int32] = []
  for node in flat {
    let mut found = -1
    for i, s in strings {
      if s == node.name {
        found = i
        break
      }
    }
    if found < 0 {
      strings.push(node.name)
      found = strings.length() - 1
    }
    name_id.push(found)
  }
  // blob：先放驻留字符串，再放载荷。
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
  let nodes_off = HEADER_SIZE
  let strings_off = nodes_off + nodes_bin.length()
  let blob_off = strings_off + strings_bin.length()
  let body : Array[Byte] = []
  for b in nodes_bin {
    body.push(b)
  }
  for b in strings_bin {
    body.push(b)
  }
  for b in blob {
    body.push(b)
  }
  let crc = crc32(Bytes::from_array(body))
  let out : Array[Byte] = []
  for b in b"MPAK" {
    out.push(b)
  }
  push_u16(out, VERSION)
  push_u16(out, 0) // flags: bit0 = blob 压缩（v1 未压缩）
  push_u32(out, flat.length())
  push_u32(out, strings.length())
  push_u32(out, nodes_off)
  push_u32(out, strings_off)
  push_u32(out, blob_off)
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
/// 打开后的资源包。路径索引在 parse 时构建并排序，
/// `get` / `get_node` 走二分搜索。
pub struct Archive {
  priv nodes : Array[RawNode]
  priv blob : Bytes
  priv index : Array[(String, Int32)]
}

///|
pub fn parse(data : Bytes) -> Archive raise MpakError {
  if data.length() < HEADER_SIZE {
    raise Truncated
  }
  if data[0] != b'M' || data[1] != b'P' || data[2] != b'A' || data[3] != b'K' {
    raise BadMagic
  }
  let ver = read_u16(data, 4)
  if ver != VERSION {
    raise UnsupportedVersion(ver)
  }
  let node_count = read_u32(data, 8)
  let string_count = read_u32(data, 12)
  let nodes_off = read_u32(data, 16)
  let strings_off = read_u32(data, 20)
  let blob_off = read_u32(data, 24)
  let stored_crc = read_u32(data, 28).reinterpret_as_uint()
  if nodes_off < HEADER_SIZE ||
    strings_off < nodes_off ||
    blob_off < strings_off ||
    blob_off > data.length() {
    raise InvalidData("section offsets out of order")
  }
  let body = Bytes::from_array(
    [
      for i in HEADER_SIZE..<data.length() => data[i]
    ],
  )
  if crc32(body) != stored_crc {
    raise CrcMismatch
  }
  let blob = Bytes::from_array([ for i in blob_off..<data.length() => data[i] ])
  if strings_off + string_count * 8 > blob_off ||
    nodes_off + node_count * NODE_RECORD_SIZE > strings_off {
    raise Truncated
  }
  let strings : Array[String] = []
  for i in 0..<string_count {
    let off = read_u32(data, strings_off + i * 8)
    let len = read_u32(data, strings_off + i * 8 + 4)
    if off < 0 || len < 0 || off + len > blob.length() {
      raise InvalidData("string ref out of blob")
    }
    let raw = Bytes::from_array([ for j in off..<(off + len) => blob[j] ])
    strings.push(@utf8.decode(raw) catch { _ => raise InvalidData("bad utf8") })
  }
  let nodes : Array[RawNode] = []
  for i in 0..<node_count {
    let base = nodes_off + i * NODE_RECORD_SIZE
    let name_id = read_u32(data, base)
    if name_id < 0 || name_id >= string_count {
      raise InvalidData("name id out of range")
    }
    nodes.push({
      name: strings[name_id],
      tag: data[base + 4].to_int(),
      child_count: read_u16(data, base + 6),
      first_child: read_u32(data, base + 8),
      blob_off: read_u32(data, base + 12),
      payload: read_i64(data, base + 16),
    })
  }
  if node_count == 0 {
    raise InvalidData("empty archive")
  }
  // 构建路径索引：root 路径为 ""，子节点以 / 连接。
  let index : Array[(String, Int32)] = []
  fn walk(idx : Int32, prefix : String) -> Unit raise MpakError {
    index.push((prefix, idx))
    let node = nodes[idx]
    if node.child_count > 0 &&
      (
        node.first_child <= 0 ||
        node.first_child + node.child_count > node_count
      ) {
      raise InvalidData("child range out of bounds")
    }
    for k in 0..<node.child_count {
      let child = node.first_child + k
      let path = if prefix == "" {
        nodes[child].name
      } else {
        prefix + "/" + nodes[child].name
      }
      walk(child, path)
    }
  }
  walk(0, "")
  // 插入排序（索引规模通常不大；后续可换快速排序）。
  for i in 1..<index.length() {
    let item = index[i]
    let mut j = i - 1
    while j >= 0 && index[j].0 > item.0 {
      index[j + 1] = index[j]
      j -= 1
    }
    index[j + 1] = item
  }
  { nodes, blob, index, }
}

///|
fn Archive::find(self : Archive, path : String) -> Int32? {
  let mut lo = 0
  let mut hi = self.index.length() - 1
  while lo <= hi {
    let mid = (lo + hi) / 2
    let key = self.index[mid].0
    if key == path {
      return Some(self.index[mid].1)
    } else if key < path {
      lo = mid + 1
    } else {
      hi = mid - 1
    }
  }
  None
}

///|
fn Archive::value_of(self : Archive, node : RawNode) -> NodeValue {
  match node.tag {
    1 => Integer(node.payload)
    2 => Real(node.payload.reinterpret_as_double())
    3 => {
      let len = node.payload.to_int()
      let raw = Bytes::from_array(
        [
          for j in node.blob_off..<(node.blob_off + len) => self.blob[j]
        ],
      )
      Str(@utf8.decode(raw) catch { _ => "" })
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
/// 按路径读整棵子树。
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
