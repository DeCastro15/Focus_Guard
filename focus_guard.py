import base64
import ctypes
import hashlib
import json
import os
import secrets
import subprocess
import sys
import threading
import time
import urllib.parse
from datetime import datetime
from pathlib import Path
from queue import Queue, Empty
import tkinter as tk
from tkinter import END, BOTH, LEFT, RIGHT, X, Y, Tk, StringVar, BooleanVar
from tkinter import messagebox, simpledialog
from tkinter import ttk


APP_NAME = "Focus Guard"
CONFIG_PATH = Path(__file__).with_name("focus_guard_config.json")
HOSTS_BEGIN = "# BEGIN FOCUS_GUARD"
HOSTS_END = "# END FOCUS_GUARD"
LOOP_INTERVAL = 1.0
APP_MODE_FOCUS = "focus"
APP_MODE_ALWAYS = "always"
MODE_LABELS = {
    APP_MODE_FOCUS: "So no foco",
    APP_MODE_ALWAYS: "Sempre bloqueado",
}
LABEL_TO_MODE = {label: mode for mode, label in MODE_LABELS.items()}
DAY_LABELS = ["Seg", "Ter", "Qua", "Qui", "Sex", "Sab", "Dom"]


def is_windows():
    return os.name == "nt"


def is_admin():
    if not is_windows():
        return False
    try:
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        return False


def windows_hosts_path():
    system_root = os.environ.get("SystemRoot", r"C:\Windows")
    return Path(system_root) / "System32" / "drivers" / "etc" / "hosts"


def restart_as_admin():
    if not is_windows():
        return False
    executable = sys.executable
    params = subprocess.list2cmdline([str(Path(__file__).resolve())])
    result = ctypes.windll.shell32.ShellExecuteW(None, "runas", executable, params, None, 1)
    return result > 32


def normalize_domain(value):
    value = value.strip().lower()
    if not value:
        return None
    if "://" in value:
        parsed = urllib.parse.urlparse(value)
        value = parsed.hostname or ""
    else:
        value = value.split("/")[0].split("?")[0].split("#")[0]
        if ":" in value:
            value = value.split(":")[0]
    value = value.strip().strip(".")
    if value.startswith("*."):
        value = value[2:]
    if not value or any(ch.isspace() for ch in value):
        return None
    return value


def expanded_domains(domains):
    result = set()
    for raw_domain in domains:
        domain = normalize_domain(raw_domain)
        if not domain:
            continue
        result.add(domain)
        if domain.startswith("www."):
            result.add(domain[4:])
        else:
            result.add(f"www.{domain}")
    return sorted(result)


def normalize_app_name(value):
    value = value.strip().strip('"').strip("'")
    if not value:
        return None
    value = value.replace("/", "\\")
    name = value.split("\\")[-1].lower()
    if not name:
        return None
    if "." not in name:
        name = f"{name}.exe"
    return name


def normalize_day_indexes(values):
    days = set()
    for value in values or []:
        try:
            day = int(value)
        except (TypeError, ValueError):
            continue
        if 0 <= day <= 6:
            days.add(day)
    return sorted(days)


def normalize_dates(values):
    dates = set()
    for value in values or []:
        text = str(value).strip()
        if not text:
            continue
        for fmt in ("%Y-%m-%d", "%d/%m/%Y"):
            try:
                dates.add(datetime.strptime(text, fmt).date().isoformat())
                break
            except ValueError:
                continue
    return sorted(dates)


def split_dates_text(value):
    pieces = str(value or "").replace(";", ",").split(",")
    return [piece.strip() for piece in pieces if piece.strip()]


def normalize_app_rule(value):
    if isinstance(value, str):
        name = normalize_app_name(value)
        if not name:
            return None
        return {"name": name, "mode": APP_MODE_FOCUS, "allowed_days": [], "allowed_dates": []}

    if not isinstance(value, dict):
        return None

    raw_name = value.get("name") or value.get("app") or value.get("process") or ""
    name = normalize_app_name(str(raw_name))
    if not name:
        return None

    mode = value.get("mode", APP_MODE_FOCUS)
    if mode not in MODE_LABELS:
        mode = APP_MODE_FOCUS

    return {
        "name": name,
        "mode": mode,
        "allowed_days": normalize_day_indexes(value.get("allowed_days", [])),
        "allowed_dates": normalize_dates(value.get("allowed_dates", [])),
    }


def normalize_app_rules(values):
    rules = {}
    for value in values or []:
        rule = normalize_app_rule(value)
        if rule:
            rules[rule["name"]] = rule
    return sorted(rules.values(), key=lambda item: item["name"])


def normalize_site_rule(value):
    """Normalize a site entry (string or dict) to the canonical object form."""
    if isinstance(value, str):
        name = normalize_domain(value)
        if not name:
            return None
        return {"name": name, "mode": APP_MODE_FOCUS, "allowed_days": [], "allowed_dates": []}
    if not isinstance(value, dict):
        return None
    raw_name = value.get("name") or value.get("site") or value.get("domain") or ""
    name = normalize_domain(str(raw_name))
    if not name:
        return None
    mode = value.get("mode", APP_MODE_FOCUS)
    if mode not in MODE_LABELS:
        mode = APP_MODE_FOCUS
    return {
        "name": name,
        "mode": mode,
        "allowed_days": normalize_day_indexes(value.get("allowed_days", [])),
        "allowed_dates": normalize_dates(value.get("allowed_dates", [])),
    }


def normalize_site_rules(values):
    """Normalize a list of site entries, deduplicating by name."""
    rules = {}
    for value in values or []:
        rule = normalize_site_rule(value)
        if rule:
            rules[rule["name"]] = rule
    return sorted(rules.values(), key=lambda item: item["name"])


# ---------------------------------------------------------------------------
# Password helpers (PBKDF2-HMAC-SHA256, compatible with FocusGuard.ps1 on PS7+)
# ---------------------------------------------------------------------------
_PBKDF2_ITERATIONS = 260_000


def _hash_password(password: str, salt_b64: str) -> str:
    salt = base64.b64decode(salt_b64)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, _PBKDF2_ITERATIONS)
    return base64.b64encode(dk).decode()


def verify_or_create_password(config: dict, parent) -> bool:
    """Prompt for password, creating it if not yet set. Returns True on success."""
    pwd = config.setdefault("password", {"salt": "", "hash": ""})
    stored_hash = pwd.get("hash", "")

    if not stored_hash:
        pw1 = simpledialog.askstring(
            "Criar senha do app",
            "Crie uma senha para proteger regras permanentes:",
            parent=parent,
            show="*",
        )
        if not pw1:
            return False
        pw2 = simpledialog.askstring(
            "Confirmar senha",
            "Confirme a senha:",
            parent=parent,
            show="*",
        )
        if pw1 != pw2:
            messagebox.showerror("Erro", "As senhas não conferem.", parent=parent)
            return False
        salt_bytes = secrets.token_bytes(16)
        salt_b64 = base64.b64encode(salt_bytes).decode()
        pwd["salt"] = salt_b64
        pwd["hash"] = _hash_password(pw1, salt_b64)
        return True

    pw = simpledialog.askstring(
        "Senha do app",
        "Digite a senha para alterar regras permanentes:",
        parent=parent,
        show="*",
    )
    if not pw:
        return False
    if _hash_password(pw, pwd["salt"]) != stored_hash:
        messagebox.showerror("Senha incorreta", "Senha incorreta.", parent=parent)
        return False
    return True


def day_text(days):
    days = normalize_day_indexes(days)
    if not days:
        return "Nenhum"
    if len(days) == 7:
        return "Todos"
    return ", ".join(DAY_LABELS[day] for day in days)


def date_text(dates):
    dates = normalize_dates(dates)
    return ", ".join(dates) if dates else "Nenhuma"


def app_rule_blocks_now(rule, focus_active, now=None):
    mode = rule.get("mode", APP_MODE_FOCUS)
    if mode == APP_MODE_ALWAYS:
        allowed_days = normalize_day_indexes(rule.get("allowed_days", []))
        allowed_dates = set(normalize_dates(rule.get("allowed_dates", [])))
        current = now or datetime.now()
        if current.date().isoformat() in allowed_dates:
            return False
        return current.weekday() not in allowed_days
    return bool(focus_active)


def format_seconds(seconds):
    seconds = int(max(0, seconds))
    hours, remainder = divmod(seconds, 3600)
    minutes, seconds = divmod(remainder, 60)
    if hours:
        return f"{hours:d}:{minutes:02d}:{seconds:02d}"
    return f"{minutes:02d}:{seconds:02d}"


def load_config():
    default_config = {
        "sites": [],
        "apps": [],
        "usage": {"apps": {}, "windows": {}},
        "session_minutes": 25,
    }
    if not CONFIG_PATH.exists():
        return default_config
    try:
        with CONFIG_PATH.open("r", encoding="utf-8") as file:
            data = json.load(file)
    except (OSError, json.JSONDecodeError):
        return default_config

    data.setdefault("sites", [])
    data["sites"] = normalize_site_rules(data["sites"])
    data.setdefault("apps", [])
    data["apps"] = normalize_app_rules(data["apps"])
    data.setdefault("usage", {})
    data["usage"].setdefault("apps", {})
    data["usage"].setdefault("windows", {})
    data.setdefault("session_minutes", 25)
    return data


def save_config(config):
    temp_path = CONFIG_PATH.with_suffix(".tmp")
    with temp_path.open("w", encoding="utf-8") as file:
        json.dump(config, file, indent=2, ensure_ascii=False)
    temp_path.replace(CONFIG_PATH)


def strip_focus_guard_hosts_block(hosts_text):
    lines = hosts_text.splitlines()
    cleaned = []
    inside_block = False
    for line in lines:
        if line.strip() == HOSTS_BEGIN:
            inside_block = True
            continue
        if line.strip() == HOSTS_END:
            inside_block = False
            continue
        if not inside_block:
            cleaned.append(line)
    return "\n".join(cleaned).rstrip() + "\n"


def apply_site_blocks(domains):
    if not is_admin():
        raise PermissionError("O bloqueio de sites precisa de administrador.")
    hosts_path = windows_hosts_path()
    hosts_text = hosts_path.read_text(encoding="utf-8", errors="ignore")
    clean_text = strip_focus_guard_hosts_block(hosts_text)
    blocked_domains = expanded_domains(domains)
    block = ""
    if blocked_domains:
        entries = "\n".join(f"0.0.0.0 {domain}" for domain in blocked_domains)
        block = f"\n{HOSTS_BEGIN}\n{entries}\n{HOSTS_END}\n"
    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    backup_path = hosts_path.with_name(f"hosts.focus_guard_backup_{timestamp}")
    try:
        backup_path.write_text(hosts_text, encoding="utf-8")
    except OSError:
        pass
    # Keep only the 3 most recent backups to avoid accumulation
    try:
        old_backups = sorted(hosts_path.parent.glob("hosts.focus_guard_backup_*"))
        for stale in old_backups[:-3]:
            stale.unlink(missing_ok=True)
    except OSError:
        pass
    hosts_path.write_text(clean_text + block, encoding="utf-8")
    flush_dns()
    return len(blocked_domains)


def remove_site_blocks():
    if not is_admin():
        raise PermissionError("A remocao do bloqueio de sites precisa de administrador.")
    hosts_path = windows_hosts_path()
    hosts_text = hosts_path.read_text(encoding="utf-8", errors="ignore")
    hosts_path.write_text(strip_focus_guard_hosts_block(hosts_text), encoding="utf-8")
    flush_dns()


def flush_dns():
    if not is_windows():
        return
    creation_flags = subprocess.CREATE_NO_WINDOW
    try:
        subprocess.run(
            ["ipconfig", "/flushdns"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
            creationflags=creation_flags,
        )
    except OSError:
        pass


if is_windows():
    from ctypes import wintypes

    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    user32 = ctypes.WinDLL("user32", use_last_error=True)
    ULONG_PTR = ctypes.c_ulonglong if ctypes.sizeof(ctypes.c_void_p) == 8 else ctypes.c_ulong

    class PROCESSENTRY32W(ctypes.Structure):
        _fields_ = [
            ("dwSize", wintypes.DWORD),
            ("cntUsage", wintypes.DWORD),
            ("th32ProcessID", wintypes.DWORD),
            ("th32DefaultHeapID", ULONG_PTR),
            ("th32ModuleID", wintypes.DWORD),
            ("cntThreads", wintypes.DWORD),
            ("th32ParentProcessID", wintypes.DWORD),
            ("pcPriClassBase", wintypes.LONG),
            ("dwFlags", wintypes.DWORD),
            ("szExeFile", wintypes.WCHAR * 260),
        ]

    TH32CS_SNAPPROCESS = 0x00000002
    PROCESS_TERMINATE = 0x0001
    PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
    INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value

    kernel32.CreateToolhelp32Snapshot.argtypes = [wintypes.DWORD, wintypes.DWORD]
    kernel32.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
    kernel32.Process32FirstW.argtypes = [wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32W)]
    kernel32.Process32FirstW.restype = wintypes.BOOL
    kernel32.Process32NextW.argtypes = [wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32W)]
    kernel32.Process32NextW.restype = wintypes.BOOL
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel32.CloseHandle.restype = wintypes.BOOL
    kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel32.OpenProcess.restype = wintypes.HANDLE
    kernel32.TerminateProcess.argtypes = [wintypes.HANDLE, wintypes.UINT]
    kernel32.TerminateProcess.restype = wintypes.BOOL
    kernel32.QueryFullProcessImageNameW.argtypes = [
        wintypes.HANDLE,
        wintypes.DWORD,
        wintypes.LPWSTR,
        ctypes.POINTER(wintypes.DWORD),
    ]
    kernel32.QueryFullProcessImageNameW.restype = wintypes.BOOL
    user32.GetForegroundWindow.argtypes = []
    user32.GetForegroundWindow.restype = wintypes.HWND
    user32.GetWindowTextLengthW.argtypes = [wintypes.HWND]
    user32.GetWindowTextLengthW.restype = ctypes.c_int
    user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
    user32.GetWindowTextW.restype = ctypes.c_int
    user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
    user32.GetWindowThreadProcessId.restype = wintypes.DWORD


def iter_windows_processes():
    if not is_windows():
        return
    snapshot = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
    if snapshot == INVALID_HANDLE_VALUE:
        return
    entry = PROCESSENTRY32W()
    entry.dwSize = ctypes.sizeof(PROCESSENTRY32W)
    try:
        has_process = kernel32.Process32FirstW(snapshot, ctypes.byref(entry))
        while has_process:
            yield int(entry.th32ProcessID), entry.szExeFile.lower()
            has_process = kernel32.Process32NextW(snapshot, ctypes.byref(entry))
    finally:
        kernel32.CloseHandle(snapshot)


def terminate_process(pid):
    if not is_windows():
        return False
    handle = kernel32.OpenProcess(PROCESS_TERMINATE, False, int(pid))
    if not handle:
        return False
    try:
        return bool(kernel32.TerminateProcess(handle, 1))
    finally:
        kernel32.CloseHandle(handle)


def get_process_path(pid):
    if not is_windows():
        return ""
    handle = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, int(pid))
    if not handle:
        return ""
    try:
        size = wintypes.DWORD(32768)
        buffer = ctypes.create_unicode_buffer(size.value)
        if kernel32.QueryFullProcessImageNameW(handle, 0, buffer, ctypes.byref(size)):
            return buffer.value
    finally:
        kernel32.CloseHandle(handle)
    return ""


def get_foreground_info():
    if not is_windows():
        return None
    hwnd = user32.GetForegroundWindow()
    if not hwnd:
        return None
    title_length = user32.GetWindowTextLengthW(hwnd)
    title_buffer = ctypes.create_unicode_buffer(title_length + 1)
    user32.GetWindowTextW(hwnd, title_buffer, title_length + 1)
    pid = wintypes.DWORD()
    user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
    process_path = get_process_path(pid.value)
    exe_name = Path(process_path).name.lower() if process_path else f"pid:{pid.value}"
    title = title_buffer.value.strip()
    return {"pid": int(pid.value), "exe": exe_name, "path": process_path, "title": title}


class FocusGuardApp:
    def __init__(self, root):
        self.root = root
        self.root.title(APP_NAME)
        self.root.geometry("920x640")
        self.root.minsize(840, 560)

        self.palette = {
            "ink": "#20252b",
            "surface": "#f7faf6",
            "panel": "#ffffff",
            "line": "#dce5df",
            "muted": "#64706d",
            "teal": "#2f8f83",
            "teal_dark": "#217266",
            "mint": "#97d9c7",
            "leaf": "#8fc34a",
            "amber": "#f2b84b",
            "coral": "#df6a5a",
        }
        self.root.configure(bg=self.palette["surface"])

        self.config = load_config()
        self.config_lock = threading.Lock()
        self.stop_event = threading.Event()
        self.focus_active = False
        self.focus_end_time = None
        self.last_status = StringVar(value="")
        self.session_minutes = StringVar(value=str(self.config.get("session_minutes", 25)))
        self.admin_text = StringVar(value="Admin: sim" if is_admin() else "Admin: nao")
        self.focus_text = StringVar(value="Foco: desligado")
        self.track_windows = BooleanVar(value=True)
        self.track_windows_enabled = True
        self.app_mode = StringVar(value=MODE_LABELS[APP_MODE_FOCUS])
        self.app_dates = StringVar(value="")
        self.day_vars = [BooleanVar(value=False) for _index in range(7)]
        self.day_widgets = []
        self.status_queue = Queue()
        self.main_ready = False
        self.monitor_thread = None

        self._last_usage_key = None
        self._last_window_key = None
        self._last_sample_time = time.monotonic()
        self._last_save_time = time.monotonic()
        self._splash_step = 0
        self._usage_dirty = False   # flag: usage treeview needs refresh
        self._kill_tick = 0         # counter: only scan processes every N ticks

        self.configure_styles()
        self.build_splash()
        self.animate_splash()
        self.root.after(1500, self.show_main_app)
        self.root.protocol("WM_DELETE_WINDOW", self.on_close)

    def configure_styles(self):
        colors = self.palette
        style = ttk.Style()
        if "clam" in style.theme_names():
            style.theme_use("clam")
        style.configure(".", font=("Segoe UI", 10))
        style.configure("TFrame", background=colors["surface"])
        style.configure("App.TFrame", background=colors["surface"])
        style.configure("Panel.TFrame", background=colors["panel"])
        style.configure("Header.TFrame", background=colors["panel"])
        style.configure("TLabel", background=colors["surface"], foreground=colors["ink"])
        style.configure("Panel.TLabel", background=colors["panel"], foreground=colors["ink"])
        style.configure("Header.TLabel", background=colors["panel"], foreground=colors["ink"], font=("Segoe UI", 18, "bold"))
        style.configure("Subtle.TLabel", background=colors["surface"], foreground=colors["muted"])
        style.configure("PanelSubtle.TLabel", background=colors["panel"], foreground=colors["muted"])
        style.configure("TButton", padding=(12, 7), background=colors["panel"], foreground=colors["ink"], bordercolor=colors["line"])
        style.configure("Primary.TButton", background=colors["teal"], foreground="#ffffff", bordercolor=colors["teal"])
        style.map("Primary.TButton", background=[("active", colors["teal_dark"]), ("pressed", colors["teal_dark"])])
        style.configure("Danger.TButton", background=colors["coral"], foreground="#ffffff", bordercolor=colors["coral"])
        style.map("Danger.TButton", background=[("active", "#c4574b"), ("pressed", "#c4574b")])
        style.configure("TEntry", fieldbackground="#ffffff", bordercolor=colors["line"], lightcolor=colors["line"], darkcolor=colors["line"])
        style.configure("TSpinbox", fieldbackground="#ffffff", bordercolor=colors["line"])
        style.configure("TCombobox", fieldbackground="#ffffff", bordercolor=colors["line"])
        style.configure("TCheckbutton", background=colors["panel"], foreground=colors["ink"])
        style.configure("TNotebook", background=colors["surface"], borderwidth=0)
        style.configure("TNotebook.Tab", padding=(16, 8), background="#e9f1ed", foreground=colors["ink"])
        style.map("TNotebook.Tab", background=[("selected", colors["panel"])], foreground=[("selected", colors["teal_dark"])])
        style.configure("Treeview", rowheight=28, fieldbackground=colors["panel"], background=colors["panel"], foreground=colors["ink"], bordercolor=colors["line"])
        style.configure("Treeview.Heading", background="#e9f1ed", foreground=colors["ink"], font=("Segoe UI", 10, "bold"))
        style.map("Treeview", background=[("selected", colors["mint"])], foreground=[("selected", colors["ink"])])
        self.style = style

    def build_splash(self):
        colors = self.palette
        self.splash_frame = tk.Frame(self.root, bg=colors["ink"])
        self.splash_frame.pack(fill=BOTH, expand=True)
        self.splash_canvas = tk.Canvas(self.splash_frame, bg=colors["ink"], highlightthickness=0, bd=0)
        self.splash_canvas.pack(fill=BOTH, expand=True)

    def animate_splash(self):
        if not hasattr(self, "splash_canvas") or not self.splash_canvas.winfo_exists():
            return
        self._splash_step += 1
        progress = min(1.0, self._splash_step / 26)
        ease = 1 - (1 - progress) ** 3
        canvas = self.splash_canvas
        colors = self.palette
        width = max(1, canvas.winfo_width())
        height = max(1, canvas.winfo_height())
        cx = width / 2
        cy = height / 2 - 34 + (1 - ease) * 24
        size = 58 + ease * 30
        canvas.delete("splash")
        canvas.create_oval(cx - 82, cy - 82, cx + 82, cy + 82, fill="#263139", outline="", tags="splash")
        self.draw_logo(canvas, cx, cy, size, "splash")
        canvas.create_text(
            cx,
            cy + size * 0.92,
            text=APP_NAME,
            fill="#f7faf6",
            font=("Segoe UI", int(18 + ease * 10), "bold"),
            tags="splash",
        )
        canvas.create_text(
            cx,
            cy + size * 1.35,
            text="Seu foco, com fronteiras melhores",
            fill=colors["mint"],
            font=("Segoe UI", 10),
            tags="splash",
        )
        bar_width = 190
        bar_y = cy + size * 1.7
        canvas.create_rectangle(cx - bar_width / 2, bar_y, cx + bar_width / 2, bar_y + 5, fill="#3a454d", outline="", tags="splash")
        canvas.create_rectangle(cx - bar_width / 2, bar_y, cx - bar_width / 2 + bar_width * progress, bar_y + 5, fill=colors["amber"], outline="", tags="splash")
        if progress < 1:
            self.root.after(34, self.animate_splash)

    def show_main_app(self):
        if self.main_ready:
            return
        if hasattr(self, "splash_frame") and self.splash_frame.winfo_exists():
            self.splash_frame.destroy()
        self.build_ui()
        self.refresh_lists()
        self.refresh_usage_views()
        self.main_ready = True
        self.monitor_thread = threading.Thread(target=self.monitor_loop, daemon=True)
        self.monitor_thread.start()
        self.root.after(1000, self.ui_tick)

    def build_ui(self):
        colors = self.palette
        self.shell = ttk.Frame(self.root, style="App.TFrame", padding=(18, 16, 18, 14))
        self.shell.pack(fill=BOTH, expand=True)

        header = ttk.Frame(self.shell, style="Header.TFrame", padding=(18, 14, 18, 14))
        header.pack(fill=X)

        brand = ttk.Frame(header, style="Header.TFrame")
        brand.pack(side=LEFT, fill=X, expand=True)
        logo = tk.Canvas(brand, width=58, height=58, bg=colors["panel"], highlightthickness=0, bd=0)
        logo.pack(side=LEFT)
        self.draw_logo(logo, 29, 29, 44, "logo")
        title_group = ttk.Frame(brand, style="Header.TFrame")
        title_group.pack(side=LEFT, padx=(12, 0))
        ttk.Label(title_group, text=APP_NAME, style="Header.TLabel").pack(anchor="w")
        ttk.Label(title_group, text="Bloqueios, foco e tempo de uso", style="PanelSubtle.TLabel").pack(anchor="w", pady=(2, 0))

        status_group = ttk.Frame(header, style="Header.TFrame")
        status_group.pack(side=RIGHT)
        tk.Label(
            status_group,
            textvariable=self.focus_text,
            bg=colors["mint"],
            fg=colors["ink"],
            font=("Segoe UI", 10, "bold"),
            padx=12,
            pady=6,
        ).pack(side=LEFT, padx=(0, 8))
        tk.Label(
            status_group,
            textvariable=self.admin_text,
            bg="#edf2ef",
            fg=colors["muted"],
            font=("Segoe UI", 10),
            padx=12,
            pady=6,
        ).pack(side=LEFT)

        controls = ttk.Frame(self.shell, style="App.TFrame", padding=(0, 14, 0, 12))
        controls.pack(fill=X)
        ttk.Button(controls, text="Iniciar foco", style="Primary.TButton", command=self.start_focus).pack(side=LEFT)
        ttk.Button(controls, text="Parar foco", style="Danger.TButton", command=self.stop_focus).pack(side=LEFT, padx=(8, 0))
        ttk.Label(controls, text="Minutos", style="Subtle.TLabel").pack(side=LEFT, padx=(18, 6))
        ttk.Spinbox(controls, from_=0, to=240, width=6, textvariable=self.session_minutes).pack(side=LEFT)
        ttk.Button(controls, text="Reabrir como admin", command=self.open_as_admin).pack(side=RIGHT)

        notebook = ttk.Notebook(self.shell)
        notebook.pack(fill=BOTH, expand=True)

        self.sites_tab = ttk.Frame(notebook, style="Panel.TFrame", padding=14)
        self.apps_tab = ttk.Frame(notebook, style="Panel.TFrame", padding=14)
        self.usage_tab = ttk.Frame(notebook, style="Panel.TFrame", padding=14)
        notebook.add(self.sites_tab, text="Sites")
        notebook.add(self.apps_tab, text="Apps")
        notebook.add(self.usage_tab, text="Tempo")

        self.build_sites_tab()
        self.build_apps_tab()
        self.build_usage_tab()

        footer = ttk.Frame(self.shell, style="App.TFrame", padding=(0, 10, 0, 0))
        footer.pack(fill=X)
        ttk.Label(footer, textvariable=self.last_status, style="Subtle.TLabel").pack(side=LEFT)

    def draw_logo(self, canvas, cx, cy, size, tag):
        colors = self.palette
        radius = size / 2
        line_width = max(2, int(size / 16))
        canvas.create_oval(cx - radius, cy - radius, cx + radius, cy + radius, fill=colors["teal"], outline="", tags=tag)
        canvas.create_oval(cx - radius * 0.68, cy - radius * 0.68, cx + radius * 0.68, cy + radius * 0.68, fill=colors["panel"], outline="", tags=tag)
        canvas.create_arc(
            cx - radius * 0.48,
            cy - radius * 0.48,
            cx + radius * 0.48,
            cy + radius * 0.48,
            start=40,
            extent=260,
            style="arc",
            outline=colors["teal_dark"],
            width=line_width,
            tags=tag,
        )
        canvas.create_line(cx, cy - radius * 0.48, cx, cy + radius * 0.08, fill=colors["leaf"], width=max(3, int(size / 12)), capstyle="round", tags=tag)
        canvas.create_oval(cx - radius * 0.13, cy + radius * 0.2, cx + radius * 0.13, cy + radius * 0.46, fill=colors["amber"], outline="", tags=tag)

    def build_sites_tab(self):
        top = ttk.Frame(self.sites_tab, style="Panel.TFrame")
        top.pack(fill=X)
        self.site_entry = ttk.Entry(top)
        self.site_entry.pack(side=LEFT, fill=X, expand=True)
        self.site_entry.bind("<Return>", lambda _event: self.add_site())
        ttk.Button(top, text="Adicionar", style="Primary.TButton", command=self.add_site).pack(side=LEFT, padx=(8, 0))
        ttk.Button(top, text="Remover", command=self.remove_selected_site).pack(side=LEFT, padx=(8, 0))

        list_frame = ttk.Frame(self.sites_tab, style="Panel.TFrame")
        list_frame.pack(fill=BOTH, expand=True, pady=(10, 10))
        self.site_list = tk_listbox(list_frame, self.palette)
        self.site_list.pack(side=LEFT, fill=BOTH, expand=True)
        site_scroll = ttk.Scrollbar(list_frame, orient="vertical", command=self.site_list.yview)
        site_scroll.pack(side=RIGHT, fill=Y)
        self.site_list.configure(yscrollcommand=site_scroll.set)

        actions = ttk.Frame(self.sites_tab, style="Panel.TFrame")
        actions.pack(fill=X)
        ttk.Button(actions, text="Aplicar bloqueio", command=self.apply_sites_now).pack(side=LEFT)
        ttk.Button(actions, text="Remover bloqueio", command=self.remove_sites_now).pack(side=LEFT, padx=(8, 0))

    def build_apps_tab(self):
        top = ttk.Frame(self.apps_tab, style="Panel.TFrame")
        top.pack(fill=X)
        self.app_entry = ttk.Entry(top)
        self.app_entry.pack(side=LEFT, fill=X, expand=True)
        self.app_entry.bind("<Return>", lambda _event: self.add_app())
        self.app_mode_combo = ttk.Combobox(
            top,
            textvariable=self.app_mode,
            values=list(MODE_LABELS.values()),
            state="readonly",
            width=18,
        )
        self.app_mode_combo.pack(side=LEFT, padx=(8, 0))
        self.app_mode_combo.bind("<<ComboboxSelected>>", lambda _event: self.on_app_mode_changed())
        ttk.Button(top, text="Salvar regra", style="Primary.TButton", command=self.add_app).pack(side=LEFT, padx=(8, 0))
        ttk.Button(top, text="Remover", command=self.remove_selected_app).pack(side=LEFT, padx=(8, 0))

        days_frame = ttk.Frame(self.apps_tab, style="Panel.TFrame")
        days_frame.pack(fill=X, pady=(10, 0))
        ttk.Label(days_frame, text="Liberar em", style="PanelSubtle.TLabel").pack(side=LEFT, padx=(0, 8))
        self.day_widgets = []
        for index, label in enumerate(DAY_LABELS):
            check = ttk.Checkbutton(days_frame, text=label, variable=self.day_vars[index])
            check.pack(side=LEFT, padx=(0, 7))
            self.day_widgets.append(check)

        dates_frame = ttk.Frame(self.apps_tab, style="Panel.TFrame")
        dates_frame.pack(fill=X, pady=(8, 0))
        ttk.Label(dates_frame, text="Datas extras", style="PanelSubtle.TLabel").pack(side=LEFT, padx=(0, 8))
        self.app_dates_entry = ttk.Entry(dates_frame, textvariable=self.app_dates)
        self.app_dates_entry.pack(side=LEFT, fill=X, expand=True)
        ttk.Label(dates_frame, text="AAAA-MM-DD, separadas por virgula", style="PanelSubtle.TLabel").pack(side=LEFT, padx=(8, 0))

        list_frame = ttk.Frame(self.apps_tab, style="Panel.TFrame")
        list_frame.pack(fill=BOTH, expand=True, pady=(12, 0))
        self.app_tree = ttk.Treeview(list_frame, columns=("mode", "days", "dates"), show="tree headings", height=12)
        self.app_tree.heading("#0", text="App")
        self.app_tree.heading("mode", text="Regra")
        self.app_tree.heading("days", text="Dias liberados")
        self.app_tree.heading("dates", text="Datas extras")
        self.app_tree.column("#0", width=230, minwidth=150)
        self.app_tree.column("mode", width=150, minwidth=120)
        self.app_tree.column("days", width=190, minwidth=140)
        self.app_tree.column("dates", width=170, minwidth=130)
        self.app_tree.pack(side=LEFT, fill=BOTH, expand=True)
        self.app_tree.bind("<<TreeviewSelect>>", self.on_app_selected)
        app_scroll = ttk.Scrollbar(list_frame, orient="vertical", command=self.app_tree.yview)
        app_scroll.pack(side=RIGHT, fill=Y)
        self.app_tree.configure(yscrollcommand=app_scroll.set)
        self.on_app_mode_changed()

    def build_usage_tab(self):
        actions = ttk.Frame(self.usage_tab, style="Panel.TFrame")
        actions.pack(fill=X)
        ttk.Button(actions, text="Atualizar", command=self.refresh_usage_views).pack(side=LEFT)
        ttk.Button(actions, text="Zerar tempos", command=self.reset_usage).pack(side=LEFT, padx=(8, 0))
        ttk.Checkbutton(
            actions,
            text="Janelas ativas",
            variable=self.track_windows,
            command=self.update_tracking_options,
        ).pack(side=LEFT, padx=(16, 0))

        panes = ttk.PanedWindow(self.usage_tab, orient="horizontal")
        panes.pack(fill=BOTH, expand=True, pady=(10, 0))

        app_frame = ttk.Frame(panes, style="Panel.TFrame")
        window_frame = ttk.Frame(panes, style="Panel.TFrame")
        panes.add(app_frame, weight=1)
        panes.add(window_frame, weight=1)

        ttk.Label(app_frame, text="Aplicativos", style="Panel.TLabel").pack(anchor="w")
        self.app_usage_tree = self.create_usage_tree(app_frame)
        ttk.Label(window_frame, text="Janelas", style="Panel.TLabel").pack(anchor="w")
        self.window_usage_tree = self.create_usage_tree(window_frame)

    def create_usage_tree(self, parent):
        frame = ttk.Frame(parent, style="Panel.TFrame")
        frame.pack(fill=BOTH, expand=True, pady=(6, 0))
        tree = ttk.Treeview(frame, columns=("time",), show="tree headings", height=12)
        tree.heading("#0", text="Nome")
        tree.heading("time", text="Tempo")
        tree.column("#0", width=260, minwidth=160)
        tree.column("time", width=90, minwidth=80, anchor="e")
        tree.pack(side=LEFT, fill=BOTH, expand=True)
        scroll = ttk.Scrollbar(frame, orient="vertical", command=tree.yview)
        scroll.pack(side=RIGHT, fill=Y)
        tree.configure(yscrollcommand=scroll.set)
        return tree

    def set_status(self, message):
        self.last_status.set(message)

    def queue_status(self, message):
        self.status_queue.put(message)

    def update_tracking_options(self):
        self.track_windows_enabled = bool(self.track_windows.get())

    def on_app_mode_changed(self):
        mode = LABEL_TO_MODE.get(self.app_mode.get(), APP_MODE_FOCUS)
        state = ("!disabled",) if mode == APP_MODE_ALWAYS else ("disabled",)
        for widget in self.day_widgets:
            widget.state(state)
        if hasattr(self, "app_dates_entry"):
            self.app_dates_entry.state(state)

    def on_app_selected(self, _event=None):
        selection = self.app_tree.selection()
        if not selection:
            return
        app_name = self.app_tree.item(selection[0], "text")
        with self.config_lock:
            rule = next((item for item in self.config["apps"] if item["name"] == app_name), None)
        if not rule:
            return
        self.app_entry.delete(0, END)
        self.app_entry.insert(0, rule["name"])
        self.app_mode.set(MODE_LABELS.get(rule.get("mode"), MODE_LABELS[APP_MODE_FOCUS]))
        self.app_dates.set(", ".join(normalize_dates(rule.get("allowed_dates", []))))
        allowed_days = set(normalize_day_indexes(rule.get("allowed_days", [])))
        for index, var in enumerate(self.day_vars):
            var.set(index in allowed_days)
        self.on_app_mode_changed()

    def add_site(self):
        domain = normalize_domain(self.site_entry.get())
        if not domain:
            self.set_status("Site invalido.")
            return
        with self.config_lock:
            existing_names = [s["name"] for s in self.config["sites"]]
            if domain not in existing_names:
                new_rule = {
                    "name": domain,
                    "mode": APP_MODE_FOCUS,
                    "allowed_days": [],
                    "allowed_dates": [],
                }
                self.config["sites"].append(new_rule)
                self.config["sites"].sort(key=lambda s: s["name"])
                save_config(self.config)
        self.site_entry.delete(0, END)
        self.refresh_lists()
        self.set_status(f"Site adicionado: {domain}")

    def remove_selected_site(self):
        selection = list(self.site_list.curselection())
        if not selection:
            return
        selected_names = [self.site_list.get(index) for index in selection]
        with self.config_lock:
            self.config["sites"] = [
                site for site in self.config["sites"]
                if site["name"] not in selected_names
            ]
            save_config(self.config)
        self.refresh_lists()
        self.set_status("Site removido.")

    def add_app(self):
        app_name = normalize_app_name(self.app_entry.get())
        if not app_name:
            self.set_status("App invalido.")
            return
        mode = LABEL_TO_MODE.get(self.app_mode.get(), APP_MODE_FOCUS)
        # Password required when creating/editing an "always" rule, or replacing one
        with self.config_lock:
            old_rule = next((r for r in self.config["apps"] if r["name"] == app_name), None)
        needs_password = (mode == APP_MODE_ALWAYS) or (old_rule and old_rule.get("mode") == APP_MODE_ALWAYS)
        if needs_password:
            with self.config_lock:
                cfg_snapshot = self.config
            if not verify_or_create_password(cfg_snapshot, self.root):
                self.set_status("Alteracao protegida cancelada.")
                return
        allowed_days = [index for index, var in enumerate(self.day_vars) if var.get()] if mode == APP_MODE_ALWAYS else []
        allowed_dates = normalize_dates(split_dates_text(self.app_dates.get())) if mode == APP_MODE_ALWAYS else []
        rule = {"name": app_name, "mode": mode, "allowed_days": allowed_days, "allowed_dates": allowed_dates}
        with self.config_lock:
            rules = [item for item in self.config["apps"] if item["name"] != app_name]
            rules.append(rule)
            self.config["apps"] = sorted(rules, key=lambda item: item["name"])
            save_config(self.config)
        self.app_entry.delete(0, END)
        self.app_mode.set(MODE_LABELS[APP_MODE_FOCUS])
        self.app_dates.set("")
        for var in self.day_vars:
            var.set(False)
        self.on_app_mode_changed()
        self.refresh_lists()
        self.set_status(f"Regra salva: {app_name}")

    def remove_selected_app(self):
        selection = list(self.app_tree.selection())
        if not selection:
            return
        selected_values = [self.app_tree.item(item, "text") for item in selection]
        with self.config_lock:
            self.config["apps"] = [app for app in self.config["apps"] if app["name"] not in selected_values]
            save_config(self.config)
        self.app_entry.delete(0, END)
        self.app_dates.set("")
        self.refresh_lists()
        self.set_status("App removido.")

    def refresh_lists(self):
        self.site_list.delete(0, END)
        for item in self.app_tree.get_children():
            self.app_tree.delete(item)
        with self.config_lock:
            for site in self.config["sites"]:
                self.site_list.insert(END, site)
            for app in self.config["apps"]:
                mode = MODE_LABELS.get(app.get("mode"), MODE_LABELS[APP_MODE_FOCUS])
                self.app_tree.insert(
                    "",
                    END,
                    text=app["name"],
                    values=(mode, day_text(app.get("allowed_days", [])), date_text(app.get("allowed_dates", []))),
                )

    def apply_sites_now(self):
        try:
            with self.config_lock:
                count = apply_site_blocks(self.config["sites"])
            self.set_status(f"Bloqueio aplicado em {count} entradas.")
        except PermissionError as error:
            self.set_status(str(error))
            messagebox.showwarning(APP_NAME, f"{error}\n\nUse o botao 'Reabrir como admin'.")
        except OSError as error:
            self.set_status(f"Falha ao aplicar: {error}")

    def remove_sites_now(self):
        try:
            remove_site_blocks()
            self.set_status("Bloqueio de sites removido.")
        except PermissionError as error:
            self.set_status(str(error))
            messagebox.showwarning(APP_NAME, f"{error}\n\nUse o botao 'Reabrir como admin'.")
        except OSError as error:
            self.set_status(f"Falha ao remover: {error}")

    def open_as_admin(self):
        if restart_as_admin():
            self.set_status("Solicitacao de administrador enviada.")
        else:
            self.set_status("Nao foi possivel reabrir como admin.")

    def start_focus(self):
        try:
            minutes = int(self.session_minutes.get().strip() or "0")
        except ValueError:
            minutes = 25
            self.session_minutes.set("25")
        minutes = max(0, min(240, minutes))
        with self.config_lock:
            self.config["session_minutes"] = minutes
            save_config(self.config)

        self.focus_active = True
        self.focus_end_time = time.monotonic() + minutes * 60 if minutes else None
        with self.config_lock:
            sites = list(self.config["sites"])
        site_message = ""
        if sites:
            try:
                count = apply_site_blocks(sites)
                site_message = f" Sites bloqueados: {count}."
            except PermissionError:
                site_message = " Sites precisam de admin."
                messagebox.showwarning(APP_NAME, "O bloqueio de sites precisa de administrador.\n\nUse o botao 'Reabrir como admin'.")
            except OSError as error:
                site_message = f" Sites nao aplicados: {error}"
        self.set_status(f"Foco iniciado.{site_message}")

    def stop_focus(self):
        self.focus_active = False
        self.focus_end_time = None
        try:
            remove_site_blocks()
            self.set_status("Foco parado. Sites liberados.")
        except PermissionError:
            self.set_status("Foco parado. Para liberar sites, reabra como admin.")
        except OSError as error:
            self.set_status(f"Foco parado. Falha ao liberar sites: {error}")

    def reset_usage(self):
        if not messagebox.askyesno(APP_NAME, "Zerar todos os tempos salvos?"):
            return
        with self.config_lock:
            self.config["usage"] = {"apps": {}, "windows": {}}
            save_config(self.config)
        self.refresh_usage_views()
        self.set_status("Tempos zerados.")

    def refresh_usage_views(self):
        for tree in (self.app_usage_tree, self.window_usage_tree):
            for item in tree.get_children():
                tree.delete(item)
        with self.config_lock:
            app_usage = dict(self.config["usage"].get("apps", {}))
            window_usage = dict(self.config["usage"].get("windows", {}))
        for name, seconds in sorted(app_usage.items(), key=lambda item: item[1], reverse=True)[:100]:
            self.app_usage_tree.insert("", END, text=name, values=(format_seconds(seconds),))
        for name, seconds in sorted(window_usage.items(), key=lambda item: item[1], reverse=True)[:100]:
            self.window_usage_tree.insert("", END, text=name, values=(format_seconds(seconds),))

    def monitor_loop(self):
        while not self.stop_event.is_set():
            now = time.monotonic()
            elapsed = max(0, now - self._last_sample_time)
            self._last_sample_time = now
            try:
                self.record_active_usage(elapsed)
                self.kill_blocked_apps()
            except Exception as error:
                self.queue_status(f"Monitor: {error}")
            if now - self._last_save_time > 30:
                self._last_save_time = now
                with self.config_lock:
                    save_config(self.config)
            self.stop_event.wait(LOOP_INTERVAL)

    def record_active_usage(self, elapsed):
        info = get_foreground_info()
        if not info:
            return
        app_key = info["exe"]
        title = info["title"]
        window_key = f"{app_key} | {title}" if title else app_key
        with self.config_lock:
            usage = self.config["usage"]
            usage.setdefault("apps", {})
            usage.setdefault("windows", {})
            usage["apps"][app_key] = usage["apps"].get(app_key, 0) + elapsed
            if self.track_windows_enabled:
                usage["windows"][window_key] = usage["windows"].get(window_key, 0) + elapsed

    def kill_blocked_apps(self):
        blocked = self.currently_blocked_apps()
        if not blocked:
            return
        current_pid = os.getpid()
        killed = []
        for pid, exe_name in iter_windows_processes() or []:
            if pid == current_pid:
                continue
            if exe_name.lower() in blocked:
                if terminate_process(pid):
                    killed.append(exe_name)
        if killed:
            unique = ", ".join(sorted(set(killed))[:4])
            self.queue_status(f"App bloqueado fechado: {unique}")

    def currently_blocked_apps(self):
        now = datetime.now()
        with self.config_lock:
            rules = [dict(rule) for rule in self.config["apps"]]
        return {
            rule["name"]
            for rule in rules
            if rule.get("name") and app_rule_blocks_now(rule, self.focus_active, now)
        }

    def ui_tick(self):
        self.drain_status_queue()
        if self.focus_active and self.focus_end_time:
            remaining = max(0, int(self.focus_end_time - time.monotonic()))
            self.focus_text.set(f"Foco: {format_seconds(remaining)}")
            if remaining <= 0:
                self.stop_focus()
        elif self.focus_active:
            self.focus_text.set("Foco: ligado")
        else:
            self.focus_text.set("Foco: desligado")
        self.admin_text.set("Admin: sim" if is_admin() else "Admin: nao")
        self.refresh_usage_views()
        self.root.after(1000, self.ui_tick)

    def drain_status_queue(self):
        while True:
            try:
                message = self.status_queue.get_nowait()
            except Empty:
                break
            self.set_status(message)

    def on_close(self):
        self.stop_event.set()
        with self.config_lock:
            save_config(self.config)
        self.root.destroy()


def tk_listbox(parent, palette):
    return tk.Listbox(
        parent,
        selectmode="extended",
        activestyle="none",
        borderwidth=1,
        relief="solid",
        highlightthickness=0,
        font=("Segoe UI", 10),
        bg=palette["panel"],
        fg=palette["ink"],
        selectbackground=palette["mint"],
        selectforeground=palette["ink"],
    )


def main():
    if not is_windows():
        print("Este app foi feito para Windows.")
        return 1
    root = Tk()
    FocusGuardApp(root)
    root.mainloop()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())