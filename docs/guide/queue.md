# `<weave/queue.hpp>` — Queue, PriorityQueue, LifoQueue

English | [简体中文](../zh/guide/queue.md)

```cpp
template <typename T> using Queue = /* FIFO */;          // Queue(std::size_t maxsize = 0)
template <typename T> using LifoQueue = /* LIFO */;
template <typename T> using PriorityQueue = /* min-heap, T: LessThanComparable */;
// On each: put/put_nowait, get/get_nowait, qsize/empty/full/maxsize,
//          task_done, join, shutdown(bool immediate = false)
class QueueEmpty / QueueFull / QueueShutDown : std::runtime_error;
```

The subtle part: `shutdown()` closes puts immediately but lets `get()` drain what is already
queued; `immediate = true` drains and settles the `join()` accounting in one call. `task_done()`
after shutdown stays valid, to settle items already delivered.
