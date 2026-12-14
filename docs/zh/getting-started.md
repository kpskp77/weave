# 开始使用

## 安装

weave 和它依赖的每个库都以 xmake 包的形式发布在同一个仓库
[`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo)：

| 包 | 内容 | 由谁引入 |
|---|---|---|
| `weave` | `include/weave/*.hpp` 与 `libweave.so` | 使用方 |
| `simlog` | 所有诊断日志和可选 trace 背后的日志器，时间戳取自仿真时间 | `weave`——公共链接，因此只依赖 weave 就够了 |
| `svdpi` | SystemVerilog DPI-C 头文件 | `backend = "svdpi"` 的 `weave`（默认） |
| `systemc` | Accellera SystemC 类库 | `backend = "systemc"` 的 `weave` |

把仓库加到全局：

```console
$ xrepo add-repo eda https://github.com/kpskp77/xmake-repo.git
```

或者只加进项目的 `xmake.lua`：

```lua
add_repositories("eda https://github.com/kpskp77/xmake-repo.git")
```

接着依赖 weave。`backend` 配置决定它针对哪个内核构建，同时引入对应的包：

```lua
add_requires("weave 0.1.0", { configs = { backend = "svdpi" } })  -- 或者 backend = "systemc"

target("my_test")
    set_languages("c++17")
    set_kind("shared")          -- SVDPI：仿真器用 -sv_lib 加载这个目标
    add_files("src/*.cpp")
    add_packages("weave")
```

`add_packages("weave")` 会提供头文件目录、库本身以及传递的链接关系。环境要求：xmake >= 2.8、
支持 C++17 的编译器，以及 CMake（包的制作脚本通过它构建）。

有两件事包不管：

- **SVDPI 后端的 SystemVerilog 一侧。** `sv/weave_pkg.sv` 跟着 weave 源码树发布，不在包里（包只
  安装头文件和库）。把它和 testbench 一起编译，在 testbench 里 `import weave_pkg::*;`，再调用
  `weave_run(status)` 启动整次运行。testbench 需要 `+incdir+<weave>/sv`，两个 recipe 运行器都会
  传这个参数。
- **运行时的库搜索路径。** `simlog` 和 `systemc` 都是动态库，凡是加载 `libweave.so` 的进程（`simv`
  也在内）都得能找到它们：用 `xmake run` 启动，它会把包的库目录放进 `LD_LIBRARY_PATH`；或者自己
  导出这些目录。

各后端的集成细节（包括 `sc_main` 怎么写）见[后端](backends.md)。

## 从源码构建本仓库

```bash
just test-all     # 语义自检：构建每个 weave_smoke_* payload，再用 xmake run
                  # 逐个运行，每个后端各一次
just example-all  # 示例回归：systemc 与 svdpi 两个后端一起跑
```

两者分工不同，都不能省：`tests/` 里的断言体和 `examples/` 里的程序从不编进对方的 payload。示例
完全按使用方的方式构建，只用公共头、链接 `libweave.so`，真正跨越 DSO 边界。产物位于
`build/<plat>/<arch>/<mode>/`。没有 VCS/IES 时，SVDPI 运行脚本打印 SKIP 并返回 0，等同于只做编译
检查。

payload 只能通过 `xmake run` 运行，它负责注入包的 `LD_LIBRARY_PATH`。直接跑 `simv` 或 payload
时，除非自己导出了这些目录，否则加载器找不到包目录。

## 选择后端

| 宏 | 后端 | bootstrap 入口 | 状态 |
|---|---|---|---|
| `WEAVE_BACKEND_SVDPI`（默认） | SystemVerilog DPI（VCS/IES/Xcelium） | `extern "C" void weave_start_()`，由 `sv/weave_run.svh` 里的 `weave_run` 任务调用 | 已在真实 VCS 内核上验证（weave_smoke_svdpi_vcs；没有 VCS 时自动 SKIP） |
| `WEAVE_BACKEND_SYSTEMC` | SystemC（xmake-repo 3.0.2） | `int weave::sc::run()`，由 `sc_main` 调用 | 已在真实内核上验证（weave_smoke_sc） |

切换：

```bash
xmake f --backend=systemc && xmake   # 默认是 svdpi
```

手工构建时定义对应的宏即可。一个宏都不定义时，`src/core/config.hpp` 默认走 SVDPI。选择只发生在
编译期：库里只编进一个适配器，公共头从不对它分支。

## 语言标准

整个仓库以 **C++17** 为最低标准（`xmake.lua` 里的 `set_languages("c++17")` 是唯一的开关）：库本身
按 C++17 构建，公共能力在 C++17 下必须完整可用。**更新的标准同样支持**：调用方可以给自己的翻译
单元选 `-std=c++20` / `c++23` / `c++2c`，公共头已验证能在 C++17/20/23 下干净编译。

- **C++17 已经完整**：没有任何公共头把 C++20+ 的特性当作必需（`CancelledError::msg()` 是
  `std::optional<std::string_view>`，`wait` 的超时参数是 `std::optional<duration>`）。
- **更新的标准照样能用**：公共头避开了语义随标准版本变化、或者已被弃用和移除的构造，所以改
  `-std=` 既不引入警告，也不改变行为。
- **不用 C++20 协程是设计决策，不是标准限制**：挂起由仿真内核负责，与标准版本无关。

## 下一步

- [概念](concepts.md)——任务是什么、挂起发生在哪里、取消怎样送达。
- [C++ ↔ asyncio](asyncio.md)——完整映射表与五处结构性差异。
- [常见任务](recipes.md)——第一个测试、并发、超时、数据传递、排查挂死。
- [架构](architecture.md)——为什么实现是这个形状。
