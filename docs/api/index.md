# API reference

| Page | Declares |
|---|---|
| [Time](time.md) | `duration`, literals, `now()`, `wait_until` |
| [Tasks](task.md) | `Task`, `create_task`, `sleep`, `CancelledError` |
| [Event](event.md) | `Event`, `Pulse`; sticky flag vs pure edge |
| [Lock](locks.md) | `Lock`, `LockGuard`, `Condition` |
| [Queue](queue.md) | `Queue`, `PriorityQueue`, `LifoQueue`; `QueueEmpty`, `QueueFull`, `QueueShutDown` |
| [Semaphore](semaphore.md) | `Semaphore`, `SemaphoreGuard`, `BoundedSemaphore`, `BoundedSemaphoreGuard` |
| [Barrier](barrier.md) | `Barrier`, `BrokenBarrierError` |
| [Combinators](sync.md) | `gather`, `wait_for`, `timeout`, `wait`, `shield`, `as_completed`, `TaskGroup`, `ExceptionGroup` |
| [Diagnostics](debug.md) | `debug::snapshot`, `debug::dump`, `debug::take_unretrieved_failures`, `weave::fatal` |
| [SV edges](sv.md) | `sv::Edge` |
| [Tests](test.md) | `WEAVE_TEST`, `weave::sc::run()` |

The concepts behind all of them — task, blocking point, time, cancellation, failure grades — are on
[concepts](../concepts.md); the asyncio correspondence is the [mapping table](../asyncio.md).
