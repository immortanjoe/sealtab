# SealTab

[![CI](https://github.com/immortanjoe/sealtab/actions/workflows/ci.yml/badge.svg)](https://github.com/immortanjoe/sealtab/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/immortanjoe/sealtab)](https://github.com/immortanjoe/sealtab/releases)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](LICENSE)

[English](README.md) | [简体中文](README.zh-CN.md)

**SealTab** 是一个面向 macOS 的超轻量、断网保护（Fail-Closed）容器化浏览器封装方案（基于 OrbStack / Docker + Mihomo TUN）。

它将 Chromium 运行在极简 Linux 容器内，并强制接管全部出站流量走 Mihomo 代理隧道——无需运行笨重的桌面虚拟机，即可获得进程、浏览器数据与网络出口的隔离体验。双镜像均原生支持 Apple Silicon（`linux/arm64`）与 Intel（`linux/amd64`），无需 Rosetta 转译。

## 核心特性

- **极致轻量与 Apple Silicon 原生支持**：依托 OrbStack 原生 Apple Virtualization 微虚拟机与 `arm64` 原生镜像，按需占用内存，停止后近乎零消耗。
- **断网保护（Fail-Closed）**：浏览器容器通过 `network_mode: service:mihomo` 完全绑定到代理容器网卡，规则中不设 `DIRECT` 兜底；代理节点断开或容器停止时立即断网，绝不回退到宿主机直连。
- **防 DNS / IPv6 泄露**：容器层直接禁用 IPv6，DNS 经由 Mihomo Fake-IP + DoH 走代理隧道解析，并内置 `proxy-server-nameserver` 用于启动时解析节点域名。
- **内置代理 Web 面板**：默认在 `127.0.0.1:9090/ui` 暴露 Mihomo Web UI（MetacubeXD），运行 `sealtab ui` 即可在浏览器里切换节点、测延迟与查看实时连接。
- **低宿主机痕迹**：浏览器进程、Cookie、历史记录和插件均封闭在容器内，支持 `sealtab wipe` 一键彻底清空，同时保留独立文件交换目录。

## 环境要求

- macOS（Apple Silicon 或 Intel），推荐安装 [OrbStack](https://orbstack.dev/)：
  ```bash
  brew install --cask orbstack
  open -a OrbStack
  ```
- 一个 [Mihomo](https://github.com/MetaCubeX/mihomo) 支持的代理节点（与 Clash Verge / Mihomo 的 `proxies:` 配置完全兼容，支持 Shadowsocks / VLESS / Trojan / Hysteria2 / WireGuard 等）。

## 快速开始

1. 克隆仓库并链接 CLI：
   ```bash
   git clone https://github.com/immortanjoe/sealtab.git
   cd sealtab
   chmod +x bin/sealtab
   ln -sf "$(pwd)/bin/sealtab" /opt/homebrew/bin/sealtab
   ```
   *（Intel Mac 可链接至 `/usr/local/bin/sealtab`。）*

2. 初始化本地配置目录：
   ```bash
   sealtab init
   ```

3. 编辑 `~/.sealtab/mihomo/config.yaml`，将 `proxies:` 下的占位配置替换为你的真实代理节点。

4. 启动并验证出口 IP：
   ```bash
   sealtab up
   sealtab check
   sealtab open
   ```
   *（如音视频或剪贴板需要 HTTPS 安全上下文，可直接访问 `https://127.0.0.1:3001` 并信任本地自签证书；运行 `sealtab ui` 可打开 Mihomo 代理管理面板。）*

## 文件上传与下载

SealTab 将宿主机的 `~/.sealtab/shared` 独立挂载为容器内的 `/config/Downloads`：

- **下载文件**：容器内 Chromium 下载的文件会直接落到 macOS 宿主机的 `~/.sealtab/shared` 目录。
- **上传文件**：将宿主机文件放入 `~/.sealtab/shared`，在容器内 Chromium 的文件选择弹窗中选择 `/config/Downloads` 下的对应文件即可上传。
- **独立防误删**：执行 `sealtab wipe` 只会清空 `~/.sealtab/profile`（Cookie、历史、缓存），不会删除 `~/.sealtab/shared` 中的文件。

## 常用命令

| 命令 | 说明 |
| :--- | :--- |
| `sealtab init` | 初始化 `~/.sealtab` 目录并生成 Fail-Closed 代理模板 |
| `sealtab up` | 启动 Mihomo 代理容器与隔离 Chromium 容器 |
| `sealtab down` | 停止并移除容器（保留配置、浏览器数据与共享文件） |
| `sealtab open` | 在宿主机浏览器中打开 `http://127.0.0.1:3000` |
| `sealtab ui` | 在宿主机浏览器中打开 Mihomo 管理面板（`http://127.0.0.1:9090/ui`） |
| `sealtab check` | 从容器内部检测出口 IP，验证代理是否生效 |
| `sealtab status` | 查看容器运行状态 |
| `sealtab logs [service]` | 查看 `mihomo` 或 `chromium` 实时日志 |
| `sealtab wipe` | 停止容器并清空浏览器 Profile（保留 `~/.sealtab/shared` 共享文件） |

### 环境变量

| 变量名 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `SEALTAB_HOME` | `~/.sealtab` | 存放代理配置、浏览器 Profile 与 `shared/` 共享目录的根路径 |
| `SEALTAB_PORT` | `3000` | 本地 Selkies Web UI 的 HTTP 访问端口 |
| `SEALTAB_HTTPS_PORT` | `3001` | 本地 Selkies Web UI 的 HTTPS 访问端口（支持 WebCodecs / 音视频） |
| `SEALTAB_UI_PORT` | `9090` | 本地 Mihomo Web UI 管理面板端口 |
| `SEALTAB_TZ` | `Asia/Shanghai` | 容器时区 |

## 隔离范围说明

SealTab 提供容器级别的浏览器进程、本地浏览数据（Cookie、缓存、历史记录）及出站网络命名空间隔离。它仅在标准容器边界内工作，不改变宿主机操作系统层面的权限模型与系统可见性。

## 许可协议

MITNC-1.0 (MIT + NO CLAUDE) © SealTab Contributors — 详见 [LICENSE](LICENSE)。
