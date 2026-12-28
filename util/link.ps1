# =============================================================
# Scoop Link 机制（仅限当前 bucket，按应用隔离，去中心化）
# 放置位置：<Scoop>\buckets\<你的库名>\util\link.ps1
#
# 双重校验：
#   1) 脚本必须位于 <Scoop>\buckets\<ExpectedBucket>\util\
#   2) 来源确认：install.json 的 bucket 字段 == ExpectedBucket
#      （首次安装 install.json 尚未落盘时，退化为 bucket 内存在本应用 manifest）
#
# 映射规则（不使用中心化目录）：
#   $env:LOCALAPPDATA\Tabbit Browser
#     => <Scoop>\persist\<AppName>\Tabbit Browser
# =============================================================

if (-not (Test-Path Variable:dir)) {
    throw 'link.ps1: $dir is required; invoke from a Scoop manifest script.'
}

# 先在构造前算好所有值，一次性写进 PSCustomObject（只读对象不能事后追加属性）
$linkAppParent = Split-Path $dir -Parent
$linkScoopRoot = Split-Path (Split-Path $linkAppParent -Parent) -Parent
$linkAppName = Split-Path $linkAppParent -Leaf
$linkPersistDir = if (Test-Path Variable:persist_dir) {
    [System.IO.Path]::GetFullPath($persist_dir)
} else {
    Join-Path (Join-Path $linkScoopRoot 'persist') $linkAppName
}

$linkCtx = [pscustomobject]@{
    Dir        = $dir
    AppParent  = $linkAppParent
    CurrentDir = Join-Path $linkAppParent 'current'
    ScoopRoot  = $linkScoopRoot
    AppName    = $linkAppName
    PersistDir = $linkPersistDir
}

# 从脚本自身路径推导所属 bucket
$linkScriptDir = Split-Path $PSCommandPath -Parent
$linkBucketDir = Split-Path $linkScriptDir -Parent
$ExpectedBucket = Split-Path $linkBucketDir -Leaf
$ExpectedBucketsRoot = Split-Path $linkBucketDir -Parent

function Get-InstallRecord {
    foreach ($p in @(
            (Join-Path $linkCtx.Dir 'install.json'),
            (Join-Path $linkCtx.Dir 'scoop-install.json'),
            (Join-Path $linkCtx.CurrentDir 'install.json'),
            (Join-Path $linkCtx.CurrentDir 'scoop-install.json'),
            (Join-Path $linkCtx.AppParent 'install.json'),
            (Join-Path $linkCtx.AppParent 'scoop-install.json')
        )) {
        if (Test-Path -LiteralPath $p) {
            return Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        }
    }
    return $null
}

function Get-BucketManifest {
    <# 在脚本所属 bucket 内查找本应用的 manifest，兼容常规与 Publisher.PackageIdentifier 布局 #>
    $bucket = Join-Path $linkBucketDir 'bucket'
    foreach ($p in @(
            (Join-Path $bucket "$($linkCtx.AppName).json"),
            (Join-Path $linkBucketDir "$($linkCtx.AppName).json")
        )) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    if (Test-Path -LiteralPath $bucket) {
        $found = Get-ChildItem -LiteralPath $bucket -Filter "$($linkCtx.AppName).json" -Recurse -File -ErrorAction SilentlyContinue |
        Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

function Assert-LinkScope {
    <# 只服务当前 bucket，且脚本必须位于该 bucket 的 util 下 #>
    if ($ExpectedBucketsRoot -ine (Join-Path $linkCtx.ScoopRoot 'buckets')) {
        throw "link.ps1: script is outside Scoop buckets directory ($PSCommandPath)."
    }
    if ((Split-Path $linkScriptDir -Leaf) -ine 'util') {
        throw "link.ps1: script must be placed in <bucket>\util\ ($PSCommandPath)."
    }

    $record = Get-InstallRecord
    if ($record) {
        $installedBucket = if ($record.PSObject.Properties.Name -contains 'bucket') { [string]$record.bucket } else { $null }
        if ($installedBucket -and ($installedBucket -ine $ExpectedBucket)) {
            throw "link.ps1: blocked. script belongs to '$ExpectedBucket', but '$($linkCtx.AppName)' was installed from '$installedBucket'."
        }
        return
    }

    # 首次安装：install.json 尚未落盘，用 bucket 内的应用 manifest 确认来源
    if (-not (Get-BucketManifest)) {
        throw "link.ps1: blocked. no install record and no '$($linkCtx.AppName).json' in '$ExpectedBucket'."
    }
}

function Get-ItemOrNull {
    <# 悬空 Junction / SymbolicLink 用 Test-Path 会返回 False，必须用 Get-Item #>
    param([Parameter(Mandatory)][string]$Path)
    return Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
}

function Assert-LinkSourceSafe {
    <# 安全边界：只允许链接用户目录内的路径，且不能指向 persist 自身 #>
    param([Parameter(Mandatory)][string]$FullPath)

    $homeRoot = [System.IO.Path]::GetFullPath([Environment]::GetFolderPath('UserProfile')).TrimEnd('\') + '\'
    if (-not $FullPath.StartsWith($homeRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "link.ps1: refused to link outside user profile ($FullPath)."
    }
    if ($FullPath.StartsWith($linkCtx.PersistDir + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "link.ps1: refused to link persist onto itself ($FullPath)."
    }
}

function Resolve-LinkStore {
    <# 按应用隔离：取源路径末段名，放进 persist\<AppName>\ #>
    param([Parameter(Mandatory)][string]$FullPath)
    return Join-Path $linkCtx.PersistDir (Split-Path $FullPath -Leaf)
}

function Remove-LinkOnly {
    <# 只摘除 Junction / SymbolicLink 本身，绝不沿链接删除目标数据 #>
    param([Parameter(Mandatory)][string]$Path)

    $item = Get-ItemOrNull $Path
    if (-not $item -or ($item.LinkType -notin @('Junction', 'SymbolicLink'))) { return }
    if (($item.LinkType -eq 'SymbolicLink') -and (-not $item.PSIsContainer)) {
        [System.IO.File]::Delete($Path)
    } else {
        [System.IO.Directory]::Delete($Path, $false)
    }
}

function Stop-AppProcess {
    <# 按 manifest 的 bin 字段推断进程名，搬移数据前先停进程 #>
    param([string[]]$AppBin)

    foreach ($entry in $AppBin) {
        if (-not $entry) { continue }
        $name = if ($entry -is [array]) { [string]$entry[0] } else { [string]$entry }
        $proc = [System.IO.Path]::GetFileNameWithoutExtension($name)
        if ($proc) {
            Get-Process -Name $proc -ErrorAction SilentlyContinue | Stop-Process -Force
        }
    }
}

function Read-LinkManifest {
    <# 读取 link 与 bin：优先已安装 manifest，找不到或没有 link 时回退到 bucket manifest #>
    $links = @()
    $bins = @()

    foreach ($p in @(
            (Join-Path $linkCtx.Dir 'manifest.json'),
            (Join-Path $linkCtx.Dir 'scoop-manifest.json'),
            (Join-Path $linkCtx.CurrentDir 'manifest.json'),
            (Join-Path $linkCtx.CurrentDir 'scoop-manifest.json'),
            (Join-Path $linkCtx.AppParent 'manifest.json'),
            (Join-Path $linkCtx.AppParent 'scoop-manifest.json')
        )) {
        if (Test-Path -LiteralPath $p) {
            $m = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
            $links = @($m.link | Where-Object { $_ })
            $bins = @($m.bin  | Where-Object { $_ })
            break
        }
    }

    # 首次安装或升级时已安装 manifest 可能尚未落盘 / 仍是旧版
    if ($links.Count -eq 0) {
        $bucketManifest = Get-BucketManifest
        if ($bucketManifest) {
            $m = Get-Content -LiteralPath $bucketManifest -Raw -Encoding UTF8 | ConvertFrom-Json
            $links = @($m.link | Where-Object { $_ })
            if ($bins.Count -eq 0) { $bins = @($m.bin | Where-Object { $_ }) }
        }
    }

    return [pscustomobject]@{ Links = $links; Bin = $bins }
}

function Install-AppLink {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$RawPath,
        [string[]]$AppBin = @()
    )

    foreach ($raw in $RawPath) {
        if (-not $raw) { continue }
        $expanded = $ExecutionContext.InvokeCommand.ExpandString($raw)
        if (-not $expanded) { continue }

        $source = [System.IO.Path]::GetFullPath($expanded).TrimEnd('\')
        Assert-LinkSourceSafe $source
        $store = Resolve-LinkStore $source

        $item = Get-ItemOrNull $source
        if ($item -and ($item.LinkType -in @('Junction', 'SymbolicLink'))) {
            $oldTarget = @($item.Target)[0]
            if ($oldTarget -and ($oldTarget -ine $store)) {
                if (Test-Path -LiteralPath $oldTarget) {
                    Get-ChildItem -LiteralPath $oldTarget -Force -ErrorAction SilentlyContinue |
                    Copy-Item -Destination $store -Recurse -Force
                }
                Remove-LinkOnly $source
                $item = $null
            } else {
                # 已是指向正确目标的链接：幂等跳过，避免反复拆建
                continue
            }
        }

        New-Item -ItemType Directory -Force -Path $store | Out-Null

        if ($item) {
            # 真实目录：停进程后搬进 persist，再从原位置摘掉
            Stop-AppProcess $AppBin
            Get-ChildItem -LiteralPath $source -Force -ErrorAction SilentlyContinue |
            Copy-Item -Destination $store -Recurse -Force
            Remove-Item -LiteralPath $source -Recurse -Force
        }

        $parent = Split-Path $source -Parent
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Force -Path $parent | Out-Null
        }
        New-Item -ItemType Junction -Path $source -Target $store -ErrorAction Stop | Out-Null
    }
}

function Remove-AppLink {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$RawPath)

    foreach ($raw in $RawPath) {
        if (-not $raw) { continue }
        $expanded = $ExecutionContext.InvokeCommand.ExpandString($raw)
        if (-not $expanded) { continue }
        $source = [System.IO.Path]::GetFullPath($expanded).TrimEnd('\')
        $homeRoot = [System.IO.Path]::GetFullPath([Environment]::GetFolderPath('UserProfile')).TrimEnd('\') + '\'
        if (-not $source.StartsWith($homeRoot, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        Remove-LinkOnly $source
    }
}

function Invoke-AppLink {
    <# manifest 中唯一需要调用的入口，Install / Uninstall 均经过 bucket 校验 #>
    [CmdletBinding()]
    param([ValidateSet('Install', 'Uninstall')][string]$Action = 'Install')

    Assert-LinkScope

    $manifest = Read-LinkManifest
    if ($manifest.Links.Count -eq 0) {
        Write-Warning 'link.ps1: no "link" field found in manifest.'
        return
    }

    switch ($Action) {
        'Install' { Install-AppLink -RawPath $manifest.Links -AppBin $manifest.Bin }
        'Uninstall' { Remove-AppLink -RawPath $manifest.Links }
    }
}
