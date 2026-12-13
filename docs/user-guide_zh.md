# Weave 用户指南（中文版）

[English](user-guide.md) | 简体中文

面向使用 weave API 编写测试程序的读者。本文先讲清概念，再按域逐个介绍公开 API。weave 是什么、
如何跑起来，见 [README](README_zh.md)；实现为何如此设计，见 [architecture](architecture_zh.md)；
后端集成见 [backends](backends_zh.md)。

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
（见[架构](architecture_zh.md#weave-管不到的挂起外部阻塞与无主等待)）期间时钟照走，只是没有人在等它。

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

## 常见任务

### 写出并跑通第一个测试

目标：写一个两个后端都能跑的测试。

```cpp
#include <weave/weave.hpp>
using namespace weave;
using namespace weave::literals;

WEAVE_TEST(first_test) {
    Event done;
    auto t = create_task("worker", [&] {
        sleep(100_ns);
        done.set();
    });
    done.wait();      // 阻塞到 worker 置位事件
    t.await();        // 收割任务：若它失败则重抛
}
```

预期结果：后端 bootstrap 报告 PASSED。SystemC 的入口是
`int sc_main(int, char**) { return weave::sc::run(); }`；SVDPI 下 testbench 编译
`sv/weave_pkg.sv` 并调用 `weave_run(status)`。

### 并发跑多件事，并等它们全部结束

目标：启动若干任务，全部落地后才继续，遇第一个失败立即报错。

```cpp
auto t1 = create_task("tx",  [&] { /* ... */ });
auto t2 = create_task("mon", [&] { /* ... */ });
gather(t1, t2);   // 阻塞；重抛第一个失败，兄弟任务继续跑
```

预期结果：`gather` 返回，即每个任务都到了终态。想拿到异常而不是重抛，用第二种形式：
`auto results = gather({t1, t2}, return_exceptions);`——按输入顺序返回
`std::vector<std::exception_ptr>`，而且必须消费它。

### 给一段工作加上时间预算

目标：一段工作必须在预算内完成，否则测试失败。

```cpp
try {
    timeout([&] { handshake(); }, 1_us);
} catch (const TimeoutError&) {
    // body 已被取消且已落地；在这里上报或重试
}
```

预期结果：要么 body 完成，要么 `TimeoutError` 在 body 取消并**落地之后**才抛出——没有任何东西
还在后台运行。`timeout(body, d)` 等价于把 body 派生成任务再 `wait_for(task, d)`；截止时间覆盖
body 的全部执行。等待中的*调用方*自己被取消时，保证同样成立：先把这个子任务取消并等它落地。

### 在任务之间传数据

目标：带背压和完成记账的生产者/消费者流水线。

```cpp
Queue<int> q(8);                       // 有界：满时 put() 挂起
auto prod = create_task("prod", [&] {
    for (int i = 0; i < 100; ++i) q.put(i);
});
auto cons = create_task("cons", [&] {
    for (int i = 0; i < 100; ++i) {
        int v = q.get();
        /* 处理 v */
        q.task_done();
    }
});
gather(prod, cons);
q.join();   // 每个 put 进来的元素都被 task_done() 后返回
```

预期结果：`join()` 返回。变体：`Queue(maxsize)` 设容量上限（0 = 无界），`PriorityQueue<T>`
最小先出，`LifoQueue<T>` 后进先出，`*_nowait` 形式不等待、改抛 `QueueFull`/`QueueEmpty`，
`shutdown()` 关闭队列并用 `QueueShutDown` 释放阻塞中的等待者。

### 保护共享状态

目标：取消也打不散的临界区。

```cpp
Lock lock;
auto t = create_task("updater", [&] {
    LockGuard guard(lock);   // 构造时 acquire()，析构时 release()
    shared_state += 1;       // 对其他任务原子：这里没有阻塞点
});                          // 即使 CancelledError 展开栈，锁也会释放
```

预期结果：无论任务如何交错，`shared_state` 上的不变量都成立。需要许可计数用
`Semaphore`/`SemaphoreGuard`；超量释放必须报错用 `BoundedSemaphore`；要等受保护状态上的谓词
成立，用 `Condition`（`acquire`/`wait`/`notify`，或 `wait_for(pred)`）。
`Condition::wait()` 返回前会重新拿锁——取消路径上也一样。

### 让固定数量的参与方会合

目标：N 个任务在同一点碰头，然后一起继续。

```cpp
Barrier barrier(3);
auto worker = [&](int id) {
    std::size_t arrival = barrier.wait();  // 阻塞到 3 方全部到达
    if (arrival == 0) elect_leader();
};
```

预期结果：每个参与方的 `wait()` 返回 `[0, parties)` 内互不相同的序号。barrier 可以跨代复用。
`abort()` 打破它（正在等待和之后到来的等待者都抛 `BrokenBarrierError`，打破状态会粘住）；
`reset()` 开启新一代。取消某个等待者不会打破 barrier——释放其余参与方是你的事，用
`abort()`/`reset()`。

### 与 SystemVerilog testbench 同步

目标：一条边沿，两种语言都能发、都能等。

```cpp
// C++ 侧
sv::Edge clk{"clk"};
clk.wait();          // 阻塞到 testbench 发出这条边沿
```

```systemverilog
// SV 侧（sv/weave_edge.svh）
weave_edge clk = new("clk");
clk.fire();          // 触发与等待都走对象，id_ 不对外
```

两侧都不会无休止地等下去：没有人 fire 时，两边都提供了带时限的等待。

```cpp
bool hit = clk.wait(10_ns);  // 先到时限则为 false
```

```systemverilog
bit hit;
clk.wait_edge_for(weave_ns(10), hit);  // 时长以飞秒计：C++ 侧的 10_ns 在这里写作 weave_ns(10)
```

预期结果：两侧观察到同样的边沿。名字即绑定——创建顺序无所谓，`bound()` 告诉 C++ 侧 testbench
是否已认领该名字。边沿不锁存：没有等待者时 fire 即丢失，与 SV event 上的 `->e` 完全一致。

瞬时对象需要的等待句柄是另一种形态：不共享名字，只要一笔属于自己的事件。SV 侧的对应类就是
`weave_pulse`。

```systemverilog
weave_pulse p = new();          // 自己一笔事件，不按名字共享
p.fire();                       // 只唤醒此刻在场的等待者
p.wait_pulse();                 // fire 或 close 放行
p.wait_pulse_for(weave_ns(10), hit);  // hit：上界之内确实来了一次 fire
p.close();                      // 先放走等待者，再销毁事件，全程不挂起
```

### 按完成顺序处理结果

目标：结果随到随处理，不按创建顺序。

```cpp
auto ac = as_completed({t1, t2, t3});
while (ac.pending()) {
    Task t = ac.next();   // 阻塞到下一个任务落地
    t.await();            // 已是终态：给出结果或重抛异常
}
```

预期结果：每轮处理一个完成的任务。替代方案：`wait({t1, t2}, ReturnWhen::FIRST_COMPLETED,
timeout)` 把任务按 `{done, pending}` 分组，不重抛任何异常，也不取消任何任务；`gather` 则等
全部结束。

### 干净地扛过取消

目标：任务中途被取消，不留烂摊子。

```cpp
auto t = create_task("worker", [&] {
    LockGuard guard(lock);          // RAII 在展开时释放
    try {
        ev.wait();
    } catch (const weave::CancelledError&) {
        cleanup();                  // 可选：收拾现场……
        throw;                      // ……然后让取消继续传播
    }
});
wait_for(t, 5_us);                  // 或 TaskGroup 收尾：取消在这里送达
```

预期结果：`wait_for` 抛出 `TimeoutError`（或组收尾完成）后，任务已落地，每个守卫都已释放。
经验法则：捕获 `CancelledError` 只为清理并原样重抛；别让 `catch (const std::exception&)`
出现在它附近（它本来就捕不到——这正是设计意图）；当组合子的级联取消不该波及一个长时间运行的
worker 时，用 `shield(t)`。

### 诊断挂死，并按自己的判定结束仿真

目标：弄清谁卡住了，然后带着可读的报告停掉仿真。

```cpp
weave::debug::dump("hang?");            // 经 simlog 每个等待者一行
auto snap = weave::debug::snapshot();   // 或者自己检查等待图
// ……判定之后：
weave::fatal("retry loop cannot converge");
```

预期结果：transcript 里出现 `weave: fatal: <why> (task N '<name>')`，随后是等待图 dump，
仿真器经自己的失败通道结束。`snapshot()` 和 `dump()` 都不挂起、不改状态，所以在 done 回调和
harness 链里也能安全调用。快照能描述挂死，不能证明存在环——“谁该唤醒这个 `Event`”无处记录。

## API 走查

按 include 顺序逐个头文件介绍。签名即完整的公开接口；每条下面的附注，是最容易被误读的那部分
契约。

### `<weave/time.hpp>` —— 时间

```cpp
class duration { /* int64 飞秒 */ };
namespace literals { operator""_fs/_ps/_ns/_us/_ms/_s; }
duration operator+ - * / ...;                 // 溢出抛异常；浮点操作数被禁用
class time_point { ... };                     // 截止时刻：距仿真起点的时长
time_point now() noexcept;
void wait_until(time_point deadline);         // 绝对截止时间须显式构造 time_point(duration)
```

容易误读之处：`wait_until` 的截止时间已过则**不挂起**直接返回——连零时长让出都没有；想表达
“让别人先跑”请写 `sleep(0)`。传给 `sleep`/`wait_for` 的非正 duration 按 0 tick 处理，但仍会
让出一次。

`now()` 返回 `time_point`，`time_point` 的时长构造函数是显式的：`wait_until(5_ms)` 编译不过，
`wait_until(now() + 5_ms)` 和 `wait_until(time_point(5_ms))` 都可以。两个时刻相减得到流逝的
`duration`，所以 `now() - start` 用来测量，`deadline - now()` 就是剩余时间。

### `<weave/task.hpp>` —— 任务

```cpp
class Task {
  void await();                 // FAILED 重抛；CANCELLED 抛 CancelledError
  void cancel(std::string msg = {}) const;
  bool done() const;  bool cancelled() const;  bool valid() const noexcept;
  int id() const noexcept;      // 稳定、不复用；无效句柄为 -1
  const std::string& get_name() const;
};
std::optional<Task> current_task() noexcept;
Task create_task(std::string name, std::function<void()> body);
void sleep(duration t);
struct CancelledError { /* 不是 std::exception */ };
```

容易误读之处：`create_task` 只调度——body 在你下一个阻塞点之后才开始跑，所以你在
`create_task` 之后、挂起之前写下的状态，子任务已经能看到。

### `<weave/event.hpp>` —— Event 与 Pulse

```cpp
class Event { void wait(); bool wait(duration); void set(); void clear() noexcept;
              bool is_set() const noexcept; };
class Pulse { void wait(); bool wait(duration); void fire();
              std::uint64_t generation() const noexcept; };
```

容易误读之处：`Event::set()` 先给等待者拍快照——紧接着的 `clear()` 不会把已唤醒的人收回去。
`Pulse::wait()` 永远看不到它之前发生的 fire，没有什么可“消费”。带时限的重载在被信号释放时返回
`true`，超时返回 `false`；非正时限根本不会挂起（已经置位的 `Event` 依旧回答 `true`）。任务在这里
被取消时仍然抛 `CancelledError`，绝不会返回 `false`。

### `<weave/locks.hpp>` —— Lock、LockGuard、Condition

```cpp
class Lock { void acquire(); void release(); bool locked() const noexcept; };
class LockGuard { explicit LockGuard(Lock&); ~LockGuard(); };
class Condition {
  void acquire(); void release(); bool locked() const noexcept; Lock& mutex() noexcept;
  void wait();                              // 要求持锁；返回前重新拿锁
  template <typename Pred> void wait_for(Pred pred);
  void notify(std::size_t n = 1); void notify_all();
};
```

容易误读之处：锁不记录持有者，也不可重入——同一任务第二次 `acquire()` 是在等自己释放。锁在
`release()` 内部就交接给队首，新来的人永远插不了队。`Condition::wait_for` 的谓词在持锁状态
下运行，不得阻塞。

### `<weave/queue.hpp>` —— Queue、PriorityQueue、LifoQueue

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

### `<weave/semaphore.hpp>` —— Semaphore、BoundedSemaphore 及守卫

```cpp
class Semaphore { explicit Semaphore(std::size_t value = 1); acquire(); release(); locked(); };
class BoundedSemaphore { /* 同上，但超量 release 抛 std::logic_error */ };
class SemaphoreGuard / BoundedSemaphoreGuard { /* 作用域即持有许可的区间 */ };
```

容易误读之处：`release()` 从不挂起，也不需要配对的 `acquire()`（信号量不记录持有者）——
唯一例外是 `BoundedSemaphore`：计数一旦要超过构造时的上界就抛异常。

### `<weave/barrier.hpp>` —— Barrier

```cpp
class Barrier {
  explicit Barrier(std::size_t parties);    // parties >= 1，否则 std::invalid_argument
  std::size_t wait();                       // 阻塞；返回 [0, parties) 内的到达序号
  void abort();  void reset();              // 不挂起
  std::size_t parties() const noexcept;  std::size_t n_waiting() const noexcept;
  bool broken() const noexcept;
};
class BrokenBarrierError : std::runtime_error;
```

容易误读之处：没有 `async with barrier` 这种形式——需要序号就显式调 `wait()`。某个等待者被
取消时干净退出，不会打破 barrier。

### `<weave/sync.hpp>` —— 组合子

```cpp
template <typename... Ts> void gather(Ts&&... tasks);
std::vector<std::exception_ptr> gather(std::initializer_list<Task>, return_exceptions_t);
void wait_for(const Task& task, duration timeout);
void timeout(std::function<void()> body, duration limit);
WaitResult wait(std::initializer_list<Task>, ReturnWhen = ALL_COMPLETED,
                std::optional<duration> timeout = std::nullopt);
Task shield(Task& inner);
AsCompleted as_completed(std::initializer_list<Task>);   // .pending() / .next()
class TaskGroup { Task create_task(...); void cancel(std::string msg = {}); void wait(); };
struct TimeoutError : std::exception;
class ExceptionGroup : public std::exception { /* exceptions() 按完成顺序 */ };
```

每个组合子各有一处容易误读：

- `gather`（默认形式）重抛第一个失败，**不**取消兄弟任务；失败时取消兄弟任务是 `TaskGroup`
  的语义。
- `wait_for` 超时（或调用方被取消）时，先取消任务并**等它落地**再抛出——你身后不会有东西
  继续运行。
- `shield` 防的是会取消子任务的组合子；普通的 `await()` 本来就不会把取消传给被等任务。
- `TaskGroup::wait()` 把每个子任务的失败都包进 `ExceptionGroup`——哪怕只有一个失败。

### `<weave/debug.hpp>` —— 诊断与最后手段

```cpp
namespace debug {
  struct Waiter { int task_id; std::string task_name; int ev_id; duration since; };
  struct OwnerlessWaiter { std::string primitive; int ev_id; duration since; };
  struct Snapshot {
    std::vector<Waiter> waiters;
    std::vector<std::string> pending_tasks;
    std::vector<OwnerlessWaiter> ownerless_waiters;
  };
  Snapshot snapshot();
  std::vector<UnretrievedFailure> take_unretrieved_failures();
  void dump(const char* tag = "weave") noexcept;
}
[[noreturn]] void fatal(std::string_view why) noexcept;
```

容易误读之处：`debug` 里没有任何东西挂起或改状态，所以在失败的测试、done 回调、harness 链里
都能调。`fatal` 不是查询：它经后端的失败通道结束仿真，永不返回——只能在仿真代码里调用，不要
在静态初始化时或仿真结束后调用。

### `<weave/sv.hpp>` —— 跨语言边沿

```cpp
namespace sv {
  class Edge {
    explicit Edge(const char* name);
    void fire();  void wait();  bool wait(duration);
    bool bound() const noexcept;   // testbench 认领该名字了吗？（SystemC 下恒 false）
  };
}
```

容易误读之处：一个名字在整个仿真里就是一个后端事件，而且永不销毁——用同一个名字建两个
`Edge`，得到的还是同一条边沿，这正是共享它的标准做法。

### `<weave/test.hpp>` + `<weave/sc.hpp>` —— 测试与启动

```cpp
WEAVE_TEST(name) { /* 测试体 */ }      // 注册 name；按名字序串行运行
int weave::sc::run();                  // SystemC bootstrap，由 sc_main 调用
```

容易误读之处：测试体以根任务的身份运行——任务上下文和阻塞点的所有规则在它内部全部适用。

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
