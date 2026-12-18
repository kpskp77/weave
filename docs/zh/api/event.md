# Event

**头文件：** `<weave/event.hpp>`

`Event` 是**粘滞**标志：`set()` 把它锁存，所有等待者返回，标志一直保持到 `clear()`。`Pulse` 是
**纯边沿**：`fire()` 只放行触发那一刻在场的等待者，不存任何状态。等条件成立（复位已释放）用
`Event`，等一件事发生过（来了一个 RTL 时钟沿）用 `Pulse`。

## 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Event()` | 否 | — | — |
| `Event::wait()` | 排队，直到置位 | 是 | `CancelledError` |
| `Event::wait(duration)` | 排队，最长 `d` | 是 | `CancelledError`；超时返回 `false` |
| `Event::set()` | 否 | — | — |
| `Event::clear()` | 否 | — | 不抛异常 |
| `Event::is_set()` | 否 | — | 不抛异常 |
| `Pulse()` | 否 | — | — |
| `Pulse::wait()` | 是，直到触发 | 是 | `CancelledError` |
| `Pulse::wait(duration)` | 是，最长 `d` | 是 | `CancelledError`；超时返回 `false` |
| `Pulse::fire()` | 否 | — | — |
| `Pulse::generation()` | 否 | — | 不抛异常 |

两种都是叶子等待，在任务上下文之外（testbench 的无主等待）也能调用。
`debug::snapshot().ownerless_waiters` 会把它们列出来。无主等待不能被取消。句柄副本共享同一个
事件对象。`Event` 与 `Pulse` 都不是线程安全的，只服务于同一个仿真里的进程。

同一个 `Event` 或 `Pulse` 上的多个等待者彼此独立。取消排队中的一个 `wait()` 只结束这一次等待：
调用任务抛出 `CancelledError`，随后摘掉自己的登记和唤醒事件；其余等待者仍留在队列里，下一次
`set()` 或 `fire()` 照样释放它们。某个等待者的超时先到，也不会释放或取消其他等待者。

取消属于调用任务，不属于事件对象。任务里的任何 weave 等待都如此，包括 C++ 侧的
`sv::Edge::wait`；SystemVerilog 侧的等待没有任务身份，因此没有取消通道。

## 同槽竞争

时间槽是后端划分仿真时刻的最小粒度。SystemVerilog 的 `event.triggered` 在整个时间槽内保持为真，
SystemC 把它限定在当前 delta 周期。等待的几条唤醒路径在这个粒度以下没有先后可言：同一仿真时刻
到达的触发、超时和取消会相撞。两条路同时落在同一个槽里时，后端按固定优先级裁决：取消先于事件，
事件先于超时。等待只报告胜出的那一条。

`Event` 和 `Pulse` 让每次等待独占一个一次性后端唤醒事件，以此隔开跨等待的陈旧触发。
`set()` 和 `fire()` 先给当时登记的唤醒 id 拍快照，只触发快照里的 id。之后才登记的等待者拿到新
id，旧触发没有可附着的对象。等待者醒来后会摘掉并销毁自己的 id，所以后端检查事件命中时，看到的
只能是命中这次等待的触发。它消除的是共享的槽历史，不是上面的裁决规则：这次等待自己的事件触发与
超时落在同一个槽里，仍然算事件胜出，`wait(duration)` 返回 `true`；同槽的取消仍然压过两者，抛出
`CancelledError`。

`sv::Edge` 选择另一条路：所有等待者共用同一个持久后端事件 id，事件命中时读取该 id 的槽级粘滞
触发标志。它的唤醒路径仍按等待者登记，等待开始前的 fire 不会唤醒后到的等待者，固定优先级也照样
适用；但命中判断属于整个槽，不属于某一次等待。跨语言边界上的具体表现见
[SystemVerilog：边沿语义](sv.md#边沿语义)。

## `Event`

```cpp
class Event {
 public:
  Event();

  void wait();
  bool wait(duration timeout);
  void set();
  void clear() noexcept;
  bool is_set() const noexcept;
};
```

标志已置位时，`wait()` 立即返回。否则它阻塞到某次 `set()`，或者任务被取消。这里没有“消费”
操作：一次 `set()` 可以放行多个等待者；`set()` 之后才到达的 `wait()` 只要标志还置着，同样立即
返回。

`set()` 先**快照当前等待者**，再让标志可见，然后唤醒这份快照。`set()` 之后执行的 `clear()`
收不回这次唤醒：被这次 `set()` 唤醒的等待者照常返回，即使它真正运行时标志已经变回假。这就是
事件的边沿语义。通知来自状态变化，不看唤醒时刻的标志值。

`clear()` 和 `is_set()` 不挂起，任何上下文都能调用，完成回调也一样。`clear()` 幂等。

`wait(timeout)` 是带界形式：

- 标志已置位：不挂起，返回 `true`；
- `timeout <= 0` 且标志为假：立即返回 `false`，只是一次查询，不让出；
- 其余情况挂起：被 `set()` 唤醒返回 `true`，截止先到返回 `false`。

正的 timeout 向上取整到后端 tick，短于一个 tick 的超时也要等一个 tick。任务在排队期间被取消
时，两种 `wait` 都抛 `CancelledError`。异常离开前，等待登记已经摘掉，不会留下陈旧等待者。

### 复用

同一个 `Event` 可以给多轮工作把关。下一轮还要等待，就得在两轮之间 `clear()`。`set()` 轻且
幂等：调两次，每个等待者每次 `set()` 得到一次唤醒。拿它当一次性启动闸门时，通常一直置位到
运行结束。

## `Pulse`

```cpp
class Pulse {
 public:
  Pulse();

  void wait();
  bool wait(duration timeout);
  void fire();
  std::uint64_t generation() const noexcept;
};
```

`Pulse` 从不锁存。`fire()` 只释放那一刻已登记的等待者，之后登记的 `wait()` 要等下一次
`fire()`。没有等待者时，`fire()` 直接丢掉，这是有意的语义，不是缺陷。下面那条顺序规则正为此
而设。

- `wait()` 阻塞到下一次 `fire()`。
- `wait(timeout)` 最多阻塞 `timeout`。`timeout <= 0` 不挂起，直接返回 `false`，即使同一个仿真
  时刻恰好有触发（不存在零时长监听）。
- `generation()` 返回已发生的 `fire()` 次数，单调递增，从不重置。它是诊断辅助：等待者可以在
  排队前记下代数，返回后确认至少发生过一次触发。不要拿它做假设不会回绕的算术，它是计数，不是
  仿真时间。

`Pulse` 会丢触发，所以消费者必须先就位，生产者才能触发。用 `Event` 给两侧定序（生产者置位
“消费者已就绪”），或者借上一次 weave 内等待定序。绝不能假设 `#delay` 能定序。

硬件风格的通知用 `Pulse`：中断线、valid 选通、从 SV 转发来的 RTL 时钟沿。如果要让晚到的等待者也
看到条件已经成立，就用 `Event`。

## 示例

```cpp
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(event_demo) {
  Event released;  // 粘滞：晚到的等待者也能通过
  Pulse edge;      // 边沿：只释放当时在场的等待者
  int seen = 0;

  Task watcher = create_task("watcher", [&] {
    sleep(1_ns);
    ++seen;
    released.set();
  });

  released.wait();          // 返回即证明 watcher 已走过 sleep 并置位
  watcher.await();          // 置位与落地是两件事

  if (seen != 1) throw std::logic_error("event_demo: watcher did not run");
  if (!released.is_set()) throw std::logic_error("event_demo: event did not stay set");

  // 没有等待者时触发会丢失；generation() 仍记录发生过一次。
  edge.fire();
  if (edge.generation() != 1) throw std::logic_error("event_demo: fire not counted");
  if (edge.wait(0_fs)) throw std::logic_error("event_demo: pulse must not latch");
}
```

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Event::wait()`、`Event::wait(d)` | 归属任务在排队期间被取消 | `CancelledError` |
| `Event::wait(d)` | 截止先到 | 返回 `false` |
| `Pulse::wait()`、`Pulse::wait(d)` | 归属任务在排队期间被取消 | `CancelledError` |
| `Pulse::wait(d)` | 截止先到 | 返回 `false` |

`Event` 和 `Pulse` 的任何操作都不抛 `std::logic_error`，这两个类型没有协议前置条件。在
`import "DPI-C"` 里进入的等待，对任务来说仍有归属、仍可取消，但 `CancelledError` 必须在 import
返回前接住：异常不许穿过 import。参见
[架构](../architecture.md#任务等待图之外与仿真器栈帧之下的阻塞)。

## 相关

- [Lock](locks.md)：互斥与条件变量。
- [Queue](queue.md)：队列原语建立在同一套事件机制上。
- [SystemVerilog](sv.md)：跨语言边沿 `sv::Edge` / `weave_edge`，以及只在 SystemVerilog 侧使用的
  `weave_notify`。
- [概念：事件的三种形态](../concepts.md#事件有三种)。
