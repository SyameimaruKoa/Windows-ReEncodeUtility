<#
.SYNOPSIS
    動画ファイルを一括で再エンコードするPowerShellスクリプトじゃ。
.DESCRIPTION
    FFmpegを利用して、ドラッグ＆ドロップされた動画ファイルを一括で再エンコードする。
    対話形式での詳細な設定、テンプレートの利用、高品質な中間ファイルの作成、
    さらにチャプターや字幕に基づいた分割保存が可能じゃ。
    PS CameraのSBS左右交換プロファイルでは、外部4ch WAVの自動同期と2音声トラック合成を選べる。
    メインメニューの外部音声同期モードなら映像を再エンコードせず音声だけ合成できる。
    音声のみエンコードモードでは映像をコピーし、音声トラックだけを再エンコードする。
    使用トラック（全て／一部）と処理方法（全てエンコード／一部エンコード＋残りパススルー／全てパススルー）を個別に選べる。
    エンコード設定は get-ffmpegOptions.ps1 で行うぞ。
    音声同期で音が一致しない場合は手動オフセットを選択する。
.PARAMETER QsvDefaultDepth
    QSVのasync_depthをFFmpeg既定値（未指定）で実行する。メニュー選択項目は追加しない。
.PARAMETER ShowHelp
    -h または -help で詳しい使い方を表示する。パス未指定でも表示する。
.PARAMETER Path
    処理対象の動画ファイルまたはフォルダのパスじゃ。複数指定も可能じゃぞ。
.NOTES
    このスクリプトの実行には、ffmpeg, ffprobe や各種外部エンコーダーが必要じゃ。
    `config.user.psd1` に各ツールのパスを正しく設定しておくのじゃぞ。
#>
#requires -Version 5.1
[CmdletBinding()]
param (
    [switch]$QsvDefaultDepth,
    [switch]$ClearEncodeCapabilityCache,
    [Alias('h', 'help')]
    [switch]$ShowHelp,
    [Parameter(ValueFromPipeline = $true, ValueFromRemainingArguments = $true, HelpMessage = "処理対象のファイルまたはフォルダのパスを入力せい。")]
    [string[]]$Path
)
if (-not (Get-Variable -Name IsWindows -Scope Global -ErrorAction SilentlyContinue)) {
    $global:IsWindows = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
    $global:IsLinux = -not $global:IsWindows
    $global:IsMacOS = $false
}

#region ヘルプ表示
if ($ShowHelp -or $args -contains "-h" -or $args -contains "--help" -or -not $Path -or $Path.Count -eq 0) {
    Get-Help $MyInvocation.MyCommand.Path -Detailed
    exit
}
#endregion

# 入力パスを先に絶対パス化してから、スクリプト自身のフォルダへカレントディレクトリを移動する
$Path = @($Path | ForEach-Object {
        $p = $_.Trim('"', "'")
        if (-not [string]::IsNullOrWhiteSpace($p)) {
            if ([System.IO.Path]::IsPathRooted($p)) { $p } else { Join-Path (Get-Location).ProviderPath $p }
        }
    })

# PSScriptRootの確実な取得
$global:ScriptDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($global:ScriptDir)) {
    if ($MyInvocation.MyCommand.Path) {
        $global:ScriptDir = [System.IO.Path]::GetDirectoryName($MyInvocation.MyCommand.Path)
    }
    elseif ($MyInvocation.MyCommand.Definition) {
        $global:ScriptDir = [System.IO.Path]::GetDirectoryName($MyInvocation.MyCommand.Definition)
    }
    else {
        $global:ScriptDir = Get-Location
    }
}
if (-not [string]::IsNullOrEmpty($global:ScriptDir)) {
    Set-Location -LiteralPath $global:ScriptDir
}

#region 初期設定とヘルパー関数

function Resolve-DeinterlaceFilter {
    param([string]$filter)
    if ($filter -match 'nnedi') {
        $weightsFile = Join-Path $global:ScriptDir 'nnedi3_weights.bin'
        if (-not (Test-Path -LiteralPath $weightsFile)) {
            Write-Host 'nnedi用ウェイトファイル(nnedi3_weights.bin)をダウンロードします...' -ForegroundColor Cyan
            try {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                Invoke-WebRequest -Uri 'https://raw.githubusercontent.com/dubhater/vapoursynth-nnedi3/master/src/nnedi3_weights.bin' -OutFile $weightsFile -UseBasicParsing
                Write-Host 'ダウンロード完了しました。' -ForegroundColor Green
            }
            catch {
                Write-Host "ダウンロード失敗。bwdifベースへフォールバックします: $_" -ForegroundColor Yellow
                if ($filter -match 'fieldmatch') { return 'fieldmatch,decimate' }
                return 'bwdif'
            }
        }
        # 正規表現の -replace を使わず、パス文字列をFFmpegフィルター用にエスケープする
        $escapedWeights = $weightsFile.Replace('\', '/').Replace(':', '\:')
        
        if ($filter -eq 'nnedi') {
            return "nnedi=weights='$escapedWeights'"
        }
        elseif ($filter -eq 'fieldmatch,nnedi,decimate') {
            # fieldmatchで救済できなかったコーミングフレームのみをnnediで補完し、その後間引く
            return "fieldmatch,nnedi=weights='$escapedWeights':deint=interlaced,decimate"
        }
    }
    return $filter
}

# 文字コードの問題を回避するため、コンソールのエンコーディングをUTF-8に設定じゃ
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

$global:CtrlCRequested = $false

# --- 設定ファイルの読み込み ---
# Linux では専用設定があれば優先し、無ければ従来の config.user.psd1 を使う
$configFileName = if ($IsWindows) { "config.user.psd1" } else { "config.user.linux.psd1" }
$configFilePath = Join-Path $global:ScriptDir $configFileName
if (-not (Test-Path $configFilePath) -and $configFileName -ne "config.user.psd1") {
    $configFilePath = Join-Path $global:ScriptDir "config.user.psd1"
    $configFileName = "config.user.psd1"
}
if (-not (Test-Path $configFilePath)) {
    Write-Error "設定ファイル ($configFileName) が見つからぬ！話にならんわ！"
    Read-Host "何かキーを押して終了"; exit 1
}
$global:Settings = Import-PowerShellDataFile -Path $configFilePath
if (-not $global:Settings.VaapiDevicePath) { $global:Settings.VaapiDevicePath = "/dev/dri/renderD128" }
$global:Settings.TemplateDir = Join-Path $global:ScriptDir 'Profiles'
$global:Settings.EncodingTemplateDir = Join-Path $global:Settings.TemplateDir 'Encoding'
$global:Settings.FilterTemplateDir = Join-Path $global:Settings.TemplateDir 'Filters'
$global:AppCacheDir = Join-Path $global:ScriptDir '.cache'

function Ensure-Directory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $Path -Force
    }
}

Ensure-Directory -Path $global:Settings.TemplateDir
Ensure-Directory -Path $global:Settings.EncodingTemplateDir
Ensure-Directory -Path $global:Settings.FilterTemplateDir
Ensure-Directory -Path $global:AppCacheDir

# 一時ファイルは必ずプロジェクトフォルダ内（.cache\tmp）に作る。
# プロジェクト外のパスに対して書き込み・削除を行わないための統一ルール。
$global:AppTempDir = Join-Path $global:AppCacheDir 'tmp'
Ensure-Directory -Path $global:AppTempDir

# --- エンコード能力キャッシュ／フォールバック共通モジュール ---
$encodeFallbackModulePath = Join-Path $global:ScriptDir 'Modules\EncodeFallback.ps1'
if (Test-Path -LiteralPath $encodeFallbackModulePath) {
    . $encodeFallbackModulePath
    if ($ClearEncodeCapabilityCache) {
        Clear-EncodeCapabilityCache
        Write-Host "エンコード能力キャッシュをクリアしました。" -ForegroundColor Cyan
    }
}
else {
    Write-Host "[WARN] Modules\EncodeFallback.ps1 が見つからないため、拡張フォールバックを無効化します。" -ForegroundColor Yellow
}

# --- HWフィルター自動置換モジュール ---
$hwFilterResolverPath = Join-Path $global:ScriptDir 'Modules\HardwareFilterResolver.ps1'
if (Test-Path -LiteralPath $hwFilterResolverPath) {
    . $hwFilterResolverPath
}
else {
    Write-Host "[WARN] Modules\HardwareFilterResolver.ps1 が見つからないため、HWフィルター自動置換を無効化します。" -ForegroundColor Yellow
}

# --- 3:2プルダウン／逆テレシネ判定の共通モジュール ---
$telecineDetectorPath = Join-Path $global:ScriptDir 'Modules\TelecineDetector.ps1'
if (Test-Path -LiteralPath $telecineDetectorPath) {
    . $telecineDetectorPath
}
else {
    Write-Host "[WARN] Modules\TelecineDetector.ps1 が見つからないため、3:2判定は従来の検出にフォールバックします。" -ForegroundColor Yellow
}

# --- 中間ファイル／チップ優先共通モジュール ---
$intermediateHardwarePath = Join-Path $global:ScriptDir 'Modules\IntermediateHardware.ps1'
if (Test-Path -LiteralPath $intermediateHardwarePath) {
    . $intermediateHardwarePath
}
else {
    Write-Host "[WARN] Modules\IntermediateHardware.ps1 が見つからないため、プラットフォーム向け・中間ファイルのHW設定が使えません。" -ForegroundColor Yellow
}

# --- 依存スクリプトの確認 ---
$optionsScriptPath = Join-Path $global:ScriptDir "get-ffmpegOptions.ps1"
if (-not (Test-Path $optionsScriptPath)) {
    Write-Error "エンコードオプション設定スクリプト (get-ffmpegOptions.ps1) が見つからぬ！話にならんわ！"
    Read-Host "何かキーを押して終了"; exit 1
}

#region ロギング基盤
$global:LogFilePath = $null

function Initialize-LogFile {
    param([string]$OutputDir)
    $logFileName = "re-encode-log-$((Get-Date).ToString('yyyyMMdd-HHmmss')).log"
    $global:LogFilePath = Join-Path $OutputDir $logFileName
    $ffmpegVer = "不明"
    try { $ffmpegVer = (& $global:Settings.FfmpegPath -version 2>&1 | Select-Object -First 1).ToString() } catch {}
    $header = @"
================================================================
  動画再エンコード ログ
  日時          : $(Get-Date -Format "yyyy-MM-dd HH:mm:ss")
  コンピューター: $([System.Environment]::MachineName)
  ユーザー      : $([System.Environment]::UserName)
  OS            : $([System.Environment]::OSVersion.VersionString)
  PowerShell    : $($PSVersionTable.PSVersion)
  設定ファイル  : $configFileName
  ffmpeg        : $ffmpegVer
================================================================
"@
    $header | Out-File -LiteralPath $global:LogFilePath -Encoding utf8 -Force
    Write-Log "ログファイル: $($global:LogFilePath)"
    return $global:LogFilePath
}

function Write-Log {
    param(
        [string]$Message,
        [switch]$NoTimestamp,
        [ValidateSet("INFO", "WARN", "ERROR", "DEBUG")]
        [string]$Level = "INFO"
    )
    $logMessage = if ($NoTimestamp) { $Message } else { "[{0}] [{1,-5}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message }
    switch ($Level) {
        "ERROR" { Write-Host $logMessage -ForegroundColor Red }
        "WARN" { Write-Host $logMessage -ForegroundColor Yellow }
        "DEBUG" { Write-Host $logMessage -ForegroundColor DarkGray }
        default { Write-Host $logMessage }
    }
    if ($global:LogFilePath) {
        try { $logMessage | Out-File -LiteralPath $global:LogFilePath -Append -Encoding utf8 } catch {}
    }
}

. (Join-Path $global:ScriptDir 'Modules/LosslessCut.ps1')
#endregion

#region メディア情報取得
function Get-MediaInfoString {
    param([string]$FilePath)
    $lines = @()
    try {
        $jsonStr = & $global:Settings.FfprobePath -v quiet -print_format json -show_format -show_streams "$FilePath" 2>$null | Out-String
        $json = $jsonStr | ConvertFrom-Json
        $fmt = $json.format
        $fileSize = [math]::Round([double]$fmt.size / 1MB, 2)
        $duration = [TimeSpan]::FromSeconds([double]$fmt.duration).ToString("hh\:mm\:ss\.ff")
        $bitrate = [math]::Round([double]$fmt.bit_rate / 1000)
        $lines += "ファイル    : $(Split-Path -Leaf $FilePath)"
        $lines += "パス        : $FilePath"
        $lines += "サイズ      : ${fileSize} MB"
        $lines += "長さ        : $duration"
        $lines += "ビットレート: ${bitrate} kbps"
        $lines += "フォーマット: $($fmt.format_long_name)"
        foreach ($s in $json.streams) {
            if ($s.codec_type -eq "video") {
                $lines += "映像        : $($s.codec_long_name) ($($s.codec_name)), $($s.width)x$($s.height), $($s.r_frame_rate) fps, pix_fmt=$($s.pix_fmt)"
            }
            elseif ($s.codec_type -eq "audio") {
                $abr = if ($s.bit_rate) { "$([math]::Round([double]$s.bit_rate / 1000)) kbps" } else { "N/A" }
                $lines += "音声        : $($s.codec_long_name) ($($s.codec_name)), $($s.sample_rate) Hz, $($s.channel_layout), $abr"
            }
        }
    }
    catch { $lines += "メディア情報の取得に失敗: $_" }
    return ($lines -join "`n")
}
function Get-AudioMappingFamily {
    param([string]$FilePath)
    try {
        $jsonStr = & $global:Settings.FfprobePath -v quiet -print_format json -show_streams -select_streams a:0 "$FilePath" 2>$null | Out-String
        if ([string]::IsNullOrWhiteSpace($jsonStr)) { return "" }
        $json = $jsonStr | ConvertFrom-Json
        if (-not $json.streams -or $json.streams.Count -eq 0) { return "" }

        $stream = $json.streams[0]
        $layout = $stream.channel_layout
        $channels = $stream.channels

        if (-not $layout) {
            $layout = "unknown"
        }

        # Ambisonics layout mapping (mapping family 2)
        if ($layout -match 'ambisonic') {
            $validAmbisonicChannels = @(1, 4, 9, 16, 25, 36, 49, 64, 81, 100, 121, 144, 169, 196, 225)
            if ($channels -in $validAmbisonicChannels) {
                return "-mapping_family 2"
            } else {
                return "-mapping_family 255"
            }
        }

        # Non-standard or unknown layout mappings with 3+ channels (mapping family 255)
        $standardLayouts = @("mono", "stereo", "2.1", "3.0", "3.0(back)", "4.0", "quad", "5.0", "5.0(side)", "5.1", "5.1(side)", "6.0", "6.0(front)", "hexagonal", "6.1", "6.1(back)", "6.1(front)", "7.0", "7.0(front)", "7.1", "7.1(wide)", "7.1(wide-side)", "octagonal")

        if ($channels -gt 2) {
            if ($layout -eq "unknown" -or $layout -eq "unspecified" -or $layout -notin $standardLayouts) {
                return "-mapping_family 255"
            }
        }
    }
    catch {
        # Silent failure, fallback to default behavior
    }
    return ""
}

function Get-InputDuration {
    param([string]$FilePath)
    try {
        $durationStr = & $global:Settings.FfprobePath -v quiet -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$FilePath" 2>$null
        return [double]$durationStr
    }
    catch { return 0 }
}

function ConvertTo-CutSeconds {
    # カット位置入力を秒へ変換する。解釈できない場合は $null。
    # 対応形式: 00:01:15.000 / 01:15 / 75.5 (秒) / 4500f (フレーム、要fps)
    param([string]$Value, [double]$Fps = 0)
    $v = $Value.Trim()
    if (-not $v) { return $null }
    if ($v -match '^(\d+(?:\.\d+)?)f$') {
        if ($Fps -le 0) { return $null }
        return [double]$Matches[1] / $Fps
    }
    if ($v -match '^\d+(?:\.\d+)?$') {
        return [double]::Parse($v, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($v -match '^(?:(\d+):)?(\d+):(\d+(?:\.\d+)?)$') {
        $hours = if ($Matches[1]) { [double]$Matches[1] } else { 0 }
        $minutes = [double]$Matches[2]
        $seconds = [double]::Parse($Matches[3], [System.Globalization.CultureInfo]::InvariantCulture)
        if ($seconds -ge 60) { return $null }
        if ($Matches[1] -and $minutes -ge 60) { return $null }
        return $hours * 3600 + $minutes * 60 + $seconds
    }
    return $null
}

function Test-IsInterlaced {
    param([string[]]$Paths)
    foreach ($p in $Paths) {
        $file = $p.Trim('"')
        if (Test-Path -LiteralPath $file -PathType Container) {
            $file = (Get-ChildItem -LiteralPath $file -File -Include *.mp4, *.mkv, *.avi, *.mov, *.ts, *.m2ts, *.iso -Recurse | Select-Object -First 1).FullName
        }
        if ($file -and (Test-Path -LiteralPath $file -PathType Leaf)) {
            if (Get-Command Get-TelecineAssessment -ErrorAction SilentlyContinue) {
                $script:LastTelecineAssessment = Get-TelecineAssessment -File $file -FFmpegExecutable $global:Settings.FfmpegPath -FFprobeExecutable $global:Settings.FfprobePath -Frames 180 -Full $false
                return [bool]$script:LastTelecineAssessment.IsInterlaced
            }
            $fieldOrder = & $global:Settings.FfprobePath -v error -select_streams v:0 -show_entries stream=field_order -of default=noprint_wrappers=1:nokey=1 "$file" 2>$null | Out-String
            if ($fieldOrder.Trim() -match '^(tb|bt|tt|bb)$') {
                return $true
            }
            # Check frame attributes directly for interlaced metadata
            $frameCheck = & $global:Settings.FfprobePath -v error -select_streams v:0 -show_frames -show_entries frame=interlaced_frame -read_intervals "%+#50" "$file" 2>$null | Out-String
            if ($frameCheck -match 'interlaced_frame=1') {
                return $true
            }
            # Some DVD/ISO and MPEG2 streams are flagged progressive but actually interlaced/telecined
            # Let's perform a fast idet scan across a few hundred frames
            $idetTest = & $global:Settings.FfmpegPath -hide_banner -i "$file" -filter:v idet -frames:v 500 -an -f null - 2>&1 | Select-String "Multi frame detection" | Select-Object -Last 1 | Out-String
            if ($idetTest -match 'TFF:\s+(?<tff>\d+)\s+BFF:\s+(?<bff>\d+)') {
                if ([int]$Matches.tff -gt 0 -or [int]$Matches.bff -gt 0) {
                    return $true
                }
            }
        }
    }
    return $false
}
#endregion

#region プロセス実行・エンコード実行
function Initialize-FFmpegUsageMonitor {
    if ($script:UsageMonitorInitialized) { return [bool]('ReEncodeUtility.FFmpegUsageMonitor' -as [type]) }
    # FFmpegUsageMonitor は pdh.dll / kernel32.dll の P/Invoke に依存するため Windows 専用
    if (-not $IsWindows) {
        $script:UsageMonitorInitialized = $true
        return $false
    }
    $script:UsageMonitorInitialized = $true
    try {
        if (-not ('ReEncodeUtility.FFmpegUsageMonitor' -as [type])) {
            Add-Type -Path (Join-Path $global:ScriptDir 'Modules/FFmpegUsageMonitor.cs') -ErrorAction Stop
        }
        return $true
    }
    catch {
        Write-Log "FFmpeg使用率監視を初期化できません: $_" -Level 'WARN'
        return $false
    }
}

function Start-FFmpegUsageMonitor {
    param([System.Diagnostics.Process]$Process)
    try {
        return [ReEncodeUtility.FFmpegUsageMonitor]::new($Process.Handle, $Process.Id, 500)
    }
    catch {
        Write-Log "FFmpeg使用率監視を開始できません: $_" -Level 'WARN'
        return $null
    }
}

function Write-FFmpegUsageReport {
    param($Monitor)
    if (-not $Monitor) { return }
    try {
        $report = $Monitor.Finish()
        Write-Log ("[FFmpeg CPU/GPU使用率]`n" + ($report -join "`n"))
    }
    catch {
        Write-Log "FFmpeg使用率を記録できません: $_" -Level 'WARN'
    }
}

function Invoke-ExternalProcess {
    param(
        [string]$FilePath,
        [string]$Arguments,
        [string]$Label = ""
    )
    if ($Label) { Write-Log $Label }
    Write-Log "[CMD] `"$FilePath`" $Arguments" -Level "DEBUG"
    $stderrFile = Join-Path ($global:AppTempDir) "re-enc-stderr-$([System.IO.Path]::GetRandomFileName())"
    $stdoutFile = Join-Path ($global:AppTempDir) "re-enc-stdout-$([System.IO.Path]::GetRandomFileName())"
    $monitor = $null
    try {
        $monitorEnabled = ($FilePath -eq $global:Settings.FfmpegPath) -and (Initialize-FFmpegUsageMonitor)
        $startParams = @{
            FilePath = $FilePath
            ArgumentList = $Arguments
            PassThru = $true
            NoNewWindow = $true
            RedirectStandardOutput = $stdoutFile
            RedirectStandardError = $stderrFile
        }
        if (-not $monitorEnabled) { $startParams.Wait = $true }
        $proc = Start-Process @startParams
        if ($monitorEnabled) {
            $null = $proc.Handle
            $monitor = Start-FFmpegUsageMonitor -Process $proc
            $proc.WaitForExit()
            Write-FFmpegUsageReport -Monitor $monitor
        }
        $stdout = ""; $stderr = ""
        if (Test-Path $stdoutFile) { $stdout = (Get-Content -LiteralPath $stdoutFile -Raw -ErrorAction SilentlyContinue) }
        if (Test-Path $stderrFile) { $stderr = (Get-Content -LiteralPath $stderrFile -Raw -ErrorAction SilentlyContinue) }
        if ($stdout -and $stdout.Trim()) { Write-Log "[stdout]`n$($stdout.TrimEnd())" -Level "DEBUG" }
        if ($stderr -and $stderr.Trim()) {
            $lvl = if ($proc.ExitCode -ne 0) { "ERROR" } else { "DEBUG" }
            Write-Log "[stderr]`n$($stderr.TrimEnd())" -Level $lvl
        }
        $lvl2 = if ($proc.ExitCode -ne 0) { "ERROR" } else { "DEBUG" }
        Write-Log "終了コード: $($proc.ExitCode)" -Level $lvl2
        return @{ ExitCode = $proc.ExitCode; StdOut = $stdout; StdErr = $stderr }
    }
    finally {
        # Ctrl+C 等で中断された場合、別プロセスの ffmpeg が残らぬよう終了させる
        if ($proc -and -not $proc.HasExited) {
            try { $proc.Kill($true) } catch {}
        }
        if ($monitor) { $monitor.Dispose() }
        Remove-Item -LiteralPath $stderrFile, $stdoutFile -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-FfmpegEncode {
    param(
        [string]$Arguments,
        [double]$DurationSeconds = 0
    )
    $ffmpegPath = $global:Settings.FfmpegPath
    Write-Log "[CMD] `"$ffmpegPath`" $Arguments" -Level "DEBUG"
    $progressFile = Join-Path ($global:AppTempDir) "ffprogress-$([System.IO.Path]::GetRandomFileName())"
    $stderrFile = Join-Path ($global:AppTempDir) "re-enc-stderr-$([System.IO.Path]::GetRandomFileName())"
    $stdoutFile = Join-Path ($global:AppTempDir) "re-enc-stdout-$([System.IO.Path]::GetRandomFileName())"
    $monitorEnabled = Initialize-FFmpegUsageMonitor
    $monitor = $null
    $startTime = Get-Date
    try {
        $fullArgs = "$Arguments -progress `"$progressFile`""
        $proc = Start-Process -FilePath $ffmpegPath -ArgumentList $fullArgs `
            -PassThru -NoNewWindow `
            -RedirectStandardOutput $stdoutFile `
            -RedirectStandardError $stderrFile
        # 終了後にExitCodeを確実に取得するためハンドルをキャッシュする
        $null = $proc.Handle
        if ($monitorEnabled) { $monitor = Start-FFmpegUsageMonitor -Process $proc }
        $startPos = $null
        $totalSizeVal = 0.0
        $maxBitrateVal = 0.0
        $lastFlushedSize = 0.0
        $lastFlushedFrame = 0.0
        $avgFrameSize = 0.0
        
        $guessBitrateBps = 3000000.0  # デフォルト3Mbps
        $fpsGuess = 30.0              # デフォルト30fps
        $inputPath = $null
        if ($Arguments -match '-i\s+"([^"]+)"') {
            $inputPath = $Matches[1]
        } elseif ($Arguments -match '-i\s+(\S+)') {
            $inputPath = $Matches[1]
        }
        if ($inputPath -and (Test-Path -LiteralPath $inputPath) -and $DurationSeconds -gt 0) {
            try {
                $inputSize = (Get-Item $inputPath).Length
                $inputBitrateBps = ($inputSize * 8) / $DurationSeconds
                # 圧縮率を約15%と仮定した推定ビットレート
                $guessBitrateBps = $inputBitrateBps * 0.15
                if ($guessBitrateBps -lt 500000) { $guessBitrateBps = 500000 } # 最小500kbps
                
                # 入力ビデオのフレームレートを取得
                $rFrameRate = & $global:Settings.FfprobePath -v quiet -select_streams v:0 -show_entries stream=r_frame_rate -of default=noprint_wrappers=1:nokey=1 "$inputPath" 2>$null
                if ($rFrameRate -match '^(\d+)/(\d+)$') {
                    $num = [double]$Matches[1]
                    $den = [double]$Matches[2]
                    if ($den -gt 0) { $fpsGuess = $num / $den }
                } elseif ($rFrameRate -as [double]) {
                    $fpsGuess = [double]$rFrameRate
                }
            } catch {}
        }
        
        try {
            Write-Log "DEBUG: HostName=$($Host.Name), WindowWidth=$($Host.UI.RawUI.WindowSize.Width), BufferWidth=$($Host.UI.RawUI.BufferSize.Width)" -Level "DEBUG"
        } catch {
            Write-Log "DEBUG: Failed to read console settings: $_" -Level "WARN"
        }
        if ($Arguments -match '\.(webm|mkv|mp4|mov)"?\s*$') {
            Write-Host "  ※注記: WebM/MKV/MP4等のコンテナは書込みバッファリングを行うため、容量や予測値の更新に遅延が生じる場合があります。" -ForegroundColor Yellow
        }
        while (-not $proc.HasExited) {
            Start-Sleep -Milliseconds 500
            if (Test-Path $progressFile) {
                try {
                    $progContent = Get-Content -LiteralPath $progressFile -ErrorAction SilentlyContinue
                    $outTimeLine = $progContent | Where-Object { $_ -match '^out_time=' } | Select-Object -Last 1
                    $speedLine = $progContent | Where-Object { $_ -match '^speed=' } | Select-Object -Last 1
                    $fpsLine = $progContent | Where-Object { $_ -match '^fps=' } | Select-Object -Last 1
                    $bitrateLine = $progContent | Where-Object { $_ -match '^bitrate=' } | Select-Object -Last 1
                    $totalSizeLine = $progContent | Where-Object { $_ -match '^total_size=' } | Select-Object -Last 1
                    $frameCountLine = $progContent | Where-Object { $_ -match '^frame=' } | Select-Object -Last 1
                    if ($outTimeLine) {
                        $outTime = (($outTimeLine -split '=', 2)[1]).Trim()
                        if ($outTime -match '^(\d{2}:\d{2}:\d{2}\.\d{3})\d*$') {
                            $outTime = $Matches[1]
                        }
                        $speed = "N/A"
                        if ($speedLine) {
                            $rawSpeed = (($speedLine -split '=', 2)[1]).Trim()
                            if ($rawSpeed -match '([\d\.]+)\s*x?') {
                                $speed = "{0:F2}x" -f [double]$Matches[1]
                            } else {
                                $speed = $rawSpeed
                            }
                        }
                        $fps = if ($fpsLine) { (($fpsLine -split '=', 2)[1]).Trim() } else { "N/A" }
                        $bitrate = if ($bitrateLine) { (($bitrateLine -split '=', 2)[1]).Trim() } else { "N/A" }
                        
                        if ($totalSizeLine) {
                            $rawSize = (($totalSizeLine -split '=', 2)[1]).Trim()
                            if ($rawSize -match '^\d+$') {
                                $totalSizeVal = [double]$rawSize
                            }
                        }
                        
                        $frameCount = 0.0
                        if ($frameCountLine) {
                            $rawFrame = (($frameCountLine -split '=', 2)[1]).Trim()
                            if ($rawFrame -match '^\d+$') {
                                $frameCount = [double]$rawFrame
                            }
                        }
                        
                        if ($totalSizeVal -gt 100KB -and $totalSizeVal -gt $lastFlushedSize) {
                            $lastFlushedSize = $totalSizeVal
                            if ($frameCount -gt 0) {
                                $lastFlushedFrame = $frameCount
                                $avgFrameSize = $lastFlushedSize / $lastFlushedFrame
                            }
                        }
                        
                        $formattedSize = "0 B"
                        if ($totalSizeVal -gt 0) {
                            if ($totalSizeVal -ge 1GB) { $formattedSize = "{0:F2} GB" -f ($totalSizeVal / 1GB) }
                            elseif ($totalSizeVal -ge 1MB) { $formattedSize = "{0:F2} MB" -f ($totalSizeVal / 1MB) }
                            elseif ($totalSizeVal -ge 1KB) { $formattedSize = "{0:F2} KB" -f ($totalSizeVal / 1KB) }
                            else { $formattedSize = "{0} B" -f $totalSizeVal }
                        }
                        
                        $pct = ""
                        # ビットレートの表記修正用
                        $formattedBitrate = "N/A"
                        if ($bitrate -match '([\d\.]+)\s*(k?bits/s|kbps|kb)') {
                            $num = [double]$Matches[1]
                            $unit = $Matches[2]
                            $formattedBitrate = "{0:F1} kbps" -f $num
                        } else {
                            $formattedBitrate = $bitrate
                        }
                        
                        $line1 = "  進捗: $outTime ($formattedSize) / 速度: $speed$pct / fps: $fps / bitrate: $formattedBitrate"
                        $line2 = "  予測: 計算中..."
                        
                        # 推定サイズ用のフォーマッタ定義
                        $formatEstSize = {
                            param([double]$bytes)
                            if ($bytes -lt 999.5) {
                                return "{0} B" -f [int][math]::Round($bytes)
                            }
                            $kb = $bytes / 1024
                            if ($kb -lt 999.995) {
                                return "{0:F2} KB" -f $kb
                            }
                            $mb = $kb / 1024
                            if ($mb -lt 999.995) {
                                return "{0:F2} MB" -f $mb
                            }
                            $gb = $mb / 1024
                            return "{0:F2} GB" -f $gb
                        }
                        
                        if ($DurationSeconds -gt 0 -and $outTime -ne "N/A") {
                            try {
                                $currentSec = [TimeSpan]::Parse($outTime).TotalSeconds
                                if ($currentSec -gt 0) {
                                    $progressRatio = $currentSec / $DurationSeconds
                                    $pct = " ({0:F1}%)" -f [Math]::Min(100, $progressRatio * 100)
                                    
                                    # ビットレート換算容量の計算
                                    $diffSizeStr = "0 B"
                                    $bitrateVal = 0.0
                                    $formattedBitrate = "N/A"
                                    if ($bitrate -match '([\d\.]+)\s*(k?bits/s|kbps|kb)') {
                                        $num = [double]$Matches[1]
                                        $unit = $Matches[2]
                                        $currentBitrateVal = if ($unit -match 'k') { $num * 1000 } else { $num }
                                        
                                        # 初期のヘッダースパイクを避けるため、100KB以上または1.5秒以上経過してからピークビットレートを追跡
                                        if ($totalSizeVal -gt 100KB -or $currentSec -gt 1.5) {
                                            if ($currentBitrateVal -gt $maxBitrateVal) {
                                                $maxBitrateVal = $currentBitrateVal
                                            }
                                        } else {
                                            $maxBitrateVal = $currentBitrateVal
                                        }
                                        
                                        $bitrateVal = if ($maxBitrateVal -gt 0) { $maxBitrateVal } else { $currentBitrateVal }
                                        
                                        # フレーム数ベースでの高精度サイズ推定
                                        if ($avgFrameSize -gt 0 -and $lastFlushedFrame -gt 0 -and $frameCount -ge $lastFlushedFrame) {
                                            $unflushedFrames = $frameCount - $lastFlushedFrame
                                            $estSizeVal = $lastFlushedSize + ($unflushedFrames * $avgFrameSize)
                                        } else {
                                            if ($frameCount -gt 0) {
                                                # 初回書き出し前は、推測ビットレートと入力ビデオのフレームレートから1フレームあたりのサイズを仮定
                                                # これにより、フレーム数/経過秒数の比率に応じて予測サイズも動的に微小更新されます
                                                $guessFrameSize = ($guessBitrateBps / 8) / $fpsGuess
                                                $estSizeVal = $frameCount * $guessFrameSize
                                            } else {
                                                $estSizeVal = ($guessBitrateBps / 8) * $currentSec
                                            }
                                        }
                                        
                                        # 差分（推定バッファサイズ）の計算
                                        $diffVal = [math]::Max(0.0, $estSizeVal - $totalSizeVal)
                                        $diffSizeStr = &$formatEstSize $diffVal
                                        
                                        $formattedBitrate = "{0:F1} kbps" -f $num
                                    } else {
                                        $formattedBitrate = $bitrate
                                    }
                                    
                                    $sizeDisplay = "$formattedSize + $diffSizeStr"
                                    $line1 = "  進捗: $outTime ($sizeDisplay) / 速度: $speed$pct / fps: $fps / bitrate: $formattedBitrate"
                                    
                                    $elapsedSec = ((Get-Date) - $startTime).TotalSeconds
                                    if ($progressRatio -gt 0.001 -and $elapsedSec -gt 0) {
                                        $remainingSec = ($elapsedSec / $progressRatio) - $elapsedSec
                                        if ($remainingSec -lt 0) { $remainingSec = 0 }
                                        
                                        $remainingTs = [TimeSpan]::FromSeconds($remainingSec)
                                        $remainingStr = $remainingTs.ToString('hh\:mm\:ss')
                                        $completionTime = (Get-Date).AddSeconds($remainingSec).ToString('HH:mm:ss')
                                        
                                        $predSizeStr = "N/A"
                                        $predBitrateStr = "N/A"
                                        
                                        $activeBitrate = if ($bitrateVal -gt 0) { $bitrateVal } else { $guessBitrateBps }
                                        if ($activeBitrate -gt 0) {
                                            # フレーム数ベースの推定から予測サイズと平均ビットレートを計算
                                            $predictedSize = ($estSizeVal / $currentSec) * $DurationSeconds
                                            $predSizeStr = &$formatEstSize $predictedSize
                                             
                                            $avgBitrateBps = ($predictedSize * 8) / $DurationSeconds
                                            if ($avgBitrateBps -ge 1000000) { $predBitrateStr = "{0:F2} Mbps" -f ($avgBitrateBps / 1000000) }
                                            elseif ($avgBitrateBps -ge 1000) { $predBitrateStr = "{0:F2} kbps" -f ($avgBitrateBps / 1000) }
                                            else { $predBitrateStr = "{0} bps" -f $avgBitrateBps }
                                        }
                                        
                                        $line2 = "  予測: [サイズ: $predSizeStr / 平均レート: $predBitrateStr] / 完了予定: $completionTime (残り: $remainingStr)"
                                    }
                                }
                            } catch {}
                        }
                        
                        try {
                            if ($null -ne $startPos) {
                                $pos = $Host.UI.RawUI.CursorPosition
                                $pos.Y = [math]::Max(0, $pos.Y - 1)
                                $pos.X = 0
                                $Host.UI.RawUI.CursorPosition = $pos
                            } else {
                                $startPos = $Host.UI.RawUI.CursorPosition
                            }
                        } catch {}
                        
                        $consoleWidth = 120
                        try {
                            if ($Host.UI.RawUI.WindowSize.Width -gt 0) {
                                $consoleWidth = $Host.UI.RawUI.WindowSize.Width
                            }
                        } catch {}
                        $maxWidth = [math]::Min(100, $consoleWidth - 5)
                        if ($maxWidth -lt 40) { $maxWidth = 40 }
                        $line1Sub = if ($line1.Length -gt $maxWidth) { $line1.Substring(0, $maxWidth) } else { $line1 }
                        $line2Sub = if ($line2.Length -gt $maxWidth) { $line2.Substring(0, $maxWidth) } else { $line2 }
                        $pad1 = [math]::Max(0, $maxWidth - $line1Sub.Length)
                        $pad2 = [math]::Max(0, $maxWidth - $line2Sub.Length)
                        Write-Host ($line1Sub + (" " * $pad1))
                        Write-Host ($line2Sub + (" " * $pad2)) -NoNewline
                    }
                }
                catch {}
            }
        }
        $proc.WaitForExit()
        $elapsed = (Get-Date) - $startTime
        try {
            if ($null -ne $startPos) {
                $pos = $Host.UI.RawUI.CursorPosition
                $pos.Y = [math]::Max(0, $pos.Y - 1)
                $pos.X = 0
                $Host.UI.RawUI.CursorPosition = $pos
            }
        } catch {}
        
        $finalSizeStr = "N/A"
        $finalBitrateStr = "N/A"
        if ($totalSizeVal -gt 0) {
            if ($totalSizeVal -ge 1GB) { $finalSizeStr = "{0:F2} GB" -f ($totalSizeVal / 1GB) }
            elseif ($totalSizeVal -ge 1MB) { $finalSizeStr = "{0:F2} MB" -f ($totalSizeVal / 1MB) }
            elseif ($totalSizeVal -ge 1KB) { $finalSizeStr = "{0:F2} KB" -f ($totalSizeVal / 1KB) }
            else { $finalSizeStr = "{0} B" -f $totalSizeVal }
            
            if ($DurationSeconds -gt 0) {
                $avgBitrateBps = ($totalSizeVal * 8) / $DurationSeconds
                if ($avgBitrateBps -ge 1MB) { $finalBitrateStr = "{0:F2} Mbps" -f ($avgBitrateBps / 1000000) }
                elseif ($avgBitrateBps -ge 1KB) { $finalBitrateStr = "{0:F2} kbps" -f ($avgBitrateBps / 1000) }
                else { $finalBitrateStr = "{0} bps" -f $avgBitrateBps }
            }
        }
        
        $finalLine1 = "  完了 (所要時間: $($elapsed.ToString('hh\:mm\:ss')))"
        $finalLine2 = "  出力サイズ: $finalSizeStr / 平均レート: $finalBitrateStr"
        $consoleWidth = 120
        try {
            if ($Host.UI.RawUI.WindowSize.Width -gt 0) {
                $consoleWidth = $Host.UI.RawUI.WindowSize.Width
            }
        } catch {}
        $maxWidth = [math]::Min(100, $consoleWidth - 5)
        if ($maxWidth -lt 40) { $maxWidth = 40 }
        $finalLine1Sub = if ($finalLine1.Length -gt $maxWidth) { $finalLine1.Substring(0, $maxWidth) } else { $finalLine1 }
        $finalLine2Sub = if ($finalLine2.Length -gt $maxWidth) { $finalLine2.Substring(0, $maxWidth) } else { $finalLine2 }
        $pad1 = [math]::Max(0, $maxWidth - $finalLine1Sub.Length)
        $pad2 = [math]::Max(0, $maxWidth - $finalLine2Sub.Length)
        
        Write-Host ($finalLine1Sub + (" " * $pad1))
        Write-Host ($finalLine2Sub + (" " * $pad2))
        Write-Log "エンコード所要時間: $($elapsed.ToString('hh\:mm\:ss'))"
        Write-FFmpegUsageReport -Monitor $monitor
        $stdout = ""; $stderr = ""
        if (Test-Path $stdoutFile) { $stdout = Get-Content -LiteralPath $stdoutFile -Raw -ErrorAction SilentlyContinue }
        if (Test-Path $stderrFile) { $stderr = Get-Content -LiteralPath $stderrFile -Raw -ErrorAction SilentlyContinue }
        if ($stderr -and $stderr.Trim()) {
            $sLines = ($stderr -split "`r?`n") | Where-Object {
                $_ -match '(Input #|Output #|Stream #|Stream mapping|frame=.*Lsize=|video:.*audio:)'
            }
            if ($sLines) { Write-Log "[ffmpeg サマリー]`n$($sLines -join "`n")" }

            # GPU/HW処理情報をログに記録
            # NOTE: Stream mappingの "(h264 (native) -> ...)" は実際のhwaccel使用有無を正確に表さないため、
            # 実行引数(-hwaccel/-c:v/hwdownload)を優先して判定する。
            $hwLines = ($stderr -split "`r?`n") | Where-Object {
                $_ -match '(hwaccel|Hardware|hw_device|Device type|Using auto|AMF|NVENC|QSV|VAAPI|VDPAU|CUDA|D3D11|Vulkan|VideoToolbox)'
            }

            $hwAccelType = ""
            if ($Arguments -match '(?:^|\s)-hwaccel\s+(\S+)') { $hwAccelType = $Matches[1] }

            $hwOutputFmt = ""
            if ($Arguments -match '(?:^|\s)-hwaccel_output_format\s+(\S+)') { $hwOutputFmt = $Matches[1] }

            $videoEncoder = ""
            if ($Arguments -match '(?:^|\s)-c:v\s+(\S+)') { $videoEncoder = $Matches[1] }

            $decodePath = if ($hwAccelType) { "GPU ($hwAccelType)" } else { "CPU" }
            $encodePath = if ($videoEncoder -match '_(amf|nvenc|qsv|vaapi|videotoolbox|vulkan|mf|d3d12va)') {
                "GPU ($($Matches[1]))"
            }
            else {
                "CPU"
            }

            $transferPath = @()
            if ($Arguments -match '(?:^|\s)-vf\s+"[^"]*hwdownload') { $transferPath += "GPU→CPU転送: 有効 (hwdownload)" }
            if ($Arguments -match '(?:^|\s)-vf\s+"[^"]*hwupload') { $transferPath += "CPU→GPU転送: 有効 (hwupload)" }

            $gpuInfo = @("  デコード: $decodePath / エンコード: $encodePath")
            if ($hwOutputFmt) { $gpuInfo += "  HW出力フォーマット: $hwOutputFmt" }
            if ($videoEncoder) { $gpuInfo += "  映像エンコーダー: $videoEncoder" }
            foreach ($tp in $transferPath) { $gpuInfo += "  $tp" }

            if ($hwLines -or $gpuInfo) {
                $logMsg = "[GPU/HW処理情報]"
                if ($hwLines) { $logMsg += "`n$($hwLines -join "`n")" }
                if ($gpuInfo) { $logMsg += "`n$($gpuInfo -join "`n")" }
                Write-Log $logMsg
            }

            $errLines = ($stderr -split "`r?`n") | Where-Object {
                $_ -match '(Error|Could not|Invalid|No such|Unknown|Unrecognized|not found)'
            }
            if ($errLines) { Write-Log "[ffmpeg エラー/警告]`n$($errLines -join "`n")" -Level "WARN" }
            $lvl = if ($proc.ExitCode -ne 0) { "ERROR" } else { "DEBUG" }
            Write-Log "[ffmpeg 全出力]`n$($stderr.TrimEnd())" -Level $lvl
        }
        $lvl2 = if ($proc.ExitCode -ne 0) { "ERROR" } else { "INFO" }
        Write-Log "ffmpeg 終了コード: $($proc.ExitCode)" -Level $lvl2
        return @{ ExitCode = $proc.ExitCode; StdOut = $stdout; StdErr = $stderr }
    }
    finally {
        # Ctrl+C 等で中断された場合、別プロセスの ffmpeg が残らぬよう終了させる
        if ($proc -and -not $proc.HasExited) {
            try { $proc.Kill($true) } catch {}
        }
        if ($monitor) { $monitor.Dispose() }
        Remove-Item -LiteralPath $stderrFile, $stdoutFile, $progressFile -Force -ErrorAction SilentlyContinue
    }
}
#endregion

#region UIユーティリティ
# キー読み取りを分離しておく（テストから差し替え可能にするため）
function Read-MenuKey {
    param([switch]$CatchControlC)
    if ($CatchControlC -and -not $IsWindows) {
        # Linux では Ctrl+C をシグナルではなくキー入力として受け取り、
        # メニュー側で Esc と同じキャンセル扱いにする。
        [Console]::TreatControlCAsInput = $true
        try {
            return $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        }
        finally {
            [Console]::TreatControlCAsInput = $false
        }
    }
    return $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
}

function Test-IsControlCKey {
    param($Key)
    if (-not $Key) { return $false }
    # Ctrl+C は VirtualKeyCode=67('C') + Control 修飾、または文字コード 3
    return ([int]$Key.Character -eq 3) -or
           ($Key.VirtualKeyCode -eq 67 -and ($Key.ControlKeyState -band
               [System.ConsoleModifiers]::Control))
}

function Clear-Screen {
    <#
    .SYNOPSIS
        画面をクリアする。Windows では従来どおり Clear-Host するが、
        Linux では画面全体を上書きせず末尾に空行を入れるだけにする。
    #>
    if (-not $IsWindows) { Write-Host ""; return }
    Clear-Host
}

function Clear-MenuLines {
    <#
    .SYNOPSIS
        メニューの再描画前に、直前に描画した行だけを消す。
        Windows では従来どおり Clear-Host するが、Linux では画面全体を消さない。
    #>
    param ([int]$Lines)
    if ($IsWindows -or $Lines -le 0) { return }
    for ($i = 0; $i -lt $Lines; $i++) {
        [Console]::Write("`e[1A`e[2K")
    }
    [Console]::Write("`e[G")
}

function Show-Menu {
    param ([string]$Title, [string[]]$Choices, [int]$DefaultIndex = 0, [switch]$NoClear)
    
    if (-not $NoClear) {
        if (Get-Command -Name 'Clear-Screen' -CommandType Function -ErrorAction SilentlyContinue) {
            Clear-Screen
        }
        elseif ($IsWindows) { Clear-Host }
    }
    
    $currentIndex = $DefaultIndex
    
    $titleLines = ($Title -split "`r?`n").Count + 1
    $menuLines = $Choices.Length
    $totalLines = $titleLines + $menuLines + 1 # 操作ヒント1行分
    $drawnLines = $titleLines + $menuLines + 2 # 操作ヒント前の空行とヒント行分

    try {
        $startY = $Host.UI.RawUI.CursorPosition.Y
        $windowHeight = $Host.UI.RawUI.WindowSize.Height
        if ($startY + $totalLines -ge $windowHeight - 2) {
            for ($i = 0; $i -lt $totalLines; $i++) { Write-Host "" }
            $pos = $Host.UI.RawUI.CursorPosition
            $pos.Y = [math]::Max(0, $pos.Y - $totalLines)
            $Host.UI.RawUI.CursorPosition = $pos
        }
    }
    catch {}

    $startPos = $Host.UI.RawUI.CursorPosition
    $firstDraw = $true

    # メニュー描画の最大幅を求めておき、背景色が綺麗に揃うようにする
    $maxLen = 0
    foreach ($c in $Choices) {
        $len = 0
        foreach ($char in $c.ToCharArray()) {
            if ([int]$char -ge 0x1000) { $len += 2 } else { $len += 1 }
        }
        if ($len -gt $maxLen) { $maxLen = $len }
    }
    $padTarget = $maxLen + 6 # " > " などの余白分

    function Write-MenuLine {
        param([int]$Index, [bool]$Selected)
        $text = $Choices[$Index]
        $line = if ($Selected) { " > $text" } else { "   $text" }
        $currentLen = 0
        foreach ($char in $line.ToCharArray()) {
            if ([int]$char -ge 0x1000) { $currentLen += 2 } else { $currentLen += 1 }
        }
        $paddedLine = $line + (" " * [math]::Max(0, $padTarget - $currentLen))
        if ($Selected) { Write-Host $paddedLine -ForegroundColor Black -BackgroundColor White }
        else { Write-Host $paddedLine }
    }

    $menuStartY = $startPos.Y + $titleLines
    $lastIndex = $currentIndex
    $incremental = $true

    # Ctrl+C で中断されたときは finally で選択行を消し、カーソルを安全な行へ移す。
    # Linux では ReadKey が Ctrl+C でブロックしたままになり、
    # 別キーを押すまで画面が更新されないため、ここで強制的に整える。
    $menuInterrupted = $false
    try {
    while ($true) {
        if ($firstDraw -or -not $incremental) {
            if (-not $firstDraw) {
                if ($IsWindows) { Clear-Host }
                elseif (Get-Command -Name 'Clear-MenuLines' -CommandType Function -ErrorAction SilentlyContinue) {
                    Clear-MenuLines -Lines $drawnLines
                }
                $startPos = $Host.UI.RawUI.CursorPosition
                $menuStartY = $startPos.Y + $titleLines
            }
            Write-Host "$Title`n"
            for ($i = 0; $i -lt $Choices.Length; $i++) {
                Write-MenuLine -Index $i -Selected ($i -eq $currentIndex)
            }
            Write-Host "`n[↑↓] 移動  [Enter] 決定  [Backspace] 一つ戻る  [Delete] 最初へ戻る  [Esc] 終了" -ForegroundColor DarkGray
            $firstDraw = $false
            $lastIndex = $currentIndex
            $incremental = $true
        }
        elseif ($lastIndex -ne $currentIndex) {
            try {
                [Console]::SetCursorPosition(0, $menuStartY + $lastIndex)
                Write-MenuLine -Index $lastIndex -Selected $false
                [Console]::SetCursorPosition(0, $menuStartY + $currentIndex)
                Write-MenuLine -Index $currentIndex -Selected $true
                [Console]::SetCursorPosition(0, $startPos.Y + $drawnLines)
                $lastIndex = $currentIndex
            }
            catch {
                $incremental = $false
                continue
            }
        }

        $key = $null
        try {
            $key = Read-MenuKey -CatchControlC
        }
        catch {
            # Ctrl+C 等で ReadKey が例外になった場合は中断として扱う
            if (-not $IsWindows) { $menuInterrupted = $true }
            throw
        }
        if ($null -eq $key) { $menuInterrupted = $true; break }
        # Ctrl+C はメニューをキャンセルしてスクリプト全体を終了する
        if (-not $IsWindows -and (Get-Command -Name 'Test-IsControlCKey' -CommandType Function -ErrorAction SilentlyContinue) -and (Test-IsControlCKey -Key $key)) {
            $global:CtrlCRequested = $true
            $global:MenuNav = ''; Write-Host ""; return -1
        }
        switch ($key.VirtualKeyCode) {
            38 { if ($currentIndex -gt 0) { $currentIndex-- } else { $currentIndex = $Choices.Length - 1 } }       # UpArrow: 先頭で末尾へ戻る
            40 { if ($currentIndex -lt ($Choices.Length - 1)) { $currentIndex++ } else { $currentIndex = 0 } } # DownArrow: 末尾で先頭へ戻る
            13 { $global:MenuNav = ''; Write-Host ""; return $currentIndex } # Enter
            27 { $global:MenuNav = ''; Write-Host ""; return -1 }     # Escape（終了）
            8  {
                if ($global:MenuBackHandler) {
                    $global:MenuNav = 'back'; Write-Host ""; return -2 # 戻る先が登録されている場合はCallerに任せる
                }
                # 戻る先が無い場合は同じメニューを再表示（キャンセルで終了しない）
                $currentIndex = $DefaultIndex
                continue
            }
            46 { $global:MenuNav = 'allback'; Write-Host ""; return -3 } # Delete（最初へ戻る）
        }
    }
    }
    finally {
        if ($menuInterrupted -and -not $IsWindows) {
            # 選択ハイライト行を消し、カーソルをメニュー末尾へ移して描画を確定させる
            if (Get-Command -Name 'Clear-MenuLines' -CommandType Function -ErrorAction SilentlyContinue) {
                Clear-MenuLines -Lines $drawnLines
            }
            Write-Host ""
            [Console]::Out.Flush()
        }
    }
}

# Show-Menuをグローバルに公開 (get-ffmpegOptions.ps1 からも利用するため)
Set-Item -Path function:global:Show-Menu -Value (Get-Item -LiteralPath function:Show-Menu).ScriptBlock
. (Join-Path $global:ScriptDir 'Modules/TemplateManager.ps1')

function Sanitize-FileName {
    param ([string]$Name)
    # 禁則文字を全角に置換するのじゃ
    return $Name -replace '\\', '＼' `
        -replace '/', '／' `
        -replace ':', '：' `
        -replace '\*', '＊' `
        -replace '\?', '？' `
        -replace '"', '”' `
        -replace '<', '＜' `
        -replace '>', '＞' `
        -replace '\|', '｜' `
        -replace '[\r\n]', '' # 改行も削除
}

function Select-DeinterlaceOption {
    <#
    .SYNOPSIS
        インターレース処理を行うかどうかの確認およびフィルター選択メニューを表示し、解決済みのフィルター文字列（または "None"）を返す。
    #>
    $filterValues = @("None", "fieldmatch,decimate", "fieldmatch,nnedi,decimate", "bwdif", "nnedi", "w3fdif", "decimate=cycle=5")

    $actionIndex = Show-Menu -Title "インターレース処理（解除・逆テレシネ等）を行いますか？" -Choices @(
        "行わない (スキップ)",
        "自動判定する (動画を解析して判定 ※時間がかかります)",
        "手動で選択する (解析をスキップして直接フィルター指定)"
    )

    $selectedFilter = "None"
    if ($actionIndex -eq 1) {
        Write-Host "インターレース判定を実行中..." -ForegroundColor Cyan
        $isInterlaced = (Get-Command Test-IsInterlaced -ErrorAction SilentlyContinue) -and (Test-IsInterlaced -Paths $script:Path)
        $assessment = $script:LastTelecineAssessment
        $evidenceLines = @()
        if ($assessment -and $assessment.Evidence) {
            $evidenceLines = @('判定根拠:', "  $($assessment.Verdict)（確信度 $($assessment.Confidence)%）") + @($assessment.Evidence -split "`n" | ForEach-Object { "  $_" })
            if ($assessment.RecommendedFilter) { $evidenceLines += "  処理候補: $($assessment.RecommendedFilter)" }
        }
        $titleSuffix = if ($evidenceLines.Count -gt 0) { "`n" + ($evidenceLines -join "`n") } else { '' }
        if ($isInterlaced) {
            $defaultIndex = if ($assessment -and $assessment.Telecine32) { 1 } else { 0 }
            $titleText = if ($assessment -and $assessment.Telecine32) { "ハードテレシネ(3:2)を検出しました。解除方法を選択してください。" } else { "インターレースが検出されました。解除方法を選択してください。" }
            $idx = Show-Menu -Title ($titleText + $titleSuffix) -DefaultIndex $defaultIndex -Choices @(
                "行わない",
                "fieldmatch,decimate (逆テレシネ: 通常のアニメ等に)",
                "fieldmatch,nnedi,decimate (逆テレシネ: 極高品質 ※重い)",
                "bwdif (実写/アニメ: 高品質で標準的な解除 ※現在推奨)",
                "nnedi (極高品質: 学習ウェイトDL必要 ※重い)",
                "w3fdif (実写等: 高速で標準的なインターレース解除 ※ビデオカメラ等に推奨)",
                "decimate=cycle=5 (30p由来の3:2重複を除去: fieldmatch不要)"
            )
            if ($idx -ge 0 -and $idx -lt $filterValues.Length) {
                $selectedFilter = $filterValues[$idx]
            }
        }
        else {
            $titleText = if ($assessment -and $assessment.Progressive32Mixed) {
                "一部区間でプログレッシブ3:2を検出しました（混在）。全編への適用は非3:2部分のコマ落ちに注意。"
            }
            elseif ($assessment -and $assessment.Progressive32) {
                "プログレッシブ3:2のフレーム重複を検出しました。3:2周期の除去を行いますか？"
            }
            else {
                "インターレースは検出されませんでした (プログレッシブ判定)。`n特定フレームの除去や強制インターレース解除を行いますか？"
            }
            $defaultIndex = if ($assessment -and $assessment.Progressive32) { 6 } else { 0 }
            $idx = Show-Menu -Title ($titleText + $titleSuffix) -DefaultIndex $defaultIndex -Choices @(
                "行わない",
                "fieldmatch,decimate (強制逆テレシネ: 通常)",
                "fieldmatch,nnedi,decimate (強制逆テレシネ: 極高品質 ※重い)",
                "bwdif (強制インターレース解除: 高品質)",
                "nnedi (強制インターレース解除: 極高品質 ※重い)",
                "w3fdif (強制インターレース解除: 標準・高速)",
                "decimate=cycle=5 (30p由来の3:2重複を除去: fieldmatch不要)"
            )
            if ($idx -ge 0 -and $idx -lt $filterValues.Length) {
                $selectedFilter = $filterValues[$idx]
            }
        }
    }
    elseif ($actionIndex -eq 2) {
        $idx = Show-Menu -Title "インターレース解除 / 逆テレシネフィルターを選択してください。" -Choices @(
            "行わない",
            "fieldmatch,decimate (逆テレシネ: 通常のアニメ等に)",
            "fieldmatch,nnedi,decimate (逆テレシネ: 極高品質 ※重い)",
            "bwdif (実写/アニメ: 高品質で標準的な解除 ※現在推奨)",
            "nnedi (極高品質: 学習ウェイトDL必要 ※重い)",
            "w3fdif (実写等: 高速で標準的なインターレース解除 ※ビデオカメラ等に推奨)",
            "decimate=cycle=5 (30p由来の3:2重複を除去: fieldmatch不要)"
        )
        if ($idx -ge 0 -and $idx -lt $filterValues.Length) {
            $selectedFilter = $filterValues[$idx]
        }
    }

    return Resolve-DeinterlaceFilter -filter $selectedFilter
}
#endregion

#region 外部エンコーダー関連
function Test-CommandExists {
    param ([string]$Command)
    if ([string]::IsNullOrWhiteSpace($Command)) { return $false }
    # パスとして存在するか、またはコマンドとして認識できるか (PATH環境変数含む)
    if (Test-Path $Command) { return $true }
    if (Get-Command $Command -ErrorAction SilentlyContinue) { return $true }
    return $false
}

function Get-EncoderPath {
    param ([string]$Type)
    # 設定ファイル(config.user.psd1)のキー名とマッピングする
    # qaac -> QaacPath, fdkaac -> FdkaacPath, nero -> NeroAacEncPath
    $configKey = "$($Type)Path"
    if ($Type -eq "nero") { $configKey = "NeroAacEncPath" }
    
    return $global:Settings[$configKey]
}

function Get-ExternalEncoderAvailability {
    <#
    .SYNOPSIS
        外部音声エンコーダー (qaac, nero, fdkaac) の存在をチェックし結果をハッシュテーブルで返す。
        結果はグローバルキャッシュされ、2回目以降は即座に返される。
    #>
    if ($global:ExternalEncoderCache) { return $global:ExternalEncoderCache }
    $result = @{ HasQaac = $false; HasNero = $false; HasFdkaac = $false }
    if ($global:Settings) {
        if ($global:Settings.QaacPath) { try { $null = Get-Command $global:Settings.QaacPath -ErrorAction Stop; $result.HasQaac = $true } catch {} }
        if ($global:Settings.NeroAacEncPath) { try { $null = Get-Command $global:Settings.NeroAacEncPath -ErrorAction Stop; $result.HasNero = $true } catch {} }
        if ($global:Settings.FdkaacPath) { try { $null = Get-Command $global:Settings.FdkaacPath -ErrorAction Stop; $result.HasFdkaac = $true } catch {} }
    }
    $global:ExternalEncoderCache = $result
    return $result
}

function Select-QaacOptions {
    <#
    .SYNOPSIS
        qaac音声品質選択メニューを表示し、Options/Description を含むハッシュテーブルを返す。
        キャンセル時は $null を返す。
    #>
    $qaacChoices = @("AAC-LC TVBR 91 (~192kbps)", "AAC-LC TVBR 73 (~160kbps)", "AAC-LC TVBR 64 (~128kbps)", "HE-AAC CVBR 80kbps (約20ms遅延)", "HE-AAC CVBR 64kbps (約20ms遅延)", "HE-AAC CVBR 48kbps (約20ms遅延)", "カスタム")
    $qaacIndex = Show-Menu -Title "qaac品質を選択 (LC=TVBR / HE=CVBR)`n※HE-AACは実測で約20msの音声遅延が発生します" -Choices $qaacChoices
    if ($qaacIndex -lt 0) { return $null }
    if ($qaacIndex -eq 6) {
        $profileChoices = @("AAC-LC (TVBR品質指定)", "HE-AAC (CVBRビットレート指定)")
        $pIndex = Show-Menu -Title "qaacプロファイルを選択" -Choices $profileChoices
        if ($pIndex -lt 0) { return $null }
        if ($pIndex -eq 0) {
            $tvbrVal = [int](Read-Host "TVBR値を入力 (0 ~ 127)")
            return @{ Type = "qaac"; Options = "--tvbr $tvbrVal"; Description = "qaac AAC-LC TVBR $tvbrVal" }
        }
        else {
            $cvbrVal = [int](Read-Host "CVBRビットレートを入力 (kbps, 例: 64)")
            return @{ Type = "qaac"; Options = "--he --cvbr $cvbrVal"; Description = "qaac HE-AAC CVBR ${cvbrVal}kbps (約20ms遅延)" }
        }
    }
    elseif ($qaacIndex -le 2) {
        $tvbrVal = @(91, 73, 64)[$qaacIndex]
        return @{ Type = "qaac"; Options = "--tvbr $tvbrVal"; Description = "qaac AAC-LC TVBR $tvbrVal" }
    }
    else {
        $cvbrVal = @(80, 64, 48)[$qaacIndex - 3]
        return @{ Type = "qaac"; Options = "--he --cvbr $cvbrVal"; Description = "qaac HE-AAC CVBR ${cvbrVal}kbps (約20ms遅延)" }
    }
}

function Select-NeroOptions {
    <#
    .SYNOPSIS
        Nero AAC品質選択メニューを表示し、Options/Description を含むハッシュテーブルを返す。
    #>
    $neroChoices = @("高品質 (-q 0.65)", "標準品質 (-q 0.50)", "通常品質 (-q 0.35)", "低品質 (-q 0.20)", "カスタム")
    $neroIndex = Show-Menu -Title "Nero AAC品質を選択 (≤-q0.40:HE / >-q0.40:LC 自動)" -Choices $neroChoices
    if ($neroIndex -lt 0) { return $null }
    $qVal = if ($neroIndex -eq 4) { [double](Read-Host "品質値を入力 (0.0 ~ 1.0)") } else { @(0.65, 0.50, 0.35, 0.20)[$neroIndex] }
    $heFlag = if ($qVal -le 0.40) { "-he " } else { "" }
    $profileName = if ($qVal -le 0.40) { "HE-AAC" } else { "AAC-LC" }
    return @{ Type = "nero"; Options = "${heFlag}-q $qVal"; Description = "Nero $profileName -q $qVal" }
}

function Select-FdkaacOptions {
    <#
    .SYNOPSIS
        fdkaac品質選択メニューを表示し、Options/Description を含むハッシュテーブルを返す。
    #>
    $fdkChoices = @("最高品質 (VBR 5)", "高品質 (VBR 4)", "標準品質 (VBR 3 / 約20ms遅延)", "低品質 (VBR 2 / 約20ms遅延)", "カスタム")
    $fdkIndex = Show-Menu -Title "fdkaac品質を選択 (≤VBR3:HE / ≥VBR4:LC 自動)`n※HE-AACは実測で約20msの音声遅延が発生します" -Choices $fdkChoices
    if ($fdkIndex -lt 0) { return $null }
    $vbrVal = if ($fdkIndex -eq 4) { [int](Read-Host "VBR値を入力 (1 ~ 5)") } else { @(5, 4, 3, 2)[$fdkIndex] }
    $heFlag = if ($vbrVal -le 3) { "-p 5 " } else { "" }
    $profileName = if ($vbrVal -le 3) { "HE-AAC (約20ms遅延)" } else { "AAC-LC" }
    return @{ Type = "fdkaac"; Options = "${heFlag}-m $vbrVal"; Description = "fdkaac $profileName VBR $vbrVal" }
}

function Select-OpusOptions {
    <#
    .SYNOPSIS
        Opus品質選択メニューを表示し、Options/Description を含むハッシュテーブルを返す。
    #>
    param([string[]]$BitrateChoices = @("192 kbps", "160 kbps", "128 kbps", "96 kbps", "64 kbps", "48 kbps", "カスタム"))
    $bitrateMap = @("192k", "160k", "128k", "96k", "64k", "48k")
    $opusIndex = Show-Menu -Title "Opusのビットレートを選択" -Choices $BitrateChoices
    if ($opusIndex -lt 0) { return $null }
    if ($opusIndex -ge $bitrateMap.Count) {
        $brVal = Read-Host "ビットレートを入力 (例: 32k)"
        return @{ Type = "internal"; Options = "-c:a libopus -b:a $brVal"; Description = "Opus: カスタムビットレート ($brVal)" }
    }
    $bitrate = $bitrateMap[$opusIndex]
    return @{ Type = "internal"; Options = "-c:a libopus -b:a $bitrate"; Description = "Opus: $($BitrateChoices[$opusIndex])" }
}

function Invoke-AudioEncoderFallback {
    <#
    .SYNOPSIS
        外部エンコーダー失敗時のフォールバック処理。
        ソース音声がコンテナ互換ならコピー、非互換なら音声除去を返す。
    #>
    param(
        [string]$InputFile,
        [string]$ContainerExtension,
        [string]$Reason = ""
    )
    if ($Reason) { Write-Log $Reason -Level "WARN" }
    $srcInfo = Get-SourceAudioInfo -FilePath $InputFile
    if ($srcInfo.CodecName -and (Test-AudioCodecCompatibility -CodecName $srcInfo.CodecName -ContainerExtension $ContainerExtension)) {
        Write-Log "ソース音声 ($($srcInfo.CodecName), $($srcInfo.BitrateKbps)kbps) は .$ContainerExtension と互換 → コピーモード" -Level "WARN"
        return @{ Options = "-c:a copy"; BitrateKbps = $srcInfo.BitrateKbps }
    }
    else {
        Write-Log "ソース音声 ($($srcInfo.CodecName)) は .$ContainerExtension と非互換 → 音声を除去します" -Level "WARN"
        return @{ Options = "-an"; BitrateKbps = 0 }
    }
}

function Test-HwAccelRelatedFailure {
    <#
    .SYNOPSIS
        ffmpegの標準エラー出力からHWアクセラレーション関連の失敗を検出する。
    #>
    param([string]$StdErr)
    if (-not $StdErr) { return $false }
    return ($StdErr -match 'Failed setup for format|hwaccel initialisation returned error|Error reinitializing filters|Device does not support.*VK_|hw_device_ctx.*failed|Cannot map.*surface|hwframe.*error|Error parsing filterchain.*(?:scale_qsv|vpp_qsv|scale_cuda|vpp_amf|scale_d3d11|scale_vulkan|scale_vaapi|scale_vt)=|Error initializing filter.*(?:scale_qsv|vpp_qsv|scale_cuda|vpp_amf|scale_d3d11|scale_vulkan|scale_vaapi|scale_vt)')
}

function Remove-HwAccelFromArgs {
    <#
    .SYNOPSIS
        ffmpegの引数文字列からHWアクセル関連のオプションを除去する。
        リトライ時にHWアクセルなしで再実行するために使用。
    #>
    param([string]$ArgString)
    $result = $ArgString
    # HWアクセルパラメータを除去 (順序: output_format → hwaccel → extra_hw_frames)
    $result = $result -replace '\s*-hwaccel_output_format\s+\S+', ''
    $result = $result -replace '\s*-hwaccel\s+\S+', ''
    $result = $result -replace '\s*-extra_hw_frames\s+\d+', ''
    # GPUフィルターをCPU版へ置換し、転送フィルターを除去してから再試行
    $result = [regex]::Replace($result, '(scale_qsv|vpp_qsv|scale_cuda|vpp_amf|scale_d3d11|scale_vulkan|scale_vaapi|scale_vt)=(?:w|width)=(-?\d+):(?:h|height)=([^:,\s`"]+)(?::format=[a-zA-Z0-9_]+)?', {
        param($match)
        return "scale=$($match.Groups[2].Value):$($match.Groups[3].Value)"
    })
    $result = $result -replace 'hwdownload,format=nv12,', ''
    $result = $result -replace ',hwdownload,format=nv12', ''
    $result = $result -replace '\s*-vf\s+"hwdownload,format=nv12"', ''
    $result = $result -replace '\s*-vf\s+""', ''
    return ($result -replace '\s{2,}', ' ').Trim()
}

function Convert-D3D11ScaleToCpuScale {
    param([string]$ArgString)
    $pattern = '(-vf\s+")scale_d3d11=width=(?<width>\d+):height=(?<height>[^:,"]+):format=[a-zA-Z0-9_]+(?:,hwdownload,format=nv12)?'
    return [regex]::Replace($ArgString, $pattern, {
        param($match)
        return "$($match.Groups[1].Value)hwdownload,format=nv12,scale=$($match.Groups['width'].Value):$($match.Groups['height'].Value)"
    })
}

function Invoke-QsvEncodeWithDepthFallback {
    param(
        [string]$Arguments,
        [double]$DurationSeconds = 0
    )

    $isQsvEncode = $Arguments -match '(?i)(?:^|\s)-c:v(?:\:0)?\s+\S+_qsv\b'
    if (-not $isQsvEncode) {
        return (Invoke-FfmpegEncode -Arguments $Arguments -DurationSeconds $DurationSeconds)
    }

    $depthMatch = [regex]::Match($Arguments, '(?i)(?:^|\s)-async_depth(?:\:\S+)?\s+(\S+)')
    if ($depthMatch.Success -or $script:QsvDefaultDepth) {
        if ($depthMatch.Success) {
            $mode = "手動指定 (async_depth=$($depthMatch.Groups[1].Value))"
        }
        else {
            $mode = 'FFmpeg既定値 (async_depth未指定)'
        }
        Write-Log "QSV非同期モード: $mode / エンコード開始"
        $result = Invoke-FfmpegEncode -Arguments $Arguments -DurationSeconds $DurationSeconds
        if ($result.ExitCode -eq 0) {
            Write-Log "QSV非同期モード: $mode / 正常完了"
        }
        else {
            Write-Log "QSV非同期モード: $mode / 失敗 (終了コード: $($result.ExitCode))" -Level 'WARN'
        }
        return $result
    }

    Write-Log 'QSV非同期モード: 高速化 (async_depth=24) / エンコード開始'
    $optimizedArgs = [regex]::Replace($Arguments, '(?i)(-c:v(?:\:0)?\s+\S+_qsv\b)', '$1 -async_depth 24')
    $result = Invoke-FfmpegEncode -Arguments $optimizedArgs -DurationSeconds $DurationSeconds
    if ($result.ExitCode -eq 0) {
        Write-Log 'QSV非同期モード: 高速化 (async_depth=24) / 正常完了'
        return $result
    }

    Write-Log "QSV非同期モード: 高速化 (async_depth=24) / 失敗 (終了コード: $($result.ExitCode))。FFmpeg既定値 (async_depth未指定) で再試行します。" -Level 'WARN'
    Write-Log 'QSV非同期モード: フォールバック (FFmpeg既定値、async_depth未指定) / エンコード開始'
    $result = Invoke-FfmpegEncode -Arguments $Arguments -DurationSeconds $DurationSeconds
    if ($result.ExitCode -eq 0) {
        Write-Log 'QSV非同期モード: フォールバック (FFmpeg既定値、async_depth未指定) / 正常完了'
    }
    else {
        Write-Log "QSV非同期モード: フォールバック (FFmpeg既定値、async_depth未指定) / 失敗 (終了コード: $($result.ExitCode))" -Level 'WARN'
    }
    return $result
}
function Get-EffectiveHwAccelOption {
    <#
    .SYNOPSIS
        HWデコード設定に対して、同系統のHWエンコーダー時のみ extra_hw_frames を抑制する。
    #>
    param(
        [string]$HwAccelOption,
        [string]$VideoOptions
    )

    if (-not $HwAccelOption) { return "" }

    $result = $HwAccelOption
    if ($result -notmatch '-extra_hw_frames\b') {
        $isCudaDecode = $result -match '-hwaccel\s+cuda\b'
        $isQsvDecode = $result -match '-hwaccel\s+qsv\b'
        $isAmfDecode = $result -match '-hwaccel\s+amf\b'
        $isVaapiDecode = $result -match '-hwaccel\s+vaapi\b'
        $isNvencEncode = $VideoOptions -match '-c:v\s+\S+_nvenc\b'
        $isQsvEncode = $VideoOptions -match '-c:v\s+\S+_qsv\b'
        $isAmfEncode = $VideoOptions -match '-c:v\s+\S+_amf\b'
        $isVaapiEncode = $VideoOptions -match '-c:v\s+\S+_vaapi\b'

        # 同じGPU系の入出力なら、初回から extra_hw_frames を付けず、必要時のみ再試行に回す
        # VAAPI は extra_hw_frames を付けると初期化に失敗することがあるため常に抑制する
        $shouldSkipExtraFrames = ($isCudaDecode -and $isNvencEncode) -or ($isQsvDecode -and $isQsvEncode) -or ($isAmfDecode -and $isAmfEncode) -or $isVaapiDecode -or $isVaapiEncode
        if (-not $shouldSkipExtraFrames) {
            $result += " -extra_hw_frames 64"
        }
    }

    return $result
}
function Get-VaapiDeviceOption {
    <#
    .SYNOPSIS
        VAAPI エンコーダを使うときに必要な -vaapi_device を返す（HW デコード側で既に指定されていれば空）。
    #>
    param(
        [string]$HwAccelOption,
        [string]$VideoOptions
    )
    if (($VideoOptions -match '-c:v(?::\w+)?\s+\S+_vaapi\b') -and ($HwAccelOption -notmatch '-vaapi_device')) {
        $device = if ($global:Settings -and $global:Settings.VaapiDevicePath) { $global:Settings.VaapiDevicePath } else { "/dev/dri/renderD128" }
        return "-vaapi_device $device"
    }
    return ""
}
# helper: set or replace -hwaccel_output_format in an arg string
function Set-HwAccelOutputFormat {
    param(
        [string]$ArgString,
        [string]$Format
    )
    if (-not $ArgString) { return "" }
    $res = $ArgString -replace '\s*-hwaccel_output_format\s+\S+', ''
    if ($Format) { $res = "$res -hwaccel_output_format $Format" }
    return ($res -replace '\s{2,}', ' ').Trim()
}
#endregion


function Test-FfmpegVideoFilter {
    param([string]$Name)
    if ($null -eq $script:AvailableVideoFilters) {
        $script:AvailableVideoFilters = @{}
    }
    if (-not $script:AvailableVideoFilters.ContainsKey($Name)) {
        $helpLines = @(& $global:Settings.FfmpegPath -hide_banner -h "filter=$Name" 2>$null)
        $header = '^Filter\s+' + [regex]::Escape($Name) + '\s*$'
        $available = $false
        foreach ($line in $helpLines) {
            if ($line -match $header) {
                $available = $true
                break
            }
        }
        $script:AvailableVideoFilters[$Name] = $available
        Write-Log "FFmpegフィルター: $Name (利用可: $available)" -Level "DEBUG"
    }
    return [bool]$script:AvailableVideoFilters[$Name]
}
function Test-HwFrameEncoderCompatibility {
    param([string]$FrameFormat, [string]$VideoOptions)
    if ($VideoOptions -notmatch '-c:v\s+([a-zA-Z0-9_]+)') { return $false }
    $encoder = $Matches[1]
    switch ($FrameFormat) {
        "qsv"          { return ($encoder -match '_qsv$') }
        "cuda"         { return ($encoder -match '_nvenc$') }
        "amf"          { return ($encoder -match '_amf$') }
        "d3d11"        { return ($encoder -match '_(amf|nvenc|mf)$') }
        "vulkan"       { return ($encoder -match '_vulkan$') }
        "vaapi"        { return ($encoder -match '_vaapi$') }
        "videotoolbox" { return ($encoder -match '_videotoolbox$') }
        default        { return $false }
    }
}

function Resolve-VideoFilterPipeline {
    param(
        [string]$HwAccelOption,
        [string]$VideoOptions,
        [string]$VideoFilter,
        [hashtable]$EncoderSettings,
        [string]$InputPath = ''
    )
    $result = @{ HwAccelOption = $HwAccelOption; Filter = $VideoFilter }
    $usingZeroCopyPath = $false
    $uploadDevice = [string]$EncoderSettings.IntermediateUploadDevice
    $pixelFormat = [string]$EncoderSettings.IntermediatePixelFormat
    $isVaapiEncode = ($VideoOptions -match '-c:v(?::\w+)?\s+\S+_vaapi\b')
    if ($uploadDevice -in @('vulkan', 'd3d12va')) {
        # GPUフレーム必須のAPIはフィルター処理後に選択した形式でアップロードする。
        if ($HwAccelOption) {
            Write-Log '中間ファイルのGPUフレーム転送: 指定ピクセル形式を維持するためCPUデコードを使用' -Level 'DEBUG'
        }
        $result.HwAccelOption = "-init_hw_device $uploadDevice=intermediate_encode -filter_hw_device intermediate_encode"
        $uploadFilter = "format=$pixelFormat,hwupload"
        $result.Filter = if ($VideoFilter) { "$VideoFilter,$uploadFilter" } else { $uploadFilter }
        return $result
    }
    if ($pixelFormat -and $HwAccelOption -match '-hwaccel_output_format\s+\S+') {
        # ソフトウェアフレーム形式を指定したとき、固定NV12転送による10-bit/4:4:4の損失を防ぐ。
        Write-Log "中間ファイルの指定ピクセル形式 ($pixelFormat) を維持するためCPUデコードを使用" -Level 'DEBUG'
        $result.HwAccelOption = ''
        return $result
    }
    # 16-bit RGBフィルター（アナグリフ等）はGPUからのnv12転送（8-bit化）を避ける。
    if ($VideoFilter -match '(?:^|,)format=gbrp16le\b') {
        if ($HwAccelOption) {
            Write-Log '16-bit RGBフィルター: 8-bitへの変換を防ぐためCPUデコードを使用' -Level 'DEBUG'
        }
        $result.HwAccelOption = ''
        # HWエンコーダは16-bit RGBを受け付けないため、フィルター末尾で8-bitへ変換する。
        # 明示的な10-bit指定 (-pix_fmt p010le等) がある場合はそちらを優先する。
        if ($VideoOptions -match '-c:v(?::\w+)?\s+\S+_(nvenc|qsv|amf|mf|vaapi|vulkan|d3d12va)\b' -and
            $VideoOptions -notmatch '-pix_fmt\s+(p010|p016)' -and
            $VideoFilter -notmatch '(?:^|,)format=(nv12|yuv420p|yuvj420p|p010le|p016le)(,hwupload)?\s*$') {
            $tailFormat = if ($isVaapiEncode) { 'format=nv12,hwupload' } else { 'format=nv12' }
            $result.Filter = "$VideoFilter,$tailFormat"
            Write-Log "16-bit RGBフィルター: HWエンコーダ向けに末尾で$tailFormatへ変換" -Level 'DEBUG'
        }
        return $result
    }
    if ($isVaapiEncode -and -not $HwAccelOption) {
        # VAAPI エンコーダは VAAPI surface のみを受け付ける。CPU デコード時は最後にアップロードする
        $uploadFilter = "format=nv12,hwupload"
        $result.Filter = if ($VideoFilter) { "$VideoFilter,$uploadFilter" } else { $uploadFilter }
        return $result
    }
    if (-not $HwAccelOption -or $HwAccelOption -notmatch '-hwaccel_output_format\s+(\S+)') { return $result }
    $frameFormat = $Matches[1]
    $scaleMatch = [regex]::Match([string]$VideoFilter, '^\s*scale=(?<w>\d+):(?<h>-2|-1|\d+)(?:,(?<tail>.*))?\s*$')
    $gpuFilter = ""
    $tail = ""
    if ($scaleMatch.Success) {
        $width = $scaleMatch.Groups['w'].Value
        $height = $scaleMatch.Groups['h'].Value
        $tail = $scaleMatch.Groups['tail'].Value
        if ($height -eq "-2") { $height = "trunc(ih*$width/iw/2)*2" }
        elseif ($height -eq "-1") { $height = "trunc(ih*$width/iw)" }
        $filterName = switch ($frameFormat) {
            "qsv"          { "scale_qsv" }
            "cuda"         { "scale_cuda" }
            "amf"          { "vpp_amf" }
            "d3d11"        { "scale_d3d11" }
            "vulkan"       { "scale_vulkan" }
            "vaapi"        { "scale_vaapi" }
            "videotoolbox" { "scale_vt" }
            default        { "" }
        }
        if ($frameFormat -eq 'qsv' -and -not (Test-FfmpegVideoFilter -Name 'scale_qsv') -and (Test-FfmpegVideoFilter -Name 'vpp_qsv')) {
            $filterName = 'vpp_qsv'
            Write-Log 'QSVスケーラー: scale_qsvが未搭載のためvpp_qsvを使用' -Level 'DEBUG'
        }
        if ($frameFormat -eq 'd3d11' -and $VideoOptions -match '-c:v\s+\S+_qsv\b') {
            # 従来はここで CPU リサイズに強制していた。実能力をプローブし、
            # 成功した場合のみ GPU フレームを維持する経路を採用する。
            $zeroCopyFilter = $null
            if (Get-Command Resolve-ZeroCopyScaleFilter -ErrorAction SilentlyContinue) {
                $zeroCopyFilter = Resolve-ZeroCopyScaleFilter -InputPath $InputPath -FrameFormat $frameFormat `
                    -Encoder 'qsv' -VideoFilter $VideoFilter -HwAccelOption $HwAccelOption -VideoOptions $VideoOptions
            }
            if ($zeroCopyFilter) {
                $gpuFilter = $zeroCopyFilter
                $usingZeroCopyPath = $true
                Write-Log "D3D11VA→QSV ゼロコピー経路を採用: $zeroCopyFilter" -Level "DEBUG"
            }
            $filterName = ''
        }
        if ($filterName -and (Test-FfmpegVideoFilter -Name $filterName)) {
            $gpuFilter = if ($filterName -eq "scale_d3d11") { "${filterName}=width=$width"+":height=$height"+":format=nv12" } else { "${filterName}=w=$width"+":h=$height" }
            Write-Log "GPUリサイズ: $gpuFilter ($frameFormat)" -Level "DEBUG"
        }
        else {
            if ($gpuFilter) {
                # ゼロコピー経路を採用済みのため、CPUリサイズのログは出さない
            }
            elseif ($frameFormat -eq "d3d11" -and $VideoOptions -match '-c:v\s+\S+_qsv\b') {
                Write-Log "D3D11VAデコードとQSVエンコードを維持し、検証済みのCPUリサイズを使用します" -Level "DEBUG"
            }
            elseif ($frameFormat -in @("dxva2", "dxva2_vld")) {
                Write-Log "DXVA2デコードを維持し、CPUのscaleへ転送します" -Level "DEBUG"
            }
            else {
                Write-Log "GPUリサイズ未対応: $frameFormat。CPUのscaleを使用" -Level "WARN"
            }
        }
    }

    $needsCpuFrames = -not (Test-HwFrameEncoderCompatibility -FrameFormat $frameFormat -VideoOptions $VideoOptions)
    if ($usingZeroCopyPath) {
        # プローブ済みのゼロコピー経路でのみ GPU→CPU 転送を抑制する。
        # 通常の scale_qsv 等の GPU フィルタでは encoder が非対応なら
        # 従来どおり hwdownload を挿入する必要がある（MF エンコーダ等）。
        $needsCpuFrames = $false
    }
    if ($gpuFilter) {
        $result.Filter = $gpuFilter
        if ($tail -or $needsCpuFrames) {
            $result.Filter += ",hwdownload,format=nv12"
            if ($tail) { $result.Filter += ",$tail" }
        }
    }
    elseif ($VideoFilter -and $VideoFilter -notmatch '^(scale_qsv|scale_cuda|vpp_amf|scale_d3d11|scale_vulkan|scale_vaapi|scale_vt)\b') {
        if ($VideoFilter -notmatch '^hwdownload\b') {
            $result.Filter = "hwdownload,format=nv12,$VideoFilter"
            Write-Log "GPU非対応の映像フィルター: CPUへ転送 ($VideoFilter)" -Level "DEBUG"
        }
    }
    elseif ($needsCpuFrames -and $VideoFilter -notmatch 'hwdownload') {
        $result.Filter = if ($VideoFilter) { "$VideoFilter,hwdownload,format=nv12" } else { "hwdownload,format=nv12" }
    }
    if ($isVaapiEncode -and $result.Filter -match 'hwdownload' -and $result.Filter -notmatch 'hwupload') {
        # CPU 側フィルターを通したフレームを VAAPI surface へ戻す
        $result.Filter += ",format=nv12,hwupload"
    }
    if ((Get-Command Resolve-HardwareFilterGraph -ErrorAction SilentlyContinue) -and $result.Filter -and $frameFormat -and $result.Filter -notmatch 'hwdownload') {
        $hwResolved = Resolve-HardwareFilterGraph -Filter $result.Filter -FrameFormat $frameFormat `
            -HwAccelOption $HwAccelOption -VideoOptions $VideoOptions -InputPath $InputPath
        $result.Filter = $hwResolved.Filter
        if ($hwResolved.Replacements.Count -gt 0) {
            foreach ($replacement in $hwResolved.Replacements) {
                Write-Log "[HWフィルター置換] $replacement" -Level 'DEBUG'
            }
        }
    }
    return $result
}

function Get-PlatformSourceFrameRate {
    param([string]$FilePath)

    try {
        $jsonStr = & $global:Settings.FfprobePath -v error -select_streams v:0 -show_entries stream=r_frame_rate,avg_frame_rate -of json "$FilePath" 2>$null | Out-String
        $json = $jsonStr | ConvertFrom-Json
        $stream = $json.streams | Select-Object -First 1
        if ($stream) {
            foreach ($field in @("r_frame_rate", "avg_frame_rate")) {
                $rate = [string]$stream.$field
                if ($rate -match '^(\d+)/(\d+)$') {
                    $numerator = [double]$Matches[1]
                    $denominator = [double]$Matches[2]
                    if ($denominator -gt 0 -and $numerator / $denominator -ge 1 -and $numerator / $denominator -le 240) {
                        return $rate
                    }
                }
            }
        }
    }
    catch {}
    return ""
}
function Add-PreservedFrameRateOption {
    param(
        [string[]]$Arguments,
        [string]$VideoOptions,
        [string]$ExtraArguments,
        [string]$VideoFilter,
        [bool]$ForceCfr = $false,
        [string]$SourceFrameRate = ""
    )
    $rateOptions = "$VideoOptions $ExtraArguments"
    if ($ForceCfr) {
        $hasExplicitRate = ($rateOptions -match '(?:^|\s)-r(?::v(?::\d+)?)?\s+' -or
            $rateOptions -match '(?:^|\s)-fpsmax(?::v(?::\d+)?)?\s+' -or
            $VideoFilter -match '(?:^|,)fps=')
        if (-not $hasExplicitRate -and $SourceFrameRate) {
            $Arguments += @("-r:v", $SourceFrameRate)
        }
        return @($Arguments + @("-fps_mode:v", "cfr"))
    }
    if ($rateOptions -notmatch '(?:^|\s)-(?:r(?:\:v(?:\:0)?)?|vsync|fps_mode(?:\:v(?:\:0)?)?)\s+' -and $VideoFilter -notmatch '(?:^|,)fps=') {
        return @($Arguments + @("-fps_mode:v", "passthrough"))
    }
    return $Arguments
}

#region ハードウェア検出・コーデックフィルタ

function Get-FilteredHwChoices {
    <#
    .SYNOPSIS
        ハードウェアスキャン結果に基づき、対応するHWエンコーダーのみの選択肢を返す。
        CPUは常に含まれる。
    .OUTPUTS
        @{ Choices = [string[]]; Keys = [string[]]; OriginalIndices = [int[]] }
    #>
    # Vulkan / D3D12VA / MF は通常・プラットフォームモードでは GPU 使用を保証できないため非表示。
    # 正当な GPU 経路は中間ファイル作成モードのみ（hwupload / -hw_encoding 1 を使用）。
    $allChoices = @("NVIDIA (NVENC)", "Intel (QSV)", "AMD (AMF)", "CPU (Software)")
    $allKeys = @("NVIDIA", "Intel", "AMD", "CPU")
    if (-not $IsWindows) {
        $allChoices += "VAAPI (Linux)"
        $allKeys += "VAAPI"
    }
    $hwInfo = $global:HardwareInfo

    $filteredChoices = @()
    $filteredKeys = @()
    $filteredIndices = @()

    for ($i = 0; $i -lt $allChoices.Length; $i++) {
        $show = $true
        if ($hwInfo) {
            switch ($allKeys[$i]) {
                "NVIDIA" { $show = $hwInfo.HasNvidia }
                "Intel" { $show = $hwInfo.HasIntel }
                "AMD" { $show = $hwInfo.HasAMD }
                "VAAPI" { $show = $hwInfo.HasVAAPI }
                "CPU" { $show = $true }
            }
        }
        if ($show) {
            $filteredChoices += $allChoices[$i]
            $filteredKeys += $allKeys[$i]
            $filteredIndices += $i
        }
    }

    return @{ Choices = $filteredChoices; Keys = $filteredKeys; OriginalIndices = $filteredIndices }
}

function Get-PlatformAvailableCodecs {
    <#
    .SYNOPSIS
        指定ハードウェアとプラットフォーム許可リストに基づき、利用可能なコーデック名の配列を返す。
    .OUTPUTS
        string[] - 利用可能なコーデック名 (例: @("H.264", "H.265", "AV1"))
    #>
    param(
        [string]$HW,
        [string[]]$AllowedCodecs
    )
    $hwCodecMap = @{
        "NVIDIA"  = @(@{Codec = "H.264"; Enc = "h264_nvenc" }, @{Codec = "H.265"; Enc = "hevc_nvenc" }, @{Codec = "AV1"; Enc = "av1_nvenc" })
        "Intel"   = @(@{Codec = "H.264"; Enc = "h264_qsv" }, @{Codec = "H.265"; Enc = "hevc_qsv" }, @{Codec = "VP9"; Enc = "vp9_qsv" }, @{Codec = "AV1"; Enc = "av1_qsv" })
        "AMD"     = @(@{Codec = "H.264"; Enc = "h264_amf" }, @{Codec = "H.265"; Enc = "hevc_amf" }, @{Codec = "AV1"; Enc = "av1_amf" })
        "VAAPI"   = @(@{Codec = "H.264"; Enc = "h264_vaapi" }, @{Codec = "H.265"; Enc = "hevc_vaapi" })
        "CPU"     = @(@{Codec = "H.264"; Enc = "libx264" }, @{Codec = "H.265"; Enc = "libx265" }, @{Codec = "VP9"; Enc = "libvpx-vp9" }, @{Codec = "AV1"; Enc = "libsvtav1" })
    }
    $hwInfo = $global:HardwareInfo
    $available = @()
    foreach ($entry in $hwCodecMap[$HW]) {
        if ($AllowedCodecs -contains $entry.Codec) {
            if ($HW -eq "CPU" -or -not $hwInfo -or $hwInfo.AvailableEncoders.Count -eq 0 -or $hwInfo.AvailableEncoders -contains $entry.Enc) {
                $available += $entry.Codec
            }
        }
    }
    return $available
}
#endregion

#region プラットフォームアップロード機能

#region 音声・ビットレート計算
function Get-AudioBitrateFromOptions {
    <#
    .SYNOPSIS
        音声オプション文字列から音声ビットレート(kbps)を取得する。
        外部エンコーダーの場合は先行エンコード後に Get-AudioBitrateFromFile で実測すること。
        コピーモードの場合は SourceBitrateKbps を渡すか、0ならffprobeで取得済みの値を使用。
    #>
    param(
        [string]$AudioOptions,
        [string]$AudioType,
        [int]$SourceBitrateKbps = 0
    )
    # 音声なしの場合
    if ($AudioType -eq "none" -or $AudioOptions -eq "-an") { return 0 }
    # 音声コピーの場合: ソースビットレートが渡されていればそれを使用
    if ($AudioType -eq "copy" -or $AudioOptions -eq "-c:a copy") {
        if ($SourceBitrateKbps -gt 0) { return $SourceBitrateKbps }
        return 128
    }
    # -b:a XXXk パターンを解析
    if ($AudioOptions -match '-b:a\s+(\d+)k') {
        return [int]$Matches[1]
    }
    # qaac --cvbr <bitrate> パターンを解析 (HE-AAC CVBR)
    if ($AudioOptions -match '--cvbr\s+(\d+)') {
        return [int]$Matches[1]
    }
    # qaac/nero/fdkaac 等の外部エンコーダーは先行エンコード後に実測するため、ここでは仮に128kbpsを返す
    if ($AudioType -eq "qaac" -or $AudioType -eq "nero" -or $AudioType -eq "fdkaac") { return 128 }
    # VBR品質指定 (libvorbis -q:a X) の場合は推定不能のため128kbpsを仮定
    return 128
}

function Get-AudioBitrateFromFile {
    <#
    .SYNOPSIS
        完成した音声ファイルのサイズと動画長からビットレート(kbps)を実測する。
    #>
    param(
        [string]$AudioFilePath,
        [double]$DurationSeconds
    )
    if (-not (Test-Path -LiteralPath $AudioFilePath) -or $DurationSeconds -le 0) { return 128 }
    try {
        $fileSizeBytes = (Get-Item $AudioFilePath).Length
        $bitrateKbps = [math]::Round(($fileSizeBytes * 8) / ($DurationSeconds * 1000))
        if ($bitrateKbps -le 0) { return 128 }
        return $bitrateKbps
    }
    catch { return 128 }
}

function Get-SourceAudioInfo {
    <#
    .SYNOPSIS
        入力ファイルの音声ストリーム情報 (コーデック名・ビットレート) をffprobeで取得する。
    #>
    param([string]$FilePath)
    try {
        $jsonStr = & $global:Settings.FfprobePath -v quiet -print_format json -show_streams -select_streams a:0 "$FilePath" 2>$null | Out-String
        $json = $jsonStr | ConvertFrom-Json
        $stream = $json.streams | Select-Object -First 1
        if (-not $stream) { return @{ CodecName = ""; BitrateKbps = 0 } }
        $br = if ($stream.bit_rate) { [math]::Round([double]$stream.bit_rate / 1000) } else { 0 }
        return @{ CodecName = $stream.codec_name; BitrateKbps = $br }
    }
    catch { return @{ CodecName = ""; BitrateKbps = 0 } }
}

function Test-AudioCodecCompatibility {
    <#
    .SYNOPSIS
        音声コーデックが出力コンテナに対応しているかチェックする。
    #>
    param(
        [string]$CodecName,
        [string]$ContainerExtension
    )
    $compatMap = @{
        "mp4"  = @("aac", "ac3", "eac3", "mp3", "alac", "flac", "opus")
        "m4a"  = @("aac", "alac")
        "webm" = @("opus", "vorbis")
        "mkv"  = @("aac", "ac3", "eac3", "mp3", "alac", "flac", "opus", "vorbis", "pcm_s16le", "pcm_s24le", "pcm_f32le", "dts", "truehd")
        "avi"  = @("mp3", "ac3", "pcm_s16le", "aac")
        "mov"  = @("aac", "ac3", "eac3", "mp3", "alac", "flac", "opus", "pcm_s16le", "pcm_s24le")
    }
    $supported = $compatMap[$ContainerExtension]
    if (-not $supported) { return $true }  # 不明なコンテナ → 互換ありと仮定
    # aac_mf 等で取得された場合も考慮して前方を判定
    $baseCodec = $CodecName -replace '_.+$', ''
    return ($baseCodec -in $supported)
}
#endregion

#region ビットレート・映像オプション構築
function Get-TargetBitrateKbps {
    param(
        [double]$MaxFileSizeMB,
        [double]$DurationSeconds,
        [double]$AudioBitrateKbps = 128,
        [double]$MarginFactor = 0.90
    )
    if ($DurationSeconds -le 0) { return 0 }
    # コンテナオーバーヘッドとエンコーダーのビットレート超過を考慮したマージンじゃ
    # コーデック別マージン例: H.264/H.265=0.92, VP9=0.88, SVT-AV1=0.82
    $totalBitrateKbps = ($MaxFileSizeMB * $MarginFactor * 8 * 1024) / $DurationSeconds
    $videoBitrateKbps = $totalBitrateKbps - $AudioBitrateKbps
    return [math]::Max(100, [math]::Round($videoBitrateKbps))
}

function Build-PlatformVideoOptions {
    param(
        [string]$HW,              # "NVIDIA", "Intel", "AMD", "VAAPI", "Vulkan", "D3D12VA", "MF", "CPU"
        [string]$Codec,           # "H.264", "H.265", "VP9", "AV1"
        [string]$QualityMode,     # "CRF", "CRF+Maxrate", "Bitrate"
        [int]$QualityValue,       # CRF/CQ/QP値
        [string]$Preset,          # エンコード速度プリセット
        [int]$MaxrateKbps = 0,    # CRF+MaxrateまたはBitrateモード用
        [string]$SpecificEncoder = ""  # CPU AV1: "libsvtav1", "libaom-av1", "rav1e" を指定可
    )
    $encoderMap = @{
        "NVIDIA+H.264" = "h264_nvenc"; "NVIDIA+H.265" = "hevc_nvenc"; "NVIDIA+AV1" = "av1_nvenc"
        "Intel+H.264" = "h264_qsv"; "Intel+H.265" = "hevc_qsv"; "Intel+AV1" = "av1_qsv"; "Intel+VP9" = "vp9_qsv"
        "AMD+H.264" = "h264_amf"; "AMD+H.265" = "hevc_amf"; "AMD+AV1" = "av1_amf"
        "VAAPI+H.264" = "h264_vaapi"; "VAAPI+H.265" = "hevc_vaapi"
        # Vulkan / D3D12VA / MF は GPU 使用を保証できないため通常・プラットフォームモードでは非対応。
        # 中間ファイル作成モード (Modules/IntermediateHardware.ps1) のみで使用する。
        "CPU+H.264" = "libx264"; "CPU+H.265" = "libx265"; "CPU+VP9" = "libvpx-vp9"; "CPU+AV1" = "libsvtav1"
    }
    $encoder = $encoderMap["$HW+$Codec"]
    if (-not $encoder) { return $null }
    # SpecificEncoder指定時はエンコーダーを上書き (CPU AV1で libaom-av1/rav1e を使う場合)
    if ($SpecificEncoder) { $encoder = $SpecificEncoder }

    $parts = @("-c:v $encoder")
    switch ($HW) {
        "NVIDIA" {
            switch ($QualityMode) {
                "CRF" { $parts += "-rc vbr -cq $QualityValue" }
                "CRF+Maxrate" { $parts += "-rc vbr -cq $QualityValue -maxrate ${MaxrateKbps}k -bufsize $($MaxrateKbps * 2)k" }
                "Bitrate" { $parts += "-rc vbr -b:v ${MaxrateKbps}k -maxrate ${MaxrateKbps}k -bufsize $($MaxrateKbps * 2)k" }
            }
            $parts += "-preset $Preset"
            $parts += "-tune hq"
        }
        "Intel" {
            $isIntelVp9Qsv = ($encoder -eq "vp9_qsv")
            switch ($QualityMode) {
                "CRF" {
                    if ($isIntelVp9Qsv) { $parts += "-q:v $QualityValue" }
                    else { $parts += "-global_quality $QualityValue" }
                }
                "CRF+Maxrate" {
                    if ($isIntelVp9Qsv) {
                        # 容量制限時は固定量子化(CQP)を避け、VBRでシーンごとにレートを配分する
                        $parts += "-b:v ${MaxrateKbps}k -maxrate $($MaxrateKbps * 2)k -bufsize $($MaxrateKbps * 4)k"
                    }
                    elseif ($encoder -eq "hevc_qsv") {
                        # QVBR: 品質目標を維持しつつ容量予算を上限に利用する
                        $qvbrBitrateKbps = [int][math]::Floor($MaxrateKbps * 0.95)
                        $parts += "-global_quality $QualityValue -b:v ${qvbrBitrateKbps}k -maxrate ${MaxrateKbps}k -bufsize $($MaxrateKbps * 2)k"
                    }
                    else {
                        $parts += "-global_quality $QualityValue -maxrate ${MaxrateKbps}k -bufsize $($MaxrateKbps * 2)k"
                    }
                }
                "Bitrate" { $parts += "-b:v ${MaxrateKbps}k -maxrate ${MaxrateKbps}k -bufsize $($MaxrateKbps * 2)k" }
            }
            $parts += "-preset $Preset"
        }
        "AMD" {
            switch ($QualityMode) {
                "CRF" { $parts += "-rc cqp -qp_i $QualityValue -qp_p $QualityValue -qp_b $QualityValue" }
                "CRF+Maxrate" { $parts += "-rc vbr_peak -qp_i $QualityValue -qp_p $QualityValue -b:v ${MaxrateKbps}k -maxrate ${MaxrateKbps}k" }
                "Bitrate" { $parts += "-rc vbr_peak -b:v ${MaxrateKbps}k -maxrate ${MaxrateKbps}k" }
            }
            $parts += "-quality $Preset"
        }
        "VAAPI" {
            switch ($QualityMode) {
                "CRF" { $parts += "-q:v $QualityValue" }
                "CRF+Maxrate" { $parts += "-q:v $QualityValue -maxrate ${MaxrateKbps}k -bufsize $($MaxrateKbps * 2)k" }
                "Bitrate" { $parts += "-b:v ${MaxrateKbps}k -maxrate ${MaxrateKbps}k -bufsize $($MaxrateKbps * 2)k" }
            }
        }
        "Vulkan" { return $null }   # 非対応（パラメータ変換なし）
        "D3D12VA" { return $null }  # 非対応（パラメータ変換なし）
        "MF" { return $null }       # 非対応（パラメータ変換なし。音声MFもソフトウェアMFTのためGPUではない）
        "CPU" {
            $isVPx = $Codec -match "VP"
            $isAV1 = $Codec -match "AV1"
            $isAV1Svt = $encoder -eq "libsvtav1"
            $isAV1Aom = $encoder -eq "libaom-av1"
            $isAV1Rav1e = $encoder -eq "rav1e"
            switch ($QualityMode) {
                "CRF" {
                    if ($isAV1Rav1e) { $parts += "-qp $QualityValue" }
                    else { $parts += "-crf $QualityValue" }
                    if ($isVPx -or $isAV1Aom) { $parts += "-b:v 0" }
                }
                "CRF+Maxrate" {
                    if ($isVPx) {
                        # VP8/VP9: CRF + ターゲットビットレートで制御
                        $parts += "-crf $QualityValue -b:v ${MaxrateKbps}k"
                    }
                    elseif ($isAV1Svt) {
                        # SVT-AV1: capped CRF (bufsize=maxrateで厳密に制御)
                        $parts += "-crf $QualityValue -maxrate ${MaxrateKbps}k -bufsize ${MaxrateKbps}k"
                    }
                    elseif ($isAV1Aom) {
                        # libaom-av1: constrained quality (CRF + ターゲットビットレート)
                        $parts += "-crf $QualityValue -b:v ${MaxrateKbps}k"
                    }
                    elseif ($isAV1Rav1e) {
                        # rav1e: CRF+Maxrate非対応のためビットレートモードで代替
                        $parts += "-b:v ${MaxrateKbps}k"
                    }
                    else {
                        # H.264/H.265: VBV制御
                        $parts += "-crf $QualityValue -maxrate ${MaxrateKbps}k -bufsize $($MaxrateKbps * 2)k"
                    }
                }
                "Bitrate" {
                    if ($isAV1Svt) {
                        # SVT-AV1: Bitrateモードではmaxrate/bufsize非対応。目標ビットレートのみ指定
                        $parts += "-b:v ${MaxrateKbps}k"
                    }
                    elseif ($isAV1Aom -or $isAV1Rav1e -or $isVPx) {
                        # AV1/VPx系はターゲットビットレートのみ指定
                        $parts += "-b:v ${MaxrateKbps}k"
                    }
                    else {
                        $parts += "-b:v ${MaxrateKbps}k -maxrate ${MaxrateKbps}k -bufsize $($MaxrateKbps * 2)k"
                    }
                }
            }
            # マルチスレッド設定
            if ($isAV1Aom) { $parts += "-row-mt 1 -tiles 2x2" }
            if ($isAV1Rav1e) { $parts += "-tiles 4" }
            # 速度/プリセット設定
            if ($isVPx) { $parts += "-cpu-used $Preset" }
            elseif ($isAV1Svt) { $parts += "-preset $Preset" }
            elseif ($isAV1Aom) { $parts += "-cpu-used $Preset" }
            elseif ($isAV1Rav1e) { $parts += "-speed $Preset" }
            else { $parts += "-preset $Preset" }
        }
    }

    return ($parts -join ' ')
}
#endregion

#region プラットフォーム自動設定
function Get-PlatformAutoSettings {
    param(
        [hashtable]$PlatformConfig,
        [string]$HW,
        [string]$Codec
    )
    # プラットフォーム特性に応じた自動設定を返す
    # 方針: 容量に収めることが最優先 → CRF+Maxrate で品質と容量を両立
    $codec = $Codec; $qualityValue = 0; $preset = ""; $audioSetting = $null; $scaleFilter = ""; $extension = ""
    if (-not $codec) { return $null }

    # --- 品質値 (CRF/CQ/QP) --- 実測でCPU基準(CRF28)と同等VMAFになる値を使用
    $qualityValue = switch ($HW) {
        "NVIDIA" { 33 }
        "Intel" { if ($codec -eq "VP9") { 25 } else { 29 } }
        "AMD" { 28 } # 実測データなし：従来値を維持
        "CPU" {
            switch ($codec) {
                "H.264" { 29 }
                "H.265" { 31 }
                "VP9" { 33 }
                "AV1" { 58 }
                default { 29 }
            }
        }
        default { 29 }
    }

    # --- プリセット --- バランス型
    $preset = switch ($HW) {
        "NVIDIA" { "p4" }
        "Intel" { "medium" }
        "AMD" { "balanced" }
        "VAAPI" { "" }
        "Vulkan" { "" }
        "D3D12VA" { "" }
        "MF" { "" }
        "CPU" { if ($codec -match "VP|AV1") { "4" } else { "medium" } }
    }

    # --- コンテナ --- (音声判定で必要なため先に決定)
    $extension = $PlatformConfig.Extension
    if (-not $extension) {
        $extension = switch ($codec) { 
            "VP9" { "webm" } 
            "AV1" { "webm" } 
            default { "mp4" } 
        }
    }

    # --- 音声 --- MP4コンテナ時の優先度: qaac > fdkaac > NeroAAC > ffmpeg内蔵AAC / WebM時: Opus
    $extEnc = Get-ExternalEncoderAvailability

    # HE-AAC/AAC-LC 自動判定: qaac HE=CVBR/LC=TVBR, fdkaac VBR≤3=HE/≥4=LC, nero -q≤0.40=HE/>0.40=LC
    $needsAAC = ($extension -eq "mp4")
    if ($PlatformConfig.MaxFileSizeMB -le 50) {
        if ($needsAAC) {
            # MP4コンテナ: 小容量向け低ビットレート。
            # 実測により qaac/fdkaac の HE-AAC は約20msの音声遅延が生じるため自動選択では使用しない。
            # 遅延のない Nero HE を優先し、無ければ qaac/fdkaac の AAC-LC（いずれも0ms）を選ぶ。
            if ($extEnc.HasNero) {
                $audioSetting = @{ Type = "nero"; Options = "-he -q 0.35"; Description = "Nero HE-AAC -q 0.35 (自動/同期優先)" }
            }
            elseif ($extEnc.HasQaac) {
                $audioSetting = @{ Type = "qaac"; Options = "--tvbr 64"; Description = "qaac AAC-LC TVBR 64 (自動/同期優先)" }
            }
            elseif ($extEnc.HasFdkaac) {
                $audioSetting = @{ Type = "fdkaac"; Options = "-m 4"; Description = "fdkaac AAC-LC VBR 4 (自動/同期優先)" }
            }
            else {
                $audioSetting = @{ Type = "internal"; Options = "-c:a aac -b:a 96k"; Description = "AAC-LC 96kbps (自動/HE非対応)" }
            }
        }
        else {
            $audioSetting = @{ Type = "internal"; Options = "-c:a libopus -b:a 64k"; Description = "Opus 64kbps (自動)" }
        }
    }
    else {
        if ($needsAAC) {
            # MP4コンテナ: 外部エンコーダー優先 (通常品質 → AAC-LC自動)
            if ($extEnc.HasQaac) {
                $audioSetting = @{ Type = "qaac"; Options = "--tvbr 64"; Description = "qaac AAC-LC TVBR 64 (自動)" }
            }
            elseif ($extEnc.HasFdkaac) {
                $audioSetting = @{ Type = "fdkaac"; Options = "-m 4"; Description = "fdkaac AAC-LC VBR 4 (自動)" }
            }
            elseif ($extEnc.HasNero) {
                $audioSetting = @{ Type = "nero"; Options = "-q 0.50"; Description = "Nero AAC-LC -q 0.50 (自動)" }
            }
            else {
                $audioSetting = @{ Type = "internal"; Options = "-c:a aac -b:a 128k"; Description = "AAC-LC 128kbps (自動)" }
            }
        }
        else {
            $audioSetting = @{ Type = "internal"; Options = "-c:a libopus -b:a 128k"; Description = "Opus 128kbps (自動)" }
        }
    }

    # --- 解像度 ---
    if ($PlatformConfig.MaxResolution -eq "720p") {
        $scaleFilter = "scale=1280:-2"
    }
    elseif ($PlatformConfig.MaxFileSizeMB -le 50) {
        $scaleFilter = "scale=854:-2" # Discord等: 480pに縮小
    }
    else {
        $scaleFilter = "scale=1280:-2" # catbox等: 720p
    }

    return @{
        Codec = $codec; QualityValue = $qualityValue; Preset = $preset
        AudioSetting = $audioSetting; ScaleFilter = $scaleFilter; Extension = $extension
    }
}
#endregion

#region プラットフォームセットアップUI
function Invoke-PlatformUploadSetup {
    Write-Log "プラットフォーム向けアップロード設定を開始します..."

    # --- 1. プラットフォーム選択 ---
    $platformChoices = @(
        "Twitter        (上限: 512MB, H.264固定, 720p)",
        "Discord        (上限: 20MB, コーデック選択可)",
        "catbox.moe     (上限: 200MB, コーデック選択可)",
        "uguu.se       (上限: 64MB, コーデック選択可)",
        "GitHub         (上限: 100MB, コーデック選択可)",
        "GitHub Release (上限: 2GB, ビットレート上限なし)",
        "カスタム       (上限サイズを自由に指定)"
    )
    # Backspace(-2) は一つ前の選択へ、Delete(-3) は最初へ、Escape(-1) は終了。
    $stage = 0
    :PlatformSetup while ($true) {
        if ($stage -eq 0) {
        $platformIndex = Show-Menu -Title "アップロード先のプラットフォームを選択してください。" -Choices $platformChoices
        if ($platformIndex -eq -1 -or $platformIndex -eq -3) { return $null }
        if ($platformIndex -eq -2) { continue PlatformSetup }

        $platformConfig = switch ($platformIndex) {
            0 { @{ Name = "Twitter"; MaxFileSizeMB = 512; MaxResolution = "720p"; ForcedCodec = "H.264"; AllowedCodecs = @("H.264"); Extension = "mp4"; NoMaxrate = $false } }
            1 { @{ Name = "Discord"; MaxFileSizeMB = 20; MaxResolution = $null; ForcedCodec = $null; AllowedCodecs = @("H.264", "H.265", "VP9", "AV1"); Extension = $null; NoMaxrate = $false } }
            2 { @{ Name = "catbox.moe"; MaxFileSizeMB = 200; MaxResolution = $null; ForcedCodec = $null; AllowedCodecs = @("H.264", "H.265", "VP9", "AV1"); Extension = $null; NoMaxrate = $false } }
            3 { @{ Name = "uguu.se"; MaxFileSizeMB = 64; MaxResolution = $null; ForcedCodec = $null; AllowedCodecs = @("H.264", "H.265", "VP9", "AV1"); Extension = $null; NoMaxrate = $false } }
            4 { @{ Name = "GitHub"; MaxFileSizeMB = 100; MaxResolution = $null; ForcedCodec = $null; AllowedCodecs = @("H.264", "H.265", "VP9", "AV1"); Extension = $null; NoMaxrate = $false } }
            5 { @{ Name = "GitHub Release"; MaxFileSizeMB = 2048; MaxResolution = $null; ForcedCodec = $null; AllowedCodecs = @("H.264", "H.265", "VP9", "AV1"); Extension = $null; NoMaxrate = $true } }
            6 {
                $customSize = 0
                while ($customSize -le 0) {
                    $input = Read-Host "ファイルサイズ上限をMB単位で入力してください (例: 50)"
                    if ([double]::TryParse($input, [ref]$customSize) -and $customSize -gt 0) { break }
                    Write-Host "  → 0より大きい数値を入力してください。" -ForegroundColor Yellow
                    $customSize = 0
                }
                @{ Name = "カスタム (${customSize}MB)"; MaxFileSizeMB = $customSize; MaxResolution = $null; ForcedCodec = $null; AllowedCodecs = @("H.264", "H.265", "VP9", "AV1"); Extension = $null; NoMaxrate = $false }
            }
        }
        }

        # --- 2. 簡単/詳細モード選択 ---
        $setupModeIndex = Show-Menu -Title "$($platformConfig.Name) (上限: $($platformConfig.MaxFileSizeMB) MB)`n`nセットアップ方法を選択してください。" -Choices @(
            "おまかせ (容量に収まるよう自動設定)",
            "カスタマイズ (品質・コーデック等を自分で選択)"
        )
        if ($setupModeIndex -eq -1 -or $setupModeIndex -eq -3) { return $null }
        if ($setupModeIndex -eq -2) { $stage = 0; continue } # 一つ戻る: プラットフォーム選択

        # Enterは従来の自動検出。任意のCFRを使いたい場合だけFPSを入力する。
    $platformFrameRate = ""
    while ($true) {
        $fpsInput = (Read-Host "出力FPS (Enter=自動検出 / 例: 60, 59.94, 60000/1001)").Trim()
        if (-not $fpsInput) { break }
        $fpsValue = 0.0
        if ($fpsInput -match '^(\d{1,6})/(\d{1,6})$') {
            $num = [double]::Parse($Matches[1], [System.Globalization.CultureInfo]::InvariantCulture)
            $den = [double]::Parse($Matches[2], [System.Globalization.CultureInfo]::InvariantCulture)
            if ($den -gt 0) { $fpsValue = $num / $den }
        }
        elseif ($fpsInput -match '^\d{1,6}(?:\.\d{1,6})?$') {
            $fpsValue = [double]::Parse($fpsInput, [System.Globalization.CultureInfo]::InvariantCulture)
        }
        if ($fpsValue -gt 0 -and $fpsValue -le 1000) {
            $platformFrameRate = $fpsInput
            break
        }
        Write-Host "  → 0より大きく1000以下のFPSを入力してください。" -ForegroundColor Yellow
    }
    $platformConfig.OutputFrameRate = $platformFrameRate

    if ($setupModeIndex -eq 0) {
        $result = Invoke-PlatformAutoSetup -PlatformConfig $platformConfig
    }
    else {
        $result = Invoke-PlatformDetailedSetup -PlatformConfig $platformConfig
    }
    if (-not $result -and $global:MenuNav -eq 'back') {
        # サブメニューからの Backspace は「一つ前」のセットアップ方法選択へ戻る
        $global:MenuNav = ''
        $stage = 1
        continue
    }
    return $result
    }
}

function Invoke-PlatformAutoSetup {
    param([hashtable]$PlatformConfig)

    # --- HWエンコーダー選択 (対応HWのみ表示) ---
    $hwFiltered = Get-FilteredHwChoices
    $hwIndex = Show-Menu -Title "使用するハードウェアを選択してください。" -Choices $hwFiltered.Choices
    if ($hwIndex -lt 0) { return $null }
    $selectedHW = $hwFiltered.Keys[$hwIndex]

    # --- コーデック選択 (HWスキャン結果で更にフィルタ) ---
    $selectedCodec = $null
    if ($PlatformConfig.ForcedCodec) {
        $selectedCodec = $PlatformConfig.ForcedCodec
        Write-Host "`n  コーデック: $selectedCodec (プラットフォーム制限により固定)`n"
    }
    else {
        $availableCodecs = Get-PlatformAvailableCodecs -HW $selectedHW -AllowedCodecs $PlatformConfig.AllowedCodecs
        if ($availableCodecs.Count -eq 0) {
            Write-Log "選択したハードウェアで使用可能なコーデックがありません。" -Level "ERROR"
            return $null
        }
        elseif ($availableCodecs.Count -eq 1) {
            $selectedCodec = $availableCodecs[0]
            Write-Host "`n  コーデック: $selectedCodec`n"
        }
        else {
            $codecIndex = Show-Menu -Title "コーデックを選択してください。" -Choices $availableCodecs
            if ($codecIndex -lt 0) { return $null }
            $selectedCodec = $availableCodecs[$codecIndex]
        }
    }

    # --- 自動設定を取得 ---
    $auto = Get-PlatformAutoSettings -PlatformConfig $PlatformConfig -HW $selectedHW -Codec $selectedCodec
    if (-not $auto) {
        Write-Log "設定の生成に失敗しました。" -Level "ERROR"
        return $null
    }

    # --- 音声オーバーライド（簡易: 自動 / 無音 / コピー） ---
    $audioOverrideChoices = @(
        "自動 (推奨) - $($auto.AudioSetting.Description)",
        "音声なし (-an)",
        "音声をコピー (-c:a copy)"
    )
    $aIndex = Show-Menu -Title "おまかせモード: 音声設定を選択してください。" -Choices $audioOverrideChoices
    if ($aIndex -lt 0) { return $null }
    switch ($aIndex) {
        0 { } # 自動のまま
        1 { $auto.AudioSetting = @{ Type = "none"; Options = "-an"; Description = "音声なし (-an)" } }
        2 { $auto.AudioSetting = @{ Type = "copy"; Options = "-c:a copy"; Description = "音声をコピー (-c:a copy)" } }
    }

    # NoMaxrateが有効なプラットフォーム (GitHub Release等) はCRFのみでビットレート上限を設定しない
    $qualityMode = if ($PlatformConfig.NoMaxrate) { "CRF" } else { "CRF+Maxrate" }
    $videoOptions = Build-PlatformVideoOptions -HW $selectedHW -Codec $auto.Codec -QualityMode $qualityMode -QualityValue $auto.QualityValue -Preset $auto.Preset -MaxrateKbps 0
    $encoder = Get-VideoEncoderName -VideoOptions $videoOptions
    $chipOnly = Select-ChipOnlyMode -Encoder $encoder
    if ($null -eq $chipOnly) { return $null }
    $videoOptions = Add-ChipOnlyToVideo -VideoOptions $videoOptions -ChipOnly $chipOnly

    # --- 確認画面 ---
    $qualityDesc = if ($PlatformConfig.NoMaxrate) { "CRF (品質優先・ビットレート上限なし)" } elseif ($selectedHW -eq "Intel" -and $auto.Codec -eq "VP9") { "QSV VBR (容量上限から自動計算)" } elseif ($selectedHW -eq "Intel" -and $auto.Codec -eq "H.265") { "QSV QVBR (品質目標・容量予算を併用)" } else { "CRF+Maxrate (容量内で最大品質を自動確保)" }
    $sizeDisp = if ($PlatformConfig.MaxFileSizeMB -ge 1024) { "$([math]::Round($PlatformConfig.MaxFileSizeMB / 1024, 1)) GB" } else { "$($PlatformConfig.MaxFileSizeMB) MB" }
    if (Get-Command -Name 'Clear-Screen' -CommandType Function -ErrorAction SilentlyContinue) { Clear-Screen }
    Write-Host "============= おまかせ自動設定 ============="
    Write-Host "  プラットフォーム : $($PlatformConfig.Name) (上限: $sizeDisp)"
    Write-Host "  品質方式         : $qualityDesc"
    Write-Host "  ハードウェア     : $selectedHW"
    Write-Host "  コーデック       : $($auto.Codec)"
    if ($PlatformConfig.NoMaxrate -or $selectedHW -ne "Intel" -or $auto.Codec -ne "VP9") { Write-Host "  CRFベースライン  : $($auto.QualityValue)" }
    Write-Host "  プリセット       : $($auto.Preset) (標準速度)"
    Write-Host "  音声             : $($auto.AudioSetting.Description)"
    Write-Host "  解像度           : $($auto.ScaleFilter)"
    Write-Host "  出力形式         : .$($auto.Extension)"
    Write-Host "  出力FPS          : $(if ($PlatformConfig.OutputFrameRate) { "$($PlatformConfig.OutputFrameRate) fps (手動・CFR)" } else { '自動検出・CFR' })"
    if (-not $PlatformConfig.NoMaxrate) { Write-Host "  ※maxrateはファイル長から自動計算されます" }
    Write-Host "============================================"

    $confirm = Show-Menu -Title "この設定でよろしいですか？" -Choices @("はい", "いいえ、やり直します")
    if ($confirm -eq 1) { return Invoke-PlatformUploadSetup }

    $deinterlace = Select-DeinterlaceOption
    $finalVF = $auto.ScaleFilter
    if ($deinterlace -ne "None") {
        if ($finalVF) {
            $finalVF = "$deinterlace,$finalVF"
        }
        else {
            $finalVF = $deinterlace
        }
    }

    return @{
        IsSplitMode        = $false
        PlatformMode       = $true
        TwoPassMode        = $false
        PlatformName       = $PlatformConfig.Name
        MaxFileSizeMB      = $PlatformConfig.MaxFileSizeMB
        PlatformFrameRate  = $PlatformConfig.OutputFrameRate
        QualityMode        = $qualityMode
        QualityValue       = $auto.QualityValue
        HWEncoder          = $selectedHW
        CodecName          = $auto.Codec
        PresetValue        = $auto.Preset
        SpecificEncoder    = ""
        ChipPreferred      = $chipOnly
        EncoderSettings    = @{
            Video     = $videoOptions
            Audio     = $auto.AudioSetting.Options
            AudioType = $auto.AudioSetting.Type
        }
        OutputMode         = "Subfolder"
        OutputFixedPath    = ""
        AfterProcessAction = "None"
        Extension          = $auto.Extension
        Cut                = "No"
        Metadata           = "None"
        AdditionalVF       = $finalVF
        AdditionalArgs     = ""
    }
}

function Invoke-PlatformDetailedSetup {
    param([hashtable]$PlatformConfig)

    if (Get-Command -Name 'Clear-Screen' -CommandType Function -ErrorAction SilentlyContinue) { Clear-Screen }
    Write-Host "  プラットフォーム     : $($PlatformConfig.Name)"
    Write-Host "  ファイルサイズ上限   : $($PlatformConfig.MaxFileSizeMB) MB"
    if ($PlatformConfig.MaxResolution) { Write-Host "  最大解像度           : $($PlatformConfig.MaxResolution)" }
    Write-Host ""

    # NoMaxrateが有効なプラットフォーム (GitHub Release等) はCRFのみでビットレート上限を設定しない
    $qualityMode = if ($PlatformConfig.NoMaxrate) { "CRF" } else { "CRF+Maxrate" }
    $twoPassMode = $false

    # --- 2. ハードウェアエンコーダー選択 (対応HWのみ表示) ---
    $hwFiltered = Get-FilteredHwChoices
    $hwIndex = Show-Menu -Title "使用するハードウェアエンコーダーを選択してください。" -Choices $hwFiltered.Choices
    if ($hwIndex -lt 0) { return $null }
    $selectedHW = $hwFiltered.Keys[$hwIndex]

    # --- 3. コーデック選択 (HWスキャン結果で更にフィルタ) ---
    $selectedCodec = $null
    if ($PlatformConfig.ForcedCodec) {
        $selectedCodec = $PlatformConfig.ForcedCodec
        Write-Host "`n  コーデック: $selectedCodec (プラットフォーム制限により固定)`n"
    }
    else {
        $availableCodecs = Get-PlatformAvailableCodecs -HW $selectedHW -AllowedCodecs $PlatformConfig.AllowedCodecs
        if ($availableCodecs.Count -eq 0) {
            Write-Log "選択したハードウェアで使用可能なコーデックがありません。" -Level "ERROR"
            return $null
        }
        elseif ($availableCodecs.Count -eq 1) {
            $selectedCodec = $availableCodecs[0]
            Write-Host "`n  コーデック: $selectedCodec`n"
        }
        else {
            $codecIndex = Show-Menu -Title "コーデックを選択してください。" -Choices $availableCodecs
            if ($codecIndex -lt 0) { return $null }
            $selectedCodec = $availableCodecs[$codecIndex]
        }
    }

    # --- 3.5 AV1エンコーダー詳細選択 (CPU のみ) ---
    $specificEncoder = ""
    if ($selectedHW -eq "CPU" -and $selectedCodec -eq "AV1") {
        $av1EncoderChoices = @(
            "libsvtav1 (高速 / 推奨)",
            "libaom-av1 (最高品質 / ⚠ 非常に低速)",
            "rav1e (中速 / 実験的)"
        )
        $av1EncIndex = Show-Menu -Title "AV1エンコーダーを選択してください。" -Choices $av1EncoderChoices
        if ($av1EncIndex -lt 0) { return $null }
        $specificEncoder = @("libsvtav1", "libaom-av1", "rav1e")[$av1EncIndex]

        if ($specificEncoder -eq "libaom-av1") {
            Write-Host "`n  ⚠ 警告: libaom-av1は非常に低速です。" -ForegroundColor Yellow
            Write-Host "  エンコード時間がlibsvtav1の10倍以上かかる場合があります。" -ForegroundColor Yellow
            Write-Host "  マルチスレッド設定: -row-mt 1 -tiles 2x2 (自動適用)`n" -ForegroundColor Yellow
            $null = Read-Host "  Enterキーで続行"
        }
        elseif ($specificEncoder -eq "rav1e") {
            Write-Host "`n  ℹ rav1eはlibsvtav1より低速ですが、libaom-av1よりは高速です。" -ForegroundColor Cyan
            Write-Host "  マルチスレッド設定: -tiles 4 (自動適用)" -ForegroundColor Cyan
            Write-Host "  ※ CRF+Maxrateモードでは品質指定なしのビットレートモードで動作します。`n" -ForegroundColor Cyan
            $null = Read-Host "  Enterキーで続行"
        }
    }

    # --- 3.6 品質方式選択 ---
    if (-not $PlatformConfig.NoMaxrate) {
        if ($selectedHW -eq "CPU") {
            $modeChoices = @("CRF+Maxrate (1pass / 品質バランス)", "2pass Bitrate (容量優先)")
            $modeIndex = Show-Menu -Title "品質方式を選択してください。" -Choices $modeChoices -DefaultIndex 0
            if ($modeIndex -lt 0) { return $null }
            if ($modeIndex -eq 1) {
                $qualityMode = "Bitrate"
                $twoPassMode = $true
            }
        }
        else {
            $modeDesc = if ($selectedHW -eq "Intel" -and $selectedCodec -eq "VP9") { "QSV VBR (1pass)" } elseif ($selectedHW -eq "Intel" -and $selectedCodec -eq "H.265") { "QSV QVBR (1pass)" } else { "CRF+Maxrate (1pass)" }
            Write-Host "`n  ℹ 2passはCPUエンコーダーのみ対応のため、$modeDesc を使用します。`n" -ForegroundColor Cyan
            $qualityMode = "CRF+Maxrate"
            $twoPassMode = $false
        }
    }

    # --- 4. 品質値 (CRF/CQ/QP) --- 実測でCPU基準(CRF28)と同等VMAFになる値を使用
    $qualityValue = switch ($selectedHW) {
        "NVIDIA" { 33 }
        "Intel" { if ($selectedCodec -eq "VP9") { 25 } else { 29 } }
        "AMD" { 28 } # 実測データなし：従来値を維持
        "CPU" {
            switch ($selectedCodec) {
                "H.264" { 29 }
                "H.265" { 31 }
                "VP9" { 33 }
                "AV1" {
                    if ($specificEncoder -eq "rav1e") { 140 }
                    elseif ($specificEncoder -eq "libaom-av1") { 54 }
                    else { 58 }
                }
                default { 29 }
            }
        }
        default { 29 }
    }

    # --- 5. プリセット (エンコード速度) 選択 ---
    $presetValue = ""
    switch ($selectedHW) {
        "NVIDIA" {
            $presetChoices = @("P1 (最速)", "P3", "P4 (標準)", "P5", "P7 (最高品質)")
            $presetMap = @("p1", "p3", "p4", "p5", "p7")
            $pIndex = Show-Menu -Title "エンコード速度を選択してください。" -Choices $presetChoices -DefaultIndex 2
            if ($pIndex -lt 0) { return $null }
            $presetValue = $presetMap[$pIndex]
        }
        "Intel" {
            $presetChoices = @("veryfast (最速)", "fast", "medium (標準)", "slow", "veryslow (最高品質)")
            $presetMap = @("veryfast", "fast", "medium", "slow", "veryslow")
            $pIndex = Show-Menu -Title "エンコード速度を選択してください。" -Choices $presetChoices -DefaultIndex 2
            if ($pIndex -lt 0) { return $null }
            $presetValue = $presetMap[$pIndex]
        }
        "AMD" {
            $presetChoices = @("Speed (速度優先)", "Balanced (標準)", "Quality (高品質)")
            $presetMap = @("speed", "balanced", "quality")
            $pIndex = Show-Menu -Title "エンコード速度を選択してください。" -Choices $presetChoices -DefaultIndex 1
            if ($pIndex -lt 0) { return $null }
            $presetValue = $presetMap[$pIndex]
        }
        "VAAPI" { $presetValue = "" }
        "Vulkan" { $presetValue = "" }
        "D3D12VA" { $presetValue = "" }
        "MF" { $presetValue = "" }
        "CPU" {
            if ($selectedCodec -eq "AV1" -and $specificEncoder -eq "libaom-av1") {
                $presetChoices = @("0 (最高品質 / 極めて遅い)", "1 (高品質 / 非常に遅い)", "2 (高品質寄り / 遅い)", "3 (バランス型)", "4 (標準)", "6 (速い)", "8 (最速 / 品質低下)")
                $presetMap = @("0", "1", "2", "3", "4", "6", "8")
            }
            elseif ($selectedCodec -eq "AV1" -and $specificEncoder -eq "rav1e") {
                $presetChoices = @("0 (最高品質 / 非常に遅い)", "2 (高品質寄り)", "4 (バランス型)", "6 (標準)", "8 (速い)", "10 (最速 / 品質低下)")
                $presetMap = @("0", "2", "4", "6", "8", "10")
            }
            elseif ($selectedCodec -eq "AV1") {
                # libsvtav1
                # SVT-AV1はM10+で警告(自動化用途)が出るため、実用域(0-10)に制限
                $presetChoices = @("0 (最高品質 / 非常に遅い)", "2 (高品質寄り)", "4 (標準)", "6 (速い)", "8 (かなり速い)", "10 (最速寄り)")
                $presetMap = @("0", "2", "4", "6", "8", "10")
            }
            elseif ($selectedCodec -match "VP") {
                $presetChoices = @("0 (最高品質 / 非常に遅い)", "2 (高品質寄り)", "4 (標準)", "6 (速い)", "8 (最速 / 品質低下)")
                $presetMap = @("0", "2", "4", "6", "8")
            }
            else {
                $presetChoices = @("ultrafast (最速)", "fast", "medium (標準)", "slow", "veryslow (最高品質)")
                $presetMap = @("ultrafast", "fast", "medium", "slow", "veryslow")
            }
            $pIndex = Show-Menu -Title "エンコード速度を選択してください。" -Choices $presetChoices -DefaultIndex 2
            if ($pIndex -lt 0) { return $null }
            $presetValue = $presetMap[$pIndex]
        }
    }

    # --- 6. 音声設定 (利用可能な外部エンコーダーのみ表示) ---
    $extEnc = Get-ExternalEncoderAvailability
    $audioSetting = @{ Type = "copy"; Options = "-c:a copy"; Description = "音声コピー (-c:a copy)" }
    $hwInfo = $global:HardwareInfo
    
    if ($PlatformConfig.Name -eq "Twitter") {
        # Twitter: AAC必須 動的メニュー
        $twitterAudioMenu = @()
        if ($extEnc.HasQaac) { $twitterAudioMenu += @{ Key = "qaac"; Label = "qaac (AAC 自動HE/LC)" } }
        if ($extEnc.HasNero) { $twitterAudioMenu += @{ Key = "nero"; Label = "Nero AAC (外部 自動HE/LC)" } }
        if ($extEnc.HasFdkaac) { $twitterAudioMenu += @{ Key = "fdkaac"; Label = "fdkaac (外部 自動HE/LC)" } }
        
        if ($hwInfo -and $hwInfo.AvailableEncoders) {
            foreach ($enc in $hwInfo.AvailableEncoders) {
                if ($enc -match "^aac_(mf|amf|nvenc|qsv|d3d12va|vulkan)$") {
                    $twitterAudioMenu += @{ Key = $enc; Label = "$enc (ハードウェア/API)" }
                }
            }
        }
        
        $twitterAudioMenu += @{ Key = "ffaac"; Label = "ffmpeg内蔵AAC-LC (HE非対応)" }
        $twitterAudioMenu += @{ Key = "copy"; Label = "音声コピー (-c:a copy)" }

        $twitterAudioChoices = @($twitterAudioMenu | ForEach-Object { $_.Label })
        $aIndex = Show-Menu -Title "音声エンコーダーを選択してください。(Twitter = AAC必須)" -Choices $twitterAudioChoices
        if ($aIndex -lt 0) { return $null }
        $selectedAudioKey = $twitterAudioMenu[$aIndex].Key
        switch ($selectedAudioKey) {
            "qaac" { $result = Select-QaacOptions; if (-not $result) { return $null }; $audioSetting = $result }
            "nero" { $result = Select-NeroOptions; if (-not $result) { return $null }; $audioSetting = $result }
            "fdkaac" { $result = Select-FdkaacOptions; if (-not $result) { return $null }; $audioSetting = $result }
            "ffaac" { $audioSetting = @{ Type = "internal"; Options = "-c:a aac -b:a 128k"; Description = "ffmpeg AAC-LC 128kbps (HE非対応)" } }
            "copy" { } # default copy
            default {
                if ($selectedAudioKey -match "_") {
                    $brChoices = @("320k", "256k", "192k", "128k", "96k", "カスタム")
                    $brIndex = Show-Menu -Title "$selectedAudioKey のビットレートを選択" -Choices $brChoices
                    if ($brIndex -lt 0) { return $null }
                    if ($brIndex -eq 5) {
                        $brVal = Read-Host "ビットレートを入力 (例: 128k)"
                    }
                    else {
                        $brVal = $brChoices[$brIndex]
                    }
                    $audioSetting = @{ Type = "internal"; Options = "-c:a $selectedAudioKey -b:a $brVal"; Description = "$($selectedAudioKey): $brVal" }
                }
            }
        }
    }
    else {
        # その他: 動的メニュー
        $generalAudioMenu = @()
        $generalAudioMenu += @{ Key = "copy"; Label = "音声コピー (-c:a copy)" }
        if ($extEnc.HasQaac) { $generalAudioMenu += @{ Key = "qaac"; Label = "qaac (AAC 自動HE/LC)" } }
        if ($extEnc.HasNero) { $generalAudioMenu += @{ Key = "nero"; Label = "Nero AAC (外部 自動HE/LC)" } }
        if ($extEnc.HasFdkaac) { $generalAudioMenu += @{ Key = "fdkaac"; Label = "fdkaac (外部 自動HE/LC)" } }
        
        if ($hwInfo -and $hwInfo.AvailableEncoders) {
            foreach ($enc in $hwInfo.AvailableEncoders) {
                if ($enc -match "^(aac|ac3|mp3|flac|opus|vorbis)_(mf|amf|nvenc|qsv|d3d12va|vulkan)$") {
                    $generalAudioMenu += @{ Key = $enc; Label = "$enc (ハードウェア/API)" }
                }
            }
        }
        
        $generalAudioMenu += @{ Key = "opus"; Label = "Opus (libopus)" }
        $generalAudioMenu += @{ Key = "ffaac"; Label = "ffmpeg内蔵AAC-LC (HE非対応)" }
        $generalAudioMenu += @{ Key = "none"; Label = "音声なし (-an)" }

        $generalAudioChoices = @($generalAudioMenu | ForEach-Object { $_.Label })
        $aIndex = Show-Menu -Title "音声エンコーダーを選択してください。" -Choices $generalAudioChoices
        if ($aIndex -lt 0) { return $null }
        $selectedAudioKey = $generalAudioMenu[$aIndex].Key
        switch ($selectedAudioKey) {
            "copy" { } # default copy
            "qaac" { $result = Select-QaacOptions; if (-not $result) { return $null }; $audioSetting = $result }
            "nero" { $result = Select-NeroOptions; if (-not $result) { return $null }; $audioSetting = $result }
            "fdkaac" { $result = Select-FdkaacOptions; if (-not $result) { return $null }; $audioSetting = $result }
            "opus" {
                $result = Select-OpusOptions -BitrateChoices @("128 kbps", "96 kbps", "64 kbps", "48 kbps", "32 kbps", "カスタム")
                if (-not $result) { return $null }; $audioSetting = $result
            }
            "ffaac" { $audioSetting = @{ Type = "internal"; Options = "-c:a aac -b:a 128k"; Description = "ffmpeg AAC-LC 128kbps (HE非対応)" } }
            "none" { $audioSetting = @{ Type = "none"; Options = "-an"; Description = "音声なし" } }
            default {
                if ($selectedAudioKey -match "_") {
                    $brChoices = @("320k", "256k", "192k", "128k", "96k", "カスタム")
                    $brIndex = Show-Menu -Title "$selectedAudioKey のビットレートを選択" -Choices $brChoices
                    if ($brIndex -lt 0) { return $null }
                    if ($brIndex -eq 5) {
                        $brVal = Read-Host "ビットレートを入力 (例: 128k)"
                    }
                    else {
                        $brVal = $brChoices[$brIndex]
                    }
                    $audioSetting = @{ Type = "internal"; Options = "-c:a $selectedAudioKey -b:a $brVal"; Description = "$($selectedAudioKey): $brVal" }
                }
            }
        }
    }

    # --- 7. 解像度選択 ---
    $scaleFilter = ""
    if ($PlatformConfig.MaxResolution -eq "720p") {
        $resChoices = @("720p (1280x720) ※プラットフォーム上限", "480p (854x480)", "元の解像度のまま")
        $resIndex = Show-Menu -Title "映像の解像度を選択してください。" -Choices $resChoices
        if ($resIndex -lt 0) { return $null }
        $scaleFilter = switch ($resIndex) { 0 { "scale=1280:-2" } 1 { "scale=854:-2" } 2 { "" } }
    }
    else {
        $resChoices = @("元の解像度のまま", "1080p (1920x1080)", "720p (1280x720)", "480p (854x480)", "360p (640x360)")
        $resIndex = Show-Menu -Title "映像の解像度を選択してください。" -Choices $resChoices
        if ($resIndex -lt 0) { return $null }
        $scaleFilter = switch ($resIndex) { 0 { "" } 1 { "scale=1920:-2" } 2 { "scale=1280:-2" } 3 { "scale=854:-2" } 4 { "scale=640:-2" } }
    }

    # --- 8. 出力コンテナ形式 ---
    $extension = $PlatformConfig.Extension
    if (-not $extension) {
        $containerChoices = switch ($selectedCodec) {
            "H.264" { @("mp4", "mkv") }
            "H.265" { @("mp4", "mkv") }
            "VP9" { @("webm", "mkv") }
            "AV1" { @("mp4", "webm", "mkv") }
        }
        if ($containerChoices.Count -eq 1) {
            $extension = $containerChoices[0]
        }
        else {
            $extIndex = Show-Menu -Title "出力コンテナ形式を選択してください。" -Choices $containerChoices
            if ($extIndex -lt 0) { return $null }
            $extension = $containerChoices[$extIndex]
        }
    }

    # プレビューオプション生成 (maxrateはエンコード時にファイル長から計算)
    $previewVideoOptions = Build-PlatformVideoOptions -HW $selectedHW -Codec $selectedCodec -QualityMode $qualityMode -QualityValue $qualityValue -Preset $presetValue -MaxrateKbps 0 -SpecificEncoder $specificEncoder
    $encoder = Get-VideoEncoderName -VideoOptions $previewVideoOptions
    $chipOnly = Select-ChipOnlyMode -Encoder $encoder
    if ($null -eq $chipOnly) { return $null }
    $previewVideoOptions = Add-ChipOnlyToVideo -VideoOptions $previewVideoOptions -ChipOnly $chipOnly

    # --- 9. 最終確認 ---
    $qualityDesc = if ($PlatformConfig.NoMaxrate) {
        "CRF (品質優先・ビットレート上限なし)"
    }
    elseif ($twoPassMode) {
        "2pass Bitrate (容量内でサイズ安定を優先)"
    }
    elseif ($selectedHW -eq "Intel" -and $selectedCodec -eq "VP9") {
        "QSV VBR (容量上限から自動計算)"
    }
    elseif ($selectedHW -eq "Intel" -and $selectedCodec -eq "H.265") {
        "QSV QVBR (品質目標・容量予算を併用)"
    }
    else {
        "CRF+Maxrate (容量内で最大品質を自動確保)"
    }
    $sizeDisp = if ($PlatformConfig.MaxFileSizeMB -ge 1024) { "$([math]::Round($PlatformConfig.MaxFileSizeMB / 1024, 1)) GB" } else { "$($PlatformConfig.MaxFileSizeMB) MB" }
    $encoderDisp = if ($specificEncoder) { "$selectedCodec ($specificEncoder)" } else { $selectedCodec }
    if (Get-Command -Name 'Clear-Screen' -CommandType Function -ErrorAction SilentlyContinue) { Clear-Screen }
    Write-Host "============= プラットフォームアップロード設定 ============="
    Write-Host "  プラットフォーム : $($PlatformConfig.Name) (上限: $sizeDisp)"
    Write-Host "  品質方式         : $qualityDesc"
    Write-Host "  ハードウェア     : $selectedHW"
    Write-Host "  コーデック       : $encoderDisp"
    if ($PlatformConfig.NoMaxrate -or $selectedHW -ne "Intel" -or $selectedCodec -ne "VP9") { Write-Host "  品質ベースライン  : $qualityValue" }
    Write-Host "  プリセット       : $presetValue"
    Write-Host "  音声             : $($audioSetting.Description)"
    Write-Host "  解像度           : $(if ($scaleFilter) { $scaleFilter } else { '元の解像度' })"
    Write-Host "  出力形式         : .$extension"
    Write-Host "  出力FPS          : $(if ($PlatformConfig.OutputFrameRate) { "$($PlatformConfig.OutputFrameRate) fps (手動・CFR)" } else { '自動検出・CFR' })"
    if (-not $PlatformConfig.NoMaxrate) { Write-Host "  映像オプション   : (maxrateはファイル長から自動計算)" }
    Write-Host "============================================================"

    $confirm = Show-Menu -Title "この設定でよろしいですか？" -Choices @("はい", "いいえ、やり直します")
    if ($confirm -eq 1) { return Invoke-PlatformUploadSetup }

    $deinterlace = Select-DeinterlaceOption
    $finalVF = $scaleFilter
    if ($deinterlace -ne "None") {
        if ($finalVF) {
            $finalVF = "$deinterlace,$finalVF"
        }
        else {
            $finalVF = $deinterlace
        }
    }

    return @{
        IsSplitMode        = $false
        PlatformMode       = $true
        TwoPassMode        = $twoPassMode
        PlatformName       = $PlatformConfig.Name
        MaxFileSizeMB      = $PlatformConfig.MaxFileSizeMB
        PlatformFrameRate  = $PlatformConfig.OutputFrameRate
        QualityMode        = $qualityMode
        QualityValue       = $qualityValue
        HWEncoder          = $selectedHW
        CodecName          = $selectedCodec
        PresetValue        = $presetValue
        SpecificEncoder    = $specificEncoder
        ChipPreferred      = $chipOnly
        EncoderSettings    = @{
            Video     = $previewVideoOptions
            Audio     = $audioSetting.Options
            AudioType = $audioSetting.Type
        }
        OutputMode         = "Subfolder"
        OutputFixedPath    = ""
        AfterProcessAction = "None"
        Extension          = $extension
        Cut                = "No"
        Metadata           = "None"
        AdditionalVF       = $finalVF
        AdditionalArgs     = ""
    }
}
#endregion

#endregion


#region 外部音声同期・音声トラック合成
function Read-ExternalAudioSyncSettings {
    param([string]$VideoPath)

    $choice = Show-Menu -Title "外部音声の同期方法を選択してください（$([System.IO.Path]::GetFileName($VideoPath))）" -Choices @(
        "外部音声を使用しない",
        "波形から自動同期する",
        "手動オフセットを指定する"
    )
    if ($choice -le 0) { return $null }

    $externalAudioPath = ""
    while (-not $externalAudioPath) {
        $entered = (Read-Host "別録り音声ファイルのパス（空欄ならキャンセル）").Trim().Trim('"', "'")
        if (-not $entered) { return $null }
        if (Test-Path -LiteralPath $entered -PathType Leaf) {
            $externalAudioPath = (Resolve-Path -LiteralPath $entered).ProviderPath
        }
        else {
            Write-Host "指定された音声ファイルが見つからぬ: $entered" -ForegroundColor Yellow
        }
    }

    $settings = @{ AudioPath = $externalAudioPath; Manual = ($choice -eq 2) }
    if ($choice -eq 2) {
        $culture = [System.Globalization.CultureInfo]::InvariantCulture
        $style = [System.Globalization.NumberStyles]::Float
        while ($true) {
            $entered = Read-Host "動画上の外部音声開始位置を秒で指定（例: -0.35）"
            $manualOffset = 0.0
            if ([double]::TryParse($entered, $style, $culture, [ref]$manualOffset)) {
                $settings.ManualOffsetSeconds = $manualOffset
                break
            }
            Write-Host "オフセットは小数で入力するのじゃ。" -ForegroundColor Yellow
        }
    }
    return $settings
}

function Invoke-ExternalAudioSynthesis {
    param(
        [Parameter(Mandatory = $true)][string]$VideoPath,
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [string]$OutputPath = ""
    )
    $audioTool = Join-Path $global:ScriptDir "Tools\Audio\Sync-ExternalAudio.ps1"
    if (-not (Test-Path -LiteralPath $audioTool -PathType Leaf)) {
        throw "音声同期ツールが見つからぬ: $audioTool"
    }
    $syncArguments = @{
        Video = $VideoPath
        Audio = $Settings.AudioPath
        FfmpegPath = $global:Settings.FfmpegPath
        FfprobePath = $global:Settings.FfprobePath
    }
    if ($OutputPath) { $syncArguments.Output = $OutputPath }
    if ($Settings.Manual) { $syncArguments.ManualOffsetSeconds = [double]$Settings.ManualOffsetSeconds }

    Write-Log "外部音声同期: $($Settings.AudioPath)"
    & $audioTool @syncArguments
    $expectedOutput = if ($OutputPath) {
        $OutputPath
    }
    else {
        Join-Path ([System.IO.Path]::GetDirectoryName($VideoPath)) ([System.IO.Path]::GetFileNameWithoutExtension($VideoPath) + "_stereo_sync.mkv")
    }
    if (-not (Test-Path -LiteralPath $expectedOutput -PathType Leaf)) {
        throw "同期後の動画ファイルが作成されておらぬ: $expectedOutput"
    }
    Write-Log "外部音声の同期・合成完了: $expectedOutput"
    return $expectedOutput
}
#endregion

#region 音声のみエンコード（映像はパススルー・マルチトラック対応）
function Read-Mp4Box {
    param(
        [Parameter(Mandatory = $true)][System.IO.BinaryReader]$Reader,
        [Parameter(Mandatory = $true)][long]$ParentEnd
    )
    $start = $Reader.BaseStream.Position
    if ($start + 8 -gt $ParentEnd) { return $null }
    $size32 = [System.Net.IPAddress]::NetworkToHostOrder($Reader.ReadInt32())
    $type = [System.Text.Encoding]::ASCII.GetString($Reader.ReadBytes(4))
    $headerSize = 8
    $size = [long]$size32
    if ($size32 -eq 1) {
        $size = [System.Net.IPAddress]::NetworkToHostOrder($Reader.ReadInt64())
        $headerSize = 16
    }
    elseif ($size32 -eq 0) {
        $size = $ParentEnd - $start
    }
    if ($size -lt $headerSize -or $start + $size -gt $ParentEnd) { return $null }
    return @{
        Type = $type
        DataStart = $start + $headerSize
        Size = $size
        HeaderSize = $headerSize
        End = $start + $size
    }
}

function Get-Mp4TrackTitles {
    param([Parameter(Mandatory = $true)][string]$FilePath)
    $titles = @{}
    $ext = [System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()
    if ($ext -notin @('.mp4', '.m4v', '.mov', '.m4a')) { return $titles }
    try {
        $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $reader = New-Object System.IO.BinaryReader($fs)
            $fileEnd = $fs.Length
            $moov = $null
            while ($fs.Position + 8 -le $fileEnd) {
                $box = Read-Mp4Box -Reader $reader -ParentEnd $fileEnd
                if (-not $box) { break }
                if ($box.Type -eq 'moov') { $moov = $box; break }
                $fs.Position = $box.End
            }
            if (-not $moov) { return $titles }
            $fs.Position = $moov.DataStart
            while ($fs.Position + 8 -le $moov.End) {
                $trak = Read-Mp4Box -Reader $reader -ParentEnd $moov.End
                if (-not $trak) { break }
                if ($trak.Type -eq 'trak') {
                    $trackId = 0
                    $title = ''
                    $fs.Position = $trak.DataStart
                    while ($fs.Position + 8 -le $trak.End) {
                        $child = Read-Mp4Box -Reader $reader -ParentEnd $trak.End
                        if (-not $child) { break }
                        if ($child.Type -eq 'tkhd') {
                            $fs.Position = $child.DataStart
                            $version = $reader.ReadByte()
                            [void]$reader.ReadBytes(3)
                            if ($version -eq 0) { [void]$reader.ReadBytes(8) } else { [void]$reader.ReadBytes(16) }
                            $trackId = [System.Net.IPAddress]::NetworkToHostOrder($reader.ReadInt32())
                        }
                        elseif ($child.Type -eq 'udta') {
                            $fs.Position = $child.DataStart
                            while ($fs.Position + 8 -le $child.End) {
                                $grand = Read-Mp4Box -Reader $reader -ParentEnd $child.End
                                if (-not $grand) { break }
                                if ($grand.Type -eq 'name') {
                                    $payloadLen = [int]($grand.Size - $grand.HeaderSize)
                                    if ($payloadLen -gt 0 -and $payloadLen -lt 4096) {
                                        $bytes = $reader.ReadBytes($payloadLen)
                                        $title = [System.Text.Encoding]::UTF8.GetString($bytes).TrimEnd([char]0)
                                    }
                                }
                                $fs.Position = $grand.End
                            }
                        }
                        $fs.Position = $child.End
                    }
                    if ($trackId -gt 0 -and $title) { $titles[$trackId] = $title }
                }
                $fs.Position = $trak.End
            }
        }
        finally {
            $reader.Close()
            $fs.Close()
        }
    } catch {}
    return $titles
}

function Get-AudioOnlyTrackList {
    param([Parameter(Mandatory = $true)][string]$FilePath)
    $jsonStr = & $global:Settings.FfprobePath -v quiet -print_format json -show_streams -select_streams a "$FilePath" 2>$null | Out-String
    if (-not $jsonStr) { return @() }
    try { $json = $jsonStr | ConvertFrom-Json } catch { return @() }
    $mp4Titles = Get-Mp4TrackTitles -FilePath $FilePath
    $tracks = @()
    foreach ($s in @($json.streams)) {
        $lang = if ($s.tags -and $s.tags.language) { [string]$s.tags.language } else { 'und' }
        $title = ''
        if ($s.tags -and $s.tags.title) { $title = [string]$s.tags.title }
        elseif ($s.tags -and $s.tags.name) { $title = [string]$s.tags.name }
        if (-not $title) {
            $streamId = 0
            if ($s.id) {
                $sid = [string]$s.id
                if ($sid -match '^0x([0-9a-fA-F]+)$') { $streamId = [Convert]::ToInt32($Matches[1], 16) }
                else { [void][int]::TryParse($sid, [ref]$streamId) }
            }
            if ($streamId -gt 0 -and $mp4Titles.ContainsKey($streamId)) { $title = $mp4Titles[$streamId] }
            elseif ($mp4Titles.ContainsKey([int]$s.index + 1)) { $title = $mp4Titles[[int]$s.index + 1] }
        }
        $tracks += @{
            Index = [int]$s.index
            Codec = [string]$s.codec_name
            Channels = [int]$s.channels
            Language = $lang
            Title = $title
        }
    }
    return $tracks
}

function Test-AudioOnlyHasVideo {
    param([Parameter(Mandatory = $true)][string]$FilePath)
    $out = & $global:Settings.FfprobePath -v error -select_streams v:0 -show_entries stream=index -of csv=p=0 "$FilePath" 2>$null
    return ($out -match '\d')
}

function Format-AudioOnlyTrackLabel {
    param([Parameter(Mandatory = $true)][hashtable]$Track)
    $label = "[{0}] {1} {2}ch {3}" -f $Track.Index, $Track.Codec, $Track.Channels, $Track.Language
    if ($Track.Title) { $label += ' "' + $Track.Title + '"' }
    return $label
}

function Read-AudioOnlyTrackNumbers {
    param(
        [Parameter(Mandatory = $true)]$Tracks,
        [Parameter(Mandatory = $true)][string]$Title
    )
    Write-Host "  音声トラック一覧:"
    foreach ($t in $Tracks) { Write-Host "    $(Format-AudioOnlyTrackLabel -Track $t)" }
    $indexes = @($Tracks | ForEach-Object { [int]$_.Index })
    $maxIndex = ($indexes | Measure-Object -Maximum).Maximum
    while ($true) {
        $entered = (Read-Host "$Title (カンマ区切り、例: 0,2 / 空欄で全トラック)").Trim()
        if (-not $entered) { return @($indexes) }
        $nums = @()
        $valid = $true
        foreach ($part in @($entered -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            $n = 0
            if (-not [int]::TryParse($part, [ref]$n)) { $valid = $false; break }
            $nums += $n
        }
        if ($valid -and $nums.Count -gt 0 -and @($nums | Where-Object { $_ -lt 0 -or $_ -gt $maxIndex }).Count -eq 0) {
            return @($nums | Sort-Object -Unique)
        }
        Write-Host "  0 ~ $maxIndex の範囲でカンマ区切り入力するのじゃ。" -ForegroundColor Yellow
    }
}

function Read-AudioOnlyEncoder {
    $available = @()
    try {
        $lines = & $global:Settings.FfmpegPath -hide_banner -encoders 2>&1
        foreach ($line in $lines) {
            if ($line -match '^\s*A[\.\w]+\s+(aac|libopus|libvorbis|flac|libmp3lame|ac3|eac3)\s') {
                $available += $Matches[1]
            }
        }
    } catch {}
    $menu = @()
    if ($available -contains 'aac') { $menu += @{ Key = 'aac'; Label = 'AAC' } }
    if ($available -contains 'libopus') { $menu += @{ Key = 'libopus'; Label = 'Opus' } }
    if ($available -contains 'flac') { $menu += @{ Key = 'flac'; Label = 'FLAC (無損失)' } }
    if ($available -contains 'libmp3lame') { $menu += @{ Key = 'libmp3lame'; Label = 'MP3' } }
    if ($available -contains 'ac3') { $menu += @{ Key = 'ac3'; Label = 'AC3' } }
    if ($available -contains 'eac3') { $menu += @{ Key = 'eac3'; Label = 'E-AC3' } }
    if ($available -contains 'libvorbis') { $menu += @{ Key = 'libvorbis'; Label = 'Vorbis' } }
    if ($menu.Count -eq 0) { $menu += @{ Key = 'aac'; Label = 'AAC' } }
    $idx = Show-Menu -Title "音声エンコーダーを選択" -Choices @($menu | ForEach-Object { $_.Label })
    if ($idx -lt 0) { return $null }
    $key = $menu[$idx].Key
    $label = $menu[$idx].Label
    if ($key -eq 'flac') {
        return @{ Key = $key; Args = @('-c:a', 'flac'); Description = "$label (無損失)" }
    }
    $brChoices = @('320k', '256k', '192k', '128k', '96k', 'カスタム')
    $brIndex = Show-Menu -Title "$label のビットレートを選択" -Choices $brChoices
    if ($brIndex -lt 0) { return $null }
    if ($brIndex -eq 5) { $br = (Read-Host 'ビットレートを入力 (例: 160k)').Trim() }
    else { $br = $brChoices[$brIndex] }
    if (-not $br) { return $null }
    return @{ Key = $key; Args = @('-c:a', $key, '-b:a', $br); Description = "$label $br" }
}

function Read-AudioOnlySettings {
    param([Parameter(Mandatory = $true)][string]$VideoPath)
    $tracks = @(Get-AudioOnlyTrackList -FilePath $VideoPath)
    if ($tracks.Count -eq 0) {
        Write-Log "音声トラックが見つからぬ: $VideoPath" -Level "ERROR"
        return $null
    }
    Write-Host "  音声トラック: $($tracks.Count) 本"

    $useChoice = Show-Menu -Title "使用する音声トラックを選択してください。" -Choices @(
        "全トラックを使用 ($($tracks.Count)本)",
        "一部トラックのみ使用（番号指定）"
    )
    if ($useChoice -lt 0) { return $null }
    if ($useChoice -eq 0) { $selected = @($tracks | ForEach-Object { [int]$_.Index }) }
    else { $selected = @(Read-AudioOnlyTrackNumbers -Tracks $tracks -Title '使用するトラック番号') }
    if ($selected.Count -eq 0) { return $null }

    $modeChoice = Show-Menu -Title "音声トラックの処理方法を選択してください。" -Choices @(
        '全てエンコード',
        '一部のみエンコード、残りはパススルー',
        '全てパススルー（コピー）'
    )
    if ($modeChoice -lt 0) { return $null }

    $encodeTracks = @()
    $encoder = $null
    if ($modeChoice -eq 0) { $encodeTracks = @($selected) }
    elseif ($modeChoice -eq 1) {
        $selectedTracks = @($tracks | Where-Object { $selected -contains [int]$_.Index })
        $encodeTracks = @(Read-AudioOnlyTrackNumbers -Tracks $selectedTracks -Title 'エンコードするトラック番号')
        if ($encodeTracks.Count -eq 0) { return $null }
    }
    if ($modeChoice -ne 2) {
        $encoder = Read-AudioOnlyEncoder
        if (-not $encoder) { return $null }
    }

    return @{
        SelectedTracks = @($selected)
        EncodeTracks = @($encodeTracks)
        Mode = @('all', 'partial', 'copy')[$modeChoice]
        Encoder = $encoder
        TrackInfo = $tracks
        HasVideo = (Test-AudioOnlyHasVideo -FilePath $VideoPath)
    }
}

function New-AudioOnlyFfmpegArguments {
    param(
        [Parameter(Mandatory = $true)][string]$InputPath,
        [Parameter(Mandatory = $true)][string]$OutputPath,
        [Parameter(Mandatory = $true)][hashtable]$Settings
    )
    $parts = @('-hide_banner', '-nostdin', '-y', '-i', ('"' + $InputPath + '"'))
    if ($Settings.HasVideo) {
        $parts += @('-map', '0:v:0', '-c:v', 'copy')
    }
    # ffprobe の stream.index はファイル全体の通し番号だが、ffmpeg の 0:a:N は音声内の連番。
    # TrackInfo の並びから音声内連番へ変換する。
    $audioIndexes = @()
    if ($Settings.TrackInfo) {
        $audioIndexes = @($Settings.TrackInfo | ForEach-Object { [int]$_.Index })
    }
    foreach ($idx in $Settings.SelectedTracks) {
        $audioPos = [int]$idx
        if ($audioIndexes.Count -gt 0) {
            $found = [array]::IndexOf($audioIndexes, [int]$idx)
            if ($found -ge 0) { $audioPos = $found }
        }
        $parts += @('-map', "0:a:$audioPos")
        if ($Settings.EncodeTracks -contains [int]$idx) {
            $parts += @($Settings.Encoder.Args)
        }
        else {
            $parts += @('-c:a', 'copy')
        }
    }
    $parts += ('"' + $OutputPath + '"')
    return ($parts -join ' ')
}

function Invoke-AudioOnlyEncode {
    param(
        [Parameter(Mandatory = $true)][string]$VideoPath,
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [string]$OutputPath = ''
    )
    $resolved = (Resolve-Path -LiteralPath $VideoPath).ProviderPath
    if (-not $OutputPath) {
        $dir = [System.IO.Path]::GetDirectoryName($resolved)
        $base = [System.IO.Path]::GetFileNameWithoutExtension($resolved)
        $OutputPath = Join-Path $dir "${base}_audio.mkv"
    }
    $arguments = New-AudioOnlyFfmpegArguments -InputPath $resolved -OutputPath $OutputPath -Settings $Settings
    $duration = 0
    try {
        $d = & $global:Settings.FfprobePath -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$resolved" 2>$null
        if ($d -match '^[\d\.]+$') { $duration = [double]$d }
    } catch {}
    Write-Log "音声のみエンコード: $OutputPath"
    Write-Log "  ffmpeg 引数: $arguments" -Level "DEBUG"
    $result = Invoke-FfmpegEncode -Arguments $arguments -DurationSeconds $duration
    if ($result.ExitCode -ne 0) {
        throw "音声のみエンコードに失敗しました (exit=$($result.ExitCode))。"
    }
    if (-not (Test-Path -LiteralPath $OutputPath -PathType Leaf)) {
        throw "出力ファイルが作成されておらぬ: $OutputPath"
    }
    Write-Log "音声のみエンコード完了: $OutputPath"
    return $OutputPath
}
#endregion

#region メイン処理

#region モード選択・セットアップ
function Start-MainProcess {
    Write-Log -Message "=============== エンコード処理開始 ===============" -NoTimestamp

    # --- ハードウェア自動スキャン ---
    Write-Log "ハードウェアをスキャン中..."
    $hwScriptPath = Join-Path $global:ScriptDir "Get-HardwareInfo.ps1"
    if (Test-Path $hwScriptPath) {
        $null = . $hwScriptPath
    }

    # --- ハードウェアデコード選択 (対応HWのみ表示) ---
    $allAccelChoices = @(
        @{ Label = "使用しない (CPUデコード)"; Accel = "" },
        @{ Label = "NVIDIA (cuda)"; Accel = "cuda" },
        @{ Label = "Intel (qsv)"; Accel = "qsv" },
        @{ Label = "AMD (amf)"; Accel = "amf" },
        @{ Label = "推奨・Windows標準 (d3d11va)"; Accel = "d3d11va" },
        @{ Label = "Windows汎用 (dxva2)"; Accel = "dxva2" },
        @{ Label = "Vulkan (vulkan)"; Accel = "vulkan" },
        @{ Label = "VAAPI (vaapi)"; Accel = "vaapi" }
    )
    # Windows 専用 API と Linux 専用 VAAPI を OS ごとに絞る
    $allAccelChoices = @($allAccelChoices | Where-Object {
        $_.Accel -eq "" -or
        $_.Accel -in @("cuda", "qsv", "amf", "vulkan") -or
        ($IsWindows -and $_.Accel -in @("d3d11va", "dxva2")) -or
        (-not $IsWindows -and $_.Accel -eq "vaapi")
    })
    $hwInfo = $global:HardwareInfo
    $filteredAccel = @()
    foreach ($entry in $allAccelChoices) {
        if ($entry.Accel -eq "") {
            # CPUデコードは常に表示
            $filteredAccel += $entry
        }
        elseif ($hwInfo -and $hwInfo.ScanCompleted) {
            if ($hwInfo.AvailableHwAccels -contains $entry.Accel) {
                $filteredAccel += $entry
            }
        }
        else {
            # スキャン結果なし → 全て表示
            $filteredAccel += $entry
        }
    }
    $hwAccelChoices = @($filteredAccel | ForEach-Object { $_.Label })
    $hwAccelMap = @($filteredAccel | ForEach-Object { $_.Accel })

    $hwAccelIndex = Show-Menu -Title "ハードウェアのスキャンが完了しました。`n使用するハードウェアデコードを選択してください。" -Choices $hwAccelChoices -NoClear
    $hwAccelOption = ""
    if ($hwAccelIndex -gt 0) {
        $selectedHwAccel = $hwAccelMap[$hwAccelIndex]
        $hwAccelOption = "-hwaccel $selectedHwAccel"
        # d3d11va (AMD等) 使用時は出力フォーマットd3d11でGPUメモリ上に保持する
        # ※ソフトウェアフィルターやCPUエンコーダー使用時は hwdownload が自動挿入される
        if ($selectedHwAccel -eq "d3d11va") {
            $hwAccelOption = Set-HwAccelOutputFormat -ArgString $hwAccelOption -Format 'd3d11'
        }
        # NVIDIA cuda 使用時も出力フォーマットcudaでGPUメモリ上に保持する
        if ($selectedHwAccel -eq "cuda") {
            $hwAccelOption = Set-HwAccelOutputFormat -ArgString $hwAccelOption -Format 'cuda'
        }
        # Intel QSV は qsv フォーマットを指定
        if ($selectedHwAccel -eq "qsv") {
            $hwAccelOption = Set-HwAccelOutputFormat -ArgString $hwAccelOption -Format 'qsv'
        }
        # DXVA2 の場合は dxva2 を指定
        if ($selectedHwAccel -eq "dxva2") {
            $hwAccelOption = Set-HwAccelOutputFormat -ArgString $hwAccelOption -Format 'dxva2_vld'
        }
        # AMD/AMF は d3d11 出力を使うのが一般的
        if ($selectedHwAccel -eq "amf") {
            $hwAccelOption = Set-HwAccelOutputFormat -ArgString $hwAccelOption -Format 'amf'
        }
        # Vulkan 使用時は出力フォーマットvulkanでGPUメモリ上に保持する
        if ($selectedHwAccel -eq "vulkan") {
            $hwAccelOption = Set-HwAccelOutputFormat -ArgString $hwAccelOption -Format 'vulkan'
        }
        # Linux の VAAPI はデバイス指定が必須。VAAPI surface を維持して後段の scale_vaapi に渡す
        if ($selectedHwAccel -eq "vaapi") {
            $hwAccelOption = "-vaapi_device $($global:Settings.VaapiDevicePath) -hwaccel vaapi -hwaccel_output_format vaapi"
        }
    }

    # --- 実行モード選択 ---
    $modeChoices = @("通常モード (一つずつ対話形式で設定)", "テンプレートから選択", "プラットフォーム向けアップロード (Twitter/Discord/catbox.moe)", "中間ファイル作成モード (高画質・MKV・音声設定可)", "チャプター/字幕分割モード (分割して再エンコード)", "外部音声同期・マルチトラック合成（映像の再エンコードなし）", "音声のみエンコード（映像はパススルー・マルチトラック対応）")
    # Delete は設定を最初（モード選択）まで戻すため、モード選択と設定全体をループする。
    while ($true) {
    while ($true) {
        $selectedMode = Show-Menu -Title "実行モードを選択してください。" -Choices $modeChoices
        if ($global:CtrlCRequested) { return }
        if ($selectedMode -eq -1) { return }
        if ($selectedMode -eq -2 -or $selectedMode -eq -3) { continue }
        break
    }

    if ($selectedMode -eq 5) {
        $backToMode = $false
        foreach ($inputFile in $Path) {
            $inputFile = $inputFile.Trim('"')
            if (-not (Test-Path -LiteralPath $inputFile -PathType Leaf)) {
                Write-Log "動画ファイルが見つからぬ: $inputFile" -Level "ERROR"
                continue
            }
            $syncSettings = Read-ExternalAudioSyncSettings -VideoPath $inputFile
            if (-not $syncSettings) {
                if ($global:MenuNav -eq 'allback') {
                    $global:MenuNav = ''
                    $backToMode = $true
                    break
                }
                continue
            }
            try {
                $resolvedInput = (Resolve-Path -LiteralPath $inputFile).ProviderPath
                $null = Invoke-ExternalAudioSynthesis -VideoPath $resolvedInput -Settings $syncSettings
            }
            catch {
                Write-Log "外部音声同期に失敗: $_" -Level "ERROR"
            }
        }
        if ($backToMode) { continue }
        return
    }

    if ($selectedMode -eq 6) {
        $backToMode = $false
        foreach ($inputFile in $Path) {
            $inputFile = $inputFile.Trim('"')
            if (-not (Test-Path -LiteralPath $inputFile -PathType Leaf)) {
                Write-Log "動画ファイルが見つからぬ: $inputFile" -Level "ERROR"
                continue
            }
            $resolvedInput = (Resolve-Path -LiteralPath $inputFile).ProviderPath
            $audioOnlySettings = Read-AudioOnlySettings -VideoPath $resolvedInput
            if (-not $audioOnlySettings) {
                if ($global:MenuNav -eq 'allback') {
                    $global:MenuNav = ''
                    $backToMode = $true
                    break
                }
                continue
            }
            try {
                $null = Invoke-AudioOnlyEncode -VideoPath $resolvedInput -Settings $audioOnlySettings
            }
            catch {
                Write-Log "音声のみエンコードに失敗: $_" -Level "ERROR"
            }
        }
        if ($backToMode) { continue }
        return
    }

    $config = $null
    switch ($selectedMode) {
        0 { $config = Invoke-InteractiveSetup }
        1 {
            $global:MenuBackHandler = $true
            $config = Invoke-TemplateSelect
            $global:MenuBackHandler = $false
        }
        2 {
            $global:MenuBackHandler = $true
            $config = Invoke-PlatformUploadSetup
            $global:MenuBackHandler = $false
        }
        3 { $config = Invoke-IntermediateMode }
        4 { $config = Invoke-SplitModeSetup }
    }
    if (-not $config) {
        if ($global:CtrlCRequested) { return }
        if ($global:MenuNav -eq 'allback' -or $global:MenuNav -eq 'back') {
            # Delete／Backspace／テンプレート無し: 最初のモード選択へ戻る
            $global:MenuNav = ''
            continue
        }
        Write-Log "設定がキャンセルされたため、処理を中断します。"; return
    }
    if (-not (Invoke-TemplateOptions -Config $config)) {
        if ($global:MenuNav -eq 'allback' -or $global:MenuNav -eq 'back') {
            # Delete／Backspace: モード選択まで戻る
            $global:MenuNav = ''
            continue
        }
        Write-Log "テンプレート設定がキャンセルされました。"
        return
    }
    break
    }

    $fileCount = 0; $totalFiles = $Path.Count
    foreach ($inputFile in $Path) {
        $inputFile = $inputFile.Trim('"')
        $fileCount++
        if (Get-Command -Name 'Clear-Screen' -CommandType Function -ErrorAction SilentlyContinue) { Clear-Screen }
        Write-Log "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++" -NoTimestamp
        Write-Log " [ $fileCount / $totalFiles 個目のファイル処理開始 ]"
        Write-Log " ファイル名: $(Split-Path -Leaf $inputFile)"
        Write-Log "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++" -NoTimestamp
        
        if ($config.IsSplitMode) {
            Invoke-SplitEncodeFile -InputFile $inputFile -Config $config -HwAccelOption $hwAccelOption
        }
        else {
            if ($config.ExternalAudioPrompt) {
                $config['ExternalAudioSync'] = Read-ExternalAudioSyncSettings -VideoPath $inputFile
            }
            Invoke-EncodeFile -InputFile $inputFile -Config $config -HwAccelOption $hwAccelOption
        }
    }
    Write-Log "================ 全ての処理が完了しました ================" -NoTimestamp
    Invoke-AfterProcessAction -Action $config.AfterProcessAction
}

function Invoke-InteractiveSetup {
    $encoderSettings = Select-EncoderProfile
    if (-not $encoderSettings) { Write-Log "エンコード設定が中止されました。"; return $null }

    $outputMode = "Subfolder"; $outputFixedPath = ""
    if ((Show-Menu -Title "出力先を固定しますか？" -Choices @("いいえ (入力元と同じ階層のsubfolder)", "はい (固定フォルダを指定)")) -eq 1) {
        while (-not $outputFixedPath) {
            $outputFixedPath = Read-Host "固定出力先のパスを入力してください"
            if (-not (Test-Path -LiteralPath $outputFixedPath)) {
                try { New-Item -Path $outputFixedPath -ItemType Directory -ErrorAction Stop | Out-Null }
                catch { Write-Warning "フォルダの作成に失敗しました: $_"; $outputFixedPath = "" }
            }
        }
        $outputMode = "Fixed"
    }
    
    $powerActions = if ($IsWindows) { @("None", "Shutdown", "Reboot", "Hibernate") } else { @("None") }
    $powerLabels = if ($IsWindows) { @("何もしない", "シャットダウン", "再起動", "休止") } else { @("何もしない") }
    $afterProcessAction = $powerActions[(Show-Menu -Title "エンコード完了後どうしますか？" -Choices $powerLabels)]
    $extension = @("mp4", "mov", "mkv", "webm")[(Show-Menu -Title "出力ファイルの拡張子を選択してください。" -Choices @("mp4", "mov", "mkv", "webm"))]
    $cut = @("No", "Yes")[(Show-Menu -Title "動画をカットしますか？ (LosslessCutを使用)" -Choices @("いいえ", "はい"))]
    $metadata = @("ExifTool", "Ffmpeg", "None")[(Show-Menu -Title "動画のメタデータ(撮影日時など)を保持しますか？" -Choices @("ExifToolで全コピー", "ffmpeg形式で一部保持", "保持しない"))]
    
    $deinterlace = Select-DeinterlaceOption

    $additionalVF = ""; $additionalArgs = ""
    if ((Show-Menu -Title "追加のビデオフィルター(-vf)やオプションを使いますか？" -Choices @("いいえ", "はい")) -eq 1) {
        $additionalVF = Read-Host "ffmpegの「-vf」として使用するフィルターを入力 (例: scale=1280:-1)"
        $additionalArgs = Read-Host "その他のffmpeg引数を追加 (例: -max_muxing_queue_size 1024)"
    }
    if ($deinterlace -ne "None") {
        if ($additionalVF) {
            $additionalVF = "$deinterlace,$additionalVF"
        }
        else {
            $additionalVF = $deinterlace
        }
    }

    $currentConfig = @{
        IsSplitMode = $false
        EncoderSettings = $encoderSettings; OutputMode = $outputMode; OutputFixedPath = $outputFixedPath
        AfterProcessAction = $afterProcessAction; Extension = $extension; Cut = $cut; Metadata = $metadata
        AdditionalVF = $additionalVF; AdditionalArgs = $additionalArgs
    }

    return $currentConfig
}

function Invoke-TemplateSelect {
    $templates = Get-ChildItem -LiteralPath $global:Settings.TemplateDir -Filter "*.psd1" | Where-Object { $_.Name -notmatch "^config.*\.psd1$" }
    if (-not $templates) { Write-Log "テンプレートファイルが見つかりませぬ..."; $null = Read-Host "何かキーを押して戻る"; $global:MenuNav = 'allback'; return $null }
    $templateNames = $templates | ForEach-Object { $_.BaseName }
    $selectedIndex = Show-Menu -Title "使用するテンプレートを選択してください。" -Choices $templateNames
    if ($selectedIndex -lt 0) { return $null }
    $selectedTemplatePath = $templates[$selectedIndex].FullName
    Write-Log "`"$($templateNames[$selectedIndex])`" を読み込みます..."
    return (Import-CliXml -Path $selectedTemplatePath)
}

function Invoke-IntermediateMode {
    Write-Log "中間ファイル用のエンコードオプションを設定します..."
    $encoderSettings = Select-EncoderProfile -Intermediate
    if (-not $encoderSettings) { Write-Log "エンコード設定が中止されました。"; return $null }
    return @{
        IsSplitMode = $false
        EncoderSettings = $encoderSettings; OutputMode = "Subfolder"; OutputFixedPath = ""
        AfterProcessAction = "None"; Extension = "mkv"; Cut = "No"; Metadata = "ExifTool"
        AdditionalVF = ""; AdditionalArgs = ""
    }
}

function Invoke-SplitModeSetup {
    Write-Log "チャプター/字幕分割モードの設定を行います。"
    $encoderSettings = Select-EncoderProfile
    if (-not $encoderSettings) { Write-Log "エンコード設定が中止されました。"; return $null }

    $splitSource = @("InternalChapter", "ExternalSRT")[(Show-Menu -Title "分割に使用するソースを選択してください" -Choices @("内部チャプターを使用", "外部SRT字幕ファイルを使用"))]
    
    $namingStyle = @("Text", "Number")[(Show-Menu -Title "分割後のファイル名規則を選択してください" -Choices @("チャプター/字幕のテキストを使用 (例: 元名_チャプター名.mp4)", "連番のみを使用 (例: 元名_01.mp4)"))]

    $extension = @("mp4", "mov", "mkv", "webm")[(Show-Menu -Title "出力ファイルの拡張子を選択してください。" -Choices @("mp4", "mov", "mkv", "webm"))]
    $powerActions = if ($IsWindows) { @("None", "Shutdown", "Reboot", "Hibernate") } else { @("None") }
    $powerLabels = if ($IsWindows) { @("何もしない", "シャットダウン", "再起動", "休止") } else { @("何もしない") }
    $afterProcessAction = $powerActions[(Show-Menu -Title "エンコード完了後どうしますか？" -Choices $powerLabels)]

    return @{
        IsSplitMode        = $true
        EncoderSettings    = $encoderSettings
        SplitSource        = $splitSource
        NamingStyle        = $namingStyle
        Extension          = $extension
        AfterProcessAction = $afterProcessAction
    }
}
#endregion

#region 分割エンコード
function Invoke-SplitEncodeFile {
    param ([string]$InputFile, [hashtable]$Config, [string]$HwAccelOption)

    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($InputFile)
    $inputDir = Split-Path -Parent $InputFile
    
    # 出力先は「元ファイル名」のフォルダ
    $outputBaseDir = Join-Path $inputDir $baseName
    if (-not (Test-Path -LiteralPath $outputBaseDir)) { $null = New-Item -Path $outputBaseDir -ItemType Directory -Force }

    # --- ログファイル初期化 ---
    Initialize-LogFile -OutputDir $outputBaseDir

    try {
        # --- エンコード設定をログに記録 ---
        Write-Log "========= エンコード設定 (分割モード) =========" -NoTimestamp
        Write-Log "映像オプション : $($Config.EncoderSettings.Video)"
        Write-Log "音声オプション : $($Config.EncoderSettings.Audio) (タイプ: $($Config.EncoderSettings.AudioType))"
        Write-Log "分割ソース     : $($Config.SplitSource)"
        Write-Log "命名規則       : $($Config.NamingStyle)"
        Write-Log "出力形式       : .$($Config.Extension)"
        if ($HwAccelOption) { Write-Log "HWデコード     : $HwAccelOption" }

        # --- 入力ファイル情報をログに記録 ---
        Write-Log "========= 入力ファイル情報 =========" -NoTimestamp
        Write-Log (Get-MediaInfoString -FilePath $InputFile)

        $segments = @()
        $tempDir = Join-Path $outputBaseDir "temp_$baseName"
        if (-not (Test-Path -LiteralPath $tempDir)) { $null = New-Item -Path $tempDir -ItemType Directory -Force }

        if ($Config.SplitSource -eq "ExternalSRT") {
            $srtFile = Join-Path $inputDir "$baseName.srt"
            if (-not (Test-Path -LiteralPath $srtFile)) {
                Write-Log "SRTファイルが見つかりません: $srtFile" -Level "ERROR"
                Write-Log "このファイルはスキップします。" -Level "ERROR"
                return
            }
            Write-Log "SRTファイルを解析中... ($srtFile)"
            $srtContent = Get-Content -LiteralPath $srtFile -Encoding UTF8 -Raw
            $regex = [regex] '(?ms)(\d+)\s+(\d{2}:\d{2}:\d{2}[,.]\d{3})\s+-->\s+(\d{2}:\d{2}:\d{2}[,.]\d{3})\s+(.*?)(?=\r?\n\r?\n|\z)'
            $matches = $regex.Matches($srtContent)
            
            foreach ($m in $matches) {
                $startTime = $m.Groups[2].Value.Replace(',', '.')
                $endTime = $m.Groups[3].Value.Replace(',', '.')
                $text = $m.Groups[4].Value -replace '\r?\n', ' '
                $segments += @{ Start = $startTime; End = $endTime; Name = $text.Trim() }
            }
        }
        elseif ($Config.SplitSource -eq "InternalChapter") {
            Write-Log "チャプター情報を取得中..."
            $oldEncoding = [Console]::OutputEncoding
            try {
                [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
                $jsonStr = & $global:Settings.FfprobePath -v quiet -print_format json -show_chapters "$InputFile" | Out-String
            }
            finally {
                [Console]::OutputEncoding = $oldEncoding
            }
            $json = $jsonStr | ConvertFrom-Json
            
            if (-not $json.chapters) {
                Write-Log "チャプター情報が見つかりません。このファイルはスキップします。" -Level "WARN"
                return
            }

            foreach ($chap in $json.chapters) {
                $segments += @{ Start = $chap.start_time; End = $chap.end_time; Name = $chap.tags.title }
            }
        }

        $count = 1
        $totalSegments = $segments.Count
        Write-Log "$totalSegments 個のセグメントを検出しました。"
        # セグメント一覧をログに記録
        foreach ($s in $segments) {
            Write-Log "  セグメント: $($s.Start) -> $($s.End) $(if ($s.Name) { "[$($s.Name)]" })" -Level "DEBUG"
        }

        foreach ($seg in $segments) {
            $suffix = ""
            if ($Config.NamingStyle -eq "Text" -and $seg.Name) {
                $safeName = Sanitize-FileName -Name $seg.Name
                $suffix = "_$safeName"
            }
            else {
                $suffix = "_{0:D2}" -f $count
            }
            
            $outputFileName = "${baseName}${suffix}.$($Config.Extension)"
            $outputFilePath = Join-Path $outputBaseDir $outputFileName
            
            if (Test-Path -LiteralPath $outputFilePath) {
                $suffix += "_{0:D2}" -f $count
                $outputFileName = "${baseName}${suffix}.$($Config.Extension)"
                $outputFilePath = Join-Path $outputBaseDir $outputFileName
            }

            Write-Log "--- セグメント [$count/$totalSegments]: $outputFileName ($($seg.Start) -> $($seg.End)) ---"
            
            # セグメントの長さを計算 (進捗表示用)
            $segDuration = 0
            try {
                $segDuration = [TimeSpan]::Parse($seg.End).TotalSeconds - [TimeSpan]::Parse($seg.Start).TotalSeconds
            }
            catch {}

            # --- 音声処理の準備 ---
            $audioOptions = $Config.EncoderSettings.Audio
            $tempAudioOutFile = ""
            $audioEncType = $Config.EncoderSettings.AudioType
            $tempWavFile = Join-Path $tempDir "temp_audio_seg.wav"
            
            if ($audioEncType -eq "qaac" -or $audioEncType -eq "nero" -or $audioEncType -eq "fdkaac") {
                $encPath = Get-EncoderPath -Type $audioEncType

                if (-not (Test-CommandExists -Command $encPath)) {
                    $fb = Invoke-AudioEncoderFallback -InputFile $InputFile -ContainerExtension $Config.Extension -Reason "外部エンコーダー '$encPath' が見つかりません。"
                    $audioOptions = $fb.Options
                }
                else {
                    $wavArgsStr = "-hide_banner -loglevel error -y -ss $($seg.Start) -to $($seg.End) -i `"$InputFile`" -vn -map_chapters -1 -map_metadata -1 -f wav `"$tempWavFile`""
                    $result = Invoke-ExternalProcess -FilePath $global:Settings.FfmpegPath -Arguments $wavArgsStr -Label "WAV切り出し中..."
                    
                    if ($result.ExitCode -ne 0) {
                        $fb = Invoke-AudioEncoderFallback -InputFile $InputFile -ContainerExtension $Config.Extension -Reason "WAV変換失敗。"
                        $audioOptions = $fb.Options
                    }
                    else {
                        $tempAudioOutFile = Join-Path $tempDir "temp_audio_seg.m4a"
                        $encArgs = ""
                        
                        if ($audioEncType -eq "qaac") {
                            $encArgs = "$($Config.EncoderSettings.Audio) `"$tempWavFile`" -o `"$tempAudioOutFile`""
                        }
                        elseif ($audioEncType -eq "nero") {
                            $encArgs = "$($Config.EncoderSettings.Audio) -if `"$tempWavFile`" -of `"$tempAudioOutFile`""
                        }
                        elseif ($audioEncType -eq "fdkaac") {
                            $encArgs = "$($Config.EncoderSettings.Audio) -o `"$tempAudioOutFile`" `"$tempWavFile`""
                        }
                        
                        $result = Invoke-ExternalProcess -FilePath $encPath -Arguments $encArgs -Label "$($audioEncType)でエンコード処理中..."
                        if ($result.ExitCode -eq 0) {
                            $audioOptions = ""
                        }
                        else {
                            $fb = Invoke-AudioEncoderFallback -InputFile $InputFile -ContainerExtension $Config.Extension -Reason "$($audioEncType)失敗 (終了コード: $($result.ExitCode))。"
                            $audioOptions = $fb.Options
                            $tempAudioOutFile = ""
                        }
                    }
                }
            }

            # --- 映像エンコードと結合 ---
            $effectiveHwAccelOption = Get-EffectiveHwAccelOption -HwAccelOption $HwAccelOption -VideoOptions $Config.EncoderSettings.Video
            $filterPipeline = Resolve-VideoFilterPipeline -HwAccelOption $effectiveHwAccelOption -VideoOptions $Config.EncoderSettings.Video -VideoFilter $Config.AdditionalVF -EncoderSettings $Config.EncoderSettings -InputPath $InputFile
            $effectiveHwAccelOption = $filterPipeline.HwAccelOption
            $ffmpegArgsList = @("-hide_banner", "-y")
            if ($effectiveHwAccelOption) { $ffmpegArgsList += $effectiveHwAccelOption.Split(' ', [System.StringSplitOptions]::RemoveEmptyEntries) }
            $vaapiDeviceOption = Get-VaapiDeviceOption -HwAccelOption $effectiveHwAccelOption -VideoOptions $Config.EncoderSettings.Video
            if ($vaapiDeviceOption) { $ffmpegArgsList += $vaapiDeviceOption.Split(' ', [System.StringSplitOptions]::RemoveEmptyEntries) }
            
            $ffmpegArgsList += @("-ss", "$($seg.Start)", "-to", "$($seg.End)")
            $ffmpegArgsList += @("-i", "`"$InputFile`"")

            if ($tempAudioOutFile) {
                $ffmpegArgsList += @("-i", "`"$tempAudioOutFile`"")
            }

            $ffmpegArgsList += @("-map_chapters", "-1", "-map_metadata", "-1")

            $splitOptions = [System.StringSplitOptions]::RemoveEmptyEntries
            $ffmpegArgsList += $Config.EncoderSettings.Video.Split(' ', $splitOptions)

            if ($filterPipeline.Filter) { $ffmpegArgsList += @("-vf", ('"{0}"' -f $filterPipeline.Filter)) }

            if ($tempAudioOutFile) {
                $ffmpegArgsList += @("-map", "0:v:0", "-map", "$($audioInputIndex):a:0", "-c:a", "copy")
            }
            else {
                $audioArgs = $audioOptions.Split(' ', $splitOptions)
                $ffmpegArgsList += $audioArgs
                if ($audioOptions -match '-c:a\s+libopus') {
                    $mappingFamily = Get-AudioMappingFamily -FilePath $InputFile
                    if ($mappingFamily) {
                        $ffmpegArgsList += $mappingFamily.Split(' ', $splitOptions)
                        Write-Log "音声マッピングファミリー適用: $mappingFamily" -Level "DEBUG"
                    }
                }
            }

            $ffmpegArgsList = Add-PreservedFrameRateOption -Arguments $ffmpegArgsList -VideoOptions $Config.EncoderSettings.Video -ExtraArguments "" -VideoFilter $filterPipeline.Filter
            $ffmpegArgsList += "`"$outputFilePath`""
            $finalArgString = $ffmpegArgsList -join ' '

            if (Get-Command Invoke-EncodeWithFallback -ErrorAction SilentlyContinue) {
                $result = Invoke-EncodeWithFallback -Arguments $finalArgString -HwAccelOption $effectiveHwAccelOption `
                    -VideoFilter $filterPipeline.Filter -VideoOptions $Config.EncoderSettings.Video `
                    -DurationSeconds $segDuration -Label "セグメント: $outputFileName"
                # HWアクセルを諦めた場合は後続セグメントにも反映する（従来動作を維持）
                if ($result.Tier -eq 'NoHwAccel') { $HwAccelOption = "" }
            }
            else {
                $result = Invoke-QsvEncodeWithDepthFallback -Arguments $finalArgString -DurationSeconds $segDuration
            }

            if ($result.ExitCode -ne 0) {
                Write-Log "セグメントエンコードエラー: $outputFileName" -Level "ERROR"
            }
            else {
                # 出力ファイルサイズを記録
                if (Test-Path -LiteralPath $outputFilePath) {
                    $outSize = (Get-Item $outputFilePath).Length
                    Write-Log "  出力: $outputFileName ($([math]::Round($outSize / 1MB, 2)) MB)"
                }
            }
            $count++
        }
        
        # 終了後クリーンアップ
        if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force; Write-Log "一時ファイルをクリーンアップしました。" -Level "DEBUG" }
        Write-Log "全セグメントの処理が完了しました。"
    }
    catch {
        Write-Log "予期せぬエラー: $_" -Level "ERROR"
        Write-Log "スタックトレース: $($_.ScriptStackTrace)" -Level "ERROR"
    }
}
#endregion

#region 通常エンコード
function Invoke-EncodeFile {
    param ([string]$InputFile, [hashtable]$Config, [string]$HwAccelOption)
    
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($InputFile)
    $inputDir = Split-Path -Parent $InputFile
    $outputDir = if ($Config.OutputMode -eq "Fixed") { $Config.OutputFixedPath } else { Join-Path $inputDir "encoded_output" }
    if (-not (Test-Path -LiteralPath $outputDir)) { $null = New-Item -Path $outputDir -ItemType Directory -Force }
    
    # --- ログファイル初期化 ---
    Initialize-LogFile -OutputDir $outputDir

    try {
        # --- エンコード設定をログに記録 ---
        Write-Log "========= エンコード設定 =========" -NoTimestamp
        Write-Log "映像オプション : $($Config.EncoderSettings.Video)"
        Write-Log "音声オプション : $($Config.EncoderSettings.Audio) (タイプ: $($Config.EncoderSettings.AudioType))"
        Write-Log "出力形式: .$($Config.Extension) / メタデータ保持: $($Config.Metadata) / カット: $($Config.Cut)"
        if ($HwAccelOption) { Write-Log "HWデコード     : $HwAccelOption" }
        if ($Config.AdditionalVF) { Write-Log "追加フィルター : $($Config.AdditionalVF)" }
        if ($Config.AdditionalArgs) { Write-Log "追加引数       : $($Config.AdditionalArgs)" }

        # --- 入力ファイル情報をログに記録 ---
        Write-Log "========= 入力ファイル情報 =========" -NoTimestamp
        Write-Log (Get-MediaInfoString -FilePath $InputFile)
        $inputDuration = Get-InputDuration -FilePath $InputFile

        $outputFile = Join-Path $outputDir "$baseName.$($Config.Extension)"
        $tempDir = Join-Path $outputDir "temp_$baseName"; if (-not (Test-Path -LiteralPath $tempDir)) { $null = New-Item -Path $tempDir -ItemType Directory -Force }
        $useExternalAudioSync = ($null -ne $Config.ExternalAudioSync)
        if ($useExternalAudioSync) {
            $finalOutputFile = Join-Path $outputDir "$baseName.mkv"
            $outputFile = Join-Path $tempDir "$baseName.mkv"
        }

        $cutInfo = ""; $useFfmpegMetadata = $false
        $effectiveDuration = $inputDuration
        $ffmpegMetadataFile = Join-Path $tempDir "ffmpeg_metadata.txt"
        $splitOptions = [System.StringSplitOptions]::RemoveEmptyEntries
        $passLogBase = ""

        if ($Config.Metadata -eq "Ffmpeg") {
            $metaArgs = "-hide_banner -loglevel error -y -i `"$InputFile`" -f ffmetadata `"$ffmpegMetadataFile`""
            $result = Invoke-ExternalProcess -FilePath $global:Settings.FfmpegPath -Arguments $metaArgs -Label "ffmetadataを作成中..."
            if ($result.ExitCode -eq 0) { $useFfmpegMetadata = $true } else { Write-Log "ffmetadataの作成に失敗しました。" -Level "WARN" }
        }

        $effectiveHwAccelOption = Get-EffectiveHwAccelOption -HwAccelOption $HwAccelOption -VideoOptions $Config.EncoderSettings.Video

        if ($Config.Cut -eq "Yes") {
            if (-not (Start-LosslessCut -Path @($InputFile) -Quiet)) {
                Write-Log "LosslessCut が見つからないため、対話入力のみでカット位置を指定する。" -Level "WARN"
            }
            $cutFps = 0
            $cutRate = Get-PlatformSourceFrameRate -FilePath $InputFile
            if ($cutRate -match '^(\d+)/(\d+)$' -and [double]$Matches[2] -gt 0) {
                $cutFps = [double]$Matches[1] / [double]$Matches[2]
            }
            while ($true) {
                $cutStart = Read-Host "開始位置 (例: 00:01:15.000 / 01:15 / 75.5秒 / 4500fフレーム、空欄でカット中止)"
                if (-not $cutStart.Trim()) { Write-Log "カット位置が未入力のため、カットしません。" -Level "WARN"; break }
                $cutEnd = Read-Host "終了位置 (例: 00:03:30.500 / 03:30 / 210.5秒 / 12600fフレーム、空欄でカット中止)"
                if (-not $cutEnd.Trim()) { Write-Log "カット位置が未入力のため、カットしません。" -Level "WARN"; break }
                $cutStartSec = ConvertTo-CutSeconds -Value $cutStart -Fps $cutFps
                $cutEndSec = ConvertTo-CutSeconds -Value $cutEnd -Fps $cutFps
                $cutValid = ($null -ne $cutStartSec -and $null -ne $cutEndSec -and
                    $cutStartSec -ge 0 -and $cutEndSec -gt $cutStartSec -and
                    ($inputDuration -le 0 -or ($cutStartSec -lt $inputDuration -and $cutEndSec -le $inputDuration + 0.5)))
                if (-not $cutValid) {
                    $durationText = [TimeSpan]::FromSeconds($inputDuration).ToString("hh\:mm\:ss")
                    Write-Host "カット位置が不正です (開始: $cutStart / 終了: $cutEnd / 入力の長さ: $durationText)。入力し直してください。" -ForegroundColor Yellow
                    continue
                }
                $invariant = [System.Globalization.CultureInfo]::InvariantCulture
                $cutInfo = "-ss $($cutStartSec.ToString('0.000', $invariant)) -to $($cutEndSec.ToString('0.000', $invariant))"
                $effectiveDuration = $cutEndSec - $cutStartSec
                $cutStartText = [TimeSpan]::FromSeconds($cutStartSec).ToString("hh\:mm\:ss\.fff")
                $cutEndText = [TimeSpan]::FromSeconds($cutEndSec).ToString("hh\:mm\:ss\.fff")
                Write-Log "カット情報: 開始 $cutStartText, 終了 $cutEndText"
                break
            }
        }

        # --- 外部エンコーダーによる先行音声エンコード ---
        $audioOptions = $Config.EncoderSettings.Audio; $tempAudioOutFile = ""
        $tempWavFile = Join-Path $tempDir "temp_audio.wav"
        $sourceAudioBitrateKbps = 0  # コピー/フォールバック時のソース音声ビットレート
        
        $audioEncType = $Config.EncoderSettings.AudioType
        if ($audioEncType -eq "qaac" -or $audioEncType -eq "nero" -or $audioEncType -eq "fdkaac") {
            $encPath = Get-EncoderPath -Type $audioEncType

            if (-not (Test-CommandExists -Command $encPath)) {
                $fb = Invoke-AudioEncoderFallback -InputFile $InputFile -ContainerExtension $Config.Extension -Reason "外部エンコーダー '$encPath' が見つかりません。"
                $audioOptions = $fb.Options
                $sourceAudioBitrateKbps = $fb.BitrateKbps
            }
            else {
                $wavArgs = "-hide_banner -loglevel error -y $($cutInfo) -i `"$InputFile`" -vn -f wav `"$tempWavFile`""
                $result = Invoke-ExternalProcess -FilePath $global:Settings.FfmpegPath -Arguments $wavArgs -Label "音声ファイルをWAVに変換中..."
                if ($result.ExitCode -ne 0) {
                    $fb = Invoke-AudioEncoderFallback -InputFile $InputFile -ContainerExtension $Config.Extension -Reason "WAV変換失敗。"
                    $audioOptions = $fb.Options
                    $sourceAudioBitrateKbps = $fb.BitrateKbps
                }
                else {
                    $tempAudioOutFile = Join-Path $tempDir "temp_audio.m4a"
                    $encArgs = ""
                    if ($audioEncType -eq "qaac") {
                        $encArgs = "$($Config.EncoderSettings.Audio) `"$tempWavFile`" -o `"$tempAudioOutFile`""
                    }
                    elseif ($audioEncType -eq "nero") {
                        $encArgs = "$($Config.EncoderSettings.Audio) -if `"$tempWavFile`" -of `"$tempAudioOutFile`""
                    }
                    elseif ($audioEncType -eq "fdkaac") {
                        $encArgs = "$($Config.EncoderSettings.Audio) -o `"$tempAudioOutFile`" `"$tempWavFile`""
                    }
                    
                    $result = Invoke-ExternalProcess -FilePath $encPath -Arguments $encArgs -Label "$($audioEncType)でエンコード処理中..."
                    if ($result.ExitCode -eq 0 -and (Test-Path -LiteralPath $tempAudioOutFile) -and (Get-Item -LiteralPath $tempAudioOutFile).Length -gt 0) { $audioOptions = "" }
                    else {
                        $audioFailReason = if ($result.ExitCode -eq 0) { "$($audioEncType)の出力音声が空です。" } else { "$($audioEncType)失敗 (終了コード: $($result.ExitCode))。" }
                        $fb = Invoke-AudioEncoderFallback -InputFile $InputFile -ContainerExtension $Config.Extension -Reason $audioFailReason
                        $audioOptions = $fb.Options
                        $sourceAudioBitrateKbps = $fb.BitrateKbps
                        $tempAudioOutFile = ""
                    }
                }
            }
        }

        # --- プラットフォームモード: ビットレート計算とファイルサイズ予測 ---
        # 外部エンコーダーの先行エンコード完了後に実行し、実測ビットレートを使用する
        $currentVideoOptions = $Config.EncoderSettings.Video
        if ($Config.PlatformMode) {
            $sizeDisp = if ($Config.MaxFileSizeMB -ge 1024) { "$([math]::Round($Config.MaxFileSizeMB / 1024, 1)) GB" } else { "$($Config.MaxFileSizeMB) MB" }

            if ($Config.QualityMode -eq "CRF") {
                # CRFのみ (ビットレート上限なし) - 品質優先、サイズはエンコード後に確認
                Write-Log "映像オプション: $currentVideoOptions"
                $durationStr = [TimeSpan]::FromSeconds($effectiveDuration).ToString("hh\:mm\:ss")
                Write-Log "========= ファイルサイズ情報 =========" -NoTimestamp
                Write-Log "プラットフォーム    : $($Config.PlatformName) (上限: $sizeDisp)"
                Write-Log "入力ファイル長      : $durationStr ($([math]::Round($effectiveDuration))秒)$(if ($cutInfo) { ' (カット後)' })"
                Write-Log "品質方式            : CRF $($Config.QualityValue) (ビットレート上限なし)"
                Write-Log "※エンコード後にファイルサイズを確認してください"
                Write-Log ""
            }
            else {
                # CRF+Maxrate: ファイル長からmaxrateを自動計算して映像オプションを再生成
                # 外部エンコーダーで先行エンコード済みの場合は完成ファイルから実測
                $actualAudioKbps = 0
                $audioBrSource = ""
                if ($tempAudioOutFile -and (Test-Path -LiteralPath $tempAudioOutFile)) {
                    $actualAudioKbps = Get-AudioBitrateFromFile -AudioFilePath $tempAudioOutFile -DurationSeconds $effectiveDuration
                    $audioBrSource = "実測"
                    Write-Log "音声ファイル実測: $tempAudioOutFile ($([math]::Round((Get-Item $tempAudioOutFile).Length / 1KB)) KB / ${actualAudioKbps} kbps)" -Level "DEBUG"
                }
                elseif ($audioOptions -eq "-c:a copy" -and $sourceAudioBitrateKbps -gt 0) {
                    # コピーモード: ffprobeで取得済みのソース音声ビットレートを使用
                    $actualAudioKbps = $sourceAudioBitrateKbps
                    $audioBrSource = "ソース実測"
                    Write-Log "ソース音声ビットレート: ${actualAudioKbps} kbps (ffprobe)" -Level "DEBUG"
                }
                elseif ($audioOptions -eq "-c:a copy") {
                    # コピーモード (ユーザー指定): ソースファイルからビットレートを取得
                    $srcInfo = Get-SourceAudioInfo -FilePath $InputFile
                    if ($srcInfo.BitrateKbps -gt 0) {
                        $actualAudioKbps = $srcInfo.BitrateKbps
                        $audioBrSource = "ソース実測"
                        Write-Log "ソース音声ビットレート: ${actualAudioKbps} kbps (ffprobe)" -Level "DEBUG"
                    }
                    else {
                        $actualAudioKbps = 128
                        $audioBrSource = "推定"
                    }
                }
                else {
                    $actualAudioKbps = Get-AudioBitrateFromOptions -AudioOptions $audioOptions -AudioType $Config.EncoderSettings.AudioType -SourceBitrateKbps $sourceAudioBitrateKbps
                    $audioBrSource = if ($audioOptions -eq "-an" -or $audioEncType -eq "none") { "音声なし" } elseif ($audioOptions -match '-b:a\s+\d+k') { "設定値" } else { "推定" }
                }
                # コーデック別のマージンファクター (SVT-AV1のcapped CRFはオーバーシュートしやすいため厳しめ)
                $marginFactor = 0.92
                $specificEnc = if ($Config.SpecificEncoder) { $Config.SpecificEncoder } else { "" }
                switch -Regex ($Config.CodecName) {
                    "AV1" { $marginFactor = if ($specificEnc -eq "libsvtav1" -or -not $specificEnc) { 0.82 } else { 0.88 } }
                    "VP9" { $marginFactor = 0.88 }
                    default { $marginFactor = 0.92 }
                }
                $targetBitrateKbps = Get-TargetBitrateKbps -MaxFileSizeMB $Config.MaxFileSizeMB -DurationSeconds $effectiveDuration -AudioBitrateKbps $actualAudioKbps -MarginFactor $marginFactor
                $currentVideoOptions = Build-PlatformVideoOptions -HW $Config.HWEncoder -Codec $Config.CodecName -QualityMode $Config.QualityMode -QualityValue $Config.QualityValue -Preset $Config.PresetValue -MaxrateKbps $targetBitrateKbps -SpecificEncoder $specificEnc
                $currentVideoOptions = Add-ChipOnlyToVideo -VideoOptions $currentVideoOptions -ChipOnly ([bool]$Config.ChipPreferred)
                Write-Log "映像オプション (自動計算): $currentVideoOptions"

                # ファイルサイズ予測表示
                $audioBrDesc = if ($actualAudioKbps -eq 0) { "音声なし" } else { "音声${actualAudioKbps}kbps (${audioBrSource})" }
                $durationStr = [TimeSpan]::FromSeconds($effectiveDuration).ToString("hh\:mm\:ss")
                Write-Log "========= ファイルサイズ予測 =========" -NoTimestamp
                Write-Log "プラットフォーム    : $($Config.PlatformName) (上限: $sizeDisp)"
                Write-Log "入力ファイル長      : $durationStr ($([math]::Round($effectiveDuration))秒)$(if ($cutInfo) { ' (カット後)' })"
                Write-Log "音声ビットレート    : ${actualAudioKbps} kbps (${audioBrSource})"
                $isIntelVp9Vbr = ($Config.HWEncoder -eq "Intel" -and $Config.CodecName -eq "VP9" -and $Config.QualityMode -eq "CRF+Maxrate")
                $isIntelHevcQvbr = ($Config.HWEncoder -eq "Intel" -and $Config.CodecName -eq "H.265" -and $Config.QualityMode -eq "CRF+Maxrate")
                if ($isIntelVp9Vbr) {
                    Write-Log "映像目標ビットレート: ~$targetBitrateKbps kbps (${audioBrDesc}を差し引き)"
                    Write-Log "映像最大ビットレート: $($targetBitrateKbps * 2) kbps"
                    Write-Log "品質方式            : QSV VBR (平均 ${targetBitrateKbps}kbps / ピーク $($targetBitrateKbps * 2)kbps / マージン: $([math]::Round($marginFactor * 100))%)"
                }
                elseif ($isIntelHevcQvbr) {
                    $qvbrBitrateKbps = [int][math]::Floor($targetBitrateKbps * 0.95)
                    Write-Log "映像目標ビットレート: ~$qvbrBitrateKbps kbps (${audioBrDesc}を差し引き)"
                    Write-Log "映像最大ビットレート: $targetBitrateKbps kbps"
                    Write-Log "品質方式            : QSV QVBR (品質 $($Config.QualityValue) / 平均 ${qvbrBitrateKbps}kbps / ピーク ${targetBitrateKbps}kbps / マージン: $([math]::Round($marginFactor * 100))%)"
                }
                else {
                    Write-Log "映像最大ビットレート: ~$targetBitrateKbps kbps (${audioBrDesc}を差し引き)"
                    if ($Config.TwoPassMode) {
                        Write-Log "品質方式            : 2pass Bitrate ${targetBitrateKbps}kbps (マージン: $([math]::Round($marginFactor * 100))%)"
                    }
                    else {
                        Write-Log "品質方式            : CRF $($Config.QualityValue) + maxrate ${targetBitrateKbps}kbps (マージン: $([math]::Round($marginFactor * 100))%)"
                    }
                }
                Write-Log ""
            }
        }

        # --- プラットフォームモードではCFRを強制する ---
        $platformSourceFrameRate = ""
        if ($Config.PlatformMode) {
            $platformSourceFrameRate = if ($Config.PlatformFrameRate) { [string]$Config.PlatformFrameRate } else { Get-PlatformSourceFrameRate -FilePath $InputFile }
            $rateSettings = "$currentVideoOptions $($Config.AdditionalArgs)"
            $hasManualRate = ($rateSettings -match '(?:^|\s)-r(?::v(?::\d+)?)?\s+' -or
                $rateSettings -match '(?:^|\s)-fpsmax(?::v(?::\d+)?)?\s+' -or
                $Config.AdditionalVF -match '(?:^|,)fps=')
            if ($hasManualRate) {
                Write-Log "出力フレームレート: CFR (明示されたFPS設定を優先)"
            }
            elseif ($Config.PlatformFrameRate) {
                Write-Log "出力フレームレート: CFR ($platformSourceFrameRate fps / 手動指定)"
            }
            elseif ($platformSourceFrameRate) {
                Write-Log "出力フレームレート: CFR ($platformSourceFrameRate fps / ffprobe自動検出)"
            }
            else {
                Write-Log "出力フレームレート: CFR (FFmpegがFPSを自動判定)" -Level "WARN"
            }
        }

        # --- 2passモード (CPUのみ) ---
        $isDashInput = ([System.IO.Path]::GetExtension($InputFile).ToLowerInvariant() -eq ".mpd")
        if ($Config.PlatformMode -and $Config.TwoPassMode) {
            $passLogBase = Join-Path ($global:AppTempDir) ("ff2pass-" + [System.IO.Path]::GetRandomFileName())
            $pass1VideoOptions = "$currentVideoOptions -pass 1 -passlogfile $passLogBase"
            $pass1Pipeline = Resolve-VideoFilterPipeline -HwAccelOption $HwAccelOption -VideoOptions $pass1VideoOptions -VideoFilter $Config.AdditionalVF -EncoderSettings $Config.EncoderSettings -InputPath $InputFile
            $pass1ArgsList = @("-hide_banner", "-y")
            if ($isDashInput) {
                $pass1ArgsList += @("-fflags", "+genpts")
            }
            if ($pass1Pipeline.HwAccelOption) { $pass1ArgsList += $pass1Pipeline.HwAccelOption.Split(' ', $splitOptions) }
            $pass1VaapiDevice = Get-VaapiDeviceOption -HwAccelOption $pass1Pipeline.HwAccelOption -VideoOptions $pass1VideoOptions
            if ($pass1VaapiDevice) { $pass1ArgsList += $pass1VaapiDevice.Split(' ', $splitOptions) }
            $pass1ArgsList += $cutInfo.Split(' ', $splitOptions)
            $pass1ArgsList += @("-i", "`"$InputFile`"")
            if ($cutInfo) { $pass1ArgsList += @("-ss", "0") }
            $pass1ArgsList += $pass1VideoOptions.Split(' ', $splitOptions)

            if ($pass1Pipeline.Filter) { $pass1ArgsList += @("-vf", ('"{0}"' -f $pass1Pipeline.Filter)) }
            if ($Config.AdditionalArgs) { $pass1ArgsList += $Config.AdditionalArgs.Split(' ', $splitOptions) }
            $pass1ArgsList = Add-PreservedFrameRateOption -Arguments $pass1ArgsList -VideoOptions $pass1VideoOptions -ExtraArguments $Config.AdditionalArgs -VideoFilter $pass1Pipeline.Filter -ForceCfr ([bool]$Config.PlatformMode) -SourceFrameRate $platformSourceFrameRate
            $pass1ArgsList += @("-an", "-f", "null", "-")

            Write-Log "========= 2pass: 1st pass 実行 =========" -NoTimestamp
            $pass1ArgString = $pass1ArgsList -join ' '
            if (Get-Command Invoke-EncodeWithFallback -ErrorAction SilentlyContinue) {
                $pass1Result = Invoke-EncodeWithFallback -Arguments $pass1ArgString -HwAccelOption $pass1Pipeline.HwAccelOption `
                    -VideoFilter $pass1Pipeline.Filter -VideoOptions $pass1VideoOptions `
                    -DurationSeconds $effectiveDuration -Label '2pass 1st pass'
                if ($pass1Result.Tier -eq 'NoHwAccel') { $HwAccelOption = "" }
            }
            else {
                $pass1Result = Invoke-QsvEncodeWithDepthFallback -Arguments $pass1ArgString -DurationSeconds $effectiveDuration
            }
            if ($pass1Result.ExitCode -ne 0) {
                Write-Log "2pass 1st pass 失敗 (終了コード: $($pass1Result.ExitCode))" -Level "ERROR"
                return
            }

            $currentVideoOptions = "$currentVideoOptions -pass 2 -passlogfile $passLogBase"
            Write-Log "2pass: 1st pass 完了。2nd passを開始します。"
        }

        # --- エンコード実行 ---
        $filterPipeline = Resolve-VideoFilterPipeline -HwAccelOption $effectiveHwAccelOption -VideoOptions $currentVideoOptions -VideoFilter $Config.AdditionalVF -EncoderSettings $Config.EncoderSettings -InputPath $InputFile
        $effectiveHwAccelOption = $filterPipeline.HwAccelOption

        # HWデコードのフレームをCPU用filter_complexへ渡す場合はhwdownloadを挿入する
        $effectiveAdditionalArgs = $Config.AdditionalArgs
        if ($effectiveHwAccelOption -and $effectiveAdditionalArgs -and (Get-Command Add-HwDownloadToFilterComplex -ErrorAction SilentlyContinue)) {
            $frameFormatMatch = [regex]::Match($effectiveHwAccelOption, '-hwaccel_output_format\s+(\S+)')
            if ($frameFormatMatch.Success) {
                $convertedArgs = Add-HwDownloadToFilterComplex -ArgsString $effectiveAdditionalArgs -FrameFormat $frameFormatMatch.Groups[1].Value
                if ($convertedArgs -ne $effectiveAdditionalArgs) {
                    Write-Log 'HWフレームをCPUフィルターへ渡すため filter_complex に hwdownload を挿入' -Level 'DEBUG'
                    $effectiveAdditionalArgs = $convertedArgs
                }
            }
        }

        $ffmpegArgsList = @("-hide_banner", "-y")
        $isHevcQvbrEncode = ($Config.PlatformMode -and $Config.HWEncoder -eq "Intel" -and $Config.CodecName -eq "H.265" -and $Config.QualityMode -eq "CRF+Maxrate")
        if ($isHevcQvbrEncode) { $ffmpegArgsList += @("-loglevel", "verbose") }
        if ($isDashInput) {
            # DASH入力はタイムスタンプ欠落/逆行が発生しやすいためPTS生成を有効化
            $ffmpegArgsList += @("-fflags", "+genpts")
        }
        if ($effectiveHwAccelOption) { $ffmpegArgsList += $effectiveHwAccelOption.Split(' ', $splitOptions) }
        $vaapiDeviceOption = Get-VaapiDeviceOption -HwAccelOption $effectiveHwAccelOption -VideoOptions $currentVideoOptions
        if ($vaapiDeviceOption) { $ffmpegArgsList += $vaapiDeviceOption.Split(' ', $splitOptions) }
        $ffmpegArgsList += $cutInfo.Split(' ', $splitOptions)
        $ffmpegArgsList += @("-i", "`"$InputFile`"")

        if ($tempAudioOutFile) { $ffmpegArgsList += @("-i", "`"$tempAudioOutFile`"") }
        if ($useFfmpegMetadata) { $ffmpegArgsList += @("-i", "`"$ffmpegMetadataFile`"") }
        if ($cutInfo) { $ffmpegArgsList += @("-ss", "0") }
        $ffmpegArgsList += $currentVideoOptions.Split(' ', $splitOptions)

        if ($filterPipeline.Filter) { $ffmpegArgsList += @("-vf", ('"{0}"' -f $filterPipeline.Filter)) }
        if ($effectiveAdditionalArgs) { $ffmpegArgsList += $effectiveAdditionalArgs.Split(' ', $splitOptions) }

        $inputCount = 1; $audioInputIndex = 0; $metadataInputIndex = 0
        if ($tempAudioOutFile) { $audioInputIndex = $inputCount; $inputCount++ }
        if ($useFfmpegMetadata) { $metadataInputIndex = $inputCount }
        
        # !!ここでエラーが出ないように明示的に展開!!
        if ($tempAudioOutFile) { $ffmpegArgsList += @("-map", "0:v:0", "-map", "$($audioInputIndex):a:0", "-c:a", "copy") }
        else {
            $audioArgs = $audioOptions.Split(' ', $splitOptions)
            $ffmpegArgsList += $audioArgs
            if ($audioOptions -match '-c:a\s+libopus') {
                $mappingFamily = Get-AudioMappingFamily -FilePath $InputFile
                if ($mappingFamily) {
                    $ffmpegArgsList += $mappingFamily.Split(' ', $splitOptions)
                    Write-Log "音声マッピングファミリー適用: $mappingFamily" -Level "DEBUG"
                }
            }
        }
        
        if ($useFfmpegMetadata) { $ffmpegArgsList += @("-map_metadata", "$metadataInputIndex") }
        $ffmpegArgsList = Add-PreservedFrameRateOption -Arguments $ffmpegArgsList -VideoOptions $currentVideoOptions -ExtraArguments $effectiveAdditionalArgs -VideoFilter $filterPipeline.Filter -ForceCfr ([bool]$Config.PlatformMode) -SourceFrameRate $platformSourceFrameRate
        $ffmpegArgsList += "`"$outputFile`""
        $finalArgString = $ffmpegArgsList -join ' '

        Write-Log "========= ffmpeg エンコード実行 =========" -NoTimestamp
        if (Get-Command Invoke-EncodeWithFallback -ErrorAction SilentlyContinue) {
            $result = Invoke-EncodeWithFallback -Arguments $finalArgString -HwAccelOption $effectiveHwAccelOption `
                -VideoFilter $filterPipeline.Filter -VideoOptions $currentVideoOptions `
                -DurationSeconds $effectiveDuration -Label '本エンコード'
            if ($result.Tier -eq 'NoHwAccel') { $HwAccelOption = "" }
        }
        else {
            $result = Invoke-QsvEncodeWithDepthFallback -Arguments $finalArgString -DurationSeconds $effectiveDuration
        }

        if ($isHevcQvbrEncode) {
            $actualModes = [regex]::Matches($result.StdErr, '(?im)RateControlMethod:\s*([A-Z0-9_]+)')
            if ($actualModes.Count -gt 0) {
                $actualMode = $actualModes[$actualModes.Count - 1].Groups[1].Value
                if ($actualMode -eq "QVBR") {
                    Write-Log "QSV実際のレート制御: $actualMode"
                }
                else {
                    Write-Log "QSV実際のレート制御: $actualMode (要求したQVBRと異なります)" -Level "WARN"
                }
            }
            else {
                $requestedModes = [regex]::Matches($result.StdErr, '(?im)Using the (.+?) ratecontrol method')
                if ($requestedModes.Count -gt 0) {
                    $requestedMode = $requestedModes[$requestedModes.Count - 1].Groups[1].Value.Trim()
                    Write-Log "FFmpegが選択したレート制御: $requestedMode (QSV実稼働モードは未確認)" -Level "WARN"
                }
                else {
                    Write-Log "QSVレート制御をログから確認できませんでした。FFmpeg詳細ログを確認してください。" -Level "WARN"
                }
            }
        }

        if ($result.ExitCode -ne 0) {
            Write-Log "ffmpegエンコード失敗 (終了コード: $($result.ExitCode))" -Level "ERROR"
            if ($global:Settings.NotifyScriptPath) { & $global:Settings.NotifyScriptPath "$baseName EncodeError" }
        }
        else {
            Write-Log "ffmpegエンコードが正常に完了しました。"

            if ($useExternalAudioSync) {
                Write-Log "外部音声の同期とマルチトラック合成を開始するのじゃ。"
                $null = Invoke-ExternalAudioSynthesis -VideoPath $outputFile -Settings $Config.ExternalAudioSync -OutputPath $finalOutputFile
                $outputFile = $finalOutputFile
            }

            # --- 出力ファイル情報をログに記録 ---
            if (Test-Path -LiteralPath $outputFile) {
                $outSize = (Get-Item $outputFile).Length
                $outSizeMB = [math]::Round($outSize / 1MB, 2)
                $inSize = (Get-Item $InputFile).Length
                $ratio = if ($inSize -gt 0) { [math]::Round($outSize / $inSize * 100, 1) } else { 0 }
                Write-Log "========= 出力ファイル情報 =========" -NoTimestamp
                Write-Log "出力パス  : $outputFile"
                Write-Log "出力サイズ: $outSizeMB MB (元ファイルの ${ratio}%)"

                # --- プラットフォームモード: サイズ超過時の警告 ---
                if ($Config.PlatformMode -and $outSizeMB -gt $Config.MaxFileSizeMB) {
                    $sizeDispWarn = if ($Config.MaxFileSizeMB -ge 1024) { "$([math]::Round($Config.MaxFileSizeMB / 1024, 1)) GB" } else { "$($Config.MaxFileSizeMB) MB" }
                    Write-Log "ファイルサイズ上限超過: $outSizeMB MB > $sizeDispWarn" -Level "WARN"
                    if ($Config.QualityMode -eq "CRF") {
                        Write-Log "  CRFモード (ビットレート上限なし) のため、サイズが大きくなりました。CRF値を上げてください。" -Level "WARN"
                    }
                    else {
                        Write-Log "  maxrateで制限していますが、コンテナオーバーヘッド等で超過した可能性があります。" -Level "WARN"
                    }
                }
                elseif ($Config.PlatformMode) {
                    $sizeDispOK = if ($Config.MaxFileSizeMB -ge 1024) { "$([math]::Round($Config.MaxFileSizeMB / 1024, 1)) GB" } else { "$($Config.MaxFileSizeMB) MB" }
                    Write-Log "ファイルサイズ: OK ($outSizeMB MB / 上限 $sizeDispOK)"
                }
            }

            if ($Config.Metadata -eq "ExifTool") {
                $exifArgs = "-api largefilesupport=1 -tagsfromfile `"$InputFile`" -all:all -overwrite_original `"$outputFile`""
                $result = Invoke-ExternalProcess -FilePath $global:Settings.ExifToolPath -Arguments $exifArgs -Label "ExifToolでメタデータをコピーしています..."
                if ($result.ExitCode -ne 0) {
                    Write-Log "ExifToolの実行に失敗しました。メタデータはコピーされていない可能性があります。" -Level "WARN"
                }
                Remove-Item -LiteralPath "$outputFile`_original" -ErrorAction SilentlyContinue
            }
        }

        if ($passLogBase) {
            Remove-Item -Path "$passLogBase*" -Force -ErrorAction SilentlyContinue
            Write-Log "2passログをクリーンアップしました。" -Level "DEBUG"
        }
        if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force; Write-Log "一時ファイルをクリーンアップしました。" -Level "DEBUG" }
        Write-Log "ファイル「$(Split-Path -Leaf $InputFile)」の処理が完了しました。"
    }
    catch {
        Write-Log "予期せぬエラー: $_" -Level "ERROR"
        Write-Log "スタックトレース: $($_.ScriptStackTrace)" -Level "ERROR"
    }
}
#endregion

#region 後処理アクション
function Invoke-AfterProcessAction {
    param ([string]$Action)
    if (-not $IsWindows -and $Action -ne "None") {
        Write-Log "電源アクションは Windows 専用のため Linux ではスキップする。" -Level "WARN"
        return
    }
    switch ($Action) {
        "Shutdown" { Write-Host "60秒後にシャットダウン..."; Start-Sleep -Seconds 60; shutdown.exe -s -t 1 }
        "Reboot" { Write-Host "60秒後に再起動..."; Start-Sleep -Seconds 60; shutdown.exe -r -t 1 }
        "Hibernate" { Write-Host "休止モードへ移行..."; rundll32.exe powrprof.dll, SetSuspendState }
    }
}
#endregion

#endregion

# --- スクリプト実行開始 ---
try {
    Start-MainProcess
}
catch {
    Write-Log "予期せぬエラーが発生しました: $_" -Level "ERROR"
    Write-Log "  スクリプト: $($_.InvocationInfo.ScriptName)" -Level "ERROR"
    Write-Log "  行番号: $($_.InvocationInfo.ScriptLineNumber)" -Level "ERROR"
    Write-Log "  コマンド: $($_.InvocationInfo.Line.Trim())" -Level "ERROR"
    Write-Log "  スタックトレース: $($_.ScriptStackTrace)" -Level "ERROR"
}
finally {
    if ($global:CtrlCRequested) { Write-Log "Ctrl+C によりメニューをキャンセルして終了しました。" -Level "WARN" }
    Write-Log "処理を終了します。"
    if ($global:LogFilePath) { Write-Log "ログファイル: $($global:LogFilePath)" }
    Read-Host "何かキーを押して終了"
}