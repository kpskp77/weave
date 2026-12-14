# API 参考

weave 的公开 C++ 符号全部声明在 `include/weave/` 下，按领域分成多个头文件；总头文件
`<weave/weave.hpp>` 一次包含全部。公开面里 SystemVerilog 的那一半是包 `sv/weave_pkg.sv`，两半
共用同一页文档。本参考逐符号写明契约：做什么、是否挂起、能否被取消、抛什么异常、能从哪些
上下文调用，再给出一个把预期用法钉死的示例。

## 页面怎么读

API 就是普通的阻塞式 C++：没有协程、没有 `await`、没有 future。一次调用要么在同一个仿真时刻
返回，要么挂起调用者所在的整个进程。表格各列含义如下：

| 列 | 含义 |
|---|---|
| **挂起** | `no`：不把控制权交给别的任务；`queued`：无法立刻完成时才挂起；`yes`：条件未满足就挂起；`bounded`：挂起时还带一条截止时间分支。 |
| **可取消** | 任务在等待期间被取消时，能否在这一处注入 `CancelledError`。无主等待（见下文）没有任务可取消，因此永远不能取消。 |
| **抛出** | 除无处不在的 `CancelledError` 之外的异常。具体条件见各页 **失败** 一节。 |

## 头文件与页面

| 头文件 | 公开符号 | 参考 |
|---|---|---|
| `<weave/time.hpp>` | `duration`、`time_point`、`now`、`wait_until`、`literals` | [Time](time.md) |
| `<weave/task.hpp>` | `Task`、`create_task`、`current_task`、`sleep`、`CancelledError` | [Tasks](task.md) |
| `<weave/event.hpp>` | `Event`、`Pulse` | [Event](event.md) |
| `<weave/locks.hpp>` | `Lock`、`LockGuard`、`Condition` | [Lock](locks.md) |
| `<weave/queue.hpp>` | `Queue<T>`、`LifoQueue<T>`、`PriorityQueue<T>`、`QueueEmpty`、`QueueFull`、`QueueShutDown` | [Queue](queue.md) |
| `<weave/semaphore.hpp>` | `Semaphore`、`SemaphoreGuard`、`BoundedSemaphore`、`BoundedSemaphoreGuard` | [Semaphore](semaphore.md) |
| `<weave/barrier.hpp>` | `Barrier`、`BrokenBarrierError` | [Barrier](barrier.md) |
| `<weave/sync.hpp>` | `gather`、`wait_for`、`timeout`、`wait`、`shield`、`as_completed`、`TaskGroup`、`TimeoutError`、`ExceptionGroup` | [Combinators](sync.md) |
| `<weave/debug.hpp>` | `debug::snapshot`、`debug::take_unretrieved_failures`、`debug::dump`、`weave::fatal` | [Diagnostics](debug.md) |
| `<weave/sv.hpp>` | `sv::Edge`、`lookup_edge`、`claim_edge` | [SystemVerilog](sv.md) |
| `sv/weave_pkg.sv` | `weave_run`、`weave_edge`、`weave_pulse`、`weave_s` … `weave_fs`、`weave_sv_now_fs` | [SystemVerilog](sv.md) |
| `<weave/test.hpp>` | `WEAVE_TEST`、`register_test` | [Tests](test.md) |
| `<weave/sc.hpp>` | `weave::sc::run` | [Tests](test.md#weavescrun) |

头文件按 `time → task/event → sync → test` 分层，每个头文件只包含它下层的内容。任何位置都可以
直接包含 `<weave/weave.hpp>`。

## 挂起点与任务上下文

**任务上下文**指正在执行 weave 任务体的进程。`current_task()` 能报告它；调度链（完成回调、
后端引导代码）和 testbench 进程没有任务上下文。会挂起的调用据此分成两类：

| 类别 | 成员 | 无任务上下文时 |
|---|---|---|
| 会挂起的调用 | `sleep`、`wait_until`、`Event::wait`、`Pulse::wait`、`sv::Edge::wait`、`Lock::acquire`、`Condition::wait`、`Semaphore::acquire`、`Barrier::wait`、`Queue::put`/`get`/`join`、`gather` | 允许，作为**无主等待**：没有 `TaskRecord` 时进程停在同一个阻塞点，等待由 `debug::snapshot().ownerless_waiters` 列出；没有任务可取消，取消无法投递；只有带时长的重载能给它设界。在任务体内调用时，它们都拥有这次等待，取消从阻塞点注入。 |
| 任务生命周期调用 | `Task::await`、`wait_for`、`timeout`、`wait`、`as_completed::next`、`TaskGroup::wait` | **致命**。它们需要一个任务来承担这次等待；核心打印 `weave: fatal: ...` 并结束本次运行。 |

不存在单独的“叶子等待”类别：每次挂起都落在同一个基于 `Event` 的阻塞点，`sleep` 与
`Lock::acquire` 的区别在于挂起前发布什么，而不在于挂起方式。上表按调用对调用者身份的需求划分：
不需要身份，或需要 `TaskRecord`。

SystemVerilog 侧的等待（`weave_run`、`wait_edge`、`wait_edge_for`、`wait_pulse`、
`wait_pulse_for`）不属于上表任何一行：它挂起的是 testbench 进程，这种进程从不携带任务身份，
因此永不可取消，唯一的出路是消费者跑完，或者等到一个界限。它们见 [SystemVerilog](sv.md) 页。

`create_task`、`Task::cancel`、各类查询、`Event::set`/`clear`、`Pulse::fire`、`Lock::release`、
`Semaphore::release`、`Barrier::abort`/`reset`、`Queue::shutdown`、`debug::snapshot` 和
`debug::dump` 都不挂起，任何执行仿真代码的进程都能调用。

如果挂起点位于仿真器调用栈之内——例如 `import "DPI-C"` 里的 C++ 代码发起阻塞调用——这次等待
仍归属某个任务，仍可取消，但 `CancelledError` 必须在 import 返回前接住：异常不允许穿过
import。后端原因见架构页。

## 失败分档

失败分三档。各页的 **失败** 表只列本页成员可能产生的那几条。

| 档位 | 类型 | 典型原因 |
|---|---|---|
| 可恢复的误用 | `std::logic_error` | 未持有时 `Lock::release`、`BoundedSemaphore` 过度释放、无效的 `Task` 句柄、组合器误用。抛出前不改动任何状态。 |
| 运行期失败 | `CancelledError`、`TimeoutError`、`BrokenBarrierError`、`QueueEmpty`、`QueueFull`、`QueueShutDown`、`ExceptionGroup`、`std::overflow_error`、`std::domain_error` | 取消落地、截止时间到期、屏障被打破、队列无法完成调用，或算术超出可表示范围。除 `CancelledError` 外都派生自 `std::exception`。 |
| 契约违例 | 无异常，运行结束 | 无任务上下文时调用任务生命周期接口、`Task::await()` 等待自己、`TaskGroup::wait()` 在自己的子任务里调用、对运行中的任务调用 `shield()`，或调用 `weave::fatal(why)`。核心打印诊断、转储等待图，再经后端的失败通道终止。 |

`CancelledError` 刻意**不**派生自 `std::exception`；按类型捕获，或者写 `catch (...)`。
`TimeoutError`、`BrokenBarrierError`、`QueueEmpty`、`QueueFull`、`QueueShutDown` 和
`ExceptionGroup` 都派生自 `std::exception`，通用兜底可以处理。

## 所有页面共同的契约

- **句柄共享。** `Event`、`Pulse`、`Lock`、`Condition`、`Semaphore`、`BoundedSemaphore`、
  `Barrier`、`Queue<T>` 及其排序变体都是指向共享对象的值句柄。复制只复制引用；按值传进任务体，
  两边操作的是同一个对象。`Task` 也是句柄，但复制只复制身份。
- **不保证线程安全。** 模型保证每个瞬间只有一个仿真进程在跑；原语不需要内部互斥，也不供 OS
  线程使用。
- **只认仿真时间。** 截止时间、超时、`debug::snapshot` 的等待时长都按仿真时间计，与墙上时钟
  无关。
- **挂起前先发布状态。** 调用一旦挂起，别的任务就可能运行并读取调用者写下的所有内容。挂起
  之前，共享状态必须一致。
- **C++17 是下限。** 公开头文件不要求任何 C++20 特性。

这些规则背后的模型——任务、挂起点、取消、终态——见[概念](../concepts.md)；与 asyncio 的
对应关系见[映射表](../asyncio.md)。
