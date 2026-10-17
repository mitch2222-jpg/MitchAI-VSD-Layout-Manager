<#
    SDStreamDeck.ps1  - MitchAI: get Stream Deck closed safely, write, relaunch

    Dot-source it:
      . (Join-Path $PSScriptRoot 'SDStreamDeck.ps1')

    The functions load as an in-memory module (SDStreamDeck), not into the
    caller's scope.  PowerShell resolves a script's variables up the call
    stack, so plain functions here would let their own names ($Log, $res...)
    shadow the caller's - a router Add-Log using $log would find this file's
    -Log scriptblock instead of its textbox.  A module has its own variable
    space, so callbacks run purely on the caller's side.

    Stream Deck rewrites the Devices registry value when it exits, so every
    write has to happen after it has fully quit and finished saving.  The user
    quits it from the tray - nothing here force-kills it.

      $r = Invoke-WithStreamDeckClosed -Owner $form -Reason 'set every deck to 8 x 4, black' `
               -Write  { $o = Invoke-EngineScript $Engine '-All -Grid 8x4 -BackgroundColor 4278190080'
                         [pscustomobject]@{ Ok = ($o.Code -eq 0); Output = $o.Out + $o.Err } } `
               -Verify { (read back, return $true or $false) } `
               -Log    { param($t) Add-Log $t }
      $r.Status  ->  Done | Failed | Cancelled
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# re-dot-sourcing replaces the module rather than stacking a second copy
Get-Module -Name 'SDStreamDeck' | Remove-Module
New-Module -Name 'SDStreamDeck' -ScriptBlock {

# Only this Windows session's Stream Deck - another signed-in user's copy
# neither blocks the flow nor counts as closed.
function Get-StreamDeckProcess {
    $sid = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    return @(Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $sid })
}

# Call this before the user quits: the path cannot be read once it is gone.
function Find-StreamDeckExe([string]$Hint) {
    if ($Hint -and (Test-Path -LiteralPath $Hint)) { return $Hint }
    foreach ($p in @(Get-StreamDeckProcess)) {
        try { if ($p.Path) { return $p.Path } } catch { }
    }
    return (@(
        'C:\Program Files\Elgato\StreamDeck\StreamDeck.exe',
        'C:\Program Files (x86)\Elgato\StreamDeck\StreamDeck.exe'
    ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1)
}

# Hidden child PowerShell.  stderr is read asynchronously so a full stderr
# pipe cannot stall the child while stdout is being drained.
function Invoke-EngineScript([string]$Path, [string]$ArgLine) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName  = 'powershell.exe'
    $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $Path, $ArgLine)
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow  = $true
    $pr = [System.Diagnostics.Process]::Start($psi)
    $errTask = $pr.StandardError.ReadToEndAsync()
    $o = $pr.StandardOutput.ReadToEnd()
    $pr.WaitForExit()
    return [pscustomobject]@{ Out = $o; Err = $errTask.Result; Code = $pr.ExitCode }
}

# Same, but each output line goes to $OnLine as it arrives and the window
# keeps painting and moving.  Lines are read through async tasks polled from
# this (UI) thread, so no PowerShell code ever runs on another thread.
function Invoke-EngineScriptLive([string]$Path, [string]$ArgLine, [scriptblock]$OnLine) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName  = 'powershell.exe'
    $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $Path, $ArgLine)
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow  = $true
    $pr = [System.Diagnostics.Process]::Start($psi)
    $outText = New-Object System.Text.StringBuilder
    $errText = New-Object System.Text.StringBuilder
    $tOut = $pr.StandardOutput.ReadLineAsync()
    $tErr = $pr.StandardError.ReadLineAsync()
    while ($tOut -or $tErr) {
        $got = $false
        if ($tOut -and $tOut.IsCompleted) {
            $got = $true
            $line = $tOut.Result
            if ($null -eq $line) { $tOut = $null }
            else {
                [void]$outText.AppendLine($line)
                if ($OnLine) { & $OnLine $line }
                $tOut = $pr.StandardOutput.ReadLineAsync()
            }
        }
        if ($tErr -and $tErr.IsCompleted) {
            $got = $true
            $line = $tErr.Result
            if ($null -eq $line) { $tErr = $null }
            else {
                [void]$errText.AppendLine($line)
                if ($OnLine) { & $OnLine $line }
                $tErr = $pr.StandardError.ReadLineAsync()
            }
        }
        [System.Windows.Forms.Application]::DoEvents()
        if (-not $got) { Start-Sleep -Milliseconds 50 }
    }
    $pr.WaitForExit()
    return [pscustomobject]@{ Out = $outText.ToString(); Err = $errText.ToString(); Code = $pr.ExitCode }
}

function Get-DevicesStamp {
    try {
        $v = (Get-ItemProperty -Path 'HKCU:\Software\Elgato Systems GmbH\StreamDeck' -Name 'Devices' -ErrorAction Stop).Devices
        return [Convert]::ToBase64String([byte[]]$v)
    } catch { return '' }
}

# Modal prompt: quit Stream Deck from the tray.  Returns $true once it is gone
# and Devices has stopped changing (its save-on-exit is finished), $false if
# the user cancels.  No timeout and no kill - only the user ends the wait.
# -Log receives any error raised inside the dialog's handlers.
function Wait-StreamDeckQuit($Owner, [string]$Reason, [scriptblock]$Log) {
    if (@(Get-StreamDeckProcess).Count -eq 0) { return $true }
    if (-not $Reason) { $Reason = 'apply these changes' }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'Quit Stream Deck'
    $dlg.Size = New-Object System.Drawing.Size(520, 250)
    $dlg.StartPosition = if ($Owner) { 'CenterParent' } else { 'CenterScreen' }
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.TopMost = $true        # the router is TopMost, so this must be too
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(22, 22, 24)
    $dlg.ForeColor = [System.Drawing.Color]::Gainsboro
    $dlg.Font = New-Object System.Drawing.Font('Segoe UI', 10)

    $msg = New-Object System.Windows.Forms.Label
    $msg.Text = "Stream Deck has to be closed to $Reason.`r`n`r`n" +
                "Right-click the Stream Deck icon in the system tray (by the clock - " +
                "you may need the ^ arrow) and choose Quit.`r`n`r`n" +
                "This window carries on by itself once it has closed."
    $msg.Location = New-Object System.Drawing.Point(20, 16)
    $msg.Size = New-Object System.Drawing.Size(470, 112)
    $dlg.Controls.Add($msg)

    $status = New-Object System.Windows.Forms.Label
    $status.Text = 'Waiting for Stream Deck to quit...'
    $status.Location = New-Object System.Drawing.Point(20, 136)
    $status.Size = New-Object System.Drawing.Size(360, 24)
    $status.ForeColor = [System.Drawing.Color]::FromArgb(255, 205, 0)
    $dlg.Controls.Add($status)

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.Location = New-Object System.Drawing.Point(390, 168)
    $cancel.Size = New-Object System.Drawing.Size(100, 30)
    $cancel.FlatStyle = 'Flat'
    $cancel.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 58)
    $cancel.ForeColor = [System.Drawing.Color]::Gainsboro
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($cancel)
    $dlg.CancelButton = $cancel

    # state rides on the timer so the handler needs no outer variables
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 250
    $timer.Tag = @{ Dlg = $dlg; Status = $status; Stamp = $null; Steady = 0; Next = [DateTime]::MinValue
                    Log = $Log; LastErr = '' }
    # An error escaping a WinForms handler shows .NET's Continue/Quit box, so
    # every error is caught and logged instead; the next tick tries again.
    # The same message is logged once, not every 250 ms.
    $timer.Add_Tick({
        try {
            $s = $this.Tag
            if (@(Get-StreamDeckProcess).Count -gt 0) {
                # still running, or reopened before the save settled
                $s.Status.Text = 'Waiting for Stream Deck to quit...'
                $s.Stamp = $null; $s.Steady = 0
                return
            }
            if ([DateTime]::Now -lt $s.Next) { return }
            $s.Next = [DateTime]::Now.AddMilliseconds(500)
            $s.Status.Text = 'Closed - waiting for it to finish saving...'
            $now = Get-DevicesStamp
            if ($null -ne $s.Stamp -and $now -eq $s.Stamp) { $s.Steady++ } else { $s.Steady = 0 }
            $s.Stamp = $now
            # unchanged across 2 checks in a row, 500 ms apart
            if ($s.Steady -ge 2) { $this.Stop(); $s.Dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK }
        } catch {
            try {
                $tg = $this.Tag
                $m = "Quit dialog error (retrying): $($_.Exception.Message)"
                if ($m -ne $tg.LastErr) {
                    $tg.LastErr = $m
                    if ($tg.Log) { & $tg.Log $m } else { Write-Host $m }
                }
            } catch { }
        }
    })

    $dlg.Add_Shown({ try { $this.Activate() } catch { } })
    $timer.Start()
    try {
        $res = if ($Owner) { $dlg.ShowDialog($Owner) } else { $dlg.ShowDialog() }
    } finally {
        $timer.Stop(); $timer.Dispose(); $dlg.Dispose()
    }
    return ($res -eq [System.Windows.Forms.DialogResult]::OK)
}

# Launch through Explorer so Stream Deck becomes Explorer's child, exactly as
# if started from the Start menu - not a child of this PowerShell, which may
# be hidden or sit in a job object that ties the app to it.  Then wait up to
# 30 s for the process to appear; the UI keeps painting meanwhile.
function Start-StreamDeckApp([string]$Exe) {
    if (-not $Exe -or -not (Test-Path -LiteralPath $Exe)) { return $false }
    Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList ('"{0}"' -f $Exe) `
        -WorkingDirectory (Split-Path $Exe -Parent) | Out-Null
    for ($i = 0; $i -lt 60; $i++) {
        if (@(Get-StreamDeckProcess).Count -gt 0) { return $true }
        Start-Sleep -Milliseconds 500
        [System.Windows.Forms.Application]::DoEvents()
    }
    return $false
}

# Quit -> write -> verify -> relaunch.
#   -Write   returns an object with Ok (bool) and Output (text); a throw = not Ok
#   -Verify  runs while Stream Deck is still closed; returns $true or $false
# Stream Deck is relaunched if it was running at the start, even when the
# write fails, so the user is never left without it.
function Invoke-WithStreamDeckClosed {
    param(
        $Owner,
        [string] $Reason = 'apply these changes',
        [Parameter(Mandatory = $true)] [scriptblock] $Write,
        [scriptblock] $Verify,
        [scriptblock] $Log,
        [string] $Exe
    )
    # closure: $say is also handed to the dialog, whose own $Log parameter would
    # otherwise shadow this one when the handler runs - and point back at $say
    $say = { param($t) if ($Log) { & $Log $t } else { Write-Host $t } }.GetNewClosure()
    $res = [pscustomobject]@{ Status = 'Failed'; WriteOk = $false; VerifyOk = $null; Relaunched = $false; Output = '' }

    $wasRunning = @(Get-StreamDeckProcess).Count -gt 0
    $exePath = Find-StreamDeckExe $Exe

    if ($wasRunning) {
        & $say 'Waiting for Stream Deck to be quit from the tray...'
        if (-not (Wait-StreamDeckQuit $Owner $Reason $say)) {
            & $say 'Cancelled - nothing changed.'
            $res.Status = 'Cancelled'
            return $res
        }
        & $say 'Stream Deck closed.'
    }

    # it may have been reopened between the prompt and here
    if (@(Get-StreamDeckProcess).Count -gt 0) {
        & $say 'Stream Deck is running again - nothing written.'
        return $res
    }

    try {
        $w = @(& $Write)[-1]
        $res.WriteOk = [bool]$w.Ok
        $res.Output = [string]$w.Output
    } catch {
        $res.Output = "ERROR: $($_.Exception.Message)"
    }
    if ($res.Output) { & $say $res.Output.TrimEnd() }

    if ($res.WriteOk -and $Verify) {
        try   { $res.VerifyOk = [bool](@(& $Verify)[-1]) }
        catch { $res.VerifyOk = $false; & $say "Verify error: $($_.Exception.Message)" }
    }
    $res.Status = if ($res.WriteOk -and $res.VerifyOk -ne $false) { 'Done' } else { 'Failed' }
    if ($res.Status -eq 'Failed') {
        $why = if (-not $res.WriteOk) { 'write failed' } else { 'verify failed' }
        $bak = if ($res.Output -match 'Backup:\s*(\S.*?\.reg)') { " Backup: $($Matches[1])" } else { '' }
        & $say "FAILED - $why.$bak"
    }

    if ($wasRunning) {
        & $say 'Launching Stream Deck...'
        $res.Relaunched = Start-StreamDeckApp $exePath
        if (-not $res.Relaunched) { & $say 'Could not relaunch Stream Deck - start it from the Start menu.' }
    }
    if ($res.Status -eq 'Done') { & $say 'Done.' }
    return $res
}

Export-ModuleMember -Function Get-StreamDeckProcess, Find-StreamDeckExe, Invoke-EngineScript,
    Invoke-EngineScriptLive, Get-DevicesStamp, Wait-StreamDeckQuit, Start-StreamDeckApp,
    Invoke-WithStreamDeckClosed

# global, so other modules (SDSetupPanel) can call these whichever scope
# dot-sourced this file
} | Import-Module -Global
