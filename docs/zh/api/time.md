# Time

**头文件：** `<weave/time.hpp>`

weave 的仿真时间一律用有符号 64 位整数计**飞秒**。`duration` 是一段跨度，`time_point` 是距
仿真起点（`t = 0`）的绝对时刻，`now()` 读取后端时钟。API 里所有截止时间和超时都用这两个类型
表达，延迟跨过接口时不会变成单位不明的裸整数。

## 概览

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

`wait_until` 是叶子等待。任务能调用它，无主进程（testbench 进程）也能调用。无主的那次等待
取消不了。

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

`duration(n)` 是裸计数入口：`n` 就是飞秒。它是留给互操作用的，手里的值本来就以飞秒计。日常代码
不这么写，单位写在调用处，例如 `300_ns`、`n * 1_fs`；零不需要单位，写 `duration{}`。

duration 是**有符号**跨度。`d1 - d2` 可以为负，这合法，也常用来表示偏移。负的 duration 交给
`sleep`、`wait_for` 或带界的 `wait`，一律按 0 tick 处理。该类型从不回绕：

- `+`、`-`、一元 `-`、`*`、`/` 的结果掉出 `[INT64_MIN, INT64_MAX]` 飞秒，就抛
  `std::overflow_error`。
- 除数为 0 抛 `std::domain_error`，比例形式 `d1 / d2` 也一样。
- 所有运算符都是 `constexpr`。常量表达式里溢出就是**编译错误**，不会拖到运行期。
- 编译期不支持浮点缩放：`d * 1.5` 编译不过。要比例就留在整数域，写 `n * d / 8`，两端算出的
  值才一致。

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
跨度，返回类型因此不同。`duration` 之间直接比大小。不存在从 `duration` 到 `time_point` 的
隐式转换。

### 可表示范围

上限是 `INT64_MAX` 飞秒，约 2 小时 33 分 43 秒仿真时间。字面量运算符在编译期就拒绝越界值。
各单位的最大字面量如下：

| 字面量 | 最大值 |
|---|---|
| `_fs` | `9223372036854775807_fs` |
| `_ps` | `9223372036854775_ps` |
| `_ns` | `9223372036854_ns` |
| `_us` | `9223372036_us` |
| `_ms` | `9223372_ms` |
| `_s` | `9223_s` |

字面量运算符都在 `weave::literals` 里。它们接受无符号整数，所以负跨度要用一元负号拼出来：
`-5_fs` 就是 `-(5_fs)`。别把负值交给字面量运算符。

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

转换构造函数是**显式**的。`duration` 是一段延迟；如果悄悄把 `5_ms` 当成“t = 5 ms”，这两个
类型分开的意义就没了。写清楚想要哪一个：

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

`time_point - time_point` 得到流逝的 `duration`，可以为负；`time_point ± duration` 得到另一个
时刻。比较比的是时刻。`+`、`-` 和复合赋值在底层飞秒计数溢出时抛 `std::overflow_error`。

## `now()`

```cpp
time_point now() noexcept;
```

按后端 tick 读时钟，两个随附后端都是 1 ps。时钟钳制为**单调不减**：后端查询失败，时钟冻在
上一次观测值（首次成功前为 `0`）；结果超过 `INT64_MAX`，就饱和到该值。`now()` 不抛异常也不
挂起，任何上下文都能调用，诊断代码和完成回调也一样。

分辨率就是后端 tick。当前进程运行期间仿真时间不前进，所以同一个进程在两个挂起点之间的连续
语句读到同一个 `now()`。在 `sleep` 两侧各读一次，读到的是流逝的 tick 时间，不是宿主花掉的
墙上时间。

## `wait_until()`

```cpp
void wait_until(time_point deadline);
```

挂起调用者，直到后端时间走到 `deadline`。它是 `sleep` 的绝对时刻形式：`wait_until(now() + d)`
与 `sleep(d)` 落在同一个 tick。截止时间等于或早于 `now()` 时**不挂起**，连零时长让出都没有。
想让别的就绪任务先跑，写 `sleep(0_fs)`。

`wait_until` 基于事件，是叶子等待，没有任务上下文也能调用。有主任务时，等待期间来的取消
就在这次调用抛出 `CancelledError`。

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

挂起点落在仿真器栈帧里时（例如在 `import "DPI-C"` 内部发起阻塞调用），这次等待仍有归属，也
仍可取消，但 `CancelledError` 必须在 import 返回前接住：异常不许穿过 import。参见
[架构](../architecture.md#weave-管不到的挂起外部阻塞与无主等待)。

## 相关

- [Tasks](task.md)：`sleep`、取消与终态。
- [概念：仿真时间](../concepts.md#时间一律是仿真时间)：时间模型。
- [asyncio](../asyncio.md)：与 `loop.time()`、`loop.call_at` 的对应关系。
