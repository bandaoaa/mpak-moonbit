# mpak-moonbit

面向游戏资源树的二进制打包格式 **.mpak** 的 MoonBit 实现：节点树模型、落盘路径索引、zlib 压缩、CRC32 校验、按路径随机读取，附单头文件 C++ 读取器。

游戏客户端的资源（装备、特效、UI 等）通常以节点树组织，每个节点有类型和子节点，运行时按路径（如 `info/effect/path`）读取。现有容器格式老旧、解析慢、缺乏完整性校验。mpak 用一种简单、定长记录、带索引的二进制布局替代它，节点类型与客户端 `nl::node::type` 一一对应，方便后续把读取后端换到 C++ 客户端而不动游戏代码。

## 特性

- 节点类型：`none / integer / real / string / vector / bitmap / audio`
- 路径索引落盘（v2）：打开时直接使用，不必遍历建索引；`get("info/effect/path")` 走二分搜索。索引按 UTF-8 字节字典序排序，跨语言一致
- blob 压缩（v2，flags bit0）：zlib 压缩，无收益时自动回退未压缩存储
- CRC32：v2 覆盖 header 前 28 字节 + 全部 body，header 字段被篡改也能检出；v1 覆盖 body
- 解析硬化：所有偏移/计数做溢出安全校验，校验类型标签、保留字节、字符串表、载荷范围、子节点范围、树形结构（单亲、无环、全可达、深度上限 512）、同级重名、空名、含 `/` 的名字、落盘索引与树的一致性；损坏输入一律以 `MpakError` 报错，不 panic、不越界读
- 向后兼容：可读 v1 旧文件（无索引、未压缩），写出 v2；`pack_legacy_v1` 可写出 v1 供迁移
- 子节点在节点数组中连续存放（广度优先），遍历形状与客户端节点树一致
- 纯 MoonBit 实现，仅用标准库（`encoding/utf8`、`json`、`compress/zlib`）
- 附单头文件 C++ 读取器 `examples/cpp/mpak_reader.hpp`，与 MoonBit 端逐路径取值一致（已实测比对）

## 快速开始

安装 [MoonBit 工具链](https://www.moonbitlang.com/download) 后：

```bash
moon check        # 类型检查（无警告）
moon test         # 运行测试（32 个：往返、逐字段篡改硬化、压缩、落盘索引、v1 兼容、JSON 精度等）
moon run cmd/main # 运行示例：打包戒指资源树并按路径读回
```

示例输出：

```
packed 430 bytes
nodes: 7
  info
  info/effect
  info/effect/path
  info/effect/pos
  info/effect/z
  info/islot
info/effect/path = Effect/CharacterEff.img/1112916
```

## CLI

```bash
moon run cmd/cli -- pack   examples/ring.json ring.mpak   # JSON 描述 -> .mpak（默认压缩+落盘索引）
moon run cmd/cli -- pack   --no-compress --no-index examples/ring.json ring.mpak
moon run cmd/cli -- verify ring.mpak                      # 校验 magic/版本/CRC/结构
moon run cmd/cli -- list   ring.mpak                      # 列出全部路径
moon run cmd/cli -- get    ring.mpak info/effect/path     # 按路径读值
moon run cmd/cli -- unpack ring.mpak ring.json            # .mpak -> JSON 描述
moon run cmd/cli -- help                                  # 完整用法
```

实际输出：

```
$ moon run cmd/cli -- pack examples/ring.json ring.mpak
packed examples/ring.json -> ring.mpak (642 bytes)
$ moon run cmd/cli -- verify ring.mpak
ok: ring.mpak (v2, 11 nodes, zlib, persisted index, crc verified)
$ moon run cmd/cli -- get ring.mpak info/effect/path
Effect/CharacterEff.img/1112916
$ moon run cmd/cli -- get ring.mpak info/effect/z
-1
```

退出码：成功 0，文件/数据错误 1，参数错误 2。错误信息如
`error: invalid mpak file ring.mpak: crc mismatch (file corrupted)`、
`error: path not found: info/nope`。

JSON 描述格式见 `examples/ring.json`：每个节点含 `name`、`type`
（none/integer/real/string/vector/bitmap/audio）、可选 `value`
（vector 为 `[x, y]`，bitmap/audio 为 hex 字符串）和可选 `children`。
integer 按 Int64 精确解析与输出（不经 Double 中转丢精度）。
`unpack` 输出同格式 JSON，重新 `pack` 得到字节一致的 .mpak（已验证）。

体积参考（实测）：`examples/ring.json` 默认打包 642 字节（压缩+索引）、
`--no-compress` 731 字节、`--no-compress --no-index` 475 字节——小文件里
落盘索引有固定开销，体积优先时可用 `--no-index`。一个人造大文本树
（两份约 18KB 高度重复文本）未压缩 36346 字节、压缩后 515 字节；
真实资源的压缩率取决于数据本身，不可压缩载荷会自动回退未压缩。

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
let data = @mpak.pack(tree)          // 节点树 -> Bytes（v2，压缩+索引）
let archive = @mpak.parse(data)      // Bytes -> Archive（完整校验，v1/v2 均可）
archive.get("info/effect/path")      // Some(Str("Effect/CharacterEff.img/1112916"))
archive.get_node("info/effect")      // 整棵子树
archive.paths()                      // 全部路径（字节字典序，含 root 的 ""）
archive.version()                    // 1 或 2
archive.is_compressed()              // blob 是否 zlib 存储
archive.has_persisted_index()        // 索引是否来自落盘
```

需要控制选项或优雅处理非法树时用 `pack_with`：

```moonbit
let data = @mpak.pack_with(
  tree,
  @mpak.PackOptions::new(compress=false, persist_index=false),
) // 非法树（空名、同级重名、超深、超限）抛 MpakError
```

`pack` 使用默认选项，非法树时 abort。`parse` 失败时抛出 `MpakError`：
`BadMagic` / `UnsupportedVersion` / `CrcMismatch` / `Truncated` / `InvalidData`。

上限（打包与解析一致）：深度 512、节点数 1,000,000、解压后 blob 256 MiB、
节点名 1024 字节、路径 65536 字节、单节点子节点数 65535。

## C++ 读取端

`examples/cpp/mpak_reader.hpp` 是单头文件读取器（依赖 zlib，`-lz`；
定义 `MPAK_NO_ZLIB` 可去掉依赖，但压缩文件会被拒绝），
校验规则与 MoonBit 端镜像，损坏输入抛 `std::runtime_error`。

```bash
g++ -std=c++17 -O2 -Wall -Wextra examples/cpp/main.cpp -lz -o mpak_cpp_example
./mpak_cpp_example ring.mpak info/effect/path info/effect/z
# ok: ring.mpak (v2, 11 nodes, zlib, persisted index, crc verified)
# info/effect/path = Effect/CharacterEff.img/1112916
# info/effect/z = -1
```

已实测：C++ 与 MoonBit CLI 对 ring 包全部 10 条路径的取值逐项一致，
路径列表一致；压缩大文件、v1 旧文件均可读；损坏文件两端都拒绝。

## 格式规范概要（v2，兼容 v1）

全部小端。

| 段 | 内容 |
|---|---|
| header（32B） | magic `"MPAK"`、u16 version、u16 flags、u32 node_count、u32 string_count、u32 nodes_offset、u32 strings_offset、u32 blob_offset、u32 crc32 |
| nodes | 每条 24B：u32 name_string_id、u8 type、u8 reserved(0)、u16 child_count、u32 first_child_index、u32 blob_offset、i64 payload |
| strings | 每条 8B：u32 offset、u32 length，指向 blob 中的驻留节点名（去重） |
| index | 仅 v2 且 flags bit1：每条 12B：u32 path_blob_offset、u32 path_length、u32 node_index；共 node_count 条，按路径 UTF-8 字节字典序严格升序，含 root 的空路径 |
| blob | 驻留字符串字节 + string/bitmap/audio 载荷 + 索引路径字节；flags bit0 时为 u32 原始长度 + zlib 流 |

payload 语义：`integer` 存值本身；`vector` 低 32 位 x、高 32 位 y；
`real` 存 IEEE754 双精度位模式；`string/bitmap/audio` 存 blob 中的字节长度，
起始位置在 blob_offset；其余类型 blob_offset 必须为 0。

flags：bit0 = blob zlib 压缩，bit1 = 落盘索引；其余位必须为 0。
v1 文件 flags 必须为 0、无 index 段、crc32 覆盖 header 之后全部字节；
v2 的 crc32 覆盖 header 前 28 字节 + header 之后全部字节。
节点名非空、不含 `/` 与 NUL；同级不重名；子节点下标恒大于父节点（BFS 布局）。

## 目录结构

```
src/mpak.mbt               库实现：节点模型、打包、解析硬化、压缩、落盘索引、CRC32
src/codec.mbt              节点树 <-> JSON 描述转换、值格式化
src/mpak_wbtest.mbt        核心库测试
src/codec_wbtest.mbt       JSON 编解码测试
src/production_wbtest.mbt  硬化/往返/压缩/索引/v1 兼容测试
cmd/main/main.mbt          可运行示例（moon run cmd/main）
cmd/cli/main.mbt           CLI：pack / unpack / list / verify / get / help
examples/ring.json         示例资源树（JSON 描述，CLI 输入格式）
examples/cpp/              单头文件 C++ 读取器 + 示例程序
CHANGELOG.md               变更记录
```

## 路线图

- [x] CLI：pack / unpack / list / verify / get（从 JSON 描述打包）
- [x] blob 压缩（flags bit0，zlib，无收益自动回退）
- [x] 路径索引落盘，打开时免构建
- [x] 与 C++ 客户端读取后端对接验证（单头文件读取器，逐路径比对一致）
- [ ] 流式/内存映射读取（超大包不整包载入）
- [ ] 增量更新与包合并

## 许可证

MIT，见 [LICENSE](LICENSE)。
