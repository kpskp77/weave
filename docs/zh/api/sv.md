# SystemVerilog

**头文件：** `<weave/sv.hpp>`、`sv/weave_pkg.sv`

SystemVerilog 侧接口。C++ 侧的 `sv::Edge` 与 SystemVerilog 侧的 `weave_edge` 组成跨语言绑定：
两者指向同一个事件，两种语言都能对它 fire 与 wait。`weave_pkg` 提供引导任务 `weave_run`、
类 `weave_edge` 与 `weave_notify`、飞秒单位构造函数，还有 `weave_now()`。testbench 只 import
这个包，别的都不碰。`weave_notify` 只在 SystemVerilog 侧使用，没有 C++ 句柄，也没有按名字的绑定。

一个标识符是公开还是私有，由名字的拼写决定。testbench 能用的标识符不带尾下划线，也不带
`weave_sv_` 前缀
（`weave_run`、`weave_edge`、`weave_ns`、`weave_now`）。其余标识符末尾恰好一个下划线，包级
变量、function、task、类成员都算在内，类成员另外还加 `local`。`weave_sv_*` 标记 DPI 符号表，
表里的符号在边界两侧都是私有的。

`sv::Edge` 与 `weave_edge` 的语义更接近 SystemVerilog 原生 `event`（`->e` / `@e`），而不是
[`Pulse`](event.md#pulse)：**不锁存**，对端还没开始等时发生的 `fire()` 会丢失。边沿按名字共享：
一个名字在整轮运行期间对应一个后端事件，两种语言看到的是同一个事件，它也不是按对象分配的等待
原语。同名句柄指向同一条边沿；边沿不会销毁，没有 `close()`，没有 `generation()` 计数，也没有
按对象的生命周期。（`Event` 会锁存，而且给每个等待者新分配唤醒事件，所以没有稳定 id 可以交给
testbench。）

`sv::Edge` 定位为跨语言绑定的事件通道，不是按对象持有的等待原语：所有等待者共用边沿的
同一个持久事件。C++ 侧的 `sv::Edge::wait` 随所属任务一起可取消。取消只影响该等待者，
与 [`Event` 和 `Pulse`](event.md) 相同，因为取消属于调用任务，不属于原语。
SystemVerilog 侧的等待没有取消通道。`weave_notify` 虽然按对象持有，但只在 SystemVerilog
侧使用；它没有任务身份，也没有取消通道。SystemVerilog 侧的 `wait_edge` 与 `wait_notify`
都不能取消。

## 边沿语义

`sv::Edge` 与 `weave_edge` 采用后端原生的槽级事件语义，没有采用
[`Event` 和 `Pulse`](event.md#同槽竞争) 那套逐等待隔离。一个边沿只有一个持久后端事件 id，所有
等待者共用它。等待开始前的 fire 仍然会丢。唤醒看的是 fire 那一刻后端里已登记的等待者，不是粘滞
标志。等待者醒来后，事件命中检查读取这条共享事件的槽级 `triggered` 标志（SystemC 的
`sc_event::triggered()`，SystemVerilog 的 `event.triggered`），所以命中判断只到槽这一级。同槽
的取消压过 fire；同槽的 fire 与超时按命中返回。调用方分不清一个槽内的先后，也数不出触发次数。
边沿没有逐等待的 generation 计数。需要核对漏掉的事件时，用
[`Pulse::generation()`](event.md#pulse) 或 [`weave_notify::generation()`](#weave_notify)。

这是为稳定的跨语言 id 付出的代价：一个名字整轮对应一个事件，两种语言都能对它 fire 和 wait，
每次等待不必再分配事件。

## 速览

| C++ | SystemVerilog | 挂起 | 可取消 |
|---|---|---|---|
| `sv::Edge e{"clk"}` | `weave_edge e = new("clk")` | 否 | — |
| `e.fire()` | `e.fire()` | 否 | — |
| `e.wait()` | `e.wait_edge()` | 是 | 是（C++ 任务） |
| `e.wait(10_ns) -> bool` | `e.wait_edge_for(weave_ns(10), hit)` | 是，有界 | 是（C++ 任务） |
| `e.bound()` | `e.valid()`、`e.name()` | 否 | — |

SystemVerilog 独有的符号：

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `weave_run(status)` | 是，直到根任务落地 | 否 | 无；`status` 报告落地 |
| `weave_s/ms/us/ns/ps/fs(n)` | 否 | — | 计数越界时 `$fatal` 结束运行 |
| `weave_now()` | 否 | — | 从不失败 |
| `weave_notify p = new()` | 否 | — | — |
| `p.notify()` | 否 | — | 通知已关闭时无操作 |
| `p.wait_notify()` | 是，直到 notify 或 close | 否 | close 时返回 |
| `p.wait_notify_for(d, hit)` | 是，有界 | 否 | `hit` 区分 notify/close 与界限到 |
| `p.generation()` | 否 | — | — |
| `p.is_closed()` | 否 | — | — |
| `p.close()` | 否 | — | 幂等 |

SV 侧的等待都不能取消。testbench 进程没有 weave 任务身份可供取消，没人通知的等待只能靠界
限（`wait_edge_for`、`wait_notify_for`）走出。“可取消”一列说的是调用方为 C++ 任务的情形。

## C++ 侧

```cpp
namespace weave::sv {

class Edge {
 public:
  explicit Edge(const char* name);

  void fire();
  void wait();
  [[nodiscard]] bool wait(duration timeout);

  [[nodiscard]] bool bound() const noexcept;
};

int lookup_edge(const char* name) noexcept;
void claim_edge(const char* name, int ev_id) noexcept;

}  // namespace weave::sv
```

- **构造函数**登记 `name`，两边都还没创建时顺带创建后端事件。从不挂起。
- **`fire()`** 唤醒此刻登记在这个名字下的所有等待者，两种语言都算。从不挂起，也不锁存：fire 之后
  才到的等待者得等下一次。
- **`wait()`** 挂起当前任务，直到 SystemVerilog 或 C++ 调用 `fire()`。它没有超时；要设时限，就
  用 `wait(duration)`，或者把整个任务体包进 `weave::timeout(body, d)`。
- **`wait(duration)`** 是有界形式：被 fire 释放返回 `true`，时限先到返回 `false`。时限非正立即返
  回 `false`，因为什么都不锁存。没有任务上下文时也能用（testbench 侧进程），那里界限是唯一出路；对
  持有任务，取消仍抛 `CancelledError`。
- **`bound()`** 在这个名字上已有 SystemVerilog 的 `weave_edge` 对象之后为 `true`。SystemC 后端下恒
  为 `false`，没有 testbench 能认领；SVDPI 下则要等 testbench 认领。如果 payload 要在两种后端都
  运行，就按 `bound()` 选分支。

`lookup_edge` 与 `claim_edge` 是供 DPI 调用的辅助函数，导出为
`weave_sv_edge_id_`、`weave_sv_edge_bind_`。`lookup_edge` 返回名字已登记的 id，两边都没创建时返
回 `-1`；`claim_edge` 发布 testbench 的 id，并把名字标记为已认领。这两个函数跑在无法处理异常的仿真
代码里，失败只能吞掉：认领丢了，`bound()` 保持 `false` 而已。

## SystemVerilog 侧

`import weave_pkg::*;` 引入下面全部内容。包在 `sv/` 下按主题拆成片段，一个主题一个片段；本节列出的
名字就是 testbench 能用的全部契约。

### `weave_run`

```systemverilog
task automatic weave_run(output int status);
```

testbench 唯一要调的入口。它先引导 C++：创建根任务并 spawn，由根任务跑已注册的测试。随后挂起本进
程，直到根任务进入终态，再交回落地状态：`0` 通过、`1` 失败、`2` 被取消，与 `weave::sc::run()` 返回
的三个值一致。结果行（`WEAVE TEST PASSED` / `WEAVE TEST FAILED (status=N)`）由库在根任务落地时
自己打印，两个后端输出相同；testbench 只检查 `status`。

```systemverilog
initial begin
  automatic int status;
  weave_run(status);
  if (status != 0) $fatal(1);
end
```

这是这一侧唯一没有界限的等待：跑到运行结束为止。

### 时长与 `weave_now`

```systemverilog
function automatic longint weave_s(input longint n);
function automatic longint weave_ms(input longint n);
function automatic longint weave_us(input longint n);
function automatic longint weave_ns(input longint n);
function automatic longint weave_ps(input longint n);
function automatic longint weave_fs(input longint n);

function automatic longint weave_now();
```

SV 的时长与 C++ 的 `duration` 是同一个量：有符号 int64 的**飞秒**计数。单位构造函数就是 SV 侧的字
面量写法：C++ 的 `10_ns` 到这边是 `weave_ns(10)`。其他写法都会踩单位。裸 `time` 值不行：它跨作用域
时只是一段按*调用者*时间单位算的整数，什么也不换算。在 1 ns 模块里写的 `10ns`，传到这里是 `10`。

与 C++ 越界字面量在编译期得到的判决一样，计数一旦超出 int64 飞秒范围，运行就经 `$fatal` 结束，
不回绕。`weave_fs(n)` 是恒等函数，给已经是飞秒的计数用。

`weave_now()` 以同一单位返回当前仿真时间，所以 `weave_now() + weave_ns(10)` 是一个截止时刻，两个
时刻之差是一个时长。它读后端 tick，不读宿主机的实际时间，也不需要 import。

### `weave_edge`

```systemverilog
class weave_edge;
  local string name_;
  local int    id_ = -1;

  function new(string n);          // 认领或发布，并把名字标记为已认领
  function string name();          // 构造时的名字
  function bit valid();            // 注册失败时为 false
  function void fire();            // 立即唤醒所有等待者
  task wait_edge();                // 无界，需要对端 fire
  task wait_edge_for(input longint timeout_fs, output bit hit);  // 有界
endclass
```

`new` 先向 C++ 要它登记的 id（`weave_sv_edge_id_`）。只有 C++ 还没提到这个名字，这一侧才创建事件并
发布（`weave_sv_edge_bind_`）。`valid()` 即 `id_ >= 0`，注册失败的句柄靠它区分开。`wait_edge_for`
用 `hit` 给出与 C++ 有界形式相同的两种答案，理由也一样：testbench 进程没有可取消的任务身份，
要走出无人 fire 的等待，只能靠界限。

两侧的界限都是**以飞秒计的 duration**：这里是 `10_ns`，那里是 `weave_ns(10)`；后端边界上各自换算
成 tick。别传裸 `time` 值：它以调用者时间单位的整数进入 SystemVerilog，什么也不换算。
`wait_edge_for` 用 `weave_sv_to_ticks_` 换算；不足一 tick 的时长向上取整，所以正界限一定会等，非正
界限是不挂起就作答的查询。

### `weave_notify`

```systemverilog
class weave_notify;
  local int     id_ = -1;
  local longint count_ = 0;
  local int     waiters_ = 0;
  local bit     closed_ = 1'b0;

  function new();
  function bit is_closed();
  function longint generation();
  function void notify();
  task wait_notify();
  task wait_notify_for(input longint timeout_fs, output bit hit);
  function void close();
endclass
```

`weave_notify` 是只在 SystemVerilog 侧使用的按对象通知。它的等待语义与 SystemVerilog 原生
`event` 一致（`->e` / `@e`）：**什么都不锁存**，无人等待时 `notify()` 就丢了，调用之后才开始等的
等待者永远看不到这次通知。与原生事件相比，它多了有界等待 `wait_notify_for`、通知计数
`generation()`，以及销毁私有事件的 `close()`。它没有 C++ 句柄，也没有按名字的绑定：只有持有这个
对象的 SystemVerilog 代码能调用 `notify()` 或等待。每个 `weave_notify` 拥有一个私有 id。

- **`new()`** 创建这个私有事件。从不挂起。
- **`notify()`** 推进 `generation()`，释放此刻在场的等待者。什么都不锁存：无人等待时通知就丢了，
  调用之后才开始的等待也永远看不到它。从不挂起；对已关闭的通知是无操作。
- **`wait_notify()`** 挂起，直到下一次通知或对象关闭，哪个先到算哪个；对象已关闭则立即返回。
  没有界限，等待必须能自行结束时用 `wait_notify_for`。
- **`wait_notify_for(timeout_fs, hit)`** 是有界形式。一次 `notify()` 释放了这次等待，或者
  `close()` 释放了它，`hit` 都是 `1`；界限先到是 `0`；非正界限立即给 `0`（不锁存，就没东西可报，
  也没东西可等）。
- **`generation()`** 是通知计数，供调用方核对有没有漏掉一次通知：等待之间忙别的，比一下快照就
  知道。`hit` 由这个计数决定，不看等待状态：等待状态只在时间槽上留一个粘滞标志，分不清是这次
  等待期间的通知还是更早一次留下的（见[同槽竞争](event.md#同槽竞争)）。
- **`is_closed()`** 报告 `close()` 设下的状态。close 会释放等待，所以一次没有通知能解释的 `hit`
  就是 close。
- **`close()`** 幂等，从不挂起。它设置关闭状态并释放此刻登记在册的等待者：这些人必须醒来才能看到
  关闭。随后销毁自己拥有的 id，按对象分配的事件因此不会在整轮运行里堆积。id 不能在仍登记的等待者
  脚下消失，所以有等待者时，最后一个离开的人在撤回登记的同一步里把 id 交回。

通知只在 SystemVerilog 侧使用、归属于某个对象时，用 `weave_notify`。C++ 看不到它，也不能调用它
的 `notify()`；通知要跨语言边界、两种语言必须就*哪一个*事件达成一致时，用 `weave_edge`（搭配
C++ 的 `sv::Edge`）。

## 绑定与生命周期

名字就是绑定：一个名字在整轮运行里就是一个后端事件，哪一侧先创建都一样。C++ 在构造函数里登记
id；SystemVerilog 按名字索取，C++ 还没出现时发布自己的 id。

什么都不销毁。生命周期属于整轮运行，裸句柄那套“等待者不得比事件活得久”的纪律在这里用不上，
`bound()` 是唯一的探针：名字表条目永远不要销毁。

`Edge` 是句柄，不是事件。记在名字下的那条记录整轮留在表里，`Edge` 只持有指向它的一个指针（8 字节、
可平凡复制、自身不分配）。复制不要钱；与它们共享的后端 id 一样，同名构造的两个 `Edge` 指向同一个
事件；把 `Edge` 复制进任务体是自然写法。这不是 `Event::Impl` 那一套（每个对象一个私有 impl）；这里
的 impl 按**名字**共享，因为共享后端事件正是文档写明的语义。

## 时序契约

必须配对的 fire 与 wait 靠事件或另一个 `sv::Edge` / `weave_edge` 排序，绝不靠 `#delay` 假设。经典
陷阱：C++ 侧在 testbench 构造 `weave_edge` 之前就 fire，这次 fire 随即丢失（不锁存），testbench
永远等下去。所以 testbench 要先构造自己的 `weave_edge`，C++ 侧之后才能 fire；更晚创建 `weave_edge`
的 testbench 进程必须用事件或另一个 `sv::Edge` / `weave_edge` 排序，等 C++ 侧停进 `wait()`。

testbench 进程没有不带界限的 `wait`，也没有可取消的任务身份，所以 SV 侧每一个可能半路放弃的等待都
有有界形式：`weave_edge` 用 `wait_edge_for`，`weave_notify` 用 `wait_notify_for`。

## 示例：C++ fire，SystemVerilog wait

```cpp
// C++ 侧
using namespace weave::literals;

void producer_side() {
  weave::sv::Edge ready{"ready"};
  weave::sv::Edge ack{"ack"};

  weave::Task producer = weave::create_task("producer", [&] {
    // ... 产出 ...
    ready.fire();       // testbench 还没在等时，这次 fire 会丢失
    ack.wait(10_ns);    // 等 testbench 的确认
  });
  (void)producer;
}
```

```systemverilog
// SystemVerilog 侧：在 C++ 运行任何会 fire 的代码之前构造 weave_edge
weave_edge ready = new("ready");
weave_edge ack   = new("ack");

ready.wait_edge();          // 被 C++ 的 fire 释放
ack.fire();                 // 确认
```

让握手与顺序无关的正是 `ack` 这个 `weave_edge`：任何一方都无法在对端停好之前越过自己的阻塞点。

## 示例：跨后端分支

```cpp
#include <stdexcept>

#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(edge_demo) {
  sv::Edge edge{"edge_demo"};
  if (edge.bound()) {
    // SVDPI testbench 已认领该名字：可以做真正的跨语言握手
    edge.fire();
  } else {
    // SystemC 后端（或没有 testbench）：只验证本地 sv::Edge
    Task waiter = create_task("waiter", [&] { edge.wait(); });
    edge.fire();
    waiter.await();
  }
}
```

无条件断言跨语言握手的 payload，在带 testbench 的 SVDPI 上通过，在 SystemC 上失败：那里 `bound()`
恒为 `false`。

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Edge(name)` | 任意名字 | 登记名字；从不失败 |
| `wait()` | 等待期间被取消（C++ 任务） | `CancelledError` |
| `wait(timeout)` | 时限到 | `false`；不锁存 |
| `wait(timeout)` | 非正时限 | 不挂起，返回 `false` |
| `lookup_edge` / `claim_edge` | 任意失败 | 吞掉；`-1` / 无操作 |
| `weave_edge::new` | 注册失败 | `valid()` 为 `false` |
| `weave_edge::wait_edge_for` | 界限到 | `hit` 为 `0`；不锁存 |
| `weave_notify::notify`、`close` | 通知已关闭 | 无操作，不算失败 |
| `weave_notify::wait_notify_for` | 调用前已关闭 | 返回，`hit` 为 `0` |
| `weave_notify::wait_notify_for` | 等待期间 notify 或 close | `hit` 为 `1` |
| `weave_notify::wait_notify_for` | 界限到 / 非正界限 | `hit` 为 `0` |
| `weave_s/ms/us/ns/ps/fs(n)` | 计数超出 int64 飞秒范围 | `$fatal` 结束运行 |

SV 侧的等待都不抛异常：边界上没有异常机制，也没有可取消的任务身份，所以这一侧的失败只有三种：
返回的标志、吞掉的无操作、运行的结束。

## 相关

- [Event](event.md)：C++ 侧的 `Event` 与 `Pulse` 原语；`weave_notify` 只在 SystemVerilog 侧使用，
  与它们没有绑定关系。
- [Time](time.md)：两侧共用的飞秒时长。
- [后端](../backends.md)：这些名字背后的 DPI 符号表与挂起模型。
- [架构：weave 外阻塞](../architecture.md#weave-外阻塞与无主等待)。
