/// 节点树与 JSON 描述之间的转换，CLI 的输入/输出格式。
///
/// JSON 形状（与 examples/ring.json 一致）：
///   { "name": "effect", "type": "none", "children": [ ... ] }
///   { "name": "path", "type": "string", "value": "Effect/..." }
///   { "name": "z", "type": "integer", "value": -1 }
///   { "name": "scale", "type": "real", "value": 1.5 }
///   { "name": "origin", "type": "vector", "value": [-10, 25] }
///   { "name": "icon", "type": "bitmap", "value": "89504e47" }  // hex
///   { "name": "sound", "type": "audio", "value": "52494646" }  // hex

///|
fn hex_encode(data : Bytes) -> String {
  let digits = "0123456789abcdef"
  let mut out = ""
  for b in data {
    let v = b.to_int()
    out = out +
      digits[v >> 4:(v >> 4) + 1].to_owned() +
      digits[v & 0xF:(v & 0xF) + 1].to_owned()
  }
  out
}

///|
fn hex_decode(s : String) -> Bytes raise MpakError {
  fn digit(unit : UInt16) -> Int32 raise MpakError {
    let c = unit.to_int()
    if c >= '0'.to_int() && c <= '9'.to_int() {
      c - '0'.to_int()
    } else if c >= 'a'.to_int() && c <= 'f'.to_int() {
      c - 'a'.to_int() + 10
    } else if c >= 'A'.to_int() && c <= 'F'.to_int() {
      c - 'A'.to_int() + 10
    } else {
      raise InvalidData("bad hex digit")
    }
  }
  if s.length() % 2 != 0 {
    raise InvalidData("hex string must have even length")
  }
  let out : Array[Byte] = []
  let mut i = 0
  while i < s.length() {
    out.push(((digit(s[i]) << 4) | digit(s[i + 1])).to_byte())
    i += 2
  }
  Bytes::from_array(out)
}

///|
fn json_field(obj : Map[String, @json.Json], key : String) -> @json.Json? {
  obj.get(key)
}

///|
/// 从 JSON 数字的原始文本精确解析 Int64（避免 Double 精度丢失）。
/// 文本含小数点/指数时返回 None，交给调用方走浮点路径校验。
fn parse_i64_text(text : String) -> Int64? {
  if text == "-9223372036854775808" {
    return Some(-9223372036854775807L - 1L)
  }
  let mut i = 0
  let mut neg = false
  if i < text.length() && text[i].to_int() == '-'.to_int() {
    neg = true
    i += 1
  }
  if i >= text.length() {
    return None
  }
  let mut value : Int64 = 0L
  while i < text.length() {
    let c = text[i].to_int()
    if c < '0'.to_int() || c > '9'.to_int() {
      return None
    }
    let digit = (c - '0'.to_int()).to_int64()
    // 溢出检查：value*10+digit 不得超过 Int64 范围。
    if value > (9223372036854775807L - digit) / 10L {
      return None
    }
    value = value * 10L + digit
    i += 1
  }
  Some(if neg { -value } else { value })
}

///|
fn json_to_i64(json : @json.Json) -> Int64? {
  match json {
    Number(n, repr~) =>
      match repr {
        Some(text) =>
          match parse_i64_text(text) {
            Some(v) => Some(v)
            // 含小数点/指数的写法（如 1.0、1e3）走浮点整数校验；
            // 纯整数文本解析失败即溢出，直接拒绝。
            None =>
              if text.contains(".") || text.contains("e") || text.contains("E") {
                if n == n.trunc() &&
                  n >= -9223372036854775808.0 &&
                  n < 9223372036854775808.0 {
                  Some(n.to_int64())
                } else {
                  None
                }
              } else {
                None
              }
          }
        None =>
          if n == n.trunc() &&
            n >= -9223372036854775808.0 &&
            n < 9223372036854775808.0 {
            Some(n.to_int64())
          } else {
            None
          }
      }
    _ => None
  }
}

///|
fn node_from_json(json : @json.Json, depth : Int32) -> Node raise MpakError {
  if depth > MAX_DEPTH {
    raise InvalidData("JSON tree deeper than \{MAX_DEPTH}")
  }
  match json {
    Object(obj) => {
      let name = match json_field(obj, "name") {
        Some(String(s)) => s
        _ => raise InvalidData("node missing string field \"name\"")
      }
      validate_name(name)
      let ty = match json_field(obj, "type") {
        Some(String(s)) => s
        _ => "none"
      }
      let value_json = json_field(obj, "value")
      let value : NodeValue = match ty {
        "none" => None
        "integer" =>
          match value_json {
            Some(v) =>
              match json_to_i64(v) {
                Some(n) => Integer(n)
                None =>
                  raise InvalidData("integer node \{name} needs an Int64 value")
              }
            None =>
              raise InvalidData("integer node \{name} needs numeric value")
          }
        "real" =>
          match value_json {
            Some(Number(n, ..)) => Real(n)
            _ => raise InvalidData("real node \{name} needs numeric value")
          }
        "string" =>
          match value_json {
            Some(String(s)) => Str(s)
            _ => raise InvalidData("string node \{name} needs string value")
          }
        "vector" =>
          match value_json {
            Some(Array([jx, jy])) =>
              match (json_to_i64(jx), json_to_i64(jy)) {
                (Some(x), Some(y)) =>
                  if x >= -2147483648L &&
                    x <= 2147483647L &&
                    y >= -2147483648L &&
                    y <= 2147483647L {
                    Vector(x.to_int(), y.to_int())
                  } else {
                    raise InvalidData(
                      "vector node \{name} component out of Int32 range",
                    )
                  }
                _ => raise InvalidData("vector node \{name} needs [x, y] value")
              }
            _ => raise InvalidData("vector node \{name} needs [x, y] value")
          }
        "bitmap" =>
          match value_json {
            Some(String(s)) => Bitmap(hex_decode(s))
            _ => raise InvalidData("bitmap node \{name} needs hex value")
          }
        "audio" =>
          match value_json {
            Some(String(s)) => Audio(hex_decode(s))
            _ => raise InvalidData("audio node \{name} needs hex value")
          }
        _ => raise InvalidData("unknown node type: \{ty}")
      }
      let children : Array[Node] = []
      match json_field(obj, "children") {
        Some(Array(items)) => {
          if items.length() > 65535 {
            raise InvalidData("too many children under \{name}")
          }
          for item in items {
            children.push(node_from_json(item, depth + 1))
          }
        }
        Some(_) => raise InvalidData("children of \{name} must be an array")
        None => ()
      }
      { name, value, children, }
    }
    _ => raise InvalidData("node must be a JSON object")
  }
}

///|
/// 从 JSON 文本解析节点树（CLI `pack` 的输入）。
pub fn node_from_json_text(text : String) -> Node raise MpakError {
  let json = @json.parse(text) catch { _ => raise InvalidData("invalid JSON") }
  node_from_json(json, 0)
}

///|
fn node_to_json(node : Node) -> @json.Json {
  let obj : Map[String, @json.Json] = Map([])
  obj["name"] = @json.Json::string(node.name)
  let (ty, value) : (String, @json.Json?) = match node.value {
    None => ("none", None)
    Integer(v) =>
      ("integer", Some(@json.Json::number(v.to_double(), repr=v.to_string())))
    Real(v) => ("real", Some(@json.Json::number(v)))
    Str(s) => ("string", Some(@json.Json::string(s)))
    Vector(x, y) =>
      (
        "vector",
        Some(
          @json.Json::array([
            @json.Json::number(x.to_double()),
            @json.Json::number(y.to_double()),
          ]),
        ),
      )
    Bitmap(raw) => ("bitmap", Some(@json.Json::string(hex_encode(raw))))
    Audio(raw) => ("audio", Some(@json.Json::string(hex_encode(raw))))
  }
  obj["type"] = @json.Json::string(ty)
  match value {
    Some(v) => obj["value"] = v
    None => ()
  }
  if node.children.length() > 0 {
    obj["children"] = @json.Json::array(
      [
        for child in node.children => node_to_json(child)
      ],
    )
  }
  @json.Json::object(obj)
}

///|
/// 把节点树输出为 JSON 文本（CLI `unpack` 的输出，2 空格缩进）。
pub fn node_to_json_text(node : Node) -> String {
  node_to_json(node).stringify(indent=2)
}

///|
/// 把节点值格式化成一行文本，CLI `get` 使用。
pub fn format_value(value : NodeValue) -> String {
  match value {
    None => "(none)"
    Integer(v) => v.to_string()
    Real(v) => v.to_string()
    Str(s) => s
    Vector(x, y) => "(\{x}, \{y})"
    Bitmap(raw) => "bitmap \{raw.length()} bytes: \{hex_encode(raw)}"
    Audio(raw) => "audio \{raw.length()} bytes: \{hex_encode(raw)}"
  }
}
