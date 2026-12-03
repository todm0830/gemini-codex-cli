---
name: gemini-codex-cli
description: >-
  使用 Gemini 规划、Codex CLI 只读审核、用户批准、Codex 实现及独立验收的本地协同开发工作流。
  当用户提到“双模型协作”“让 GPT 审核并执行”或调用 /gemini-codex-cli 时使用。
---

# Gemini + Codex CLI 协同开发工作流

每项任务使用目标项目根目录下的独立 `.workflow/<TaskId>/` 目录。以下命令在项目目录中的 Windows PowerShell 5.1 或 pwsh 7 内运行（若当前终端不在目标项目根目录，请显式追加 `-ProjectDir "<项目路径>"`）。用 PowerShell 调用运算符 `&` 传递文件和命令数组。

```powershell
$runner = Join-Path $HOME ".gemini\config\skills\gemini-codex-cli\scripts\codex-runner.ps1"
$taskId = "20261202-01"
```

runner 自动定位 Codex 桌面版 CLI，默认使用 `gpt-6.2-sol` 和 `max`，支持 `-CodexPath`、`-Model`、`-ReasoningEffort` 和 `-ReviewMode` 覆盖。review 和 exec 需要外层终端可访问 Codex 服务及相应登录态。非 Git 目录会自动传入 `--skip-git-repo-check`。

## 协作权重模式（`-ReviewMode`）

在进入阶段 1 与阶段 2 前，确定本次方案制定的双模型权重模式（用户可在对话中直接指定，未指定时默认使用 `gemini-lead`；若任务属于开放性架构/算法选型，可在阶段 1 简要向用户确认是否改用 `co-design`）：

| 模式 | 参数值 | 方案权重与分工 | 阶段 3（Gemini 修订）采纳原则 |
| :--- | :--- | :--- | :--- |
| **Gemini 主导（默认）** | `gemini-lead` | **以 Gemini 的方案框架为主**。Codex 仅负责可行性检查、理论/公式/逻辑错误排查与边界疏漏审查，不提出替换整体框架或风格偏好类重构建议（除非证明原框架不可行）。 | 必须修复所有经证实的理论错误与硬性疏漏；**严格保留既有主框架**，对越界重构建议默认驳回并说明理由。 |
| **双模型综合** | `co-design` | **Gemini 拟定初版，双方优势综合**。Codex 除查错外，可提出有收益/代价依据的建设性架构、算法或实现优化建议，最终方案为双方综合结果。 | 逐条评估错误修复与建设性优化，择优融合进 `03_task_spec.md`；在汇报中区分“错误修复”与“方案融合点”，重大路线分歧交由用户拍板。 |

## 阶段 1　Gemini 拟定方案

在任务目录中写入 `01_plan.md`，列明目标、拟修改文件、接口和边界条件，以及可执行的验收命令（并在顶部注明本次采用的协作权重模式 `gemini-lead` 或 `co-design`）。

## 阶段 2　Codex 只读审核

```powershell
# 默认 gemini-lead（Gemini 主导框架，Codex 只查可行性/理论错误/疏漏）
& $runner -Action review -TaskId $taskId

# 或切换为 co-design（双模型综合方案）
& $runner -Action review -TaskId $taskId -ReviewMode co-design
```

runner 使用 `read-only` 沙箱，并将本次 `review_mode` 记录到 `state.json`。本轮退出码为 0、生成非空报告且工作区文件无变动时，才发布顶层 `02_review.md`。新任务此时进入 `reviewed`。Gemini 按上述协作权重模式逐条评估审核意见。

## 阶段 3　人工确认与批准记录

将最终要求写入 `03_task_spec.md`，列明目标、修改范围和必跑测试。向用户提交采纳与驳回理由、任务摘要、允许修改的路径、验收命令和任务书 SHA-256，收到明确批准后调用 approve。

```powershell
$specHash = & $runner -Action hash -TaskId $taskId
# 收到明确批准后填写与用户批准一致的路径和命令。
$approval = @{
    Action = "approve"
    TaskId = $taskId
    ExpectedSpecHash = $specHash
    AllowedPaths = @("calculator.py", "test_calculator.py")
    VerifyCommands = @("python -m unittest discover -v")
}
& $runner @approval
```

approve 将任务标记为 `approved`。批准记录包含哈希、批准人、时间、路径、命令及代码基线。`-ApprovedBy` 默认当前用户名，可填写实际批准人。Git 基线记录 HEAD 和已有代码改动，非 Git 基线记录在 `baseline_manifest.json`。允许路径按项目根目录记录，文件使用完整相对路径，目录前缀以 / 结尾。空路径清单关闭范围筛查。空命令清单表示没有已批准的必跑命令。

## 阶段 4　Codex 执行

```powershell
& $runner -Action exec -TaskId $taskId -ExpectedSpecHash $specHash
```

runner 读取批准记录并比对当前任务书哈希，传入 `-ExpectedSpecHash` 时也会校验该值。Codex 使用 `workspace-write` 沙箱。本轮成功生成 `summary.md` 后发布顶层 `04_exec_summary.md`，保存本轮实际新增、修改、删除路径，并进入 `awaiting_verification`。

## 阶段 5　Gemini 独立验收

```powershell
& $runner -Action verify -TaskId $taskId
```

verify 核对最近一次成功执行的变更范围，并在 `-ProjectDir` 中逐条独立执行已批准的 PowerShell 命令。通过 `-VerifyCommands` 传入的命令会追加到已批准命令之后。只有范围与测试均通过才进入 `verified`。验收失败后可在 `verification_failed` 状态重新验收。若重新执行实现，以新一轮执行结果进入待验收状态。

各轮产物位于 `.workflow/<TaskId>/runs/` 下的 `review-001`、`exec-001`、`verify-001` 等目录。每轮都有 `runner.log`，执行轮次包含 `changed_files.json`，验收轮次包含 `verification.json` 和 `verify_output.log`。`state.json` 记录批准及轮次，`finished_at` 为空表示该轮未正常收尾。变更比对涵盖项目文件及其他工作流文件，排除 Git 内部文件、项目 Python 字节码缓存和本轮 Codex 输出文件。

交付时以 `verification.json` 和验收命令的实际退出码为依据，结合执行摘要说明改动。运行脚本自身的零额度测试时使用本地模拟 CLI。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$HOME\.gemini\config\skills\gemini-codex-cli\scripts\test-codex-runner.ps1"
```
