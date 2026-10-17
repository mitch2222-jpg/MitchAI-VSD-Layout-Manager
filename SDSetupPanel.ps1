<#
    SDSetupPanel.ps1  - MitchAI VSD: Deck Setup + Profile Assignment window

    Opened from the router's DECK SETUP button.  Two jobs on the decks ticked
    in the list:
      Deck setup   grid 8 x 4 and/or black background      (SDDeck.ps1)
      Profile      put a kit profile on them - open on it,  (SDProfiles.ps1)
                   or add it to the dropdown only

    Every change is previewed first (-WhatIf, safe with Stream Deck open);
    APPLY is only enabled for exactly what was previewed.  Apply goes through
    Invoke-WithStreamDeckClosed (SDStreamDeck.ps1): quit from the tray, write,
    verify, relaunch.

    Dot-source SDStreamDeck.ps1 first, then this file.  Like SDStreamDeck it
    loads as an in-memory module so its names cannot collide with the router's.

      $r = Show-DeckSetupPanel -Owner $form -DeckEngine $Engine -ProfileEngine ... -KitsDir ... -ConfigFile ...
      $r.Changed  ->  $true if anything may have been written
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Get-Module -Name 'SDSetupPanel' | Remove-Module
New-Module -Name 'SDSetupPanel' -ScriptBlock {

$script:Black = [int64]4278190080      # 0xFF000000
$script:Grey  = [int64]4288716964      # Stream Deck's default background
$script:UI    = $null

# ================================================================ helpers
function Write-Out([string]$t) {
    $o = $script:UI.Out
    $o.AppendText($t + "`r`n")
    $o.SelectionStart = $o.TextLength
    $o.ScrollToCaret()
}

# guarded handler: an error is written to the pane, never raised as .NET's
# Continue/Quit box.  The closure cannot see this module's private functions,
# so Write-Out is captured with the body; both stay bound to this module.
function New-Handler([scriptblock]$body) {
    $b = $body
    $w = ${function:Write-Out}
    return { try { & $b } catch { try { & $w "ERROR: $($_.Exception.Message)" } catch { } } }.GetNewClosure()
}

function Get-Survey {
    $r = Invoke-EngineScript $script:UI.DeckEngine '-Survey'
    if ($r.Code -ne 0) { throw "Deck survey failed: $($r.Err.Trim())" }
    $list = @()
    foreach ($line in ($r.Out -split "`r?`n")) {
        $f = $line -split '\|', 8
        if ($f.Count -lt 8 -or $f[0] -ne 'DECK') { continue }
        $list += [pscustomobject]@{
            Name = $f[1]; Num = [int]($f[1] -replace '\D', '')
            Cols = $f[2]; Rows = $f[3]
            Bg = $(if ($f[4] -match '^\d+$') { [int64]$f[4] } else { $null })
            ProfileName = $f[7]
        }
    }
    return $list
}

function Get-BgLabel($v) {
    if ($null -eq $v) { return '?' }
    if ($v -eq $script:Black) { return 'Black' }
    if ($v -eq $script:Grey)  { return 'Default grey' }
    return ('#{0:X6}' -f ($v -band 0xFFFFFF))
}

function Fill-List {
    $ui = $script:UI
    $was = @{}
    foreach ($it in $ui.List.Items) { $was[$it.Tag.Name] = $it.Checked }
    $first = ($ui.List.Items.Count -eq 0)
    $ui.Decks = @(Get-Survey)
    $ui.Filling = $true
    try {
        $ui.List.BeginUpdate()
        $ui.List.Items.Clear()
        foreach ($d in $ui.Decks) {
            $it = New-Object System.Windows.Forms.ListViewItem($d.Name)
            $it.UseItemStyleForSubItems = $false
            $it.Tag = $d
            $grid = if ($d.Cols) { "$($d.Cols) x $($d.Rows)" } else { '?' }
            $gs = $it.SubItems.Add($grid)
            if ($grid -ne '8 x 4') { $gs.ForeColor = [System.Drawing.Color]::FromArgb(230, 170, 60) }
            $bs = $it.SubItems.Add((Get-BgLabel $d.Bg))
            if ($null -ne $d.Bg) {
                $rgb = $d.Bg -band 0xFFFFFF
                $c = [System.Drawing.Color]::FromArgb(255, ($rgb -shr 16) -band 255, ($rgb -shr 8) -band 255, $rgb -band 255)
                $bs.BackColor = $c
                $lum = 0.299 * $c.R + 0.587 * $c.G + 0.114 * $c.B
                $bs.ForeColor = if ($lum -gt 140) { [System.Drawing.Color]::Black } else { [System.Drawing.Color]::White }
            }
            [void]$it.SubItems.Add($d.ProfileName)
            $it.Checked = if ($first) { $true } elseif ($was.ContainsKey($d.Name)) { $was[$d.Name] } else { $false }
            [void]$ui.List.Items.Add($it)
        }
    } finally { $ui.List.EndUpdate(); $ui.Filling = $false }
    Update-Count
    if ($ui.Decks.Count -eq 0) { Write-Out 'No virtual decks found.' }
}

function Update-Count {
    $ui = $script:UI
    $ui.Count.Text = "{0} of {1} deck(s) ticked" -f @($ui.List.CheckedItems).Count, $ui.List.Items.Count
}

function Get-Ticked { return @($script:UI.List.CheckedItems | ForEach-Object { $_.Tag }) }

# any change to what would be applied means the preview no longer matches
function Reset-Preview {
    $ui = $script:UI
    $ui.Pending = $null
    $ui.Apply.Enabled = $false
    $ui.Apply.Text = 'APPLY  (preview first)'
}

function Set-Busy([bool]$on) {
    $ui = $script:UI
    $ui.Busy = $on
    foreach ($c in $ui.Lockable) { $c.Enabled = -not $on }
    if ($on) { $ui.Apply.Enabled = $false }
    $ui.Form.Cursor = if ($on) { [System.Windows.Forms.Cursors]::WaitCursor } else { [System.Windows.Forms.Cursors]::Default }
}

# ================================================================ kits
function Read-SetupConfig {
    $f = $script:UI.ConfigFile
    if (-not (Test-Path -LiteralPath $f)) { return @() }
    try { return @((Get-Content -LiteralPath $f -Raw | ConvertFrom-Json).kits | Where-Object { $_ }) } catch { return @() }
}
function Write-SetupConfig([string[]]$kits) {
    $o = [ordered]@{ kits = @($kits) }
    ($o | ConvertTo-Json -Depth 3) | Set-Content -LiteralPath $script:UI.ConfigFile -Encoding UTF8
}

function Load-Kits([string]$select) {
    $ui = $script:UI
    $paths = @()
    if (Test-Path -LiteralPath $ui.KitsDir) {
        $paths += @(Get-ChildItem -LiteralPath $ui.KitsDir -Filter '*.streamDeckProfile' -File | ForEach-Object { $_.FullName })
    }
    $paths += @(Read-SetupConfig | Where-Object { Test-Path -LiteralPath $_ })
    $seen = @{}
    $ui.Kits = @()
    foreach ($p in $paths) {
        if ($seen.ContainsKey($p.ToLower())) { continue }
        $seen[$p.ToLower()] = $true
        $fi = Get-Item -LiteralPath $p
        $ui.Kits += [pscustomobject]@{ Path = $fi.FullName; Name = $fi.BaseName; Folder = $fi.Directory.Name; Time = $fi.LastWriteTime }
    }
    $ui.Filling = $true
    try {
        $ui.Kit.Items.Clear()
        foreach ($k in $ui.Kits) { [void]$ui.Kit.Items.Add(("{0}   ({1})" -f $k.Name, $k.Folder)) }
        $idx = -1
        if ($select) { for ($i = 0; $i -lt $ui.Kits.Count; $i++) { if ($ui.Kits[$i].Path -eq $select) { $idx = $i } } }
        if ($idx -lt 0 -and $ui.Kits.Count) { $idx = 0 }
        $ui.Kit.SelectedIndex = $idx
    } finally { $ui.Filling = $false }
    if ($ui.Kits.Count -eq 0) { Write-Out "No kits in $($ui.KitsDir) - use Browse... to pick a .streamDeckProfile." }
}

function Get-SelectedKit {
    $i = $script:UI.Kit.SelectedIndex
    if ($i -lt 0) { return $null }
    return $script:UI.Kits[$i]
}

# ================================================================ preview / apply
function New-TempPlan([hashtable]$plan) {
    $f = Join-Path $env:TEMP ('sdsetup-{0}.json' -f (Get-Date -Format 'HHmmssfff'))
    ($plan | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $f -Encoding UTF8
    $script:UI.TempFiles += $f
    return $f
}

function Invoke-Preview($pending) {
    $ui = $script:UI
    Reset-Preview
    Write-Out ''
    Write-Out "--- PREVIEW: $($pending.Reason)"
    Set-Busy $true
    try {
        $r = Invoke-EngineScriptLive $pending.Engine ($pending.ArgLine + ' -WhatIf') { param($l) Write-Out $l }
    } finally { Set-Busy $false }
    if ($r.Code -ne 0) { Write-Out "Preview failed (exit $($r.Code)) - nothing to apply."; return }
    if ($r.Out -match 'Nothing to do') { Write-Out 'Nothing to change.'; return }
    $ui.Pending = $pending
    $ui.Apply.Enabled = $true
    $ui.Apply.Text = "APPLY - $($pending.Reason)"
}

function Start-SetupPreview {
    $ui = $script:UI
    $ticked = Get-Ticked
    if ($ticked.Count -eq 0) { Write-Out 'Tick at least one deck.'; return }
    if (-not $ui.ChkGrid.Checked -and -not $ui.ChkBlack.Checked) { Write-Out 'Tick Grid 8 x 4 and/or Black background.'; return }
    $what = @()
    if ($ui.ChkGrid.Checked)  { $what += '8 x 4' }
    if ($ui.ChkBlack.Checked) { $what += 'black' }
    if ($ticked.Count -eq $ui.List.Items.Count) {
        $a = '-All'
        if ($ui.ChkGrid.Checked)  { $a += ' -Grid 8x4' }
        if ($ui.ChkBlack.Checked) { $a += " -BackgroundColor $($script:Black)" }
    } else {
        # powershell -File cannot pass a list of names, so a selection goes as a plan file
        $plan = @{}
        foreach ($d in $ticked) {
            $e = @{}
            if ($ui.ChkGrid.Checked)  { $e['grid'] = '8x4' }
            if ($ui.ChkBlack.Checked) { $e['backgroundColor'] = $script:Black }
            $plan[$d.Name] = $e
        }
        $a = '-ApplyPlan "{0}"' -f (New-TempPlan $plan)
    }
    Invoke-Preview ([pscustomobject]@{
        Kind = 'setup'; Engine = $ui.DeckEngine; ArgLine = $a
        Decks = @($ticked | ForEach-Object { $_.Name })
        Grid = $ui.ChkGrid.Checked; Black = $ui.ChkBlack.Checked
        Reason = ('set {0} deck(s) to {1}' -f $ticked.Count, ($what -join ', '))
    })
}

function Start-ProfilePreview {
    $ui = $script:UI
    $ticked = Get-Ticked
    if ($ticked.Count -eq 0) { Write-Out 'Tick at least one deck.'; return }
    $k = Get-SelectedKit
    if (-not $k) { Write-Out 'Pick a kit first (or Browse...).'; return }
    $a = '-Kit "{0}"' -f $k.Path
    if ($ticked.Count -eq $ui.List.Items.Count) { $a += ' -All' }
    else { $a += ' -DeckNumbers "{0}"' -f (($ticked | ForEach-Object { $_.Num }) -join ',') }
    if ($ui.RbAdd.Checked) { $a += ' -AddOnly' }
    $verb = if ($ui.RbAdd.Checked) { 'add {0} to {1} deck(s)' } else { 'put {0} on {1} deck(s)' }
    Invoke-Preview ([pscustomobject]@{
        Kind = 'profile'; Engine = $ui.ProfileEngine; ArgLine = $a
        Decks = @($ticked | ForEach-Object { $_.Name })
        Reason = ($verb -f $k.Name, $ticked.Count)
    })
}

function Start-Apply {
    $ui = $script:UI
    if (-not $ui.Pending) { return }
    Write-Out ''
    Write-Out "--- APPLY: $($ui.Pending.Reason)"
    Set-Busy $true
    try {
        $verify = $null
        if ($ui.Pending.Kind -eq 'setup') {
            $verify = {
                $p = $script:UI.Pending
                $bad = @()
                foreach ($d in @(Get-Survey | Where-Object { $p.Decks -contains $_.Name })) {
                    if ($p.Grid -and ($d.Cols -ne '8' -or $d.Rows -ne '4')) { $bad += "$($d.Name) grid $($d.Cols)x$($d.Rows)" }
                    if ($p.Black -and $d.Bg -ne $script:Black) { $bad += "$($d.Name) background $(Get-BgLabel $d.Bg)" }
                }
                foreach ($b in $bad) { Write-Out "VERIFY: $b" }
                if (-not $bad.Count) { Write-Out "VERIFY: all $($p.Decks.Count) deck(s) OK" }
                $bad.Count -eq 0
            }
        }
        $r = Invoke-WithStreamDeckClosed -Owner $ui.Form -Reason $ui.Pending.Reason -Log { param($t) Write-Out $t } -Verify $verify -Write {
            $p = $script:UI.Pending
            $o = Invoke-EngineScriptLive $p.Engine $p.ArgLine { param($l) Write-Out $l }
            $script:UI.LastRun = $o
            # output already streamed into the pane, so none is handed back
            [pscustomobject]@{ Ok = ($o.Code -eq 0); Output = '' }
        }
        Write-Out "RESULT: $($r.Status)"
        if ($r.Status -ne 'Cancelled') {
            $ui.Changed = $true
            if ($r.Status -eq 'Failed' -and $ui.LastRun -and ($ui.LastRun.Out -match 'Backup:\s*(\S.*?\.reg)')) {
                Write-Out "Backup taken before this run: $($Matches[1])"
            }
        }
        Reset-Preview
        Fill-List
    } finally { Set-Busy $false }
}

function Start-KitPreset([string]$tag) {
    $ui = $script:UI
    $rx = if ($tag -eq 'OZ') { '(^|[^A-Za-z])OZ([^A-Za-z]|$)' } else { '(^|[^0-9A-Za-z])3P([^A-Za-z]|$)' }
    $k = @($ui.Kits | Where-Object { $_.Name -match $rx } | Sort-Object Time -Descending) | Select-Object -First 1
    if (-not $k) { Write-Out "No $tag kit found - use Browse..."; return }
    $ui.Filling = $true
    try {
        foreach ($it in $ui.List.Items) { $it.Checked = $true }
        $ui.Kit.SelectedIndex = [array]::IndexOf(@($ui.Kits), $k)
        $ui.RbDefault.Checked = $true
    } finally { $ui.Filling = $false }
    Update-Count
    Start-ProfilePreview
}

# ================================================================ window
function New-Btn([string]$text, [int]$x, [int]$y, [int]$w, [int]$h = 26) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $b.FlatStyle = 'Flat'
    $b.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 58)
    $b.ForeColor = [System.Drawing.Color]::Gainsboro
    $script:UI.Form.Controls.Add($b)
    $script:UI.Lockable += $b
    return $b
}
function New-Section([string]$text, [int]$x, [int]$y) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text.ToUpper()
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size(300, 18)
    $l.ForeColor = [System.Drawing.Color]::FromArgb(237, 28, 42)
    $l.Font = New-Object System.Drawing.Font('Segoe UI', 8, [System.Drawing.FontStyle]::Bold)
    $script:UI.Form.Controls.Add($l)
}

function Show-DeckSetupPanel {
    param(
        $Owner,
        [Parameter(Mandatory = $true)] [string] $DeckEngine,
        [Parameter(Mandatory = $true)] [string] $ProfileEngine,
        [string] $KitsDir,
        [string] $ConfigFile
    )
    if (-not (Get-Command Invoke-WithStreamDeckClosed -ErrorAction SilentlyContinue)) {
        [void][System.Windows.Forms.MessageBox]::Show('SDStreamDeck.ps1 is not loaded - put it beside the router.', 'Deck Setup', 'OK', 'Error')
        return [pscustomobject]@{ Changed = $false }
    }

    $form = New-Object System.Windows.Forms.Form
    $script:UI = @{
        Form = $form; DeckEngine = $DeckEngine; ProfileEngine = $ProfileEngine
        KitsDir = $KitsDir; ConfigFile = $ConfigFile
        Decks = @(); Kits = @(); Lockable = @(); TempFiles = @()
        Pending = $null; Changed = $false; Busy = $false; Filling = $false; LastRun = $null
    }
    $ui = $script:UI

    $form.Text = 'MitchAI Deck Setup'
    $form.Size = New-Object System.Drawing.Size(996, 800)
    $form.StartPosition = if ($Owner) { 'CenterParent' } else { 'CenterScreen' }
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.TopMost = $true       # the router is TopMost
    $form.BackColor = [System.Drawing.Color]::FromArgb(22, 22, 24)
    $form.ForeColor = [System.Drawing.Color]::Gainsboro
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $head = New-Object System.Windows.Forms.Label
    $head.Text = 'DECK SETUP'
    $head.Location = New-Object System.Drawing.Point(0, 0)
    $head.Size = New-Object System.Drawing.Size(996, 52)
    $head.BackColor = [System.Drawing.Color]::Black
    $head.ForeColor = [System.Drawing.Color]::FromArgb(255, 205, 0)
    $head.Font = New-Object System.Drawing.Font('Segoe UI', 20, [System.Drawing.FontStyle]::Bold)
    $head.TextAlign = 'MiddleCenter'
    $form.Controls.Add($head)
    $rule = New-Object System.Windows.Forms.Panel
    $rule.Location = New-Object System.Drawing.Point(0, 52)
    $rule.Size = New-Object System.Drawing.Size(996, 3)
    $rule.BackColor = [System.Drawing.Color]::FromArgb(237, 28, 42)
    $form.Controls.Add($rule)

    # ---- deck list
    New-Section 'Decks' 14 66
    $lv = New-Object System.Windows.Forms.ListView
    $lv.Location = New-Object System.Drawing.Point(14, 86)
    $lv.Size = New-Object System.Drawing.Size(560, 404)
    $lv.View = 'Details'
    $lv.CheckBoxes = $true
    $lv.FullRowSelect = $true
    $lv.HideSelection = $true
    $lv.BackColor = [System.Drawing.Color]::FromArgb(16, 16, 18)
    $lv.ForeColor = [System.Drawing.Color]::Gainsboro
    [void]$lv.Columns.Add('Deck', 170)
    [void]$lv.Columns.Add('Grid', 62)
    [void]$lv.Columns.Add('Background', 106)
    [void]$lv.Columns.Add('Opens on', 196)
    $form.Controls.Add($lv)
    $ui.List = $lv
    $ui.Lockable += $lv

    $bAll  = New-Btn 'All' 14 498 70
    $bNone = New-Btn 'None' 90 498 70
    $bScan = New-Btn 'Rescan' 166 498 80
    $cnt = New-Object System.Windows.Forms.Label
    $cnt.Location = New-Object System.Drawing.Point(258, 502)
    $cnt.Size = New-Object System.Drawing.Size(316, 20)
    $cnt.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 155)
    $form.Controls.Add($cnt)
    $ui.Count = $cnt

    # ---- deck setup
    New-Section 'Deck setup' 594 66
    $cg = New-Object System.Windows.Forms.CheckBox
    $cg.Text = 'Grid 8 x 4'
    $cg.Location = New-Object System.Drawing.Point(594, 88)
    $cg.Size = New-Object System.Drawing.Size(200, 22)
    $cg.Checked = $true
    $form.Controls.Add($cg); $ui.ChkGrid = $cg; $ui.Lockable += $cg
    $cb = New-Object System.Windows.Forms.CheckBox
    $cb.Text = 'Black background'
    $cb.Location = New-Object System.Drawing.Point(594, 112)
    $cb.Size = New-Object System.Drawing.Size(200, 22)
    $cb.Checked = $true
    $form.Controls.Add($cb); $ui.ChkBlack = $cb; $ui.Lockable += $cb
    $bPrevSetup = New-Btn 'Preview deck setup' 594 142 190 30

    # ---- profile
    New-Section 'Profile' 594 196
    $kit = New-Object System.Windows.Forms.ComboBox
    $kit.Location = New-Object System.Drawing.Point(594, 218)
    $kit.Size = New-Object System.Drawing.Size(282, 24)
    $kit.DropDownStyle = 'DropDownList'
    $kit.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 26)
    $kit.ForeColor = [System.Drawing.Color]::Gainsboro
    $form.Controls.Add($kit); $ui.Kit = $kit; $ui.Lockable += $kit
    $bBrowse = New-Btn 'Browse...' 884 217 82
    $rd = New-Object System.Windows.Forms.RadioButton
    $rd.Text = 'Open on this profile'
    $rd.Location = New-Object System.Drawing.Point(594, 252)
    $rd.Size = New-Object System.Drawing.Size(300, 22)
    $rd.Checked = $true
    $form.Controls.Add($rd); $ui.RbDefault = $rd; $ui.Lockable += $rd
    $ra = New-Object System.Windows.Forms.RadioButton
    $ra.Text = 'Add to dropdown only (keeps what it opens on)'
    $ra.Location = New-Object System.Drawing.Point(594, 276)
    $ra.Size = New-Object System.Drawing.Size(340, 22)
    $form.Controls.Add($ra); $ui.RbAdd = $ra; $ui.Lockable += $ra
    $bOZ = New-Btn 'All  ->  OZ' 594 310 120 30
    $b3P = New-Btn 'All  ->  3P' 722 310 120 30
    $bPrevProf = New-Btn 'Preview profile' 594 350 190 30

    # ---- output + apply
    New-Section 'Preview / result' 14 532
    $out = New-Object System.Windows.Forms.TextBox
    $out.Location = New-Object System.Drawing.Point(14, 552)
    $out.Size = New-Object System.Drawing.Size(952, 134)
    $out.Multiline = $true
    $out.ReadOnly = $true
    $out.ScrollBars = 'Vertical'
    $out.BackColor = [System.Drawing.Color]::FromArgb(16, 16, 18)
    $out.ForeColor = [System.Drawing.Color]::Gainsboro
    $out.Font = New-Object System.Drawing.Font('Consolas', 8)
    $form.Controls.Add($out); $ui.Out = $out

    $apply = New-Object System.Windows.Forms.Button
    $apply.Location = New-Object System.Drawing.Point(14, 694)
    $apply.Size = New-Object System.Drawing.Size(952, 52)
    $apply.FlatStyle = 'Flat'
    $apply.BackColor = [System.Drawing.Color]::FromArgb(237, 28, 42)
    $apply.ForeColor = [System.Drawing.Color]::White
    $apply.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($apply); $ui.Apply = $apply
    Reset-Preview

    # ---- events (all guarded)
    $changed = New-Handler { if (-not $script:UI.Filling) { Reset-Preview; Update-Count } }
    $lv.Add_ItemChecked($changed)
    $cg.Add_CheckedChanged($changed)
    $cb.Add_CheckedChanged($changed)
    $kit.Add_SelectedIndexChanged($changed)
    $rd.Add_CheckedChanged($changed)
    $ra.Add_CheckedChanged($changed)

    $bAll.Add_Click((New-Handler { foreach ($it in $script:UI.List.Items) { $it.Checked = $true } }))
    $bNone.Add_Click((New-Handler { foreach ($it in $script:UI.List.Items) { $it.Checked = $false } }))
    $bScan.Add_Click((New-Handler { Fill-List; Reset-Preview; Write-Out "Rescanned: $($script:UI.Decks.Count) deck(s)" }))
    $bPrevSetup.Add_Click((New-Handler { Start-SetupPreview }))
    $bPrevProf.Add_Click((New-Handler { Start-ProfilePreview }))
    $bOZ.Add_Click((New-Handler { Start-KitPreset 'OZ' }))
    $b3P.Add_Click((New-Handler { Start-KitPreset '3P' }))
    $apply.Add_Click((New-Handler { Start-Apply }))
    $bBrowse.Add_Click((New-Handler {
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Filter = 'Stream Deck profile (*.streamDeckProfile)|*.streamDeckProfile'
        $dlg.Title = 'Pick a kit profile'
        if ($dlg.ShowDialog($script:UI.Form) -ne 'OK') { return }
        $kits = @(Read-SetupConfig | Where-Object { $_ -ne $dlg.FileName }) + $dlg.FileName
        Write-SetupConfig $kits
        Load-Kits $dlg.FileName
        Reset-Preview
    }))
    $form.Add_FormClosing({
        try {
            if ($script:UI.Busy) { $_.Cancel = $true; return }
            foreach ($f in $script:UI.TempFiles) { Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue }
        } catch { }
    })
    $form.Add_Shown((New-Handler {
        Write-Out 'Reading decks...'
        Fill-List
        Load-Kits $null
        Write-Out "$($script:UI.Decks.Count) virtual deck(s). Tick decks, choose an action, Preview, then APPLY."
    }))

    if ($Owner) { [void]$form.ShowDialog($Owner) } else { [void]$form.ShowDialog() }
    $form.Dispose()
    return [pscustomobject]@{ Changed = $ui.Changed }
}

Export-ModuleMember -Function Show-DeckSetupPanel

} | Import-Module -Global
