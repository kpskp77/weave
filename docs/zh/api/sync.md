# Combinators

**头文件：** `<weave/sync.hpp>`

任务层面的组合子：`gather`、`wait_for`、`timeout`、`wait`、`shield`、`as_completed`、`TaskGroup`
与 `ExceptionGroup`。语义与同名 asyncio 原语一一对应，对照基准是 Python 3.14（`wait_for` 按
asyncio 3.12+，`TaskGroup` 按 3.11+，`TaskGroup::cancel` 按 3.15+）。它们都建立在任务簿记与唯一
的阻塞点之上，不新增任何后端依赖。

## 速览

| 符号 | 结果 | 抛出子任务失败 | 取消子任务 |
|---|---|---|---|
| `gather(tasks...)` | `void` | 是，按完成顺序的第一个失败 | 仅当 gather 自身被取消 |
| `gather(tasks, return_exceptions)` | `std::vector<std::exception_ptr>` | 从不 | 仅当 gather 自身被取消 |
| `wait_for(task, timeout)` | `void` | 任务自身的失败 | 超时或调用者被取消时 |
| `timeout(body, limit)` | `void` | 任务体的失败 | 超时或调用者被取消时 |
| `wait(tasks, when, timeout)` | `WaitResult{done, pending}` | 从不 | 从不 |
| `shield(inner)` | 代理 `Task` | 在代理被 await 时抛 inner 的失败 | 止于代理 |
| `as_completed(tasks)` | `AsCompleted` | 经 `next()` → `Task::await()` | 从不 |
| `TaskGroup` | `void` / `ExceptionGroup` | `ExceptionGroup` 聚合全部失败 | 失败或等待者被取消时 |
| `ExceptionGroup` | 异常类型 | — | — |

## `gather`

```cpp
template <typename... Ts>
void gather(Ts&&... tasks);

[[nodiscard]] std::vector<std::exception_ptr>
gather(std::initializer_list<Task> tasks, return_exceptions_t);

inline constexpr return_exceptions_t return_exceptions{};
```

默认形式等全部任务结束，按完成顺序抛出它看到的**第一个**失败。`gather` **不会**取消其余任务，
它们继续跑（取消其他子任务是 `TaskGroup` 的职责）。被取消的子任务在这里也算失败，调用者会收到
`CancelledError`。`gather` 自己被取消时，它先取消所有未完成任务，再抛 `CancelledError`。

变参形式按转发引用接收句柄，所以临时对象也行：`gather(create_task(...), create_task(...))`。复制的
只有句柄，任务本身不受影响。

`gather(..., return_exceptions)` 从不提前返回。全部任务落地后，它按输入顺序为每个输入返回一
个 `std::exception_ptr`：

| 子任务状态 | 元素 |
|---|---|
| DONE | `nullptr` |
| FAILED | 子任务的异常 |
| CANCELLED | 包着 `CancelledError` 的 `exception_ptr` |

调用者必须消费结果。丢掉它等于空等一轮，还丢掉了每个子任务的失败。这个形式的 `gather` 自己
被取消时，行为与默认形式相同：取消所有未完成任务，再传播 `CancelledError`。

## `wait_for` 与 `timeout`

```cpp
void wait_for(const Task& task, duration timeout);
void timeout(std::function<void()> body, duration limit);
template <typename F> void timeout(F&& body, duration limit);
```

`wait_for` 阻塞到 `task` 落地或超时：

- 任务先落地——正常返回，或抛出它的失败；
- 超时——取消任务，**等取消落地**，再抛 `TimeoutError`；
- 调用者被取消——取消被等待的任务，等它落地，然后原样重抛调用者的 `CancelledError`（级联不携带消
  息）。任务绝不会留在已取消的等待者身后继续跑；它的收场由 `wait_for` 负责。

`timeout(body, limit)` 把 `body` 作为子任务派生，再用 `wait_for` 等它：任务体先落地就返回或
重抛它的失败；到达时限就取消任务体、等它落地，再抛 `TimeoutError`。调用者被取消时，取消经
`wait_for` 传播，任务体随调用者一起收场。这里与 `asyncio.timeout` 有一处偏差：那边的截止时间覆盖外围代码块里的各个 await，这里覆盖任务
体的整个执行过程。对“一个代码块一次调用”的惯用写法，两者可观察行为相同，而且不需要协程机
制。`limit <= 0` 时，任务体拿不到当前仿真瞬间之外的时间：它一启动就受限，在该瞬间跑不完就会被取消，
抛 `TimeoutError`。

## `wait`

```cpp
enum class ReturnWhen { ALL_COMPLETED, FIRST_COMPLETED, FIRST_EXCEPTION };

struct WaitResult {
  std::vector<Task> done;     // 已终态，保持输入顺序
  std::vector<Task> pending;  // 未完成，保持输入顺序
};

WaitResult wait(std::initializer_list<Task> tasks,
                ReturnWhen return_when = ReturnWhen::ALL_COMPLETED,
                std::optional<duration> timeout = std::nullopt);
```

`wait` 是 `gather` 的变体：不抛异常，也不取消任何任务。它只按某一瞬间的状态给任务分组，
从不重抛子任务的异常。`FIRST_EXCEPTION` 只在任务 **FAILED** 时提前返回；`CANCELLED` 在这里不算
异常（对应 CPython 的 `not f.cancelled() and f.exception() is not None`）。超时时按那一瞬间的
状态分组，不取消任何任务。

`std::nullopt`（默认）表示不超时。`duration{}`（零）特判为立即快照：不阻塞、不让出，即使所有任务都
已结束也一样。非正时长的行为相同。等待者自身被取消时传播 `CancelledError`，子任务不受影响。

## `shield`

```cpp
[[nodiscard]] Task shield(Task& inner);
```

`shield(inner)` 返回一个代理任务。等待代理与直接调用 `inner.await()` 的结果相同：`inner` 正常
结束时，代理返回；`inner` 失败时，代理重抛同一个异常。

区别在取消。`Task::await` 本身不会把等待者的取消传给被等待的任务，所以只调用 `await()` 时
不需要 shield。有些组合子会取消自己等待的任务，例如 `wait_for` 超时、`gather` 的级联取消、
`TaskGroup` 收尾：把 `inner` 直接交给它们，它们就会取消 `inner`。把 `shield(inner)` 交给它们时，
它们取消的是代理；代理落到 CANCELLED，`inner` 继续运行，之后仍可重新等待 `inner`。直接对代理
调用 `cancel()` 也同样止于代理层。

weave 外阻塞也靠 shield 保持可组合：另一个 DPI 导出、SV 等待、第三方阻塞调用都算。所有人都在
等代理，于是 `wait_for` 与 `TaskGroup` 收尾时仍拿得到落地保证，而工作者继续跑。反过来也成立：
发给代理的取消不会到达停在 weave 内阻塞点的内部任务；直接发给 `inner` 的取消仍会落在那个阻塞点。
对**调用者自身**加 shield 是一个被诊断出来的等待环（代理等调用者，调用者又在等代理），会结束运行，
与对自身调用 `Task::await()` 一样。

## `as_completed`

```cpp
class AsCompleted {
 public:
  [[nodiscard]] bool pending() const noexcept;
  [[nodiscard]] Task next();
};

AsCompleted as_completed(std::initializer_list<Task> tasks);
```

`pending()` 报告 `next()` 是否还有任务可返回；它既不阻塞，也不取走任务。任务完成不算产出，已进入队列但尚未由 `next()` 返回的任务仍计入。直到最后一个任务被返回之后，它才变为 `false`；此时再调用 `next()` 会抛 `std::logic_error`。

`next()` 阻塞到下一个任务完成，按完成顺序返回它。返回的任务已经在终态，所以 `.await()` 立即给出结
果或重抛异常——调用者必须这么做，否则失败就丢了。被取消的任务也会产出，对它 `await()`
抛 `CancelledError`。全部产出之后再调用 `next()` 抛 `std::logic_error`。取消只打断 `next()` 本身：
已完成队列与子任务都不受影响。只支持单个消费者。

## `TaskGroup`

```cpp
class TaskGroup {
 public:
  TaskGroup();

  Task create_task(std::string name, std::function<void()> body);
  template <typename F> Task create_task(std::string name, F&& body);

  void cancel(std::string msg = {});
  void wait();
};
```

结构化并发。子任务用组的 `create_task` 创建，`wait()` 阻塞到它们全部结束：

- 全部结束，成功或被外部取消——正常返回；
- 有 **FAILED**——第一个失败会取消其余所有未完成子任务；等每个子任务都落地后，`wait()` 抛一
  个 `ExceptionGroup`。每个子任务的失败都会收进这个组，收尾阶段才落地的失败也不例外。`wait()` 之前就已落地的子
  任务按创建顺序重放；
- 等待者被取消——级联取消所有未完成子任务（消息为空），等它们落地。没有子任务失败时抛
  `CancelledError`；有子任务失败时失败优先，`wait()` 抛聚合这些失败的 `ExceptionGroup`，并把等待者的
  取消重新置位。重新置位时不带 msg，与 asyncio 重新调用 `cancel()` 的做法一致。调用方之后走到阻塞点会
  收到 `CancelledError`；没走到阻塞点就直接返回时，任务以已取消状态结束。行为与 asyncio 3.14 的
  `TaskGroup` 一致。

被**外部**取消的子任务不算失败，组也不会因此取消其他子任务。`cancel(msg)` 从组外主动取消所有未
完成子任务，`msg` 语义与 `Task::cancel` 相同；`wait()` 看到的完成顺序与终态不受影响。它对应
Python 3.15 的 `TaskGroup.cancel()`，是 3.14 基准之外的扩展。

`wait()` 之后再调用 `create_task` 或 `wait()` 抛 `std::logic_error`。在组的某个子任务里调用
`wait()` 会结束运行（诊断出的等待环）。没有 `async with` 对应物：C++ 的组是普通对象，`wait()` 就是
汇合点。

### `ExceptionGroup`

```cpp
class ExceptionGroup : public std::exception {
 public:
  explicit ExceptionGroup(std::vector<std::exception_ptr> exceptions);
  const std::vector<std::exception_ptr>& exceptions() const noexcept;
  const char* what() const noexcept override;
  ~ExceptionGroup() override;
};
```

汇总 `TaskGroup` 中各子任务的失败，`exceptions()` 按完成顺序返回它们。只有一个失败也照样包一层——这个
组**就是** `TaskGroup::wait()` 抛出的异常。`what()` 的内容
是 `unhandled errors in a weave::TaskGroup (N sub-exceptions)`。它派生自
`std::exception`（asyncio 的 `ExceptionGroup` 派生自 `Exception`），所
以 `catch (const std::exception&)` 兜底能接住它，这一点与 `CancelledError` 不同。

## 示例：组与它的失败

```cpp
#include <stdexcept>
#include <string>

#include <array>
#include <vector>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(task_group_demo) {
  int total = 0;
  TaskGroup group;
  group.create_task("a", [&] { total += 1; });
  group.create_task("b", [&] { total += 2; });
  group.wait();
  if (total != 3) throw std::logic_error("task_group_demo: wrong total");

  TaskGroup failing;
  failing.create_task("bad", [] { throw std::runtime_error("boom"); });
  try {
    failing.wait();
    throw std::logic_error("task_group_demo: failure was swallowed");
  } catch (const ExceptionGroup& errors) {
    if (errors.exceptions().size() != 1) {
      throw std::logic_error("task_group_demo: wrong failure count");
    }
  }
}
```

## 示例：超时与 shield

```cpp
WEAVE_TEST(timeout_demo) {
  Task slow = create_task("slow", [] { sleep(10_ns); });
  try {
    wait_for(slow, 1_ns);
    throw std::logic_error("timeout_demo: slow task was not cancelled");
  } catch (const TimeoutError&) {
    // 预期：wait_for 已取消它并等它落地
  }
  if (!slow.done() || !slow.cancelled()) {
    throw std::logic_error("timeout_demo: task did not land cancelled");
  }

  Task inner = create_task("inner", [] { sleep(5_ns); });
  Task proxy = shield(inner);
  try {
    wait_for(proxy, 1_ns);  // 取消代理，不取消 inner
  } catch (const TimeoutError&) {
    // 预期路径
  }
  if (!proxy.cancelled() || inner.done()) {
    throw std::logic_error("timeout_demo: shield leaked the cancellation");
  }
  inner.await();  // inner 继续运行并正常完成
}
```

## 示例：wait 与 as_completed

```cpp
WEAVE_TEST(combinator_demo) {
  Task a = create_task("a", [] {});
  Task b = create_task("b", [] { sleep(1_ns); });

  WaitResult grouped = wait({a, b}, ReturnWhen::ALL_COMPLETED);
  if (grouped.done.size() != 2 || !grouped.pending.empty()) {
    throw std::logic_error("combinator_demo: wrong wait grouping");
  }

  Task c = create_task("c", [] {});
  Task d = create_task("d", [] {});
  AsCompleted order = as_completed({c, d});
  int produced = 0;
  while (order.pending()) {
    Task next = order.next();
    next.await();  // 消费结果或重抛失败
    ++produced;
  }
  if (produced != 2) throw std::logic_error("combinator_demo: wrong as_completed count");
}
```

## 失败

| 调用 | 条件 | 结果 |
|---|---|---|
| `gather()` | 子任务失败/被取消（默认形式） | 重抛该子任务的 `exception_ptr` |
| `gather()` | gather 自身被取消 | 取消未完成子任务，再抛 `CancelledError` |
| `gather(..., return_exceptions)` | 任意子任务状态 | 不抛；每子任务一个 `exception_ptr` |
| `wait_for` | 超时 | 任务已取消并落地，再抛 `TimeoutError` |
| `wait_for` | 调用者被取消 | 被等待任务已取消并落地，再抛 `CancelledError` |
| `timeout` | 任务体失败 | 重抛任务体的异常 |
| `timeout` | 到达时限 | 任务体已取消并落地，再抛 `TimeoutError` |
| `wait` | 总是 | 子任务状态不抛；仅等待者被取消时抛 `CancelledError` |
| `shield(inner)` | inner 失败 | `proxy.await()` 重抛该失败 |
| `as_completed::next` | 没有剩余任务 | `std::logic_error` |
| `TaskGroup::wait` | 任一子任务失败 | 聚合全部失败的 `ExceptionGroup` |
| `TaskGroup::wait` | 等待者被取消 | 子任务已取消并落地；有失败则抛 `ExceptionGroup` 并保留取消标志，否则抛 `CancelledError` |
| `TaskGroup::create_task` / `wait` | `wait()` 之后 | `std::logic_error` |

## 相关

- [Task](task.md)：每个组合子操作的句柄。
- [Event](event.md)：组合子赖以唤醒的信号。
- [概念：仿真进程是协程](../concepts.md#任务就是仿真进程)。
- [架构：weave 外阻塞](../architecture.md#weave-外阻塞与无主等待)。
