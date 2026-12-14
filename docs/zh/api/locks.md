# Lock

**头文件：** `<weave/locks.hpp>`

`Lock` 是不可重入、按 FIFO 交接的互斥量，`LockGuard` 是它的作用域形式，`Condition` 建立在二者
之上。三者分别对应 `asyncio.Lock`、`async with lock:` 和 `asyncio.Condition`，都是值句柄：
副本共享同一个底层对象。

## 一览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Lock()` | 否 | — | — |
| `Lock::acquire()` | 需要排队时 | 是 | `CancelledError` |
| `Lock::release()` | 否 | — | 未持有时 `std::logic_error` |
| `Lock::locked()` | 否 | — | 不抛异常 |
| `LockGuard(Lock&)` | 锁被占用时排队 | 是 | `CancelledError`（不会持有锁） |
| `~LockGuard()` | 否 | — | 误用直接终止 |
| `Condition()` / `Condition(Lock)` | 否 | — | — |
| `Condition::acquire()` | 同 `Lock::acquire` | 是 | `CancelledError` |
| `Condition::release()` | 否 | — | 未持有时 `std::logic_error` |
| `Condition::wait()` | 是 | 是 | 未持锁时 `std::logic_error`；`CancelledError` |
| `Condition::wait_for(pred)` | 是，直到 `pred()` | 是 | 同 `wait()` |
| `Condition::notify(n)` / `notify_all()` | 否 | — | 未持锁时 `std::logic_error` |

## `Lock`

```cpp
class Lock {
 public:
  Lock();

  void acquire();
  void release();
  bool locked() const noexcept;
};
```

### 获取

锁空闲时 `acquire()` **立即**取得：不挂起，也不让出。所以判断“是否已被占用”可以直接写成
`if (!lock.locked()) lock.acquire();`，不会改变调度。锁已被占用时，调用者在一次性的 `Event`
上排队；排队是唯一的挂起点，排队期间被取消就在那里抛 `CancelledError`，此时调用者并不持有锁。

### 公平与交接

等待者按到达顺序得到服务。`release()` 不是简单解锁：它在**同一次不挂起的调用**里把所有权交给
队首，交接过程中 `locked()` 始终为真。不存在“已释放但还没被接手”的空窗，新来的 `acquire()`
也插不到已排队者前面。

如果锁已经交给队首、队首却在此时被取消，核心把所有权转交给下一个等待者；取消不会让锁丢失。
未持有时调用 `release()` 会在改动任何状态之前抛 `std::logic_error`。

### 所有权

与 asyncio 相同，锁**不记录所有者**：不记谁持有、不检查释放者是不是持有者，也不可重入。同一个
任务连续获取两次，会等自己释放——自死锁，死锁报告会显示一条指向自己的等待边。任何任务都可以
释放别的任务持有的锁；这是裸互斥量，不是所有权令牌。

## `LockGuard`

```cpp
class LockGuard {
 public:
  explicit LockGuard(Lock& lock);
  ~LockGuard();

  LockGuard(const LockGuard&) = delete;
  LockGuard& operator=(const LockGuard&) = delete;
};
```

`async with lock:` 的 C++ 对应物：构造调用 `acquire()`，并自己持有一份句柄；析构调用
`release()`。析构函数不抛异常，也不挂起。`acquire()` 抛 `CancelledError` 时构造失败，guard
根本不存在，因此不会释放任何东西。栈展开期间遇到取消，由析构函数负责释放，与离开
`async with` 块时一致。

误用——例如先手工 `release()` 再让 guard 析构——会让 `noexcept` 析构函数对一个未持有的锁调用
`release()`，直接**终止**进程。不要把手工释放和 guard 混用。

## `Condition`

```cpp
class Condition {
 public:
  Condition();
  explicit Condition(Lock lock);

  void acquire();
  void release();
  bool locked() const noexcept;
  Lock& mutex() noexcept;

  void wait();
  template <typename Pred>
  void wait_for(Pred pred);
  void notify(std::size_t n = 1);
  void notify_all();
};
```

条件变量绑定到一把锁。`acquire()`、`release()`、`locked()` 都转给底层锁，因此
`LockGuard guard(cond.mutex())` 就是进入临界区的作用域写法。`Condition()` 新建一把锁；
`Condition(Lock)` 复用已有的锁，对应 `asyncio.Condition(lock)`。

### `wait()`

要求已持有锁，否则抛 `std::logic_error`。整个调用是一段原子序列：

1. 在条件变量上排队；
2. **放开底层锁**；
3. 阻塞到被通知；

被唤醒后，它在返回**之前重新取得锁**。所以不变量“`wait()` 返回时临界区重新成立”始终有效，
谓词可以安全复查。

等待期间发生取消，锁也不能丢：等待者先从条件队列摘下，重新取得锁，然后才抛 `CancelledError`。
捕获时锁在手里，这正是 asyncio 3.13+ 的要求。

### `wait_for(pred)`

```cpp
template <typename Pred>
void wait_for(Pred pred);
```

即 `while (!pred()) wait();`。谓词在持锁状态下运行，因此不得阻塞：在谓词里调用 `sleep()`、
`Queue::get()` 或内层 `wait()` 会自死锁。谓词必须能用 `pred()` 调用，也要接受 `!` 做布尔
判断；不满足时是带具名 `static_assert` 诊断的编译错误，不会退化成一长串模板报错。

`wait_for` 返回时锁在手里。虚假通知只会让谓词再求值一次，绝不会让它虚假返回。

### `notify` / `notify_all`

两者都要求已持有锁（否则 `std::logic_error`）。`notify(n)` 按 FIFO 顺序最多唤醒前 `n` 个
等待者；`notify_all()` 唤醒全部。唤醒只是**放行**：被唤醒者仍要通过锁自己的 FIFO 队列重新
取得锁，`notify` 不交接锁。`notify(0)` 一个也不唤醒，合法。

## 示例

```cpp
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(lock_demo) {
  Lock lock;
  int counter = 0;

  Task writer = create_task("writer", [&] {
    LockGuard guard(lock);
    counter = 41;
  });

  Task reader = create_task("reader", [&] {
    LockGuard guard(lock);
    counter += 1;
  });

  writer.await();
  reader.await();

  if (counter != 42) throw std::logic_error("lock_demo: update lost");
}
```

条件变量把标志变成可等待的谓词：

```cpp
Condition ready;
bool done = false;

Task producer = create_task("producer", [&] {
  {
    LockGuard guard(ready.mutex());
    done = true;
    ready.notify();
  }
});

Task consumer = create_task("consumer", [&] {
  LockGuard guard(ready.mutex());
  ready.wait_for([&] { return done; });
  // 这里锁重新在手里
});

consumer.await();
producer.await();
```

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Lock::release()` | 未持有锁 | `std::logic_error` |
| `Lock::acquire()` | 排队期间被取消 | `CancelledError`；不持有锁 |
| `LockGuard` 构造 | 获取期间被取消 | `CancelledError`；无 guard，未持有任何东西 |
| `~LockGuard()` | guard 的锁被手工释放过 | `std::terminate` |
| `Condition::wait()` | 未持有底层锁 | `std::logic_error` |
| `Condition::wait()` | 等待期间被取消 | 重新取锁，然后抛 `CancelledError` |
| `Condition::notify*()` | 未持有底层锁 | `std::logic_error` |
| `Condition::wait_for` | 谓词阻塞 | 自死锁，见[诊断](debug.md) |

## 相关

- [Semaphore](semaphore.md)：计数许可与有界变体。
- [Event](event.md)：每次排队等待都挂在一个一次性事件上。
- [Combinators](sync.md)：`TaskGroup` 与任务级同步。
- [概念：交接与插队](../concepts.md#交接与插队)。
