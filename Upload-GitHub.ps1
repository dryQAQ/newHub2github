param([switch]$UpdateExisting)

$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$originalConsoleEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = $utf8

function Confirm-Action([string]$Prompt) {
    return (Read-Host "$Prompt [y/N]").Trim() -match '^(y|yes|是)$'
}

function Invoke-Native {
    param([string]$Executable, [string[]]$Arguments)

    $ErrorActionPreference = 'Continue'
    $output = @(& $Executable @Arguments 2>&1)
    $code = $LASTEXITCODE
    return [pscustomobject]@{
        Code = $code
        Output = ($output | Where-Object { $_ -is [string] }) -join "`n"
        Diagnostics = ($output | Where-Object { $_ -isnot [string] }) -join "`n"
    }
}

function Show-NativeFailure($Result) {
    foreach ($part in @($Result.Diagnostics, $Result.Output)) {
        if ($part) { Write-Host $part }
    }
}

function Invoke-Interactive([string]$Executable, [string[]]$Arguments) {
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo($Executable, ($Arguments -join ' '))
    $startInfo.UseShellExecute = $false
    $process = [Diagnostics.Process]::Start($startInfo)
    try {
        $process.WaitForExit()
        return $process.ExitCode
    } finally {
        $process.Dispose()
    }
}

function Find-Tool([string]$Name, [string[]]$Locations) {
    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) { return $command.Source }
    foreach ($path in $Locations) {
        if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) { return $path }
    }
}

function Get-RequiredTool([string]$Name, [string]$PackageId, [string[]]$Locations) {
    $path = Find-Tool $Name $Locations
    if ($path) { return $path }

    $winget = Find-Tool 'winget.exe' @()
    if (-not $winget) {
        throw "未找到 $Name 或 WinGet。请安装 $PackageId，重新打开终端后再运行。"
    }
    if (-not (Confirm-Action "未找到 $Name。是否通过 WinGet 安装 $PackageId？")) {
        throw "已取消安装 $Name。"
    }
    Write-Host '请查看安装协议，并在 Windows 弹出授权时按需确认。'
    $code = Invoke-Interactive $winget @('install', '--id', $PackageId, '--exact', '--source', 'winget')
    if ($code -ne 0) { throw "WinGet 安装 $PackageId 失败或已取消。" }

    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = "$env:Path;$machinePath;$userPath"
    $path = Find-Tool $Name $Locations
    if (-not $path) { throw "安装后仍找不到 $Name。请重新打开终端再运行。" }
    return $path
}

function Read-GitHubTarget([switch]$Existing) {
    $loginPattern = '[a-zA-Z0-9]+(?:-[a-zA-Z0-9]+)*'
    $prompt = if ($Existing) { '已有仓库网址或 所有者/仓库名' } else { 'GitHub 用户名、个人主页或新仓库网址' }
    while ($true) {
        $value = (Read-Host $prompt).Trim()
        if ($Existing -and $value -match "^$loginPattern/[a-zA-Z0-9_.-]+/?$") {
            $value = "github.com/$value"
        }
        $login = $null
        $repo = $null
        if ($value -match "^$loginPattern$") {
            $login = $value
        } elseif ($value -match "^(?:https://)?github\.com/($loginPattern)(?:/([a-zA-Z0-9_.-]+))?/?$") {
            $login = $Matches[1]
            if ($Matches[2]) { $repo = $Matches[2] -replace '\.git$', '' }
        }
        if ($login -and $login.Length -le 39 -and (-not $Existing -or ($repo -and $repo -notin @('.', '..')))) {
            return [pscustomobject]@{ Login = $login; Repo = $repo }
        }
        if ($Existing) {
            Write-Host '请输入 https://github.com/所有者/仓库名 或 所有者/仓库名。'
            continue
        }
        Write-Host '请输入 GitHub 用户名、https://github.com/用户名 或 https://github.com/用户名/仓库名。'
    }
}

function Get-GitHubSession([string]$Login) {
    $env:GH_TOKEN = $null
    $token = Invoke-Native $script:ghPath @('auth', 'token', '--hostname', 'github.com', '--user', $Login)
    if ($token.Code -ne 0) {
        $status = Invoke-Native $script:ghPath @('auth', 'status', '--hostname', 'github.com', '--json', 'hosts')
        if ($status.Code -eq 0) {
            $savedAccount = ($status.Output | ConvertFrom-Json).hosts.'github.com' |
                Where-Object { $_.login -eq $Login } | Select-Object -First 1
            if ($savedAccount -and $savedAccount.login -cne $Login) {
                $token = Invoke-Native $script:ghPath @('auth', 'token', '--hostname', 'github.com',
                    '--user', $savedAccount.login)
            }
        }
    }
    if ($token.Code -ne 0 -or -not $token.Output.Trim()) { return }

    $env:GH_TOKEN = $token.Output.Trim()
    $result = Invoke-Native $script:ghPath @('api', '--hostname', 'github.com', '--include', 'user')
    if ($result.Code -eq 0 -and $result.Output -match '(?s)\r?\n\r?\n(\{.*\})\s*$') {
        $account = $Matches[1] | ConvertFrom-Json
        if ($account.login -eq $Login -and $account.id) {
            $scopes = @()
            if ($result.Output -match '(?im)^x-oauth-scopes:[ \t]*([^\r\n]*)') {
                $scopes = @($Matches[1] -split ',\s*')
            }
            return [pscustomobject]@{ Login = $account.login; Id = $account.id; Scopes = $scopes }
        }
    }
    $env:GH_TOKEN = $null
}

function Connect-GitHub([string]$Login) {
    $account = Get-GitHubSession $Login
    while (-not $account) {
        Write-Host "请在浏览器中核对 GitHub 账号 $Login，按提示输入设备码并授权。"
        if (-not (Confirm-Action '打开 GitHub 登录页面？')) { throw '已取消 GitHub 登录。' }
        Write-Host '如果 GitHub CLI 显示 Press Enter，请按回车打开浏览器。'
        $code = Invoke-Interactive $script:ghPath @('auth', 'login', '--hostname', 'github.com',
            '--git-protocol', 'https', '--web', '--clipboard')
        if ($code -ne 0) { throw 'GitHub 登录失败或已取消。' }
        $account = Get-GitHubSession $Login
        if (-not $account) { Write-Host "未验证到账号 $Login。请检查浏览器中实际登录的账号和网络连接。" }
    }
    Write-Host "已连接 GitHub 账号 $($account.Login)。"
    return $account
}

function Enable-WorkflowPermission($Account) {
    if ($Account.Scopes -contains 'workflow') { return }

    Write-Host '待上传文件含 GitHub Actions 工作流，需要 workflow 权限。'
    if (-not (Confirm-Action '打开浏览器申请权限？')) { throw '已取消工作流授权。' }
    $env:GH_TOKEN = $null
    $switch = Invoke-Native $script:ghPath @('auth', 'switch', '--hostname', 'github.com', '--user', $Account.Login)
    if ($switch.Code -ne 0) {
        Show-NativeFailure $switch
        throw '无法选择需要授权的 GitHub 账号。'
    }
    $code = Invoke-Interactive $script:ghPath @('auth', 'refresh', '--hostname', 'github.com', '--scopes', 'workflow')
    if ($code -ne 0) { throw '工作流授权失败或已取消。' }
    $refreshed = Get-GitHubSession $Account.Login
    if (-not $refreshed -or $refreshed.Scopes -notcontains 'workflow') {
        throw '未获得 workflow 权限，请检查浏览器授权的账号。'
    }
}

function Get-ExtendedPath([string]$AbsolutePath) {
    if ($AbsolutePath.StartsWith('\\?\')) { return $AbsolutePath }
    if ($AbsolutePath.StartsWith('\\')) { return '\\?\UNC\' + $AbsolutePath.Substring(2) }
    return '\\?\' + $AbsolutePath
}

function Read-Source([string]$Prompt = '要上传的项目文件夹或单个文件路径', [switch]$AllowEmpty) {
    while ($true) {
        $path = (Read-Host $Prompt).Trim()
        if (-not $path -and $AllowEmpty) { return }
        if ($path -match '^(?:"(.*)"|''(.*)'')$') {
            $path = $Matches[1] + $Matches[2]
        }
        if ($path) {
            try {
                $provider = $null
                $drive = $null
                $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
                    $path, [ref]$provider, [ref]$drive)
                if ($provider.Name -ne 'FileSystem') { throw '请选择本地文件系统路径。' }

                $fullPath = [IO.Path]::GetFullPath($resolved)
                $extendedPath = Get-ExtendedPath $fullPath
                $name = [IO.Path]::GetFileName($fullPath.TrimEnd('\'))
                $attributes = [IO.File]::GetAttributes($extendedPath)
                if ($name -eq '.git' -or ($attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw '请选择普通文件或普通目录。'
                }
                return [pscustomobject]@{
                    FullName = $extendedPath
                    Name = $name
                    IsDirectory = [bool]($attributes -band [IO.FileAttributes]::Directory)
                }
            } catch {
                Write-Host "无法读取路径 $path。$($_.Exception.Message)"
            }
        }
    }
}

function Read-RepoName([string]$DefaultName) {
    while ($true) {
        if ($DefaultName) {
            $name = (Read-Host "新仓库名 [$DefaultName]").Trim()
            if (-not $name) { $name = $DefaultName }
        } else {
            $name = (Read-Host '新仓库名').Trim()
        }
        if ($name -match '^[a-zA-Z0-9_.-]{1,100}$' -and $name -notin @('.', '..') -and $name -notmatch '\.git$') {
            return $name
        }
        Write-Host '仓库名须为 1 到 100 个英文字母、数字、连字符、下划线或点。'
    }
}

function Read-RepoVisibility {
    while ($true) {
        switch ((Read-Host '可见性，回车为私有，输入 public 为公开').Trim()) {
            '' { return $true }
            'private' { return $true }
            'public' { return $false }
        }
        Write-Host '请输入 private 或 public。'
    }
}

function Copy-Project($Source, [string]$Destination, [System.Collections.Generic.HashSet[string]]$GitLinks) {
    $sessionConfigPath = Get-ExtendedPath $script:sessionConfig
    $updating = $null -ne $GitLinks
    $directories = New-Object 'System.Collections.Generic.Stack[object]'
    $directories.Push(@($Source.FullName, $Destination))
    while ($directories.Count) {
        $from, $to = $directories.Pop()
        foreach ($entry in [IO.DirectoryInfo]::new($from).EnumerateFileSystemInfos()) {
            if ($entry.Name -eq '.git' -or $entry.FullName -in @($Destination, $sessionConfigPath)) {
                continue
            }
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                Write-Host "跳过链接 $($entry.FullName)"
                continue
            }
            $copyPath = [IO.Path]::Combine($to, $entry.Name)
            $relative = $copyPath.Substring($Destination.Length + 1).Replace('\', '/')
            if ($updating -and $GitLinks.Contains($relative)) {
                throw "本地文件或目录与远程符号链接或子模块同名。$relative"
            }
            if ($entry -is [IO.DirectoryInfo]) {
                [IO.Directory]::CreateDirectory($copyPath) | Out-Null
                $directories.Push(@($entry.FullName, $copyPath))
            } else {
                [IO.File]::Copy($entry.FullName, $copyPath, $updating)
                if ($updating) { $relative }
            }
        }
    }
}

function Invoke-SnapshotGit {
    param([string[]]$Arguments)

    $result = Invoke-Native $script:gitPath (@('-C', $script:snapshotPath) + $Arguments)
    if ($result.Code -ne 0) {
        Show-NativeFailure $result
        throw "Git 命令失败。退出码 $($result.Code)。"
    }
    return $result.Output
}

function Initialize-TemporaryDirectory {
    $script:snapshotPath = [IO.Path]::Combine($script:tempRoot, "github-upload-$([guid]::NewGuid().ToString('N'))")
    [IO.Directory]::CreateDirectory((Get-ExtendedPath $script:snapshotPath)) | Out-Null
}

function Initialize-Snapshot {
    Initialize-TemporaryDirectory
    Invoke-SnapshotGit @('init', '--quiet', '--initial-branch=main', '--template=') | Out-Null
    Invoke-SnapshotGit @('config', '--local', 'core.longpaths', 'true') | Out-Null
}

function New-Snapshot($Source, $Account, [string]$Message) {
    Initialize-Snapshot
    $destination = Get-ExtendedPath $script:snapshotPath
    if ($Source.IsDirectory) {
        Copy-Project $Source $destination
    } else {
        [IO.File]::Copy($Source.FullName, [IO.Path]::Combine($destination, $Source.Name))
    }

    if ($Source.IsDirectory) {
        Invoke-SnapshotGit @('add', '--all') | Out-Null
    } else {
        Invoke-SnapshotGit @('--literal-pathspecs', 'add', '--force', '--', $Source.Name) | Out-Null
    }
    if (-not (Invoke-SnapshotGit @('ls-files', '--cached'))) {
        throw '没有可提交的文件。请检查选择的路径和 .gitignore。'
    }
    Save-SnapshotCommit $Account $Message
    Get-SnapshotFiles
}

function Save-SnapshotCommit($Account, [string]$Message) {
    $email = "$($Account.Id)+$($Account.Login)@users.noreply.github.com"
    $messagePath = Get-ExtendedPath ([IO.Path]::Combine($script:snapshotPath, '.git\upload-message.txt'))
    [IO.File]::WriteAllText($messagePath, $Message, $utf8)
    Invoke-SnapshotGit @('-c', "user.name=$($Account.Login)", '-c', "user.email=$email",
        'commit', '--quiet', '--no-gpg-sign', '--cleanup=verbatim', '--file=.git/upload-message.txt') | Out-Null
    [IO.File]::Delete($messagePath)
}

function Get-SnapshotFiles([System.Collections.Generic.Dictionary[string,string]]$Changes) {
    $tree = Invoke-SnapshotGit @('ls-tree', '-r', '-l', '-z', 'HEAD')
    foreach ($entry in $tree.Split([char[]]@([char]0), [System.StringSplitOptions]::RemoveEmptyEntries)) {
        if ($entry -notmatch '(?s)^\d+ (blob|commit) [0-9a-f]+ +([0-9]+|-)\t(.+)$') {
            throw '无法读取待上传提交中的文件清单。'
        }
        $file = $Matches[3]
        if ($null -ne $Changes -and -not $Changes.ContainsKey($file)) { continue }
        if ($Matches[1] -ne 'blob') { throw "无法提交子模块变更。$file" }
        $bytes = [long]$Matches[2]
        if ($bytes -gt 100MB) { throw "文件超过 GitHub 的 100 MiB 限制。$file" }
        $status = if ($null -ne $Changes) { $Changes[$file] }
        [pscustomobject]@{ Path = $file; Size = $bytes; Status = $status }
    }
}

function Remove-Snapshot {
    if (-not $script:snapshotPath) { return }
    $target = [IO.Path]::GetFullPath($script:snapshotPath)
    if ([IO.Path]::GetDirectoryName($target).TrimEnd('\') -ne $script:tempRoot.TrimEnd('\') -or
        [IO.Path]::GetFileName($target) -notmatch '^github-upload-[0-9a-f]{32}$') {
        throw "无法核对临时目录，已保留 $target。"
    }
    $directory = [IO.DirectoryInfo]::new((Get-ExtendedPath $target))
    if ($directory.Exists) {
        if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "临时目录是链接，已保留 $target。"
        }
        # Git 对象和复制来的文件可能是只读的，删除前先清除只读属性。
        $directories = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
        $directories.Push($directory)
        while ($directories.Count) {
            foreach ($entry in $directories.Pop().EnumerateFileSystemInfos()) {
                if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                if ($entry -is [IO.DirectoryInfo]) {
                    $directories.Push($entry)
                } elseif ($entry.IsReadOnly) {
                    $entry.IsReadOnly = $false
                }
            }
        }
        $directory.Delete($true)
    }
    $script:snapshotPath = $null
}

function New-GitHubRepository([string]$Login, [string]$Name, [bool]$Private) {
    while ($true) {
        $visibility = if ($Private) { '私有' } else { '公开' }
        Write-Host "目标 $Login/$Name（$visibility）。"
        if (-not (Confirm-Action '创建仓库并上传上述文件？')) { throw '已取消创建和上传。' }

        $privateField = 'private=' + $Private.ToString().ToLowerInvariant()
        $result = Invoke-Native $script:ghPath @('api', '--hostname', 'github.com', '--include',
            '--method', 'POST', 'user/repos', '-f', "name=$Name", '-F', $privateField)
        if ($result.Output -match '(?m)^HTTP/\S+ 201(?: |\r?$)') {
            $script:remoteUrl = "https://github.com/$Login/$Name"
            $script:preserveSnapshot = $true
            return
        }
        if ($result.Output -match '(?m)^HTTP/\S+ 422(?: |\r?$)' -and
            $result.Output -match 'already exists') {
            Write-Host "仓库名 $Name 已被占用，请另取一个名字。"
            $Name = Read-RepoName ''
            continue
        }
        Show-NativeFailure $result
        if ($result.Output -notmatch '(?m)^HTTP/\S+ 4\d\d(?: |\r?$)') {
            $script:preserveSnapshot = $true
            throw "未收到明确的创建结果。请在 https://github.com/$Login/$Name 核对仓库是否已创建。"
        }
        throw 'GitHub 拒绝创建仓库。请检查账号权限或上方的具体原因。'
    }
}

function Get-ExistingRepository($Target) {
    $result = Invoke-Native $script:ghPath @('api', '--hostname', 'github.com',
        "repos/$($Target.Login)/$($Target.Repo)")
    if ($result.Code -ne 0) {
        Show-NativeFailure $result
        throw '无法读取仓库。请检查仓库地址、登录账号和访问权限。'
    }
    $repository = $result.Output | ConvertFrom-Json
    if ($repository.archived -or $repository.disabled -or $repository.permissions.push -eq $false) {
        throw '当前账号无法推送到该仓库。请检查仓库状态和写入权限。'
    }
    if ($repository.full_name -notmatch '^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$' -or -not $repository.default_branch) {
        throw 'GitHub 返回的仓库信息不完整。'
    }
    return $repository
}

function Read-UpdateBranch([string]$DefaultBranch, [string[]]$Branches, [string]$PromptLabel = '要更新的分支') {
    if ($Branches.Count) {
        Write-Host '远程仓库分支'
        foreach ($name in $Branches) {
            if ($name -ceq $DefaultBranch) {
                Write-Host "  $name（默认）"
            } else {
                Write-Host "  $name"
            }
        }
    } else {
        Write-Host "仓库还没有分支，首次提交将使用 $DefaultBranch。"
        $Branches = @($DefaultBranch)
    }

    $prompt = $PromptLabel
    if ($Branches -ccontains $DefaultBranch) { $prompt = "$prompt [$DefaultBranch]" }
    while ($true) {
        $branch = (Read-Host $prompt).Trim()
        if (-not $branch -and $Branches -ccontains $DefaultBranch) { $branch = $DefaultBranch }
        if ($branch.Contains('"') -or $branch.StartsWith('-')) {
            Write-Host '请输入有效的 Git 分支名。'
            continue
        }
        if ($Branches -ccontains $branch) { return $branch }
        Write-Host '请输入上方列出的分支名，注意大小写。'
    }
}

function Invoke-RemoteGit([string[]]$Arguments) {
    $credentialArgs = @('-C', $script:snapshotPath, '-c', 'credential.helper=',
        '-c', 'credential.helper=!gh auth git-credential', '-c', 'credential.interactive=false')
    return Invoke-Native $script:gitPath ($credentialArgs + $Arguments)
}

function Get-RemoteBranches {
    $heads = Invoke-RemoteGit @('ls-remote', '--heads', 'origin')
    if ($heads.Code -ne 0) {
        Show-NativeFailure $heads
        throw '无法读取远程分支。'
    }
    foreach ($line in ($heads.Output -split '\r?\n')) {
        if ($line -match '^[0-9a-f]+\trefs/heads/(.+)$') { $Matches[1] }
    }
}

function Checkout-ExistingBranch([string]$Branch) {
    $ref = "refs/heads/$Branch"
    $fetch = Invoke-RemoteGit @('fetch', '--no-tags', '--depth=1', 'origin', $ref)
    if ($fetch.Code -ne 0) {
        Show-NativeFailure $fetch
        throw "无法拉取分支 $Branch。"
    }
    Invoke-SnapshotGit @('config', '--local', 'core.symlinks', 'false') | Out-Null
    Invoke-SnapshotGit @('checkout', '--quiet', '--detach', '--no-recurse-submodules', 'FETCH_HEAD') | Out-Null
    $script:updateBase = (Invoke-SnapshotGit @('rev-parse', 'HEAD')).Trim()
}

function Stage-Update($Source) {
    $destination = Get-ExtendedPath $script:snapshotPath
    $gitLinks = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $indexEntries = Invoke-SnapshotGit @('ls-files', '--stage', '-z')
    foreach ($entry in $indexEntries.Split([char]0)) {
        if ($entry -match '^(?:120000|160000) [a-f0-9]+ 0\t(.+)$') {
            [void]$gitLinks.Add($Matches[1])
        }
    }
    if (-not $Source.IsDirectory) {
        if ($gitLinks.Contains($Source.Name)) { throw "本地文件与远程符号链接或子模块同名。$($Source.Name)" }
        [IO.File]::Copy($Source.FullName, [IO.Path]::Combine($destination, $Source.Name), $true)
        Invoke-SnapshotGit @('--literal-pathspecs', 'add', '--force', '--', $Source.Name) | Out-Null
        return
    }

    $copied = @(Copy-Project $Source $destination $gitLinks)
    $eligible = Invoke-SnapshotGit @('ls-files', '--cached', '--others', '--exclude-standard', '-z')
    $eligiblePaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $eligible.Split([char]0)) { [void]$eligiblePaths.Add($path) }
    $paths = @($copied | Where-Object { $eligiblePaths.Contains($_) })
    if (-not $paths.Count) { return }
    $pathList = [IO.Path]::Combine($destination, '.git\upload-paths')
    [IO.File]::WriteAllText($pathList, ($paths -join [char]0) + [char]0, $utf8)
    Invoke-SnapshotGit @('--literal-pathspecs', 'add', '--pathspec-from-file=.git/upload-paths',
        '--pathspec-file-nul') | Out-Null
    [IO.File]::Delete($pathList)
}

function Get-StagedChanges {
    $changes = [System.Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $diff = Invoke-SnapshotGit @('diff', '--cached', '--name-status', '--no-renames', '-z')
    $parts = $diff.Split([char[]]@([char]0), [System.StringSplitOptions]::RemoveEmptyEntries)
    for ($index = 0; $index -lt $parts.Length; $index += 2) {
        $changes.Add($parts[$index + 1], $parts[$index])
    }
    return ,$changes
}

function Connect-ExistingRepository($Target) {
    $active = Invoke-Native $script:ghPath @('api', '--hostname', 'github.com', 'user', '--jq', '.login')
    $defaultLogin = if ($active.Code -eq 0 -and $active.Output.Trim()) { $active.Output.Trim() } else { $Target.Login }
    do {
        $login = (Read-Host "用于推送的 GitHub 用户名 [$defaultLogin]").Trim()
        if (-not $login) { $login = $defaultLogin }
        if ($login -notmatch '^[a-zA-Z0-9]+(?:-[a-zA-Z0-9]+)*$' -or $login.Length -gt 39) {
            Write-Host '请输入有效的 GitHub 用户名。'
        } else { break }
    } while ($true)
    $script:account = Connect-GitHub $login
    return Get-ExistingRepository $Target
}

function Update-GitHubRepository {
    $repository = Connect-ExistingRepository (Read-GitHubTarget -Existing)
    $script:remoteUrl = "https://github.com/$($repository.full_name)"
    Initialize-Snapshot
    Invoke-SnapshotGit @('remote', 'add', 'origin', "$script:remoteUrl.git") | Out-Null
    $branches = @(Get-RemoteBranches)
    $script:branch = Read-UpdateBranch $repository.default_branch $branches
    if ($branches.Count) {
        Write-Host "正在读取远程分支 $script:branch…"
        Checkout-ExistingBranch $script:branch
    }

    Write-Host '文件夹内容按仓库根目录合入，单文件按原文件名放在仓库根目录。'
    $source = Read-Source
    Stage-Update $source
    $changes = Get-StagedChanges
    if ($changes.Count -eq 0) {
        Write-Host '没有需要推送的改动。'
        return
    }
    foreach ($change in $changes.GetEnumerator()) {
        if ($change.Value -notin @('A', 'M')) { throw "检测到不支持的文件变更。$($change.Key)" }
    }
    do { $message = Read-Host '提交信息' } while (-not $message.Trim())
    Save-SnapshotCommit $script:account $message
    $files = @(Get-SnapshotFiles $changes)
    if ($files.Count -ne $changes.Count) { throw '提交文件和待推送清单不一致。' }
    Write-Host "目标 $script:remoteUrl，分支 $script:branch。"
    Write-Host "待推送 $($files.Count) 个文件"
    foreach ($file in $files) {
        $status = if ($file.Status -eq 'A') { '新增' } else { '修改' }
        Write-Host "  $status $($file.Path) ($($file.Size) 字节)"
    }
    if (-not (Confirm-Action '提交并推送上述变更？')) { throw '已取消更新。' }
    if ($files.Path -match '^\.github/workflows/') { Enable-WorkflowPermission $script:account }
    $script:commitId = (Invoke-SnapshotGit @('rev-parse', 'HEAD')).Trim()
    $script:preserveSnapshot = $true
    Send-Snapshot $script:commitId $script:branch
    $script:preserveSnapshot = $false
    Write-Host "更新成功 $script:remoteUrl，分支 $script:branch"
    Write-Host "提交 $script:commitId"
}

function Invoke-ReleaseCommand([string[]]$Arguments) {
    $result = Invoke-Native $script:ghPath $Arguments
    if ($result.Code -ne 0) {
        Show-NativeFailure $result
        throw 'GitHub 发布操作失败。请查看上方提示。'
    }
    return $result.Output
}

function Get-ReleaseRows([string]$Endpoint, [string]$Filter) {
    $output = Invoke-ReleaseCommand @('api', '--hostname', 'github.com', '--paginate', "$($Endpoint)?per_page=100", '--jq', $Filter)
    if ($output) { $output -split '\r?\n' }
}

function Read-ReleaseFile([string]$Prompt) {
    while ($source = Read-Source $Prompt -AllowEmpty) {
        if (-not $source.IsDirectory) { return $source }
        Write-Host '请选择单个文件。'
    }
}

function Get-ReleaseDigest([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    try { return (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.ToLowerInvariant() }
    finally { $stream.Dispose() }
}

function Publish-GitHubRelease {
    $repository = Connect-ExistingRepository (Read-GitHubTarget -Existing)
    $repo = $repository.full_name
    $endpoint = "repos/$repo"
    $tagRows = @(Get-ReleaseRows "$endpoint/tags" '.[] | [.name, .commit.sha] | @tsv')
    if ($tagRows.Count) {
        Write-Host '远程标签'
        foreach ($row in $tagRows) { Write-Host "  $(($row -split '\t', 2)[0])" }
    }
    do {
        $tag = (Read-Host '发布标签，如 v1.2.0').Trim()
        if ($tag -match '^[A-Za-z0-9][A-Za-z0-9._/-]*$') {
            $check = Invoke-Native $script:gitPath @('check-ref-format', "refs/tags/$tag")
            if ($check.Code -eq 0) { break }
        }
        Write-Host '请输入有效的版本标签，可用英文字母、数字、点、连字符、下划线和斜杠。'
    } while ($true)

    $releases = @(Get-ReleaseRows "$endpoint/releases" '.[] | [.tag_name, .id, .draft] | @tsv')
    $release = $releases | Where-Object { ($_ -split '\t')[0] -ceq $tag } | Select-Object -First 1
    $releaseId = $null
    if ($release) {
        $fields = $release -split '\t'
        if ($fields[2] -ne 'true') { throw "标签 $tag 已有发布的 Release，请选择新版本号。" }
        $releaseId = $fields[1]
        Write-Host "将继续已有草稿 $tag。"
    }
    $tagRow = $tagRows | Where-Object { ($_ -split '\t', 2)[0] -ceq $tag } | Select-Object -First 1
    if ($tagRow) {
        $commit = ($tagRow -split '\t', 2)[1]
    } else {
        if ($releaseId) { throw "草稿 $tag 的标签不存在，请先核对该草稿的目标提交。" }
        $branches = @(Get-ReleaseRows "$endpoint/branches" '.[] | [.name, .commit.sha] | @tsv')
        if (-not $branches.Count) { throw '仓库需要至少一个包含提交的分支。' }
        $names = @($branches | ForEach-Object { ($_ -split '\t', 2)[0] })
        $branch = Read-UpdateBranch $repository.default_branch $names '选择发布分支'
        $row = $branches | Where-Object { ($_ -split '\t', 2)[0] -ceq $branch } | Select-Object -First 1
        $commit = ($row -split '\t', 2)[1]
    }
    if ($commit -cnotmatch '^[0-9a-f]{40}$') { throw '未能验证标签的目标提交。' }

    $createArgs = @()
    if (-not $releaseId) {
        $title = (Read-Host "Release 标题 [$tag]").Trim()
        if (-not $title) { $title = $tag }
        $notes = Read-ReleaseFile '发布说明文件路径（回车自动生成）'
        # Use a file for the title and notes API fields so their quotes and Unicode are preserved.
        Initialize-TemporaryDirectory
        $titlePath = Join-Path $script:snapshotPath 'release-title.txt'
        [IO.File]::WriteAllText($titlePath, $title, $utf8)
        $createArgs = @('api', '--hostname', 'github.com', '--method', 'POST', "$endpoint/releases",
            '-f', "tag_name=$tag", '-f', "target_commitish=$commit", '-F', "name=@$titlePath", '-F', 'draft=true')
        if ($notes) {
            $createArgs += @('-F', "body=@$($notes.FullName)")
        } else {
            $createArgs += @('-F', 'generate_release_notes=true')
        }
    }

    $existing = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    if ($releaseId) {
        foreach ($row in @(Get-ReleaseRows "$endpoint/releases/$releaseId/assets" '.[] | [.name, .state, .digest] | @tsv')) {
            $name, $state, $digest = $row -split '\t', 3
            if ($state -ne 'uploaded' -or $digest -cnotmatch '^sha256:[0-9a-f]{64}$') {
                throw "草稿附件 $name 尚未就绪或缺少 SHA-256。请在 GitHub 检查该附件。"
            }
            $existing.Add($name, $digest.Substring(7))
        }
    }
    $hashes = [Collections.Generic.Dictionary[string,string]]::new($existing, [StringComparer]::Ordinal)
    [void]$hashes.Remove('SHA256SUMS.txt')
    $uploads = [ordered]@{}
    while ($file = Read-ReleaseFile '发行附件文件路径（可多次输入，回车结束）') {
        if ($file.Name -cnotmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]*$' -or $file.Name -ieq 'SHA256SUMS.txt') {
            Write-Host '请使用由英文字母、数字、下划线、点和连字符组成的附件文件名。SHA256SUMS.txt 会自动生成。'
            continue
        }
        $digest = Get-ReleaseDigest $file.FullName
        if ($hashes.ContainsKey($file.Name) -and $hashes[$file.Name] -cne $digest) {
            throw "附件 $($file.Name) 与已选或已上传的同名文件内容不同。"
        }
        $hashes[$file.Name] = $digest
        if (-not $existing.ContainsKey($file.Name)) { $uploads[$file.Name] = $file.FullName }
    }
    if ($hashes.Count) {
        if (-not $script:snapshotPath) { Initialize-TemporaryDirectory }
        $checksumPath = Join-Path $script:snapshotPath 'SHA256SUMS.txt'
        [string[]]$assetNames = @($hashes.Keys)
        [Array]::Sort($assetNames, [StringComparer]::Ordinal)
        $lines = foreach ($name in $assetNames) { "$($hashes[$name])  $name" }
        [IO.File]::WriteAllText($checksumPath, ($lines -join [char]10) + [char]10, $utf8)
        $hashes['SHA256SUMS.txt'] = Get-ReleaseDigest $checksumPath
        if ($existing.ContainsKey('SHA256SUMS.txt')) {
            if ($existing['SHA256SUMS.txt'] -cne $hashes['SHA256SUMS.txt']) {
                throw '草稿已有不同的 SHA256SUMS.txt。请在 GitHub 核对草稿附件后再继续。'
            }
        } else {
            $uploads['SHA256SUMS.txt'] = $checksumPath
        }
    }
    Write-Host "将发布 $repo 的 $tag，目标提交 $commit。"
    foreach ($name in $hashes.Keys) { Write-Host "  $name" }
    if (-not (Confirm-Action '发布为最新正式版？')) { throw '已取消发布。' }

    try {
        if (-not $tagRow) {
            $email = "$($script:account.Id)+$($script:account.Login)@users.noreply.github.com"
            $date = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
            $object = Invoke-ReleaseCommand @('api', '--hostname', 'github.com', '--method', 'POST', "$endpoint/git/tags",
                '-f', "tag=$tag", '-f', "message=Release $tag", '-f', "object=$commit", '-f', 'type=commit',
                '-f', "tagger[name]=$($script:account.Login)", '-f', "tagger[email]=$email", '-f', "tagger[date]=$date", '--jq', '.sha')
            Invoke-ReleaseCommand @('api', '--hostname', 'github.com', '--method', 'POST', "$endpoint/git/refs",
                '-f', "ref=refs/tags/$tag", '-f', "sha=$($object.Trim())") | Out-Null
        }
        if (-not $releaseId) {
            $draft = (Invoke-ReleaseCommand $createArgs) | ConvertFrom-Json
            $releaseId = $draft.id
        }
        foreach ($path in $uploads.Values) {
            Invoke-ReleaseCommand @('release', 'upload', $tag, $path, '--repo', "github.com/$repo") | Out-Null
        }
        $rows = @(Get-ReleaseRows "$endpoint/releases/$releaseId/assets" '.[] | [.name, .state, .digest] | @tsv')
        if ($rows.Count -ne $hashes.Count) { throw '草稿的附件数量与预览不一致。' }
        foreach ($row in $rows) {
            $name, $state, $digest = $row -split '\t', 3
            if ($state -ne 'uploaded' -or -not $hashes.ContainsKey($name) -or $digest -cne "sha256:$($hashes[$name])") {
                throw "上传后校验失败。$name"
            }
        }
        $verifiedTags = @(Get-ReleaseRows "$endpoint/tags" '.[] | [.name, .commit.sha] | @tsv')
        if ($verifiedTags -cnotcontains ($tag + [char]9 + $commit)) { throw '远程标签已变更，草稿已保留。' }
        $published = (Invoke-ReleaseCommand @('api', '--hostname', 'github.com', '--method', 'PATCH',
            "$endpoint/releases/$releaseId", '-F', 'draft=false', '-f', 'make_latest=true')) | ConvertFrom-Json
        Write-Host "发布成功 $($published.html_url)"
    } catch {
        Write-Host "可在 GitHub 检查 $repo 的标签 $tag 和发布草稿，再选择同一标签继续。"
        throw
    }
}

function Send-Snapshot([string]$CommitId, [string]$Branch) {
    $ref = "refs/heads/$Branch"
    $pushArguments = @('push', 'origin', "HEAD:$ref")
    if ($UpdateExisting) {
        # The new commit extends this exact base. The lease also detects branch deletion or rewind.
        $pushArguments = @('push', "--force-with-lease=${ref}:$script:updateBase", 'origin', "HEAD:$ref")
    }

    do {
        Write-Host '正在推送到 GitHub…'
        $push = Invoke-RemoteGit $pushArguments
        if ($push.Code -eq 0) { return }

        Show-NativeFailure $push
        $remoteHead = Invoke-RemoteGit @('ls-remote', 'origin', $ref)
        if ($remoteHead.Code -eq 0 -and $remoteHead.Output.Trim() -ceq "$CommitId`t$ref") {
            return
        }
        if ($UpdateExisting -and ($push.Diagnostics + $push.Output) -match 'non-fast-forward|fetch first|stale info') {
            throw '远程分支已变更。请重新运行脚本，基于最新分支核对并提交。'
        }
    } while (Confirm-Action '推送失败，是否重试？')
    throw '推送尚未确认完成。'
}

$script:tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$sessionConfig = $null
$script:preserveSnapshot = $false
$script:branch = 'main'
$script:updateBase = ''
$savedEnvironment = @{}
$controlledVariables = @('Path', 'GH_TOKEN', 'GITHUB_TOKEN', 'GH_FORCE_TTY', 'GH_PROMPT_DISABLED',
    'GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE', 'GIT_OBJECT_DIRECTORY',
    'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_NAMESPACE', 'GIT_CONFIG', 'GIT_CONFIG_COUNT',
    'GIT_CONFIG_PARAMETERS', 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'GIT_TERMINAL_PROMPT',
    'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL')
foreach ($key in $controlledVariables) {
    $savedEnvironment[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
    if ($key -ne 'Path') { [Environment]::SetEnvironmentVariable($key, $null, 'Process') }
}
$env:GIT_CONFIG_NOSYSTEM = '1'
$env:GIT_TERMINAL_PROMPT = '0'

$exitCode = 0
try {
    if (-not $UpdateExisting) {
        Write-Host '1、新建'
        Write-Host '2、更新'
        Write-Host '3、发布 Release'
        do {
            $choice = (Read-Host '请选择操作 [1/2/3]').Trim()
            if ($choice -notin @('1', '2', '3')) { Write-Host '请输入 1、2 或 3。' }
        } until ($choice -in @('1', '2', '3'))
        $UpdateExisting = $choice -eq '2'
    }

    $gitLocations = @(
        "$env:ProgramFiles\Git\cmd\git.exe"
        "$env:LOCALAPPDATA\Programs\Git\cmd\git.exe"
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links\git.exe"
    )
    $ghLocations = @(
        "$env:ProgramFiles\GitHub CLI\gh.exe"
        "$env:LOCALAPPDATA\Programs\GitHub CLI\gh.exe"
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links\gh.exe"
    )
    $script:gitPath = Get-RequiredTool 'git.exe' 'Git.Git' $gitLocations
    $script:ghPath = Get-RequiredTool 'gh.exe' 'GitHub.cli' $ghLocations
    $env:Path = "$(Split-Path -Parent $script:ghPath);$env:Path"
    $sessionConfig = [IO.Path]::Combine($script:tempRoot, "github-upload-$([guid]::NewGuid().ToString('N')).gitconfig")
    [IO.File]::WriteAllLines((Get-ExtendedPath $sessionConfig), [string[]]@(
        '[credential "https://github.com"]',
        '    helper = !gh auth git-credential'
    ), $utf8)
    $env:GIT_CONFIG_GLOBAL = $sessionConfig

    if ($choice -eq '3') {
        Publish-GitHubRelease
        return
    }
    if ($UpdateExisting) {
        Update-GitHubRepository
        return
    }
    $target = Read-GitHubTarget
    $account = Connect-GitHub $target.Login
    do {
        $source = Read-Source
        $defaultName = $target.Repo
        if (-not $defaultName) {
            $baseName = if ($source.IsDirectory) { $source.Name } else { [IO.Path]::GetFileNameWithoutExtension($source.Name) }
            $defaultName = ($baseName -replace '[^a-zA-Z0-9_.-]+', '-').Trim('-', '.')
            if ($defaultName.Length -gt 100) { $defaultName = $defaultName.Substring(0, 100) }
        }
        $repo = Read-RepoName $defaultName
        $private = Read-RepoVisibility
        do { $message = Read-Host '提交信息' } while (-not $message.Trim())
        try {
            Write-Host '正在准备临时提交…'
            $files = @(New-Snapshot $source $account $message)
            break
        } catch {
            Write-Host $_.Exception.Message
            Remove-Snapshot
            if (-not (Confirm-Action '重新选择上传内容？')) { throw '已取消上传。' }
        }
    } while ($true)

    $commitId = (Invoke-SnapshotGit @('rev-parse', 'HEAD')).Trim()
    Write-Host "待上传 $($files.Count) 个文件"
    foreach ($file in $files) { Write-Host "  $($file.Path) ($($file.Size) 字节)" }
    if ($files.Path -match '^\.github/workflows/') { Enable-WorkflowPermission $account }

    New-GitHubRepository $account.Login $repo $private
    Invoke-SnapshotGit @('remote', 'add', 'origin', "$script:remoteUrl.git") | Out-Null
    Send-Snapshot $commitId $script:branch
    $script:preserveSnapshot = $false
    Write-Host "上传成功 $script:remoteUrl"
    Write-Host "提交 $commitId"
} catch {
    $exitCode = 1
    Write-Host $_.Exception.Message
} finally {
    if ($script:preserveSnapshot) {
        if ($script:remoteUrl) { Write-Host "仓库 $script:remoteUrl" }
        Write-Host "临时提交目录 $script:snapshotPath"
        if ($commitId) { Write-Host "提交 $commitId" }
        if ($script:remoteUrl) {
            Write-Host "恢复推送前，请确认 GitHub CLI 当前使用 $($account.Login)。"
            $escapedBranch = $script:branch.Replace("'", "''")
            $lease = ''
            if ($UpdateExisting) {
                $lease = " '--force-with-lease=refs/heads/${escapedBranch}:$script:updateBase'"
            }
            Write-Host ('git -C "{0}" -c credential.helper= -c "credential.helper=!gh auth git-credential" push{1} "{2}.git" ''HEAD:refs/heads/{3}''' -f $script:snapshotPath, $lease, $script:remoteUrl, $escapedBranch)
        }
    } else {
        try { Remove-Snapshot } catch { Write-Host "临时目录清理失败。$($_.Exception.Message)" }
    }
    if ($sessionConfig) {
        try { [IO.File]::Delete((Get-ExtendedPath $sessionConfig)) } catch { Write-Host "临时配置清理失败。$sessionConfig" }
    }
    foreach ($key in $controlledVariables) {
        [Environment]::SetEnvironmentVariable($key, $savedEnvironment[$key], 'Process')
    }
    [Console]::OutputEncoding = $originalConsoleEncoding
}
exit $exitCode
