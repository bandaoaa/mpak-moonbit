///|
/// 示例：打包一棵戒指资源树，再按路径读回。
/// 运行：moon run cmd/main
fn main {
  let tree = @mpak.Node::dir("01112916.img", [
    @mpak.Node::dir("info", [
      @mpak.Node::new("islot", @mpak.Str("Ri")),
      @mpak.Node::dir("effect", [
        @mpak.Node::new("path", @mpak.Str("Effect/CharacterEff.img/1112916")),
        @mpak.Node::new("z", @mpak.Integer(-1L)),
        @mpak.Node::new("pos", @mpak.Integer(1L)),
      ]),
    ]),
  ])
  let data = @mpak.pack(tree)
  println("packed \{data.length()} bytes")
  let archive = @mpak.parse(data) catch {
    _err => {
      println("parse failed")
      return
    }
  }
  println("nodes: \{archive.node_count()}")
  for path in archive.paths() {
    println("  \{path}")
  }
  match archive.get("info/effect/path") {
    Some(@mpak.Str(path)) => println("info/effect/path = \{path}")
    _ => println("info/effect/path not found")
  }
}
