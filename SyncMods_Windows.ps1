param(
    [string]$RawBaseUrl = "https://raw.githubusercontent.com/PhenylPropion/PokemonServer-Modpack/season2",
    [string]$InstancePath = "",
    [switch]$DryRun,
    [switch]$ExportClientMods,
    [ValidateSet("auto", "low", "high")]
    [string]$PerfProfile = "auto",
    [switch]$SkipOptimize
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Utf8NoBom([string]$Path, [string]$Content) {
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

Write-Host "========================================================" -ForegroundColor Cyan
Write-Host "  PokemonServer MOD環境 自動同期ツール (Windows)" -ForegroundColor Cyan
Write-Host "========================================================" -ForegroundColor Cyan

if ([string]::IsNullOrWhiteSpace($RawBaseUrl) -or $RawBaseUrl -notmatch '^https?://') {
    Write-Host "[エラー] GitHubのURLが未設定です。サーバー管理者に最新の同期スクリプトをもらってください。" -ForegroundColor Red
    exit 1
}

$RawBaseUrl = $RawBaseUrl.TrimEnd("/")
$ManifestUrl = "$RawBaseUrl/pack_manifest.json"
$TargetSaveFile = Join-Path $PSScriptRoot ".mc_sync_target.txt"

# 1. インスタンスフォルダを選択または復元
if ([string]::IsNullOrWhiteSpace($InstancePath)) {
    if (Test-Path -LiteralPath $TargetSaveFile) {
        $saved = (Get-Content -LiteralPath $TargetSaveFile -Raw -Encoding UTF8).Trim()
        if ($saved -and (Test-Path -LiteralPath $saved)) {
            $InstancePath = $saved
            Write-Host "前回の対象フォルダを使用します: $InstancePath" -ForegroundColor Gray
            $change = Read-Host "このまま同期しますか？ [Enter=続行 / c=フォルダ変更]"
            if ($change -eq "c" -or $change -eq "C") {
                $InstancePath = ""
            }
        }
    }
}

if ([string]::IsNullOrWhiteSpace($InstancePath)) {
    $candidates = @()
    $seenCand = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $addCand = {
        param([string]$p)
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p)) {
            $norm = [System.IO.Path]::GetFullPath($p).TrimEnd('\')
            if ($seenCand.Add($norm)) {
                $script:_candList += $norm
            }
        }
    }
    $script:_candList = @()

    $searchRoots = @(
        (Join-Path $env:USERPROFILE "curseforge\minecraft\Instances"),
        (Join-Path $env:APPDATA "PrismLauncher\instances"),
        (Join-Path $env:APPDATA "ModrinthApp\profiles")
    )
    foreach ($root in $searchRoots) {
        if (Test-Path -LiteralPath $root) {
            Get-ChildItem -LiteralPath $root -Directory | ForEach-Object {
                $mcSub = Join-Path $_.FullName ".minecraft"
                if (Test-Path -LiteralPath $mcSub) {
                    & $addCand $mcSub
                } else {
                    & $addCand $_.FullName
                }
            }
        }
    }

    # 公式 Minecraft ランチャーの検出 (.minecraft および launcher_profiles.json の gameDir)
    $officialMcDir = Join-Path $env:APPDATA ".minecraft"
    if (Test-Path -LiteralPath $officialMcDir) {
        $officialProfilesPath = Join-Path $officialMcDir "launcher_profiles.json"
        if (Test-Path -LiteralPath $officialProfilesPath) {
            try {
                $lpObj = Get-Content -LiteralPath $officialProfilesPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($lpObj.profiles) {
                    foreach ($prop in $lpObj.profiles.PSObject.Properties) {
                        $gd = $prop.Value.gameDir
                        if (-not [string]::IsNullOrWhiteSpace($gd) -and (Test-Path -LiteralPath $gd)) {
                            & $addCand $gd
                        }
                    }
                }
            } catch {}
        }
        & $addCand $officialMcDir
    }
    $candidates = @($script:_candList)

    Write-Host ""
    Write-Host "同期先の Minecraft インスタンスフォルダを選んでください:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), $candidates[$i])
    }
    Write-Host "  [0] フォルダパスを手動で入力する"
    $pick = Read-Host "番号を入力"
    if ($pick -match "^\d+$" -and [int]$pick -ge 1 -and [int]$pick -le $candidates.Count) {
        $InstancePath = $candidates[[int]$pick - 1]
    } else {
        $InstancePath = (Read-Host "インスタンスフォルダのフルパスを貼り付けてください").Trim('"').Trim()
    }

    if (-not (Test-Path -LiteralPath $InstancePath)) {
        Write-Host "[エラー] フォルダが見つかりません: $InstancePath" -ForegroundColor Red
        exit 1
    }
    Set-Content -LiteralPath $TargetSaveFile -Value $InstancePath -Encoding UTF8
}

# 2. GitHub から最新マニフェストを取得
Write-Host ""
Write-Host "最新のMOD構成を取得中: $ManifestUrl" -ForegroundColor Cyan
$manifest = Invoke-RestMethod -Uri $ManifestUrl -Headers @{ "User-Agent" = "PokemonServer-ClientSync/1.0" }

Write-Host ("  サーバー構成: Minecraft {0} / NeoForge {1}" -f $manifest.minecraft_version, $manifest.neoforge_version) -ForegroundColor Green
Write-Host ("  最終更新日時: {0}" -f $manifest.updated_at) -ForegroundColor Gray
$cfgCount = if ($manifest.config_bundle) { $manifest.config_bundle.file_count } else { 0 }
$clientMods = @()
if ($manifest.client_mods) { $clientMods = @($manifest.client_mods) }
$desiredMods = @($manifest.mods) + $clientMods
$cmNote = if ($clientMods.Count -gt 0) { " (うちクライアント専用 $($clientMods.Count)個)" } else { "" }
Write-Host ("  対象: MOD {0}個{1} / ResourcePack {2}個 / Config {3}個" -f $desiredMods.Count, $cmNote, $manifest.resourcepacks.Count, $cfgCount) -ForegroundColor Gray

if ($ExportClientMods) {
    Write-Host ""
    Write-Host "--- クライアント専用MOD書き出しモード ---" -ForegroundColor Cyan
    $modsDirExp = Join-Path $InstancePath "mods"
    if (-not (Test-Path -LiteralPath $modsDirExp)) {
        Write-Host "[エラー] mods フォルダが見つかりません: $modsDirExp" -ForegroundColor Red
        exit 1
    }
    $serverSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($m in $manifest.mods) { [void]$serverSet.Add($m.filename) }
    $extraJarsExp = @(Get-ChildItem -LiteralPath $modsDirExp -File -Filter "*.jar" | Where-Object { -not $serverSet.Contains($_.Name) })
    if ($extraJarsExp.Count -eq 0) {
        Write-Host "サーバー外の追加MODは見つかりませんでした。" -ForegroundColor Yellow
        exit 0
    }
    $hashMapExp = @{}
    foreach ($jar in $extraJarsExp) {
        $h = (Get-FileHash -LiteralPath $jar.FullName -Algorithm SHA1).Hash.ToLower()
        if (-not $hashMapExp.ContainsKey($h)) { $hashMapExp[$h] = @() }
        $hashMapExp[$h] += $jar
    }
    $verByHashExp = $null
    try {
        $bodyExp = @{ hashes = @($hashMapExp.Keys); algorithm = "sha1" } | ConvertTo-Json
        $verByHashExp = Invoke-RestMethod -Method Post -Uri "https://api.modrinth.com/v2/version_files" -ContentType "application/json" -Body $bodyExp -Headers @{ "User-Agent" = "PokemonServer-ClientSync/1.0" }
    } catch {
        Write-Host ("[警告] Modrinth照会エラー: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
    $cfByNameExp = @{}
    $cfInstExp = Join-Path $InstancePath "minecraftinstance.json"
    if (Test-Path -LiteralPath $cfInstExp) {
        try {
            $cfObj = Get-Content -LiteralPath $cfInstExp -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($a in @($cfObj.installedAddons)) {
                $f = $a.installedFile
                if ($f -and $f.fileName -and $f.downloadUrl) {
                    $cfByNameExp[$f.fileName.ToLower()] = @{ addon_id = $a.addonID; file_id = $f.id; url = $f.downloadUrl }
                }
            }
        } catch {}
    }
    $entriesExp = @()
    $unresolvedExp = @()
    foreach ($h in $hashMapExp.Keys) {
        $ver = if ($verByHashExp -and $verByHashExp.PSObject.Properties[$h]) { $verByHashExp.PSObject.Properties[$h].Value } else { $null }
        foreach ($jar in $hashMapExp[$h]) {
            $entry = $null
            if ($ver -and $ver.files) {
                $primary = @($ver.files | Where-Object { $_.hashes.sha1 -and $_.hashes.sha1.ToLower() -eq $h }) | Select-Object -First 1
                if (-not $primary) { $primary = $ver.files | Select-Object -First 1 }
                if ($primary) {
                    $entry = [ordered]@{
                        filename    = $jar.Name
                        sha1        = $h
                        size        = $jar.Length
                        source      = "modrinth"
                        key         = "mr:$($ver.project_id)"
                        version     = "$($ver.version_number)"
                        url         = $primary.url
                        client_only = $true
                    }
                }
            }
            if (-not $entry -and $cfByNameExp.ContainsKey($jar.Name.ToLower())) {
                $cf = $cfByNameExp[$jar.Name.ToLower()]
                $entry = [ordered]@{
                    filename    = $jar.Name
                    sha1        = $h
                    size        = $jar.Length
                    source      = "curseforge"
                    key         = "cf:$($cf.addon_id)"
                    version     = "$($cf.file_id)"
                    url         = $cf.url
                    client_only = $true
                }
            }
            if ($entry) { $entriesExp += $entry } else { $unresolvedExp += $jar.Name }
        }
    }
    $entriesExp = @($entriesExp | Sort-Object { $_.filename.ToLower() })
    $outFile = Join-Path $PSScriptRoot "client_mods.json"
    [ordered]@{
        exported_at       = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        minecraft_version = $manifest.minecraft_version
        client_mods       = $entriesExp
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $outFile -Encoding UTF8
    Write-Host ""
    Write-Host ("[完了] {0} に {1} 個のクライアント専用MODを書き出しました。" -f $outFile, $entriesExp.Count) -ForegroundColor Green
    Write-Host "  -> このファイルをサーバー側PCの _server_tools\client_mods.json に置いて PublishModpack.command を実行すると、全員へ配布されます。" -ForegroundColor Gray
    if ($unresolvedExp.Count -gt 0) {
        Write-Host ("[注意] URL未解決 ({0}個): {1}" -f $unresolvedExp.Count, ($unresolvedExp -join ", ")) -ForegroundColor Yellow
    }
    exit 0
}

# NeoForge バージョン確認 (CurseForge minecraftinstance.json がある場合)
$cfInstFile = Join-Path $InstancePath "minecraftinstance.json"
if (Test-Path -LiteralPath $cfInstFile) {
    try {
        $cfRaw = Get-Content -LiteralPath $cfInstFile -Raw -Encoding UTF8
        if ($cfRaw -match '"neoforge-([0-9.]+)"') {
            $localNf = $Matches[1]
            if ($localNf -ne $manifest.neoforge_version) {
                Write-Host ""
                Write-Host ("[注意] ローカルの NeoForge は {0} ですが、サーバーは {1} です。" -f $localNf, $manifest.neoforge_version) -ForegroundColor Yellow
                Write-Host "       もしログイン時にエラーが出たら、ランチャーのプロフィール設定で NeoForge バージョンを揃えてください。" -ForegroundColor Yellow
            }
        }
    } catch {}
}

$StatePath = Join-Path $InstancePath ".mc_server_sync_state.json"
$PrevState = @{ mods = @{}; resourcepacks = @{}; config_bundle_sha1 = "" }
if (Test-Path -LiteralPath $StatePath) {
    try {
        $loaded = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($loaded.mods) { foreach ($p in $loaded.mods.PSObject.Properties) { $PrevState.mods[$p.Name] = $p.Value } }
        if ($loaded.resourcepacks) { foreach ($p in $loaded.resourcepacks.PSObject.Properties) { $PrevState.resourcepacks[$p.Name] = $p.Value } }
        if ($loaded.config_bundle_sha1) { $PrevState.config_bundle_sha1 = $loaded.config_bundle_sha1 }
    } catch {}
}

$BackupRoot = Join-Path $InstancePath ("backup\sync_removed_" + (Get-Date -Format "yyyyMMdd_HHmmss"))

function Backup-OldFile($filePath, $subDir) {
    if (-not (Test-Path -LiteralPath $filePath)) { return }
    if ($DryRun) {
        Write-Host ("  [DryRun/退避] {0}" -f (Split-Path $filePath -Leaf)) -ForegroundColor Yellow
        return
    }
    $destDir = Join-Path $BackupRoot $subDir
    if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
    Move-Item -LiteralPath $filePath -Destination (Join-Path $destDir (Split-Path $filePath -Leaf)) -Force
}

$BuiltinModIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($id in @("minecraft", "neoforge", "forge", "javafml", "fml", "lowcodefml")) { [void]$BuiltinModIds.Add($id) }

function Get-ModMetadata([string]$jarPath) {
    $provided = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $required = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $isClientOnly = $false

    $parseToml = {
        param([string]$txt, [switch]$ProvidedOnly)
        if (-not $ProvidedOnly) {
            if ($txt -match 'displayTest\s*=\s*"(IGNORE_ALL_VERSION|NONE)"') {
                $script:_tmpClientOnly = $true
            } else {
                $sideMatches = [regex]::Matches($txt, 'side\s*=\s*"(CLIENT|SERVER|BOTH)"', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                $sides = @($sideMatches | ForEach-Object { $_.Groups[1].Value.ToUpper() } | Select-Object -Unique)
                if ($sides.Count -eq 1 -and $sides[0] -eq "CLIENT") { $script:_tmpClientOnly = $true }
            }
        }
        $section = ""
        $cur = @{}
        $flush = {
            param($sec, $kv)
            if ([string]::IsNullOrEmpty($sec)) { return }
            $mid = if ($kv.ContainsKey("modId")) { $kv["modId"].ToLower() } else { "" }
            if ($sec -eq "mods" -and $mid) {
                [void]$provided.Add($mid)
            } elseif (-not $ProvidedOnly -and $sec.StartsWith("dependencies.") -and $mid -and -not $BuiltinModIds.Contains($mid)) {
                $depType = if ($kv.ContainsKey("type")) { $kv["type"].ToLower() } else { "" }
                $mandatory = if ($kv.ContainsKey("mandatory")) { $kv["mandatory"].ToLower() } else { "" }
                $side = if ($kv.ContainsKey("side")) { $kv["side"].ToUpper() } else { "BOTH" }
                $isReq = ($depType -eq "required") -or ([string]::IsNullOrEmpty($depType) -and $mandatory -eq "true")
                if ($isReq -and $side -ne "SERVER") {
                    [void]$required.Add($mid)
                }
            }
        }
        foreach ($rawLine in ($txt -split "`r?`n")) {
            $line = ($rawLine -replace '#.*$', '').Trim()
            if (-not $line) { continue }
            if ($line -match '^\[\[([^\]]+)\]\]$') {
                & $flush $section $cur
                $section = $Matches[1].Trim().Replace('"', '').Replace("'", "")
                $cur = @{}
                continue
            }
            if ($section -and $line -match '^([A-Za-z0-9_]+)\s*=\s*(.+)$') {
                $k = $Matches[1]
                $v = $Matches[2].Trim().Trim('"').Trim("'")
                $cur[$k] = $v
            }
        }
        & $flush $section $cur
    }

    $script:_tmpClientOnly = $false
    try {
        $zip = [System.IO.Compression.ZipFile]::OpenRead($jarPath)
        $entry = $zip.GetEntry("META-INF/neoforge.mods.toml")
        if (-not $entry) { $entry = $zip.GetEntry("META-INF/mods.toml") }
        if ($entry) {
            $sr = New-Object System.IO.StreamReader($entry.Open())
            $txt = $sr.ReadToEnd(); $sr.Close()
            & $parseToml $txt
        }
        $jjEntry = $zip.GetEntry("META-INF/jarjar/metadata.json")
        if ($jjEntry) {
            try {
                $sr = New-Object System.IO.StreamReader($jjEntry.Open())
                $jj = $sr.ReadToEnd() | ConvertFrom-Json; $sr.Close()
                foreach ($j in @($jj.jars)) {
                    if ($j.identifier -and $j.identifier.artifact) {
                        $art = $j.identifier.artifact.ToLower()
                        [void]$provided.Add($art)
                        [void]$provided.Add($art.Replace("-", "_"))
                    }
                    if ($j.path) {
                        $nestedEntry = $zip.GetEntry($j.path)
                        if ($nestedEntry) {
                            try {
                                $ms = New-Object System.IO.MemoryStream
                                $ns = $nestedEntry.Open(); $ns.CopyTo($ms); $ns.Close()
                                $ms.Position = 0
                                $nzip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Read)
                                $nt = $nzip.GetEntry("META-INF/neoforge.mods.toml")
                                if (-not $nt) { $nt = $nzip.GetEntry("META-INF/mods.toml") }
                                if ($nt) {
                                    $nsr = New-Object System.IO.StreamReader($nt.Open())
                                    $ntxt = $nsr.ReadToEnd(); $nsr.Close()
                                    & $parseToml $ntxt -ProvidedOnly
                                }
                                $nzip.Dispose()
                                $ms.Dispose()
                            } catch {}
                        }
                    }
                }
            } catch {}
        }
        $zip.Dispose()
        $isClientOnly = $script:_tmpClientOnly
    } catch {}
    return @{ Provided = $provided; Required = $required; IsClientOnly = $isClientOnly }
}

function Invoke-DownloadWithRetry([string]$url, [string]$tmpPath, [string]$expectedSha1) {
    $lastErr = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            Invoke-WebRequest -Uri $url -OutFile $tmpPath -Headers @{ "User-Agent" = "PokemonServer-ClientSync/1.0" } -TimeoutSec 60
            if ($expectedSha1) {
                $gotHash = (Get-FileHash -LiteralPath $tmpPath -Algorithm SHA1).Hash.ToLower()
                if ($gotHash -ne $expectedSha1) {
                    throw "ハッシュ不一致"
                }
            }
            return
        } catch {
            $lastErr = $_
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
            if ($attempt -lt 3) { Start-Sleep -Milliseconds (1500 * $attempt) }
        }
    }
    throw $lastErr
}

function Sync-FileGroup($entries, $relFolder, $prevMap) {
    $dir = Join-Path $InstancePath $relFolder
    if (-not (Test-Path -LiteralPath $dir)) {
        if (-not $DryRun) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    }

    $newMap = @{}
    $desiredByName = @{}
    $desiredKeys = @{}
    foreach ($e in $entries) {
        $desiredByName[$e.filename.ToLower()] = $e
        if ($e.key) { $desiredKeys[$e.key] = $e }
    }

    # 1. 前回このツールが管理していた旧版・削除済みファイルを退避（個人のクライアント専用MODは触らない）
    $removed = 0
    foreach ($oldName in $prevMap.Keys) {
        if (-not $desiredByName.ContainsKey($oldName.ToLower())) {
            $oldFull = Join-Path $dir $oldName
            if (Test-Path -LiteralPath $oldFull) {
                Backup-OldFile $oldFull $relFolder
                Write-Host ("  [削除/退避] {0}/{1}" -f $relFolder, $oldName) -ForegroundColor Yellow
                $removed++
            }
        }
    }

    # 初回実行時でも、同じMODの旧バージョンがあればプレフィックス一致で自動退避
    $existingFiles = @()
    if (Test-Path -LiteralPath $dir) {
        $existingFiles = Get-ChildItem -LiteralPath $dir -File
    }
    $existingHashes = @{}
    foreach ($ef in $existingFiles) {
        $existingHashes[$ef.Name.ToLower()] = (Get-FileHash -LiteralPath $ef.FullName -Algorithm SHA1).Hash.ToLower()
    }

    $downloaded = 0
    $skipped = 0
    $failed = 0
    $failedFiles = @()

    foreach ($e in $entries) {
        $fn = $e.filename
        $dest = Join-Path $dir $fn
        $expectedSha1 = ($e.sha1).ToLower()

        if ($existingHashes.ContainsKey($fn.ToLower()) -and $existingHashes[$fn.ToLower()] -eq $expectedSha1) {
            $newMap[$fn] = $e.key
            $skipped++
            continue
        }

        # 同名別ハッシュまたは同一prefixの旧版ファイルを退避
        if ($e.prefix) {
            foreach ($ef in $existingFiles) {
                if ($ef.Name.ToLower() -ne $fn.ToLower() -and -not $desiredByName.ContainsKey($ef.Name.ToLower())) {
                    if ($ef.Name.ToLower().StartsWith($e.prefix.ToLower())) {
                        Backup-OldFile $ef.FullName $relFolder
                        Write-Host ("  [旧版退避]  {0}/{1} -> {2}" -f $relFolder, $ef.Name, $fn) -ForegroundColor Yellow
                        $removed++
                    }
                }
            }
        }

        if ($DryRun) {
            Write-Host ("  [DryRun/DL] {0}/{1}" -f $relFolder, $fn) -ForegroundColor Cyan
            $newMap[$fn] = $e.key
            $downloaded++
            continue
        }

        if ([string]::IsNullOrWhiteSpace($e.url)) {
            Write-Host ("  [スキップ]  {0}: URL未登録" -f $fn) -ForegroundColor Red
            $failed++
            $failedFiles += "$relFolder/$fn"
            continue
        }

        Write-Host ("  [DL] {0}/{1} ..." -f $relFolder, $fn) -ForegroundColor Cyan
        $tmp = "$dest.downloading"
        try {
            Invoke-DownloadWithRetry -url $e.url -tmpPath $tmp -expectedSha1 $expectedSha1
            Move-Item -LiteralPath $tmp -Destination $dest -Force
            $newMap[$fn] = $e.key
            $downloaded++
        } catch {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            Write-Host ("  [失敗] {0}: {1}" -f $fn, $_.Exception.Message) -ForegroundColor Red
            $failed++
            $failedFiles += "$relFolder/$fn"
        }
    }

    Write-Host ("  => {0}: 最新済み {1} / 取得 {2} / 旧版退避 {3} / 失敗 {4}" -f $relFolder, $skipped, $downloaded, $removed, $failed) -ForegroundColor Green
    return @{ Map = $newMap; Failed = $failedFiles }
}

Write-Host ""
Write-Host "--- MOD 同期 ---" -ForegroundColor Cyan
$modsResult = Sync-FileGroup $desiredMods "mods" $PrevState.mods
$newModsMap = $modsResult.Map
$allFailed = @($modsResult.Failed)

# サーバー外に追加されているMODの自動チェック（クライアント専用は維持、両側必須MODは自動退避）
$modsDir = Join-Path $InstancePath "mods"
if (Test-Path -LiteralPath $modsDir) {
    $desiredSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($m in $desiredMods) { [void]$desiredSet.Add($m.filename) }
    $extraJars = @(Get-ChildItem -LiteralPath $modsDir -File -Filter "*.jar" | Where-Object { -not $desiredSet.Contains($_.Name) })

    if ($extraJars.Count -gt 0) {
        Write-Host ""
        Write-Host ("--- 追加MODチェック ({0} 個のサーバー外MODを検査中) ---" -f $extraJars.Count) -ForegroundColor Cyan
        $allowedPats = @()
        if ($manifest.client_allowed_patterns) { $allowedPats = @($manifest.client_allowed_patterns) }

        $clientOk = @()
        $serverReq = @()
        $unknown = @()
        $needApi = @()

        foreach ($jar in $extraJars) {
            $matchedAllow = $false
            foreach ($pat in $allowedPats) {
                if ($jar.Name -like $pat) { $matchedAllow = $true; break }
            }
            if ($matchedAllow) {
                $clientOk += @{ File = $jar; Reason = "定番クライアントMOD" }
            } else {
                $needApi += $jar
            }
        }

        if ($needApi.Count -gt 0) {
            $hashMap = @{}
            foreach ($jar in $needApi) {
                $h = (Get-FileHash -LiteralPath $jar.FullName -Algorithm SHA1).Hash.ToLower()
                if (-not $hashMap.ContainsKey($h)) { $hashMap[$h] = @() }
                $hashMap[$h] += $jar
            }

            $verByHash = $null
            $projById = @{}
            try {
                $body = @{ hashes = @($hashMap.Keys); algorithm = "sha1" } | ConvertTo-Json
                $verByHash = Invoke-RestMethod -Method Post -Uri "https://api.modrinth.com/v2/version_files" -ContentType "application/json" -Body $body -Headers @{ "User-Agent" = "PokemonServer-ClientSync/1.0" }
                $pids = @()
                foreach ($prop in $verByHash.PSObject.Properties) {
                    if ($prop.Value.project_id) { $pids += $prop.Value.project_id }
                }
                $pids = @($pids | Select-Object -Unique)
                if ($pids.Count -gt 0) {
                    $idsParam = [Uri]::EscapeDataString(($pids | ConvertTo-Json -Compress))
                    if ($pids.Count -eq 1) { $idsParam = [Uri]::EscapeDataString("[`"$($pids[0])`"]") }
                    $projs = Invoke-RestMethod -Uri "https://api.modrinth.com/v2/projects?ids=$idsParam" -Headers @{ "User-Agent" = "PokemonServer-ClientSync/1.0" }
                    foreach ($pr in $projs) { $projById[$pr.id] = $pr }
                }
            } catch {}

            Add-Type -AssemblyName System.IO.Compression.FileSystem
            foreach ($h in $hashMap.Keys) {
                $pr = $null
                if ($verByHash -and $verByHash.PSObject.Properties[$h]) {
                    $pidVal = $verByHash.PSObject.Properties[$h].Value.project_id
                    if ($pidVal -and $projById.ContainsKey($pidVal)) { $pr = $projById[$pidVal] }
                }
                foreach ($jar in $hashMap[$h]) {
                    if ($pr) {
                        $ss = ($pr.server_side).ToLower()
                        if ($ss -eq "unsupported" -or $ss -eq "optional") {
                            $clientOk += @{ File = $jar; Reason = "Modrinth判定: クライアント専用 ($($pr.title))" }
                            continue
                        } elseif ($ss -eq "required") {
                            $serverReq += @{ File = $jar; Reason = "Modrinth判定: サーバー必須MOD ($($pr.title))" }
                            continue
                        }
                    }
                    # Fallback: neoforge.mods.toml 判定
                    $isClientToml = $false
                    try {
                        $zip = [System.IO.Compression.ZipFile]::OpenRead($jar.FullName)
                        $entry = $zip.GetEntry("META-INF/neoforge.mods.toml")
                        if (-not $entry) { $entry = $zip.GetEntry("META-INF/mods.toml") }
                        if ($entry) {
                            $sr = New-Object System.IO.StreamReader($entry.Open())
                            $txt = $sr.ReadToEnd(); $sr.Close()
                            if ($txt -match 'displayTest\s*=\s*"(IGNORE_ALL_VERSION|NONE)"') {
                                $isClientToml = $true
                            } else {
                                $sideMatches = [regex]::Matches($txt, 'side\s*=\s*"(CLIENT|SERVER|BOTH)"', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                                $sides = @($sideMatches | ForEach-Object { $_.Groups[1].Value.ToUpper() } | Select-Object -Unique)
                                if ($sides.Count -eq 1 -and $sides[0] -eq "CLIENT") { $isClientToml = $true }
                            }
                        }
                        $zip.Dispose()
                    } catch {}

                    if ($isClientToml) {
                        $clientOk += @{ File = $jar; Reason = "mods.toml判定: クライアント専用" }
                    } else {
                        $unknown += @{ File = $jar; Reason = "サイド不明" }
                    }
                }
            }
        }

        # 維持対象MOD（サーバー同期分 + クライアント専用MOD）が必須依存しているライブラリMODは絶対に退避しない
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $allJarsNow = @(Get-ChildItem -LiteralPath $modsDir -File -Filter "*.jar")
        $metaCache = @{}
        $jarByModId = @{}
        foreach ($j in $allJarsNow) {
            $m = Get-ModMetadata $j.FullName
            $metaCache[$j.FullName] = $m
            foreach ($mid in $m.Provided) {
                if (-not $jarByModId.ContainsKey($mid)) { $jarByModId[$mid] = @() }
                $jarByModId[$mid] += $j.FullName
            }
        }
        $seedPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($j in $allJarsNow) { if ($desiredSet.Contains($j.Name)) { [void]$seedPaths.Add($j.FullName) } }
        foreach ($c in $clientOk) { [void]$seedPaths.Add($c.File.FullName) }

        $neededExtra = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $visitedMods = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $queue = New-Object System.Collections.Generic.Queue[string]
        foreach ($sp in $seedPaths) {
            if ($metaCache.ContainsKey($sp)) {
                foreach ($dep in $metaCache[$sp].Required) {
                    if ($visitedMods.Add($dep)) { $queue.Enqueue($dep) }
                }
            }
        }
        while ($queue.Count -gt 0) {
            $dep = $queue.Dequeue()
            if ($jarByModId.ContainsKey($dep)) {
                foreach ($prov in $jarByModId[$dep]) {
                    if ($seedPaths.Contains($prov) -or $neededExtra.Contains($prov)) { continue }
                    [void]$neededExtra.Add($prov)
                    if ($metaCache.ContainsKey($prov)) {
                        foreach ($nd in $metaCache[$prov].Required) {
                            if ($visitedMods.Add($nd)) { $queue.Enqueue($nd) }
                        }
                    }
                }
            }
        }
        if ($neededExtra.Count -gt 0) {
            $newServerReq = @()
            foreach ($s in $serverReq) {
                if ($neededExtra.Contains($s.File.FullName)) {
                    $clientOk += @{ File = $s.File; Reason = "依存ライブラリとして自動維持" }
                } else {
                    $newServerReq += $s
                }
            }
            $serverReq = $newServerReq
            $newUnknown = @()
            foreach ($u in $unknown) {
                if ($neededExtra.Contains($u.File.FullName)) {
                    $clientOk += @{ File = $u.File; Reason = "依存ライブラリとして自動維持" }
                } else {
                    $newUnknown += $u
                }
            }
            $unknown = $newUnknown
        }

        foreach ($c in $clientOk) {
            Write-Host ("  [そのまま維持] {0} ({1})" -f $c.File.Name, $c.Reason) -ForegroundColor Green
        }
        foreach ($s in $serverReq) {
            Write-Host ("  [接続不可/自動退避] {0} ({1})" -f $s.File.Name, $s.Reason) -ForegroundColor Red
            Backup-OldFile $s.File.FullName "incompatible_mods"
        }
        if ($unknown.Count -gt 0) {
            Write-Host ""
            Write-Host "  [?] サーバーに無く、クライアント専用か自動判定できないMODが見つかりました:" -ForegroundColor Yellow
            foreach ($u in $unknown) { Write-Host ("      - {0}" -f $u.File.Name) -ForegroundColor Yellow }
            if (-not $DryRun) {
                $ans = Read-Host "  これらが両側MODだと接続エラーになります。バックアップへ退避しますか？ [Y/n]"
                if ([string]::IsNullOrWhiteSpace($ans) -or $ans -match "^[Yy]") {
                    foreach ($u in $unknown) {
                        Backup-OldFile $u.File.FullName "unknown_extra_mods"
                        Write-Host ("  [退避] {0}" -f $u.File.Name) -ForegroundColor Yellow
                    }
                } else {
                    Write-Host "  そのまま残しました（接続エラーが出た場合は外してください）。" -ForegroundColor Gray
                }
            }
        }
    }
}

$newRpMap = @{}
if ($manifest.resourcepacks.Count -gt 0) {
    Write-Host ""
    Write-Host "--- ResourcePack 同期 ---" -ForegroundColor Cyan
    $rpResult = Sync-FileGroup $manifest.resourcepacks "resourcepacks" $PrevState.resourcepacks
    $newRpMap = $rpResult.Map
    $allFailed += @($rpResult.Failed)
}

$newConfigBundleSha1 = $PrevState.config_bundle_sha1
if ($manifest.config_bundle -and $manifest.config_bundle.sha1) {
    Write-Host ""
    Write-Host "--- Config (バランス調整設定) 同期 ---" -ForegroundColor Cyan
    $targetSha1 = ($manifest.config_bundle.sha1).ToLower()
    if ($PrevState.config_bundle_sha1 -eq $targetSha1) {
        Write-Host ("  => config: 最新済み ({0} ファイル)" -f $manifest.config_bundle.file_count) -ForegroundColor Green
    } elseif ($DryRun) {
        Write-Host ("  [DryRun/Config] config_bundle.zip ({0} ファイル) を適用予定" -f $manifest.config_bundle.file_count) -ForegroundColor Cyan
    } else {
        $zipUrl = "$RawBaseUrl/$($manifest.config_bundle.filename)"
        $tmpZip = Join-Path $InstancePath "config_bundle.zip.downloading"
        try {
            Write-Host "  [DL] config_bundle.zip を取得中..." -ForegroundColor Cyan
            Invoke-WebRequest -Uri $zipUrl -OutFile $tmpZip -Headers @{ "User-Agent" = "PokemonServer-ClientSync/1.0" }
            $gotHash = (Get-FileHash -LiteralPath $tmpZip -Algorithm SHA1).Hash.ToLower()
            if ($gotHash -ne $targetSha1) {
                Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
                Write-Host "  [失敗/Config] ハッシュ不一致のためスキップしました" -ForegroundColor Red
            } else {
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                $zip = [System.IO.Compression.ZipFile]::OpenRead($tmpZip)
                foreach ($entry in $zip.Entries) {
                    if ([string]::IsNullOrEmpty($entry.Name)) { continue }
                    $relPath = $entry.FullName -replace "/", "\"
                    $destPath = Join-Path $InstancePath $relPath
                    $destDir = Split-Path $destPath -Parent
                    if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
                    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destPath, $true)
                }
                $zip.Dispose()
                Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
                $newConfigBundleSha1 = $targetSha1
                Write-Host ("  => config: {0} ファイルを一括同期しました" -f $manifest.config_bundle.file_count) -ForegroundColor Green
            }
        } catch {
            Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
            Write-Host ("  [失敗/Config] {0}" -f $_.Exception.Message) -ForegroundColor Red
        }
    }
}

function Repair-MythsAndLegendsConfig([string]$InstPath) {
    $malPath = Join-Path $InstPath "config\mythsandlegends\config.toml"
    if (-not (Test-Path -LiteralPath $malPath)) { return }
    try {
        $raw = [System.IO.File]::ReadAllText($malPath, [System.Text.Encoding]::UTF8)
        $lines = $raw -split "\r?\n"
        $filtered = @()
        $removedCount = 0
        foreach ($line in $lines) {
            if ($line -match '^\s*"minecraft:zygarde_(cell|core)_(min|max)_count"\s*=') {
                $removedCount++
            } else {
                $filtered += $line
            }
        }
        if ($removedCount -gt 0) {
            if ($DryRun) {
                Write-Host ("  [DryRun/自動修復] config/mythsandlegends/config.toml から不正な zygarde_* 行を {0} 件除去予定" -f $removedCount) -ForegroundColor Yellow
            } else {
                $newline = if ($raw -match "\r\n") { "`r`n" } else { "`n" }
                $fixed = ($filtered -join $newline).TrimEnd() + $newline
                Write-Utf8NoBom $malPath $fixed
                Write-Host ("  [自動修復] config/mythsandlegends/config.toml から不正な zygarde_* 行を {0} 件除去しました" -f $removedCount) -ForegroundColor Green
            }
        }
    } catch {
        Write-Host ("  [警告/自動修復] mythsandlegends/config.toml の修復に失敗しました: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Get-PcHardwareInfo {
    $ramGb = 16.0
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        if ($cs -and $cs.TotalPhysicalMemory -gt 0) {
            $ramGb = [Math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
        }
    } catch {}
    $cpuThreads = 8
    try {
        $cpuThreads = [Math]::Max(1, [Environment]::ProcessorCount)
    } catch {}
    return @{ RamGb = $ramGb; CpuThreads = $cpuThreads }
}

function Update-RegexConfigFile([string]$FilePath, [string]$Label, [array]$Rules) {
    if (-not (Test-Path -LiteralPath $FilePath)) { return }
    try {
        $raw = [System.IO.File]::ReadAllText($FilePath, [System.Text.Encoding]::UTF8)
        $updated = $raw
        $changes = @()
        foreach ($r in $Rules) {
            $m = [regex]::Match($updated, $r.Pattern)
            if ($m.Success) {
                $newText = & $r.Transform $updated $m
                if ($newText -ne $updated) {
                    $updated = $newText
                    $changes += $r.Note
                }
            }
        }
        if ($changes.Count -gt 0) {
            $noteStr = $changes -join ", "
            if ($DryRun) {
                Write-Host ("  [DryRun/最適化] {0}: {1}" -f $Label, $noteStr) -ForegroundColor Cyan
            } else {
                Write-Utf8NoBom $FilePath $updated
                Write-Host ("  [最適化] {0}: {1}" -f $Label, $noteStr) -ForegroundColor Green
            }
        } else {
            Write-Host ("  [最適化済み] {0}" -f $Label) -ForegroundColor Gray
        }
    } catch {
        Write-Host ("  [警告/最適化] {0} の更新に失敗: {1}" -f $Label, $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Invoke-ClientPerfOptimization([string]$InstPath, [string]$ProfileArg, $HwInfo) {
    Write-Host ""
    Write-Host "--- クライアント性能最適化 (RAM自動判定) ---" -ForegroundColor Cyan
    $ramGb = [double]$HwInfo.RamGb
    $cpuThreads = [int]$HwInfo.CpuThreads

    $resolved = $ProfileArg
    if ($resolved -eq "auto") {
        if ($ramGb -le 18.0) { $resolved = "low" } else { $resolved = "high" }
    }
    $profileLabel = if ($resolved -eq "low") { "軽量モード (RAM 16GB以下向け)" } else { "標準/高画質モード (RAM 24GB以上向け)" }
    Write-Host ("  検出環境: RAM {0:N1} GB / CPU {1} スレッド -> {2}" -f $ramGb, $cpuThreads, $profileLabel) -ForegroundColor Gray

    # 共通メモリ圧縮・重複削減 (low / high 両方)
    Update-RegexConfigFile (Join-Path $InstPath "config\ferritecore-mixin.toml") "config/ferritecore-mixin.toml" @(
        @{
            Pattern   = '(?m)^compactFastMap\s*=\s*false\b'
            Note      = 'compactFastMap=true'
            Transform = { param($txt, $m) [regex]::Replace($txt, '(?m)^compactFastMap\s*=\s*false\b', 'compactFastMap = true') }
        }
    )

    Update-RegexConfigFile (Join-Path $InstPath "config\alltheleaks.json") "config/alltheleaks.json" @(
        @{
            Pattern   = '"ingredientDedupe"\s*:\s*false\b'
            Note      = 'ingredientDedupe=true'
            Transform = { param($txt, $m) [regex]::Replace($txt, '"ingredientDedupe"\s*:\s*false\b', '"ingredientDedupe": true') }
        }
    )

    Update-RegexConfigFile (Join-Path $InstPath "config\cobbledex-rei-emi-jei.json") "config/cobbledex-rei-emi-jei.json" @(
        @{
            Pattern   = '"registerFormEntries"\s*:\s*true\b'
            Note      = 'registerFormEntries=false'
            Transform = { param($txt, $m) [regex]::Replace($txt, '"registerFormEntries"\s*:\s*true\b', '"registerFormEntries": false') }
        }
    )

    Update-RegexConfigFile (Join-Path $InstPath "config\sodium-options.json") "config/sodium-options.json" @(
        @{
            Pattern   = '"cpu_render_ahead_limit"\s*:\s*(\d+)'
            Note      = 'cpu_render_ahead_limit=2'
            Transform = {
                param($txt, $m)
                $curVal = [int]$m.Groups[1].Value
                if ($curVal -gt 2) {
                    return [regex]::Replace($txt, '"cpu_render_ahead_limit"\s*:\s*\d+', '"cpu_render_ahead_limit": 2', 1)
                }
                return $txt
            }
        }
    )

    if ($resolved -eq "low") {
        # 軽量モード: MTR 3Dレールオフ / テクスチャ解像度1 / 影無効 + DH 無効化
        Update-RegexConfigFile (Join-Path $InstPath "config\mtr.json") "config/mtr.json" @(
            @{
                Pattern   = '"disableShadowsForShaders"\s*:\s*false\b'
                Note      = 'disableShadowsForShaders=true'
                Transform = { param($txt, $m) [regex]::Replace($txt, '"disableShadowsForShaders"\s*:\s*false\b', '"disableShadowsForShaders": true') }
            },
            @{
                Pattern   = '"defaultRail3D"\s*:\s*true\b'
                Note      = 'defaultRail3D=false (軽量化)'
                Transform = { param($txt, $m) [regex]::Replace($txt, '"defaultRail3D"\s*:\s*true\b', '"defaultRail3D": false') }
            },
            @{
                Pattern   = '"dynamicTextureResolution"\s*:\s*(\d+)'
                Note      = 'dynamicTextureResolution=1'
                Transform = {
                    param($txt, $m)
                    if ([int]$m.Groups[1].Value -gt 1) {
                        return [regex]::Replace($txt, '"dynamicTextureResolution"\s*:\s*\d+', '"dynamicTextureResolution": 1', 1)
                    }
                    return $txt
                }
            }
        )

        Update-RegexConfigFile (Join-Path $InstPath "config\DistantHorizons.toml") "config/DistantHorizons.toml" @(
            @{
                Pattern   = '(?m)^(\s*)rendererMode\s*=\s*"(?!DISABLED")[^"]+"'
                Note      = 'rendererMode="DISABLED" (軽量化)'
                Transform = { param($txt, $m) [regex]::Replace($txt, '(?m)^(\s*)rendererMode\s*=\s*"[^"]+"', '${1}rendererMode = "DISABLED"', 1) }
            },
            @{
                Pattern   = '(?m)^(\s*)numberOfThreads\s*=\s*(\d+)'
                Note      = 'numberOfThreads=2'
                Transform = {
                    param($txt, $m)
                    if ([int]$m.Groups[2].Value -ne 2) {
                        return [regex]::Replace($txt, '(?m)^(\s*)numberOfThreads\s*=\s*\d+', '${1}numberOfThreads = 2', 1)
                    }
                    return $txt
                }
            },
            @{
                Pattern   = '(?m)^(\s*)threadRunTimeRatio\s*=\s*"([^"]+)"'
                Note      = 'threadRunTimeRatio="0.5"'
                Transform = {
                    param($txt, $m)
                    if ($m.Groups[2].Value -ne '0.5') {
                        return [regex]::Replace($txt, '(?m)^(\s*)threadRunTimeRatio\s*=\s*"[^"]+"', '${1}threadRunTimeRatio = "0.5"', 1)
                    }
                    return $txt
                }
            },
            @{
                Pattern   = '(?m)^(\s*)enableTexturedLods\s*=\s*true\b'
                Note      = 'enableTexturedLods=false'
                Transform = { param($txt, $m) [regex]::Replace($txt, '(?m)^(\s*)enableTexturedLods\s*=\s*true\b', '${1}enableTexturedLods = false', 1) }
            },
            @{
                Pattern   = '(?m)^(\s*)lodChunkRenderDistanceRadius\s*=\s*(\d+)'
                Note      = 'lodChunkRenderDistanceRadius=32'
                Transform = {
                    param($txt, $m)
                    if ([int]$m.Groups[2].Value -gt 32) {
                        return [regex]::Replace($txt, '(?m)^(\s*)lodChunkRenderDistanceRadius\s*=\s*\d+', '${1}lodChunkRenderDistanceRadius = 32', 1)
                    }
                    return $txt
                }
            }
        )
    } else {
        # 標準/高画質モード: 3Dレールは維持、影二重描画のみ無効化 + DH スレッド上限のみ適正化
        Update-RegexConfigFile (Join-Path $InstPath "config\mtr.json") "config/mtr.json" @(
            @{
                Pattern   = '"disableShadowsForShaders"\s*:\s*false\b'
                Note      = 'disableShadowsForShaders=true (3Dレールは維持)'
                Transform = { param($txt, $m) [regex]::Replace($txt, '"disableShadowsForShaders"\s*:\s*false\b', '"disableShadowsForShaders": true') }
            }
        )

        $targetDhThreads = [Math]::Min(4, [Math]::Max(2, [int][Math]::Floor($cpuThreads / 4)))
        Update-RegexConfigFile (Join-Path $InstPath "config\DistantHorizons.toml") "config/DistantHorizons.toml" @(
            @{
                Pattern   = '(?m)^(\s*)numberOfThreads\s*=\s*(\d+)'
                Note      = ("numberOfThreads={0}" -f $targetDhThreads)
                Transform = {
                    param($txt, $m)
                    if ([int]$m.Groups[2].Value -gt 4) {
                        return [regex]::Replace($txt, '(?m)^(\s*)numberOfThreads\s*=\s*\d+', ('${1}numberOfThreads = ' + $targetDhThreads), 1)
                    }
                    return $txt
                }
            },
            @{
                Pattern   = '(?m)^(\s*)threadRunTimeRatio\s*=\s*"([0-9.]+)"'
                Note      = 'threadRunTimeRatio="0.5"'
                Transform = {
                    param($txt, $m)
                    $curRatio = 0.0
                    if ([double]::TryParse($m.Groups[2].Value, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$curRatio)) {
                        if ($curRatio -gt 0.75) {
                            return [regex]::Replace($txt, '(?m)^(\s*)threadRunTimeRatio\s*=\s*"[^"]+"', '${1}threadRunTimeRatio = "0.5"', 1)
                        }
                    }
                    return $txt
                }
            }
        )
    }
}

function Parse-MemSizeToGb([string]$ArgsText, [string]$FlagName) {
    $m = [regex]::Match($ArgsText, "(?:^|\s)-${FlagName}(\d+(?:\.\d+)?)([gGmMkK])")
    if (-not $m.Success) { return $null }
    $val = [double]$m.Groups[1].Value
    $unit = $m.Groups[2].Value.ToLower()
    if ($unit -eq "m") { return $val / 1024.0 }
    if ($unit -eq "k") { return $val / (1024.0 * 1024.0) }
    return $val
}

function Test-JvmArgsIssues([string]$ArgsText, $MaxMemGb, [double]$RamGb) {
    $issues = @()
    if ([string]::IsNullOrWhiteSpace($ArgsText)) { $ArgsText = "" }

    if ($ArgsText -match '-XX:\+DisableExplicitGC\b') {
        $issues += "危険: -XX:+DisableExplicitGC が設定されています (Distant Horizons / LWJGL のオフヒープ解放を阻害)"
    }
    if ($ArgsText -match '-XX:G1NewSizePercent=40\b' -or $ArgsText -match '-XX:InitiatingHeapOccupancyPercent=10\b') {
        $issues += "不適: サーバー用 Aikar フラグが設定されています (クライアントでカクつき・スワップの原因)"
    }
    if ($ramGb -le 18.0 -and $ArgsText -match '-XX:\+AlwaysPreTouch\b') {
        $issues += "注意: RAM 16GB以下で -XX:+AlwaysPreTouch が有効です (起動直後にメモリを強制確保してスワップを誘発)"
    }
    if ($null -ne $MaxMemGb) {
        if ($MaxMemGb -gt ($RamGb * 0.55)) {
            $issues += ("過剰割り当て: 最大メモリ {0:N1} GB は PC 物理 RAM ({1:N1} GB) の 55% 超です (スワップ発生の危険)" -f $MaxMemGb, $RamGb)
        } elseif ($MaxMemGb -lt 6.0) {
            $issues += ("不足気味: 最大メモリ {0:N1} GB は 6 GB 未満です (OOM・Full GC の危険)" -f $MaxMemGb)
        }
    }
    if ($ArgsText -notmatch '-XX:\+UseZGC\b' -and $ArgsText -notmatch '-XX:G1NewSizePercent=' -and $ArgsText -notmatch '-XX:MaxGCPauseMillis=') {
        $issues += "未調整: デフォルトの GC 設定です (定期的な GC カクつきの原因)"
    }
    return $issues
}

function Invoke-JvmArgsCheck([string]$InstPath, $HwInfo) {
    Write-Host ""
    Write-Host "--- JVM / メモリ設定診断 ---" -ForegroundColor Cyan
    $ramGb = [double]$HwInfo.RamGb

    if ($ramGb -le 12.0) {
        $recMaxGb = 6
        $recMinGb = 3
        $recGcName = "G1GC チューニング (RAM 12GB以下向け)"
        $recArgsOnly = "-XX:+UseG1GC -XX:+UnlockExperimentalVMOptions -XX:G1NewSizePercent=20 -XX:G1ReservePercent=15 -XX:MaxGCPauseMillis=20 -XX:G1HeapRegionSize=16M -XX:InitiatingHeapOccupancyPercent=35 -XX:+ParallelRefProcEnabled -XX:+UseStringDeduplication"
        $recFullArgs = "-Xmx6G -Xms3G $recArgsOnly"
        $recCfArgs = "-Xms3G $recArgsOnly"
    } elseif ($ramGb -le 18.0) {
        $recMaxGb = 8
        $recMinGb = 4
        $recGcName = "G1GC チューニング (RAM 16GB向け)"
        $recArgsOnly = "-XX:+UseG1GC -XX:+UnlockExperimentalVMOptions -XX:G1NewSizePercent=20 -XX:G1ReservePercent=15 -XX:MaxGCPauseMillis=20 -XX:G1HeapRegionSize=16M -XX:InitiatingHeapOccupancyPercent=35 -XX:+ParallelRefProcEnabled -XX:+UseStringDeduplication"
        $recFullArgs = "-Xmx8G -Xms4G $recArgsOnly"
        $recCfArgs = "-Xms4G $recArgsOnly"
    } else {
        $recMaxGb = 12
        $recMinGb = 6
        $recGcName = "Java 21 Generational ZGC (RAM 24GB以上向け)"
        $recArgsOnly = "-XX:+UseZGC -XX:+ZGenerational -XX:SoftMaxHeapSize=10G -XX:+AlwaysPreTouch -XX:+UseStringDeduplication"
        $recFullArgs = "-Xmx12G -Xms6G $recArgsOnly"
        $recCfArgs = "-Xms6G $recArgsOnly"
    }

    $recMaxMb = $recMaxGb * 1024
    $recMinMb = $recMinGb * 1024

    # ランチャー種別の検出
    $launcherType = "other"
    $launcherLabel = "その他 / Modrinth App"
    $cfgFilePath = $null
    $curArgs = ""
    $curMaxGb = $null
    $curDisplay = "(未取得)"
    $officialProfileKey = $null
    $officialProfileName = $null

    $cfPath = Join-Path $InstPath "minecraftinstance.json"
    $prismParentCfg = Join-Path (Split-Path $InstPath -Parent) "instance.cfg"
    $prismSelfCfg = Join-Path $InstPath "instance.cfg"
    $officialMcDir = Join-Path $env:APPDATA ".minecraft"
    $officialLpPath = Join-Path $officialMcDir "launcher_profiles.json"

    $normInst = ""
    try { $normInst = [System.IO.Path]::GetFullPath($InstPath).TrimEnd('\') } catch { $normInst = $InstPath.TrimEnd('\') }

    if (Test-Path -LiteralPath $cfPath) {
        $launcherType = "curseforge"
        $launcherLabel = "CurseForge"
        $cfgFilePath = $cfPath
        try {
            $cfObj = Get-Content -LiteralPath $cfPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($cfObj.allocatedMemory) { $curMaxGb = [double]$cfObj.allocatedMemory / 1024.0 }
            if ($cfObj.javaArgsOverride) { $curArgs = [string]$cfObj.javaArgsOverride }
            $maxStr = if ($null -ne $curMaxGb) { ("{0:N1} GB ({1} MB)" -f $curMaxGb, $cfObj.allocatedMemory) } else { "デフォルト" }
            $argsStr = if ($curArgs) { $curArgs } else { "(デフォルト G1GC)" }
            $curDisplay = "メモリ: $maxStr / 引数: $argsStr"
        } catch {}
    } elseif ((Test-Path -LiteralPath $prismParentCfg) -or (Test-Path -LiteralPath $prismSelfCfg)) {
        $launcherType = "prism"
        $launcherLabel = "Prism Launcher"
        $cfgFilePath = if (Test-Path -LiteralPath $prismParentCfg) { $prismParentCfg } else { $prismSelfCfg }
        try {
            $pLines = [System.IO.File]::ReadAllLines($cfgFilePath, [System.Text.Encoding]::UTF8)
            $pMax = $null; $pMin = $null; $pArgs = ""
            foreach ($pl in $pLines) {
                if ($pl -match '^MaxMemAlloc=(.*)$') { $pMax = $Matches[1].Trim() }
                elseif ($pl -match '^MinMemAlloc=(.*)$') { $pMin = $Matches[1].Trim() }
                elseif ($pl -match '^JvmArgs=(.*)$') { $pArgs = $Matches[1].Trim() }
            }
            if ($pMax -match '^\d+$') { $curMaxGb = [double]$pMax / 1024.0 }
            $curArgs = $pArgs
            $maxStr = if ($null -ne $curMaxGb) { ("{0:N1} GB ({1} MB)" -f $curMaxGb, $pMax) } else { "グローバル設定" }
            $argsStr = if ($curArgs) { $curArgs } else { "(デフォルト/グローバル)" }
            $curDisplay = "メモリ: $maxStr / 引数: $argsStr"
        } catch {}
    } elseif (Test-Path -LiteralPath $officialLpPath) {
        $normOfficial = ""
        try { $normOfficial = [System.IO.Path]::GetFullPath($officialMcDir).TrimEnd('\') } catch { $normOfficial = $officialMcDir.TrimEnd('\') }
        try {
            $lpObj = Get-Content -LiteralPath $officialLpPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($lpObj.profiles) {
                $matchedKey = $null
                $neoforgeKey = $null
                foreach ($prop in $lpObj.profiles.PSObject.Properties) {
                    $pv = $prop.Value
                    $gd = ""
                    if ($pv.gameDir) {
                        try { $gd = [System.IO.Path]::GetFullPath($pv.gameDir).TrimEnd('\') } catch { $gd = ([string]$pv.gameDir).TrimEnd('\') }
                    }
                    if ($gd -and $gd.Equals($normInst, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $matchedKey = $prop.Name
                        break
                    }
                    if ($pv.lastVersionId -and ([string]$pv.lastVersionId -match 'neoforge')) {
                        if (-not $neoforgeKey) { $neoforgeKey = $prop.Name }
                    }
                }
                if (-not $matchedKey -and $normInst.Equals($normOfficial, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $matchedKey = $neoforgeKey
                }
                if ($matchedKey) {
                    $launcherType = "official"
                    $launcherLabel = "公式 Minecraft ランチャー"
                    $cfgFilePath = $officialLpPath
                    $officialProfileKey = $matchedKey
                    $targetProf = $lpObj.profiles.PSObject.Properties[$matchedKey].Value
                    $officialProfileName = if ($targetProf.name) { [string]$targetProf.name } else { $matchedKey }
                    $curArgs = if ($targetProf.javaArgs) { [string]$targetProf.javaArgs } else { "" }
                    $curMaxGb = Parse-MemSizeToGb $curArgs "Xmx"
                    $argsStr = if ($curArgs) { $curArgs } else { "(未設定)" }
                    $curDisplay = "プロフィール [$officialProfileName] / 引数: $argsStr"
                }
            }
        } catch {}
    }

    Write-Host ("  検出ランチャー: {0}" -f $launcherLabel) -ForegroundColor Gray
    Write-Host ("  現在設定: {0}" -f $curDisplay) -ForegroundColor Gray
    Write-Host ("  推奨方式: {0} (最大 {1} GB / 最小 {2} GB)" -f $recGcName, $recMaxGb, $recMinGb) -ForegroundColor Cyan

    $issues = @(Test-JvmArgsIssues -ArgsText $curArgs -MaxMemGb $curMaxGb -RamGb $ramGb)
    if ($issues.Count -gt 0) {
        foreach ($iss in $issues) {
            Write-Host ("  [要見直し] {0}" -f $iss) -ForegroundColor Yellow
        }
    } elseif ($launcherType -ne "other") {
        Write-Host "  [良好] JVM 引数に大きな問題は見つかりませんでした。" -ForegroundColor Green
    }

    Write-Host ""
    Write-Host "  【コピペ用 推奨 JVM 引数】" -ForegroundColor Cyan
    if ($launcherType -eq "official" -or $launcherType -eq "other") {
        Write-Host ("    公式ランチャー用 (-Xmx/-Xms 込み):") -ForegroundColor Gray
        Write-Host ("      {0}" -f $recFullArgs) -ForegroundColor White
    }
    if ($launcherType -eq "prism" -or $launcherType -eq "other") {
        Write-Host ("    Prism / Modrinth 等 (メモリ欄: 最小 {0} MB / 最大 {1} MB):" -f $recMinMb, $recMaxMb) -ForegroundColor Gray
        Write-Host ("      {0}" -f $recArgsOnly) -ForegroundColor White
    }
    if ($launcherType -eq "curseforge") {
        Write-Host ("    CurseForge (メモリ割り当て: {0} MB / 追加の Java 引数):" -f $recMaxMb) -ForegroundColor Gray
        Write-Host ("      {0}" -f $recCfArgs) -ForegroundColor White
    }

    if ($issues.Count -gt 0 -and $launcherType -in @("official", "prism", "curseforge") -and (-not $DryRun)) {
        $javawRunning = @(Get-Process -Name "javaw" -ErrorAction SilentlyContinue).Count -gt 0
        if ($javawRunning) {
            Write-Host ""
            Write-Host "  [スキップ] Minecraft (javaw) が起動中のため、ランチャー設定の自動書き換えを中止しました。" -ForegroundColor Yellow
            Write-Host "             ゲームとランチャーを終了してから再実行するか、上記を手動で設定してください。" -ForegroundColor Yellow
            return
        }
        Write-Host ""
        $ansJvm = Read-Host "  ランチャーのJVM引数を推奨設定に自動適用しますか？ (既存設定は .bak 保存) [y/N]"
        if ($ansJvm -match '^[Yy]') {
            $bakPath = "{0}.bak_{1}" -f $cfgFilePath, (Get-Date -Format "yyyyMMdd_HHmmss")
            Copy-Item -LiteralPath $cfgFilePath -Destination $bakPath -Force
            try {
                if ($launcherType -eq "official") {
                    $lpRaw = [System.IO.File]::ReadAllText($cfgFilePath, [System.Text.Encoding]::UTF8)
                    $lpObj = $lpRaw | ConvertFrom-Json
                    $prof = $lpObj.profiles.PSObject.Properties[$officialProfileKey].Value
                    if ($prof.PSObject.Properties["javaArgs"]) {
                        $prof.javaArgs = $recFullArgs
                    } else {
                        $prof | Add-Member -NotePropertyName "javaArgs" -NotePropertyValue $recFullArgs
                    }
                    Write-Utf8NoBom $cfgFilePath ($lpObj | ConvertTo-Json -Depth 20)
                    Write-Host ("  [完了] 公式ランチャー [{0}] の JVM 引数を更新しました。(バックアップ: {1})" -f $officialProfileName, (Split-Path $bakPath -Leaf)) -ForegroundColor Green
                } elseif ($launcherType -eq "prism") {
                    $lines = [System.IO.File]::ReadAllLines($cfgFilePath, [System.Text.Encoding]::UTF8)
                    $kvTargets = [ordered]@{
                        "OverrideMemory"   = "true"
                        "MinMemAlloc"      = "$recMinMb"
                        "MaxMemAlloc"      = "$recMaxMb"
                        "OverrideJavaArgs" = "true"
                        "JvmArgs"          = $recArgsOnly
                    }
                    $foundKeys = @{}
                    $outLines = @()
                    foreach ($line in $lines) {
                        $matchedK = $null
                        foreach ($k in $kvTargets.Keys) {
                            if ($line -match ("^{0}=" -f [regex]::Escape($k))) {
                                $matchedK = $k
                                break
                            }
                        }
                        if ($matchedK) {
                            $outLines += ("{0}={1}" -f $matchedK, $kvTargets[$matchedK])
                            $foundKeys[$matchedK] = $true
                        } else {
                            $outLines += $line
                        }
                    }
                    foreach ($k in $kvTargets.Keys) {
                        if (-not $foundKeys.ContainsKey($k)) {
                            $outLines += ("{0}={1}" -f $k, $kvTargets[$k])
                        }
                    }
                    Write-Utf8NoBom $cfgFilePath ($outLines -join "`n")
                    Write-Host ("  [完了] Prism Launcher の instance.cfg を更新しました。(バックアップ: {0})" -f (Split-Path $bakPath -Leaf)) -ForegroundColor Green
                } elseif ($launcherType -eq "curseforge") {
                    $cfRaw = [System.IO.File]::ReadAllText($cfgFilePath, [System.Text.Encoding]::UTF8)
                    $cfObj = $cfRaw | ConvertFrom-Json
                    if ($cfObj.PSObject.Properties["isMemoryOverride"]) { $cfObj.isMemoryOverride = $true } else { $cfObj | Add-Member -NotePropertyName "isMemoryOverride" -NotePropertyValue $true }
                    if ($cfObj.PSObject.Properties["allocatedMemory"]) { $cfObj.allocatedMemory = $recMaxMb } else { $cfObj | Add-Member -NotePropertyName "allocatedMemory" -NotePropertyValue $recMaxMb }
                    if ($cfObj.PSObject.Properties["javaArgsOverride"]) { $cfObj.javaArgsOverride = $recCfArgs } else { $cfObj | Add-Member -NotePropertyName "javaArgsOverride" -NotePropertyValue $recCfArgs }
                    Write-Utf8NoBom $cfgFilePath ($cfObj | ConvertTo-Json -Depth 100)
                    Write-Host ("  [完了] CurseForge の minecraftinstance.json を更新しました。(バックアップ: {0})" -f (Split-Path $bakPath -Leaf)) -ForegroundColor Green
                }
                Write-Host "  ※ランチャーが起動中の場合は、一度再起動してからゲームを起動してください。" -ForegroundColor Gray
            } catch {
                Copy-Item -LiteralPath $bakPath -Destination $cfgFilePath -Force
                Write-Host ("  [失敗] 自動適用に失敗したためバックアップから復元しました: {0}" -f $_.Exception.Message) -ForegroundColor Red
            }
        }
    }
}

# config 同期後の自動修復・RAM別最適化・JVM診断
Repair-MythsAndLegendsConfig $InstancePath
if (-not $SkipOptimize) {
    $hwInfo = Get-PcHardwareInfo
    Invoke-ClientPerfOptimization -InstPath $InstancePath -ProfileArg $PerfProfile -HwInfo $hwInfo
    Invoke-JvmArgsCheck -InstPath $InstancePath -HwInfo $hwInfo
}

# 最終依存関係チェック（今回の退避フォルダにあれば自動復元）
$missingDeps = @()
if ((Test-Path -LiteralPath $modsDir) -and (-not $DryRun)) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $presentJars = @(Get-ChildItem -LiteralPath $modsDir -File -Filter "*.jar")
    $providedAll = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $reqMap = @{}
    foreach ($pj in $presentJars) {
        $pm = Get-ModMetadata $pj.FullName
        foreach ($mid in $pm.Provided) { [void]$providedAll.Add($mid) }
        if ($pm.Required.Count -gt 0) { $reqMap[$pj.Name] = @($pm.Required) }
    }

    $backupByModId = @{}
    if (Test-Path -LiteralPath $BackupRoot) {
        Get-ChildItem -LiteralPath $BackupRoot -Recurse -File -Filter "*.jar" | ForEach-Object {
            $bm = Get-ModMetadata $_.FullName
            foreach ($mid in $bm.Provided) {
                if (-not $backupByModId.ContainsKey($mid)) { $backupByModId[$mid] = $_.FullName }
            }
        }
    }

    $changed = $true
    while ($changed) {
        $changed = $false
        foreach ($srcName in @($reqMap.Keys)) {
            foreach ($dep in @($reqMap[$srcName])) {
                if (-not $providedAll.Contains($dep) -and $backupByModId.ContainsKey($dep)) {
                    $bp = $backupByModId[$dep]
                    $backupByModId.Remove($dep)
                    $leaf = Split-Path $bp -Leaf
                    $dest = Join-Path $modsDir $leaf
                    if ((Test-Path -LiteralPath $bp) -and -not (Test-Path -LiteralPath $dest)) {
                        Move-Item -LiteralPath $bp -Destination $dest -Force
                        Write-Host ("  [依存自動復元] {0} (要求元: {1} -> {2})" -f $leaf, $srcName, $dep) -ForegroundColor Green
                        $bm = Get-ModMetadata $dest
                        foreach ($mid in $bm.Provided) { [void]$providedAll.Add($mid) }
                        if ($bm.Required.Count -gt 0) { $reqMap[$leaf] = @($bm.Required) }
                        $changed = $true
                    }
                }
            }
        }
    }

    foreach ($srcName in ($reqMap.Keys | Sort-Object)) {
        foreach ($dep in ($reqMap[$srcName] | Sort-Object)) {
            if (-not $providedAll.Contains($dep)) {
                $missingDeps += "$srcName -> $dep"
            }
        }
    }
}

if (-not $DryRun) {
    $newState = @{
        updated_at         = $manifest.updated_at
        mods               = $newModsMap
        resourcepacks      = $newRpMap
        config_bundle_sha1 = $newConfigBundleSha1
    }
    $newState | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $StatePath -Encoding UTF8
}

Write-Host ""
if ($allFailed.Count -gt 0 -or $missingDeps.Count -gt 0) {
    Write-Host "========================================================" -ForegroundColor Red
    Write-Host "  [警告] 同期は完了しましたが、未解決の問題があります！" -ForegroundColor Red
    if ($allFailed.Count -gt 0) {
        Write-Host ("  - ダウンロード失敗 ({0} 件): 次回再実行で自動リトライします" -f $allFailed.Count) -ForegroundColor Yellow
        foreach ($f in $allFailed) { Write-Host ("      * {0}" -f $f) -ForegroundColor Yellow }
    }
    if ($missingDeps.Count -gt 0) {
        Write-Host ("  - 不足している依存MOD ({0} 件):" -f $missingDeps.Count) -ForegroundColor Yellow
        foreach ($md in $missingDeps) { Write-Host ("      * {0}" -f $md) -ForegroundColor Yellow }
    }
    Write-Host "  -> これらを解決してから Minecraft を起動してください。" -ForegroundColor Red
    Write-Host "========================================================" -ForegroundColor Red
} else {
    Write-Host "========================================================" -ForegroundColor Green
    Write-Host "  同期完了！Minecraft を起動してサーバーへ接続できます！" -ForegroundColor Green
    Write-Host "========================================================" -ForegroundColor Green
}
