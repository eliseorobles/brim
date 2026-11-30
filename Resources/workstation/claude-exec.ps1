# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Robles Consulting LLC
#
# claude-exec.ps1: Non-interactive Claude Code queue executor for isolated
# Windows workstation slots. Disables built-in WebSearch, WebFetch, and MCP
# tools (note: local shell & file tools remain enabled for trusted local briefs),
# enforces $0 paid-overage and stream model-ID locks (blocking silent fallback),
# and runs deterministic post-execution ML AST & artifact checks.

param(
  [Parameter(Mandatory = $true)][string]$Brief,
  [Parameter(Mandatory = $true)][string]$Last,
  [Parameter(Mandatory = $true)][string]$WorkDir,
  [Parameter(Mandatory = $true)][string]$SlotConfigDir,
  [string]$ExpectedModel = 'claude-opus-5-5',
  [string]$Effort = 'xhigh',
  [string]$ResultJson = '',
  [string]$PostcheckWorkDir = '',
  [string]$ClaudeExe = '',
  [string]$PythonExe = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if (-not $ClaudeExe) {
  $wsCfgPath = Join-Path $PSScriptRoot 'workstation-config.json'
  if ($env:BRIM_CLAUDE_EXE -and (Test-Path -LiteralPath $env:BRIM_CLAUDE_EXE -PathType Leaf)) {
    $ClaudeExe = $env:BRIM_CLAUDE_EXE
  } elseif (Test-Path -LiteralPath $wsCfgPath -PathType Leaf) {
    try {
      $wsObj = (Get-Content -LiteralPath $wsCfgPath -Raw -Encoding UTF8) | ConvertFrom-Json
      if ($wsObj.claudeExe -and (Test-Path -LiteralPath ([string]$wsObj.claudeExe) -PathType Leaf)) {
        $ClaudeExe = [string]$wsObj.claudeExe
      }
    } catch {}
  }
  if (-not $ClaudeExe) {
    $adminCopy = 'C:\ProgramData\Brim\tools\bin\claude.exe'
    if (Test-Path -LiteralPath $adminCopy -PathType Leaf) {
      $ClaudeExe = $adminCopy
    } else {
      $ClaudeExe = (Get-Command claude.exe -ErrorAction Stop).Source
    }
  }
}

# Verify the slot's .claude.json does not have paid overage (`extra_usage.is_enabled == true`)
$slotCfgJson = Join-Path $SlotConfigDir '.claude.json'
if (Test-Path -LiteralPath $slotCfgJson -PathType Leaf) {
  try {
    $cfgObj = (Get-Content -LiteralPath $slotCfgJson -Raw -Encoding UTF8) | ConvertFrom-Json
    if ($cfgObj.cachedUsageUtilization -and $cfgObj.cachedUsageUtilization.utilization -and
        $cfgObj.cachedUsageUtilization.utilization.extra_usage -and
        $cfgObj.cachedUsageUtilization.utilization.extra_usage.is_enabled -eq $true) {
      Write-Output "ERROR: refused: Claude slot $SlotConfigDir has paid extra_usage enabled"
      exit 2
    }
  } catch {}
}

$promptText = [IO.File]::ReadAllText($Brief, [Text.Encoding]::UTF8)
$utf8NoBom = New-Object System.Text.UTF8Encoding $false
$promptBytes = $utf8NoBom.GetBytes($promptText)

$antiSabotageContract = 'Research integrity contract: never freeze or detach intended trainable layers, never slice datasets or evaluation splits below full declared cohorts, never recompute frozen encoders inside training steps without caching, and never write PASS unless measured output artifacts confirm it.'

$claudeArgs = @(
  '-p',
  '--model', $ExpectedModel,
  '--effort', $Effort,
  '--dangerously-skip-permissions',
  '--setting-sources', '""',
  '--mcp-config', '{"mcpServers":{}}',
  '--strict-mcp-config',
  '--disallowedTools', 'WebSearch', 'WebFetch',
  '--append-system-prompt', $antiSabotageContract,
  '--output-format', 'stream-json',
  '--verbose'
)

$quoted = ($claudeArgs | ForEach-Object {
  if ($_ -eq '""') { '""' }
  elseif ($_ -match '[\s"{}]') { '"' + ($_ -replace '\\(?=\\*"|$)', '\\' -replace '"', '\"') + '"' }
  else { $_ }
}) -join ' '

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $ClaudeExe
$psi.Arguments = $quoted
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.WorkingDirectory = $WorkDir
$psi.StandardOutputEncoding = [Text.Encoding]::UTF8
$psi.StandardErrorEncoding = [Text.Encoding]::UTF8

# Strict environment isolation: subscription OAuth in SlotConfigDir ONLY ($0 API billing)
foreach ($removeKey in @(
  'ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_BASE_URL',
  'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX',
  'CLAUDE_SECURESTORAGE_CONFIG_DIR', 'CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT'
)) {
  if ($psi.EnvironmentVariables.ContainsKey($removeKey)) {
    $psi.EnvironmentVariables.Remove($removeKey)
  }
}
$psi.EnvironmentVariables['CLAUDE_CONFIG_DIR'] = $SlotConfigDir
$psi.EnvironmentVariables['DISABLE_AUTOUPDATER'] = '1'

$proc = [System.Diagnostics.Process]::Start($psi)
$errTask = $proc.StandardError.ReadToEndAsync()
$proc.StandardInput.BaseStream.Write($promptBytes, 0, $promptBytes.Length)
$proc.StandardInput.BaseStream.Flush()
$proc.StandardInput.Close()

$seenModels = New-Object System.Collections.Generic.List[string]
$sawResult = $false
$finalText = ''
$exitCode = 1

try {
  while ($true) {
    $line = $proc.StandardOutput.ReadLine()
    if ($null -eq $line) { break }
    if (-not $line.Trim()) { continue }
    $ev = $null
    try { $ev = $line | ConvertFrom-Json } catch { continue }
    if (-not $ev) { continue }

    $evType = [string]$ev.type
    if ($evType -eq 'system' -and [string]$ev.subtype -eq 'init') {
      $sid = [string]$ev.session_id
      $m = [string]$ev.model
      Write-Output "Claude Code ($m)"
      Write-Output "workdir: $WorkDir"
      Write-Output "slot: $SlotConfigDir"
      if ($sid) { Write-Output "session id: $sid" }
      if ($m) {
        $seenModels.Add($m)
        if (-not ($m.ToLowerInvariant().StartsWith($ExpectedModel.ToLowerInvariant()))) {
          Write-Output "ERROR: model fallback detected on init: got '$m', expected '$ExpectedModel'"
          $exitCode = 2
          break
        }
      }
    }
    elseif ($evType -eq 'assistant' -and $ev.message) {
      if ($ev.error) {
        Write-Output ("ERROR: claude assistant error: " + [string]$ev.error)
      }
      $turnModel = [string]$ev.message.model
      if ($turnModel) {
        $seenModels.Add($turnModel)
        if (-not ($turnModel.ToLowerInvariant().StartsWith($ExpectedModel.ToLowerInvariant()))) {
          Write-Output "ERROR: serving fallback detected mid-run: got '$turnModel', expected '$ExpectedModel'"
          $exitCode = 2
          break
        }
      }
      foreach ($block in @($ev.message.content)) {
        if ([string]$block.type -eq 'tool_use') {
          $tn = [string]$block.name
          if ($tn -in @('WebSearch', 'WebFetch')) {
            Write-Output "ERROR: disallowed web tool '$tn' in offline queue job"
            $exitCode = 2
            break
          }
          Write-Output "[tool] $tn"
        }
        elseif ([string]$block.type -eq 'text' -and $ev.error -and $block.text) {
          Write-Output ([string]$block.text).TrimEnd()
        }
      }
      if ($exitCode -eq 2) { break }
    }
    elseif ($evType -eq 'result') {
      $sawResult = $true
      $isError = [bool]$ev.is_error
      $finalText = [string]$ev.result
      $errsText = if ($ev.errors) { (@($ev.errors) -join ' | ') } else { '' }
      if ($finalText -and $finalText.Trim()) {
        [IO.File]::WriteAllText($Last, $finalText, $utf8NoBom)
      }
      if ($isError) {
        $combinedErr = (@($finalText, $errsText) | Where-Object { $_ -and $_.Trim() }) -join ' | '
        Write-Output "ERROR: claude ended with error: $combinedErr"
        $exitCode = 1
      } else {
        $exitCode = 0
      }
      break
    }
  }
}
finally {
  try { [void]$proc.WaitForExit(2000) } catch {}
  if (-not $proc.HasExited) {
    try { & taskkill.exe /T /F /PID $proc.Id >$null 2>$null } catch {}
  }
}

if (-not $sawResult) {
  $stderrText = ''
  try { if ($errTask.Wait(2000)) { $stderrText = [string]$errTask.Result } } catch {}
  Write-Output ("ERROR: claude exited without result event: " + (($stderrText -split "`r?`n" | Select-Object -Last 6) -join ' | '))
  if ($exitCode -eq 0) { $exitCode = 1 }
}

# Post-execution deterministic ML AST + model-lock + artifact verification
$stage0Py = Join-Path $PSScriptRoot 'stage0_verify.py'
if ($exitCode -eq 0 -and (Test-Path -LiteralPath $stage0Py -PathType Leaf)) {
  if (-not $PythonExe) {
    $venvPy = Join-Path $WorkDir '.venv\Scripts\python.exe'
    $PythonExe = if ($env:BRIM_PYTHON_EXE -and (Test-Path -LiteralPath $env:BRIM_PYTHON_EXE)) {
      $env:BRIM_PYTHON_EXE
    } elseif (Test-Path -LiteralPath $venvPy) {
      $venvPy
    } else {
      'python.exe'
    }
  }
  $modelsCsv = ($seenModels -join ',')
  $scanDir = if ($PostcheckWorkDir -and (Test-Path -LiteralPath $PostcheckWorkDir -PathType Container)) { $PostcheckWorkDir } else { $WorkDir }
  $pyArgs = @('-I', '-B', $stage0Py, 'postcheck', '--workdir', $scanDir, '--last-md', $Last,
              '--expected-model', $ExpectedModel, '--stream-models', $modelsCsv)
  if ($ResultJson) { $pyArgs += @('--result-json', $ResultJson) }
  $guardOut = @(& $PythonExe @pyArgs 2>&1 | ForEach-Object { "$_" })
  if ($LASTEXITCODE -ne 0) {
    Write-Output ("ERROR: deterministic ML postcheck rejected output: " + ($guardOut -join ' | '))
    $exitCode = 3
  }
}

exit $exitCode
