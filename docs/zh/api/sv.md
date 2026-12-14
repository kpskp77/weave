# SystemVerilog

**头文件：** `<weave/sv.hpp>`、`sv/weave_pkg.sv`

跨语言接口面。C++ 侧是 `sv::Edge`，两种语言对同一条具名边 fire 与 wait。SystemVerilog 侧是包
`weave_pkg`，提供引导任务 `weave_run`、类 `weave_edge` 与 `weave_pulse`、飞秒单位构造函数和时钟。
testbench 只 import 这个包，别的都不碰。

公开与私有靠名字区分：testbench 能用的标识符不带尾下划线（`weave_run`、`weave_edge`、
`weave_ns`、`weave_sv_now_fs`），其余每个标识符——包变量、function、task、类成员——末尾恰好一个
下划线，类成员还带 `local`。`weave_sv_*` 这组 DPI 符号在边界两侧都是私有的。

边是 `Event` 的稳定 id 对应物。`Event` 为每个等待者分配一个新的唤醒事件，多个等待者因此才安全；
它却没有可交给 testbench 的稳定 id。边的 id 就是名字，整轮运行不变。

语义就是端口的边语义：**不锁存**。对端还没开始等待，`fire()` 就先发生了，这次 fire 会丢失，和
SystemVerilog 事件上的 `->e` 完全一样。和 `Event` 不同是刻意的：`Event` 会锁存。

## 一览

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
| `weave_sv_now_fs()` | 否 | — | 从不失败 |
| `weave_pulse p = new()` | 否 | — | — |
| `p.fire()` | 否 | — | 已关闭时无操作 |
| `p.wait_pulse()` | 是，直到 fire 或 close | 否 | close 时返回 |
| `p.wait_pulse_for(d, hit)` | 是，有界 | 否 | `hit` 区分 fire/close 与界限到 |
| `p.generation()` | 否 | — | — |
| `p.is_closed()` | 否 | — | — |
| `p.close()` | 否 | — | 幂等 |

SV 侧的等待都不能取消：testbench 进程没有 weave 任务身份可取消，界限（`wait_edge_for`、
`wait_pulse_for`）是走出无人 fire 的等待的唯一方式。“可取消”一列说的是调用方是 C++ 任务的情形。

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

- **构造**登记 `name`；两边都还没创建时创建后端事件。从不挂起。
- **`fire()`** 唤醒此刻登记在该边上的所有等待者，两种语言都算。从不挂起，也不锁存：fire 之后
  才到达的等待者要等下一次。
- **`wait()`** 让当前任务挂起，直到另一种语言或 `fire()` 触发该边。它没有超时腿——需要界限
  时用 `wait(duration)`，或用 `weave::timeout(body, d)` 包住整个任务体。
- **`wait(duration)`** 是有界形式：被 fire 释放返回 `true`，时限先到返回 `false`。非正时限立即
  返回 `false`，因为什么都不锁存。它可以在没有任务上下文时使用（testbench 侧进程），那里界限
  是唯一的出路；对持有任务而言，取消仍抛 `CancelledError`。
- **`bound()`** 在该名字有了 SystemVerilog `weave_edge` 对象之后为 `true`：SystemC 后端下恒为
  `false`（没有 testbench 能认领），SVDPI 下则是 testbench 认领之前为 `false`。跨后端可用的
  payload 用 `bound()` 选择分支。

`lookup_edge` 与 `claim_edge` 是 DPI 辅助函数，导出为 `weave_sv_edge_id_`、`weave_sv_edge_bind_`。
`lookup_edge` 返回名字已登记的 id，两边都未创建时返回 `-1`；`claim_edge` 发布 testbench
的 id，并把该名字标记为已认领。它们跑在无法处理异常的仿真代码里，失败只能吞掉——认领丢了，
`bound()` 保持 `false` 而已。

## SystemVerilog 侧

`import weave_pkg::*;` 引入下面全部内容。包按主题拆成 `sv/` 下的多个片段；下面列出的是
testbench 能用的全部契约。

### `weave_run`

```systemverilog
task automatic weave_run(output int status);
```

testbench 调用的唯一入口。它引导 C++——创建根任务并 spawn，根任务负责跑已注册的测试——然后
挂起本进程，直到根任务进入终态，并报告它的落地结果：`0` 通过、`1` 失败、`2` 被取消，与
`weave::sc::run()` 返回的三个值相同。

```systemverilog
initial begin
  automatic int status;
  weave_run(status);
  if (status != 0) $fatal(1, "WEAVE TEST FAILED (status=%0d)", status);
end
```

这是这一侧唯一没有界限的等待：跑完为止。

### 时长与时钟

```systemverilog
function automatic longint weave_s(input longint n);
function automatic longint weave_ms(input longint n);
function automatic longint weave_us(input longint n);
function automatic longint weave_ns(input longint n);
function automatic longint weave_ps(input longint n);
function automatic longint weave_fs(input longint n);

function automatic longint weave_sv_now_fs();
```

SV 时长与 C++ `duration` 是同一个量：有符号 int64 的**飞秒**计数。单位构造函数就是 SV 侧的字面
量写法——C++ 的 `10_ns` 在这里是 `weave_ns(10)`——也是唯一单位安全的写法。裸 `time` 值不是：它
跨作用域时按*调用者*时间单位的整数传递，什么也不换算，所以在 1ns 模块里写的 `10ns` 到达时是
`10`。

计数一旦溢出 int64 表示的飞秒范围，运行经 `$fatal` 结束而不回绕——这正是 C++ 侧越界字面量在编译
期得到的判决。`weave_fs(n)` 是恒等函数，给已经是飞秒的计数用。

`weave_sv_now_fs()` 是同一单位下的仿真时钟，所以 `weave_sv_now_fs() + weave_ns(10)` 是截止
时间，两个时刻之差是时长。它读后端 tick，不读宿主时钟，也不需要 import。

### `class weave_edge`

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

`new` 先向 C++ 询问它登记的 id（`weave_sv_edge_id_`）；只有 C++ 还没提到这个名字时，这一侧才
创建事件并发布（`weave_sv_edge_bind_`）。`valid()` 即 `id_ >= 0`；注册失败的句柄据此与有效
句柄区分。`wait_edge_for` 用 `hit` 给出与 C++ 有界形式相同的两种答案，理由也一样：testbench
进程没有可取消的任务身份，界限是它走出无人 fire 的等待的唯一方式。

两侧的界限都是**以飞秒计的 duration**——这里是 `10_ns`，那里是 `weave_ns(10)`——各自在后端
边界换算成 tick。不要传裸 `time` 值：它会以调用者时间单位的整数进入 SystemVerilog，什么也不
换算。`wait_edge_for` 用 `weave_sv_to_ticks_` 换算；不足一 tick 的时长向上取整，所以正界限一定
会等待，非正界限是不挂起就作答的查询。

### `class weave_pulse`

```systemverilog
class weave_pulse;
  local int     id_ = -1;
  local longint fires_ = 0;
  local int     waiters_ = 0;
  local bit     closed_ = 1'b0;

  function new();
  function bit is_closed();
  function longint generation();
  function void fire();
  task wait_pulse();
  task wait_pulse_for(input longint timeout_fs, output bit hit);
  function void close();
endclass
```

[`Pulse`](event.md#pulse) 的 SystemVerilog 孪生，也是跨语言接口面的另一半：`weave_edge` 按
*名字*分配事件，用这个名字的人都共享同一份，且活到整轮运行结束——跨语言绑定正需要这样的事件，
按对象分配的唤醒却用不了它。瞬态对象要的是随自己消亡的私有事件，于是每个 `weave_pulse`
拥有一个私有 id，`close()` 负责销毁，语义与 `Pulse` 一致。

- **`new()`** 创建这个私有事件。从不挂起。
- **`fire()`** 递增 `generation()` 并释放此刻在场的等待者。什么也不锁存，所以无人等待时的 fire
  会丢失，在 fire 之后才开始的等待也永远看不到它。从不挂起；对已关闭的 pulse 是无操作。
- **`wait_pulse()`** 挂起，直到下一次 fire 或 pulse 关闭，哪个先到就按哪个；pulse 已经关闭则
  立即返回。没有界限——需要等待能自行结束时用 `wait_pulse_for`。
- **`wait_pulse_for(timeout_fs, hit)`** 是有界形式，对应 C++ 的 `bool Pulse::wait(duration)`。
  一次 fire 释放了这次等待，或者一次 `close()` 释放了它，`hit` 都是 `1`；界限先到则是 `0`；
  非正界限立即返回 `0`（不锁存，就没有可报告的东西，也没有可等的东西）。
- **`generation()`** 是 fire 计数，与 `Pulse::generation()` 提供的诊断相同：自己在两次等待之间
  忙于别事时，比对一个快照就知道是否错过了边。`hit` 由这个计数决定，不看等待状态——状态腿是
  按时间槽粘滞的标志，分不出比这次等待更早的 fire。
- **`is_closed()`** 报告 `close()` 设下的状态。close 会释放等待，所以一次没有 fire 能解释的
  `hit` 就是 close。
- **`close()`** 幂等且从不挂起：释放它看到的等待者——它们必须醒来才能观察到关闭状态——自己拥有
  的 id 随之销毁，按对象分配的事件不会在整轮运行里堆积。id 不能在一个仍登记着的等待者脚下
  消失，所以有等待者时，最后一个离开者在撤回登记的同一步里归还 id。

通知属于某个对象而不是某个名字时用 pulse；两种语言必须就*哪一个*事件达成一致时用 edge。

## 绑定与生命周期

名字就是绑定：一个名字在整轮运行里就是一个后端事件，无论哪一侧先创建。C++ 在构造函数里登记
id；SystemVerilog 按名字索取，C++ 尚未出现时发布自己的 id。

什么都不销毁。生命周期属于整轮运行，因此裸句柄“等待者不得比事件活得久”的纪律在这里不适用；
`bound()` 是唯一的探针：永远不要销毁名字表条目。

`Edge` 是句柄，不是事件。按名字的条目整轮留在表里，`Edge` 只持有指向它的一个指针（8 字节、
可平凡复制、自身不分配）。复制是免费的；和它们共享的后端 id 一样，同一名字构造出两个 `Edge`
仍是同一条边——把 `Edge` 复制进任务体是自然写法。这不是 `Event::Impl` 模式（每个对象私有
impl）；这里的 impl 按**名字**共享，因为共享后端事件正是文档化的语义。

## 时序契约

必须配对的 fire 与 wait 用事件或另一条边排序——绝不用 `#delay` 假设。经典陷阱：C++ 侧在
testbench 构造 `weave_edge` 之前就 fire。fire 随即丢失（不锁存），testbench 永远等下去。
testbench 必须先构造自己的边，C++ 侧之后才能 fire；更晚创建边的分支必须等 C++ 侧停进
`wait()`，用事件或另一条边排序。

testbench 进程没有无界 `wait` 的身份，也没有可取消的任务身份——所以每一个可能半路放弃的 SV 侧
等待都用带界限的形式：`wait_edge_for` 或 `wait_pulse_for`。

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
// SystemVerilog 侧：在 C++ 运行任何会 fire 的代码之前构造边
weave_edge ready = new("ready");
weave_edge ack   = new("ack");

ready.wait_edge();          // 被 C++ 的 fire 释放
ack.fire();                 // 确认
```

让握手与顺序无关的正是 `ack` 边：任何一方都无法在对端停好之前越过自己的阻塞点。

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
    // SystemC 后端（或没有 testbench）：只验证本地边
    Task waiter = create_task("waiter", [&] { edge.wait(); });
    edge.fire();
    waiter.await();
  }
}
```

无条件断言跨语言握手的 payload 在带 testbench 的 SVDPI 上通过，在 SystemC 上失败——那里
`bound()` 恒为 `false`。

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
| `weave_pulse::fire`、`close` | pulse 已关闭 | 无操作，不算失败 |
| `weave_pulse::wait_pulse_for` | 调用前已关闭 | 返回，`hit` 为 `0` |
| `weave_pulse::wait_pulse_for` | 等待期间 fire 或 close | `hit` 为 `1` |
| `weave_pulse::wait_pulse_for` | 界限到 / 非正界限 | `hit` 为 `0` |
| `weave_s/ms/us/ns/ps/fs(n)` | 计数超出 int64 飞秒范围 | `$fatal` 结束运行 |

SV 侧的等待都不抛异常：边界上没有异常机制，也没有可取消的任务身份，所以这一侧的失败只有三
种——返回的标志、吞掉的无操作、运行的结束。

## 相关

- [Event](event.md)：仅 C++ 使用的锁存、按等待者分配的对应物；`Pulse` 是 `weave_pulse` 镜像的
  按对象分配的边。
- [Time](time.md)：两边共用的飞秒时长。
- [后端](../backends.md)：这些名字背后的 DPI 符号表与挂起模型。
- [架构：weave 之外的挂起](../architecture.md#weave-管不到的挂起外部阻塞与无主等待)。
