<#
    SDDeck.ps1  v5  - MitchAI Virtual Deck Layout Manager
    Reads and rewrites the full UiSDConfiguration for Virtual Stream Deck windows.

    Value : HKEY_CURRENT_USER\Software\Elgato Systems GmbH\StreamDeck  ->  Devices (REG_BINARY)
    Format: UTF-16LE QString = "@Variant(" + QDataStream payload + ")"
            Each QDataStream byte is stored as one UTF-16 char (low byte = data, high byte = 0).
            QDataStream is big-endian, 4-byte length prefixes, NO isNull byte.
            Per-deck settings live in a JSON string under the UiSDConfiguration key,
            so an edit touches exactly one 4-byte length prefix - nothing cascades.
            Each character added or removed moves the blob by 4 registry bytes.

    Multi-deck edits are applied highest-offset-first so earlier offsets stay valid.

    Fields:
      keySize  posX/posY  visible  opacity  posLocked  hideEmptyKeys  backgroundColor

    Usage - inspect:
      .\SDDeck.ps1 -List
      .\SDDeck.ps1 -Detail
      .\SDDeck.ps1 -Detail -Device "Virtual Stream Deck 4"
      .\SDDeck.ps1 -Raw -Device "Virtual Stream Deck 4"

    Usage - edit:
      .\SDDeck.ps1 -Device "Virtual Stream Deck 4" -KeySize 95
      .\SDDeck.ps1 -Device "Virtual Stream Deck 1?" -Visible false -WhatIf
      .\SDDeck.ps1 -Device "Virtual Stream Deck 4" -PosX -2048 -PosY 1082
      .\SDDeck.ps1 -All -Opacity 0.85 -WhatIf

    Usage - presets (capture every field, not just size):
      .\SDDeck.ps1 -SavePreset "Game Day"
      .\SDDeck.ps1 -ListPresets
      .\SDDeck.ps1 -ShowPreset "Game Day"
      .\SDDeck.ps1 -ApplyPreset "Game Day" -WhatIf
      .\SDDeck.ps1 -DeletePreset "Game Day"

    Usage - safety:
      .\SDDeck.ps1 -ListBackups
      .\SDDeck.ps1 -Restore "C:\MitchAI-Backups\StreamDeck-Devices-20260913-052732.reg"

    Stream Deck must be quit from the system tray before any write.
#>

[CmdletBinding()]
param(
    [switch]   $List,
    [switch]   $Detail,
    [switch]   $Raw,
    [string[]] $Device,
    [switch]   $All,

    [int]      $KeySize,
    [int]      $PosX = [int]::MinValue,
    [int]      $PosY = [int]::MinValue,
    [string]   $Visible,
    [string]   $PosLocked,
    [string]   $HideEmptyKeys,
    [double]   $Opacity = -1,
    [int64]    $BackgroundColor = -1,
    [string]   $Shortcut,
    [string]   $Profile,
    [switch]   $ListProfiles,

    [switch]   $WhatIf,
    [switch]   $DebugJson,

    [string]   $SavePreset,
    [string]   $ApplyPreset,
    [string]   $ShowPreset,
    [string]   $DeletePreset,
    [switch]   $ListPresets,

    [string]   $Restore,
    [string]   $ApplyPlan,
    [switch]   $Screens,
    [switch]   $ListBackups,
    [string]   $BackupPath = 'C:\MitchAI-Backups',
    [string]   $PresetFile = 'C:\MitchAI\VirtualDeck\SDPresets.json',
    [switch]   $NoBackup
)

$ErrorActionPreference = 'Stop'
$RegPath  = 'HKCU:\Software\Elgato Systems GmbH\StreamDeck'
$RegPathX = 'HKEY_CURRENT_USER\Software\Elgato Systems GmbH\StreamDeck'

# ================================================================ binary helpers
function Get-BE32([byte[]]$b, [int]$p) {
    return ([int]$b[$p] -shl 24) -bor ([int]$b[$p+1] -shl 16) -bor ([int]$b[$p+2] -shl 8) -bor [int]$b[$p+3]
}
function Set-BE32([int]$v) {
    return [byte[]]@( (($v -shr 24) -band 0xFF), (($v -shr 16) -band 0xFF), (($v -shr 8) -band 0xFF), ($v -band 0xFF) )
}
function Find-All([byte[]]$hay, [byte[]]$needle) {
    $hits = New-Object System.Collections.ArrayList
    $last = $hay.Length - $needle.Length
    for ($i = 0; $i -le $last; $i++) {
        $ok = $true
        for ($j = 0; $j -lt $needle.Length; $j++) {
            if ($hay[$i+$j] -ne $needle[$j]) { $ok = $false; break }
        }
        if ($ok) { [void]$hits.Add($i) }
    }
    return $hits
}
function New-QKey([string]$name) {
    $t = [System.Text.Encoding]::BigEndianUnicode.GetBytes($name)
    return (Set-BE32 $t.Length) + $t
}
function Expand-Blob([byte[]]$rawBytes) {
    if ($rawBytes.Length % 2) { throw "Devices length $($rawBytes.Length) is odd - not a UTF-16 QString." }
    $chars = New-Object byte[] ($rawBytes.Length / 2)
    for ($i = 0; $i -lt $chars.Length; $i++) {
        if ($rawBytes[$i*2+1] -ne 0) { throw "Non-zero high byte at char $i - unexpected encoding." }
        $chars[$i] = $rawBytes[$i*2]
    }
    if ([System.Text.Encoding]::ASCII.GetString($chars[0..8]) -ne '@Variant(') { throw "Missing @Variant( prefix." }
    if ($chars[$chars.Length-1] -ne 0x29) { throw "Missing closing paren." }
    return ,$chars[9..($chars.Length-2)]
}
function Compress-Blob([byte[]]$d) {
    $wrapped = [System.Text.Encoding]::ASCII.GetBytes('@Variant(') + $d + [byte]0x29
    $out = New-Object byte[] ($wrapped.Length * 2)
    for ($i = 0; $i -lt $wrapped.Length; $i++) { $out[$i*2] = $wrapped[$i] }
    return ,$out
}
function Get-Decks([byte[]]$d) {
    $kUi   = New-QKey 'UiSDConfiguration'
    $kName = New-QKey 'DeviceName'
    $kProf = New-QKey 'ESDProfilesInfo'
    $uiHits   = Find-All $d $kUi
    $nameHits = Find-All $d $kName
    $profHits = Find-All $d $kProf
    $decks = @()
    foreach ($h in $uiHits) {
        $p = $h + $kUi.Length
        if ((Get-BE32 $d $p) -ne 10) { throw "UiSDConfiguration at $h is not a QString." }
        $lenOff = $p + 4
        $len    = Get-BE32 $d $lenOff
        if ($len -lt 0 -or ($lenOff + 4 + $len) -gt $d.Length) { throw "Bad string length $len at $lenOff." }
        $json = [System.Text.Encoding]::BigEndianUnicode.GetString($d, $lenOff + 4, $len)
        $nm = '(unknown)'
        foreach ($n in $nameHits) {
            if ($n -lt $h) {
                $q = $n + $kName.Length
                if ((Get-BE32 $d $q) -eq 10) {
                    $nl = Get-BE32 $d ($q + 4)
                    $nm = [System.Text.Encoding]::BigEndianUnicode.GetString($d, $q + 8, $nl)
                }
            } else { break }
        }
        $ks = $null
        if ($json -match '"keySize"\s*:\s*(\d+)') { $ks = [int]$Matches[1] }

        # ESDProfilesInfo is a nested QVariantMap, not a JSON string:
        #   u32 type=8 | u32 count | { u32 keylen, UTF-16BE key, QVariant value }
        # The value we want is a QString with its own 4-byte length prefix,
        # so editing it stays local - only that prefix moves.
        $pOff = -1; $pLen = 0; $pGuid = ''
        foreach ($ph in $profHits) {
            if ($ph -ge $h) { break }
            $q = $ph + $kProf.Length
            if ((Get-BE32 $d $q) -ne 8) { continue }
            $cnt = Get-BE32 $d ($q + 4)
            $cur = $q + 8
            for ($e = 0; $e -lt $cnt; $e++) {
                $klen = Get-BE32 $d $cur
                $key  = [System.Text.Encoding]::BigEndianUnicode.GetString($d, $cur + 4, $klen)
                $cur += 4 + $klen
                $vt = Get-BE32 $d $cur
                $cur += 4
                if ($vt -eq 10) {
                    $vlen = Get-BE32 $d $cur
                    $val  = [System.Text.Encoding]::BigEndianUnicode.GetString($d, $cur + 4, $vlen)
                    if ($key -eq 'ESDProfilesPreferred') { $pOff = $cur; $pLen = $vlen; $pGuid = $val }
                    $cur += 4 + $vlen
                } elseif ($vt -eq 1) { $cur += 1 }
                elseif ($vt -eq 2)   { $cur += 4 }
                else { break }
            }
        }

        $decks += [pscustomobject]@{
            Name = $nm; KeySize = $ks; LenOffset = $lenOff; Len = $len; Json = $json
            ProfOffset = $pOff; ProfLen = $pLen; Profile = $pGuid
        }
    }
    return $decks
}
function Set-DeckJson([byte[]]$d, [int]$lenOff, [int]$oldLen, [string]$json) {
    $nb  = [System.Text.Encoding]::BigEndianUnicode.GetBytes($json)
    $out = New-Object System.Collections.Generic.List[byte]
    $out.AddRange([byte[]]$d[0..($lenOff-1)])
    $out.AddRange([byte[]](Set-BE32 $nb.Length))
    $out.AddRange([byte[]]$nb)
    $tail = $lenOff + 4 + $oldLen
    if ($tail -lt $d.Length) { $out.AddRange([byte[]]$d[$tail..($d.Length-1)]) }
    return ,$out.ToArray()
}

# ================================================================ JSON field edits
# Targeted regex per field so everything else stays byte-for-byte identical.
function Edit-Json([string]$json, [hashtable]$edits) {
    foreach ($f in $edits.Keys) {
        $v = $edits[$f]
        switch ($f) {
            'keySize'         { $pat = '("keySize"\s*:\s*)\d+';                       $rep = '${1}' + $v }
            'backgroundColor' { $pat = '("backgroundColor"\s*:\s*)\d+';               $rep = '${1}' + $v }
            'opacity'         { $pat = '("opacity"\s*:\s*)[0-9.eE+-]+';               $rep = '${1}' + $v }
            'visible'         { $pat = '("visible"\s*:\s*)(true|false)';              $rep = '${1}' + $v }
            'posLocked'       { $pat = '("posLocked"\s*:\s*)(true|false)';            $rep = '${1}' + $v }
            'hideEmptyKeys'   { $pat = '("hideEmptyKeys"\s*:\s*)(true|false)';        $rep = '${1}' + $v }
            'posX'            { $pat = '("pos"\s*:\s*\{\s*"x"\s*:\s*)-?\d+';          $rep = '${1}' + $v }
            'posY'            { $pat = '("pos"\s*:\s*\{\s*"x"\s*:\s*-?\d+\s*,\s*"y"\s*:\s*)-?\d+'; $rep = '${1}' + $v }
            'shortcut'        { $pat = '("shortcut"\s*:\s*\{\s*"mod"\s*:\s*)-?\d+(\s*,\s*"qtKey"\s*:\s*)-?\d+(\s*,\s*"vkey"\s*:\s*)-?\d+'
                                $parts = "$v" -split ','
                                $rep = '${1}' + $parts[0] + '${2}' + $parts[1] + '${3}' + $parts[2] }
            default           { throw "Unknown field '$f'." }
        }
        if ($json -notmatch $pat) { throw "Field '$f' not found in config - layout differs from expected." }
        $json = $json -replace $pat, $rep
    }
    return $json
}

$script:ProfilesRoot = Join-Path $env:APPDATA 'Elgato\StreamDeck\ProfilesV3'

# Profiles are bound to one device by UUID, so a name only resolves in the
# context of a specific deck.  Find the deck's device via its current profile.
function Get-ProfilesForDeck($deck) {
    if (-not (Test-Path $script:ProfilesRoot)) { return @() }
    if (-not $deck.Profile) { return @() }
    $curDir = Get-ChildItem $script:ProfilesRoot -Directory | Where-Object { $_.Name -like "$($deck.Profile)*" } | Select-Object -First 1
    if (-not $curDir) { return @() }
    $curMan = Join-Path $curDir.FullName 'manifest.json'
    if (-not (Test-Path $curMan)) { return @() }
    $devUuid = (Get-Content $curMan -Raw | ConvertFrom-Json).Device.UUID
    if (-not $devUuid) { return @() }

    $out = @()
    foreach ($dir in (Get-ChildItem $script:ProfilesRoot -Directory)) {
        $f = Join-Path $dir.FullName 'manifest.json'
        if (-not (Test-Path $f)) { continue }
        try { $m = Get-Content $f -Raw | ConvertFrom-Json } catch { continue }
        if (-not $m.Device) { continue }
        if ("$($m.Device.UUID)" -ne "$devUuid") { continue }
        $out += [pscustomobject]@{
            Guid = ($dir.Name -replace '\.sdProfile$','')
            Name = $m.Name
            App  = $m.AppIdentifier
        }
    }
    return $out
}

function Resolve-Profile($deck, [string]$want) {
    if ($want -match '^[0-9a-fA-F]{8}-') { return $want.ToLower() }
    $list = Get-ProfilesForDeck $deck
    $hit = @($list | Where-Object { $_.Name -eq $want })
    if ($hit.Count -eq 0) {
        $names = ($list | ForEach-Object { $_.Name }) -join ', '
        throw "No profile named '$want' on $($deck.Name). Available: $names"
    }
    if ($hit.Count -gt 1) { throw "'$want' matched $($hit.Count) profiles on $($deck.Name)." }
    return $hit[0].Guid.ToLower()
}

function Get-Edits {
    $e = @{}
    if ($PSBoundParameters.ContainsKey('KeySize')) {
        if ($KeySize -lt 20 -or $KeySize -gt 400) { throw "KeySize $KeySize outside range 20-400." }
        $e['keySize'] = $KeySize
    }
    if ($PosX -ne [int]::MinValue) { $e['posX'] = $PosX }
    if ($PosY -ne [int]::MinValue) { $e['posY'] = $PosY }
    if ($Opacity -ge 0) {
        if ($Opacity -gt 1) { throw "Opacity must be 0.0-1.0." }
        $e['opacity'] = $Opacity.ToString([System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($BackgroundColor -ge 0) { $e['backgroundColor'] = $BackgroundColor }
    if ($Shortcut) {
        # Qt: F1 = 0x01000030 = 16777264, consecutive to F24.  Windows VK: F1 = 112.
        # "no shortcut" sentinel as written by Stream Deck itself: qtKey 33554431, vkey -1.
        # mod is a bitmask - confirmed Ctrl+Alt = 6, so Alt = 2 and Ctrl = 4.
        if ($Shortcut -match '^(none|clear)$') {
            $e['shortcut'] = '0,33554431,-1'
        } else {
            $parts = $Shortcut -split '\+'
            $keyTok = $parts[-1].Trim()
            $mod = 0
            for ($i = 0; $i -lt $parts.Count - 1; $i++) {
                switch ($parts[$i].Trim().ToLower()) {
                    'shift' { $mod = $mod -bor 1 }
                    'alt'   { $mod = $mod -bor 2 }
                    'ctrl'    { $mod = $mod -bor 4 }
                    'control' { $mod = $mod -bor 4 }
                    'win'     { $mod = $mod -bor 8 }
                    default { throw "Unknown modifier '$($parts[$i])'. Use Shift, Alt, Ctrl or Win." }
                }
            }
            if ($keyTok -match '^[Ff](\d{1,2})$') {
                $n = [int]$Matches[1]
                if ($n -lt 1 -or $n -gt 24) { throw "Function key must be F1..F24." }
                $qt = 16777264 + ($n - 1)
                $vk = 111 + $n
            } elseif ($keyTok -match '^[A-Za-z]$') {
                $qt = [int][char]$keyTok.ToUpper()
                $vk = $qt
            } elseif ($keyTok -match '^\d$') {
                $qt = [int][char]$keyTok
                $vk = $qt
            } else {
                throw "-Shortcut key must be F1..F24, a letter, or a digit (got '$keyTok')."
            }
            $e['shortcut'] = "$mod,$qt,$vk"
        }
    }
    foreach ($pair in @(@('Visible','visible',$Visible), @('PosLocked','posLocked',$PosLocked), @('HideEmptyKeys','hideEmptyKeys',$HideEmptyKeys))) {
        if ($pair[2]) {
            $val = $pair[2].ToLower()
            if ($val -ne 'true' -and $val -ne 'false') { throw "-$($pair[0]) must be true or false." }
            $e[$pair[1]] = $val
        }
    }
    return $e
}

# ================================================================ preset store
function Read-Presets {
    if (-not (Test-Path $PresetFile)) { return @{} }
    $o = Get-Content $PresetFile -Raw | ConvertFrom-Json
    $h = @{}
    foreach ($p in $o.PSObject.Properties) {
        $decks = @{}
        foreach ($dp in $p.Value.decks.PSObject.Properties) { $decks[$dp.Name] = $dp.Value }
        $h[$p.Name] = @{ created = $p.Value.created; decks = $decks }
    }
    return $h
}
function Write-Presets([hashtable]$h) {
    $dir = Split-Path $PresetFile -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    ($h | ConvertTo-Json -Depth 8) | Set-Content $PresetFile -Encoding UTF8
}

# ================================================================ apply engine
# $plan = hashtable DeckName -> either a full JSON config string, or a hashtable of field edits
function Invoke-Plan([hashtable]$plan, [string]$label) {
    $rawBytes = (Get-ItemProperty -Path $RegPath -Name 'Devices').Devices
    $d        = Expand-Blob $rawBytes
    $decks    = @(Get-Decks $d)

    $patches = @()      # every string edit, from either field
    $todo    = @()      # per-deck summary for reporting
    $missing = @()

    foreach ($k in $plan.Keys) {
        $m = @($decks | Where-Object { $_.Name -eq $k })
        if ($m.Count -eq 0) { $missing += $k; continue }
        $cur = $m[0]
        $e = $plan[$k]

        # whole-config replacement (presets) or field edits
        if ($e -is [string]) {
            if ([string]$e -ne $cur.Json) {
                $patches += [pscustomobject]@{ Off = $cur.LenOffset; Len = $cur.Len; New = [string]$e; Deck = $cur.Name; Kind = 'ui' }
                $todo += [pscustomobject]@{ Deck = $cur; Note = 'config replaced' }
            }
            continue
        }

        $edits = [hashtable]$e
        $note = @()

        $prof = $null
        if ($edits.ContainsKey('profile')) {
            $prof = [string]$edits['profile']
            $edits = $edits.Clone()
            $edits.Remove('profile')
        }

        if ($edits.Count -gt 0) {
            $want = [string](Edit-Json $cur.Json $edits)
            if ($want -ne $cur.Json) {
                $patches += [pscustomobject]@{ Off = $cur.LenOffset; Len = $cur.Len; New = $want; Deck = $cur.Name; Kind = 'ui' }
                $ka = if ($cur.Json -match '"keySize"\s*:\s*(\d+)') { $Matches[1] } else { '?' }
                $kb = if ($want -match '"keySize"\s*:\s*(\d+)') { $Matches[1] } else { '?' }
                $note += if ($ka -ne $kb) { "keySize $ka -> $kb" } else { 'config updated' }
            }
        }

        if ($prof -and $cur.ProfOffset -ge 0 -and $prof -ne $cur.Profile) {
            $patches += [pscustomobject]@{ Off = $cur.ProfOffset; Len = $cur.ProfLen; New = $prof; Deck = $cur.Name; Kind = 'profile' }
            $note += "profile -> $($prof.Substring(0,8))"
        }

        if ($note.Count -gt 0) { $todo += [pscustomobject]@{ Deck = $cur; Note = ($note -join ', ') } }
    }

    if ($missing.Count -gt 0) {
        Write-Host ("Not present on this machine, skipped: {0}" -f ($missing -join ', ')) -ForegroundColor Yellow
    }
    Write-Host ("{0}: {1} deck(s) to change." -f $label, $todo.Count)
    foreach ($t in ($todo | Sort-Object { $_.Deck.Name })) {
        Write-Host ("  {0,-24} {1}" -f $t.Deck.Name, $t.Note)
    }
    if ($patches.Count -eq 0) { Write-Host 'Nothing to do.' -ForegroundColor Yellow; return }

    # highest offset first so earlier offsets stay valid
    $newD = $d
    foreach ($pt in ($patches | Sort-Object Off -Descending)) {
        $newD = Set-DeckJson $newD $pt.Off $pt.Len $pt.New
    }
    $newRaw = Compress-Blob $newD

    $check = $null
    try   { $check = @(Get-Decks (Expand-Blob $newRaw)) }
    catch { throw "Rebuilt blob failed to re-parse: $($_.Exception.Message). Nothing written." }
    if ($check.Count -ne $decks.Count) { throw "Deck count changed. Nothing written." }

    $wantUi = @{}; $wantProf = @{}
    foreach ($pt in $patches) {
        if ($pt.Kind -eq 'ui') { $wantUi[$pt.Deck] = $pt.New } else { $wantProf[$pt.Deck] = $pt.New }
    }
    foreach ($o in $decks) {
        $n = @($check | Where-Object { $_.Name -eq $o.Name })[0]
        if ($null -eq $n) { throw "Deck '$($o.Name)' vanished. Nothing written." }
        $expUi   = if ($wantUi.ContainsKey($o.Name))   { $wantUi[$o.Name] }   else { $o.Json }
        $expProf = if ($wantProf.ContainsKey($o.Name)) { $wantProf[$o.Name] } else { $o.Profile }
        if ($n.Json -ne $expUi)      { throw "Verify failed on '$($o.Name)' (config). Nothing written." }
        if ($n.Profile -ne $expProf) { throw "Verify failed on '$($o.Name)' (profile). Nothing written." }
    }

    Write-Host ("{0} bytes -> {1} bytes (delta {2})" -f $rawBytes.Length, $newRaw.Length, ($newRaw.Length - $rawBytes.Length))
    Write-Host "Verified: all $($check.Count) decks re-parse, no collateral changes." -ForegroundColor Green
    if ($WhatIf) { Write-Host 'WhatIf - nothing written.' -ForegroundColor Yellow; return }

    if (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue) {
        Write-Host 'Stream Deck is running. Quit it from the system tray first - it rewrites Devices on exit.' -ForegroundColor Red
        return
    }
    if (-not $NoBackup) {
        if (-not (Test-Path $BackupPath)) { New-Item -ItemType Directory -Path $BackupPath | Out-Null }
        $bak = Join-Path $BackupPath ("StreamDeck-Devices-{0}.reg" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
        reg export $RegPathX $bak /y | Out-Null
        Write-Host "Backup: $bak"
    }
    Set-ItemProperty -Path $RegPath -Name 'Devices' -Value $newRaw -Type Binary
    Write-Host "Written - $($todo.Count) deck(s) changed." -ForegroundColor Green
}

# ================================================================ selection
function Select-Decks($decks) {
    if ($All) { return @($decks) }
    $sel = @()
    foreach ($pat in $Device) {
        $m = @($decks | Where-Object { $_.Name -like $pat })
        if ($m.Count -eq 0) { throw "Nothing matched '$pat'. Run -List for exact names." }
        $sel += $m
    }
    return @($sel | Sort-Object Name -Unique)
}

# ================================================================ preset commands
if ($ListPresets) {
    $p = Read-Presets
    if ($p.Count -eq 0) { Write-Host "No presets in $PresetFile"; return }
    $p.Keys | Sort-Object | ForEach-Object {
        [pscustomobject]@{ Name = $_; Decks = $p[$_].decks.Count; Created = $p[$_].created }
    } | Format-Table -AutoSize
    Write-Host "File: $PresetFile"
    return
}
if ($ShowPreset) {
    $p = Read-Presets
    if (-not $p.ContainsKey($ShowPreset)) { throw "No preset named '$ShowPreset'." }
    $p[$ShowPreset].decks.Keys | Sort-Object | ForEach-Object {
        $v = $p[$ShowPreset].decks[$_]
        $ks = if ("$v" -match '"keySize"\s*:\s*(\d+)') { $Matches[1] } else { "$v" }
        $vis = if ("$v" -match '"visible"\s*:\s*(true|false)') { $Matches[1] } else { '' }
        $px = if ("$v" -match '"x"\s*:\s*(-?\d+)') { $Matches[1] } else { '' }
        $py = if ("$v" -match '"y"\s*:\s*(-?\d+)') { $Matches[1] } else { '' }
        [pscustomobject]@{ Name = $_; KeySize = $ks; Visible = $vis; X = $px; Y = $py }
    } | Format-Table -AutoSize
    return
}
if ($DeletePreset) {
    $p = Read-Presets
    if (-not $p.ContainsKey($DeletePreset)) { throw "No preset named '$DeletePreset'." }
    $p.Remove($DeletePreset)
    Write-Presets $p
    Write-Host "Deleted preset '$DeletePreset'." -ForegroundColor Green
    return
}
if ($SavePreset) {
    $rawBytes = (Get-ItemProperty -Path $RegPath -Name 'Devices').Devices
    $decks    = @(Get-Decks (Expand-Blob $rawBytes))
    $sel = if ($Device) { Select-Decks $decks } else { $decks }
    $map = @{}
    foreach ($s in $sel) { $map[$s.Name] = $s.Json }
    $p = Read-Presets
    $existed = $p.ContainsKey($SavePreset)
    $p[$SavePreset] = @{ created = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); decks = $map }
    Write-Presets $p
    Write-Host ("{0} preset '{1}' with {2} deck(s), full config." -f $(if ($existed) {'Updated'} else {'Saved'}), $SavePreset, $map.Count) -ForegroundColor Green
    Write-Host "File: $PresetFile"
    return
}
if ($ApplyPreset) {
    $p = Read-Presets
    if (-not $p.ContainsKey($ApplyPreset)) { throw "No preset named '$ApplyPreset'. Run -ListPresets." }
    $plan = @{}
    foreach ($k in $p[$ApplyPreset].decks.Keys) {
        $v = $p[$ApplyPreset].decks[$k]
        # legacy presets stored just an integer keySize
        if ("$v" -match '^\d+$') { $plan[$k] = @{ keySize = [int]"$v" } } else { $plan[$k] = [string]$v }
    }
    Invoke-Plan $plan "Preset '$ApplyPreset'"
    return
}

if ($ApplyPlan) {
    if (-not (Test-Path $ApplyPlan)) { throw "Plan file not found: $ApplyPlan" }
    $o = Get-Content $ApplyPlan -Raw | ConvertFrom-Json
    $plan = @{}
    foreach ($p in $o.PSObject.Properties) {
        $edits = @{}
        foreach ($f in $p.Value.PSObject.Properties) { $edits[$f.Name] = $f.Value }
        $plan[$p.Name] = $edits
    }
    Invoke-Plan $plan ("Plan ({0} deck(s))" -f $plan.Count)
    return
}

if ($Screens) {
    # Stream Deck records the monitor names it sees, with geometry, inside
    # MultiScreenConfiguration on every device record.  Read the first one.
    $rawBytes = (Get-ItemProperty -Path $RegPath -Name 'Devices').Devices
    $d = Expand-Blob $rawBytes
    $kMsc = New-QKey 'MultiScreenConfiguration'
    $hits = Find-All $d $kMsc
    if ($hits.Count -eq 0) { Write-Host 'No MultiScreenConfiguration found.'; return }
    $p = $hits[0] + $kMsc.Length
    if ((Get-BE32 $d $p) -ne 10) { throw 'MultiScreenConfiguration is not a QString.' }
    $len = Get-BE32 $d ($p + 4)
    $json = [System.Text.Encoding]::BigEndianUnicode.GetString($d, $p + 8, $len)
    $o = $json | ConvertFrom-Json
    $seen = @{}
    foreach ($entry in $o) {
        foreach ($sc in $entry.screens) {
            $key = "$($sc.geometry.topLeft.x),$($sc.geometry.topLeft.y)"
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            # pipe-delimited so output formatting cannot reshape it
            Write-Host ("SCREEN|{0}|{1}|{2}|{3}|{4}" -f $sc.name,
                $sc.geometry.topLeft.x, $sc.geometry.topLeft.y,
                ($sc.geometry.bottomRight.x - $sc.geometry.topLeft.x + 1),
                ($sc.geometry.bottomRight.y - $sc.geometry.topLeft.y + 1))
        }
    }
    return
}

if ($ListProfiles) {
    $rawBytes = (Get-ItemProperty -Path $RegPath -Name 'Devices').Devices
    $decks = @(Get-Decks (Expand-Blob $rawBytes))
    $sel = if ($Device) { Select-Decks $decks } else { @($decks[0]) }
    foreach ($dk in $sel) {
        Write-Host "$($dk.Name)  (current: $($dk.Profile))"
        foreach ($pr in (Get-ProfilesForDeck $dk)) {
            $mark = if ($pr.Guid -like "$($dk.Profile)*") { '*' } else { ' ' }
            Write-Host ("  {0} {1,-34} app='{2}'  {3}" -f $mark, $pr.Name, $pr.App, $pr.Guid.Substring(0,8))
        }
    }
    return
}

# ================================================================ backups
if ($ListBackups) {
    if (-not (Test-Path $BackupPath)) { Write-Host "No backups at $BackupPath"; return }
    Get-ChildItem -Path $BackupPath -Filter 'StreamDeck-Devices-*.reg' |
        Sort-Object LastWriteTime -Descending |
        Select-Object Name, Length, LastWriteTime | Format-Table -AutoSize
    return
}
if ($Restore) {
    if (-not (Test-Path $Restore)) { throw "Backup not found: $Restore" }
    if (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue) {
        Write-Host 'Stream Deck is running. Quit it from the system tray first.' -ForegroundColor Red
        return
    }
    reg import $Restore
    Write-Host "Restored from $Restore" -ForegroundColor Green
    return
}

# ================================================================ inspect
$rawBytes = (Get-ItemProperty -Path $RegPath -Name 'Devices').Devices
$decks    = @(Get-Decks (Expand-Blob $rawBytes))

if ($Raw) {
    foreach ($s in (Select-Decks $decks)) {
        Write-Host "$($s.Name):"
        Write-Host "  UiSDConfiguration: $($s.Json)"
        Write-Host "  Profile GUID     : $($s.Profile)"
        Write-Host "  ProfOffset=$($s.ProfOffset) ProfLen=$($s.ProfLen) Profile='$($s.Profile)'"
        Write-Host ''
    }
    return
}
if ($Detail) {
    $sel = if ($Device -or $All) { Select-Decks $decks } else { $decks }
    $sel | Sort-Object Name | ForEach-Object {
        $c = $_.Json | ConvertFrom-Json
        [pscustomobject]@{
            Name = $_.Name; KeySize = $c.keySize; Visible = $c.visible
            X = $c.pos.x; Y = $c.pos.y; Opacity = $c.opacity
            Locked = $c.posLocked; HideEmpty = $c.hideEmptyKeys
            QtKey = $c.shortcut.qtKey; VKey = $c.shortcut.vkey; Mod = $c.shortcut.mod
            Profile = $(if ($_.Profile) { $_.Profile.Substring(0,8) } else { '(none)' })
        }
    } | Format-Table -AutoSize | Out-String -Width 400 | Write-Host
    return
}

$edits = Get-Edits
if ($List -or ($edits.Count -eq 0 -and -not $Profile)) {
    $decks | Sort-Object Name | Format-Table Name, KeySize -AutoSize
    Write-Host ("{0} decks, {1} bytes" -f $decks.Count, $rawBytes.Length)
    return
}

$targets = Select-Decks $decks
$plan = @{}
foreach ($t in $targets) {
    $e = $edits.Clone()
    if ($Profile) { $e['profile'] = (Resolve-Profile $t $Profile) }
    $plan[$t.Name] = $e
}
Invoke-Plan $plan ("{0} deck(s) matched, {1} field(s)" -f $targets.Count, ($edits.Count + $(if ($Profile) { 1 } else { 0 })))
