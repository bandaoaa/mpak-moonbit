///|
/// mpak 命令行工具。
///
/// 用法：
///   moon run cmd/cli -- pack   [--compress|--no-compress] [--no-index]
///                              <input.json> <output.mpak>
///   moon run cmd/cli -- unpack <input.mpak> <output.json>
///   moon run cmd/cli -- list   <input.mpak>
///   moon run cmd/cli -- verify <input.mpak>
///   moon run cmd/cli -- get    <input.mpak> <path>
///   moon run cmd/cli -- help
///
/// 成功退出码 0；参数错误退出码 2；文件/数据错误退出码 1。

///|
fn usage() -> Unit {
  println("mpak - binary resource-pack tool")
  println("")
  println("usage:")
  println(
    "  mpak pack [--compress|--no-compress] [--no-index] <input.json> <output.mpak>",
  )
  println("  mpak unpack <input.mpak> <output.json>")
  println("  mpak list <input.mpak>")
  println("  mpak verify <input.mpak>")
  println("  mpak get <input.mpak> <path>")
  println("  mpak help")
  println("")
  println("pack options:")
  println("  --compress     compress the blob with zlib (default;")
  println("                 falls back to stored when it does not shrink)")
  println("  --no-compress  store the blob uncompressed")
  println("  --no-index     do not persist the path index")
  println("")
  println("examples:")
  println("  mpak pack examples/ring.json ring.mpak")
  println("  mpak verify ring.mpak")
  println("  mpak get ring.mpak info/effect/path")
}

///|
fn[T] fail(message : String) -> T {
  println("error: \{message}")
  @env.exit(1)
}

///|
fn[T] fail_usage(message : String) -> T {
  println("error: \{message}")
  println("run `mpak help` for usage")
  @env.exit(2)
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
  let commands = [
    "pack", "unpack", "list", "verify", "get", "help", "--help", "-h",
  ]
  let mut start = -1
  for i, arg in args {
    if commands.contains(arg) {
      start = i
      break
    }
  }
  if start < 0 {
    usage()
    @env.exit(2)
  }
  let cmd = args[start]
  let rest = [ for i in (start + 1)..<args.length() => args[i] ]
  match cmd {
    "help" | "--help" | "-h" => usage()
    "pack" => {
      let mut compress = true
      let mut persist_index = true
      let positional : Array[String] = []
      for arg in rest {
        match arg {
          "--compress" => compress = true
          "--no-compress" => compress = false
          "--no-index" => persist_index = false
          _ =>
            if arg.length() > 1 && arg[0].to_int() == '-'.to_int() {
              fail_usage("unknown pack option: \{arg}")
            } else {
              positional.push(arg)
            }
        }
      }
      if positional.length() != 2 {
        fail_usage("pack needs <input.json> <output.mpak>")
      }
      let text = @fs.read_text(positional[0]) catch {
        _ => fail("cannot read \{positional[0]}")
      }
      let tree = @mpak.node_from_json_text(text) catch {
        err => fail("bad node description: \{@mpak.error_message(err)}")
      }
      let data = @mpak.pack_with(
        tree,
        @mpak.PackOptions::new(compress~, persist_index~),
      ) catch {
        err => fail("cannot pack: \{@mpak.error_message(err)}")
      }
      @fs.write_binary(positional[1], data) catch {
        _ => fail("cannot write \{positional[1]}")
      }
      println(
        "packed \{positional[0]} -> \{positional[1]} (\{data.length()} bytes)",
      )
    }
    "unpack" => {
      if rest.length() != 2 {
        fail_usage("unpack needs <input.mpak> <output.json>")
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
        fail_usage("list needs <input.mpak>")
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
        fail_usage("verify needs <input.mpak>")
      }
      let archive = load_archive(rest[0])
      let compression = if archive.is_compressed() { "zlib" } else { "stored" }
      let index = if archive.has_persisted_index() {
        "persisted index"
      } else {
        "built index"
      }
      println(
        "ok: \{rest[0]} (v\{archive.version()}, \{archive.node_count()} nodes, \{compression}, \{index}, crc verified)",
      )
    }
    "get" => {
      if rest.length() != 2 {
        fail_usage("get needs <input.mpak> <path>")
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
