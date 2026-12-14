# 测试注册

**头文件：** `<weave/test.hpp>`

`WEAVE_TEST` 把一个 C++ 函数注册为测试。后端引导代码在一个根任务里串行运行所有已注册测试；
有测试失败，整轮就失败。没有测试框架、没有 fixture、没有命令行选择——测试就是一个协程体加一个
异常。

## 一览

| 符号 | 用途 |
|---|---|
| `WEAVE_TEST(name)` | 声明并注册一个测试函数 |
| `register_test(name, fn)` | 宏所调用的注册函数 |
| `test_fn` | `void (*)()`——测试体类型 |

## 声明

```cpp
namespace weave {

using test_fn = void (*)();
bool register_test(std::string name, test_fn fn);

}  // namespace weave

#define WEAVE_TEST(name) \
  static void name(); \
  static const bool name##_weave_registered_ = ::weave::register_test(#name, &name); \
  static void name()
```

`WEAVE_TEST(name)` 展开成三样东西：一个前置声明，一个文件作用域 `static const bool`（初始化时
完成注册），再加紧随其后的函数定义。它必须出现在命名空间作用域，不能写在函数或类里。函数体是
普通函数体，但运行 **在一个任务里**：阻塞原语、`create_task`、`await`、取消都可用。
`register_test` 是公开的，自定义测试框架可以不用宏直接注册；它的返回值只是为了让静态初始化有
东西可初始化，恒为 `true`。

测试名就是映射的键。重名会合并：先注册的生效，后注册的被忽略，且没有诊断。请保持名字唯一——
同一个二进制里两个 `WEAVE_TEST(foo)` 会静默地只产生一个测试。

## 执行模型

后端引导先建一个名为 `"weave_root"` 的根任务，再为每个已注册测试各建一个子任务，逐个
await：

- 测试**串行**运行，按名字升序（注册表是 `std::map`）；
- 测试从当前仿真时间开始，一直跑到阻塞为止；中间不会被打断，根任务在下一个测试开始前汇合它的
  任务；
- 正常返回的测试是 `DONE`；抛异常的测试是 `FAILED`；被取消的测试是 `CANCELLED`；
- `FAILED` 或 `CANCELLED` 的测试让整轮失败——根任务不会正常完成。

根任务会汇合测试任务，所以测试里创建却未 await 的任务可能活过该测试，在下一个测试期间落地。
这是合法的；它的失败由"从未取走"告警报告（见下），不由创建它的测试报告。设计测试时，让每个
子任务都被 await 或收干净。

每个测试之后，根任务调用 `debug::take_unretrieved_failures()`，为每个 FAILED 且异常无人取走的
任务打印一行 `[WARN]`：

```text
[WARN] task 7 'worker': exception was never retrieved: boom
```

与 asyncio 的告警一样，这**不会**让整轮失败。它写出任务名与 `what()`；一个失败且无人 await 的
任务恰好出现一次，就夹在创建它的测试的 `[PASS]`/`[FAIL]` 行与下一个测试输出之间。

## 返回码

引导代码返回根任务的终态：

| 根任务状态 | 进程退出码 |
|---|---|
| `DONE` | `0` |
| `FAILED` | `1` |
| `CANCELLED` | `2` |
| 根任务未结束 | `-1` |

注册表为空时引导同样返回 `-1`：没有测试的一轮不算通过。

## 示例

```cpp
#include <stdexcept>

#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(my_first_test) {
  Event ready;

  Task waiter = create_task("waiter", [&] {
    ready.wait();
  });

  ready.set();
  waiter.await();

  if (!waiter.done()) throw std::logic_error("my_first_test: waiter did not finish");
}
```

测试体是任务上下文，所以 `create_task`、`Event::wait`、`Task::await` 都合法。失败就是抛异常，
没有要学的断言宏。

## `weave::sc::run()`

```cpp
// <weave/sc.hpp>
namespace weave::sc {
int run();
}
```

SystemC 的引导：创建根任务、运行已注册测试、驱动仿真直到整轮停止，并返回根任务状态
（`0` 通过、`1` 失败、`2` 取消）。在 `sc_main` 里调用并原样返回：

```cpp
int sc_main(int, char**) { return weave::sc::run(); }
```

`sc_main` 必须带 C 链接。SVDPI 侧没有 `main`：它的引导入口是包里的
`weave_run` 任务，两条路径跑同一个注册表。

## 运行测试

测试由后端引导运行，不由 `main` 运行：

```bash
# SystemC 后端
xmake f --backend=systemc
xmake run weave_smoke_sc

# SVDPI 后端（需要仿真器；支持 VCS）
xmake f --backend=svdpi
xmake run weave_smoke_svdpi_vcs
```

协议层面的结果就是上面的进程退出码；`[PASS]`/`[FAIL]` 行由套件自己的 case 打印，
`WEAVE_TEST` 自己不打。

## 失败

| 情况 | 结果 |
|---|---|
| 测试抛异常 | 该测试 `FAILED`；整轮退出 `1` |
| 测试被取消 | 该测试 `CANCELLED`；整轮退出 `2` |
| 子任务失败且无人取走 | 打印 `[WARN]`；整轮仍通过 |
| `WEAVE_TEST` 重名 | 后注册的被忽略；先注册的函数体运行 |
| 没有注册测试 | 引导返回 `-1` |

## 相关

- [Task](task.md)：测试体所在的生命周期。
- [Debug](debug.md)：`[WARN]` 背后的 `take_unretrieved_failures`。
- [SystemVerilog API](./sv.md)：SVDPI 侧的 `weave_run` 引导。
