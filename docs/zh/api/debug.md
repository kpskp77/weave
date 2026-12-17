# Debug

**头文件：** `<weave/debug.hpp>`

本页涵盖三项内容：任务等待图的只读视图、“异常从未被取走”的告警，以及整轮运行的最后手段。
这里没有同步原语：公开调用都不挂起，`weave::debug` 也改动不了库的状态。失败的测试里、done
回调里、harness 链上（这些地方都没有任务上下文）都能安全调用。
会结束运行的入口只有一个：`weave::fatal`。

## 概览

| 符号 | 挂起 | 抛异常 | 结束运行 |
|---|---|---|---|
| `debug::snapshot()` | 否 | 仅 `std::bad_alloc` | 否 |
| `debug::dump(tag)` | 否 | 从不（`noexcept`） | 否 |
| `weave::fatal(why)` | 否 | 从不（`noexcept`、`[[noreturn]]`） | 是 |

## `snapshot()`

```cpp
namespace weave::debug {

struct Waiter {
  int task_id = -1;
  std::string task_name;
  int ev_id = -1;        // 没有事件唤醒、只靠超时的等待为 -1
  duration blocked_for;  // 已阻塞的仿真时间
};

struct OwnerlessWaiter {
  std::string primitive;  // 叶子等待的标签："Event::wait"、"sleep" 等
  int ev_id = -1;         // 只靠超时的等待为 -1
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

`snapshot()` 只做导出：不挂起，也不改状态。

- `waiters` 按任务 id 顺序列出此刻所有阻塞的任务，并给出它停在哪个后端事件 id 上、
  在仿真时间里已经阻塞了多久。`ev_id == -1` 表示这次等待没有事件唤醒，只在超时到期时醒来
  （`sleep`、`wait_for` 的截止时间）。
- `pending_tasks` 列出每个已创建、还没到终态的任务，不管它此刻是否阻塞。
  已调度但尚未运行的任务也在这里。表里给的是名字，不是句柄：快照只供查看诊断信息，不是操控任务的接口。
- `ownerless_waiters` 按注册顺序列出停在无主等待上的非任务进程。只有调用时没有任务上下文，等待才属于无主
  等待；叶子等待（`sleep`/`wait_until`、`Event::wait`、`Pulse::wait`、`sv::Edge::wait`）和同步类组合
  等待（`gather`、`Lock`、`Semaphore`、`Barrier`、`Queue`、`Condition`）是允许这样调用的原语。任务里调用
  同一原语时，它们仍是普通的有主等待。无主等待没有任务 id，也没有谁能取消它们，所以另外两张表里都
  看不到它们。`primitive` 记录实际停住的叶子等待：例如 `Lock::acquire` 和 `gather` 都报告
  `Event::wait`。

快照能说明什么，不能说明什么：每一次 weave 内等待都要经过唯一那个阻塞点，
所以内核知道每个任务阻塞在哪个事件上、已经阻塞了多久。至于谁该唤醒那个事件，
内核**不**知道：`Event` 和 `Pulse` 都是值对象，任何一方都能
`set()`/`fire()`。因此快照只说明此刻谁阻塞在哪个等待点上，说明不了谁负责唤醒它，既证明不了这些等待
成环，也判定不了后面是否再无进展。核心不驱动的那种调用属于 weave 外阻塞，两张表都看不见它，这是构造使然。

## `dump()`

```cpp
void dump(const char* tag = "weave") noexcept;
```

`dump()` 是 `snapshot()` 的日志版本：它在调用时取一份 `Snapshot`，再经 `simlog`（`"weave.debug"`，info）把三张表写出来。它和内核其余跟踪走同一条流，带同一个仿真时间戳，`SIMLOG_LEVEL` 管它的方式也跟管别的模块一样。`tag` 会成为每一行的 `[tag]` 前缀；`tag` 为空指针或空串时回退成 `"weave"`。它依次写这些内容：

- 一行汇总：`[tag] weave snapshot: <N> waiting task(s), <M> live task(s), <K> ownerless wait(s)`。
- `waiters` 每项一行，按任务 id 顺序，写出任务 id 和名字、所停的后端事件 id（或者标明只有超时腿），以及已阻塞的飞秒数：`[tag]   waiting: task <id> '<name>' on ev <ev_id> for <fs> fs`；纯计时等待写成 `[tag]   waiting: task <id> '<name>' on its timeout leg for <fs> fs`。
- `ownerless_waiters` 每项一行，按注册顺序，写出实际停住的原语、后端事件 id（或超时腿）和已阻塞的飞秒数：`[tag]   ownerless: <primitive> on ev <ev_id> for <fs> fs`，纯计时等待写成 `[tag]   ownerless: <primitive> on its timeout leg for <fs> fs`。
- `pending_tasks` 每项一行，按任务 id 顺序：`[tag]   live: task '<name>'`。阻塞中的任务既出现在 waiting 行里，也出现在这里。

`dump()` 直接格式化快照，所以报告内容和 `snapshot()` 完全一样，不多也不少；差别在去向和失败约定：`snapshot()` 返回结构化的几张表，分配失败时可能抛 `std::bad_alloc`；`dump()` 只写日志行，不抛异常（分配或写日志失败时，它会尝试补写一行 `[tag] weave snapshot: unavailable`，再不行就保持沉默）。两者都不挂起，所以在诊断挂死时都能安全调用。

## 未取走异常的告警

每个测试结束后，注册测试驱动会扫描异常从未被取走（未 await、未 gather、未被组合子收集）的 FAILED 任务，并针对每个任务经 `simlog`（`"weave.registry"`，warning）发一条告警，位置在所属测试的 `[PASS]`/`[FAIL]` 行之后、下一个测试之前：

```text
[           0 ps][weave.registry][warning] [WARN] task 7 'worker': exception was never retrieved: boom
```

这条告警对应 asyncio 的 "Task exception was never retrieved"。异常被**取走**，指有人通过公开 API 实际观察到它：`await()` 把它重新抛出（`wait_for`、`timeout` 也经 `await()` 重新抛出），`gather()`、`gather(..., return_exceptions)` 和 `TaskGroup::wait()` 把失败收进结果或 `ExceptionGroup` 交给调用者；`gather()` 因首个失败返回后，兄弟任务迟到的失败同样算取走。只看到任务已经落地不算取走——只等完成却从不读结果、查看快照或销毁句柄，异常都仍留在记录里。没有接口能手动报告失败或把任务标成已处理；扫描自动运行，每个任务最多告警一次。它只是告警，不会让整轮失败，也不消耗异常，之后 `await()` 仍然重抛原异常。

扫描只做任务簿记：不挂起，不需要任务上下文，也不碰仿真状态。它没有公开入口，注册测试驱动自动完成。

## `fatal()`

```cpp
[[noreturn]] void fatal(std::string_view why) noexcept;
```

调用者认定仿真没法继续时，用它结束运行：重试循环收敛不了，或者碰上只有测试自己才能检查的假设。
它经 `simlog` 以 critical 级别写下 `weave: fatal: <why> (task N '<name>')`，转储等待图，
刷干净 `simlog` 的 sink，再通过后端自己的失败通道（`$fatal` / `SC_REPORT_FATAL`）终止。
诊断落进仿真器的记录里，没有 C++ 栈帧展开进内核。

`fatal()` 不走抛异常这条路。假如它抛出异常，调用者或者上层某个组合子就能接住。任务随后可能照常
结束，没有任务进入 FAILED，整轮仍然打印通过标记；可调用者已经宣布仿真无法继续。终止判定一旦能当
异常捕获，就可能被吞掉。因此 `fatal()` 直接通过后端的失败通道结束运行，不展开 C++ 栈帧。它不需要
任务，所以任何进程上下文都能调用——任务体、done 回调、无主的 testbench 导出都行；确有执行中的任务时，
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

  debug::dump("debug_demo");  // 经 simlog 记录快照，info 级别
  sleeper.await();
}
```

## 示例：异常从未被取走的告警

```cpp
WEAVE_TEST(debug_unretrieved_demo) {
  Task failing = create_task("failing", [] { throw std::runtime_error("boom"); });

  (void)wait({failing});  // 观察它落地，但不取走异常
  // 测试返回后，驱动写出：
  // [WARN] task N 'failing': exception was never retrieved: boom
}
```

`failing` 保持 FAILED；这条告警不算错误，整轮仍然通过。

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
- [Tests](test.md)：执行未取走异常扫描的测试驱动。
- [架构：契约违例为何直接终止运行](../architecture.md#契约违例为何直接终止运行)：`weave::fatal`
  的契约。
