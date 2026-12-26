"""
Chrono-Pulse (C-PULSE) - Launcher for chrono-pulse.ps1 / chrono-pulse-helper.exe
Version: 1.03.15.0
License: MIT License
"""

from __future__ import annotations

import ctypes
import json
import locale
import os
import shutil
import subprocess
import sys
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

APP_VERSION = "1.03.15.0"
HELPER_EXE_NAME = "chrono-pulse-helper.exe"
PS1_SCRIPT_NAME = "chrono-pulse.ps1"
PROFILE_JSON_NAME = "cpulse_profile.json"
STATE_JSON_NAME = "cpulse_launcher_state.json"
DEFAULT_TARGET_FOLDER = r"D:\develop\source_FORMER_GO_WKSPCE"
HISTORY_COUNT = 15
DEFAULT_ICON_NAME = "cpulse.ico"
DUP_ICON_NAME = "cpulseDUP.ico"

THEME_PALETTES = {
    "Auto": {
        "bg": "#0f172a",
        "panel": "#1e293b",
        "border": "#334155",
        "fg": "#e2e8f0",
        "muted": "#94a3b8",
        "accent": "#38bdf8",
        "danger": "#f87171",
        "input_bg": "#0b1220",
    },
    "Dark": {
        "bg": "#0b0f17",
        "panel": "#161d2b",
        "border": "#2a354b",
        "fg": "#f1f5f9",
        "muted": "#94a3b8",
        "accent": "#60a5fa",
        "danger": "#f87171",
        "input_bg": "#090d14",
    },
    "Light": {
        "bg": "#f8fafc",
        "panel": "#ffffff",
        "border": "#cbd5e1",
        "fg": "#0f172a",
        "muted": "#475569",
        "accent": "#2563eb",
        "danger": "#dc2626",
        "input_bg": "#ffffff",
    },
}

DEFAULT_LAST_PARAMS: dict[str, object] = {
    "mode": "Dashboard",
    "screen_theme": "Auto",
    "workers": "4",
    "recursive": True,
    "self_contained": True,
    "check_volume": False,
    "musicbrainz": False,
    "sha256": False,
    "debug": False,
    **{f"history{i:02d}": "" for i in range(1, HISTORY_COUNT + 1)},
}


def get_app_dir() -> str:
    """Return directory containing the frozen exe or script."""
    if getattr(sys, "frozen", False):
        return os.path.dirname(os.path.abspath(sys.executable))
    return os.path.dirname(os.path.abspath(__file__))


def resolve_cli_folder() -> str | None:
    if len(sys.argv) > 1 and sys.argv[1].strip():
        candidate = os.path.abspath(sys.argv[1].strip())
        if os.path.isdir(candidate):
            return candidate
    return None


def resolve_powershell_exe() -> str | None:
    """Prefer PowerShell 7 (pwsh) when available, falling back to Windows PowerShell 5.1."""
    for exe in ("pwsh.exe", "pwsh"):
        found = shutil.which(exe)
        if found:
            return found

    windir = os.environ.get("WINDIR", r"C:\Windows")
    win_ps = os.path.join(windir, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
    if os.path.isfile(win_ps):
        return win_ps

    return None


def _format_ps_arg(arg: str) -> str:
    if not arg or any(ch.isspace() for ch in arg) or '"' in arg:
        return f'"{arg}"'
    return arg


def detect_windows_region_hint() -> str:
    """Detect 2-letter region hint from Windows environment; fallback to 'jp'."""
    if os.name == "nt":
        try:
            kernel32 = ctypes.windll.kernel32
            get_geo = getattr(kernel32, "GetUserDefaultGeoName", None)
            if get_geo is not None:
                buf = ctypes.create_unicode_buffer(16)
                written = get_geo(buf, 16)
                if written > 0:
                    code = buf.value.strip().lower()
                    if len(code) == 2 and code.isalpha():
                        return code
        except Exception:
            pass

    try:
        loc = locale.getdefaultlocale()[0] or ""
        if "_" in loc:
            region = loc.split("_", 1)[1].strip().lower()
            if len(region) == 2 and region.isalpha():
                return region
    except Exception:
        pass

    return "jp"


def find_tool_in_app_or_path(app_dir: str, base_name: str) -> str | None:
    candidates = [base_name] if base_name.lower().endswith(".exe") else [f"{base_name}.exe", base_name]
    for name in candidates:
        local_path = os.path.join(app_dir, name)
        if os.path.isfile(local_path):
            return local_path
        found = shutil.which(name)
        if found:
            return found
    return None


def ensure_dup_icon(app_dir: str) -> None:
    """Ensure cpulseDUP.ico exists as an identical copy of cpulse.ico when present."""
    src = os.path.join(app_dir, DEFAULT_ICON_NAME)
    dst = os.path.join(app_dir, DUP_ICON_NAME)
    if os.path.isfile(src):
        try:
            shutil.copyfile(src, dst)
        except OSError:
            pass


def _apply_window_icon(root: tk.Tk, app_dir: str) -> None:
    search_dirs: list[str] = []
    meipass = getattr(sys, "_MEIPASS", None)
    if meipass:
        search_dirs.append(str(meipass))
    search_dirs.extend([
        app_dir,
        os.path.join(app_dir, "assets"),
        os.path.abspath(os.getcwd()),
    ])

    seen: set[str] = set()
    for base in search_dirs:
        norm = os.path.abspath(base)
        if norm in seen:
            continue
        seen.add(norm)
        for fname in (DUP_ICON_NAME, DEFAULT_ICON_NAME):
            ico_path = os.path.join(norm, fname)
            if os.path.isfile(ico_path):
                try:
                    root.iconbitmap(ico_path)
                    return
                except tk.TclError:
                    pass


class PulseLauncher:
    def __init__(self, root: tk.Tk) -> None:
        self.root = root
        self.app_dir = get_app_dir()
        ensure_dup_icon(self.app_dir)

        self.root.title(f"C-PULSE Launcher (v{APP_VERSION})")
        self.root.resizable(False, False)
        _apply_window_icon(self.root, self.app_dir)

        self.helper_path = os.path.join(self.app_dir, HELPER_EXE_NAME)
        self.helper_exists = os.path.isfile(self.helper_path)

        self.ffprobe_path = find_tool_in_app_or_path(self.app_dir, "ffprobe")
        self.ffmpeg_path = find_tool_in_app_or_path(self.app_dir, "ffmpeg")
        self.has_ffprobe = self.ffprobe_path is not None
        self.has_ffmpeg = self.ffmpeg_path is not None

        self.profile_path = os.path.join(self.app_dir, PROFILE_JSON_NAME)
        self.profile_data = self._load_or_create_profile()
        initial_birth_year = str(self.profile_data.get("profile", {}).get("birth_year", 2010))

        self.state_path = os.path.join(self.app_dir, STATE_JSON_NAME)
        self._initializing = True
        self._last_saved_folder_key = ""
        self.state_data = self._load_or_create_state()
        last_params = self.state_data.get("last_params", dict(DEFAULT_LAST_PARAMS))

        # Initial Target Folder priority:
        # 1) CLI argument (if explicitly passed and exists)
        # 2) cpulse_launcher_state.json last_params.history01 (if non-empty)
        # 3) DEFAULT_TARGET_FOLDER
        cli_folder = resolve_cli_folder()
        latest_history = str(last_params.get("history01") or "").strip()
        initial_folder = cli_folder or latest_history or DEFAULT_TARGET_FOLDER

        self.folder_var = tk.StringVar(value=initial_folder)
        self.mode_var = tk.StringVar(value=str(last_params.get("mode", "Dashboard")))
        self.status_var = tk.StringVar(
            value="Ready — pick a folder and mode to start."
            if self.helper_exists
            else "Missing chrono-pulse-helper.exe."
        )

        # Experimental options (year of birth is managed in cpulse_profile.json)
        self.theme_var = tk.StringVar(value=str(last_params.get("screen_theme", "Auto")))
        self.birth_year_var = tk.StringVar(value=initial_birth_year)
        self.recursive_var = tk.BooleanVar(
            value=bool(last_params.get("recursive", True)) if self.has_ffprobe else False
        )
        self.self_contained_var = tk.BooleanVar(
            value=bool(last_params.get("self_contained", True)) if self.has_ffprobe else False
        )
        self.check_volume_var = tk.BooleanVar(
            value=bool(last_params.get("check_volume", False)) if self.has_ffmpeg else False
        )
        self.musicbrainz_var = tk.BooleanVar(value=bool(last_params.get("musicbrainz", False)))
        self.sha256_var = tk.BooleanVar(value=bool(last_params.get("sha256", False)))
        self.debug_var = tk.BooleanVar(value=bool(last_params.get("debug", False)))
        self.workers_var = tk.StringVar(value=str(last_params.get("workers", "4")))

        self.style = ttk.Style(self.root)
        self._build_ui()
        self.folder_combo.set(initial_folder)
        self._apply_theme(self.theme_var.get())
        self._apply_helper_availability()

        hist01 = str(self.state_data.get("last_params", {}).get("history01") or "").strip()
        if hist01:
            self._last_saved_folder_key = os.path.normcase(os.path.abspath(hist01))
        self._initializing = False

    def _default_state_doc(self) -> dict:
        return {
            "version": 1,
            "last_params": dict(DEFAULT_LAST_PARAMS),
        }

    def _normalize_last_params(self, raw_params: object) -> tuple[dict, bool]:
        changed = False
        params: dict[str, object] = dict(DEFAULT_LAST_PARAMS)
        if not isinstance(raw_params, dict):
            return params, True

        mode = raw_params.get("mode")
        if mode in ("Dashboard", "Sync"):
            params["mode"] = mode
        else:
            changed = True

        theme = raw_params.get("screen_theme")
        if theme in ("Light", "Dark", "Auto"):
            params["screen_theme"] = theme
        else:
            changed = True

        workers = str(raw_params.get("workers", "")).strip()
        if workers in ("4", "6", "8", "10", "12"):
            params["workers"] = workers
        else:
            changed = True

        for key in ("recursive", "self_contained", "check_volume", "musicbrainz", "sha256", "debug"):
            val = raw_params.get(key)
            if isinstance(val, bool):
                params[key] = val
            else:
                changed = True

        for i in range(1, HISTORY_COUNT + 1):
            hkey = f"history{i:02d}"
            val = raw_params.get(hkey, "")
            if isinstance(val, str):
                params[hkey] = val.strip()
            else:
                params[hkey] = ""
                changed = True
            if hkey not in raw_params:
                changed = True

        for key in (
            "mode",
            "screen_theme",
            "workers",
            "recursive",
            "self_contained",
            "check_volume",
            "musicbrainz",
            "sha256",
            "debug",
        ):
            if key not in raw_params:
                changed = True

        return params, changed

    def _normalize_state_doc(self, raw: object) -> tuple[dict, bool]:
        changed = False
        doc = self._default_state_doc()
        if isinstance(raw, dict):
            version = raw.get("version", 1)
            if isinstance(version, int) and not isinstance(version, bool) and version >= 1:
                doc["version"] = version
            else:
                changed = True

            norm_params, params_changed = self._normalize_last_params(raw.get("last_params"))
            doc["last_params"] = norm_params
            if "version" not in raw or "last_params" not in raw or params_changed:
                changed = True
        else:
            changed = True
        return doc, changed

    def _read_state_file(self) -> dict | None:
        if not os.path.isfile(self.state_path):
            return None
        with open(self.state_path, "r", encoding="utf-8-sig") as f:
            raw = json.load(f)
        doc, _ = self._normalize_state_doc(raw)
        return doc

    def _write_state_json(self, data: dict) -> None:
        payload = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
        tmp_path = f"{self.state_path}.tmp"

        try:
            with open(tmp_path, "w", encoding="utf-8") as f:
                f.write(payload)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp_path, self.state_path)
            return
        except OSError:
            try:
                if os.path.isfile(tmp_path):
                    os.remove(tmp_path)
            except OSError:
                pass

        with open(self.state_path, "w", encoding="utf-8") as f:
            f.write(payload)
            f.flush()
            os.fsync(f.fileno())

    def _load_or_create_state(self) -> dict:
        doc = self._default_state_doc()
        if not os.path.isfile(self.state_path):
            try:
                self._write_state_json(doc)
            except OSError as exc:
                messagebox.showwarning(
                    f"{STATE_JSON_NAME} Create Error",
                    f"Could not create {self.state_path}:\n{exc}",
                )
            return doc

        try:
            with open(self.state_path, "r", encoding="utf-8-sig") as f:
                raw = json.load(f)
            doc, changed = self._normalize_state_doc(raw)
            if changed:
                try:
                    self._write_state_json(doc)
                except OSError:
                    pass
            return doc
        except Exception:
            try:
                bak_path = f"{self.state_path}.bak"
                if not os.path.exists(bak_path):
                    shutil.copyfile(self.state_path, bak_path)
            except OSError:
                pass
            try:
                self._write_state_json(doc)
            except OSError:
                pass
            return doc

    def _history_values(self) -> list[str]:
        params = self.state_data.get("last_params", {})
        if not isinstance(params, dict):
            return []
        seen: set[str] = set()
        values: list[str] = []
        for i in range(1, HISTORY_COUNT + 1):
            val = str(params.get(f"history{i:02d}") or "").strip()
            if val:
                key = os.path.normcase(os.path.abspath(val))
                if key not in seen:
                    seen.add(key)
                    values.append(val)
        return values

    def _persist_state(self, shift_folder: str | None = None) -> None:
        if self._initializing:
            return

        try:
            latest_doc = self._read_state_file()
            doc = latest_doc if latest_doc is not None else dict(self.state_data)
        except Exception:
            doc, _ = self._normalize_state_doc(self.state_data)

        params, _ = self._normalize_last_params(doc.get("last_params"))
        existing = [str(params.get(f"history{i:02d}") or "").strip() for i in range(1, HISTORY_COUNT + 1)]

        if shift_folder is not None:
            raw = shift_folder.strip()
            if raw:
                normalized = os.path.abspath(raw)
                norm_key = os.path.normcase(normalized)
                prev_01 = existing[0] if existing else ""
                prev_01_key = os.path.normcase(os.path.abspath(prev_01)) if prev_01 else ""

                if prev_01_key == norm_key:
                    new_list = [normalized] + existing[1:]
                else:
                    new_list = [normalized] + existing[: HISTORY_COUNT - 1]

                for i in range(1, HISTORY_COUNT + 1):
                    params[f"history{i:02d}"] = new_list[i - 1] if i - 1 < len(new_list) else ""
                self._last_saved_folder_key = norm_key

        params["mode"] = self.mode_var.get()
        params["screen_theme"] = self.theme_var.get()
        params["workers"] = self.workers_var.get()
        params["recursive"] = bool(self.recursive_var.get())
        params["self_contained"] = bool(self.self_contained_var.get())
        params["check_volume"] = bool(self.check_volume_var.get())
        params["musicbrainz"] = bool(self.musicbrainz_var.get())
        params["sha256"] = bool(self.sha256_var.get())
        params["debug"] = bool(self.debug_var.get())

        doc["last_params"] = params

        try:
            self._write_state_json(doc)
            verified = self._read_state_file()
            self.state_data = verified if verified is not None else doc
            if hasattr(self, "folder_combo"):
                self.folder_combo.configure(values=self._history_values())
        except OSError as exc:
            messagebox.showwarning(
                "State Save Error",
                f"Failed to update {self.state_path}:\n{exc}",
            )

    def _on_folder_committed(self, _event: object = None) -> None:
        if self._initializing:
            return
        raw = self.folder_combo.get().strip()
        if not raw:
            return
        normalized = os.path.abspath(raw)
        norm_key = os.path.normcase(normalized)
        if norm_key == self._last_saved_folder_key:
            self._persist_state(shift_folder=None)
            return
        self._persist_state(shift_folder=normalized)

    def _on_param_changed(self, _event: object = None) -> None:
        if self._initializing:
            return
        self._persist_state(shift_folder=None)

    def _load_or_create_profile(self) -> dict:
        default_doc = {
            "version": 1,
            "profile": {
                "birth_year": 2010,
                "age_reckoning": False,
                "region_hint": detect_windows_region_hint(),
            },
        }
        if not os.path.isfile(self.profile_path):
            self._write_profile_json(default_doc)
            return default_doc

        try:
            with open(self.profile_path, "r", encoding="utf-8-sig") as f:
                data = json.load(f)
            if not isinstance(data, dict):
                raise ValueError("Invalid JSON root")
            profile = data.setdefault("profile", {})
            if "birth_year" not in profile:
                profile["birth_year"] = 2010
            if "age_reckoning" not in profile:
                profile["age_reckoning"] = False
            if not profile.get("region_hint"):
                profile["region_hint"] = detect_windows_region_hint()
            data.setdefault("version", 1)
            return data
        except Exception:
            self._write_profile_json(default_doc)
            return default_doc

    def _write_profile_json(self, data: dict) -> None:
        with open(self.profile_path, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.write("\n")

    def _on_birth_year_changed(self, _event: object = None) -> None:
        try:
            year = int(self.birth_year_var.get())
        except ValueError:
            return
        self.profile_data.setdefault("version", 1)
        profile = self.profile_data.setdefault("profile", {})
        profile["birth_year"] = year
        if not profile.get("region_hint"):
            profile["region_hint"] = detect_windows_region_hint()
        profile.setdefault("age_reckoning", False)
        try:
            self._write_profile_json(self.profile_data)
        except OSError as exc:
            messagebox.showwarning("Profile Save Error", f"Failed to update {PROFILE_JSON_NAME}:\n{exc}")

    def _build_ui(self) -> None:
        self.outer = ttk.Frame(self.root, padding=16, style="App.TFrame")
        self.outer.pack(fill="both", expand=True)

        ttk.Label(
            self.outer,
            text="C-PULSE Quick Start",
            font=("Segoe UI", 13, "bold"),
            style="Title.TLabel",
        ).pack(anchor="w")

        ttk.Label(
            self.outer,
            text="Simple launcher: choose a target folder, then pick Dashboard or Sync.",
            style="Muted.TLabel",
        ).pack(anchor="w", pady=(2, 6))

        self.missing_helper_label = ttk.Label(
            self.outer,
            text="requires chrono-pulse-helper.exe in the same folder",
            font=("Segoe UI", 10, "bold"),
            style="Danger.TLabel",
        )
        if not self.helper_exists:
            self.missing_helper_label.pack(anchor="w", pady=(0, 8))

        # 1. Target folder (combobox with history)
        self.folder_box = ttk.LabelFrame(self.outer, text="1. Target Folder", padding=10, style="Card.TLabelframe")
        self.folder_box.pack(fill="x")

        self.folder_combo = ttk.Combobox(
            self.folder_box,
            textvariable=self.folder_var,
            values=self._history_values(),
            state="normal",
            width=52,
        )
        self.folder_combo.pack(side="left", fill="x", expand=True, padx=(0, 8))
        self.folder_combo.bind("<<ComboboxSelected>>", self._on_folder_committed)
        self.folder_combo.bind("<FocusOut>", self._on_folder_committed)
        self.folder_combo.bind("<Return>", self._on_folder_committed)

        self.browse_btn = ttk.Button(self.folder_box, text="Browse...", command=self.browse_folder)
        self.browse_btn.pack(side="left")

        # 2. Mode selection
        self.mode_box = ttk.LabelFrame(self.outer, text="2. Choose Mode", padding=10, style="Card.TLabelframe")
        self.mode_box.pack(fill="x", pady=(10, 0))

        self.mode_rb_dash = ttk.Radiobutton(
            self.mode_box,
            text="Dashboard  — Check files, audit status, and open the visual report",
            variable=self.mode_var,
            value="Dashboard",
            command=self._on_param_changed,
        )
        self.mode_rb_dash.pack(anchor="w", pady=(0, 4))

        self.mode_rb_sync = ttk.Radiobutton(
            self.mode_box,
            text="Sync       — Run timestamp sync workflow and generate outputs",
            variable=self.mode_var,
            value="Sync",
            command=self._on_param_changed,
        )
        self.mode_rb_sync.pack(anchor="w")

        # Action & status
        action_row = ttk.Frame(self.outer, style="App.TFrame")
        action_row.pack(fill="x", pady=(12, 0))

        ttk.Label(
            action_row,
            textvariable=self.status_var,
            style="Status.TLabel",
        ).pack(side="left", fill="x", expand=True)

        self.action_btn = ttk.Button(
            action_row,
            text="Run" if self.helper_exists else "Quit",
            command=self.run_launcher if self.helper_exists else self.root.destroy,
            width=12,
        )
        self.action_btn.pack(side="right")

        # Experimental pane (click "experimental" label to copy chrono-pulse.ps1 command)
        self.exp_box = ttk.LabelFrame(self.outer, padding=10, style="Card.TLabelframe")
        self.exp_box.pack(fill="x", pady=(12, 0))

        self.exp_label = ttk.Label(
            self.exp_box,
            text="experimental",
            style="ExpLabel.TLabel",
            cursor="hand2",
        )
        self.exp_label.bind("<Button-1>", self._copy_experimental_command)
        self.exp_box.configure(labelwidget=self.exp_label)

        grid = ttk.Frame(self.exp_box, style="Panel.TFrame")
        grid.pack(fill="x")

        # Row 0: Screen Theme / Year of birth
        ttk.Label(grid, text="Screen Theme", style="Panel.TLabel").grid(row=0, column=0, sticky="w", padx=(0, 6), pady=3)
        self.theme_cb = ttk.Combobox(
            grid,
            textvariable=self.theme_var,
            values=["Light", "Dark", "Auto"],
            state="readonly",
            width=12,
        )
        self.theme_cb.grid(row=0, column=1, sticky="w", padx=(0, 16), pady=3)
        self.theme_cb.bind("<<ComboboxSelected>>", self._on_theme_selected)

        ttk.Label(grid, text="Year of birth", style="Panel.TLabel").grid(row=0, column=2, sticky="w", padx=(0, 6), pady=3)
        years = [str(y) for y in range(1928, 2028)]
        self.birth_cb = ttk.Combobox(
            grid,
            textvariable=self.birth_year_var,
            values=years,
            state="readonly",
            width=12,
        )
        self.birth_cb.grid(row=0, column=3, sticky="w", pady=3)
        self.birth_cb.bind("<<ComboboxSelected>>", self._on_birth_year_changed)

        # Row 1: Workers
        ttk.Label(grid, text="Workers", style="Panel.TLabel").grid(row=1, column=0, sticky="w", padx=(0, 6), pady=3)
        self.workers_cb = ttk.Combobox(
            grid,
            textvariable=self.workers_var,
            values=["4", "6", "8", "10", "12"],
            state="readonly",
            width=12,
        )
        self.workers_cb.grid(row=1, column=1, sticky="w", padx=(0, 16), pady=3)
        self.workers_cb.bind("<<ComboboxSelected>>", self._on_param_changed)

        # Checkboxes
        checks = ttk.Frame(self.exp_box, style="Panel.TFrame")
        checks.pack(fill="x", pady=(6, 0))

        self.chk_recursive = ttk.Checkbutton(
            checks, text="Recursive", variable=self.recursive_var, command=self._on_param_changed
        )
        self.chk_recursive.grid(row=0, column=0, sticky="w", padx=(0, 16), pady=2)

        self.chk_self_contained = ttk.Checkbutton(
            checks, text="Self Contained", variable=self.self_contained_var, command=self._on_param_changed
        )
        self.chk_self_contained.grid(row=0, column=1, sticky="w", padx=(0, 16), pady=2)

        self.chk_volume = ttk.Checkbutton(
            checks, text="Check Volume", variable=self.check_volume_var, command=self._on_param_changed
        )
        self.chk_volume.grid(row=0, column=2, sticky="w", pady=2)

        self.chk_musicbrainz = ttk.Checkbutton(
            checks, text="MusicBrainz", variable=self.musicbrainz_var, command=self._on_param_changed
        )
        self.chk_musicbrainz.grid(row=1, column=0, sticky="w", padx=(0, 16), pady=2)

        self.chk_sha256 = ttk.Checkbutton(
            checks, text="SHA256", variable=self.sha256_var, command=self._on_param_changed
        )
        self.chk_sha256.grid(row=1, column=1, sticky="w", padx=(0, 16), pady=2)

        self.chk_debug = ttk.Checkbutton(
            checks, text="Debug", variable=self.debug_var, command=self._on_param_changed
        )
        self.chk_debug.grid(row=1, column=2, sticky="w", pady=2)

    def _on_theme_selected(self, _event: object = None) -> None:
        self._apply_theme(self.theme_var.get())
        self._on_param_changed()

    def _apply_theme(self, theme_name: str) -> None:
        pal = THEME_PALETTES.get(theme_name, THEME_PALETTES["Auto"])
        self.style.theme_use("clam")

        self.root.configure(bg=pal["bg"])
        self.style.configure("App.TFrame", background=pal["bg"])
        self.style.configure("Panel.TFrame", background=pal["panel"])
        self.style.configure("Card.TLabelframe", background=pal["panel"], bordercolor=pal["border"])
        self.style.configure(
            "Card.TLabelframe.Label",
            background=pal["panel"],
            foreground=pal["accent"],
            font=("Segoe UI", 9, "bold"),
        )
        self.style.configure(
            "ExpLabel.TLabel",
            background=pal["panel"],
            foreground=pal["accent"],
            font=("Segoe UI", 9, "bold", "underline"),
        )
        self.style.configure("Title.TLabel", background=pal["bg"], foreground=pal["fg"])
        self.style.configure("Muted.TLabel", background=pal["bg"], foreground=pal["muted"])
        self.style.configure("Status.TLabel", background=pal["bg"], foreground=pal["muted"])
        self.style.configure("Danger.TLabel", background=pal["bg"], foreground=pal["danger"])
        self.style.configure("Panel.TLabel", background=pal["panel"], foreground=pal["fg"])
        self.style.configure("TCheckbutton", background=pal["panel"], foreground=pal["fg"])
        self.style.configure("TRadiobutton", background=pal["panel"], foreground=pal["fg"])
        self.style.configure("TEntry", fieldbackground=pal["input_bg"], foreground=pal["fg"])
        self.style.map("TCheckbutton", foreground=[("disabled", pal["muted"])])

    def _set_widget_tree_state(self, container: tk.Misc, state: str) -> None:
        for child in container.winfo_children():
            if isinstance(child, (ttk.Frame, ttk.LabelFrame)):
                self._set_widget_tree_state(child, state)
            else:
                try:
                    child.configure(state=state)
                except tk.TclError:
                    pass

    def _apply_helper_availability(self) -> None:
        if not self.helper_exists:
            for box in (self.folder_box, self.mode_box, self.exp_box):
                self._set_widget_tree_state(box, "disabled")
            self.exp_label.configure(state="disabled", cursor="")
            return

        if not self.has_ffprobe:
            self.recursive_var.set(False)
            self.self_contained_var.set(False)
            self.chk_recursive.configure(state="disabled")
            self.chk_self_contained.configure(state="disabled")

        if not self.has_ffmpeg:
            self.check_volume_var.set(False)
            self.chk_volume.configure(state="disabled")

    def browse_folder(self) -> None:
        current = self.folder_combo.get().strip()
        initial = current if current and os.path.isdir(current) else DEFAULT_TARGET_FOLDER
        if not os.path.isdir(initial):
            initial = self.app_dir
        selected = filedialog.askdirectory(initialdir=initial, title="Select Target Folder")
        if selected:
            abs_selected = os.path.abspath(selected)
            self.folder_var.set(abs_selected)
            self.folder_combo.set(abs_selected)
            self._persist_state(shift_folder=abs_selected)
            self.status_var.set("Folder updated. Choose Dashboard or Sync and click Run.")

    def _build_ps1_args(self, target_folder: str, out_path: str = ".\\output") -> list[str]:
        args: list[str] = [
            "-Path",
            target_folder,
            "-OutPath",
            out_path,
        ]

        if self.has_ffprobe and self.recursive_var.get():
            args.append("-Recursive")
        if self.has_ffprobe and self.self_contained_var.get():
            args.append("-SelfContained")

        args.extend(["-Mode", self.mode_var.get()])
        args.extend(["-Theme", self.theme_var.get()])
        args.extend(["-Workers", self.workers_var.get()])

        if self.musicbrainz_var.get():
            args.append("-MusicBrainz")
        if self.sha256_var.get():
            args.append("-Sha256")
        if self.debug_var.get():
            args.append("-ConsoleLog")
        if self.has_ffmpeg and self.check_volume_var.get():
            args.append("-audiocheck")

        args.append("-open")
        return args

    def _build_ps1_command_string(self) -> str:
        target_folder = self.folder_combo.get().strip() or DEFAULT_TARGET_FOLDER
        formatted_args = [_format_ps_arg(a) for a in self._build_ps1_args(target_folder, ".\\output")]
        return " ".join([f".\\{PS1_SCRIPT_NAME}", *formatted_args])

    def _copy_experimental_command(self, _event: object = None) -> None:
        if not self.helper_exists:
            return
        cmd_str = self._build_ps1_command_string()
        self.root.clipboard_clear()
        self.root.clipboard_append(cmd_str)
        self.root.update()
        self.status_var.set("Copied chrono-pulse.ps1 command to clipboard.")

    def run_launcher(self) -> None:
        if not os.path.isfile(self.helper_path):
            messagebox.showerror("Helper Not Found", "requires chrono-pulse-helper.exe in the same folder")
            return

        raw_folder = self.folder_combo.get().strip()
        target_folder = os.path.abspath(raw_folder) if raw_folder else ""
        if not target_folder or not os.path.isdir(target_folder):
            messagebox.showwarning("Invalid Folder", "Please select an existing target folder before running.")
            return

        ps1_path = os.path.join(self.app_dir, PS1_SCRIPT_NAME)
        if not os.path.isfile(ps1_path):
            messagebox.showerror("Script Not Found", f"{PS1_SCRIPT_NAME} not found in the same folder.")
            return

        ps_exe = resolve_powershell_exe()
        if not ps_exe:
            messagebox.showerror("PowerShell Not Found", "Could not locate powershell.exe or pwsh.")
            return

        self.folder_var.set(target_folder)
        self.folder_combo.set(target_folder)
        self._persist_state(shift_folder=target_folder)
        self.root.update_idletasks()

        ps_args = self._build_ps1_args(target_folder, ".\\output")
        cmd = [
            ps_exe,
            "-NoExit",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            ps1_path,
            *ps_args,
        ]

        try:
            subprocess.Popen(cmd, cwd=self.app_dir)
            self.status_var.set(f"Started {self.mode_var.get()} mode.")
            self.root.after(300, self.root.destroy)
        except OSError as exc:
            messagebox.showerror("Launch Error", f"Failed to start PowerShell:\n{exc}")


def main() -> None:
    root = tk.Tk()
    PulseLauncher(root)
    root.mainloop()


if __name__ == "__main__":
    main()
