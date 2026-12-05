#!/usr/bin/env bash
set -e

APP_DIR="$HOME/.local/share/wyrmtopia-store"
mkdir -p "$APP_DIR"

# Remember where this launcher script lives so self-updates can replace it cleanly
SELF_PATH="$(readlink -f "$0")"
if [ "$SELF_PATH" != "$APP_DIR/WyrmtopiaStore-Linux.sh" ]; then
  cp -f "$SELF_PATH" "$APP_DIR/WyrmtopiaStore-Linux.sh"
  chmod +x "$APP_DIR/WyrmtopiaStore-Linux.sh"
fi

# Auto-create a Desktop icon on Kali Linux
DESKTOP_DIR="$HOME/Desktop"
if [ -d "$DESKTOP_DIR" ]; then
  cat > "$DESKTOP_DIR/WYRMTOPIA-Store.desktop" << EOF
[Desktop Entry]
Name=WYRMTOPIA Store
Comment=WYRMTOPIA Cross-Platform Game Store (Kali Linux)
Exec=$APP_DIR/WyrmtopiaStore-Linux.sh
Icon=applications-games
Terminal=false
Type=Application
Categories=Game;
EOF
  chmod +x "$DESKTOP_DIR/WYRMTOPIA-Store.desktop"
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "Python 3 is required. Installing python3..."
  sudo apt update && sudo apt install -y python3
fi

cat << 'PYEOF' > "$APP_DIR/wyrmtopia_store.py"
#!/usr/bin/env python3
import base64
import hashlib
import http.server
import json
import mimetypes
import os
import re
import shutil
import socket
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import webbrowser
import zipfile

STORE_VERSION = "1.1.1"
STORE_PORT = 54321

SUPABASE_URL = "https://oirhhzmhkomcqbffqfny.supabase.co"
SUPABASE_KEY = "sb_publishable_5bEZnUlGpFbjrSg8wtvmbw_vCMagphO"
FIREBASE_API_KEY = "AIzaSyDnLZfzHpeDX7gytUlxwbRyUVcpW4ypyps"
FIREBASE_AUTH_DOMAIN = "game-eeda5.firebaseapp.com"

APP_DATA_DIR = os.path.expanduser("~/.local/share/wyrmtopia-store")
GAMES_ROOT = os.path.expanduser("~/WyrmtopiaGames")
WINE_PREFIX_ROOT = os.path.expanduser("~/.wyrmtopia_wine")
SELF_SCRIPT_PATH = os.path.join(APP_DATA_DIR, "WyrmtopiaStore-Linux.sh")
SESSION_FILE = os.path.join(APP_DATA_DIR, "session.json")

os.makedirs(APP_DATA_DIR, exist_ok=True)
os.makedirs(GAMES_ROOT, exist_ok=True)
os.makedirs(WINE_PREFIX_ROOT, exist_ok=True)

HTML_GAME_SERVERS = {}


def sanitize_id(text):
    return re.sub(r"[^a-zA-Z0-9_-]", "_", text or "Game")


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def supabase_req(path, method="GET", payload=None, extra_headers=None):
    url = SUPABASE_URL + path
    headers = {
        "apikey": SUPABASE_KEY,
        "Authorization": f"Bearer {SUPABASE_KEY}",
        "Content-Type": "application/json",
    }
    if extra_headers:
        headers.update(extra_headers)
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=60) as resp:
        raw = resp.read().decode("utf-8")
        return json.loads(raw) if raw.strip() else None


def get_linked_google(pw):
    if not pw:
        return ""
    idx = pw.lower().find("google_oauth:")
    return pw[idx + 13:].strip().lower() if idx >= 0 else ""


def get_plain_password(pw):
    if not pw or pw.lower().startswith("google_oauth:"):
        return ""
    sep = pw.lower().find("|google_oauth:")
    return pw[:sep] if sep >= 0 else pw


def combine_password_and_google(plain_pw, email):
    p = plain_pw or ""
    e = (email or "").strip().lower()
    if p and e:
        return f"{p}|google_oauth:{e}"
    if e:
        return f"google_oauth:{e}"
    return p


def verify_password(stored, input_pw):
    plain = get_plain_password(stored)
    return bool(plain) and plain == input_pw


def load_session():
    if os.path.exists(SESSION_FILE):
        try:
            with open(SESSION_FILE, "r", encoding="utf-8") as f:
                return json.load(f)
        except Exception:
            return None
    return None


def save_session(user):
    if user is None:
        if os.path.exists(SESSION_FILE):
            os.remove(SESSION_FILE)
        return
    with open(SESSION_FILE, "w", encoding="utf-8") as f:
        json.dump(user, f)


def get_installed_map_path(username):
    return os.path.join(APP_DATA_DIR, f"installed_{sanitize_id(username)}.json")


def load_installed_map(username):
    p = get_installed_map_path(username)
    if os.path.exists(p):
        try:
            with open(p, "r", encoding="utf-8") as f:
                return json.load(f)
        except Exception:
            pass
    return {}


def save_installed_version(username, game_id, version):
    m = load_installed_map(username)
    m[game_id] = version
    with open(get_installed_map_path(username), "w", encoding="utf-8") as f:
        json.dump(m, f)


def download_chunks_to_file(chunk_urls, dest_path):
    os.makedirs(os.path.dirname(dest_path), exist_ok=True)
    with open(dest_path, "wb") as out_f:
        for url in chunk_urls:
            sep = "&" if "?" in url else "?"
            dl_url = f"{url}{sep}t={int(time.time())}"
            req = urllib.request.Request(dl_url, headers={"User-Agent": "WyrmtopiaLinux/1.1"})
            with urllib.request.urlopen(req, timeout=300) as resp:
                while True:
                    buf = resp.read(1024 * 256)
                    if not buf:
                        break
                    out_f.write(buf)


def is_elf_binary(filepath):
    try:
        with open(filepath, "rb") as f:
            return f.read(4) == b"\x7fELF"
    except Exception:
        return False


def is_pe_exe(filepath):
    try:
        with open(filepath, "rb") as f:
            return f.read(2) == b"MZ"
    except Exception:
        return False


def remove_empty_dirs(root_dir):
    for cur_root, dirs, files in os.walk(root_dir, topdown=False):
        if cur_root == root_dir:
            continue
        if not dirs and not files:
            try:
                os.rmdir(cur_root)
            except Exception:
                pass


def detect_game_entrypoint(game_dir):
    """Detects native Linux ELF, C# source, Windows .EXE, or HTML entrypoint."""
    elf_file = None
    exe_file = None
    html_file = None
    cs_files = []

    for root, _, files in os.walk(game_dir):
        for fn in sorted(files):
            if fn == "run_linux.sh":
                continue
            full = os.path.join(root, fn)
            low = fn.lower()
            if low.endswith(".cs"):
                cs_files.append(full)
            elif low.endswith(".exe") and is_pe_exe(full) and not exe_file:
                exe_file = full
            elif (low.endswith(".html") or low.endswith(".htm")) and not html_file:
                html_file = full
            elif is_elf_binary(full) and not elf_file:
                elf_file = full

    if elf_file:
        return ("elf", elf_file)
    if cs_files and not exe_file and shutil.which("mcs"):
        out_mono = os.path.join(game_dir, "game_linux_compiled.exe")
        try:
            subprocess.run(["mcs", f"-out:{out_mono}"] + cs_files, check=True)
            return ("mono", out_mono)
        except Exception:
            pass
    if exe_file:
        return ("exe", exe_file)
    if html_file:
        return ("html", html_file)
    return (None, None)


def create_linux_runner_and_shortcut(game, game_dir):
    """Generates a native Kali Linux wrapper script (run_linux.sh) and Desktop shortcut."""
    kind, entry = detect_game_entrypoint(game_dir)
    if not kind or not entry:
        return None, None

    runner_path = os.path.join(game_dir, "run_linux.sh")
    safe_game_id = sanitize_id(game.get("id", game.get("title", "game")))
    wine_prefix = os.path.join(WINE_PREFIX_ROOT, safe_game_id)
    work_dir = os.path.dirname(entry)

    if kind == "elf":
        os.chmod(entry, os.stat(entry).st_mode | stat.S_IEXEC)
        script = f'''#!/usr/bin/env bash
cd "{work_dir}"
exec "{entry}" "$@"
'''
    elif kind == "mono":
        script = f'''#!/usr/bin/env bash
cd "{work_dir}"
if ! command -v mono >/dev/null 2>&1; then
  x-terminal-emulator -e bash -c "echo 'Installing Mono runtime for Linux...'; sudo apt update && sudo apt install -y mono-complete; mono '{entry}'; read -p 'Press Enter to close...'"
else
  exec mono "{entry}" "$@"
fi
'''
    elif kind == "exe":
        # Auto-compat wrapper for Windows .EXE games on Kali Linux using isolated Wine prefix
        script = f'''#!/usr/bin/env bash
export WINEPREFIX="{wine_prefix}"
export WINEDEBUG="-all"
mkdir -p "$WINEPREFIX"
cd "{work_dir}"

if ! command -v wine >/dev/null 2>&1; then
  TERM_BIN="$(command -v qterminal || command -v xfce4-terminal || command -v gnome-terminal || command -v x-terminal-emulator || command -v xterm)"
  if [ -n "$TERM_BIN" ]; then
    "$TERM_BIN" -e bash -c "echo '=== WYRMTOPIA Linux Compatibility Engine ==='; echo 'Installing Wine on Kali Linux so Windows .EXE games run automatically...'; sudo dpkg --add-architecture i386 2>/dev/null || true; sudo apt update && sudo apt install -y wine wine64; echo 'Launching game...'; WINEPREFIX='{wine_prefix}' wine '{entry}'; read -p 'Press Enter to close...'"
    exit 0
  fi
fi

exec wine "{entry}" "$@"
'''
    else:
        return ("html", entry)

    with open(runner_path, "w", encoding="utf-8") as f:
        f.write(script)
    os.chmod(runner_path, 0o755)

    desktop_dir = os.path.expanduser("~/Desktop")
    if os.path.isdir(desktop_dir):
        shortcut_file = os.path.join(desktop_dir, f"{sanitize_id(game.get('title', 'Game'))}.desktop")
        with open(shortcut_file, "w", encoding="utf-8") as f:
            f.write(f"""[Desktop Entry]
Name={game.get('title', 'WYRMTOPIA Game')}
Comment=Launched via WYRMTOPIA Store ({kind.upper()} -> Linux)
Exec={runner_path}
Icon=applications-games
Terminal=false
Type=Application
Categories=Game;
""")
        os.chmod(shortcut_file, 0o755)

    return (kind, runner_path)


def install_or_delta_update_game(game, username):
    target_dir = os.path.join(GAMES_ROOT, sanitize_id(game.get("title", "Game")))
    os.makedirs(target_dir, exist_ok=True)

    added, replaced, unchanged, removed = 0, 0, 0, 0
    extracted_any = False

    launcher_raw = game.get("launcherScript") or ""
    payload = None
    if launcher_raw:
        try:
            payload = json.loads(launcher_raw)
        except Exception:
            payload = None

    # 1. SHA-256 Differential Patching (wyrmtopia_delta_v10)
    if payload and payload.get("manifest"):
        manifest = payload["manifest"]
        expected = set()
        for mf in manifest:
            rel = (mf.get("relativePath") or "").replace("\\", "/").lstrip("/")
            if rel and ".." not in rel.split("/"):
                expected.add(rel.lower())

        # Remove obsolete files (keep our run_linux.sh wrapper)
        for root, _, files in os.walk(target_dir):
            for fn in files:
                if fn == "run_linux.sh":
                    continue
                full = os.path.join(root, fn)
                rel = os.path.relpath(full, target_dir).replace("\\", "/")
                if rel.lower() not in expected:
                    try:
                        os.remove(full)
                        removed += 1
                    except Exception:
                        pass
        remove_empty_dirs(target_dir)

        for mf in manifest:
            rel = (mf.get("relativePath") or "").replace("\\", "/").lstrip("/")
            urls = mf.get("chunkUrls") or []
            if not rel or not urls or ".." in rel.split("/"):
                continue
            if rel.lower().endswith((".bat", ".cmd")):
                continue
            dest = os.path.join(target_dir, rel)
            existed = os.path.exists(dest)
            if existed and mf.get("sha256"):
                if sha256_file(dest).lower() == mf["sha256"].lower():
                    unchanged += 1
                    extracted_any = True
                    continue
            download_chunks_to_file(urls, dest)
            if existed:
                replaced += 1
            else:
                added += 1
            extracted_any = True

    # 2. Legacy Chunked ZIP Fallback (v9)
    if not extracted_any and payload and payload.get("chunkUrls"):
        tmp_zip = tempfile.mktemp(suffix=".zip")
        try:
            download_chunks_to_file(payload["chunkUrls"], tmp_zip)
            with zipfile.ZipFile(tmp_zip, "r") as zf:
                for info in zf.infolist():
                    if info.is_dir():
                        continue
                    rel = info.filename.replace("\\", "/").lstrip("/")
                    if not rel or ".." in rel.split("/") or rel.lower().endswith((".bat", ".cmd")):
                        continue
                    dest = os.path.join(target_dir, rel)
                    os.makedirs(os.path.dirname(dest), exist_ok=True)
                    existed = os.path.exists(dest)
                    with zf.open(info) as src, open(dest, "wb") as dst:
                        shutil.copyfileobj(src, dst)
                    if existed:
                        replaced += 1
                    else:
                        added += 1
                    extracted_any = True
        finally:
            if os.path.exists(tmp_zip):
                os.remove(tmp_zip)

    # 3. Legacy Inline Base64 Fallback
    if not extracted_any and payload and payload.get("files"):
        for item in payload["files"]:
            rel = (item.get("name") or "").replace("\\", "/").lstrip("/")
            b64 = item.get("base64") or ""
            if not rel or not b64 or rel.lower().endswith((".bat", ".cmd")):
                continue
            dest = os.path.join(target_dir, rel)
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with open(dest, "wb") as f:
                f.write(base64.b64decode(b64))
            added += 1
            extracted_any = True

    kind, runner = create_linux_runner_and_shortcut(game, target_dir)
    save_installed_version(username, game["id"], game.get("version", "1.0.0"))

    return {
        "ok": True,
        "mode": kind or "unknown",
        "added": added,
        "replaced": replaced,
        "removed": removed,
        "unchanged": unchanged,
        "hasWine": bool(shutil.which("wine")),
    }


def start_html_game_server(html_path):
    game_dir = os.path.dirname(html_path)
    filename = os.path.basename(html_path)
    if game_dir in HTML_GAME_SERVERS:
        port = HTML_GAME_SERVERS[game_dir]
        return f"http://127.0.0.1:{port}/{urllib.parse.quote(filename)}"

    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()

    class QuietHandler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=game_dir, **kwargs)
        def log_message(self, format, *args):
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), QuietHandler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    HTML_GAME_SERVERS[game_dir] = port
    return f"http://127.0.0.1:{port}/{urllib.parse.quote(filename)}"


def open_app_window(url):
    for browser in ("chromium", "google-chrome", "microsoft-edge", "brave-browser"):
        bin_path = shutil.which(browser)
        if bin_path:
            subprocess.Popen([bin_path, f"--app={url}", "--window-size=1260,780"],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return
    webbrowser.open(url)


def launch_game(game):
    target_dir = os.path.join(GAMES_ROOT, sanitize_id(game.get("title", "Game")))
    if not os.path.isdir(target_dir):
        return {"ok": False, "error": "Game is not installed yet."}

    kind, runner = create_linux_runner_and_shortcut(game, target_dir)
    if not kind:
        return {"ok": False, "error": "No launchable .EXE, Linux binary, or .HTML file found."}

    if kind == "html":
        url = start_html_game_server(runner)
        open_app_window(url)
        return {"ok": True, "mode": "html", "message": "Launched HTML game natively."}

    subprocess.Popen(["bash", runner], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    msg = "Launched Windows .EXE automatically via Wine compatibility layer!" if kind == "exe" else f"Launched natively ({kind})."
    return {"ok": True, "mode": kind, "message": msg}


def check_linux_store_update():
    try:
        rows = supabase_req("/rest/v1/store_versions?is_published=eq.true&platform=eq.linux&select=id,version,release_notes,file_url,sha256&limit=1")
    except Exception:
        # Fallback if 'platform' column hasn't been added yet: only match .sh/.py updates
        try:
            rows = supabase_req("/rest/v1/store_versions?is_published=eq.true&select=id,version,release_notes,file_url,sha256&limit=5")
            rows = [r for r in (rows or []) if (r.get("file_url") or "").lower().endswith((".sh", ".py"))]
        except Exception:
            rows = []

    if not rows:
        return {"updateAvailable": False, "currentVersion": STORE_VERSION}

    pub = rows[0]
    local_sha = sha256_file(SELF_SCRIPT_PATH) if os.path.exists(SELF_SCRIPT_PATH) else ""
    if pub.get("sha256") and local_sha.lower() == pub["sha256"].lower():
        return {"updateAvailable": False, "currentVersion": STORE_VERSION}
    if pub.get("version") == STORE_VERSION:
        return {"updateAvailable": False, "currentVersion": STORE_VERSION}

    return {
        "updateAvailable": True,
        "currentVersion": STORE_VERSION,
        "published": pub,
    }


def apply_linux_store_update(file_url):
    if not file_url or not file_url.startswith("http"):
        return {"ok": False, "error": "Invalid Linux update URL."}
    tmp_path = SELF_SCRIPT_PATH + ".new"
    download_chunks_to_file([file_url], tmp_path)
    os.chmod(tmp_path, 0o755)
    shutil.move(tmp_path, SELF_SCRIPT_PATH)

    def restart():
        time.sleep(0.8)
        subprocess.Popen(["bash", SELF_SCRIPT_PATH])
        os._exit(0)

    threading.Thread(target=restart, daemon=True).start()
    return {"ok": True}


UI_HTML = r'''<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <title>WYRMTOPIA Store — Kali Linux Client</title>
  <script src="https://cdn.tailwindcss.com"></script>
  <script src="https://www.gstatic.com/firebasejs/10.12.2/firebase-app-compat.js"></script>
  <script src="https://www.gstatic.com/firebasejs/10.12.2/firebase-auth-compat.js"></script>
</head>
<body class="bg-[#0b0514] text-purple-50 min-h-screen font-sans">

  <!-- Mandatory Linux Store Update Modal (Runs Before Login) -->
  <div id="storeUpdateModal" class="hidden fixed inset-0 z-50 bg-black/80 flex items-center justify-center p-4">
    <div class="bg-[#160b29] border border-amber-500/60 rounded-2xl max-w-md w-full p-6 shadow-2xl">
      <h2 class="text-xl font-bold text-amber-300 mb-1">⚠️ Mandatory Store Update Required</h2>
      <p id="storeUpdVer" class="font-mono text-xs text-purple-300 mb-3"></p>
      <div id="storeUpdNotes" class="bg-[#0c0517] border border-purple-900 rounded-xl p-3 text-xs text-purple-100 mb-4 max-h-36 overflow-y-auto"></div>
      <button id="storeUpdBtn" onclick="runStoreUpdate()" class="w-full py-3 rounded-xl bg-emerald-500 hover:bg-emerald-400 text-black font-bold">
        ⬇ Update WYRMTOPIA Store Now
      </button>
    </div>
  </div>

  <!-- Auth Screen -->
  <div id="authView" class="min-h-screen flex items-center justify-center p-6">
    <div class="bg-[#160b29] border border-purple-800/80 rounded-3xl p-8 w-full max-w-md shadow-2xl">
      <div class="mb-6">
        <h1 class="text-2xl font-extrabold text-white">WYRMTOPIA Store</h1>
        <p class="text-xs text-emerald-400 font-mono mt-1">🐉 Kali Linux Edition • v''' + STORE_VERSION + r''' • Auto .EXE Compat Engine</p>
      </div>

      <div class="grid grid-cols-2 gap-2 mb-4">
        <button id="tabLogin" onclick="setAuthMode(false)" class="py-2 rounded-xl bg-purple-700 font-bold text-sm">Sign In</button>
        <button id="tabReg" onclick="setAuthMode(true)" class="py-2 rounded-xl bg-[#0c0517] text-purple-300 font-bold text-sm">Register</button>
      </div>

      <div id="authErr" class="text-xs text-rose-300 font-semibold mb-3 min-h-[16px]"></div>

      <input id="authUser" placeholder="Username" class="w-full mb-3 px-4 py-2.5 rounded-xl bg-[#0c0517] border border-purple-900 text-white text-sm" />
      <input id="authPass" type="password" placeholder="Password" class="w-full mb-3 px-4 py-2.5 rounded-xl bg-[#0c0517] border border-purple-900 text-white text-sm" />

      <select id="authRole" class="hidden w-full mb-3 px-4 py-2.5 rounded-xl bg-[#0c0517] border border-purple-900 text-white text-sm">
        <option value="player">Player (Download &amp; Play Games)</option>
        <option value="developer">Developer (Publish Games)</option>
        <option value="both">Both (Player + Developer)</option>
      </select>

      <button onclick="submitAuth()" class="w-full py-3 rounded-xl bg-purple-700 hover:bg-purple-600 font-bold text-sm mb-4">
        Sign In to WYRMTOPIA Store
      </button>

      <div class="text-center text-xs text-purple-400 mb-3">──────── OR ────────</div>

      <button onclick="googleSignIn()" class="w-full py-3 rounded-xl bg-[#261244] hover:bg-[#33195c] border border-fuchsia-500/70 font-bold text-sm">
        🌐 Continue with Google (Firebase Auth)
      </button>
    </div>
  </div>

  <!-- Main Store View -->
  <div id="storeView" class="hidden min-h-screen flex flex-col">
    <header class="bg-[#120822] border-b border-purple-900/70 px-6 py-4 flex flex-wrap items-center justify-between gap-4">
      <div>
        <h1 class="text-xl font-extrabold text-white">WYRMTOPIA Store <span class="text-xs font-mono text-emerald-400 ml-1">Kali Linux</span></h1>
        <p id="statusBar" class="text-xs text-emerald-400 mt-0.5">🛡️ WyrmShield Active • Delta Sync &amp; Auto Wine .EXE Runner Ready</p>
      </div>
      <div class="flex items-center gap-2">
        <span id="userBadge" class="px-3 py-2 rounded-xl bg-[#1c0d34] text-xs font-bold text-purple-100"></span>
        <button onclick="openSettings()" class="px-3 py-2 rounded-xl bg-[#3b176b] hover:bg-purple-700 text-xs font-bold">⚙️ Settings</button>
        <button onclick="loadGames()" class="px-3 py-2 rounded-xl bg-[#261244] hover:bg-purple-800 text-xs font-bold">🔄 Sync</button>
        <button onclick="logout()" class="px-3 py-2 rounded-xl bg-rose-700/80 hover:bg-rose-600 text-xs font-bold">Log Out</button>
      </div>
    </header>

    <div class="px-6 py-4 flex flex-wrap items-center justify-between gap-3">
      <div class="flex gap-2">
        <button id="fAll" onclick="setFilter('all')" class="px-4 py-2 rounded-xl bg-purple-700 text-xs font-bold">All Store Games</button>
        <button id="fInstalled" onclick="setFilter('installed')" class="px-4 py-2 rounded-xl bg-[#160b29] text-xs font-bold">Installed</button>
        <button id="fUpdates" onclick="setFilter('updates')" class="px-4 py-2 rounded-xl bg-[#160b29] text-xs font-bold">Updates (0)</button>
      </div>
      <input id="searchBox" oninput="renderGames()" placeholder="Search games..." class="px-4 py-2 rounded-xl bg-[#160b29] border border-purple-900 text-sm w-64" />
    </div>

    <div id="gamesGrid" class="px-6 pb-10 grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-5"></div>
  </div>

  <!-- Settings Modal -->
  <div id="settingsModal" class="hidden fixed inset-0 z-40 bg-black/75 flex items-center justify-center p-4">
    <div class="bg-[#160b29] border border-purple-800 rounded-2xl max-w-md w-full p-6">
      <h2 class="text-lg font-bold mb-4">⚙️ Account Settings &amp; Google Link</h2>
      <label class="text-xs text-purple-300">Account Role</label>
      <select id="setRole" class="w-full mt-1 mb-4 px-3 py-2 rounded-xl bg-[#0c0517] border border-purple-900 text-sm">
        <option value="player">Player</option>
        <option value="developer">Developer</option>
        <option value="both">Both</option>
      </select>
      <div class="bg-[#0c0517] border border-purple-900 rounded-xl p-4 mb-4">
        <div id="googleLinkStatus" class="text-xs font-bold mb-2"></div>
        <button onclick="linkGoogleAccount()" class="w-full py-2.5 rounded-xl bg-emerald-500 text-black font-bold text-xs">
          🌐 Link / Switch Google Account
        </button>
      </div>
      <div class="flex gap-2">
        <button onclick="closeSettings()" class="flex-1 py-2.5 rounded-xl bg-[#261244] text-sm font-bold">Close</button>
        <button onclick="saveSettings()" class="flex-1 py-2.5 rounded-xl bg-purple-700 text-sm font-bold">💾 Save</button>
      </div>
    </div>
  </div>

  <script>
    firebase.initializeApp({
      apiKey: "''' + FIREBASE_API_KEY + r'''",
      authDomain: "''' + FIREBASE_AUTH_DOMAIN + r'''"
    });

    let isRegister = false;
    let currentUser = null;
    let catalog = [];
    let installedMap = {};
    let currentFilter = "all";
    let pendingStoreUpdate = null;

    async function api(path, body) {
      const res = await fetch(path, body ? {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify(body)
      } : {});
      return await res.json();
    }

    function setAuthMode(reg) {
      isRegister = reg;
      document.getElementById("authRole").classList.toggle("hidden", !reg);
      document.getElementById("tabLogin").className = reg ? "py-2 rounded-xl bg-[#0c0517] text-purple-300 font-bold text-sm" : "py-2 rounded-xl bg-purple-700 font-bold text-sm";
      document.getElementById("tabReg").className = reg ? "py-2 rounded-xl bg-purple-700 font-bold text-sm" : "py-2 rounded-xl bg-[#0c0517] text-purple-300 font-bold text-sm";
    }

    async function submitAuth() {
      const username = document.getElementById("authUser").value.trim();
      const password = document.getElementById("authPass").value;
      const role = document.getElementById("authRole").value;
      const r = await api("/api/auth", { register: isRegister, username, password, role });
      if (!r.ok) {
        document.getElementById("authErr").textContent = r.error || "Login failed.";
        return;
      }
      enterStore(r.user);
    }

    async function googleSignIn() {
      try {
        const provider = new firebase.auth.GoogleAuthProvider();
        provider.setCustomParameters({ prompt: "select_account" });
        const result = await firebase.auth().signInWithPopup(provider);
        const email = result.user.email.toLowerCase();
        const displayName = result.user.displayName || email.split("@")[0];
        const r = await api("/api/auth/google", { email, displayName });
        if (r.ok) enterStore(r.user);
        else document.getElementById("authErr").textContent = r.error;
      } catch (e) {
        document.getElementById("authErr").textContent = e.message;
      }
    }

    async function enterStore(user) {
      currentUser = user;
      document.getElementById("authView").classList.add("hidden");
      document.getElementById("storeView").classList.remove("hidden");
      updateBadge();
      await loadGames();
    }

    function updateBadge() {
      if (!currentUser) return;
      const tag = currentUser.is_admin ? "ADMIN" : (currentUser.role || "PLAYER").toUpperCase();
      document.getElementById("userBadge").textContent = `${currentUser.is_admin ? "👑" : "👤"} ${currentUser.username} [${tag}]`;
    }

    async function logout() {
      await api("/api/logout", {});
      currentUser = null;
      document.getElementById("storeView").classList.add("hidden");
      document.getElementById("authView").classList.remove("hidden");
    }

    async function loadGames() {
      const r = await api("/api/catalog");
      catalog = r.games || [];
      installedMap = r.installed || {};
      const updCount = catalog.filter(g => installedMap[g.id] && installedMap[g.id] !== g.version).length;
      document.getElementById("fUpdates").textContent = `Updates (${updCount})`;
      renderGames();
    }

    function setFilter(f) {
      currentFilter = f;
      ["fAll", "fInstalled", "fUpdates"].forEach(id => document.getElementById(id).className = "px-4 py-2 rounded-xl bg-[#160b29] text-xs font-bold");
      const activeId = f === "all" ? "fAll" : (f === "installed" ? "fInstalled" : "fUpdates");
      document.getElementById(activeId).className = "px-4 py-2 rounded-xl bg-purple-700 text-xs font-bold";
      renderGames();
    }

    function renderGames() {
      const q = (document.getElementById("searchBox").value || "").toLowerCase();
      const grid = document.getElementById("gamesGrid");
      grid.innerHTML = "";

      const list = catalog.filter(g => {
        if (q && !(g.title || "").toLowerCase().includes(q) && !(g.author || "").toLowerCase().includes(q)) return false;
        const inst = installedMap[g.id];
        if (currentFilter === "installed" && !inst) return false;
        if (currentFilter === "updates" && (!inst || inst === g.version)) return false;
        return true;
      });

      list.forEach(g => {
        const instVer = installedMap[g.id];
        const hasUpd = instVer && instVer !== g.version;
        const card = document.createElement("div");
        card.className = "bg-[#160b29] border border-purple-900/80 rounded-2xl overflow-hidden flex flex-col justify-between p-4";
        card.innerHTML = `
          <div>
            <div class="h-36 bg-[#0c0517] rounded-xl mb-3 flex items-center justify-center overflow-hidden relative">
              ${g.cover && g.cover.startsWith("data:image") ? `<img src="${g.cover}" class="max-h-full object-contain" />` : `<span class="text-purple-500 font-mono text-xs">WYRMTOPIA</span>`}
              <span class="absolute top-2 right-2 px-2 py-0.5 rounded-md text-[11px] font-mono font-bold ${hasUpd ? "bg-amber-500 text-black" : "bg-purple-700 text-white"}">
                ${hasUpd ? "UPDATE v" + g.version : "v" + (g.version || "1.0.0")}
              </span>
            </div>
            <h3 class="font-bold text-base text-white truncate">${g.title}</h3>
            <p class="text-xs text-purple-300/80 mb-2">By ${g.author} • ${g.fileSize || "Verified Build"}</p>
            <p class="text-xs text-purple-200/75 line-clamp-2 mb-3">${g.description || ""}</p>
          </div>
          <div class="space-y-2">
            ${hasUpd
              ? `<button onclick="installGame('${g.id}', this)" class="w-full py-2.5 rounded-xl bg-amber-500 hover:bg-amber-400 text-black font-bold text-xs">⚡ Delta Update (v${instVer} → v${g.version})</button>`
              : instVer
                ? `<button onclick="playGame('${g.id}', this)" class="w-full py-2.5 rounded-xl bg-emerald-500 hover:bg-emerald-400 text-black font-bold text-xs">▶ PLAY ON LINUX (v${g.version})</button>
                   <button onclick="installGame('${g.id}', this)" class="w-full py-2 rounded-xl bg-[#261244] hover:bg-purple-800 text-purple-200 text-xs">🔧 Verify / Delta Repair</button>`
                : `<button onclick="installGame('${g.id}', this)" class="w-full py-2.5 rounded-xl bg-purple-700 hover:bg-purple-600 text-white font-bold text-xs">⬇ Install &amp; Auto-Configure for Linux (v${g.version})</button>`
            }
          </div>
        `;
        grid.appendChild(card);
      });
    }

    async function installGame(gameId, btn) {
      btn.disabled = true;
      btn.textContent = "⏳ Delta Syncing & Configuring Linux Runner...";
      document.getElementById("statusBar").textContent = "⏳ Downloading files & auto-configuring Wine/Linux wrapper...";
      const r = await api("/api/install", { gameId });
      if (r.ok) {
        document.getElementById("statusBar").textContent =
          `✓ Ready (${r.mode.toUpperCase()}): +${r.added} Added, ↻${r.replaced} Replaced, -${r.removed} Removed, =${r.unchanged} Unchanged.`;
        await loadGames();
      } else {
        alert("Install failed: " + r.error);
        btn.disabled = false;
      }
    }

    async function playGame(gameId, btn) {
      btn.disabled = true;
      btn.textContent = "⏳ Checking Version & Launching...";
      const r = await api("/api/launch", { gameId });
      if (r.needsUpdate) {
        await loadGames();
        alert(`Update required (v${r.latestVersion}) before playing. Click Delta Update first!`);
      } else if (r.ok) {
        document.getElementById("statusBar").textContent = "✓ " + r.message;
      } else {
        alert(r.error);
      }
      btn.disabled = false;
      renderGames();
    }

    function openSettings() {
      document.getElementById("setRole").value = currentUser.role || "player";
      document.getElementById("googleLinkStatus").textContent = currentUser.linkedGoogle
        ? "✓ Linked to Google: " + currentUser.linkedGoogle
        : "⚪ Not linked to Google yet.";
      document.getElementById("settingsModal").classList.remove("hidden");
    }

    function closeSettings() {
      document.getElementById("settingsModal").classList.add("hidden");
    }

    async function linkGoogleAccount() {
      try {
        const provider = new firebase.auth.GoogleAuthProvider();
        provider.setCustomParameters({ prompt: "select_account" });
        const result = await firebase.auth().signInWithPopup(provider);
        const r = await api("/api/settings/link-google", { email: result.user.email.toLowerCase() });
        if (r.ok) {
          currentUser = r.user;
          openSettings();
          updateBadge();
        }
      } catch (e) {
        alert(e.message);
      }
    }

    async function saveSettings() {
      const role = document.getElementById("setRole").value;
      const r = await api("/api/settings/save", { role });
      if (r.ok) {
        currentUser = r.user;
        updateBadge();
        closeSettings();
      }
    }

    async function runStoreUpdate() {
      const btn = document.getElementById("storeUpdBtn");
      btn.disabled = true;
      btn.textContent = "⏳ Updating Linux Client...";
      const r = await api("/api/store-update", { file_url: pendingStoreUpdate.file_url });
      if (!r.ok) {
        alert(r.error);
        btn.disabled = false;
      }
    }

    async function init() {
      const upd = await api("/api/check-store-update");
      if (upd.updateAvailable && upd.published) {
        pendingStoreUpdate = upd.published;
        document.getElementById("storeUpdVer").textContent = `Current: v${upd.currentVersion} → Required: v${upd.published.version}`;
        document.getElementById("storeUpdNotes").textContent = upd.published.release_notes || "New Linux store update available.";
        document.getElementById("storeUpdateModal").classList.remove("hidden");
        return;
      }
      const sess = await api("/api/session");
      if (sess.user) enterStore(sess.user);
    }

    init();
  </script>
</body>
</html>
'''


class StoreHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send_json(self, obj, code=200):
        data = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length <= 0:
            return {}
        return json.loads(self.rfile.read(length).decode("utf-8"))

    def _decorate_user(self, u):
        if not u:
            return None
        out = dict(u)
        out["linkedGoogle"] = get_linked_google(u.get("password", ""))
        return out

    def do_GET(self):
        if self.path == "/" or self.path.startswith("/?"):
            data = UI_HTML.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return

        if self.path == "/api/check-store-update":
            self._send_json(check_linux_store_update())
            return

        if self.path == "/api/session":
            self._send_json({"user": self._decorate_user(load_session())})
            return

        if self.path == "/api/catalog":
            u = load_session()
            try:
                games = supabase_req("/rest/v1/games?select=*&order=updatedAt.desc") or []
            except Exception:
                games = []
            inst = load_installed_map(u["username"]) if u else {}
            self._send_json({"games": games, "installed": inst})
            return

        self.send_error(404)

    def do_POST(self):
        body = self._read_json()

        if self.path == "/api/store-update":
            self._send_json(apply_linux_store_update(body.get("file_url", "")))
            return

        if self.path == "/api/logout":
            save_session(None)
            self._send_json({"ok": True})
            return

        if self.path == "/api/auth":
            username = (body.get("username") or "").strip()
            password = body.get("password") or ""
            role = body.get("role") or "player"
            if not username or not password:
                self._send_json({"ok": False, "error": "Username and password required."})
                return
            try:
                found = supabase_req(f"/rest/v1/store_users?username=ilike.{urllib.parse.quote(username)}&select=*") or []
                if body.get("register"):
                    if found:
                        self._send_json({"ok": False, "error": "Username already taken."})
                        return
                    new_u = {"username": username, "password": password, "role": role, "is_admin": False}
                    supabase_req("/rest/v1/store_users", method="POST", payload={"username": username, "password": password, "role": role})
                    save_session(new_u)
                    self._send_json({"ok": True, "user": self._decorate_user(new_u)})
                    return
                else:
                    if not found:
                        self._send_json({"ok": False, "error": "Account not found."})
                        return
                    if not verify_password(found[0].get("password", ""), password):
                        self._send_json({"ok": False, "error": "Incorrect password (or use Google Sign-In)."})
                        return
                    save_session(found[0])
                    self._send_json({"ok": True, "user": self._decorate_user(found[0])})
                    return
            except Exception as e:
                self._send_json({"ok": False, "error": str(e)})
                return

        if self.path == "/api/auth/google":
            email = (body.get("email") or "").strip().lower()
            display_name = re.sub(r"\s+", "", body.get("displayName") or email.split("@")[0])
            try:
                all_users = supabase_req("/rest/v1/store_users?select=*") or []
                for u in all_users:
                    if get_linked_google(u.get("password", "")) == email or (u.get("username") or "").lower() == email:
                        save_session(u)
                        self._send_json({"ok": True, "user": self._decorate_user(u)})
                        return
                new_u = {"username": display_name, "password": combine_password_and_google("", email), "role": "player", "is_admin": False}
                supabase_req("/rest/v1/store_users", method="POST", payload={"username": display_name, "password": new_u["password"], "role": "player"})
                save_session(new_u)
                self._send_json({"ok": True, "user": self._decorate_user(new_u)})
            except Exception as e:
                self._send_json({"ok": False, "error": str(e)})
            return

        if self.path == "/api/settings/link-google":
            u = load_session()
            email = (body.get("email") or "").strip().lower()
            if not u or not email:
                self._send_json({"ok": False, "error": "Not signed in."})
                return
            plain = get_plain_password(u.get("password", ""))
            combined = combine_password_and_google(plain, email)
            supabase_req(f"/rest/v1/store_users?username=ilike.{urllib.parse.quote(u['username'])}", method="PATCH", payload={"password": combined})
            u["password"] = combined
            save_session(u)
            self._send_json({"ok": True, "user": self._decorate_user(u)})
            return

        if self.path == "/api/settings/save":
            u = load_session()
            role = body.get("role") or "player"
            if not u:
                self._send_json({"ok": False})
                return
            supabase_req(f"/rest/v1/store_users?username=ilike.{urllib.parse.quote(u['username'])}", method="PATCH", payload={"role": role})
            u["role"] = role
            save_session(u)
            self._send_json({"ok": True, "user": self._decorate_user(u)})
            return

        if self.path == "/api/install":
            u = load_session()
            gid = body.get("gameId")
            try:
                rows = supabase_req(f"/rest/v1/games?id=eq.{urllib.parse.quote(gid)}&select=*&limit=1") or []
                if not rows:
                    self._send_json({"ok": False, "error": "Game not found."})
                    return
                res = install_or_delta_update_game(rows[0], u["username"])
                self._send_json(res)
            except Exception as e:
                self._send_json({"ok": False, "error": str(e)})
            return

        if self.path == "/api/launch":
            u = load_session()
            gid = body.get("gameId")
            try:
                rows = supabase_req(f"/rest/v1/games?id=eq.{urllib.parse.quote(gid)}&select=*&limit=1") or []
                if not rows:
                    self._send_json({"ok": False, "error": "Game not found."})
                    return
                g = rows[0]
                inst_ver = load_installed_map(u["username"]).get(gid)
                if inst_ver != g.get("version"):
                    self._send_json({"ok": False, "needsUpdate": True, "latestVersion": g.get("version")})
                    return
                self._send_json(launch_game(g))
            except Exception as e:
                self._send_json({"ok": False, "error": str(e)})
            return

        self.send_error(404)


def main():
    socketserver.ThreadingTCPServer.allow_reuse_address = True
    server = http.server.ThreadingHTTPServer(("127.0.0.1", STORE_PORT), StoreHandler)
    url = f"http://localhost:{STORE_PORT}/"
    print(f"WYRMTOPIA Store (Kali Linux) running at {url}")
    threading.Timer(0.5, lambda: open_app_window(url)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
PYEOF

chmod +x "$APP_DIR/wyrmtopia_store.py"
exec python3 "$APP_DIR/wyrmtopia_store.py"