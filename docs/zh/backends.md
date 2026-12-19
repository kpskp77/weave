# Weave 后端

每个后端都是端口契约的一份实现（见[架构](architecture.md)）。完整步骤见[新增后端](contributing/backends.md)。

## 端口契约

`src/core/port.hpp` 是权威契约，也是 `src/core` 唯一依赖的接口。后端要实现下面每个调用：

```cpp
namespace weave::port {
void spawn(int task_id);
void trigger(int ev_id);
int create_event();
void destroy_event(int ev_id);
std::int64_t ticks_per_sec();
std::int64_t now_ticks();
int owner_task();
void set_owner_task(int task_id);
void wait(int ev_id, std::int64_t timeout_ticks, int abort_id, int* status);
[[noreturn]] void fatal(const char* msg);
}  // namespace weave::port

extern "C" void weave_task_main_(int task_id);
```

| 调用 | 契约 |
|---|---|
| `spawn(task_id)` | 创建一个执行 `weave_task_main_(task_id)` 的仿真进程。子进程要等父进程下一次挂起或结束后才运行，与 `create_task` 一致。 |
| `create_event()` / `trigger(ev_id)` / `destroy_event(ev_id)` | 一次性唤醒。`create_event()` 返回的 id 要保存，并最终交给 `destroy_event()`；丢了会泄漏后端事件对象。不要 trigger 已经销毁的 id。 |
| `wait(ev_id, timeout_ticks, abort_id, status)` | 唯一的阻塞点，等待事件、超时、取消三路竞争。`ev_id < 0` 关掉事件一路，`timeout_ticks < 0` 关掉超时一路，`abort_id < 0` 关掉取消一路。`status` 回报 `0` 事件命中、`1` 超时、`2` 取消。同一时刻有多个结果时取消优先。三路全部关闭的等待会被拒绝；`abort_id < 0` 时 `status` 绝不报 `2`。 |
| `ticks_per_sec()` / `now_ticks()` | 后端 tick 基数和同一单位下的当前时间。两者都不挂起。`now_ticks()` 在任务外也必须能调用，且不能推进时间；core 会把结果钳成单调不减，也容忍实现抛异常。 |
| `owner_task()` / `set_owner_task(task_id)` | 按仿真进程记录的任务身份；进程没有执行任务体时为 `0`。两者都不挂起，也不抛异常；仿真开始前 `owner_task()` 必须返回 `0`。只有 `weave_task_main_` 在每个任务体前后调用 `set_owner_task()`，写 `0` 即清掉身份。 |
| `fatal(msg)` | 通过后端自己的失败通道报告契约违例，并终止仿真。`msg` 以 NUL 结尾，调用期间一直有效。它是整次运行中最后一次 port 调用。它不返回，也不向调用方退栈，运行不能越过违例继续，也不能被误判为通过。 |

后端还要维持这些调用依赖的进程模型：

- 任意时刻至多一个进程执行 weave 的簿记工作，而且它不会被打断；任务体会一路运行到下一个阻塞点，中途没有别的任务插进来。因此阻塞点之间的簿记工作是原子的，不需要 `std::mutex`、`std::atomic`、自旋锁或 `std::thread`；
- 挂起就是交出调度权；
- 状态若要延续到阻塞点之后，就必须在进入 `wait` 之前写成一致，并对其他进程可见；
- `spawn` 只安排子进程，不会当场执行它；
- 事件 id 是一次性唤醒，每条等待路径都会销毁它；
- `wait` 是唯一可能挂起的调用；查询都不挂起。

`weave_task_main_(int task_id)` 由 core 实现，不由后端实现。引导入口不属于端口契约，各后端自选形式（`weave::sc::run()` 或 `weave_run`）。

## 后端概览

| 宏 | 后端 | 引导入口 | 状态 |
|---|---|---|---|
| `WEAVE_BACKEND_SVDPI`（默认） | SystemVerilog DPI（VCS/IES/Xcelium） | `extern "C" void weave_start_()`，由 sv/weave/run.svh 中的 `weave_run` 任务调用 | 已在 VCS 上验证 |
| `WEAVE_BACKEND_SYSTEMC` | SystemC（xmake-repo 3.0.2） | `int weave::sc::run()`，由 sc_main 调用 | 已在 SystemC 上验证 |

切换方式：

```bash
xmake f --backend=systemc && xmake   # 默认是 svdpi
```

手工构建时定义对应的宏即可。一个宏都不定义时，`src/core/config.hpp` 选 SVDPI。

## SVDPI 后端

DPI 边界由两半组成：`src/backend/svdpi.cpp` 与 `sv/weave/dpi.svh`。

- **import（由 SV 提供）**：`weave_sv_spawn_` 用 fork...join_none 创建进程；
  `weave_sv_trigger_` 做一次性唤醒，触发事件，同时给注册在该 id 上的等待者做记号；
  `weave_sv_create_event_` / `weave_sv_destroy_event_` 管事件表；`weave_sv_ticks_per_sec_`、
  `weave_sv_now_ticks_` 取出当前 `$time` 的 tick 数，纯查询，不挂起；
  `weave_sv_current_task_` / `weave_sv_set_owner_` 读写调用进程的任务身份，见下文；
  `weave_sv_set_root_done_ev_` 之后是 `weave_sv_wait_`：三路等待，也是唯一的阻塞原语。它先在
  包内的等待者注册表里登记，再在等待者自己的唤醒事件上挂起
  `if (w_state_[wd] == 0) @(w_evt_[wd])`，也就是一个持久标志加每个等待者一条边沿。之所以不对
  注册表数组用电平敏感的 `wait`，是因为那样在 VCS 上开销是 O(N²)（见 `sv/weave/weave_pkg.sv` 文件
  头）。超时那一路交给常驻定时器服务：截止时间排在小顶堆里，“找最早”与“清出已到期”各是
  O(log N)，而不是 O(armed) 的两次扫描。绝不用 `fork … join_any`；参见
  [../AGENTS.md](https://github.com/kpskp77/weave/blob/main/AGENTS.md) 的 “Pitfalls” 一节。
- **export（由 C++ 提供）**：`weave_task_main_` 负责任务派发，SV 侧经 `weave_sv_spawn_` 到达；
  `weave_start_` / `weave_test_status_` 是 tb bootstrap，包里的 `weave_run` 任务会调用它们；
  `weave_sv_edge_id_` / `weave_sv_edge_bind_` 让具名 `sv::Edge` 与 testbench 的 `weave_edge` 在
  同一个 id 上会合，见下文。反方向的 import 一律套在后端自己持有的 DPI 作用域守卫里，见下文
  “跨 DPI 边界的任务身份”。

testbench 需要 `+incdir+<weave>/sv`。testbench 可用的名字列在
[SystemVerilog](api/sv.md) 页。

### 跨语言绑定

`sv::Edge`、`weave_edge` 与 `weave_notify` 面向 testbench 的语义写在 [SystemVerilog](api/sv.md) 页；后端只负责它们的绑定与存储：

- `sv::Edge` 把一个名字映射到一条贯穿整轮运行的后端事件。C++ 构造函数按名字登记事件 id，testbench 还没创建事件时由它创建；`weave_edge::new` 通过 `weave_sv_edge_id_` 按名字查询，C++ 还没创建时再用 `weave_sv_edge_bind_` 发布自己这一侧。两种创建顺序都成立。`bound()` 报告 testbench 是否已经认领这个名字；SystemC 后端下 `Edge` 就是普通的 `sc_event`，所以它恒为 false。
- `weave_notify` 每个对象持有自己私有的后端事件，没有 C++ 句柄，也没有按名字的绑定。`close()` 先放走找得到的等待者，再销毁这个私有 id，全程不挂起。

### DPI import 边界

共享 RTTI 只保证跨 DSO 的 `catch` 能匹配，并不让“穿出去”合法。SVDPI 的边界就是使用方的 `import "DPI-C"`：只要这个 import 的栈帧还在栈上，抛出的 `CancelledError`（或 `TimeoutError`，或使用方自己的任何异常）就会从里面穿出去。IEEE 1800 §35.9.2 不允许这样，VCS 2018.09 以 `Error-[DPI-UED] Uncaught C++ Exception detected` 结束运行。仿真器栈帧之下的 weave 内阻塞点正好是这种情况（见[架构](architecture.md) 的“weave 外阻塞与无主等待”），那里的取消落不了地。后端也接不住：`port::wait` 正常返回（`status = 2`），抛出发生在它上面一层。这个保证落在使用方身上：在 import 内部接住并正常返回，或者干脆别让 weave 内阻塞点出现在 import 里。

## SystemC 后端

`src/backend/systemc.cpp` 把端口映射到 SystemC 原语：

- `spawn` → 一个 `sc_spawn` 动态进程（子进程只在父进程挂起后才运行，与 fork...join_none 语义一致）
- 事件 → `sc_event`；三路 `wait` → `sc_event_or_list` + 内核定时等待
- 时间 → 由 `sc_get_time_resolution` 决定 fs→tick 的换算

集成方式（测试侧提供 sc_main）。注意 xmake-repo 的 SystemC 找的是**C 链接**的 `sc_main`：

```cpp
#include <weave/weave.hpp>
extern "C" int sc_main(int, char**);
extern "C" int sc_main(int, char**) { return weave::sc::run(); }
// run()：spawn 根任务与停机进程 → 一直 sc_start() 到 sc_stop()；根任务落地时由 core 打印 PASSED/FAILED
// → 把 root_status() 作为进程退出码返回；如果你的目标平台上 SystemC 使用 C++ 链接，去掉 extern "C"
```

## 动态库 ABI

**ABI 说明（跨 DSO 的异常类型）**：`CancelledError` / `TimeoutError` 由库抛出、用户代码捕获。
Linux/Android 上 libc++abi 遵循 Itanium ABI，假定类型信息全局唯一（`type_info` 按指针比较），
所以两侧必须共享**同一个** typeinfo 对象。内联定义直接写在公共头里，GCC/Clang 会把它当成 vague
linkage：每个用到该类型的翻译单元都发出一份弱定义。xmake `mode.release` 又默认给所有非 shared
目标设 `symbols = hidden`（`-fvisibility=hidden -fvisibility-inlines-hidden`），于是使用方可执行
文件里的那份副本成了**局部符号**，与库里的副本不是同一个，每个 `catch` 都静默失效：链接期、
启动期都不报错，异常直接飞到最外层。

解决办法在**类型定义本身**，不在构建开关。两个类型的 `what()` 都**只在公共头中声明，定义放在
库里，且为非内联（out-of-line）**（`src/core/sync.cpp` / `src/core/task.cpp`）。非内联的虚函数
充当**关键函数（key function）**，vtable 与 typeinfo 只在那一个库翻译单元里发出；使用方的翻译
单元只留未定义引用，动态链接器在加载时把它们解析到同一份副本。因此：

- 使用方**不需要** `-fvisibility=default`，也**不需要** `-rdynamic`（仓库里的示例目标都不用这两个开关，在 `-fvisibility=hidden` 的 release 模式下照样可用）；
- 检查方式：边界类型在使用方必须保持未定义——`nm -D <exe> | grep _ZTIN5weave` 中
  `CancelledError`、`TimeoutError`、`ExceptionGroup`、`BrokenBarrierError` 应为 `U`，定义只出现在
  `libweave.so` 里。payload 自己抛出并接住的 `Queue*` 类型可能出现 `V`，所以别把“全部为 `U`”当
  判据。一旦把 `what()` 改回内联定义，边界类型的定义就会重新出现在可执行文件里，`catch` 也退回
  不匹配；
- 代价：`CancelledError` 因此成为多态类型（带虚析构，不再可平凡拷贝）；它的不变量归结为“借用
  视图、无堆成员、拷贝不抛”，`task.hpp` 里的 `static_assert` 校验的正是这三点。

用 `-sv_lib` 加载 `weave` 与示例/测试库（VCS 场景）走同一个机制：库里只有一份 RTTI，由动态
链接器共享给各处。

**跨 ABI 的 fatal 报告**：不可恢复路径（见[架构](architecture.md) 的“契约违例为何直接终止
运行”）从不抛异常，因此没有 typeinfo 要共享。它从 `port::fatal` 出去。`port::fatal` 与后端
相关，实现就落在后端 DSO 里：SVDPI 调用 `weave_sv_fatal_`（`export "DPI-C"` 声明在
`sv/weave/dpi.svh`，定义在 `sv/weave/fatal.svh`，内部走 `$fatal(1, …)`；用 function 而非
task，这样 testbench 里同为 function 的辅助例程也能调用它），SystemC 调用
`SC_REPORT_FATAL`。两者都直接终止进程，使用方一个栈帧都不会退栈，所以使用方没法把契约违例
“消化掉”。

公开的 `weave::fatal(why)` 是使用方自己判定不可恢复的出口，走同一条 `port::fatal` 通道（只少了
`site` 子句）。两个后端因此都支持它，可移植的测试不必为它写后端的 `$fatal` / `SC_REPORT_FATAL`。
