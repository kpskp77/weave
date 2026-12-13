# 常见任务

[English](../../guide/tasks.md) | 简体中文

### 写出并跑通第一个测试

目标：写一个两个后端都能跑的测试。

```cpp
#include <weave/weave.hpp>
using namespace weave;
using namespace weave::literals;

WEAVE_TEST(first_test) {
    Event done;
    auto t = create_task("worker", [&] {
        sleep(100_ns);
        done.set();
    });
    done.wait();      // 阻塞到 worker 置位事件
    t.await();        // 收割任务：若它失败则重抛
}
```

预期结果：后端 bootstrap 报告 PASSED。SystemC 的入口是
`int sc_main(int, char**) { return weave::sc::run(); }`；SVDPI 下 testbench 编译
`sv/weave_pkg.sv` 并调用 `weave_run(status)`。

### 并发跑多件事，并等它们全部结束

目标：启动若干任务，全部落地后才继续，遇第一个失败立即报错。

```cpp
auto t1 = create_task("tx",  [&] { /* ... */ });
auto t2 = create_task("mon", [&] { /* ... */ });
gather(t1, t2);   // 阻塞；重抛第一个失败，兄弟任务继续跑
```

预期结果：`gather` 返回，即每个任务都到了终态。想拿到异常而不是重抛，用第二种形式：
`auto results = gather({t1, t2}, return_exceptions);`——按输入顺序返回
`std::vector<std::exception_ptr>`，而且必须消费它。

### 给一段工作加上时间预算

目标：一段工作必须在预算内完成，否则测试失败。

```cpp
try {
    timeout([&] { handshake(); }, 1_us);
} catch (const TimeoutError&) {
    // body 已被取消且已落地；在这里上报或重试
}
```

预期结果：要么 body 完成，要么 `TimeoutError` 在 body 取消并**落地之后**才抛出——没有任何东西
还在后台运行。`timeout(body, d)` 等价于把 body 派生成任务再 `wait_for(task, d)`；截止时间覆盖
body 的全部执行。等待中的*调用方*自己被取消时，保证同样成立：先把这个子任务取消并等它落地。

### 在任务之间传数据

目标：带背压和完成记账的生产者/消费者流水线。

```cpp
Queue<int> q(8);                       // 有界：满时 put() 挂起
auto prod = create_task("prod", [&] {
    for (int i = 0; i < 100; ++i) q.put(i);
});
auto cons = create_task("cons", [&] {
    for (int i = 0; i < 100; ++i) {
        int v = q.get();
        /* 处理 v */
        q.task_done();
    }
});
gather(prod, cons);
q.join();   // 每个 put 进来的元素都被 task_done() 后返回
```

预期结果：`join()` 返回。变体：`Queue(maxsize)` 设容量上限（0 = 无界），`PriorityQueue<T>`
最小先出，`LifoQueue<T>` 后进先出，`*_nowait` 形式不等待、改抛 `QueueFull`/`QueueEmpty`，
`shutdown()` 关闭队列并用 `QueueShutDown` 释放阻塞中的等待者。

### 保护共享状态

目标：取消也打不散的临界区。

```cpp
Lock lock;
auto t = create_task("updater", [&] {
    LockGuard guard(lock);   // 构造时 acquire()，析构时 release()
    shared_state += 1;       // 对其他任务原子：这里没有阻塞点
});                          // 即使 CancelledError 展开栈，锁也会释放
```

预期结果：无论任务如何交错，`shared_state` 上的不变量都成立。需要许可计数用
`Semaphore`/`SemaphoreGuard`；超量释放必须报错用 `BoundedSemaphore`；要等受保护状态上的谓词
成立，用 `Condition`（`acquire`/`wait`/`notify`，或 `wait_for(pred)`）。
`Condition::wait()` 返回前会重新拿锁——取消路径上也一样。

### 让固定数量的参与方会合

目标：N 个任务在同一点碰头，然后一起继续。

```cpp
Barrier barrier(3);
auto worker = [&](int id) {
    std::size_t arrival = barrier.wait();  // 阻塞到 3 方全部到达
    if (arrival == 0) elect_leader();
};
```

预期结果：每个参与方的 `wait()` 返回 `[0, parties)` 内互不相同的序号。barrier 可以跨代复用。
`abort()` 打破它（正在等待和之后到来的等待者都抛 `BrokenBarrierError`，打破状态会粘住）；
`reset()` 开启新一代。取消某个等待者不会打破 barrier——释放其余参与方是你的事，用
`abort()`/`reset()`。

### 与 SystemVerilog testbench 同步

目标：一条边沿，两种语言都能发、都能等。

```cpp
// C++ 侧
sv::Edge clk{"clk"};
clk.wait();          // 阻塞到 testbench 发出这条边沿
```

```systemverilog
// SV 侧（sv/weave_edge.svh）
weave_edge clk = new("clk");
clk.fire();          // 触发与等待都走对象，id_ 不对外
```

两侧都不会无休止地等下去：没有人 fire 时，两边都提供了带时限的等待。

```cpp
bool hit = clk.wait(10_ns);  // 先到时限则为 false
```

```systemverilog
bit hit;
clk.wait_edge_for(weave_ns(10), hit);  // 时长以飞秒计：C++ 侧的 10_ns 在这里写作 weave_ns(10)
```

预期结果：两侧观察到同样的边沿。名字即绑定——创建顺序无所谓，`bound()` 告诉 C++ 侧 testbench
是否已认领该名字。边沿不锁存：没有等待者时 fire 即丢失，与 SV event 上的 `->e` 完全一致。

瞬时对象需要的等待句柄是另一种形态：不共享名字，只要一笔属于自己的事件。SV 侧的对应类就是
`weave_pulse`。

```systemverilog
weave_pulse p = new();          // 自己一笔事件，不按名字共享
p.fire();                       // 只唤醒此刻在场的等待者
p.wait_pulse();                 // fire 或 close 放行
p.wait_pulse_for(weave_ns(10), hit);  // hit：上界之内确实来了一次 fire
p.close();                      // 先放走等待者，再销毁事件，全程不挂起
```

### 按完成顺序处理结果

目标：结果随到随处理，不按创建顺序。

```cpp
auto ac = as_completed({t1, t2, t3});
while (ac.pending()) {
    Task t = ac.next();   // 阻塞到下一个任务落地
    t.await();            // 已是终态：给出结果或重抛异常
}
```

预期结果：每轮处理一个完成的任务。替代方案：`wait({t1, t2}, ReturnWhen::FIRST_COMPLETED,
timeout)` 把任务按 `{done, pending}` 分组，不重抛任何异常，也不取消任何任务；`gather` 则等
全部结束。

### 干净地扛过取消

目标：任务中途被取消，不留烂摊子。

```cpp
auto t = create_task("worker", [&] {
    LockGuard guard(lock);          // RAII 在展开时释放
    try {
        ev.wait();
    } catch (const weave::CancelledError&) {
        cleanup();                  // 可选：收拾现场……
        throw;                      // ……然后让取消继续传播
    }
});
wait_for(t, 5_us);                  // 或 TaskGroup 收尾：取消在这里送达
```

预期结果：`wait_for` 抛出 `TimeoutError`（或组收尾完成）后，任务已落地，每个守卫都已释放。
经验法则：捕获 `CancelledError` 只为清理并原样重抛；别让 `catch (const std::exception&)`
出现在它附近（它本来就捕不到——这正是设计意图）；当组合子的级联取消不该波及一个长时间运行的
worker 时，用 `shield(t)`。

### 诊断挂死，并按自己的判定结束仿真

目标：弄清谁卡住了，然后带着可读的报告停掉仿真。

```cpp
weave::debug::dump("hang?");            // 经 simlog 每个等待者一行
auto snap = weave::debug::snapshot();   // 或者自己检查等待图
// ……判定之后：
weave::fatal("retry loop cannot converge");
```

预期结果：transcript 里出现 `weave: fatal: <why> (task N '<name>')`，随后是等待图 dump，
仿真器经自己的失败通道结束。`snapshot()` 和 `dump()` 都不挂起、不改状态，所以在 done 回调和
harness 链里也能安全调用。快照能描述挂死，不能证明存在环——“谁该唤醒这个 `Event`”无处记录。
