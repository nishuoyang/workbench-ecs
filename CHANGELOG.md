# 变更记录

本文件记录 workbench-ecs 的用户可见变更。格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)。

> 发版时把下面的 `## [未发布]` 改成 `## [x.y.z] - YYYY-MM-DD`。`scripts/release.ps1` 与 `.github/workflows/release.yml` 都要求存在对应版本条目，GitHub Release 说明直接取自该条目。

## [未发布]

## [1.0.2] - 2026-11-14

### 修复

- 服务器版本改为从 `package.json` 读取（`src/server.mjs`），避免代码内硬编码版本号与包版本漂移。

### 变更

- 发布流程增加 npm 真正上架的轮询确认，避免 npm 分阶段发布（staged publishing）造成 CI 假绿。

## [1.0.1] - 2026-11-14

### 修复

- 上传 / 下载的进度帧折叠改用上游 `PROGRESS_FRAME_RE` 语义，不再出现 `⠋ Preparing...` 之类的残留。
- `ecs_session list` 在没有活动会话时归一为 `{sessions: [], count: 0}`，而不是 CLI 原样的 `null`。

## [1.0.0] - 2026-11-14

### 新增

- 把 `dsh-workbench-ecs` v0.9.0 移植为 WorkBuddy 的零依赖 Node.js MCP 服务器（`src/server.mjs`，stdio 传输）。
- 提供 8 个工具：`ecs_list` / `ecs_find` / `ecs_exec` / `ecs_log` / `ecs_upload` / `ecs_download` / `ecs_diagnose` / `ecs_session`，复用本机阿里云 Workbench CLI 凭据，无需公网 IP 或 SSH 密钥。
- 保留破坏性命令 fail-closed 守卫、`read_only` 护栏、远端超时结算为 `exit_code=124`、上传 sha256 校验等原有语义。
- 新增冒烟测试 `scripts/smoke.mjs` 与 GitHub Actions CI（Ubuntu / Windows，Node 18 / 20 / 22）。
- 新增 tag 触发的发布工作流：校验版本号一致性 → `npm publish --provenance` → 创建 GitHub Release。
