<#
  workbench-ecs 一键发版（参考 nishuoyang/dsh-wallpaper-bg 的 scripts/release.ps1）
  ==============================================================================
  默认流程（CI 驱动，推荐）：
    版本校验 → CHANGELOG 校验 → 版本号改写 → 提交 → 打标签 → 推送
    → .github/workflows/release.yml 自动发布 npm 并创建 GitHub Release（附 tarball）
    → release published 触发 publish-github-packages.yml 镜像到 GitHub Packages

  也可用 -LocalPublish 走本地全流程（与 dsh-wallpaper-bg 一致）：
    在本地 npm publish + 创建 GitHub Release，再把版本号打标签推送。
    注意：此模式会与 tag 触发的 release.yml 抢版本，二选一使用。

  用法（在仓库根目录执行）：
    .\scripts\release.ps1                        # 发布 package.json 当前版本（CI 驱动）
    .\scripts\release.ps1 -Version 1.0.3         # 先改版本号再发布
    .\scripts\release.ps1 -DryRun                # 只检查、不改动
    .\scripts\release.ps1 -Resume                # 上次中断后继续（跳过已完成步骤）
    .\scripts\release.ps1 -SkipPush              # 只本地提交 + 打标签
    .\scripts\release.ps1 -LocalPublish          # 本地 npm publish + GitHub Release
    .\scripts\release.ps1 -LocalPublish -SkipGitHub   # 只本地发 npm
    .\scripts\release.ps1 -Message "..."         # 自定义提交 / 标签说明
    .\scripts\release.ps1 -NpmWaitSeconds 600    # npm 传播等待上限（默认 300 秒）

  发版前请把 CHANGELOG.md 的 ## [未发布] 改成 ## [x.y.z] - YYYY-MM-DD。
#>
[CmdletBinding()]
param(
  [string]$Version,
  [string]$Message,
  [switch]$DryRun,
  [switch]$Yes,
  [switch]$Resume,
  [switch]$SkipPush,
  [switch]$LocalPublish,
  [switch]$SkipNpm,
  [switch]$SkipGitHub,
  [int]$NpmWaitSeconds = 300,
  [string]$Remote = 'origin',
  [string]$Branch = 'main'
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ---------- 定位仓库根目录 ----------
$repo = $PSScriptRoot
if (-not $repo) { $repo = Split-Path -Parent $MyInvocation.MyCommand.Path }
$repo = (Resolve-Path (Join-Path $repo '..')).Path
Set-Location $repo

function Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Info($msg) { Write-Host "    $msg" }
function Ok($msg) { Write-Host "    [OK] $msg" -ForegroundColor Green }
function Warn($msg) { Write-Host "    [!] $msg" -ForegroundColor Yellow }
function Fail($msg) { Write-Host "`n[x] $msg" -ForegroundColor Red; exit 1 }

# 参数名不能叫 $args（PowerShell 自动变量）；只认退出码，不把 stderr 当失败
function Run($cmd, $argList) {
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { & $cmd @argList } finally { $ErrorActionPreference = $prev }
  if ($LASTEXITCODE -ne 0) { Fail "命令失败（exit $LASTEXITCODE）：$cmd $($argList -join ' ')" }
}

# 清洗 PowerShell 5.1 把原生命令 stderr 包成的 NativeCommandError 噪音
function CleanNative([object[]]$rawLines) {
  $clean = New-Object System.Collections.ArrayList
  foreach ($line in $rawLines) {
    $s = [string]$line
    if ($s -notmatch '\S') { continue }
    $m = [regex]::Match($s, '^\S+\.(?:exe|cmd|bat|ps1)\s*:\s*(?<msg>.*)$')
    if ($m.Success) {
      $msg = $m.Groups['msg'].Value.Trim()
      if ($msg) { [void]$clean.Add($msg) }
      continue
    }
    if ($s -match '^\s*(所在位置|At line)\b' -or
        $s -match '^\s*\+' -or
        $s -match '^\s*(CategoryInfo|FullyQualifiedErrorId)\b') { continue }
    [void]$clean.Add($s.TrimEnd())
  }
  return $clean.ToArray()
}

function NpmQuiet([string[]]$npmArgs) {
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $clean = CleanNative @(& npm @npmArgs 2>&1 | Out-String -Stream)
    $last = if ($clean.Count -gt 0) { $clean[-1].Trim() } else { '' }
    return @{ ok = ($LASTEXITCODE -eq 0); out = $last; lines = $clean }
  } finally { $ErrorActionPreference = $prev }
}

function GhQuiet([string[]]$ghArgs) {
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $clean = CleanNative @(& gh @ghArgs 2>&1 | Out-String -Stream)
    return @{ ok = ($LASTEXITCODE -eq 0); out = (($clean -join "`n").Trim()); lines = $clean }
  } finally { $ErrorActionPreference = $prev }
}

function GitQuiet([string[]]$gitArgs) {
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $clean = CleanNative @(& git @gitArgs 2>&1 | Out-String -Stream)
    return @{ ok = ($LASTEXITCODE -eq 0); out = (($clean -join "`n").Trim()); lines = $clean }
  } finally { $ErrorActionPreference = $prev }
}

function RemoteTagExists([string]$remoteName, [string]$tagName) {
  $last = ''
  for ($i = 1; $i -le 3; $i++) {
    $r = GitQuiet @('ls-remote', '--tags', $remoteName, "refs/tags/$tagName")
    if ($r.ok) { return @{ ok = $true; exists = [bool]($r.out); out = $r.out } }
    $last = $r.out
    Warn "git ls-remote 第 $i 次失败：$last"
    if ($i -lt 3) { Start-Sleep -Seconds (5 * $i) }
  }
  return @{ ok = $false; exists = $false; out = $last }
}

function FirstMatch([object[]]$lines, [string]$pattern) {
  foreach ($l in $lines) { if ([string]$l -match $pattern) { return $Matches[1] } }
  return ''
}
function FirstUrl([object[]]$lines) { return (FirstMatch $lines '^\s*(https?://\S+)\s*$') }
function FirstSlug([object[]]$lines) { return (FirstMatch $lines '^\s*([\w.\-]+/[\w.\-]+)\s*$') }

function NpmVersionVisible([string]$pkgName, [string]$ver) {
  $r = NpmQuiet @('view', "$pkgName@$ver", 'version', '--prefer-online')
  $hit = @($r.lines | Where-Object { ([string]$_).Trim() -eq $ver }).Count -gt 0
  return @{ visible = ($r.ok -and $hit); out = $r.out }
}

function WaitForNpmVersion([string]$pkgName, [string]$ver, [int]$timeoutSeconds) {
  $start = Get-Date
  $deadline = $start.AddSeconds([Math]::Max(0, $timeoutSeconds))
  $attempt = 0
  $delay = 10
  while ($true) {
    $attempt++
    if ((NpmVersionVisible $pkgName $ver).visible) {
      if ($attempt -gt 1) { Ok "npm 已可见 $pkgName@$ver（等待 $([int]((Get-Date) - $start).TotalSeconds) 秒）" }
      return $true
    }
    $left = [int]($deadline - (Get-Date)).TotalSeconds
    if ($left -le 0) { Warn "$timeoutSeconds 秒内 npm 上仍未出现 $pkgName@$ver"; return $false }
    $wait = [Math]::Min($delay, $left)
    Info "npm 传播中：$pkgName@$ver 尚不可见（第 $attempt 次尝试，${left}s 后放弃等待）"
    Start-Sleep -Seconds $wait
    $delay = [Math]::Min($delay * 2, 40)
  }
}

# ---------- 读取版本与仓库信息 ----------
$pkgPath = Join-Path $repo 'package.json'
if (-not (Test-Path $pkgPath)) { Fail "找不到 package.json（当前目录：$repo）" }
$pkg = Get-Content $pkgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$name = $pkg.name
$target = if ($Version) { $Version } else { $pkg.version }
$oldVersion = $pkg.version
$tag = "v$target"

Step "发布目标"
Info "包名    : $name"
Info "版本    : $target$(if ($Version -and $Version -ne $oldVersion) { "（当前 $oldVersion，将改写）" } else { '' })"
Info "标签    : $tag"
Info "模式    : $(if ($LocalPublish) { '本地发布（npm + GitHub Release）' } else { 'CI 驱动（推送 tag 后由 Actions 发布）' })"
Info "仓库    : $repo"
if ($DryRun) { Warn "DryRun 模式：只检查，不产生任何改动" }

# ---------- 预检 ----------
Step "预检"

if ($target -notmatch '^\d+\.\d+\.\d+(-[0-9A-Za-z.\-]+)?$') {
  Fail "版本号格式不合法：$target（应形如 1.2.3 或 1.2.3-beta.1）"
}
Ok "版本号格式合法"

$changelogPath = Join-Path $repo 'CHANGELOG.md'
if (-not (Test-Path $changelogPath)) { Fail '找不到 CHANGELOG.md' }
$changelog = Get-Content $changelogPath -Raw -Encoding UTF8
$escaped = [regex]::Escape($target)
if ($changelog -notmatch "(?m)^##\s+\[$escaped\]") {
  Fail "CHANGELOG.md 里没有 [$target] 条目，请先补写变更说明"
}
Ok "CHANGELOG.md 有 [$target] 条目"

$lines = $changelog -split "`r?`n"
$start = -1
for ($i = 0; $i -lt $lines.Count; $i++) {
  if ($lines[$i] -match "^##\s+\[$escaped\]") { $start = $i; break }
}
$notes = @()
for ($i = $start + 1; $i -lt $lines.Count; $i++) {
  if ($lines[$i] -match '^##\s+\[') { break }
  $notes += $lines[$i]
}
$releaseNotes = ($notes -join "`n").Trim()
if (-not $releaseNotes) { Fail "CHANGELOG.md 的 [$target] 条目是空的" }
Ok "发布说明已提取（$($releaseNotes.Length) 字符）"

# 版本改写必须在标签 / npm 版本检查之前
$needsBump = ($Version -and $Version -ne $oldVersion)
if ($needsBump) {
  if ($DryRun) {
    Step "版本号改写（DryRun 预览）"
    Info "将更新 package.json 的 version 与 README.md 顶部的 > vX.Y.Z 标题"
  } else {
    Step "改写版本号 → $target"
    $pkgText = Get-Content $pkgPath -Raw -Encoding UTF8
    $pkgText = $pkgText -replace ('("version"\s*:\s*)"' + [regex]::Escape($oldVersion) + '"'), ('${1}"' + $target + '"')
    [System.IO.File]::WriteAllText($pkgPath, $pkgText, (New-Object System.Text.UTF8Encoding($false)))

    $readmePath = Join-Path $repo 'README.md'
    if (Test-Path $readmePath) {
      $readme = Get-Content $readmePath -Raw -Encoding UTF8
      $readme = $readme -replace '(?m)^>\s+v\d+\.\d+\.\d+(?:-[0-9A-Za-z.\-]+)?', "> v$target"
      [System.IO.File]::WriteAllText($readmePath, $readme, (New-Object System.Text.UTF8Encoding($false)))
      Ok "README.md → $target"
    }
    $pkg = Get-Content $pkgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($pkg.version -ne $target) { Fail "package.json 版本改写失败：$($pkg.version)" }
    Ok "package.json → $target"
  }
}

$branchRes = GitQuiet @('rev-parse', '--abbrev-ref', 'HEAD')
if (-not $branchRes.ok) { Fail "当前目录不是 git 仓库（或 git 不可用）：`n$($branchRes.out)" }
$branchNow = $branchRes.out
if ($branchNow -ne $Branch) { Fail "当前分支是 $branchNow，发布要求 $Branch（如需强制，请改 -Branch 参数）" }
Ok "分支 $Branch"

$headRes = GitQuiet @('rev-parse', 'HEAD')
if (-not $headRes.ok) { Fail "读取 HEAD 失败：`n$($headRes.out)" }
$headCommit = $headRes.out
if ($Resume) {
  $dirtyNow = @(& git status --porcelain)
  if ($dirtyNow.Count -gt 0) {
    Fail "-Resume 要求工作区干净（上次发布已完成提交），当前仍有 $($dirtyNow.Count) 项未提交改动：`n$($dirtyNow -join "`n")"
  }
  Ok "-Resume：工作区干净"
}

& git rev-parse -q --verify "refs/tags/$tag" > $null 2>&1
if ($LASTEXITCODE -eq 0) {
  if (-not $Resume) { Fail "本地已存在标签 $tag，无法重复发布（若这是上次中断留下的现场，用 -Resume 续跑）" }
  $tagCommit = (& git rev-list -n 1 $tag).Trim()
  if ($tagCommit -ne $headCommit) { Fail "-Resume：标签 $tag 指向 $tagCommit，与 HEAD $headCommit 不一致，不能续跑" }
  Ok "-Resume：标签 $tag 已存在且指向 HEAD"
  $tagLocalExists = $true
} else {
  Ok "本地无标签 $tag"
  $tagLocalExists = $false
}

$remoteCheck = RemoteTagExists $Remote $tag
if (-not $remoteCheck.ok) { Fail "无法查询远端标签（远端 $Remote 不可达？）：`n$($remoteCheck.out)" }
if ($remoteCheck.out) {
  if (-not $Resume) { Fail "远端已存在标签 $tag，无法重复发布（若这是上次中断留下的现场，用 -Resume 续跑）" }
  Ok "-Resume：远端已有标签 $tag"
  $tagRemoteExists = $true
} else {
  Ok "远端无标签 $tag"
  $tagRemoteExists = $false
}

$npmAlreadyPublished = $false
$npmVerified = $false
if ($LocalPublish -and -not $SkipNpm) {
  $published = NpmVersionVisible $name $target
  if ($published.visible) {
    if (-not $Resume) { Fail "npm 上已存在 $name@$target，无法重复发布（若这是上次中断留下的现场，用 -Resume 续跑）" }
    Ok "-Resume：npm 上已有 $target"
    $npmAlreadyPublished = $true
    $npmVerified = $true
  } else {
    Ok "npm 上尚无 $target"
    $who = NpmQuiet @('whoami')
    if (-not $who.ok -or -not $who.out) { Fail 'npm 未登录，请先 npm login' }
    Ok "npm 已登录：$($who.out)"
  }
} elseif (-not $LocalPublish) {
  $published = NpmVersionVisible $name $target
  if ($published.visible -and -not $Resume) { Fail "npm 上已存在 $name@$target，请勿重复发布" }
  if ($published.visible) { Ok "npm 上已有 $target（-Resume，CI 会跳过发布）" } else { Ok "npm 上尚无 $target" }
}

if ($LocalPublish -and -not $SkipGitHub) {
  if (-not (GhQuiet @('--version')).ok) { Fail '未安装 gh CLI，无法创建 GitHub Release（可用 -SkipGitHub 跳过）' }
  if (-not (GhQuiet @('auth', 'status')).ok) { Fail 'gh 未登录，请先 gh auth login（可用 -SkipGitHub 跳过）' }
  Ok "gh CLI 已登录"
}

Step "打包预检（npm pack --dry-run）"
$pack = NpmQuiet @('pack', '--dry-run')
if (-not $pack.ok) { Fail "npm pack 预检失败：`n$($pack.lines -join "`n")" }
$fileCount = ($pack.lines | Select-String -Pattern 'total files' | Select-Object -First 1)
$pkgSize = ($pack.lines | Select-String -Pattern 'package size' | Select-Object -First 1)
if ($fileCount) { Info ($fileCount -join '').Trim() }
if ($pkgSize) { Info ($pkgSize -join '').Trim() }
if (-not (@($pack.lines | Select-String -Pattern 'src/server\.mjs').Count -gt 0)) { Fail '打包内容缺少 src/server.mjs' }
Ok "产物包含 src/server.mjs"

$dirty = (& git status --porcelain)
$dirtyCount = if ($dirty) { @($dirty).Count } else { 0 }
if ($dirtyCount -gt 0) { Info "待提交改动 $dirtyCount 项：" ; @($dirty) | ForEach-Object { Info "  $_" } } else { Info "工作区干净（无待提交改动）" }

if ($DryRun) {
  Step "DryRun 结束"
  Info "预检全部通过，实际执行将依次："
  $n = 0
  if ($needsBump) { $n++; Info "  $n. 改写版本号 → $target（package.json + README.md）" }
  $n++; Info "  $n. git commit（若有改动）"
  $n++; if ($tagLocalExists) { Info "  $n. git tag $tag [已存在，跳过]" } else { Info "  $n. git tag -a $tag" }
  $n++; Info "  $n. git push $Remote $Branch$(if (-not $tagRemoteExists) { '（+ 标签）' })$(if ($SkipPush) { ' [跳过]' })"
  if ($LocalPublish) {
    $n++; Info "  $n. npm publish + 轮询校验（最多 $NpmWaitSeconds 秒）"
    $n++; Info "  $n. gh release create $tag（附 npm tarball，幂等）"
  } else {
    $n++; Info "  $n. GitHub Actions: 校验 → npm publish → GitHub Release → GitHub Packages 镜像"
  }
  exit 0
}

if (-not $Yes) {
  Write-Host ""
  $answer = Read-Host "确认发布 $name@$target ？(y/N)"
  if ($answer -notmatch '^(y|Y|yes|YES)$') { Warn '已取消'; exit 0 }
}

# ---------- 1) 提交 ----------
Step "提交改动"
$dirty = (& git status --porcelain)
if (-not $dirty) {
  Ok '工作区干净，跳过提交'
} else {
  Run 'git' @('add', '-A')
  $commitMsg = if ($Message) { $Message } else { "release: $name@$target" }
  Run 'git' @('commit', '-m', $commitMsg)
  Ok "已提交：$commitMsg"
}

# ---------- 2) 打标签 ----------
Step "创建标签 $tag"
if ($tagLocalExists) {
  Ok "标签已存在且指向 HEAD，跳过：$tag"
} else {
  $tagMsg = if ($Message) { $Message } else { "$name@$target" }
  Run 'git' @('tag', '-a', $tag, '-m', $tagMsg)
  Ok "标签已创建：$tag"
}

# ---------- 3) 推送 ----------
if ($SkipPush) {
  Step "推送"
  Warn '已按 -SkipPush 跳过推送（标签仅存在于本地）'
} else {
  Step "推送提交与标签"
  Run 'git' @('push', $Remote, $Branch)
  if ($tagRemoteExists) { Ok "远端已有标签 $tag，跳过推送标签" } else { Run 'git' @('push', $Remote, $tag) }
  Ok "已推送到 $Remote/$Branch 与 $tag"
}

if ($LocalPublish) {
  # ---------- 4) 本地发布 npm ----------
  if ($SkipNpm) {
    Step "npm publish"; Warn '已按 -SkipNpm 跳过'
  } elseif ($npmAlreadyPublished) {
    Step "发布到 npm"; Warn "npm 上已有 $name@$target，跳过 publish（-Resume）"
  } else {
    Step "发布到 npm"
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $pubOut = (& npm publish --access public 2>&1 | Out-String); $pubCode = $LASTEXITCODE } finally { $ErrorActionPreference = $prev }
    ($pubOut -split "`r?`n" | Where-Object { $_ -match '\S' } | Select-Object -Last 6) | ForEach-Object { Info $_ }
    if ($pubCode -ne 0) { Fail "npm publish 失败（exit $pubCode）" }
    Step "校验 npm 可见性（最多等待 $NpmWaitSeconds 秒）"
    $npmVerified = WaitForNpmVersion $name $target $NpmWaitSeconds
    if ($npmVerified) { Ok "npm 已发布：$name@$target" } else { Warn "上传已成功，但注册表暂时查不到；继续创建 GitHub Release" }
  }

  # ---------- 5) 本地创建 GitHub Release ----------
  if ($SkipGitHub) {
    Step "GitHub Release"; Warn '已按 -SkipGitHub 跳过'
  } else {
    Step "创建 GitHub Release（附 tarball）"
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("wbecs-release-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
      $asset = $null
      if (-not $SkipNpm) {
        $packOut = NpmQuiet @('pack', $repo, '--pack-destination', $tmp)
        if (-not $packOut.ok) { Warn "npm pack 失败：$($packOut.lines -join ' | ')" }
        $asset = Get-ChildItem $tmp -Filter "$name-*.tgz" | Select-Object -First 1
        if ($asset) { Ok "已取得 npm 产物：$($asset.Name)" } else { Warn '未能取得 npm 产物，Release 将不带附件' }
      }

      $notesFile = Join-Path $tmp 'notes.md'
      $slug = FirstSlug (GhQuiet @('repo', 'view', '--json', 'nameWithOwner', '-q', '.nameWithOwner')).lines
      $body = $releaseNotes + "`n`n## 安装`n`n" + '```bash' + "`n" + "npm install $name" + "`n" + '```'
      if ($asset) {
        $body += "`n`n本 Release 附带的 ``$($asset.Name)`` 与 npm 产物一致：`n`n" + '```bash' + "`n" + "npm install ./$($asset.Name)" + "`n" + '```'
      }
      if ($slug) {
        $body += "`n`n完整变更见 [CHANGELOG.md](https://github.com/$slug/blob/$Branch/CHANGELOG.md)。"
      } else {
        $body += "`n`n完整变更见仓库中的 CHANGELOG.md。"
      }
      [System.IO.File]::WriteAllText($notesFile, $body, (New-Object System.Text.UTF8Encoding($false)))

      $ghArgs = @('release', 'create', $tag, '--title', "$tag — $name", '--notes-file', $notesFile)
      if ($asset) { $ghArgs += $asset.FullName }
      $created = $false
      $lastOut = ''
      for ($attempt = 1; $attempt -le 3; $attempt++) {
        $res = GhQuiet $ghArgs
        $lastOut = $res.out
        if ($res.ok) {
          $created = $true
          Ok ("Release 已创建：" + $(if (FirstUrl $res.lines) { FirstUrl $res.lines } else { $res.out }))
          break
        }
        Warn "gh release create 第 $attempt 次失败：$($res.out)"
        if ($attempt -lt 3) { Start-Sleep -Seconds (10 * $attempt) }
      }
      if (-not $created) {
        $view = GhQuiet @('release', 'view', $tag, '--json', 'url', '-q', '.url')
        if (-not $view.ok) { Fail "gh release create 连续 3 次失败：`n$lastOut" }
        Warn "Release 已存在，跳过创建：$(if (FirstUrl $view.lines) { FirstUrl $view.lines } else { $tag })"
        if ($asset) {
          $up = GhQuiet @('release', 'upload', $tag, $asset.FullName, '--clobber')
          if ($up.ok) { Ok "已补传附件：$($asset.Name)" } else { Warn "附件补传失败：$($up.out)" }
        }
      }
    } finally {
      Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
} else {
  Step "GitHub Actions 将接手"
  Info "tag 推送后 .github/workflows/release.yml 会自动：校验 → npm publish → 创建 GitHub Release（附 tarball）"
  Info "Release 发布后 .github/workflows/publish-github-packages.yml 会镜像到 GitHub Packages"
}

# ---------- 收尾 ----------
Step "发布完成"
Info "包名/版本 : $name@$target"
Info "标签      : $tag"
if ($LocalPublish) {
  if ($npmAlreadyPublished) { Info "npm       : $name@$target（本次未重新发布，-Resume 续跑）" }
  elseif ($npmVerified) { Info "npm       : https://www.npmjs.com/package/$name/v/$target" }
  else { Warn "npm       : 已上传，但注册表可见性未确认——稍后用 npm view $name@$target version --prefer-online 复查" }
} else {
  Info "npm       : https://www.npmjs.com/package/$name/v/$target（由 Actions 发布）"
}
Info "Release   : https://github.com/nishuoyang/workbench-ecs/releases/tag/$tag"
Info ""
$final = (& git status --porcelain)
if ($final) { Warn "工作区仍有未提交内容：`n$final" } else { Ok '工作区干净' }
