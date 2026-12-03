[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("review", "hash", "approve", "exec", "verify")]
    [string]$Action,

    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[\p{L}\p{N}_-]+(?:\.[\p{L}\p{N}_-]+)*$')]
    [string]$TaskId,

    [string]$ProjectDir = (Get-Location).Path,
    [string]$ExpectedSpecHash = "",
    [string]$ApprovedBy = [Environment]::UserName,
    [string[]]$AllowedPaths = @(),
    [string[]]$VerifyCommands = @(),

    [string]$Model = "gpt-6.2-sol",
    [ValidatePattern('^[a-zA-Z0-9_-]*$')]
    [string]$ReasoningEffort = "max",
    [ValidateSet("gemini-lead", "co-design")]
    [string]$ReviewMode = "gemini-lead",
    [string]$CodexPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false
$Action = $Action.ToLowerInvariant()
$ReviewMode = $ReviewMode.ToLowerInvariant()
$utf8 = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $utf8
$OutputEncoding = $utf8
$powerShellVersion = $PSVersionTable.PSVersion.ToString()
Write-Verbose "PowerShell $powerShellVersion"

$project = Get-Item -LiteralPath $ProjectDir -Force
if (-not $project.PSIsContainer -or $project.PSProvider.Name -ne "FileSystem") {
    throw "ProjectDir must be a filesystem directory: $ProjectDir"
}
$ProjectDir = $project.FullName
$projectPrefix = $ProjectDir.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
$workflowRoot = Join-Path $ProjectDir ".workflow"
$taskDir = Join-Path $workflowRoot $TaskId
$statePath = Join-Path $taskDir "state.json"
$specPath = Join-Path $taskDir "03_task_spec.md"

function Get-Sha256Hex {
    param([string]$Path)

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $stream = [IO.File]::OpenRead($Path)
        try {
            return [BitConverter]::ToString($sha256.ComputeHash($stream)).Replace("-", "")
        } finally {
            $stream.Dispose()
        }
    } finally {
        $sha256.Dispose()
    }
}

function Get-UtcTimestamp {
    return [DateTime]::UtcNow.ToString("o")
}

function Get-ProjectRelativePath {
    param([string]$Path)

    if ($Path -match '^[A-Za-z]:(?![\\/])') {
        throw "Drive-relative paths are ambiguous: $Path"
    }
    $fullPath = [IO.Path]::GetFullPath([IO.Path]::Combine($ProjectDir, $Path))
    if (-not $fullPath.StartsWith($projectPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        $fullPath.Length -eq $projectPrefix.Length) {
        throw "Path must be inside ProjectDir: $Path"
    }
    return $fullPath.Substring($projectPrefix.Length).Replace('\', '/')
}

function Get-ApprovedPaths {
    foreach ($path in $AllowedPaths) {
        if ([string]::IsNullOrWhiteSpace($path)) {
            throw "AllowedPaths contains an empty path."
        }
        $path = $path.Trim()
        if ($path.IndexOfAny([char[]]'*?') -ge 0) {
            throw "Use a literal file path or a directory ending with / in AllowedPaths: $path"
        }
        $relative = (Get-ProjectRelativePath -Path $path).TrimEnd('/')
        if ($path -match '[\\/]$') {
            $relative += '/'
        }
        $relative
    }
}

function Initialize-RuntimeDirectory {
    param([string]$Path)

    $directory = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -ne $directory -and
        (-not $directory.PSIsContainer -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
        throw "Expected a regular workflow directory: $Path"
    }
    [IO.Directory]::CreateDirectory($Path) | Out-Null
}

function Write-AtomicFile {
    param([string]$Path, [byte[]]$Bytes)

    $temporaryPath = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllBytes($temporaryPath, $Bytes)
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporaryPath, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($temporaryPath, $Path)
        }
    } finally {
        if ([IO.File]::Exists($temporaryPath)) {
            [IO.File]::Delete($temporaryPath)
        }
    }
}

function Write-JsonFile {
    param([string]$Path, $Value)

    $json = ConvertTo-Json -InputObject $Value -Depth 24
    Write-AtomicFile -Path $Path -Bytes ($utf8.GetBytes($json + [Environment]::NewLine))
}

function Read-TaskState {
    if (-not [IO.File]::Exists($statePath)) {
        return [PSCustomObject][ordered]@{
            task_id = $TaskId
            status = $null
            updated_at = $null
            approval = $null
            runs = @()
        }
    }
    $state = [IO.File]::ReadAllText($statePath, $utf8) | ConvertFrom-Json
    if ($null -eq $state -or $state.task_id -ne $TaskId -or $state.runs -isnot [array]) {
        throw "Invalid task state: $statePath"
    }
    return $state
}

function Save-TaskState {
    param($State)

    $State.updated_at = Get-UtcTimestamp
    Write-JsonFile -Path $statePath -Value $State
}

function Test-IsGitRepo {
    if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
        return $false
    }
    $ErrorActionPreference = "Continue"
    $inside = & git -C $ProjectDir rev-parse --is-inside-work-tree 2>$null
    return ($LASTEXITCODE -eq 0 -and $inside -eq "true")
}

function Get-GitBaseline {
    $headCommit = & git -C $ProjectDir rev-parse --verify --quiet HEAD
    if ($LASTEXITCODE -notin @(0, 1)) {
        throw "Could not read Git HEAD in $ProjectDir"
    }
    $gitPrefix = [string](& git -C $ProjectDir rev-parse --show-prefix)
    if ($LASTEXITCODE -ne 0) {
        throw "Could not resolve the Git project path in $ProjectDir"
    }

    # NUL delimiters preserve whitespace and include both sides of a rename.
    $statusLines = & git --no-optional-locks -C $ProjectDir status --porcelain=v1 -z --untracked-files=all -- .
    if ($LASTEXITCODE -ne 0) {
        throw "Could not record the initial Git status in $ProjectDir"
    }
    $records = ($statusLines -join [Environment]::NewLine).Split([char]0)
    $dirtyPaths = for ($i = 0; $i -lt $records.Count; $i++) {
        if (-not $records[$i]) {
            continue
        }
        $record = $records[$i]
        $names = @($record.Substring(3))
        if ($record.Substring(0, 2) -match '[RC]') {
            $i++
            $names += $records[$i]
        }
        foreach ($name in $names) {
            if ($name.StartsWith($gitPrefix, [StringComparison]::Ordinal)) {
                $relative = $name.Substring($gitPrefix.Length)
                if ($relative -ne ".workflow" -and -not $relative.StartsWith(".workflow/")) {
                    $relative
                }
            }
        }
    }
    return [PSCustomObject][ordered]@{
        is_git = $true
        head_commit = $headCommit
        initial_dirty_files = @($dirtyPaths | Sort-Object -Unique)
    }
}

function Get-FileManifest {
    param(
        [string]$RoundOutput = "",
        [switch]$Baseline
    )

    $manifest = @{}
    $directories = [System.Collections.Generic.Stack[string]]::new()
    $directories.Push($ProjectDir)
    while ($directories.Count -gt 0) {
        foreach ($item in (Get-ChildItem -LiteralPath ($directories.Pop()) -Force)) {
            $relative = $item.FullName.Substring($projectPrefix.Length).Replace('\', '/')
            if ($item.Name -eq ".git" -or $relative -eq ".workflow/.runner.lock" -or $relative -eq $RoundOutput -or
                ($Baseline -and $relative -eq ".workflow") -or
                ($item.PSIsContainer -and $item.Name -eq "__pycache__" -and -not $relative.StartsWith(".workflow/"))) {
                continue
            }
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                # Track the link entry without walking outside the project.
                $target = $item.PSObject.Properties["Target"]
                $manifest[$relative] = "reparse:" + $(if ($target) { $target.Value -join "|" })
            } elseif ($item.PSIsContainer) {
                $directories.Push($item.FullName)
            } else {
                $manifest[$relative] = Get-Sha256Hex -Path $item.FullName
            }
        }
    }
    return $manifest
}

function Compare-Manifests {
    param([hashtable]$Before, [hashtable]$After)

    $added = foreach ($path in $After.Keys) {
        if (-not $Before.ContainsKey($path)) { $path }
    }
    $modified = foreach ($path in $After.Keys) {
        if ($Before.ContainsKey($path) -and $Before[$path] -cne $After[$path]) { $path }
    }
    $deleted = foreach ($path in $Before.Keys) {
        if (-not $After.ContainsKey($path)) { $path }
    }
    return [PSCustomObject][ordered]@{
        added = @($added | Sort-Object)
        modified = @($modified | Sort-Object)
        deleted = @($deleted | Sort-Object)
    }
}

function Resolve-CodexExe {
    if ($CodexPath) {
        return (Get-Item -LiteralPath $CodexPath).FullName
    }
    $package = Get-AppxPackage -Name "OpenAI.Codex" -ErrorAction SilentlyContinue |
        Sort-Object Version -Descending | Select-Object -First 1
    if ($package) {
        $candidate = Join-Path $package.InstallLocation "app\resources\codex.exe"
        if ([IO.File]::Exists($candidate)) {
            return $candidate
        }
    }
    throw "Could not locate the Codex Desktop CLI. Pass -CodexPath explicitly."
}

function Assert-VerificationCommands {
    param([string[]]$Commands)

    foreach ($command in $Commands) {
        if ([string]::IsNullOrWhiteSpace($command)) {
            throw "VerifyCommands contains an empty command."
        }
    }
}

function Get-CheckedSpecHash {
    param([string]$ApprovedHash = "")

    if ((Get-Item -LiteralPath $specPath).Length -eq 0) {
        throw "Task spec is empty: $specPath"
    }
    $actualHash = Get-Sha256Hex -Path $specPath
    if ($ApprovedHash -and $actualHash -ne $ApprovedHash) {
        throw "Task spec hash mismatch with recorded approval. Approved=$ApprovedHash Actual=$actualHash."
    }
    if ($ExpectedSpecHash -and $actualHash -ne $ExpectedSpecHash.Trim()) {
        throw "Task spec hash mismatch with -ExpectedSpecHash. Expected=$ExpectedSpecHash Actual=$actualHash."
    }
    return $actualHash
}

function Invoke-Approval {
    param($State)

    $specHash = Get-CheckedSpecHash
    if ([string]::IsNullOrWhiteSpace($ApprovedBy)) {
        throw "ApprovedBy must identify the person who approved the task."
    }
    $paths = @(Get-ApprovedPaths | Sort-Object -Unique)
    Assert-VerificationCommands -Commands $VerifyCommands
    if (Test-IsGitRepo) {
        $baseline = Get-GitBaseline
    } else {
        $baseline = [PSCustomObject][ordered]@{
            is_git = $false
            manifest_path = "baseline_manifest.json"
        }
        Write-JsonFile -Path (Join-Path $taskDir $baseline.manifest_path) -Value (Get-FileManifest -Baseline)
    }
    $State.approval = [PSCustomObject][ordered]@{
        spec_hash = $specHash
        approved_at = Get-UtcTimestamp
        approved_by = $ApprovedBy.Trim()
        allowed_paths = $paths
        verify_commands = @($VerifyCommands)
        baseline = $baseline
    }
    $State.status = "approved"
    Save-TaskState -State $State
    Write-Host "Recorded approval for $TaskId, SHA-256 $specHash."
}

function Assert-Approval {
    param($Approval)

    if ($null -eq $Approval -or $Approval.spec_hash -notmatch '^[0-9a-fA-F]{64}$' -or
        [string]::IsNullOrWhiteSpace($Approval.approved_by) -or -not $Approval.approved_at -or
        $Approval.allowed_paths -isnot [array] -or $Approval.verify_commands -isnot [array] -or
        $null -eq $Approval.baseline) {
        throw "A valid recorded approval is required. Run -Action approve after user confirmation."
    }
}

function New-RunDirectory {
    $runsRoot = Join-Path $taskDir "runs"
    Initialize-RuntimeDirectory -Path $runsRoot
    $sequence = 0
    foreach ($directory in (Get-ChildItem -LiteralPath $runsRoot -Directory -Force)) {
        if ($directory.Name -match ('^{0}-(\d{{3,}})$' -f $Action)) {
            $sequence = [Math]::Max($sequence, [int]$Matches[1])
        }
    }
    $runId = "{0}-{1:D3}" -f $Action, ($sequence + 1)
    $directoryPath = Join-Path $runsRoot $runId
    [IO.Directory]::CreateDirectory($directoryPath) | Out-Null
    return $directoryPath
}

function Invoke-CodexRound {
    param($Run, [string]$OutputPath)

    $isGit = Test-IsGitRepo
    $codexExe = Resolve-CodexExe
    $version = (& $codexExe --version) -join " "
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($version)) {
        throw "Could not read the Codex CLI version: $codexExe"
    }
    if ($version -match '0\.130\.') {
        throw "Refusing to run incompatible legacy Codex CLI: $version"
    }

    if ($Action -eq "review") {
        $planPath = Join-Path $taskDir "01_plan.md"
        if (-not [IO.File]::Exists($planPath) -or (Get-Item -LiteralPath $planPath).Length -eq 0) {
            throw "Plan file missing or empty: $planPath"
        }
        $sandbox = "read-only"
        if ($ReviewMode -eq "co-design") {
            $prompt = "请阅读 .workflow/$TaskId/01_plan.md 并结合项目代码进行联合方案评审（模式：co-design）。请在核查可行性、理论/逻辑错误与边界疏漏的基础上，进一步提出建设性的架构、算法或实现优化意见（可给出更优替代方案，但每条建设性建议必须写明相对原方案的收益与取舍代价，避免空泛挑刺）。最终方案将综合 Gemini 与你的意见形成。请按【阻塞错误/疏漏】与【建设性优化建议】两类结构化输出，全程只读。"
        } else {
            $prompt = "请阅读 .workflow/$TaskId/01_plan.md 并结合项目代码进行严格的可行性与正确性评审（模式：gemini-lead）。本任务以 Gemini 拟定的方案框架为主，请严格沿用既有主框架，重点核查：1) 方案可行性；2) 理论、公式或逻辑错误；3) 关键疏漏与边界条件；4) 潜在运行风险。请勿提出替换整体框架或风格偏好类的重构建议（除非能够证实原框架不可行或存在无法修复的理论错误）。每条意见请标明级别（阻塞错误/疏漏/风险）、依据位置与最小修正建议，全程只读。"
        }
    } else {
        $sandbox = "workspace-write"
        $prompt = "请按 .workflow/$TaskId/03_task_spec.md 完成已批准的修改并运行指定验证，汇报改动和结果。仅修改任务书允许的文件，交接产物由运行脚本管理。"
    }

    $cliArgs = @("exec", "--sandbox", $sandbox, "-c", "approval_policy='never'", "-C", $ProjectDir, "-o", $OutputPath)
    if (-not $isGit) { $cliArgs += "--skip-git-repo-check" }
    if ($Model) { $cliArgs += @("-m", $Model) }
    if ($ReasoningEffort) { $cliArgs += @("-c", "model_reasoning_effort='$ReasoningEffort'") }
    $cliArgs += "-"

    if ($Action -eq "review") {
        Write-Host "Starting $($Run.run_id) with $version, sandbox=$sandbox, review_mode=$ReviewMode."
    } else {
        Write-Host "Starting $($Run.run_id) with $version, sandbox=$sandbox."
    }
    $roundOutput = Get-ProjectRelativePath -Path $OutputPath
    $before = Get-FileManifest -RoundOutput $roundOutput
    try {
        $prompt | & $codexExe @cliArgs | Out-Host
        $Run.codex_exit_code = $LASTEXITCODE
    } finally {
        $after = Get-FileManifest -RoundOutput $roundOutput
        $Run.changed_files = Compare-Manifests -Before $before -After $after
    }
    if ($Run.codex_exit_code -ne 0) {
        throw "Codex $Action failed with exit code $($Run.codex_exit_code)."
    }
    if (-not [IO.File]::Exists($OutputPath) -or [string]::IsNullOrWhiteSpace([IO.File]::ReadAllText($OutputPath))) {
        throw "Codex $Action did not produce a nonempty report for $($Run.run_id): $OutputPath"
    }
    if ($Action -eq "review" -and
        ($Run.changed_files.added.Count + $Run.changed_files.modified.Count + $Run.changed_files.deleted.Count) -gt 0) {
        throw "Read-only review changed project files. See changed_files in state.json."
    }
}

function Get-ScopeViolations {
    param($Changes, [string[]]$Paths)

    if ($Paths.Count -eq 0) {
        return
    }
    foreach ($file in (@($Changes.added) + @($Changes.modified) + @($Changes.deleted))) {
        $permitted = $false
        foreach ($path in $Paths) {
            if ($file -eq $path -or
                ($path.EndsWith("/") -and $file.StartsWith($path, [StringComparison]::OrdinalIgnoreCase))) {
                $permitted = $true
                break
            }
        }
        if (-not $permitted) {
            $file
        }
    }
}

function Invoke-VerificationCommand {
    param([string]$Command)

    $childScript = @'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [Console]::OutputEncoding
$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false
$global:LASTEXITCODE = 0
$command = $env:GEMINI_CODEX_VERIFY_COMMAND
[Environment]::SetEnvironmentVariable("GEMINI_CODEX_VERIFY_COMMAND", $null)
try {
    & ([ScriptBlock]::Create($command))
    $succeeded = $?
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    if (-not $succeeded) { exit 1 }
    exit 0
} catch {
    [Console]::Error.WriteLine($_.ToString())
    exit 1
}
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childScript))
    $shellName = if ($PSVersionTable.PSEdition -eq "Desktop") { "powershell.exe" } else { "pwsh.exe" }
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = Join-Path $PSHOME $shellName
    $start.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand $encoded"
    $start.WorkingDirectory = $ProjectDir
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $start.EnvironmentVariables["GEMINI_CODEX_VERIFY_COMMAND"] = $Command

    $result = [PSCustomObject][ordered]@{
        command = $Command
        exit_code = 1
        stdout = ""
        stderr = ""
    }
    $process = [Diagnostics.Process]::new()
    try {
        $process.StartInfo = $start
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $result.stdout = $stdout.GetAwaiter().GetResult()
        $result.stderr = $stderr.GetAwaiter().GetResult()
        $result.exit_code = $process.ExitCode
    } catch {
        $result.stderr = $_.Exception.Message
    } finally {
        $process.Dispose()
    }
    return $result
}

function Invoke-Verification {
    param($State, $Run, [string]$Directory, [string]$OutputPath)

    if ($State.status -notin @("awaiting_verification", "verification_failed")) {
        throw "Verification requires a successful exec awaiting verification."
    }
    $execution = $State.runs | Where-Object {
        $_.action -eq "exec" -and $_.exit_code -eq 0 -and $_.spec_hash -eq $Run.spec_hash
    } | Select-Object -Last 1
    if ($null -eq $execution) {
        throw "No successful exec is available for the approved task spec."
    }

    $Run.changed_files = $execution.changed_files
    $outOfScope = @(Get-ScopeViolations -Changes $Run.changed_files -Paths $State.approval.allowed_paths | Sort-Object -Unique)
    $commands = @($State.approval.verify_commands) + @($VerifyCommands)
    Assert-VerificationCommands -Commands $commands
    $results = @(foreach ($command in $commands) { Invoke-VerificationCommand -Command $command })
    $failed = @($results | Where-Object { $_.exit_code -ne 0 })

    $verification = [ordered]@{
        task_id = $TaskId
        exec_run_id = $execution.run_id
        spec_hash = $Run.spec_hash
        scope_ok = ($outOfScope.Count -eq 0)
        out_of_scope_files = $outOfScope
        tests_ok = ($failed.Count -eq 0)
        commands = $results
    }
    Write-JsonFile -Path $OutputPath -Value $verification
    $logLines = foreach ($result in $results) {
        "Command: $($result.command)"
        "Exit code: $($result.exit_code)"
        "[stdout]"
        $result.stdout
        "[stderr]"
        $result.stderr
    }
    $output = @("Scope OK: $($verification.scope_ok)", "Tests OK: $($verification.tests_ok)") + @($logLines)
    [IO.File]::WriteAllLines((Join-Path $Directory "verify_output.log"), [string[]]$output, $utf8)

    if (-not ($verification.scope_ok -and $verification.tests_ok)) {
        $State.status = "verification_failed"
        $problems = @()
        if (-not $verification.scope_ok) {
            $problems += "Out-of-scope files: $($outOfScope -join ', ')"
        }
        foreach ($result in $failed) {
            $problems += "Exit $($result.exit_code) from $($result.command)"
        }
        throw "Verification failed. $($problems -join ' | ')"
    }

    $State.status = "verified"
    Write-Host "Verified $($execution.run_id) with $($results.Count) command(s)."
}

if ($Action -eq "hash") {
    # This action keeps stdout available for callers capturing the hash.
    Get-Sha256Hex -Path $specPath
    exit 0
}

Write-Host "PowerShell $powerShellVersion | Task=$TaskId | Action=$Action"
Initialize-RuntimeDirectory -Path $workflowRoot
Initialize-RuntimeDirectory -Path $taskDir
try {
    $lock = [IO.File]::Open((Join-Path $workflowRoot ".runner.lock"), [IO.FileMode]::OpenOrCreate,
        [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
} catch [IO.IOException] {
    throw "Could not lock the project workflow. Complete the active operation before retrying. $($_.Exception.Message)"
}

$specGuard = $null
try {
    $state = Read-TaskState
    if ($Action -eq "approve") {
        $specGuard = [IO.File]::OpenRead($specPath)
        Invoke-Approval -State $state
        exit 0
    }

    $directory = New-RunDirectory
    $runId = Split-Path -Leaf $directory
    $artifactName = switch ($Action) {
        "review" { "report.md" }
        "exec" { "summary.md" }
        "verify" { "verification.json" }
    }
    $artifact = Join-Path $directory $artifactName
    $runModel = $null
    $runEffort = $null
    if ($Action -ne "verify") {
        if ($Model) { $runModel = $Model }
        if ($ReasoningEffort) { $runEffort = $ReasoningEffort }
    }
    $run = [PSCustomObject][ordered]@{
        run_id = $runId
        action = $Action
        run_dir = "runs/$runId"
        started_at = Get-UtcTimestamp
        finished_at = $null
        exit_code = $null
        codex_exit_code = $null
        model = $runModel
        reasoning_effort = $runEffort
        review_mode = if ($Action -eq "review") { $ReviewMode } else { $null }
        powershell_version = $powerShellVersion
        artifact_path = "runs/$runId/$artifactName"
        spec_hash = $null
        changed_files = [PSCustomObject]@{ added = @(); modified = @(); deleted = @() }
        error = $null
    }
    $state.runs = @($state.runs) + @($run)
    Save-TaskState -State $state
    [IO.File]::WriteAllText((Join-Path $directory "runner.log"),
        "$($run.started_at) PowerShell $powerShellVersion | Task=$TaskId | Run=$runId" + [Environment]::NewLine, $utf8)

    try {
        if ($Action -ne "review") {
            Assert-Approval -Approval $state.approval
            # Keep the approved bytes readable and protected from writes until the action ends.
            $specGuard = [IO.File]::OpenRead($specPath)
            $run.spec_hash = Get-CheckedSpecHash -ApprovedHash $state.approval.spec_hash
        }

        switch ($Action) {
            "review" {
                Invoke-CodexRound -Run $run -OutputPath $artifact
                Write-AtomicFile -Path (Join-Path $taskDir "02_review.md") -Bytes ([IO.File]::ReadAllBytes($artifact))
                if ($null -eq $state.approval) {
                    $state.status = "reviewed"
                }
            }
            "exec" {
                $state.status = "approved"
                Save-TaskState -State $state
                Invoke-CodexRound -Run $run -OutputPath $artifact
                Write-AtomicFile -Path (Join-Path $taskDir "04_exec_summary.md") -Bytes ([IO.File]::ReadAllBytes($artifact))
                $state.status = "awaiting_verification"
                Write-Host "$runId finished and is awaiting independent verification."
            }
            "verify" {
                Invoke-Verification -State $state -Run $run -Directory $directory -OutputPath $artifact
            }
        }
        $run.exit_code = 0
    } catch {
        $run.exit_code = 1
        $run.error = $_.Exception.Message
        [Console]::Error.WriteLine($run.error)
    } finally {
        $run.finished_at = Get-UtcTimestamp
        if ($Action -eq "exec") {
            Write-JsonFile -Path (Join-Path $directory "changed_files.json") -Value $run.changed_files
        }
        Save-TaskState -State $state
        $lastLine = "$($run.finished_at) Exit=$($run.exit_code) | Status=$($state.status) | $($run.error)"
        [IO.File]::AppendAllText((Join-Path $directory "runner.log"), $lastLine + [Environment]::NewLine, $utf8)
    }
    exit $run.exit_code
} finally {
    if ($null -ne $specGuard) {
        $specGuard.Dispose()
    }
    $lock.Dispose()
}
