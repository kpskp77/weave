# Queue

**头文件：** `<weave/queue.hpp>`

`Queue<T>` 是有界或无界的先进先出队列；`LifoQueue<T>` 和 `PriorityQueue<T>` 只在元素取出的
顺序上不同。三者的语义与 `asyncio.Queue`、`LifoQueue`、`PriorityQueue` 一一对应，Python 3.13
的 `shutdown()` 也算在内。三个名字背后是同一套引擎，所以容量、等待者公平性、取消投递、`join()`
记账和关闭行为完全一致。

## 概览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Queue<T>(maxsize = 0)` | 否 | — | — |
| `put(T)` | 满时排队 | 是 | `QueueShutDown`、`CancelledError` |
| `put_nowait(T)` | 否 | — | `QueueFull`、`QueueShutDown` |
| `get()` | 空时排队 | 是 | `QueueShutDown`、`CancelledError` |
| `get_nowait()` | 否 | — | `QueueEmpty`、`QueueShutDown` |
| `qsize()` / `empty()` / `full()` / `maxsize()` | 否 | — | 不抛异常 |
| `task_done()` | 否 | — | 多调用时 `std::logic_error` |
| `join()` | 排队到结清 | 是 | `CancelledError` |
| `shutdown(immediate = false)` | 否 | — | 不抛异常 |

## 构造与三种队列

```cpp
template <typename T> using Queue         = detail::QueueBase<T, detail::FifoStore<T>>;
template <typename T> using LifoQueue     = detail::QueueBase<T, detail::LifoStore<T>>;
template <typename T> using PriorityQueue = detail::QueueBase<T, detail::PriorityStore<T>>;

template <typename T, typename Store>
class QueueBase {
 public:
  explicit QueueBase(std::size_t maxsize = 0);

  void put(T item);
  void put_nowait(T item);
  [[nodiscard]] T get();
  [[nodiscard]] T get_nowait();

  [[nodiscard]] std::size_t qsize() const noexcept;
  [[nodiscard]] bool empty() const noexcept;
  [[nodiscard]] bool full() const noexcept;
  [[nodiscard]] std::size_t maxsize() const noexcept;

  void task_done();
  void join();
  void shutdown(bool immediate = false);
};
```

`maxsize == 0` 表示**无界**（此时 `full()` 恒为 `false`）。正的 `maxsize` 是硬容量：`qsize()`
一旦到达它，`put` 就得等。`LifoQueue` 弹出最近压入的元素；`PriorityQueue` 用 `std::greater<T>`
弹出最小的元素，因此 `T` 必须可排序。队列是值句柄：副本共享同一个队列；三个种类是不同的类型，
`PriorityQueue<int>` 不能当 `Queue<int>` 传。

## 阻塞形式与非阻塞形式

有空间时 `put` **同步**追加，不挂起，也不让出；只有队列满了才排队。有元素时 `get` 同步弹出，
只有队列空了才排队。两种情况下的排队都是唯一的阻塞点，所以排队期间置位的取消就在这里以
`CancelledError` 抛出。

`put_nowait` / `get_nowait` 从不挂起，用异常报告同样的条件：

| 调用 | 条件 | 结果 |
|---|---|---|
| `put_nowait` | 队列满 | `QueueFull` |
| `put_nowait` | 队列已关闭 | `QueueShutDown`（优先于满） |
| `get_nowait` | 队列空 | `QueueEmpty` |
| `get_nowait` | 队列空且已关闭 | `QueueShutDown`（优先） |

同一方向的等待者按 FIFO 排队，唤醒也照这个顺序：`put`/`get` 先叫醒队首。被唤醒并不等于预留，
**存储才是唯一事实来源**。被唤醒者还没恢复、还没来得及重新检查存储时，一个无需排队的调用者就
能同步取走元素或占住空位（barging）；被唤醒者发现存储已变，就重新排到队尾。这正是 asyncio 的
行为：FIFO 管的是唤醒顺序，不保证投递结果；重检循环让两种结果都正确。

## 取消与投递

取消绝不允许弄丢元素或空位：

- 还在排队时被取消——等待者被摘下，从未分配过任何东西给它；
- 取消与唤醒落在同一瞬间（取消分支获胜）——存储没有被改动，元素和空位都不丢；被取消的等待者
  转而唤醒本方向的下一个等待者，落单的元素或空出的空位总能找到接手的人；
- 被取消的投递从不计入 `task_done`。

## `task_done()` 与 `join()`

`task_done()` 把先前取出的一个元素标记为处理完毕。最后一个未结元素标记完毕时，所有阻塞的
`join()` 都随即返回。调用次数多于放入次数就抛 `std::logic_error`，失败发生在计数器下溢之前。
没有未结元素时 `join()` 立即返回，且**从不**抛 `QueueShutDown`。

计数器属于队列，不属于消费者：三个任务各取一个元素，就要调用三次 `task_done()`。消费者取出
元素后失败，若生产者还在等 `join()`，仍须在作用域守卫里补上 `task_done()`。

## `shutdown()`

`shutdown()` 关闭队列的写入端，并让它收尾：

- 之后每个 `put` / `put_nowait` 都抛 `QueueShutDown`，无论还有没有空间；
- `get` / `get_nowait` **继续排空**已排队的元素：关闭只是收尾，不是丢弃。排空之后才抛
  `QueueShutDown`；
- 所有阻塞的取者和放者都会被唤醒。取者醒来后重新检查存储：还有元素就先取走，排空之后才抛
  `QueueShutDown`。放者醒来后直接抛 `QueueShutDown`，已关闭的队列不再接受写入；
- `immediate=true` 立刻按**取出顺序**排空元素并结清 join 记账（每个被排空的元素抵掉一个未结
  单位），所以即使没人消费，`join()` 也不会挂死；
- 关闭之后 `task_done()` 仍然有效，用来结清已经投递的元素；
- 调用幂等，且从不挂起。

收尾生产者/消费者流水线，最干净的办法是关闭队列：生产者完成时调用 `shutdown()`，消费者的
`get()` 循环在队列排空后以 `QueueShutDown` 结束。不要为此改用哨兵值；`QueueShutDown` 不会和真实
元素混淆。

## 示例

```cpp
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(queue_demo) {
  Queue<int> q(2);  // 有界：第三次 put 会等待

  q.put(1);
  q.put_nowait(2);

  try {
    q.put_nowait(3);
    throw std::logic_error("queue_demo: bounded queue accepted a third item");
  } catch (const QueueFull&) {
    // 预期路径
  }

  if (q.qsize() != 2 || !q.full()) throw std::logic_error("queue_demo: wrong size");

  q.shutdown();  // 不再接受 put；把已排队的排空

  if (q.get() != 1) throw std::logic_error("queue_demo: FIFO order broken");
  q.task_done();
  if (q.get() != 2) throw std::logic_error("queue_demo: FIFO order broken");
  q.task_done();

  try {
    (void)q.get();
    throw std::logic_error("queue_demo: drained shut-down queue returned an item");
  } catch (const QueueShutDown&) {
    // 预期路径
  }

  q.join();  // 每个 put 的元素都已取出并标记
}
```

生产者/消费者一对用阻塞形式。事件顺序证明消费者已经在 `get()` 里就位，所以第一次 put 不会
丢元素：

```cpp
Queue<int> q;          // 无界
Event consumer_ready;

Task consumer = create_task("consumer", [&] {
  consumer_ready.set();
  try {
    for (;;) {
      int v = q.get();
      // ... 处理 v ...
      q.task_done();
    }
  } catch (const QueueShutDown&) {
    // 生产者已结束，队列已排空
  }
});

consumer_ready.wait();  // 此时消费者已停在 get()
q.put(1);
q.shutdown();
consumer.await();
q.join();
```

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `put` | 队列已关闭（排队前后均可能） | `QueueShutDown` |
| `put` | 排队期间被取消 | `CancelledError`；元素未追加 |
| `put_nowait` | 队列满 | `QueueFull` |
| `put_nowait` | 队列已关闭 | `QueueShutDown` |
| `get` | 队列空且已关闭 | `QueueShutDown` |
| `get` | 排队期间被取消 | `CancelledError`；未取走元素 |
| `get_nowait` | 队列空 | `QueueEmpty` |
| `get_nowait` | 队列空且已关闭 | `QueueShutDown` |
| `task_done` | 调用次数多于放入次数 | `std::logic_error` |
| `join` | 等待期间被取消 | `CancelledError`；记账不变 |

`T` 的复制或移动抛异常时，异常从 `put`/`get` 传播出去，队列保持原状态。

## 相关

- [Semaphore](semaphore.md)：计数许可走同一套 FIFO 交接。
- [Event](event.md)：每个排队调用等待的一次性信号。
- [Combinators](sync.md)：在任务层面汇合生产者与消费者。
- [概念：句柄共享](../concepts.md#句柄共享不复制)。
