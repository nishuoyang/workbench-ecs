# 发布流程与 CI

> 适用版本：workbench-ecs 1.0.x。本页说明仓库自带的一键发布脚本与两个 GitHub Actions 工作流；免 token 的 trusted publishing 入口已搬到 `nishuoyang/dsh-workbench-ecs`。

- [scripts/release.ps1](#scriptsreleaseps1)
- [预检与断点续跑](#预检与断点续跑)
- [CI 工作流](#ci-工作流)
- [npm 与 GitHub Packages 的关联](#npm-与-github-packages-的关联)
- [常见问题](#常见问题)

## scripts/release.ps1

仓库自带一键发布脚本，固化「版本校验 → CHANGELOG 校验 → 版本号改写 → 提交 → 打标签 → 推送 → CI 自动发布」：

```powershell
.\scripts\release.ps1 -DryRun              # 先预演：只检查，不产生改动
.\scripts\release.ps1 -Version 1.0.3       # 改版本号并发布
.\scripts\release.ps1                      # 发布 package.json 里的当前版本
.\scripts\release.ps1 -Resume              # 上次中断后续跑
.\scripts\release.ps1 -SkipPush            # 只本地提交 + 打标签
.\scripts\release.ps1 -LocalPublish        # 本地 npm publish + 创建 GitHub Release
.\scripts\release.ps1 -LocalPublish -SkipGitHub -Yes
```

默认模式是 **CI 驱动**：脚本只负责版本号、`CHANGELOG.md`、提交与标签；推送后由 `.github/workflows/release.yml` 完成 npm 发布与 GitHub Release。这样即使脚本在 Windows 本地执行，也不需要本地配置 npm / gh 凭据。

`-LocalPublish` 是参照 dsh-wallpaper-bg 的完整本地流程：脚本自己 `npm publish`、轮询注册表可见性、创建带 tarball 附件的 GitHub Release。**不要和 tag 触发的 `release.yml` 同时走**，否则两个渠道会抢同一个版本号；要用本地模式就给脚本加 `-SkipPush`，或临时停用 `release.yml` 的 tag 触发。

## 预检与断点续跑

预检会拒绝重复发布（本地 / 远端已有标签、npm 上已有该版本），校验 `CHANGELOG.md` 已写好对应版本条目——Release 说明直接取自该条目。另有 `-Message` / `-Yes` / `-NpmWaitSeconds` 可选参数。

`npm publish` 成功后注册表要几十秒到几分钟才可见，所以本地模式会轮询等待（默认 300 秒）而不是查一次就中断；等不到只会警告并继续创建 GitHub Release，Release 这一步是幂等的（已存在则补传附件）。

万一流程中断，用 `-Resume` 续跑：它要求工作区干净、标签指向 HEAD，跳过已经成功的提交 / 打标签 / 推送 / 发布步骤。

> 发版前请把 `CHANGELOG.md` 里的 `## [未发布]` 改成 `## [1.0.3] - YYYY-MM-DD`（版本号必须与 `package.json` 一致）。

## CI 工作流

| 工作流 | 文件 | 触发 | 作用 |
| --- | --- | --- | --- |
| Release | `release.yml` | 推送 `v*` 标签 | 校验版本与 CHANGELOG → `npm publish --provenance` → 确认真正上架 → 创建 GitHub Release（从 CHANGELOG 提取说明并附 npm tarball） |
| Mirror to GitHub Packages | `publish-github-packages.yml` | GitHub Release 发布后，或手动 | 以 `@nishuoyang/workbench-ecs` 之名镜像发一份到 `npm.pkg.github.com`，让仓库右侧 **Packages** 区块列出本包 |

`release.yml` 默认使用仓库 secret `NPM_TOKEN`（granular access token，权限 `Packages: read and write`）。

免 token 的 trusted publishing 入口在另一个仓库：**[nishuoyang/dsh-workbench-ecs](https://github.com/nishuoyang/dsh-workbench-ecs)** 的 `.github/workflows/publish-npm.yml`。它检出 `nishuoyang/workbench-ecs` 的源码来发布 `workbench-ecs` 包，不会把两个包搞混。首次使用前在 npmjs.com 上配置一次：

1. 打开 https://www.npmjs.com/package/workbench-ecs
2. Settings → Trusted Publisher → GitHub Actions
3. Owner: `nishuoyang`，Repository: `dsh-workbench-ecs`，Workflow filename: `publish-npm.yml`，Environment 留空
4. 勾选 `Allow npm publish`；`Allow npm dist-tag` 不用勾

配好后在 https://github.com/nishuoyang/dsh-workbench-ecs/actions/workflows/publish-npm.yml 手动运行。它默认只手动触发，**不要和本仓库的 `release.yml` 同时发布同一个版本号**；要走 trusted publishing 就先停用 tag 发布或让 `release.ps1` 使用 `-SkipPush`。注意 provenance 徽章会指向发布方仓库 `dsh-workbench-ecs`，包内容仍来自 `workbench-ecs`。

## npm 与 GitHub Packages 的关联

- npmjs 主包：`workbench-ecs`，地址 https://www.npmjs.com/package/workbench-ecs
- GitHub Packages 镜像：`@nishuoyang/workbench-ecs`，地址 https://github.com/users/nishuoyang/packages
- 两者版本号、仓库地址、描述、homepage / bugs 均来自同一个 `package.json`，镜像工作流只改写包名与 registry，确保发布信息一致。
- GitHub 仓库首页右侧的 **Packages** 只显示 GitHub Packages / ghcr.io 里的包，不会显示 npmjs 上的包；所以必须跑一次镜像工作流才会出现。

首次发布到 GitHub Packages 的包可见性默认是 private，去包页面的 Package settings 改成 public 即可。注意 GitHub Packages 的 npm 源即使包是 public，安装时也必须带 token；对外安装请始终用 npmjs：

```bash
npm install workbench-ecs
```

## 常见问题

- **CI 报 `缺少仓库 secret NPM_TOKEN`**：在 GitHub 仓库 Settings → Secrets and variables → Actions 里新增 `NPM_TOKEN`。
- **npm 12 分阶段发布**：`npm publish` 返回成功不代表版本已公开，registry 上可能只有 `0.0.0-stage` 占位。`release.yml` 会最多等 6 分钟；仍未公开时按报错提示用 `npm stage list` + `npm stage approve <stage-id>` 人工批准（需 2FA）。
- **本地 `-LocalPublish` 提示 npm 未登录 / gh 未登录**：先 `npm login` 与 `gh auth login`，或改用默认的 CI 驱动模式。
- **Release 已存在但没有附件**：重新手动触发对应工作流，或用 `.\scripts\release.ps1 -Resume -LocalPublish` 补传；两个创建 Release 的路径都会检测已有 Release 并 `--clobber` 补附件。
