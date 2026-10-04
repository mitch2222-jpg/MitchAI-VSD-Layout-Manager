<#
    Launch-NDIMonitors.ps1 - MitchAI NDI Monitors

    Starts the NDI sidecar hidden (if not already running) and opens a
    3-monitor strip: 3PLAY A | 3PLAY B | PROGRAM.  Right-click a monitor to
    pick its NDI source.  Does NOT touch Stream Deck, decks or profiles -
    the VSD Layout Manager handles those.

    Window: thin-frame, movable and resizable; position and size are saved
    on close to ndi_window.json beside this script.  First run defaults to
    the top of the primary monitor.
    Log: ndi-launch.log beside this script.
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$Root    = $PSScriptRoot
$Sidecar = Join-Path $Root 'ndi_sidecar.py'
$LogFile = Join-Path $Root 'ndi-launch.log'
$WinFile = Join-Path $Root 'ndi_window.json'
$script:NdiBase = 'http://127.0.0.1:8765'

function Write-Log([string]$t) {
    try { Add-Content -Path $LogFile -Value ("{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $t) } catch {}
}

function Test-Sidecar {
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $ar = $c.BeginConnect('127.0.0.1', 8765, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(300)) { $c.Close(); return $false }
        $c.EndConnect($ar)
        $c.Close()
        return $true
    } catch { return $false }
}

Write-Log '--- NDI Monitors launch'

# ---------------------------------------------------------------- sidecar
$script:SidecarProc = $null
if (-not (Test-Sidecar)) {
    # Packaged app first (what customers get), then plain Python (dev).
    $exe = Join-Path $Root 'NDI Sidecar.exe'
    $py = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\pythonw.exe'),
        'C:\Program Files\Python312\pythonw.exe'
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (Test-Path $exe) {
        Write-Log "Starting sidecar: $exe"
        $script:SidecarProc = Start-Process -FilePath $exe -WorkingDirectory $Root -WindowStyle Hidden -PassThru
    } elseif ($py -and (Test-Path $Sidecar)) {
        Write-Log "Starting sidecar: $py"
        $script:SidecarProc = Start-Process -FilePath $py -ArgumentList ('"{0}"' -f $Sidecar) -WorkingDirectory $Root -WindowStyle Hidden -PassThru
    } else {
        Write-Log 'NDI Sidecar.exe / pythonw.exe not found - monitors will stay black.'
    }
    if ($script:SidecarProc) {
        for ($i = 0; $i -lt 40; $i++) { Start-Sleep -Milliseconds 250; if (Test-Sidecar) { break } }
    }
} else {
    Write-Log 'Sidecar already running.'
}

# ---------------------------------------------------------------- window bounds
$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$defW = $wa.Width
$defH = [int][math]::Min(400, [math]::Floor($wa.Width / 3 * 9 / 16) + 24)
$bx = $wa.X; $by = $wa.Y; $bw = $defW; $bh = $defH
try {
    if (Test-Path $WinFile) {
        $s = Get-Content $WinFile -Raw | ConvertFrom-Json
        $r = New-Object System.Drawing.Rectangle([int]$s.x, [int]$s.y, [int]$s.w, [int]$s.h)
        # only reuse it if it is still on a connected screen
        $onScreen = [System.Windows.Forms.Screen]::AllScreens | Where-Object { $_.WorkingArea.IntersectsWith($r) }
        if ($onScreen -and $r.Width -ge 300 -and $r.Height -ge 100) { $bx = $r.X; $by = $r.Y; $bw = $r.Width; $bh = $r.Height }
    }
} catch {}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'MitchAI NDI Monitors'
$form.FormBorderStyle = 'SizableToolWindow'
$form.StartPosition = 'Manual'
$form.Location = New-Object System.Drawing.Point($bx, $by)
$form.Size = New-Object System.Drawing.Size($bw, $bh)
$form.MinimumSize = New-Object System.Drawing.Size(300, 100)
$form.BackColor = [System.Drawing.Color]::Black
$form.TopMost = $true

$script:NdiBoxes     = @()
$script:NdiLabels    = @()
$script:NdiLabelText = @('3PLAY A', '3PLAY B', 'PROGRAM')
$script:NdiRetryAt   = [datetime]::MinValue

function Get-NdiFrame([int]$slot) {
    $req = [System.Net.HttpWebRequest]::Create("$($script:NdiBase)/snapshot/$slot")
    $req.Timeout = 300
    $req.ReadWriteTimeout = 300
    $req.Proxy = $null
    $resp = $req.GetResponse()
    try {
        $ms = New-Object System.IO.MemoryStream
        $resp.GetResponseStream().CopyTo($ms)
        return ,$ms.ToArray()
    } finally { $resp.Close() }
}

function Update-NdiLabels {
    try {
        $st = Invoke-RestMethod -Uri "$($script:NdiBase)/status" -TimeoutSec 2
        for ($n = 0; $n -lt 3; $n++) {
            $src = $st.slots[$n]
            if (-not $src) { $src = '(none)' }
            $script:NdiLabels[$n].Text = "$($script:NdiLabelText[$n]) - $src"
        }
    } catch {}
}

function Set-NdiLayout {
    $cw = $form.ClientSize.Width
    $ch = $form.ClientSize.Height
    $gap = 6
    $colW = [math]::Floor(($cw - ($gap * 2)) / 3)
    for ($n = 0; $n -lt 3; $n++) {
        $x = $n * ($colW + $gap)
        $script:NdiLabels[$n].SetBounds($x, 2, $colW, 20)
        $script:NdiBoxes[$n].SetBounds($x, 24, $colW, [math]::Max(10, $ch - 26))
    }
}

$script:NdiMenu = New-Object System.Windows.Forms.ContextMenuStrip
$script:NdiMenu.Add_Opening({
    param($s, $e)
    $s.Items.Clear()
    $slot = [int]$s.SourceControl.Tag
    try { $list = @(Invoke-RestMethod -Uri "$($script:NdiBase)/sources" -TimeoutSec 2 | ForEach-Object { $_ }) } catch { $list = $null }
    if ($null -eq $list) {
        $dead = $s.Items.Add('(NDI sidecar not running)')
        $dead.Enabled = $false
    } else {
        foreach ($name in (@('') + $list)) {
            $text = $name
            if (-not $text) { $text = '(none)' }
            $item = $s.Items.Add([string]$text)
            $item.Tag = @{ Slot = $slot; Name = $name }
            $item.Add_Click({
                param($sender, $ev)
                $t = $sender.Tag
                try {
                    Invoke-RestMethod -Uri ("$($script:NdiBase)/set?slot=$($t.Slot)&name=" + [uri]::EscapeDataString($t.Name)) -TimeoutSec 2 | Out-Null
                } catch {}
                Update-NdiLabels
            })
        }
    }
    $e.Cancel = $false
})

for ($n = 0; $n -lt 3; $n++) {
    $nl = New-Object System.Windows.Forms.Label
    $nl.ForeColor = [System.Drawing.Color]::Gainsboro
    $nl.BackColor = [System.Drawing.Color]::Black
    $nl.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $nl.AutoEllipsis = $true
    $nl.Text = $script:NdiLabelText[$n]
    $nl.Tag = $n
    $nl.ContextMenuStrip = $script:NdiMenu
    $form.Controls.Add($nl)
    $script:NdiLabels += $nl

    $nb = New-Object System.Windows.Forms.PictureBox
    $nb.SizeMode = 'Zoom'
    $nb.BackColor = [System.Drawing.Color]::Black
    $nb.Tag = $n
    $nb.ContextMenuStrip = $script:NdiMenu
    $form.Controls.Add($nb)
    $script:NdiBoxes += $nb
}
Set-NdiLayout
$form.Add_Resize({ Set-NdiLayout })

$script:NdiTimer = New-Object System.Windows.Forms.Timer
$script:NdiTimer.Interval = 100
$script:NdiTimer.Add_Tick({
    if ([datetime]::Now -lt $script:NdiRetryAt) { return }
    try {
        foreach ($box in $script:NdiBoxes) {
            $bytes = Get-NdiFrame ([int]$box.Tag)
            $img = [System.Drawing.Image]::FromStream([System.IO.MemoryStream]::new($bytes))
            $old = $box.Image
            $box.Image = $img
            if ($old) { $old.Dispose() }
        }
    } catch {
        $script:NdiRetryAt = [datetime]::Now.AddSeconds(5)
    }
})

$form.Add_Shown({ Update-NdiLabels; $script:NdiTimer.Start() })
$form.Add_FormClosing({
    $script:NdiTimer.Stop()
    if ($form.WindowState -eq 'Normal') {
        try {
            @{ x = $form.Left; y = $form.Top; w = $form.Width; h = $form.Height } | ConvertTo-Json | Set-Content $WinFile -Encoding ASCII
        } catch {}
    }
    if ($script:SidecarProc -and -not $script:SidecarProc.HasExited) {
        try { Stop-Process -Id $script:SidecarProc.Id -Force -ErrorAction SilentlyContinue } catch {}
        Write-Log 'Sidecar stopped.'
    }
    Write-Log '--- NDI Monitors closed'
})

[void]$form.ShowDialog()
