# `<weave/queue.hpp>` —— Queue、PriorityQueue、LifoQueue

[English](../../guide/queue.md) | 简体中文

```cpp
template <typename T> using Queue = /* FIFO */;          // Queue(std::size_t maxsize = 0)
template <typename T> using LifoQueue = /* LIFO */;
template <typename T> using PriorityQueue = /* 小顶堆，T 需可比较 */;
// 三者都有：put/put_nowait、get/get_nowait、qsize/empty/full/maxsize、
//          task_done、join、shutdown(bool immediate = false)
class QueueEmpty / QueueFull / QueueShutDown : std::runtime_error;
```

容易误读之处：`shutdown()` 立即关闭 put，但 `get()` 仍能把已在队列里的元素取完；
`immediate = true` 一次调用内排空队列并结清 `join()` 的记账。shutdown 之后 `task_done()`
依然有效，用来结清已送出元素的账。
