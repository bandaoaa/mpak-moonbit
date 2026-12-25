/// 生产级硬化测试：解析防御、往返、压缩、落盘索引、v1 兼容。
/// 篡改样本在改字段后重算 CRC，确保测的是结构校验而非 CRC 拦截。

///|
fn hard_tree() -> Node {
  Node::dir("root.img", [
    Node::dir("info", [
      Node::new("path", Str("Effect/CharacterEff.img/1112916")),
      Node::new("z", Integer(-1L)),
    ]),
    Node::new("icon", Bitmap(b"\x89PNG\x00\x01")),
    Node::new("empty", Str("")),
  ])
}

///|
/// 未压缩、带落盘索引的确定性样本，偏移可推算：
/// 6 节点、6 驻留名，strings_off=176，index_off=224，blob_off=296。
fn hard_sample() -> Array[Byte] raise MpakError {
  let data = pack_with(
    hard_tree(),
    PackOptions::new(compress=false, persist_index=true),
  )
  [
    for b in data => b
  ]
}

///|
fn set_u16(bytes : Array[Byte], off : Int32, v : Int32) -> Unit {
  bytes[off] = (v & 0xFF).to_byte()
  bytes[off + 1] = ((v >> 8) & 0xFF).to_byte()
}

///|
fn set_u32(bytes : Array[Byte], off : Int32, v : Int32) -> Unit {
  for i in 0..<4 {
    bytes[off + i] = ((v >> (i * 8)) & 0xFF).to_byte()
  }
}

///|
fn set_i64(bytes : Array[Byte], off : Int32, v : Int64) -> Unit {
  for i in 0..<8 {
    bytes[off + i] = ((v >> (i * 8)) & 0xFFL).to_int().to_byte()
  }
}

///|
fn get_u32(bytes : Array[Byte], off : Int32) -> Int32 {
  let mut v = 0
  for i in 0..<4 {
    v = v | (bytes[off + i].to_int() << (i * 8))
  }
  v
}

///|
fn fix_crc(bytes : Array[Byte]) -> Unit {
  let version = bytes[4].to_int()
  let covered : Array[Byte] = []
  if version == 2 {
    for i in 0..<28 {
      covered.push(bytes[i])
    }
  }
  for i in 32..<bytes.length() {
    covered.push(bytes[i])
  }
  let crc = crc32(Bytes::from_array(covered)).reinterpret_as_int()
  set_u32(bytes, 28, crc)
}

///|
fn parse_outcome(bytes : Array[Byte]) -> String {
  try parse(Bytes::from_array(bytes)) catch {
    BadMagic => "magic"
    UnsupportedVersion(_) => "version"
    CrcMismatch => "crc"
    Truncated => "truncated"
    InvalidData(_) => "invalid"
  } noraise {
    _ => "ok"
  }
}

///|
fn expect_invalid(bytes : Array[Byte]) -> Unit raise {
  fix_crc(bytes)
  assert_eq(parse_outcome(bytes), "invalid")
}

// ---------------------------------------------------------- header 篡改

///|
test "hardening: header counts and offsets" {
  let cases : Array[(Int32, Int32)] = [
    (8, 0), // node_count = 0
    (8, 1000001), // node_count 超上限
    (8, -1), // node_count = 0xFFFFFFFF（溢出）
    (12, 0), // string_count = 0
    (12, 7), // string_count > node_count
    (16, 33), // nodes_off != 32
    (20, 184), // strings_off 与 node_count 不一致
    (24, 308), // blob_off 与索引段大小不一致
    (24, 100000), // blob_off 超出文件
  ]
  for (off, value) in cases {
    let bytes = hard_sample()
    set_u32(bytes, off, value)
    expect_invalid(bytes)
  }
}

///|
test "hardening: version and flags" {
  let b1 = hard_sample()
  set_u16(b1, 4, 3)
  fix_crc(b1)
  assert_eq(parse_outcome(b1), "version")
  let b2 = hard_sample()
  set_u16(b2, 6, 4) // 未知 flag bit
  expect_invalid(b2)
  // v1 文件 flags 非 0
  let v1 = pack_legacy_v1(hard_tree())
  let b3 : Array[Byte] = [ for b in v1 => b ]
  set_u16(b3, 6, 1)
  expect_invalid(b3)
}

///|
test "hardening: v2 crc covers header" {
  // 不重算 CRC 直接翻 flags 的压缩位，应被 CRC 检出。
  let bytes = hard_sample()
  set_u16(bytes, 6, 3)
  assert_eq(parse_outcome(bytes), "crc")
  // 追加垃圾字节同样被 CRC 检出。
  let b2 = hard_sample()
  b2.push(0)
  assert_eq(parse_outcome(b2), "crc")
}

///|
test "hardening: truncations never panic" {
  let full = hard_sample()
  for len in [0, 2, 10, 31, 32, 100, full.length() / 2, full.length() - 1] {
    let part : Array[Byte] = [ for i in 0..<len => full[i] ]
    assert_true(parse_outcome(part) != "ok")
  }
}

// ---------------------------------------------------------- 节点记录篡改
// 节点记录基址 = 32 + i*24；BFS 顺序：
// 0 root, 1 info, 2 icon, 3 empty, 4 path, 5 z

///|
test "hardening: node record fields" {
  // name_id 越界
  let b1 = hard_sample()
  set_u32(b1, 32, 6)
  expect_invalid(b1)
  // 未知 type tag
  let b2 = hard_sample()
  b2[32 + 4] = 7
  expect_invalid(b2)
  // reserved 字节非 0
  let b3 = hard_sample()
  b3[32 + 5] = 1
  expect_invalid(b3)
  // 叶子节点 first_child 非 0（icon 是叶子）
  let b4 = hard_sample()
  set_u32(b4, 32 + 2 * 24 + 8, 1)
  expect_invalid(b4)
  // 子节点范围溢出（info first_child=6，count=2）
  let b5 = hard_sample()
  set_u32(b5, 32 + 1 * 24 + 8, 6)
  expect_invalid(b5)
  // first_child 不大于父下标（成环企图）
  let b6 = hard_sample()
  set_u32(b6, 32 + 1 * 24 + 8, 1)
  expect_invalid(b6)
  // root 有子节点但 first_child=0
  let b7 = hard_sample()
  set_u32(b7, 32 + 8, 0)
  expect_invalid(b7)
}

///|
test "hardening: tree structure" {
  // 多亲：让 icon 也指向 path（info 已是 path 的父节点）
  let b1 = hard_sample()
  set_u16(b1, 32 + 2 * 24 + 6, 1) // icon child_count=1
  set_u32(b1, 32 + 2 * 24 + 8, 4) // first_child=path
  expect_invalid(b1)
  // 不可达：root child_count 3 -> 2，empty 节点无人引用
  let b2 = hard_sample()
  set_u16(b2, 32 + 6, 2)
  expect_invalid(b2)
}

///|
test "hardening: payload ranges" {
  // path 节点（4）blob_off 越界
  let b1 = hard_sample()
  set_u32(b1, 32 + 4 * 24 + 12, 100000)
  expect_invalid(b1)
  // path payload 长度为负
  let b2 = hard_sample()
  set_i64(b2, 32 + 4 * 24 + 16, -1L)
  expect_invalid(b2)
  // path payload 长度超 blob
  let b3 = hard_sample()
  set_i64(b3, 32 + 4 * 24 + 16, 999999L)
  expect_invalid(b3)
  // 标量节点 z（5）blob_off 非 0
  let b4 = hard_sample()
  set_u32(b4, 32 + 5 * 24 + 12, 1)
  expect_invalid(b4)
  // 字符串载荷坏 UTF-8
  let b5 = hard_sample()
  let blob_off = get_u32(b5, 24)
  let payload_off = get_u32(b5, 32 + 4 * 24 + 12)
  b5[blob_off + payload_off] = 0xFF
  expect_invalid(b5)
}

// ---------------------------------------------------------- 字符串表篡改
// strings_off=176，每条 8 字节

///|
test "hardening: string table" {
  // ref offset 越界
  let b1 = hard_sample()
  set_u32(b1, 176, 100000)
  expect_invalid(b1)
  // ref length = 0（空名）
  let b2 = hard_sample()
  set_u32(b2, 176 + 4, 0)
  expect_invalid(b2)
  // ref length 超 blob
  let b3 = hard_sample()
  set_u32(b3, 176 + 4, 999999)
  expect_invalid(b3)
  // 重复驻留条目：第 1 条改成与第 0 条相同
  let b4 = hard_sample()
  set_u32(b4, 176 + 8, get_u32(b4, 176))
  set_u32(b4, 176 + 12, get_u32(b4, 180))
  expect_invalid(b4)
  // 名字坏 UTF-8（blob 首字节是 root.img 的 'r'）
  let b5 = hard_sample()
  let blob_off = get_u32(b5, 24)
  b5[blob_off] = 0xFF
  expect_invalid(b5)
  // 名字含 '/'
  let b6 = hard_sample()
  b6[get_u32(b6, 24) + 4] = '/'.to_int().to_byte()
  expect_invalid(b6)
}

// ---------------------------------------------------------- 落盘索引篡改
// index_off=224，每条 12 字节：path_off, path_len, node_index

///|
test "hardening: persisted index" {
  // node_index 越界
  let b1 = hard_sample()
  set_u32(b1, 224 + 8, 6)
  expect_invalid(b1)
  // node_index 重复
  let b2 = hard_sample()
  set_u32(b2, 224 + 12 + 8, get_u32(b2, 224 + 8))
  expect_invalid(b2)
  // 路径未排序：交换前两条记录
  let b3 = hard_sample()
  for i in 0..<12 {
    let tmp = b3[224 + i]
    b3[224 + i] = b3[224 + 12 + i]
    b3[224 + 12 + i] = tmp
  }
  expect_invalid(b3)
  // 路径 offset 越界
  let b4 = hard_sample()
  set_u32(b4, 224, 100000)
  expect_invalid(b4)
  // 路径 length 超限
  let b5 = hard_sample()
  set_u32(b5, 224 + 4, 999999)
  expect_invalid(b5)
  // 路径与节点不匹配：交换两条记录的 node_index
  let b6 = hard_sample()
  let first = get_u32(b6, 224 + 8)
  set_u32(b6, 224 + 8, get_u32(b6, 224 + 12 + 8))
  set_u32(b6, 224 + 12 + 8, first)
  expect_invalid(b6)
}

// ---------------------------------------------------------- 压缩篡改

///|
fn big_text_tree() -> Node {
  let mut text = "the quick brown fox jumps over the lazy dog. "
  for _ in 0..<12 {
    text = text + text
  }
  Node::dir("root", [Node::new("doc", Str(text)), Node::new("doc2", Str(text))])
}

///|
test "hardening: compressed blob" {
  let data = pack(big_text_tree())
  let archive = parse(data)
  assert_true(archive.is_compressed())
  let blob_off = get_u32([ for b in data => b ], 24)
  // 原始长度字段改成天文数字（解压炸弹企图）
  let b1 : Array[Byte] = [ for b in data => b ]
  set_u32(b1, blob_off, 2000000000)
  expect_invalid(b1)
  // zlib 流字节损坏
  let b2 : Array[Byte] = [ for b in data => b ]
  b2[blob_off + 10] = (b2[blob_off + 10].to_int() ^ 0xFF).to_byte()
  fix_crc(b2)
  assert_true(parse_outcome(b2) != "ok")
}

// ---------------------------------------------------------- 打包校验

///|
test "pack validation rejects bad trees" {
  let cases = [
    Node::dir("", []),
    Node::dir("root", [Node::new("", Integer(1L))]),
    Node::dir("root", [Node::new("a/b", Integer(1L))]),
    Node::dir("root", [
      Node::new("dup", Integer(1L)),
      Node::new("dup", Integer(2L)),
    ]),
  ]
  for tree in cases {
    let result = try pack_with(tree, PackOptions::default()) catch {
      InvalidData(_) => "invalid"
      _ => "other"
    } noraise {
      _ => "ok"
    }
    assert_eq(result, "invalid")
  }
  // 超深树
  let mut deep = Node::new("leaf", Integer(1L))
  for i in 0..<600 {
    deep = Node::dir("d\{i}", [deep])
  }
  let result = try
    pack_with(Node::dir("root", [deep]), PackOptions::default())
  catch {
    InvalidData(_) => "invalid"
    _ => "other"
  } noraise {
    _ => "ok"
  }
  assert_eq(result, "invalid")
}

// ---------------------------------------------------------- 往返扩充

///|
test "roundtrip: all types and extremes" {
  let tree = Node::dir("root", [
    Node::new("none", None),
    Node::new("imax", Integer(9223372036854775807L)),
    Node::new("imin", Integer(-9223372036854775807L - 1L)),
    Node::new("real", Real(-0.25)),
    Node::new("str", Str("hello 世界")),
    Node::new("empty_str", Str("")),
    Node::new("vec", Vector(-2147483648, 2147483647)),
    Node::new("bmp", Bitmap(b"\x00\x01\x00\xff\x00")),
    Node::new("empty_bmp", Bitmap(b"")),
    Node::new("aud", Audio(b"RIFF\x00\x00")),
    Node::new("empty_aud", Audio(b"")),
  ])
  let archive = parse(pack(tree))
  assert_eq(archive.get("none"), Some(None))
  assert_eq(archive.get("imax"), Some(Integer(9223372036854775807L)))
  assert_eq(archive.get("imin"), Some(Integer(-9223372036854775807L - 1L)))
  assert_eq(archive.get("real"), Some(Real(-0.25)))
  assert_eq(archive.get("str"), Some(Str("hello 世界")))
  assert_eq(archive.get("empty_str"), Some(Str("")))
  assert_eq(archive.get("vec"), Some(Vector(-2147483648, 2147483647)))
  assert_eq(archive.get("bmp"), Some(Bitmap(b"\x00\x01\x00\xff\x00")))
  assert_eq(archive.get("empty_bmp"), Some(Bitmap(b"")))
  assert_eq(archive.get("aud"), Some(Audio(b"RIFF\x00\x00")))
  assert_eq(archive.get("empty_aud"), Some(Audio(b"")))
}

///|
test "roundtrip: empty tree and single node" {
  let archive = parse(pack(Node::dir("only", [])))
  assert_eq(archive.node_count(), 1)
  assert_eq(archive.paths(), [""])
  assert_eq(archive.get(""), Some(None))
  let root = archive.get_node("").unwrap()
  assert_eq(root.name, "only")
  assert_eq(root.children.length(), 0)
}

///|
test "roundtrip: deep nesting 100 levels" {
  let mut node = Node::new("leaf", Integer(42L))
  for i in 0..<100 {
    node = Node::dir("d\{i}", [node])
  }
  let archive = parse(pack(Node::dir("root", [node])))
  let mut path = ""
  let mut i = 99
  while i >= 0 {
    path = if path == "" { "d\{i}" } else { path + "/d\{i}" }
    i -= 1
  }
  assert_eq(archive.get(path + "/leaf"), Some(Integer(42L)))
  assert_eq(archive.node_count(), 102)
}

///|
test "roundtrip: large tree 10001 nodes" {
  let dirs : Array[Node] = []
  for d in 0..<100 {
    let leaves : Array[Node] = []
    for l in 0..<99 {
      leaves.push(Node::new("leaf\{l}", Integer((d * 100 + l).to_int64())))
    }
    dirs.push(Node::dir("dir\{d}", leaves))
  }
  let archive = parse(pack(Node::dir("root", dirs)))
  assert_eq(archive.node_count(), 10001)
  assert_eq(archive.paths().length(), 10001)
  assert_eq(archive.get("dir0/leaf0"), Some(Integer(0L)))
  assert_eq(archive.get("dir57/leaf42"), Some(Integer(5742L)))
  assert_eq(archive.get("dir99/leaf98"), Some(Integer(9998L)))
  assert_eq(archive.get("dir99/leaf99"), None)
}

///|
test "roundtrip: unicode names and long string" {
  let mut long = "0123456789abcdef"
  for _ in 0..<13 {
    long = long + long
  }
  let tree = Node::dir("根目录", [
    Node::dir("装备", [
      Node::new("特效🎉", Str("值✓")),
      Node::new("long", Str(long)),
    ]),
  ])
  let archive = parse(pack(tree))
  assert_eq(archive.get("装备/特效🎉"), Some(Str("值✓")))
  match archive.get("装备/long") {
    Some(Str(s)) => assert_eq(s.length(), long.length())
    _ => assert_true(false)
  }
}

///|
test "pack is deterministic" {
  let a = pack(hard_tree())
  let b = pack(hard_tree())
  assert_eq(a.length(), b.length())
  assert_eq(crc32(a), crc32(b))
  for i in 0..<a.length() {
    assert_eq(a[i], b[i])
  }
}

// ---------------------------------------------------------- 压缩与索引

///|
test "compression: repetitive data shrinks, fallback for random" {
  let tree = big_text_tree()
  let packed = pack(tree)
  let plain = pack_with(tree, PackOptions::new(compress=false))
  assert_true(parse(packed).is_compressed())
  assert_true(packed.length() * 4 < plain.length())
  assert_eq(parse(packed).get("doc"), parse(plain).get("doc"))
  // 伪随机不可压缩载荷：自动回退未压缩且往返一致。
  let raw : Array[Byte] = []
  let mut state : Int64 = 88172645463325252L
  for _ in 0..<4096 {
    state = state * 6364136223846793005L + 1442695040888963407L
    raw.push(((state >> 33) & 0xFFL).to_int().to_byte())
  }
  let random_tree = Node::dir("root", [
    Node::new("noise", Bitmap(Bytes::from_array(raw))),
  ])
  let archive = parse(pack(random_tree))
  assert_true(!archive.is_compressed())
  assert_eq(archive.get("noise"), Some(Bitmap(Bytes::from_array(raw))))
}

///|
test "persisted index matches built index" {
  let tree = hard_tree()
  let with_index = parse(pack(tree))
  let without = parse(pack_with(tree, PackOptions::new(persist_index=false)))
  assert_true(with_index.has_persisted_index())
  assert_true(!without.has_persisted_index())
  assert_eq(with_index.paths(), without.paths())
  for path in with_index.paths() {
    assert_eq(with_index.get(path), without.get(path))
  }
}

///|
test "legacy v1 files still parse" {
  let data = pack_legacy_v1(hard_tree())
  assert_eq(data[4].to_int(), 1)
  let archive = parse(data)
  assert_eq(archive.version(), 1)
  assert_true(!archive.is_compressed())
  assert_true(!archive.has_persisted_index())
  assert_eq(
    archive.get("info/path"),
    Some(Str("Effect/CharacterEff.img/1112916")),
  )
  assert_eq(archive.get("info/z"), Some(Integer(-1L)))
  assert_eq(archive.paths(), parse(pack(hard_tree())).paths())
}

// ---------------------------------------------------------- JSON 精度与深度

///|
test "json integer precision preserved" {
  let text = "{\"name\":\"root\",\"type\":\"none\",\"children\":[" +
    "{\"name\":\"max\",\"type\":\"integer\",\"value\":9223372036854775807}," +
    "{\"name\":\"min\",\"type\":\"integer\",\"value\":-9223372036854775808}]}"
  let tree = node_from_json_text(text)
  let archive = parse(pack(tree))
  assert_eq(archive.get("max"), Some(Integer(9223372036854775807L)))
  assert_eq(archive.get("min"), Some(Integer(-9223372036854775807L - 1L)))
  let out = node_to_json_text(archive.get_node("").unwrap())
  assert_true(out.contains("9223372036854775807"))
  assert_true(out.contains("-9223372036854775808"))
  // 溢出整数拒绝
  let bad = "{\"name\":\"x\",\"type\":\"integer\",\"value\":9223372036854775808}"
  let result = try node_from_json_text(bad) catch {
    InvalidData(_) => "invalid"
    _ => "other"
  } noraise {
    _ => "ok"
  }
  assert_eq(result, "invalid")
}

///|
test "json deep nesting rejected" {
  let mut text = "{\"name\":\"leaf\",\"type\":\"integer\",\"value\":1}"
  for _ in 0..<600 {
    text = "{\"name\":\"d\",\"type\":\"none\",\"children\":[" + text + "]}"
  }
  let result = try node_from_json_text(text) catch {
    InvalidData(_) => "invalid"
    _ => "other"
  } noraise {
    _ => "ok"
  }
  assert_eq(result, "invalid")
}

///|
test "paths use byte-lexicographic order" {
  // 回归：MoonBit String `<` 非字节字典序，索引序必须跨语言一致。
  let tree = Node::dir("root", [
    Node::dir("info", [
      Node::new("islot", Str("Ri")),
      Node::dir("effect", [Node::new("path", Str("x"))]),
      Node::new("cash", Integer(1L)),
    ]),
  ])
  let archive = parse(pack(tree))
  assert_eq(archive.paths(), [
    "", "info", "info/cash", "info/effect", "info/effect/path", "info/islot",
  ])
  assert_eq(archive.get("info/islot"), Some(Str("Ri")))
  assert_eq(archive.get("info/effect/path"), Some(Str("x")))
}
