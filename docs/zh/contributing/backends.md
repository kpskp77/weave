# 新增后端

每个后端都实现一次端口契约（见[架构](../architecture.md#端口契约)）。

## 步骤

1. 在 `src/core/config.hpp` 中加入一个宏（包括互斥检查与默认逻辑）。
2. 创建 `src/backend/<name>.cpp`，整个文件用 `#if defined(WEAVE_BACKEND_<NAME>)` 保护，实现
   6 个 `weave::port` 原语、计时与身份查询/写入（`ticks_per_sec` / `now_ticks` / `owner_task` /
   `set_owner_task`），再加一个自选的引导入口（参考 svdpi.cpp / systemc.cpp）。
3. xmake 映射：给 `--backend` 选项加一个取值，在目标内比较 `get_config` 来定义宏与依赖。
4. 回归：`just test-all` 必须全绿（新增自检目标请命名为 `weave_smoke_*`，并在 justfile 的
   `test-sc` 或 `test-vcs` 配方里登记；`test-all` 只负责把它们串起来）。

core 不动：一个后端就是一个宏保护的文件，加一个引导入口。改动如果伸进了 `src/core/` 或公共
头，说明端口契约少了一种挂起形态。那是契约变更，不是后端变更。

## 跨 DPI 边界的任务身份

`port::owner_task()` 要回答的是“这个**进程**正在执行哪个任务体，没有则 0”。这块状态住不进
`src/core`：它按仿真进程存活，而 C++ 全局变量整个进程只有一份。跨语言回调时，两者并不等同。
另一个任务正冻结在某个 export 窗口里，testbench（或 harness）这时回调进 C++，栈属于**调用方**；
“最内层的 `weave_task_main_` 帧”于是回答的是错误的问题。能分辨这两方的只有后端。

- SVDPI：`sv/weave_task.svh` 里的 `int p_owner_ [process]`。读它走 `weave_sv_current_task_()`，
  必须是 `function automatic`，因为 `process::self()` 在静态函数上下文里非法；写它走
  `weave_sv_set_owner_()`，写 0 即删除条目，表因此保持有界：`weave_task_main_` 在任务体返回时
  清空。
- SystemC：同一张表，键换成进程对象：`std::unordered_map<const sc_core::sc_object*, int> g_owner`，
  经 `sc_get_current_process_handle().get_process_object()` 读取。不在任何进程里时 `valid()` 为
  假，也就是 `sc_main` 里，正好是无主那一格。键取进程而不是单个 int，普通 `SC_THREAD` 才安全：
  这种线程完全可能在某个任务体冻结时调进 weave，它必须读到**没有**身份，而不是那个任务的身份。
  换成标量加 `port::wait` 内的保存/恢复，只能隔离“通过端口挂起”的协程，冻结任务的旧值照样留给
  后来者。
- 无主等待：`port::wait` 接受 `abort_id < 0`（没有取消一路），只留给可能在没有任务上下文时
  运行的叶子等待和同步类组合等待：`sleep`、`Event`/`Pulse`/`sv::Edge` 等待、`gather`，以及建在
  `Event` 之上的 `Lock`/`Semaphore`/`Barrier`/`Queue`/`Condition`。SystemC 构造等待时不带 abort
  一路；SV 的 `weave_sv_wait_` 本来就认 `abort_id < 0`，包自己的 `weave_edge::wait_edge` 用的
  就是这种形式。任务生命周期类组合等待（`Task::await`、`wait_for`、`timeout`、`wait`、
  `as_completed::next`、`TaskGroup::wait`）仍然拒绝无主调用方，但走 `detail::fatal_report`，不走
  异常：它们要调用方的 `TaskRecord`，而抛异常会穿过 DPI export 退栈。
- 消费侧（SVDPI）：DPI 作用域由后端负责。每次挂起、以及每次向后端查询 `current_task()`，
  都会回调进包；引擎解析这次回调，看的是**调用进程**的 DPI 作用域。消费者的 testbench 进程
  只 import 自己的 package，通常不是 `weave_pkg`。没有这层处理时，第一次这样的回调就让
  VCS 2018.09 以 `Error-[DPI-DXFNF] … 'weave_sv_current_task_' … is not defined or visible`
  中止整场仿真（shuttle 正是撞上了这个）。让每个嵌入 weave 的库各自记住并恢复 weave 的作用域，
  等于把后端细节泄漏给每一个消费者，所以 `src/backend/svdpi.cpp` 给**每一个** import 套上作用域
  守卫：缓存 `svGetScopeFromName(WEAVE_SV_PACKAGE)` 的结果，调用期间切过去，返回时恢复调用方原来
  的作用域；消费者自己的 export 仍然要它自己的作用域。消费者因此不必自带 `svSetScope`。这个宏
  默认是 `"weave_pkg"`，可用 `-DWEAVE_SV_PACKAGE=` 覆盖，只有 C++ 这一侧需要它。
