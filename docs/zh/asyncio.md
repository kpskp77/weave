# C++ ↔ asyncio

weave 的 API 语义**跟随 asyncio**，以 **Python 3.14** 为对照基准。表里的最低版本标注（如
`asyncio 3.9+`、`asyncio 3.12+`）只说明该接口或行为从哪个版本开始出现，不改变对照基准。

## 映射

| C++（weave） | Python（asyncio） | 说明 |
|---|---|---|
| `create_task(name, fn)` | `asyncio.create_task(coro)` | fn 是普通函数；只调度，不立即执行 |
| `task.await()` | `await task` | FAILED 时重抛其异常；CANCELLED 时抛 `CancelledError` |
| `task.cancel(msg)` | `task.cancel(msg)` | 协作式；msg 同 asyncio 3.9+，注入时与在 `await` 处重抛时都保留 |
| `task.done()` / `task.cancelled()` | `task.done()` / `task.cancelled()` | |
| `task.get_name()` | `task.get_name()` | |
| `task.id()` | `id(task)` | 稳定、单调递增、不回收；无效句柄为 -1 |
| `current_task()` | `asyncio.current_task()` | 返回 `optional<Task>`；没有任务上下文（harness 链、done 回调）时为 `nullopt`；不挂起 |
| `sleep(d)` | `await asyncio.sleep(t)` | `sleep(0_fs)` 只让出一次，时间不前进 |
| `now()` | `loop.time()` | 绝对仿真时间；不挂起，单调不减 |
| `time_point` + `wait_until(tp)` | `loop.call_at` | `wait_until(now() + d)` ≡ `sleep(d)`；截止时间已过则不挂起，直接返回 |
| `Event` | `asyncio.Event` | set/clear 竞态按边沿语义处理；标志一直保持（sticky） |
| `Pulse` | — | 纯边沿（asyncio 没有对应设施，名字按 C++ 惯例取）：`fire()` 只唤醒此刻在场的等待者，不留标志；先 fire 后 wait **记不住**；`generation()` 供调用方核对是否漏了边沿；只在 SystemVerilog 侧使用的 `weave_notify` 与原生 `event` 同语义，另有有界等待 `wait_notify_for`、`generation` 和销毁私有事件的 `close`，没有 C++ 绑定 |
| `sv::Edge` | — | 具名跨语言边沿（asyncio 没有对应设施，名字按 C++ 惯例取）：`sv::Edge e{"clk"}` 用名字把 C++ 与 SV 的 `weave_edge` 绑到同一个事件上，两种创建顺序都成立；`fire()`/`wait()` 遵循 SystemVerilog 原生 `event` 语义（不锁存，先 fire 后 wait 会丢失）；边沿按名字共享并存活于整轮运行，不是按对象的 `Pulse`；`bound()` 报告 testbench 是否认领了该名字（SystemC 后端恒为 false） |
| `Lock` | `asyncio.Lock` | FIFO 交接；`LockGuard` ≡ `async with lock` |
| `Condition` | `asyncio.Condition` | Lock + `wait`/`notify`/`notify_all`；`wait()` 返回前会重新持有锁 |
| `Semaphore` | `asyncio.Semaphore` | 计数信号量；`SemaphoreGuard` ≡ `async with semaphore` |
| `BoundedSemaphore` | `asyncio.BoundedSemaphore` | 与 Semaphore 相同；释放超过上界会抛 `std::logic_error`（≡ `ValueError`）；`BoundedSemaphoreGuard` ≡ `async with bounded_semaphore` |
| `Barrier` | `asyncio.Barrier` | 固定参与方数量的会合点 |
| `Queue<T>` | `asyncio.Queue` | FIFO 队列；有界（`maxsize`）或无界；等待的调用按 FIFO 排队 |
| `PriorityQueue<T>` / `LifoQueue<T>` | `asyncio.PriorityQueue` / `asyncio.LifoQueue` | API 与 `Queue` 相同；最小优先（小顶堆 ≡ heapq）/ 后进先出 |
| `gather(t1, t2, ...)` | `await asyncio.gather(*aws)` | 默认形式（首个失败即抛出） |
| `gather({t1, ...}, return_exceptions)` | `await asyncio.gather(*aws, return_exceptions=True)` | 返回 `vector<exception_ptr>`，不会提前抛出 |
| `wait_for(t, d)` | `await asyncio.wait_for(aw, t)` | asyncio 3.12+ 超时语义；取消**等待者**同样会取消 `t`，并等它落地 |
| `timeout(body, d)` | `async with asyncio.timeout(d)` | 给一段工作划上界：任务体作为子任务运行，超时先取消、等它落地，再抛 `TimeoutError`；期限覆盖任务体的整段执行，因为这里没有协程块，期限没法在进入时挂上 |
| `wait({t1, ...}, return_when, timeout)` | `await asyncio.wait(fs, ...)` | 返回 `{done, pending}`；不取消子任务 |
| `shield(t)` | `asyncio.shield(aw)` | 返回代理任务；取消/超时止步于代理 |
| `as_completed({t1, ...})` | `asyncio.as_completed(fs)` | `next()` 阻塞，按完成顺序产出 |
| `TaskGroup` + `tg.create_task` / `tg.wait()` / `tg.cancel(msg)` | `asyncio.TaskGroup` | 结构化并发；子任务失败会取消同组其他子任务，等全部结束才抛 `ExceptionGroup`；等待者的取消重新置位后仍然保留，且保留原 msg；`cancel(msg)` 对应 Python 3.15 的 `TaskGroup.cancel()`，属于 3.14 基准之外的扩展 |
| `CancelledError` | `asyncio.CancelledError` | 取消信号；**不**派生自 `std::exception`，详见 [架构](architecture.md) |
| `ExceptionGroup` | `ExceptionGroup`（由 `asyncio.TaskGroup` 抛出） | 聚合 `TaskGroup` 的子任务失败，按完成顺序排列；只有一个失败时也会打包成组 |
| `TimeoutError` | `TimeoutError` | 超时信号；派生自 `std::exception` |
| `BrokenBarrierError` | `asyncio.BrokenBarrierError` | 屏障被破坏或重置的信号；派生自 `std::runtime_error`（≡ `RuntimeError`） |
| `QueueEmpty` / `QueueFull` / `QueueShutDown` | `asyncio.QueueEmpty` / `asyncio.QueueFull` / `asyncio.QueueShutDown` | `*_nowait` 形式抛 `QueueEmpty`/`QueueFull`；阻塞版 `put()`/`get()` 还会抛 `QueueShutDown`；派生自 `std::runtime_error`（≡ `RuntimeError`） |
| `weave::fatal(why)` | — | 结束运行（asyncio 没有对应设施，名字按 C++ 惯例取）：打印 `weave: fatal: <why> (task N '<name>')`、dump 等待图，再经后端的失败通道（`$fatal` / `SC_REPORT_FATAL`）终止；不抛异常，也不返回 |
| `WEAVE_TEST` + 注册表 | pytest / 各类 runner | asyncio 没有对应设施，由后端引导入口驱动 |

## 模型差异

映射表之外还有三处结构性差异。绝大多数误用都出在这三处：

- **契约违例直接终止运行**：core 能证明的违例不可恢复，包括可诊断的等待环（对自己
  `Task::await()`、在组内子任务里调 `TaskGroup::wait()`、对自己调 `shield()`），以及在没有任务
  上下文时发起任务生命周期类组合等待。这类调用一律先打印
  `weave: fatal: <what> (site <file:line>, task N '<name>')`、dump 等待图，再终止仿真（`$fatal` /
  `SC_REPORT_FATAL`）。它们刻意不走异常：随便一个 `catch (...)`
  都会把必然的挂死变成一次“只是有点慢”的运行；而在无主调用点上退栈，异常会直接穿过使用方自己的 DPI
  export。调用方自己能恢复的误用（`Lock`/`Semaphore` 协议错误、组合子误用）仍然抛
  `std::logic_error`。
- **没有协程，也没有 await**：组合子是普通的阻塞调用，不是 awaitable。叶子等待和同步类组合等待
  （`sleep`、`Event`/`Pulse`/`sv::Edge` 等待、`gather`，以及 `Lock`/`Semaphore`/`Barrier`/`Queue`/
  `Condition`）没有任务上下文也能用；任务生命周期类组合等待（`Task::await`、`wait_for`、`timeout`、
  `wait`、`as_completed::next`、`TaskGroup::wait`）则需要任务上下文，否则走致命路径。所有组合子都不返回
  future：默认的 `gather(...)` 阻塞到任务落地，或到出现首个失败/取消，本身没有返回值。
- **没有事件循环对象**：调度由仿真内核承担，也没有可供调用或驱动的 loop 对象。`create_task`
  创建的任务不会立刻运行：**父任务到达下一个阻塞点（或者结束）之后**，它才开始跑。这时序与
  asyncio 的 `create_task` 一致。

取消本身不是差异，两边都是同一套协作式模型：`cancel()` 只置标志、唤醒任务，`CancelledError`
在 weave 内阻塞点注入，调用栈按普通异常传播展开，RAII 一定执行。weave 禁掉的是硬杀（`process::kill()`、SV
`disable`）：仿真环境提供了这条路，这套设计明确不走。

## Python 版本差异

文档里关于 asyncio 的陈述都以 Python 3.14 为准，除非该处另有说明。

- **Python 3.15** 新增 `TaskGroup.cancel()` 和 `GeneratorExit` 特例。weave 提前实现了
  `TaskGroup::cancel(msg)`，它不属于 3.14 基准；C++ 没有 `GeneratorExit` 的对应物。
- 低于基准的接口最低版本如下：`task.cancel(msg)` 从 3.9 开始提供，`TaskGroup`、`timeout`、
  `Barrier`、`ExceptionGroup` 从 3.11 开始提供，`wait_for` 采用 3.12+ 的超时语义，
  `Queue.shutdown()` / `QueueShutDown` 从 3.13 开始提供。

## 已知偏差

- `Barrier` 没有 `async with` 形式：守卫没法把 `wait()` 的索引交还给函数体，而 Python 的
  `async with barrier` 就能做到：它返回的正是 `wait()` 的索引，所以请显式调用 `wait()`。`abort()` /
  `reset()` 在 asyncio 里写作 `async def`，在 weave 里是普通的非挂起成员函数。
- 子任务失败优先于等待者的取消时，`TaskGroup::wait()` 重新置位取消标志，并保留等待者原来的 msg，下一次抛出的 `CancelledError` 仍带它。Python 3.14 在同一分支调用 `uncancel()` / `cancel()` 时不传 msg，下一次 `CancelledError` 没有 msg。保留 msg 是 weave 的有意选择。
