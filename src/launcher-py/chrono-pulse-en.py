"""
Chrono-Pulse (C-PULSE) - Simple Python Launcher
Version: 1.02.18.0
License: MIT License

Lightweight Tkinter launcher inspired by the simple workflow:
- Accepts an optional target folder via CLI argument or folder picker
- Lets users choose between Dashboard and Sync modes
- Launches the PowerShell orchestrator (chrono-pulse_*.ps1) directly without a local HTTP server
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

APP_VERSION = "1.02.63.0"
PREFERRED_PS1_NAME = "chrono-pulse.ps1"
DEFAULT_ICON_NAME = "cpulse.ico"


def resolve_initial_folder() -> str:
    """Use the CLI argument if it points to an existing directory; otherwise use cwd."""
    if len(sys.argv) > 1 and sys.argv[1].strip():
        candidate = os.path.abspath(sys.argv[1].strip())
        if os.path.isdir(candidate):
            return candidate
    return os.path.abspath(os.getcwd())


def _version_tuple(filename: str) -> tuple[int, ...]:
    """Extract numeric version segments from filenames like chrono-pulse_1.02.14.0.ps1."""
    match = re.search(r"(\d+(?:[._-]\d+)+)", filename)
    if not match:
        return (0,)
    parts = re.split(r"[._-]", match.group(1))
    nums: list[int] = []
    for p in parts:
        try:
            nums.append(int(p))
        except ValueError:
            pass
    return tuple(nums) if nums else (0,)


def find_ps1_script(base_dir: str) -> str | None:
    """Locate chrono-pulse.ps1 or the latest matching chrono-pulse_*.ps1."""
    search_dirs = [
        base_dir,
        os.path.join(base_dir, "src"),
        os.path.join(base_dir, "src", "orchestrator-ps"),
        os.path.dirname(base_dir),
        os.path.join(os.path.dirname(base_dir), "src"),
        os.path.join(os.path.dirname(base_dir), "src", "orchestrator-ps"),
    ]

    seen: set[str] = set()
    unique_dirs: list[str] = []
    for d in search_dirs:
        norm = os.path.abspath(d)
        if norm not in seen and os.path.isdir(norm):
            seen.add(norm)
            unique_dirs.append(norm)

    for d in unique_dirs:
        preferred = os.path.join(d, PREFERRED_PS1_NAME)
        if os.path.isfile(preferred):
            return preferred

    candidates: list[str] = []
    for d in unique_dirs:
        for name in os.listdir(d):
            if name.startswith("chrono-pulse_") and name.endswith(".ps1"):
                candidates.append(os.path.join(d, name))

    if not candidates:
        return None

    candidates.sort(key=lambda p: (_version_tuple(os.path.basename(p)), os.path.basename(p)), reverse=True)
    return candidates[0]


def resolve_powershell_exe() -> str | None:
    """Prefer PowerShell 7 (pwsh) when available, falling back to Windows PowerShell 5.1."""
    for exe in ("pwsh.exe", "pwsh"):
        for path_dir in os.environ.get("PATH", "").split(os.pathsep):
            if not path_dir:
                continue
            full = os.path.join(path_dir, exe)
            if os.path.isfile(full):
                return full

    windir = os.environ.get("WINDIR", r"C:\Windows")
    win_ps = os.path.join(windir, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
    if os.path.isfile(win_ps):
        return win_ps

    return None


def _apply_window_icon(root: tk.Tk, filename: str = DEFAULT_ICON_NAME) -> None:
    """Apply .ico to the Tkinter window title bar / taskbar if found."""
    search_dirs: list[str] = []
    meipass = getattr(sys, "_MEIPASS", None)
    if meipass:
        search_dirs.append(str(meipass))
    if getattr(sys, "frozen", False):
        exe_dir = os.path.dirname(os.path.abspath(sys.argv[0]))
        search_dirs.append(exe_dir)
        search_dirs.append(os.path.join(exe_dir, "assets"))
        search_dirs.append(os.path.join(os.path.dirname(exe_dir), "assets"))
    script_dir = os.path.dirname(os.path.abspath(__file__))
    search_dirs.append(script_dir)
    search_dirs.append(os.path.join(script_dir, "assets"))
    search_dirs.append(os.path.join(os.path.dirname(script_dir), "assets"))
    search_dirs.append(os.path.abspath(os.getcwd()))
    search_dirs.append(os.path.join(os.path.abspath(os.getcwd()), "assets"))

    seen: set[str] = set()
    for base in search_dirs:
        norm = os.path.abspath(base)
        if norm in seen:
            continue
        seen.add(norm)
        ico_path = os.path.join(norm, filename)
        if os.path.isfile(ico_path):
            try:
                root.iconbitmap(ico_path)
                return
            except tk.TclError:
                pass


class PulseSimpleLauncher:
    def __init__(self, root: tk.Tk) -> None:
        self.root = root
        self.root.title(f"C-PULSE Simple Launcher (v{APP_VERSION})")
        self.root.resizable(False, False)
        _apply_window_icon(self.root, DEFAULT_ICON_NAME)

        self.folder_var = tk.StringVar(value=resolve_initial_folder())
        self.mode_var = tk.StringVar(value="Dashboard")
        self.status_var = tk.StringVar(value="Ready — pick a folder and mode to start.")

        self._build_ui()

    def _build_ui(self) -> None:
        outer = ttk.Frame(self.root, padding=16)
        outer.pack(fill="both", expand=True)

        ttk.Label(
            outer,
            text="C-PULSE Quick Start",
            font=("Segoe UI", 13, "bold"),
        ).pack(anchor="w")

        ttk.Label(
            outer,
            text="Simple launcher for freshmen: choose a target folder, then pick Dashboard or Sync.",
            foreground="#4b5563",
        ).pack(anchor="w", pady=(2, 12))

        # 1. Target folder
        folder_box = ttk.LabelFrame(outer, text="1. Target Folder", padding=10)
        folder_box.pack(fill="x")

        entry = ttk.Entry(folder_box, textvariable=self.folder_var, width=48)
        entry.pack(side="left", fill="x", expand=True, padx=(0, 8))

        ttk.Button(folder_box, text="Browse...", command=self.browse_folder).pack(side="left")

        # 2. Mode selection (Dashboard vs Sync)
        mode_box = ttk.LabelFrame(outer, text="2. Choose Mode", padding=10)
        mode_box.pack(fill="x", pady=(10, 0))

        ttk.Radiobutton(
            mode_box,
            text="Dashboard  — Check files, audit status, and open the visual report",
            variable=self.mode_var,
            value="Dashboard",
        ).pack(anchor="w", pady=(0, 4))

        ttk.Radiobutton(
            mode_box,
            text="Sync       — Run timestamp sync workflow and generate outputs",
            variable=self.mode_var,
            value="Sync",
        ).pack(anchor="w")

        # Action & status
        action_row = ttk.Frame(outer)
        action_row.pack(fill="x", pady=(14, 0))

        ttk.Label(
            action_row,
            textvariable=self.status_var,
            foreground="#374151",
        ).pack(side="left", fill="x", expand=True)

        ttk.Button(
            action_row,
            text="Run",
            command=self.run_launcher,
            width=12,
        ).pack(side="right")

    def browse_folder(self) -> None:
        current = self.folder_var.get().strip()
        initial = current if current and os.path.isdir(current) else os.getcwd()
        selected = filedialog.askdirectory(initialdir=initial, title="Select Target Folder")
        if selected:
            self.folder_var.set(os.path.abspath(selected))
            self.status_var.set("Folder updated. Choose Dashboard or Sync and click Run.")

    def run_launcher(self) -> None:
        target_folder = self.folder_var.get().strip()
        if not target_folder or not os.path.isdir(target_folder):
            messagebox.showwarning(
                "Invalid Folder",
                "Please select an existing target folder before running.",
            )
            return

        script_dir = os.path.dirname(os.path.abspath(sys.argv[0]))
        ps1_path = find_ps1_script(script_dir)
        if not ps1_path:
            messagebox.showerror(
                "PowerShell Script Not Found",
                "Could not find chrono-pulse_*.ps1 in the script folder or repository.",
            )
            return

        ps_exe = resolve_powershell_exe()
        if not ps_exe:
            messagebox.showerror(
                "PowerShell Not Found",
                "Could not locate powershell.exe or pwsh on this system.",
            )
            return

        mode = self.mode_var.get()
        cmd = [
            ps_exe,
            "-NoExit",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            ps1_path,
            "-Path",
            target_folder,
            "-OutPath",
            target_folder,
            "-Mode",
            mode,
            "-Open",
            "-MusicBrainz",
        ]

        try:
            subprocess.Popen(cmd, cwd=os.path.dirname(ps1_path))
            self.status_var.set(f"Started {mode} mode for: {target_folder}")
            self.root.after(400, self.root.destroy)
        except OSError as exc:
            messagebox.showerror("Launch Error", f"Failed to start PowerShell:\n{exc}")


def main() -> None:
    root = tk.Tk()
    PulseSimpleLauncher(root)
    root.mainloop()


if __name__ == "__main__":
    main()
