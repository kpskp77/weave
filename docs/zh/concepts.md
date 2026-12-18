# 概念

## 任务就是仿真进程

**任务（task）** 是一个 C++ 函数，跑在自己的仿真进程里：SVDPI 后端下是 SV process，SystemC 后端下是
SC_THREAD。任务是协作式的：任一 CPU 时刻只有一个任务在跑，
它一路执行到下一个**阻塞点**才停下（见下节）。没有抢占，别的任务也看不到它执行到一半的局部状态。

由此有两条结论可以依赖：

- 两个阻塞点之间的代码，对别的任务来说是**原子的**。共享状态不必加互斥锁，也不需要
  `std::atomic` 或无锁技巧，普通读写就够。
- 没有数据竞争要防，只有**顺序**要排。先后关系用 `Event`、`Queue` 之类的原语安排，别去猜延迟。

## 挂起只发生在阻塞点

**阻塞点** 是这样一种调用：它让当前任务挂起。`sleep`、`wait_until`、`Event::wait`、`Pulse::wait`、
`sv::Edge::wait`、`Task::await`、组合子的阻塞形式（`gather`/`wait_for`/`timeout`/`wait`/
`as_completed::next`/`TaskGroup::wait`），以及 `Lock`/`Condition`/`Semaphore`/`Barrier`/`Queue`
的排队路径，都属于此类。任务一到阻塞点，整个 C++ 调用栈冻结，仿真器转去调度别的进程。

由此有两条规则：

- **非阻塞调用绝不让出。** `Event::set`、`Queue::put_nowait`、`Lock::release`，以及 `done()`、
  `qsize()` 这类查询，都在同一个仿真时刻返回，控制权仍在你手里。
- **挂起之前先写完状态。** 任务一阻塞，别的任务就会跑起来，你发布的共享状态它们都能读到、也能改到。
  所以在那个可能挂起的调用之前，先让共享状态保持自洽。

`sleep(0_fs)` 就是零时长的 `sleep`，显式让出：挂起零仿真时间，让其他就绪任务先跑。
轮询循环想要公平，也靠它。

### 等待类型与挂起位置的界定

下面六个词按固定定义使用：

- **叶子等待**：只做一次内建等待的挂起调用，唤醒条件只有这个事件、可选的超时和取消。它自己不带任务生命周期状态：没有目标 `Task`，不等别的任务完成或落地，不读写任务的终态、结果或异常，不注册 done 回调，也不取消任何任务。在任务体里调用叶子等待时，公共阻塞原语仍会记下调用者自己的 `WAITING` 状态和等待节点。这份记账属于这次挂起，不属于叶子调用。成员有 `sleep`、`wait_until`、`Event::wait`、`Pulse::wait`、`sv::Edge::wait`。
- **组合等待**：唤醒条件由协议状态或别的任务生命周期构成，而不是一次内建等待的挂起调用。它持有这层高层状态，醒来后可能做状态迁移、取消或完成分派。组合等待分两类：
  - **同步类组合等待**：持有原语协议状态，通过 `Event::wait` 这类叶子等待停住。成员有 `Lock::acquire`、`Condition::wait`、`Semaphore::acquire`、`Barrier::wait`、`Queue::put`/`get`/`join`、`gather`。
  - **任务生命周期类组合等待**：持有任务完成状态，可能取消任务或等它落地。成员有 `Task::await`、`wait_for`、`timeout`、`wait`、`as_completed::next`、`TaskGroup::wait`。
- **任务上下文**：调用所在的仿真进程正在执行任务体，`current_task()` 有值。身份记在仿真进程上；任务体经 DPI export/import 嵌套出去再回来，身份仍然在。testbench 进程、`sc_main`、非任务 `SC_THREAD`、done 回调和 harness 都没有任务上下文。
- **weave 内阻塞**：进程停在 weave 唯一的阻塞点 `backend_wait` → `port::wait` 上。挂起由 weave 管理，也会记账：有任务上下文时记成任务等待节点，没有任务上下文时记进 `ownerless_waiters`。一次挂起最多有三种结束方式：事件唤醒、可选的超时，以及取消；只有任务上下文才有取消。
- **weave 外阻塞**：进程没走到 `backend_wait` 就停住了，例如使用方代码里的 SV 等待、import 里的 `#delay`、阻塞的第三方调用。weave 看不见这次等待（任务 `state` 仍是 `RUNNING`，等待图里没有节点），取消也递不进去。
- **无主等待**：在没有任务上下文的进程里发起的一次 weave 内等待。它没有 `TaskRecord`，也没有可取消的 `Task` 句柄，所以借的是 weave 的阻塞通道和可选超时能力：只能靠事件或超时结束，没有取消，等待记进 `ownerless_waiters` 供诊断查看。无主等待说的是某次等待的实例，不是一类调用：所有叶子等待和同步类组合等待都能以无主方式发起，任务生命周期类组合等待在无任务上下文里直接致命。不用带超时的重载时，只有事件触发能唤醒它。

调用家族与任务上下文要求：

| 家族 | 结构 | 无任务上下文时 |
|---|---|---|
| 叶子等待 | 一次内建等待，没有协议状态 | 可作为无主等待 |
| 同步类组合等待 | 有协议状态，经由叶子等待停住 | 可作为无主等待 |
| 任务生命周期类组合等待 | 持有任务完成状态，可能取消任务或等它落地 | **致命** |

叶子等待与组合等待是语义上的分层，和任务上下文、weave 内阻塞/weave 外阻塞互不相关：只要等待留在 weave 内，两类调用最后都停在同一个阻塞点。无主可用性是另一条轴：它取决于等待能不能在没有任务上下文时运行（见上表），组合等待里两种情形都有。

任务上下文和 weave 内阻塞、weave 外阻塞是两个独立的轴：

| | 任务上下文 | 无任务上下文 |
|---|---|---|
| weave 内阻塞 | 有主等待：等待图里有节点，可取消，取消立即生效 | **无主等待**：记入 `ownerless_waiters`，没有取消，也没有可取消的对象 |
| weave 外阻塞 | 任务保持 `RUNNING`，没有等待节点；`cancel()` 只置标志，等它返回后才落地 | 根本不是 weave 等待；不可见，也不可取消（如 testbench 的 SV 等待） |

只有 weave 内阻塞才是阻塞点；任务体的 weave 外阻塞是下文“时间不前进”那条的例外。

## 时间一律是仿真时间

所有时间都是**仿真时间**，内部用 int64 飞秒表示，上限约 2.56 小时。字面量直接构造时长：`100_ns`、
`1_us`、`500_ps`。分辨率取决于后端 tick，两个自带后端都是 1 ps。同一个任务的两个阻塞点之间 `now()`
不前进，因为任务体本身不消耗仿真时间。例外是任务阻塞在 weave 外：此时仿真时间照常前进，
只是没有人在等它（见[架构](architecture.md#任务等待图之外与仿真器栈帧之下的阻塞)）。

- `now()`：返回当前仿真时间。任何上下文都能调，不挂起，永不回退。
- `wait_until(deadline)`：挂起到绝对时刻 `time_point`。截止时间已过就立即返回，连让出都不做。
- duration 算术溢出时抛异常，不回绕（`std::overflow_error`；除零抛 `std::domain_error`）。
  字面量超出范围则编译失败。

## 任务有生命周期

`create_task(name, body)` 只**调度**任务，`body` 不会立刻运行。当前任务走到下一个阻塞点，
新任务体才开始跑。这时序和 asyncio 的 `create_task` 一样。任务依次经过
`PENDING → RUNNING → (WAITING ⇄ RUNNING) → 终态`：

| 终态 | 何时到达 | 如何观察 |
|---|---|---|
| DONE | 任务体正常返回 | `done()`；`await()` 正常返回 |
| FAILED | 任务体抛了异常 | `await()` / 组合子重抛该异常 |
| CANCELLED | 取消送达 | `cancelled()`；`await()` 抛 `CancelledError` |

任务到达终态叫**落地**。组合子等的是落地，不是启动。

`Task` 是**句柄**：拷贝句柄拷的是引用，不是任务。`id()` 是稳定身份，从不复用；`get_name()`
是你传入的诊断名。`current_task()` 返回正在执行的任务；在**任务上下文**之外（harness 链、done 回调、
后端的引导代码），它返回 `nullopt`。这类地方能用的只有叶子等待和同步类组合等待：`sleep`、`wait_until`、
`Event`/`Pulse`/`sv::Edge` 等待、`gather`，以及构建在 `Event` 之上的 `Lock`/`Semaphore`/`Barrier`/
`Queue`/`Condition`。任务生命周期类组合等待（`Task::await`、`wait_for`、`timeout`、`wait`、
`as_completed::next`、`TaskGroup::wait`）一旦出现在那里，运行就结束。

## 取消是协作式的

`task.cancel(msg)` 是**请求**，不是处决。它只置标志、唤醒任务；`CancelledError`
要等任务走到下一个 weave 内阻塞点才真正抛出。任务可以捕获它，清理现场（RAII 照常执行，
栈按普通异常传播展开），也可以正常返回、拒绝取消。任何情况下都没人杀掉仿真进程。

- `msg` 对齐 asyncio 3.9+ 的 `Task.cancel(msg)`：`await` 这个任务的一方经 `CancelledError::msg()`
  看到同一条消息。
- `CancelledError` **刻意不继承 `std::exception`**，所以惯用的 `catch (const std::exception&)`
  兜底吞不掉它。要捕获就写 `catch (const weave::CancelledError&)` 或 `catch (...)`。
- 取消落在 weave 内阻塞点（`backend_wait` → `port::wait`），以抛出 `CancelledError` 的方式送达。weave 内阻塞点也可能落在仿真器栈帧之下：C++ 任务体调用 SV export，export 的 import 又进入 C++ 后在那里挂起。此时异常必须穿过使用方的 `import "DPI-C"` 边界，而 IEEE 1800 禁止这样做。这样的阻塞点不能作为取消落地点：在 import 内部接住并正常返回，或者把等待改成 `Event` / `sv::Edge` 通知。
- 任务阻塞在 weave 外时（另一个 DPI export、SV 等待、第三方阻塞调用），weave 看不见这次等待：`cancel()` 只置标志，任务体继续运行，所以那里不会抛出异常，这次取消本身也不会跨 DPI 边界。取消要等任务下次到达 weave 内阻塞点才送达，或者在任务体正常结束、取消标志仍置着时由派发入口兑现：终态记 CANCELLED 而不是 DONE（任务体自己抛了异常时异常优先，终态记 FAILED）。等它的组合子也要等到这次落地才能返回；若那个阻塞点位于 import 栈帧之下，仍按上一条处理。若不想让组合子等这次落地，可以在任务和组合子之间放一个 `shield` 代理；代理契约见[组合子](api/sync.md#shield)。
- **级联取消**：weave 放弃一组任务时（`TaskGroup` 的子任务失败、`wait_for` 超时），
  会一次取消所有兄弟任务，通常不带 msg。于是 `await` 处浮上来的是最初那个理由。等待
  `TaskGroup::wait()` 的调用方也可能同时被取消：如果这时子任务失败，失败优先，但调用方的取消
  不会丢失。`wait()` 抛出 `ExceptionGroup` 前会带上原 msg 重新置位取消标志；调用方之后走到阻塞点，收到的
  `CancelledError` 仍带这个 msg，没有走到阻塞点就直接返回时，任务以 CANCELLED 结束。

## 事件有三种

| 原语 | 记住信号吗 | 用途 |
|---|---|---|
| `Event` | 记——**粘住标志**，置位后直到 `clear()` | “状态变真了”，一对多通知 |
| `Pulse` | 不记——没有等待者时 fire 即丢失 | 纯边沿，如给循环打拍；只在 SystemVerilog 侧使用、按对象持有的 `weave_notify` 与原生 `event` 同语义，另有有界等待 |
| `sv::Edge` | 不记——同 SystemVerilog `event` | 与 testbench 按名字共享一条边沿 |

`Event::set()` 对等待者用**边沿语义**：那一刻在等的人都算被唤醒，紧接着 `clear()` 也收不回。
`Pulse::generation()` 累计 fire 次数，忙着的调用方据此发现自己漏了边沿。`sv::Edge{"clk"}` 与同名的
SystemVerilog `weave_edge` 绑定，谁先创建都行；`bound()` 报告 testbench 是否已认领该名字，SystemC
后端下恒为 false。

## 句柄共享，不复制

`Event`、`Pulse`、`Lock`、`Condition`、`Semaphore`、`Barrier`、`Queue` 都是句柄：拷贝一个句柄，
共享的是同一个底层对象。把 `Queue<int>` 按值传进两个任务体，两个任务拿到的是**同一条**队列。守卫
（`LockGuard`、`SemaphoreGuard`）自己持有一份句柄副本，不靠调用方的句柄一直存活。

## 交接与插队

`Lock` 与 `Semaphore` 采用交接：`release()` 在同一次不挂起的调用里把资源交给队首，
那一刻新来的调用者插不到等待者前面；所谓**插队**，正是这里不允许的事。`Queue` 是故意的例外：`put()`
只叫醒一个等待者，不替它预留位置；被唤醒的一方要重新检查存储，新来的调用者可能先把元素取走。
asyncio 的 queue 有同样的竞争，公平性落在唤醒顺序上，不在投递上。`Condition` 经 `Lock` 的 FIFO
队列重新取锁；`Barrier` 把每一方在这代里的到达序号发给它。

## 失败分两档

- **可恢复的误用抛异常。** 协议错误修一修就能重来：未持锁时 `Lock::release`、信号量超量 release、
  `as_completed::next` 已无任务可取、句柄无效，都在改动任何状态之前抛 `std::logic_error`（或
  `Queue*` / `BrokenBarrierError` 等类型）。
- **可证明的契约违例直接结束仿真。** 以下几种调用没有商量余地：
  无任务上下文时发起任务生命周期类组合等待、对自己 `Task::await()`、在组内子任务里调
  `TaskGroup::wait()`、在任务体里 `shield()` 自己。核心先打印
  `weave: fatal: <what> (site <file:line>, task N '<name>')`，dump **等待图**
  （此刻哪个任务阻塞在哪个事件上，与 `debug::snapshot()` 导出的是同一份数据），再走后端失败通道
  （`$fatal` / `SC_REPORT_FATAL`）终止仿真。这里没有异常可捕：诊断一旦被吞，看起来就只是“跑得慢”。

异常层次照搬 asyncio：`TimeoutError`、`BrokenBarrierError`、`QueueEmpty`/`QueueFull`/
`QueueShutDown`、`ExceptionGroup` 都继承 `std::exception`，属于正常失败路径；`CancelledError`
不继承，它是控制信号。

你自己判定的不可恢复结局，比如重试循环无法收敛、只有测试能检查的假设不成立，用 `weave::fatal(why)`
结束仿真。它走的是与核心违例相同的路径。优先用它，别用 `throw`（可被捕获，
会留下一次看似通过的仿真），也别用 `std::abort()`（跳过 transcript）。

## 测试自注册

`WEAVE_TEST(name) { ... }` 定义并注册一个测试体。后端引导入口按名字顺序串行运行全部已注册
测试（SVDPI 用 testbench 里的 `weave_run`，SystemC 用 `sc_main` 里的 `weave::sc::run()`）；
任何一个失败，整轮就失败。
