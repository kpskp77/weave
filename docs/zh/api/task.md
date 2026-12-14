# Tasks

**头文件：** `<weave/task.hpp>`

任务就是一个 C++ 函数（`std::function<void()>`），运行在独立的仿真进程里。创建只是排期；任务体
要等创建者到达下一个挂起点或结束后才开始。任务最终落在唯一一个终态——**DONE**、**FAILED** 或
**CANCELLED**，这一步叫**落地**。组合器和 `await` 等的都是落地，不是启动。

## 一览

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
| `CancelledError` | — | — | 控制信号，不是 `Task` 的成员 |

## `Task`

`Task` 是一个很小的值句柄：里面存一个整数 id（无效时为 `-1`），复制只复制引用，不复制任务。
默认构造的句柄上，除 `id()` 和 `valid()` 之外的任何操作都抛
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

`id()` 是所引用任务的稳定身份：在创建过的所有任务中唯一，从 `1` 开始单调递增，永不复用，且与
后端 trace、`debug::snapshot()` 打印的 id 相同。`-1` 表示“没有任务”，即默认构造的句柄或
`current_task()` 的 `nullopt` 情况。`id()` 只用于诊断，不表示调度优先级，也没有行为含义。
`valid()` 等价于 `id() >= 0`。

### `done()`、`cancelled()`

`done()` 在任一终态（DONE、FAILED、CANCELLED）为真，与 `asyncio.Task.done()` 一致。
`cancelled()` 仅对 CANCELLED 为真。两者都是查询：不挂起，也不等任务落地。任务已被取消但还没
走到挂起点时，`done()` 仍为假。

### `get_name()`

返回传给 `create_task` 的名字（`TaskGroup` 的子任务返回组里的名字）。该引用归任务簿记所有，
整次运行有效；名字只用于诊断，允许重复。

### `await()`

阻塞到所引用任务落地，然后照搬它的结局：

| 终态 | `await()` 的结果 |
|---|---|
| DONE | 返回 |
| FAILED | 重抛任务的异常 |
| CANCELLED | 抛携带该任务取消消息的 `CancelledError` |

`await()` **从不把取消传播给被等待的任务**。等待方在 `await()` 中被取消，只会中断这次等待，
被等待的任务继续运行；需要连带把它停下时用 `wait_for`。

在任务上下文之外调用 `await()`，是没有归属的任务生命周期调用：核心走致命路径结束运行，
不抛异常。等待**当前任务自己**同样致命：任务会等自己落地，这是任何定时器都打不破的永久
阻塞。两条路都不抛异常，因为 `catch (...)` 不能把一次必然的挂起变成一次看似正常的运行。

### `cancel(msg)`

发起协作式取消。调用先置位标志、记下 `msg`、唤醒任务；`CancelledError` 在该任务的**下一个
weave 挂起点**注入。具体规则：

- PENDING：任务体不运行，任务落到 CANCELLED。
- RUNNING：标志置位；下一个挂起点抛 `CancelledError(msg)`。
- WAITING：立刻唤醒，在挂起点抛出。
- 终态：`cancel()` 不做事。
- **第一个**取消者的消息胜出，后续调用不覆盖。空字符串表示普通取消
  （`CancelledError::msg() == std::nullopt`）。
- `cancel()` 是 `const`：`Task` 句柄的副本并不拥有任务，取消改变的是被引用任务的簿记。因此
  `const Task&` 也能发起取消，组合器的级联正是这样做的。
- 任务可以捕获 `CancelledError` 并拒绝取消。若随后正常返回，任务落到 **DONE**——注入时标志已经
  清除；若抛出别的异常，异常胜出，任务落到 **FAILED**。反过来，取消若在 weave 看不见的挂起
  期间到达，就不会被注入；任务正常返回，仍落到 **CANCELLED**。
- 没有任何东西会杀死仿真进程：取消只在挂起点落地，栈按普通异常传播展开，RAII 正常执行。

## `create_task()`

```cpp
Task create_task(std::string name, std::function<void()> body);

template <typename F>
Task create_task(std::string name, F&& body);
```

创建任务并返回句柄。任务体不会同步执行：要等调用者到达下一个挂起点（或结束），任务体才开始
运行，与 asyncio 的排期一致。模板重载接受任何无参可调用对象；不能无参调用时由 `static_assert`
拒绝。

任务体不得捕获可能在它落地前就销毁的栈帧。要么用 `await`/`gather` 汇合，要么用其他方式保证
栈帧活得更久；组合器的“先排空再返回”规则正是为此存在。

## `current_task()`

```cpp
std::optional<Task> current_task() noexcept;
```

返回当前正在执行的任务；没有任务上下文时返回 `nullopt`（调度链、完成回调、后端引导回调都属
此类）。它与 `asyncio.current_task()` 一致，包括 `None` 的情形。该查询不挂起也不抛异常，
日志和诊断代码可以放心使用。

## `sleep()`

```cpp
void sleep(duration t);
```

挂起 `t` 的仿真时间。`sleep(0_fs)` 是真正的零时长**让出**：调用者被挂起，另一个就绪任务可以运行，
但时钟不前进。轮询循环要写得公平就用它；实现不得把它变成空操作。非正 duration 按 `0` tick
处理，仍让出一次。

`sleep` 是叶子等待：任务上下文之外（testbench 进程）也允许调用，只是不能取消。在任务上下文里，
睡眠期间被取消，`CancelledError` 就在这次调用抛出。

## `CancelledError`

```cpp
struct CancelledError {
  virtual ~CancelledError() = default;
  virtual const char* what() const noexcept;
  std::optional<std::string_view> msg() const noexcept;
};
```

取消信号，对应 `asyncio.CancelledError`。它刻意**不**派生自 `std::exception`：通用的
`catch (const std::exception&)` 兜底不能吞掉取消，否则任务会被误判成 DONE，`gather`、
`TaskGroup` 和 `wait_for` 的终态判断随之失真。捕获时写 `catch (const weave::CancelledError&)`
或 `catch (...)`。

- 普通取消时 `msg()` 为 `nullopt`，否则是取消者给出的文本。
- `msg()` 的视图只在抛出该异常的那次 throw 生命周期内有效；需要带出去就复制。
- `what()` 返回消息；没有消息时返回 `"weave::CancelledError"`。
- 该类型抛出成本很低：复制和析构都不抛，也没有堆成员。它是多态类型，跨 DSO 的 catch 才能匹配；
  不要指望它可平凡复制。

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

  // 等待返回，就证明 worker 走过了挂起点，且 `result` 已发布。
  ready.wait();

  // 置位事件与落地是两件事：await 等的是终态。
  worker.await();

  if (result != "done") throw std::logic_error("task_demo: result not published");
  if (!worker.done() || worker.cancelled()) throw std::logic_error("task_demo: wrong terminal state");
}
```

取消是请求，不保证任务立刻停下：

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
| `id()`/`valid()` 之外的成员 | 无效句柄（`id() < 0`） | `std::logic_error` |
| `await()` | 无任务上下文 | 经致命路径结束运行 |
| `await()` | 等待当前任务自己 | 经致命路径结束运行 |
| `await()` | 任务 FAILED | 重抛任务的异常 |
| `await()` | 任务 CANCELLED | `CancelledError` |
| `await()` | 等待方被取消 | `CancelledError`；被等待任务不取消 |
| `sleep()` | 睡眠期间任务被取消 | `CancelledError` |
| `cancel()` | 任务已到终态 | 无效果 |

## 相关

- [Event](event.md)：不用轮询就能安排顺序。
- [Combinators](sync.md)：`gather`、`wait_for`、`TaskGroup` 及其取消级联。
- [Diagnostics](debug.md)：`debug::snapshot()` 报告每个任务卡在什么上。
- [概念：任务生命周期](../concepts.md#任务有生命周期)与[取消](../concepts.md#取消是协作式的)。
