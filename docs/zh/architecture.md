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
仿真内核（VCS/IES 自动驱动，SystemC 本地运行；其他 DPI 仿真器只需满足同一契约
                    —— Xcelium 尚未验证）
```

- 核心层**只能**依赖 `src/core/port.hpp` 声明的原语，绝不可直接引用 DPI、SystemC 或线程 API。
- 新增后端 = 实现端口契约 + 提供一个引导入口，核心代码零改动。
- 后端选择只有一个开关：`src/core/config.hpp` 里的编译期宏（互斥，默认 SVDPI）。公共头从不对它
  分支，所以它是库构建的内部细节；xmake 的 `--backend=` 只负责挑这个宏，顺带决定链接哪个包。

## 端口契约

`src/core/port.hpp` 的文件头注释把契约写全了。下面概括成五条保证：

1. **进程模型**：`spawn(id)` 创建一个仿真进程，执行 `weave_task_main_(id)`；子进程要等父进程走到
   下一个阻塞点（或结束）才开始跑——等同于 asyncio `create_task` 的“已调度，但不立即执行”。
2. **同一时刻只有一个活跃进程**：任意时刻至多一个进程执行 C++ 状态维护代码，而且它不会被打断——
   任务体一路跑到下一个阻塞点，中途没有别人插进来。因此任务体在两个阻塞点之间做的事，对其他任务
   都是原子的：改注册表、把等待者从队列里摘掉、把锁交给队首、清一个标志，都不需要
   `std::mutex` / `std::atomic` / 自旋锁 / `std::thread`——这些东西在仿真器内部、跨 DPI 时本来
   也没有意义。由此还得出一条发布规则：**状态要活过阻塞点，就必须在进入 `port::wait` 之前写成
   一致，并对其他进程可见**，因为从那一刻起别的进程就可能读它、改它。（执行中任务的身份由后端按
   进程保存，见[新增后端](contributing/backends.md)。）
3. **一次性事件**：`create/trigger/destroy`；`trigger` 绝不能指向一个已销毁的 id。
4. **唯一的阻塞点** `wait(ev, timeout, abort, status)`：事件、超时、取消三路竞争，同一时间片撞车
   时**取消胜出**。`ev_id < 0` 去掉事件通道，`timeout_ticks < 0` 去掉超时通道，`abort_id < 0`
   去掉取消通道（此时 status 绝不报 2）——无主等待用的就是这个形式。三条通道全关的等待会被拒绝。
5. **致命终止**：`fatal(msg)` 经后端自己的失败通道报告不可恢复的违例，且永不返回；它是一次运行里
   最后一次 port 调用。

## 关键设计决策

### 为什么不用 C++20 协程

用户代码跑在仿真器进程里，挂起和恢复都由仿真内核调度：SV process 或 SystemC SC_THREAD 一挂起，
整个 C++ 调用栈就冻住了。改用协程，等于自己再写一套调度器。这套调度器必然跟仿真的时间/事件模型
打架。更贴合的形态是阻塞式 API：挂起交给后端进程承载。

### 为什么取消是协作式的

`cancel()` 只干三件事：置位取消标志、记下 msg、触发私有的 abort 事件。真正的 `CancelledError`
在阻塞点注入。禁止对任务进程用 SV `disable` 或 `process::kill()`：在任意一点杀掉进程，C++ 调用栈
都会从中间断开，RAII 展不开，资源泄漏，内部状态也被破坏。（后端里唯一一处 `disable fork` 属于
定时器服务，见 `sv/weave_timer.svh`：它只 disable 本服务的那几条分支，碰不到别的等待者的栈帧。
这是写进文档的例外，不是漏洞。）

这和 asyncio 的协作式取消是一回事：在 await 点抛 `CancelledError`，可以捕获，也可以不理。任务体
捕获之后清理干净、正常返回，终态就是 DONE——取消是请求，不是处决。请求没送到任务体，也照样算数：
任务体正常结束而取消标志还置着（取消之后它再没碰到 weave 内阻塞点，即下文的“weave 外阻塞”），派发入口就把终态
记成 CANCELLED，而不是 DONE。这对应 asyncio 的 `StopIteration` 分支：“Task is cancelled right
before coro stops”，协程的返回值直接丢掉。任务体自己抛了异常，异常优先，终态记 FAILED。

`cancel(msg)` 与 asyncio 3.9+ 的 `Task.cancel(msg)` 对齐：msg 记在任务的状态里，weave 内阻塞点注入的
`CancelledError`、之后 `await` / `gather` 重抛的地方，带的都是同一个 msg。组合子级联取消兄弟任务
时传空 msg——msg 属于发起取消的那一方。

取消异常的类型层次也照搬 asyncio。`CancelledError` **刻意不继承 `std::exception`**（对应
Python 3.8+ 里它是 `BaseException`），惯用的 `catch (const std::exception&)` 兜底就吞不掉取消。
吞掉的后果是任务错误地以 DONE 收场，gather / TaskGroup / wait_for 对 CANCELLED 终态的判定全部
失效。反过来，`TimeoutError` **确实继承 `std::exception`**（对应 asyncio 里它是普通的
`Exception`）：超时是正常失败，通用的日志和兜底代码理应能处理。

任务从不被抢占，任务体在两个阻塞点之间本来就是原子的，一次复合操作只可能在自己的阻塞点被拆开。
有时一段事务必须扛住外层的超时——比如一段激励事务，采样那一拍绝不能和驱动那一拍拆散。这种情况下
weave 有意不提供“原子区段”，不让取消在段内延迟。asyncio 里没有这样的原语，延迟取消也不是白得的
语义：一次被推迟的取消会把 `wait_for` 的 deadline 降成尽力而为（按时 arm，却要等事务段退出才注入，
甚至永远注不进去），`TaskGroup` 收尾时也可能死等一个一直推迟取消的子任务。

这需要显式支持：把事务段放进自己的子任务，外面套一层 `shield()`。这样边界就是一个看得见的
子任务，而不是一种隐式模式——那种模式里，每个组合子都得回答“和它怎么交互”。“这一段比取消它的
一方活得更久”这句话，由写代码的人自己声明，core 不去推断。

### 失败传播：谁取消谁，谁等谁结束

各组合子遵循 asyncio 的默认规则（不隐式取消兄弟任务）。每一种的写法都保证：没有子任务能比捕获它
的那个栈帧活得更久。

- **`gather` 只上报，不接管。** 它看到第一个失败就重抛，兄弟任务照旧跑——取消兄弟是 `TaskGroup`
  的事，不归 `gather`。只有 `gather` 自己在阻塞点被取消，它才级联取消：这时调用方正在退栈，不管
  的话，子任务就会拖着一个已经死掉的栈帧继续活着。
- **`wait_for` 超时不是抛出去就完事。** 超时腿先胜出，接着取消子任务、**等它落地**，
  `TimeoutError` 才离开这次调用——调用方的下一句绝不会在子任务还在跑的时候执行。这次内部取消
  带着标明来源的 msg（`"wait_for timeout"`），这是 asyncio 3.12+ 的约定，让内部超时和外部取消
  分得开。
- **被取消的等待者不会把子任务丢在运行中。** 如果是 `wait_for` 的*调用方*在阻塞点被取消，就先级联
  取消被等的任务，等它落地，再重抛原来的 `CancelledError`：msg 原样保留，级联那一路不带
  msg（msg 属于发起取消的一方）。`timeout(body, limit)` 就是这一对——它把 `body` 包成一个任务，
  与 `wait_for` 共用一份实现，所以超时和调用方被取消不可能给出两种行为。
- **`TaskGroup` 是结构化并发的那一半**，默认行为正好相反：第一个 *FAILED* 的子任务（CANCELLED
  不算）取消还没结束的兄弟；所有失败——包括收尾途中才落地的——都汇总进 `ExceptionGroup`，
  `wait()` 要等每个子任务都落地才抛。它自己的等待者被取消不算失败：子任务照样收掉，向外传播的是
  调用方的 `CancelledError`（连 msg 一起）。

“等它落地”看的是子任务真的停下来，跟超时无关。所以卡在 weave 外阻塞里的子任务，会把 `wait_for` /
`TaskGroup::wait()` 拖过截止时间。这个代价为什么可以接受，下一节再说。

### weave 外阻塞与无主等待

weave 只认一个阻塞点 `backend_wait` → `port::wait`；下面几个词按[概念](concepts.md#等待类型与挂起位置的界定)里的定义使用。任务等待图之外有两种情形，但只有一种对 weave 不可见：

- **weave 外阻塞**：任务体卡在 weave 不负责的东西上——经另一个 `export "DPI-C"` 进 SV 里等，在使用方
  的 import 里写一个 `#delay`，调用阻塞的第三方库或 HLS。任务体确实没在跑，但 `TaskRecord::state`
  还是 `RUNNING`，`wait_ev` 还是 -1，`debug::snapshot()` 里也没有等待节点。它不说谎，只是看不见
  这次等待。
- **无主等待**：调用进程根本没在跑任务体——经库导出函数发起 weave 等待的 testbench 进程、`sc_main`、
  不是任务的 `SC_THREAD`、done 回调。它仍属于 weave 内阻塞：走到了 `backend_wait`，记在
  `ownerless_waiters` 里；只是没有 `TaskRecord`，没有取消通道，也没有取消对象。

**weave 外阻塞的代价。** 取消只在 weave 内阻塞点送达。对一个正阻塞在 weave 外的任务调用 `cancel()`，只能把标志置上；
要等任务体返回、走到下一个 weave 内阻塞点，它才生效。任务体返回后再没碰到 weave 内阻塞点，取消就一次都没送到，
终态依然是 CANCELLED：任务体正常结束而标志还置着，派发入口就把它兑现（对应 asyncio 的
`StopIteration` 分支，协程的返回值直接丢掉）。任务体自己抛了异常，异常优先，终态记 FAILED。这样
账本至少不会把一次已经请求过的取消记成干净收场。

标志换不来及时性。任务体照旧要自己跑完才放手，挂在它上面的 `wait_for` / `TaskGroup::wait()` 落地腿
也要等那么久。这段延迟只能靠抢占式杀进程缩短，而本设计禁止那条路（见“为什么取消是协作式的”）。

还要说清楚一点：受挤压的是*落地*这个承诺，不是超时——前提是这次 weave 外阻塞仍让仿真器继续运行。
`wait_for(t, d)` 如实走到 `d`，发出取消，再等 `t` 落地，这第二程不受 `d` 约束；`TaskGroup::wait()`
取消兄弟之后同样这样收尾，返回也不会早于它们落地。被取消的 `gather` 是另一种形状：它只级联取消，
随即上抛——子任务继续跑，所以不会被 weave 外阻塞拖住。如果 weave 外阻塞把内核冻住（阻塞 OS
线程），整个仿真都不前进：截止时间到不了，取消也发不出去，要等它返回后才恢复。要避开的就是对可能
阻塞在 weave 外的任务用 `wait_for` / `TaskGroup::wait()`：超时的含义还在（`d` 是发出取消的时刻），
只是返回不会早于 weave 外阻塞结束。

**这同样是 asyncio 的处境，不是 weave 独有的缺口。** asyncio 的取消也只挂在协程的挂起点上，所以
两种情形它都有。协程里跑同步阻塞代码（`time.sleep`、阻塞的 socket 读、C 扩展）会把事件循环整个
卡死，`cancel()` 连发都发不出去，它自己的超时也不会到点；`run_in_executor` / `to_thread` 就是
asyncio 自己给出的代理写法，也正是下面要推荐的那一套：等待的那一方立刻被放出来，线程照跑，asyncio
同样没有合法手段停下它。真正的差别出现在 weave 外阻塞仍让仿真器继续运行时（SV 等待、import 里的
`#delay`）：weave 的期限腿由仿真内核驱动，`wait_for` 照样走到 `d`，发出取消，再等任务落地，而任务体
还在 weave 外挂着；卡死的 asyncio 事件循环连触发超时的机会都没有。两种情形里，weave 都多给了一点可见性
——任务显示为 RUNNING 且没有等待节点，无主等待单独列出，而不是一个悄悄不再调度的循环。

**符合契约的做法：等代理任务。** `shield` 给外部 worker 提供一个可取消的前台。所有调用方（包括
各个组合子）等的都是代理任务，而代理的任务体只有一句 `inner.await()`——一次三条通道齐全的 weave
等待。`wait_for` 因此能在 `d` 准时触发，`TaskGroup` / `gather` 的收尾也立刻返回，worker 在底下
照旧跑。留在契约之外的只剩 worker 自己：它的副作用、资源生命周期和及时性由调用方负责。这是故意
的——weave 中断不了它，就不该装作能。

如果阻塞本身可以改造，有两条更省事的路：

- **把通知改成等待**：让 SV 侧 fire 一个共享的 `weave_edge`（`weave_edge::fire()`），而不是回调
  一个会阻塞的导出函数；C++ 侧改成等 `sv::Edge::wait()` 或等 `Event::wait()`。这样等待本身就在
  weave 里，取消和超时直接生效，连代理都不需要。
- **在块与块之间协作式轮询**：任务体能拆成若干步，就在每步之间调一次 `sleep(0_fs)`。它经过阻塞点，
  已置位的取消在这里注入，任务体按普通异常展开退出，代价是每块多一次调度。两种写法终态都是
  CANCELLED——标志一直置到返回也照样兑现（见“为什么取消是协作式的”）——分块真正换来的是**停在
  边界上**，而不是等整段跑完；收尾要等多久也由它决定，所以块的大小就是你承诺的响应粒度。

**无主等待**是同一个问题的另一半。`backend_wait` 按“这个操作要从身份里拿什么”来分。不需要调用方
记录的等待就不给身份：`sleep`、`wait_until`、`Event::wait`、`Pulse::wait`、`sv::Edge::wait`、
`gather`，以及建在 `Event` 之上的原语（`Lock`、`Semaphore`、`Barrier`、`Queue`、`Condition`）。
这种等待退化成一次普通的后端等待，没有取消通道；它照样看得见——不属于任何任务，所以进快照自己的
无主列表（`debug::snapshot().ownerless_waiters`，`debug::dump` 会打印），不占任务节点，core 也不会
替它编一个身份；终止报告上写的是原语名和这段等待的时长。它唯一丢掉的是取消，而这一点在无主站点上
本来就谈不上——手上根本没有 `Task` 句柄，取消无从发起。原语的超时形式（`Event::wait(duration)`、
`Pulse::wait(duration)`、`sv::Edge::wait(duration)`）不要身份也能给等待设上限。

任务生命周期类组合等待——`Task::await`、`wait_for`、`timeout`、`wait`、`as_completed::next`、
`TaskGroup::wait`——需要调用方的 `TaskRecord` 来登记、观察任务或等它落地，对无主调用方一律
**直接终止运行**：在这种站点上抛异常，要么经使用方自己的 DPI export 退栈（未定义行为），要么
被人接住，最后照样打印通过标记。done 回调运行时没有任务上下文（`weave_task_main_` 调用它们之前
先把身份写成 0），同一条界线在这里也适用：叶子等待和同步类组合等待允许，任务生命周期类组合等待终止运行。身份本身由
后端按仿真进程保存（见下文“死锁诊断”的“相关的一致性规则”），正因如此，非任务的 `SC_THREAD` 才能
在一个任务挂起期间回调进 weave，看到的是 `current_task() == nullopt`，而不是那个挂起任务的名字。

**仿真器栈帧之下的 weave 内阻塞点**是第三种情况，和前两种不同：它不是迟到，而是直接毁掉整次运行。任务体
调用一个 `export "DPI-C"`，在里面又经 `import "DPI-C"` 回到 C++，就可能带着使用方的 SV 栈帧停在
一个真正的 weave 等待上。这个等待是“有主”的——`WAITING`、`wait_ev` 已发布、取消通道已挂上——所以
`cancel()` 会触发 abort 事件，SV 进程在同一个时间片被唤醒（`weave_sv_wait_` 算出 `status = 2`
并返回）。接下来要抛的 `CancelledError` 却出不去了：`backend_wait` 在回收守卫之后立刻抛异常，而它
上面是 import 的 C++ 栈帧，再往上就是 DPI 边界。DPI 没有异常协议：IEEE 1800 §35.9.2 禁止 C++
异常离开 imported subroutine，VCS 2018.09 会这样结束运行：

```
terminate called after throwing an instance of 'weave::CancelledError'
Error-[DPI-UED] Uncaught C++ Exception detected
C++ exceptions shall not propagate out of any imported subroutine.
```

没有任何 `TaskRecord` 会走到 CANCELLED——抛出死在边界上，落地还没发生——所以对这个任务 `await()`
永远不返回，import 之后的 SV 代码一行也不会执行。`wait_for` / `timeout` 抛出的 `TimeoutError` 撞
的是同一堵墙，使用方自己在 import 里抛的任何异常也一样。

所以约束落在使用方身上：**异常绝不能离开 import。** 满足它的写法有两种：干脆不让 weave 内阻塞点出现
在 import 里（即上面那两条建议：fire 一个 edge / `Event`，或只在纯 C++ 栈帧之间用 `sleep(0_fs)`
分块）；或者在 import 自己的边界上接住、正常返回，再让 SV 侧自己退出——这样 SV 看到的是一次取消
状态，而不是异常。这个异常 weave 替使用方接不住：要拦住退栈，只能靠使用方自己的栈帧；要回到 SV
栈帧，只能靠 SV 代码。

诊断上有个必须承认的局限：任务被取消之后仍卡在 weave 外阻塞里，它和一个正在计算的任务分不出来——都是
`RUNNING`、都没有等待节点——公共 API 里没有任何东西能把两者分开。`cancelled()` 要等任务体结束才有
答案，而那时标志已置位，终态就是 CANCELLED（见“weave 外阻塞与无主等待”）。

### 死锁诊断：只诊断 core 看得见的边

内部状态确实能看见的等待环，**直接终止运行**，不抛异常：`Task::await()` 自己（拿正在执行的任务 id
和句柄 id 比一下）、在组内某个子任务里调用 `TaskGroup::wait()`（组要等所有子任务结束，包括调用者
自己）、任务在自身的任务体里 `shield()` 自己（代理要等它的调用方）。三者都走
`detail::fatal_report` → `port::fatal`，先打诊断再 dump 等待图（见下文“契约违例为何直接终止
运行”）。这三处检查都只比较 core 已有的数据，开销可以忽略；`TaskGroup` 的检查在关闭任务组之前，
`shield` 的检查在创建代理任务之前。

刻意**不**诊断的是经过 `Event` 的环：API 层面根本表达不出“谁会 set 我正在等的事件”——`Event` 是
值对象，谁都可以 `set()`——core 硬要建这张图，只能靠猜。这类挂死只能勘察，无法证明。
`debug::snapshot()`（include/weave/debug.hpp）导出等待图：唯一的阻塞点会记下 `TaskRecord::wait_ev`
和 `wait_since`，快照因此能指出谁阻塞在哪个后端事件上、按仿真时间阻塞了多久；`wait_ev` 由守卫
回收，取消抛出时不会留下过期的等待者（`wait_since` 不清）。`debug::dump()` 把图打印出来，由人或
失败的测试来判断。同样的限制也适用于互相 `Task::await` 的环（`a` 等 `b`、`b` 等 `a`），以及经
另一个任务的 `shield` 绕出来的环（`a` 屏蔽 `b`，而 `b` 在等 `a`）：这些边没有任何地方记录，core
只看得到终态事件。

相关的一致性规则：执行中任务的身份由**后端按仿真进程**保存（`port::owner_task`），不是核心里的
全局变量。所以一个在自己进程里挂起的任务，干扰不到“从仿真代码回调进 C++ 的那个进程”的身份——过去
testbench 调用库的导出函数、同时另一个任务正处于冻结状态时，它看到的是最后挂起的那个任务。派发
入口在任务自己新创建的仿真进程里为任务体写入身份（`port::set_owner_task`），并在 done 回调运行前
清空，因此 `current_task()` 的含义就是此刻正在执行的任务，任务上下文之外返回 `nullopt`。叶子等待和同步类组合等待（`sleep`、`wait_until`、`Event`/`Pulse`/`sv::Edge` 等待、
`gather`、`Lock`、`Semaphore`、`Barrier`、`Queue`、`Condition`）允许完全没有身份地运行：它退化成
一次普通后端等待，没有取消通道，在快照里记入无主列表，而不是任务等待图。上文的
任务生命周期类组合等待在这里终止运行。

### 契约违例为何直接终止运行

有些违例不是某次运行失败，而是运行前提就不成立。这类问题 core 不能指望调用方配合：异常总是能被
捕获，一旦被吞掉，运行就只剩下挂死——没有 `TaskRecord` 进入 FAILED，`root_status()` 保持 0，于是
照样打出 `WEAVE TEST PASSED`。无主站点更糟：调用方可能是使用方自己的 `export "DPI-C"` 回调进来的
进程，经仿真器退栈进入那个 export 是未定义行为，weave 拦不住。类型层次在这里也没用——
`catch (...)` 总是写得出来。

所以 port 还有 `port::fatal`，它是运行结束前的最后一次 port 调用：`detail::fatal_report`
（src/core/task.cpp）把诊断拼好，以 `critical` 级别写进 simlog——致命诊断报的就是仿真状态本身，
理应和其余 trace 走同一个流、同一个仿真时间戳（`WEAVE_SITE` 提供 `file:line`）：

```
[           0 ps][weave.debug][critical] weave: fatal: a task cannot await itself (site src/core/task.cpp:222, task 2 'worker')
```

这样它才进得了仿真器自己的记录（SVDPI 的 sink 走 `vpi_printf`，所以 `simv -l run.log` 里能看到），
也进得了使用方的文件 sink；直接写 `stderr` 两边都不会有。接着 `debug::dump("fatal")` 打印等待图，
`detail::flush_trace()` 刷 sink，最后调 `port::fatal`，由各后端映射到自己的失败通道：SVDPI 调
`sv/weave_fatal.svh` 里的 `weave_sv_fatal_`（`$fatal(1, …)`，走既有的 DPI scope guard），SystemC
报 `SC_REPORT_FATAL("weave", …)`。第二条通道会把同一行诊断再带一遍，所以就算 `SIMLOG_LEVEL` 把所有
weave sink 都静音，诊断依然在。两条路都不会让一次运行被误当成通过。全程不展开栈，仿真以非零
状态结束。以这种方式结束的运行由 `tests/expect_fatal.sh` 和 `tests/run-eda.sh --expect-fatal` 按
**反向**预期判定——诊断行必须出现，通过标记必须不出现。

致命站点：三个可诊断的等待环（`Task::await()` 自己、组内子任务里的 `TaskGroup::wait()`、任务体里
`shield()` 自己）、没有任务上下文时发起任务生命周期类组合等待，以及防御性
检查——仍带着终态身份的阻塞点。派发入口在 done 回调之前清空身份，所以回调里的叶子等待和同步类组合等待就是普通
的无主等待；在那里发起任务生命周期类组合等待则终止运行。其余调用方能恢复的误用——`Lock`/`Semaphore` 协议
错误、`as_completed`/`TaskGroup` 误用、无效任务句柄——都在改动任何状态之前抛出，仍然是普通的
`std::logic_error`。

整条管线只有一个原语，不是两个：`detail::fatal_report(site, what)`（src/core/task.cpp）就是全部，
`site` 说明这是谁的判断——core 的前提被破坏时传 `WEAVE_SITE`；公开的 `weave::fatal(why)`
（include/weave/debug.hpp）传 `nullptr`，措辞由调用方自己给。给两条路径各包一层转发函数，除了多
一个名字之外毫无收益：两者的差别只有这一个参数。何况使用方的判断不等于 weave 的前提被破坏了，不该
套用 core 的措辞，省掉 `site` 子句就够了。之所以需要这个入口，是因为别的办法都有调用方修不好的
毛病：`throw` 会被调用点之上的 `catch` 接住（包括组合子，于是又回到上面那种静默通过）；
`std::abort()` 不刷 simlog，也进不了仿真器自己的 transcript；`$fatal` / `SC_REPORT_FATAL` 与
后端绑定，想可移植地中止的测试不加 `#ifdef` 就用不了。诊断行仍带同一个 `weave: fatal:` 标记，所以
一条 grep 规则（`tests/expect_fatal.sh`）同时管两条路径；调用方的文字被截断后写进固定的报告缓冲区，
去往内核的路上不做任何分配。调用方这条路径同样按 core 站点那套反向预期判定：诊断行必须带调用方的
措辞与身份，通过标记必须不出现，退出码非零。

### 为什么 Event 是边沿触发而不是水平触发

`set()` 会给当时的等待者拍快照，并逐个触发各自的一次性唤醒事件：只要进了快照，就一定会被放行，
哪怕紧接着发生 `clear()`。进入时照样会检查标志（`wait()` 在一个已置位的事件上直接返回，不
挂起）；纯边沿的只是入队*之后*那一次判断。曾考虑过、后来否掉的做法是：记住 `set()` 发生过，等
等待者恢复后再查一次标志。但 set 与 clear 落在同一个调度步时，这样会丢唤醒：等待者恢复、读到
`false`、又睡回去。asyncio.Event 的解法一样——它在 `set()` 时直接给当时 `_waiters` 里的那些
future 设结果——所以快照这个做法是从 asyncio 借来的，不是 Weave 独创；真正属于 Weave 的只有它的
代价。

这个代价躲不掉。每个等待者都阻塞在自己那个一次性后端事件 id 上，所以**成功和取消这两条返回路径**
都要先把事件从等待队列里摘掉，再销毁这个 id，否则后面的 `set()` 会触发一个已销毁的 id。这个顺序
就是那条不变量，由一个 `detail::scope_exit` 保证（顺序写在 lambda 里）。每个代码点的理由都留在
`src/core/event.cpp` 的文件头注释里。

取消一个排队中的等待时，只摘除并销毁它自己的唤醒 id；同一个 `Event` 或 `Pulse` 上其余等待者
仍留在队列里，下一次 `set()` / `fire()` 照样释放它们。这来自每个等待者各自的唤醒 id，并不是
这些原语独有的取消特性。任务里的每个 weave 等待都带着自己的私有 abort 通道，所以取消
`sv::Edge` 上的一个 C++ 等待者同样只影响它自己。只有 SystemVerilog 侧的等待没有取消通道。

这段清理交给 `detail::on_scope_exit` 这类守卫。它的析构函数既不抛异常也不挂起——会挂起的守卫等于
把清理变成第二个阻塞点，也就是退栈过程中第二个能被取消的地方。守卫覆盖到哪一步，取决于
`CancelledError` 会不会逃出这个栈帧：`Event::wait()` / `Pulse::wait()` 把异常抛出函数，所以解链和
销毁这一对放在同一个守卫里；`src/core/sync.cpp` 里的 asyncio.wait 组合子（以及
`AsCompleted::next`）多一个 `waiting` 标志，必须先清掉再销毁，因此它的守卫把两件事一起管；
`TaskGroup::wait()` 就地捕获取消，等子任务全部结束才重抛，其间没有东西能逃出去，于是只给销毁这一步
加守卫。

**`Pulse` 是同一套机制的纯边沿版本**——唤醒事件的记账一模一样，只是不留标志。它存在的理由就是
SystemVerilog 的 `-> ev` 天生是这个语义；硬塞进 sticky 的 `Event` 会产生悄无声息的误触发：一个在
pulse 之后才开始等的等待者，会消费掉一个本不属于它的边沿。`Pulse::generation()` 是留给这类调用方
的：它需要知道不在等待的这段时间里有没有边沿溜过，而原语本身没法告诉它；为它缓存一个边沿，那又是
另一个原语了。两者共有“先解链、再销毁”这条不变量——`src/core/event.cpp` 陈述一次，
`Pulse::wait()` 照同样的写法再写一遍。

### 为什么 Lock 在 release() 内部就把锁交接出去

`release()` 在**同一次不挂起的调用**里把锁交给队首等待者（FIFO），全程 `held` 保持 true：
不存在“锁已释放却还没人接管”的窗口，`locked()` 在交接的空隙里也不会短暂变成 false。asyncio 的做法
不同，它的交接要等被唤醒的等待者再次被调度才完成：`release()` 先清 `_locked`、再唤醒队首（这两句的
先后在不同 CPython 版本里不一样——3.6 先降标志，3.12+ 先唤醒——所以哪种顺序都不能依赖），等待者
恢复后才重新把标志置起来。于是锁已经转出，`locked()` 却还会在一段时间里报 `false`；新来者仍然
插不了队，因为那个尚未移除的 future 让它的快路径保持关闭。在同一时刻完成交接，这个窗口就直接消失，
而不必再写进文档里解释。又因为每个排队的等待者都拿着一个一次性 `Event` 当交接信号，锁依然由
`Event` 加唯一的阻塞点构成，后端不需要任何改动。

取消不能让锁凭空消失，这一点与 asyncio 一致：如果取消和交接落在同一个调度步（`release()` 刚把锁
交给某个等待者，那个等待者随即被 `cancel()`，后端的取消通道胜出），它在 `acquire()` 里收到的是
`CancelledError` 而不是锁，锁必须转给下一位（见 `src/core/locks.cpp` 的 `handoff()`）。成因却
不同：asyncio 在 `acquire()` 的 `except CancelledError` 分支里重新唤醒队首，是因为它等的 future
可能已经被 resolve；这里的情形来自端口契约第 4 条保证——取消通道赢下同一时刻的冲突。

### 时间与精度

内部用 int64 飞秒（10⁻¹⁵ s，与 SV 的最高精度一致）表示时间。交给后端时按 `ticks_per_sec()` 向上
取整，保证“至少睡够这么久”，而不是可能偏短。`now()` 走反方向：向后端要当前 tick 数
（`port::now_ticks`，端口契约两个不挂起查询之一），用同一个 tick 率换算，因此
`wait_until(now() + d)` 与 `sleep(d)` 落在同一个 tick 上。调用 `now()` 不会推进仿真时间：
仿真器在两个阻塞点之间本来就不走时间。core 还会把返回值按单调不减钳制，统计空闲区间的
调用方不会看到时间倒退。`sleep(0_fs)` 按 0 tick 算，但照样经过唯一的阻塞点：调用方真的
挂起、让出一个调度步，仿真时间却不动（≡ `asyncio.sleep(0)`）。零 tick 等待不是绕过端口
的空操作——如果 sleep 不挂起就返回，所有只为了让出执行权而写的循环都会失效。

**算术**：`duration` 支持 `+ - * /`（含 `k * d`、`d * k`、`d += …` 这类复合赋值，以及
`duration / duration` 得到整数倍），所以时延可以用运行时变量算（`rounds * 100_ns`）。三条约束：

1. **溢出绝不静默回绕**：与超范围字面量的编译期检查出于同一原则——运行时算术溢出抛
   `std::overflow_error`，除零抛 `std::domain_error`。这不是风格问题：int64 飞秒一回绕就变成负
   tick，而负 tick 在端口那边表示“没有超时通道”，放过去就是永久阻塞。
2. **有符号量，非正时延按 0 处理**：`d1 - d2` 可以是负的（差值和偏移都是合法值），但交给 `sleep` /
   `wait_for` 的非正时延一律当 0 tick（≡ asyncio 的 `delay <= 0`，让出一次；因此 `wait_for` 会
   立刻超时并取消任务）。钳制发生在 `to_ticks()`，它是公共 API 和 SV 转换来的时长进入后端的唯一
   关口；core 内部传的 `-1` 哨兵不是时长，不会经过它。
3. **只做整数缩放**：不碰浮点乘除，因为仿真时间必须可复现——浮点比例会在两端引入舍入差异；真需要
   比例就在整数域里换算（`n * d / 8`）。浮点操作数由 `= delete` 的模板在**编译期拒绝**（否则
   `d * 1.5` 会经隐式转换悄悄变成 `d * 1`，与内建类型的行为不同，而且没有任何提示）；除以整数时向零
   截断。
