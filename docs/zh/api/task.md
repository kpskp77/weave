# Tasks

**头文件：** `<weave/task.hpp>`

任务就是一个 C++ 函数（`std::function<void()>`），在自己的仿真进程里运行。创建只是把任务排进
调度：任务体要等创建者走到下一个阻塞点才开始跑，创建者自己结束也算。每个任务只在一种终态上结束——
**DONE**、**FAILED** 或 **CANCELLED**。进入终态这一步叫**落地**，组合器和 `await` 等的都是
落地，从不等待启动。

## 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Task()` | 否 | — | 无效句柄（`valid() == false`、`id() == -1`） |
| `Task::id()` | 否 | — | — |
| `Task::valid()` | 否 | — | — |
| `Task::done()` | 否 | — | 无效句柄抛 `std::logic_error` |
| `Task::cancelled()` | 否 | — | 无效句柄抛 `std::logic_error` |
| `Task::get_name()` | 否 | — | 无效句柄抛 `std::logic_error` |
| `Task::await()` | 是，直到落地 | 是 | 重抛任务失败；CANCELLED 抛 `CancelledError`；无任务上下文或等待自己则致命 |
| `Task::cancel(msg)` | 否 | — | 无效句柄抛 `std::logic_error` |
| `current_task()` | 否 | — | 不抛异常 |
| `create_task(name, body)` | 否 | — | — |
| `sleep(d)` | 是，持续 `d` | 是 | `CancelledError` |
| `wait_until(time_point)` | 是，到截止时刻 | 是 | `CancelledError` |
| `CancelledError` | — | — | 控制信号，不是 `Task` 的成员 |

## `Task`

`Task` 只是一个很小的值句柄：里面存一个整数 id，无效时为 `-1`。复制它复制的是引用，不是任务。
除 `id()` 和 `valid()` 之外，在默认构造的句柄上调用任何成员都抛
`std::logic_error("weave: invalid task handle")`。

```cpp
class Task {
 public:
  Task() = default;

  [[nodiscard]] int id() const noexcept;
  [[nodiscard]] bool valid() const noexcept;
  [[nodiscard]] bool done() const;
  [[nodiscard]] bool cancelled() const;
  const std::string& get_name() const;

  void await();
  void cancel(std::string msg = {}) const;
};
```

### `id()`、`valid()`

`id()` 是所引用任务的稳定身份：在创建过的全部任务中唯一，从 `1` 起单调递增，永不复用，与后端
trace、`debug::snapshot()` 打印的 id 相同。`-1` 表示“没有任务”，即默认构造的句柄，或
`current_task()` 返回 `nullopt` 的情形。`id()` 只承担诊断身份，不代表调度优先级，也不带行为
含义。`valid()` 就是 `id() > 0`。

### `done()`、`cancelled()`

`done()` 对任何终态都为真（DONE、FAILED、CANCELLED），与 `asyncio.Task.done()` 一致。
`cancelled()` 只对 CANCELLED 为真。两者都只是查询：不挂起，也不等任务落地。取消请求已经发出、
任务却还没走到阻塞点时，`done()` 仍是假。

### `get_name()`

返回传给 `create_task` 的名字（`TaskGroup` 的子任务返回组名）。这个名字的引用归任务簿记所有，
整次运行期间保持有效；它只用于诊断，允许重复。

### `await()`

阻塞到所引用的任务落地，然后照搬它的结局：

| 终态 | `await()` 的结果 |
|---|---|
| DONE | 返回 |
| FAILED | 重抛任务的异常 |
| CANCELLED | 抛携带该任务取消消息的 `CancelledError` |

`FAILED` 时 `await()` 重抛任务体的异常，不把失败化简成“任务已结束”：异常随任务保存，等待者
取走结果时才交到它手上，这与 asyncio 的 `await task` 一致。如果这里吞掉异常，等待者只能看到
一个已经结束的任务，失败就丢了。等待者通常不捕获它：异常在等待者任务体内继续向上传播，使那个
任务也落到 `FAILED`，最终由测试驱动报告失败。只有等待者对某类失败有明确的恢复策略时，才在
`await()` 外定向捕获异常；资源清理交给 RAII。如果一个 `FAILED` 任务没有任何等待者通过
`await()`、`gather` 或其他组合子取走异常，测试驱动会在该测试结束后输出一条告警（见
[未取走异常的告警](debug.md#未取走异常的告警)）；这只是告警，不算运行失败。

`await()` 上会碰到两个方向的取消，抛出的都是 `CancelledError`，来源不同。被等待的任务被取消
时，它落到 CANCELLED，`await()` 重抛那个任务的 `CancelledError`，消息也取自它。等待者自己在
`await()` 期间被取消时，`await()` 就是等待者的 weave 内阻塞点：注入携带等待者消息的
`CancelledError`，这次等待随之中断，被等待的任务照旧运行。`await()` **从不把取消传播给被等待的
任务**；要让被等待的任务随等待者一起停下，用 `wait_for`。

两个方向抛出的都是同一个 `CancelledError` 类型，异常本身不标来源；`msg()` 只是可选消息，
不能用来判断来源。常规做法不在 `except` 里分辨来源：清理现场后重新抛出，让取消继续传播。
确实需要不同处理时，用主动设计表达语义，例如用 `shield()` 让任务不随等待者取消而停下，
或由调用方自己记录状态；不要从捕获到的异常反推来源。单边取消时，`awaited.cancelled()`
能说明被等待任务已经落到 CANCELLED；两边同时被取消时，它无法说明这次异常来自哪一边。

参考来源：[asyncio 任务取消](https://docs.python.org/3/library/asyncio-task.html#task-cancellation)、
[屏蔽取消](https://docs.python.org/3/library/asyncio-task.html#shielding-from-cancellation)、
[Guido van Rossum 谈 asyncio.Semaphore 与取消](https://gvanrossum.github.io/neopythonic/reasoning-about-asynciosemaphore.html)、
[Trio 取消与超时](https://trio.readthedocs.io/en/stable/reference-core.html#cancellation-and-timeouts)。

在任务上下文之外调用 `await()`，等于发起一次任务生命周期类组合等待：核心走致命路径结束
运行，不抛异常。等待**当前任务自己**同样致命：那是在等自己落地，任何定时器都打不破。这两种
情形都不抛异常，因为 `catch (...)` 不该有机会把一次必然的挂起变成一次跑通的运行。

### `cancel(msg)`

发起协作式取消。调用置位一个标志、记下 `msg`、唤醒任务；`CancelledError` 在该任务的**下一个
weave 内阻塞点**注入。具体规则：

- PENDING：任务体从不运行，任务落到 CANCELLED。
- RUNNING：标志置位；下一个 weave 内阻塞点抛 `CancelledError(msg)`。
- WAITING：任务立刻被唤醒，错误在 weave 内阻塞点抛出。阻塞点若是 `await()`，抛出的是等待者
  自己的取消，被等待的任务照旧运行。
- 任务已到终态时，`cancel()` 是空操作。
- **第一个**取消者的消息胜出，后续调用不覆盖。空字符串表示普通取消
  （`CancelledError::msg() == std::nullopt`）。
- `cancel()` 是 `const`：`Task` 句柄的副本并不拥有任务，而取消改变的是被引用任务的簿记。所以
  `const Task&` 也能发起取消，组合器的级联取消正是这么做的。
- 任务可以捕获 `CancelledError` 拒不接受。此后若正常返回，任务落到 **DONE**——注入时标志已经
  清除；若抛出异常，则以异常为准，任务落到 **FAILED**。反过来，如果取消到达时任务体正停在
  weave 外阻塞里，取消就永远不会注入，任务即使正常返回也照样落到 **CANCELLED**。
- 没有任何东西会杀死仿真进程：取消只在 weave 内阻塞点落地，RAII 随普通的栈展开照常执行。

## `create_task()`

```cpp
Task create_task(std::string name, std::function<void()> body);

template <typename F>
Task create_task(std::string name, F&& body);
```

创建任务并返回句柄。任务体不会同步执行：调用者走到下一个阻塞点（或者结束）之后，它才开始运行，
与 asyncio 的排期一致。模板重载接受任何无参可调用对象；不能无参调用时由 `static_assert` 拒绝。

任务不必 await：它可以比创建者活得更久，也可以一直挂到本轮运行结束。任务体不得捕获一个
可能在任务落地前就销毁的栈帧；它应当按值捕获或共享自己用到的状态，也可以在栈帧返回前用
`await`/`gather` 与任务汇合。组合器“返回前排空”的规则正是为了让这种汇合安全。本轮运行结束时
仍挂着的任务不会展开栈帧，局部对象的析构函数也不会执行。

## `current_task()`

```cpp
std::optional<Task> current_task() noexcept;
```

返回此刻正在执行的任务；没有任务上下文时返回 `nullopt`（调度链、完成回调、后端引导回调都算
这种情形）。它与 `asyncio.current_task()` 一致，`None` 的情形也包括在内。这个查询不挂起、不抛
异常，日志和诊断代码里可以放心用。

## `sleep()`

```cpp
void sleep(duration t);
```

挂起 `t` 这段仿真时间。`sleep(0_fs)` 是真正的零时长**让出**：调用者被挂起，另一个就绪任务可以
运行，仿真时间却不前进。轮询循环要写得公平就该用它，实现不得把它变成空操作。非正的 duration 按
`0` tick 处理，仍让出一次。

`sleep` 是叶子等待：任务上下文之外（testbench 进程）也允许调用，只是那里取消不了。
任务有主时，睡眠期间置位的取消就在这里以 `CancelledError` 抛出。

## `wait_until()`

```cpp
void wait_until(time_point deadline);
```

挂起调用者，直到后端时间走到 `deadline`。它是 `sleep` 的绝对时刻形式：`wait_until(now() + d)`
与 `sleep(d)` 落在同一个 tick。截止时间等于或早于 `now()` 时**不挂起**，连零时长让出都没有。
想让别的就绪任务先跑，写 `sleep(0_fs)`。

`wait_until` 和 `sleep` 一样是叶子等待：任务上下文之外（testbench 进程）也能调用，只是那里
取消不了。任务有主时，等待期间置位的取消就在这里以 `CancelledError` 抛出。

```cpp
WEAVE_TEST(pacing_demo) {
  const duration period = 100_ns;
  const duration total = 8 * period;
  const time_point deadline = now() + total;

  int ticks = 0;
  while (now() + period <= deadline) {
    wait_until(now() + period);
    ++ticks;
  }

  // 每轮正好挂起一个周期：800 ns / 100 ns = 8。
  if (ticks != 8) throw std::logic_error("pacing_demo: expected 8 periods");
}
```

## `CancelledError`

```cpp
struct CancelledError {
  virtual ~CancelledError() = default;
  virtual const char* what() const noexcept;
  std::optional<std::string_view> msg() const noexcept;
};
```

取消信号，对应 `asyncio.CancelledError`。它刻意**不**派生自 `std::exception`，所以
`catch (const std::exception&)` 这类通用兜底吞不掉它。一旦吞掉，任务看上去就成了 DONE，
`gather`、`TaskGroup` 和 `wait_for` 对终态的判定随之出错。要捕获就写
`catch (const weave::CancelledError&)`，或者直接 `catch (...)`。

- 普通取消时 `msg()` 为 `nullopt`，否则是取消者给出的文本。
- `msg()` 返回的视图只在承载它的那次 throw 期间有效；要带出处理函数就复制一份。
- `what()` 返回消息；没有消息时返回 `"weave::CancelledError"`。
- 这个类型抛出成本很低：复制和析构都不抛，也没有堆成员。它做成多态是为了让跨 DSO 的 catch 能
  匹配；别指望它可平凡复制。

## 示例

```cpp
#include <stdexcept>
#include <string>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(task_demo) {
  Event ready;
  std::string result;

  Task worker = create_task("worker", [&ready, &result] {
    sleep(10_ns);
    result = "done";
    ready.set();
  });

  // 等待返回，就证明 worker 走过了 weave 内阻塞点，且 `result` 已发布。
  ready.wait();

  // 置位事件与落地是两件事：await 等的是终态。
  worker.await();

  if (result != "done") throw std::logic_error("task_demo: result not published");
  if (!worker.done() || worker.cancelled()) throw std::logic_error("task_demo: wrong terminal state");
}
```

取消是请求，并不保证任务立刻停下：

```cpp
Task slow = create_task("slow", [] {
  try {
    sleep(1_us);
  } catch (const CancelledError&) {
    // 展开过程中执行清理；重新抛出，任务才会落到 CANCELLED。
    throw;
  }
});

sleep(0_fs);              // 让 `slow` 启动并走到它的 sleep
slow.cancel("shutdown");  // 在 sleep 处注入
try {
  slow.await();           // 抛 CancelledError("shutdown")
} catch (const CancelledError&) {
  // 预期路径。
}
```

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `id()`/`valid()` 之外的成员 | 无效句柄（`id() <= 0`） | `std::logic_error` |
| `await()` | 无任务上下文 | 经致命路径结束运行 |
| `await()` | 等待当前任务自己 | 经致命路径结束运行 |
| `await()` | 任务 FAILED | 重抛任务的异常 |
| `await()` | 任务 CANCELLED | `CancelledError` |
| `await()` | 等待方被取消 | `CancelledError`；被等待任务不取消 |
| `sleep()` | 睡眠期间任务被取消 | `CancelledError` |
| `wait_until()` | 等待期间任务被取消 | `CancelledError`（仅限有主任务） |
| `cancel()` | 任务已到终态 | 无效果 |

在 `import "DPI-C"` 里发起 weave 等待时，weave 内阻塞点落在仿真器栈帧里。这次等待仍有归属，也仍可
取消，但必须在 import 返回前接住 `CancelledError`：异常不许穿过 import。参见
[架构](../architecture.md#任务等待图之外与仿真器栈帧之下的阻塞)。

## 相关

- [Time](time.md)：`duration`、`time_point` 与 `now()`。
- [Event](event.md)：不靠轮询安排顺序。
- [Combinators](sync.md)：`gather`、`wait_for`、`TaskGroup` 及其取消级联。
- [Diagnostics](debug.md)：`debug::snapshot()` 报告每个任务卡在什么上。
- [概念：任务生命周期](../concepts.md#任务有生命周期)与[取消](../concepts.md#取消是协作式的)。
