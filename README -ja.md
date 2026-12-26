# Chrono-Pulse (C-PULSE)

> **メディアメタデータ解析・タイムスタンプ同期・インタラクティブタイムライン統合パイプライン**

---

## 📖 概要 (Overview)

**Chrono-Pulse (C-PULSE)** は、大量の写真・動画・音声ファイルおよびレガシーメディアのメタデータを解析し、埋め込みタグ・ファイル名・ファイルシステムタイムスタンプの整合性を検証・同期するための統合ツールキットです。

Go言語で実装された並行解析エンジン（`chrono-pulse-helper`）、直感的な C# WinForms GUI（`C-PULSE SIMPLE`）、Python/Tkinter ランチャー、およびリッチな HTML5 ダッシュボードを生成する PowerShell オーケストレーターで構成されています。

### 解決する課題
- **タイムスタンプの不整合**: 撮影日時（Exif/ID3タグ）、ファイル名に含まれる日時文字列、OSのファイルシステム日時（作成日・更新日）の差異を視覚化・自動補正します。
- **レガシー・特殊カメラの識別**: 2000年代デジカメ（DCF命名規則）、ドライブレコーダー（`dashcam`）、防犯カメラ（`cctv`）、ウェブカメラ（`webCam`）などの独自命名規則やエンコーダー特性をスコアリング・自動分類します。
- **音量・音質アナリティクス**: FFmpeg と連携して無音（`MUTE-VOL`: -60dB以下）・極小音量（`LOW-VOL`: -24dB以下）を自動検出します。
- **音楽アルバムメタデータ補完**: MusicBrainz API との連携により、楽曲の初回リリース日（`FirstReleaseDate`）を取得・補完します。

---

## 🌟 主要機能 (Key Features)

### 1. 超高速並行解析エンジン (`chrono-pulse-helper`)
- **マルチスレッド並行処理**: Go の Goroutine と Worker Pool パターンにより、数万件規模のメディアファイルを高速スキャン。
- **ハッシュ整合性計算**: SHA-256、XXHash64、およびハイブリッドハッシュ計算（動画/音声は SHA-256、その他は XXHash64）に対応。
- **外部ツール連携**: ExifTool、FFprobe、FFmpeg と連携した詳細メタデータ抽出。
- **MusicBrainz 連携**: オンライン検索およびローカルキャッシュ（`mb_cache.json`）管理。

### 2. C# WinForms デスクトップ GUI (`C-PULSE SIMPLE` v1.02.66.0)
- **直感的なステップUI**: フォルダ選択 ➔ 解析（ANALYZE）➔ 適用（APPLY）➔ 取り消し（UNDO）のシームレスな操作感。
- **テーマ対応**: ライト / ダーク / 自動（OS連動）テーマのリアルタイム切り替え。
- **同期状態カード表示**: 解析結果を `PARTIAL`（一部一致）および `DRIFT`（不一致）のカードで一目で把握。
- **安全な Undo システム**: タイムスタンプ変更前に元の UTC タイムスタンプを `cpulse_undo_{hash}.json` に保存し、ワンクリックで完全復元可能。
- **セッションログ記録**: ディスクへの自動ログ出力（`C-PULSE SIMPLE_YYYY-MM-DD_hhmmss.log`）。

### 3. Python Quick Start ランチャー (`chrono-pulse-en.py` v1.03.14.0)
- **Tkinter GUI ランチャー**: 詳細なオプション設定（スレッド数、チェックボックス、テーマ選択等）を GUI から指定して `chrono-pulse.ps1` や `chrono-pulse-helper.exe` を起動。
- **プロファイル永続化**: ユーザー設定や誕生年・地域ヒントを `cpulse_profile.json` に保存。

### 4. HTML5 インタラクティブ・ダッシュボード (`chrono-pulse.ps1` & `chrono-pulse.css`)
- **動的フィルタリング＆ソート**: 種別（画像/動画/音声/文書）、同期ステータス、年別タイムラインチャート、TOP 5 レリック集計。
- **ブラウザ安全ガード**: RAM容量に応じた行数制限（1,000 / 5,000 / 全件）およびメモリ警告プロテクション。
- **多形式エクスポート**: TSV エクスポート、JSON エクスポート、Google Apps Script Bridge（`apps_script_doPost.gs` / `cpulse-gsheet.json`）経由の Google スプレッドシート自動連携。

### 5. バッジシステム & メタデータタグ
- **Feature Badges**: `CP`, `RO` (Read-Only Audit), `exiftool`, `ffprobe`, `ffmpeg`, `MUTE-VOL`, `LOW-VOL`, `Shorts` (縦型動画), `cctv`, `dashcam`, `webCam`, `MB:YYYY-MM-DD` などの詳細バッジを自動付与。

---

## 🏗️ システムアーキテクチャ (Architecture)

```
Chrono-Pulse システム構成:
  ├── C# WinForms GUI (MainForm.cs)       : 直感的なデスクトップ UI / Undo・Apply 管理
  ├── Python Launcher (chrono-pulse-en.py): 詳細パラメータ設定 / プロファイル管理 GUI
  ├── Go Helper (chrono-pulse-helper.exe) : メタデータ抽出・ハッシュ計算・MusicBrainz 連携
  └── PowerShell (chrono-pulse.ps1)       : HTML5 ダッシュボード生成・スプレッドシート連携
```

---

## ⚙️ タイムスタンプ同期判定ロジック (Sync Status)

| ステータス | 判定条件 | 説明 |
| :--- | :--- | :--- |
| **LOCKED** | 候補日時・タグ日時・ファイル名日時・FS日時が完全一致 | 撮影・作成日時がすべてのソースで完全に同期されている状態。 |
| **PARTIAL** | 一部のソース間で日時差異が存在 | 許容誤差（デフォルト30秒）の範囲内または一部タグのみ一致している状態。 |
| **DRIFT** | ソース間で明確な日時不一致 | ファイルシステム日時と撮影日時が大きくズレている状態。修正対象。 |

---

## 📦 動作環境・前提条件 (Requirements)

### 対応 OS
- **Windows**: Windows 10 / 11 (64-bit 推奨)
- **Linux / macOS**: Go ヘルパー単体での実行および PowerShell Core 環境

### 必要ランタイム
- **Go**: v1.20 以上 (Go ヘルパーのビルド用)
- **.NET**: .NET 8.0 SDK / Runtime (WinForms アプリ用)
- **Python**: v3.9 以上 (Tkinter 付属)
- **PowerShell**: Windows PowerShell 5.1 または PowerShell 7+

### 推奨外部ツール (同一フォルダまたは PATH に配置)
- `exiftool.exe` (Exif メタデータ詳細解析用)
- `ffprobe.exe` (動画・音声ストリーム詳細解析用)
- `ffmpeg.exe` (音量解析 `volumedetect` 用)

---

## 🚀 インストール & ビルド (Installation & Build)

### 1. リポジトリの取得
ソースコードをダウンロードまたはクローンし、プロジェクトディレクトリに移動します。

### 2. Go ヘルパーのビルド
```bash
go build -ldflags="-s -w" -o chrono-pulse-helper.exe main.go badges.go audio_compat.go filename_parse.go mp3_filename_parse.go musicbrainz.go
```

### 3. C# WinForms アプリのビルド
```bash
dotnet build -c Release -o ./bin/Release
```

---

## 💡 使い方 (Usage)

### モード 1: C# GUI (`C-PULSE SIMPLE`) で実行
1. `C-PULSE.exe` を起動します。
2. **「BROWSE」** をクリックして対象フォルダを選択します。
3. **「ANALYZE」** をクリックして解析を実行します。
4. 解析完了後、`PARTIAL` または `DRAFT` (DRIFT) カードを選択します。
5. **「APPLY」** をクリックしてファイルシステムの作成日時・更新日時を一括補正します。
6. 必要に応じて **「UNDO」** で適用前の状態に戻すことができます。

### モード 2: Python ランチャー (`chrono-pulse-en.py`) で実行
```bash
python chrono-pulse-en.py
```
UI上から対象フォルダ、実行モード（Dashboard / Sync）、スレッド数、各種フラグを選択して「Run」を実行します。

### モード 3: Go Helper CLI 単体実行
```bash
./chrono-pulse-helper.exe --tolerance 30 --workers 8 --recursive --musicbrainz "C:\Media\TargetFolder"
```

### モード 4: PowerShell スクリプトの直接実行
```powershell
.\chrono-pulse.ps1 -Path "C:\Media\TargetFolder" -OutPath ".\output" -Mode "Dashboard" -Theme "Auto" -Workers 8 -MusicBrainz -open
```

---

## 📄 設定ファイル仕様 (Configuration)

- **`cpulse_profile.json`**: Python ランチャー用設定プロファイル（誕生年、地域ヒント、GUIオプションのデフォルト値）。
- **`cpulse-gsheet.json`**: Google スプレッドシート連携用設定（Web App URL、スプレッドシート ID、チャンクサイズ等）。
- **`ja.lang.json`**: 多言語対応用辞書ファイル（日本語インターフェース文字列定義）。
- **`mb_cache.json`**: MusicBrainz API 検索結果のローカルキャッシュファイル。

---

## 📜 ライセンス (License)

本プロジェクトは MIT License のもとで公開されています。
