# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Robles Consulting LLC
#
# pool-5090.ps1: Multi-provider, multi-account slot manager & auto-swap router
# for an always-on Windows GPU workstation.
#
# Key invariants:
# 1. Immutable per-account slot directories under `%USERPROFILE%\slots\<name>`:
#    never swaps symlinks underneath concurrently running GPU jobs.
# 2. Shared `.ssh` and `.cache` (10+ GB HuggingFace weights) via directory
#    junctions (`mklink /J`) so slots share deploy keys & weights with zero
#    duplication while keeping `.gemini` / `CLAUDE_CONFIG_DIR` 100% isolated.
# 3. Mutex-locked `pool-state.json` (`Local\BrimWorkstationPoolMutex`): safe
#    across 10 concurrent scheduled tasks.
# 4. Cross-slot handoff (`New-QuotaHandoffBrief`): transient server capacity
#    overload resumes `--conversation <uuid>` on the SAME slot; account quota
#    exhaustion cools down that slot and spawns a fresh session on the next
#    ranked slot against the existing git worktree + saved checkpoints (never
#    passing an incompatible cross-account `--conversation` UUID).
# 5. Never trashes pending briefs into `failed\` on quota exhaustion: returns
#    `Action = 'HOLD_QUOTA'` with earliest `CooldownUntil` so the runner holds
#    the brief in `pending\` until a window renews.

$ErrorActionPreference = 'Stop'

$BrimQuotaPattern = 'Individual quota reached|RESOURCE_EXHAUSTED|quota exhausted|exceeded your.*quota|hit your limit|out of extra usage|usage limit|rate_limit_error|rate_limit|billing.*limit'
$BrimCapacityPattern = 'Selected model is at capacity|MODEL_CAPACITY_EXHAUSTED|PREFILL_QUEUE_OVERLOADED|model is overloaded|overloaded_error'

# Parses Antigravity's `Resets in 143h16m35s` (or `3m54s`) into `@{ UntilIso; WaitSeconds }`,
# or returns `$null` when no relative reset duration is present.
function Parse-QuotaResetInfo([string]$LogTail, [datetime]$NowUtc) {
  if ($LogTail -match 'Resets in\s+(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?') {
    $h = if ($Matches[1]) { [int]$Matches[1] } else { 0 }
    $m = if ($Matches[2]) { [int]$Matches[2] } else { 0 }
    $s = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
    $totalSec = ($h * 3600) + ($m * 60) + $s
    if ($totalSec -gt 0) {
      $padded = $totalSec + 25
      return @{
        UntilIso    = $NowUtc.AddSeconds($padded).ToString('yyyy-MM-ddTHH:mm:ssZ')
        WaitSeconds = $padded
      }
    }
  }
  return $null
}

function Parse-QuotaResetUtc([string]$LogTail, [datetime]$NowUtc) {
  $info = Parse-QuotaResetInfo $LogTail $NowUtc
  if ($info) { return $info.UntilIso }
  return $null
}

# Rolls weekly reset timestamps forward in 7-day increments once passed so an
# always-on workstation never sorts an already-renewed window ahead of one
# expiring later the same week.
function Get-EffectiveWeeklyResetUtc([string]$IsoText, [datetime]$NowUtc) {
  if (-not $IsoText) { return '9999-12-31T00:00:00Z' }
  try {
    $dt = [datetime]::Parse($IsoText).ToUniversalTime()
    while ($dt -le $NowUtc) {
      $dt = $dt.AddDays(7)
    }
    return $dt.ToString('yyyy-MM-ddTHH:mm:ssZ')
  } catch {
    return '9999-12-31T00:00:00Z'
  }
}

function Get-BrimWorkstationConfig {
  $cfgPath = Join-Path $PSScriptRoot 'workstation-config.json'
  if (Test-Path -LiteralPath $cfgPath -PathType Leaf) {
    try { return ((Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8) | ConvertFrom-Json) } catch {}
  }
  return $null
}

function Get-BrimSlotsRoot {
  if ($env:BRIM_SLOTS_ROOT) { return $env:BRIM_SLOTS_ROOT }
  $cfg = Get-BrimWorkstationConfig
  if ($cfg -and $cfg.slotsRoot) { return [string]$cfg.slotsRoot }
  return (Join-Path $env:USERPROFILE 'slots')
}

function Get-BrimQueueRoot {
  if ($env:BRIM_QUEUE_ROOT) { return $env:BRIM_QUEUE_ROOT }
  $cfg = Get-BrimWorkstationConfig
  if ($cfg -and $cfg.queueRoot) { return [string]$cfg.queueRoot }
  return (Join-Path $env:USERPROFILE 'brim-queue')
}

function Get-BrimPoolStatePath {
  if ($env:BRIM_POOL_STATE) { return $env:BRIM_POOL_STATE }
  $cfg = Get-BrimWorkstationConfig
  if ($cfg -and $cfg.poolState) { return [string]$cfg.poolState }
  $dir = Join-Path $env:USERPROFILE 'brim-queue'
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  return (Join-Path $dir 'pool-state.json')
}

function Invoke-WithPoolMutex([scriptblock]$Body) {
  $mutex = New-Object System.Threading.Mutex($false, 'Local\BrimWorkstationPoolMutex')
  $acquired = $false
  try {
    $acquired = $mutex.WaitOne([TimeSpan]::FromSeconds(30))
  } catch [System.Threading.AbandonedMutexException] {
    $acquired = $true
  }
  if (-not $acquired) { throw 'Timed out waiting for BrimWorkstationPoolMutex' }
  try {
    & $Body
  } finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
  }
}

function Read-PoolStateUnlocked {
  $path = Get-BrimPoolStatePath
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
    return [ordered]@{
      schema        = 'brim.workstation.pool.v1'
      conserve_cap  = 0
      slots         = @()
    }
  }
  $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
  if (-not $raw.Trim()) {
    return [ordered]@{ schema = 'brim.workstation.pool.v1'; conserve_cap = 0; slots = @() }
  }
  return ($raw | ConvertFrom-Json)
}

function Write-PoolStateUnlocked($State) {
  $path = Get-BrimPoolStatePath
  $tmp = "$path.tmp.$PID"
  $utf8NoBom = New-Object System.Text.UTF8Encoding $false
  [IO.File]::WriteAllText($tmp, (($State | ConvertTo-Json -Depth 6) + "`r`n"), $utf8NoBom)
  Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Ensure-DirectoryJunction([string]$LinkPath, [string]$TargetPath) {
  if (-not (Test-Path -LiteralPath $TargetPath -PathType Container)) {
    New-Item -ItemType Directory -Force -Path $TargetPath | Out-Null
  }
  if (Test-Path -LiteralPath $LinkPath) { return }
  $out = & cmd.exe /d /c mklink /J "`"$LinkPath`"" "`"$TargetPath`"" 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "mklink /J failed for $LinkPath -> $TargetPath`: $($out -join ' ')"
  }
}

# Creates an isolated per-account slot folder under %USERPROFILE%\slots\<SlotName>
# and registers it in pool-state.json (idempotent).
function Initialize-PoolSlot {
  param(
    [Parameter(Mandatory = $true)][ValidatePattern('^[a-z0-9][a-z0-9._-]{0,39}$')][string]$SlotName,
    [Parameter(Mandatory = $true)][ValidateSet('agy', 'claude', 'codex')][string]$Provider,
    [Parameter(Mandatory = $true)][ValidateSet('tier1', 'opus', 'astra', 'sol')][string]$Tier,
    [string]$Model = '',
    [string]$Effort = 'high',
    [string]$WeeklyResetsAt = ''
  )

  $slotsRoot = Get-BrimSlotsRoot
  $slotDir = Join-Path $slotsRoot $SlotName
  New-Item -ItemType Directory -Force -Path $slotDir | Out-Null

  # Share SSH keys, gitconfig, and HuggingFace model caches across all slots.
  Ensure-DirectoryJunction (Join-Path $slotDir '.ssh') (Join-Path $env:USERPROFILE '.ssh')
  Ensure-DirectoryJunction (Join-Path $slotDir '.cache') (Join-Path $env:USERPROFILE '.cache')
  $gitCfgSrc = Join-Path $env:USERPROFILE '.gitconfig'
  $gitCfgDst = Join-Path $slotDir '.gitconfig'
  if ((Test-Path -LiteralPath $gitCfgSrc -PathType Leaf) -and -not (Test-Path -LiteralPath $gitCfgDst)) {
    Copy-Item -LiteralPath $gitCfgSrc -Destination $gitCfgDst -Force
  }

  $defaultModel = switch ($Provider) {
    'agy'    { 'gemini-4-carbon-high' }
    'claude' { if ($Tier -eq 'tier1') { 'claude-mythos-5-2' } else { 'claude-opus-5-5' } }
    'codex'  { if ($Tier -eq 'astra') { 'gpt-6.2-astra' } else { 'gpt-6.2-sol' } }
  }
  if (-not $Model) { $Model = $defaultModel }

  if ($Provider -eq 'agy') {
    $agyDir = Join-Path $slotDir '.gemini\antigravity-cli'
    $cfgDir = Join-Path $slotDir '.gemini\config'
    New-Item -ItemType Directory -Force -Path $agyDir, $cfgDir | Out-Null
    $settingsFile = Join-Path $agyDir 'settings.json'
    if (-not (Test-Path -LiteralPath $settingsFile)) {
      $utf8NoBom = New-Object System.Text.UTF8Encoding $false
      [IO.File]::WriteAllText($settingsFile, "{`r`n  `"useG1Credits`": false`r`n}`r`n", $utf8NoBom)
    }
    $baseHooks = Join-Path $env:USERPROFILE '.gemini\config\hooks.json'
    if (Test-Path -LiteralPath $baseHooks -PathType Leaf) {
      Copy-Item -LiteralPath $baseHooks -Destination (Join-Path $cfgDir 'hooks.json') -Force
    }
    $baseSkills = Join-Path $env:USERPROFILE '.gemini\config\skills'
    if (Test-Path -LiteralPath $baseSkills -PathType Container) {
      Ensure-DirectoryJunction (Join-Path $cfgDir 'skills') $baseSkills
    }
  }
  elseif ($Provider -eq 'claude') {
    $claudeDir = Join-Path $slotDir '.claude-config'
    New-Item -ItemType Directory -Force -Path $claudeDir | Out-Null
  }
  elseif ($Provider -eq 'codex') {
    $codexDir = Join-Path $slotDir '.codex-home'
    New-Item -ItemType Directory -Force -Path $codexDir | Out-Null
  }

  Invoke-WithPoolMutex {
    $state = Read-PoolStateUnlocked
    $prior = @($state.slots | Where-Object { $_.name -eq $SlotName } | Select-Object -First 1)
    $existing = @($state.slots | Where-Object { $_.name -ne $SlotName })
    $enabledVal = if ($prior.Count -gt 0 -and $null -ne $prior[0].enabled) { [bool]$prior[0].enabled } else { $true }
    $cooldownVal = if ($prior.Count -gt 0) { $prior[0].cooldown_until } else { $null }
    $noteVal = if ($prior.Count -gt 0) { $prior[0].note } else { $null }
    $weeklyVal = if ($WeeklyResetsAt) { $WeeklyResetsAt } elseif ($prior.Count -gt 0) { $prior[0].weekly_resets_at } else { $null }
    $entry = [ordered]@{
      name             = $SlotName
      provider         = $Provider
      tier             = $Tier
      model            = $Model
      effort           = $Effort
      slot_dir         = $slotDir
      enabled          = $enabledVal
      cooldown_until   = $cooldownVal
      weekly_resets_at = $weeklyVal
      note             = $noteVal
    }
    $state.slots = @($existing + $entry)
    Write-PoolStateUnlocked $state
  }
}

function Test-SlotCoolingDown($Slot, [datetime]$NowUtc) {
  if (-not $Slot.enabled) { return $true }
  if (-not $Slot.cooldown_until) { return $false }
  try {
    $until = [datetime]::Parse([string]$Slot.cooldown_until).ToUniversalTime()
    return ($until -gt $NowUtc)
  } catch {
    return $false
  }
}

# Picks the optimal available slot for `track-a` or `track-b` at NowUtc.
# Track A: agy (tier1, capped when conserving) -> claude-mythos (tier1) -> codex (astra) -> claude (opus) -> HOLD_QUOTA
# Track B: claude (opus, soonest rolling weekly reset first) -> codex (sol) -> agy (under cap) -> HOLD_QUOTA
function Select-PoolSlot {
  param(
    [Parameter(Mandatory = $true)][ValidateSet('track-a', 'track-b')][string]$Track,
    [int]$CurrentAgyRunning = 0,
    [string[]]$ExcludeSlots = @()
  )

  $nowUtc = (Get-Date).ToUniversalTime()
  return (Invoke-WithPoolMutex {
    $state = Read-PoolStateUnlocked
    $rawCap = [int]$(if ($null -ne $state.conserve_cap) { $state.conserve_cap } else { 0 })
    $enabledAgy = @($state.slots | Where-Object { $_.enabled -and $_.provider -eq 'agy' })
    $coolingAgy = @($enabledAgy | Where-Object { Test-SlotCoolingDown $_ $nowUtc })
    # Automatically lift conserve_cap once ALL enabled Antigravity accounts are healthy!
    $cap = if ($rawCap -gt 0 -and $coolingAgy.Count -gt 0) { $rawCap } else { 0 }
    $agyCapped = ($cap -gt 0 -and $CurrentAgyRunning -ge $cap)

    $candidates = @($state.slots | Where-Object {
      $_.enabled -and ($ExcludeSlots -notcontains $_.name) -and -not (Test-SlotCoolingDown $_ $nowUtc)
    })

    $opusSlots = @($candidates | Where-Object { $_.provider -eq 'claude' -and $_.tier -eq 'opus' } | Sort-Object {
      Get-EffectiveWeeklyResetUtc ([string]$_.weekly_resets_at) $nowUtc
    })

    $ordered = @()
    if ($Track -eq 'track-a') {
      if (-not $agyCapped) {
        $ordered += @($candidates | Where-Object { $_.provider -eq 'agy' })
      }
      $ordered += @($candidates | Where-Object { $_.provider -eq 'claude' -and $_.tier -eq 'tier1' })
      $ordered += @($candidates | Where-Object { $_.provider -eq 'codex' -and $_.tier -eq 'astra' })
      $ordered += $opusSlots
    } else {
      # Track B: drain soonest-expiring Opus 5.5 xhigh slots first, saving Gemini Carbon & Tier-1 Mythos!
      $ordered += $opusSlots
      $ordered += @($candidates | Where-Object { $_.provider -eq 'codex' })
      if (-not $agyCapped) {
        $ordered += @($candidates | Where-Object { $_.provider -eq 'agy' })
      }
    }

    if ($ordered.Count -gt 0) {
      $chosen = $ordered[0]
      return [ordered]@{
        Action   = 'LAUNCH'
        Slot     = $chosen
        Track    = $Track
        AgyCap   = $cap
      }
    }

    $cooling = @($state.slots | Where-Object { $_.enabled -and $_.cooldown_until })
    $earliest = ($cooling | ForEach-Object { [string]$_.cooldown_until } | Sort-Object | Select-Object -First 1)
    return [ordered]@{
      Action        = 'HOLD_QUOTA'
      Slot          = $null
      Track         = $Track
      CooldownUntil = $earliest
      Reason        = $(if ($agyCapped) { "agy concurrency cap ($cap) reached and fallback slots cooling down" } else { 'all eligible slots cooling down' })
    }
  })
}

# Classifies a non-zero executor log tail into CAPACITY_SAME_SLOT, QUOTA_ROTATE_SLOT, or CODE_FAILURE.
function Classify-JobFailure([string]$LogTail) {
  if ($LogTail -match $BrimQuotaPattern) {
    return 'QUOTA_ROTATE_SLOT'
  }
  if ($LogTail -match $BrimCapacityPattern) {
    return 'CAPACITY_SAME_SLOT'
  }
  return 'CODE_FAILURE'
}

function Set-PoolSlotCooldown {
  param(
    [Parameter(Mandatory = $true)][string]$SlotName,
    [int]$Minutes = 60,
    [string]$UntilIso = '',
    [string]$Note = 'quota_exhausted'
  )
  $nowUtc = (Get-Date).ToUniversalTime()
  $until = if ($UntilIso) { $UntilIso } else { $nowUtc.AddMinutes($Minutes).ToString('yyyy-MM-ddTHH:mm:ssZ') }

  Invoke-WithPoolMutex {
    $state = Read-PoolStateUnlocked
    foreach ($s in $state.slots) {
      if ($s.name -eq $SlotName) {
        $s.cooldown_until = $until
        $s.note = $Note
      }
    }
    Write-PoolStateUnlocked $state
  }
}

# Builds a cross-account / cross-provider handoff brief (`handoff<N>.md`) so the
# next slot continues seamlessly from the existing git worktree and checkpoints
# WITHOUT passing an incompatible `--conversation <uuid>`.
function New-QuotaHandoffBrief {
  param(
    [Parameter(Mandatory = $true)][string]$OriginalBriefPath,
    [Parameter(Mandatory = $true)][string]$WorkDir,
    [Parameter(Mandatory = $true)][string]$JobLogPath,
    [Parameter(Mandatory = $true)][string]$OutBriefPath,
    [string]$PreviousSlot = '',
    [string]$JobWorkDir = ''
  )
  $orig = [IO.File]::ReadAllText($OriginalBriefPath, [Text.Encoding]::UTF8)
  $gitStatus = ''
  $gitDiffStat = ''
  $inspectDir = if ($JobWorkDir -and (Test-Path -LiteralPath $JobWorkDir -PathType Container)) { $JobWorkDir } else { $WorkDir }
  try {
    $gitStatus = ((& git.exe -C $inspectDir status --short 2>$null) -join "`r`n")
    $gitDiffStat = ((& git.exe -C $inspectDir diff --stat 2>$null) -join "`r`n")
  } catch {}
  $jobFiles = ''
  if ($JobWorkDir -and (Test-Path -LiteralPath $JobWorkDir -PathType Container)) {
    try {
      $jobFiles = ((Get-ChildItem -LiteralPath $JobWorkDir -Recurse -File -ErrorAction SilentlyContinue |
        Select-Object -First 40 |
        ForEach-Object { '{0} ({1} bytes, {2})' -f $_.FullName, $_.Length, $_.LastWriteTimeUtc.ToString('o') }) -join "`r`n")
    } catch {}
  }
  $logTail = ''
  if (Test-Path -LiteralPath $JobLogPath -PathType Leaf) {
    $logTail = ((Get-Content -LiteralPath $JobLogPath -Tail 50 -Encoding UTF8) -join "`r`n")
  }

  $handoffLines = @(
    $orig,
    '',
    '---',
    '## Automatic Quota-Swap Handoff (Stage 0 Already Verified)',
    '',
    "Previous account slot (``$PreviousSlot``) hit its usage quota mid-run. You are continuing in the **existing worktree** (``$WorkDir``; job folder: ``$inspectDir``).",
    'First check running background processes, logs, and existing files/checkpoints in the job folder. Never launch a duplicate copy of a stage that is still running, and do **not** discard uncommitted progress or re-run completed epochs if valid checkpoints already exist on disk.',
    '',
    '### Current Job Folder Files',
    '```text',
    $jobFiles,
    '```',
    '',
    '### Current Worktree `git status --short`',
    '```text',
    $gitStatus,
    '```',
    '',
    '### Current `git diff --stat`',
    '```text',
    $gitDiffStat,
    '```',
    '',
    '### Last 50 Lines of Previous Slot Log',
    '```text',
    $logTail,
    '```'
  )
  $handoff = ($handoffLines -join "`r`n") + "`r`n"
  $utf8NoBom = New-Object System.Text.UTF8Encoding $false
  [IO.File]::WriteAllText($OutBriefPath, $handoff, $utf8NoBom)
}

function Get-PoolStatusJson {
  param([string]$QueueRoot = '')
  if (-not $QueueRoot) { $QueueRoot = Get-BrimQueueRoot }
  $nowUtc = (Get-Date).ToUniversalTime()
  $state = Invoke-WithPoolMutex { Read-PoolStateUnlocked }
  $running = @(Get-ChildItem -LiteralPath (Join-Path $QueueRoot 'running') -Filter *.md -ErrorAction SilentlyContinue).Count
  $pending = @(Get-ChildItem -LiteralPath (Join-Path $QueueRoot 'pending') -Filter *.md -ErrorAction SilentlyContinue).Count

  $gpuUtil = $null
  try {
    $smi = (& nvidia-smi.exe --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
    if ("$smi".Trim() -match '^\d+$') { $gpuUtil = [int]("$smi".Trim()) }
  } catch {}

  $slotsOut = @()
  foreach ($s in $state.slots) {
    $cooling = Test-SlotCoolingDown $s $nowUtc
    $slotsOut += [ordered]@{
      name           = $s.name
      provider       = $s.provider
      tier           = $s.tier
      usable         = ([bool]$s.enabled -and -not $cooling)
      cooldownUntil  = $(if ($cooling) { $s.cooldown_until } else { $null })
      note           = $s.note
    }
  }

  $rawCap = [int]$(if ($null -ne $state.conserve_cap) { $state.conserve_cap } else { 0 })
  $coolingAgyCount = @($state.slots | Where-Object { $_.enabled -and $_.provider -eq 'agy' -and (Test-SlotCoolingDown $_ $nowUtc) }).Count
  $effectiveCap = if ($rawCap -gt 0 -and $coolingAgyCount -gt 0) { $rawCap } else { 0 }

  $doc = [ordered]@{
    host                   = $env:COMPUTERNAME
    updatedAt              = $nowUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')
    runningJobs            = $running
    pendingJobs            = $pending
    gpuUtilizationPercent  = $gpuUtil
    conserveCap            = $effectiveCap
    slots                  = $slotsOut
  }
  return ($doc | ConvertTo-Json -Compress -Depth 5)
}
