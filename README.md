# mpak-moonbit

面向游戏资源树的二进制打包格式 **.mpak** 的 MoonBit 实现：节点树模型、路径索引、CRC32 校验、按路径随机读取。

游戏客户端的资源（装备、特效、UI 等）通常以节点树组织，每个节点有类型和子节点，运行时按路径（如 `info/effect/path`）读取。现有容器格式老旧、解析慢、缺乏完整性校验。mpak 用一种简单、定长记录、带索引的二进制布局替代它，节点类型与客户端 `nl::node::type` 一一对应，方便后续把读取后端换到 C++ 客户端而不动游戏代码。

## 特性

- 节点类型：`none / integer / real / string / vector / bitmap / audio`
- 路径索引：打开时构建并排序，`get("info/effect/path")` 走二分搜索，不必整包展开
- CRC32：覆盖文件头之后全部字节，损坏或截断可检出（与 zlib.crc32 一致）
- 子节点在节点数组中连续存放（广度优先），遍历形状与客户端节点树一致
- 纯 MoonBit 实现，无第三方依赖（仅标准库 `encoding/utf8`）

## 快速开始

安装 [MoonBit 工具链](https://www.moonbitlang.com/download) 后：

```bash
moon check        # 类型检查
moon test         # 运行测试（9 个：往返、缺失路径、子树、损坏检测、JSON 编解码等）
moon run cmd/main # 运行示例：打包戒指资源树并按路径读回
```

示例输出：

```
packed 324 bytes
nodes: 7
info/effect/path = Effect/CharacterEff.img/1112916
```

## CLI

```bash
moon run cmd/cli -- pack   examples/ring.json ring.mpak   # JSON 描述 -> .mpak
moon run cmd/cli -- verify ring.mpak                      # 校验 magic/版本/CRC
moon run cmd/cli -- list   ring.mpak                      # 列出全部路径
moon run cmd/cli -- get    ring.mpak info/effect/path     # 按路径读值
moon run cmd/cli -- unpack ring.mpak ring.json            # .mpak -> JSON 描述
```

实际输出：

```
$ moon run cmd/cli -- pack examples/ring.json ring.mpak
packed examples/ring.json -> ring.mpak (475 bytes)
$ moon run cmd/cli -- verify ring.mpak
ok: ring.mpak (11 nodes, crc verified)
$ moon run cmd/cli -- get ring.mpak info/effect/path
Effect/CharacterEff.img/1112916
$ moon run cmd/cli -- get ring.mpak info/effect/z
-1
```

JSON 描述格式见 `examples/ring.json`：每个节点含 `name`、`type`
（none/integer/real/string/vector/bitmap/audio）、可选 `value`
（vector 为 `[x, y]`，bitmap/audio 为 hex 字符串）和可选 `children`。
`unpack` 输出同格式 JSON，重新 `pack` 得到字节一致的 .mpak（已验证）。
路径不存在或文件损坏时 CLI 以非零状态退出并打印原因，如
`error: invalid mpak file ring.mpak: crc mismatch (file corrupted)`。

## 库用法

```moonbit
let tree = @mpak.Node::dir("01112916.img", [
  @mpak.Node::dir("info", [
    @mpak.Node::new("islot", @mpak.Str("Ri")),
    @mpak.Node::dir("effect", [
      @mpak.Node::new("path", @mpak.Str("Effect/CharacterEff.img/1112916")),
      @mpak.Node::new("z", @mpak.Integer(-1L)),
    ]),
  ]),
])
let data = @mpak.pack(tree)          // 节点树 -> Bytes
let archive = @mpak.parse(data)      // Bytes -> Archive（校验 magic/版本/CRC）
archive.get("info/effect/path")      // Some(Str("Effect/CharacterEff.img/1112916"))
archive.get_node("info/effect")      // 整棵子树
archive.paths()                      // 全部路径（已排序）
```

`parse` 失败时抛出 `MpakError`：`BadMagic` / `UnsupportedVersion` / `CrcMismatch` / `Truncated` / `InvalidData`。

## 格式规范概要（v1）

全部小端。

| 段 | 内容 |
|---|---|
| header（32B） | magic `"MPAK"`、u16 version、u16 flags、u32 node_count、u32 string_count、u32 nodes_offset、u32 strings_offset、u32 blob_offset、u32 crc32（覆盖 header 之后全部字节） |
| nodes | 每条 24B：u32 name_string_id、u8 type、u8 reserved、u16 child_count、u32 first_child_index、u32 blob_offset、i64 payload |
| strings | 每条 8B：u32 offset、u32 length，指向 blob 中的驻留字符串（节点名去重） |
| blob | 字符串字节 + string/bitmap/audio 载荷 |

payload 语义：`integer` 存值本身；`vector` 低 32 位 x、高 32 位 y；`real` 存 IEEE754 双精度位模式；`string/bitmap/audio` 存 blob 中的字节长度，起始位置在 blob_offset。

flags bit0 预留表示 blob 压缩；v1 未压缩（flags=0）。早期 Python 原型用 zlib 压缩 blob，本实现先保证格式与语义稳定，压缩在后续版本加入。

## 目录结构

```
src/mpak.mbt         库实现：节点模型、打包、解析、路径索引、CRC32
src/codec.mbt        节点树 <-> JSON 描述转换、值格式化
src/mpak_wbtest.mbt  核心库测试
src/codec_wbtest.mbt JSON 编解码测试
cmd/main/main.mbt    可运行示例（moon run cmd/main）
cmd/cli/main.mbt     CLI：pack / unpack / list / verify / get
examples/ring.json   示例资源树（JSON 描述，CLI 输入格式）
```

## 路线图

- [x] CLI：pack / unpack / list / verify / get（从 JSON 描述打包）
- [ ] blob 压缩（flags bit0）
- [ ] 路径索引落盘，打开时免构建
- [ ] 与 C++ 客户端读取后端对接验证

## 许可证

MIT，见 [LICENSE](LICENSE)。
