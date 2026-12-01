#!/usr/bin/env bash
# =============================================================================
# rag-manager.sh - unified local RAG setup, ingestion, and search
#
# One workspace and one source configuration for setup, indexing, and retrieval.
# Source files are read-only; generated indexes live below WORKSPACE_ROOT.
#
# Usage:
#   chmod +x local-rag-manager.sh
#   ./local-rag-manager.sh
#   ./local-rag-manager.sh -s /path/to/notes
#   ./local-rag-manager.sh -w ~/my-rag-workspace
#   ./local-rag-manager.sh -c    # show status and exit
#   ./local-rag-manager.sh --web                         # web UI on localhost:8765
#   ./local-rag-manager.sh --web --network               # share on your local network
#   Optional password: create password.txt beside this script; restart to apply.
# =============================================================================
set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
LIB_DIR="$SCRIPT_DIR/lib"
WEB_SERVER="$LIB_DIR/rag_web.py"

# ----------------------------- Persistent config -----------------------------
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/rag-manager"
CONFIG_FILE="$CONFIG_DIR/config.json"
RECENT_FILE="$CONFIG_DIR/recent"

# Defaults (can be overridden by local JSON config, then CLI flags)
SOURCE_DIR_DEFAULT=""
WORKSPACE_ROOT_DEFAULT="$HOME/rag-workspace"

# ------------------------------- Colors --------------------------------------
if [ -t 1 ]; then
    R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[34m'; C=$'\e[36m'; W=$'\e[1m'; N=$'\e[0m'
else
    R=""; G=""; Y=""; B=""; C=""; W=""; N=""
fi

info()   { echo "${C}[*]${N} $*"; }
ok()     { echo "${G}[+]${N} $*"; }
warn()   { echo "${Y}[!]${N} $*"; }
err()    { echo "${R}[-]${N} $*" >&2; }
pause()  { echo; read -rp "Press Enter to return to the menu..." _; }
header() { echo; echo "${W}${B}=== $* ===${N}"; }

# ------------------------------ Path handling --------------------------------
normalize_path() {
    # Expand ~, convert Windows paths (C:\...) to /mnt/c/..., strip trailing slash
    local p="$1"
    p="${p/#\~/$HOME}"
    if [[ "$p" =~ ^[A-Za-z]:[\\/] ]]; then
        if command -v wslpath >/dev/null; then
            p="$(wslpath -u "$p" 2>/dev/null || echo "$p")"
        fi
    fi
    # Strip surrounding quotes if user pasted them
    p="${p%\"}"; p="${p#\"}"; p="${p%\'}"; p="${p#\'}"
    # Remove trailing slashes (but keep root)
    while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
    echo "$p"
}

load_config() {
    SOURCE_DIR="$SOURCE_DIR_DEFAULT"
    WORKSPACE_ROOT="$WORKSPACE_ROOT_DEFAULT"
    if [ -f "$CONFIG_FILE" ]; then
        if command -v python3 >/dev/null 2>&1; then
            local -a saved=()
            mapfile -t saved < <(python3 - "$CONFIG_FILE" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
    print(data.get("source_dir", ""))
    print(data.get("workspace_root", ""))
except Exception:
    print("")
    print("")
PY
)
            SOURCE_DIR="${saved[0]:-}"
            WORKSPACE_ROOT="${saved[1]:-$WORKSPACE_ROOT_DEFAULT}"
        fi
    fi
}

save_config() {
    mkdir -p "$CONFIG_DIR"
    if ! command -v python3 >/dev/null 2>&1; then
        err "Python 3 is required to save the local JSON settings. Install system prerequisites first."
        return 1
    fi
    RAG_SOURCE_DIR="$SOURCE_DIR" RAG_WORKSPACE_ROOT="$WORKSPACE_ROOT" python3 - "$CONFIG_FILE" <<'PY'
import json, os, sys
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump({"source_dir": os.environ.get("RAG_SOURCE_DIR", ""),
               "workspace_root": os.environ.get("RAG_WORKSPACE_ROOT", "")}, f, indent=2)
    f.write("\n")
PY
}

add_recent() {
    local p="$1"
    [ -z "$p" ] && return
    mkdir -p "$CONFIG_DIR"
    touch "$RECENT_FILE"
    { echo "$p"; grep -vxF "$p" "$RECENT_FILE"; } | head -n 10 > "$RECENT_FILE.tmp"
    mv "$RECENT_FILE.tmp" "$RECENT_FILE"
}

update_paths() {
    # Shared across projects (PyTorch is several GB, so install it once)
    VENV_DIR="$WORKSPACE_ROOT/venv"
    SCRIPTS_DIR="$WORKSPACE_ROOT/scripts"

    # Per-source-folder project directory
    if [ -n "$SOURCE_DIR" ]; then
        PROJECT_NAME="$(basename "$SOURCE_DIR")"
        PROJECT_NAME="${PROJECT_NAME//[^A-Za-z0-9._-]/_}"
        [ -z "$PROJECT_NAME" ] && PROJECT_NAME="default"
    else
        PROJECT_NAME="default"
    fi
    PROJECT_DIR="$WORKSPACE_ROOT/projects/$PROJECT_NAME"
    REPORTS_DIR="$PROJECT_DIR/reports"
    INDEX_DIR="$PROJECT_DIR/index"
}

ensure_dirs() {
    mkdir -p "$WORKSPACE_ROOT" "$SCRIPTS_DIR" "$REPORTS_DIR" "$INDEX_DIR"
}

need_source_dir() {
    ensure_source_configured
}

venv_python() {
    [ -x "$VENV_DIR/bin/python" ] && { echo "$VENV_DIR/bin/python"; return 0; }
    return 1
}

need_venv() {
    if ! venv_python >/dev/null; then
        err "Virtual environment not found at $VENV_DIR"
        warn "Run option 5 (create venv) first."
        return 1
    fi
    return 0
}

# ------------------------- Step state detection ------------------------------
# Every setup step (system packages, venv, PyTorch, RAG packages) is CHECKED
# first, so you always see what is already there. A step is in one state:
#   done     everything for this step is in place
#   partial  some parts are installed, some are missing
#   missing  nothing installed yet
#   broken   present but unusable (e.g. a venv whose python no longer runs)

SYSTEM_PKGS=(python3 python3-venv python3-pip python3-dev build-essential git curl wget pciutils)
TORCH_PKGS=(torch torchvision torchaudio)
# RAG-only libraries: these are what "undo" removes
RAG_PKGS_ONLY=(sentence-transformers chromadb markdown-it-py python-frontmatter pypdf rank-bm25 tiktoken mcp)
# General libs that PyTorch/torchvision use too: installed with RAG, kept on undo
RAG_PKGS_SHARED=(numpy tqdm pyyaml pillow)
RAG_PKGS_ALL=("${RAG_PKGS_ONLY[@]}" "${RAG_PKGS_SHARED[@]}")

FULL_SETUP_MODE=""      # "" (interactive), "skip" (only do what is missing), "force" (redo all)
ACTION=""               # result of choose_action: install | keep | redo | undo | cancel
TORCH_INDEX=""          # result of choose_torch_index
declare -A PKG_VER=()   # installed version of each tracked package in the venv

STATE_SYSTEM="missing"; DETAIL_SYSTEM=""
STATE_VENV="missing";   DETAIL_VENV=""
STATE_TORCH="missing";  DETAIL_TORCH=""
STATE_RAG="missing";    DETAIL_RAG=""

badge() {
    case "$1" in
        done)    echo "${G}[x]${N}" ;;
        partial) echo "${Y}[~]${N}" ;;
        broken)  echo "${R}[!]${N}" ;;
        *)       echo "[ ]" ;;
    esac
}

confirm() {
    # confirm "question" [default y|n]  -> returns 0 for yes
    local q="$1" def="${2:-n}" hint a
    if [ "$def" = "y" ]; then hint="[Y/n]"; else hint="[y/N]"; fi
    read -rp "$q $hint: " a || a=""
    a="${a:-$def}"
    [[ "$a" =~ ^[Yy]$ ]]
}

refresh_pkg_cache() {
    # One python call reads the installed version of every tracked package.
    PKG_VER=()
    local py out name ver
    py=$(venv_python) || return 0
    out=$("$py" -c '
import sys
from importlib.metadata import version, PackageNotFoundError
for n in sys.argv[1:]:
    try:
        print(n + "=" + version(n))
    except PackageNotFoundError:
        pass
' "${TORCH_PKGS[@]}" "${RAG_PKGS_ALL[@]}" 2>/dev/null) || return 0
    while IFS='=' read -r name ver; do
        if [ -n "$name" ]; then PKG_VER["$name"]="$ver"; fi
    done <<< "$out"
}

check_system() {
    if ! command -v dpkg-query >/dev/null; then
        STATE_SYSTEM="missing"; DETAIL_SYSTEM="apt/dpkg not available (not Debian/Ubuntu)"; return
    fi
    local p missing=()
    for p in "${SYSTEM_PKGS[@]}"; do
        dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
    done
    local total=${#SYSTEM_PKGS[@]}
    local have=$(( total - ${#missing[@]} ))
    if [ "${#missing[@]}" -eq 0 ]; then
        STATE_SYSTEM="done"; DETAIL_SYSTEM="all $total packages installed"
    elif [ "$have" -eq 0 ]; then
        STATE_SYSTEM="missing"; DETAIL_SYSTEM="none of the $total packages installed"
    else
        STATE_SYSTEM="partial"; DETAIL_SYSTEM="missing: ${missing[*]}"
    fi
}

check_venv() {
    if [ ! -e "$VENV_DIR" ]; then
        STATE_VENV="missing"; DETAIL_VENV="not created"; return
    fi
    if [ -x "$VENV_DIR/bin/python" ] && "$VENV_DIR/bin/python" -m pip --version >/dev/null 2>&1; then
        STATE_VENV="done"; DETAIL_VENV="$("$VENV_DIR/bin/python" --version 2>&1)"
    else
        STATE_VENV="broken"; DETAIL_VENV="folder exists but python/pip will not run"
    fi
}

torch_build_label() {
    local v="${PKG_VER[torch]:-}"
    case "$v" in
        "")    echo "" ;;
        *+cpu) echo "CPU build" ;;
        *+cu*) echo "CUDA build ${v##*+}" ;;
        *+*)   echo "build ${v##*+}" ;;
        *)     echo "default PyPI wheel" ;;
    esac
}

check_torch() {
    if [ "$STATE_VENV" != "done" ]; then
        STATE_TORCH="missing"; DETAIL_TORCH="needs a working venv first"; return
    fi
    local p have=0 missing=()
    for p in "${TORCH_PKGS[@]}"; do
        if [ -n "${PKG_VER[$p]:-}" ]; then have=$((have + 1)); else missing+=("$p"); fi
    done
    if [ "$have" -eq "${#TORCH_PKGS[@]}" ]; then
        STATE_TORCH="done"; DETAIL_TORCH="torch ${PKG_VER[torch]} ($(torch_build_label))"
    elif [ "$have" -eq 0 ]; then
        STATE_TORCH="missing"; DETAIL_TORCH="not installed"
    else
        STATE_TORCH="partial"; DETAIL_TORCH="missing: ${missing[*]}"
    fi
}

check_rag() {
    if [ "$STATE_VENV" != "done" ]; then
        STATE_RAG="missing"; DETAIL_RAG="needs a working venv first"; return
    fi
    local p have_only=0 missing=()
    for p in "${RAG_PKGS_ALL[@]}"; do
        if [ -z "${PKG_VER[$p]:-}" ]; then missing+=("$p"); fi
    done
    for p in "${RAG_PKGS_ONLY[@]}"; do
        if [ -n "${PKG_VER[$p]:-}" ]; then have_only=$((have_only + 1)); fi
    done
    if [ "${#missing[@]}" -eq 0 ]; then
        STATE_RAG="done"; DETAIL_RAG="all ${#RAG_PKGS_ALL[@]} packages installed"
    elif [ "$have_only" -eq 0 ]; then
        STATE_RAG="missing"; DETAIL_RAG="not installed"
    else
        STATE_RAG="partial"; DETAIL_RAG="missing: ${missing[*]}"
    fi
}

refresh_state() {
    check_system
    check_venv
    if [ "$STATE_VENV" = "done" ]; then refresh_pkg_cache; else PKG_VER=(); fi
    check_torch
    check_rag
}

print_checklist() {
    printf '+%-4s+%-24s+%-62s+\n' '----' '------------------------' '--------------------------------------------------------------'
    printf '| %-2s | %-22s | %-60s |\n' 'OK' 'Component' 'Status'
    printf '+%-4s+%-24s+%-62s+\n' '----' '------------------------' '--------------------------------------------------------------'
    printf '| %-2s | %-22s | %-60s |\n' "$(badge "$STATE_SYSTEM")" "System prerequisites" "$DETAIL_SYSTEM"
    printf '| %-2s | %-22s | %-60s |\n' "$(badge "$STATE_VENV")" "Python venv" "$DETAIL_VENV"
    printf '| %-2s | %-22s | %-60s |\n' "$(badge "$STATE_TORCH")" "PyTorch" "$DETAIL_TORCH"
    printf '| %-2s | %-22s | %-60s |\n' "$(badge "$STATE_RAG")" "RAG packages" "$DETAIL_RAG"
    printf '+%-4s+%-24s+%-62s+\n' '----' '------------------------' '--------------------------------------------------------------'
    echo "Legend: [x] done   [~] partial   [ ] not installed   [!] broken"
}

# choose_action <label> <state> <detail> <can_undo yes|no> <redo text> <undo text / reason>
# Looks at the state of a step and decides what to do. Sets $ACTION to:
#   install  do the step (nothing there yet, or finish a partial one)
#   keep     already done, leave it alone
#   redo     tear it down and do it again (this is also how you "try different")
#   undo     remove it
#   cancel   do nothing
choose_action() {
    local label="$1" state="$2" detail="$3" can_undo="$4" redo_label="$5" undo_label="$6"
    ACTION="install"
    [ "$state" = "missing" ] && return 0

    # Non-interactive decisions while running "full setup"
    if [ "$FULL_SETUP_MODE" = "force" ]; then
        ACTION="redo"; return 0
    elif [ "$FULL_SETUP_MODE" = "skip" ]; then
        case "$state" in
            done)    ok   "$label: already done ($detail) - skipping."; ACTION="keep" ;;
            partial) info "$label: incomplete ($detail) - completing it."; ACTION="install" ;;
            broken)  warn "$label: broken ($detail) - rebuilding it."; ACTION="redo" ;;
        esac
        return 0
    fi

    local default="k" a
    echo
    case "$state" in
        done)    ok   "$label is already set up: $detail"; default="k" ;;
        partial) warn "$label is only partly set up: $detail"; default="i" ;;
        broken)  err  "$label looks broken: $detail"; default="r" ;;
    esac
    echo "What would you like to do?"
    [ "$state" = "done" ]    && echo "  k) Keep it as it is (skip)"
    [ "$state" = "partial" ] && echo "  i) Complete it (install what is missing)"
    echo "  r) $redo_label"
    if [ "$can_undo" = "yes" ]; then
        echo "  u) $undo_label"
    else
        echo "     (undo is not offered: $undo_label)"
    fi
    echo "  c) Cancel"
    read -rp "Choice [$default]: " a || a="c"
    a="${a:-$default}"
    case "${a,,}" in
        k) ACTION="keep" ;;
        i) ACTION="install" ;;
        r) ACTION="redo" ;;
        u) if [ "$can_undo" = "yes" ]; then
               ACTION="undo"
           else
               warn "Undo is not offered for this step."; ACTION="cancel"
           fi ;;
        c|0) ACTION="cancel" ;;
        *) warn "Unknown choice - doing nothing."; ACTION="cancel" ;;
    esac
}

remove_venv() {
    # Refuses to delete anything that does not look like a Python venv.
    [ -e "$VENV_DIR" ] || return 0
    if [ ! -f "$VENV_DIR/pyvenv.cfg" ]; then
        err "$VENV_DIR does not look like a Python venv (no pyvenv.cfg). Not deleting it."
        err "If you are sure, remove it by hand and run this step again."
        return 1
    fi
    rm -rf "$VENV_DIR"
}

# ------------------------- Select / change source folder ---------------------
select_source_dir() {
    header "SELECT SOURCE FOLDER"
    echo "Current: ${SOURCE_DIR:-<none>}"
    echo

    local -a recents=()
    if [ -s "$RECENT_FILE" ]; then
        while IFS= read -r line; do recents+=("$line"); done < "$RECENT_FILE"
        echo "Recent folders:"
        local i=1
        for r in "${recents[@]}"; do
            echo "  $i) $r"
            i=$((i + 1))
        done
        echo
    fi

    echo "Enter a number from the list, a new path (Linux or Windows style),"
    echo "or press Enter to keep the current folder."
    echo
    echo "Examples:"
    echo "  WSL path of a Windows folder : /mnt/c/Users/you/Documents/notes"
    echo "  Windows-style path           : C:\\Users\\you\\Documents\\notes"
    echo "  Linux home folder            : ~/notes"
    echo
    read -rp "> " input
    [ -z "$input" ] && return

    local newdir
    if [[ "$input" =~ ^[0-9]+$ ]] && [ "$input" -ge 1 ] && [ "$input" -le "${#recents[@]}" ]; then
        newdir="${recents[$((input - 1))]}"
    else
        newdir="$(normalize_path "$input")"
    fi

    if [ ! -d "$newdir" ]; then
        err "Not a directory: $newdir"
        return
    fi

    SOURCE_DIR="$(cd "$newdir" && pwd)"
    update_paths
    ensure_dirs
    add_recent "$SOURCE_DIR"
    save_config
    ok "Source folder set to: $SOURCE_DIR"
    ok "Project workspace:   $PROJECT_DIR"
}

ensure_source_configured() {
    if [[ -n "$SOURCE_DIR" && -d "$SOURCE_DIR" ]]; then
        refresh_paths
        return 0
    fi

    if [[ -n "$SOURCE_DIR" ]]; then
        warn "The saved source folder is unavailable: $SOURCE_DIR"
    else
        info "Choose the folder that contains the files you want to index."
    fi
    select_source_dir

    if [[ -n "$SOURCE_DIR" && -d "$SOURCE_DIR" ]]; then
        refresh_paths
        save_config
        return 0
    fi

    warn "No source folder selected. This action was cancelled; you are still in the manager."
    return 1
}

# ----------------------------- 1. Quick inventory ----------------------------
quick_inventory() {
    header "QUICK INVENTORY"
    ensure_source_configured || return 0
    local md_count total_size
    md_count=$(find "$SOURCE_DIR" -type f -iname '*.md' -not -path '*/.git/*' -not -path '*/.obsidian/*' | wc -l)
    total_size=$(du -sh "$SOURCE_DIR" 2>/dev/null | awk '{print $1}')
    printf '+%-24s+%-72s+\n' '------------------------' '------------------------------------------------------------------------'
    printf '| %-22s | %-70s |\n' 'Metric' 'Value'
    printf '+%-24s+%-72s+\n' '------------------------' '------------------------------------------------------------------------'
    printf '| %-22s | %-70s |\n' 'Source folder' "$SOURCE_DIR"
    printf '| %-22s | %-70s |\n' 'Markdown files' "$md_count"
    printf '| %-22s | %-70s |\n' 'Total folder size' "${total_size:-unknown}"
    printf '+%-24s+%-72s+\n' '------------------------' '------------------------------------------------------------------------'

    echo
    echo "LARGEST MARKDOWN FILES (TOP 15)"
    printf '+%-12s+%-84s+\n' '------------' '------------------------------------------------------------------------------------'
    printf '| %-10s | %-82s |\n' 'Size' 'File'
    printf '+%-12s+%-84s+\n' '------------' '------------------------------------------------------------------------------------'
    while IFS=$'\t' read -r size file; do
        [[ -z "$file" ]] && continue
        local human_size
        human_size=$(numfmt --to=iec --suffix=B "$size" 2>/dev/null || printf '%s B' "$size")
        printf '| %-10s | %-82s |\n' "$human_size" "${file:0:82}"
    done < <(find "$SOURCE_DIR" -type f -iname '*.md' -not -path '*/.git/*' -not -path '*/.obsidian/*' \
        -printf '%s\t%p\n' | sort -nr | head -n 15)
    printf '+%-12s+%-84s+\n' '------------' '------------------------------------------------------------------------------------'
}

# ----------------------------- 2. Deep inventory -----------------------------
deep_inventory() {
    header "DEEP INVENTORY"
    ensure_source_configured || return 0

    echo
    echo "LARGEST FILES (TOP 20)"
    printf '+%-12s+%-84s+\n' '------------' '------------------------------------------------------------------------------------'
    printf '| %-10s | %-82s |\n' 'Size' 'File'
    printf '+%-12s+%-84s+\n' '------------' '------------------------------------------------------------------------------------'
    while IFS=$'\t' read -r size file; do
        [[ -z "$file" ]] && continue
        local human_size
        human_size=$(numfmt --to=iec --suffix=B "$size" 2>/dev/null || printf '%s B' "$size")
        printf '| %-10s | %-82s |\n' "$human_size" "${file:0:82}"
    done < <(find "$SOURCE_DIR" -type f -not -path '*/.git/*' -printf '%s\t%p\n' | sort -nr | head -n 20)
    printf '+%-12s+%-84s+\n' '------------' '------------------------------------------------------------------------------------'

    echo
    echo "=== 2. FILE TYPES ==="
    find "$SOURCE_DIR" -type f -not -path '*/.git/*' | awk '
    {
        name=$0
        sub(/^.*\//, "", name)
        if (name !~ /\./) ext="[no extension]"
        else {
            sub(/^.*\./, "", name)
            ext="." tolower(name)
        }
        count[ext]++
    }
    END {
        for (ext in count)
            printf "%s\t%d\n", ext, count[ext]
    }' | sort -k2,2nr > "$REPORTS_DIR/inventory_extensions.tsv"
    printf '+%-24s+%-12s+\n' '------------------------' '------------'
    printf '| %-22s | %-10s |\n' 'File type' 'Files'
    printf '+%-24s+%-12s+\n' '------------------------' '------------'
    while IFS=$'\t' read -r ext count; do
        printf '| %-22s | %10s |\n' "${ext:0:22}" "$count"
    done < "$REPORTS_DIR/inventory_extensions.tsv"
    printf '+%-24s+%-12s+\n' '------------------------' '------------'

    echo
    echo "MARKDOWN FILES (TOP 30 BY SIZE)"
    printf '+%-12s+%-14s+%-66s+\n' '------------' '--------------' '------------------------------------------------------------------'
    printf '| %-10s | %-12s | %-64s |\n' 'Lines' 'Size' 'File'
    printf '+%-12s+%-14s+%-66s+\n' '------------' '--------------' '------------------------------------------------------------------'
    find "$SOURCE_DIR" -type f -iname '*.md' -not -path '*/.git/*' -not -path '*/.obsidian/*' \
        | while IFS= read -r file; do
            stats=$(wc -lc < "$file" | awk '{print $1"\t"$2}')
            printf '%s\t%s\t%s\n' "${stats%%$'\t'*}" "${stats#*$'\t'}" "$file"
        done | sort -k2,2nr | head -n 30 | while IFS=$'\t' read -r lines bytes file; do
            [[ -z "$file" ]] && continue
            printf '| %-10s | %-12s | %-64s |\n' "$lines" "$(numfmt --to=iec --suffix=B "$bytes" 2>/dev/null || printf '%s B' "$bytes")" "${file:0:64}"
        done

    echo
    echo "SUBDIRECTORIES"
    printf '+%-88s+\n' '----------------------------------------------------------------------------------------'
    printf '| %-86s |\n' 'Directory'
    printf '+%-88s+\n' '----------------------------------------------------------------------------------------'
    find "$SOURCE_DIR" -type d -not -path '*/.git*' -not -path '*/.obsidian*' | sort | head -n 100 | while IFS= read -r dir; do
        printf '| %-86s |\n' "${dir:0:86}"
    done
    printf '+%-88s+\n' '----------------------------------------------------------------------------------------'

    echo
    echo "=== INVENTORY COMPLETE ==="
}

# ----------------------------- 3. Asset audit --------------------------------
write_audit_script() {
    ensure_dirs
    cat > "$SCRIPTS_DIR/audit_assets.py" <<'PY'
#!/usr/bin/env python3
"""Read-only audit of a Markdown notes folder (Obsidian-style or plain).

Environment variables:
  SOURCE_DIR   folder to audit (required)
  REPORT_PATH  where to write the JSON report (required)
"""

import json
import os
import re
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(os.environ.get("SOURCE_DIR", "")).expanduser()
OUT = Path(os.environ.get("REPORT_PATH", "asset_audit.json"))

IMAGE_EXTENSIONS = {".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".svg", ".tiff"}
SKIP_DIRS = {".obsidian", ".git"}

EMBED_PATTERN = re.compile(r"!\[\[([^\]]+)\]\]")
MARKDOWN_IMAGE_PATTERN = re.compile(r"!\[[^\]]*\]\(([^)]+)\)")


def skipped(path):
    return any(part in SKIP_DIRS for part in path.parts)


def build_name_index(files):
    index = {}
    for p in files:
        index.setdefault(p.name, []).append(p)
    return index


def resolve_embed(target, markdown_file, root, name_index):
    target = target.split("|", 1)[0].strip()
    target = target.split("#", 1)[0].strip()
    if not target:
        return None

    candidate = Path(target)
    candidates = []
    if candidate.is_absolute():
        candidates.append(candidate)
    else:
        candidates.append(markdown_file.parent / candidate)
        candidates.append(root / candidate)

    for path in candidates:
        if path.is_file():
            return path.resolve()

    # Obsidian can resolve files by name alone.
    matches = name_index.get(candidate.name, [])
    if len(matches) == 1:
        return matches[0].resolve()
    return None


def main():
    if not ROOT.is_dir():
        print(f"ERROR: Source directory does not exist: {ROOT}")
        sys.exit(1)

    all_files = [p for p in ROOT.rglob("*") if p.is_file() and not skipped(p)]
    markdown_files = sorted(p for p in all_files if p.suffix.lower() == ".md")
    json_files = sorted(p for p in all_files if p.suffix.lower() == ".json")
    images = [p.resolve() for p in all_files if p.suffix.lower() in IMAGE_EXTENSIONS]
    name_index = build_name_index(all_files)

    used_images = set()
    missing = []
    embed_count = 0
    md_image_count = 0
    invalid_json = []

    for md_file in markdown_files:
        content = md_file.read_text(encoding="utf-8", errors="replace")

        for match in EMBED_PATTERN.findall(content):
            embed_count += 1
            resolved = resolve_embed(match, md_file, ROOT, name_index)
            if resolved:
                used_images.add(resolved)
            else:
                missing.append({"source": str(md_file.relative_to(ROOT)), "target": match})

        for target in MARKDOWN_IMAGE_PATTERN.findall(content):
            md_image_count += 1
            if target.startswith(("http://", "https://", "data:")):
                continue
            target = target.split("#", 1)[0].strip().strip("<>")
            resolved = resolve_embed(target, md_file, ROOT, name_index)
            if resolved:
                used_images.add(resolved)
            else:
                missing.append({"source": str(md_file.relative_to(ROOT)), "target": target})

    for jf in json_files:
        try:
            with jf.open("r", encoding="utf-8") as f:
                json.load(f)
        except Exception as exc:
            invalid_json.append({"file": str(jf.relative_to(ROOT)), "error": str(exc)})

    ext_counts = Counter(p.suffix.lower() or "[no extension]" for p in all_files)
    unused = sorted(str(p.relative_to(ROOT)) for p in images if p not in used_images)

    report = {
        "source_directory": str(ROOT),
        "file_count": len(all_files),
        "markdown_count": len(markdown_files),
        "json_count": len(json_files),
        "image_count": len(images),
        "obsidian_embed_count": embed_count,
        "markdown_image_reference_count": md_image_count,
        "resolved_image_count": len(used_images),
        "unused_image_count": len(unused),
        "missing_references": missing,
        "unused_images": unused,
        "invalid_json": invalid_json,
        "extension_counts": dict(ext_counts),
    }

    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")

    print("ASSET AUDIT SUMMARY")
    summary_rows = [
        ("Source folder", str(ROOT)), ("Total files", f"{len(all_files):,}"),
        ("Markdown files", f"{len(markdown_files):,}"), ("JSON files", f"{len(json_files):,}"),
        ("Image files", f"{len(images):,}"), ("Obsidian embeds", f"{embed_count:,}"),
        ("Markdown image references", f"{md_image_count:,}"),
        ("Resolved unique images", f"{len(used_images):,}"), ("Unused images", f"{len(unused):,}"),
        ("Missing references", f"{len(missing):,}"), ("Invalid JSON files", f"{len(invalid_json):,}"),
    ]
    print("+----------------------------+" + "-" * 72 + "+")
    print(f"| {'Metric':<26} | {'Value':<70} |")
    print("+----------------------------+" + "-" * 72 + "+")
    for label, value in summary_rows:
        print(f"| {label:<26} | {value[:70]:<70} |")
    print("+----------------------------+" + "-" * 72 + "+")

    print("\nFILE EXTENSIONS")
    print("+----------------------------+------------+")
    print(f"| {'Extension':<26} | {'Files':>10} |")
    print("+----------------------------+------------+")
    for ext, count in sorted(ext_counts.items(), key=lambda item: (-item[1], item[0])):
        print(f"| {ext[:26]:<26} | {count:>10,} |")
    print("+----------------------------+------------+")

    if missing:
        print("\nMISSING REFERENCES")
        print("+------------------------------------------+" + "-" * 66 + "+")
        print(f"| {'Source file':<40} | {'Missing target':<64} |")
        print("+------------------------------------------+" + "-" * 66 + "+")
        for item in missing:
            print(f"| {item['source'][:40]:<40} | {item['target'][:64]:<64} |")
        print("+------------------------------------------+" + "-" * 66 + "+")

    if invalid_json:
        print("\nINVALID JSON")
        print("+------------------------------------------+" + "-" * 66 + "+")
        print(f"| {'File':<40} | {'Error':<64} |")
        print("+------------------------------------------+" + "-" * 66 + "+")
        for item in invalid_json:
            print(f"| {item['file'][:40]:<40} | {item['error'][:64]:<64} |")
        print("+------------------------------------------+" + "-" * 66 + "+")

    print(f"\nFull report: {OUT}")
    print("\nAudit completed. Source files were not modified.")


if __name__ == "__main__":
    main()
PY
    chmod +x "$SCRIPTS_DIR/audit_assets.py"
}

run_audit() {
    header "ASSET AUDIT (read-only)"
    ensure_source_configured || return 0
    write_audit_script
    local py
    if py=$(venv_python); then
        info "Using venv python"
    else
        py=$(command -v python3 || true)
        [ -z "$py" ] && { err "python3 not found. Run option 4 first."; return; }
        info "Using system python3 (the audit needs no extra packages)"
    fi
    SOURCE_DIR="$SOURCE_DIR" REPORT_PATH="$REPORTS_DIR/asset_audit.json" \
        "$py" "$SCRIPTS_DIR/audit_assets.py"
}

# ----------------------------- 4. System packages ----------------------------
install_system_packages() {
    header "SYSTEM PREREQUISITES"
    if ! command -v apt-get >/dev/null; then
        err "apt-get not found. This option targets Kali/Debian/Ubuntu."
        return
    fi
    check_system
    if [ "$FULL_SETUP_MODE" = "force" ] && [ "$STATE_SYSTEM" = "done" ]; then
        ok "System prerequisites already installed - nothing to rebuild here."
        return
    fi
    choose_action "System prerequisites" "$STATE_SYSTEM" "$DETAIL_SYSTEM" no \
        "Re-run apt install (repairs / updates these packages)" \
        "python3, git, curl, ... are shared with Kali itself; removing them could break the system"
    case "$ACTION" in
        keep|cancel|undo) info "Leaving system packages as they are."; return ;;
    esac

    local SUDO=""
    if [ "$(id -u)" -ne 0 ]; then
        command -v sudo >/dev/null || { err "sudo not available and not running as root."; return; }
        SUDO="sudo"
    fi
    info "Updating package lists..."
    $SUDO apt-get update || warn "apt update reported problems; continuing."
    info "Installing: ${SYSTEM_PKGS[*]}"
    $SUDO apt-get install -y "${SYSTEM_PKGS[@]}"
    check_system
    if [ "$STATE_SYSTEM" = "done" ]; then
        ok "System prerequisites installed."
    else
        warn "Still not complete: $DETAIL_SYSTEM"
    fi
    python3 --version
}

# ----------------------------- 5. Create venv --------------------------------
create_venv() {
    header "PYTHON VIRTUAL ENVIRONMENT"
    ensure_dirs
    check_venv
    if ! command -v python3 >/dev/null; then
        err "python3 missing. Run option 4 first."
        return
    fi
    choose_action "Python venv" "$STATE_VENV" "$DETAIL_VENV ($VENV_DIR)" yes \
        "Recreate from scratch (also removes PyTorch + RAG packages inside it)" \
        "Delete the venv (also removes PyTorch + RAG packages inside it)"
    case "$ACTION" in
        keep|cancel)
            info "Leaving the venv as it is."
            return ;;
        undo)
            confirm "Delete $VENV_DIR and everything installed in it?" n || { info "Cancelled."; return; }
            remove_venv && ok "Venv removed." || err "Venv was not removed."
            return ;;
        redo)
            if [ "$STATE_VENV" != "broken" ] && [ -z "$FULL_SETUP_MODE" ]; then
                confirm "Delete $VENV_DIR and rebuild it? PyTorch and RAG packages must be reinstalled afterwards." n \
                    || { info "Cancelled."; return; }
            fi
            remove_venv || return ;;
    esac

    if ! python3 -m venv "$VENV_DIR"; then
        err "venv creation failed. Install python3-venv (option 4) and retry."
        return
    fi
    "$VENV_DIR/bin/python" -m pip install --upgrade pip setuptools wheel
    ok "Venv created: $VENV_DIR"
    echo "Activate manually with:  source \"$VENV_DIR/bin/activate\""
}

# ----------------------------- 6. PyTorch ------------------------------------
choose_torch_index() {
    # Asks which PyTorch build to use. Sets TORCH_INDEX; returns 1 if cancelled.
    TORCH_INDEX=""
    local has_gpu="no"
    if command -v nvidia-smi >/dev/null && nvidia-smi >/dev/null 2>&1; then
        has_gpu="yes"
        ok "NVIDIA GPU visible in WSL:"
        nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader
    else
        warn "nvidia-smi not working in WSL. Install/update the NVIDIA driver on WINDOWS"
        warn "(do not install a Linux NVIDIA driver inside WSL). CPU build is the safe choice."
    fi
    if [ -n "${PKG_VER[torch]:-}" ]; then
        info "Currently installed: torch ${PKG_VER[torch]} ($(torch_build_label))"
    fi

    # Default: CUDA 12.8 when an NVIDIA GPU is visible, otherwise CPU only
    local def="1"; [ "$has_gpu" = "yes" ] && def="2"
    local d1="" d2=""
    [ "$def" = "1" ] && d1="   <-- DEFAULT (press Enter)"
    [ "$def" = "2" ] && d2="   <-- DEFAULT (press Enter)"

    echo
    echo "Choose PyTorch build:"
    echo "  1) CPU only${d1}"
    echo "  2) CUDA 12.8 wheels  (cu128)${d2}"
    echo "  3) CUDA 12.6 wheels  (cu126)"
    echo "  4) Custom index suffix (e.g. cu130) - see https://pytorch.org/get-started/locally/"
    echo "  5) Default PyPI wheel (no custom index)"
    echo "  0) Cancel"
    local sel suf
    read -rp "Selection [$def]: " sel
    sel="${sel:-$def}"

    case "$sel" in
        1) TORCH_INDEX="https://download.pytorch.org/whl/cpu" ;;
        2) TORCH_INDEX="https://download.pytorch.org/whl/cu128" ;;
        3) TORCH_INDEX="https://download.pytorch.org/whl/cu126" ;;
        4) read -rp "Index suffix: " suf
           [ -z "$suf" ] && { warn "Nothing entered."; return 1; }
           TORCH_INDEX="https://download.pytorch.org/whl/$suf" ;;
        5) TORCH_INDEX="" ;;
        0) return 1 ;;
        *) warn "Invalid selection."; return 1 ;;
    esac
    return 0
}

uninstall_pytorch() {
    # Removes torch/torchvision/torchaudio AND the CUDA runtime wheels (nvidia-*,
    # triton) that came with them; otherwise several GB stay behind and old CUDA
    # libs can get mixed with a new build.
    local py extras
    py=$(venv_python) || { err "No venv python found."; return 1; }
    extras=$("$py" -c '
from importlib.metadata import distributions
names = set()
for d in distributions():
    n = (d.metadata["Name"] or "").lower()
    if (n.startswith("nvidia-") and n != "nvidia-ml-py") or n in ("triton", "pytorch-triton"):
        names.add(n)
print(" ".join(sorted(names)))
' 2>/dev/null)
    info "Uninstalling: ${TORCH_PKGS[*]} ${extras}"
    # $extras is intentionally unquoted: it is a space-separated package list
    # shellcheck disable=SC2086
    "$py" -m pip uninstall -y "${TORCH_PKGS[@]}" $extras
}

install_pytorch() {
    header "PYTORCH"
    need_venv || return
    refresh_state
    choose_action "PyTorch" "$STATE_TORCH" "$DETAIL_TORCH" yes \
        "Reinstall / switch build (CPU <-> CUDA, another CUDA version, ...)" \
        "Uninstall PyTorch (torch, torchvision, torchaudio + their CUDA runtime libs)"
    case "$ACTION" in
        keep|cancel)
            info "Leaving PyTorch as it is."
            return ;;
        undo)
            if uninstall_pytorch; then ok "PyTorch removed."; else err "PyTorch removal reported errors."; fi
            return ;;
    esac

    # A half-installed set (e.g. torch without torchvision) is rebuilt as a whole,
    # so that different builds never get mixed.
    [ "$STATE_TORCH" = "partial" ] && ACTION="redo"

    # Ask for the build BEFORE removing anything, so Cancel keeps what you have.
    choose_torch_index || { info "Cancelled - nothing was changed."; return; }

    if [ "$ACTION" = "redo" ]; then
        uninstall_pytorch || { err "Could not remove the old PyTorch; aborting."; return; }
    fi

    info "Installing torch, torchvision, torchaudio (this can be several GB; pip caches wheels, so repeats are faster)..."
    local rc
    if [ -n "$TORCH_INDEX" ]; then
        "$VENV_DIR/bin/python" -m pip install torch torchvision torchaudio --index-url "$TORCH_INDEX"
        rc=$?
    else
        "$VENV_DIR/bin/python" -m pip install torch torchvision torchaudio
        rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        ok "PyTorch installed."
        refresh_state
        gpu_check
    else
        err "PyTorch installation failed."
        [ "$ACTION" = "redo" ] && warn "The previous PyTorch was removed first. Run this step again to retry."
    fi
}

# ----------------------------- 7. RAG packages -------------------------------
uninstall_rag_packages() {
    local py
    py=$(venv_python) || { err "No venv python found."; return 1; }
    info "Uninstalling: ${RAG_PKGS_ONLY[*]}"
    "$py" -m pip uninstall -y "${RAG_PKGS_ONLY[@]}"
}

ensure_torch_before_rag() {
    # sentence-transformers needs torch. If torch is missing, pip would fetch its
    # own default build (multi-GB), bypassing the CPU/CUDA choice made in step 6.
    [ "$STATE_TORCH" = "done" ] && return 0
    warn "PyTorch is not (fully) installed in the venv."
    warn "Installing sentence-transformers now would make pip download its own default PyTorch."
    if [ -n "$FULL_SETUP_MODE" ]; then
        warn "Skipping RAG packages because the PyTorch step did not complete."
        return 1
    fi
    if confirm "Choose and install PyTorch first (recommended)?" y; then
        install_pytorch
        refresh_state
        [ "$STATE_TORCH" = "done" ] && return 0
    fi
    confirm "Install the RAG packages anyway?" n
}

install_rag_packages() {
    header "RAG PACKAGES"
    need_venv || return
    refresh_state
    choose_action "RAG packages" "$STATE_RAG" "$DETAIL_RAG" yes \
        "Reinstall (remove the RAG libraries, then install them again; PyTorch is left alone)" \
        "Uninstall the RAG libraries (keeps PyTorch and shared libs: ${RAG_PKGS_SHARED[*]})"
    case "$ACTION" in
        keep|cancel)
            info "Leaving the RAG packages as they are."
            return ;;
        undo)
            if uninstall_rag_packages; then
                ok "RAG libraries removed."
                info "Their helper dependencies (transformers, onnxruntime, ...) stay in the venv."
                info "For a completely clean slate, recreate the venv (option 5) instead."
            else
                err "Removal reported errors."
            fi
            return ;;
        redo)
            ensure_torch_before_rag || return
            uninstall_rag_packages || { err "Could not remove the old packages; aborting."; return; } ;;
        install)
            ensure_torch_before_rag || return ;;
    esac

    info "Installing embedding / vector DB / parsing libraries..."
    "$VENV_DIR/bin/python" -m pip install "${RAG_PKGS_SHARED[@]}" "${RAG_PKGS_ONLY[@]}" 'mcp<2'
    if [ $? -eq 0 ]; then
        ok "RAG packages installed."
    else
        err "Some packages failed to install; check output above."
    fi
}


# ----------------------------- 8. GPU check ----------------------------------
gpu_check() {
    header "GPU / PYTORCH CHECK"
    echo "--- nvidia-smi ---"
    if command -v nvidia-smi >/dev/null; then
        if ! nvidia-smi --query-gpu=name,driver_version,memory.total,memory.used --format=csv 2>&1; then
            warn "nvidia-smi could not query the GPU; continuing with the PyTorch check."
        fi
    else
        warn "nvidia-smi not found in WSL."
    fi
    echo
    echo "--- PyTorch ---"
    local py
    if ! py=$(venv_python); then
        py=$(command -v python3 || true)
        warn "Venv not found; checking system python3."
    fi
    [ -z "$py" ] && { err "No python found."; return; }
    "$py" - <<'PY'
try:
    import torch
    print("PyTorch:", torch.__version__)
    print("CUDA available:", torch.cuda.is_available())
    if torch.cuda.is_available():
        print("CUDA version (torch):", torch.version.cuda)
        print("GPU:", torch.cuda.get_device_name(0))
        print("VRAM:", round(torch.cuda.get_device_properties(0).total_memory / 1024**3, 2), "GB")
        x = torch.rand(1000, 1000, device="cuda")
        print("Test matmul on GPU OK:", float((x @ x).sum()) > 0)
    else:
        print("Running on CPU only.")
except ImportError:
    print("PyTorch is not installed yet (use Setup to install it).")
except Exception as exc:
    print("PyTorch GPU check failed:", exc)
PY
}

# ----------------------------- 9. Full setup ---------------------------------
full_setup() {
    header "FULL SETUP"
    refresh_state
    echo "Current state:"
    print_checklist
    echo
    echo "How should the full setup treat steps that are already done?"
    echo "  1) Skip what is done, only do what is missing   <-- DEFAULT"
    echo "  2) Redo everything from scratch (deletes the venv incl. PyTorch + RAG packages)"
    echo "  0) Cancel"
    local m
    read -rp "Selection [1]: " m
    case "${m:-1}" in
        1) FULL_SETUP_MODE="skip" ;;
        2) confirm "This deletes $VENV_DIR and reinstalls everything. Continue?" n || { info "Cancelled."; return; }
           FULL_SETUP_MODE="force" ;;
        *) info "Cancelled."; return ;;
    esac

    install_system_packages
    create_venv
    install_pytorch
    install_rag_packages
    ensure_opencode || warn "OpenCode is not ready; you can retry it from the OpenCode connection step."
    FULL_SETUP_MODE=""

    refresh_state
    echo
    ok "Full setup finished. Result:"
    print_checklist
}

# ----------------------------- 10. Status ------------------------------------
toolkit_show_status() {
    header "STATUS"
    refresh_state
    local found p
    if [ -n "$SOURCE_DIR" ] && [ -d "$SOURCE_DIR" ]; then
        found="${G}[found]${N}"
    else
        found="${R}[missing/not set]${N}"
    fi
    printf '+%-22s+%-70s+\n' '----------------------' '----------------------------------------------------------------------'
    printf '| %-20s | %-68s |\n' 'Source folder' "${SOURCE_DIR:-<not selected>} $found"
    printf '| %-20s | %-68s |\n' 'Workspace root' "$WORKSPACE_ROOT"
    printf '| %-20s | %-68s |\n' 'Project folder' "$PROJECT_DIR"
    printf '| %-20s | %-68s |\n' 'Python venv' "$VENV_DIR"
    printf '+%-22s+%-70s+\n' '----------------------' '----------------------------------------------------------------------'
    echo
    echo "Setup steps:"
    print_checklist
    if [ "$STATE_VENV" = "done" ]; then
        echo
        printf '+%-28s+%-30s+\n' '----------------------------' '------------------------------'
        printf '| %-26s | %-28s |\n' 'Package' 'Installed version'
        printf '+%-28s+%-30s+\n' '----------------------------' '------------------------------'
        for p in torch torchvision torchaudio sentence-transformers chromadb numpy; do
            printf '| %-26s | %-28s |\n' "$p" "${PKG_VER[$p]:-not installed}"
        done
        printf '+%-28s+%-30s+\n' '----------------------------' '------------------------------'
    fi
    echo
    printf '+%-22s+%-70s+\n' '----------------------' '----------------------------------------------------------------------'
    printf '| %-20s | %-68s |\n' 'Reports folder' "$REPORTS_DIR"
    printf '| %-20s | %-68s |\n' 'Local config' "$CONFIG_FILE"
    if grep -qi microsoft /proc/version 2>/dev/null; then
        printf '| %-20s | %-68s |\n' 'Environment' 'WSL detected'
    else
        printf '| %-20s | %-68s |\n' 'Environment' 'WSL not detected'
    fi
    printf '+%-22s+%-70s+\n' '----------------------' '----------------------------------------------------------------------'
}


open_shell_in_venv() {
    need_venv || return
    ensure_dirs
    info "Starting a subshell with the venv active (cwd: $PROJECT_DIR)."
    info "Type 'exit' to return to the menu."
    bash --rcfile <(echo "source ~/.bashrc 2>/dev/null; source \"$VENV_DIR/bin/activate\"; cd \"$PROJECT_DIR\"; PS1='(rag-venv) \u@\h:\w\$ '") -i
}

ensure_opencode() {
    local installer_status=0
    if ! command -v curl >/dev/null 2>&1; then
        err "curl is required to install OpenCode. Run system prerequisites first."
        return 1
    fi
    if ! command -v opencode >/dev/null 2>&1; then
        info "OpenCode CLI not found; installing it with the official OpenCode installer..."
        set -o pipefail
        curl -fsSL https://opencode.ai/v2/install | bash || installer_status=$?
        set +o pipefail
        if [ "$installer_status" -ne 0 ]; then
            err "OpenCode installation failed. Check the installer output and retry."
            return 1
        fi
    else
        ok "OpenCode CLI already installed: $(command -v opencode)"
    fi
    [ -x "$HOME/.opencode/bin/opencode" ] && PATH="$HOME/.opencode/bin:$PATH"
    export PATH
    if ! command -v opencode >/dev/null 2>&1; then
        err "Installer finished, but opencode is not on PATH. Restart WSL or add ~/.opencode/bin to PATH."
        return 1
    fi
    opencode --version
}

# ----------------------------- Menu ------------------------------------------
toolkit_menu_legacy() {
    while true; do
        refresh_state
        clear 2>/dev/null || true
        echo "${W}${B}=============================================${N}"
        echo "${W}${B}             RAG TOOLKIT${N}"
        echo "${W}${B}=============================================${N}"
        echo " Source   : ${SOURCE_DIR:-<none selected>}"
        echo " Project  : $PROJECT_DIR"
        echo " Venv     : $VENV_DIR"
        echo
        echo " ${W}Source folder${N}"
        echo "   s) Select / change source folder"
        echo
        echo " ${W}Inventory & audit${N}"
        echo "   1) Quick inventory"
        echo "   2) Deep inventory"
        echo "   3) Asset audit (images / embeds / JSON)"
        echo
        echo " ${W}Environment setup${N}  (pick a step again to keep / redo / undo it)"
        printf '   4) %s %-22s %s\n' "$(badge "$STATE_SYSTEM")" "System prerequisites" "$DETAIL_SYSTEM"
        printf '   5) %s %-22s %s\n' "$(badge "$STATE_VENV")"   "Python venv"          "$DETAIL_VENV"
        printf '   6) %s %-22s %s\n' "$(badge "$STATE_TORCH")"  "PyTorch"              "$DETAIL_TORCH"
        printf '   7) %s %-22s %s\n' "$(badge "$STATE_RAG")"    "RAG packages"         "$DETAIL_RAG"
        echo "   8) GPU / PyTorch check"
        echo "   9) Run FULL setup (4 -> 5 -> 6 -> 7; skip what is done, or redo all)"
        echo "      [x] done  [~] partial  [ ] not installed  [!] broken"
        echo
        echo " ${W}Other${N}"
        echo "  10) Show status"
        echo "  11) Open shell with venv activated"
        echo "   0) Quit"
        echo
        read -rp "Select an option: " choice || { echo; echo "Bye."; exit 0; }
        case "$choice" in
            s|S) select_source_dir; pause ;;
            1) quick_inventory; pause ;;
            2) deep_inventory; pause ;;
            3) run_audit; pause ;;
            4) install_system_packages; pause ;;
            5) create_venv; pause ;;
            6) install_pytorch; pause ;;
            7) install_rag_packages; pause ;;
            8) gpu_check; pause ;;
            9) full_setup; pause ;;
            10) toolkit_show_status; pause ;;
            11) open_shell_in_venv ;;
            0|q|Q) echo "Bye."; exit 0 ;;
            *) warn "Invalid option."; sleep 1 ;;
        esac
    done
}




# ======================= INGESTION / RETRIEVAL ENGINE =======================

#!/usr/bin/env bash
# =============================================================================
# step2.rag-ingestion.sh - local RAG ingestion and retrieval manager
#
# Step 2 companion to step1.local-rag-manager.sh. Reads its shared config:
#   ~/.config/rag-manager/config.json
#
# Uses the shared environment:
#   $WORKSPACE_ROOT/venv
#
# Keeps each source folder isolated:
#   $WORKSPACE_ROOT/projects/<project-name>/{index,reports,config}
#
# Source files are read-only. Indexes/reports/config are written only beneath
# the RAG workspace.
#
# Usage:
#   Use this single script: chmod +x rag-manager.sh
#   ./rag-manager.sh
#   ./rag-manager.sh -s ~/notes
#   ./rag-manager.sh -w ~/my-rag-workspace
#
# Typical workflow:
#   s = choose source folder; 1 = scan; 2 = preview; 3 = ingest; 5 = search
#   The source is read-only. The index is stored under WORKSPACE_ROOT.
# =============================================================================

set -Eeuo pipefail

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/rag-manager"
CONFIG_FILE="$CONFIG_DIR/config.json"
LOCAL_CONFIG_DIR="$CONFIG_DIR"
LOCAL_CONFIG_FILE="$CONFIG_FILE"

SOURCE_DIR=""
WORKSPACE_ROOT="$HOME/rag-workspace"
CLI_SOURCE=""
CLI_WORKSPACE=""
CHECK_ONLY=0
WEB_MODE=0
WEB_NETWORK=0
WEB_HOST="127.0.0.1"
WEB_PORT="8765"
WEB_ACTION=""
WEB_PAYLOAD="{}"

load_config

# Parse web flags first, preserving the existing short CLI options.
CLI_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --web) WEB_MODE=1; shift ;;
        --network) WEB_MODE=1; WEB_NETWORK=1; shift ;;
        --host) [[ $# -ge 2 ]] || { echo "--host requires a value" >&2; exit 2; }; WEB_HOST="$2"; shift 2 ;;
        --port) [[ $# -ge 2 ]] || { echo "--port requires a value" >&2; exit 2; }; WEB_PORT="$2"; shift 2 ;;
        --web-action) [[ $# -ge 2 ]] || { echo "--web-action requires a value" >&2; exit 2; }; WEB_ACTION="$2"; shift 2 ;;
        --web-payload) [[ $# -ge 2 ]] || { echo "--web-payload requires a value" >&2; exit 2; }; WEB_PAYLOAD="$2"; shift 2 ;;
        *) CLI_ARGS+=("$1"); shift ;;
    esac
done
[[ "$WEB_NETWORK" -eq 1 ]] && WEB_HOST="0.0.0.0"
set -- "${CLI_ARGS[@]}"

# Local command-line overrides are applied after shared configuration.
while getopts ":s:w:ch" opt; do
    case "$opt" in
        s) CLI_SOURCE="$OPTARG" ;;
        w) CLI_WORKSPACE="$OPTARG" ;;
        c) CHECK_ONLY=1 ;;
        h)
            sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        :) echo "ERROR: -$OPTARG requires an argument." >&2; exit 2 ;;
        *) echo "ERROR: Unknown option -$OPTARG" >&2; exit 2 ;;
    esac
done
[[ -n "$CLI_SOURCE" ]] && SOURCE_DIR="$CLI_SOURCE"
[[ -n "$CLI_WORKSPACE" ]] && WORKSPACE_ROOT="$CLI_WORKSPACE"

normalize_path() {
    local value="$1"
    value="${value/#\~/$HOME}"
    value="${value%\"}"; value="${value#\"}"
    value="${value%\'}"; value="${value#\'}"
    if [[ "$value" =~ ^[A-Za-z]:[\\/] ]] && command -v wslpath >/dev/null 2>&1; then
        value="$(wslpath -u "$value" 2>/dev/null || printf '%s' "$value")"
    fi
    printf '%s' "${value%/}"
}
[[ -n "$SOURCE_DIR" ]] && SOURCE_DIR="$(normalize_path "$SOURCE_DIR")"
WORKSPACE_ROOT="$(normalize_path "$WORKSPACE_ROOT")"

if [[ -n "$SOURCE_DIR" ]]; then
    if [[ -d "$SOURCE_DIR" ]]; then
        SOURCE_DIR="$(cd "$SOURCE_DIR" 2>/dev/null && pwd -P)"
        PROJECT_NAME="$(basename "$SOURCE_DIR" | tr -cs 'A-Za-z0-9._-' '_')"
    else
        warn "The saved source folder is unavailable. You can select a new one from Workspace."
        SOURCE_DIR=""
        PROJECT_NAME="default"
    fi
else
    PROJECT_NAME="default"
fi
[[ -n "$PROJECT_NAME" ]] || PROJECT_NAME="default"

PROJECT_DIR="$WORKSPACE_ROOT/projects/$PROJECT_NAME"
INDEX_DIR="$PROJECT_DIR/index"
REPORTS_DIR="$PROJECT_DIR/reports"
PROJECT_CONFIG_DIR="$PROJECT_DIR/config"
SCRIPTS_DIR="$WORKSPACE_ROOT/scripts"
VENV_DIR="$WORKSPACE_ROOT/venv"
PYTHON="$VENV_DIR/bin/python"
PIPELINE="$LIB_DIR/rag_pipeline.py"
SETTINGS="$PROJECT_CONFIG_DIR/ingestion.json"

mkdir -p "$WORKSPACE_ROOT" "$SCRIPTS_DIR" "$PROJECT_DIR" "$INDEX_DIR" "$REPORTS_DIR" "$PROJECT_CONFIG_DIR" "$LOCAL_CONFIG_DIR"

save_local_config() { save_config; }

if [[ ! -x "$PYTHON" ]]; then
    PYTHON="$(command -v python3 || true)"
fi

R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; B=$'\e[1m'; W=$'\e[1m'; N=$'\e[0m'
if [[ ! -t 1 ]]; then R=""; G=""; Y=""; C=""; B=""; N=""; fi
info(){ printf '%s[*]%s %s\n' "$C" "$N" "$*"; }
ok(){ printf '%s[+]%s %s\n' "$G" "$N" "$*"; }
warn(){ printf '%s[!]%s %s\n' "$Y" "$N" "$*"; }
err(){ printf '%s[-]%s %s\n' "$R" "$N" "$*" >&2; }
header(){ echo; echo "${W}${B}=== $* ===${N}"; }
pause(){ echo; read -rp "Press Enter to return to the menu..." _ || true; }

need_source() {
    ensure_source_configured
}
need_venv() {
    if [[ ! -x "$VENV_DIR/bin/python" ]]; then
        err "Shared Python environment not found: $VENV_DIR"
        warn "Run local-rag-manager.sh and complete options 5, 6 and 7 first."
        return 1
    fi
    PYTHON="$VENV_DIR/bin/python"
}
need_pipeline() {
    need_venv || return 1
    if [[ ! -f "$PIPELINE" ]]; then
        err "Pipeline source is missing: $PIPELINE"
        return 1
    fi
}
refresh_paths() {
    if [[ -n "$SOURCE_DIR" && -d "$SOURCE_DIR" ]]; then
        SOURCE_DIR="$(cd "$SOURCE_DIR" && pwd -P)"
        PROJECT_NAME="$(basename "$SOURCE_DIR" | tr -cs 'A-Za-z0-9._-' '_')"
        [[ -n "$PROJECT_NAME" ]] || PROJECT_NAME="default"
    else
        PROJECT_NAME="default"
    fi
    PROJECT_DIR="$WORKSPACE_ROOT/projects/$PROJECT_NAME"
    INDEX_DIR="$PROJECT_DIR/index"
    REPORTS_DIR="$PROJECT_DIR/reports"
    PROJECT_CONFIG_DIR="$PROJECT_DIR/config"
    SETTINGS="$PROJECT_CONFIG_DIR/ingestion.json"
    mkdir -p "$PROJECT_DIR" "$INDEX_DIR" "$REPORTS_DIR" "$PROJECT_CONFIG_DIR"
}
ensure_settings() {
    if [[ ! -f "$SETTINGS" ]]; then
        cat > "$SETTINGS" <<'JSON'
{
  "embedding_model": "BAAI/bge-small-en-v1.5",
  "collection_name": "rag_knowledge",
  "chunk_size": 2200,
  "chunk_overlap": 300,
  "extensions": [".md", ".markdown", ".txt", ".rst", ".log", ".pdf", ".json", ".jsonl", ".yaml", ".yml", ".toml", ".csv", ".tsv", ".xml", ".html", ".htm", ".py", ".sh", ".bash", ".zsh", ".ps1", ".js", ".jsx", ".ts", ".tsx", ".java", ".go", ".rs", ".c", ".h", ".cpp", ".cs", ".php", ".rb", ".pl", ".sql", ".graphql", ".gql", ".ini", ".cfg", ".conf"],
  "exclude_dirs": [".git", ".obsidian", ".venv", "venv", "__pycache__", "node_modules", ".next", "dist", "build", ".cache"],
  "exclude_files": [".DS_Store", "Thumbs.db"],
  "max_file_mb": 30,
  "batch_size": 48,
  "top_k": 8,
  "rrf_k": 60,
  "device": "auto",
  "follow_symlinks": false,
  "ocr_enabled": false,
  "ocr_languages": "eng"
}
JSON
    fi
}

run_pipeline() {
    local command="$1"; shift
    ensure_source_configured || return 0
    need_pipeline || return 1
    ensure_settings
    "$PYTHON" "$PIPELINE" "$command" \
        --source "$SOURCE_DIR" --index "$INDEX_DIR" \
        --reports "$REPORTS_DIR" --settings "$SETTINGS" "$@"
}

ensure_settings
save_local_config

select_source() {
    header "SELECT SOURCE FOLDER"
    echo "Current: ${SOURCE_DIR:-<none>}"
    echo
    local input
    read -rp "Enter source path (Linux or Windows path; blank cancels): " input || true
    [[ -z "$input" ]] && return
    input="$(normalize_path "$input")"
    if [[ ! -d "$input" ]]; then err "Not a directory: $input"; return; fi
    SOURCE_DIR="$(cd "$input" && pwd -P)"
    refresh_paths
    mkdir -p "$INDEX_DIR" "$REPORTS_DIR" "$PROJECT_CONFIG_DIR"
    ensure_settings
    save_local_config
    ok "Source: $SOURCE_DIR"
    ok "Project: $PROJECT_DIR"
}

show_settings() {
    header "INGESTION SETTINGS"
    ensure_settings
    cat "$SETTINGS"
    echo
    echo "Edit the settings file directly with your preferred editor:"
    echo "$SETTINGS"
    echo
    echo "Important: extensions, chunk size, overlap, model, exclusions and device are configurable."
}

edit_settings() {
    ensure_settings
    local editor="${EDITOR:-nano}"
    command -v "$editor" >/dev/null 2>&1 || editor="vi"
    "$editor" "$SETTINGS"
}

check_dependencies() {
    header "DEPENDENCY CHECK"
    if [[ ! -x "$VENV_DIR/bin/python" ]]; then
        err "Shared venv missing: $VENV_DIR"
        return
    fi
    "$VENV_DIR/bin/python" - <<'PY'
import importlib.metadata as m
import sys
required = ["torch", "sentence-transformers", "chromadb", "rank-bm25", "pypdf", "pyyaml", "mcp"]
failed = False
for name in required:
    try:
        print(f"[OK] {name}: {m.version(name)}")
    except m.PackageNotFoundError:
        print(f"[MISSING] {name}")
        failed = True
try:
    import torch
    print("CUDA available:", torch.cuda.is_available())
    if torch.cuda.is_available():
        print("GPU:", torch.cuda.get_device_name(0))
except Exception as e:
    print("Torch check failed:", e)
sys.exit(1 if failed else 0)
PY
}

interactive_search() {
    ensure_source_configured || return 0
    need_pipeline || return
    header "INTERACTIVE HYBRID SEARCH"
    echo "Enter an empty query to return to the menu."
    while true; do
        local query
        read -rp "rag> " query || break
        [[ -z "$query" ]] && break
        run_pipeline search --query "$query" --top-k 8
        echo
    done
}

retrieval_tests() {
    ensure_source_configured || return 0
    header "RETRIEVAL TESTS"
    local query
    while true; do
        read -rp "Test query (blank to finish): " query || break
        [[ -z "$query" ]] && break
        run_pipeline search --query "$query" --top-k 5
        echo
    done
}

backup_index() {
    ensure_source_configured || return 0
    header "BACKUP PROJECT INDEX"
    local destination="$REPORTS_DIR/index-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
    if tar -czf "$destination" -C "$PROJECT_DIR" index config; then
        ok "Backup created: $destination"
    else
        err "Backup failed."
    fi
}

restore_index() {
    ensure_source_configured || return 0
    header "RESTORE PROJECT INDEX"
    echo "Available backups:"
    find "$REPORTS_DIR" -maxdepth 1 -type f -name 'index-backup-*.tar.gz' -printf '  %p\n' | sort
    local archive
    read -rp "Full path to backup archive: " archive || return
    [[ -f "$archive" ]] || { err "Backup not found."; return; }
    echo "WARNING: this replaces the current project index and config."
    read -rp "Type RESTORE to continue: " confirm
    [[ "$confirm" == "RESTORE" ]] || { info "Cancelled."; return; }
    local temp
    temp="$(mktemp -d)"
    if tar -xzf "$archive" -C "$temp" && [[ -d "$temp/index" ]]; then
        rm -rf "$INDEX_DIR"
        cp -a "$temp/index" "$INDEX_DIR"
        [[ -d "$temp/config" ]] && { rm -rf "$PROJECT_CONFIG_DIR"; cp -a "$temp/config" "$PROJECT_CONFIG_DIR"; }
        ok "Restore completed."
    else
        err "Archive invalid or extraction failed."
    fi
    rm -rf "$temp"
}

ingestion_show_status() {
    header "PROJECT STATUS"
    if [[ -f "$INDEX_DIR/manifest.json" && -x "$VENV_DIR/bin/python" ]]; then
        run_pipeline stats || true
    else
        printf '+%-22s+%-70s+\n' '----------------------' '----------------------------------------------------------------------'
        printf '| %-20s | %-68s |\n' 'Index status' 'Not yet ingested'
        printf '| %-20s | %-68s |\n' 'Source' "${SOURCE_DIR:-<not selected>}"
        printf '| %-20s | %-68s |\n' 'Workspace' "$WORKSPACE_ROOT"
        printf '| %-20s | %-68s |\n' 'Index' "$INDEX_DIR"
        printf '+%-22s+%-70s+\n' '----------------------' '----------------------------------------------------------------------'
        echo "Next: RAG > Build / update the local RAG index (option 3). Scan and Preview do not build it."
    fi
    echo
    printf '+%-22s+%-70s+\n' '----------------------' '----------------------------------------------------------------------'
    printf '| %-20s | %-68s |\n' 'Last scan report' "$REPORTS_DIR/source_scan.json"
    printf '| %-20s | %-68s |\n' 'Last ingestion' "$REPORTS_DIR/last_ingestion.json"
    printf '+%-22s+%-70s+\n' '----------------------' '----------------------------------------------------------------------'
}

connect_opencode() {
    ensure_source_configured || return 0
    need_pipeline || { warn "Set up the Python environment and RAG packages first."; return 0; }
    ensure_settings
    if [[ ! -s "$INDEX_DIR/manifest.json" ]]; then
        warn "This source has not been ingested yet. Run Incremental ingestion first, then connect OpenCode."
        return 0
    fi
    ensure_opencode || return 0
    if ! "$PYTHON" -c 'import mcp.server.fastmcp' >/dev/null 2>&1; then
        warn "The MCP package is missing from the RAG virtual environment."
        read -rp "Install the compatible MCP package now? [Y/n] " answer || answer="n"
        if [[ "$answer" =~ ^[Nn] ]]; then return 0; fi
        "$PYTHON" -m pip install 'mcp<2' || { err "MCP installation failed. Check the pip output and retry."; return 0; }
    fi

    header "CONNECT THIS INDEX TO OPENCODE"
    info "Registering a local MCP search tool for this source folder..."
    if opencode mcp add localrag --global -- \
        "$PYTHON" "$PIPELINE" mcp \
        --source "$SOURCE_DIR" --index "$INDEX_DIR" \
        --reports "$REPORTS_DIR" --settings "$SETTINGS"; then
        ok "OpenCode is registered to start the local RAG search server when it needs the search tool."
        echo
        echo "USE YOUR LOCAL RAG INDEX IN OPENCODE"
        printf '+%-4s+%-74s+\n' '----' '--------------------------------------------------------------------------'
        printf '| %-2s | %-72s |\n' '1' 'Run /mcps and confirm localrag is connected.'
        printf '| %-2s | %-72s |\n' '2' 'Run /connect, choose DeepSeek, and enter your API key if needed.'
        printf '| %-2s | %-72s |\n' '3' 'Run /models and select your DeepSeek model.'
        printf '| %-2s | %-72s |\n' '4' 'Ask: Search my local notes for <topic>, then answer with those sources.'
        printf '+%-4s+%-74s+\n' '----' '--------------------------------------------------------------------------'
        echo "Tool: localrag_search_notes searches the local index; DeepSeek remains the chat model."
        echo "You can now quit this manager and close its terminal. OpenCode launches the MCP process on demand."
        echo "Keep WSL available and do not move/delete the source, index, or RAG virtual environment."
        echo "After changing sources, run ingestion again and use this option to refresh the registration."
    else
        err "OpenCode MCP registration failed. See the command output above and retry."
    fi
}

# Remove the global OpenCode registration created by this manager. OpenCode's
# CLI currently has no `mcp remove` command, so edit only the named config entry.
disconnect_opencode() {
    local config_dir config_file found=0
    config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
    header "DISCONNECT FROM OPENCODE"
    info "This removes only the global localrag server entry. It does not remove other MCP servers."
    for config_file in "$config_dir/opencode.json" "$config_dir/opencode.jsonc"; do
        [[ -f "$config_file" ]] || continue
        if python3 - "$config_file" <<'PY'
import json
import os
import sys
import tempfile
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8-sig")

class Node:
    def __init__(self, kind, start, end, props=None):
        self.kind, self.start, self.end, self.props = kind, start, end, props or []

def parse_jsonc(source):
    i = 0
    decoder = json.JSONDecoder()
    def skip():
        nonlocal i
        while i < len(source):
            if source[i].isspace(): i += 1
            elif source.startswith("//", i):
                end = source.find("\n", i + 2); i = len(source) if end < 0 else end + 1
            elif source.startswith("/*", i):
                end = source.find("*/", i + 2)
                if end < 0: raise ValueError("Unterminated block comment")
                i = end + 2
            else: break
    def value():
        nonlocal i
        skip(); start = i
        if i >= len(source): raise ValueError("Unexpected end of JSONC")
        if source[i] == "{":
            i += 1; props = []; skip()
            while i < len(source) and source[i] != "}":
                key_start = i
                key, end = decoder.raw_decode(source, i)
                if not isinstance(key, str): raise ValueError("Object key is not a string")
                i = end; skip()
                if i >= len(source) or source[i] != ":": raise ValueError("Expected colon")
                i += 1; child = value(); skip(); comma = None
                if i < len(source) and source[i] == ",": comma = i; i += 1
                props.append((key, key_start, child, comma)); skip()
                if comma is None and i < len(source) and source[i] != "}":
                    raise ValueError("Expected comma or object end")
            if i >= len(source): raise ValueError("Unterminated object")
            i += 1
            return Node("object", start, i, props)
        if source[i] == "[":
            i += 1; skip()
            while i < len(source) and source[i] != "]":
                value(); skip()
                if i < len(source) and source[i] == ",": i += 1; skip()
                elif i < len(source) and source[i] != "]": raise ValueError("Expected comma or array end")
            if i >= len(source): raise ValueError("Unterminated array")
            i += 1
            return Node("array", start, i)
        if source[i] == '"':
            _, i = decoder.raw_decode(source, i)
            return Node("scalar", start, i)
        while i < len(source) and source[i] not in ",]} \t\r\n": i += 1
        if i == start: raise ValueError("Invalid JSONC value")
        return Node("scalar", start, i)
    root = value(); skip()
    if i != len(source): raise ValueError("Unexpected text after JSONC root")
    return root

try:
    root = parse_jsonc(text)
    if root.kind != "object": raise ValueError("OpenCode config root is not an object")
    root_props = {key: node for key, _, node, _ in root.props}
    mcp = root_props.get("mcp")
    if not mcp or mcp.kind != "object": raise LookupError("No MCP section")
    mcp_props = {key: node for key, _, node, _ in mcp.props}
    container = mcp_props.get("servers") if mcp_props.get("servers", Node("none", 0, 0)).kind == "object" else mcp
    target_index = next((i for i, prop in enumerate(container.props) if prop[0] == "localrag"), None)
    if target_index is None: raise LookupError("No localrag entry")
    key, key_start, node, comma = container.props[target_index]
    if comma is not None:
        begin, end = key_start, comma + 1
    elif target_index > 0:
        begin, end = container.props[target_index - 1][3], node.end
        if begin is None: raise ValueError("Cannot safely locate the entry separator")
    else:
        begin, end = key_start, node.end
    mode = path.stat().st_mode & 0o777
    temp_path = None
    try:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent,
                                         prefix=".localrag-config-", delete=False) as stream:
            temp_path = Path(stream.name)
            stream.write(text[:begin] + text[end:])
        temp_path.chmod(mode)
        os.replace(temp_path, path)
    finally:
        if temp_path and temp_path.exists(): temp_path.unlink()
    print(f"Removed global localrag registration from {path}")
except LookupError as exc:
    print(f"No localrag registration found in {path}: {exc}")
    sys.exit(3)
except Exception as exc:
    print(f"Could not safely edit {path}: {exc}", file=sys.stderr)
    sys.exit(2)
PY
        then
            found=1
        else
            local result=$?
            if [[ $result -ne 3 ]]; then
                err "Could not update $config_file; left that file unchanged."
                return 0
            fi
        fi
    done
    if [[ $found -eq 0 ]]; then
        info "No localrag entry was found in the standard global OpenCode config files."
        info "If you registered it in a different config, remove its localrag entry there."
    else
        ok "OpenCode registration removed. Restart OpenCode so its running MCP process stops and config reloads."
    fi
}

remove_local_index() {
    if [[ -n "${WEB_ACTION:-}" ]]; then web_require_source || return 0; else ensure_source_configured || return 0; fi
    refresh_paths
    header "DELETE BUILT RAG INDEX"
    echo "This deletes only this project's generated index:"
    echo "  $INDEX_DIR"
    echo "It also removes the last-ingestion summary, but keeps source files, settings, other reports, backups, and the Python environment."
    echo "OpenCode will no longer be able to search this index."
    local answer
    if [[ -n "${WEB_DELETE_CONFIRM:-}" ]]; then
        answer="$WEB_DELETE_CONFIRM"
    else
        read -rp "Type DELETE INDEX to continue: " answer || return 0
    fi
    if [[ "$answer" != "DELETE INDEX" ]]; then info "Cancelled; index was not changed."; return 0; fi
    local expected actual
    expected="$(cd "$PROJECT_DIR" && pwd -P)/index"
    actual="$(realpath -m "$INDEX_DIR")"
    if [[ "$actual" != "$expected" || "$actual" == "/" ]]; then
        err "Safety check failed; refusing to delete unexpected path: $actual"
        return 0
    fi
    if [[ -d "$INDEX_DIR" ]]; then
        rm -rf -- "$INDEX_DIR"
        ok "Built index deleted. Run RAG > 3 to build it again."
    else
        info "There is no built index at this project path."
    fi
    rm -f -- "$REPORTS_DIR/last_ingestion.json"
}

undo_rag_setup() {
    while true; do
        clear 2>/dev/null || true
        header "UNDO RAG SETUP"
        echo "Disconnecting disables OpenCode access. Deleting the index removes local search data."
        echo "Both actions preserve your source files and Python environment."
        echo
        echo " 1) Disconnect localrag from OpenCode"
        echo " 2) Delete this project's built index"
        echo " 3) Disconnect and delete index"
        echo " 0) Back"
        echo
        local action
        read -rp "Choose an action: " action || return
        case "$action" in
            1) disconnect_opencode; pause ;;
            2) remove_local_index; pause ;;
            3) disconnect_opencode; remove_local_index; pause ;;
            0|b|B) return ;;
            *) warn "Choose an action from 0 to 3."; sleep 1 ;;
        esac
    done
}

open_project_shell() {
    need_venv || return
    mkdir -p "$PROJECT_DIR"
    info "Opening a shell in $PROJECT_DIR (type exit to return)."
    bash --rcfile <(printf 'source ~/.bashrc 2>/dev/null; source "%s/bin/activate"; cd "%s"; PS1="(rag-venv) \\u@\\h:\\w\\$ "\n' "$VENV_DIR" "$PROJECT_DIR") -i
}

ingestion_menu_legacy() {
    while true; do
        refresh_paths
        local venv_state="[ ] missing"
        [[ -x "$VENV_DIR/bin/python" ]] && venv_state="[x] ready"
        local index_state="[ ] empty"
        [[ -s "$INDEX_DIR/manifest.json" ]] && index_state="[x] indexed"
        clear 2>/dev/null || true
        echo "${W}${B}=============================================${N}"
        echo "${W}${B}          RAG INGESTION MANAGER${N}"
        echo "${W}${B}=============================================${N}"
        echo " Source   : ${SOURCE_DIR:-<none selected>}"
        echo " Project  : $PROJECT_DIR"
        echo " Venv     : $VENV_DIR ($venv_state)"
        echo " Index    : $INDEX_DIR ($index_state)"
        echo
        echo " ${W}Source folder${N}"
        echo "   s) Select / change source folder"
        echo
        echo " ${W}Ingestion configuration${N}"
        echo "   c) View ingestion configuration"
        echo "   e) Edit ingestion configuration"
        echo
        echo " ${W}Inventory & preview${N}"
        echo "   1) Scan source files (report only; does not build the index)"
        echo "   2) Preview document chunks (does not build the index)"
        echo
        echo " ${W}Ingestion${N}"
        echo "   3) Build / update local RAG index (first build happens here)"
        echo "   4) Full rebuild (replace the existing index)"
        echo
        echo " ${W}Search & testing${N}"
        echo "   5) Interactive hybrid search"
        echo "   6) Run retrieval tests"
        echo "   7) Show index statistics"
        echo
        echo " ${W}Other${N}"
        echo "   8) Check ingestion dependencies / GPU"
        echo "   9) Backup project index"
        echo "  10) Restore project index"
        echo "  11) Open project directory"
        echo "  12) Open shell with venv activated"
        echo
        echo "   0) Quit"
        echo
        local choice
        read -rp "Select an option: " choice || { echo; exit 0; }
        case "$choice" in
            s|S) select_source; pause ;;
            c|C) show_settings; pause ;;
            e|E) edit_settings; pause ;;
            1) run_pipeline scan; pause ;;
            2) run_pipeline preview --limit 5; pause ;;
            3)
                run_pipeline ingest
                pause ;;
            4)
                echo "This rebuilds the active project's vector and keyword indexes."
                read -rp "Type REBUILD to continue: " confirm
                if [[ "$confirm" == "REBUILD" ]]; then
                    run_pipeline ingest --rebuild
                else
                    info "Cancelled."
                fi
                pause ;;
            5) interactive_search; pause ;;
            6) retrieval_tests; pause ;;
            7) ingestion_show_status; pause ;;
            8) check_dependencies; pause ;;
            9) backup_index; pause ;;
            10) restore_index; pause ;;
            11) need_source && { command -v xdg-open >/dev/null && xdg-open "$PROJECT_DIR" || printf 'Project directory: %s\n' "$PROJECT_DIR"; }; pause ;;
            12) open_project_shell ;;
            0|q|Q) echo "Bye."; exit 0 ;;
            *) warn "Invalid option."; sleep 1 ;;
        esac
    done
}



# -------------------------- Unified section menus ----------------------------
run_and_pause() { "$@"; pause; }

workspace_menu() {
    while true; do
        clear 2>/dev/null || true
        header "WORKSPACE & SOURCE"
        echo " Source   : ${SOURCE_DIR:-<not selected>}"
        echo " Workspace: $WORKSPACE_ROOT"
        echo
        echo " 1) Select / change source folder"
        echo " 2) Quick inventory"
        echo " 3) Deep inventory"
        echo " 4) Audit assets and embeds"
        echo " 0) Back"
        echo
        read -rp "Choose an action: " choice || return
        case "$choice" in
            1) select_source_dir; pause ;;
            2) quick_inventory; pause ;;
            3) deep_inventory; pause ;;
            4) run_audit; pause ;;
            0|b|B) return ;;
            *) warn "Choose an action from 0 to 4."; sleep 1 ;;
        esac
    done
}

environment_menu() {
    while true; do
        refresh_state
        clear 2>/dev/null || true
        header "SETUP & MODULES"
        print_checklist
        echo
        echo " 1) Run full setup (recommended)"
        echo " 2) System prerequisites"
        echo " 3) Create / repair Python venv"
        echo " 4) Install / switch PyTorch build"
        echo " 5) Install / repair RAG packages"
        echo " 6) Check GPU and PyTorch"
        echo " 7) Open shell with venv activated"
        echo " 0) Back"
        echo
        read -rp "Choose an action: " choice || return
        case "$choice" in
            1) full_setup; pause ;;
            2) install_system_packages; pause ;;
            3) create_venv; pause ;;
            4) install_pytorch; pause ;;
            5) install_rag_packages; pause ;;
            6) gpu_check; pause ;;
            7) open_shell_in_venv ;;
            0|b|B) return ;;
            *) warn "Choose an action from 0 to 7."; sleep 1 ;;
        esac
    done
}

rag_menu() {
    while true; do
        clear 2>/dev/null || true
        header "INGESTION & SEARCH"
        echo " Source : ${SOURCE_DIR:-<not selected>}"
        echo " Index  : $INDEX_DIR"
        echo
        echo " 1) Scan supported files (report only; does not build the index)"
        echo " 2) Preview chunks (does not build the index)"
        echo " 3) Build / update the local RAG index (first build happens here)"
        echo " 4) Rebuild index from scratch"
        echo " 5) Interactive hybrid search"
        echo " 6) Retrieval tests"
        echo " 7) Index statistics"
        echo " 8) Index backup / restore"
        echo " 9) Ingestion settings"
        echo "10) Connect this index to OpenCode"
        echo "11) Undo / remove RAG setup"
        echo ""
        echo " First use: 3 builds the index, then 10 connects it to OpenCode."
        echo " After connecting, this manager can be closed; OpenCode starts the search server."
        echo " 0) Back"
        echo
        read -rp "Choose an action: " choice || return
        case "$choice" in
            1) run_pipeline scan; pause ;;
            2) run_pipeline preview --limit 5; pause ;;
            3) run_pipeline ingest; pause ;;
            4)
                read -rp "Type REBUILD to replace the current index: " confirm
                if [[ "$confirm" == "REBUILD" ]]; then run_pipeline ingest --rebuild; else info "Cancelled."; fi
                pause ;;
            5) interactive_search; pause ;;
            6) retrieval_tests; pause ;;
            7) ingestion_show_status; pause ;;
            8)
                echo " 1) Back up index"; echo " 2) Restore index"; echo " 0) Cancel"
                read -rp "Choose: " maintenance
                case "$maintenance" in 1) backup_index ;; 2) restore_index ;; *) info "Cancelled." ;; esac
                pause ;;
            9)
                echo " 1) View settings"; echo " 2) Edit settings"; echo " 0) Cancel"
                read -rp "Choose: " settings_action
                case "$settings_action" in 1) show_settings ;; 2) edit_settings ;; *) info "Cancelled." ;; esac
                pause ;;
            10) connect_opencode; pause ;;
            11) undo_rag_setup ;;
            0|b|B) return ;;
            *) warn "Choose an action from 0 to 11."; sleep 1 ;;
        esac
    done
}

unified_menu() {
    while true; do
        refresh_state
        clear 2>/dev/null || true
        echo "${W}${B}=============================================${N}"
        echo "${W}${B}               LOCAL RAG MANAGER${N}"
        echo "${W}${B}=============================================${N}"
        echo " Source   : ${SOURCE_DIR:-<none selected>}"
        echo " Workspace: $WORKSPACE_ROOT"
        echo
        echo " First use: RAG > option 3 builds the index; then option 10 connects it to OpenCode."
        echo " Once connected, close this manager if you like; OpenCode starts the search server on demand."
        echo
        echo " ${W}Workspace${N}"
        echo "   1) Source folder, inventory, and asset audit"
        echo
        echo " ${W}Environment${N}"
        echo "   2) Setup, Python venv, PyTorch, and RAG packages"
        echo
        echo " ${W}RAG${N}"
        echo "   3) Scan, ingest, search, and index maintenance"
        echo
        echo " ${W}Overview${N}"
        echo "   4) Full status"
        echo
        echo "   0) Quit"
        echo
        read -rp "Select a section: " choice || { echo; exit 0; }
        case "$choice" in
            1) workspace_menu ;;
            2) environment_menu ;;
            3) rag_menu ;;
            4) toolkit_show_status; ingestion_show_status; pause ;;
            0|q|Q) echo "Bye."; exit 0 ;;
            *) warn "Choose a section from 0 to 4."; sleep 1 ;;
        esac
    done
}

# ----------------------------- Web action API -------------------------------
web_payload_value() {
    python3 - "$WEB_PAYLOAD" "$1" <<'PY'
import json, sys
try:
    value = json.loads(sys.argv[1]).get(sys.argv[2], "")
    print(json.dumps(value) if isinstance(value, (dict, list)) else str(value))
except Exception:
    print("")
PY
}

web_require_source() {
    if [[ -n "$SOURCE_DIR" && -d "$SOURCE_DIR" ]]; then refresh_paths; return 0; fi
    err "Choose a valid source folder in the web app before running this action."
    return 1
}

web_action_dispatch() {
    local value confirm archive choice
    case "$WEB_ACTION" in
        state)
            toolkit_show_status
            ingestion_show_status
            ;;
        source-set)
            value="$(web_payload_value path)"
            value="$(normalize_path "$value")"
            [[ -d "$value" ]] || { err "Folder does not exist or is not accessible: $value"; return 1; }
            SOURCE_DIR="$(cd "$value" && pwd -P)"
            refresh_paths
            ensure_settings
            save_local_config
            ok "Source folder set to $SOURCE_DIR"
            ;;
        quick-inventory) web_require_source && quick_inventory ;;
        deep-inventory) web_require_source && deep_inventory ;;
        audit) web_require_source && run_audit ;;
        scan) web_require_source && run_pipeline scan ;;
        preview)
            web_require_source || return 1
            local preview_limit
            preview_limit="$(web_payload_value limit | tr -cd '0-9')"
            [[ -n "$preview_limit" ]] || preview_limit=5
            run_pipeline preview --limit "$preview_limit"
            ;;
        ingest) web_require_source && run_pipeline ingest ;;
        rebuild)
            confirm="$(web_payload_value confirm)"
            [[ "$confirm" == "REBUILD" ]] || { err "Rebuild requires explicit confirmation."; return 1; }
            web_require_source && run_pipeline ingest --rebuild
            ;;
        search)
            web_require_source || return 1
            value="$(web_payload_value query)"
            [[ -n "$value" ]] || { err "Enter a search query first."; return 1; }
            run_pipeline search --query "$value" --top-k 8
            ;;
        stats) web_require_source && ingestion_show_status ;;
        gpu) gpu_check ;;
        dependencies) check_dependencies ;;
        setup-system)
            local -a sudo_cmd=()
            if [[ "$(id -u)" -ne 0 ]]; then
                command -v sudo >/dev/null || { err "sudo is required. Run system setup from the CLI."; return 1; }
                sudo_cmd=(sudo -S -p '[RAG-SUDO] Enter your Linux password in the web dialog: ')
            fi
            "${sudo_cmd[@]}" apt-get update && "${sudo_cmd[@]}" apt-get install -y "${SYSTEM_PKGS[@]}"
            ;;
        setup-venv)
            ensure_dirs
            if [[ -x "$VENV_DIR/bin/python" ]]; then
                ok "Python venv is already available at $VENV_DIR"
            else
                python3 -m venv "$VENV_DIR" && "$VENV_DIR/bin/python" -m pip install --upgrade pip setuptools wheel
            fi
            ;;
        setup-torch)
            need_venv || return 1
            choice="$(web_payload_value build)"
            local -a pip_args=(install torch torchvision torchaudio)
            case "$choice" in
                cpu) pip_args+=(--index-url https://download.pytorch.org/whl/cpu) ;;
                cu128) pip_args+=(--index-url https://download.pytorch.org/whl/cu128) ;;
                cu126) pip_args+=(--index-url https://download.pytorch.org/whl/cu126) ;;
                pypi) ;;
                *) err "Choose a PyTorch build: CPU, CUDA 12.8, CUDA 12.6, or PyPI."; return 1 ;;
            esac
            "$PYTHON" -m pip "${pip_args[@]}"
            ;;
        setup-rag)
            need_venv || return 1
            if ! "$PYTHON" -c 'import torch' >/dev/null 2>&1; then
                err "Install PyTorch first in Setup, then install the RAG packages."
                return 1
            fi
            "$PYTHON" -m pip install "${RAG_PKGS_SHARED[@]}" "${RAG_PKGS_ONLY[@]}" 'mcp<2'
            ;;
        setup-opencode) ensure_opencode ;;
        settings-get)
            web_require_source || return 1
            ensure_settings
            cat "$SETTINGS"
            ;;
        settings-save)
            web_require_source || return 1
            ensure_settings
            WEB_SETTINGS_PAYLOAD="$WEB_PAYLOAD" python3 - "$SETTINGS" <<'PY'
import json, os, sys, tempfile
from pathlib import Path
path = Path(sys.argv[1])
payload = json.loads(os.environ["WEB_SETTINGS_PAYLOAD"])
settings = payload.get("settings")
if not isinstance(settings, dict):
    raise SystemExit("Settings must be a JSON object.")
json.dumps(settings)
path.parent.mkdir(parents=True, exist_ok=True)
with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as stream:
    json.dump(settings, stream, indent=2, ensure_ascii=False)
    stream.write("\n")
    temp = Path(stream.name)
os.replace(temp, path)
print(f"Settings saved: {path}")
PY
            ;;
        backup) web_require_source && backup_index ;;
        restore)
            web_require_source || return 1
            archive="$(web_payload_value archive)"
            confirm="$(web_payload_value confirm)"
            [[ "$confirm" == "RESTORE" ]] || { err "Restore requires confirmation."; return 1; }
            [[ -f "$archive" ]] || { err "Backup file not found: $archive"; return 1; }
            case "$(realpath "$archive")" in
                "$(realpath "$REPORTS_DIR")"/index-backup-*.tar.gz) ;;
                *) err "Choose a backup created by this project."; return 1 ;;
            esac
            local restore_temp
            restore_temp="$(mktemp -d)"
            if tar -xzf "$archive" -C "$restore_temp" && [[ -d "$restore_temp/index" ]]; then
                rm -rf -- "$INDEX_DIR"
                cp -a "$restore_temp/index" "$INDEX_DIR"
                if [[ -d "$restore_temp/config" ]]; then
                    rm -rf -- "$PROJECT_CONFIG_DIR"
                    cp -a "$restore_temp/config" "$PROJECT_CONFIG_DIR"
                    SETTINGS="$PROJECT_CONFIG_DIR/ingestion.json"
                fi
                ok "Index restored from $archive"
            else
                err "Archive is invalid or extraction failed."
                rm -rf -- "$restore_temp"
                return 1
            fi
            rm -rf -- "$restore_temp"
            ;;
        connect)
            web_require_source || return 1
            need_pipeline || return 1
            if ! "$PYTHON" -c 'import mcp.server.fastmcp' >/dev/null 2>&1; then
                "$PYTHON" -m pip install 'mcp<2' || return 1
            fi
            connect_opencode
            ;;
        disconnect) disconnect_opencode ;;
        delete-index)
            WEB_DELETE_CONFIRM="$(web_payload_value confirm)"
            remove_local_index
            ;;
        open-project)
            web_require_source && printf 'Project folder: %s\n' "$PROJECT_DIR"
            ;;
        open-shell)
            printf 'Interactive shells are available in CLI mode: ./rag-manager.sh, then Setup > Open shell with venv activated.\n'
            ;;
        *) err "Unknown web action: $WEB_ACTION"; return 2 ;;
    esac
}

if [[ -n "$WEB_ACTION" ]]; then
    web_action_dispatch
    exit $?
fi

if [[ "$WEB_MODE" -eq 1 ]]; then
    if ! [[ "$WEB_PORT" =~ ^[0-9]+$ ]] || (( WEB_PORT < 1 || WEB_PORT > 65535 )); then
        err "Port must be between 1 and 65535."; exit 2
    fi
    if [[ ! -f "$WEB_SERVER" ]]; then
        err "Web server module is missing: $WEB_SERVER"; exit 1
    fi
    python3 "$WEB_SERVER" "$0" "$WEB_HOST" "$WEB_PORT" "$WEB_NETWORK"
    exit $?
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
    toolkit_show_status
    ingestion_show_status
    exit 0
fi
unified_menu
