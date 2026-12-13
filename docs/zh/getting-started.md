# 开始使用

## 安装包

weave 与它依赖的每一个库，都以 xmake 包的形式发布在同一个仓库里：
[`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo)。

| 包 | 内容 | 由谁引入 |
|---|---|---|
| `weave` | `include/weave/*.hpp` 与 `libweave.so` | 使用方自己 |
| `simlog` | 所有诊断日志和可选 trace 背后的日志器，时间戳取自仿真时钟 | `weave`——公共链接，所以只依赖 weave 就够了 |
| `svdpi` | SystemVerilog DPI-C 头文件 | `backend = "svdpi"` 的 `weave`（默认） |
| `systemc` | Accellera SystemC 类库 | `backend = "systemc"` 的 `weave` |

仓库注册一次——全局注册，或在 `xmake.lua` 里按项目注册：

```console
$ xrepo add-repo eda https://github.com/kpskp77/xmake-repo.git
```

```lua
add_repositories("eda https://github.com/kpskp77/xmake-repo.git")
```

然后依赖 weave；`backend` 配置决定它针对哪个内核构建，并顺带把对应的包拉进来：

```lua
add_requires("weave 0.1.0", { configs = { backend = "svdpi" } })  -- 或者 backend = "systemc"

target("my_test")
    set_languages("c++17")
    set_kind("shared")          -- SVDPI：仿真器用 -sv_lib 加载这个目标
    add_files("src/*.cpp")
    add_packages("weave")
```

`add_packages("weave")` 会带上头文件目录、库本身以及传递的链接关系。环境要求：xmake >= 2.8、
支持 C++17 的编译器，以及 CMake（包的制作脚本用它构建）。

有两件事包不负责：

- **SVDPI 后端的 SystemVerilog 那一侧。** `sv/weave_pkg.sv` 随 weave 源码树发布，不在包里（包只安装
  头文件和库）：把它和 testbench 一起编译，在 testbench 里 `import weave_pkg::*;`，再调用
  `weave_run(status)` 启动整次运行。testbench 需要 `+incdir+<weave>/sv`；两个 recipe 运行器都会传。
- **运行时的库搜索路径。** `simlog`（以及 `systemc`）是动态库，任何加载 `libweave.so` 的进程——包括
  `simv`——都必须能找到它们：用 `xmake run` 启动（它会把包的库目录放进 `LD_LIBRARY_PATH`），或者
  自己导出同样的目录。

各后端的集成细节（包括 `sc_main` 的写法）见[后端](backends.md)。

## 从源码构建本仓库

```bash
just test-all     # 语义自检：构建每个 weave_smoke_* payload，再用 xmake run
                  # 逐个运行，每个后端各一次
just example-all  # 示例回归：一次跑通 systemc 与 svdpi 两个后端
```

两者分工不同，而且都不能省：`tests/` 中的断言体与 `examples/` 中的程序永远不会被编译进对方的
payload；示例完全按用户的方式构建（只用公共头、链接 `libweave.so`，真正跨越 DSO 边界）。产物位于
`build/<plat>/<arch>/<mode>/`；没有 VCS/IES 时，SVDPI 运行脚本会打印 SKIP 并返回 0（等价于只做编译
检查）。

payload 只经 `xmake run` 运行——它注入包的 `LD_LIBRARY_PATH`；直接跑 `simv` 或 payload，加载器就
找不到包目录，除非你自己导出。

## 选择后端

| 宏 | 后端 | bootstrap 入口 | 状态 |
|---|---|---|---|
| `WEAVE_BACKEND_SVDPI`（默认） | SystemVerilog DPI（VCS/IES/Xcelium） | `extern "C" void weave_start_()`，由 `sv/weave_run.svh` 里的 `weave_run` 任务调用 | 已在真实 VCS 内核上验证（weave_smoke_svdpi_vcs；没有 VCS 时自动 SKIP） |
| `WEAVE_BACKEND_SYSTEMC` | SystemC（xmake-repo 3.0.2） | `int weave::sc::run()`，由 `sc_main` 调用 | 已在真实内核上验证（weave_smoke_sc） |

切换：

```bash
xmake f --backend=systemc && xmake   # 默认是 svdpi
```

手工构建：定义对应的宏即可；一个宏都不定义时，`src/core/config.hpp` 默认走 SVDPI。选择只发生在
编译期：库里只编进一个适配器，公共头从不对它分支。

## 语言标准

整个仓库以 **C++17 作为最低标准**（`xmake.lua` 中的 `set_languages("c++17")` 是唯一的开关）：库本身
以 C++17 构建，公共能力在 C++17 下必须完整。**同时支持更新的标准**：调用方可以为自己的翻译单元选择
`-std=c++20` / `c++23` / `c++2c`，公共头已验证可在 C++17/20/23 下干净编译。

- **C++17 即已完整**：没有任何公共头把 C++20+ 的特性当作必需（`CancelledError::msg()` 是
  `std::optional<std::string_view>`，`wait` 的超时参数是 `std::optional<duration>`）。
- **更新的标准同样可用**：公共头避免了语义随标准版本变化、或已被弃用/移除的构造，因此升级
  `-std=` 不会引入警告，也不会改变行为。
- **不用 C++20 协程是设计决策，而非受标准限制**：挂起由仿真内核负责，与标准版本无关。

## 下一步

- [概念](concepts.md)——任务是什么、挂起发生在哪里、取消怎样送达。
- [C++ ↔ asyncio](asyncio.md)——完整映射表与五处结构性差异。
- [常见任务](recipes.md)——第一个测试、并发、超时、数据传递、排查挂死。
- [架构](architecture.md)——为什么实现是这个形状。
