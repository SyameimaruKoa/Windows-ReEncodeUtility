# Windows-ReEncodeUtility

FFmpeg を使用して、ドラッグ＆ドロップやコマンドラインから動画を対話的・一括で再エンコードするための PowerShell ユーティリティです。  
リポジトリ名には `Windows` とありますが、**Windows だけでなく Linux（PowerShell 7 / `pwsh`）でも動作します**（一部機能を除く）。

---

## 主な特徴

- **6つのエンコードモード**  
  通常設定・テンプレート適用・SNS/共有サイト向け容量制限（ビットレート自動逆算）・編集用中間ファイル・チャプター/字幕分割・音声のみ/外部音声同期に対応。
- **ハードウェアエンコードと自動フォールバック**  
  NVIDIA NVENC / Intel QSV / AMD AMF / VAAPI（Linux）/ CPU を自動検出して結果をキャッシュ。エラー発生時は「GPUスケール → CPUスケール → HWアクセラレーション解除」のように段階的に自動再試行します。
- **高度な映像・音声処理**  
  `ffprobe` / `idet` によるインターレース自動判定と各種解除フィルタ（`fieldmatch,decimate`, `nnedi`, `bwdif`, `w3fdif` 等）、PS Camera / PSVR 向け SBS・アナグリフ変換、外部AACエンコーダー（`qaac` / `Nero` / `fdkaac`）や Ambisonics Opus に対応。
- **リアルタイム予測表示＆詳細ログ**  
  出力バッファ遅延を考慮した予測ファイルサイズ表示と、環境情報・FFmpeg警告・プロセス単位のCPU/GPU使用率（Windows）を含むログ出力。

---

## 動作要件

### 必須

| ツール | 備考 |
| :--- | :--- |
| **PowerShell 7 (`pwsh`)** | **Windows PowerShell 5.1（`powershell.exe`）は非対応**です。必ず `pwsh` を使用してください。 |
| **FFmpeg / FFprobe** | PATH が通っているか、設定ファイルでパスを指定してください。 |

### オプション（用途に応じて導入）

| ツール | 用途 | Windows | Linux |
| :--- | :--- | :---: | :---: |
| **qaac** | 高品質 AAC エンコード（要 iTunes） | ○ | × |
| **Nero AAC Encoder** | AAC エンコード | ○ | × |
| **fdkaac** | AAC エンコード | ○ | ○ |
| **exiftool** | メタデータの保持・引き継ぎ | ○ | ○ |
| **LosslessCut** | カット編集連携（LinuxはAppImage自動取得対応） | ○ | ○ |
| **ffplay / GTK 3** | 映像比較プレビューGUI用（Linux版GUIは GTK 3 を使用） | ○ | ○ |

---

## セットアップ

### 1. リポジトリの取得と依存ツールの準備
PowerShell 7 (`pwsh`) と FFmpeg / FFprobe をインストールします。

### 2. 設定ファイルの編集
環境に合わせてルートディレクトリの設定ファイルを編集します（PATH が通っている場合はコマンド名のみで構いません）。

- **Windows**: `config.user.psd1`
  - `FfmpegPath`、`FfprobePath`、および使用する外部音声エンコーダーや補助ツールのパスを指定します。
- **Linux**: `config.user.linux.psd1`（`$IsLinux` 判定で自動読み込み）
  - 上記に加え、必要に応じて VAAPI デバイスパス（`VaapiDevicePath`、既定値: `/dev/dri/renderD128`）を指定します。

### 3. 実行権限・シンボリックリンクの設定

**Windows**（スクリプト実行が制限されている場合）:
```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
```

**Linux**（どこからでもコマンド呼び出ししたい場合）:
```bash
sudo ./SETUP.SH -i   # /usr/local/bin にシンボリックリンクを作成
sudo ./SETUP.SH -u   # 解除する場合
```

---

## 使い方

### Windows

- **ドラッグ＆ドロップ（推奨）**:  
  `start.bat` に動画ファイルまたはフォルダをドラッグ＆ドロップすると、対話メニューが起動します。
- **コマンドライン**:
  ```powershell
  # 単一ファイル / 複数ファイル / フォルダ指定
  .\re-encode-AIOptimus.ps1 "C:\Videos\input.mp4"
  .\re-encode-AIOptimus.ps1 "C:\Videos\video1.mp4" "C:\Videos\video2.mkv"
  .\re-encode-AIOptimus.ps1 "C:\Videos\"

  # ヘルプ表示
  .\start.bat -h
  ```

### Linux

```bash
./start.sh                       # 対話メニュー起動
./start.sh /path/to/input.mp4    # ファイルを指定して起動（複数・フォルダ指定可）
./start.sh -h                    # ヘルプ表示
```

### 対話メニューの共通操作キー

| キー | 動作 |
| :--- | :--- |
| `↑` / `↓` | 項目の移動（先頭・末尾で循環） |
| `Enter` | 決定 |
| `Backspace` | 一つ前の選択へ戻る |
| `Delete` | 設定の最初（モード選択）まで戻る |
| `Esc` | 終了（Linux では `Ctrl+C` でも終了可） |

---

## エンコードモード一覧

1. **通常モード**  
   HWエンコーダ・コーデック・品質・映像フィルタ・音声設定を対話式で個別に指定します。
2. **テンプレートモード**  
   `Profiles/Encoding/`（エンコード設定）や `Profiles/Filters/`（フィルタ設定）、および一体型プロファイル（`Profiles/*.psd1`）を読み込み・保存して適用します。
3. **プラットフォームモード**  
   アップロード先の容量上限に合わせてビットレートを自動逆算し、CFR（固定フレームレート）で出力します。
   - **対応上限**: Twitter (`512MB`) / Discord (`20MB`) / catbox.moe (`200MB`) / uguu.se (`64MB`) / GitHub (`100MB`) / GitHub Release (`2GB`) / カスタム
   - **安全マージン係数**: H.264/H.265 (`0.90`), VP9 (`0.88`), SVT-AV1 (`0.82`), libaom-av1 (`0.80`)
4. **中間ファイルモード**  
   動画編集ソフト向けの高速・高品質な中間ファイル（`yuv444p` / `yuv422p` 等）を作成します（Vulkan Video / D3D12VA / Media Foundation は本モードのみ対応）。
5. **分割モード**  
   動画内のチャプター情報または字幕ファイル（SRT / ASS）をもとに自動分割し、個別にエンコードします。
6. **音声のみ / 外部音声同期モード**  
   映像を無劣化コピーしつつ音声のみ再エンコード（`<元ファイル名>_audio.mkv`）、または 4ch WAV 等の外部音声を波形照合で同期させてマルチトラック合成します。


### PS4 Camera QSV録画（`Record-PSCamera-QSV.ps1`）

PSCam4Winの仮想カメラをプレビューなしで録画する。既定は2560×800・60fps、YUY2→QSV VPP→H.264 VDEnc、Voicemeeter B2音声（モノラル・Opus 256kbps・複雑度5）、MKV保存。録画中の停止は `q` キー。

```powershell
.\Record-PSCamera-QSV.ps1
.\Record-PSCamera-QSV.ps1 -DurationSeconds 10
.\Record-PSCamera-QSV.ps1 -Mode QSV -Conversion CPU -Codec HEVC
.\Record-PSCamera-QSV.ps1 -ListDevices
.\Record-PSCamera-QSV.ps1 -ListFormats
.\Record-PSCamera-QSV.ps1 -h
```

- `-Mode VDEnc|QSV`：VDEnc優先または通常QSV。エンコーダーは常にQSVで、x264への自動切替はしない。
- `-CaptureNegotiation SizeFps|YUY2|DeviceDefault`：DirectShowで要求する入力条件。既定の`DeviceDefault`は入力形式をカメラへ任せる（実際の解像度・FPSはFFmpegログで確認）。`SizeFps`は解像度とFPSを指定、`YUY2`はピクセル形式も強制する。PSCam4Winでは60fps強制指定時にDirectShowの設定が失敗したため、`DeviceDefault`を標準にしている。
- `-Conversion GPU|CPU`：GPUの色形式変換が使えない場合はCPU変換を明示して再試行できる。
- `-AudioDevice` / `-AudioCodec Opus|AAC|PCM` / `-NoAudio`：音声デバイス・形式を変更する。既定はOpus、AACも引き続き選択可能。 Opus・AAC・PCMはいずれも`pan=mono|c0=c0`で入力の第1チャンネルだけを抽出してモノラル保存する。第2チャンネルとのミックスは行わない。 PCM選択時は入力の44.1kHzを維持し、音声時刻補正を既定で無効にする（明示した`-AudioTimestampMode`は優先）。
- `-AudioBitrateKbps`（既定256）/ `-OpusComplexity`（既定5、範囲0～10）：音声ビットレートとOpusエンコード時のCPU負荷・品質を調整する。
- `-AudioTimestampMode Compensate|Original`：既定の`Compensate`は音声時刻の揺れに合わせて48kHzへの非同期リサンプリングと連番PTSを適用する。`Original`は従来の入力時刻を使用し、同期を比較するための設定。
- `-VideoDevice` / `-Width` / `-Height` / `-Fps` / `-Quality`：キャプチャ・品質設定を変更する。
- FFmpegは `config.user.psd1` の `FfmpegPath` を利用し、録画先に同名の `*.log` を出力する。
- 録画後にFFprobe（`config.user.psd1` の `FfprobePath`）で動画フレーム数と録画時間を検証し、実効FPSが指定FPSの90%未満なら異常終了する。FFprobeがない場合は検証を省略した旨を表示する。

GPU VPP・VDEncの実際の対応状況はGPUドライバーに依存する。CPU変換を選んでもQSVエンコードは維持する。

---

## ハードウェア検出・フォールバック・ログ仕様

- **ハードウェア検出キャッシュ**: 初回起動時にテストエンコードを実行し、結果を `.cache/`（`hardware-scan-cache.clixml` 等）に保存します。
- **専用エンコード回路優先**: HW選択時の既定値として Lookahead や AQ などの補助演算を抑え、専用回路でのエンコードを優先します。
- **QSV 非同期処理数**: 既定で `-async_depth 24` を試行し、エラー時のみ FFmpeg 既定値へフォールバックします（初回から既定値を使う場合は `-QsvDefaultDepth` オプションを指定）。
- **ログ出力**: 実行ごとに `<出力フォルダ>/re-encode-log-YYYYMMdd-HHmmss.log` が生成され、環境情報・FFmpeg警告/エラー・フォールバック履歴（`[Fallback] tier N`）などが記録されます。

---

## 付属ツール・スクリプト

| ファイル | 概要 | 対応OS |
| :--- | :--- | :--- |
| `Record-MiraBox-Stable.ps1` | MiraBox等を用いた `d3d11va` ゼロコピープレビュー付き録画＆UDP配信 | **Windows専用** (`dshow`依存) |
| `Tools/Media/Media_Info_get-info.ps1` | 走査方式・3:2プルダウン多区間解析、比較用 FFplay GUI | Windows / Linux |
| `Tools/Check-HardwareEncoderLimits.ps1` | ハードウェアエンコーダの解像度・機能制限チェック | Windows / Linux |
| `Tools/Start-LosslessCut.ps1` | LosslessCut の単体起動・連携ランチャー | Windows / Linux |
| `Get-HardwareInfo.ps1` | ハードウェア構成検出ユーティリティ | Windows / Linux |

---

## ディレクトリ構成

```text
.
├── start.bat / start.sh          # 起動用ランチャー（D&D・引数対応）
├── SETUP.SH                      # Linux用シンボリックリンク設定スクリプト
├── re-encode-AIOptimus.ps1       # メイン処理スクリプト
├── get-ffmpegOptions.ps1         # エンコード設定メニュー構築
├── Get-HardwareInfo.ps1          # ハードウェア検出
├── Record-MiraBox-Stable.ps1     # MiraBox録画＆プレビュー（Windows専用）
├── config.user.psd1              # Windows用ユーザー設定
├── config.user.linux.psd1        # Linux用ユーザー設定
├── Modules/                      # テンプレート管理・逆テレシネ判定モジュール
├── Profiles/                     # エンコード / フィルタ用プリセット (.psd1)
├── Tools/                        # 補助ツール群（メディア解析、LosslessCut、音声等）
├── Tests/                        # 回帰テスト・外部音声同期検証スクリプト
├── Reports/                      # 検証レポート出力先
├── SPECIFICATION.md              # Go + Bubble Tea TUI 版への移植用技術仕様書
└── IMPLEMENTATION_HISTORY.md     # 実装の変遷記録
```

---

## 今後の予定（Go 版への移植について）

現行の PowerShell 実装（約 3,500 行）を、Go（1.22+）＋ Bubble Tea / Lip Gloss による単一バイナリ TUI アプリケーション（`ReEncodeUtility.exe`）へ移植するための技術仕様書を [SPECIFICATION.md](./SPECIFICATION.md) に同梱しています。

---

## ライセンス

個人用ツールを公開しているリポジトリのため、一般常識の範囲内で自由にご利用いただけます。  
ただし、同梱・連携する **FFmpeg および各外部ツールのライセンス条項には必ず従ってください**。
