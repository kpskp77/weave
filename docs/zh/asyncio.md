# C++ ↔ asyncio

weave 的 API 语义**遵循 asyncio**。

## 映射

| C++（weave） | Python（asyncio） | 说明 |
|---|---|---|
| `create_task(name, fn)` | `asyncio.create_task(coro)` | fn 是普通函数；只会被调度，不会立即执行 |
| `task.await()` | `await task` | FAILED 时重抛其异常；CANCELLED 时抛 `CancelledError` |
| `task.cancel(msg)` | `task.cancel(msg)` | 协作式；msg 与 asyncio 3.9+ 保持一致，注入时与在 `await` 处重抛时都会保留 |
| `task.done()` / `task.cancelled()` | `task.done()` / `task.cancelled()` | |
| `task.get_name()` | `task.get_name()` | |
| `task.id()` | `id(task)` | 稳定、单调递增、不回收；无效句柄为 -1 |
| `current_task()` | `asyncio.current_task()` | 返回 `optional<Task>`；没有任务上下文（harness 链、done 回调）时为 `nullopt`；不挂起 |
| `sleep(d)` | `await asyncio.sleep(t)` | `sleep(0)` 只让出一次，时间不前进 |
| `now()` | `loop.time()` | 绝对仿真时间；不挂起，单调不减 |
| `time_point` + `wait_until(tp)` | `loop.call_at` | `wait_until(now() + d)` ≡ `sleep(d)`；截止时间已过则不挂起，直接返回 |
| `Event` | `asyncio.Event` | set/clear 竞态按边沿语义处理；标志会一直保持（sticky） |
| `Pulse` | — | 纯边沿（asyncio 没有对应设施，因此采用 C++ 命名）：`fire()` 只唤醒此刻在场的等待者，不留标志；先 fire 后 wait **不会**被记住；`generation()` 供调用方核对是否漏了边沿；SV 侧有同名类 `weave_pulse`（`fire` / `wait_pulse` / `wait_pulse_for` / `generation` / `close`，其中 `close` 销毁事件） |
| `sv::Edge` | — | 具名跨语言边沿（asyncio 没有对应设施，因此采用 C++ 命名）：`sv::Edge e{"clk"}` 用名字把 C++ 与 SV 的 `weave_edge` 绑到同一个事件上，两种创建顺序都成立；`fire()`/`wait()` 与 `Pulse` 同语义（先 fire 后 wait 会丢失）；`bound()` 表示 testbench 是否已认领该名字（SystemC 后端恒为 false） |
| `Lock` | `asyncio.Lock` | FIFO 交接；`LockGuard` ≡ `async with lock` |
| `Condition` | `asyncio.Condition` | Lock + `wait`/`notify`/`notify_all`；`wait()` 返回前会重新持有锁 |
| `Semaphore` | `asyncio.Semaphore` | 计数信号量；`SemaphoreGuard` ≡ `async with semaphore` |
| `BoundedSemaphore` | `asyncio.BoundedSemaphore` | 与 Semaphore 相同；释放超过上界会抛 `std::logic_error`（≡ `ValueError`）；`BoundedSemaphoreGuard` ≡ `async with bounded_semaphore` |
| `Barrier` | `asyncio.Barrier` | 固定参与方数量的会合点 |
| `Queue<T>` | `asyncio.Queue` | FIFO 队列；有界（`maxsize`）或无界；阻塞调用按 FIFO 排队 |
| `PriorityQueue<T>` / `LifoQueue<T>` | `asyncio.PriorityQueue` / `asyncio.LifoQueue` | API 与 `Queue` 相同；最小优先（小顶堆 ≡ heapq）/ 后进先出 |
| `gather(t1, t2, ...)` | `await asyncio.gather(*aws)` | 默认形式（首个失败即抛出） |
| `gather({t1, ...}, return_exceptions)` | `await asyncio.gather(*aws, return_exceptions=True)` | 返回 `vector<exception_ptr>`，不会提前抛出 |
| `wait_for(t, d)` | `await asyncio.wait_for(aw, t)` | asyncio 3.12+ 超时语义；取消**等待者**同样会取消 `t`，并等它结束 |
| `timeout(body, d)` | `async with asyncio.timeout(d)` | 给一段工作设定上界：body 作为子任务运行，超时先取消、等它结束，再抛 `TimeoutError`；期限覆盖 body 的整个执行过程（这里没有协程块，无法在进入时开始计时） |
| `wait({t1, ...}, return_when, timeout)` | `await asyncio.wait(fs, ...)` | 返回 `{done, pending}`；不取消子任务 |
| `shield(t)` | `asyncio.shield(aw)` | 返回代理任务；取消/超时止步于代理 |
| `as_completed({t1, ...})` | `asyncio.as_completed(fs)` | `next()` 阻塞，按完成顺序产出 |
| `TaskGroup` + `tg.create_task` / `tg.wait()` | `asyncio.TaskGroup` | 结构化并发；子任务失败会取消兄弟任务，等全部结束之后才以 `ExceptionGroup` 抛出 |
| `CancelledError` | `asyncio.CancelledError` | 取消信号；**不**派生自 `std::exception`，详见 [架构](architecture.md) |
| `ExceptionGroup` | `ExceptionGroup`（由 `asyncio.TaskGroup` 抛出） | 聚合 `TaskGroup` 的子任务失败，按完成顺序排列；只有一个失败时也会打包成组 |
| `TimeoutError` | `TimeoutError` | 超时信号；派生自 `std::exception` |
| `BrokenBarrierError` | `asyncio.BrokenBarrierError` | 屏障被破坏或重置的信号；派生自 `std::runtime_error`（≡ `RuntimeError`） |
| `QueueEmpty` / `QueueFull` / `QueueShutDown` | `asyncio.QueueEmpty` / `asyncio.QueueFull` / `asyncio.QueueShutDown` | `QueueEmpty`/`QueueFull` 由 `*_nowait` 形式抛出，`QueueShutDown` 还会由阻塞版 `put()`/`get()` 抛出；派生自 `std::runtime_error`（≡ `RuntimeError`） |
| `weave::fatal(why)` | — | 主动终止运行（asyncio 没有对应设施，因此采用 C++ 命名）：打印 `weave: fatal: <why> (task N '<name>')`、dump 等待图，再经后端的失败通道（`$fatal` / `SC_REPORT_FATAL`）终止；不抛异常，也不返回 |
| `WEAVE_TEST` + 注册表 | pytest / 各类 runner | asyncio 没有对应设施；由后端 bootstrap 入口点驱动 |

## 模型差异（相对 Python，务必先读）

除映射表之外还有五处结构性差异，绝大多数误用都源于此：

- **契约违例直接终止运行**：core 能够证明的违例不可恢复——可诊断的等待环、在没有 weave 任务的进程里
  调用需要任务记录的生命周期原语、对自己 `Task::await()`、在组内子任务里调 `TaskGroup::wait()`、
  对自己调 `shield()`——都会先打印
  `weave: fatal: <what> (site <file:line>, task N '<name>')`、dump 等待图，然后终止仿真（`$fatal` /
  `SC_REPORT_FATAL`）。这些违例刻意不走异常：随便一个 `catch (...)` 都会把必然的挂死变成一次“只是有点
  慢”的运行；而在没有任务归属的调用点上退栈，会直接穿过使用方自己的 DPI export。调用方能够恢复的
  误用（`Lock`/`Semaphore` 协议错误、组合子误用）仍然抛 `std::logic_error`。
- **没有协程，也没有 await**：组合子是普通的阻塞调用，不是 awaitable。事件类操作——`sleep`、
  `Event`/`Pulse`/`sv::Edge` 等待、`gather`，以及 `Lock`/`Semaphore`/`Barrier`/`Queue`/`Condition`
  ——没有任务上下文也能用；任务生命周期操作（`Task::await`、`wait_for`、`timeout`、`wait`、
  `as_completed::next`、`TaskGroup::wait`）则需要，否则走 fatal 终止。所有组合子都不返回 future：
  默认的 `gather(...)` 会阻塞到任务结束或出现首个失败/取消，并且不返回值。
- **没有事件循环对象**：调度由仿真内核负责。`create_task` 创建的任务，要等**父任务到达下一个真正的
  挂起点（或结束）之后**才开始运行，与 asyncio `create_task` 的时序一致。
- **取消不会拆栈**：`cancel()` 只置位标志并唤醒任务，`CancelledError` 在阻塞点注入，于是调用栈按普通
  异常传播的方式展开，RAII 一定会执行；杀掉仿真进程（`process::kill()`、SV `disable`）是被禁止的，
  所以全程没有异步拆栈这一步。
- **在 weave 之外挂起的代码，在那段时间里不可取消**：`cancel()` 只在 weave 自己的阻塞点生效，所以
  body 阻塞在另一个 DPI export、SV 等待或第三方阻塞调用期间会继续运行（`state` 仍是 `RUNNING`，
  等待图里没有节点），`wait_for` / `TaskGroup` 的收尾也只能等它返回之后才完成。asyncio 也一样——
  协程里跑同步阻塞代码会把事件循环卡死，交给执行器的活跑起来也停不下——差别只在 weave 的期限腿由
  内核驱动，`wait_for` 照样在 `d` 到点，只有最后等它落地这一段要等外部阻塞结束。这类区域应当交给
  `shield`，或者把通知改成等 `Event` / `sv::Edge`；在任务之外，事件类等待（包括 `Lock`、
  `Semaphore`、`Barrier`、`Queue`、`Condition`）可以挂起，任务生命周期调用则直接终止运行。见
  [架构](architecture.md#weave-管不到的挂起外部阻塞与无主等待)。反过来嵌套更糟：阻塞点位于
  **仿真器栈帧之下**（C++ body 调 SV export，export 又 import 回 C++）时，取消根本递不进去——
  抛出得穿过使用方自己的 `import "DPI-C"`，IEEE 1800 §35.9.2 禁止这样做，VCS 会以 `DPI-UED`
  结束运行。异常绝不能离开 import：要么别让阻塞点出现在 import 里，要么就在那里接住并正常返回。

## 已知偏差

- `Barrier` 没有 `async with` 形式：守卫无法把 `wait()` 的索引交还给函数体，而 Python 的
  `async with barrier` 可以（它返回 `wait()` 的索引），所以请显式调用 `wait()`；
  `abort()` / `reset()` 是普通的非挂起成员函数，尽管 asyncio 把它们写作 `async def`。
