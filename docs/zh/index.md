---
layout: home

hero:
  name: weave
  text: EDA 仿真的 C++ 行为编排层
  tagline: 一套形似 asyncio、基于 SV-DPI 或 SystemC 的 C++ API。
  actions:
    - theme: brand
      text: 开始使用
      link: /zh/getting-started
    - theme: alt
      text: 概念
      link: /zh/concepts
    - theme: alt
      text: API 参考
      link: /zh/api/index
    - theme: alt
      text: GitHub
      link: https://github.com/kpskp77/weave

features:
  - title: 一个任务就是一个仿真进程
    details: 任一 CPU 瞬间只有一个任务在跑，而且只在 weave 内阻塞点挂起。两个阻塞点之间的代码对其他任务而言是原子的，不必加锁。
  - title: 取消是协作式的
    details: CancelledError 在下一个 weave 内阻塞点注入。不抢占，也不会在调用半途杀掉任务。
  - title: 只计仿真时间，不看系统时间
    details: 时长是 int64 飞秒，仿真时间永不倒退。超时走内核自己的定时服务。
  - title: 两套后端，一套 API
    details: SVDPI 对接任意 IEEE 1800 仿真器，SystemC 也行；后端在构建时选定，公共头从不因此分支。
---

## 从哪里开始

- [开始使用](/zh/getting-started)：安装、构建、选择后端、C++17。
- [概念](/zh/concepts)：模型全貌，任务、挂起、时间、取消、失败。
- [C++ ↔ asyncio](/zh/asyncio)：映射表、结构性差异、已知偏差。
- [常见任务](/zh/recipes)：第一个测试、并发、超时、任务之间传数据、共享状态、会合、跨语言边沿、
  完成顺序、取消、挂死诊断。
- [API 参考](/zh/api/)：每个公开头文件一页，列出签名，并点出契约里最容易被误读的部分。
- [架构](/zh/architecture)、[后端](/zh/backends)与[定位](/zh/positioning)：实现为什么长成这样，后端
  对核心负有什么义务，以及 weave 把哪些工作留给别的工具。

仓库的 [README](https://github.com/kpskp77/weave/blob/main/README_zh.md) 是门面：一句话定位、快速
开始，以及最短的安装路径。
