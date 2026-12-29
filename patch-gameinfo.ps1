# Re-applies the Metamod:Source search path in gameinfo.gi after SteamCMD updates.
param(
    [string]$GameInfoPath
)
$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($GameInfoPath)) {
    $GameInfoPath = Join-Path $PSScriptRoot 'game\csgo\gameinfo.gi'
}
$gi = $GameInfoPath
if (-not (Test-Path $gi)) { Write-Host "patch-gameinfo: gameinfo.gi not found"; exit 0 }
$bytes = [IO.File]::ReadAllBytes($gi)
$hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
$text = [IO.File]::ReadAllText($gi)
if ($text -match 'csgo/addons/metamod') { Write-Host "patch-gameinfo: Metamod line already present"; exit 0 }
$pattern = '(?m)^([ \t]*)Game_LowViolence([ \t]+)csgo_lv([^\r\n]*)(\r?\n)'
if ($text -notmatch $pattern) { Write-Host "patch-gameinfo: Game_LowViolence line not found; not modified"; exit 1 }
$nl = if ($text.Contains([string][char]13 + [char]10)) { [string][char]13 + [char]10 } else { [string][char]10 }
$evaluator = {
  param($m)
  $indent = $m.Groups[1].Value
  $sep = $m.Groups[2].Value
  return $m.Value + $indent + 'Game' + $sep + 'csgo/addons/metamod' + $nl
}
$new = [regex]::Replace($text, $pattern, $evaluator, 1)
$enc = New-Object System.Text.UTF8Encoding($hasBom)
[IO.File]::WriteAllText($gi, $new, $enc)
Write-Host "patch-gameinfo: added Metamod search path to gameinfo.gi"
