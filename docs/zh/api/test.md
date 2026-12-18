# 测试

**头文件：** `<weave/test.hpp>`

`WEAVE_TEST` 把一个 C++ 函数注册成测试。后端引导入口先建一个根任务，
在它里面串行跑完所有已注册测试；只要有一个测试失败，整轮就失败。这里没有测试框架，没有 fixture，
也不能从命令行挑测试——一个测试就是一个协程体，外加一次异常。

## 速览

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

`WEAVE_TEST(name)` 展开成三段：一句前置声明、一段在静态初始化时完成注册的代码，以及紧随其后的
函数定义。宏只能写在命名空间作用域，不能塞进函数或类里。函数体是普通的函数体，但它运行**在任务
里**：阻塞原语、`create_task`、`await`、取消在这里都能用。`register_test` 是公开的，自定义 harness
可以绕过宏直接注册；它恒返回 `true`。

测试名就是映射的键。重名只保留先注册的那一个：后一个被忽略，也不报诊断。
请让名字唯一——同一个二进制里写两个 `WEAVE_TEST(foo)`，只会静默地产生一个测试。

## 执行模型

后端引导入口先建一个名为 `"weave_root"` 的根任务，再在它里面给每个已注册测试建一个子任务，
逐个 await：

- 测试**串行**运行，按名字升序（注册表是 `std::map`）；
- 测试从当前仿真时刻开始，一直跑到自己阻塞为止；中途没有任何抢占，下一个测试开始时，
  它那个任务一定已经汇合；
- 正常返回的测试记为 `DONE`，抛异常的记为 `FAILED`，被取消的记为 `CANCELLED`；
- `FAILED` 或 `CANCELLED` 会让整轮失败——根任务再也走不到正常完成。

根任务只汇合每个测试自身的任务，不会取消或汇合测试里创建却没 await 的子任务。所以测试任务
返回后，这个子任务可能仍在运行，甚至在后一个测试运行期间进入终态（落地）。这合法；它的失败
由那条“异常从未被取走”的告警报告（见下），不由创建它的测试报告。只有一个测试时没有“后一个测试”：
子任务若在 `weave_root` 结束前落地，仍会被最后一次告警扫描看到；根任务结束时仍挂着的子任务
则随本轮运行结束，不会再落地。不需要让每个子任务都被 await：子任务可以比创建者活得更久，
也可以一直挂到本轮运行结束。它用到的状态必须由自己持有或共享；根任务结束时仍挂着的子任务
不会展开栈帧，局部对象的析构函数也不会执行。

每个测试结束后，根任务扫描未取走的异常，为每个 FAILED 且异常无人取走的任务输出一条告警：

```text
[           0 ps][weave.registry][warning] task 7 'worker': exception was never retrieved: boom
```

所有结果输出都走 `simlog`：`[PASS]`/`[FAIL]` 和套件汇总用 `weave.test`，未取走异常告警和整轮
结论行用 `weave.registry`。因此 `SIMLOG_LEVEL` 跟管其他诊断一样管它们。

这条警告只用于诊断：它**不**会让整轮失败，与测试自身的 `[FAIL]` 不同。跟 asyncio 的告警一样，
它会写出任务名和 `what()`；一个失败又没人 await 的任务只出现一次，夹在创建它的那个测试的
`[PASS]`/`[FAIL]` 行与下一个测试的输出之间。

## 返回码

引导入口返回根任务的终态：

| 根任务状态 | 进程退出码 |
|---|---|
| `DONE` | `0` |
| `FAILED` | `1` |
| `CANCELLED` | `2` |
| 根任务未结束 | `-1` |

注册表为空时同样返回 `-1`：一个测试都没跑，不算通过。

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

测试体本身就是任务上下文，`create_task`、`Event::wait`、`Task::await` 在这里都合法。
失败就是抛异常，没有别的断言宏要学。

## 后端引导入口

两个后端驱动同一个测试注册表，返回的都是根任务的状态。在 harness 里调用对应后端的入口：

### `weave::sc::run()`

```cpp
// <weave/sc.hpp>
namespace weave::sc {
int run();
}
```

SystemC 侧的引导入口：建根任务，跑已注册测试，驱动仿真直到整轮停下，再返回根任务的状态（`0`
通过、`1` 失败、`2` 取消）。在 `sc_main` 里调用它，把返回值原样交出去：

```cpp
int sc_main(int, char**) { return weave::sc::run(); }
```

`sc_main` 必须带 C 链接。

### `weave_run`

SVDPI 侧的引导入口。testbench import `weave_pkg`，在 `initial` 进程里调用它；这一侧没有 `main`：

```systemverilog
task automatic weave_run(output int status);
```

它先引导 C++：创建根任务并 spawn，由根任务跑已注册的测试。随后挂起 testbench 进程，直到根任务
进入终态，再交回落地状态：`0` 通过、`1` 失败、`2` 被取消。testbench 只检查 `status`：

```systemverilog
initial begin
  automatic int status;
  weave_run(status);
  if (status != 0) $fatal(1);
end
```

这是这一侧唯一没有界限的等待：跑到运行结束为止。

## 运行测试

测试由后端引导入口来跑，`main` 不参与：

```bash
# SystemC 后端
xmake f --backend=systemc
xmake run weave_smoke_sc

# SVDPI 后端（需要仿真器；支持 VCS）
xmake f --backend=svdpi
xmake run weave_smoke_svdpi_vcs
```

协议层面的结果就是上面的进程退出码。`[PASS]`/`[FAIL]` 两行由套件自己的 case 写进日志，`WEAVE_TEST`
本身不输出。整轮的结论行——`WEAVE TEST PASSED`，或带上根状态的 `WEAVE TEST FAILED (status=N)`
——由库在根任务落地时经 `simlog` 写出，两个后端输出相同。

## 失败

| 情况 | 结果 |
|---|---|
| 测试抛异常 | 该测试 `FAILED`；整轮退出 `1` |
| 测试被取消 | 该测试 `CANCELLED`；整轮退出 `2` |
| 子任务失败且无人取走 | 输出告警；整轮仍通过 |
| `WEAVE_TEST` 重名 | 后注册的被忽略；先注册的函数体运行 |
| 没有注册测试 | 引导返回 `-1` |

## 相关

- [Task](task.md)：测试体所在的生命周期。
- [Debug](debug.md)：[未取走异常告警](debug.md#未取走异常的告警)。
- [SystemVerilog API](./sv.md)：跨语言边沿、通知和时间辅助函数。
