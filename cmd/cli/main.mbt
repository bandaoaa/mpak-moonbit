///|
/// mpak 命令行工具。
///
/// 用法：
///   moon run cmd/cli -- pack   <input.json>  <output.mpak>
///   moon run cmd/cli -- unpack <input.mpak>  <output.json>
///   moon run cmd/cli -- list   <input.mpak>
///   moon run cmd/cli -- verify <input.mpak>
///   moon run cmd/cli -- get    <input.mpak>  <path>

///|
fn usage() -> Unit {
  println("mpak - binary resource-pack tool")
  println("usage:")
  println("  mpak pack   <input.json> <output.mpak>")
  println("  mpak unpack <input.mpak> <output.json>")
  println("  mpak list   <input.mpak>")
  println("  mpak verify <input.mpak>")
  println("  mpak get    <input.mpak> <path>")
}

///|
fn[T] fail(message : String) -> T {
  println("error: \{message}")
  @env.exit(1)
}

///|
async fn load_archive(path : String) -> @mpak.Archive {
  let data = @fs.read_binary(path) catch { _ => fail("cannot read \{path}") }
  @mpak.parse(data) catch {
    err => fail("invalid mpak file \{path}: \{@mpak.error_message(err)}")
  }
}

///|
async fn run(args : Array[String]) -> Unit {
  // args 含可执行文件前缀，找第一个已知子命令的位置。
  let commands = ["pack", "unpack", "list", "verify", "get", "help"]
  let mut start = -1
  for i, arg in args {
    if commands.contains(arg) {
      start = i
      break
    }
  }
  if start < 0 {
    usage()
    return
  }
  let cmd = args[start]
  let rest = [ for i in (start + 1)..<args.length() => args[i] ]
  match cmd {
    "help" => usage()
    "pack" => {
      if rest.length() != 2 {
        fail("pack needs <input.json> <output.mpak>")
      }
      let text = @fs.read_text(rest[0]) catch {
        _ => fail("cannot read \{rest[0]}")
      }
      let tree = @mpak.node_from_json_text(text) catch {
        err => fail("bad node description: \{@mpak.error_message(err)}")
      }
      let data = @mpak.pack(tree)
      @fs.write_binary(rest[1], data) catch {
        _ => fail("cannot write \{rest[1]}")
      }
      println("packed \{rest[0]} -> \{rest[1]} (\{data.length()} bytes)")
    }
    "unpack" => {
      if rest.length() != 2 {
        fail("unpack needs <input.mpak> <output.json>")
      }
      let archive = load_archive(rest[0])
      let root = archive.get_node("").unwrap()
      @fs.write_text(rest[1], @mpak.node_to_json_text(root) + "\n") catch {
        _ => fail("cannot write \{rest[1]}")
      }
      println(
        "unpacked \{rest[0]} -> \{rest[1]} (\{archive.node_count()} nodes)",
      )
    }
    "list" => {
      if rest.length() != 1 {
        fail("list needs <input.mpak>")
      }
      let archive = load_archive(rest[0])
      for path in archive.paths() {
        if path != "" {
          println(path)
        }
      }
    }
    "verify" => {
      if rest.length() != 1 {
        fail("verify needs <input.mpak>")
      }
      let archive = load_archive(rest[0])
      println("ok: \{rest[0]} (\{archive.node_count()} nodes, crc verified)")
    }
    "get" => {
      if rest.length() != 2 {
        fail("get needs <input.mpak> <path>")
      }
      let archive = load_archive(rest[0])
      match archive.get(rest[1]) {
        Some(value) => println(@mpak.format_value(value))
        None => fail("path not found: \{rest[1]}")
      }
    }
    _ => usage()
  }
}

///|
async fn main {
  run(@env.args())
}
