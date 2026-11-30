# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Robles Consulting LLC
#
# pool-exec.ps1: Unified multi-provider, multi-account auto-swapping session
# dispatcher for an always-on Windows GPU workstation.
#
# CLI contract:
#   -Brief <path> -Last <path> -WorkDir <path> [-ConversationId <uuid>] [-SettingsPath <path>]
#
# Capabilities:
# 1. Deterministic 0-token Stage-0 prestage (`stage0_verify.py prestage`) to
#    classify briefs into `track-a` (Tier-1 frontier) vs `track-b` (worker pool
#    in soonest-weekly-reset order).
# 2. Same-conversation resume on short Antigravity rate windows (`Resets in <=12m`)
#    so multi-million-token cached sessions never get discarded on brief windows.
# 3. Seamless in-job cross-slot & cross-provider auto-swap on weekly/5-hour quota
#    exhaustion via `New-QuotaHandoffBrief` (without passing incompatible cross-account
#    conversation IDs).
# 4. Exits `75` (`BRIM_HOLD_QUOTA`) only if every eligible slot across all accounts
#    is simultaneously cooling down, allowing the queue runner to hold the brief in
#    `pending\` instead of moving it to `failed\`.

param(
  [Parameter(Mandatory = $true)][string]$Brief,
  [Parameter(Mandatory = $true)][string]$Last,
  [Parameter(Mandatory = $true)][string]$WorkDir,
  [string]$ConversationId = '',
  [string]$SettingsPath = '',
  [string]$QueueRoot = '',
  [string]$ResultsRoot = '',
  [string]$JobWorkRoot = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot 'pool-5090.ps1')
$wsCfg = Get-BrimWorkstationConfig
if (-not $QueueRoot) { $QueueRoot = Get-BrimQueueRoot }
if (-not $ResultsRoot) {
  $ResultsRoot = if ($env:BRIM_RESULTS_ROOT) { $env:BRIM_RESULTS_ROOT } elseif ($wsCfg -and $wsCfg.resultsRoot) { [string]$wsCfg.resultsRoot } else { Join-Path $QueueRoot 'results' }
}
if (-not $JobWorkRoot) {
  $JobWorkRoot = if ($env:BRIM_JOB_WORK_ROOT) { $env:BRIM_JOB_WORK_ROOT } elseif ($wsCfg -and $wsCfg.jobWorkRoot) { [string]$wsCfg.jobWorkRoot } else { Join-Path $QueueRoot 'work' }
}

$agySlotExec = Join-Path $PSScriptRoot 'agy-slot-exec.ps1'
$claudeExec  = Join-Path $PSScriptRoot 'claude-exec.ps1'
$stage0Py    = Join-Path $PSScriptRoot 'stage0_verify.py'
$psExe       = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

function Resolve-RealPython([string]$BaseWorkDir) {
  $candidates = @()
  if ($env:BRIM_PYTHON_EXE) { $candidates += $env:BRIM_PYTHON_EXE }
  if ($wsCfg -and $wsCfg.pythonExe) { $candidates += [string]$wsCfg.pythonExe }
  $candidates += (Join-Path $BaseWorkDir '.venv\Scripts\python.exe')
  $candidates += @(Get-ChildItem -Path 'C:\Python*\python.exe', "$env:LOCALAPPDATA\Programs\Python\Python*\python.exe" -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
  foreach ($c in $candidates) {
    if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) {
      $item = Get-Item -LiteralPath $c -ErrorAction SilentlyContinue
      if ($item -and $item.Length -gt 0 -and $c -notmatch '\\WindowsApps\\') {
        return $c
      }
    }
  }
  return 'python.exe'
}

$pythonExe   = Resolve-RealPython $WorkDir

$jobDir = [IO.Path]::GetDirectoryName($Brief)
$slug   = [IO.Path]::GetFileName($jobDir)
$bare   = $slug -replace '^\d+-', ''
$jobLog = Join-Path (Join-Path $QueueRoot 'logs') "$slug.log"
$slotMetaPath = Join-Path $jobDir 'slot.json'

$autoDir = Join-Path (Join-Path $JobWorkRoot 'autoresearch') $bare
$stdDir  = Join-Path $JobWorkRoot $bare
$jobWorkDir = if (Test-Path -LiteralPath $autoDir -PathType Container) {
  $autoDir
} elseif (Test-Path -LiteralPath $stdDir -PathType Container) {
  $stdDir
} else {
  $WorkDir
}
$resultJsonPath = Join-Path (Join-Path $ResultsRoot $bare) 'result.json'

function Quote-Arg([string]$a) {
  if ($a -eq '') { return '""' }
  if ($a -match '[\s"]') {
    return '"' + ($a -replace '\\(?=\\*"|$)', '\\' -replace '"', '\"') + '"'
  }
  return $a
}

function Invoke-ChildExec([string]$ScriptFile, [string[]]$ScriptArgs) {
  $allArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptFile) + $ScriptArgs
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $psExe
  $psi.Arguments = (($allArgs | ForEach-Object { Quote-Arg $_ }) -join ' ')
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.WorkingDirectory = $WorkDir
  $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
  $psi.StandardErrorEncoding = [Text.Encoding]::UTF8

  $p = [System.Diagnostics.Process]::Start($psi)
  $errTask = $p.StandardError.ReadToEndAsync()
  $lines = New-Object System.Collections.Generic.List[string]
  $sid = ''

  try {
    while ($true) {
      $line = $p.StandardOutput.ReadLine()
      if ($null -eq $line) { break }
      [Console]::Out.WriteLine($line)
      [Console]::Out.Flush()
      $lines.Add($line)
      if ($lines.Count -gt 120) { $lines.RemoveAt(0) }
      if (-not $sid -and $line -match '^session id:\s*([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\s*$') {
        $sid = $Matches[1]
      }
    }
  } finally {
    try { [void]$p.WaitForExit(5000) } catch {}
    if (-not $p.HasExited) {
      try { & taskkill.exe /T /F /PID $p.Id >$null 2>$null } catch {}
    }
  }

  try {
    if ($errTask.Wait(2000) -and $errTask.Result) {
      foreach ($el in ($errTask.Result -split "`r?`n")) {
        if ($el.Trim()) {
          [Console]::Out.WriteLine($el)
          [Console]::Out.Flush()
          $lines.Add($el)
        }
      }
    }
  } catch {}

  return @{
    ExitCode  = [int]$p.ExitCode
    TailText  = ($lines -join "`r`n")
    SessionId = $sid
  }
}

function Get-RunningAgyCount([string]$ExcludeSlug) {
  $count = 0
  $runDir = Join-Path $QueueRoot 'running'
  $jobsRoot = Join-Path $QueueRoot 'jobs'
  foreach ($f in @(Get-ChildItem -LiteralPath $runDir -Filter *.md -ErrorAction SilentlyContinue)) {
    $s = [IO.Path]::GetFileNameWithoutExtension($f.Name)
    if ($s -eq $ExcludeSlug) { continue }
    $meta = Join-Path (Join-Path $jobsRoot $s) 'slot.json'
    if (Test-Path -LiteralPath $meta -PathType Leaf) {
      try {
        $m = (Get-Content -LiteralPath $meta -Raw -Encoding UTF8) | ConvertFrom-Json
        if ([string]$m.provider -eq 'agy') { $count++ }
      } catch {}
    }
  }
  return $count
}

function Write-SlotMetadata($Slot, [string]$TrackName) {
  try {
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    $doc = [ordered]@{
      slot       = $Slot.name
      provider   = $Slot.provider
      model      = $Slot.model
      effort     = $Slot.effort
      track      = $TrackName
      updatedUtc = (Get-Date).ToUniversalTime().ToString('o')
    }
    [IO.File]::WriteAllText($slotMetaPath, (($doc | ConvertTo-Json -Depth 3) + "`r`n"), $utf8NoBom)
  } catch {}
}

# 1. Handle capacity resume on an existing Antigravity conversation ID
if ($ConversationId) {
  $resumeSlotDir = ''
  $resumeSlotName = ''
  if (Test-Path -LiteralPath $slotMetaPath -PathType Leaf) {
    try {
      $metaObj = (Get-Content -LiteralPath $slotMetaPath -Raw -Encoding UTF8) | ConvertFrom-Json
      if ([string]$metaObj.provider -eq 'agy' -and $metaObj.slot) {
        $resumeSlotName = [string]$metaObj.slot
        $resumeSlotDir = Join-Path (Get-BrimSlotsRoot) $resumeSlotName
      }
    } catch {}
  }
  if (-not $resumeSlotDir) {
    $pickAgy = Select-PoolSlot -Track 'track-a' -CurrentAgyRunning 0
    if ($pickAgy.Action -eq 'LAUNCH' -and $pickAgy.Slot.provider -eq 'agy') {
      $resumeSlotName = [string]$pickAgy.Slot.name
      $resumeSlotDir = [string]$pickAgy.Slot.slot_dir
    }
  }

  $childArgs = @('-Brief', $Brief, '-Last', $Last, '-WorkDir', $WorkDir, '-ConversationId', $ConversationId)
  if ($resumeSlotDir) { $childArgs += @('-SlotDir', $resumeSlotDir) }
  elseif ($SettingsPath) { $childArgs += @('-SettingsPath', $SettingsPath) }

  $res = Invoke-ChildExec $agySlotExec $childArgs
  if ($res.ExitCode -eq 0) { exit 0 }

  $failureKind = Classify-JobFailure $res.TailText
  if ($failureKind -ne 'QUOTA_ROTATE_SLOT') {
    exit $res.ExitCode
  }

  $nowUtc = (Get-Date).ToUniversalTime()
  $resetInfo = Parse-QuotaResetInfo $res.TailText $nowUtc
  if ($resetInfo -and $resetInfo.WaitSeconds -le 720 -and $resumeSlotName) {
    Set-PoolSlotCooldown -SlotName $resumeSlotName -UntilIso $resetInfo.UntilIso -Note 'short_rate_window'
    Write-Output ("[brim-pool] short agy rate window ({0}s) during resume on {1}; waiting and retrying same session {2}" -f $resetInfo.WaitSeconds, $resumeSlotName, $ConversationId)
    Start-Sleep -Seconds $resetInfo.WaitSeconds
    $res2 = Invoke-ChildExec $agySlotExec $childArgs
    if ($res2.ExitCode -eq 0 -or (Classify-JobFailure $res2.TailText) -ne 'QUOTA_ROTATE_SLOT') {
      exit $res2.ExitCode
    }
    $nowUtc = (Get-Date).ToUniversalTime()
    $resetInfo = Parse-QuotaResetInfo $res2.TailText $nowUtc
  }

  if ($resumeSlotName) {
    $untilIso = if ($resetInfo) { $resetInfo.UntilIso } else { $nowUtc.AddMinutes(60).ToString('yyyy-MM-ddTHH:mm:ssZ') }
    Set-PoolSlotCooldown -SlotName $resumeSlotName -UntilIso $untilIso -Note 'quota_exhausted_on_resume'
    Write-Output ("[brim-pool] slot {0} exhausted quota on resume (cooldown until {1}); handing off to next slot..." -f $resumeSlotName, $untilIso)
  }

  $runningBrief = Join-Path (Join-Path $QueueRoot 'running') "$slug.md"
  $origBrief = Join-Path $jobDir 'brief.md'
  $baseBrief = if (Test-Path -LiteralPath $origBrief -PathType Leaf) { $origBrief } elseif (Test-Path -LiteralPath $runningBrief -PathType Leaf) { $runningBrief } else { $Brief }
  $handoff0 = Join-Path $jobDir 'handoff-resume.md'
  New-QuotaHandoffBrief -OriginalBriefPath $baseBrief -WorkDir $WorkDir -JobWorkDir $jobWorkDir -JobLogPath $jobLog -OutBriefPath $handoff0 -PreviousSlot $resumeSlotName
  $Brief = $handoff0
  $ConversationId = ''
}

# 2. Deterministic Stage-0 prestage & track classification (0 LLM tokens)
$track = 'track-a'
$trackReason = 'default'
$runningBriefPath = Join-Path (Join-Path $QueueRoot 'running') "$slug.md"
$classifyTarget = if (Test-Path -LiteralPath $runningBriefPath -PathType Leaf) { $runningBriefPath } else { $Brief }

if (Test-Path -LiteralPath $stage0Py -PathType Leaf) {
  $pinsPath = Join-Path $jobDir 'pins.json'
  $stage0Out = Join-Path $jobDir 'stage0.json'
  $pyArgs = @('-I', '-B', $stage0Py, 'prestage', '--brief', $classifyTarget, '--repo', $WorkDir, '--out', $stage0Out)
  if (Test-Path -LiteralPath $pinsPath -PathType Leaf) {
    $pyArgs += @('--pins', $pinsPath)
  }
  try {
    & $pythonExe @pyArgs >$null 2>$null
    if (Test-Path -LiteralPath $stage0Out -PathType Leaf) {
      $s0 = (Get-Content -LiteralPath $stage0Out -Raw -Encoding UTF8) | ConvertFrom-Json
      if ($s0.track -in @('track-a', 'track-b')) {
        $track = [string]$s0.track
        $trackReason = [string]$s0.track_reason
      }
      Write-Output ("[brim-pool] stage0: slug={0} track={1} ({2}) preverified_pins={3} verified={4}" -f $slug, $track, $trackReason, $s0.verified_pin_count, $s0.verified)
    }
  } catch {}
}

# 3. Multi-slot auto-swapping execution loop
$activeBrief = $Brief
$triedSlots = @()

for ($attempt = 1; $attempt -le 8; $attempt++) {
  $agyRunning = Get-RunningAgyCount $slug
  $sel = Select-PoolSlot -Track $track -CurrentAgyRunning $agyRunning -ExcludeSlots $triedSlots

  if ($sel.Action -eq 'HOLD_QUOTA') {
    Write-Output ("BRIM_HOLD_QUOTA until={0} track={1} reason={2}" -f $sel.CooldownUntil, $track, $sel.Reason)
    exit 75
  }

  $slot = $sel.Slot
  Write-SlotMetadata $slot $track
  Write-Output ("[brim-pool] attempt={0} slot={1} provider={2} model={3} effort={4} track={5} (agy_running={6}, cap={7})" -f `
    $attempt, $slot.name, $slot.provider, $slot.model, $slot.effort, $track, $agyRunning, $sel.AgyCap)

  if ($slot.provider -eq 'agy') {
    $shortRetries = 0
    $curBrief = $activeBrief
    $curSession = ''
    while ($true) {
      $cArgs = @('-Brief', $curBrief, '-Last', $Last, '-WorkDir', $WorkDir, '-SlotDir', [string]$slot.slot_dir)
      if ($curSession) { $cArgs += @('-ConversationId', $curSession) }
      $res = Invoke-ChildExec $agySlotExec $cArgs
      if ($res.ExitCode -eq 0) { exit 0 }
      if ($res.SessionId) { $curSession = $res.SessionId }

      $kind = Classify-JobFailure $res.TailText
      if ($kind -eq 'QUOTA_ROTATE_SLOT') {
        $nowUtc = (Get-Date).ToUniversalTime()
        $rInfo = Parse-QuotaResetInfo $res.TailText $nowUtc
        if ($rInfo -and $rInfo.WaitSeconds -le 720 -and $curSession -and $shortRetries -lt 2) {
          $shortRetries++
          Set-PoolSlotCooldown -SlotName ([string]$slot.name) -UntilIso $rInfo.UntilIso -Note 'short_rate_window'
          Write-Output ("[brim-pool] short agy rate window ({0}s) on {1}; sleeping and resuming same session {2} ({3}/2)" -f `
            $rInfo.WaitSeconds, $slot.name, $curSession, $shortRetries)
          Start-Sleep -Seconds $rInfo.WaitSeconds
          $resumePrompt = Join-Path $jobDir "short-resume-$attempt-$shortRetries.md"
          $utf8NoBom = New-Object System.Text.UTF8Encoding $false
          [IO.File]::WriteAllText($resumePrompt, "Continue from where your session paused on the short rolling rate window. Check any running background processes and state files first so nothing is duplicated, then finish with result.json and your final RESULT line.", $utf8NoBom)
          $curBrief = $resumePrompt
          continue
        }

        $untilIso = if ($rInfo) { $rInfo.UntilIso } else { $nowUtc.AddMinutes(60).ToString('yyyy-MM-ddTHH:mm:ssZ') }
        Set-PoolSlotCooldown -SlotName ([string]$slot.name) -UntilIso $untilIso -Note 'quota_exhausted'
        Write-Output ("[brim-pool] slot {0} exhausted quota (cooldown until {1}); auto-swapping..." -f $slot.name, $untilIso)
        break
      }
      # Provider capacity overload or code failure: return immediately to the caller
      exit $res.ExitCode
    }
  }
  elseif ($slot.provider -eq 'claude') {
    $slotCfg = Join-Path ([string]$slot.slot_dir) '.claude-config'
    $cArgs = @(
      '-Brief', $activeBrief,
      '-Last', $Last,
      '-WorkDir', $WorkDir,
      '-SlotConfigDir', $slotCfg,
      '-ExpectedModel', [string]$slot.model,
      '-Effort', [string]$slot.effort,
      '-ResultJson', $resultJsonPath,
      '-PostcheckWorkDir', $jobWorkDir,
      '-PythonExe', $pythonExe
    )
    $res = Invoke-ChildExec $claudeExec $cArgs
    if ($res.ExitCode -eq 0) { exit 0 }

    $kind = Classify-JobFailure $res.TailText
    if ($kind -eq 'CAPACITY_SAME_SLOT') {
      Write-Output ("[brim-pool] transient overload on {0}; retrying once after 45s..." -f $slot.name)
      Start-Sleep -Seconds 45
      $res = Invoke-ChildExec $claudeExec $cArgs
      if ($res.ExitCode -eq 0) { exit 0 }
      $kind = Classify-JobFailure $res.TailText
    }

    if ($kind -eq 'QUOTA_ROTATE_SLOT') {
      $nowUtc = (Get-Date).ToUniversalTime()
      $rInfo = Parse-QuotaResetInfo $res.TailText $nowUtc
      $untilIso = if ($rInfo) { $rInfo.UntilIso } else { $nowUtc.AddMinutes(60).ToString('yyyy-MM-ddTHH:mm:ssZ') }
      Set-PoolSlotCooldown -SlotName ([string]$slot.name) -UntilIso $untilIso -Note 'claude_quota_cooldown'
      Write-Output ("[brim-pool] Claude slot {0} hit usage limit (cooldown until {1}); auto-swapping..." -f $slot.name, $untilIso)
    }
    elseif ($kind -eq 'CAPACITY_SAME_SLOT') {
      $nowUtc = (Get-Date).ToUniversalTime()
      $untilIso = $nowUtc.AddMinutes(15).ToString('yyyy-MM-ddTHH:mm:ssZ')
      Set-PoolSlotCooldown -SlotName ([string]$slot.name) -UntilIso $untilIso -Note 'claude_overloaded'
      Write-Output ("[brim-pool] Claude slot {0} overloaded (cooldown 15m); rotating slot..." -f $slot.name)
    }
    else {
      exit $res.ExitCode
    }
  }
  else {
    Write-Output ("ERROR: unsupported provider '$($slot.provider)' on slot '$($slot.name)'")
    exit 2
  }

  $triedSlots += [string]$slot.name
  $handoffPath = Join-Path $jobDir "handoff-$attempt.md"
  New-QuotaHandoffBrief -OriginalBriefPath $Brief -WorkDir $WorkDir -JobWorkDir $jobWorkDir -JobLogPath $jobLog -OutBriefPath $handoffPath -PreviousSlot ([string]$slot.name)
  $activeBrief = $handoffPath
}

Write-Output 'BRIM_HOLD_QUOTA reason=max_slot_rotations_reached'
exit 75
