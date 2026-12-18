# Weave 架构

改动必须守住的不变量，清单在 [AGENTS.md](https://github.com/kpskp77/weave/blob/main/AGENTS.md)。

## 核心与后端分离

Weave 分两层，中间隔着一份稳定的端口契约：

```
C++ 测试逻辑 (WEAVE_TEST)
        │  公共 API (include/weave/)
        ▼
核心状态管理 (src/core/) ── task/event/sync/time/registry + locks/queue/semaphore/barrier
        │  唯一依赖：port.hpp（7 个原语 + 不挂起的 now_ticks / owner_task 查询
        │  + set_owner_task 身份写入 + weave_task_main_ 派发入口）
        ▼
后端适配器 (src/backend/) ── svdpi.cpp（默认）/ systemc.cpp
        │
        ▼
仿真内核（VCS/IES 自动驱动，SystemC 本地运行；其他 DPI 仿真器只需满足同一契约，
           Xcelium 尚未验证）
```

- 核心层**只能**依赖 `src/core/port.hpp` 声明的原语，绝不能直接引用 DPI、SystemC 或线程 API。
- 新增后端时，实现端口契约并提供一个引导入口即可，核心代码不必改动。
- 后端选择只有一处开关，即 `src/core/config.hpp` 里的编译期宏。这些宏互斥，默认选中 SVDPI。公共头文件从不对它分支，所以它只是库构建的内部细节。xmake 的 `--backend=` 只负责挑宏，并顺带决定链接哪个包。

## 端口契约

`src/core/port.hpp` 的文件头注释完整说明了契约，下面概括成五条保证。

1. **进程模型**：`spawn(id)` 创建仿真进程，执行 `weave_task_main_(id)`。子进程要等父进程走到下一个阻塞点或结束之后才开始运行，这等同于 asyncio `create_task` 的“已调度，但不立即执行”。
2. **同一时刻只有一个活跃进程**：任意时刻至多一个进程执行 C++ 状态维护代码，而且它不会被打断。任务体会一路跑到下一个阻塞点，中途没有别人插进来。因此，任务体在两个阻塞点之间完成的改动对其他任务都是原子的，包括修改注册表、把等待者从队列里摘掉、把锁交给队首和清除标志。这些操作都不需要 `std::mutex`、`std::atomic`、自旋锁或 `std::thread`。这些机制在仿真器内部、跨 DPI 调用时本来也没有意义。由此还能得出一条发布规则：**状态要活过阻塞点，就必须在进入 `port::wait` 之前写成一致，并对其他进程可见**。从进入阻塞点那一刻起，别的进程就可能读取或修改它。执行中任务的身份由后端按仿真进程保存，具体见[新增后端](contributing/backends.md)。
3. **一次性事件**：提供 `create/trigger/destroy` 三个操作。`trigger` 绝不能指向已经销毁的 id。
4. **唯一的阻塞点** `wait(ev, timeout, abort, status)`。事件、超时和取消三条通道同时竞争。同一时间片发生冲突时，**取消通道胜出**。`ev_id < 0` 关闭事件通道，`timeout_ticks < 0` 关闭超时通道，`abort_id < 0` 关闭取消通道，此时 status 绝不报 2。无主等待采用的就是这种形式。三条通道全部关闭的等待会被拒绝。
5. **致命终止**：`fatal(msg)` 通过后端自己的失败通道报告不可恢复的违例，并且永不返回。它是整次运行中最后一次 port 调用。

## 关键设计决策

### 为什么不用 C++20 协程

用户代码在仿真器进程里运行，挂起和恢复都由仿真内核调度。SV 进程或 SystemC 的 SC_THREAD 一挂起，整个 C++ 调用栈就冻住了。改用协程等于自己再写一套调度器，而这套调度器必然会和仿真的时间模型、事件模型打架。更贴合仿真内核的形态是阻塞式 API，把挂起交给后端进程承载。

### 为什么取消是协作式的

`cancel()` 只做三件事，分别是置位取消标志、记下 msg、触发私有的 abort 事件。真正的 `CancelledError` 要等到阻塞点才注入。禁止对任务进程调用 SV 的 `disable` 或 `process::kill()`。这是因为在任意一点杀掉进程会从中间截断 C++ 调用栈。RAII 展开不了，资源随之泄漏，内部状态也会被破坏。后端里唯一一处 `disable fork` 属于定时器服务，见 `sv/weave_timer.svh`。它只 disable 本服务自己的几条分支，碰不到别的等待者的栈帧。这是写进文档的例外，不是漏洞。

这种事和 asyncio 的协作式取消是一回事。取消在 await 点抛出 `CancelledError`，任务体可以接住，也可以不理。任务体接住后清理干净并正常返回，终态就是 DONE。取消只是请求，不等于处决。即使请求一直没送到任务体，结果也照样算数：如果任务体正常结束时取消标志仍然置着，说明取消之后它再没碰到 weave 内阻塞点，也就是下文说的“weave 外阻塞”，派发入口会把终态记成 CANCELLED，不会记成 DONE。这对应 asyncio 的 `StopIteration` 分支，即 “Task is cancelled right before coro stops”，协程的返回值直接丢掉。任务体自己抛了异常时，异常优先，终态记 FAILED。

`cancel(msg)` 与 asyncio 3.9+ 的 `Task.cancel(msg)` 对齐。msg 记在任务的状态里。weave 内阻塞点注入的 `CancelledError`，以及之后 `await` / `gather` 重抛的地方，带的都是同一个 msg。组合子级联取消兄弟任务时传空 msg，因为 msg 属于发起取消的那一方。

取消异常的类型层次也照搬 asyncio。`CancelledError` **刻意不继承 `std::exception`**，对应 Python 3.8+ 中它是 `BaseException`。这样，惯用的 `catch (const std::exception&)` 兜底就吞不掉取消。取消一旦被吞掉，任务会错误地以 DONE 收场，gather、TaskGroup 和 wait_for 对 CANCELLED 终态的判定也全部失效。反过来，`TimeoutError` **确实继承 `std::exception`**，对应 asyncio 中它是普通的 `Exception`。超时属于正常失败，通用的日志和兜底代码理应能处理它。

任务从不被抢占，所以任务体在两个阻塞点之间本来就是原子的。一次复合操作只可能在自己的阻塞点被拆开。有时一段事务必须扛住外层的超时，比如一段激励事务，采样那一拍绝不能和驱动那一拍拆散。遇到这种情况，weave 有意不提供“原子区段”，也不让取消在段内延迟。asyncio 里没有这样的原语。延迟取消也会让 `wait_for` 只能尽力遵守截止时间：取消请求虽然按时发出，却要等事务段退出才注入，甚至永远注不进去。`TaskGroup` 收尾时也可能一直等一个不断推迟取消的子任务。

要支持这种事务，写法必须显式。把事务段放进自己的子任务，外面再套一层 `shield()`。这样边界就是一个看得见的子任务，不再是一种隐式模式。隐式模式下，每个组合子都得回答“和它怎么交互”。至于“这一段比取消它的一方活得更久”，由写代码的人自己声明，core 不去推断。

### 失败传播：谁取消谁，谁等谁结束

各组合子遵循 asyncio 的默认规则，不隐式取消兄弟任务。每一种写法都保证没有子任务能比捕获它的栈帧活得更久。

- **`gather` 只上报，不接管。** 它看到第一个失败就重抛，兄弟任务照旧运行。取消兄弟是 `TaskGroup` 的事，不归 `gather`。只有 `gather` 自己在阻塞点被取消时，它才级联取消兄弟。此时调用方正在退栈，不管的话，子任务就会拖着一个已经死掉的栈帧继续活着。
- **`wait_for` 超时不会抛出去就完事。** 超时腿先胜出，接着取消子任务，**等它落地**，然后才让 `TimeoutError` 离开这次调用。因此调用方的下一句绝不会在子任务还在运行时执行。这次内部取消带着标明来源的 msg，即 `"wait_for timeout"`。这是 asyncio 3.12+ 的约定，用来区分内部超时和外部取消。
- **被取消的等待者不会把子任务丢在运行中。** 如果是 `wait_for` 的*调用方*在阻塞点被取消，就先级联取消被等的任务，等它落地，再重抛原来的 `CancelledError`。原来的 msg 原样保留，级联那一路不带 msg，因为 msg 属于发起取消的一方。`timeout(body, limit)` 就是这一对组合，它把 `body` 包成一个新任务，与 `wait_for` 共用一份实现，所以超时和调用方被取消不可能给出两种行为。
- **`TaskGroup` 是结构化并发的那一半，默认行为正好相反。** 第一个 *FAILED* 的子任务会取消还没结束的兄弟，CANCELLED 不算失败。所有失败都会汇总进 `ExceptionGroup`，包括收尾途中才落地的那些。`wait()` 要等每个子任务都落地才抛出。它自己的等待者被取消不算失败：子任务照样收掉，向外传播的是调用方的 `CancelledError`，msg 一并保留。

“等它落地”看的是子任务真的停下来，与超时无关。因此，卡在 weave 外阻塞里的子任务会把 `wait_for` / `TaskGroup::wait()` 拖过截止时间。这个代价为什么可以接受，下一节再说。

### weave 外阻塞与无主等待

weave 只认一个阻塞点，即 `backend_wait` → `port::wait`。下面几个词按[概念](concepts.md#等待类型与挂起位置的界定)里的定义使用。任务等待图之外有两种情形，其中只有一种对 weave 不可见。

- **weave 外阻塞**指任务体卡在 weave 不负责的东西上。比如经另一个 `export "DPI-C"` 进入 SV 里等待、在使用方的 import 里写 `#delay`、调用阻塞的第三方库或 HLS。任务体确实没在运行，但 `TaskRecord::state` 还是 `RUNNING`，`wait_ev` 还是 -1，`debug::snapshot()` 里也没有等待节点。这不是记录撒谎，只是 weave 看不见这次等待。
- **无主等待**指调用进程根本没有运行任务体。这种情况包括经库导出函数发起 weave 等待的 testbench 进程、`sc_main`、不是任务的 `SC_THREAD`，以及 done 回调。它仍属于 weave 内阻塞，走到了 `backend_wait`，记在 `ownerless_waiters` 里。它只是没有 `TaskRecord`，没有取消通道，也没有取消对象。

**weave 外阻塞会带来什么代价。** 取消只能在 weave 内阻塞点送达。对一个正阻塞在 weave 外的任务调用 `cancel()`，这次调用只能把标志置上。要等任务体返回并走到下一个 weave 内阻塞点，取消才真正生效。如果任务体返回后再也没碰到 weave 内阻塞点，取消就一次都没送到，终态依然是 CANCELLED。派发入口发现任务体正常结束而标志还置着，会把这次取消兑现成 CANCELLED，对应 asyncio 的 `StopIteration` 分支，协程的返回值直接丢掉。任务体自己抛了异常时，异常优先，终态记 FAILED。这样，记录至少不会把一次已经请求过的取消写成干净收场。

标志换不来及时性。任务体照旧要自己跑完才放手，挂在它上面的 `wait_for` / `TaskGroup::wait()` 落地腿也要等那么久。想缩短这段延迟只能抢占式杀进程，而本设计禁止这条路，见“为什么取消是协作式的”。

还要说清楚，受挤压的是*落地*这个承诺，不是超时。前提是这次 weave 外阻塞仍让仿真器继续运行。`wait_for(t, d)` 会如实走到 `d`，发出取消，再等 `t` 落地，这第二程不受 `d` 约束。`TaskGroup::wait()` 取消兄弟之后也这样收尾，返回时间不会早于它们落地。被取消的 `gather` 是另一种形状，它只级联取消，随后立刻上抛，子任务继续运行，所以不会被 weave 外阻塞拖住。如果 weave 外阻塞把内核冻住，比如阻塞了 OS 线程，整个仿真都不会前进。截止时间到不了，取消也发不出去，只能等它返回后恢复。所以要避开的是对可能阻塞在 weave 外的任务使用 `wait_for` / `TaskGroup::wait()`。超时的含义还在，`d` 仍是发出取消的时刻，只是返回不会早于 weave 外阻塞结束。

**这同样是 asyncio 的处境，不是 weave 独有的缺口。** asyncio 也只在协程挂起的地方送达取消，所以两种情形它都有。协程里跑同步阻塞代码，比如 `time.sleep`、阻塞的 socket 读或 C 扩展，会把事件循环整个卡死。此时 `cancel()` 连发都发不出去，它自己的超时也不会到点。`run_in_executor` / `to_thread` 就是 asyncio 自己给出的代理写法，也正是下面要推荐的那一套：等待的一方立刻被放出来，线程照旧运行，因为 asyncio 同样没有合法手段停下它。真正的差别出现在 weave 外阻塞仍让仿真器继续运行时，比如 SV 等待或 import 里的 `#delay`。这时 weave 的期限腿由仿真内核驱动，`wait_for` 照样走到 `d`，发出取消，再等任务落地，而任务体还在 weave 外挂着。卡死的 asyncio 事件循环连触发超时的机会都没有。两种情形里，weave 都多给了一点可见性：任务显示为 RUNNING 且没有等待节点，无主等待也会单独列出，不会悄悄变成一个不再调度的循环。

**符合契约的做法是等代理任务。** `shield` 为外部工作提供一层可取消的代理。所有调用方，包括各个组合子，等的都是这个代理任务，而代理的任务体只有一句 `inner.await()`。这是一次三条通道齐全的 weave 等待。`wait_for` 因此能在 `d` 准时触发，`TaskGroup` / `gather` 的收尾也能立刻返回，外部工作本身在底下照旧运行。留在契约之外的只剩这项工作自己，它的副作用、资源生命周期和及时性由调用方负责。这是故意的：weave 中断不了它，就不该装作能。

如果阻塞本身可以改造，有两条更省事的路可以选。

- **把通知改成等待。** 让 SV 侧 fire 一个共享的 `weave_edge`，即调用 `weave_edge::fire()`，不要回调一个会阻塞的导出函数。C++ 侧改成等 `sv::Edge::wait()` 或等 `Event::wait()`。这样等待本身就在 weave 里，取消和超时直接生效，连代理都不需要。
- **在块与块之间协作式轮询。** 如果任务体能拆成若干步，就在每步之间调一次 `sleep(0_fs)`。这次调用经过阻塞点，已置位的取消会在这里注入，任务体按普通异常展开退出。代价是每块多一次调度。两种写法的终态都是 CANCELLED，标志一直置到返回也照样兑现，见“为什么取消是协作式的”。分块真正换来的是**停在边界上**，不必等整段跑完。收尾要等多久也由它决定，所以块的大小就是你承诺的响应粒度。

**无主等待**是同一个问题的另一半。`backend_wait` 按“这个操作要从身份里拿什么”来区分。不需要调用方记录的等待就不给身份，包括 `sleep`、`wait_until`、`Event::wait`、`Pulse::wait`、`sv::Edge::wait`、`gather`，以及建在 `Event` 之上的原语，即 `Lock`、`Semaphore`、`Barrier`、`Queue`、`Condition`。这种等待退化成一次普通的后端等待，没有取消通道。它照样看得见。因为它不属于任何任务，所以会进入快照自己的无主列表（`debug::snapshot().ownerless_waiters`，`debug::dump` 会打印），不占任务节点，core 也不会替它编一个身份。终止报告会写出原语名和这段等待的时长。它唯一丢掉的是取消，而无主站点上本来就谈不上取消，因为手上根本没有 `Task` 句柄，取消无从发起。原语的超时形式（`Event::wait(duration)`、`Pulse::wait(duration)`、`sv::Edge::wait(duration)`）不要身份也能给等待设上限。

任务生命周期类组合等待包括 `Task::await`、`wait_for`、`timeout`、`wait`、`as_completed::next` 和 `TaskGroup::wait`。它们需要调用方的 `TaskRecord` 来登记、观察任务或等它落地，所以对无主调用方一律**直接终止运行**。在这种站点上抛异常，要么经使用方自己的 DPI export 退栈，这是未定义行为；要么被人接住，最后照样打印通过标记。done 回调运行时没有任务上下文，`weave_task_main_` 调用它们之前先把身份写成 0，同一条界线在这里也适用：叶子等待和同步类组合等待允许，任务生命周期类组合等待终止运行。身份本身由后端按仿真进程保存，见下文“死锁诊断”里的“相关的一致性规则”。正因如此，非任务的 `SC_THREAD` 才能在一个任务挂起期间回调进 weave，看到的是 `current_task() == nullopt`，而不是那个挂起任务的名字。

**仿真器栈帧之下的 weave 内阻塞点**是第三种情况，和前两种不同。它的问题不是迟到，而是直接毁掉整次运行。任务体调用一个 `export "DPI-C"`，在里面又经 `import "DPI-C"` 回到 C++，就可能带着使用方的 SV 栈帧停在一个真正的 weave 等待上。这个等待是有主的：状态已经是 `WAITING`，`wait_ev` 已发布，取消通道也挂上了。因此 `cancel()` 会触发 abort 事件，SV 进程在同一个时间片被唤醒，`weave_sv_wait_` 算出 `status = 2` 并返回。接下来要抛的 `CancelledError` 却出不去了。`backend_wait` 在回收守卫之后立刻抛异常，而它上面是 import 的 C++ 栈帧，再往上就是 DPI 边界。DPI 没有异常协议。IEEE 1800 §35.9.2 禁止 C++ 异常离开 imported subroutine，VCS 2018.09 会这样结束运行：

```
terminate called after throwing an instance of 'weave::CancelledError'
Error-[DPI-UED] Uncaught C++ Exception detected
C++ exceptions shall not propagate out of any imported subroutine.
```

没有任何 `TaskRecord` 会走到 CANCELLED。抛出死在边界上，落地还没发生，所以对这个任务 `await()` 永远不返回，import 之后的 SV 代码一行也不会执行。`wait_for` / `timeout` 抛出的 `TimeoutError` 撞的是同一堵墙。使用方自己在 import 里抛的任何异常也一样。

因此约束落在使用方身上：**异常绝不能离开 import。** 满足它的写法有两种。第一种是干脆不让 weave 内阻塞点出现在 import 里，可以采用上面那两条建议，即 fire 一个 edge / `Event`，或者只在纯 C++ 栈帧之间用 `sleep(0_fs)` 分块。第二种是在 import 自己的边界上接住、正常返回，再让 SV 侧自己退出。这样 SV 看到的是一次取消状态，不是异常。这个异常 weave 替使用方接不住。要拦住退栈，只能靠使用方自己的栈帧；要回到 SV 栈帧，只能靠 SV 代码。

诊断上有一个必须承认的局限。任务被取消之后仍卡在 weave 外阻塞里时，它和一个正在计算的任务分不出来，两者都是 `RUNNING`，也都没有等待节点。公共 API 里没有任何东西能把它们分开。`cancelled()` 要等任务体结束才有答案，而那时标志已置位，终态就是 CANCELLED，见“weave 外阻塞与无主等待”。

### 死锁诊断：只诊断 core 看得见的边

内部状态确实看得见的等待环会**直接终止运行**，不抛异常。这样的环有三处。`Task::await()` 等待自己，判断方式是拿正在执行的任务 id 和句柄 id 比一下；在组内某个子任务里调用 `TaskGroup::wait()`，而组要等所有子任务结束，包括调用者自己；任务在自身的任务体里对自己调用 `shield()`，而代理要等它的调用方。三处都走 `detail::fatal_report` → `port::fatal`，先打诊断，再 dump 等待图，见下文“契约违例为何直接终止运行”。这三处检查都只比较 core 已有的数据，开销可以忽略。`TaskGroup` 的检查放在关闭任务组之前，`shield` 的检查放在创建代理任务之前。

刻意**不**诊断的是经过 `Event` 的环。API 层面根本表达不出“谁会 set 我正在等的事件”，因为 `Event` 是值对象，谁都可以调 `set()`。core 硬要建这张图，只能靠猜。这类挂死只能勘察，无法证明。`debug::snapshot()`（include/weave/debug.hpp）导出等待图。唯一的阻塞点会记下 `TaskRecord::wait_ev` 和 `wait_since`，所以快照能指出谁阻塞在哪个后端事件上，以及按仿真时间算阻塞了多久。`wait_ev` 由守卫回收，取消抛出时不会留下过期的等待者，`wait_since` 不清。`debug::dump()` 把图打印出来，由人或失败的测试来判断。同样的限制也适用于互相 `Task::await` 的环，例如 `a` 等 `b`、`b` 等 `a`，也适用于经另一个任务的 `shield` 绕出来的环，例如 `a` 屏蔽 `b`，而 `b` 在等 `a`。这些边没有任何地方记录，core 只看得到终态事件。

相关的一致性规则如下。执行中任务的身份由**后端按仿真进程**保存，对应 `port::owner_task`，不是核心里的全局变量。所以一个在自己进程里挂起的任务，干扰不到“从仿真代码回调进 C++ 的那个进程”的身份。过去 testbench 调用库的导出函数、同时另一个任务正处于冻结状态时，它看到的是最后挂起的那个任务。派发入口在任务自己新创建的仿真进程里为任务体写入身份，调用 `port::set_owner_task`，并在 done 回调运行前清空。因此 `current_task()` 的含义就是此刻正在执行的任务，任务上下文之外返回 `nullopt`。叶子等待和同步类组合等待（`sleep`、`wait_until`、`Event` / `Pulse` / `sv::Edge` 等待、`gather`、`Lock`、`Semaphore`、`Barrier`、`Queue`、`Condition`）允许完全没有身份地运行。它们会退化成一次普通后端等待，没有取消通道，在快照里记入无主列表，不进入任务等待图。上文列出的任务生命周期类组合等待在这里终止运行。

### 契约违例为何直接终止运行

有些违例不是某次运行失败，而是运行的前提就不成立。这类问题 core 不能指望调用方配合。异常总是能被捕获，一旦被吞掉，运行就只剩下挂死的结局。没有 `TaskRecord` 进入 FAILED，`root_status()` 保持 0，于是照样打出 `WEAVE TEST PASSED`。无主站点更糟。调用方可能是使用方自己的 `export "DPI-C"` 回调进来的进程，经仿真器退栈进入那个 export 是未定义行为，weave 拦不住。类型层次在这里也没用，`catch (...)` 总是写得出来。

所以 port 还有一个 `port::fatal`，它是运行结束前的最后一次 port 调用。`detail::fatal_report`（src/core/task.cpp）先拼好诊断，再以 `critical` 级别写进 simlog。致命诊断报的是仿真状态本身，理应和其余 trace 走同一个流、带同一个仿真时间戳，`WEAVE_SITE` 负责提供 `file:line`：

```
[           0 ps][weave.debug][critical] weave: fatal: a task cannot await itself (site src/core/task.cpp:222, task 2 'worker')
```

这样诊断才进得了仿真器自己的记录。SVDPI 的 sink 走 `vpi_printf`，所以 `simv -l run.log` 里能看到；使用方的文件 sink 也能看到。直接写 `stderr` 的话，两边都不会有。接着 `debug::dump("fatal")` 打印等待图，`detail::flush_trace()` 刷新 sink，最后调用 `port::fatal`。各后端把它映射到自己的失败通道：SVDPI 调 `sv/weave_fatal.svh` 里的 `weave_sv_fatal_`，即 `$fatal(1, …)`，走既有的 DPI scope guard；SystemC 报 `SC_REPORT_FATAL("weave", …)`。第二条通道会把同一行诊断再带一遍，所以就算 `SIMLOG_LEVEL` 把所有 weave sink 都静音，诊断依然在。两条路都不会让一次运行被误当成通过。全程不展开栈，仿真以非零状态结束。以这种方式结束的运行由 `tests/expect_fatal.sh` 和 `tests/run-eda.sh --expect-fatal` 按**反向**预期判定：诊断行必须出现，通过标记必须不出现。

致命站点包括三个可诊断的等待环，即 `Task::await()` 等待自己、组内子任务里的 `TaskGroup::wait()`、任务体里对自己调用 `shield()`。此外还有没有任务上下文时发起的任务生命周期类组合等待，以及一处防御性检查，针对仍带着终态身份的阻塞点。派发入口在 done 回调之前清空身份，所以回调里的叶子等待和同步类组合等待属于普通无主等待；在那里发起任务生命周期类组合等待则会终止运行。其余误用调用方都能恢复，比如 `Lock` / `Semaphore` 协议错误、`as_completed` / `TaskGroup` 误用和无效任务句柄。它们都在改动任何状态之前抛出，仍然是普通的 `std::logic_error`。

整条管线只用一个原语，`detail::fatal_report(site, what)`（src/core/task.cpp）就是全部实现。`site` 说明这是谁的判断。core 的前提被破坏时传 `WEAVE_SITE`；公开的 `weave::fatal(why)`（include/weave/debug.hpp）传 `nullptr`，措辞由调用方自己给。给两条路径各包一层转发函数，除了多一个名字之外毫无收益，因为两者的差别只有这一个参数。何况使用方的判断不等于 weave 的前提被破坏了，不该套用 core 的措辞，省掉 `site` 子句就够了。之所以需要这个入口，是因为别的办法都有调用方修不好的毛病。`throw` 会被调用点之上的 `catch` 接住，组合子里也一样，于是又回到上面那种静默通过。`std::abort()` 不刷 simlog，也进不了仿真器自己的记录。`$fatal` / `SC_REPORT_FATAL` 与后端绑定，想可移植地中止的测试不加 `#ifdef` 就用不了。诊断行仍带同一个 `weave: fatal:` 标记，所以一条 grep 规则（`tests/expect_fatal.sh`）同时管两条路径。调用方的文字会被截断后写进固定的报告缓冲区，去往内核的路上不做任何分配。调用方这条路径同样按 core 站点那套反向预期判定，诊断行必须带调用方的措辞与身份，通过标记必须不出现，退出码非零。

### 为什么 Event 是边沿触发而不是水平触发

`set()` 会给当时的等待者取快照，再逐个触发各自的一次性唤醒事件。只要进了快照，就一定会被放行，哪怕紧接着发生 `clear()`。进入时照样会检查标志，`wait()` 在一个已置位的事件上直接返回，不挂起。纯边沿的只是入队*之后*那一次判断。曾考虑过、后来否掉的做法是记住 `set()` 发生过，等待者恢复后再查一次标志。但 set 和 clear 落在同一个调度步时，这样会丢唤醒：等待者恢复，读到 `false`，又睡回去。asyncio.Event 的解法一样，它在 `set()` 时直接给当时 `_waiters` 里的那些 future 设结果。所以快照这个做法是从 asyncio 借来的，不是 Weave 独创；真正属于 Weave 的只有它的代价。

这个代价躲不掉。每个等待者都阻塞在自己那个一次性后端事件 id 上，所以**成功和取消这两条返回路径**都要先把事件从等待队列里摘掉，再销毁这个 id。否则后面的 `set()` 会触发一个已经销毁的 id。这个顺序就是那条不变量，由一个 `detail::scope_exit` 保证，具体顺序写在 lambda 里。每个代码点的理由都留在 `src/core/event.cpp` 的文件头注释里。

取消一个排队中的等待时，只摘除并销毁它自己的唤醒 id。同一个 `Event` 或 `Pulse` 上其余等待者仍留在队列里，下一次 `set()` / `fire()` 照样释放它们。这来自每个等待者各自的唤醒 id，并不是这些原语独有的取消特性。任务里的每个 weave 等待都带着自己的私有 abort 通道，所以取消 `sv::Edge` 上的一个 C++ 等待者同样只影响它自己。只有 SystemVerilog 侧的等待没有取消通道。

这段清理交给 `detail::on_scope_exit` 这类守卫。守卫的析构函数既不抛异常也不挂起。会挂起的守卫等于把清理变成第二个阻塞点，也就是退栈过程中第二个能被取消的地方。守卫覆盖到哪一步，取决于 `CancelledError` 会不会逃出这个栈帧。`Event::wait()` / `Pulse::wait()` 把异常抛出函数，所以解链和销毁这一对放在同一个守卫里。`src/core/sync.cpp` 里的 asyncio.wait 组合子以及 `AsCompleted::next` 多一个 `waiting` 标志，必须先清掉再销毁，因此它的守卫把两件事一起管。`TaskGroup::wait()` 就地捕获取消，等子任务全部结束才重抛，其间没有东西能逃出去，于是只给销毁这一步加守卫。

**`Pulse` 是同一套机制的纯边沿版本。** 它的唤醒事件记账一模一样，只是不留标志。它存在的理由就是 SystemVerilog 的 `-> ev` 天生是这个语义。硬塞进带粘住标志的 `Event` 会产生悄无声息的误触发：一个在 pulse 之后才开始等的等待者，会消费掉一个本不属于它的边沿。`Pulse::generation()` 是留给这类调用方的。它需要知道不在等待的这段时间里有没有边沿溜过，而原语本身没法告诉它。为它缓存一个边沿就成了另一个原语了。两者共有“先解链、再销毁”这条不变量。`src/core/event.cpp` 陈述一次，`Pulse::wait()` 照同样的写法再写一遍。

### 为什么 Lock 在 release() 内部就把锁交接出去

`release()` 在**同一次不挂起的调用**里把锁交给队首等待者，顺序是 FIFO，全程 `held` 保持 true。这样不存在“锁已释放却还没人接管”的窗口，`locked()` 在交接的空隙里也不会短暂变成 false。asyncio 的做法不同，它的交接要等被唤醒的等待者再次被调度才完成。`release()` 先清 `_locked`，再唤醒队首；这两句的先后在不同 CPython 版本里不一样，3.6 先降标志，3.12+ 先唤醒，所以哪种顺序都不能依赖。等待者恢复后才重新把标志置起来。于是锁已经转出，`locked()` 却还会在一段时间里报 `false`。新来者仍然插不了队，因为那个尚未移除的 future 让它的快路径保持关闭。在同一时刻完成交接，这个窗口就直接消失，不必再写进文档里解释。又因为每个排队的等待者都拿着一个一次性 `Event` 当交接信号，锁依然由 `Event` 加唯一的阻塞点构成，后端不需要任何改动。

取消不能让锁凭空消失，这一点与 asyncio 一致。如果取消和交接落在同一个调度步，比如 `release()` 刚把锁交给某个等待者，那个等待者随即被 `cancel()`，后端的取消通道胜出，它在 `acquire()` 里收到的是 `CancelledError` 而不是锁。这时锁必须转给下一位，见 `src/core/locks.cpp` 的 `handoff()`。两者的成因却不同。asyncio 在 `acquire()` 的 `except CancelledError` 分支里重新唤醒队首，是因为它等的 future 可能已经被设定结果。这里的情形来自端口契约第 4 条保证，即取消通道赢下同一时刻的冲突。

### 时间与精度

内部用 int64 飞秒表示时间，1 飞秒等于 10⁻¹⁵ s，与 SV 的最高精度一致。交给后端时按 `ticks_per_sec()` 向上取整，保证“至少睡够这么久”，不会偏短。`now()` 走反方向，向后端要当前 tick 数，对应 `port::now_ticks`，它是端口契约两个不挂起查询之一。core 用同一个 tick 率换算，因此 `wait_until(now() + d)` 与 `sleep(d)` 落在同一个 tick 上。调用 `now()` 不会推进仿真时间，仿真器在两个阻塞点之间本来就不走时间。core 还会把返回值按单调不减钳制，统计空闲区间的调用方不会看到时间倒退。`sleep(0_fs)` 按 0 tick 算，但照样经过唯一的阻塞点。调用方真的挂起，让出一个调度步，仿真时间却不动，等同于 `asyncio.sleep(0)`。零 tick 等待不是绕过端口的空操作。如果 sleep 不挂起就返回，所有只为了让出执行权而写的循环都会失效。

**算术。** `duration` 支持 `+ - * /`，也支持 `k * d`、`d * k`、`d += …` 这类复合赋值，以及 `duration / duration` 得到整数倍。因此时延可以用运行时变量算，例如 `rounds * 100_ns`。这里有三条约束。

1. **溢出绝不静默回绕。** 这与超范围字面量的编译期检查出于同一原则。运行时算术溢出抛 `std::overflow_error`，除零抛 `std::domain_error`。这不是风格问题。int64 飞秒一回绕就变成负 tick，而负 tick 在端口那边表示“没有超时通道”，放过去就是永久阻塞。
2. **有符号量，非正时延按 0 处理。** `d1 - d2` 可以是负的，差值和偏移都是合法值。但交给 `sleep` / `wait_for` 的非正时延一律当 0 tick，等同于 asyncio 的 `delay <= 0`，让出一次；因此 `wait_for` 会立刻超时并取消任务。钳制发生在 `to_ticks()`。它是公共 API 和 SV 转换来的时长进入后端的唯一关口。core 内部传的 `-1` 哨兵不是时长，不会经过它。
3. **只做整数缩放。** 不碰浮点乘除，因为仿真时间必须可复现，浮点比例会在两端引入舍入差异。真需要比例就在整数域里换算，例如 `n * d / 8`。浮点操作数由 `= delete` 的模板在**编译期拒绝**。否则 `d * 1.5` 会经隐式转换到 `int64` 悄悄变成 `d * 1`，与内建类型的行为不同，而且没有任何提示。除以整数时向零截断。
