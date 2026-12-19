# 常见任务

### 写出并跑通第一个测试

目标：写一个测试，两个后端都能跑。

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

预期结果：根任务落地时整轮打印 `WEAVE TEST PASSED`。SystemC 的入口是
`int sc_main(int, char**) { return weave::sc::run(); }`；SVDPI 下则让 testbench 编译
`sv/weave/weave_pkg.sv`，再调用 `weave_run(status)`。

### 并发跑多件事，并等它们全部结束

目标：启动几个任务，等它们全部落地再往下走，遇到第一个失败就立刻报出来。

```cpp
auto t1 = create_task("tx",  [&] { /* ... */ });
auto t2 = create_task("mon", [&] { /* ... */ });
gather(t1, t2);   // 阻塞；重抛第一个失败，兄弟任务继续跑
```

预期结果：`gather` 返回，说明每个任务都到了终态。要拿异常而不是重抛，用第二种形式：
`auto results = gather({t1, t2}, return_exceptions);` 按输入顺序给出
`std::vector<std::exception_ptr>`，而且必须消费掉。

### 给一段工作加上时间预算

目标：一段工作必须在预算之内跑完，否则测试失败。

```cpp
try {
    timeout([&] { handshake(); }, 1_us);
} catch (const TimeoutError&) {
    // body 已被取消且已落地；在这里上报或重试
}
```

预期结果：要么任务体跑完，要么 `TimeoutError` 在任务体被取消并**落地之后**才抛出，后台不留任何
东西。`timeout(body, d)` 等于把 `body` 派生为一个任务，再 `wait_for(task, d)`；截止时间
覆盖任务体从头到尾的执行。*调用方*在等待中被取消时，这条保证照样成立：先把这个子任务收掉。

### 在任务之间传数据

目标：一条带背压、也带完成记账的生产者/消费者流水线。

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

预期结果：`join()` 返回。变体：`Queue(maxsize)` 设容量上限（0 表示无界）；`PriorityQueue<T>`
最小的先出；`LifoQueue<T>` 后进先出；`*_nowait` 系列不阻塞，改为抛
`QueueFull`/`QueueEmpty`；`shutdown()` 关掉队列，并用 `QueueShutDown` 放走被阻塞的等待者。

### 保护共享状态

目标：一个连取消也拆不散的临界区。

```cpp
Lock lock;
auto t = create_task("updater", [&] {
    LockGuard guard(lock);   // 构造时 acquire()，析构时 release()
    shared_state += 1;       // 对其他任务原子：这里没有阻塞点
});                          // 即使 CancelledError 展开栈，锁也会释放
```

预期结果：任务怎么交错，`shared_state` 上的不变量都成立。要计数许可，用
`Semaphore`/`SemaphoreGuard`；超量释放必须报错，用 `BoundedSemaphore`；要等受保护状态上的谓词
成立，用 `Condition`（`acquire`/`wait`/`notify`，或 `wait_for(pred)`）。`Condition::wait()`
返回前会重新拿锁，取消路径上也不例外。

### 让固定数量的参与方会合

目标：N 个任务在同一点碰头，然后一起往下走。

```cpp
Barrier barrier(3);
auto worker = [&](int id) {
    std::size_t arrival = barrier.wait();  // 阻塞到 3 方全部到达
    if (arrival == 0) elect_leader();
};
```

预期结果：每个参与方的 `wait()` 都拿到 `[0, parties)` 内一个互不相同的序号。barrier 可以跨代
复用。`abort()` 把它打破：当时在等的和之后来的等待者都抛 `BrokenBarrierError`，打破状态会粘住。
`reset()` 开新一代。取消一个等待者不会打破 barrier；剩下的参与方怎么放行由你决定，用 `abort()`
或 `reset()`。

### 与 SystemVerilog testbench 同步

目标：一条边沿，两种语言都能发，也都能等。

```cpp
// C++ 侧
sv::Edge clk{"clk"};
clk.wait();          // 阻塞到 testbench 发出这条边沿
```

```systemverilog
// SV 侧（sv/weave/edge.svh）
weave_edge clk = new("clk");
clk.fire();          // 触发与等待都走对象，id_ 不对外
```

没人 fire 时，两侧都不会干等下去：两边都提供带时限的等待。

```cpp
bool hit = clk.wait(10_ns);  // 先到时限则为 false
```

```systemverilog
bit hit;
clk.wait_edge_for(weave_ns(10), hit);  // 时长以飞秒计：C++ 侧的 10_ns 在这里写作 weave_ns(10)
```

预期结果：两侧看到的是同一些边沿。绑定靠名字，创建顺序无关紧要；`bound()` 告诉 C++ 侧，
testbench 有没有认领这个名字。边沿不锁存：没有等待者时 fire 就丢了，和 SV event 上的 `->e`
一模一样。

等待句柄由临时对象持有时，形态就得换一种：不按名字共享，改用只在 SystemVerilog 侧使用、按对象
持有的通知 `weave_notify`。它的等待语义与原生 `event` 一致，不锁存，只多出超时能力；它没有 C++ 绑定。

```systemverilog
weave_notify p = new();          // SystemVerilog 侧私有事件，不按名字共享
p.notify();                      // 只唤醒此刻在场的等待者
p.wait_notify();                 // notify 或 close 放行
p.wait_notify_for(weave_ns(10), hit);  // hit：上界之内确实来了一次 notify
p.close();                       // 先放走等待者，再销毁事件，全程不挂起
```

### 按完成顺序处理结果

目标：结果到一件处理一件，不按创建顺序。

```cpp
auto ac = as_completed({t1, t2, t3});
while (ac.pending()) {
    Task t = ac.next();   // 阻塞到下一个任务落地
    t.await();            // 已是终态：给出结果或重抛异常
}
```

预期结果：每轮处理掉一个已经完成的任务。

替代写法是用 `wait({t1, t2}, ReturnWhen::FIRST_COMPLETED, timeout)`：它把任务分成
`{done, pending}` 两组，既不重抛异常，也不取消任何任务；`gather` 则等全部结束。

### 干净地扛过取消

目标：任务跑到一半被取消，现场不乱。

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

预期结果：`wait_for` 抛出 `TimeoutError`（或者组收尾结束）之后，任务已经落地，每个守卫都释放了。
几条经验：捕获 `CancelledError` 只用来清理现场，然后原样重抛；别在它附近写
`catch (const std::exception&)`，那个捕获本来就接不住它——这是有意为之；组合子的级联取消不该落到
长时间运行的 worker 身上时，用 `shield(t)` 挡一层。

### 诊断挂死，并按自己的判定结束仿真

目标：先弄清谁卡住了，再带着一份能读的报告结束仿真。

```cpp
weave::debug::dump("hang?");            // 经 simlog 每个等待者一行
auto snap = weave::debug::snapshot();   // 或者自己检查等待图
// ……判定之后：
weave::fatal("retry loop cannot converge");
```

预期结果：transcript 里出现 `weave: fatal: <why> (task N '<name>')`，接着是等待图 dump，仿真器
从自己的失败通道退出。`snapshot()` 和 `dump()` 都不挂起、不改状态，所以在 done 回调和 harness
链里调用也安全。快照只呈现阻塞现场，不是死锁判决：它记下每个等待停在哪条后端事件上，却不记谁会来
唤醒，所以能指出卡在哪里，证明不了这里成环或永远走不动。
