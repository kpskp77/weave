# 新增后端

后端就是端口契约的一次实现（见[架构](../architecture.md#端口契约)）。

## 步骤

1. 在 `src/core/config.hpp` 中加入一个宏（包括互斥检查与默认逻辑）。
2. 创建 `src/backend/<name>.cpp`，整个文件用 `#if defined(WEAVE_BACKEND_<NAME>)` 保护，实现
   6 个 `weave::port` 原语、计时与身份查询/写入（`ticks_per_sec` / `now_ticks` / `owner_task` /
   `set_owner_task`），外加一个自选的 bootstrap 入口点（参考 svdpi.cpp / systemc.cpp）。
3. xmake 映射：给 `--backend` 选项加一个取值，在目标内比较 `get_config` 来定义宏与依赖。
4. 回归：`just test-all` 必须全绿（新增自检目标请命名为 `weave_smoke_*`，并加入 justfile 的
   `test-all` 配方）。

core 不动：一个后端就是一个宏保护的文件加一个 bootstrap 入口点。如果改动伸进了 `src/core/` 或公共
头，说明端口契约缺一种挂起形态——那是契约变更，不是后端变更。

## 跨 DPI 边界的任务身份

`port::owner_task()`——“这个**进程**正在执行哪个任务 body，没有则 0”——是唯一无法放在
`src/core` 里的状态：它按仿真进程存活，而 C++ 全局变量是整进程唯一的。跨语言回调时两者并不等同：
当 testbench（或 harness）在另一个任务冻结于某个导出窗口期间回调进 C++ 时，C++ 栈属于**调用方**，于是
“最内层的 `weave_task_main_` 帧”回答的是错误的问题，只有后端能把两者区分开。

- SVDPI：`sv/weave_task.svh` 中的 `int p_owner_ [process]`，经 `weave_sv_current_task_()` 读（必须是
  `function automatic`——`process::self()` 在静态函数上下文里非法），经 `weave_sv_set_owner_()` 写
  （0 即删除条目，表因此保持有界：`weave_task_main_` 在 body 返回时清空）。
- SystemC：同一张表，键是进程对象——`std::unordered_map<const sc_core::sc_object*, int> g_owner`，
  经 `sc_get_current_process_handle().get_process_object()` 读取（不在任何进程里时 `valid()` 为假，
  即 `sc_main`，正好就是无主那一格）。按进程而不是按一个 int 存，才能让普通 `SC_THREAD` 安全：
  这种线程完全可能在某个任务 body 冻结时调进 weave，它必须读到**没有**身份，而不是那个任务的身份。
  用标量加 `port::wait` 内的保存/恢复，
  只能隔离“通过端口挂起”的协程，并且会把冻结任务的旧值留在那里给后来者读到。
- 无主挂起：`port::wait` 接受 `abort_id < 0`（没有取消一路），只给那些可能跑在任务 body 之外的
  事件类等待使用（`sleep`、`Event`/`Pulse`/`sv::Edge` 等待、`gather`，以及构建在 `Event` 之上的
  `Lock`/`Semaphore`/`Barrier`/`Queue`/`Condition`）。SystemC 构造不带 abort 一路的等待；SV 的
  `weave_sv_wait_` 本来就支持 `abort_id < 0`，包自己的 `weave_edge::wait_edge` 用的也是这种形式。
  任务生命周期操作（`Task::await`、`wait_for`、`timeout`、`wait`、`as_completed::next`、
  `TaskGroup::wait`）仍然拒绝无主调用方，但走的是 `detail::fatal_report` 而不是异常：它们需要调用方
  的 `TaskRecord`，而抛异常会穿过 DPI export 退栈。
- 消费侧（SVDPI）——DPI 作用域由后端自己负责：每次挂起、以及会向后端询问的 `current_task()`，都要
  回调进包，而引擎是按**调用进程**的 DPI 作用域解析这次回调的。消费者的 testbench 进程只 import 自己的
  package（通常不是 `weave_pkg`），所以没有这层处理时，第一次这样的回调就会让 VCS 2018.09 以
  `Error-[DPI-DXFNF] … 'weave_sv_current_task_' … is not defined or visible` 中止整场仿真
  （shuttle 正是撞上了这个）。若让每个嵌入 weave 的库自己记住并恢复 weave 的作用域，就是把后端细节
  泄漏给每个消费者，因此 `src/backend/svdpi.cpp` 给**每一个** import 套上作用域守卫：它缓存
  `svGetScopeFromName(WEAVE_SV_PACKAGE)` 的结果，调用期间切过去，返回时恢复调用方原来的作用域
  （消费者自己的 export 仍然需要它）。消费者因此不再需要任何 `svSetScope`。这个宏默认是
  `"weave_pkg"`，可用 `-DWEAVE_SV_PACKAGE=` 覆盖；只有 C++ 这一侧需要它。
