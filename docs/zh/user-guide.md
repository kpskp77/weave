# Weave 用户指南（中文版）

[English](../user-guide.md) | 简体中文

面向使用 weave API 编写测试程序的读者。本文先讲清概念，再按域逐个介绍公开 API。weave 是什么、
如何跑起来，见
[README](https://github.com/kpskp77/weave/blob/main/docs/zh/README.md)；实现为何如此设计，见
[architecture](architecture.md)；后端集成见 [backends](backends.md)。

## 概念

### 任务就是仿真进程

**任务（task）** 是跑在自己仿真进程里的一个 C++ 函数：SVDPI 后端下是 SV process，SystemC 后端下
是 SC_THREAD。任务是协作式的：任一 CPU 时刻只有一个任务在跑，而且一路跑到下一个**阻塞点**才会停
（见下节）；没有抢占，别的任务也看不到它执行到一半的局部状态。

由此得到两条可以依赖的结论：

- 两个阻塞点之间的代码对其他任务而言是**原子的**。共享状态不需要互斥锁、`std::atomic` 或无锁
  技巧，普通读写就够。
- 要操心的不是数据竞争，而是**顺序**：安排先后用 `Event`、`Queue` 之类的原语，绝不要靠猜一个
  延迟。

### 挂起只发生在阻塞点

**阻塞点** 是让当前任务挂起的调用：`sleep`、`wait_until`、`Event::wait`、`Pulse::wait`、
`sv::Edge::wait`、`Task::await`、组合子的阻塞形式（`gather`/`wait_for`/`timeout`/`wait`/
`as_completed::next`/`TaskGroup::wait`），以及 `Lock`/`Condition`/`Semaphore`/`Barrier`/`Queue`
的排队路径。任务一到阻塞点，整个 C++ 调用栈冻结，仿真器转去调度别的进程。

由此有两条规则：

- **非阻塞调用绝不让出。** `Event::set`、`Queue::put_nowait`、`Lock::release`、`done()`、
  `qsize()` 这类查询，都在同一个仿真时刻内返回，控制权始终留在你的任务手里。
- **挂起之前先把状态写完整。** 任务一旦阻塞，别的任务就会运行，可能读写你发布的任何共享状态。
  在可能挂起的调用之前，先把共享状态整理成有效形态。

`sleep(0)` 是显式让出：挂起零仿真时间，让其他就绪任务先跑，是写轮询循环的公平做法。

### 时间一律是仿真时间

所有时间都指**仿真时间**，内部用 int64 飞秒表示（上限约 2.56 小时）。字面量直接构造时长：
`100_ns`、`1_us`、`500_ps`。分辨率是后端 tick（两个自带后端都是 1 ps）：同一个任务的两个阻塞点
之间 `now()` 不会前进，因为 body 本身不消耗仿真时间。越出 weave 挂起模型的 body 是例外——外部阻塞
（见[架构](architecture.md#weave-管不到的挂起外部阻塞与无主等待)）期间时钟照走，只是没有人在等它。

- `now()` —— 读时钟；任何上下文都能调，不挂起，永不回退。
- `wait_until(deadline)` —— 挂起到绝对时刻 `time_point`；截止时间已过则立即返回，连让出都没有。
- duration 算术溢出时抛异常而不是回绕（`std::overflow_error`，除零抛 `std::domain_error`）。
  超出范围的字面量直接编译失败。

### 任务有生命周期

`create_task(name, body)` 只是**调度**任务；要等当前任务走到下一个阻塞点，新任务的 body 才开始
运行——与 asyncio 的 `create_task` 同一时序。任务依次经过
`PENDING → RUNNING → (WAITING ⇄ RUNNING) → 终态`：

| 终态 | 何时到达 | 如何观察 |
|---|---|---|
| DONE | body 正常返回 | `done()`；`await()` 正常返回 |
| FAILED | body 抛了异常 | `await()` / 组合子重抛该异常 |
| CANCELLED | 取消送达 | `cancelled()`；`await()` 抛 `CancelledError` |

`Task` 是**句柄**：拷贝句柄拷的是引用，不是任务。`id()` 是稳定身份（从不复用）；`get_name()`
是你传入的诊断名。`current_task()` 返回正在执行的任务；在**任务上下文**之外——harness 链、done
回调、后端 bootstrap 代码——返回 `nullopt`。在那里，事件类等待（`sleep`、`Event`/`Pulse`/`sv::Edge`
等待、`gather`，以及构建在 `Event` 之上的 `Lock`/`Semaphore`/`Barrier`/`Queue`/`Condition`）可以
照常使用；任务生命周期调用（`Task::await`、`wait_for`、`timeout`、`wait`、`as_completed::next`、
`TaskGroup::wait`）会结束运行。

### 取消是协作式的

`task.cancel(msg)` 是**请求**，不是处决：它只置标志、唤醒任务；`CancelledError` 真正抛出的位置
是任务的下一个阻塞点。任务可以捕获它、清理现场（RAII 照常执行——栈靠普通异常传播展开），甚至
正常返回、拒绝取消。任何情况下都不会有人杀掉仿真进程。

- `msg` 对齐 asyncio 3.9+ 的 `Task.cancel(msg)`：`await` 这个任务的人经
  `CancelledError::msg()` 看到同一条消息。
- `CancelledError` **刻意不继承 `std::exception`**，惯用的
  `catch (const std::exception&)` 兜底吞不掉它。要捕获就写
  `catch (const weave::CancelledError&)` 或 `catch (...)`。
- 任务若卡在 weave 看不见的挂起里（另一个 DPI export、SV 等待、第三方阻塞调用），取消要等它下次
  回到 weave 阻塞点才送达；如果组合子必须保住“等它结束”的保证，把这段区域包进 `shield`。asyncio
  也是如此：取消只落在协程的挂起点上，卡在同步代码或执行器线程里的任务同样照跑。

### 事件有三种

| 原语 | 记住信号吗 | 用途 |
|---|---|---|
| `Event` | 记——标志粘住，直到 `clear()` | “状态变真了”，一对多通知 |
| `Pulse` | 不记——没有等待者时 fire 即丢失 | 纯边沿，如给循环打拍；SV 侧的对应类是 `weave_pulse` |
| `sv::Edge` | 不记——同 SystemVerilog `event` | 与 testbench 按名字共享一条边沿 |

`Event::set()` 对等待者用边沿语义：那一刻在等待的人都算被唤醒，随后紧跟 `clear()` 也不收回。
`Pulse::generation()` 累计 fire 次数，忙碌的调用方据此发现自己错过了边沿。
`sv::Edge{"clk"}` 与同名 SystemVerilog `weave_edge` 绑定，两种创建顺序都成立；`bound()` 报告
testbench 是否已认领该名字（SystemC 后端下恒为 false）。

### 句柄共享，不复制

`Event`、`Pulse`、`Lock`、`Condition`、`Semaphore`、`Barrier`、`Queue` 等都是句柄：拷贝一个
句柄，共享的是同一个底层对象。把 `Queue<int>` 按值传进两个任务体，两个任务拿到的是**同一条**
队列。守卫（`LockGuard`、`SemaphoreGuard`）自己持有句柄副本，不依赖调用方的句柄活过其作用域。

### 失败分两档

- **可恢复的误用抛异常。** 修一修还能重来的协议错误——未持锁时 `Lock::release`、信号量超量
  release、`as_completed::next` 已无任务可取、无效句柄——在改动任何状态之前抛
  `std::logic_error`（或 `Queue*` / `BrokenBarrierError` 等类型）。
- **可证明的契约违例直接结束仿真。** 无任务上下文时调用需要任务记录的生命周期接口、对自己
  `Task::await()`、在组内子任务里调 `TaskGroup::wait()`、任务 body 里 `shield()` 自己：核心打印
  `weave: fatal: <what> (site <file:line>, task N '<name>')`，dump 等待图，再走后端的失败通道
  （`$fatal` / `SC_REPORT_FATAL`）终止仿真。没有异常可捕——诊断一旦被吞，看起来就只是
  “跑得慢”。

异常层次照搬 asyncio：`TimeoutError`、`BrokenBarrierError`、`QueueEmpty`/`QueueFull`/
`QueueShutDown`、`ExceptionGroup` 都继承 `std::exception`（它们属于正常失败路径）；
`CancelledError` 不继承（它是控制信号）。

你自己判定的不可恢复结局——重试循环无法收敛、只有测试能检查的假设不成立——用
`weave::fatal(why)` 结束仿真，走的是与核心违例相同的路径。优先用它，而不是 `throw`（可被捕获，
会留下一场看似通过的仿真），也不要用 `std::abort()`（跳过 transcript）。

### 测试自注册

`WEAVE_TEST(name) { ... }` 定义并注册一个测试体。后端 bootstrap 入口（SVDPI：testbench 里的
`weave_run`；SystemC：`sc_main` 里的 `weave::sc::run()`）按名字序串行运行全部已注册测试；
任何一个失败，整场失败。

## 术语

| 术语 | 含义 |
|---|---|
| 阻塞点 | 让当前任务挂起的调用（清单见概念章） |
| 任务上下文 | “此处正有 weave 任务在执行”；一切阻塞调用都要求它 |
| 落地 | 任务到达终态；组合子等的是落地，不是启动 |
| 终态 | DONE / FAILED / CANCELLED——任务生命周期的终点 |
| 句柄语义 | 对象的拷贝共享同一底层实例 |
| 粘住标志 | 置位后一直保持、直到显式清除的状态（`Event`） |
| 边沿语义 | 只有信号出现那一刻在场的等待者被唤醒，什么都不锁存（`Pulse`、`sv::Edge`） |
| 级联取消 | 一组相关任务一起取消，通常不带 msg |
| 交接 | `release()` 在同一次调用内把所有权直接交给队首 |
| 插队 | 新到的调用者抢在排队等待者前面拿到资源；weave 原语杜绝插队 |
| 无主等待 | 任务上下文之外的事件类等待（如 testbench 进程）；不可取消，但会出现在 `debug::snapshot()` 里，也能用原语的超时形式（如 `Event::wait(duration)`）限定等待时间 |
| 等待图 | 此刻哪个任务阻塞在哪个事件上；`debug::snapshot()` 会打印它 |
| 代理任务 | `shield()` 返回的任务：镜像内部任务的终态，但替它吸收取消 |
| generation | `Pulse` 的 fire 计数，用于发现错过的边沿 |

## API 走查

每个公开头一页，按 include 顺序排列。签名就是完整的公开接口；每条下面的附注，是最容易被读错
的那部分契约。

### 常见任务

- [常见任务](guide/tasks.md)：第一个测试、并发、超时、传数据、互斥、会合、SV 边沿、完成顺序、
  取消、挂死诊断。

### 公开头文件

- [`<weave/time.hpp>` —— 时间](guide/time.md)
- [`<weave/task.hpp>` —— 任务](guide/task.md)
- [`<weave/event.hpp>` —— Event 与 Pulse](guide/event.md)
- [`<weave/locks.hpp>` —— Lock、LockGuard、Condition](guide/locks.md)
- [`<weave/queue.hpp>` —— Queue、PriorityQueue、LifoQueue](guide/queue.md)
- [`<weave/semaphore.hpp>` —— Semaphore、BoundedSemaphore 及守卫](guide/semaphore.md)
- [`<weave/barrier.hpp>` —— Barrier](guide/barrier.md)
- [`<weave/sync.hpp>` —— 组合子](guide/sync.md)
- [`<weave/debug.hpp>` —— 诊断与最后手段](guide/debug.md)
- [`<weave/sv.hpp>` —— 跨语言边沿](guide/sv.md)
- [`<weave/test.hpp>` + `<weave/sc.hpp>` —— 测试与启动](guide/test.md)

## 能力边界

weave 不会替你做的事：

- **不负责 DUT 访问。** 信号读写、总线 driver/monitor、UVM 组件、transaction/coverage、TLM
  都属于 SystemVerilog/UVM/SystemC；weave 只在一旁编排 C++ 行为。
- **不抢占，也不杀进程。** 取消只在 weave 阻塞点送达；卡在外部阻塞调用里的任务要等它返回。
  没有办法把一个运行中的任务从调用中间拆掉。
- **仿真器栈帧之下的阻塞点取消不了。** 使用方的 `import "DPI-C"` 里（C++ body → SV export →
  C++ import）落到 weave 阻塞点时，取消递不进去：抛出会穿过 DPI 边界，而 IEEE 1800 §35.9.2 禁止
  这样做（VCS 报 `DPI-UED` 并结束运行）。让阻塞点留在纯 C++ 栈帧里，或者在 import 内部接住再
  正常返回。
- **不证明死锁。** `debug::snapshot()` 展示谁阻塞在什么上；它证明不了环，因为“谁该唤醒这个
  `Event`”无处记录。
- **没有协程语法。** 组合子是普通的阻塞调用，不是可等待对象；没有 future，`gather` 默认形式
  什么都不返回。
- **没有 `async with barrier`。** 守卫没法把 `wait()` 的序号交还给 body。
- **只有仿真时间。** `now()`/`sleep()` 说的是仿真时间；墙钟时间是仿真器的事。duration 上限约
  2.56 小时仿真时间（int64 飞秒）。
- **`as_completed` 只支持单消费者。** 多个任务并发调 `next()` 不受支持。
