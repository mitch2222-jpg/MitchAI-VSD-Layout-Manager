<#
    SDLayout.ps1  - MitchAI Virtual Deck Layout Manager (front end)

    GUI over SDDeck.ps1.  Every registry operation is delegated to SDDeck.ps1
    so the verified engine stays the single source of truth.

    Applying a layout:
      1. taskkill StreamDeck.exe   (it rewrites Devices on exit, so it must be gone)
      2. SDDeck.ps1 -ApplyPreset   (builds, verifies, backs up, writes)
      3. relaunch Stream Deck      (optional, checkbox)

    Run:
      powershell -ExecutionPolicy Bypass -File "C:\MitchAI\VirtualDeck\SDLayout.ps1"
#>

[CmdletBinding()]
param(
    [string] $Engine,
    [string] $StreamDeckExe
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ---------------------------------------------------------------- locate engine
if (-not $Engine) {
    $candidates = @(
        (Join-Path $PSScriptRoot 'SDDeck.ps1'),
        'C:\MitchAI\VirtualDeck\SDDeck.ps1',
        'C:\Users\DMSThinkstation3\Downloads\SDDeck.ps1'
    )
    $Engine = $candidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}
if (-not $Engine -or -not (Test-Path $Engine)) {
    [System.Windows.Forms.MessageBox]::Show(
        "SDDeck.ps1 not found. Put it next to this script or pass -Engine <path>.",
        'MitchAI Virtual Deck', 'OK', 'Error') | Out-Null
    return
}

# ---------------------------------------------------------------- locate Stream Deck
if (-not $StreamDeckExe) {
    $p = Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($p) { try { $StreamDeckExe = $p.Path } catch {} }
}
if (-not $StreamDeckExe) {
    $guesses = @(
        'C:\Program Files\Elgato\StreamDeck\StreamDeck.exe',
        'C:\Program Files (x86)\Elgato\StreamDeck\StreamDeck.exe'
    )
    $StreamDeckExe = $guesses | Where-Object { Test-Path $_ } | Select-Object -First 1
}

# ---------------------------------------------------------------- engine calls
function Invoke-Engine([string[]]$EngineArgs) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName  = 'powershell.exe'
    $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $Engine, ($EngineArgs -join ' '))
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow  = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $out = $proc.StandardOutput.ReadToEnd()
    $err = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [pscustomobject]@{ Out = $out; Err = $err; Code = $proc.ExitCode }
}

function Write-Log([string]$text, [System.Drawing.Color]$color) {
    $log.SelectionStart  = $log.TextLength
    $log.SelectionLength = 0
    $log.SelectionColor  = $color
    $log.AppendText($text + "`r`n")
    $log.SelectionColor  = $log.ForeColor
    $log.ScrollToCaret()
}

function Stop-StreamDeck {
    if (-not (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) { return $true }
    Write-Log 'Stopping Stream Deck...' ([System.Drawing.Color]::Gray)
    & taskkill /IM StreamDeck.exe /F 2>&1 | Out-Null
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 250
        if (-not (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) { return $true }
    }
    return $false
}

function Start-StreamDeck {
    if (-not $StreamDeckExe) { Write-Log 'Stream Deck executable not found - launch it manually.' ([System.Drawing.Color]::DarkOrange); return }
    Write-Log 'Launching Stream Deck...' ([System.Drawing.Color]::Gray)
    Start-Process -FilePath $StreamDeckExe | Out-Null
}

# ---------------------------------------------------------------- data refresh
function Update-Presets {
    $presetList.Items.Clear()
    $r = Invoke-Engine @('-ListPresets')
    foreach ($line in ($r.Out -split "`r?`n")) {
        if ($line -match '^\s*(\S.*?)\s{2,}(\d+)\s{2,}(\d{4}-\d{2}-\d{2}.*)$') {
            $presetList.Items.Add((New-Object System.Windows.Forms.ListViewItem(@($Matches[1].Trim(), $Matches[2], $Matches[3].Trim())))) | Out-Null
        }
    }
    if ($presetList.Items.Count -eq 0) { Write-Log 'No presets saved yet.' ([System.Drawing.Color]::DarkOrange) }
}

function Update-Decks {
    $deckList.Items.Clear()
    $r = Invoke-Engine @('-Detail')
    foreach ($line in ($r.Out -split "`r?`n")) {
        if ($line -match '^(Virtual Stream Deck\s?\d+)\s+(\d+)\s+(True|False)\s+(-?\d+)\s+(-?\d+)\s+\S+\s+\S+\s+\S+\s+(\d+)\s+(-?\d+)\s+(\d+)\s*$') {
            $mod = [int]$Matches[8]; $qt = [int]$Matches[6]
            $keyName = if ($qt -ge 16777264 -and $qt -le 16777287) { 'F' + ($qt - 16777264 + 1) }
                       elseif ($qt -eq 33554431) { '-' } else { "qt$qt" }
            $mods = @()
            if ($mod -band 4) { $mods += 'Ctrl' }
            if ($mod -band 2) { $mods += 'Alt' }
            if ($mod -band 1) { $mods += 'Shift' }
            if ($mod -band 8) { $mods += 'Win' }
            $sc = if ($keyName -eq '-') { '' } else { (($mods + $keyName) -join '+') }
            $deckList.Items.Add((New-Object System.Windows.Forms.ListViewItem(@(
                $Matches[1], $Matches[2], $Matches[3], $Matches[4], $Matches[5], $sc)))) | Out-Null
        }
    }
}

# ---------------------------------------------------------------- UI
$form                 = New-Object System.Windows.Forms.Form
$form.Text            = 'MitchAI Virtual Deck Layout Manager'
$form.Size            = New-Object System.Drawing.Size(900, 640)
$form.StartPosition   = 'CenterScreen'
$form.BackColor       = [System.Drawing.Color]::FromArgb(32, 32, 34)
$form.ForeColor       = [System.Drawing.Color]::Gainsboro
$form.Font            = New-Object System.Drawing.Font('Segoe UI', 9)

$lblPresets           = New-Object System.Windows.Forms.Label
$lblPresets.Text      = 'Layouts'
$lblPresets.Location  = New-Object System.Drawing.Point(12, 10)
$lblPresets.Size      = New-Object System.Drawing.Size(200, 18)
$form.Controls.Add($lblPresets)

$presetList           = New-Object System.Windows.Forms.ListView
$presetList.View      = 'Details'
$presetList.FullRowSelect = $true
$presetList.MultiSelect   = $false
$presetList.HideSelection = $false
$presetList.Location  = New-Object System.Drawing.Point(12, 30)
$presetList.Size      = New-Object System.Drawing.Size(380, 190)
$presetList.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 26)
$presetList.ForeColor = [System.Drawing.Color]::Gainsboro
[void]$presetList.Columns.Add('Layout', 200)
[void]$presetList.Columns.Add('Decks', 55)
[void]$presetList.Columns.Add('Saved', 115)
$form.Controls.Add($presetList)

$lblDecks             = New-Object System.Windows.Forms.Label
$lblDecks.Text        = 'Current state'
$lblDecks.Location    = New-Object System.Drawing.Point(404, 10)
$lblDecks.Size        = New-Object System.Drawing.Size(200, 18)
$form.Controls.Add($lblDecks)

$deckList             = New-Object System.Windows.Forms.ListView
$deckList.View        = 'Details'
$deckList.FullRowSelect = $true
$deckList.Location    = New-Object System.Drawing.Point(404, 30)
$deckList.Size        = New-Object System.Drawing.Size(468, 190)
$deckList.BackColor   = [System.Drawing.Color]::FromArgb(24, 24, 26)
$deckList.ForeColor   = [System.Drawing.Color]::Gainsboro
[void]$deckList.Columns.Add('Deck', 160)
[void]$deckList.Columns.Add('Size', 45)
[void]$deckList.Columns.Add('Vis', 45)
[void]$deckList.Columns.Add('X', 55)
[void]$deckList.Columns.Add('Y', 55)
[void]$deckList.Columns.Add('Shortcut', 100)
$form.Controls.Add($deckList)

function New-Button([string]$text, [int]$x, [int]$y, [int]$w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, 30)
    $b.FlatStyle = 'Flat'
    $b.BackColor = [System.Drawing.Color]::FromArgb(48, 48, 52)
    $b.ForeColor = [System.Drawing.Color]::Gainsboro
    $form.Controls.Add($b)
    return $b
}

$btnApply   = New-Button 'Apply layout'    12  230 120
$btnSave    = New-Button 'Save current...' 140 230 120
$btnDelete  = New-Button 'Delete'          268 230 60
$btnRefresh = New-Button 'Refresh'         404 230 100

$chkRelaunch          = New-Object System.Windows.Forms.CheckBox
$chkRelaunch.Text     = 'Relaunch Stream Deck after applying'
$chkRelaunch.Location = New-Object System.Drawing.Point(516, 235)
$chkRelaunch.Size     = New-Object System.Drawing.Size(260, 22)
$chkRelaunch.Checked  = $true
$form.Controls.Add($chkRelaunch)

$log                  = New-Object System.Windows.Forms.RichTextBox
$log.Location         = New-Object System.Drawing.Point(12, 272)
$log.Size             = New-Object System.Drawing.Size(860, 320)
$log.ReadOnly         = $true
$log.BackColor        = [System.Drawing.Color]::FromArgb(18, 18, 20)
$log.ForeColor        = [System.Drawing.Color]::Gainsboro
$log.Font             = New-Object System.Drawing.Font('Consolas', 9)
$form.Controls.Add($log)

# ---------------------------------------------------------------- actions
$btnRefresh.Add_Click({
    Update-Presets
    Update-Decks
    Write-Log 'Refreshed.' ([System.Drawing.Color]::Gray)
})

$btnApply.Add_Click({
    if ($presetList.SelectedItems.Count -eq 0) { Write-Log 'Select a layout first.' ([System.Drawing.Color]::DarkOrange); return }
    $name = $presetList.SelectedItems[0].SubItems[0].Text

    Write-Log "--- Applying '$name'" ([System.Drawing.Color]::DeepSkyBlue)
    $preview = Invoke-Engine @("-ApplyPreset `"$name`"", '-WhatIf')
    Write-Log $preview.Out.TrimEnd() ([System.Drawing.Color]::Gainsboro)
    if ($preview.Err) { Write-Log $preview.Err.TrimEnd() ([System.Drawing.Color]::Tomato); return }
    if ($preview.Out -match 'Nothing to do') { return }

    if (-not (Stop-StreamDeck)) { Write-Log 'Could not stop Stream Deck - aborting.' ([System.Drawing.Color]::Tomato); return }

    $r = Invoke-Engine @("-ApplyPreset `"$name`"")
    Write-Log $r.Out.TrimEnd() ([System.Drawing.Color]::Gainsboro)
    if ($r.Err) { Write-Log $r.Err.TrimEnd() ([System.Drawing.Color]::Tomato) }
    elseif ($r.Out -match 'Written') { Write-Log "Applied '$name'." ([System.Drawing.Color]::LightGreen) }

    if ($chkRelaunch.Checked) { Start-StreamDeck }
    Update-Decks
})

$btnSave.Add_Click({
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'Save current layout'
    $dlg.Size = New-Object System.Drawing.Size(380, 150)
    $dlg.StartPosition = 'CenterParent'
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(32, 32, 34)
    $dlg.ForeColor = [System.Drawing.Color]::Gainsboro
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Location = New-Object System.Drawing.Point(15, 25)
    $tb.Size = New-Object System.Drawing.Size(330, 24)
    $dlg.Controls.Add($tb)
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Save'; $ok.Location = New-Object System.Drawing.Point(255, 65); $ok.Size = New-Object System.Drawing.Size(90, 30)
    $ok.DialogResult = 'OK'; $dlg.Controls.Add($ok); $dlg.AcceptButton = $ok
    if ($dlg.ShowDialog() -ne 'OK' -or -not $tb.Text.Trim()) { return }

    $name = $tb.Text.Trim()
    $r = Invoke-Engine @("-SavePreset `"$name`"")
    Write-Log $r.Out.TrimEnd() ([System.Drawing.Color]::Gainsboro)
    if ($r.Err) { Write-Log $r.Err.TrimEnd() ([System.Drawing.Color]::Tomato) }
    Update-Presets
})

$btnDelete.Add_Click({
    if ($presetList.SelectedItems.Count -eq 0) { Write-Log 'Select a layout first.' ([System.Drawing.Color]::DarkOrange); return }
    $name = $presetList.SelectedItems[0].SubItems[0].Text
    $ans = [System.Windows.Forms.MessageBox]::Show("Delete layout '$name'?", 'Confirm', 'YesNo', 'Question')
    if ($ans -ne 'Yes') { return }
    $r = Invoke-Engine @("-DeletePreset `"$name`"")
    Write-Log $r.Out.TrimEnd() ([System.Drawing.Color]::Gainsboro)
    if ($r.Err) { Write-Log $r.Err.TrimEnd() ([System.Drawing.Color]::Tomato) }
    Update-Presets
})

# ---------------------------------------------------------------- start
Write-Log "Engine: $Engine" ([System.Drawing.Color]::Gray)
if ($StreamDeckExe) { Write-Log "Stream Deck: $StreamDeckExe" ([System.Drawing.Color]::Gray) }
else { Write-Log 'Stream Deck executable not located - relaunch will be manual.' ([System.Drawing.Color]::DarkOrange) }
Update-Presets
Update-Decks

[void]$form.ShowDialog()
