///|
test "json roundtrip preserves tree" {
  let text =
    #|{"name":"root","type":"none","children":[
    #|  {"name":"info","type":"none","children":[
    #|    {"name":"path","type":"string","value":"Effect/CharacterEff.img/1112916"},
    #|    {"name":"z","type":"integer","value":-1}]},
    #|  {"name":"origin","type":"vector","value":[-10,25]},
    #|  {"name":"scale","type":"real","value":1.5},
    #|  {"name":"icon","type":"bitmap","value":"89504e47"},
    #|  {"name":"sound","type":"audio","value":"52494646"}]}
  let tree = node_from_json_text(text)
  let archive = parse(pack(tree))
  assert_eq(
    archive.get("info/path"),
    Some(Str("Effect/CharacterEff.img/1112916")),
  )
  assert_eq(archive.get("info/z"), Some(Integer(-1L)))
  assert_eq(archive.get("origin"), Some(Vector(-10, 25)))
  assert_eq(archive.get("icon"), Some(Bitmap(b"\x89PNG")))
  // unpack 方向：整树输出 JSON 后再解析，值不变。
  let restored = node_from_json_text(
    node_to_json_text(archive.get_node("").unwrap()),
  )
  let archive2 = parse(pack(restored))
  assert_eq(archive2.get("sound"), Some(Audio(b"RIFF")))
  assert_eq(archive2.get("scale"), Some(Real(1.5)))
}

///|
test "json errors are reported" {
  let cases = [
    "not json", "{\"type\":\"none\"}", "{\"name\":\"x\",\"type\":\"bogus\"}", "{\"name\":\"x\",\"type\":\"integer\",\"value\":\"oops\"}",
    "{\"name\":\"x\",\"type\":\"bitmap\",\"value\":\"zz\"}", "{\"name\":\"x\",\"type\":\"vector\",\"value\":[1]}",
  ]
  for text in cases {
    let result = try node_from_json_text(text) catch {
      InvalidData(_) => "invalid"
      _ => "other"
    } noraise {
      _ => "ok"
    }
    assert_eq(result, "invalid")
  }
}

///|
test "format_value" {
  assert_eq(format_value(Str("Ri")), "Ri")
  assert_eq(format_value(Integer(-1L)), "-1")
  assert_eq(format_value(Vector(-10, 25)), "(-10, 25)")
  assert_eq(format_value(None), "(none)")
  assert_eq(format_value(Bitmap(b"\x89PNG")), "bitmap 4 bytes: 89504e47")
}
