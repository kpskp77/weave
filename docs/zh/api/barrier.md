# Barrier

**头文件：** `<weave/barrier.hpp>`

`Barrier` 是固定方数的会合点：每一方调用 `wait()`，前 `parties - 1` 个到达者挂起，第
`parties` 个到达者一次性释放整代。每一方拿回 `[0, parties)` 内互不相同的到达序号——第一个到达
的是 0，最后到达的是 `parties - 1`。所以协调者按序号就能选出来（常用 0，或用触发这一代的
`parties - 1`），不必引入共享标志。语义与 `asyncio.Barrier` 一致，连四种状态（填充、排空、重置、
断开）也一样。

## 一览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Barrier(parties)` | 否 | — | `parties == 0` 时 `std::invalid_argument` |
| `wait()` | 直到整代触发 | 是 | `BrokenBarrierError`、`CancelledError` |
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

`Barrier(0)` 抛 `std::invalid_argument`；屏障至少需要一方。`Barrier` 的副本共享同一屏障
（句柄语义，与 `Event`、`Lock` 相同）。

## `wait()`

这次调用先登记到达、递增 `n_waiting()`；只有第 `parties` 个到达者不挂起，其余的方都挂起。
触发屏障的那次调用释放这一代的所有方（等价于 `notify_all`），每一方返回自己的序号：第一个
到达者返回 `0`，最后一个返回 `parties - 1`。所有方在同一个仿真瞬间返回；除序号之外，它们的
后续执行没有顺序保证。

屏障可重复使用。一代的最后一个方离开后，屏障回到填充状态。排空窗口内的到达者先等待，再加入
**下一代**，因此两代不会重叠。

`wait()` 是唯一的挂起点。`abort()`、`reset()` 和状态查询从不挂起。

### 取消

等待期间被取消的一方离开屏障。代数记账和排空闸门保持一致：屏障既不 broken 也不损坏，其余方
继续等待。这里跟 asyncio 走，不跟 `threading.Barrier`——后者一旦有方被取消，就把屏障置为
broken。释放其余方是调用方的事：用 `abort()` 或 `reset()`。被取消的一方没有序号，也不会从
`wait()` 返回。

## `abort()` 与 `reset()`

`abort()` 把屏障置为 broken：

- 当前等待的方抛 `BrokenBarrierError`；
- 之后每一次 `wait()` 都抛 `BrokenBarrierError`，不论隔多久才调用；
- `n_waiting()` 降为 0；
- 该状态是粘性的——只有 `reset()` 能清除。

`reset()` 把屏障恢复为空填充状态：

- 此刻仍在屏障内的方抛 `BrokenBarrierError`；
- 最后一个这样的方离开后，屏障重新可填、可用；
- 对空闲或 broken 的屏障，它什么都不做，只清掉 broken 状态。

两者都是普通函数，都不挂起——asyncio 那边却用 `async def` 拼写。屏障的内部临界区从不挂起
（唯一的挂起点是等待释放，条件变量在等待期间放下锁）；每个瞬间只有一个活动进程，内部锁也
就不存在争用。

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

序号让每一方知道自己第几个到达；拿到 `parties - 1` 的那一方，就是触发这一代的方。谁去做屏障之后
的工作，由应用决定，屏障不替它选。

## 示例：abort 释放所有方

不要为此引入共享标志。用 `Event` 给 abort 排序：一方停在 `wait()`，驱动任务等"已停放"事件，
然后调用 `abort()`：

```cpp
WEAVE_TEST(barrier_abort_demo) {
  Barrier barrier(2);
  Event parked;

  Task party = create_task("party", [&] {
    parked.set();          // 即将阻塞
    try {
      barrier.wait();      // 会被驱动方 abort
      throw std::logic_error("abort_demo: barrier did not break");
    } catch (const BrokenBarrierError&) {
      // 预期路径
    }
  });

  parked.wait();           // 该方已进入 wait()（事件排序）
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
| `wait()` | 等待的一方被取消 | `CancelledError`；屏障既不 broken 也不损坏 |
| `abort()` / `reset()` | 任意状态 | 不抛异常 |

## 相关

- [Lock](locks.md)：屏障建立在条件变量之上。
- [Event](event.md)：整代释放所用的信号。
- [Combinators](sync.md)：常见的"等所有方"形状用 `TaskGroup`。
- [概念：事件投递有三种形状](../concepts.md#事件有三种)。
