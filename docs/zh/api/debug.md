# Debug

**头文件：** `<weave/debug.hpp>`

本页涵盖三项内容：任务等待图的只读视图、“异常从未被取走”的告警，以及整轮运行的最后手段。
这里没有同步原语：所有调用都不挂起，`weave::debug` 也改动不了库的状态。失败的测试里、done
回调里、harness 链上（这些地方都没有任务上下文）都能安全调用。
会结束运行的入口只有一个：`weave::fatal`。

## 概览

| 符号 | 挂起 | 抛异常 | 结束运行 |
|---|---|---|---|
| `debug::snapshot()` | 否 | 仅 `std::bad_alloc` | 否 |
| `debug::take_unretrieved_failures()` | 否 | 仅 `std::bad_alloc` | 否 |
| `debug::dump(tag)` | 否 | 从不（`noexcept`） | 否 |
| `weave::fatal(why)` | 否 | 从不（`noexcept`、`[[noreturn]]`） | 是 |

## `snapshot()`

```cpp
namespace weave::debug {

struct Waiter {
  int task_id = -1;
  std::string task_name;
  int ev_id = -1;        // 仅有时钟腿的挂起为 -1
  duration blocked_for;  // 已阻塞的仿真时间
};

struct OwnerlessWaiter {
  std::string primitive;  // 叶子等待的标签："Event::wait"、"sleep" 等
  int ev_id = -1;         // 仅时钟等待为 -1
  duration blocked_for;
};

struct Snapshot {
  std::vector<Waiter> waiters;                    // 按任务 id
  std::vector<std::string> pending_tasks;         // 已创建、尚未终态
  std::vector<OwnerlessWaiter> ownerless_waiters; // 按注册顺序
};

Snapshot snapshot();

}  // namespace weave::debug
```

`snapshot()` 只做导出：不挂起，也不改状态；可能失败的只有内存分配。

- `waiters` 按任务 id 顺序列出此刻所有阻塞的任务，并给出它停在哪个后端事件 id 上、
  在仿真时间里已经阻塞了多久。`ev_id == -1` 表示这次等待只有一条时钟腿（`sleep`、`wait_for`
  的截止时间），没有事件能提前把它唤醒。
- `pending_tasks` 列出每个已创建、还没到终态的任务，不管它此刻是否阻塞。
  已调度但尚未运行的任务也在这里。表里给的是名字，不是句柄：挂死报告是拿来读的，不是拿来驱动的。
- `ownerless_waiters` 按注册顺序列出停在无主等待上的非任务进程。只有调用时没有任务上下文，等待才属于无主
  等待；叶子等待（`sleep`/`wait_until`、`Event::wait`、`Pulse::wait`、`sv::Edge::wait`）和同步类组合
  等待（`gather`、`Lock`、`Semaphore`、`Barrier`、`Queue`、`Condition`）是允许这样调用的原语。任务里调用
  同一原语时，它们仍是普通的有主等待。无主等待没有任务 id，也没有谁能取消它们，所以另外两张表里都
  看不到它们。`primitive` 记录实际停住的叶子等待：例如 `Lock::acquire` 和 `gather` 都报告
  `Event::wait`。

快照能说明什么，不能说明什么。每一次 weave 内等待都要经过唯一那个阻塞点，
所以内核知道每个任务阻塞在哪个事件上、已经阻塞了多久。至于谁该唤醒那个事件，
内核**不**知道——`Event` 和 `Pulse` 都是值对象，任何一方都能
`set()`/`fire()`——因此快照描述的是挂死，证明不了成环。核心不驱动的那种调用属于 weave 外阻塞，
两张表都看不见它，这是构造使然。

## `take_unretrieved_failures()`

```cpp
struct UnretrievedFailure {
  int task_id = -1;
  std::string task_name;
  std::string what;  // 异常的 what()；外来 throw 为 "non-std exception"
};

std::vector<UnretrievedFailure> take_unretrieved_failures();
```

有些任务处于 FAILED，异常一直没人取走，也从未报告过——没被 await、没被 gather，也没被任何
组合子收走。它返回这些任务，同时把每个任务标记为已报告，所以同一个任务最多报告一次。这就是
asyncio 那句
"Task exception was never retrieved" 告警的对应物。
注册测试的驱动在每个测试结束后调用它，并经 `simlog`（`"weave.registry"`，warning）写出结果。
一个失败又无人 await 的任务因此只出现一次，位置在它所属测试的 `[PASS]`/`[FAIL]` 行与下一个测试之间。
**报告只是告警**：整轮不会因此失败。

这次遍历只做任务簿记：不挂起，不需要任务上下文，也不碰仿真状态。

## `dump()`

```cpp
void dump(const char* tag = "weave") noexcept;
```

它给每个等待者、每个存活任务各写一行，行首带上 `tag`，输出走 `simlog`（`"weave.debug"`，info）。
这跟内核其余跟踪是同一条流、同一个仿真时间戳，`SIMLOG_LEVEL` 管它的方式跟管别的模块一样。
它绝不挂起，也绝不抛异常（分配和格式化失败都被吞掉），所以在诊断挂死时随时可以调用。

## `fatal()`

```cpp
[[noreturn]] void fatal(std::string_view why) noexcept;
```

调用者认定仿真没法继续时，用它结束运行：重试循环收敛不了，或者碰上只有测试自己才能检查的假设。
它经 `simlog` 以 critical 级别写下 `weave: fatal: <why> (task N '<name>')`，转储等待图，
刷干净 `simlog` 的 sink，再通过后端自己的失败通道（`$fatal` / `SC_REPORT_FATAL`）终止。
诊断落进仿真器的记录里，没有 C++ 栈帧展开进内核。

它刻意**不是**异常。调用者那里、或者上层某个组合子里，一个 `catch (...)`
就能把推不动的运行变成只是显得慢的运行：没有任务进入 FAILED，整轮照样打印通过标记。它不需要任务，
所以任何进程上下文都能调用——任务体、done 回调、无主的 testbench 导出都行；确有执行中的任务时，
报告里会写出那个任务的名字。后端的失败通道离不开仿真内核，因此只在仿真代码里调用它：
静态初始化阶段、自己的线程里、整轮停下之后都不行。`why` 只有一行；塞不进固定 1 KiB 缓冲区，
报告就被截断。

## 示例：读取等待图

```cpp
#include <stdexcept>
#include <string>
#include <vector>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(debug_demo) {
  Task sleeper = create_task("sleeper", [] { sleep(100_ns); });

  sleep(1_ns);  // 先让 sleeper 停好

  const debug::Snapshot snap = debug::snapshot();
  bool found = false;
  for (const debug::Waiter& w : snap.waiters) {
    if (w.task_name == "sleeper") {
      found = true;
      if (w.ev_id != -1) throw std::logic_error("debug_demo: sleep should be timer-only");
      if (w.blocked_for <= 0_fs) throw std::logic_error("debug_demo: wrong blocked_for");
    }
  }
  if (!found) throw std::logic_error("debug_demo: sleeper missing from the wait graph");

  debug::dump("debug_demo");  // 每个等待者一行，info 级别
  sleeper.await();
}
```

## 示例：从未取走的告警

```cpp
WEAVE_TEST(debug_unretrieved_demo) {
  Task failing = create_task("failing", [] { throw std::runtime_error("boom"); });

  (void)wait({failing});  // 观察它落地，但不取走异常

  const auto failures = debug::take_unretrieved_failures();
  if (failures.size() != 1) throw std::logic_error("debug_unretrieved_demo: wrong count");
  if (failures[0].task_name != "failing" || failures[0].what != "boom") {
    throw std::logic_error("debug_unretrieved_demo: wrong report");
  }
  if (!debug::take_unretrieved_failures().empty()) {
    throw std::logic_error("debug_unretrieved_demo: report fired twice");
  }
}
```

## 示例：必须停止的运行

```cpp
// 只用于无法继续的运行。报告会写出执行任务与等待图；
// 进程经后端失败通道终止。
if (!retry_converged) {
  weave::fatal("retry loop did not converge");
}
```

## 相关

- [概念：仿真进程是协程](../concepts.md#任务就是仿真进程)。
- [架构：死锁](../architecture.md#死锁诊断只诊断-core-看得见的边)。
- [Task](task.md)：快照报告的就是它的生命周期。
- [架构：契约违例为何直接终止运行](../architecture.md#契约违例为何直接终止运行)：`weave::fatal`
  的契约。
