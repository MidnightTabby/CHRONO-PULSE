using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Win32;

namespace CPulseMinimal
{
    public sealed class MainForm : Form
    {
        private const string AppVersion = "1.02.66.0";
        private static string VersionDisplay => AppVersion;

        // Load ja.lang.json (or available *.lang.json) when present; fall back to uppercase English defaults when absent
        private const bool EnableLanguageFile = true;

        private enum ThemeMode
        {
            Light,
            Dark,
            Auto
        }

        private enum GuideTarget
        {
            None,
            Browse,
            Analyze,
            SelectCard,
            Apply,
            Undo
        }

        private sealed record ThemePalette(
            bool IsDark,
            Color Bg,
            Color Surface,
            Color SubtleSurface,
            Color Border,
            Color Text,
            Color Muted,
            Color Accent,
            Color AccentText,
            Color BadgeBg,
            Color BadgeText,
            Color Drift,
            Color Partial,
            Color Locked,
            Color GuideGlow
        );

        private static readonly ThemePalette LightPalette = new(
            IsDark: false,
            Bg: Color.FromArgb(245, 247, 251),
            Surface: Color.White,
            SubtleSurface: Color.FromArgb(248, 250, 252),
            Border: Color.FromArgb(214, 220, 229),
            Text: Color.FromArgb(15, 23, 42),
            Muted: Color.FromArgb(100, 116, 139),
            Accent: Color.FromArgb(37, 99, 235),
            AccentText: Color.White,
            BadgeBg: Color.FromArgb(24, 28, 36),
            BadgeText: Color.White,
            Drift: Color.FromArgb(220, 38, 38),
            Partial: Color.FromArgb(217, 119, 6),
            Locked: Color.FromArgb(22, 163, 74),
            GuideGlow: Color.FromArgb(37, 99, 235)
        );

        private static readonly ThemePalette DarkPalette = new(
            IsDark: true,
            Bg: Color.FromArgb(13, 17, 23),
            Surface: Color.FromArgb(22, 27, 34),
            SubtleSurface: Color.FromArgb(30, 36, 46),
            Border: Color.FromArgb(48, 54, 61),
            Text: Color.FromArgb(230, 237, 243),
            Muted: Color.FromArgb(139, 148, 158),
            Accent: Color.FromArgb(59, 130, 246),
            AccentText: Color.White,
            BadgeBg: Color.FromArgb(238, 242, 247),
            BadgeText: Color.FromArgb(12, 16, 23),
            Drift: Color.FromArgb(248, 113, 113),
            Partial: Color.FromArgb(251, 191, 36),
            Locked: Color.FromArgb(74, 222, 128),
            GuideGlow: Color.FromArgb(96, 165, 250)
        );

        private readonly Dictionary<string, string> _langDict;
        private readonly MusicBrainzClient _mbClient;

        private readonly Panel _headerBrandBadge = new();
        private readonly Button _btnInitialise = new();
        private readonly PillToggleButton _btnThemeLight = new();
        private readonly PillToggleButton _btnThemeDark = new();
        private readonly PillToggleButton _btnThemeAuto = new();

        private readonly TextBox _txtFolder = new();
        private readonly Button _btnBrowse = new();
        private readonly Button _btnAnalyze = new();

        // Left: PARTIAL card / Right: DRAFT card (exclusive selection)
        private readonly SummaryCardPanel _cardPartial = new();
        private readonly SummaryCardPanel _cardDraft = new();

        // Spinning windmill + top-down log pane + [x]log to file above APPLY / UNDO
        private readonly WindmillSpinnerPanel _windmill = new();
        private readonly TextBox _txtLog = new();
        private readonly CheckBox _chkLogToFile = new();
        private readonly Button _btnApply = new();
        private readonly Button _btnUndo = new();

        private readonly System.Windows.Forms.Timer _etaTimer = new();

        private ThemeMode _themeMode = ThemeMode.Light;
        private ThemePalette _currentPalette = LightPalette;
        private GuideTarget _guideTarget = GuideTarget.Browse;
        private bool _isBusy;
        private bool _isAnalyzing;

        private string _selectedTargetStatus = "PARTIAL";
        private bool _isAnalyzed;
        private bool _isApplied;
        private string _snapshotPath = "";
        private List<HelperMediaItem> _analyzedItems = new();
        private int _partialCount;
        private int _draftCount;
        private int _lastAppliedCount;

        // Top-down message lines (newest at index 0)
        private readonly List<string> _logLines = new();
        private string? _progressTimestamp;
        private bool _hasProgressLine;

        // Log file state: C-PULSE SIMPLE_YYYY-MM-DD_hhmmss.log in AppContext.BaseDirectory
        private readonly object _fileLogLock = new();
        private string? _sessionLogFilePath;
        private readonly HashSet<string> _writtenLogLines = new(StringComparer.Ordinal);

        // Linear batch ETA state
        private readonly object _progressLock = new();
        private Stopwatch? _scanStopwatch;
        private int _totalEstimatedItems;
        private int _processedItemsCount;
        private int _lastReportedProcessedCount;
        private double? _secondsPerItemRate;
        private bool _batchRateCaptured;
        private double? _lastRemainingSec;

        private CancellationTokenSource? _analyzeCts;

        public MainForm()
        {
            try
            {
                _langDict = EnableLanguageFile ? LoadLanguageDictionary() : new Dictionary<string, string>(StringComparer.Ordinal);
                _mbClient = new MusicBrainzClient(
                    Path.Combine(AppContext.BaseDirectory, "mb_cache.json"),
                    enableOnlineLookup: true);

                Text = $"{Tr("C-PULSE")} — {Tr("SIMPLE")} V{Upper(VersionDisplay)}";
                ClientSize = new Size(540, 488);
                FormBorderStyle = FormBorderStyle.FixedDialog;
                MaximizeBox = false;
                StartPosition = FormStartPosition.CenterScreen;
                Font = new Font("Segoe UI", 9.5F, FontStyle.Regular);

                _etaTimer.Interval = 1000;
                _etaTimer.Tick += (_, _) => OnEtaTick();

                BuildLayout();
                WireEvents();
                ApplyTheme(_themeMode);
                ApplyLocalizedTexts();
                RunInitialiseSequence(includeStartVersion: true);
            }
            catch (Exception ex)
            {
                MessageBox.Show(ex.ToString(), "Startup Error", MessageBoxButtons.OK, MessageBoxIcon.Error);
                throw;
            }
        }

        private string GetOrCreateLogFilePath()
        {
            lock (_fileLogLock)
            {
                if (string.IsNullOrWhiteSpace(_sessionLogFilePath))
                {
                    string stamp = DateTime.Now.ToString("yyyy-MM-dd_HHmmss", CultureInfo.InvariantCulture);
                    string fileName = $"C-PULSE SIMPLE_{stamp}.log";
                    _sessionLogFilePath = Path.Combine(AppContext.BaseDirectory, fileName);
                }
                return _sessionLogFilePath;
            }
        }

        private void SyncLogToFileIfEnabled()
        {
            if (!_chkLogToFile.Checked) return;

            try
            {
                string logPath = GetOrCreateLogFilePath();
                lock (_fileLogLock)
                {
                    var linesToAppend = new List<string>();
                    for (int i = _logLines.Count - 1; i >= 0; i--)
                    {
                        string line = _logLines[i];
                        if (_writtenLogLines.Add(line))
                        {
                            linesToAppend.Add(line);
                        }
                    }

                    if (linesToAppend.Count > 0)
                    {
                        File.AppendAllLines(logPath, linesToAppend, Encoding.UTF8);
                    }
                }
            }
            catch
            {
                // Ignore file logging I/O errors
            }
        }

        private static Dictionary<string, string> LoadLanguageDictionary()
        {
            var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                string baseDir = AppContext.BaseDirectory;
                string? langPath = FindLanguageFile(baseDir);
                if (string.IsNullOrWhiteSpace(langPath) || !File.Exists(langPath)) return result;

                string json = File.ReadAllText(langPath, Encoding.UTF8);
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.ValueKind != JsonValueKind.Object) return result;

                foreach (var prop in doc.RootElement.EnumerateObject())
                {
                    if (prop.Value.ValueKind == JsonValueKind.String)
                    {
                        string? val = prop.Value.GetString();
                        if (!string.IsNullOrEmpty(prop.Name) && !string.IsNullOrEmpty(val))
                        {
                            result[prop.Name] = val;
                        }
                    }
                }
            }
            catch { }
            return result;
        }

        private static string? FindLanguageFile(string baseDir)
        {
            string preferred = Path.Combine(baseDir, "ja.lang.json");
            if (File.Exists(preferred)) return preferred;

            if (Directory.Exists(baseDir))
            {
                string? directAny = Directory.EnumerateFiles(baseDir, "*.lang.json", SearchOption.TopDirectoryOnly)
                    .OrderBy(p => p, StringComparer.OrdinalIgnoreCase)
                    .FirstOrDefault();
                if (directAny is not null) return directAny;

                string? subAny = Directory.EnumerateFiles(baseDir, "*.lang.json", SearchOption.AllDirectories)
                    .OrderBy(p => p, StringComparer.OrdinalIgnoreCase)
                    .FirstOrDefault();
                if (subAny is not null) return subAny;
            }
            return null;
        }

        private static string Upper(string value) => value.ToUpperInvariant();

        private string Tr(string key, params (string Token, string Value)[] replacements)
        {
            string template = EnableLanguageFile && _langDict.TryGetValue(key, out string? mapped) && !string.IsNullOrEmpty(mapped)
                ? mapped
                : key;

            if (replacements.Length == 0) return template;

            var sb = new StringBuilder(template);
            foreach (var (token, value) in replacements)
            {
                sb.Replace(token, value);
            }
            return sb.ToString();
        }

        private static bool IsSystemDarkTheme()
        {
            try
            {
                using var key = Registry.CurrentUser.OpenSubKey(
                    @"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
                object? val = key?.GetValue("AppsUseLightTheme");
                if (val is int intVal) return intVal == 0;
            }
            catch { }
            return false;
        }

        private void ApplyTheme(ThemeMode mode)
        {
            _themeMode = mode;
            bool useDark = mode switch
            {
                ThemeMode.Dark => true,
                ThemeMode.Light => false,
                _ => IsSystemDarkTheme()
            };

            _currentPalette = useDark ? DarkPalette : LightPalette;
            var p = _currentPalette;

            BackColor = p.Bg;
            ForeColor = p.Text;

            _headerBrandBadge.BackColor = p.BadgeBg;
            _headerBrandBadge.Invalidate();

            _btnInitialise.BackColor = p.Surface;
            _btnInitialise.ForeColor = p.Text;
            _btnInitialise.FlatAppearance.BorderColor = p.Border;

            _btnThemeLight.SetThemeState(Tr("LIGHT"), _themeMode == ThemeMode.Light, !_isBusy, p);
            _btnThemeDark.SetThemeState(Tr("DARK"), _themeMode == ThemeMode.Dark, !_isBusy, p);
            _btnThemeAuto.SetThemeState(Tr("AUTO"), _themeMode == ThemeMode.Auto, !_isBusy, p);

            _txtFolder.BackColor = _txtFolder.Enabled ? p.Surface : p.SubtleSurface;
            _txtFolder.ForeColor = _txtFolder.Enabled ? p.Text : p.Muted;

            _btnBrowse.BackColor = p.Surface;
            _btnBrowse.ForeColor = p.Text;
            _btnBrowse.FlatAppearance.BorderColor = p.Border;

            StylePrimaryActionButton(_btnAnalyze, _btnAnalyze.Enabled, p);
            StylePrimaryActionButton(_btnApply, _btnApply.Enabled, p);
            StyleSecondaryActionButton(_btnUndo, _btnUndo.Enabled, p);

            _windmill.ApplyPalette(p);
            _txtLog.BackColor = p.Surface;
            _txtLog.ForeColor = p.Text;

            _chkLogToFile.BackColor = p.Bg;
            _chkLogToFile.ForeColor = _chkLogToFile.Enabled ? p.Text : p.Muted;

            _cardPartial.ApplyPalette(p);
            _cardDraft.ApplyPalette(p);

            RefreshCards();
            Invalidate(true);
        }

        private static void StylePrimaryActionButton(Button btn, bool enabled, ThemePalette p)
        {
            if (enabled)
            {
                btn.BackColor = p.Accent;
                btn.ForeColor = Color.White;
                btn.FlatAppearance.BorderColor = p.Accent;
            }
            else
            {
                btn.BackColor = p.Surface;
                btn.ForeColor = p.Muted;
                btn.FlatAppearance.BorderColor = p.Border;
            }
        }

        private static void StyleSecondaryActionButton(Button btn, bool enabled, ThemePalette p)
        {
            btn.BackColor = p.Surface;
            btn.ForeColor = enabled ? p.Text : p.Muted;
            btn.FlatAppearance.BorderColor = p.Border;
        }

        private void BuildLayout()
        {
            _headerBrandBadge.SetBounds(16, 14, 120, 24);
            _headerBrandBadge.Paint += (_, e) =>
            {
                e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
                var p = _currentPalette;
                using var bgBrush = new SolidBrush(p.BadgeBg);
                using var textBrush = new SolidBrush(p.BadgeText);
                e.Graphics.FillRectangle(bgBrush, _headerBrandBadge.ClientRectangle);

                using var sf = new StringFormat
                {
                    Alignment = StringAlignment.Center,
                    LineAlignment = StringAlignment.Center
                };
                using var font = new Font("Cascadia Code", 8.5F, FontStyle.Bold);
                e.Graphics.DrawString("CHRONO-PULSE", font, textBrush, _headerBrandBadge.ClientRectangle, sf);
            };

            _btnInitialise.SetBounds(144, 14, 98, 24);
            _btnInitialise.FlatStyle = FlatStyle.Flat;
            _btnInitialise.Font = new Font("Segoe UI", 8.5F, FontStyle.Bold);

            _btnThemeLight.SetBounds(348, 13, 58, 26);
            _btnThemeDark.SetThemeState(Tr("DARK"), false, true, _currentPalette);
            _btnThemeDark.SetBounds(412, 13, 54, 26);
            _btnThemeAuto.SetBounds(472, 13, 52, 26);

            _txtFolder.SetBounds(16, 50, 290, 28);
            _txtFolder.BorderStyle = BorderStyle.FixedSingle;

            _btnBrowse.SetBounds(314, 50, 92, 28);
            _btnBrowse.FlatStyle = FlatStyle.Flat;
            _btnBrowse.Font = new Font("Segoe UI", 8.5F, FontStyle.Bold);

            _btnAnalyze.SetBounds(414, 50, 110, 28);
            _btnAnalyze.FlatStyle = FlatStyle.Flat;
            _btnAnalyze.FlatAppearance.BorderSize = 1;
            _btnAnalyze.Font = new Font("Segoe UI", 9F, FontStyle.Bold);

            _cardPartial.SetBounds(16, 90, 248, 82);
            _cardDraft.SetBounds(276, 90, 248, 82);

            _windmill.SetBounds(16, 186, 28, 28);
            _windmill.Visible = false;

            _txtLog.SetBounds(16, 184, 508, 206);
            _txtLog.Multiline = true;
            _txtLog.ReadOnly = true;
            _txtLog.ScrollBars = ScrollBars.Both;
            _txtLog.WordWrap = false;
            _txtLog.BorderStyle = BorderStyle.FixedSingle;
            _txtLog.Font = new Font("Cascadia Code", 9.5F, FontStyle.Regular);
            _txtLog.TabStop = false;

            _chkLogToFile.SetBounds(16, 396, 220, 22);
            _chkLogToFile.Text = "log to file";
            _chkLogToFile.Checked = true;
            _chkLogToFile.Enabled = false;
            _chkLogToFile.Font = new Font("Segoe UI", 9F, FontStyle.Regular);

            _btnApply.SetBounds(16, 426, 248, 40);
            _btnApply.FlatStyle = FlatStyle.Flat;
            _btnApply.FlatAppearance.BorderSize = 1;
            _btnApply.Font = new Font("Segoe UI", 9.5F, FontStyle.Bold);

            _btnUndo.SetBounds(276, 426, 248, 40);
            _btnUndo.FlatStyle = FlatStyle.Flat;
            _btnUndo.FlatAppearance.BorderSize = 1;
            _btnUndo.Font = new Font("Segoe UI", 9.5F, FontStyle.Bold);

            Controls.AddRange(new Control[]
            {
                _headerBrandBadge, _btnInitialise,
                _btnThemeLight, _btnThemeDark, _btnThemeAuto,
                _txtFolder, _btnBrowse, _btnAnalyze,
                _cardPartial, _cardDraft,
                _windmill, _txtLog,
                _chkLogToFile,
                _btnApply, _btnUndo
            });
        }

        private void ApplyLocalizedTexts()
        {
            Text = $"{Tr("C-PULSE")} — {Tr("SIMPLE")} V{Upper(VersionDisplay)}";
            _btnInitialise.Text = Tr("INITIALISE");
            _btnThemeLight.SetThemeState(Tr("LIGHT"), _themeMode == ThemeMode.Light, !_isBusy, _currentPalette);
            _btnThemeDark.SetThemeState(Tr("DARK"), _themeMode == ThemeMode.Dark, !_isBusy, _currentPalette);
            _btnThemeAuto.SetThemeState(Tr("AUTO"), _themeMode == ThemeMode.Auto, !_isBusy, _currentPalette);
            _txtFolder.PlaceholderText = Tr("FULL PATH");
            _btnBrowse.Text = Tr("BROWSE");
            _btnAnalyze.Text = Tr("ANALYZE");
            _chkLogToFile.Text = Tr("log to file");
            _btnApply.Text = Tr("APPLY");
            _btnUndo.Text = Tr("UNDO");
            RefreshCards();
            RenderLogTextBox();
        }

        private void WireEvents()
        {
            _btnInitialise.Click += (_, _) => RunInitialiseSequence(includeStartVersion: false);

            _btnThemeLight.Click += (_, _) => { if (!_isBusy) ApplyTheme(ThemeMode.Light); };
            _btnThemeDark.Click += (_, _) => { if (!_isBusy) ApplyTheme(ThemeMode.Dark); };
            _btnThemeAuto.Click += (_, _) => { if (!_isBusy) ApplyTheme(ThemeMode.Auto); };

            _chkLogToFile.CheckedChanged += (_, _) =>
            {
                if (_chkLogToFile.Checked) SyncLogToFileIfEnabled();
            };

            _btnBrowse.Click += (_, _) =>
            {
                if (_isBusy) return;
                using var dlg = new FolderBrowserDialog();
                if (!string.IsNullOrWhiteSpace(_txtFolder.Text) && Directory.Exists(_txtFolder.Text))
                {
                    dlg.SelectedPath = _txtFolder.Text;
                }
                if (dlg.ShowDialog(this) == DialogResult.OK)
                {
                    _txtFolder.Text = dlg.SelectedPath;
                    AppendTopLog(Tr("FOLDER SET: {PATH}", ("{PATH}", dlg.SelectedPath)));
                }
            };

            _txtFolder.TextChanged += (_, _) =>
            {
                if (_isBusy || _isAnalyzed) return;
                UpdateSequenceControls();
            };

            _cardPartial.Click += (_, _) =>
            {
                if (!_isBusy && _isAnalyzed && _partialCount > 0)
                {
                    _selectedTargetStatus = "PARTIAL";
                    _guideTarget = _isApplied ? GuideTarget.Undo : GuideTarget.Apply;
                    RefreshCards();
                    UpdateSequenceControls();
                    AppendTopLog(Tr("PARTIAL SELECTED"));
                }
            };

            _cardDraft.Click += (_, _) =>
            {
                if (!_isBusy && _isAnalyzed && _draftCount > 0)
                {
                    _selectedTargetStatus = "DRAFT";
                    _guideTarget = _isApplied ? GuideTarget.Undo : GuideTarget.Apply;
                    RefreshCards();
                    UpdateSequenceControls();
                    AppendTopLog(Tr("DRAFT SELECTED"));
                }
            };

            _btnAnalyze.Click += async (_, _) => await RunAnalyzeAsync();
            _btnApply.Click += async (_, _) => await RunApplyAsync();
            _btnUndo.Click += async (_, _) => await RunUndoAsync();
        }

        private void RunInitialiseSequence(bool includeStartVersion)
        {
            _analyzeCts?.Cancel();
            _etaTimer.Stop();
            _windmill.StopSpinning();
            _isBusy = false;
            _isAnalyzing = false;
            _isAnalyzed = false;
            _isApplied = false;
            _selectedTargetStatus = "PARTIAL";
            _snapshotPath = "";
            _analyzedItems = new List<HelperMediaItem>();
            _partialCount = 0;
            _draftCount = 0;
            _lastAppliedCount = 0;
            _txtFolder.Text = "";
            _guideTarget = GuideTarget.Browse;

            _logLines.Clear();
            _hasProgressLine = false;
            _progressTimestamp = null;

            lock (_fileLogLock)
            {
                _sessionLogFilePath = null;
                _writtenLogLines.Clear();
            }

            if (includeStartVersion)
            {
                AppendTopLog(Tr("START VERSION. {VER}", ("{VER}", VersionDisplay)));
            }
            AppendTopLog(Tr("SELECT A TARGET FOLDER"));

            RefreshCards();
            UpdateSequenceControls();
        }

        private static string NowTimeString() => DateTime.Now.ToString("HH:mm:ss", CultureInfo.InvariantCulture);
        private static string NowDateTimeString() => DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);

        private void AppendTopLog(string message)
        {
            string line = $"{NowTimeString()}  {message}";
            _logLines.Insert(0, line);
            while (_logLines.Count > 500) _logLines.RemoveAt(_logLines.Count - 1);
            RenderLogTextBox();
            SyncLogToFileIfEnabled();
        }

        private void AppendTopLogRaw(string rawLine)
        {
            _logLines.Insert(0, rawLine);
            while (_logLines.Count > 500) _logLines.RemoveAt(_logLines.Count - 1);
            RenderLogTextBox();
            SyncLogToFileIfEnabled();
        }

        private void AppendTopLogFromBackground(string message)
        {
            if (IsDisposed || !IsHandleCreated) return;
            if (InvokeRequired) BeginInvoke(() => AppendTopLog(message));
            else AppendTopLog(message);
        }

        private void UpsertTopProgressLog(string message)
        {
            _progressTimestamp ??= NowTimeString();
            string line = $"{_progressTimestamp}  {message}";

            if (_hasProgressLine && _logLines.Count > 0) _logLines[0] = line;
            else
            {
                _logLines.Insert(0, line);
                _hasProgressLine = true;
            }

            while (_logLines.Count > 500) _logLines.RemoveAt(_logLines.Count - 1);
            RenderLogTextBox();
            SyncLogToFileIfEnabled();
        }

        private void FinalizeTopProgressLog()
        {
            _hasProgressLine = false;
            _progressTimestamp = null;
        }

        private void RenderLogTextBox()
        {
            if (_isAnalyzing)
            {
                _windmill.SetBounds(16, 186, 28, 28);
                _windmill.Visible = true;
                _txtLog.SetBounds(50, 184, 474, 206);
            }
            else
            {
                _windmill.Visible = false;
                _txtLog.SetBounds(16, 184, 508, 206);
            }

            string joined = string.Join(Environment.NewLine, _logLines);
            if (!string.Equals(_txtLog.Text, joined, StringComparison.Ordinal))
            {
                _txtLog.Text = joined;
                _txtLog.SelectionStart = 0;
                _txtLog.SelectionLength = 0;
            }
        }

        private void RefreshCards()
        {
            var p = _currentPalette;
            bool canInteract = !_isBusy && _isAnalyzed;
            bool partialEnabled = canInteract && _partialCount > 0;
            bool draftEnabled = canInteract && _draftCount > 0;

            bool partialSelected = _isAnalyzed && _selectedTargetStatus == "PARTIAL" && _partialCount > 0;
            bool draftSelected = _isAnalyzed && _selectedTargetStatus == "DRAFT" && _draftCount > 0;

            bool guideCards = canInteract && _guideTarget == GuideTarget.SelectCard;

            _cardPartial.SetData(
                headerText: Tr("PARTIAL"),
                valueText: _isAnalyzed ? _partialCount.ToString(CultureInfo.InvariantCulture) : "—",
                accentColor: p.Partial,
                isSelected: partialSelected,
                isInteractive: partialEnabled,
                isGuided: guideCards && partialEnabled
            );

            _cardDraft.SetData(
                headerText: Tr("DRAFT"),
                valueText: _isAnalyzed ? _draftCount.ToString(CultureInfo.InvariantCulture) : "—",
                accentColor: p.Drift,
                isSelected: draftSelected,
                isInteractive: draftEnabled,
                isGuided: guideCards && draftEnabled
            );
        }

        private void SetBusy(bool busy, bool analyzing = false)
        {
            _isBusy = busy;
            _isAnalyzing = busy && analyzing;

            if (_isAnalyzing) _windmill.StartSpinning();
            else _windmill.StopSpinning();

            RefreshCards();
            UpdateSequenceControls();
        }

        private void UpdateSequenceControls()
        {
            var p = _currentPalette;
            bool hasFolderText = !string.IsNullOrWhiteSpace(_txtFolder.Text);
            bool hasSelectedTargetItems = _isAnalyzed &&
                ((_selectedTargetStatus == "PARTIAL" && _partialCount > 0) ||
                 (_selectedTargetStatus == "DRAFT" && _draftCount > 0));

            if (_isBusy)
            {
                _btnInitialise.Enabled = false;
                _txtFolder.Enabled = false;
                _btnBrowse.Enabled = false;
                _btnAnalyze.Enabled = false;
                _btnApply.Enabled = false;
                _btnUndo.Enabled = false;
            }
            else if (!_isAnalyzed)
            {
                _btnInitialise.Enabled = true;
                _txtFolder.Enabled = !hasFolderText;
                _btnBrowse.Enabled = !hasFolderText;
                _btnAnalyze.Enabled = hasFolderText;
                _btnApply.Enabled = false;
                _btnUndo.Enabled = false;
                _guideTarget = hasFolderText ? GuideTarget.Analyze : GuideTarget.Browse;
            }
            else
            {
                _btnInitialise.Enabled = true;
                _txtFolder.Enabled = false;
                _btnBrowse.Enabled = false;
                _btnAnalyze.Enabled = false;

                if (!hasSelectedTargetItems)
                {
                    _btnApply.Enabled = false;
                    _btnUndo.Enabled = false;
                }
                else
                {
                    _btnApply.Enabled = !_isApplied;
                    _btnUndo.Enabled = _isApplied;
                }
            }

            _chkLogToFile.Enabled = _btnApply.Enabled;
            _chkLogToFile.ForeColor = _chkLogToFile.Enabled ? p.Text : p.Muted;

            _btnThemeLight.SetThemeState(Tr("LIGHT"), _themeMode == ThemeMode.Light, !_isBusy, p);
            _btnThemeDark.SetThemeState(Tr("DARK"), _themeMode == ThemeMode.Dark, !_isBusy, p);
            _btnThemeAuto.SetThemeState(Tr("AUTO"), _themeMode == ThemeMode.Auto, !_isBusy, p);

            _txtFolder.BackColor = _txtFolder.Enabled ? p.Surface : p.SubtleSurface;
            _txtFolder.ForeColor = _txtFolder.Enabled ? p.Text : p.Muted;

            StylePrimaryActionButton(_btnAnalyze, _btnAnalyze.Enabled, p);
            StylePrimaryActionButton(_btnApply, _btnApply.Enabled, p);
            StyleSecondaryActionButton(_btnUndo, _btnUndo.Enabled, p);

            _btnBrowse.Invalidate();
            _btnAnalyze.Invalidate();
            _btnApply.Invalidate();
            _btnUndo.Invalidate();
            _cardPartial.Invalidate();
            _cardDraft.Invalidate();
        }

        private string GetSnapshotFilePath(string targetFolder)
        {
            string baseDir = AppContext.BaseDirectory;
            string hash = Convert.ToHexString(
                SHA256.HashData(Encoding.UTF8.GetBytes(Path.GetFullPath(targetFolder).ToLowerInvariant()))
            )[..12];
            return Path.Combine(baseDir, $"cpulse_undo_{hash}.json");
        }

        private string? ResolveHelperPath()
        {
            string[] names =
            {
                "chrono-pulse-helper.exe",
                "chrono_pulse-helper.exe",
                "chrono-pulse-helper-v102-01.exe",
                "chrono-pulse-helper-v101-07.exe",
                "chrono-pulse-helper-v101-02.exe",
                "chrono-pulse-helper-v101-01.exe"
            };
            string[] dirs = { AppContext.BaseDirectory, Directory.GetCurrentDirectory() };

            foreach (var d in dirs.Distinct())
            {
                foreach (var n in names)
                {
                    string p = Path.Combine(d, n);
                    if (File.Exists(p)) return p;
                }
            }
            return null;
        }

        private static bool TryParseCandidateDateTime(string? raw, out DateTime parsed)
        {
            parsed = default;
            if (string.IsNullOrWhiteSpace(raw)) return false;

            string s = raw.Trim();
            string[] dateOnlyFormats = { "yyyy-MM-dd", "yyyy-MM", "yyyy" };
            if (DateTime.TryParseExact(
                s,
                dateOnlyFormats,
                CultureInfo.InvariantCulture,
                DateTimeStyles.None,
                out DateTime dateOnly))
            {
                parsed = DateTime.SpecifyKind(dateOnly, DateTimeKind.Local);
                return true;
            }

            string[] dateTimeFormats =
            {
                "yyyy-MM-dd HH:mm:ss",
                "yyyy-MM-ddTHH:mm:ss",
                "yyyy:MM:dd HH:mm:ss",
                "yyyy/MM/dd HH:mm:ss"
            };
            if (DateTime.TryParseExact(
                s,
                dateTimeFormats,
                CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeLocal,
                out parsed))
            {
                return true;
            }

            if (DateTime.TryParse(s, CultureInfo.CurrentCulture, DateTimeStyles.AssumeLocal, out parsed))
            {
                return true;
            }

            return false;
        }

        private static string ResolveSyncStatus(HelperMediaItem item)
        {
            if (!string.IsNullOrWhiteSpace(item.FsEval?.SyncState)) return item.FsEval.SyncState.Trim();
            if (!string.IsNullOrWhiteSpace(item.Audit?.SyncStatus)) return item.Audit.SyncStatus.Trim();
            return "";
        }

        private static string ResolveFileName(HelperMediaItem item)
        {
            if (!string.IsNullOrWhiteSpace(item.FileName)) return item.FileName.Trim();
            string rawPath = !string.IsNullOrWhiteSpace(item.Path) ? item.Path : (item.FullName ?? "");
            return !string.IsNullOrWhiteSpace(rawPath) ? Path.GetFileName(rawPath) : "";
        }

        private static string FormatDtOrDash(string? raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return "-";
            if (TryParseCandidateDateTime(raw, out DateTime dt))
            {
                return dt.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
            }
            return raw.Trim();
        }

        // MusicBrainz first_release_date has highest priority for RESOLVED DATE (100% adoption when present)
        private static (string CreateDt, string ModDt, string Source) ResolveCandidateDates(HelperMediaItem item)
        {
            string? mbRelease = item.MusicBrainz?.FirstReleaseDate;
            if (!string.IsNullOrWhiteSpace(mbRelease) && TryParseCandidateDateTime(mbRelease, out DateTime mbDt))
            {
                string formatted = mbDt.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
                return (formatted, formatted, "MUSICBRAINZ");
            }

            string? createRaw = item.FsEval?.PrimeCandidateCreateDt;
            string? modRaw = item.FsEval?.PrimeCandidateModifiedDt;
            return (
                string.IsNullOrWhiteSpace(createRaw) ? "" : createRaw.Trim(),
                string.IsNullOrWhiteSpace(modRaw) ? "" : modRaw.Trim(),
                "HELPER"
            );
        }

        private static (string FsStart, string FsEnd) ResolveFsTimes(HelperMediaItem item)
        {
            string? createRaw = item.FsEval?.FsCreateDt ?? item.FsEval?.CreateDt ?? item.FsEval?.CreatedAt;
            string? modRaw = item.FsEval?.FsModifiedDt ?? item.FsEval?.ModifiedDt ?? item.FsEval?.UpdatedAt;

            if (string.IsNullOrWhiteSpace(createRaw) || string.IsNullOrWhiteSpace(modRaw))
            {
                string fullPath = !string.IsNullOrWhiteSpace(item.Path) ? item.Path : (item.FullName ?? "");
                if (!string.IsNullOrWhiteSpace(fullPath) && File.Exists(fullPath))
                {
                    try
                    {
                        var fi = new FileInfo(fullPath);
                        createRaw ??= fi.CreationTime.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
                        modRaw ??= fi.LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
                    }
                    catch { }
                }
            }

            return (FormatDtOrDash(createRaw), FormatDtOrDash(modRaw));
        }

        private void EmitPartialOrDriftDetailsToLog(IEnumerable<HelperMediaItem> items)
        {
            foreach (var item in items)
            {
                string statusUpper = ResolveSyncStatus(item).ToUpperInvariant();
                if (statusUpper != "PARTIAL" && statusUpper != "DRIFT") continue;

                string logDateTime = NowDateTimeString();
                string fileName = ResolveFileName(item);
                string kindLower = statusUpper.ToLowerInvariant();
                var (candStart, candEnd, src) = ResolveCandidateDates(item);
                var (fsStart, fsEnd) = ResolveFsTimes(item);
                string mbStatus = item.MusicBrainz?.Status ?? "none";

                string detailLine = $"{logDateTime} | {fileName} | {kindLower} | {FormatDtOrDash(candStart)} | {FormatDtOrDash(candEnd)} | {fsStart} | {fsEnd} | mb={src}:{mbStatus}";
                AppendTopLogRaw(detailLine);
            }
        }

        private int CountFilesRoughly(string folder)
        {
            try { return Directory.EnumerateFiles(folder, "*", SearchOption.AllDirectories).Count(); }
            catch { return 0; }
        }

        private void TryApplyHelperStderrProgress(string? line)
        {
            if (string.IsNullOrWhiteSpace(line)) return;
            string trimmed = line.Trim();
            if (!trimmed.StartsWith("PROGRESS ", StringComparison.OrdinalIgnoreCase)) return;

            string payload = trimmed["PROGRESS ".Length..].Trim();
            int slashIdx = payload.IndexOf('/');
            if (slashIdx <= 0 || slashIdx >= payload.Length - 1) return;

            if (!int.TryParse(payload[..slashIdx].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out int done) || done < 0) return;
            if (!int.TryParse(payload[(slashIdx + 1)..].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out int total) || total <= 0) return;

            lock (_progressLock)
            {
                _processedItemsCount = done;
                if (total > _totalEstimatedItems) _totalEstimatedItems = total;
                if (_processedItemsCount > _totalEstimatedItems) _totalEstimatedItems = _processedItemsCount;
            }
        }

        private static string FormatCountdownMinSec(double remainingSeconds)
        {
            int totalSec = Math.Max(0, (int)Math.Ceiling(remainingSeconds));
            int hours = totalSec / 3600;
            int mins = (totalSec % 3600) / 60;
            int secs = totalSec % 60;
            return hours > 0 ? $"{hours:00}:{mins:00}:{secs:00}" : $"{mins:00}:{secs:00}";
        }

        private string FormatProgressMessage()
        {
            int pct;
            string etaText;

            lock (_progressLock)
            {
                double elapsedSec = _scanStopwatch?.Elapsed.TotalSeconds ?? 0.0;
                int total = Math.Max(_totalEstimatedItems, _processedItemsCount);

                pct = total > 0
                    ? Math.Clamp((int)Math.Floor((_processedItemsCount * 100.0) / total), 0, 99)
                    : Math.Clamp(_processedItemsCount / 10, 0, 99);

                bool countChanged = _processedItemsCount != _lastReportedProcessedCount;
                _lastReportedProcessedCount = _processedItemsCount;

                if (_processedItemsCount > 0 && elapsedSec > 0.25 && total > _processedItemsCount)
                {
                    double currentRate = elapsedSec / _processedItemsCount;
                    if (!_batchRateCaptured && _processedItemsCount >= 100)
                    {
                        _secondsPerItemRate = currentRate;
                        _batchRateCaptured = true;
                    }
                    else if (_batchRateCaptured && _secondsPerItemRate.HasValue)
                    {
                        _secondsPerItemRate = (_secondsPerItemRate.Value * 0.6) + (currentRate * 0.4);
                    }

                    double activeRate = _secondsPerItemRate ?? currentRate;
                    double computedRemSec = Math.Max(0.0, (total - _processedItemsCount) * activeRate);

                    if (countChanged || !_lastRemainingSec.HasValue) _lastRemainingSec = computedRemSec;
                    else _lastRemainingSec = Math.Max(0.0, _lastRemainingSec.Value - 1.0);

                    etaText = Tr("{ETA} LEFT", ("{ETA}", FormatCountdownMinSec(_lastRemainingSec.Value)));
                }
                else if (total > 0 && _processedItemsCount >= total)
                {
                    _lastRemainingSec = 0.0;
                    etaText = Tr("{ETA} LEFT", ("{ETA}", "00:00"));
                }
                else
                {
                    etaText = Tr("CALCULATING...");
                }
            }

            return Tr("PROCESSING... {PCT}% DONE, {ETA}",
                ("{PCT}", pct.ToString(CultureInfo.InvariantCulture)),
                ("{ETA}", etaText));
        }

        private void OnEtaTick()
        {
            if (!_isAnalyzing) return;
            UpsertTopProgressLog(FormatProgressMessage());
        }

        private async Task RunAnalyzeAsync()
        {
            string folder = _txtFolder.Text.Trim();
            if (string.IsNullOrWhiteSpace(folder) || !Directory.Exists(folder))
            {
                AppendTopLog(Tr("SELECT A TARGET FOLDER"));
                UpdateSequenceControls();
                return;
            }

            string? helperExe = ResolveHelperPath();
            if (helperExe is null)
            {
                AppendTopLog(Tr("HELPER EXE NOT FOUND"));
                UpdateSequenceControls();
                return;
            }

            _analyzeCts?.Cancel();
            _analyzeCts?.Dispose();
            _analyzeCts = new CancellationTokenSource();
            CancellationToken ct = _analyzeCts.Token;

            int approxCount = await Task.Run(() => CountFilesRoughly(folder), ct);

            lock (_progressLock)
            {
                _totalEstimatedItems = approxCount;
                _processedItemsCount = 0;
                _lastReportedProcessedCount = 0;
                _secondsPerItemRate = null;
                _batchRateCaptured = false;
                _lastRemainingSec = null;
                _scanStopwatch = Stopwatch.StartNew();
            }

            FinalizeTopProgressLog();
            SetBusy(true, analyzing: true);
            UpsertTopProgressLog(FormatProgressMessage());
            _etaTimer.Start();

            try
            {
                var items = await Task.Run(() => ExecuteHelperScanStreaming(helperExe, folder), ct);
                await EnrichWithMusicBrainzAsync(items, ct);

                _etaTimer.Stop();
                lock (_progressLock)
                {
                    _scanStopwatch?.Stop();
                    if (_totalEstimatedItems > 0) _processedItemsCount = _totalEstimatedItems;
                    _lastRemainingSec = 0.0;
                }
                FinalizeTopProgressLog();

                _analyzedItems = items;
                _partialCount = items.Count(x => string.Equals(ResolveSyncStatus(x), "PARTIAL", StringComparison.OrdinalIgnoreCase));
                _draftCount = items.Count(x => string.Equals(ResolveSyncStatus(x), "DRIFT", StringComparison.OrdinalIgnoreCase));

                _isBusy = false;
                _isAnalyzing = false;
                _windmill.StopSpinning();
                _isAnalyzed = true;
                _isApplied = false;
                _snapshotPath = "";

                int mbHits = items.Count(x =>
                    string.Equals(x.MusicBrainz?.Status, "hit", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(x.MusicBrainz?.Status, "cached", StringComparison.OrdinalIgnoreCase));

                AppendTopLog(Tr("{P} PERTIAL / {D} DRIFT FILES DETECTED (MB={MB})",
                    ("{P}", _partialCount.ToString(CultureInfo.InvariantCulture)),
                    ("{D}", _draftCount.ToString(CultureInfo.InvariantCulture)),
                    ("{MB}", mbHits.ToString(CultureInfo.InvariantCulture))));

                if (_partialCount == 0 && _draftCount == 0)
                {
                    _guideTarget = GuideTarget.None;
                    RefreshCards();
                    UpdateSequenceControls();
                    AppendTopLog(Tr("NO-FILES TO PROCESS"));
                }
                else
                {
                    _selectedTargetStatus = _partialCount > 0 ? "PARTIAL" : "DRAFT";
                    _guideTarget = GuideTarget.SelectCard;
                    RefreshCards();
                    UpdateSequenceControls();
                    AppendTopLog(Tr("PLEASE SELECT PARTIAL or DRAFT"));
                    EmitPartialOrDriftDetailsToLog(items);
                }
            }
            catch (OperationCanceledException)
            {
                _etaTimer.Stop();
                FinalizeTopProgressLog();
                _isBusy = false;
                _isAnalyzing = false;
                _windmill.StopSpinning();
                RefreshCards();
                UpdateSequenceControls();
                AppendTopLog("ANALYZE CANCELLED");
            }
            catch (Exception ex)
            {
                _etaTimer.Stop();
                FinalizeTopProgressLog();
                _isBusy = false;
                _isAnalyzing = false;
                _windmill.StopSpinning();
                _isAnalyzed = false;
                _isApplied = false;
                _analyzedItems = new List<HelperMediaItem>();
                _guideTarget = GuideTarget.Analyze;
                RefreshCards();
                UpdateSequenceControls();
                AppendTopLog(Tr("ERROR: {MSG}", ("{MSG}", ex.Message)));
            }
        }

        private async Task EnrichWithMusicBrainzAsync(List<HelperMediaItem> items, CancellationToken ct)
        {
            int onlineCalls = 0;

            foreach (var item in items)
            {
                ct.ThrowIfCancellationRequested();

                if (item.MusicBrainz is not null && !string.IsNullOrWhiteSpace(item.MusicBrainz.FirstReleaseDate))
                {
                    if (!string.IsNullOrWhiteSpace(item.MusicBrainz.LookupKey))
                    {
                        _mbClient.UpsertFromHelper(item.MusicBrainz);
                    }
                    continue;
                }

                string? artist = item.AudioTags?.Artist ?? item.Dashboard?.AudioArtist;
                string? album = item.AudioTags?.Album ?? item.Dashboard?.AudioAlbum;
                if (string.IsNullOrWhiteSpace(artist) || string.IsNullOrWhiteSpace(album)) continue;

                var mbInfo = await _mbClient.LookupAsync(artist, album, ct);
                if (mbInfo is not null)
                {
                    item.MusicBrainz = mbInfo;
                    if (string.Equals(mbInfo.Status, "hit", StringComparison.OrdinalIgnoreCase))
                    {
                        onlineCalls++;
                        if (onlineCalls % 25 == 0)
                        {
                            _mbClient.Flush();
                        }
                    }
                }
            }

            _mbClient.Flush();
        }

        private List<HelperMediaItem> ExecuteHelperScanStreaming(string helperExe, string folder)
        {
            var psi = new ProcessStartInfo
            {
                FileName = helperExe,
                Arguments = $"--tolerance 30 --workers 8 --recursive --musicbrainz \"{folder}\"",
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };

            using var proc = Process.Start(psi) ?? throw new InvalidOperationException("FAILED TO START HELPER");

            var stderrNonProgress = new List<string>();
            var stderrLock = new object();

            proc.ErrorDataReceived += (_, args) =>
            {
                if (args.Data is null) return;
                string line = args.Data;
                if (line.TrimStart().StartsWith("PROGRESS ", StringComparison.OrdinalIgnoreCase))
                {
                    TryApplyHelperStderrProgress(line);
                }
                else if (!string.IsNullOrWhiteSpace(line))
                {
                    lock (stderrLock) stderrNonProgress.Add(line);
                }
            };

            proc.BeginErrorReadLine();

            var sb = new StringBuilder();
            var first20 = new StringBuilder(20);
            bool first20Reported = false;
            var charBuf = new char[4096];

            while (true)
            {
                int read = proc.StandardOutput.Read(charBuf, 0, charBuf.Length);
                if (read <= 0) break;
                sb.Append(charBuf, 0, read);

                if (!first20Reported)
                {
                    for (int i = 0; i < read && first20.Length < 20; i++)
                    {
                        char ch = charBuf[i];
                        if (ch == '\r' || ch == '\n') continue;
                        first20.Append(ch);
                    }

                    if (first20.Length >= 20)
                    {
                        first20Reported = true;
                        AppendTopLogFromBackground($"[DBG-HEAD] {first20}");
                    }
                }
            }

            if (!first20Reported && first20.Length > 0)
            {
                first20Reported = true;
                AppendTopLogFromBackground($"[DBG-HEAD] {first20}");
            }

            proc.WaitForExit();

            string stderrText;
            lock (stderrLock) stderrText = string.Join(Environment.NewLine, stderrNonProgress).Trim();

            if (proc.ExitCode != 0)
            {
                throw new InvalidOperationException(string.IsNullOrWhiteSpace(stderrText) ? $"EXITCODE={proc.ExitCode}" : stderrText);
            }

            string json = sb.ToString();
            var parsed = JsonSerializer.Deserialize<List<HelperMediaItem>>(json, new JsonSerializerOptions
            {
                PropertyNameCaseInsensitive = true
            }) ?? new List<HelperMediaItem>();

            lock (_progressLock)
            {
                if (parsed.Count > 0)
                {
                    _processedItemsCount = parsed.Count;
                    if (parsed.Count > _totalEstimatedItems) _totalEstimatedItems = parsed.Count;
                }
            }

            return parsed;
        }

        private async Task RunApplyAsync()
        {
            string folder = _txtFolder.Text.Trim();
            if (!_isAnalyzed || string.IsNullOrWhiteSpace(folder) || !Directory.Exists(folder))
            {
                AppendTopLog(Tr("SELECT A TARGET FOLDER"));
                UpdateSequenceControls();
                return;
            }

            string targetStatus = _selectedTargetStatus;
            SetBusy(true, analyzing: false);

            try
            {
                var result = await Task.Run(() => ApplyTimestampsFromItems(_analyzedItems, folder, targetStatus));
                _snapshotPath = result.SnapshotPath;
                _lastAppliedCount = result.UpdatedCount;
                _isApplied = true;
                _guideTarget = GuideTarget.Undo;

                _isBusy = false;
                RefreshCards();
                UpdateSequenceControls();
                AppendTopLog(Tr("{COUNT}-FILES UPDATED. UNDO IS AVAILABE.",
                    ("{COUNT}", result.UpdatedCount.ToString(CultureInfo.InvariantCulture))));
            }
            catch (Exception ex)
            {
                _isBusy = false;
                RefreshCards();
                UpdateSequenceControls();
                AppendTopLog(Tr("ERROR: {MSG}", ("{MSG}", ex.Message)));
            }
        }

        private static ApplySummary ApplyTimestampsFromItems(List<HelperMediaItem> items, string folder, string targetStatus)
        {
            string matchState = string.Equals(targetStatus, "DRAFT", StringComparison.OrdinalIgnoreCase)
                ? "DRIFT"
                : "PARTIAL";

            var snapshots = new List<UndoEntry>();
            int updated = 0;

            foreach (var item in items)
            {
                string status = ResolveSyncStatus(item);
                if (!string.Equals(status, matchState, StringComparison.OrdinalIgnoreCase)) continue;

                string path = !string.IsNullOrWhiteSpace(item.Path) ? item.Path : (item.FullName ?? "");
                if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) continue;

                var (createRaw, modRaw, _) = ResolveCandidateDates(item);

                bool hasCreate = TryParseCandidateDateTime(createRaw, out DateTime createDt);
                bool hasMod = TryParseCandidateDateTime(modRaw, out DateTime modDt);
                if (!hasCreate && !hasMod) continue;
                if (!hasCreate) createDt = modDt;
                if (!hasMod) modDt = createDt;

                var fi = new FileInfo(path);
                snapshots.Add(new UndoEntry
                {
                    Path = path,
                    CreationTimeUtc = fi.CreationTimeUtc,
                    LastWriteTimeUtc = fi.LastWriteTimeUtc
                });

                DateTime utcCreate = createDt.Kind == DateTimeKind.Utc
                    ? createDt
                    : DateTime.SpecifyKind(createDt, DateTimeKind.Local).ToUniversalTime();
                DateTime utcMod = modDt.Kind == DateTimeKind.Utc
                    ? modDt
                    : DateTime.SpecifyKind(modDt, DateTimeKind.Local).ToUniversalTime();

                FileAttributes originalAttrs = fi.Attributes;
                bool clearedReadOnly = false;
                try
                {
                    if ((originalAttrs & FileAttributes.ReadOnly) != 0)
                    {
                        File.SetAttributes(path, originalAttrs & ~FileAttributes.ReadOnly);
                        clearedReadOnly = true;
                    }

                    // CreationTimeUtc (FileSystemCreateDate) と LastWriteTimeUtc (FileSystemModifiedDate) の両方を明示更新
                    File.SetCreationTimeUtc(path, utcCreate);
                    File.SetLastWriteTimeUtc(path, utcMod);
                    updated++;
                }
                finally
                {
                    if (clearedReadOnly)
                    {
                        try { File.SetAttributes(path, originalAttrs); } catch { }
                    }
                }
            }

            string baseDir = AppContext.BaseDirectory;
            string hash = Convert.ToHexString(
                SHA256.HashData(Encoding.UTF8.GetBytes(Path.GetFullPath(folder).ToLowerInvariant()))
            )[..12];
            string snapFile = Path.Combine(baseDir, $"cpulse_undo_{hash}.json");
            File.WriteAllText(snapFile, JsonSerializer.Serialize(snapshots, new JsonSerializerOptions { WriteIndented = true }), Encoding.UTF8);

            return new ApplySummary(updated, snapFile);
        }

        private async Task RunUndoAsync()
        {
            string snapFile = !string.IsNullOrWhiteSpace(_snapshotPath) && File.Exists(_snapshotPath)
                ? _snapshotPath
                : GetSnapshotFilePath(_txtFolder.Text.Trim());

            if (string.IsNullOrWhiteSpace(snapFile) || !File.Exists(snapFile))
            {
                _isApplied = false;
                _guideTarget = GuideTarget.Apply;
                UpdateSequenceControls();
                AppendTopLog(Tr("NO-FILES TO PROCESS"));
                return;
            }

            SetBusy(true, analyzing: false);

            try
            {
                int restored = await Task.Run(() =>
                {
                    string json = File.ReadAllText(snapFile, Encoding.UTF8);
                    var entries = JsonSerializer.Deserialize<List<UndoEntry>>(json) ?? new List<UndoEntry>();
                    int count = 0;

                    foreach (var e in entries)
                    {
                        if (string.IsNullOrWhiteSpace(e.Path) || !File.Exists(e.Path)) continue;
                        var fi = new FileInfo(e.Path);
                        FileAttributes originalAttrs = fi.Attributes;
                        bool clearedReadOnly = false;
                        try
                        {
                            if ((originalAttrs & FileAttributes.ReadOnly) != 0)
                            {
                                File.SetAttributes(e.Path, originalAttrs & ~FileAttributes.ReadOnly);
                                clearedReadOnly = true;
                            }
                            File.SetCreationTimeUtc(e.Path, e.CreationTimeUtc);
                            File.SetLastWriteTimeUtc(e.Path, e.LastWriteTimeUtc);
                            count++;
                        }
                        finally
                        {
                            if (clearedReadOnly)
                            {
                                try { File.SetAttributes(e.Path, originalAttrs); } catch { }
                            }
                        }
                    }

                    File.Delete(snapFile);
                    return count;
                });

                int displayCount = restored > 0 ? restored : _lastAppliedCount;
                _snapshotPath = "";
                _isApplied = false;
                _guideTarget = GuideTarget.Apply;

                _isBusy = false;
                RefreshCards();
                UpdateSequenceControls();
                AppendTopLog(Tr("UNDO {COUNT}-FILES. APPLY IS AVAILABE.",
                    ("{COUNT}", displayCount.ToString(CultureInfo.InvariantCulture))));
            }
            catch (Exception ex)
            {
                _isBusy = false;
                RefreshCards();
                UpdateSequenceControls();
                AppendTopLog(Tr("ERROR: {MSG}", ("{MSG}", ex.Message)));
            }
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            if (_isBusy) return;

            var p = _currentPalette;
            Control? target = _guideTarget switch
            {
                GuideTarget.Browse => _btnBrowse.Enabled ? _btnBrowse : null,
                GuideTarget.Analyze => _btnAnalyze.Enabled ? _btnAnalyze : null,
                GuideTarget.Apply => _btnApply.Enabled ? _btnApply : null,
                GuideTarget.Undo => _btnUndo.Enabled ? _btnUndo : null,
                _ => null
            };

            if (target is not null) DrawCalloutRing(e.Graphics, target.Bounds, p.GuideGlow);
        }

        private static void DrawCalloutRing(Graphics g, Rectangle bounds, Color color)
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            var outer = Rectangle.Inflate(bounds, 3, 3);
            using var outerPen = new Pen(Color.FromArgb(110, color), 2f);
            using var innerPen = new Pen(color, 1.5f);
            g.DrawRectangle(outerPen, outer);
            g.DrawRectangle(innerPen, Rectangle.Inflate(bounds, 1, 1));
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _analyzeCts?.Cancel();
                _analyzeCts?.Dispose();
                _etaTimer.Dispose();
                _windmill.Dispose();
                _mbClient.Dispose();
            }
            base.Dispose(disposing);
        }

        // === MusicBrainz Client (Cache + Online Lookup, ported from musicbrainz.go) ===
        private sealed class MusicBrainzClient : IDisposable
        {
            private const string MbBaseUrl = "https://musicbrainz.org/ws/2/release-group/";
            private static readonly TimeSpan RateLimitWait = TimeSpan.FromMilliseconds(1100);

            private static readonly Regex NoiseParensRegex = new(
                @"\s*[\(\[【（][^)\]】）]*(?:remaster|edition|deluxe|limited|bonus|anniversary|paper\s*sleeve|紙ジャケ|初回|限定|リマスター|盤)[^)\]】）]*[\)\]】）]",
                RegexOptions.IgnoreCase | RegexOptions.Compiled);
            private static readonly Regex MultiSpaceRegex = new(@"\s+", RegexOptions.Compiled);

            private readonly string _cachePath;
            private readonly bool _enableOnlineLookup;
            private readonly SemaphoreSlim _gate = new(1, 1);
            private readonly object _cacheLock = new();
            private readonly HttpClient _http = new() { Timeout = TimeSpan.FromSeconds(12) };
            private MbCacheFile _cache = new();
            private DateTime _lastReqUtc = DateTime.MinValue;
            private bool _dirty;

            public MusicBrainzClient(string cachePath, bool enableOnlineLookup = true)
            {
                _cachePath = cachePath;
                _enableOnlineLookup = enableOnlineLookup;
                _http.DefaultRequestHeaders.UserAgent.ParseAdd("ChronoPulseSimple/1.02.66.0 (read-only-audit)");
                LoadCache();
            }

            public static string NormalizeField(string? value, bool stripNoise)
            {
                if (string.IsNullOrWhiteSpace(value)) return "";
                string s = value.Trim();
                if (stripNoise) s = NoiseParensRegex.Replace(s, "");
                s = MultiSpaceRegex.Replace(s, " ");
                return s.Trim().ToLowerInvariant();
            }

            public static string BuildLookupKey(string? artist, string? album)
            {
                string na = NormalizeField(artist, false);
                string nb = NormalizeField(album, true);
                return (string.IsNullOrEmpty(na) || string.IsNullOrEmpty(nb)) ? "" : $"{na}|{nb}";
            }

            public async Task<MusicBrainzInfo?> LookupAsync(string? artist, string? album, CancellationToken ct)
            {
                string key = BuildLookupKey(artist, album);
                if (string.IsNullOrEmpty(key)) return new MusicBrainzInfo { Status = "skipped" };

                lock (_cacheLock)
                {
                    if (_cache.Entries.TryGetValue(key, out var e))
                    {
                        return new MusicBrainzInfo
                        {
                            LookupKey = key,
                            ReleaseGroupMBID = e.ReleaseGroupMBID,
                            FirstReleaseDate = e.FirstReleaseDate,
                            Title = e.Title,
                            Status = e.NotFound ? "not_found" : "cached",
                            FetchedAt = e.FetchedAt
                        };
                    }
                }

                if (!_enableOnlineLookup)
                {
                    return new MusicBrainzInfo { LookupKey = key, Status = "skipped" };
                }

                await _gate.WaitAsync(ct);
                try
                {
                    lock (_cacheLock)
                    {
                        if (_cache.Entries.TryGetValue(key, out var e))
                        {
                            return new MusicBrainzInfo
                            {
                                LookupKey = key,
                                ReleaseGroupMBID = e.ReleaseGroupMBID,
                                FirstReleaseDate = e.FirstReleaseDate,
                                Title = e.Title,
                                Status = e.NotFound ? "not_found" : "cached",
                                FetchedAt = e.FetchedAt
                            };
                        }
                    }

                    TimeSpan elapsed = DateTime.UtcNow - _lastReqUtc;
                    if (_lastReqUtc != DateTime.MinValue && elapsed < RateLimitWait)
                    {
                        await Task.Delay(RateLimitWait - elapsed, ct);
                    }
                    _lastReqUtc = DateTime.UtcNow;

                    string cleanAlbum = NormalizeField(album, true);
                    string query = $"artist:\"{artist!.Trim()}\" AND releasegroup:\"{cleanAlbum}\"";
                    string url = $"{MbBaseUrl}?query={Uri.EscapeDataString(query)}&fmt=json&limit=1";

                    using var req = new HttpRequestMessage(HttpMethod.Get, url);
                    req.Headers.TryAddWithoutValidation("Accept", "application/json");

                    using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
                    if (resp.StatusCode == HttpStatusCode.ServiceUnavailable || resp.StatusCode == HttpStatusCode.TooManyRequests)
                    {
                        return new MusicBrainzInfo { LookupKey = key, Status = "error" };
                    }
                    if (!resp.IsSuccessStatusCode)
                    {
                        return new MusicBrainzInfo { LookupKey = key, Status = "error" };
                    }

                    await using var stream = await resp.Content.ReadAsStreamAsync(ct);
                    var parsed = await JsonSerializer.DeserializeAsync<MbSearchResponse>(stream, cancellationToken: ct);
                    string fetchedAt = DateTime.UtcNow.ToString("o");

                    MbCacheEntry entry;
                    bool found = parsed?.ReleaseGroups is { Count: > 0 };
                    if (!found)
                    {
                        entry = new MbCacheEntry { NotFound = true, FetchedAt = fetchedAt };
                    }
                    else
                    {
                        var rg = parsed!.ReleaseGroups![0];
                        entry = new MbCacheEntry
                        {
                            ReleaseGroupMBID = rg.Id,
                            FirstReleaseDate = rg.FirstReleaseDate,
                            Title = rg.Title,
                            NotFound = false,
                            FetchedAt = fetchedAt
                        };
                    }

                    lock (_cacheLock)
                    {
                        _cache.Entries[key] = entry;
                        _dirty = true;
                    }

                    if (!found)
                    {
                        return new MusicBrainzInfo { LookupKey = key, Status = "not_found", FetchedAt = fetchedAt };
                    }

                    return new MusicBrainzInfo
                    {
                        LookupKey = key,
                        ReleaseGroupMBID = entry.ReleaseGroupMBID,
                        FirstReleaseDate = entry.FirstReleaseDate,
                        Title = entry.Title,
                        Status = "hit",
                        FetchedAt = fetchedAt
                    };
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch
                {
                    return new MusicBrainzInfo { LookupKey = key, Status = "error" };
                }
                finally
                {
                    _gate.Release();
                }
            }

            public void UpsertFromHelper(MusicBrainzInfo info)
            {
                if (string.IsNullOrWhiteSpace(info.LookupKey)) return;
                if (string.Equals(info.Status, "error", StringComparison.OrdinalIgnoreCase)) return;

                lock (_cacheLock)
                {
                    _cache.Entries[info.LookupKey] = new MbCacheEntry
                    {
                        ReleaseGroupMBID = info.ReleaseGroupMBID,
                        FirstReleaseDate = info.FirstReleaseDate,
                        Title = info.Title,
                        NotFound = string.Equals(info.Status, "not_found", StringComparison.OrdinalIgnoreCase),
                        FetchedAt = string.IsNullOrWhiteSpace(info.FetchedAt) ? DateTime.UtcNow.ToString("o") : info.FetchedAt
                    };
                    _dirty = true;
                }
            }

            public void Flush()
            {
                lock (_cacheLock)
                {
                    if (!_dirty) return;
                    try
                    {
                        string? dir = Path.GetDirectoryName(_cachePath);
                        if (!string.IsNullOrWhiteSpace(dir)) Directory.CreateDirectory(dir);
                        string tmp = _cachePath + ".tmp." + Guid.NewGuid().ToString("N");
                        string json = JsonSerializer.Serialize(_cache, new JsonSerializerOptions { WriteIndented = true });
                        File.WriteAllText(tmp, json + Environment.NewLine, Encoding.UTF8);
                        File.Move(tmp, _cachePath, overwrite: true);
                        _dirty = false;
                    }
                    catch { }
                }
            }

            private void LoadCache()
            {
                try
                {
                    if (!File.Exists(_cachePath)) return;
                    string json = File.ReadAllText(_cachePath, Encoding.UTF8);
                    var loaded = JsonSerializer.Deserialize<MbCacheFile>(json);
                    if (loaded?.Entries is not null) _cache = loaded;
                }
                catch { }
            }

            public void Dispose()
            {
                Flush();
                _gate.Dispose();
                _http.Dispose();
            }
        }

        private sealed class MbSearchResponse
        {
            [JsonPropertyName("release-groups")]
            public List<MbReleaseGroup>? ReleaseGroups { get; set; }
        }

        private sealed class MbReleaseGroup
        {
            [JsonPropertyName("id")]
            public string? Id { get; set; }

            [JsonPropertyName("title")]
            public string? Title { get; set; }

            [JsonPropertyName("first-release-date")]
            public string? FirstReleaseDate { get; set; }
        }

        private sealed class MbCacheFile
        {
            [JsonPropertyName("version")]
            public int Version { get; set; } = 1;

            [JsonPropertyName("entries")]
            public Dictionary<string, MbCacheEntry> Entries { get; set; } = new(StringComparer.Ordinal);
        }

        private sealed class MbCacheEntry
        {
            [JsonPropertyName("release_group_mbid")]
            public string? ReleaseGroupMBID { get; set; }

            [JsonPropertyName("first_release_date")]
            public string? FirstReleaseDate { get; set; }

            [JsonPropertyName("title")]
            public string? Title { get; set; }

            [JsonPropertyName("not_found")]
            public bool NotFound { get; set; }

            [JsonPropertyName("fetched_at")]
            public string? FetchedAt { get; set; }
        }

        private sealed class MusicBrainzInfo
        {
            [JsonPropertyName("lookup_key")]
            public string? LookupKey { get; set; }

            [JsonPropertyName("first_release_date")]
            public string? FirstReleaseDate { get; set; }

            [JsonPropertyName("release_group_mbid")]
            public string? ReleaseGroupMBID { get; set; }

            [JsonPropertyName("title")]
            public string? Title { get; set; }

            [JsonPropertyName("status")]
            public string Status { get; set; } = "skipped";

            [JsonPropertyName("fetched_at")]
            public string? FetchedAt { get; set; }
        }

        // === UI Controls & Models ===
        private sealed class WindmillSpinnerPanel : Control
        {
            private readonly System.Windows.Forms.Timer _timer;
            private ThemePalette _palette = LightPalette;
            private float _angleDeg;

            public WindmillSpinnerPanel()
            {
                DoubleBuffered = true;
                _timer = new System.Windows.Forms.Timer { Interval = 45 };
                _timer.Tick += (_, _) => { _angleDeg = (_angleDeg + 8f) % 360f; Invalidate(); };
            }

            public void ApplyPalette(ThemePalette palette) { _palette = palette; BackColor = palette.Bg; Invalidate(); }
            public void StartSpinning() { _angleDeg = 0f; if (!_timer.Enabled) _timer.Start(); Invalidate(); }
            public void StopSpinning() { if (_timer.Enabled) _timer.Stop(); }

            protected override void OnPaint(PaintEventArgs e)
            {
                base.OnPaint(e);
                e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
                var p = _palette;
                float cx = Width / 2f, cy = Height / 2f, bladeLen = Math.Min(Width, Height) * 0.40f;
                using var bladeBrush = new SolidBrush(p.Accent);
                using var hubBrush = new SolidBrush(p.Text);
                using var borderPen = new Pen(p.Surface, 1f);
                var state = e.Graphics.Save();
                e.Graphics.TranslateTransform(cx, cy);
                e.Graphics.RotateTransform(_angleDeg);
                for (int i = 0; i < 4; i++)
                {
                    e.Graphics.RotateTransform(90f);
                    PointF[] blade =
                    {
                        new(0f, 0f),
                        new(bladeLen * 0.42f, -bladeLen * 0.28f),
                        new(bladeLen, -bladeLen * 0.08f),
                        new(bladeLen * 0.35f, bladeLen * 0.14f)
                    };
                    e.Graphics.FillPolygon(bladeBrush, blade);
                    e.Graphics.DrawPolygon(borderPen, blade);
                }
                e.Graphics.FillEllipse(hubBrush, -3f, -3f, 6f, 6f);
                e.Graphics.Restore(state);
            }

            protected override void Dispose(bool disposing)
            {
                if (disposing) _timer.Dispose();
                base.Dispose(disposing);
            }
        }

        private sealed class PillToggleButton : Control
        {
            private string _text = "";
            private bool _isActive;
            private bool _isEnabledControl = true;
            private ThemePalette _palette = LightPalette;

            public PillToggleButton() { DoubleBuffered = true; Cursor = Cursors.Hand; }

            public void SetThemeState(string text, bool isActive, bool isEnabledControl, ThemePalette palette)
            {
                _text = text; _isActive = isActive; _isEnabledControl = isEnabledControl; _palette = palette;
                Enabled = isEnabledControl;
                Cursor = isEnabledControl ? Cursors.Hand : Cursors.Default;
                Invalidate();
            }

            private static GraphicsPath CreatePillPath(RectangleF bounds, float radius)
            {
                float d = Math.Min(radius * 2f, Math.Min(bounds.Width, bounds.Height));
                var path = new GraphicsPath();
                path.AddArc(bounds.X, bounds.Y, d, d, 180, 90);
                path.AddArc(bounds.Right - d, bounds.Y, d, d, 270, 90);
                path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
                path.AddArc(bounds.X, bounds.Bottom - d, d, d, 90, 90);
                path.CloseFigure();
                return path;
            }

            protected override void OnPaint(PaintEventArgs e)
            {
                base.OnPaint(e);
                e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
                var p = _palette;
                var rect = new RectangleF(0.5f, 0.5f, Width - 1f, Height - 1f);
                using var path = CreatePillPath(rect, Height / 2f);
                Color fill = _isActive ? p.Accent : p.Surface;
                Color border = _isActive ? p.Accent : p.Border;
                Color text = _isActive ? Color.White : (_isEnabledControl ? p.Text : p.Muted);
                using var fillBrush = new SolidBrush(fill);
                using var borderPen = new Pen(border, 1f);
                using var textBrush = new SolidBrush(text);
                e.Graphics.FillPath(fillBrush, path);
                e.Graphics.DrawPath(borderPen, path);
                using var font = new Font("Segoe UI", 8.5F, FontStyle.Bold);
                using var sf = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center };
                e.Graphics.DrawString(_text, font, textBrush, rect, sf);
            }
        }

        private sealed class SummaryCardPanel : Panel
        {
            private string _headerText = "";
            private string _valueText = "—";
            private Color _accentColor = LightPalette.Accent;
            private ThemePalette _palette = LightPalette;
            private bool _isSelected, _isInteractive, _isGuided;

            public SummaryCardPanel() { DoubleBuffered = true; }
            public void ApplyPalette(ThemePalette palette) { _palette = palette; BackColor = palette.Surface; Invalidate(); }

            public void SetData(string headerText, string valueText, Color accentColor, bool isSelected, bool isInteractive, bool isGuided)
            {
                _headerText = headerText; _valueText = valueText; _accentColor = accentColor;
                _isSelected = isSelected; _isInteractive = isInteractive; _isGuided = isGuided;
                Cursor = isInteractive ? Cursors.Hand : Cursors.Default;
                Invalidate();
            }

            protected override void OnPaint(PaintEventArgs e)
            {
                base.OnPaint(e);
                e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
                var p = _palette;
                var rect = new Rectangle(0, 0, Width - 1, Height - 1);
                Color cardBg = !_isInteractive && !_isSelected ? p.SubtleSurface : (_isSelected ? p.SubtleSurface : p.Surface);
                Color borderCol = _isSelected ? _accentColor : (_isGuided ? p.GuideGlow : p.Border);
                float borderWidth = (_isSelected || _isGuided) ? 2f : 1f;
                Color barColor = _isInteractive || _isSelected ? _accentColor : p.Border;

                using var bgBrush = new SolidBrush(cardBg);
                using var borderPen = new Pen(borderCol, borderWidth);
                using var accentBrush = new SolidBrush(barColor);
                e.Graphics.FillRectangle(bgBrush, rect);
                e.Graphics.DrawRectangle(borderPen, rect);
                e.Graphics.FillRectangle(accentBrush, 0, 0, _isSelected ? 5 : 3, Height);

                if (_isGuided)
                {
                    using var haloPen = new Pen(Color.FromArgb(95, p.GuideGlow), 1.5f);
                    e.Graphics.DrawRectangle(haloPen, 2, 2, Width - 5, Height - 5);
                }

                using var headerFont = new Font("Segoe UI", 8.5F, FontStyle.Bold);
                using var valueFont = new Font("Cascadia Code", 18F, FontStyle.Bold);
                using var headerBrush = new SolidBrush(_isSelected ? _accentColor : p.Muted);
                using var valueBrush = new SolidBrush(_isInteractive || _isSelected ? p.Text : p.Muted);
                e.Graphics.DrawString(_headerText, headerFont, headerBrush, new PointF(14, 12));
                e.Graphics.DrawString(_valueText, valueFont, valueBrush, new PointF(14, 38));
            }
        }

        private sealed record ApplySummary(int UpdatedCount, string SnapshotPath);

        private sealed class UndoEntry
        {
            public string Path { get; set; } = "";
            public DateTime CreationTimeUtc { get; set; }
            public DateTime LastWriteTimeUtc { get; set; }
        }

        private sealed class HelperMediaItem
        {
            [JsonPropertyName("path")]
            public string? Path { get; set; }

            [JsonPropertyName("full_name")]
            public string? FullName { get; set; }

            [JsonPropertyName("file_name")]
            public string? FileName { get; set; }

            [JsonPropertyName("audit")]
            public HelperAuditInfo? Audit { get; set; }

            [JsonPropertyName("fs_eval")]
            public HelperFsEvalInfo? FsEval { get; set; }

            [JsonPropertyName("dashboard")]
            public HelperDashboardInfo? Dashboard { get; set; }

            [JsonPropertyName("audio_tags")]
            public HelperAudioTagsInfo? AudioTags { get; set; }

            [JsonPropertyName("musicbrainz")]
            public MusicBrainzInfo? MusicBrainz { get; set; }
        }

        private sealed class HelperDashboardInfo
        {
            [JsonPropertyName("audio_artist")]
            public string? AudioArtist { get; set; }

            [JsonPropertyName("audio_album")]
            public string? AudioAlbum { get; set; }
        }

        private sealed class HelperAudioTagsInfo
        {
            [JsonPropertyName("artist")]
            public string? Artist { get; set; }

            [JsonPropertyName("album")]
            public string? Album { get; set; }
        }

        private sealed class HelperAuditInfo
        {
            [JsonPropertyName("schema_version")]
            public int SchemaVersion { get; set; }

            [JsonPropertyName("sync_status")]
            public string? SyncStatus { get; set; }
        }

        private sealed class HelperFsEvalInfo
        {
            [JsonPropertyName("sync_state")]
            public string? SyncState { get; set; }

            [JsonPropertyName("prime_candidate_create_dt")]
            public string? PrimeCandidateCreateDt { get; set; }

            [JsonPropertyName("prime_candidate_modified_dt")]
            public string? PrimeCandidateModifiedDt { get; set; }

            [JsonPropertyName("fs_create_dt")]
            public string? FsCreateDt { get; set; }

            [JsonPropertyName("fs_modified_dt")]
            public string? FsModifiedDt { get; set; }

            [JsonPropertyName("create_dt")]
            public string? CreateDt { get; set; }

            [JsonPropertyName("modified_dt")]
            public string? ModifiedDt { get; set; }

            [JsonPropertyName("created_at")]
            public string? CreatedAt { get; set; }

            [JsonPropertyName("updated_at")]
            public string? UpdatedAt { get; set; }
        }
    }
}
