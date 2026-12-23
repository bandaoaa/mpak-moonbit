///|
fn sample_tree() -> Node {
  Node::dir("01112916.img", [
    Node::dir("info", [
      Node::new("islot", Str("Ri")),
      Node::new("cash", Integer(1L)),
      Node::dir("effect", [
        Node::new("path", Str("Effect/CharacterEff.img/1112916")),
        Node::new("z", Integer(-1L)),
        Node::new("pos", Integer(1L)),
        Node::new("fixed", Integer(1L)),
        Node::new("animate", Integer(1L)),
      ]),
    ]),
    Node::new("origin", Vector(-10, 25)),
    Node::new("scale", Real(1.5)),
    Node::new("icon", Bitmap(b"\x89PNG")),
    Node::new("sound", Audio(b"RIFF")),
  ])
}

///|
test "crc32 known vector" {
  assert_eq(crc32(b"123456789"), 0xCBF43926U)
  assert_eq(crc32(b""), 0U)
}

///|
test "roundtrip by path" {
  let archive = parse(pack(sample_tree()))
  assert_eq(archive.get("info/islot"), Some(Str("Ri")))
  assert_eq(archive.get("info/cash"), Some(Integer(1L)))
  assert_eq(
    archive.get("info/effect/path"),
    Some(Str("Effect/CharacterEff.img/1112916")),
  )
  assert_eq(archive.get("info/effect/z"), Some(Integer(-1L)))
  assert_eq(archive.get("origin"), Some(Vector(-10, 25)))
  assert_eq(archive.get("scale"), Some(Real(1.5)))
  assert_eq(archive.get("icon"), Some(Bitmap(b"\x89PNG")))
  assert_eq(archive.get("sound"), Some(Audio(b"RIFF")))
  assert_eq(archive.get("info"), Some(None))
}

///|
test "missing path" {
  let archive = parse(pack(sample_tree()))
  assert_eq(archive.get("info/nope"), None)
  assert_eq(archive.get_node("nope"), None)
}

///|
test "subtree and paths" {
  let archive = parse(pack(sample_tree()))
  let effect = archive.get_node("info/effect").unwrap()
  assert_eq(effect.children.length(), 5)
  assert_eq(effect.children[0].name, "path")
  let paths = archive.paths()
  assert_eq(paths[0], "")
  assert_true(paths.contains("info/effect/animate"))
}

///|
test "corrupt byte is detected" {
  let data = pack(sample_tree())
  let bytes : Array[Byte] = [ for b in data => b ]
  bytes[bytes.length() - 1] = (bytes[bytes.length() - 1].to_int() ^ 0xFF).to_byte()
  let result = try parse(Bytes::from_array(bytes)) catch {
    CrcMismatch => "crc"
    _ => "other"
  } noraise {
    _ => "ok"
  }
  assert_eq(result, "crc")
}

///|
test "bad magic and truncation" {
  let r1 = try parse(b"XXXX............................") catch {
    BadMagic => "magic"
    _ => "other"
  } noraise {
    _ => "ok"
  }
  assert_eq(r1, "magic")
  let r2 = try parse(b"MP") catch {
    Truncated => "truncated"
    _ => "other"
  } noraise {
    _ => "ok"
  }
  assert_eq(r2, "truncated")
}
