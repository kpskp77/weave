# `<weave/time.hpp>` —— 时间

[English](../../guide/time.md) | 简体中文

```cpp
class duration { /* int64 飞秒 */ };
namespace literals { operator""_fs/_ps/_ns/_us/_ms/_s; }
duration operator+ - * / ...;                 // 溢出抛异常；浮点操作数被禁用
class time_point { ... };                     // 截止时刻：距仿真起点的时长
time_point now() noexcept;
void wait_until(time_point deadline);         // 绝对截止时间须显式构造 time_point(duration)
```

容易误读之处：`wait_until` 的截止时间已过则**不挂起**直接返回——连零时长让出都没有；想表达
“让别人先跑”请写 `sleep(0)`。传给 `sleep`/`wait_for` 的非正 duration 按 0 tick 处理，但仍会
让出一次。

`now()` 返回 `time_point`，`time_point` 的时长构造函数是显式的：`wait_until(5_ms)` 编译不过，
`wait_until(now() + 5_ms)` 和 `wait_until(time_point(5_ms))` 都可以。两个时刻相减得到流逝的
`duration`，所以 `now() - start` 用来测量，`deadline - now()` 就是剩余时间。
