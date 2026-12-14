# Weave 后端

后端是端口契约的一次实现（见[架构](architecture.md)）。

## 后端总览

| 宏 | 后端 | Bootstrap 入口 | 状态 |
|---|---|---|---|
| `WEAVE_BACKEND_SVDPI`（默认） | SystemVerilog DPI（VCS/IES/Xcelium） | `extern "C" void weave_start_()`，由 sv/weave_run.svh 中的 `weave_run` 任务调用 | 已在真实 VCS 内核上验证（weave_smoke_svdpi_vcs；没有 VCS 时自动 SKIP） |
| `WEAVE_BACKEND_SYSTEMC` | SystemC（xmake-repo 3.0.2） | `int weave::sc::run()`，由 sc_main 调用 | 已在真实内核上验证（weave_smoke_sc） |

切换方式：

```bash
xmake f --backend=systemc && xmake   # 默认是 svdpi
```

手工构建：只需定义对应宏；未定义任何宏时，`src/core/config.hpp` 默认选择 SVDPI。

## SVDPI 后端

DPI 边界（`src/backend/svdpi.cpp` + `sv/weave_dpi.svh`，也就是 `sv/weave_pkg.sv` 里集中放全部
import 与 export 的那个片段）：

- **import（由 SV 提供）**：`weave_sv_spawn_`（用 fork...join_none 创建进程）、
  `weave_sv_trigger_`（一次性唤醒：触发事件，并标记注册在该 id 上的等待者）、
  `weave_sv_create_event_` / `weave_sv_destroy_event_`（事件表）、`weave_sv_ticks_per_sec_`、
  `weave_sv_now_ticks_`（当前 `$time` 的 tick 数——纯查询，不挂起）、
  `weave_sv_current_task_` / `weave_sv_set_owner_`（调用进程的任务身份，见下文）、
  `weave_sv_set_root_done_ev_`、`weave_sv_wait_`（三路等待，唯一的阻塞原语：先在包内的等待者
  注册表中登记，再在等待者自己的唤醒事件上挂起 `if (w_state_[wd] == 0) @(w_evt_[wd])`。也就是
  一个持久标志加每个等待者一条边沿，因为对注册表数组用电平敏感的 `wait`，在 VCS 上开销是 O(N²)
  （见 `sv/weave_pkg.sv` 文件头）；超时那一路交给常驻定时器服务：截止时间放在小顶堆里，
  “找最早”和“清出已到期”各是 O(log N)，而不是 O(armed) 的两次扫描——绝不用 `fork … join_any`，
  参见 [../AGENTS.md](https://github.com/kpskp77/weave/blob/main/AGENTS.md) 的 “Pitfalls” 一节）。
- **export（由 C++ 提供）**：`weave_task_main_`（任务派发，SV 侧可经 `weave_sv_spawn_` 到达）、
  `weave_start_` / `weave_test_status_`（tb bootstrap；包里的 `weave_run` 任务会调用它们）、
  `weave_sv_edge_id_` / `weave_sv_edge_bind_`（具名 `sv::Edge` 与 testbench 的 `weave_edge` 在同一个
  id 上会合，见下文）。反方向的 import 一律走后端自己持有的 DPI 作用域守卫——见下文
  “跨 DPI 边界的任务身份”。

### SV 侧对外暴露的东西：一个包，十个片段

`sv/weave_pkg.sv` 只负责聚合——包声明与 include 列表，别的什么都不放。每个主题各占一个带守卫的
片段，就放在它旁边：

| 片段 | 内容 |
|---|---|
| `sv/weave_dpi.svh` | 全部 import 与 export，也就是边界上的整张符号表 |
| `sv/weave_task.svh` | 进程 → 任务的归属，`weave_sv_spawn_` |
| `sv/weave_event.svh` | 事件表、等待者注册表、trigger / create / destroy |
| `sv/weave_time.svh` | 飞秒时长、fs↔tick 换算、时钟 |
| `sv/weave_timer.svh` | 截止时间小顶堆与常驻定时器服务（全后端唯一的 `#delay`） |
| `sv/weave_wait.svh` | `weave_sv_wait_`（唯一的阻塞原语）与 root-done 等待链 |
| `sv/weave_fatal.svh` | `weave_sv_fatal_`，终止本次运行的报告 |
| `sv/weave_run.svh` | `weave_run`，testbench 唯一要调用的入口 |
| `sv/weave_edge.svh` | `class weave_edge` |
| `sv/weave_pulse.svh` | `class weave_pulse` |

testbench 需要 `+incdir+<weave>/sv`（两个回归入口都会带上）。

公开还是私有，看名字：testbench 可以用的一律不带尾下划线，也不带 `weave_sv_` 前缀——`weave_run`、
`weave_edge`、`weave_pulse`、`weave_s`/`weave_ms`/`weave_us`/`weave_ns`/`weave_ps`/`weave_fs`、
`weave_now()`；其余全部以一条下划线结尾，包级变量与函数如此，DPI 符号也如此，而
`src/backend/svdpi.cpp` 用同一套带后缀的名字。类成员另外加 `local`：`weave_edge::name_`/`id_`、
`weave_pulse` 的全部状态。这样边界上只有一种拼法，不需要 `c_name` 映射：C++ 声明与 SV 的
import 是同一个词，写错会变成链接错误，而不是悄悄漏掉一个 import。

### 与 SystemVerilog 共享的具名边沿

`weave::Event` 为每个等待者新建一条唤醒事件（多等待者能安全使用，靠的正是这一点），所以拿不出
稳定 id 交给 testbench。`weave::sv::Edge`（include/weave/sv.hpp）给的正是稳定 id：一个名字在整个
run 内就是一个后端事件，两种语言都能 fire 与 wait，语义与 `Pulse` 相同——不锁存，因此没人等待时
fire 会丢失，SystemVerilog `event` 上的 `->e` / `@e` 就是这个行为。

| C++ | SystemVerilog（`class weave_edge`） |
|---|---|
| `sv::Edge e{"clk"}` | `weave_edge e = new("clk")` |
| `e.name()` | `e.name()` |
| — | `e.valid()`（登记时拿到了 id） |
| `e.fire()` | `e.fire()` |
| `e.wait()` | `e.wait_edge()` |
| `e.wait(10_ns)` → `bool` | `e.wait_edge_for(weave_ns(10), hit)` |

两侧都有上界，因为需求本身就在两侧：无主等待者手上没有 `Task` 句柄可用来取消，没人 fire 时
唯一的退路就是期限，而无主调用者的典型正是 testbench 进程。两种形式给出同样的两种答案——得到释放，
或者先到时限——上界非正时又都不挂起就作答，因为边沿不锁存。

上界在两侧都是时长，只是 SystemVerilog 得换个办法把单位说清楚：`time` 实参跨作用域传递时就是
**调用方**时间单位的裸整数，SystemVerilog 不做任何换算。所以 `timeunit 1ns` 的模块里写下
`10ns`，到了 ps 包中变成 `10`，小了一千倍（在 VCS 上实测过）。因此 SV 表面和 C++ `duration`
用同一个单位——有符号 int64 飞秒；`weave_ns` / `weave_us` / `weave_ms` / `weave_s` 在任何作用域
里都能按它构造时长：C++ 侧写 `10_ns`，这边就是 `weave_ns(10)`。两种单位只在一处相遇：
`weave_sv_to_ticks_`（上取整，非正时长给 0 tick）与 `weave_sv_from_ticks_`（在 int64 两端饱和），
二者与 `detail::to_ticks` / `detail::from_ticks` 逐条对应。`weave_now()` 用同一单位报出时
钟，于是 `weave_now() + weave_ns(10)` 就是一个期限，两个相减就是一段时长。DPI 边界以下——
`weave_sv_*` 这组 import、timer service——仍然以 tick 计数；超范围的时长直接结束 run，不会回绕，
C++ 字面量超范围在编译期报错，两者是同一个裁决。

id 的交换只有一个方向便宜——testbench 读不到 C++ 变量，C++ 手里也没有 testbench 函数的符号——于是让“名字”
承担绑定，id 跟着走：C++ 的 `sv::Edge` 构造时按名字登记一个 id，只有 C++ 是先动手的一方时才新建；
`weave_edge::new` 按名字查询（`weave_sv_edge_id_`），只有 C++ 还没建时才自己创建并发布
（`weave_sv_edge_bind_`）。两种创建顺序因此都成立；`bound()` 表示 testbench 是否已经认领该名字——
SystemC 后端下 `Edge` 只是普通的 `sc_event`，故恒为 false，后端无关的 payload 就靠它决定要不要走
跨语言分支。这里的边沿建立后永不销毁：生命周期就是整个 run，所以裸句柄那套“等待者不得活过事件”的
纪律不适用。

### 调用方自己持有的脉冲

`weave_edge` 是“一个名字一个事件”：谁用这个名字，谁就和它共享，活到 run 结束，永不销毁。瞬时对象——
每个请求、每次调用、每条连接一个等待句柄——要的恰好相反：一件自己独占的事件，跟着自己一起消失。
`class weave_pulse`（sv/weave_pulse.svh）就是 `weave::Pulse` 在 SystemVerilog 这边的对应类；
C++ 那边本来就有两半（原语与具名绑定），SV 以前只有绑定那一半。

| C++（`weave::Pulse`） | SystemVerilog（`class weave_pulse`） |
|---|---|
| `Pulse p;` | `weave_pulse p = new()` |
| `p.fire()` | `p.fire()` |
| `p.wait()` | `p.wait_pulse()` |
| `p.wait(10_ns)` → `bool` | `p.wait_pulse_for(weave_ns(10), hit)` |
| `p.generation()` | `p.generation()` |
| —（句柄的最后一份引用） | `p.close()`：先放走等待者，再销毁事件，全程不挂起 |

语义与 `Pulse` 一致，包括反面那一半：什么都不锁存，没人等待时 fire 就丢了，fire 之后才开始等的
等待者永远看不到它——`generation()` 是调用方事后对账的手段。判定 `hit` 靠的是 fire 计数，不是
等待状态：状态那一路看的是时间片内的 sticky 标志，分不清“比本次等待更早的一次 fire”与刚刚的
fire。fire 与 close 都会放走等待者，二者都算 hit；但计数只在 fire 时前进，所以 `generation()`
在这里同样是 fire 次数，close 则看 `is_closed()`。

`close()` 正是这个类存在的理由：它先放走当下的等待者，再销毁自己持有的 id，于是“每个对象一个
事件”不会在整个 run 里一直堆积。顺序依然不能颠倒——还有等待者登记时，id 不能消失（端口契约第 3
条）——但 `waiters_ == 0` 本身就等于“已经没人登记”，所以最后一个离开的等待者撤掉登记、交还 id，
两件事在同一个不挂起的步骤里完成。因此 `close()` 不挂起：它是 `function`，`final` 块或任何不能
阻塞的上下文都能调用，销毁路径也不会卡在一个永远排不上队的等待者上。已关闭的脉冲对迟到的 wait
不挂起就作答，迟到的 `fire()` 只是空操作，不会写到已销毁的 id 上。

手动运行方式（用于调试；`just example-all` / `just test-all` 会自动执行同样的步骤）：

```bash
vcs -full64 -sverilog -LDFLAGS "-Wl,--export-dynamic" \
    +incdir+sv sv/weave_pkg.sv tests/weave_tb.sv
# payload 依赖 libweave.so，动态加载器要能找到构建目录
LD_LIBRARY_PATH=build/linux/x86_64/release ./simv -sv_root build/linux/x86_64/release \
    -sv_lib libweave -sv_lib libweave_examples_svdpi
# 预期输出："WEAVE TEST PASSED"
```

自动化回归：`tests/run-eda.sh` 是唯一的 VCS 运行脚本（沿用 simlog 项目的做法）。四个 phony
xmake 目标都调它，彼此只有 payload 与判定方向不同：

| 目标 | `-sv_lib` payload | 内容 | 入口 |
|---|---|---|---|
| `weave_smoke_svdpi_vcs` | `libweave_smoke_svdpi` | `tests/` 断言体 | `just test-all` |
| `weave_smoke_fatal_svdpi_vcs` | `libweave_fatal_svdpi` | core 契约违例（反向判定） | `just test-all` |
| `weave_smoke_fatal_user_svdpi_vcs` | `libweave_fatal_user_svdpi` | 调用方的 `weave::fatal`（反向判定） | `just test-all` |
| `weave_examples_svdpi_vcs` | `libweave_examples_svdpi` | `examples/` 程序 | `just example-all` |

这些目标都是 phony，没有链接步骤，所以各自用普通的 `add_deps` 声明对 payload 的依赖（旧的
C++ 驱动二进制则链接不了 payload——其中的 DPI 符号是未定义的）。脚本自己定位 vcs
（`VCS_HOME` / `PATH`）、编译 `sv/weave_pkg.sv`（它会 include 各片段）与 `tests/weave_tb.sv`、
带上 payload 运行 simv，按输出里有没有 `WEAVE TEST PASSED` 判定通过；找不到 vcs 时打印
`[svdpi-test] skipped: no vcs on PATH` 并以 0 退出（只探测 `vcs`，不探测 IES）。

## SystemC 后端

`src/backend/systemc.cpp` 把端口映射到 SystemC 原语：

- `spawn` → 一个 `sc_spawn` 动态进程（子进程只在父进程挂起后才运行，与 fork...join_none 语义一致）
- 事件 → `sc_event`；三路 `wait` → `sc_event_or_list` + 内核定时等待
- 时间 → 由 `sc_get_time_resolution` 决定 fs→tick 的换算

集成方式（测试侧提供 sc_main）——注意 xmake-repo 的 SystemC 查找的是**C 链接**的 `sc_main`：

```cpp
#include <weave/weave.hpp>
extern "C" int sc_main(int, char**);
extern "C" int sc_main(int, char**) { return weave::sc::run(); }
// run()：spawn 根任务与汇报进程 → 一直 sc_start() 到 sc_stop()
// → 把 root_status() 作为进程退出码返回；如果你的目标平台上 SystemC 使用 C++ 链接，去掉 extern "C"
```

**ABI 说明（跨 DSO 的异常类型）**：`CancelledError` / `TimeoutError` 由库抛出，用户代码捕获。
在 Linux/Android 上，libc++abi 遵循 Itanium ABI，假定类型信息全局唯一（`type_info` 按指针比较），
因此两侧必须共享**同一个** typeinfo 对象。若在公共头里直接写内联定义，GCC/Clang 会视之为 vague
linkage：每个用到该类型的翻译单元都会发出一个弱定义；再举一例，xmake `mode.release` 默认对所有
非 shared 目标设 `symbols = hidden`（`-fvisibility=hidden -fvisibility-inlines-hidden`），使用方
可执行文件里的那份副本就成了**局部符号**，和库里的副本不是同一个，于是每个 `catch` 都静默失效
（链接期、启动期都没有任何报错，异常直接飞到最外层）。

解决办法在**类型定义本身**，不在构建开关：两个类型的 `what()` 都**只在公共头中声明，定义放在库
中，且为非内联（out-of-line）**（`src/core/sync.cpp` / `src/core/task.cpp`）。一个非内联的虚函数
充当**关键函数（key function）**，于是 vtable 与 typeinfo 只在那一个库翻译单元中发出；使用方的
翻译单元只留未定义引用，动态链接器在加载时把它们解析到同一份副本。因此：

- 使用方**不需要** `-fvisibility=default`，也**不需要** `-rdynamic`（仓库里的 `weave_examples_sc`
  两者都没有，且在 `-fvisibility=hidden` 的 release 模式下依然可用）；
- 检查方式：边界类型在使用方必须保持未定义——`nm -D <exe> | grep _ZTIN5weave` 中
  `CancelledError`、`TimeoutError`、`ExceptionGroup`、`BrokenBarrierError` 应为 `U`，定义只出现在
  `libweave.so` 中；payload 自己抛出并接住的 `Queue*` 类型可能出现 `V`，所以不要把“全部为 `U`”当作
  判据。一旦把 `what()` 改回内联定义，边界类型的定义就会重新出现在可执行文件里，`catch` 也会退化为
  不匹配；
- 代价：`CancelledError` 因此成为多态类型（带有虚析构，不再可平凡拷贝）；其不变量归结为“借用视图、
  无堆成员、拷贝不抛”（`task.hpp` 中的 `static_assert` 正好守着这三点）。

用 `-sv_lib` 加载 `weave` 与示例/测试库（VCS 场景）走的是同一个机制：库中只有一份 RTTI，由动态
链接器共享给各处。

**跨 ABI 的 fatal 报告**：不可恢复路径（见[架构](architecture.md) 的“契约违例为何直接
终止运行”）从不抛异常，因此没有 typeinfo 需要共享。它从 `port::fatal` 出去，而 `port::fatal`
与后端相关，所以实现落在后端 DSO 里：SVDPI 调用 `weave_sv_fatal_`（`export "DPI-C"` 声明在
`sv/weave_dpi.svh`，定义在 `sv/weave_fatal.svh`，内部 `$fatal(1, …)`；用 function 而非 task，这样
testbench 里同为 function 的辅助例程也能调用它），SystemC 调用 `SC_REPORT_FATAL`。两者都直接终止
进程，使用方一个栈帧都不会退栈——所以使用方没法把契约违例“消化掉”。

公开的 `weave::fatal(why)`——使用方自己判定不可恢复——走的是同一条 `port::fatal` 通道（只是没有
`site` 子句），所以两个后端都可用，可移植的测试不必为它写后端的 `$fatal` / `SC_REPORT_FATAL`。

**异常绝不跨 import 边界。** 上面共享 RTTI 的做法只保证跨 DSO 的 `catch` 能匹配，并不让“穿出去”
变得合法。SVDPI 的边界就是使用方的 `import "DPI-C"`：只要这个 import 的栈帧还在栈上，抛出的
`CancelledError`（或 `TimeoutError`、或使用方自己的任何异常）就会从里面穿出去——IEEE 1800 §35.9.2
不允许这样，VCS 2018.09 会以 `Error-[DPI-UED] Uncaught C++ Exception detected` 结束运行。仿真器
栈帧之下的 weave 阻塞点正是这种情况（见[架构](architecture.md) 的“weave 管不到的挂起”），
所以那里的取消落不了地。后端也接不住：`port::wait` 是正常返回的（`status = 2`），抛出发生在它上面
一层。这个保证落在使用方身上——在 import 内部接住并正常返回，或者干脆别让阻塞点出现在 import 里。
