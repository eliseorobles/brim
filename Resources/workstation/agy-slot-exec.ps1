# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Robles Consulting LLC
#
# agy-slot-exec.ps1: Isolated single-slot Antigravity CLI (`agy`) queue session
# runner for Windows GPU workstations. Works standalone with built-in offline
# settings or delegates flag construction to an optional external dry-mode module.

param(
  [Parameter(Mandatory = $true)][string]$Brief,
  [Parameter(Mandatory = $true)][string]$Last,
  [Parameter(Mandatory = $true)][string]$WorkDir,
  [string]$ConversationId = '',
  [string]$SettingsPath = '',
  [string]$SlotDir = '',
  [string]$DryModulePath = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$wsObj = $null
$wsCfgPath = Join-Path $PSScriptRoot 'workstation-config.json'
if (Test-Path -LiteralPath $wsCfgPath -PathType Leaf) {
  try { $wsObj = (Get-Content -LiteralPath $wsCfgPath -Raw -Encoding UTF8) | ConvertFrom-Json } catch {}
}

if (-not $DryModulePath) {
  if ($env:BRIM_AGY_DRY_MODULE) {
    $DryModulePath = $env:BRIM_AGY_DRY_MODULE
  } elseif ($wsObj -and $wsObj.dryModule) {
    $DryModulePath = [string]$wsObj.dryModule
  }
}

if ($DryModulePath -and (Test-Path -LiteralPath $DryModulePath -PathType Leaf)) {
  . $DryModulePath
} else {
  $ResearchModel  = 'gemini-4-carbon-high'
  $ResearchEffort = 'high'

  function Test-AgyAccountSettings([string]$path) {
    if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return $true }
    try {
      $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
      if (-not $raw.Trim()) { return $false }
      $j = $raw | ConvertFrom-Json -ErrorAction Stop
      if ($j.PSObject.Properties.Name -contains 'modelProvider' -and ([string]$j.modelProvider).Trim() -ne '') { return $false }
      if ($j.PSObject.Properties.Name -contains 'useG1Credits' -and $j.useG1Credits -eq $true) { return $false }
      return $true
    } catch { return $false }
  }

  function Get-JobAgyArgs([string]$settingsPath = '', [string]$Agy = 'agy.cmd') {
    if (-not (Test-AgyAccountSettings $settingsPath)) { return $null }
    $jobSettings = ([ordered]@{
      useG1Credits            = $false
      disableSlashCommands    = $true
      enableTerminalSandbox   = $false
      allowNonWorkspaceAccess = $true
      toolPermission          = 'always-proceed'
      artifactReviewPolicy    = 'always-proceed'
      permissions             = [ordered]@{
        deny = @('read_url(*)', 'execute_url(*)', 'mcp(*)')
      }
    } | ConvertTo-Json -Compress -Depth 4)
    return ,@('--model', $ResearchModel, '--effort', $ResearchEffort, '--settings', $jobSettings,
              '--disable-slash-commands', '--input-format', 'stream-json', '--output-format', 'stream-json')
  }
}

if ($SlotDir) {
  if (-not (Test-Path -LiteralPath $SlotDir -PathType Container)) {
    Write-Output "ERROR: slot directory does not exist: $SlotDir"
    exit 2
  }
  $slotCfgDir = Join-Path $SlotDir '.gemini\config'
  New-Item -ItemType Directory -Force -Path $slotCfgDir | Out-Null
  $baseHooks = Join-Path $env:USERPROFILE '.gemini\config\hooks.json'
  $slotHooks = Join-Path $slotCfgDir 'hooks.json'
  if ((Test-Path -LiteralPath $baseHooks -PathType Leaf) -and -not (Test-Path -LiteralPath $slotHooks -PathType Leaf)) {
    Copy-Item -LiteralPath $baseHooks -Destination $slotHooks -Force
  }
  if (-not $SettingsPath) {
    $SettingsPath = Join-Path $SlotDir '.gemini\antigravity-cli\settings.json'
  }
}

$agyCmd = if ($wsObj -and $wsObj.agyExe -and (Test-Path -LiteralPath ([string]$wsObj.agyExe) -PathType Leaf)) {
  [string]$wsObj.agyExe
} else {
  (Get-Command agy.cmd -ErrorAction Stop).Source
}

$agyArgs = Get-JobAgyArgs -settingsPath $SettingsPath -Agy $agyCmd
if ($null -eq $agyArgs) {
  Write-Output 'ERROR: Antigravity dry mode or account settings validation failed'
  exit 2
}
if ($ConversationId) {
  if ($ConversationId -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') {
    Write-Output "ERROR: invalid conversation id '$ConversationId'"
    exit 2
  }
  $agyArgs += @('--conversation', $ConversationId)
}

$promptText = [IO.File]::ReadAllText($Brief, [Text.Encoding]::UTF8)
$ndjsonLine = (@{ event = 'user'; message = @{ content = $promptText } } | ConvertTo-Json -Compress -Depth 4) + "`n"
$utf8NoBom = New-Object System.Text.UTF8Encoding $false
$promptBytes = $utf8NoBom.GetBytes($ndjsonLine)

$quoted = ($agyArgs | ForEach-Object {
  if ($_ -match '[\s"]') { '"' + ($_ -replace '\\(?=\\*"|$)', '\\' -replace '"', '\"') + '"' } else { $_ }
}) -join ' '

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $env:ComSpec
$psi.Arguments = '/d /s /c ""' + $agyCmd + '" ' + $quoted + '"'
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.WorkingDirectory = $WorkDir
$psi.StandardOutputEncoding = [Text.Encoding]::UTF8
$psi.StandardErrorEncoding = [Text.Encoding]::UTF8
if ($SlotDir) {
  $psi.EnvironmentVariables['USERPROFILE'] = $SlotDir
  $psi.EnvironmentVariables['HOME'] = $SlotDir
  $psi.EnvironmentVariables['BRIM_AGY_SETTINGS'] = $SettingsPath
  if ($wsObj -and $wsObj.legacyEnvPrefix) {
    $pfx = [string]$wsObj.legacyEnvPrefix
    $psi.EnvironmentVariables["${pfx}_AGY_SETTINGS"] = $SettingsPath
  }
}
$psi.EnvironmentVariables['BRIM_AGY_MODE'] = 'job'
if ($wsObj -and $wsObj.legacyEnvPrefix) {
  $pfx = [string]$wsObj.legacyEnvPrefix
  $psi.EnvironmentVariables["${pfx}_AGY_MODE"] = 'job'
}
$psi.EnvironmentVariables['AGY_CLI_DISABLE_AUTO_UPDATE'] = 'true'
$psi.EnvironmentVariables['AGY_CLI_FORCE_FILE_TOKEN_STORAGE'] = 'true'
foreach ($k in @('GEMINI_API_KEY', 'GOOGLE_API_KEY', 'GOOGLE_GEMINI_BASE_URL')) {
  if ($psi.EnvironmentVariables.ContainsKey($k)) { $psi.EnvironmentVariables.Remove($k) }
}

$proc = [System.Diagnostics.Process]::Start($psi)
$errTask = $proc.StandardError.ReadToEndAsync()
$proc.StandardInput.BaseStream.Write($promptBytes, 0, $promptBytes.Length)
$proc.StandardInput.BaseStream.Flush()
$proc.StandardInput.Close()

$DisallowedJobTools = @('search_web', 'read_url_content', 'open_browser_url', 'browser_subagent', 'call_mcp_tool', 'generate_image')
$sawInit = $false
$sawResult = $false
$exitCode = 1

try {
  while ($true) {
    $line = $proc.StandardOutput.ReadLine()
    if ($null -eq $line) { break }
    if (-not $line.Trim()) { continue }
    $ev = $null
    try { $ev = $line | ConvertFrom-Json } catch { $ev = $null }
    if (-not $ev) {
      Write-Output ("ERROR: unparseable agy stream line: " + $line.Substring(0, [Math]::Min(200, $line.Length)))
      $exitCode = 2
      break
    }
    $kind = [string]$ev.event
    if ($kind -eq 'init') {
      $sawInit = $true
      $cid = [string]$ev.conversation_id
      $m = [string]$ev.init.model
      Write-Output "Antigravity CLI ($m)"
      Write-Output "workdir: $WorkDir"
      if ($SlotDir) { Write-Output "slot: $SlotDir" }
      Write-Output "model: $m"
      Write-Output "reasoning effort: $ResearchEffort"
      if ($cid) { Write-Output "session id: $cid" }
      if ($m -cne $ResearchModel) {
        Write-Output "ERROR: agy selected model '$m'; expected '$ResearchModel'"
        $exitCode = 2
        break
      }
    }
    elseif ($kind -eq 'step_update' -and $ev.step_update) {
      $su = $ev.step_update
      $st = [string]$su.step_type
      if ($st -eq 'tool') {
        $tn = [string]$su.tool_name
        if ($DisallowedJobTools -contains $tn -or $tn.StartsWith('browser_')) {
          Write-Output "ERROR: disallowed tool '$tn' in queue job"
          $exitCode = 2
          break
        }
        if ([string]$su.state -eq 'DONE') {
          $dur = $(if ($null -ne $su.duration_seconds) { ('{0:N2}s' -f [double]$su.duration_seconds) } else { 'done' })
          Write-Output "[tool] $tn ($dur)"
        }
      }
      elseif ($st -eq 'agent_response' -and [string]$su.state -eq 'DONE' -and $su.text_delta) {
        Write-Output ([string]$su.text_delta).TrimEnd()
      }
    }
    elseif ($kind -eq 'result' -and $ev.result) {
      $sawResult = $true
      $res = $ev.result
      $status = [string]$res.status
      $resp = [string]$res.response
      if ($resp -and $resp.Trim()) {
        [IO.File]::WriteAllText($Last, $resp, $utf8NoBom)
      }
      if ($res.usage) {
        Write-Output ("tokens used: input={0} output={1} thinking={2} cached={3} total={4}" -f `
          $res.usage.input_tokens, $res.usage.output_tokens, $res.usage.thinking_tokens, $res.usage.cache_read_tokens, $res.usage.total_tokens)
      }
      if (-not $sawInit) {
        Write-Output 'ERROR: agy emitted result before init model verification'
        $exitCode = 2
      }
      elseif ($status -eq 'SUCCESS') {
        $exitCode = 0
      }
      else {
        $errMsg = [string]$res.error
        Write-Output "ERROR: agy ended with status $status`: $errMsg"
        $exitCode = 1
      }
      break
    }
  }
}
finally {
  try { [void]$proc.WaitForExit(2000) } catch {}
  if (-not $proc.HasExited) {
    try {
      $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
      & taskkill.exe /T /F /PID $proc.Id >$null 2>$null
      $ErrorActionPreference = $prevEap
    } catch {}
  }
  try { [void]$proc.WaitForExit(3000) } catch {}
}

if (-not $sawResult) {
  $stderrText = ''
  try { if ($errTask.Wait(2000)) { $stderrText = [string]$errTask.Result } } catch {}
  if ($stderrText.Trim()) {
    $tail = (($stderrText.Trim() -split "`r?`n") | Select-Object -Last 8) -join ' | '
    Write-Output "ERROR: agy exited without a result event: $tail"
  } else {
    Write-Output 'ERROR: agy exited without a result event'
  }
  if ($exitCode -eq 0) { $exitCode = 1 }
}

exit $exitCode
