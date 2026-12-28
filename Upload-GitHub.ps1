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

function Read-GitHubTarget {
    $loginPattern = '[a-zA-Z0-9]+(?:-[a-zA-Z0-9]+)*'
    while ($true) {
        $value = (Read-Host 'GitHub 用户名、个人主页或新仓库网址').Trim()
        $login = $null
        $repo = $null
        if ($value -match "^$loginPattern$") {
            $login = $value
        } elseif ($value -match "^(?:https://)?github\.com/($loginPattern)(?:/([a-zA-Z0-9_.-]+))?/?$") {
            $login = $Matches[1]
            if ($Matches[2]) { $repo = $Matches[2] -replace '\.git$', '' }
        }
        if ($login -and $login.Length -le 39) {
            return [pscustomobject]@{ Login = $login; Repo = $repo }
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

function Read-Source {
    while ($true) {
        $path = (Read-Host '要上传的项目文件夹或单个文件路径').Trim()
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

function Copy-Project($Source, [string]$Destination) {
    $sessionConfigPath = Get-ExtendedPath $script:sessionConfig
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
            if ($entry -is [IO.DirectoryInfo]) {
                [IO.Directory]::CreateDirectory($copyPath) | Out-Null
                $directories.Push(@($entry.FullName, $copyPath))
            } else {
                [IO.File]::Copy($entry.FullName, $copyPath)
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

function New-Snapshot($Source, $Account, [string]$Message) {
    $script:snapshotPath = [IO.Path]::Combine($script:tempRoot, "github-upload-$([guid]::NewGuid().ToString('N'))")
    $destination = Get-ExtendedPath $script:snapshotPath
    [IO.Directory]::CreateDirectory($destination) | Out-Null

    if ($Source.IsDirectory) {
        Copy-Project $Source $destination
    } else {
        [IO.File]::Copy($Source.FullName, [IO.Path]::Combine($destination, $Source.Name))
    }

    Invoke-SnapshotGit @('init', '--quiet', '--initial-branch=main', '--template=') | Out-Null
    Invoke-SnapshotGit @('config', '--local', 'core.longpaths', 'true') | Out-Null
    if ($Source.IsDirectory) {
        Invoke-SnapshotGit @('add', '--all') | Out-Null
    } else {
        Invoke-SnapshotGit @('--literal-pathspecs', 'add', '--force', '--', $Source.Name) | Out-Null
    }
    if (-not (Invoke-SnapshotGit @('ls-files', '--cached'))) {
        throw '没有可提交的文件。请检查选择的路径和 .gitignore。'
    }
    $email = "$($Account.Id)+$($Account.Login)@users.noreply.github.com"
    $messagePath = [IO.Path]::Combine($destination, '.git\upload-message.txt')
    [IO.File]::WriteAllText($messagePath, $Message, $utf8)
    Invoke-SnapshotGit @('-c', "user.name=$($Account.Login)", '-c', "user.email=$email",
        'commit', '--quiet', '--no-gpg-sign', '--cleanup=verbatim', '--file=.git/upload-message.txt') | Out-Null
    [IO.File]::Delete($messagePath)

    $tree = Invoke-SnapshotGit @('ls-tree', '-r', '-l', '-z', 'HEAD')
    foreach ($entry in $tree.Split([char[]]@([char]0), [System.StringSplitOptions]::RemoveEmptyEntries)) {
        if ($entry -notmatch '(?s)^\d+ blob [0-9a-f]+ +([0-9]+)\t(.+)$') {
            throw '无法读取待上传提交中的文件清单。'
        }
        $bytes = [long]$Matches[1]
        $file = $Matches[2]
        if ($bytes -gt 100MB) { throw "文件超过 GitHub 的 100 MiB 限制。$file" }
        [pscustomobject]@{ Path = $file; Size = $bytes }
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

function Send-Snapshot([string]$CommitId) {
    $credentialArgs = @('-C', $script:snapshotPath, '-c', 'credential.helper=',
        '-c', 'credential.helper=!gh auth git-credential', '-c', 'credential.interactive=false')
    Invoke-SnapshotGit @('remote', 'add', 'origin', "$script:remoteUrl.git") | Out-Null

    do {
        Write-Host '正在推送到 GitHub…'
        $push = Invoke-Native $script:gitPath ($credentialArgs + @('push', '-u', 'origin', 'main'))
        if ($push.Code -eq 0) { return }

        Show-NativeFailure $push
        $remoteHead = Invoke-Native $script:gitPath ($credentialArgs + @('ls-remote', 'origin', 'refs/heads/main'))
        if ($remoteHead.Code -eq 0 -and $remoteHead.Output -match "^$CommitId\s+refs/heads/main\s*$") {
            return
        }
    } while (Confirm-Action '推送失败，是否重试？')
    throw '仓库已创建，推送尚未确认完成。'
}

$script:tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$sessionConfig = $null
$script:preserveSnapshot = $false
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
    Send-Snapshot $commitId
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
            Write-Host ('git -C "{0}" -c credential.helper= -c "credential.helper=!gh auth git-credential" push -u "{1}.git" main' -f $script:snapshotPath, $script:remoteUrl)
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
