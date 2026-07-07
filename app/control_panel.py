import base64
import json
import os
import secrets
import shutil
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path
from tkinter import font as tkfont
from tkinter import messagebox
from urllib.request import Request, urlopen

import customtkinter as ctk
from PIL import Image, ImageDraw
import pystray


APP_NAME = "MY GPT Control Panel"
PUBLIC_BASE_URL = "https://gpt.lansuan.cc"
INSTANCE_LOCK_PORT = 48765
INSTANCE_SOCKET = None


def asset_path(*parts) -> Path:
    roots = []
    if getattr(sys, "frozen", False):
        roots.append(Path(getattr(sys, "_MEIPASS", "")))
    roots.append(Path(__file__).resolve().parent)
    roots.append(Path.cwd())
    for root in roots:
        path = root.joinpath(*parts)
        if path.exists():
            return path
    return roots[-1].joinpath(*parts)


def bootstrap_runtime() -> Path | None:
    bundle_root = Path(getattr(sys, "_MEIPASS", ""))
    source = bundle_root / "runtime"
    if not source.exists():
        return None

    target = Path(os.environ.get("LOCALAPPDATA", str(Path.home()))) / "MYGPTControlPanel" / "runtime"
    target.mkdir(parents=True, exist_ok=True)

    for name in ["src", "scripts", "node_modules", "bin", "docs"]:
        src = source / name
        if src.exists():
            shutil.copytree(src, target / name, dirs_exist_ok=True)

    for name in ["package.json", "package-lock.json", ".env.example"]:
        src = source / name
        if src.exists() and not (target / name).exists():
            shutil.copy2(src, target / name)

    return target if (target / "src" / "server.js").exists() else None


def find_repo_root() -> Path:
    start = Path(sys.executable if getattr(sys, "frozen", False) else __file__).resolve()
    for parent in [start.parent, *start.parents]:
        if (parent / "package.json").exists() and (parent / "src" / "server.js").exists():
            return parent
    bootstrapped = bootstrap_runtime()
    return bootstrapped or Path.cwd()


REPO_ROOT = find_repo_root()
ENV_PATH = REPO_ROOT / ".env"
FRPC_CONFIG_PATH = REPO_ROOT / "config" / "frpc.toml"


def powershell(command: str, timeout=30) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", command],
        cwd=REPO_ROOT,
        text=True,
        capture_output=True,
        timeout=timeout,
        creationflags=subprocess.CREATE_NO_WINDOW,
    )


def start_hidden(script: Path, log_name: str):
    tmp = REPO_ROOT / "tmp"
    tmp.mkdir(exist_ok=True)
    log_path = tmp / log_name
    command = (
        "$OutputEncoding = [System.Text.UTF8Encoding]::new($false); "
        "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); "
        f"Set-Location '{REPO_ROOT}'; "
        f"& '{script}' *>&1 | Out-File -FilePath '{log_path}' -Encoding utf8 -Append"
    )
    subprocess.Popen(
        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", command],
        cwd=REPO_ROOT,
        creationflags=subprocess.CREATE_NO_WINDOW,
    )


def read_env() -> dict:
    data = {}
    if not ENV_PATH.exists():
        return data
    for line in ENV_PATH.read_text(encoding="utf-8-sig").splitlines():
        if not line.strip() or line.lstrip().startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        data[key.strip()] = value.strip()
    return data


def write_env(updates: dict):
    lines = ENV_PATH.read_text(encoding="utf-8-sig").splitlines() if ENV_PATH.exists() else []
    seen = set()
    output = []
    for line in lines:
        if "=" in line and not line.lstrip().startswith("#"):
            key = line.split("=", 1)[0].strip()
            if key in updates:
                output.append(f"{key}={updates[key]}")
                seen.add(key)
                continue
        output.append(line)
    for key, value in updates.items():
        if key not in seen:
            output.append(f"{key}={value}")
    ENV_PATH.write_text("\n".join(output) + "\n", encoding="utf-8")


def read_frpc_config() -> dict:
    config = {}
    if not FRPC_CONFIG_PATH.exists():
        return config
    for line in FRPC_CONFIG_PATH.read_text(encoding="utf-8", errors="replace").splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or "=" not in stripped:
            continue
        key, value = stripped.split("=", 1)
        config[key.strip()] = value.strip().strip('"')
    return config


def write_frpc_config(updates: dict):
    FRPC_CONFIG_PATH.parent.mkdir(parents=True, exist_ok=True)
    lines = FRPC_CONFIG_PATH.read_text(encoding="utf-8", errors="replace").splitlines() if FRPC_CONFIG_PATH.exists() else []
    if not lines:
        lines = [
            'serverAddr = ""',
            "serverPort = 7000",
            "",
            'auth.method = "token"',
            'auth.token = ""',
            "",
            "[[proxies]]",
            'name = "my-gpt-action"',
            'type = "tcp"',
            'localIP = "127.0.0.1"',
            "localPort = 8765",
            "remotePort = 18080",
        ]
    seen = set()
    output = []
    for line in lines:
        stripped = line.strip()
        if "=" in stripped and not stripped.startswith("#"):
            key = stripped.split("=", 1)[0].strip()
            if key in updates:
                value = updates[key]
                output.append(f'{key} = "{value}"' if key in {"serverAddr", "auth.token", "localIP", "name", "type"} else f"{key} = {value}")
                seen.add(key)
                continue
        output.append(line)
    for key, value in updates.items():
        if key not in seen:
            output.append(f'{key} = "{value}"' if key in {"serverAddr", "auth.token", "localIP", "name", "type"} else f"{key} = {value}")
    FRPC_CONFIG_PATH.write_text("\n".join(output) + "\n", encoding="utf-8")


def new_secret() -> str:
    return base64.urlsafe_b64encode(secrets.token_bytes(24)).decode("ascii").rstrip("=")


def http_json(url: str, headers=None, timeout=8):
    req = Request(url, headers=headers or {})
    with urlopen(req, timeout=timeout) as response:
        return json.loads(response.read().decode("utf-8"))


def http_json_retry(url: str, headers=None, timeout=5, attempts=3, delay=1.0):
    last_error = None
    for attempt in range(attempts):
        try:
            return http_json(url, headers=headers, timeout=timeout)
        except Exception as exc:
            last_error = exc
            if attempt < attempts - 1:
                time.sleep(delay)
    raise last_error


def acquire_single_instance():
    global INSTANCE_SOCKET
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 0)
    try:
        sock.bind(("127.0.0.1", INSTANCE_LOCK_PORT))
        sock.listen(1)
        INSTANCE_SOCKET = sock
        return True
    except OSError:
        sock.close()
        messagebox.showinfo(APP_NAME, "控制台已经在运行，请从任务栏或托盘打开已有窗口。")
        return False


def read_log_tail(path: Path, max_bytes=24000) -> str:
    with path.open("rb") as handle:
        try:
            handle.seek(0, os.SEEK_END)
            size = handle.tell()
            handle.seek(max(0, size - max_bytes))
            data = handle.read()
        except OSError:
            data = path.read_bytes()[-max_bytes:]

    def clean(text: str) -> str:
        return text.lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n")

    if data.startswith(b"\xff\xfe"):
        return clean(data.decode("utf-16", errors="replace"))
    if data.startswith(b"\xfe\xff"):
        return clean(data.decode("utf-16", errors="replace"))
    if data.startswith(b"\xef\xbb\xbf"):
        return data.decode("utf-8-sig", errors="replace")
    if len(data) > 4:
        sample = data[: min(len(data), 4000)]
        nul_even = sample[0::2].count(0)
        nul_odd = sample[1::2].count(0)
        if nul_odd > len(sample) // 5:
            return clean(data.decode("utf-16-le", errors="replace"))
        if nul_even > len(sample) // 5:
            return clean(data.decode("utf-16-be", errors="replace"))
    for encoding in ("utf-8", "gb18030", "cp936", "mbcs"):
        try:
            return clean(data.decode(encoding))
        except UnicodeDecodeError:
            continue
        except LookupError:
            continue
    return clean(data.decode("utf-8", errors="replace"))


def choose_font(root, candidates):
    available = set(tkfont.families(root))
    for name in candidates:
        if name in available:
            return name
    return candidates[-1]


PALETTE = {
    "canvas": "#edf3fb",
    "surface": "#f8fbff",
    "surface_soft": "#f2f7fd",
    "card": "#ffffff",
    "line": "#dce8f5",
    "line_light": "#ffffff",
    "text": "#101828",
    "muted": "#64748b",
    "subtle": "#94a3b8",
    "primary": "#176bff",
    "primary_hover": "#0f58d6",
    "secondary": "#e7eef7",
    "secondary_hover": "#d8e4f2",
    "ok": "#16a34a",
    "warn": "#f59e0b",
    "bad": "#dc2626",
    "idle": "#94a3b8",
    "dark": "#0f172a",
}


class StatusDot(ctk.CTkCanvas):
    def __init__(self, master, size=16, **kwargs):
        super().__init__(
            master,
            width=size,
            height=size,
            bg=kwargs.pop("bg", PALETTE["card"]),
            highlightthickness=0,
            bd=0,
            **kwargs,
        )
        self.size = size
        self.state = "idle"
        self.phase = 0
        self.outer = self.create_oval(1, 1, size - 1, size - 1, fill="#e2e8f0", outline="")
        self.inner = self.create_oval(4, 4, size - 4, size - 4, fill=PALETTE["idle"], outline="")

    def set_state(self, state):
        self.state = state
        color = {
            "ok": PALETTE["ok"],
            "warn": PALETTE["warn"],
            "bad": PALETTE["bad"],
            "checking": PALETTE["primary"],
            "idle": PALETTE["idle"],
        }.get(state, PALETTE["idle"])
        self.itemconfigure(self.inner, fill=color)
        self.itemconfigure(self.outer, fill=self._glow_color(state, 0))
        if state == "checking":
            self._pulse()

    def _glow_color(self, state, phase):
        return {
            "ok": "#c9f7da",
            "warn": "#fdecc8",
            "bad": "#fbd3d3",
            "checking": "#cfe0ff" if phase % 2 else "#e3edff",
            "idle": "#e2e8f0",
        }.get(state, "#e2e8f0")

    def _pulse(self):
        if self.state != "checking":
            return
        self.phase += 1
        self.itemconfigure(self.outer, fill=self._glow_color("checking", self.phase))
        self.after(420, self._pulse)


class GlassCard(ctk.CTkFrame):
    def __init__(self, master, **kwargs):
        super().__init__(
            master,
            fg_color=kwargs.pop("fg_color", PALETTE["card"]),
            corner_radius=kwargs.pop("corner_radius", 22),
            border_width=1,
            border_color=kwargs.pop("border_color", PALETTE["line"]),
            **kwargs,
        )


class StatusCard(GlassCard):
    def __init__(self, master, label, font_family, **kwargs):
        super().__init__(master, **kwargs)
        self.dot = StatusDot(self, bg=PALETTE["card"])
        self.dot.place(x=18, y=20)
        ctk.CTkLabel(
            self,
            text=label,
            font=(font_family, 16, "bold"),
            text_color=PALETTE["text"],
        ).pack(anchor="w", padx=(48, 18), pady=(16, 3))
        self.value = ctk.StringVar(value="检查中...")
        self.label = ctk.CTkLabel(
            self,
            textvariable=self.value,
            font=(font_family, 12),
            text_color=PALETTE["muted"],
            wraplength=410,
            justify="left",
        )
        self.label.pack(anchor="w", padx=18, pady=(0, 16))

    def set_status(self, state, value):
        self.dot.set_state(state)
        self.value.set(value)


class ControlPanel:
    def __init__(self):
        ctk.set_appearance_mode("light")
        ctk.set_default_color_theme("blue")
        self.root = ctk.CTk()
        self.root.title(APP_NAME)
        self.root.geometry("1120x760")
        self.root.minsize(1000, 680)
        self.root.configure(fg_color=PALETTE["canvas"])
        self.root.protocol("WM_DELETE_WINDOW", self.hide_window)
        self.font_ui = choose_font(self.root, ["Microsoft YaHei UI", "Segoe UI Variable", "Segoe UI"])
        self.font_title = choose_font(self.root, ["Segoe UI Variable Display", "Segoe UI Variable", "Microsoft YaHei UI", "Segoe UI"])
        ctk.set_widget_scaling(1.0)
        ico = asset_path("assets", "mygpt.ico")
        if ico.exists():
            try:
                self.root.iconbitmap(str(ico))
            except Exception:
                pass

        self.env = read_env()
        self.status_vars = {}
        self.status_cards = {}
        self.feature_vars = {}
        self.link_vars = {}
        self.frpc_vars = {}
        self.pages = {}
        self.active_page = "status"
        self.tray_icon = None
        self.status_thread = None
        self.refreshing = False
        self.last_refresh_var = ctk.StringVar(value="等待状态检查")

        self._build_ui()
        self.ensure_services_async()
        self.refresh_all_async()
        self._start_tray()
        self._fade_in()

    def _fade_in(self):
        self.root.attributes("-alpha", 0.0)
        def step(value=0.0):
            value += 0.08
            self.root.attributes("-alpha", min(value, 1.0))
            if value < 1.0:
                self.root.after(16, lambda: step(value))
        step()

    def _build_ui(self):
        shell = ctk.CTkFrame(self.root, fg_color="transparent")
        shell.pack(fill="both", expand=True, padx=22, pady=22)
        shell.grid_columnconfigure(1, weight=1)
        shell.grid_rowconfigure(0, weight=1)

        self.sidebar = ctk.CTkFrame(shell, width=246, corner_radius=30, fg_color=PALETTE["surface"], border_color=PALETTE["line_light"], border_width=1)
        self.sidebar.grid(row=0, column=0, sticky="nsw", padx=(0, 18))
        self.sidebar.grid_propagate(False)

        logo_img = ctk.CTkImage(light_image=Image.open(asset_path("assets", "mygpt.png")), size=(54, 54))
        ctk.CTkLabel(self.sidebar, image=logo_img, text="").pack(pady=(24, 8))
        ctk.CTkLabel(self.sidebar, text="MY GPT", font=(self.font_title, 25, "bold"), text_color=PALETTE["text"]).pack()
        ctk.CTkLabel(self.sidebar, text="Local AI Runtime", font=(self.font_ui, 12), text_color=PALETTE["muted"]).pack(pady=(0, 22))

        self.nav_buttons = {}
        nav = [
            ("status", "状态总览"),
            ("links", "链接配置"),
            ("features", "功能权限"),
            ("tunnel", "内网穿透"),
            ("service", "服务管理"),
            ("logs", "运行日志"),
        ]
        for key, text in nav:
            btn = ctk.CTkButton(
                self.sidebar,
                text=text,
                height=44,
                corner_radius=15,
                anchor="w",
                font=(self.font_ui, 14, "bold"),
                command=lambda k=key: self.show_page(k),
            )
            btn.pack(fill="x", padx=18, pady=5)
            self.nav_buttons[key] = btn

        ctk.CTkButton(self.sidebar, text="隐藏到托盘", fg_color=PALETTE["secondary"], text_color=PALETTE["text"], hover_color=PALETTE["secondary_hover"], corner_radius=15, height=40, font=(self.font_ui, 13), command=self.hide_window).pack(fill="x", padx=18, pady=(28, 6))
        ctk.CTkButton(self.sidebar, text="刷新状态", command=self.refresh_all_async).pack(fill="x", padx=18, pady=6)
        ctk.CTkLabel(self.sidebar, textvariable=self.last_refresh_var, font=(self.font_ui, 11), text_color=PALETTE["subtle"]).pack(side="bottom", padx=18, pady=(0, 18), anchor="w")

        self.content = ctk.CTkFrame(shell, corner_radius=32, fg_color=PALETTE["surface"], border_color=PALETTE["line_light"], border_width=1)
        self.content.grid(row=0, column=1, sticky="nsew")
        self.content.grid_columnconfigure(0, weight=1)
        self.content.grid_rowconfigure(1, weight=1)

        self.title_var = ctk.StringVar(value="状态总览")
        header = ctk.CTkFrame(self.content, fg_color="transparent")
        header.grid(row=0, column=0, sticky="ew", padx=28, pady=(24, 10))
        ctk.CTkLabel(header, textvariable=self.title_var, font=(self.font_title, 30, "bold"), text_color=PALETTE["text"]).pack(side="left")
        self.header_hint = ctk.CTkLabel(header, text="电脑管家型 ChatGPT Runtime", font=(self.font_ui, 12), text_color=PALETTE["muted"])
        self.header_hint.pack(side="right", pady=(10, 0))
        self.progress = ctk.CTkProgressBar(self.content, height=3, corner_radius=3, progress_color=PALETTE["primary"], fg_color="#e5edf7")
        self.progress.grid(row=2, column=0, sticky="ew", padx=30, pady=(0, 20))
        self.progress.set(0)

        self.body = ctk.CTkFrame(self.content, fg_color="transparent")
        self.body.grid(row=1, column=0, sticky="nsew", padx=28, pady=(0, 24))
        self.body.grid_columnconfigure(0, weight=1)
        self.body.grid_rowconfigure(0, weight=1)

        self._make_pages()
        self.show_page("status")

    def page(self, key):
        frame = ctk.CTkFrame(self.body, fg_color="transparent")
        frame.grid(row=0, column=0, sticky="nsew")
        frame.grid_columnconfigure(0, weight=1)
        self.pages[key] = frame
        return frame

    def _make_pages(self):
        self._status_page(self.page("status"))
        self._links_page(self.page("links"))
        self._features_page(self.page("features"))
        self._tunnel_page(self.page("tunnel"))
        self._service_page(self.page("service"))
        self._logs_page(self.page("logs"))

    def show_page(self, key):
        titles = {
            "status": "状态总览",
            "links": "链接配置",
            "features": "功能权限",
            "tunnel": "内网穿透",
            "service": "服务管理",
            "logs": "运行日志",
        }
        self.active_page = key
        self.title_var.set(titles[key])
        for page_key, frame in self.pages.items():
            frame.grid_remove()
            self.nav_buttons[page_key].configure(
                fg_color=(PALETTE["primary"] if page_key == key else "#eef4fb"),
                hover_color=(PALETTE["primary_hover"] if page_key == key else "#dce8f6"),
                text_color=("white" if page_key == key else "#334155"),
            )
        self.pages[key].grid()
        self._page_flash()

    def _page_flash(self):
        self.content.configure(border_color="#cfe0ff")
        self.root.after(140, lambda: self.content.configure(border_color=PALETTE["line_light"]))

    def _status_page(self, parent):
        grid = ctk.CTkFrame(parent, fg_color="transparent")
        grid.pack(fill="both", expand=True)
        grid.grid_columnconfigure((0, 1), weight=1)
        for idx, (label, key) in enumerate([
            ("本地 API", "local"),
            ("公网 HTTPS", "public"),
            ("frp 客户端", "frpc"),
            ("MCP App", "mcp"),
            ("GPT Action", "action"),
        ]):
            card = StatusCard(grid, label, self.font_ui)
            card.grid(row=idx // 2, column=idx % 2, sticky="nsew", padx=8, pady=8)
            self.status_cards[key] = card
        actions = GlassCard(parent)
        actions.pack(fill="x", pady=12)
        self.action_button(actions, "重启本地服务", self.restart_local)
        self.action_button(actions, "重启 frp", self.restart_frpc)
        self.action_button(actions, "打开项目目录", self.open_repo, secondary=True)

    def action_button(self, parent, text, command, secondary=False):
        return ctk.CTkButton(
            parent,
            text=text,
            corner_radius=18,
            height=42,
            font=(self.font_ui, 13, "bold"),
            fg_color=(PALETTE["secondary"] if secondary else PALETTE["primary"]),
            hover_color=(PALETTE["secondary_hover"] if secondary else PALETTE["primary_hover"]),
            text_color=(PALETTE["text"] if secondary else "white"),
            command=command,
        ).pack(side="left", padx=10, pady=14)

    def _links_page(self, parent):
        card = GlassCard(parent)
        card.pack(fill="x", pady=8)
        self.link_vars = {
            "mcp": ctk.StringVar(),
            "sse": ctk.StringVar(),
            "action": ctk.StringVar(value=f"{PUBLIC_BASE_URL}/openapi.json"),
        }
        for label, key in [
            ("ChatGPT App MCP URL", "mcp"),
            ("SSE URL 兼容入口", "sse"),
            ("Custom GPT Action URL", "action"),
        ]:
            row = ctk.CTkFrame(card, fg_color="transparent")
            row.pack(fill="x", padx=18, pady=10)
            ctk.CTkLabel(row, text=label, width=190, anchor="w", font=(self.font_ui, 13), text_color="#334155").pack(side="left")
            ctk.CTkEntry(row, textvariable=self.link_vars[key], corner_radius=14, height=38, font=(self.font_ui, 12), border_color=PALETTE["line"]).pack(side="left", fill="x", expand=True, padx=8)
            ctk.CTkButton(row, text="复制", width=80, corner_radius=14, font=(self.font_ui, 13, "bold"), command=lambda k=key: self.copy_var(k)).pack(side="left")
        actions = GlassCard(parent)
        actions.pack(fill="x", pady=12)
        self.action_button(actions, "复制 MCP URL", lambda: self.copy_var("mcp"))
        self.action_button(actions, "复制 Action URL", lambda: self.copy_var("action"), secondary=True)
        self.action_button(actions, "更新 MCP 链接", self.rotate_mcp_secret, secondary=True)
        self.action_button(actions, "重启后生效", self.restart_local)
        ctk.CTkLabel(parent, text="ChatGPT 新应用使用 MCP URL，身份验证选择 None/未授权。Custom GPT Actions 使用 Action URL 和 Bearer Token。", font=(self.font_ui, 12), text_color=PALETTE["muted"]).pack(anchor="w", pady=10)
        self.refresh_links()

    def _features_page(self, parent):
        card = GlassCard(parent)
        card.pack(fill="x", pady=8)
        toggles = [
            ("ENABLE_MCP", "开启 ChatGPT App / MCP 链接"),
            ("ENABLE_MCP_WRITE_TOOLS", "App 内开放写文件工具"),
            ("ENABLE_MCP_COMMAND_TOOLS", "App 内开放运行命令工具"),
            ("ALLOW_OUTSIDE_WORKSPACE_READ", "允许读取工作区外文件"),
            ("ALLOW_OUTSIDE_WORKSPACE_WRITE", "允许写入工作区外文件"),
            ("COMMAND_RESTRICT_TO_WORKSPACE", "命令限制在工作区内"),
            ("DISABLE_COMMAND_BLOCKLIST", "关闭命令危险词拦截"),
        ]
        for key, label in toggles:
            var = ctk.BooleanVar(value=self.env_bool(key))
            self.feature_vars[key] = var
            ctk.CTkSwitch(card, text=label, variable=var, progress_color=PALETTE["primary"], font=(self.font_ui, 14)).pack(anchor="w", padx=20, pady=9)
        actions = GlassCard(parent)
        actions.pack(fill="x", pady=12)
        self.action_button(actions, "保存开关", self.save_features)
        self.action_button(actions, "保存并重启", lambda: (self.save_features(), self.restart_local))

    def _tunnel_page(self, parent):
        card = GlassCard(parent)
        card.pack(fill="x", pady=8)
        config = read_frpc_config()
        fields = [
            ("serverAddr", "服务器 IP/域名", config.get("serverAddr", "154.12.16.173")),
            ("serverPort", "frps 端口", config.get("serverPort", "7000")),
            ("auth.token", "frp token", config.get("auth.token", "")),
            ("localPort", "本地端口", config.get("localPort", "8765")),
            ("remotePort", "远端端口", config.get("remotePort", "18080")),
        ]
        for key, label, value in fields:
            row = ctk.CTkFrame(card, fg_color="transparent")
            row.pack(fill="x", padx=18, pady=8)
            ctk.CTkLabel(row, text=label, width=160, anchor="w", font=(self.font_ui, 13), text_color="#334155").pack(side="left")
            var = ctk.StringVar(value=value)
            self.frpc_vars[key] = var
            ctk.CTkEntry(row, textvariable=var, show="*" if key == "auth.token" else "", corner_radius=14, height=38, font=(self.font_ui, 12), border_color=PALETTE["line"]).pack(side="left", fill="x", expand=True)
        actions = GlassCard(parent)
        actions.pack(fill="x", pady=12)
        self.action_button(actions, "保存 frp 配置", self.save_frpc_config)
        self.action_button(actions, "保存并重启 frp", lambda: (self.save_frpc_config(), self.restart_frpc))
        ctk.CTkLabel(parent, text="推荐使用自己的公网服务器和域名。公共免费穿透服务不适合承载可控制电脑的接口。", font=(self.font_ui, 12), text_color=PALETTE["muted"]).pack(anchor="w", pady=10)

    def _service_page(self, parent):
        grid = ctk.CTkFrame(parent, fg_color="transparent")
        grid.pack(fill="x")
        grid.grid_columnconfigure((0, 1), weight=1)
        commands = [
            ("启动/恢复本地服务", self.start_local),
            ("重启本地服务", self.restart_local),
            ("启动/恢复 frp", self.start_frpc),
            ("重启 frp", self.restart_frpc),
            ("安装开机自启动", self.install_autostart),
            ("卸载开机自启动", self.uninstall_autostart),
        ]
        for i, (text, cmd) in enumerate(commands):
            card = GlassCard(grid)
            card.grid(row=i // 2, column=i % 2, sticky="ew", padx=8, pady=8)
            ctk.CTkButton(card, text=text, height=48, corner_radius=18, font=(self.font_ui, 14, "bold"), command=cmd).pack(fill="x", padx=18, pady=18)

    def _logs_page(self, parent):
        actions = GlassCard(parent)
        actions.pack(fill="x", pady=(0, 12))
        self.action_button(actions, "刷新日志", self.load_logs)
        self.action_button(actions, "清空显示", lambda: self.log_text.delete("1.0", "end"), secondary=True)
        self.log_text = ctk.CTkTextbox(parent, corner_radius=22, fg_color=PALETTE["dark"], text_color="#dbeafe", font=("Cascadia Mono", 12), border_width=1, border_color="#1e293b")
        self.log_text.pack(fill="both", expand=True)
        self.load_logs()

    def env_bool(self, key):
        return str(self.env.get(key, "")).lower() in {"1", "true", "yes", "on"}

    def refresh_links(self):
        self.env = read_env()
        secret = self.env.get("MCP_PATH_SECRET", "")
        if self.link_vars:
            self.link_vars["mcp"].set(f"{PUBLIC_BASE_URL}/mcp/{secret}" if secret else "MCP_PATH_SECRET missing")
            self.link_vars["sse"].set(f"{PUBLIC_BASE_URL}/sse/{secret}" if secret else "MCP_PATH_SECRET missing")
            self.link_vars["action"].set(f"{PUBLIC_BASE_URL}/openapi.json")

    def refresh_all_async(self):
        self.refresh_links()
        if self.status_thread and self.status_thread.is_alive():
            return
        self._begin_refresh_animation()
        self.status_thread = threading.Thread(target=self.refresh_status, daemon=True)
        self.status_thread.start()

    def ensure_services_async(self):
        threading.Thread(target=self.ensure_services, daemon=True).start()

    def ensure_services(self):
        try:
            http_json("http://127.0.0.1:8765/health", timeout=3)
        except Exception:
            self.start_local()
        frpc = powershell("Get-CimInstance Win32_Process -Filter \"name='frpc.exe'\" | Where-Object { $_.CommandLine -like '*frpc.toml*' } | Measure-Object | Select-Object -ExpandProperty Count")
        if frpc.stdout.strip() == "0":
            self.start_frpc()

    def _begin_refresh_animation(self):
        self.refreshing = True
        self.progress.set(0)
        self.progress.start()
        self.header_hint.configure(text="正在检查本地服务和公网链路")

    def _end_refresh_animation(self):
        self.refreshing = False
        self.progress.stop()
        self.progress.set(1)
        self.header_hint.configure(text="电脑管家型 ChatGPT Runtime")
        self.last_refresh_var.set(time.strftime("上次检查 %H:%M:%S"))
        self.root.after(900, lambda: self.progress.set(0))

    def set_status(self, key, value, state="idle"):
        if key in self.status_cards:
            self.root.after(0, lambda: self.status_cards[key].set_status(state, value))

    def refresh_status(self):
        for key in ["local", "public", "frpc", "mcp", "action"]:
            self.set_status(key, "检查中...", "checking")
        try:
            data = http_json_retry("http://127.0.0.1:8765/health", timeout=4, attempts=4, delay=1.2)
            self.set_status("local", f"正常 v{data.get('version')}  工作区 {data.get('workspaceRoot')}", "ok")
        except Exception as exc:
            self.set_status("local", f"不可达: {exc}", "bad")
        try:
            data = http_json_retry(f"{PUBLIC_BASE_URL}/health", timeout=6, attempts=3, delay=1.5)
            self.set_status("public", f"正常 v{data.get('version')}", "ok")
        except Exception as exc:
            self.set_status("public", f"不可达: {exc}", "bad")
        frpc = powershell("Get-CimInstance Win32_Process -Filter \"name='frpc.exe'\" | Where-Object { $_.CommandLine -like '*frpc.toml*' } | Measure-Object | Select-Object -ExpandProperty Count")
        self.set_status("frpc", "运行中" if frpc.stdout.strip() != "0" else "未运行", "ok" if frpc.stdout.strip() != "0" else "warn")
        try:
            data = http_json_retry(self.link_vars["mcp"].get(), timeout=6, attempts=3, delay=1.5)
            self.set_status("mcp", f"可访问 {data.get('transport')}", "ok")
        except Exception as exc:
            self.set_status("mcp", f"不可达: {exc}", "bad")
        try:
            data = http_json_retry(f"{PUBLIC_BASE_URL}/openapi.json", timeout=6, attempts=3, delay=1.5)
            self.set_status("action", f"OpenAPI 正常 v{data.get('info', {}).get('version')}", "ok")
        except Exception as exc:
            self.set_status("action", f"不可达: {exc}", "bad")
        self.root.after(0, self._end_refresh_animation)

    def copy_var(self, key):
        value = self.link_vars[key].get()
        self.root.clipboard_clear()
        self.root.clipboard_append(value)
        messagebox.showinfo("已复制", value)

    def save_features(self):
        updates = {key: ("true" if var.get() else "false") for key, var in self.feature_vars.items()}
        write_env(updates)
        self.env = read_env()
        messagebox.showinfo("已保存", "功能开关已保存。重启本地服务后生效。")

    def save_frpc_config(self):
        updates = {key: var.get().strip() for key, var in self.frpc_vars.items()}
        updates.update({"localIP": "127.0.0.1", "name": "my-gpt-action", "type": "tcp"})
        write_frpc_config(updates)
        messagebox.showinfo("已保存", "frp 配置已保存。重启 frp 后生效。")

    def rotate_mcp_secret(self):
        if not messagebox.askyesno("更新 MCP 链接", "这会让旧的 ChatGPT App URL 失效。继续吗？"):
            return
        write_env({"MCP_PATH_SECRET": base64.urlsafe_b64encode(secrets.token_bytes(24)).decode("ascii").rstrip("=")})
        self.refresh_links()
        messagebox.showinfo("已更新", "新 MCP 链接已生成。请重启本地服务，然后把新 URL 填到 ChatGPT App。")

    def start_local(self):
        start_hidden(REPO_ROOT / "scripts" / "start-local.ps1", "gui-local.log")
        time.sleep(1)
        self.refresh_all_async()

    def restart_local(self):
        powershell("Get-NetTCPConnection -LocalPort 8765 -State Listen -ErrorAction SilentlyContinue | ForEach-Object { Stop-Process -Id $_.OwningProcess -Force -ErrorAction SilentlyContinue }")
        self.start_local()

    def start_frpc(self):
        start_hidden(REPO_ROOT / "scripts" / "start-frpc.ps1", "gui-frpc.log")
        time.sleep(1)
        self.refresh_all_async()

    def restart_frpc(self):
        powershell("Get-CimInstance Win32_Process -Filter \"name='frpc.exe'\" | Where-Object { $_.CommandLine -like '*frpc.toml*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }")
        self.start_frpc()

    def install_autostart(self):
        start_hidden(REPO_ROOT / "scripts" / "install-autostart.ps1", "gui-install-autostart.log")
        messagebox.showinfo("已启动", "正在安装开机自启动，日志见 tmp/gui-install-autostart.log")

    def uninstall_autostart(self):
        start_hidden(REPO_ROOT / "scripts" / "uninstall-autostart.ps1", "gui-uninstall-autostart.log")
        messagebox.showinfo("已启动", "正在卸载开机自启动，日志见 tmp/gui-uninstall-autostart.log")

    def open_repo(self):
        os.startfile(REPO_ROOT)

    def load_logs(self):
        if not hasattr(self, "log_text"):
            return
        self.log_text.delete("1.0", "end")
        log_dir = REPO_ROOT / "tmp"
        if not log_dir.exists():
            self.log_text.insert("end", "No tmp log directory.\n")
            return
        for path in sorted(log_dir.glob("*.log"), key=lambda p: p.stat().st_mtime, reverse=True)[:8]:
            self.log_text.insert("end", f"\n===== {path.name} =====\n")
            try:
                text = read_log_tail(path)
                self.log_text.insert("end", text[-6000:] + "\n")
            except Exception as exc:
                self.log_text.insert("end", f"Failed to read: {exc}\n")

    def _tray_image(self):
        image_path = asset_path("assets", "mygpt.png")
        if image_path.exists():
            return Image.open(image_path)
        image = Image.new("RGBA", (64, 64), (37, 99, 235, 255))
        draw = ImageDraw.Draw(image)
        draw.text((22, 18), "G", fill="white")
        return image

    def _start_tray(self):
        menu = pystray.Menu(
            pystray.MenuItem("打开控制台", lambda: self.show_window()),
            pystray.MenuItem("复制 MCP URL", lambda: self.root.after(0, lambda: self.copy_var("mcp"))),
            pystray.MenuItem("重启本地服务", lambda: self.root.after(0, self.restart_local)),
            pystray.MenuItem("退出", lambda: self.root.after(0, self.quit_app)),
        )
        self.tray_icon = pystray.Icon(APP_NAME, self._tray_image(), APP_NAME, menu)
        threading.Thread(target=self.tray_icon.run, daemon=True).start()

    def hide_window(self):
        self.root.withdraw()

    def show_window(self):
        self.root.after(0, self.root.deiconify)
        self.root.after(0, self.root.lift)

    def quit_app(self):
        if self.tray_icon:
            self.tray_icon.stop()
        self.root.destroy()

    def run(self):
        self.root.mainloop()


if __name__ == "__main__":
    if acquire_single_instance():
        ControlPanel().run()
