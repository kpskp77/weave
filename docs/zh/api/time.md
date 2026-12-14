# Time

**头文件：** `<weave/time.hpp>`

weave 的仿真时间是有符号 64 位**飞秒**计数。`duration` 表示一段跨度，`time_point` 表示距仿真
起点（`t = 0`）的绝对时刻，`now()` 读取后端时钟。API 里的截止时间和超时都用这两个类型表达，
延迟不会以裸整数形式穿过接口。

## 一览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `duration(int64_t fs)` | 否 | — | — |
| `duration::count()` | 否 | — | — |
| `duration` 的 `+ - * /`（整数） | 否 | — | `std::overflow_error`、`std::domain_error` |
| `duration` 比较 | 否 | — | — |
| 字面量 `_fs` … `_s` | 否 | — | 超出范围是编译错误 |
| `time_point(duration)` | 否 | — | — |
| `time_point` 的 `+ -` 与比较 | 否 | — | `std::overflow_error` |
| `time_point::time_since_epoch()` | 否 | — | — |
| `now()` | 否 | — | 不抛异常 |
| `wait_until(time_point)` | 是 | 是（有主任务） | `CancelledError` |

`wait_until` 是叶子等待：任务上下文和无主进程（testbench 进程）都能调用。无主等待不能被取消。

## `duration`

```cpp
class duration {
 public:
  constexpr explicit duration(std::int64_t fs = 0);
  constexpr std::int64_t count() const;  // 飞秒

  constexpr duration& operator+=(duration rhs);
  constexpr duration& operator-=(duration rhs);
  constexpr duration& operator*=(std::int64_t k);
  constexpr duration& operator/=(std::int64_t k);
};
```

`duration(n)` 是裸计数入口：`n` 的单位是飞秒，留给互操作场景（拿到的值本来就以飞秒计），日常
代码在调用处写出单位（`300_ns`、`n * 1_fs`）。零不需要单位：写 `duration{}`。

duration 是**有符号**跨度。`d1 - d2` 可以为负，这合法且常用于表示偏移；把负 duration 交给
`sleep`、`wait_for` 或带界的 `wait` 时，这些接口按 0 tick 处理。该类型从不回绕：

- `+`、`-`、一元 `-`、`*`、`/` 的结果超出 `[INT64_MIN, INT64_MAX]` 飞秒时抛
  `std::overflow_error`。
- 除数为 0 时抛 `std::domain_error`；`d1 / d2` 的比例形式同样如此。
- 所有运算符都是 `constexpr`，所以常量表达式里的溢出是**编译错误**，不会拖到运行期。
- 浮点缩放已在编译期删除：`d * 1.5` 编译不过。需要比例时用整数运算（`n * d / 8`），保证两端
  算出同一个值。

自由运算符与复合赋值一一对应：

```cpp
constexpr duration operator+(duration, duration);
constexpr duration operator-(duration, duration);
constexpr duration operator-(duration);
constexpr duration operator*(duration, std::int64_t);
constexpr duration operator*(std::int64_t, duration);
constexpr duration operator/(duration, std::int64_t);  // duration
constexpr std::int64_t operator/(duration, duration);  // 整数商
constexpr bool operator==(duration, duration);  // 以及 != < > <= >=
```

`duration / duration` 返回整数商，向零截断（`1_us / 100_ns == 10`）。它数的是倍数，不是一段
时间，所以返回类型不同。`duration` 之间直接比大小；不存在从 `duration` 到 `time_point` 的隐式
转换。

### 可表示范围

上限是 `INT64_MAX` 飞秒，约 2 小时 33 分 43 秒仿真时间。字面量运算符在编译期拒绝越界值；
各单位的最大字面量如下：

| 字面量 | 最大值 |
|---|---|
| `_fs` | `9223372036854775807_fs` |
| `_ps` | `9223372036854775_ps` |
| `_ns` | `9223372036854_ns` |
| `_us` | `9223372036_us` |
| `_ms` | `9223372_ms` |
| `_s` | `9223_s` |

字面量运算符都在 `weave::literals` 里，参数是无符号整数，因此负跨度要写成一元负号——`-5_fs` 就是
`-(5_fs)`——不能把负数交给字面量运算符。

## `time_point`

```cpp
class time_point {
 public:
  constexpr time_point() = default;  // 起点，t = 0
  constexpr explicit time_point(duration since_epoch);
  constexpr duration time_since_epoch() const;

  constexpr time_point& operator+=(duration d);
  constexpr time_point& operator-=(duration d);
};
```

转换构造函数是**显式**的：`duration` 表示延迟，悄悄把 `5_ms` 当成“t = 5 ms”，这两个类型区分
延迟与时刻的意义就没了。应当写清楚：

```cpp
wait_until(now() + 5_ms);        // 从现在起 5 ms 后的截止时刻
wait_until(time_point(5_ms));    // 绝对时刻 t = 5 ms
```

自由运算符与复合赋值一一对应：

```cpp
constexpr time_point operator+(time_point, duration);
constexpr time_point operator+(duration, time_point);
constexpr time_point operator-(time_point, duration);
constexpr duration operator-(time_point, time_point);  // 流逝的跨度，可以为负
constexpr bool operator==(time_point, time_point);  // 以及 != < > <= >=
```

`time_point - time_point` 得到流逝的 `duration`（可以为负）；`time_point ± duration` 得到另一个
时刻。比较比的是时刻。`+`、`-` 以及复合赋值在飞秒计数溢出时抛 `std::overflow_error`。

## `now()`

```cpp
time_point now() noexcept;
```

按后端 tick 读取时钟（两个随附后端都是 1 ps）。时钟被钳制为**单调不减**：后端查询失败时冻结在
上一次观测值（首次成功前为 `0`），结果超过 `INT64_MAX` 时饱和到该值。`now()` 不抛异常，也不
挂起，任何上下文都能调用，包括诊断代码和完成回调。

分辨率就是后端 tick：同一任务在两个挂起点之间的连续语句读到同一个 `now()`，因为当前进程运行
期间仿真时间不前进。在 `sleep` 两侧各读一次，得到的是流逝的 tick 时间，不是宿主花掉的墙上时间。

## `wait_until()`

```cpp
void wait_until(time_point deadline);
```

挂起调用者，直到后端时间到达 `deadline`。它是 `sleep` 的绝对时刻形式：`wait_until(now() + d)`
与 `sleep(d)` 落在同一个 tick。截止时间等于或早于 `now()` 时**不挂起**直接返回，连零时长让出
都没有。想让别的就绪任务先跑，写 `sleep(0_fs)`。

`wait_until` 基于事件，是叶子等待，任务上下文之外也能调用。在任务上下文里，等待期间被取消，
`CancelledError` 就在这次调用抛出。

## 示例

```cpp
#include <cstdint>
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(pacing_demo) {
  const duration period = 100_ns;
  const duration total = 8 * period;

  // 截止时间是 time_point，不是 duration。
  const time_point deadline = now() + total;

  int ticks = 0;
  while (now() + period <= deadline) {
    wait_until(now() + period);
    ++ticks;
  }

  // 每轮正好挂起一个周期：800 ns / 100 ns = 8。
  if (ticks != 8) throw std::logic_error("pacing_demo: expected 8 periods");
}
```

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `duration` 算术 | 结果超出 `int64` 飞秒 | `std::overflow_error` |
| `duration` 除法 | 除数为 `0` | `std::domain_error` |
| `duration` 字面量 | 数值超出 `int64` 飞秒 | 编译错误 |
| `wait_until` | 等待期间任务被取消 | `CancelledError` |

挂起点位于仿真器栈帧之内时——例如在 `import "DPI-C"` 里发起阻塞调用——这次等待仍有归属，
也仍可取消，但 `CancelledError` 必须在 import 返回前接住：异常不允许穿过 import。参见
[架构](../architecture.md#weave-管不到的挂起外部阻塞与无主等待)。

## 相关

- [Tasks](task.md)：`sleep`、取消与终态。
- [概念：仿真时间](../concepts.md#时间一律是仿真时间)：时间模型。
- [asyncio](../asyncio.md)：与 `loop.time()`、`loop.call_at` 的对应关系。
