<#
    SDRouter.ps1  - MitchAI Virtual Deck Layout Manager (router panel)

    Destinations : monitors from Windows display settings (up to 4)
    Sources      : layout templates grouped by the destination's resolution
    Preview      : wireframe of the pending selection with slot sizes and deck assignments
    Take         : commits position and key size for every slot in one verified write

    Fill order is bottom row left-to-right, then up a row - so slot 1 is bottom-left.

    A virtual Stream Deck is an 8x4 key grid, so its window is always keySize*8
    by keySize*4.  Key size is derived from the slot, and the deck is centred in it.

    Engine: all registry work is delegated to SDDeck.ps1.

    Run:
      powershell -ExecutionPolicy Bypass -File "C:\MitchAI\VirtualDeck\SDRouter.ps1"
#>

[CmdletBinding()]
param(
    [string] $Engine,
    [string] $StreamDeckExe,
    [string] $ConfigFile = 'C:\MitchAI\VirtualDeck\SDRouterConfig.json',
    [string] $LogoFile
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ---------------------------------------------------------------- engine
if (-not $Engine) {
    $Engine = @(
        (Join-Path $PSScriptRoot 'SDDeck.ps1'),
        'C:\MitchAI\VirtualDeck\SDDeck.ps1',
        'C:\Users\DMSThinkstation3\Downloads\SDDeck.ps1'
    ) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}
if (-not $Engine) {
    [System.Windows.Forms.MessageBox]::Show('SDDeck.ps1 not found. Put it beside this script.','MitchAI Router','OK','Error') | Out-Null
    return
}
if (-not $StreamDeckExe) {
    $p = Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($p) { try { $StreamDeckExe = $p.Path } catch {} }
}
if (-not $StreamDeckExe) {
    $StreamDeckExe = @(
        'C:\Program Files\Elgato\StreamDeck\StreamDeck.exe',
        'C:\Program Files (x86)\Elgato\StreamDeck\StreamDeck.exe'
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
}

# Deck Setup panel + the quit/relaunch flow it uses.  Both load as modules,
# so nothing in them can shadow the router's own variables.
$script:SetupReady = $false
try {
    . (Join-Path $PSScriptRoot 'SDStreamDeck.ps1')
    . (Join-Path $PSScriptRoot 'SDSetupPanel.ps1')
    $script:SetupReady = $true
} catch {
    $script:SetupError = $_.Exception.Message
}

if (-not $LogoFile) {
    $LogoFile = @(
        (Join-Path $PSScriptRoot 'MitchAI_OZ_logo_Rectable_Version.png'),
        (Join-Path $PSScriptRoot 'logo.png'),
        'C:\MitchAI\VirtualDeck\MitchAI_OZ_logo_Rectable_Version.png'
    ) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}

# brand palette
$script:Red     = [System.Drawing.Color]::FromArgb(237, 28, 42)
$script:RedDim  = [System.Drawing.Color]::FromArgb(120, 22, 30)
$script:Ink     = [System.Drawing.Color]::FromArgb(18, 18, 20)
$script:Panel   = [System.Drawing.Color]::FromArgb(34, 34, 38)
$script:PanelHi = [System.Drawing.Color]::FromArgb(74, 20, 28)
$script:Amber   = [System.Drawing.Color]::FromArgb(255, 205, 0)

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class SDWin {
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr p);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  public delegate bool EnumProc(IntPtr h, IntPtr p);
  public struct RECT { public int L, T, R, B; }
}
"@ -ErrorAction SilentlyContinue

# Pixels per keySize.  Measured live rather than hardcoded: the ratio depends on
# the Windows display scaling in force, so a fixed number goes wrong whenever
# that changes (100% gives ~10.0, 125% gives ~12.5).
# VISIBLE deck size per key size.  GetWindowRect reports roughly 131px of
# invisible frame and shadow around each deck, so measuring windows oversizes
# them badly.  These figures come from decks aligned flush by hand:
#   key 51 -> 510 x 263  (columns 508/512 apart, rows 266/261)
$script:PxW = 10.0
$script:PxH = 5.16
$script:OffW = 0.0
$script:OffH = 0.0

function Get-DeckW([int]$k) { return [int][math]::Round(($k * $script:PxW) + $script:OffW) }
function Get-DeckH([int]$k) { return [int][math]::Round(($k * $script:PxH) + $script:OffH) }

function Measure-DeckScale {
    $proc = Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $proc) { return $false }
    $sdPid = $proc.Id
    $wins = @()
    $cb = [SDWin+EnumProc]{ param($h,$p)
        $pid2 = 0
        [void][SDWin]::GetWindowThreadProcessId($h, [ref]$pid2)
        if ($pid2 -eq $sdPid -and [SDWin]::IsWindowVisible($h)) {
            $r = New-Object SDWin+RECT
            [void][SDWin]::GetWindowRect($h, [ref]$r)
            $w = $r.R - $r.L; $hh = $r.B - $r.T
            if ($w -gt 50 -and ($w / [double]$hh) -gt 1.6 -and ($w / [double]$hh) -lt 2.3) {
                $script:__wins += ,@($r.L, $r.T, $w, $hh)
            }
        }
        return $true
    }
    $script:__wins = @()
    [void][SDWin]::EnumWindows($cb, [IntPtr]::Zero)
    if ($script:__wins.Count -eq 0) { return $false }

    # pair each window with the deck at the same position
    $pairs = @()
    foreach ($w in $script:__wins) {
        $d = $script:Decks | Where-Object {
            [math]::Abs($_.X - $w[0]) -le 12 -and [math]::Abs($_.Y - $w[1]) -le 12
        } | Select-Object -First 1
        if ($d -and $d.KeySize -gt 0) {
            $pairs += [pscustomobject]@{ K = [int]$d.KeySize; W = [double]$w[2]; H = [double]$w[3] }
        }
    }
    $pairs = @($pairs | Sort-Object K -Unique)
    # NOTE: disabled.  Window rectangles include invisible frame, so they
    # cannot be used to derive visible deck size.  Left in place for diagnostics.
    return $false
    if ($pairs.Count -lt 2) { return $false }
    # two distinct key sizes give the slope and intercept exactly
    $lo = $pairs | Sort-Object K | Select-Object -First 1
    $hi = $pairs | Sort-Object K | Select-Object -Last 1
    if ($hi.K -eq $lo.K) { return $false }
    $script:PxW  = ($hi.W - $lo.W) / ($hi.K - $lo.K)
    $script:OffW = $lo.W - ($script:PxW * $lo.K)
    $script:PxH  = ($hi.H - $lo.H) / ($hi.K - $lo.K)
    $script:OffH = $lo.H - ($script:PxH * $lo.K)
    return $true
}

function Invoke-Engine([string]$ArgLine) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName  = 'powershell.exe'
    $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $Engine, $ArgLine)
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow  = $true
    $pr = [System.Diagnostics.Process]::Start($psi)
    $o = $pr.StandardOutput.ReadToEnd(); $e = $pr.StandardError.ReadToEnd(); $pr.WaitForExit()
    return [pscustomobject]@{ Out = $o; Err = $e }
}

# ---------------------------------------------------------------- state
$script:Monitors  = @()
$script:Decks     = @()
$script:SelMon    = $null
$script:Selection = @{}     # Device -> template
$script:Slots     = @()     # slots for the monitor currently being previewed
$script:AllSlots  = @()     # every slot across every monitor, in take order
$script:Unused    = @()     # decks no layout uses - these get hidden

function Read-Config {
    if (-not (Test-Path $ConfigFile)) { return @{} }
    try {
        $o = Get-Content $ConfigFile -Raw | ConvertFrom-Json
        $h = @{}
        foreach ($p in $o.PSObject.Properties) {
            if ($p.Name -eq '_scale') {
                if ($p.Value.pxw -gt 0) { $script:PxW = [double]$p.Value.pxw }
                if ($p.Value.pxh -gt 0) { $script:PxH = [double]$p.Value.pxh }
                if ($null -ne $p.Value.offw) { $script:OffW = [double]$p.Value.offw }
                if ($null -ne $p.Value.offh) { $script:OffH = [double]$p.Value.offh }
                continue
            }
            $h[$p.Name] = @{ start = [int]$p.Value.start; align = [string]$p.Value.align; toggle = [int]$p.Value.toggle; layout = [string]$p.Value.layout; keysize = [int]$p.Value.keysize }
        }
        return $h
    } catch { return @{} }
}
function Write-Config {
    $dir = Split-Path $ConfigFile -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $h = @{}
    foreach ($m in $script:Monitors) {
        $lay = if ($script:Selection[$m.Device]) { $script:Selection[$m.Device].Name } else { '' }
        $h[$m.Device] = @{ start = $m.Start; align = $m.Align; toggle = $m.Toggle; layout = $lay; keysize = $m.KeyOverride }
    }
    $h['_scale'] = @{ pxw = $script:PxW; pxh = $script:PxH; offw = $script:OffW; offh = $script:OffH }
    ($h | ConvertTo-Json -Depth 5) | Set-Content $ConfigFile -Encoding UTF8
}

function Get-ScreenNames {
    $r = Invoke-Engine '-Screens'
    $list = @()
    foreach ($line in ($r.Out -split "`r?`n")) {
        if ($line -match '^SCREEN\|(.+?)\|(-?\d+)\|(-?\d+)\|(\d+)\|(\d+)\s*$') {
            $list += [pscustomobject]@{ Name = $Matches[1].Trim(); X = [int]$Matches[2]; Y = [int]$Matches[3]; W = [int]$Matches[4]; H = [int]$Matches[5] }
        }
    }
    return $list
}

function Get-Monitors {
    $cfg = Read-Config
    $names = @(Get-ScreenNames)
    $all = [System.Windows.Forms.Screen]::AllScreens | ForEach-Object {
        # WorkingArea is the panel minus the taskbar and any docked bars.
        # Only the monitor that actually has a taskbar loses space, so the
        # others keep their full height.
        [pscustomobject]@{
            Device = $_.DeviceName
            X = $_.Bounds.X; Y = $_.Bounds.Y
            W = $_.Bounds.Width; H = $_.Bounds.Height
            UX = $_.WorkingArea.X; UY = $_.WorkingArea.Y
            UW = $_.WorkingArea.Width; UH = $_.WorkingArea.Height
            Primary = $_.Primary
        }
    }
    # stable display order: left to right, top to bottom.  Order is cosmetic
    # only - allocation comes from each monitor's own Start value.
    $all = @($all | Sort-Object Y, X)

    $i = 0
    foreach ($m in $all) {
        $i++
        $c = $cfg[$m.Device]
        $start = if ($c -and $c.start -gt 0) { $c.start } else { (($i - 1) * 6) + 1 }
        $align = if ($c -and $c.align) { $c.align } else { if ($i -eq 1) { 'Right' } elseif ($i -eq 2) { 'Left' } else { 'Center' } }
        $m | Add-Member -NotePropertyName Index -NotePropertyValue $i -Force
        $m | Add-Member -NotePropertyName Name  -NotePropertyValue "Monitor $i" -Force
        $m | Add-Member -NotePropertyName Start -NotePropertyValue $start -Force
        $m | Add-Member -NotePropertyName Align -NotePropertyValue $align -Force
        $toggle = if ($c -and $c.toggle -gt 0) { $c.toggle } else { $i }
        $m | Add-Member -NotePropertyName Toggle -NotePropertyValue $toggle -Force
        # match Stream Deck's own screen list by position
        $hit = $names | Where-Object { $_.X -eq $m.X -and $_.Y -eq $m.Y } | Select-Object -First 1
        $model = if ($hit) { ($hit.Name -replace '\s*\(\d+\)\s*$', '') } else { '' }
        $m | Add-Member -NotePropertyName Model -NotePropertyValue $model -Force
        $m | Add-Member -NotePropertyName SavedLayout -NotePropertyValue $(if ($c) { [string]$c.layout } else { '' }) -Force
        $m | Add-Member -NotePropertyName KeyOverride -NotePropertyValue $(if ($c -and $c.keysize -gt 0) { [int]$c.keysize } else { 0 }) -Force
    }
    return $all
}

Add-Type @"
using System;
using System.Runtime.InteropServices;

[ComImport, Guid("B92B56A9-8B55-4E14-9A89-0199BBB6F93B"),
 InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IDesktopWallpaper {
    void SetWallpaper([MarshalAs(UnmanagedType.LPWStr)] string monitorID,
                      [MarshalAs(UnmanagedType.LPWStr)] string wallpaper);
    [return: MarshalAs(UnmanagedType.LPWStr)]
    string GetWallpaper([MarshalAs(UnmanagedType.LPWStr)] string monitorID);
    [return: MarshalAs(UnmanagedType.LPWStr)]
    string GetMonitorDevicePathAt(uint monitorIndex);
    uint GetMonitorDevicePathCount();
    SDRect GetMonitorRECT([MarshalAs(UnmanagedType.LPWStr)] string monitorID);
}

[StructLayout(LayoutKind.Sequential)]
public struct SDRect { public int Left, Top, Right, Bottom; }

[ComImport, Guid("C2CF3110-460E-4FC1-B9D0-8A1C0C9CC4BD")]
public class DesktopWallpaperClass { }
"@ -ErrorAction SilentlyContinue

# Windows can hold a different wallpaper per monitor via IDesktopWallpaper.
# Its monitor IDs are device paths, not DISPLAY names, so match on screen rect.
function Set-MonitorWallpaper($mon, [string]$path) {
    $dw = [IDesktopWallpaper](New-Object DesktopWallpaperClass)
    $n = $dw.GetMonitorDevicePathCount()
    for ($i = 0; $i -lt $n; $i++) {
        $id = $dw.GetMonitorDevicePathAt([uint32]$i)
        if (-not $id) { continue }
        try { $r = $dw.GetMonitorRECT($id) } catch { continue }
        if ($r.Left -eq $mon.X -and $r.Top -eq $mon.Y) {
            $dw.SetWallpaper($id, $path)
            return $true
        }
    }
    return $false
}

function Get-Templates($mon) {
    $key = "$($mon.W)x$($mon.H)"
    switch ($key) {
        '2560x720'  { return @(
                        [pscustomobject]@{ Name = '1 x 2'; Cols = 2; Rows = 1 }
                        [pscustomobject]@{ Name = '1 x 3'; Cols = 3; Rows = 1 }
                        [pscustomobject]@{ Name = '2 x 3'; Cols = 3; Rows = 2 } ) }
        '1920x1080' { return @(
                        [pscustomobject]@{ Name = '2 x 2'; Cols = 2; Rows = 2 }
                        [pscustomobject]@{ Name = '3 x 3'; Cols = 3; Rows = 3 }
                        [pscustomobject]@{ Name = '2 x 3'; Cols = 3; Rows = 2; RowOffset = 1 }
                        [pscustomobject]@{ Name = '3 x 3 open top'; Cols = 3; Rows = 3; Skip = @('0,1') }
                        [pscustomobject]@{ Name = '4 x 4'; Cols = 4; Rows = 4 } ) }
        '3840x2160' { return @(
                        [pscustomobject]@{ Name = '2 x 2'; Cols = 2; Rows = 2 }
                        [pscustomobject]@{ Name = '3 x 3'; Cols = 3; Rows = 3 }
                        [pscustomobject]@{ Name = '4 x 4'; Cols = 4; Rows = 4 } ) }
        default     { return @(
                        [pscustomobject]@{ Name = '1 x 2'; Cols = 2; Rows = 1 }
                        [pscustomobject]@{ Name = '2 x 2'; Cols = 2; Rows = 2 }
                        [pscustomobject]@{ Name = '3 x 3'; Cols = 3; Rows = 3 }
                        [pscustomobject]@{ Name = '4 x 4'; Cols = 4; Rows = 4 } ) }
    }
}

function Get-Decks {
    $r = Invoke-Engine '-Detail'
    $list = @()
    foreach ($line in ($r.Out -split "`r?`n")) {
        if ($line -match '^(Virtual Stream Deck\s?\d+)\s+(\d+)\s+(True|False)\s+(-?\d+)\s+(-?\d+)\s') {
            $list += [pscustomobject]@{
                Name = $Matches[1]; KeySize = [int]$Matches[2]
                Visible = ($Matches[3] -eq 'True'); X = [int]$Matches[4]; Y = [int]$Matches[5]
            }
        }
    }
    return ($list | Sort-Object { if ($_.Name -match '(\d+)$') { [int]$Matches[1] } else { 0 } })
}

function Get-ShortcutValue([int]$fkey) {
    # Ctrl+Alt = mod 6.  Qt F1 = 16777264 and runs consecutively; Windows VK F1 = 112.
    if ($fkey -lt 1) { return '0,33554431,-1' }
    return ('6,{0},{1}' -f (16777264 + ($fkey - 1)), (111 + $fkey))
}

function Get-AlignFor($mon, $tpl) {
    # a template may pin its own slack side; otherwise use the monitor's setting
    if ($tpl -and $tpl.PSObject.Properties['Align'] -and $tpl.Align) { return $tpl.Align }
    return (Get-Align $mon)
}

function Get-Align($mon) {
    # Set once per monitor and saved - two panels meeting in the middle use
    # Right and Left so their decks form one continuous band.
    if ($mon.Align) { return $mon.Align }
    return 'Center'
}

function Get-Geometry($m, $t) {
    # lay out inside the usable area so a bottom-aligned block sits on top of
    # the taskbar rather than under it
    $uw = if ($m.UW) { $m.UW } else { $m.W }
    $uh = if ($m.UH) { $m.UH } else { $m.H }
    $ux = if ($null -ne $m.UX) { $m.UX } else { $m.X }
    $uy = if ($null -ne $m.UY) { $m.UY } else { $m.Y }

    $slotW = [math]::Floor($uw / $t.Cols)
    $slotH = [math]::Floor($uh / $t.Rows)

    # A virtual deck's window is larger than its key grid - per-key spacing
    # plus a border.  Measured against known key sizes (88/95/96/98):
    #   width  ~= keySize * 10
    #   height ~= keySize * 5 + 16
    # key size is either set explicitly per monitor or derived from the slot
    $gap = 10
    $tplKey = 0
    if ($t.PSObject.Properties['Key'] -and $t.Key -gt 0) { $tplKey = [int]$t.Key }
    if ($m.KeyOverride -gt 0) {
        $keySize = [int]$m.KeyOverride        # monitor override wins
    } elseif ($tplKey -gt 0) {
        $keySize = $tplKey                    # the layout's own key size
    } else {
        $keySize = [math]::Floor([math]::Min(($slotW - $gap) / $script:PxW, ($slotH - $gap) / $script:PxH))
    }
    if ($keySize -lt 20) { $keySize = 20 }
    $deckW = Get-DeckW $keySize
    $deckH = Get-DeckH $keySize

    # decks are placed on an even grid of cells, top-left of each cell
    # place the deck block against the Align side; leftover width goes to the other side
    $blockW = $deckW * $t.Cols
    $slackX = [math]::Max(0, $uw - $blockW)
    switch (Get-AlignFor $m $t) {
        'Right'  { $originX = $ux + $slackX }
        'Left'   { $originX = $ux }
        default  { $originX = $ux + [math]::Floor($slackX / 2) }
    }
    $colStep = $deckW          # decks abut - no cell gaps
    # rows run from the top down, so leftover height ends up at the bottom.
    # RowOffset pushes the block down by whole deck heights, so a layout with
    # fewer rows keeps the remaining rows exactly where the taller one had them.
    $rowOffset = 0
    if ($t.PSObject.Properties['RowOffset'] -and $t.RowOffset -gt 0) { $rowOffset = [int]$t.RowOffset }
    $originY = $uy + ($rowOffset * $deckH)
    $rowStep = $deckH
    if ($t.Rows -le 1) { $rowStep = 0 }

    return [pscustomobject]@{
        SlotW = $slotW; SlotH = $slotH; KeySize = $keySize
        DeckW = $deckW; DeckH = $deckH
        RowStep = $rowStep; ColStep = $colStep
        OriginX = $originX; OriginY = $originY
    }
}

# One sequential pass over every monitor that has a layout chosen.
# Deck numbers run in order across monitors, so a single take reassigns
# everything at once and nothing is left stranded at old coordinates.
function Build-AllSlots {
    $script:AllSlots = @()
    $script:Slots    = @()
    $used = @()

    foreach ($m in $script:Monitors) {
        $t = $script:Selection[$m.Device]
        if (-not $t) { continue }
        $g = Get-Geometry $m $t
        $idx = $m.Start - 1          # fixed block - independent of other monitors

        $i = 0
        for ($row = 0; $row -lt $t.Rows; $row++) {          # row 0 = bottom
            for ($col = 0; $col -lt $t.Cols; $col++) {
                $screenRow = $t.Rows - 1 - $row
                # a template may leave cells empty - no slot, no deck used
                if ($t.PSObject.Properties['Skip'] -and ($t.Skip -contains "$screenRow,$col")) { continue }
                $deck = if ($idx -lt $script:Decks.Count) { $script:Decks[$idx].Name } else { $null }
                if ($deck) { $used += $deck }
                $slot = [pscustomobject]@{
                    Monitor = $m.Name; Device = $m.Device
                    Index = $i + 1; Col = $col; Row = $screenRow
                    X = $g.OriginX + ($col * $g.ColStep)
                    Y = $g.OriginY + ($screenRow * $g.RowStep)
                    W = $g.DeckW; H = $g.DeckH
                    SlotW = $g.SlotW; SlotH = $g.SlotH
                    KeySize = $g.KeySize
                    Deck = $deck
                }
                $script:AllSlots += $slot
                if ($script:SelMon -and $m.Device -eq $script:SelMon.Device) { $script:Slots += $slot }
                $i++; $idx++
            }
        }
    }

    $script:Unused = @($script:Decks | Where-Object { $used -notcontains $_.Name })
    if ($script:SelMon) {
        $cur = $script:Monitors | Where-Object { $_.Device -eq $script:SelMon.Device } | Select-Object -First 1
        if ($cur) { $script:SelMon = $cur }
    }
}

# ---------------------------------------------------------------- UI
$form = New-Object System.Windows.Forms.Form
$form.Text = 'MitchAI Virtual Deck Router'
$form.Size = New-Object System.Drawing.Size(1352, 916)
$form.StartPosition = 'CenterScreen'
$form.TopMost = $true       # deck windows sit above everything, so the panel must too
$form.BackColor = [System.Drawing.Color]::FromArgb(22, 22, 24)
$form.ForeColor = [System.Drawing.Color]::Gainsboro
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

$header = New-Object System.Windows.Forms.Panel
$header.Location = New-Object System.Drawing.Point(0, 0)
$header.Size = New-Object System.Drawing.Size(1352, 112)
$header.BackColor = [System.Drawing.Color]::Black
$form.Controls.Add($header)

$rule = New-Object System.Windows.Forms.Panel
$rule.Location = New-Object System.Drawing.Point(0, 110)
$rule.Size = New-Object System.Drawing.Size(1352, 3)
$rule.BackColor = $script:Red
$form.Controls.Add($rule)

if ($LogoFile) {
    $pb = New-Object System.Windows.Forms.PictureBox
    $pb.Location = New-Object System.Drawing.Point(14, 12)
    $pb.Size = New-Object System.Drawing.Size(449, 85)
    $pb.SizeMode = 'Zoom'
    try { $pb.Image = [System.Drawing.Image]::FromFile($LogoFile) } catch {}
    $header.Controls.Add($pb)
}

$divider = New-Object System.Windows.Forms.Panel
$divider.Location = New-Object System.Drawing.Point(480, 18)
$divider.Size = New-Object System.Drawing.Size(4, 74)
$divider.BackColor = $script:Red
$header.Controls.Add($divider)

$title = New-Object System.Windows.Forms.Label
$title.Text = 'VSD LAYOUT MANAGER'
$title.Location = New-Object System.Drawing.Point(502, 18)
$title.Size = New-Object System.Drawing.Size(834, 74)
$title.Font = New-Object System.Drawing.Font('Segoe UI', 38, [System.Drawing.FontStyle]::Bold)
$title.ForeColor = [System.Drawing.Color]::Black
$title.BackColor = $script:Amber
$title.TextAlign = 'MiddleCenter'
$header.Controls.Add($title)

function New-Header([string]$text, [int]$x, [int]$y, [int]$w) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text.ToUpper()
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, 18)
    $l.ForeColor = $script:Red
    $l.Font = New-Object System.Drawing.Font('Segoe UI', 8, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($l)
    return $l
}

New-Header 'Destinations' 14 120 200  | Out-Null
New-Header 'Sources'      308 120 200 | Out-Null
New-Header 'Preview'      620 120 200 | Out-Null

$monPanel = New-Object System.Windows.Forms.FlowLayoutPanel
$monPanel.Location = New-Object System.Drawing.Point(14, 142)
$monPanel.Size = New-Object System.Drawing.Size(280, 640)
$monPanel.FlowDirection = 'TopDown'
$monPanel.WrapContents = $false
$monPanel.AutoScroll = $true
$form.Controls.Add($monPanel)

$srcPanel = New-Object System.Windows.Forms.FlowLayoutPanel
$srcPanel.Location = New-Object System.Drawing.Point(308, 142)
$srcPanel.Size = New-Object System.Drawing.Size(296, 640)
$srcPanel.FlowDirection = 'TopDown'
$srcPanel.WrapContents = $false
$srcPanel.AutoScroll = $true
$form.Controls.Add($srcPanel)

$preview = New-Object System.Windows.Forms.Panel
$preview.Location = New-Object System.Drawing.Point(620, 142)
$preview.Size = New-Object System.Drawing.Size(698, 400)
$preview.BackColor = [System.Drawing.Color]::FromArgb(16, 16, 18)
$form.Controls.Add($preview)

$info = New-Object System.Windows.Forms.Label
$info.Location = New-Object System.Drawing.Point(620, 548)
$info.Size = New-Object System.Drawing.Size(698, 74)
$info.ForeColor = [System.Drawing.Color]::FromArgb(170, 170, 175)
$form.Controls.Add($info)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = 'Rescan decks'
$btnRefresh.Location = New-Object System.Drawing.Point(620, 626)
$btnRefresh.Size = New-Object System.Drawing.Size(120, 26)
$btnRefresh.FlatStyle = 'Flat'
$btnRefresh.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 58)
$btnRefresh.ForeColor = [System.Drawing.Color]::Gainsboro
$form.Controls.Add($btnRefresh)

$btnAllOff = New-Object System.Windows.Forms.Button
$btnAllOff.Text = 'Toggle all'
$btnAllOff.Location = New-Object System.Drawing.Point(748, 626)
$btnAllOff.Size = New-Object System.Drawing.Size(100, 26)
$btnAllOff.FlatStyle = 'Flat'
$btnAllOff.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 58)
$btnAllOff.ForeColor = [System.Drawing.Color]::Gainsboro
$form.Controls.Add($btnAllOff)

$lblHide = New-Object System.Windows.Forms.Label
$lblHide.Text = 'Hide decks above'
$lblHide.Location = New-Object System.Drawing.Point(862, 630)
$lblHide.Size = New-Object System.Drawing.Size(104, 20)
$lblHide.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 155)
$form.Controls.Add($lblHide)

$nudHide = New-Object System.Windows.Forms.NumericUpDown
$nudHide.Location = New-Object System.Drawing.Point(968, 628)
$nudHide.Size = New-Object System.Drawing.Size(56, 22)
$nudHide.Minimum = 0
$nudHide.Maximum = 500
$nudHide.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 26)
$nudHide.ForeColor = [System.Drawing.Color]::Gainsboro
$form.Controls.Add($nudHide)

$btnHide = New-Object System.Windows.Forms.Button
$btnHide.Text = 'Hide'
$btnHide.Location = New-Object System.Drawing.Point(1032, 626)
$btnHide.Size = New-Object System.Drawing.Size(70, 26)
$btnHide.FlatStyle = 'Flat'
$btnHide.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 58)
$btnHide.ForeColor = [System.Drawing.Color]::Gainsboro
$form.Controls.Add($btnHide)

$btnSetup = New-Object System.Windows.Forms.Button
$btnSetup.Text = 'DECK SETUP'
$btnSetup.Location = New-Object System.Drawing.Point(1110, 626)
$btnSetup.Size = New-Object System.Drawing.Size(208, 26)
$btnSetup.FlatStyle = 'Flat'
$btnSetup.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 58)
$btnSetup.ForeColor = [System.Drawing.Color]::Gainsboro
$btnSetup.Enabled = $script:SetupReady
$form.Controls.Add($btnSetup)

$btnTake = New-Object System.Windows.Forms.Button
$btnTake.Text = 'TAKE'
$btnTake.Location = New-Object System.Drawing.Point(620, 660)
$btnTake.Size = New-Object System.Drawing.Size(698, 56)
$btnTake.FlatStyle = 'Flat'
$btnTake.BackColor = $script:Red
$btnTake.ForeColor = [System.Drawing.Color]::White
$btnTake.Font = New-Object System.Drawing.Font('Segoe UI', 14, [System.Drawing.FontStyle]::Bold)
$btnTake.Enabled = $false
$form.Controls.Add($btnTake)

$log = New-Object System.Windows.Forms.TextBox
$log.Location = New-Object System.Drawing.Point(620, 724)
$log.Size = New-Object System.Drawing.Size(698, 110)
$log.Multiline = $true
$log.ReadOnly = $true
$log.ScrollBars = 'Vertical'
$log.BackColor = [System.Drawing.Color]::FromArgb(16, 16, 18)
$log.ForeColor = [System.Drawing.Color]::Gainsboro
$log.Font = New-Object System.Drawing.Font('Consolas', 8)
$form.Controls.Add($log)

function Add-Log([string]$t) { $log.AppendText($t + "`r`n"); $log.SelectionStart = $log.TextLength; $log.ScrollToCaret() }

# ---------------------------------------------------------------- wireframe drawing
function Draw-Wire($g, $rect, $cols, $rows, $slots, $showLabels, $align, $rowOffset = 0, $skip = @()) {
    $bg = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(24,24,26))
    $g.FillRectangle($bg, $rect)
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(90,90,96)), 1
    $g.DrawRectangle($pen, $rect)

    # deck window is ~1.94:1 (keySize*10 by keySize*5+chrome), butted together,
    # slack pushed to one edge, block sitting on the bottom
    $aspect = $script:PxW / $script:PxH
    $dw = [math]::Min($rect.Width / $cols, ($rect.Height / $rows) * $aspect)
    $dh = $dw / $aspect
    $ox = $rect.X
    $oy = $rect.Y + ($rowOffset * $dh)
    $rowStep = $dh
    $colStep = $dw

    $deckPen = New-Object System.Drawing.Pen ($script:Red), 1
    $deckBrush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(52, 120, 20, 28))
    $font = New-Object System.Drawing.Font('Segoe UI', 7)
    $txt = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::Gainsboro)
    $i = 0
    for ($row = 0; $row -lt $rows; $row++) {
        for ($col = 0; $col -lt $cols; $col++) {
            $screenRow = $rows - 1 - $row
            if ($skip -contains "$screenRow,$col") { continue }
            $x = $ox + ($col * $colStep)
            $y = $oy + ($screenRow * $rowStep)
            $r = New-Object System.Drawing.RectangleF($x, $y, $dw, $dh)
            $g.FillRectangle($deckBrush, $r)
            $g.DrawRectangle($deckPen, $r.X, $r.Y, $r.Width, $r.Height)
            if ($showLabels) {
                $slot = $slots | Where-Object { $_.Index -eq ($i + 1) }
                $label = if ($slot -and $slot.Deck) { ($slot.Deck -replace 'Virtual Stream Deck\s?', 'VD ') } else { 'no deck' }
                $g.DrawString($label, $font, $txt, $r.X + 4, $r.Y + 4)
            }
            $i++
        }
    }
}

$preview.Add_Paint({
  try {
    $g = $_.Graphics
    $g.SmoothingMode = 'AntiAlias'
    $tpl = if ($script:SelMon) { $script:Selection[$script:SelMon.Device] } else { $null }
    if (-not $script:SelMon -or -not $tpl) {
        $f = New-Object System.Drawing.Font('Segoe UI', 10)
        $b = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(110,110,115))
        $msg = if ($script:SelMon) { "$($script:SelMon.Name) - no layout selected" } else { 'Select a destination, then a source.' }
        $g.DrawString($msg, $f, $b, 16, 16)
        return
    }
    $m = $script:SelMon; $t = $tpl
    $pad = 20
    $availW = $preview.Width - ($pad * 2)
    $availH = $preview.Height - ($pad * 2)
    $scale = [math]::Min($availW / $m.W, $availH / $m.H)
    $w = [int]($m.W * $scale); $h = [int]($m.H * $scale)
    $rect = New-Object System.Drawing.Rectangle(
        [int](($preview.Width - $w) / 2), [int](($preview.Height - $h) / 2), $w, $h)
    $ro = if ($t.PSObject.Properties['RowOffset']) { [int]$t.RowOffset } else { 0 }
    $sk = if ($t.PSObject.Properties['Skip']) { $t.Skip } else { @() }
    Draw-Wire $g $rect $t.Cols $t.Rows $script:Slots $true (Get-AlignFor $m $t) $ro $sk
  } catch { }
})

# ---------------------------------------------------------------- selection
function Refresh-Info {
    $chosen = @($script:Monitors | Where-Object { $script:Selection[$_.Device] })
    if ($chosen.Count -eq 0) { $info.Text = 'Select a destination, then a source.'; $btnTake.Enabled = $false; return }

    $lines = @()
    foreach ($m in $chosen) {
        $t = $script:Selection[$m.Device]
        $ms = @($script:AllSlots | Where-Object { $_.Device -eq $m.Device })
        $have = @($ms | Where-Object { $_.Deck }).Count
        $k = if ($ms) { $ms[0].KeySize } else { 0 }
        $lines += "$($m.Name)  $($t.Name)   key $k   $have/$($ms.Count) decks"
    }
    if ($script:Unused.Count -gt 0) { $lines += "$($script:Unused.Count) deck(s) will be hidden" }
    $dupe = @($script:AllSlots | Where-Object { $_.Deck } | Group-Object Deck | Where-Object { $_.Count -gt 1 })
    if ($dupe.Count -gt 0) { $lines += "OVERLAP: $($dupe.Count) deck(s) claimed by two monitors" }
    $info.Text = ($lines -join "`r`n")

    $assigned = @($script:AllSlots | Where-Object { $_.Deck }).Count
    $btnTake.Enabled = ($assigned -gt 0)
    if ($assigned -lt $script:AllSlots.Count) { $info.ForeColor = [System.Drawing.Color]::FromArgb(230,170,60) }
    else { $info.ForeColor = [System.Drawing.Color]::FromArgb(170,170,175) }
}

function Build-Sources {
    $srcPanel.Controls.Clear()
    if (-not $script:SelMon) { return }
    foreach ($t in (Get-Templates $script:SelMon)) {
        $card = New-Object System.Windows.Forms.Panel
        $card.Size = New-Object System.Drawing.Size(268, 120)
        $card.BackColor = $script:Panel
        $card.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
        $card.Tag = $t

        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = $t.Name
        $lbl.Location = New-Object System.Drawing.Point(8, 6)
        $lbl.Size = New-Object System.Drawing.Size(120, 18)
        $lbl.ForeColor = [System.Drawing.Color]::Gainsboro
        $card.Controls.Add($lbl)

        $wire = New-Object System.Windows.Forms.Panel
        $wire.Location = New-Object System.Drawing.Point(8, 28)
        $wire.Size = New-Object System.Drawing.Size(252, 84)
        $wire.BackColor = [System.Drawing.Color]::FromArgb(16, 16, 18)
        $wire.Tag = $t
        $card.Controls.Add($wire)

        $wire.Add_Paint({
            $t2 = $this.Tag
            $mm = $script:SelMon
            $pad = 6
            $aw = $this.Width - $pad*2; $ah = $this.Height - $pad*2
            $sc = [math]::Min($aw / $mm.W, $ah / $mm.H)
            $w2 = [int]($mm.W * $sc); $h2 = [int]($mm.H * $sc)
            $r2 = New-Object System.Drawing.Rectangle([int](($this.Width - $w2)/2), [int](($this.Height - $h2)/2), $w2, $h2)
            $ro2 = if ($t2.PSObject.Properties['RowOffset']) { [int]$t2.RowOffset } else { 0 }
            $sk2 = if ($t2.PSObject.Properties['Skip']) { $t2.Skip } else { @() }
            Draw-Wire $_.Graphics $r2 $t2.Cols $t2.Rows $null $false (Get-AlignFor $mm $t2) $ro2 $sk2
        })

        $pick = {
          try {
            $t3 = if ($this.Tag) { $this.Tag } else { $this.Parent.Tag }
            $script:Selection[$script:SelMon.Device] = $t3
            Write-Config
            foreach ($c in $srcPanel.Controls) {
                $c.BackColor = if ($c.Tag -and $c.Tag.Name -eq $t3.Name) { $script:PanelHi }
                               else { $script:Panel }
            }
            Build-AllSlots
            $preview.Invalidate()
            Build-Destinations
            Refresh-Info
          } catch { Add-Log "ERROR (source): $($_.Exception.Message) [line $($_.InvocationInfo.ScriptLineNumber)]" }
        }
        $card.Add_Click($pick); $lbl.Add_Click($pick); $wire.Add_Click($pick)

        # show which layout this monitor is already set to
        $chosen = $script:Selection[$script:SelMon.Device]
        if ($chosen -and $chosen.Name -eq $t.Name) { $card.BackColor = $script:PanelHi }

        $srcPanel.Controls.Add($card)
    }
}

function Update-Range($m, $lbl) {
    $ms = @($script:AllSlots | Where-Object { $_.Device -eq $m.Device })
    if ($ms.Count -eq 0) { $lbl.Text = 'no layout selected'; $lbl.ForeColor = [System.Drawing.Color]::FromArgb(120,170,200); return }
    $last = $m.Start + $ms.Count - 1
    $have = @($ms | Where-Object { $_.Deck }).Count
    if ($have -lt $ms.Count) {
        $lbl.Text = "decks $($m.Start)-$last   ($($ms.Count - $have) missing)"
        $lbl.ForeColor = [System.Drawing.Color]::FromArgb(230,170,60)
    } else {
        $lbl.Text = "decks $($m.Start)-$last"
        $lbl.ForeColor = [System.Drawing.Color]::FromArgb(120,170,200)
    }
}

function Build-Destinations {
    $monPanel.Controls.Clear()
    foreach ($m in $script:Monitors) {
        $card = New-Object System.Windows.Forms.Panel
        $card.Size = New-Object System.Drawing.Size(252, 174)
        $card.BackColor = $script:Panel
        $card.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
        $card.Tag = $m

        $l1 = New-Object System.Windows.Forms.Label
        $sel = $script:Selection[$m.Device]
        $l1.Text = $m.Name.ToUpper()
        $l1.Location = New-Object System.Drawing.Point(0, 0)
        $l1.Size = New-Object System.Drawing.Size(252, 34)
        $l1.TextAlign = 'MiddleCenter'
        $l1.Font = New-Object System.Drawing.Font('Segoe UI Black', 20, [System.Drawing.FontStyle]::Bold)
        $l1.BackColor = $script:Amber
        $l1.ForeColor = [System.Drawing.Color]::Black
        $card.Controls.Add($l1)

        $l2 = New-Object System.Windows.Forms.Label
        $lm = New-Object System.Windows.Forms.Label
        $lm.Text = if ($m.Model) { $m.Model.ToUpper() } else { 'DISPLAY' }
        $lm.Location = New-Object System.Drawing.Point(0, 34)
        $lm.Size = New-Object System.Drawing.Size(252, 22)
        $lm.TextAlign = 'MiddleCenter'
        $lm.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
        $lm.BackColor = $script:Amber
        $lm.ForeColor = [System.Drawing.Color]::Black
        $card.Controls.Add($lm)

        $l2.Text = "$($m.W) x $($m.H)"
        $l2.Location = New-Object System.Drawing.Point(0, 56)
        $l2.Size = New-Object System.Drawing.Size(252, 30)
        $l2.Font = New-Object System.Drawing.Font('Segoe UI Black', 13, [System.Drawing.FontStyle]::Bold)
        $l2.TextAlign = 'MiddleCenter'
        $l2.BackColor = $script:Amber
        $l2.ForeColor = [System.Drawing.Color]::Black
        $card.Controls.Add($l2)

        $l3 = New-Object System.Windows.Forms.Label
        $l3.Text = 'First deck'
        $l3.Location = New-Object System.Drawing.Point(10, 94)
        $l3.Size = New-Object System.Drawing.Size(64, 20)
        $l3.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 155)
        $card.Controls.Add($l3)

        $l5 = New-Object System.Windows.Forms.Label
        $l5.Text = 'Toggle'
        $l5.Location = New-Object System.Drawing.Point(10, 124)
        $l5.Size = New-Object System.Drawing.Size(50, 20)
        $l5.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 155)
        $card.Controls.Add($l5)

        $tcb = New-Object System.Windows.Forms.ComboBox
        $tcb.Location = New-Object System.Drawing.Point(62, 122)
        $tcb.Size = New-Object System.Drawing.Size(112, 22)
        $tcb.DropDownStyle = 'DropDownList'
        [void]$tcb.Items.Add('none')
        1..12 | ForEach-Object { [void]$tcb.Items.Add("Ctrl+Alt+F$_") }
        $tcb.SelectedItem = if ($m.Toggle -gt 0) { "Ctrl+Alt+F$($m.Toggle)" } else { 'none' }
        $tcb.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 26)
        $tcb.ForeColor = [System.Drawing.Color]::Gainsboro
        $tcb.Tag = $m
        $tcb.Add_SelectedIndexChanged({
            $v = [string]$this.SelectedItem
            $this.Tag.Toggle = if ($v -match 'F(\d+)$') { [int]$Matches[1] } else { 0 }
            Write-Config
        })
        $card.Controls.Add($tcb)

        $tog = New-Object System.Windows.Forms.Button
        $tog.Text = 'Toggle'
        $tog.Location = New-Object System.Drawing.Point(178, 121)
        $tog.Size = New-Object System.Drawing.Size(64, 24)
        $tog.FlatStyle = 'Flat'
        $tog.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 58)
        $tog.ForeColor = [System.Drawing.Color]::Gainsboro
        $tog.Enabled = ($m.Toggle -gt 0)
        $tog.Tag = $m
        $tog.Add_Click({
            $k = $this.Tag.Toggle
            if ($k -lt 1) { return }
            if (-not (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) {
                Add-Log 'Stream Deck is not running - nothing to toggle.'
                return
            }
            # send the monitor's own combo rather than writing the registry:
            # Stream Deck picks it up live, with no close-write-relaunch cycle
            [System.Windows.Forms.SendKeys]::SendWait("^%{F$k}")
            Add-Log "Sent Ctrl+Alt+F$k to $($this.Tag.Name)"
        })
        $card.Controls.Add($tog)

        $range = New-Object System.Windows.Forms.Label
        $ms = @($script:AllSlots | Where-Object { $_.Device -eq $m.Device })
        $bg = New-Object System.Windows.Forms.Button
        $bg.Text = 'Wallpaper'
        $bg.Location = New-Object System.Drawing.Point(160, 148)
        $bg.Size = New-Object System.Drawing.Size(82, 22)
        $bg.FlatStyle = 'Flat'
        $bg.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 58)
        $bg.ForeColor = [System.Drawing.Color]::Gainsboro
        $bg.Tag = $m
        $bg.Add_Click({
          try {
            $dlg = New-Object System.Windows.Forms.OpenFileDialog
            $dlg.Filter = 'Images|*.jpg;*.jpeg;*.png;*.bmp'
            $dlg.Title = "Background for $($this.Tag.Name)"
            if ($dlg.ShowDialog() -ne 'OK') { return }
            if (Set-MonitorWallpaper $this.Tag $dlg.FileName) {
                Add-Log "$($this.Tag.Name): background set"
            } else {
                Add-Log "$($this.Tag.Name): could not match monitor for wallpaper"
            }
          } catch { Add-Log "ERROR (wallpaper): $($_.Exception.Message)" }
        })
        $card.Controls.Add($bg)

        $range.Location = New-Object System.Drawing.Point(10, 150)
        $range.Size = New-Object System.Drawing.Size(146, 18)
        $range.ForeColor = [System.Drawing.Color]::FromArgb(210, 120, 130)
        $card.Controls.Add($range)

        $nud = New-Object System.Windows.Forms.NumericUpDown
        $nud.Location = New-Object System.Drawing.Point(76, 92)
        $nud.Size = New-Object System.Drawing.Size(52, 22)
        $nud.Minimum = 1
        $nud.Maximum = 200
        $nud.Value = $m.Start
        $nud.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 26)
        $nud.ForeColor = [System.Drawing.Color]::Gainsboro
        $nud.Tag = @{ Mon = $m; Range = $range }
        $nud.Add_ValueChanged({
          try {
            $this.Tag.Mon.Start = [int]$this.Value
            Write-Config
            Build-AllSlots
            $preview.Invalidate()
            Update-Range $this.Tag.Mon $this.Tag.Range
            Refresh-Info
          } catch { Add-Log "ERROR (first deck): $($_.Exception.Message) [line $($_.InvocationInfo.ScriptLineNumber)]" }
        })
        # typing into a NumericUpDown does not raise ValueChanged until the
        # control is committed, so force it on leave and on Enter
        $nud.Add_Leave({
          try {
            $this.Tag.Mon.Start = [int]$this.Value
            Write-Config
            Build-AllSlots
            $preview.Invalidate()
            Update-Range $this.Tag.Mon $this.Tag.Range
            Refresh-Info
          } catch { }
        })
        $nud.Add_KeyUp({
            if ($_.KeyCode -eq 'Return') { $this.Parent.Focus() | Out-Null }
        })
        $card.Controls.Add($nud)

        $lk = New-Object System.Windows.Forms.Label
        $lk.Text = 'Key*'
        $lk.Location = New-Object System.Drawing.Point(140, 72)
        $lk.Size = New-Object System.Drawing.Size(30, 20)
        $lk.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 155)
        $card.Controls.Add($lk)

        $nudK = New-Object System.Windows.Forms.NumericUpDown
        $nudK.Location = New-Object System.Drawing.Point(172, 70)
        $nudK.Size = New-Object System.Drawing.Size(52, 22)
        $nudK.Minimum = 0
        $nudK.Maximum = 400
        $nudK.Value = $m.KeyOverride
        $nudK.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 26)
        $nudK.ForeColor = [System.Drawing.Color]::Gainsboro
        $nudK.Tag = @{ Mon = $m; Range = $range }
        $commitK = {
          try {
            $this.Tag.Mon.KeyOverride = [int]$this.Value
            Write-Config
            Build-AllSlots
            $preview.Invalidate()
            Update-Range $this.Tag.Mon $this.Tag.Range
            Refresh-Info
          } catch { }
        }
        $nudK.Add_ValueChanged($commitK)
        $nudK.Add_Leave($commitK)
        $card.Controls.Add($nudK)

        $l4 = New-Object System.Windows.Forms.Label
        $l4.Text = 'Slack'
        $l4.Location = New-Object System.Drawing.Point(140, 94)
        $l4.Size = New-Object System.Drawing.Size(40, 20)
        $l4.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 155)
        $card.Controls.Add($l4)

        $cmb = New-Object System.Windows.Forms.ComboBox
        $cmb.Location = New-Object System.Drawing.Point(180, 92)
        $cmb.Size = New-Object System.Drawing.Size(62, 22)
        $cmb.DropDownStyle = 'DropDownList'
        [void]$cmb.Items.AddRange(@('Left','Center','Right'))
        $cmb.SelectedItem = $m.Align
        $cmb.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 26)
        $cmb.ForeColor = [System.Drawing.Color]::Gainsboro
        $cmb.Tag = $m
        $cmb.Add_SelectedIndexChanged({
          try {
            $this.Tag.Align = [string]$this.SelectedItem
            Write-Config
            Build-AllSlots
            $preview.Invalidate()
            Refresh-Info
          } catch { Add-Log "ERROR (slack): $($_.Exception.Message) [line $($_.InvocationInfo.ScriptLineNumber)]" }
        })
        $card.Controls.Add($cmb)

        Update-Range $m $range

        $pick = {
          try {
            $mm = if ($this.Tag) { $this.Tag } else { $this.Parent.Tag }
            $script:SelMon = $mm
            foreach ($c in $monPanel.Controls) {
                $c.BackColor = if ($c.Tag -and $c.Tag.Device -eq $mm.Device) { $script:PanelHi }
                               else { $script:Panel }
            }
            Build-Sources
            Build-AllSlots
            $preview.Invalidate()
            Refresh-Info
          } catch { Add-Log "ERROR (destination): $($_.Exception.Message) [line $($_.InvocationInfo.ScriptLineNumber)]" }
        }
        $card.Add_Click($pick); $l1.Add_Click($pick); $lm.Add_Click($pick)
        $l2.Add_Click($pick); $range.Add_Click($pick)
        $l3.Add_Click($pick); $l4.Add_Click($pick); $l5.Add_Click($pick)

        if ($script:SelMon -and $script:SelMon.Device -eq $m.Device) {
            $card.BackColor = $script:PanelHi
        }

        $monPanel.Controls.Add($card)
    }
}

# ---------------------------------------------------------------- take
function Invoke-Write([hashtable]$plan, [string]$label) {
    if ($plan.Count -eq 0) { Add-Log 'Nothing to do.'; return }
    $tmp = Join-Path $env:TEMP ('sdplan-{0}.json' -f (Get-Date -Format 'HHmmssfff'))
    ($plan | ConvertTo-Json -Depth 5) | Set-Content $tmp -Encoding UTF8

    Add-Log $label
    $pre = Invoke-Engine ('-ApplyPlan "{0}" -WhatIf' -f $tmp)
    Add-Log $pre.Out.TrimEnd()
    if ($pre.Err) { Add-Log $pre.Err.TrimEnd(); Remove-Item $tmp -EA SilentlyContinue; return }
    if ($pre.Out -match 'Nothing to do') { Remove-Item $tmp -EA SilentlyContinue; return }

    if (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue) {
        Add-Log 'Closing Stream Deck...'
        # taskkill writes to stderr when it is refused, which would otherwise be
        # fatal here, so ask politely first and fall back to Stop-Process
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            foreach ($pr in @(Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) {
                try { [void]$pr.CloseMainWindow() } catch { }
            }
            $gone = $false
            for ($i = 0; $i -lt 32; $i++) {
                Start-Sleep -Milliseconds 250
                if (-not (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) { $gone = $true; break }
            }
            if (-not $gone) {
                Add-Log 'Did not close on request - forcing.'
                foreach ($pr in @(Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) {
                    try { Stop-Process -Id $pr.Id -Force -ErrorAction SilentlyContinue } catch { }
                }
                for ($i = 0; $i -lt 24; $i++) {
                    Start-Sleep -Milliseconds 250
                    if (-not (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) { $gone = $true; break }
                }
            }
            if (-not $gone) {
                Add-Log 'Could not close Stream Deck - close it from the tray, then press TAKE again.'
                $ErrorActionPreference = $old
                return
            }
        } finally { $ErrorActionPreference = $old }
        Start-Sleep -Milliseconds 750
    }

    $r = Invoke-Engine ('-ApplyPlan "{0}"' -f $tmp)
    Add-Log $r.Out.TrimEnd()
    if ($r.Err) { Add-Log $r.Err.TrimEnd() }
    if ($StreamDeckExe) { Add-Log 'Launching Stream Deck...'; Start-Process $StreamDeckExe | Out-Null }
    Remove-Item $tmp -EA SilentlyContinue
    Start-Sleep -Seconds 3
    $script:Decks = @(Get-Decks)
    Build-AllSlots
    $preview.Invalidate()
    Refresh-Info
}

$btnTake.Add_Click({
    # move focus off any field being typed into so its value commits
    $btnTake.Focus() | Out-Null
    [System.Windows.Forms.Application]::DoEvents()
    if (-not $script:AllSlots) { return }
    $plan = @{}
    foreach ($s in $script:AllSlots) {
        if (-not $s.Deck) { continue }
        $mon = $script:Monitors | Where-Object { $_.Device -eq $s.Device } | Select-Object -First 1
        $e = @{ posX = $s.X; posY = $s.Y; keySize = $s.KeySize; visible = 'true' }
        # the toggle follows the monitor, so groups always match the current
        # layout instead of going stale when start decks or templates change
        if ($mon) { $e['shortcut'] = Get-ShortcutValue $mon.Toggle }
        $plan[$s.Deck] = $e
    }
    # anything this layout does not use gets hidden, so nothing is left
    # stranded at coordinates from a previous take
    foreach ($u in $script:Unused) { $plan[$u.Name] = @{ visible = 'false'; shortcut = '0,33554431,-1' } }
    if ($plan.Count -eq 0) { Add-Log 'No decks assigned.'; return }

    $tmp = Join-Path $env:TEMP ('sdplan-{0}.json' -f (Get-Date -Format 'HHmmss'))
    ($plan | ConvertTo-Json -Depth 5) | Set-Content $tmp -Encoding UTF8

    $mons = @($script:Monitors | Where-Object { $script:Selection[$_.Device] }) |
            ForEach-Object { "$($_.Name) $($script:Selection[$_.Device].Name)" }
    Add-Log ("--- TAKE  {0}  ({1} decks, {2} hidden)" -f ($mons -join ' | '), ($plan.Count - $script:Unused.Count), $script:Unused.Count)

    $pre = Invoke-Engine ('-ApplyPlan "{0}" -WhatIf' -f $tmp)
    Add-Log $pre.Out.TrimEnd()
    if ($pre.Err) { Add-Log $pre.Err.TrimEnd(); return }
    if ($pre.Out -match 'Nothing to do') { return }

    if (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue) {
        Add-Log 'Closing Stream Deck...'
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            foreach ($pr in @(Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) {
                try { [void]$pr.CloseMainWindow() } catch { }
            }
            $gone = $false
            for ($i = 0; $i -lt 32; $i++) {
                Start-Sleep -Milliseconds 250
                if (-not (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) { $gone = $true; break }
            }
            if (-not $gone) {
                Add-Log 'Did not close on request - forcing.'
                foreach ($pr in @(Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) {
                    try { Stop-Process -Id $pr.Id -Force -ErrorAction SilentlyContinue } catch { }
                }
                for ($i = 0; $i -lt 24; $i++) {
                    Start-Sleep -Milliseconds 250
                    if (-not (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) { $gone = $true; break }
                }
            }
            if (-not $gone) {
                Add-Log 'Could not close Stream Deck - close it from the tray, then press TAKE again.'
                $ErrorActionPreference = $old
                return
            }
        } finally { $ErrorActionPreference = $old }
        Start-Sleep -Milliseconds 750
    }

    $r = Invoke-Engine ('-ApplyPlan "{0}"' -f $tmp)
    Add-Log $r.Out.TrimEnd()
    if ($r.Err) { Add-Log $r.Err.TrimEnd() }

    if ($StreamDeckExe) { Add-Log 'Launching Stream Deck...'; Start-Process $StreamDeckExe | Out-Null }
    Remove-Item $tmp -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    $script:Decks = @(Get-Decks)
    Build-AllSlots
    $preview.Invalidate()
    Refresh-Info
})

$btnRefresh.Add_Click({
    $script:Decks = @(Get-Decks)
    if (Measure-DeckScale) { Add-Log ("Measured deck scale: {0:N2} x {1:N2}" -f $script:PxW, $script:PxH) }
    Build-AllSlots
    Build-Destinations
    $preview.Invalidate()
    Refresh-Info
    Add-Log "Rescanned: $($script:Decks.Count) virtual deck(s)"
    $nudHide.Value = [math]::Min($script:Decks.Count, $nudHide.Maximum)
})

$btnAllOff.Add_Click({
    if (-not (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue)) {
        Add-Log 'Stream Deck is not running - nothing to toggle.'
        return
    }
    $keys = @($script:Monitors | Where-Object { $_.Toggle -gt 0 } | ForEach-Object { $_.Toggle } | Sort-Object -Unique)
    if ($keys.Count -eq 0) { Add-Log 'No toggle keys assigned.'; return }
    foreach ($k in $keys) {
        [System.Windows.Forms.SendKeys]::SendWait("^%{F$k}")
        Start-Sleep -Milliseconds 120
    }
    Add-Log ("Toggled " + ($keys | ForEach-Object { "Ctrl+Alt+F$_" }) -join ', ')
})

$btnHide.Add_Click({
    $cut = [int]$nudHide.Value
    $plan = @{}
    foreach ($d in $script:Decks) {
        if ($d.Name -match '(\d+)$' -and [int]$Matches[1] -gt $cut) {
            $plan[$d.Name] = @{ visible = 'false'; shortcut = '0,33554431,-1' }
        }
    }
    Invoke-Write $plan "--- HIDE decks above $cut  ($($plan.Count) deck(s))"
})

$btnSetup.Add_Click({
  try {
    $r = Show-DeckSetupPanel -Owner $form -DeckEngine $Engine `
            -ProfileEngine (Join-Path $PSScriptRoot 'SDProfiles.ps1') `
            -KitsDir (Join-Path $PSScriptRoot 'Kits') `
            -ConfigFile (Join-Path $PSScriptRoot 'SDSetupConfig.json')
    if ($r.Changed) { Add-Log 'Deck setup changed decks - rescanning.'; $btnRefresh.PerformClick() }
  } catch { Add-Log "ERROR (deck setup): $($_.Exception.Message)" }
})

# ---------------------------------------------------------------- start
$script:Monitors = @(Get-Monitors)
$script:Decks    = @(Get-Decks)
Add-Log "Engine: $Engine"
if (-not $script:SetupReady) { Add-Log "Deck Setup unavailable: $($script:SetupError)" }
Add-Log "$($script:Monitors.Count) monitor(s), $($script:Decks.Count) virtual deck(s)"
foreach ($m in $script:Monitors) {
    if ($m.SavedLayout) {
        $t = Get-Templates $m | Where-Object { $_.Name -eq $m.SavedLayout } | Select-Object -First 1
        if ($t) { $script:Selection[$m.Device] = $t }
    }
}
Add-Log ("Deck scale in use: {0:N2} x {1:N2} px per key size" -f $script:PxW, $script:PxH)
Build-Destinations
Build-AllSlots
Refresh-Info
$nudHide.Value = [math]::Min($script:Decks.Count, $nudHide.Maximum)

[void]$form.ShowDialog()
