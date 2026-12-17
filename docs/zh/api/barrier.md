# Barrier

**头文件：** `<weave/barrier.hpp>`

`Barrier` 是一个会合点，参与方数量在构造时由 `parties` 指定。每个参与方调用 `wait()`：前
`parties - 1` 个到达者挂起，等到第 `parties` 个到达者出现，这一批等待者一起返回。每个参与方
拿回 `[0, parties)` 内互不相同的到达序号：第一个到达的是 0，最后到达的是 `parties - 1`。
因此按序号就能指定协调者（常用 0，或用触发这次放行的 `parties - 1`），不必引入共享标志。

屏障可以复用：凑齐并放行的一批等待者称为一代（generation）。语义与 `asyncio.Barrier`
一致，四种状态（填充、排空、重置、断开）也一样。

## 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Barrier(parties)` | 否 | — | `parties == 0` 时 `std::invalid_argument` |
| `wait()` | 直到这一代放行 | 是 | `BrokenBarrierError`、`CancelledError` |
| `abort()` | 否 | — | 不抛异常 |
| `reset()` | 否 | — | 不抛异常 |
| `parties()` | 否 | — | 不抛异常 |
| `n_waiting()` | 否 | — | 不抛异常 |
| `broken()` | 否 | — | 不抛异常 |

## 声明

```cpp
class BrokenBarrierError : public std::runtime_error {
 public:
  explicit BrokenBarrierError(const char* what_arg);
  ~BrokenBarrierError() override;
};

class Barrier {
 public:
  explicit Barrier(std::size_t parties);

  std::size_t wait();
  void abort();
  void reset();

  [[nodiscard]] std::size_t parties() const noexcept;
  [[nodiscard]] std::size_t n_waiting() const noexcept;
  [[nodiscard]] bool broken() const noexcept;
};
```

`Barrier(0)` 抛 `std::invalid_argument`，屏障至少需要一个参与方。`Barrier` 的副本共享同一个屏障，
句柄语义与 `Event`、`Lock` 相同。

## `wait()`

这次调用登记到达、递增 `n_waiting()`。只有第 `parties` 个到达者不挂起，其余的都挂起。触发
屏障的那次调用放开这一代的所有参与方（等价于 `notify_all`），每个参与方取回自己的序号：第一个
到达者返回 `0`，最后一个返回 `parties - 1`。所有参与方在同一个仿真瞬间返回。除了拿到的序号，
它们的后续执行没有顺序保证。

屏障可以复用。这一代的最后一个参与方离开后，屏障重新填充。排空窗口里的到达者先等待，再加入
**下一代**，两代不会重叠。

只有 `wait()` 会走到 weave 内阻塞点。`abort()`、`reset()` 和状态查询从不挂起。

### 取消

等待期间被取消的参与方离开屏障。屏障对当前这一代的记录与排空阶段的放行判断仍然自洽：屏障
既不会进入 broken，也不会损坏内部状态，其余参与方继续等待。这一点跟 asyncio 走，不跟 `threading.Barrier`：后者一旦有
参与方被取消，就把屏障置为 broken。释放其余参与方是调用方的事，用 `abort()` 或 `reset()`。
被取消的参与方没有序号，也不会从 `wait()` 返回。

## `abort()` 与 `reset()`

`abort()` 把屏障置为 broken：

- 正在等待的参与方抛出 `BrokenBarrierError`；
- 之后的每一次 `wait()` 都抛 `BrokenBarrierError`，隔多久调用都一样；
- `n_waiting()` 降为 0；
- 状态是粘性的，只有 `reset()` 能清掉。

`reset()` 把屏障恢复成空的填充状态：

- 此刻还在屏障里的参与方抛出 `BrokenBarrierError`；
- 最后一个这样的参与方离开后，屏障重新填充、可以复用；
- 对空闲的屏障或 broken 的屏障，它什么都不做，只清掉 broken 状态。

两者都是普通的非挂起函数，asyncio 那边却写作 `async def`。内部临界区从不挂起（只有等待释放会走到 weave 内阻塞点，
条件变量在这段等待里放下锁）；每个瞬间只有一个活动进程，内部锁不会有争用。

## 示例：到达序号与复用

```cpp
#include <algorithm>
#include <vector>

#include <array>
#include <cstddef>
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(barrier_demo) {
  constexpr std::size_t parties = 3;
  Barrier barrier(parties);
  std::array<std::size_t, parties> index{};
  std::vector<Task> task;
  task.reserve(parties);

  for (std::size_t i = 0; i < parties; ++i) {
    task.push_back(create_task("party", [&, i] { index[i] = barrier.wait(); }));
  }
  for (auto& t : task) t.await();

  // 序号是 [0, parties) 的一个排列。
  std::array<bool, parties> seen{};
  for (std::size_t i : index) {
    if (i >= parties || seen[i]) throw std::logic_error("barrier_demo: duplicate index");
    seen[i] = true;
  }
  if (barrier.broken()) throw std::logic_error("barrier_demo: barrier left broken");
  if (barrier.n_waiting() != 0) throw std::logic_error("barrier_demo: parties still waiting");

  // 同一个屏障还能服务第二代。
  task.clear();
  for (std::size_t i = 0; i < parties; ++i) {
    task.push_back(create_task("party", [&, i] { index[i] = barrier.wait(); }));
  }
  for (auto& t : task) t.await();
  if (barrier.broken()) throw std::logic_error("barrier_demo: second generation broke");
  if (barrier.n_waiting() != 0) {
    throw std::logic_error("barrier_demo: second generation did not trip");
  }
}
```

每个参与方都拿到一个互不相同的序号。拿到 `parties - 1` 的参与方触发了这一代。屏障之后由谁干活，
是应用的选择，屏障不替它决定。

## 示例：abort 释放所有参与方

不要为此引入共享标志。用 `Event` 给 abort 定序：一个参与方停在 `wait()`，驱动任务等到“已停放”
事件，再调用 `abort()`：

```cpp
WEAVE_TEST(barrier_abort_demo) {
  Barrier barrier(2);
  Event parked;

  Task party = create_task("party", [&] {
    parked.set();          // 即将阻塞
    try {
      barrier.wait();      // 会被驱动任务 abort
      throw std::logic_error("abort_demo: barrier did not break");
    } catch (const BrokenBarrierError&) {
      // 预期路径
    }
  });

  parked.wait();           // 该参与方已进入 wait()（事件排序）
  barrier.abort();
  party.await();
  if (!barrier.broken()) throw std::logic_error("abort_demo: missing broken state");
}
```

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Barrier(parties)` | `parties == 0` | `std::invalid_argument` |
| `wait()` | 屏障已 broken，或等待期间 broken/reset | `BrokenBarrierError` |
| `wait()` | 等待中的参与方被取消 | `CancelledError`；屏障既不 broken 也不损坏 |
| `abort()` / `reset()` | 任意状态 | 不抛异常 |

## 相关

- [Condition](locks.md#condition)：保护屏障状态，并负责放行时的唤醒。
- [Event](event.md)：`Condition` 用来放行等待方的唤醒原语。
- [Combinators](sync.md)：常见的“等待全部参与方”形状用 `TaskGroup`。
- [概念：事件投递有三种形状](../concepts.md#事件有三种)。
