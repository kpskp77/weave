# Weave

[English](README.md) | 简体中文

weave 是 C++ 测试逻辑与 EDA 仿真内核之间的**行为编排层**。API 借自 Python asyncio，但不用 C++20
协程：阻塞语义全部由后端承担，所以每个任务都跑在仿真进程上下文里（SV process，或者 SystemC 的
SC_THREAD）；`sleep`/`wait` 经后端的阻塞点冻结整个 C++ 调用栈。

其余结论都从这一条前提推出来。任一 CPU 瞬间只有一个任务在跑，两个阻塞点之间的代码天然原子，不必
加锁。取消是协作式的，从不杀进程。时间一律是仿真时间。asyncio 对照表、四处结构性差异和已知偏差
都写在同一页：[C++ ↔ asyncio](docs/zh/asyncio.md)。

weave 只编排行为。这些都由 SystemVerilog/UVM/SystemC 负责：DUT 信号访问、总线 driver 和
monitor、UVM 组件、transaction 与覆盖率、TLM 建模，以及仿真内核本身。边界清单见
[定位](docs/zh/positioning.md)。

## 快速开始

```cpp
#include <weave/weave.hpp>
using namespace weave;
using namespace weave::literals;

WEAVE_TEST(my_test) {
    Event ev;
    auto t1 = create_task("producer", [&] { sleep(100_ns); ev.set(); });
    auto t2 = create_task("consumer", [&] { ev.wait(); /* ... */ });
    wait_for(t1, 1_us);          // 超时则取消该任务并抛 weave::TimeoutError
    gather(t1, t2);
}
```

## 安装

weave 和它依赖的库都以 xmake 包发布，放在同一个仓库
[`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo) 里。仓库只注册一次：全局执行

```console
xrepo add-repo eda https://github.com/kpskp77/xmake-repo.git
```

或者在项目的 `xmake.lua` 里注册：

```lua
add_repositories("eda https://github.com/kpskp77/xmake-repo.git")

add_requires("weave 0.1.0", { configs = { backend = "svdpi" } })  -- 或者 backend = "systemc"

target("my_test")
    set_languages("c++17")
    set_kind("shared")          -- SVDPI：仿真器用 -sv_lib 加载这个目标
    add_files("src/*.cpp")
    add_packages("weave")
```

要求 xmake >= 2.8、支持 C++17 的编译器以及 CMake；包的制作脚本经 CMake 构建。有三件事包不替
你做：SVDPI 边界的 SystemVerilog 一侧跟着源码树发布，不随包安装；`libweave.so` 的动态依赖得在
加载器的搜索路径上；testbench 还必须调用引导入口。这些内容与从源码构建本仓库的步骤，
见[开始使用](docs/zh/getting-started.md)。

## 文档

站点版本：<https://kpskp77.github.io/weave/>。

| 页面 | 回答什么 |
|---|---|
| [开始使用](docs/zh/getting-started.md) | 安装、构建、运行、切换后端、C++17 |
| [概念](docs/zh/concepts.md) | 模型：任务、阻塞点、时间、取消、失败 |
| [C++ ↔ asyncio](docs/zh/asyncio.md) | 完整映射表、模型差异、已知偏差 |
| [常见任务](docs/zh/recipes.md) | 第一个测试、并发、超时、数据传递、排查挂死 |
| [API 参考](docs/zh/api/index.md) | 每个公开头一页，按 include 顺序 |
| [架构](docs/zh/architecture.md) | 实现为什么长成这样 |
| [后端](docs/zh/backends.md) | DPI 协议、SystemC 集成、ABI 说明 |
| [定位](docs/zh/positioning.md) | weave 不提供什么，会撞上哪些限制 |

## 构建与运行

```bash
just test-all     # 语义自检：构建 smoke payload，并通过 xmake run 逐个运行 weave_smoke_*（每个后端各跑一次）
just example-all  # 示例回归：一次跑通 systemc 与 svdpi 两个后端
```

两条都不能省。`tests/` 里的断言体和 `examples/` 里的程序，从不编进对方的 payload。示例按使用方
的方式构建：只用公共头，链接 `libweave.so`，真正跨过 DSO 边界。产物落在
`build/<plat>/<arch>/<mode>/`。没有 VCS/IES 时，SVDPI 运行脚本打印 SKIP 并返回 0，等同于只做编译
检查。后端怎么切换、SystemC 入口点怎么调，见[后端](docs/zh/backends.md)。

## 目录结构

```
include/weave/    公共 API：weave.hpp（伞头）+ time/task/event/locks/semaphore/barrier/queue/
                  sync/debug/sv/test[/sc]
src/core/         与后端无关的核心 + port.hpp 后端契约 + config.hpp（内部宏）
src/backend/      后端适配器（恰好一个，由宏选择）：svdpi.cpp（默认）/ systemc.cpp
sv/               SVDPI 后端协议的 SV 侧（事件表、三路 wait、spawn）
examples/         按领域划分的演示（任务/时间/事件/锁/信号量/屏障/队列/组合子）+ 一个端到端用例
                  （just example-all 回归）
tests/            语义自检断言体 + VCS 运行脚本（tests/run-eda.sh）及其 SV 测试顶层（just test-all 回归）
docs/             站点源文件（开始使用、概念、asyncio、常见任务、架构、后端、定位、api/：每个公开头一页）；
                  zh/ 逐文件镜像中文版；.vitepress/ 是站点构建（just docs-build）
README.md         仓库说明（英文）
README_zh.md      它的中文孪生（本文件）；README 不建站
```

库和公共头以 **C++17** 为下限。17 下能力已经齐全：没有哪个公共头把 C++20+ 的特性当成必需。更新的
标准可以用在你自己的翻译单元里。不用协程是设计决定，不是标准限制。细节见
[开始使用](docs/zh/getting-started.md#语言标准)。
