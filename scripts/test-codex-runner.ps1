[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false
$utf8 = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $utf8
$OutputEncoding = $utf8

$runner = Join-Path $PSScriptRoot "codex-runner.ps1"
$shellName = if ($PSVersionTable.PSEdition -eq "Desktop") { "powershell.exe" } else { "pwsh.exe" }
$shellPath = Join-Path $PSHOME $shellName
$systemTemp = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName.TrimEnd('\', '/')
$tempPrefix = $systemTemp + [IO.Path]::DirectorySeparatorChar
$fixtureRoot = Join-Path $systemTemp ("gemini-codex-runner-test " + [Guid]::NewGuid().ToString("N"))
$mockPath = Join-Path $fixtureRoot "mock-codex.cmd"
$taskId = "regression"
$abcHash = "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"

function Write-Text {
    param([string]$Path, [string]$Content)
    [IO.File]::WriteAllText($Path, $Content, $utf8)
}

function Read-Json {
    param([string]$Path)
    return ([IO.File]::ReadAllText($Path, $utf8) | ConvertFrom-Json)
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Label)
    if ($Expected -cne $Actual) {
        throw "$Label. Expected [$Expected], got [$Actual]."
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Label)
    if (-not $Condition) {
        throw $Label
    }
}

function Assert-Success {
    param($Result, [string]$Label)
    if ($Result.exit_code -ne 0) {
        throw "$Label returned $($Result.exit_code). $($Result.stdout) $($Result.stderr)"
    }
}

function Assert-Failure {
    param($Result, [string]$Pattern)
    if ($Result.exit_code -eq 0 -or $Result.stderr -notmatch $Pattern) {
        throw "Expected a nonzero exit and diagnostic matching [$Pattern]. Exit=$($Result.exit_code) $($Result.stdout) $($Result.stderr)"
    }
}

function Invoke-Git {
    param([string]$Project, [string[]]$Arguments)
    $result = & git -C $Project @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Fixture Git command failed: $Arguments"
    }
    return $result
}

function New-Fixture {
    param([string]$Name, [switch]$Git)
    $project = Join-Path $fixtureRoot $Name
    [IO.Directory]::CreateDirectory($project) | Out-Null
    Write-Text -Path (Join-Path $project "source.txt") -Content "abc"

    if ($Git) {
        $hooksPath = Join-Path $fixtureRoot "empty-hooks"
        [IO.Directory]::CreateDirectory($hooksPath) | Out-Null
        Write-Text -Path (Join-Path $project "pre-existing.txt") -Content "baseline"
        Invoke-Git -Project $project -Arguments @("init", "--quiet", "--template=") | Out-Null
        Invoke-Git -Project $project -Arguments @("add", "--", "source.txt", "pre-existing.txt") | Out-Null
        Invoke-Git -Project $project -Arguments @(
            "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
            "-c", "commit.gpgSign=false", "-c", "core.hooksPath=$hooksPath",
            "commit", "--quiet", "-m", "Fixture baseline"
        ) | Out-Null
        Write-Text -Path (Join-Path $project "pre-existing.txt") -Content "pre-existing tracked modification"
        Write-Text -Path (Join-Path $project "未跟踪 文件.txt") -Content "pre-existing untracked file"
    }

    $taskDir = Join-Path $project ".workflow\$taskId"
    [IO.Directory]::CreateDirectory($taskDir) | Out-Null
    Write-Text -Path (Join-Path $taskDir "01_plan.md") -Content "Local fixture plan"
    Write-Text -Path (Join-Path $taskDir "03_task_spec.md") -Content "abc"
    return [PSCustomObject]@{
        Project = $project
        TaskDir = $taskDir
    }
}

function Invoke-Runner {
    param($Fixture, [string]$Action, [string]$Mode = "normal", [hashtable]$Options = @{})

    $arguments = @{
        Action = $Action
        TaskId = $taskId
        ProjectDir = $Fixture.Project
        CodexPath = $mockPath
    }
    foreach ($name in $Options.Keys) {
        $arguments[$name] = $Options[$name]
    }
    $paramsPath = Join-Path $fixtureRoot "runner-parameters.json"
    Write-Text -Path $paramsPath -Content (ConvertTo-Json -InputObject $arguments -Depth 5)
    $childScript = @'
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$inputParams = [IO.File]::ReadAllText($env:GEMINI_CODEX_TEST_PARAMS) | ConvertFrom-Json
$parameters = @{}
foreach ($property in $inputParams.PSObject.Properties) {
    $parameters[$property.Name] = $property.Value
}
function Get-FileHash { throw "The runner must be independent of Get-FileHash." }
try {
    & $env:GEMINI_CODEX_TEST_RUNNER @parameters
    exit $LASTEXITCODE
} catch {
    [Console]::Error.WriteLine($_.ToString())
    exit 1
}
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childScript))
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $shellPath
    $start.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand $encoded"
    $start.WorkingDirectory = $Fixture.Project
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $start.EnvironmentVariables["GEMINI_CODEX_TEST_PARAMS"] = $paramsPath
    $start.EnvironmentVariables["GEMINI_CODEX_TEST_RUNNER"] = $runner
    $start.EnvironmentVariables["GEMINI_CODEX_TEST_ROOT"] = $fixtureRoot
    $start.EnvironmentVariables["GEMINI_CODEX_TEST_MODE"] = $Mode
    $start.EnvironmentVariables["GEMINI_CODEX_TEST_SHELL"] = $shellPath

    $process = [Diagnostics.Process]::new()
    try {
        $process.StartInfo = $start
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(40000)) {
            $process.Kill()
            $process.WaitForExit()
            throw "Fixture runner timed out during $Action."
        }
        return [PSCustomObject]@{
            exit_code = $process.ExitCode
            stdout = $stdout.GetAwaiter().GetResult()
            stderr = $stderr.GetAwaiter().GetResult()
        }
    } finally {
        $process.Dispose()
    }
}

function Get-State {
    param($Fixture)
    return Read-Json -Path (Join-Path $Fixture.TaskDir "state.json")
}

function Approve-Fixture {
    param($Fixture, [string[]]$Paths = @("source.txt"), [string[]]$Commands = @("exit 0"))

    $approval = Invoke-Runner -Fixture $Fixture -Action approve -Options @{
        ExpectedSpecHash = $abcHash
        ApprovedBy = "测试批准人"
        AllowedPaths = $Paths
        VerifyCommands = $Commands
    }
    Assert-Success -Result $approval -Label "approve"
}

function Write-Pass {
    param([int]$Number, [string]$Description)
    Write-Host ("[通过 {0}/7] {1}" -f $Number, $Description)
}

[IO.Directory]::CreateDirectory($fixtureRoot) | Out-Null
try {
    $mock = @'
$ErrorActionPreference = "Stop"
$utf8 = [Text.UTF8Encoding]::new($false)
[Console]::InputEncoding = $utf8
[Console]::OutputEncoding = $utf8
# The fixture arguments use standard Windows quoting for paths and contain no escaped quotes.
$args = @([regex]::Matches($env:GEMINI_CODEX_MOCK_ARGUMENTS, '"[^"]*"|[^\s"]+') |
    ForEach-Object { $_.Value.Trim('"') })
if ($args.Count -eq 1 -and $args[0] -eq "--version") {
    Write-Output "codex-cli 0.171.0-fixture"
    exit 0
}
if ($args.Count -lt 7 -or $args[0] -ne "exec" -or $args[-1] -ne "-") {
    throw "Unexpected mock invocation."
}
$prompt = [Console]::In.ReadToEnd()
if ([string]::IsNullOrWhiteSpace($prompt)) {
    throw "The mock did not receive the task prompt on stdin."
}
$project = $args[[Array]::IndexOf($args, "-C") + 1]
$outputPath = $args[[Array]::IndexOf($args, "-o") + 1]
$sandbox = $args[[Array]::IndexOf($args, "--sandbox") + 1]
$projectFull = [IO.Path]::GetFullPath($project)
$projectPrefix = $projectFull + [IO.Path]::DirectorySeparatorChar
$rootPrefix = $env:GEMINI_CODEX_TEST_ROOT + [IO.Path]::DirectorySeparatorChar
if (-not $projectFull.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase) -or
    -not ([IO.Path]::GetFullPath($outputPath)).StartsWith($projectPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw "The mock only writes inside an isolated fixture."
}
if ($env:GEMINI_CODEX_TEST_MODE -eq "silent") { exit 0 }
if ($env:GEMINI_CODEX_TEST_MODE -eq "nonzero") { exit 7 }

if ($sandbox -eq "workspace-write" -or $env:GEMINI_CODEX_TEST_MODE -eq "review_write") {
    [IO.File]::WriteAllText((Join-Path $project "source.txt"), "changed by mock", $utf8)
}
if ($env:GEMINI_CODEX_TEST_MODE -eq "out_of_scope") {
    [IO.File]::WriteAllText((Join-Path $project "outside-added.txt"), "added", $utf8)
    [IO.File]::WriteAllText((Join-Path $project "outside-modified.txt"), "modified", $utf8)
    [IO.File]::Delete((Join-Path $project "outside-deleted.txt"))
}
if ($env:GEMINI_CODEX_TEST_MODE -eq "empty") {
    [IO.File]::WriteAllText($outputPath, "   " + [Environment]::NewLine, $utf8)
    exit 0
}
$metadata = [ordered]@{
    sandbox = $sandbox
    model = $args[[Array]::IndexOf($args, "-m") + 1]
    configs = @($args | Where-Object { $_ -match '^(approval_policy|model_reasoning_effort)=' })
    skip_git = ($args -contains "--skip-git-repo-check")
    prompt = $prompt.Trim()
}
[IO.File]::WriteAllText($outputPath, (ConvertTo-Json -InputObject $metadata -Compress), $utf8)
exit 0
'@
    Write-Text -Path (Join-Path $fixtureRoot "mock-codex.ps1") -Content $mock
    $batch = @'
@echo off
setlocal DisableDelayedExpansion
set "GEMINI_CODEX_MOCK_ARGUMENTS=%*"
"%GEMINI_CODEX_TEST_SHELL%" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0mock-codex.ps1"
exit /b %errorlevel%
'@
    Write-Text -Path $mockPath -Content ($batch.Replace([string][char]13, "").Replace([string][char]10, [Environment]::NewLine))

    $fixture = New-Fixture -Name "stale review"
    Assert-Success (Invoke-Runner $fixture review) "initial review"
    $published = Join-Path $fixture.TaskDir "02_review.md"
    $oldReport = [IO.File]::ReadAllText($published)
    Assert-Failure (Invoke-Runner $fixture review silent) "did not produce a nonempty report"
    Assert-Equal $oldReport ([IO.File]::ReadAllText($published)) "Previous review report"
    Assert-Failure (Invoke-Runner $fixture review empty) "did not produce a nonempty report"
    Assert-Failure (Invoke-Runner $fixture review review_write) "Read-only review changed project files"
    $state = Get-State $fixture
    Assert-Equal "reviewed" $state.status "Review status after failed retries"
    Assert-Equal "review-002" $state.runs[1].run_id "Isolated retry ID"
    Assert-Equal "source.txt" ($state.runs[3].changed_files.modified -join ",") "Read-only audit"
    Assert-Equal $oldReport ([IO.File]::ReadAllText($published)) "Protected review report"
    Write-Pass 1 "旧审核报告、空报告和发生文件改动的审核均无法发布"

    $fixture = New-Fixture -Name "stale summary"
    Assert-Failure (Invoke-Runner $fixture exec) "recorded approval is required"
    Approve-Fixture $fixture
    Assert-Success (Invoke-Runner $fixture exec) "initial exec"
    $published = Join-Path $fixture.TaskDir "04_exec_summary.md"
    $oldSummary = [IO.File]::ReadAllText($published)
    Assert-Failure (Invoke-Runner $fixture exec silent) "did not produce a nonempty report"
    Assert-Equal $oldSummary ([IO.File]::ReadAllText($published)) "Protected exec summary"
    Assert-Failure (Invoke-Runner $fixture exec nonzero) "Codex exec failed with exit code 7"
    Assert-Failure (Invoke-Runner $fixture verify) "requires a successful exec"
    $state = Get-State $fixture
    Assert-Equal "approved" $state.status "Task needs another successful exec"
    Assert-Equal "exec-003" $state.runs[2].run_id "Exec attempts have distinct IDs"
    Assert-Equal 7 $state.runs[3].codex_exit_code "Original Codex exit code"
    Write-Pass 2 "本轮未生成摘要时拒绝执行成功，并保留旧摘要"

    $fixture = New-Fixture -Name "failed verification"
    $failureCommand = '[Console]::Out.WriteLine("APPROVED_STDOUT"); [Console]::Error.WriteLine("APPROVED_STDERR"); exit 1'
    Approve-Fixture $fixture -Commands @($failureCommand)
    Assert-Success (Invoke-Runner $fixture exec) "exec before independent test"
    Assert-Equal "awaiting_verification" (Get-State $fixture).status "Pre-verification status"
    $extraCommands = @('[Console]::Out.WriteLine("EXTRA_STDOUT")', 'cmd.exe /d /c "exit /b 7"')
    Assert-Failure (Invoke-Runner $fixture verify -Options @{ VerifyCommands = $extraCommands }) "Exit 1"
    $verification = Read-Json (Join-Path $fixture.TaskDir "runs\verify-001\verification.json")
    Assert-Equal "verification_failed" (Get-State $fixture).status "Failed test state"
    Assert-True ($verification.scope_ok -and -not $verification.tests_ok) "Expected tests to fail after scope passed."
    Assert-Equal "1,0,7" ($verification.commands.exit_code -join ",") "Approved and extra exit codes"
    Assert-True ($verification.commands[0].stdout -match "APPROVED_STDOUT") "Missing approved stdout"
    Assert-True ($verification.commands[0].stderr -match "APPROVED_STDERR") "Missing approved stderr"
    Assert-True ($verification.commands[1].stdout -match "EXTRA_STDOUT") "Supplementary command did not run"
    Assert-Failure (Invoke-Runner $fixture verify) "Exit 1"
    Assert-True ([IO.File]::Exists((Join-Path $fixture.TaskDir "runs\verify-002\verify_output.log"))) "Missing retry log"
    Write-Pass 3 "独立验收保留批准命令并记录输出，退出码 1 会使验收失败"

    $fixture = New-Fixture -Name "scope violation"
    Write-Text (Join-Path $fixture.Project "outside-modified.txt") "before"
    Write-Text (Join-Path $fixture.Project "outside-deleted.txt") "before"
    Approve-Fixture $fixture
    Assert-Success (Invoke-Runner $fixture exec out_of_scope) "exec with scope violation"
    $changes = Read-Json (Join-Path $fixture.TaskDir "runs\exec-001\changed_files.json")
    Assert-Equal "outside-added.txt" ($changes.added -join ",") "Added file"
    Assert-Equal "outside-modified.txt,source.txt" ($changes.modified -join ",") "Modified files"
    Assert-Equal "outside-deleted.txt" ($changes.deleted -join ",") "Deleted file"
    Assert-Failure (Invoke-Runner $fixture verify) "Out-of-scope files"
    $verification = Read-Json (Join-Path $fixture.TaskDir "runs\verify-001\verification.json")
    Assert-True (-not $verification.scope_ok -and $verification.tests_ok) "Scope and tests must be evaluated independently."
    Assert-Equal "outside-added.txt,outside-deleted.txt,outside-modified.txt" ($verification.out_of_scope_files -join ",") "Scope violations"
    Assert-Equal "verification_failed" (Get-State $fixture).status "Scope failure state"
    Write-Pass 4 "新增、修改和删除越界文件均被拦截"

    $fixture = New-Fixture -Name "changed specification"
    $hash = Invoke-Runner $fixture hash
    Assert-Success $hash "hash"
    Assert-Equal $abcHash $hash.stdout.Trim() "SHA-256 CLI compatibility"
    Approve-Fixture $fixture
    Assert-Failure (Invoke-Runner $fixture exec -Options @{ExpectedSpecHash = ("0" * 64)}) "hash mismatch with -ExpectedSpecHash"
    Write-Text (Join-Path $fixture.TaskDir "03_task_spec.md") "changed after approval"
    Assert-Failure (Invoke-Runner $fixture exec) "hash mismatch with recorded approval"
    $state = Get-State $fixture
    Assert-Equal "approved" $state.status "Approval state after mismatched hashes"
    Assert-True ($null -eq $state.runs[-1].codex_exit_code) "CLI was reached with altered spec"
    Assert-True (-not [IO.File]::Exists((Join-Path $fixture.Project "outside-added.txt"))) "Unexpected fixture change"
    Assert-Equal "abc" ([IO.File]::ReadAllText((Join-Path $fixture.Project "source.txt"))) "Model did not run on rejected spec"
    Write-Pass 5 "SHA-256 正确，指定哈希错误和批准后任务书变更均被拒绝"

    $fixture = New-Fixture -Name "git workflow" -Git
    Assert-Success (Invoke-Runner $fixture review) "Git review"
    Assert-Equal "reviewed" (Get-State $fixture).status "Git review state"
    Approve-Fixture $fixture -Paths @(".\source.txt") -Commands @(
        'if ([IO.File]::ReadAllText((Join-Path (Get-Location).Path "source.txt")) -ne "changed by mock") { exit 9 }'
    )
    Assert-Equal "approved" (Get-State $fixture).status "Recorded approval"
    Assert-Success (Invoke-Runner $fixture exec -Options @{ ExpectedSpecHash = $abcHash }) "Git exec"
    Assert-Equal "awaiting_verification" (Get-State $fixture).status "Git exec is not acceptance"
    Assert-Success (Invoke-Runner $fixture verify) "Git verify"
    $state = Get-State $fixture
    Assert-Equal "verified" $state.status "Final Git workflow state"
    Assert-True $state.approval.baseline.is_git "Missing Git baseline"
    Assert-Equal (Invoke-Git $fixture.Project @("rev-parse", "HEAD")) $state.approval.baseline.head_commit "Git baseline HEAD"
    Assert-True ($state.approval.baseline.initial_dirty_files -contains "pre-existing.txt") "Missing pre-existing tracked change"
    Assert-True ($state.approval.baseline.initial_dirty_files -contains "未跟踪 文件.txt") "Missing pre-existing untracked file"
    Assert-Equal 2 $state.approval.baseline.initial_dirty_files.Count "Git baseline paths"
    Assert-Equal "source.txt" ($state.approval.allowed_paths -join ",") "Normalized approved path"
    Assert-Equal "测试批准人" $state.approval.approved_by "Recorded approver"
    Assert-Equal $abcHash $state.approval.spec_hash "Recorded spec hash"
    Assert-Equal "review-001,exec-001,verify-001" ($state.runs.run_id -join ",") "Git run history"
    foreach ($run in $state.runs) {
        Assert-True ([IO.Directory]::Exists((Join-Path $fixture.TaskDir $run.run_dir))) "Missing round directory"
        Assert-True ([IO.File]::Exists((Join-Path $fixture.TaskDir $run.artifact_path))) "Missing round artifact"
        Assert-True ($run.started_at -and $run.finished_at -and $run.exit_code -eq 0) "Incomplete run metadata"
        Assert-Equal ($PSVersionTable.PSVersion.ToString()) $run.powershell_version "PowerShell version in state"
        if ($run.action -eq "verify") {
            Assert-True ($null -eq $run.model) "verify used a model"
            Assert-True ($null -eq $run.review_mode) "verify recorded a review_mode"
        } else {
            $cliRecord = Read-Json (Join-Path $fixture.TaskDir $run.artifact_path)
            $expectedSandbox = if ($run.action -eq "review") { "read-only" } else { "workspace-write" }
            Assert-Equal $expectedSandbox $cliRecord.sandbox "Actual sandbox argument"
            Assert-Equal "gpt-6.2-sol" $run.model "Codex model in state"
            Assert-Equal $run.model $cliRecord.model "Actual CLI model argument"
            Assert-Equal "max" $run.reasoning_effort "Codex effort in state"
            Assert-True ($cliRecord.configs -contains "model_reasoning_effort='max'") "Actual CLI effort argument: $($cliRecord.configs -join ', ')"
            Assert-True ($cliRecord.configs -contains "approval_policy='never'") "Actual CLI approval policy: $($cliRecord.configs -join ', ')"
            Assert-True (-not $cliRecord.skip_git) "Git project received --skip-git-repo-check"
            if ($run.action -eq "review") {
                Assert-Equal "gemini-lead" $run.review_mode "Default review_mode in state"
                Assert-True ($cliRecord.prompt -match "模式：gemini-lead") "Default review prompt missing gemini-lead marker"
                Assert-True ($cliRecord.prompt -match "请勿提出替换整体框架") "gemini-lead prompt missing framework lock instruction"
            } else {
                Assert-True ($null -eq $run.review_mode) "exec recorded a review_mode"
            }
        }
    }
    Write-Pass 6 "Git 闭环通过，保留初始脏文件并记录模型、基线、默认 gemini-lead 模式和轮次"

    $fixture = New-Fixture -Name "non git workflow"
    Assert-Success (Invoke-Runner $fixture review -Options @{ ReviewMode = "co-design" }) "Non-Git co-design review"
    Approve-Fixture $fixture
    Assert-Success (Invoke-Runner $fixture exec) "Non-Git exec"
    Assert-Success (Invoke-Runner $fixture verify) "Non-Git verify"
    $state = Get-State $fixture
    Assert-Equal "verified" $state.status "Final non-Git state"
    Assert-Equal "co-design" $state.runs[0].review_mode "co-design review_mode in state"
    $reviewRecord = Read-Json (Join-Path $fixture.TaskDir $state.runs[0].artifact_path)
    Assert-True ($reviewRecord.prompt -match "模式：co-design") "co-design review prompt missing marker"
    Assert-True ($reviewRecord.prompt -match "建设性") "co-design review prompt missing constructive synthesis guidance"
    Assert-True (-not $state.approval.baseline.is_git) "Non-Git baseline state"
    $baseline = Read-Json (Join-Path $fixture.TaskDir $state.approval.baseline.manifest_path)
    Assert-Equal $abcHash $baseline.'source.txt' "Non-Git baseline file hash"
    Assert-Equal 1 @($baseline.PSObject.Properties).Count "Non-Git baseline excludes workflow artifacts"
    foreach ($run in @($state.runs[0], $state.runs[1])) {
        $cliRecord = Read-Json (Join-Path $fixture.TaskDir $run.artifact_path)
        Assert-True $cliRecord.skip_git "Non-Git project did not receive --skip-git-repo-check"
    }
    $verification = Read-Json (Join-Path $fixture.TaskDir "runs\verify-001\verification.json")
    Assert-True ($verification.scope_ok -and $verification.tests_ok) "Non-Git scope and tests"
    Assert-True ([IO.File]::Exists((Join-Path $fixture.TaskDir "runs\verify-001\verify_output.log"))) "Missing verification output"
    Write-Pass 7 "非 Git 闭环通过，正确传递跳过 Git 检查参数并写入基线"
} finally {
    $resolved = (Get-Item -LiteralPath $fixtureRoot -Force).FullName
    if (-not $resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        -not ([IO.Path]::GetFileName($resolved) -match '^gemini-codex-runner-test [0-9a-f]{32}$') -or
        ([IO.File]::GetAttributes($resolved) -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing to clean up a path outside the isolated fixture: $resolved"
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}

Write-Host "PowerShell $($PSVersionTable.PSVersion) 的 7 组本地模拟回归测试全部通过。"
exit 0
