# Semaphore

**头文件：** `<weave/semaphore.hpp>`

`Semaphore` 是计数许可。`acquire()` 取一个，没有可用许可时挂起；`release()` 归还一个。
`BoundedSemaphore` 还要求归还后计数不超过构造时的值，能抓住普通信号量默默接受的一类错误。
两者的语义与 `asyncio.Semaphore`、`asyncio.BoundedSemaphore` 一一对应。

## 一览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Semaphore(count = 1)` | 否 | — | — |
| `acquire()` | 计数为 0 时 | 是 | `CancelledError` |
| `release()` | 否 | — | 不抛异常 |
| `locked()` | 否 | — | 不抛异常 |
| `SemaphoreGuard(Semaphore&)` | 仅当 `acquire()` 需等待 | 是 | `CancelledError` |
| `BoundedSemaphore(count = 1)` | 否 | — | — |
| `BoundedSemaphore::release()` | 否 | — | 超过上界时 `std::logic_error` |
| `BoundedSemaphoreGuard(BoundedSemaphore&)` | 仅当 `acquire()` 需等待 | 是 | `CancelledError` |

## `Semaphore`

```cpp
class Semaphore {
 public:
  explicit Semaphore(std::size_t value = 1);

  void acquire();
  void release();

  [[nodiscard]] bool locked() const noexcept;
};
```

`value` 是初始空闲许可数。还有许可时 `acquire()` 不挂起：递减后立即返回，不让出。只有计数到
零才排队，按 FIFO 顺序。`release()` 递增计数，并在同一个不挂起的调用里把许可交给队首等待者；
存在等待者时计数保持为零，`locked()` 仍为 `true`，因为许可已经许给了等待者。`release()` 永远
成功——普通信号量没有“多归还”检查。

`locked()` 回答“现在调用 `acquire()` 会不会挂起”，即没有空闲许可时恰为 `true`。

信号量**没有所有者**：任何任务都可以归还自己没取过的许可。这使它成为信号（一个任务归还，另一个
获取），而不是锁。需要所有权时用 `Lock`。

### 取消

等待者排队期间被取消，就会被摘下并抛 `CancelledError`，永远拿不到许可。已经**获批之后**才被
取消的等待者，会先唤醒本信号量的下一个等待者，再把取消向外传播，因此许可不会落单。取消从不
改变许可计数。

## `SemaphoreGuard`

```cpp
class SemaphoreGuard {
 public:
  explicit SemaphoreGuard(Semaphore& sem);
  ~SemaphoreGuard();

  SemaphoreGuard(const SemaphoreGuard&) = delete;
  SemaphoreGuard& operator=(const SemaphoreGuard&) = delete;
};
```

守卫在构造时获取，在析构时归还，因此无论是正常离开作用域还是抛异常，许可都会归还。如果构造时
`acquire()` 被取消，守卫根本不存在，析构也不会执行——不会重复归还。守卫不得比信号量活得久。

## `BoundedSemaphore`

```cpp
class BoundedSemaphore {
 public:
  explicit BoundedSemaphore(std::size_t value = 1);

  void acquire();
  void release();

  [[nodiscard]] bool locked() const noexcept;
};
```

协议与 `Semaphore` 相同，只多一条规则：计数不得超过构造时传入的值；越界时 `release()` 在改动
任何状态之前抛 `std::logic_error`。检查先于递增，所以失败的归还不会改变计数。

信号量用来保护固定资源池时，用 `BoundedSemaphore`：没有对应获取的归还通常是逻辑错误。
初始计数为零、每个任务各归还一次的完成信号，用 `Semaphore`，因为这里的归还是有意不配对的。

```cpp
class BoundedSemaphoreGuard {
 public:
  explicit BoundedSemaphoreGuard(BoundedSemaphore& sem);
  ~BoundedSemaphoreGuard();

  BoundedSemaphoreGuard(const BoundedSemaphoreGuard&) = delete;
  BoundedSemaphoreGuard& operator=(const BoundedSemaphoreGuard&) = delete;
};
```

守卫持有自己的句柄副本（句柄共享同一信号量），不依赖调用方句柄的生命周期。它与 `acquire`
严格配对：析构次数多于构造次数时，`release()` 抛 `std::logic_error`；析构是 `noexcept`，
因此这种情况会终止。构造成功的守卫一定会归还。

## 示例：单槽位交接

```cpp
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(semaphore_demo) {
  Semaphore slots(1);  // 一个空闲槽位
  Semaphore items(0);  // 还没有产物
  int seen = 0;

  Task producer = create_task("producer", [&] {
    for (int i = 0; i < 3; ++i) {
      slots.acquire();   // 等消费者腾出槽位
      items.release();
    }
  });

  Task consumer = create_task("consumer", [&] {
    for (int i = 0; i < 3; ++i) {
      items.acquire();   // 等一个产物
      ++seen;
      slots.release();   // 把槽位还给生产者
    }
  });

  producer.await();
  consumer.await();

  if (seen != 3) throw std::logic_error("semaphore_demo: wrong item count");
  if (!slots.locked()) throw std::logic_error("semaphore_demo: permit leaked");
}
```

`items` 从零开始，消费者立刻停在 `items.acquire()`。生产者先取走唯一的槽位，归还 `items`，
消费者接手。每次获取都有对应的归还，因此最后的 `slots.locked()` 检查证明许可回到了自洽状态。

守卫让归还在异常路径上也成立：

```cpp
Semaphore pool(4);

WEAVE_TEST(guard_demo) {
  SemaphoreGuard permit(pool);
  // ... 使用四个资源之一 ...
}  // 即使函数体抛异常也会归还
```

## 示例：抓住多归还

```cpp
WEAVE_TEST(bounded_semaphore_demo) {
  BoundedSemaphore sem(1);

  sem.acquire();    // 计数 0
  sem.release();    // 计数 1，正好在上界

  try {
    sem.release();  // 多归还一次
    throw std::logic_error("bounded_semaphore_demo: over-release accepted");
  } catch (const std::logic_error&) {
    // 预期：上界拒绝归还，计数仍为一
  }
}
```

`BoundedSemaphoreGuard` 是异常安全的写法：

```cpp
BoundedSemaphore pool(4);

WEAVE_TEST(bounded_guard_demo) {
  BoundedSemaphoreGuard permit(pool);
  // ... 使用四个资源之一 ...
}  // 即使函数体抛异常也会归还
```

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `acquire` | 排队期间被取消 | `CancelledError`；未拿到许可 |
| `release` | 普通信号量 | 从不失败 |
| `release` | 有界信号量，计数已到上界 | `std::logic_error`；计数不变 |

## 相关

- [Lock](locks.md)：带所有权与互斥，同一套 FIFO 交接。
- [Queue](queue.md)：有界容量，共用同一套排队引擎。
- [概念：没有锁这种东西](../concepts.md#句柄共享不复制)。
