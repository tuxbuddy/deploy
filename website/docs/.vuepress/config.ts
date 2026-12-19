import { viteBundler } from '@vuepress/bundler-vite'
import { defaultTheme } from '@vuepress/theme-default'
import { defineUserConfig } from 'vuepress'

export default defineUserConfig({
  // lightningcss（vite 默认压缩器）与 vuepress rc 主题 CSS 不兼容，关闭 CSS 压缩
  bundler: viteBundler({
    viteOptions: {
      build: { cssMinify: false },
    },
  }),

  lang: 'zh-CN',
  title: 'TuxManage',
  description:
    'TuxBuddy manage 套件：控制面 manage-service、多发行版 manage-agent、控制台与私有软件仓库的部署与文档',
  base: '/manage/',
  head: [['link', { rel: 'icon', href: '/manage/logo.svg' }]],

  theme: defaultTheme({
    logo: '/logo.svg',
    repo: 'tuxbuddy/manage',
    navbar: [
      { text: '文档索引', link: '/guide/' },
      { text: '快速开始', link: '/guide/deploy-docker' },
      { text: '用户指南', link: '/user-guide/' },
      { text: '参考', link: '/reference/api-overview' },
      { text: 'FAQ', link: '/guide/faq' },
      { text: 'GitHub', link: 'https://github.com/tuxbuddy/manage' },
    ],
    sidebar: {
      '/': [
        {
          text: '入门',
          children: [
            '/guide/',
            '/guide/quickstart',
            '/guide/deploy-docker',
            '/guide/deploy-k8s',
            '/guide/deploy-systemd',
            '/guide/agent-install',
          ],
        },
        {
          text: '架构',
          children: ['/guide/architecture', '/guide/relay'],
        },
        {
          text: '用户指南',
          children: [
            '/user-guide/',
            '/user-guide/projects',
            '/user-guide/instances',
            '/user-guide/repositories',
            '/user-guide/operations',
            '/user-guide/monitoring',
            '/user-guide/alerts',
            '/user-guide/vulns',
            '/user-guide/terminal',
            '/user-guide/relay',
          ],
        },
        {
          text: '参考',
          children: [
            '/guide/config',
            '/reference/api-overview',
            '/reference/data-model',
            '/guide/release',
            '/guide/migration',
            '/guide/legacy-compat',
          ],
        },
        {
          text: '运维与开发',
          children: ['/guide/runbook', '/guide/development'],
        },
        {
          text: 'FAQ',
          children: ['/guide/faq'],
        },
      ],
    },
  }),
})
