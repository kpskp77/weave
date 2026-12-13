# Weave（中文版）

[English](README.md) | 简体中文

**C++ 测试逻辑与 EDA 仿真内核之间的行为编排层**。API 参照 Python asyncio 设计，但**不使用 C++20
协程**：阻塞语义完全由后端提供。每个任务都运行在一个仿真进程（SV process 或 SystemC SC_THREAD）
中，`sleep` / `wait` 经后端的挂起点冻结整个 C++ 调用栈。

Weave 只做并发编排（任务、时间、事件、组合子、超时、取消、状态查询），不提供 DUT 信号访问、总线
driver/monitor、UVM 组件、transaction/覆盖率、TLM 建模，也不包含仿真内核本身。这些能力由
SystemVerilog/UVM/SystemC 等既有工具提供；Weave 的作用是用一套统一接口把 C++ 测试行为接入其中。

## C++ ↔ asyncio 映射

Weave 的 API 语义**遵循 asyncio**，下表是完整对照；与 asyncio 的差异集中列在[已知偏差](#已知偏差)
一节。

| C++（weave） | Python（asyncio） | 说明 |
|---|---|---|
| `create_task(name, fn)` | `asyncio.create_task(coro)` | fn 是普通函数；只会被调度，不会立即执行 |
| `task.await()` | `await task` | FAILED 时重抛其异常；CANCELLED 时抛 `CancelledError` |
| `task.cancel(msg)` | `task.cancel(msg)` | 协作式；msg 与 asyncio 3.9+ 保持一致，注入时与在 `await` 处重抛时都会保留 |
| `task.done()` / `task.cancelled()` | `task.done()` / `task.cancelled()` | |
| `task.get_name()` | `task.get_name()` | |
| `task.id()` | `id(task)` | 稳定、单调递增、不回收；无效句柄为 -1 |
| `current_task()` | `asyncio.current_task()` | 返回 `optional<Task>`；没有任务上下文（harness 链、done 回调）时为 `nullopt`；不挂起 |
| `sleep(d)` | `await asyncio.sleep(t)` | `sleep(0)` 只让出一次，时间不前进 |
| `now()` | `loop.time()` | 绝对仿真时间；不挂起，单调不减 |
| `time_point` + `wait_until(tp)` | `loop.call_at` | `wait_until(now() + d)` ≡ `sleep(d)`；截止时间已过则不挂起，直接返回 |
| `Event` | `asyncio.Event` | set/clear 竞态按边沿语义处理；标志会一直保持（sticky） |
| `Pulse` | — | 纯边沿（asyncio 没有对应设施，因此采用 C++ 命名）：`fire()` 只唤醒此刻在场的等待者，不留标志；先 fire 后 wait **不会**被记住；`generation()` 供调用方核对是否漏了边沿；SV 侧有同名类 `weave_pulse`（`fire` / `wait_pulse` / `wait_pulse_for` / `generation` / `close`，其中 `close` 销毁事件） |
| `sv::Edge` | — | 具名跨语言边沿（asyncio 没有对应设施，因此采用 C++ 命名）：`sv::Edge e{"clk"}` 用名字把 C++ 与 SV 的 `weave_edge` 绑到同一个事件上，两种创建顺序都成立；`fire()`/`wait()` 与 `Pulse` 同语义（先 fire 后 wait 会丢失）；`bound()` 表示 testbench 是否已认领该名字（SystemC 后端恒为 false） |
| `Lock` | `asyncio.Lock` | FIFO 交接；`LockGuard` ≡ `async with lock` |
| `Condition` | `asyncio.Condition` | Lock + `wait`/`notify`/`notify_all`；`wait()` 返回前会重新持有锁 |
| `Semaphore` | `asyncio.Semaphore` | 计数信号量；`SemaphoreGuard` ≡ `async with semaphore` |
| `BoundedSemaphore` | `asyncio.BoundedSemaphore` | 与 Semaphore 相同；释放超过上界会抛 `std::logic_error`（≡ `ValueError`）；`BoundedSemaphoreGuard` ≡ `async with bounded_semaphore` |
| `Barrier` | `asyncio.Barrier` | 固定参与方数量的会合点 |
| `Queue<T>` | `asyncio.Queue` | FIFO 队列；有界（`maxsize`）或无界；阻塞调用按 FIFO 排队 |
| `PriorityQueue<T>` / `LifoQueue<T>` | `asyncio.PriorityQueue` / `asyncio.LifoQueue` | API 与 `Queue` 相同；最小优先（小顶堆 ≡ heapq）/ 后进先出 |
| `gather(t1, t2, ...)` | `await asyncio.gather(*aws)` | 默认形式（首个失败即抛出） |
| `gather({t1, ...}, return_exceptions)` | `await asyncio.gather(*aws, return_exceptions=True)` | 返回 `vector<exception_ptr>`，不会提前抛出 |
| `wait_for(t, d)` | `await asyncio.wait_for(aw, t)` | asyncio 3.12+ 超时语义；取消**等待者**同样会取消 `t`，并等它结束 |
| `timeout(body, d)` | `async with asyncio.timeout(d)` | 给一段工作设定上界：body 作为子任务运行，超时先取消、等它结束，再抛 `TimeoutError`；期限覆盖 body 的整个执行过程（这里没有协程块，无法在进入时开始计时） |
| `wait({t1, ...}, return_when, timeout)` | `await asyncio.wait(fs, ...)` | 返回 `{done, pending}`；不取消子任务 |
| `shield(t)` | `asyncio.shield(aw)` | 返回代理任务；取消/超时止步于代理 |
| `as_completed({t1, ...})` | `asyncio.as_completed(fs)` | `next()` 阻塞，按完成顺序产出 |
| `TaskGroup` + `tg.create_task` / `tg.wait()` | `asyncio.TaskGroup` | 结构化并发；子任务失败会取消兄弟任务，等全部结束之后才以 `ExceptionGroup` 抛出 |
| `CancelledError` | `asyncio.CancelledError` | 取消信号；**不**派生自 `std::exception`，详见 [architecture](docs/zh/architecture.md) |
| `ExceptionGroup` | `ExceptionGroup`（由 `asyncio.TaskGroup` 抛出） | 聚合 `TaskGroup` 的子任务失败，按完成顺序排列；只有一个失败时也会打包成组 |
| `TimeoutError` | `TimeoutError` | 超时信号；派生自 `std::exception` |
| `BrokenBarrierError` | `asyncio.BrokenBarrierError` | 屏障被破坏或重置的信号；派生自 `std::runtime_error`（≡ `RuntimeError`） |
| `QueueEmpty` / `QueueFull` / `QueueShutDown` | `asyncio.QueueEmpty` / `asyncio.QueueFull` / `asyncio.QueueShutDown` | `QueueEmpty`/`QueueFull` 由 `*_nowait` 形式抛出，`QueueShutDown` 还会由阻塞版 `put()`/`get()` 抛出；派生自 `std::runtime_error`（≡ `RuntimeError`） |
| `weave::fatal(why)` | — | 主动终止运行（asyncio 没有对应设施，因此采用 C++ 命名）：打印 `weave: fatal: <why> (task N '<name>')`、dump 等待图，再经后端的失败通道（`$fatal` / `SC_REPORT_FATAL`）终止；不抛异常，也不返回 |
| `WEAVE_TEST` + 注册表 | pytest / 各类 runner | asyncio 没有对应设施；由后端 bootstrap 入口点驱动 |

### 模型差异（相对 Python，务必先读）

除映射表之外还有五处结构性差异，绝大多数误用都源于此：

- **契约违例直接终止运行**：core 能够证明的违例不可恢复——可诊断的等待环、在没有 weave 任务的进程里
  调用需要任务记录的生命周期原语、对自己 `Task::await()`、在组内子任务里调 `TaskGroup::wait()`、
  对自己调 `shield()`——都会先打印
  `weave: fatal: <what> (site <file:line>, task N '<name>')`、dump 等待图，然后终止仿真（`$fatal` /
  `SC_REPORT_FATAL`）。这些违例刻意不走异常：随便一个 `catch (...)` 都会把必然的挂死变成一次“只是有点
  慢”的运行；而在没有任务归属的调用点上退栈，会直接穿过使用方自己的 DPI export。调用方能够恢复的
  误用（`Lock`/`Semaphore` 协议错误、组合子误用）仍然抛 `std::logic_error`。

- **没有协程，也没有 await**：组合子是普通的阻塞调用，不是 awaitable。事件类操作——`sleep`、
  `Event`/`Pulse`/`sv::Edge` 等待、`gather`，以及 `Lock`/`Semaphore`/`Barrier`/`Queue`/`Condition`
  ——没有任务上下文也能用；任务生命周期操作（`Task::await`、`wait_for`、`timeout`、`wait`、
  `as_completed::next`、`TaskGroup::wait`）则需要，否则走 fatal 终止。所有组合子都不返回 future：
  默认的 `gather(...)` 会阻塞到任务结束或出现首个失败/取消，并且不返回值。
- **没有事件循环对象**：调度由仿真内核负责。`create_task` 创建的任务，要等**父任务到达下一个真正的
  挂起点（或结束）之后**才开始运行，与 asyncio `create_task` 的时序一致。
- **取消不会拆栈**：`cancel()` 只置位标志并唤醒任务，`CancelledError` 在阻塞点注入，于是调用栈按普通
  异常传播的方式展开，RAII 一定会执行；杀掉仿真进程（`process::kill()`、SV `disable`）是被禁止的，
  所以全程没有异步拆栈这一步。
- **在 weave 之外挂起的代码，在那段时间里不可取消**：`cancel()` 只在 weave 自己的阻塞点生效，所以
  body 阻塞在另一个 DPI export、SV 等待或第三方阻塞调用期间会继续运行（`state` 仍是 `RUNNING`，
  等待图里没有节点），`wait_for` / `TaskGroup` 的收尾也只能等它返回之后才完成。asyncio 也一样——
  协程里跑同步阻塞代码会把事件循环卡死，交给执行器的活跑起来也停不下——差别只在 weave 的期限腿由
  内核驱动，`wait_for` 照样在 `d` 到点，只有最后等它落地这一段要等外部阻塞结束。这类区域应当交给
  `shield`，或者把通知改成等 `Event` / `sv::Edge`；在任务之外，事件类等待（包括 `Lock`、
  `Semaphore`、`Barrier`、`Queue`、`Condition`）可以挂起，任务生命周期调用则直接终止运行。见
  [架构](docs/zh/architecture.md#weave-管不到的挂起外部阻塞与无主等待)。反过来嵌套更糟：阻塞点位于
  **仿真器栈帧之下**（C++ body 调 SV export，export 又 import 回 C++）时，取消根本递不进去——
  抛出得穿过使用方自己的 `import "DPI-C"`，IEEE 1800 §35.9.2 禁止这样做，VCS 会以 `DPI-UED`
  结束运行。异常绝不能离开 import：要么别让阻塞点出现在 import 里，要么就在那里接住并正常返回。

### 已知偏差

- `Barrier` 没有 `async with` 形式：守卫无法把 `wait()` 的索引交还给函数体，而 Python 的
  `async with barrier` 可以（它返回 `wait()` 的索引），所以请显式调用 `wait()`；
  `abort()` / `reset()` 是普通的非挂起成员函数，尽管 asyncio 把它们写作 `async def`。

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

### 排查挂死

死锁永远不会自己超时，所以最终手段是 `weave::debug`：`debug::snapshot()` 返回任务等待图——每个还活着
的任务阻塞在哪个后端事件上、已经等了多久（**仿真**时间）；`debug::dump(tag)` 把它交给 simlog
（`weave.debug`，info 级）逐行打印：每个任务一行，每个无主等待也一行（testbench 进程、`sc_main` 或非任务的
`SC_THREAD` 卡在叶子等待里——它们没有任务身份，所以单独列出）。两者都不挂起、也不改状态，因此从 done
回调或 harness 链里也能调用；dump 与 core trace 共用同一条输出流、同一个仿真时间戳和同一个
`SIMLOG_LEVEL` 开关（`SIMLOG_LEVEL="weave*=debug"` 可打开生命周期 trace）。快照能把挂死描述清楚，
但**不能**证明存在环（谁都可以 `set()` 一个 `Event`，“该由谁唤醒它”没有任何地方记录）。详见
[架构](docs/zh/architecture.md#死锁诊断只诊断-core-看得见的边)。

当快照已经把问题说清，或者测试自己的重试循环收敛不了时，用 `weave::fatal(why)` 结束运行。它走的是 core
自身违例的同一条路径：`weave: fatal: <why> (task N '<name>')` 经 simlog 打出、dump 等待图、刷 sink，最后由
后端的失败通道终止。不要改用别的办法：`throw` 可能被调用方上层或组合子里的 `catch` 接住，留下的运行只是
“看起来慢”——而且因为没有任何任务进入 FAILED，最后还会显示通过；`std::abort()` 不刷 sink，也进不了仿真器
自己的 transcript；`$fatal` / `SC_REPORT_FATAL` 与后端绑定，可移植的测试代码不加 `#ifdef` 就用不了。

## 依赖与 xmake 集成

weave 以及它依赖的每一个库，都以 xmake 包的形式发布在同一个仓库里：
[`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo)。

| 包 | 内容 | 由谁引入 |
|---|---|---|
| `weave` | `include/weave/*.hpp` 与 `libweave.so` | 使用方自己 |
| `simlog` | 所有诊断日志和可选 trace 背后的日志器，时间戳取自仿真时钟 | `weave`——公共链接，所以只依赖 weave 就够了 |
| `svdpi` | SystemVerilog DPI-C 头文件 | `backend = "svdpi"` 的 `weave`（默认） |
| `systemc` | Accellera SystemC 类库 | `backend = "systemc"` 的 `weave` |

先注册仓库（全局注册一次，或在 `xmake.lua` 里按项目注册）：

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
  头文件和库）：把它和 testbench 一起编译，在 testbench 里 `import weave_pkg::*;`，再调用 `weave_run(status)`
  启动整次运行。
- **运行时的库搜索路径。** `simlog`（以及 `systemc`）是动态库，任何加载 `libweave.so` 的进程——包括
  `simv`——都必须能找到它们：用 `xmake run` 启动（它会把包的库目录放进 `LD_LIBRARY_PATH`），或者
  自己导出同样的目录。

各后端的集成细节（包括 `sc_main` 的写法）见 [backends](docs/zh/backends.md)。

## 构建与运行

```bash
just test-all      # 语义自检：构建 smoke payload，并通过 xmake run 逐个运行 weave_smoke_*（每个后端各跑一次）
just example-all   # 示例回归：一次跑通 systemc 与 svdpi 两个后端
```

两者分工不同，而且都不能省：`tests/` 中的断言体与 `examples/` 中的程序永远不会被编译进对方的
payload；示例完全按用户的方式构建（只用公共头、链接 `libweave.so`，真正跨越 DSO 边界）。产物位于
`build/<plat>/<arch>/<mode>/`；没有 VCS/IES 时，SVDPI 运行脚本会打印 SKIP 并返回 0（等价于只做编译
检查）。后端切换、SystemC bootstrap 入口点以及新增后端的方法，见 [backends](docs/zh/backends.md)。

## 语言标准：C++17 及以上

整个仓库以 **C++17 作为最低标准**（`xmake.lua` 中的 `set_languages("c++17")` 是唯一的开关）：库本身
以 C++17 构建，公共能力在 C++17 下必须完整。**同时支持更新的标准**：调用方可以为自己的翻译单元选择
`-std=c++20` / `c++23` / `c++2c`，公共头已验证可在 C++17/20/23 下干净编译。

- **C++17 即已完整**：没有任何公共头把 C++20+ 的特性当作必需（`CancelledError::msg()` 是
  `std::optional<std::string_view>`，`wait` 的超时参数是 `std::optional<duration>`）。
- **更新的标准同样可用**：公共头避免了语义随标准版本变化、或已被弃用/移除的构造，因此升级
  `-std=` 不会引入警告，也不会改变行为。
- **不用 C++20 协程是设计决策，而非受标准限制**：挂起由仿真内核负责，与标准版本无关。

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
docs/             站点源文件：user-guide.md（概念 + API 索引）、architecture.md、backends.md，
                  guide/（常见任务 + 每个公开头一页）；zh/ 逐文件镜像中文版；
                  .vitepress/ 是站点构建（just docs-build）
README.md         仓库说明（英文，本文件的孪生）
README_zh.md      仓库说明（中文，本文件）；README 不建站
```

## 延伸阅读

同样的页面有渲染好的站点：<https://kpskp77.github.io/weave/>。

- [user guide](docs/zh/user-guide.md)：概念、术语与常见任务写法
- [API 参考](docs/zh/guide/)：每个公开头一页，给出签名，并点出契约里最容易被读错的那部分
- [architecture](docs/zh/architecture.md)：设计决策与实现约束（为什么不用协程、取消、边沿语义、时间）
- [backends](docs/zh/backends.md)：DPI 协议、SystemC 集成、ABI 说明、新增后端指南
