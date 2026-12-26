# =============================================================
# Scoop Link 机制（仅限当前 bucket，按应用隔离）
# 放置位置：<Scoop>\buckets\<你的库名>\util\link.ps1
#
# 双重校验：
#   1) 脚本必须位于 <Scoop>\buckets\<ExpectedBucket>\util\
#   2) 当前应用的 install.json 中 bucket 字段必须等于 <ExpectedBucket>
#
# 映射规则（不使用中心化目录）：
#   $env:LOCALAPPDATA\NectarLink
#     => <Scoop>\persist\<AppName>\NectarLink
# =============================================================

if (-not (Test-Path Variable:dir)) {
    throw 'link.ps1: $dir is required; invoke from a Scoop manifest script.'
}

# $dir = D:\Scoop\apps\NectarLink\0.1.7
$script:ScoopRoot     = Split-Path (Split-Path (Split-Path $dir -Parent) -Parent) -Parent
$script:AppName       = Split-Path (Split-Path $dir -Parent) -Leaf
$script:AppPersistDir = Join-Path (Join-Path $script:ScoopRoot 'persist') $script:AppName

# 从脚本自身路径推导所属 bucket
$scriptDir           = Split-Path $PSCommandPath -Parent
$bucketDir           = Split-Path $scriptDir -Parent
$ExpectedBucket      = Split-Path $bucketDir -Leaf
$ExpectedBucketsRoot = Split-Path $bucketDir -Parent

function Assert-BucketScope {
    <# 只服务当前 bucket，且脚本必须位于该 bucket 的 util 下 #>
    if ($ExpectedBucketsRoot -ine (Join-Path $script:ScoopRoot 'buckets')) {
        throw "link.ps1: script is outside Scoop buckets directory ($PSCommandPath)."
    }
    if ((Split-Path $scriptDir -Leaf) -ine 'util') {
        throw "link.ps1: script must be placed in <bucket>\util\ ($PSCommandPath)."
    }

    $candidates = @(
        (Join-Path $dir 'install.json'),
        (Join-Path (Split-Path $dir -Parent) 'install.json'),
        (Join-Path (Split-Path (Split-Path $dir -Parent) 'current') 'install.json')
    )
    $installedBucket = $null
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) {
            $j = Get-Content -LiteralPath $c -Raw -Encoding UTF8 | ConvertFrom-Json
            $installedBucket = if ($j.bucket) { [string]$j.bucket } else { $null }
            break
        }
    }

    if (-not $installedBucket -or ($installedBucket -ine $ExpectedBucket)) {
        throw "link.ps1: blocked. script belongs to '$ExpectedBucket', but '$($script:AppName)' was installed from '$installedBucket'."
    }
}

function Resolve-LinkStore {
    <# 按应用隔离：取源路径末段名，放进 persist\<AppName>\ #>
    param([Parameter(Mandatory)][string]$RawPath)

    $expanded = $ExecutionContext.InvokeCommand.ExpandString($RawPath)
    $full = [System.IO.Path]::GetFullPath($expanded)
    return Join-Path $script:AppPersistDir (Split-Path $full -Leaf)
}

function Remove-LinkOnly {
    <# 只摘除 Junction / SymbolicLink 本身，绝不沿链接删除目标数据 #>
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.LinkType -in @('Junction', 'SymbolicLink')) {
        [System.IO.Directory]::Delete($Path, $false)
    }
}

function Stop-AppProcess {
    <# 按 manifest 的 bin 字段推断进程名，搬移数据前先停进程 #>
    param([string[]]$Bin)

    foreach ($entry in $Bin) {
        $name = if ($entry -is [array]) { [string]$entry[0] } else { [string]$entry }
        $proc = [System.IO.Path]::GetFileNameWithoutExtension($name)
        if ($proc) {
            Get-Process -Name $proc -ErrorAction SilentlyContinue | Stop-Process -Force
        }
    }
}

function Read-LinkManifest {
    <# 读取 Scoop 安装后的 manifest，取 link 与 bin 字段 #>
    $candidates = @(
        (Join-Path $dir 'manifest.json'),
        (Join-Path $dir 'scoop-manifest.json'),
        (Join-Path (Split-Path $dir -Parent) 'scoop-manifest.json'),
        (Join-Path (Split-Path $dir -Parent) 'manifest.json')
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) {
            $m = Get-Content -LiteralPath $c -Raw -Encoding UTF8 | ConvertFrom-Json
            return [pscustomobject]@{
                Links = @($m.link)
                Bin   = @($m.bin)
            }
        }
    }
    return [pscustomobject]@{ Links = @(); Bin = @() }
}

function Install-AppLink {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$RawPath,
        [string[]]$AppBin = @()
    )

    foreach ($raw in $RawPath) {
        $source = [System.IO.Path]::GetFullPath(
            $ExecutionContext.InvokeCommand.ExpandString($raw)
        )
        $store = Resolve-LinkStore $raw

        New-Item -ItemType Directory -Force -Path $store | Out-Null

        if (Test-Path -LiteralPath $source) {
            $item = Get-Item -LiteralPath $source -Force

            if ($item.LinkType -in @('Junction', 'SymbolicLink')) {
                $oldTarget = @($item.Target)[0]
                if ($oldTarget -and ($oldTarget -ine $store) -and (Test-Path -LiteralPath $oldTarget)) {
                    Get-ChildItem -LiteralPath $oldTarget -Force -ErrorAction SilentlyContinue |
                        Copy-Item -Destination $store -Recurse -Force
                }
                Remove-LinkOnly $source
            } else {
                Stop-AppProcess $AppBin
                Get-ChildItem -LiteralPath $source -Force -ErrorAction SilentlyContinue |
                    Copy-Item -Destination $store -Recurse -Force
                Remove-Item -LiteralPath $source -Recurse -Force
            }
        }

        $parent = Split-Path $source -Parent
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Force -Path $parent | Out-Null
        }
        New-Item -ItemType Junction -Path $source -Value $store -ErrorAction Stop | Out-Null
    }
}

function Remove-AppLink {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$RawPath)

    foreach ($raw in $RawPath) {
        $source = [System.IO.Path]::GetFullPath(
            $ExecutionContext.InvokeCommand.ExpandString($raw)
        )
        Remove-LinkOnly $source
    }
}

function Invoke-AppLink {
    <# manifest 中唯一需要调用的入口，Install / Uninstall 均经过 bucket 校验 #>
    [CmdletBinding()]
    param([ValidateSet('Install', 'Uninstall')][string]$Action = 'Install')

    Assert-BucketScope

    $manifest = Read-LinkManifest
    if ($manifest.Links.Count -eq 0) {
        Write-Warning 'link.ps1: no "link" field found in installed manifest.'
        return
    }

    switch ($Action) {
        'Install'   { Install-AppLink -RawPath $manifest.Links -AppBin $manifest.Bin }
        'Uninstall' { Remove-AppLink -RawPath $manifest.Links }
    }
}
