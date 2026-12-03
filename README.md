# gemini-codex-cli

An **Antigravity Skill** for local dual-agent software development on Windows:

- **Gemini (Antigravity)** orchestrates the workflow, explores the codebase, drafts the plan, digests review feedback, writes the final task specification, and runs independent verification.
- **GPT (Codex Desktop CLI)** acts as an independent **read-only reviewer** first, and then as a **sandboxed implementer** only after explicit human approval bound to a SHA-256 hash.

---

## Workflow Overview

```text
Stage 1: Plan        Gemini writes .workflow/<TaskId>/01_plan.md
   │
Stage 2: Review      codex-runner.ps1 -Action review
   │                 └─ Codex CLI (sandbox: read-only, approval_policy: never)
   │                    Outputs runs/review-001/report.md → publishes 02_review.md
   │
Stage 3: Approve     Gemini writes 03_task_spec.md & presents SHA-256 + scope + verify commands
   │                 └─ User approves → codex-runner.ps1 -Action approve
   │                    Records spec hash, baseline (Git or manifest), allowed paths & verify commands in state.json
   │
Stage 4: Execute     codex-runner.ps1 -Action exec -ExpectedSpecHash <SHA256>
   │                 └─ Codex CLI (sandbox: workspace-write, approval_policy: never)
   │                    Outputs runs/exec-001/summary.md → status: awaiting_verification
   │
Stage 5: Verify      codex-runner.ps1 -Action verify
                     └─ Checks actual changed files against allowed_paths
                        Independently runs approved verify commands → status: verified / verification_failed
```

## Key Safeguards

- **Configurable planning weight (`-ReviewMode`)**: Choose between `gemini-lead` (default — Gemini owns the main framework while Codex strictly audits feasibility, theoretical/logic errors, and omissions without unsolicited rewrites) and `co-design` (Codex also proposes constructive architectural/algorithmic improvements to synthesize with Gemini's plan). The selected mode is recorded in `state.json`.
- **Per-round artifact isolation (`runs/<action>-XXX/`)**: Retries never accidentally reuse stale `02_review.md` or `04_exec_summary.md` if the CLI exits `0` without producing a fresh report.
- **Hash-pinned human approval (`state.json`)**: `approve` binds the exact `03_task_spec.md` SHA-256, repository baseline, allowed file paths, and verification commands; `exec` refuses to run if the spec changes after approval and holds a read lock during execution.
- **Independent verification gate (`verify`)**: `exec` only advances the task to `awaiting_verification`. Only passing both scope checks and independent test execution moves the task to `verified`.
- **Git & non-Git support**: Automatically detects whether the target directory is a Git repository; in non-Git directories it passes `--skip-git-repo-check` and tracks changes via SHA-256 file manifests.
- **Windows PowerShell 5.1 & PowerShell 7 compatible**: Uses .NET native `SHA256` directly (zero dependency on `Get-FileHash` module auto-loading), atomic file replacement, and workflow lock files.
- **Automatic Codex Desktop CLI resolution**: Dynamically resolves the latest MSIX-installed `OpenAI.Codex` bundled CLI (`app\resources\codex.exe`), avoiding legacy `0.130.x` CLI conflicts in `PATH`.

---

## Prerequisites

- **Windows 10 / 11** with Windows PowerShell 5.1 or PowerShell 7 (`pwsh`)
- **Google Antigravity** (v2.x)
- **OpenAI Codex Desktop** installed and signed in (provides bundled `codex.exe`, or override via `-CodexPath`)

---

## Installation

### Option A: Global Skill (Recommended — available across all projects)

Clone directly into Antigravity's global skills directory:

```powershell
git clone https://github.com/todm0830/gemini-codex-cli.git "$HOME\.gemini\config\skills\gemini-codex-cli"
```

### Option B: Project-Level Skill

Clone into a single repository's `.agents/skills/` folder:

```powershell
git clone https://github.com/todm0830/gemini-codex-cli.git ".agents\skills\gemini-codex-cli"
```

> If installed at project level, update `$runner` in `SKILL.md` to `".\.agents\skills\gemini-codex-cli\scripts\codex-runner.ps1"`.

---

## Usage in Antigravity

Open any project in Antigravity and trigger the skill explicitly:

```text
/gemini-codex-cli Add rate limiting to the login endpoint
```

You can also override the review weight mode (`gemini-lead` or `co-design`), Codex model (`gpt-6.2-sol`), or reasoning effort (`max`) via runner parameters:

```powershell
$runner = Join-Path $HOME ".gemini\config\skills\gemini-codex-cli\scripts\codex-runner.ps1"
# Default: Gemini-led framework, Codex audits feasibility/errors/omissions
& $runner -Action review -TaskId 20261202-01 -ReviewMode "gemini-lead"
# Co-design: Codex also proposes constructive optimizations for synthesis
& $runner -Action review -TaskId 20261202-01 -ReviewMode "co-design" -Model "gpt-6.2-sol" -ReasoningEffort "max"
```

> Add `.workflow/` to your project's `.gitignore` (or `.git/info/exclude`) so task handoff artifacts are not committed.

---

## Zero-Quota Regression Tests

The repository includes a self-contained 7-case regression test suite using a local mock CLI (consumes zero API quota):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\test-codex-runner.ps1
```

Covered cases:
1. Rejects stale/empty review reports and read-only workspace mutations while preserving the previous published report.
2. Rejects stale execution summaries and nonzero Codex exits without falsely publishing.
3. Enforces independent `verify` command execution and transitions to `verification_failed` on nonzero exit codes.
4. Detects out-of-scope file additions, modifications, and deletions against `allowed_paths`.
5. Rejects spec hash mismatches and post-approval tampering of `03_task_spec.md`.
6. Full Git repository lifecycle (`review` → `approve` → `exec` → `verify`) with dirty baseline preservation.
7. Full non-Git directory lifecycle with `--skip-git-repo-check` and baseline SHA-256 manifest tracking.
