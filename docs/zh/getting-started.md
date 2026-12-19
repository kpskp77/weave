# 开始使用

## 安装

weave 与它依赖的每个库都发布成 xmake 包，放在同一个仓库
[`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo) 里：

| 包 | 内容 | 由谁引入 |
|---|---|---|
| `weave` | `include/weave/*.hpp` 与 `libweave.so` | 你 |
| `simlog` | 每条诊断日志和可选 trace 都由它打印，时间戳取自仿真时间 | `weave`（公共链接，依赖它即可） |
| `svdpi` | SystemVerilog DPI-C 头文件 | `backend = "svdpi"` 的 `weave`（默认） |
| `systemc` | Accellera SystemC 类库 | `backend = "systemc"` 的 `weave` |

把仓库加到全局：

```console
$ xrepo add-repo eda https://github.com/kpskp77/xmake-repo.git
```

或者只在项目里加，写在 `xmake.lua`：

```lua
add_repositories("eda https://github.com/kpskp77/xmake-repo.git")
```

然后依赖 weave。`backend` 配置决定它针对哪个内核构建，并顺带引入对应的包：

```lua
add_requires("weave 0.1.0", { configs = { backend = "svdpi" } })  -- 或者 backend = "systemc"

target("my_test")
    set_languages("c++17")
    set_kind("shared")          -- SVDPI：仿真器用 -sv_lib 加载这个目标
    add_files("src/*.cpp")
    add_packages("weave")
```

`add_packages("weave")` 负责头文件目录、库本身，以及传递下来的链接关系。要求 xmake >= 2.8、
支持 C++17 的编译器以及 CMake；包的制作脚本经 CMake 构建。

有两件事包不管：

- **SVDPI 后端的 SystemVerilog 那一侧。** `sv/weave/weave_pkg.sv` 随 weave 源码树发布，不在包里；包
  只装头文件和库。把这个文件编译一次，和你的 testbench 放在一起，在 testbench 里 `import weave_pkg::*;`，再调用
  `weave_run(status)` 启动整次运行。它包含的片段路径是 `weave/*.svh`，所以编译命令要加
  `+incdir+<weave>/sv`，两个 recipe 运行器都传了这个参数。如果流程把 package 和 testbench 放在同一个编译单元里，
  加了这个 incdir 后也可以写一次 `` `include "weave/weave_pkg.sv"``；这种流程里不要再单独编译 package 文件。
- **运行时的库路径。** `simlog` 和 `systemc` 都是动态库，所以凡是要加载 `libweave.so` 的进程
  （`simv` 也算）都得找到它们。用 `xmake run` 启动，它把包的库目录塞进 `LD_LIBRARY_PATH`；也可以
  自己导出这些目录。

包括 `sc_main` 在内的后端集成方式见[后端](backends.md)。

## 从源码构建本仓库

```bash
just test-all     # 语义自检：构建每个 weave_smoke_* payload，再用 xmake run
                  # 逐个运行，每个后端各一次
just example-all  # 示例回归：systemc 与 svdpi 两个后端一起跑
```

这两条命令分工不同，都不能省。`tests/` 里的断言体和 `examples/` 里的程序，从不编进对方的
payload。示例按使用方的方式构建：只用公共头，链接 `libweave.so`，真正跨过 DSO 边界。产物落在
`build/<plat>/<arch>/<mode>/`。没有 VCS/IES 时，SVDPI 运行脚本打印 SKIP 并返回 0，等同于只做编译
检查。

payload 一律通过 `xmake run` 运行，由它注入包的 `LD_LIBRARY_PATH`。直接跑 `simv` 或 payload，
加载器就找不到包目录，除非你自己导出过。

## 选择后端

| 宏 | 后端 | 引导入口 | 状态 |
|---|---|---|---|
| `WEAVE_BACKEND_SVDPI`（默认） | SystemVerilog DPI（VCS/IES/Xcelium） | `extern "C" void weave_start_()`，由 `sv/weave/run.svh` 里的 `weave_run` 任务调用 | 已在真实 VCS 内核上跑通（weave_smoke_svdpi_vcs；没有 VCS 时自动 SKIP） |
| `WEAVE_BACKEND_SYSTEMC` | SystemC（xmake-repo 3.0.2） | `int weave::sc::run()`，由 `sc_main` 调用 | 已在真实内核上跑通（weave_smoke_sc） |

切换方式：

```bash
xmake f --backend=systemc && xmake   # 默认是 svdpi
```

手工构建时，定义对应的宏就行。一个都不定义，`src/core/config.hpp` 默认选 SVDPI。选择只发生在
编译期：库里只编进一个适配器，公共头从不因此分支。

## 语言标准

整个仓库以 **C++17** 为下限，唯一的开关是 `xmake.lua` 里的 `set_languages("c++17")`。库本身按
C++17 构建，公共能力在 C++17 下必须完整。**更新的标准也支持**：你可以给自己的翻译单元挑
`-std=c++20` / `c++23` / `c++2c`；公共头在 C++17/20/23 下都验证过，编译干净。

- **17 下已经齐全**：没有哪个公共头把 C++20+ 的特性当成必需（`CancelledError::msg()` 返回
  `std::optional<std::string_view>`，`wait` 的超时是 `std::optional<duration>`）。
- **新标准照样能用**：公共头避开了随标准版本改语义的构造，也避开了已弃用或已移除的构造。改
  `-std=` 不会带来警告，也不会改变行为。
- **不用 C++20 协程是设计决定，不是标准限制**：挂起由仿真内核承担，跟标准版本无关。

## 下一步

- [概念](concepts.md)：任务是什么，挂起发生在哪里，取消怎么落地。
- [C++ ↔ asyncio](asyncio.md)：完整映射表与五处结构性差异。
- [常见任务](recipes.md)：第一个测试、并发、超时、数据传递、排查挂死。
- [架构](architecture.md)：实现为什么长成这样。
