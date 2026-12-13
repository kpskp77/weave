// VitePress configuration for the weave documentation site.
//
// The site renders this directory only. Every English page has a Chinese twin at the mirrored path
// under zh/, so each sidebar spells the same list once per language. A dead cross-reference fails
// the build, which is what makes `just docs-build` the link check for the whole guide.
import { defineConfig } from 'vitepress'

const repo = 'https://github.com/kpskp77/weave'

// GitHub's heading anchor algorithm, so an anchor written for the repository README resolves on the
// site as well (VitePress's default turns CJK punctuation into a separator instead).
const githubSlug = (heading: string) =>
  heading
    .trim()
    .toLowerCase()
    .replace(/[^\p{L}\p{N}\p{M}\s_-]/gu, '')
    .replace(/\s+/g, '-')

// One entry per public header, in include order: en path, en label, zh path, zh label.
const api = [
  ['/guide/time', 'time', '/zh/guide/time', '时间'],
  ['/guide/task', 'tasks', '/zh/guide/task', '任务'],
  ['/guide/event', 'Event and Pulse', '/zh/guide/event', 'Event 与 Pulse'],
  ['/guide/locks', 'Lock, LockGuard, Condition', '/zh/guide/locks', 'Lock、LockGuard、Condition'],
  ['/guide/queue', 'Queue and friends', '/zh/guide/queue', 'Queue 及变体'],
  ['/guide/semaphore', 'Semaphore and guards', '/zh/guide/semaphore', 'Semaphore 及守卫'],
  ['/guide/barrier', 'Barrier', '/zh/guide/barrier', 'Barrier'],
  ['/guide/sync', 'combinators', '/zh/guide/sync', '组合子'],
  ['/guide/debug', 'diagnostics', '/zh/guide/debug', '诊断'],
  ['/guide/sv', 'cross-language edges', '/zh/guide/sv', '跨语言边沿'],
  ['/guide/test', 'tests and bootstrap', '/zh/guide/test', '测试与启动'],
]

const enSidebar = [
  {
    text: 'User guide',
    items: [
      { text: 'Concepts and terminology', link: '/user-guide' },
      { text: 'Tasks', link: '/guide/tasks' },
    ],
  },
  {
    text: 'API reference',
    items: api.map(([link, text]) => ({ text, link })),
  },
  {
    text: 'Design',
    items: [
      { text: 'Architecture', link: '/architecture' },
      { text: 'Backends', link: '/backends' },
    ],
  },
]

const zhSidebar = [
  {
    text: '用户指南',
    items: [
      { text: '概念与术语', link: '/zh/user-guide' },
      { text: '常见任务', link: '/zh/guide/tasks' },
    ],
  },
  {
    text: 'API 参考',
    items: api.map(([, , link, text]) => ({ text, link })),
  },
  {
    text: '设计',
    items: [
      { text: '架构', link: '/zh/architecture' },
      { text: '后端', link: '/zh/backends' },
    ],
  },
]

export default defineConfig({
  title: 'weave',
  description: 'An asyncio-shaped C++ API for orchestrating behaviour beside EDA simulation kernels',
  // A project Pages site is served from /weave/; local dev and preview serve from /.
  base: process.env.VP_BASE ?? '/',
  cleanUrls: true,
  lastUpdated: true,
  // The Chinese README is the twin of the repository root README.md, which this site does not
  // publish; it stays in the tree for GitHub readers.
  srcExclude: ['zh/README.md'],
  markdown: {
    languageAlias: { systemverilog: 'verilog' },
    anchor: { slugify: githubSlug },
  },

  locales: {
    root: {
      label: 'English',
      lang: 'en-US',
      themeConfig: {
        nav: [
          { text: 'Guide', link: '/user-guide', activeMatch: '/user-guide|/guide/' },
          { text: 'Architecture', link: '/architecture' },
          { text: 'Backends', link: '/backends' },
        ],
        sidebar: enSidebar,
        outline: { label: 'On this page', level: [2, 3] },
        editLink: { pattern: `${repo}/edit/main/docs/:path`, text: 'Edit this page on GitHub' },
        docFooter: { prev: 'Previous', next: 'Next' },
        lastUpdated: { text: 'Last updated' },
        returnToTopLabel: 'Back to top',
        sidebarMenuLabel: 'Menu',
        darkModeSwitchLabel: 'Theme',
        langMenuLabel: 'Change language',
      },
    },
    zh: {
      label: '简体中文',
      lang: 'zh-CN',
      link: '/zh/',
      themeConfig: {
        nav: [
          { text: '指南', link: '/zh/user-guide', activeMatch: '/zh/user-guide|/zh/guide/' },
          { text: '架构', link: '/zh/architecture' },
          { text: '后端', link: '/zh/backends' },
        ],
        sidebar: zhSidebar,
        outline: { label: '本页内容', level: [2, 3] },
        editLink: { pattern: `${repo}/edit/main/docs/:path`, text: '在 GitHub 上编辑此页' },
        docFooter: { prev: '上一页', next: '下一页' },
        lastUpdated: { text: '最后更新' },
        returnToTopLabel: '回到顶部',
        sidebarMenuLabel: '目录',
        darkModeSwitchLabel: '主题',
        langMenuLabel: '切换语言',
      },
    },
  },

  themeConfig: {
    socialLinks: [{ icon: 'github', link: repo }],
    search: { provider: 'local' },
  },
})
