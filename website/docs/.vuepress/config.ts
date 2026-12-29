import { viteBundler } from '@vuepress/bundler-vite'
import { defaultTheme } from '@vuepress/theme-default'
import { defineUserConfig } from 'vuepress'

export default defineUserConfig({
  bundler: viteBundler({
    viteOptions: {
      // Keep VuePress virtual modules inside the SSR bundle.
      ssr: { noExternal: [/^@vuepress\//, /^vuepress(\/|$)/] },
    },
  }),

  lang: 'zh-CN',
  title: 'TuxBuddy Deploy',
  description:
    'Manage 集中运维、Ark CMDB 接入与独立 AI 套件安装文档',
  base: '/deploy/',
  head: [['link', { rel: 'icon', href: '/deploy/logo.svg' }]],

  theme: defaultTheme({
    logo: '/logo.svg',
    navbar: [
      { text: '文档索引', link: '/guide/' },
      { text: '快速开始', link: '/guide/deploy-docker' },
      { text: '用户指南', link: '/user-guide/' },
      { text: '参考', link: '/reference/api-overview' },
      { text: 'FAQ', link: '/guide/faq' },
      { text: 'GitHub', link: 'https://github.com/tuxbuddy/deploy' },
    ],
    sidebar: {
      '/': [
        {
          text: '入门',
          items: [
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
          items: ['/guide/architecture', '/guide/20-zeus-sso', '/guide/relay'],
        },
        {
          text: '用户指南',
          items: [
            '/user-guide/',
            '/user-guide/projects',
            '/user-guide/instances',
            '/user-guide/repositories',
            '/user-guide/operations',
            '/user-guide/monitoring',
            '/user-guide/alerts',
            '/user-guide/first-diagnosis',
            '/user-guide/vulns',
            '/user-guide/baseline',
            '/user-guide/terminal',
            '/user-guide/relay',
          ],
        },
        {
          text: '参考',
          items: [
            '/guide/config',
            '/reference/api-overview',
            '/reference/data-model',
            '/guide/release',
            '/guide/panel-readiness',
            '/guide/panel-recovery',
            '/guide/migration',
          ],
        },
        {
          text: '运维与开发',
          items: ['/guide/runbook', '/guide/incident-duty', '/guide/security-events', '/guide/20-deploy-log', '/guide/development'],
        },
        {
          text: 'FAQ',
          items: ['/guide/faq'],
        },
      ],
    },
  }),
})
