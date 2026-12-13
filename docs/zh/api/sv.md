# SystemVerilog edges

**头文件：** `<weave/sv.hpp>`、`sv/weave_edge.svh`

`sv::Edge` 是 C++ 与 SystemVerilog 共享的具名边：两种语言对同一个边 fire 与 wait，按名字绑定。
它是 `Event` 的稳定 id 对应物。`Event` 为每个等待者分配新的唤醒事件（这正是它对多等待者安全
的原因），所以没有可交给 testbench 的稳定 id；边的 id 就是名字，整轮运行固定。

语义就是端口的边语义：**不锁存**。在对端等待之前发生的 `fire()` 会丢失，与 SystemVerilog
事件上的 `->e` 完全一样。这是相对 `Event` 的刻意差异——后者会锁存。

## 一览

| C++ | SystemVerilog | 挂起 | 可取消 |
|---|---|---|---|
| `sv::Edge e{"clk"}` | `weave_edge e = new("clk")` | 否 | — |
| `e.fire()` | `e.fire()` | 否 | — |
| `e.wait()` | `e.wait_edge()` | 是 | 是（C++ 任务） |
| `e.wait(10_ns) -> bool` | `e.wait_edge_for(weave_ns(10), hit)` | 是，有界 | 是（C++ 任务） |
| `e.bound()` | `e.valid()`、`e.name()` | 否 | — |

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
- **`wait()`** 让当前任务挂起到该边被另一种语言或 `fire()` 触发为止。它没有超时腿——需要界限
  时用 `wait(duration)`，或用 `weave::timeout(body, d)` 包住整个 body。
- **`wait(duration)`** 是有界形式：被 fire 释放返回 `true`，时限先到返回 `false`。非正时限立即
  返回 `false`，因为什么都不锁存。它可以在没有任务上下文时使用（testbench 侧进程），那里界限
  是唯一的出路；对持有任务而言，取消仍抛 `CancelledError`。
- **`bound()`** 在该名字已有 SystemVerilog `weave_edge` 对象后为 `true`：SystemC 后端下恒为
  `false`（没有 testbench 能认领），SVDPI 下在 testbench 认领之前为 `false`。跨后端可用的
  payload 用 `bound()` 选择分支。

`lookup_edge` 与 `claim_edge` 是导出为 `weave_sv_edge_id_`、`weave_sv_edge_bind_` 的 DPI 辅助
函数。`lookup_edge` 返回名字已登记的 id，两边都未创建时返回 `-1`；`claim_edge` 发布 testbench
的 id，并把该名字标记为已认领。它们在无法处理异常的仿真代码里运行，因此失败被吞掉——认领丢失
只会让 `bound()` 保持 `false`。

## SystemVerilog 侧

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
创建事件并发布（`weave_sv_edge_bind_`）。`valid()` 即 `id_ >= 0`；注册失败的句柄能与有效句柄
区分。`wait_edge_for` 通过 `hit` 给出与 C++ 有界形式相同的两种答案，理由也相同：testbench
进程没有可取消的任务身份，界限是它走出无人 fire 的等待的唯一方式。

两边用的都是**飞秒为单位的 duration**——这里是 `10_ns`，那里是 `weave_ns(10)`——各自在后端
边界换算成 tick。不要传裸 `time` 值：它会以调用者时间单位的整数进入 SystemVerilog，什么也不
换算。`wait_edge_for` 用 `weave_sv_to_ticks_` 换算；不足一 tick 的时长向上取整，所以正界限一定
会等待，非正界限是不挂起就作答的查询。

## 绑定与生命周期

名字就是绑定：一个名字在整轮运行里就是一个后端事件，无论哪一侧先创建。C++ 在构造函数里登记
id；SystemVerilog 按名字索取，C++ 尚未出现时发布自己的 id。

什么也不销毁。生命周期属于整轮运行，因此裸句柄"等待者不得比事件活得久"的纪律在这里不适用；
`bound()` 是唯一的探针：永远不要销毁名字表条目。

`Edge` 是句柄，不是事件。按名字的条目整轮留在表里，`Edge` 只持有指向它的一个指针（8 字节、
可平凡复制、自身不分配）。副本免费，而且与它们共享的后端 id 一样，由同一名字构造的两个 `Edge`
仍是同一个边——把 `Edge` 复制进任务体是自然写法。这不是 `Event::Impl` 模式（每个对象私有
impl）；这里的 impl 按**名字**共享，因为共享后端事件正是文档化的语义。

## 时序契约

必须配对的 fire 与 wait 用事件或另一条边排序——绝不用 `#delay` 假设。经典陷阱：C++ 侧在
testbench 构造 `weave_edge` 之前就 fire。fire 随即丢失（不锁存），testbench 永远等下去。
testbench 必须先构造自己的边，C++ 侧才能 fire；更晚创建边的分支必须等 C++ 侧停进 `wait()`，
用事件或另一条边排序。

testbench 进程没有无界 `wait` 的身份，也没有可取消的任务身份——所以每一个可能被放弃的 SV 侧
等待都用 `wait_edge_for`。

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

## 相关

- [Event](event.md)：仅 C++ 使用的锁存、按等待者分配的对应物。
- [Time](time.md)：两边共用的飞秒时长。
- [SystemVerilog API](./sv.md)：边周围的包任务。
- [架构：weave 之外的挂起](../architecture.md#weave-管不到的挂起外部阻塞与无主等待)。
