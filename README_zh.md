# Weave

[English](README.md) | 简体中文

**C++ 测试逻辑与 EDA 仿真内核之间的行为编排层**。API 参照 Python asyncio 设计，但不使用 C++20
协程：阻塞语义完全由后端承载——每个任务都运行在仿真进程上下文（SV process 或 SystemC SC_THREAD）
里，`sleep`/`wait` 经后端的挂起点冻结整个 C++ 调用栈。

由这一个前提推出其余全部：任一 CPU 瞬间只有一个任务在跑，两个阻塞点之间的代码天然原子、不需要加锁；
取消是协作式的，从不杀进程；时间一律是仿真时间。asyncio 对照表、五处结构性差异与已知偏差都在同一页：
[C++ ↔ asyncio](docs/zh/asyncio.md)。

weave 只做行为编排。DUT 信号访问、总线 driver/monitor、UVM 组件、transaction 与覆盖率、TLM 建模
以及仿真内核本身，都交给 SystemVerilog/UVM/SystemC；边界清单见[定位](docs/zh/positioning.md)。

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

weave 与它依赖的库都是 xmake 包，发布在 [`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo)。
仓库注册一次即可——全局用 `xrepo add-repo eda https://github.com/kpskp77/xmake-repo.git`，或在
`xmake.lua` 里按项目注册：

```lua
add_repositories("eda https://github.com/kpskp77/xmake-repo.git")

add_requires("weave 0.1.0", { configs = { backend = "svdpi" } })  -- 或者 backend = "systemc"

target("my_test")
    set_languages("c++17")
    set_kind("shared")          -- SVDPI：仿真器用 -sv_lib 加载这个目标
    add_files("src/*.cpp")
    add_packages("weave")
```

环境要求：xmake >= 2.8、支持 C++17 的编译器、CMake（包的制作脚本用它构建）。包不替你做三件事：
SVDPI 边界的 SystemVerilog 一侧随源码树发布、不随包安装，`libweave.so` 的动态依赖要在加载器搜索
路径上，testbench 还要调用 bootstrap 入口点。这些以及从源码构建本仓库，都在
[开始使用](docs/zh/getting-started.md)。

## 文档

渲染好的站点：<https://kpskp77.github.io/weave/>。

| 页面 | 回答什么 |
|---|---|
| [开始使用](docs/zh/getting-started.md) | 安装、构建、运行、切换后端、C++17 |
| [概念](docs/zh/concepts.md) | 模型：任务、挂起点、时间、取消、失败 |
| [C++ ↔ asyncio](docs/zh/asyncio.md) | 完整映射表、模型差异、已知偏差 |
| [常见任务](docs/zh/recipes.md) | 第一个测试、并发、超时、数据传递、排查挂死 |
| [API 参考](docs/zh/api/index.md) | 每个公开头一页，按 include 顺序 |
| [架构](docs/zh/architecture.md) | 为什么实现是这个形状 |
| [后端](docs/zh/backends.md) | DPI 协议、SystemC 集成、ABI 说明 |
| [定位](docs/zh/positioning.md) | weave 不提供什么，以及会撞上的限制 |

## 构建与运行

```bash
just test-all     # 语义自检：构建 smoke payload，并通过 xmake run 逐个运行 weave_smoke_*（每个后端各跑一次）
just example-all  # 示例回归：一次跑通 systemc 与 svdpi 两个后端
```

两者都不能省：`tests/` 中的断言体与 `examples/` 中的程序永远不会被编译进对方的 payload；示例完全
按用户的方式构建（只用公共头、链接 `libweave.so`，真正跨越 DSO 边界）。产物位于
`build/<plat>/<arch>/<mode>/`；没有 VCS/IES 时，SVDPI 运行脚本会打印 SKIP 并返回 0（等价于只做编译
检查）。后端切换与 SystemC 入口点见[后端](docs/zh/backends.md)。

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

库与公共头以 **C++17** 为最低标准：17 即已完整（没有任何公共头把 C++20+ 的特性当作必需），更新的
标准可用于你自己的翻译单元，而不用协程是设计决策、不是标准限制。详见
[开始使用](docs/zh/getting-started.md#语言标准)。
