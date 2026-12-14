# Debug

**头文件：** `<weave/debug.hpp>`

任务等待图的只读视图、"异常从未被取走"告警的来源，还有整轮运行的最后手段。本页没有同步原语：
所有调用都不挂起，`weave::debug` 里也没有任何东西会改动库状态，所以从失败的测试里、done
回调里、测试框架链上（那里没有任务上下文）调用都安全。唯一会结束运行的是 `weave::fatal`。

## 一览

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
  std::string primitive;  // "Event::wait"、"sleep" 等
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

`snapshot()` 是纯导出：不挂起、不改状态，只有分配可能失败。

- `waiters` 按任务 id 列出此刻所有被阻塞的任务，带上它挂起在哪个后端事件 id 上、已经阻塞了
  多久仿真时间。`ev_id == -1` 表示这次挂起只有时钟腿（`sleep`、`wait_for` 的截止时间），
  没有事件能提前唤醒它。
- `pending_tasks` 列出每一个已创建但尚未终态的任务，无论是否阻塞。已调度但还没运行的任务也在
  其中。给的是名字而不是句柄：挂起报告是给人读的，不是拿来驱动的。
- `ownerless_waiters` 按注册顺序列出停在无主叶子等待上的非任务进程：`sleep`、`Event::wait`、
  `Pulse::wait`、`sv::Edge::wait`。它们没有任务 id，也没有任何东西能取消它们，所以不在另外
  两张表里。

快照能告诉你什么、不能告诉你什么：内核知道每个任务阻塞在哪个事件上、阻塞了多久，因为每次挂起
都经过唯一阻塞点。它**不**知道谁该唤醒那个事件——`Event` 和 `Pulse` 是值对象，任何一方都可
`set()`/`fire()`——所以快照只能描述挂起，证明不了成环。weave 不驱动的外来阻塞，两张表都看不见——
构造如此。

## `take_unretrieved_failures()`

```cpp
struct UnretrievedFailure {
  int task_id = -1;
  std::string task_name;
  std::string what;  // 异常的 what()；外来 throw 为 "non-std exception"
};

std::vector<UnretrievedFailure> take_unretrieved_failures();
```

它返回每个 FAILED 任务的异常，条件是这些异常从未被取走——没被 await、没被 gather、也没被
组合子收走——并且从未报告过。返回时它给每条标记上"已报告"，所以每个任务最多报告一次。这是
asyncio "Task exception was never retrieved" 告警的对应物。注册测试驱动在每个测试之后调用它
并打印，一个失败且无人 await 的任务因此恰好出现一次，夹在该测试的 `[PASS]`/`[FAIL]` 行与下一个
测试之间。报告**只是告警**：不会让整轮失败。

这次遍历是纯记账：不挂起、不需要任务上下文、不碰仿真状态。

## `dump()`

```cpp
void dump(const char* tag = "weave") noexcept;
```

它为每个等待者和每个存活任务各写一行，经 `simlog`（`"weave.debug"`，info）输出，带 `tag`
前缀。它跟内核其余的跟踪走同一条流、用同一个仿真时间戳，所以 `SIMLOG_LEVEL` 管它的方式跟管
其他模块一样。它从不挂起，也从不抛异常（分配和格式化失败会被吞掉），诊断挂起时调用它很安全。

## `fatal()`

```cpp
[[noreturn]] void fatal(std::string_view why) noexcept;
```

调用者判定仿真无法继续时用它结束运行：无法收敛的重试循环、只有测试才能检查的假设。它经
`simlog` 以 critical 级别写 `weave: fatal: <why> (task N '<name>')`，转储等待图，冲刷输出，
再通过后端自己的失败通道（`$fatal` / `SC_REPORT_FATAL`）终止。诊断进入仿真器记录，且没有 C++
栈帧展开进内核。

它刻意**不是**异常：调用者或上层组合子里的 `catch (...)` 会把一个无法推进的运行变成看起来只是
慢的运行（没有任务进入 FAILED，整轮仍打印通过标记）。它不需要任务，所以任何进程上下文都能用：
任务体、done 回调、无主的 testbench 导出；有执行任务时，报告里会写出任务名。后端的失败通道
离不开仿真内核，只能在仿真代码里调用：静态初始化、自己的线程、运行结束之后都不行。
`why` 只有一行；放不进固定 1 KiB 缓冲区，报告就会被截断。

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
- [Task](task.md)：快照所报告的生命周期。
- [架构：契约违例为何直接终止运行](../architecture.md#契约违例为何直接终止运行)：`weave::fatal` 的契约。
