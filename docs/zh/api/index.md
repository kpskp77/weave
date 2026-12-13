# API 参考

| 页面 | 声明 |
|---|---|
| [Time](time.md) | `duration`、字面量、`now()`、`wait_until` |
| [Tasks](task.md) | `Task`、`create_task`、`sleep`、`CancelledError` |
| [Event](event.md) | `Event`、`Pulse`；粘滞标志与纯边沿 |
| [Lock](locks.md) | `Lock`、`LockGuard`、`Condition` |
| [Queue](queue.md) | `Queue`、`PriorityQueue`、`LifoQueue`；`QueueEmpty`、`QueueFull`、`QueueShutDown` |
| [Semaphore](semaphore.md) | `Semaphore`、`SemaphoreGuard`、`BoundedSemaphore`、`BoundedSemaphoreGuard` |
| [Barrier](barrier.md) | `Barrier`、`BrokenBarrierError` |
| [Combinators](sync.md) | `gather`、`wait_for`、`timeout`、`wait`、`shield`、`as_completed`、`TaskGroup`、`ExceptionGroup` |
| [Diagnostics](debug.md) | `debug::snapshot`、`debug::dump`、`debug::take_unretrieved_failures`、`weave::fatal` |
| [SV edges](sv.md) | `sv::Edge` |
| [Tests](test.md) | `WEAVE_TEST`、`weave::sc::run()` |

这些页背后的概念——任务、挂起点、时间、取消、失败分档——参见[概念](../concepts.md)；
与 asyncio 的对应关系参见[映射表](../asyncio.md)。
