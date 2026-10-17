<#
    SDProfiles.ps1  - MitchAI kit profile assignment for Virtual Stream Decks

    Copies a kit profile (.streamDeckProfile) onto chosen virtual decks the way
    Stream Deck's own import does: a fresh GUID for the profile and every page,
    every reference rewritten, the copy bound to the deck's device UUID.

    Modes:
      (default)  the deck opens on the kit profile - ESDProfilesPreferred swapped
      -AddOnly   the profile is added to the deck's dropdown, registry untouched

    A deck that already has this kit (same profile name, same device) is
    switched to the existing copy (default mode) or skipped (add-only).

    Registry work is delegated to SDDeck.ps1.  Before anything changes:
      reg export   -> <BackupPath>\StreamDeck-Devices-<ts>.reg
      folder list  -> <BackupPath>\StreamDeck-Assign-<ts>.json  (every folder added)

    Usage:
      .\SDProfiles.ps1 -Kit "D:\Kits\MitchAI OZ V1.47.streamDeckProfile" -All -WhatIf
      .\SDProfiles.ps1 -Kit "D:\Kits\3P Tag & Play V1.5.streamDeckProfile" -All -AddOnly
      .\SDProfiles.ps1 -Kit "D:\Kits\MitchAI OZ V1.47.streamDeckProfile" -Device "Virtual Stream Deck 1?"
      .\SDProfiles.ps1 -Kit "D:\Kits\MitchAI OZ V1.47.streamDeckProfile" -DeckNumbers "1,2,5-7"
      (-DeckNumbers is how the router panel passes a selection: powershell -File
       cannot pass a list of names)

    Undo: SDDeck.ps1 -Restore <the .reg>, then delete the folders listed in the
    StreamDeck-Assign json.

    Stream Deck must be quit from the system tray before any write.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $Kit,
    [string[]] $Device,
    [string]   $DeckNumbers,
    [switch]   $All,
    [switch]   $AddOnly,
    [switch]   $WhatIf,
    [string]   $BackupPath = 'C:\MitchAI-Backups',
    [string]   $Engine
)

$ErrorActionPreference = 'Stop'
$RegPathX = 'HKEY_CURRENT_USER\Software\Elgato Systems GmbH\StreamDeck'
$script:ProfilesRoot = Join-Path $env:APPDATA 'Elgato\StreamDeck\ProfilesV3'
$script:Utf8 = New-Object System.Text.UTF8Encoding $false
# top-level manifest inside the kit zip; 3P V1.5 uses backslash paths
$script:TopRx = '^Profiles[/\\]([^/\\]+)\.sdProfile[/\\]manifest\.json$'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

if (-not $Engine) {
    $Engine = @(
        (Join-Path $PSScriptRoot 'SDDeck.ps1'),
        'C:\MitchAI\VirtualDeck\SDDeck.ps1'
    ) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}
if (-not $Engine) { throw 'SDDeck.ps1 not found. Put it beside this script.' }

# ================================================================ decks + profiles
function Get-SurveyDecks {
    $list = @()
    foreach ($line in @(& $Engine -Survey)) {
        $f = "$line" -split '\|', 8
        if ($f.Count -lt 8 -or $f[0] -ne 'DECK') { continue }
        $list += [pscustomobject]@{
            Name = $f[1]; Num = [int]($f[1] -replace '\D', '')
            Profile = $f[5].ToLower(); DeviceUUID = $f[6]; ProfileName = $f[7]
        }
    }
    return $list
}

# Every profile folder's manifest, read once.  Keyed by lowercase GUID.
function Get-ProfileIndex {
    $idx = @{}
    if (-not (Test-Path $script:ProfilesRoot)) { return $idx }
    foreach ($dir in (Get-ChildItem $script:ProfilesRoot -Directory -Filter '*.sdProfile')) {
        $f = Join-Path $dir.FullName 'manifest.json'
        if (-not (Test-Path $f)) { continue }
        try { $m = Get-Content $f -Raw | ConvertFrom-Json } catch { continue }
        $id = ($dir.Name -replace '\.sdProfile$', '').ToLower()
        $idx[$id] = [pscustomobject]@{ Guid = $id; Name = $m.Name; DeviceUUID = "$($m.Device.UUID)" }
    }
    return $idx
}

# ================================================================ kit
function Read-KitInfo([string]$kitFile) {
    $z = [System.IO.Compression.ZipFile]::OpenRead($kitFile)
    try {
        $tops = @($z.Entries | Where-Object { $_.FullName -match $script:TopRx })
        if ($tops.Count -ne 1) { throw "Expected 1 top-level profile in the kit, found $($tops.Count)." }
        $r = New-Object System.IO.StreamReader($tops[0].Open())
        try { $m = $r.ReadToEnd() | ConvertFrom-Json } finally { $r.Close() }
        $null = $tops[0].FullName -match $script:TopRx
        return [pscustomobject]@{ Name = $m.Name; TopId = $Matches[1] }
    } finally { $z.Dispose() }
}

# Extracted by hand so backslash entry names become real folders, and so no
# entry can land outside $dest.
function Expand-Kit([string]$kitFile, [string]$dest) {
    $root = [System.IO.Path]::GetFullPath($dest).TrimEnd('\') + '\'
    $z = [System.IO.Compression.ZipFile]::OpenRead($kitFile)
    try {
        foreach ($e in $z.Entries) {
            $rel = ($e.FullName -replace '[/\\]+', '\').TrimStart('\')
            if (-not $rel) { continue }
            $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $rel))
            if (-not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw "Unsafe path in kit: $($e.FullName)" }
            if ($rel.EndsWith('\')) { [void][System.IO.Directory]::CreateDirectory($full); continue }
            [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($full))
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e, $full, $true)
        }
    } finally { $z.Dispose() }
}

# The import recipe: new GUID for the top folder and every page folder, every
# old ID rewritten in every .json (case kept - folders upper, references
# lower), page folders renamed, Device bound to this deck.
function New-ProfileCopy([string]$srcTop, [string]$workDir, [string]$deviceUuid) {
    New-Item -ItemType Directory -Force -Path $workDir | Out-Null
    Copy-Item -LiteralPath $srcTop -Destination $workDir -Recurse
    $top = Get-Item -LiteralPath (Join-Path $workDir (Split-Path $srcTop -Leaf))
    $oldTop = $top.Name -replace '\.sdProfile$', ''
    $pagesDir = Join-Path $top.FullName 'Profiles'
    $pageDirs = @(if (Test-Path -LiteralPath $pagesDir) { Get-ChildItem -LiteralPath $pagesDir -Directory })

    $script:map = @{}
    $script:map[$oldTop.ToLower()] = [guid]::NewGuid().ToString()
    foreach ($pd in $pageDirs) { $script:map[$pd.Name.ToLower()] = [guid]::NewGuid().ToString() }
    $newTop = $script:map[$oldTop.ToLower()].ToUpper()
    $pattern = ($script:map.Keys | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $eval = [System.Text.RegularExpressions.MatchEvaluator]{ param($hit)
        $new = $script:map[$hit.Value.ToLower()]
        if ($hit.Value -ceq $hit.Value.ToUpper()) { $new.ToUpper() } else { $new.ToLower() }
    }

    $refs = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $top.FullName -Recurse -File -Filter '*.json')) {
        $txt = [System.IO.File]::ReadAllText($f.FullName)
        $cnt = [regex]::Matches($txt, $pattern, 'IgnoreCase').Count
        if ($cnt -gt 0) {
            $txt = [regex]::Replace($txt, $pattern, $eval, 'IgnoreCase')
            [System.IO.File]::WriteAllText($f.FullName, $txt, $script:Utf8)
            $refs += $cnt
        }
    }
    foreach ($pd in $pageDirs) { Rename-Item -LiteralPath $pd.FullName -NewName $script:map[$pd.Name.ToLower()].ToUpper() }

    # targeted replace, not ConvertTo-Json: that truncates at depth 2 and reformats
    $topMf = Join-Path $top.FullName 'manifest.json'
    $txt = [System.IO.File]::ReadAllText($topMf)
    $devRx = '"Device"\s*:\s*\{[^}]*\}'
    $n = [regex]::Matches($txt, $devRx).Count
    if ($n -ne 1) { throw "Top manifest has $n Device blocks, expected 1." }
    $txt = [regex]::Replace($txt, $devRx, ('"Device":{"Model":"UI Stream Deck","UUID":"' + $deviceUuid + '"}'))
    [System.IO.File]::WriteAllText($topMf, $txt, $script:Utf8)

    return [pscustomobject]@{ NewId = $newTop; Path = $top.FullName; Pages = $pageDirs.Count; Refs = $refs; Pattern = $pattern }
}

# Returns a list of problems; empty means the copy is safe to install.
# Only the top manifest is parsed: it is the one file restructured, the rest
# only had same-length GUID swaps.
function Test-ProfileCopy($copy, [int]$srcPages, [string]$deviceUuid) {
    $problems = @()
    $left = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $copy.Path -Recurse -File -Filter '*.json')) {
        $left += [regex]::Matches([System.IO.File]::ReadAllText($f.FullName), $copy.Pattern, 'IgnoreCase').Count
    }
    if ($left -ne 0) { $problems += "$left old IDs left" }
    $pagesDir = Join-Path $copy.Path 'Profiles'
    $n = @(if (Test-Path -LiteralPath $pagesDir) { Get-ChildItem -LiteralPath $pagesDir -Directory }).Count
    if ($n -ne $srcPages) { $problems += "$n page folders, kit has $srcPages" }
    try {
        $m = [System.IO.File]::ReadAllText((Join-Path $copy.Path 'manifest.json')) | ConvertFrom-Json
        if ("$($m.Device.Model)" -ne 'UI Stream Deck' -or "$($m.Device.UUID)" -ne $deviceUuid) { $problems += 'Device not bound to this deck' }
    } catch { $problems += "top manifest does not parse: $($_.Exception.Message)" }
    if (Test-Path -LiteralPath (Join-Path $script:ProfilesRoot ($copy.NewId + '.sdProfile'))) { $problems += "ID $($copy.NewId) already exists" }
    return $problems
}

# ================================================================ plan
if (-not (Test-Path -LiteralPath $Kit)) { throw "Kit file not found: $Kit" }
if (-not $All -and -not $Device -and -not $DeckNumbers) { throw 'Use -All, -Device "Virtual Stream Deck N" or -DeckNumbers "1,2,5-7".' }
$kitInfo = Read-KitInfo $Kit
$decks = @(Get-SurveyDecks)

$targets = @()
if ($All) { $targets = $decks }
elseif ($DeckNumbers) {
    $nums = @()
    foreach ($part in ($DeckNumbers -split ',')) {
        $part = $part.Trim()
        if (-not $part) { continue }
        if ($part -match '^(\d+)-(\d+)$') { $nums += [int]$Matches[1]..[int]$Matches[2] }
        elseif ($part -match '^\d+$') { $nums += [int]$part }
        else { throw "Bad -DeckNumbers part: '$part'" }
    }
    foreach ($n in @($nums | Sort-Object -Unique)) {
        $hit = @($decks | Where-Object { $_.Num -eq $n })
        if ($hit.Count -eq 0) { throw "No Virtual Stream Deck $n on this machine." }
        $targets += $hit
    }
}
else {
    foreach ($pat in $Device) {
        $hit = @($decks | Where-Object { $_.Name -like $pat })
        if ($hit.Count -eq 0) { throw "Nothing matched '$pat'. Run SDDeck.ps1 -Survey for exact names." }
        $targets += $hit
    }
    $targets = @($targets | Sort-Object Num -Unique)
}

$profs = Get-ProfileIndex
$plan = @()
foreach ($t in $targets) {
    $row = [pscustomobject]@{ Deck = $t; Action = ''; Note = ''; ExistingId = $null; Copy = $null }
    if (-not $t.DeviceUUID) {
        $row.Action = 'skip'; $row.Note = 'SKIP - current profile unreadable, device unknown'
    } else {
        $have = @($profs.Values | Where-Object { $_.Name -eq $kitInfo.Name -and $_.DeviceUUID -eq $t.DeviceUUID })
        if ($have.Count -gt 0) {
            if ($AddOnly) { $row.Action = 'skip'; $row.Note = "skip - already has $($kitInfo.Name)" }
            elseif (@($have | ForEach-Object { $_.Guid }) -contains $t.Profile) { $row.Action = 'skip'; $row.Note = "skip - already opens on $($kitInfo.Name)" }
            else {
                $row.Action = 'switch'; $row.ExistingId = $have[0].Guid
                $row.Note = "switch to existing $($kitInfo.Name) (was: $($t.ProfileName))"
            }
        } else {
            $row.Action = 'add'
            $row.Note = if ($AddOnly) { "add $($kitInfo.Name) (keeps opening on: $($t.ProfileName))" }
                        else { "add $($kitInfo.Name) and open on it (was: $($t.ProfileName))" }
        }
    }
    $plan += $row
}

$mode = if ($AddOnly) { 'ADD ONLY (opens-on unchanged)' } else { 'SET AS DEFAULT' }
Write-Host ("Kit: {0}   Mode: {1}" -f $kitInfo.Name, $mode)
foreach ($r in $plan) { Write-Host ("  {0,-24} {1}" -f $r.Deck.Name, $r.Note) }
if (-not @($plan | Where-Object { $_.Action -in 'add', 'switch' }).Count) { Write-Host 'Nothing to do.' -ForegroundColor Yellow; return }
if ($WhatIf) { Write-Host 'WhatIf - nothing written.' -ForegroundColor Yellow; return }
if (Get-Process -Name 'StreamDeck' -ErrorAction SilentlyContinue) {
    Write-Host 'Stream Deck is running. Quit it from the system tray first - nothing changed.' -ForegroundColor Red
    exit 2
}

# ================================================================ backup
$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
if (-not (Test-Path $BackupPath)) { New-Item -ItemType Directory -Path $BackupPath -Force | Out-Null }
$bak = Join-Path $BackupPath "StreamDeck-Devices-$ts.reg"
reg export $RegPathX $bak /y | Out-Null
if (-not (Test-Path -LiteralPath $bak) -or (Get-Item -LiteralPath $bak).Length -eq 0) { throw "Registry backup failed ($bak). Nothing changed." }
Write-Host "Backup: $bak"

$manFile = Join-Path $BackupPath "StreamDeck-Assign-$ts.json"
$manifest = [ordered]@{
    created = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); kit = $Kit; kitName = $kitInfo.Name
    mode = $(if ($AddOnly) { 'addonly' } else { 'default' }); regBackup = $bak; entries = @()
}
function Save-Manifest { ($manifest | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $manFile -Encoding UTF8 }
Save-Manifest
Write-Host "Folder list: $manFile"

# ================================================================ build, install, switch
# built under the short backup root, not %TEMP%: kit page folders nest deep
# and a long temp path breaks the 260-character Windows path limit
$tmp = Join-Path $BackupPath "sdassign-$ts"
try {
    $adds = @($plan | Where-Object { $_.Action -eq 'add' })
    if ($adds.Count) {
        Expand-Kit $Kit (Join-Path $tmp 'src')
        $srcTop = Join-Path $tmp ('src\Profiles\' + $kitInfo.TopId + '.sdProfile')
        if (-not (Test-Path -LiteralPath $srcTop)) { throw "Kit extracted but $($kitInfo.TopId).sdProfile is missing. Nothing installed." }
        $srcPagesDir = Join-Path $srcTop 'Profiles'
        $srcPages = @(if (Test-Path -LiteralPath $srcPagesDir) { Get-ChildItem -LiteralPath $srcPagesDir -Directory }).Count

        # build and verify every copy before installing any of them
        foreach ($r in $adds) {
            $c = New-ProfileCopy $srcTop (Join-Path $tmp ('deck' + $r.Deck.Num)) $r.Deck.DeviceUUID
            $bad = @(Test-ProfileCopy $c $srcPages $r.Deck.DeviceUUID)
            if ($bad.Count) {
                $r.Action = 'failed'; $r.Note = 'copy failed verify, not installed: ' + ($bad -join '; ')
                Write-Host ("  {0,-24} {1}" -f $r.Deck.Name, $r.Note) -ForegroundColor Red
                continue
            }
            $r.Copy = $c
        }

        # record each folder before moving it, so the list is complete even if this dies
        foreach ($r in @($adds | Where-Object { $_.Copy })) {
            $dest = Join-Path $script:ProfilesRoot ($r.Copy.NewId + '.sdProfile')
            $manifest.entries += [ordered]@{
                deck = $r.Deck.Name; deviceUuid = $r.Deck.DeviceUUID; newId = $r.Copy.NewId
                folder = $dest; prevPreferred = $r.Deck.Profile
            }
            Save-Manifest
            Move-Item -LiteralPath $r.Copy.Path -Destination $dest
            Write-Host ("  {0,-24} added {1} ({2} pages, {3} refs) -> {4}" -f $r.Deck.Name, $kitInfo.Name, $r.Copy.Pages, $r.Copy.Refs, $r.Copy.NewId)
        }
    }

    if (-not $AddOnly) {
        $regPlan = @{}
        foreach ($r in $plan) {
            if ($r.Action -eq 'switch') { $regPlan[$r.Deck.Name] = @{ profile = $r.ExistingId.ToLower() } }
            elseif ($r.Action -eq 'add' -and $r.Copy) { $regPlan[$r.Deck.Name] = @{ profile = $r.Copy.NewId.ToLower() } }
        }
        if ($regPlan.Count) {
            New-Item -ItemType Directory -Force -Path $tmp | Out-Null
            $planFile = Join-Path $tmp 'regplan.json'
            ($regPlan | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $planFile -Encoding UTF8
            # backup already taken above
            $global:LASTEXITCODE = 0
            & $Engine -ApplyPlan $planFile -NoBackup
            if ($LASTEXITCODE -ne 0) { throw "SDDeck.ps1 refused the registry switch (exit $LASTEXITCODE). Folders added are listed in $manFile" }
        }
    }

    # ================================================================ verify
    $after = @(Get-SurveyDecks)
    $profs2 = Get-ProfileIndex
    $pass = $true
    Write-Host 'VERIFY:'
    foreach ($r in $plan) {
        if ($r.Action -eq 'skip') { continue }
        $now = $after | Where-Object { $_.Name -eq $r.Deck.Name } | Select-Object -First 1
        $copies = @($profs2.Values | Where-Object { $_.Name -eq $kitInfo.Name -and $_.DeviceUUID -eq $r.Deck.DeviceUUID }).Count
        $ok = ($r.Action -ne 'failed') -and $now -and ($copies -ge 1)
        if ($ok) {
            if ($AddOnly) { $ok = ($now.Profile -eq $r.Deck.Profile) }
            else {
                $want = if ($r.Action -eq 'switch') { $r.ExistingId } else { $r.Copy.NewId.ToLower() }
                $ok = ($now.Profile -eq $want)
            }
        }
        if (-not $ok) { $pass = $false }
        $opens = if ($now) { $now.ProfileName } else { '(deck missing)' }
        Write-Host ("  {0,-24} {1}  opens on '{2}'  |  copies of {3}: {4}" -f $r.Deck.Name, $(if ($ok) { 'OK  ' } else { 'FAIL' }), $opens, $kitInfo.Name, $copies) -ForegroundColor $(if ($ok) { 'Gray' } else { 'Red' })
    }
    if ($pass) { Write-Host 'PASS' -ForegroundColor Green } else { Write-Host 'FAIL - see above' -ForegroundColor Red }
    Write-Host "Undo: SDDeck.ps1 -Restore `"$bak`", then delete the folders listed in $manFile"
} finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
# after the finally, so the temp folder is always cleaned up first
if (-not $pass) { exit 1 }
