#!/bin/zsh
set -u

INSTALL_DIR="${TLIB_INSTALL_DIR:-$HOME/cmds}"
CACHE_DIR="${TLIB_CACHE_DIR:-$HOME/.tlib}"
MANIFEST_DIR="$CACHE_DIR/installed"
DEFAULT_OWNER="${TLIB_DEFAULT_OWNER:-Bluegrayfoo}"

usage() {
  cat <<'USAGE'
tlib - install small GitHub command repos

Usage:
  tlib install RepoName
  tlib install Bluegrayfoo/RepoName
  tlib install https://github.com/Bluegrayfoo/RepoName
  tlib install https://raw.githubusercontent.com/Bluegrayfoo/RepoName/main/
  tlib install-owner Bluegrayfoo RepoName
  tlib update RepoName
  tlib update Bluegrayfoo/RepoName
  tlib updateScan
  tlib updateScan --apply
  tlib uninstall RepoName
  tlib docs
  tlib docs CommandName
  tlib docs RepoName
  tlib doctor
  tlib local /path/to/repo

A bare RepoName needs no owner: tlib uses the owner of the package you already
have installed, otherwise it searches GitHub for repos with exactly that name
that tlib can install, lists them, and asks you to confirm before installing.

tlib docs prints the documentation a package links from its info.xml
(doc="README.md" on <package>, or doc="docs/cmd.md" on a <command>).
With no argument it lists which installed packages have documentation.

Preferred repo shape:
  info.xml

Legacy repo shape:
  make.sh
  src/cmda.c
  src/cmdb.c

When info.xml exists, tlib obeys it. Without info.xml, tlib keeps the
legacy make.sh + src/* installer behavior.
USAGE
}

use_color() {
  [ "${TLIB_COLOR:-always}" != "never" ] || return 1
  if [ "${TLIB_COLOR:-always}" = "always" ]; then return 0; fi
  [ "${NO_COLOR:-}" = "" ] || return 1
  [ -t 1 ]
}

colorize() {
  local code="$1"
  local text="$2"
  if use_color; then
    printf '\033[%sm%s\033[0m' "$code" "$text"
  else
    printf '%s' "$text"
  fi
}

progress_diamond() { colorize "38;5;43" "◇"; }
progress_pipe() { colorize "38;5;27" "│"; }
progress_ok() { colorize "38;5;48" "✓"; }
progress_fail() { colorize "38;5;196" "✗"; }
progress_spin() { colorize "38;5;87" "$1"; }
progress_label() { colorize "38;5;117" "$1"; }
progress_done() { colorize "38;5;121" "$1"; }
progress_final() { colorize "38;5;84" "$1"; }
progress_error() { colorize "38;5;203" "$1"; }
progress_connector() { colorize "38;5;27" "$1"; }

first_error_line() {
  local log="$1"
  local line
  if [ -s "$log" ]; then
    line="$(sed -n '/[^[:space:]]/ { s/^[[:space:]]*//; p; q; }' "$log")"
    [ -n "$line" ] && { print -- "$line"; return 0; }
  fi
  print -- "Unknown error."
}

print_error_tail() {
  local log="$1"
  local first=1
  local line
  [ -s "$log" ] || return 0
  while IFS= read -r line; do
    [ -n "${line//[[:space:]]/}" ] || continue
    if [ "$first" -eq 1 ]; then
      first=0
      continue
    fi
    printf '   %s\n' "$line" >&2
  done < "$log"
}

run_logged_command() {
  local log="$1"
  shift
  "$@" >"$log" 2>&1
}

run_step() {
  local label="$1"
  local done="$2"
  local fail="$3"
  shift 3

  local log="${TMPDIR:-/tmp}/tlib-command-$$-$RANDOM.log"
  local -a frames
  frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
  local i=1
  local pid
  local result_status=0

  if [ -n "${ZSH_VERSION:-}" ]; then
    setopt localoptions nobgnice nomonitor
  fi

  printf '%s\n' "$(progress_pipe)"
  (
    run_logged_command "$log" "$@"
  ) &
  pid=$!

  while kill -0 "$pid" 2>/dev/null; do
    printf '\r\033[2K%s    %s   %s...' "$(progress_diamond)" "$(progress_spin "${frames[$i]}")" "$(progress_label "$label")"
    i=$((i + 1))
    if [ "$i" -gt "${#frames[@]}" ]; then i=1; fi
    sleep 0.08
  done

  wait "$pid"
  result_status=$?
  printf '\r\033[2K'

  if [ "$result_status" -eq 0 ]; then
    printf '%s    %s   %s\n' "$(progress_diamond)" "$(progress_ok)" "$(progress_done "$done")"
  else
    local detail="$(first_error_line "$log")"
    printf '%s    %s   %s\n' "$(progress_connector '├─')" "$(progress_fail)" "$(progress_error "$fail")" >&2
    printf '%s\n' "$(progress_pipe)" >&2
    printf '%s    %s  %s\n' "$(progress_connector '└─')" "$(progress_error "Error:")" "$(progress_error "$detail")" >&2
    print_error_tail "$log"
  fi

  rm -f "$log"
  return "$result_status"
}

note_step() {
  local message="$1"
  printf '%s\n' "$(progress_pipe)"
  printf '%s    %s   %s\n' "$(progress_diamond)" "$(progress_ok)" "$(progress_done "$message")"
}

finish_progress() {
  local message="${1:-Done.}"
  printf '%s\n' "$(progress_pipe)"
  printf '%s    %s\n' "$(progress_connector '└─')" "$(progress_final "$message")"
}

die() {
  print -u2 -- "tlib: $*"
  exit 1
}

have() {
  command -v "$1" >/dev/null 2>&1
}

on_path() {
  case ":$PATH:" in *":$1:"*) return 0 ;; *) return 1 ;; esac
}

path_fix_command() {
  print -r -- "echo 'export PATH=\"$INSTALL_DIR:\$PATH\"' >> ~/.zprofile && source ~/.zprofile"
}

xcode_clt_installed() {
  have xcode-select && xcode-select -p >/dev/null 2>&1
}

require_xcode_clt() {
  local why="$1"
  [ "$(uname -s)" = "Darwin" ] || return 0
  xcode_clt_installed || die "Xcode Command Line Tools are required for $why (run: xcode-select --install)"
}

# Installed packages (owner/repo, one per line) whose repo name matches NAME, ignoring case.
# `tlib local` installs are skipped: they have no GitHub owner.
installed_modules_named() {
  local name="${1:l}"
  local manifest key
  for manifest in "$MANIFEST_DIR"/*(N); do
    key="$(grep '^module=' "$manifest" || true)"
    key="${key#module=}"
    [[ "$key" == local/* ]] && continue
    [ "${${key#*/}:l}" = "$name" ] && print -- "$key"
  done
  return 0
}

# A bare name is a spec with no owner: not Owner/Repo, not a URL.
is_bare_repo_name() {
  [[ "$1" != */* && "$1" != *:* ]]
}

repo_parts_from_spec() {
  local spec="$1"
  local cleaned="$spec"

  cleaned="${cleaned#https://github.com/}"
  cleaned="${cleaned#http://github.com/}"
  cleaned="${cleaned#git@github.com:}"
  cleaned="${cleaned#https://raw.githubusercontent.com/}"
  cleaned="${cleaned#http://raw.githubusercontent.com/}"
  cleaned="${cleaned%.git}"
  cleaned="${cleaned%/}"

  local owner="${cleaned%%/*}"
  local rest="${cleaned#*/}"
  local repo="${rest%%/*}"

  if [ "$owner" = "$cleaned" ]; then
    owner="$DEFAULT_OWNER"
    repo="$cleaned"
    rest="$repo"
    # A bare name that is already installed means that package's owner, not the default owner.
    local -a installed
    installed=("${(@f)$(installed_modules_named "$cleaned")}")
    if [ -n "${installed[1]:-}" ]; then
      if [ "${#installed}" -gt 1 ]; then
        print -u2 -- "tlib: '$cleaned' matches several installed packages (${(j:, :)installed}); use Owner/RepoName"
        return 1
      fi
      owner="${installed[1]%%/*}"
      repo="${installed[1]#*/}"
      rest="$repo"
    fi
  fi
  local branch="main"

  if [[ "$spec" == *raw.githubusercontent.com* ]]; then
    local after_repo="${rest#*/}"
    if [ "$after_repo" != "$rest" ] && [ -n "$after_repo" ]; then
      branch="${after_repo%%/*}"
    fi
  fi

  [ -n "$owner" ] && [ -n "$repo" ] || return 1
  print -- "$owner $repo $branch"
}

download_repo() {
  local owner="$1"
  local repo="$2"
  local branch="$3"
  local dest="$4"
  local url="https://github.com/${owner}/${repo}/archive/refs/heads/${branch}.tar.gz"
  local archive="$dest.tar.gz"
  local http_code

  rm -rf "$dest" "$archive"
  mkdir -p "$dest"

  have curl || { print -u2 -- "curl is required to download GitHub repos"; return 1; }

  http_code="$(curl -L -s -w '%{http_code}' "$url" -o "$archive")"
  if [ "$http_code" != "200" ]; then
    rm -f "$archive"
    case "$http_code" in
      404)
        print -u2 -- "GitHub repo or branch not found: $owner/$repo on branch '$branch'."
        print -u2 -- "Check the spelling, make sure the repo is public, and make sure the branch is named '$branch'."
        ;;
      000)
        print -u2 -- "Could not connect to GitHub. Check your internet connection."
        ;;
      *)
        print -u2 -- "GitHub returned HTTP $http_code while downloading $owner/$repo."
        ;;
    esac
    print -u2 -- "URL: $url"
    return 1
  fi

  tar -xzf "$archive" -C "$dest" --strip-components=1 || {
    rm -f "$archive"
    print -u2 -- "Downloaded $owner/$repo, but the archive could not be unpacked."
    return 1
  }
  rm -f "$archive"
}

command_name_for_source() {
  local source="$1"
  local base="${source:t}"
  print -- "${base%.*}"
}

compile_one_source() {
  local source="$1"
  local out="$2"
  local ext="${source:e:l}"

  case "$ext" in
    c)
      have clang || die "clang is required to compile C files"
      require_xcode_clt "C files"
      clang "$source" -o "$out"
      ;;
    cc|cpp|cxx)
      have clang++ || die "clang++ is required to compile C++ files"
      require_xcode_clt "C++ files"
      clang++ "$source" -o "$out"
      ;;
    m)
      have clang || die "clang is required to compile Objective-C files"
      require_xcode_clt "Objective-C files"
      if grep -q "AppKit\|Cocoa" "$source"; then
        clang -fobjc-arc -framework AppKit "$source" -o "$out"
      else
        clang -fobjc-arc -framework Foundation "$source" -o "$out"
      fi
      ;;
    swift)
      have swiftc || die "swiftc is required to compile Swift files"
      require_xcode_clt "Swift files"
      swiftc "$source" -o "$out"
      ;;
    sh|zsh|bash)
      cp "$source" "$out"
      chmod +x "$out"
      ;;
    py)
      make_interpreter_wrapper python3 "$source" "$out"
      ;;
    js|mjs)
      make_interpreter_wrapper node "$source" "$out"
      ;;
    rb)
      make_interpreter_wrapper ruby "$source" "$out"
      ;;
    pl)
      make_interpreter_wrapper perl "$source" "$out"
      ;;
    php)
      make_interpreter_wrapper php "$source" "$out"
      ;;
    lua)
      make_interpreter_wrapper lua "$source" "$out"
      ;;
    *)
      return 2
      ;;
  esac
}

make_interpreter_wrapper() {
  local interpreter="$1"
  local source="$2"
  local out="$3"
  have "$interpreter" || die "$interpreter is required to run $source"
  {
    print -- "#!/bin/sh"
    printf 'exec %s %s "$@"\n' "$(printf '%q' "$interpreter")" "$(printf '%q' "$source")"
  } > "$out"
  chmod +x "$out"
}

find_built_command() {
  local repo_dir="$1"
  local name="$2"
  local candidate
  for candidate in \
    "$repo_dir/$name" \
    "$repo_dir/build/$name" \
    "$repo_dir/dist/$name" \
    "$repo_dir/bin/$name" \
    "$repo_dir/.build/release/$name" \
    "$repo_dir/.build/debug/$name"; do
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
      print -- "$candidate"
      return 0
    fi
  done
  return 1
}

install_command_file() {
  local file="$1"
  local name="$2"
  mkdir -p "$INSTALL_DIR"
  cp "$file" "$INSTALL_DIR/$name"
  chmod +x "$INSTALL_DIR/$name"
}

module_key_from_parts() {
  local owner="$1"
  local repo="$2"
  print -- "$owner/$repo"
}

manifest_path_for_key() {
  local key="$1"
  local safe="${key//\//__}"
  print -- "$MANIFEST_DIR/$safe"
}

write_manifest() {
  local key="$1"
  shift
  mkdir -p "$MANIFEST_DIR"
  local manifest="$(manifest_path_for_key "$key")"
  {
    print -- "module=$key"
    print -- "installed_at=$(date '+%Y-%m-%d %H:%M:%S')"
    print -- "install_dir=$INSTALL_DIR"
    print -- "commands=$*"
  } > "$manifest"
}

manifest_commit() {
  local key="$1"
  local manifest="$(manifest_path_for_key "$key")"
  [ -f "$manifest" ] || return 0
  local line="$(grep '^commit=' "$manifest" || true)"
  print -- "${line#commit=}"
}

record_manifest_commit() {
  local key="$1"
  local sha="$2"
  local manifest="$(manifest_path_for_key "$key")"
  [ -f "$manifest" ] && [ -n "$sha" ] || return 0
  local tmp="$manifest.tmp"
  grep -v '^commit=' "$manifest" > "$tmp" || true
  print -- "commit=$sha" >> "$tmp"
  mv "$tmp" "$manifest"
}

resolve_commit_to_file() {
  local owner="$1"
  local repo="$2"
  local branch="$3"
  local out="$4"
  local url="https://api.github.com/repos/${owner}/${repo}/commits/${branch}"
  local http_code sha

  have curl || { print -u2 -- "curl is required to check GitHub"; return 1; }

  http_code="$(curl -L -s -w '%{http_code}' -H 'Accept: application/vnd.github.sha' "$url" -o "$out")"
  sha="$(cat "$out" 2>/dev/null)"
  if [ "$http_code" != "200" ]; then
    rm -f "$out"
    case "$http_code" in
      404)
        print -u2 -- "GitHub repo or branch not found: $owner/$repo on branch '$branch'."
        print -u2 -- "Check the spelling, make sure the repo is public, and make sure the branch is named '$branch'."
        ;;
      403|429)
        print -u2 -- "GitHub's API rate limit was reached while checking $owner/$repo. Try again in a few minutes."
        ;;
      000)
        print -u2 -- "Could not connect to GitHub. Check your internet connection."
        ;;
      *)
        print -u2 -- "GitHub returned HTTP $http_code while checking $owner/$repo."
        ;;
    esac
    print -u2 -- "URL: $url"
    return 1
  fi
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    rm -f "$out"
    print -u2 -- "Unexpected reply from GitHub while checking $owner/$repo."
    return 1
  fi
}

install_info_xml() {
  local repo_dir="$1"
  local module_key="$2"
  have python3 || die "python3 is required to parse info.xml"
  {
    run_step "Installing from info.xml" "Installed info.xml commands" "info.xml install failed" \
      python3 - "$repo_dir" "$INSTALL_DIR" "$MANIFEST_DIR" "$module_key"
  } <<'PY' || return 1
import os
import platform
import shlex
import shutil
import stat
import subprocess
import sys
import textwrap
import xml.etree.ElementTree as ET
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
install_dir = Path(sys.argv[2]).expanduser().resolve()
manifest_dir = Path(sys.argv[3]).expanduser().resolve()
module_key = sys.argv[4]
info_path = repo / "info.xml"
build_dir = repo / ".tlib-build"

LANG_BY_EXT = {
    ".c": "c",
    ".cc": "cpp",
    ".cpp": "cpp",
    ".cxx": "cpp",
    ".m": "objc",
    ".swift": "swift",
    ".py": "python",
    ".sh": "shell",
    ".zsh": "zsh",
    ".bash": "bash",
    ".js": "node",
    ".mjs": "node",
    ".rb": "ruby",
    ".pl": "perl",
    ".php": "php",
    ".lua": "lua",
    ".go": "go",
    ".rs": "rust",
}

INTERPRETERS = {
    "python": "python3",
    "python3": "python3",
    "node": "node",
    "javascript": "node",
    "js": "node",
    "ruby": "ruby",
    "perl": "perl",
    "php": "php",
    "lua": "lua",
}

def fail(message: str) -> None:
    raise SystemExit(f"tlib info.xml: {message}")

def tag(elem) -> str:
    return elem.tag.rsplit("}", 1)[-1].lower()

def first_text(elem, *names: str) -> str:
    names = {name.lower() for name in names}
    for child in elem:
        if tag(child) in names and child.text:
            return child.text.strip()
    return ""

def value(elem, *names: str) -> str:
    for name in names:
        for key in (name, name.replace("-", "_"), name.replace("_", "-")):
            if key in elem.attrib and elem.attrib[key].strip():
                return elem.attrib[key].strip()
    return first_text(elem, *names)

def bool_value(text: str, default: bool = False) -> bool:
    if not text:
        return default
    return text.strip().lower() in {"1", "true", "yes", "on"}

def safe_name(name: str) -> bool:
    if not name or "/" in name or name in {".", ".."}:
        return False
    return all(ch.isalnum() or ch in "._+-" for ch in name)

def rel_path(text: str, field: str) -> Path:
    if not text:
        fail(f"missing {field}")
    p = Path(text)
    if p.is_absolute() or ".." in p.parts:
        fail(f"{field} must be a relative path inside the repo: {text}")
    return repo / p

def run(command, cwd=repo):
    if isinstance(command, str):
        command = ["sh", "-c", command]
    try:
        subprocess.run(command, cwd=cwd, check=True)
    except FileNotFoundError:
        fail(f"required tool not found while running: {command[0]}")
    except subprocess.CalledProcessError as exc:
        fail(f"command failed with exit {exc.returncode}: {' '.join(map(str, command))}")

XCODE_CLT_TOOLS = {"clang", "clang++", "swiftc"}
XCODE_CLT_ALIASES = {
    "xcode-clt",
    "xcode-command-line-tools",
    "command-line-tools",
    "xcode-cli-tools",
    "xcode-select",
    "clt",
}

def has_xcode_clt() -> bool:
    if platform.system() != "Darwin":
        return False
    if shutil.which("xcode-select") is None:
        return False
    result = subprocess.run(
        ["xcode-select", "-p"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )
    return result.returncode == 0

def need_xcode_clt(why: str) -> None:
    if platform.system() != "Darwin":
        fail(f"Xcode Command Line Tools are required for {why}, but this machine is not macOS")
    if not has_xcode_clt():
        fail(f"Xcode Command Line Tools are required for {why} (run: xcode-select --install)")

def need(tool: str, why: str) -> None:
    if shutil.which(tool) is None:
        fail(f"{tool} is required for {why}")
    # A placeholder clang/clang++/swiftc can exist on PATH on a fresh macOS
    # install before the Command Line Tools package itself is installed.
    if tool in XCODE_CLT_TOOLS and platform.system() == "Darwin" and not has_xcode_clt():
        fail(
            f"{tool} was found but Xcode Command Line Tools are not installed, "
            f"required for {why} (run: xcode-select --install)"
        )

PLATFORM_ALIASES = {
    "macos": "darwin",
    "mac": "darwin",
    "osx": "darwin",
    "darwin": "darwin",
    "linux": "linux",
    "windows": "windows",
    "win": "windows",
    "win32": "windows",
}

def normalize_platform(name: str) -> str:
    return PLATFORM_ALIASES.get(name.strip().lower(), name.strip().lower())

def check_platforms(root) -> None:
    wanted_raw = []
    for elem in root.iter():
        if tag(elem) in {"platform", "os"}:
            name = value(elem, "name", "os", "platform") or (elem.text or "").strip()
            if name:
                wanted_raw.append(name)
    if not wanted_raw:
        return
    current = normalize_platform(platform.system())
    wanted = {normalize_platform(name) for name in wanted_raw}
    if current not in wanted:
        fail(
            f"this package only supports {', '.join(sorted(wanted))}, "
            f"but this machine is {current}"
        )

def shell_words(text: str):
    return shlex.split(text) if text else []

def compile_source(command):
    name = command["name"]
    source = command.get("source", "")
    source_path = rel_path(source, f"source for command '{name}'")
    if not source_path.is_file():
        fail(f"source for command '{name}' does not exist: {source}")

    lang = (command.get("language") or LANG_BY_EXT.get(source_path.suffix.lower()) or "").lower()
    out = build_dir / name
    build_dir.mkdir(parents=True, exist_ok=True)
    extra = shell_words(command.get("args", ""))

    if lang in {"c"}:
        need("clang", f"C command '{name}'")
        run(["clang", str(source_path), "-o", str(out), *extra])
    elif lang in {"cpp", "c++"}:
        need("clang++", f"C++ command '{name}'")
        run(["clang++", str(source_path), "-o", str(out), *extra])
    elif lang in {"objc", "objective-c", "m"}:
        need("clang", f"Objective-C command '{name}'")
        frameworks = shell_words(command.get("frameworks", ""))
        if not frameworks:
            frameworks = ["AppKit" if "AppKit" in source_path.read_text(errors="ignore") or "Cocoa" in source_path.read_text(errors="ignore") else "Foundation"]
        args = ["clang", "-fobjc-arc", str(source_path)]
        for fw in frameworks:
            args.extend(["-framework", fw])
        run([*args, "-o", str(out), *extra])
    elif lang == "swift":
        need("swiftc", f"Swift command '{name}'")
        sources = [str(source_path)]
        sources_text = command.get("sources", "")
        if sources_text:
            sources = [str(rel_path(part, f"sources for command '{name}'")) for part in shell_words(sources_text)]
        run(["swiftc", *sources, "-o", str(out), *extra])
    elif lang in {"shell", "sh", "bash", "zsh"}:
        shutil.copy2(source_path, out)
        out.chmod(out.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    elif lang in INTERPRETERS:
        interpreter = command.get("interpreter") or INTERPRETERS[lang]
        need(interpreter, f"{lang} command '{name}'")
        out.write_text(f"#!/bin/sh\nexec {shlex.quote(interpreter)} {shlex.quote(str(source_path))} \"$@\"\n")
        out.chmod(0o755)
    elif lang == "go":
        need("go", f"Go command '{name}'")
        run(["go", "build", "-o", str(out), str(source_path), *extra])
    elif lang in {"rust", "rs"}:
        need("rustc", f"Rust command '{name}'")
        run(["rustc", str(source_path), "-o", str(out), *extra])
    elif lang in {"copy", "binary", "prebuilt"}:
        shutil.copy2(source_path, out)
        out.chmod(out.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    else:
        fail(f"command '{name}' has unsupported language '{lang or 'unknown'}'")

    return out

def find_output(command):
    name = command["name"]
    if command.get("output"):
        output = rel_path(command["output"], f"output for command '{name}'")
        if not output.is_file():
            fail(f"declared output for command '{name}' does not exist: {command['output']}")
        return output
    for candidate in (
        repo / name,
        repo / "build" / name,
        repo / "dist" / name,
        repo / "bin" / name,
        repo / ".build" / "release" / name,
        repo / ".build" / "debug" / name,
        build_dir / name,
    ):
        if candidate.is_file():
            return candidate
    fail(f"command '{name}' did not produce an executable; add output=\"path/to/{name}\"")

def command_elements(root):
    elems = []
    for elem in root.iter():
        if tag(elem) == "command":
            elems.append(elem)
    return elems

def parse_commands(root):
    commands = []
    for index, elem in enumerate(command_elements(root), 1):
        name = value(elem, "name", "id")
        source = value(elem, "source", "src", "file", "path")
        if not name and source:
            name = Path(source).stem
        if not safe_name(name):
            fail(f"command #{index} has invalid or missing name")
        command = {
            "name": name,
            "source": source,
            "language": value(elem, "language", "lang", "type", "compiler"),
            "interpreter": value(elem, "interpreter", "runtime"),
            "build": value(elem, "build", "build-command"),
            "output": value(elem, "output", "out", "binary", "install-from"),
            "args": value(elem, "args", "compiler-args", "flags"),
            "sources": value(elem, "sources"),
            "frameworks": value(elem, "frameworks"),
            "chmod": value(elem, "chmod", "executable"),
            "doc": value(elem, "doc", "docs", "documentation"),
        }
        if not command["source"] and not command["build"] and not command["output"]:
            fail(f"command '{name}' needs source, build, or output")
        commands.append(command)
    if not commands:
        fail("no <command> entries found")
    names = [cmd["name"] for cmd in commands]
    duplicates = sorted({name for name in names if names.count(name) > 1})
    if duplicates:
        fail("duplicate command names: " + ", ".join(duplicates))
    return commands

try:
    root = ET.parse(info_path).getroot()
except ET.ParseError as exc:
    fail(f"invalid XML in info.xml: line {exc.position[0]}, column {exc.position[1]}: {exc.msg}")
except OSError as exc:
    fail(f"cannot read info.xml: {exc}")

check_platforms(root)

requires = []
for elem in root.iter():
    if tag(elem) in {"require", "dependency", "tool"}:
        tool = value(elem, "name", "tool", "command") or (elem.text or "").strip()
        if tool:
            requires.append(tool)
for tool in requires:
    if tool.strip().lower() in XCODE_CLT_ALIASES:
        need_xcode_clt("info.xml requirement")
    else:
        need(tool, f"info.xml requirement")

commands = parse_commands(root)
install_dir.mkdir(parents=True, exist_ok=True)
installed_names = []

for command in commands:
    name = command["name"]
    if command["build"]:
        run(command["build"])
        built = find_output(command)
    elif command["output"] and not command["source"]:
        built = find_output(command)
    else:
        built = compile_source(command)
    if not built.is_file():
        fail(f"command '{name}' did not create a file")
    target = install_dir / name
    shutil.copy2(built, target)
    target.chmod(target.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    installed_names.append(name)

# Documentation linked from info.xml: doc="path" on <package> and/or on each <command>.
# Copied into $TLIB_CACHE_DIR/docs/<owner>__<repo>/ so `tlib docs` works offline.
doc_entries = []
package_elem = next((elem for elem in root.iter() if tag(elem) == "package"), root)
package_doc = value(package_elem, "doc", "docs", "documentation")
if package_doc:
    doc_entries.append(("package", package_doc, "the package"))
for command in commands:
    if command["doc"]:
        doc_entries.append((command["name"], command["doc"], f"command '{command['name']}'"))

manifest_dir.mkdir(parents=True, exist_ok=True)
manifest_name = module_key.replace("/", "__")
docs_dir = manifest_dir.parent / "docs" / manifest_name
shutil.rmtree(docs_dir, ignore_errors=True)
doc_tokens = []
for doc_name, doc_text, doc_owner in doc_entries:
    doc_src = rel_path(doc_text, f"doc for {doc_owner}")
    if not doc_src.is_file():
        fail(f"declared doc for {doc_owner} does not exist: {doc_text}")
    if repo not in doc_src.resolve().parents:
        fail(f"doc for {doc_owner} must stay inside the repo: {doc_text}")
    doc_rel = doc_src.relative_to(repo)
    doc_dst = docs_dir / doc_rel
    doc_dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(doc_src, doc_dst)
    doc_tokens.append(shlex.quote(f"{doc_name}={doc_rel}"))

(manifest_dir / manifest_name).write_text(
    "module=" + module_key + "\n"
    "installed_at=" + __import__("datetime").datetime.now().strftime("%Y-%m-%d %H:%M:%S") + "\n"
    "install_dir=" + str(install_dir) + "\n"
    "commands=" + " ".join(shlex.quote(name) for name in installed_names) + "\n"
    "metadata=info.xml\n"
    + ("docs=" + " ".join(doc_tokens) + "\n" if doc_tokens else "")
)
print("Installed: " + ", ".join(installed_names))
PY
}

install_legacy_repo_dir() {
  local repo_dir="$1"
  local module_key="${2:-local/${repo_dir:t}}"
  [ -d "$repo_dir/src" ] || die "repo must contain src/ or info.xml"
  [ -f "$repo_dir/make.sh" ] || die "repo must contain make.sh or info.xml"

  local build_dir="$repo_dir/.tlib-build"
  mkdir -p "$build_dir"

  run_step "Preparing" "Prepared" "Preparation failed" mkdir -p "$INSTALL_DIR" "$build_dir" || return 1
  (cd "$repo_dir" && run_step "Running make.sh" "make.sh complete" "make.sh failed" zsh ./make.sh) || return 1

  local installed=0
  local -a installed_names
  installed_names=()
  local source name built out
  for source in "$repo_dir"/src/*(.N); do
    [ -f "$source" ] || continue
    name="$(command_name_for_source "$source")"
    built="$(find_built_command "$repo_dir" "$name" || true)"
    if [ -z "$built" ]; then
      out="$build_dir/$name"
      run_step "Compiling $name" "Compiled $name" "Build failed" compile_one_source "$source" "$out" || return 1
      built="$out"
    fi
    run_step "Installing $name" "Installed $name" "Installation failed" install_command_file "$built" "$name" || return 1
    installed_names+=("$name")
    installed=$((installed + 1))
  done

  [ "$installed" -gt 0 ] || die "no source files found in src/"
  write_manifest "$module_key" "${installed_names[@]}"
}

install_repo_dir() {
  local repo_dir="$1"
  local module_key="${2:-local/${repo_dir:t}}"
  local message="${3:-Done. Installed successfully.}"
  if [ -f "$repo_dir/info.xml" ]; then
    install_info_xml "$repo_dir" "$module_key" || return 1
  else
    install_legacy_repo_dir "$repo_dir" "$module_key" || return 1
  fi
  finish_progress "$message"
  if ! on_path "$INSTALL_DIR"; then
    print -u2 -- "tlib: note: $INSTALL_DIR is not on your PATH, so the new command will say \"command not found\"."
    print -u2 -- "tlib: fix it with: $(path_fix_command)"
  fi
}

# For a bare name that is not installed yet: search GitHub for repos with exactly that name
# that tlib can install (info.xml or make.sh), show them, and only continue once the user
# picks one. Prints the chosen spec (Owner/Repo, or a raw URL when the default branch is not main).
discover_repo_spec() {
  local name="$1"
  local script
  have python3 || die "python3 is required to search GitHub for '$name'; use Owner/RepoName"
  script="$(cat <<'PY'
import json
import sys
import urllib.error
import urllib.parse
import urllib.request

name, default_owner = sys.argv[1], sys.argv[2]
known_owners = {o.lower() for o in sys.argv[3].split(",") if o}

def err(message):
    print(message, file=sys.stderr)

def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "tlib"})
    return urllib.request.urlopen(request, timeout=15)

# GitHub's name search also returns every repo that merely contains the words, ranked by stars,
# so an exact match can sit several pages down. Read up to 5 pages of 100 and keep exact names.
items = []
try:
    query = urllib.parse.quote(f"{name} in:name")
    for page in range(1, 6):
        with fetch(f"https://api.github.com/search/repositories?q={query}&sort=stars&per_page=100&page={page}") as response:
            batch = json.load(response)["items"]
        items.extend(batch)
        if len(batch) < 100:
            break
except urllib.error.HTTPError as exc:
    hint = " (rate limited, try again in a minute)" if exc.code in (403, 429) else ""
    err(f"tlib: GitHub search failed: HTTP {exc.code}{hint}. Use Owner/RepoName instead.")
    sys.exit(2)
except Exception as exc:
    err(f"tlib: GitHub search failed: {exc}. Use Owner/RepoName instead.")
    sys.exit(2)

def installable(item):
    base = f"https://raw.githubusercontent.com/{item['full_name']}/{item['default_branch']}/"
    for filename in ("info.xml", "make.sh"):
        try:
            with fetch(base + filename) as response:
                response.read(1)
            return True
        except Exception:
            continue
    return False

exact = [i for i in items if i["name"].lower() == name.lower() and not i["fork"]]
candidates = [i for i in exact[:30] if installable(i)]
# Trust order: the default owner, then owners you have already installed from, then by stars.
candidates.sort(key=lambda i: (
    i["owner"]["login"].lower() != default_owner.lower(),
    i["owner"]["login"].lower() not in known_owners,
    -i["stargazers_count"],
))
candidates = candidates[:8]
if not candidates:
    err(f"tlib: no installable repo named '{name}' found on GitHub (looked for an info.xml or make.sh). Use Owner/RepoName if it lives elsewhere.")
    sys.exit(1)

err(f"No installed package is named '{name}'. Found on GitHub:")
for number, item in enumerate(candidates, 1):
    description = (item["description"] or "no description")[:70]
    err(f"  {number}) {item['full_name']}  ({item['stargazers_count']} stars, updated {item['pushed_at'][:10]})  {description}")

if not (sys.stdin.isatty() and sys.stderr.isatty()):
    err("Run again with Owner/RepoName to choose one (tlib will not pick for you without a prompt).")
    sys.exit(3)

err("tlib installs and runs code from the repo you pick. Only continue if you trust its owner.")
if len(candidates) == 1:
    sys.stderr.write("Is this the right one? Install it? [y/N] ")
else:
    sys.stderr.write(f"Which one is right? [1-{len(candidates)}, or q to cancel] ")
sys.stderr.flush()
answer = sys.stdin.readline().strip().lower()
if len(candidates) == 1:
    chosen = candidates[0] if answer in ("y", "yes") else None
else:
    chosen = candidates[int(answer) - 1] if answer.isdigit() and 1 <= int(answer) <= len(candidates) else None
if chosen is None:
    err("tlib: cancelled")
    sys.exit(1)
if chosen["default_branch"] == "main":
    print(chosen["full_name"])
else:
    print(f"https://raw.githubusercontent.com/{chosen['full_name']}/{chosen['default_branch']}/")
PY
)"
  local manifest key
  local -a owners
  for manifest in "$MANIFEST_DIR"/*(N); do
    key="$(grep '^module=' "$manifest" || true)"
    key="${key#module=}"
    [[ "$key" == local/* || "$key" != */* ]] || owners+=("${key%%/*}")
  done
  python3 -c "$script" "$name" "$DEFAULT_OWNER" "${(j:,:)${(u)owners}}"
}

install_spec() {
  local spec="$1"
  local parts owner repo branch key repo_dir sha_file sha
  if is_bare_repo_name "$spec" && [ -z "$(installed_modules_named "$spec")" ]; then
    spec="$(discover_repo_spec "$spec")" || exit 1
  fi
  parts="$(repo_parts_from_spec "$spec")" || die "expected RepoName, Bluegrayfoo/RepoName, or a GitHub URL"
  owner="${parts[(w)1]}"
  repo="${parts[(w)2]}"
  branch="${parts[(w)3]}"
  key="$(module_key_from_parts "$owner" "$repo")"
  repo_dir="$CACHE_DIR/repos/${owner}/${repo}/${branch}"

  sha_file="${TMPDIR:-/tmp}/tlib-sha-$$-$RANDOM"
  sha=""
  if resolve_commit_to_file "$owner" "$repo" "$branch" "$sha_file" 2>/dev/null; then
    sha="$(cat "$sha_file")"
  fi
  rm -f "$sha_file"

  run_step "Downloading $owner/$repo" "Downloaded $owner/$repo" "Download failed" download_repo "$owner" "$repo" "$branch" "$repo_dir" || exit 1
  install_repo_dir "$repo_dir" "$key" || exit 1
  record_manifest_commit "$key" "$sha"
}

update_spec() {
  local spec="$1"
  local parts owner repo branch key manifest repo_dir sha_file latest installed
  parts="$(repo_parts_from_spec "$spec")" || die "expected RepoName, Bluegrayfoo/RepoName, or a GitHub URL"
  owner="${parts[(w)1]}"
  repo="${parts[(w)2]}"
  branch="${parts[(w)3]}"
  key="$(module_key_from_parts "$owner" "$repo")"
  manifest="$(manifest_path_for_key "$key")"
  [ -f "$manifest" ] || die "$key is not installed by tlib. Run: tlib install $key"
  repo_dir="$CACHE_DIR/repos/${owner}/${repo}/${branch}"

  sha_file="${TMPDIR:-/tmp}/tlib-sha-$$-$RANDOM"
  run_step "Checking $key for updates" "Checked $key" "Update check failed" resolve_commit_to_file "$owner" "$repo" "$branch" "$sha_file" || exit 1
  latest="$(cat "$sha_file")"
  rm -f "$sha_file"
  installed="$(manifest_commit "$key")"

  if [ "$installed" = "$latest" ]; then
    finish_progress "Already up to date. $key is at ${latest[1,7]}."
    return 0
  fi

  if [ -n "$installed" ]; then
    note_step "Update found: ${installed[1,7]} → ${latest[1,7]}"
  else
    note_step "No version on record, reinstalling at ${latest[1,7]}"
  fi

  run_step "Downloading $owner/$repo" "Downloaded $owner/$repo" "Download failed" download_repo "$owner" "$repo" "$branch" "$repo_dir" || exit 1
  install_repo_dir "$repo_dir" "$key" "Done. Updated $key to ${latest[1,7]}." || exit 1
  record_manifest_commit "$key" "$latest"
}

# Check every installed module against GitHub and report which have new
# commits. With --apply, update those that do.
update_scan() {
  local apply="${1:-}"
  local manifest key installed latest sha_file parts owner repo branch
  local -a outdated unknown failed
  local checked=0 current=0

  [ -d "$MANIFEST_DIR" ] || die "nothing is installed by tlib yet"
  for manifest in "$MANIFEST_DIR"/*(N); do
    key="$(grep '^module=' "$manifest" || true)"
    key="${key#module=}"
    [ -n "$key" ] || continue
    [[ "$key" == local/* ]] && continue
    parts="$(repo_parts_from_spec "$key")" || continue
    owner="${parts[(w)1]}"
    repo="${parts[(w)2]}"
    branch="${parts[(w)3]}"
    checked=$((checked + 1))

    sha_file="${TMPDIR:-/tmp}/tlib-sha-$$-$RANDOM"
    if ! run_step "Checking $key" "Checked $key" "Check failed for $key" resolve_commit_to_file "$owner" "$repo" "$branch" "$sha_file"; then
      failed+=("$key")
      continue
    fi
    latest="$(cat "$sha_file")"
    rm -f "$sha_file"
    installed="$(manifest_commit "$key")"

    if [ -z "$installed" ]; then
      note_step "$key: no version on record (installed before tlib tracked commits)"
      unknown+=("$key")
    elif [ "$installed" = "$latest" ]; then
      note_step "$key: up to date at ${latest[1,7]}"
      current=$((current + 1))
    else
      note_step "$key: update available ${installed[1,7]} → ${latest[1,7]}"
      outdated+=("$key")
    fi
  done

  [ "$checked" -gt 0 ] || die "nothing is installed by tlib yet"

  if [ "$apply" = "--apply" ] && [ "${#outdated[@]}" -gt 0 ]; then
    for key in "${outdated[@]}"; do
      update_spec "$key"
    done
    return 0
  fi

  local summary="$checked checked, $current up to date"
  if [ "${#outdated[@]}" -gt 0 ]; then
    summary="$summary, ${#outdated[@]} with updates: ${(j:, :)outdated}. Run: tlib updateScan --apply"
  fi
  if [ "${#unknown[@]}" -gt 0 ]; then
    summary="$summary. No version on record for ${(j:, :)unknown} — run tlib update on each to reinstall and start tracking"
  fi
  if [ "${#failed[@]}" -gt 0 ]; then
    summary="$summary. Could not check: ${(j:, :)failed}"
  fi
  finish_progress "$summary."
}

uninstall_spec() {
  local spec="$1"
  local parts owner repo key manifest commands line command
  parts="$(repo_parts_from_spec "$spec")" || die "expected RepoName, Bluegrayfoo/RepoName, or a GitHub URL"
  owner="${parts[(w)1]}"
  repo="${parts[(w)2]}"
  key="$(module_key_from_parts "$owner" "$repo")"
  manifest="$(manifest_path_for_key "$key")"
  [ -f "$manifest" ] || die "$key is not installed by tlib"
  line="$(grep '^commands=' "$manifest" || true)"
  commands="${line#commands=}"
  [ -n "$commands" ] || die "install manifest for $key has no commands"

  run_step "Reading install record" "Found install record" "Uninstall failed" test -f "$manifest" || return 1
  for command in ${(z)commands}; do
    run_step "Removing $command" "Removed $command" "Uninstall failed" rm -f "$INSTALL_DIR/$command" || return 1
  done
  rm -f "$manifest"
  rm -rf "$CACHE_DIR/docs/${key//\//__}"
  finish_progress "Done. Uninstalled $key."
}

# Prints the stored doc file for NAME ("package" or a command name) of module KEY, if one was linked.
doc_file_for() {
  local key="$1"
  local name="$2"
  local manifest="$(manifest_path_for_key "$key")"
  local line docs token entry
  [ -f "$manifest" ] || return 1
  line="$(grep '^docs=' "$manifest" || true)"
  docs="${line#docs=}"
  for token in ${(z)docs}; do
    entry="${(Q)token}"
    if [ "${entry%%=*}" = "$name" ]; then
      print -- "$CACHE_DIR/docs/${key//\//__}/${entry#*=}"
      return 0
    fi
  done
  return 1
}

# Names (package and commands) of module KEY that have docs linked.
doc_names_for() {
  local manifest="$(manifest_path_for_key "$1")"
  local line token entry
  [ -f "$manifest" ] || return 0
  line="$(grep '^docs=' "$manifest" || true)"
  for token in ${(z)${line#docs=}}; do
    entry="${(Q)token}"
    print -- "${entry%%=*}"
  done
}

print_doc_file() {
  local file="$1"
  [ -f "$file" ] || die "documentation file is missing: $file (reinstall with: tlib update)"
  if [ -t 1 ] && have less; then
    less -FRX "$file"
  else
    cat "$file"
  fi
}

list_docs() {
  local manifest key name file found=0
  for manifest in "$MANIFEST_DIR"/*(N); do
    key="$(sed -n 's/^module=//p' "$manifest" | head -1)"
    [ -n "$key" ] || continue
    local names=("${(@f)$(doc_names_for "$key")}")
    [ -n "${names[1]:-}" ] || continue
    found=1
    print -- "$key"
    for name in $names; do
      file="$(doc_file_for "$key" "$name")"
      print -- "  ${(r:18:)name} ${file#$CACHE_DIR/docs/${key//\//__}/}"
    done
  done
  [ "$found" -eq 1 ] || print -- "No installed package links documentation in its info.xml."
}

# tlib docs [CommandOrRepo]: print the documentation an installed package linked from info.xml.
show_docs() {
  local target="${1:-}"
  local manifest key line commands command file match_key="" parts owner repo
  if [ -z "$target" ]; then
    list_docs
    return
  fi

  # 1. an installed command name: its own doc, else its package's doc
  for manifest in "$MANIFEST_DIR"/*(N); do
    line="$(grep '^commands=' "$manifest" || true)"
    commands="${line#commands=}"
    for command in ${(z)commands}; do
      if [ "$command" = "$target" ]; then
        match_key="$(sed -n 's/^module=//p' "$manifest" | head -1)"
        break 2
      fi
    done
  done
  if [ -n "$match_key" ]; then
    if file="$(doc_file_for "$match_key" "$target")"; then
      print_doc_file "$file"
      return
    fi
    if file="$(doc_file_for "$match_key" package)"; then
      print -u2 -- "tlib: no documentation linked for command '$target'; showing the documentation for $match_key"
      print_doc_file "$file"
      return
    fi
    die "'$target' (from $match_key) has no documentation linked in its info.xml"
  fi

  # 2. an installed package (RepoName, Owner/RepoName or URL): its package doc
  parts="$(repo_parts_from_spec "$target")" || die "expected an installed command, RepoName, or Owner/RepoName"
  owner="${parts[(w)1]}"
  repo="${parts[(w)2]}"
  key="$(module_key_from_parts "$owner" "$repo")"
  [ -f "$(manifest_path_for_key "$key")" ] || die "'$target' is not an installed command or package"
  if file="$(doc_file_for "$key" package)"; then
    print_doc_file "$file"
    return
  fi
  local names=("${(@f)$(doc_names_for "$key")}")
  if [ -n "${names[1]:-}" ]; then
    die "$key has no package documentation; documented commands: ${names[*]} (try: tlib docs ${names[1]})"
  fi
  die "$key has no documentation linked in its info.xml"
}

doctor() {
  local ok=1
  print -- "TLib doctor"
  print -- "install dir: $INSTALL_DIR"
  print -- "cache dir: $CACHE_DIR"
  print -- "platform: $(uname -s)"
  if [ -d "$INSTALL_DIR" ] && [ -w "$INSTALL_DIR" ]; then print -- "✓ ~/cmds is writable"; else print -- "✗ ~/cmds is not writable or does not exist"; ok=0; fi
  if on_path "$INSTALL_DIR"; then print -- "✓ $INSTALL_DIR is on your PATH"; else print -- "✗ $INSTALL_DIR is not on your PATH, so installed commands will say \"command not found\" (run: $(path_fix_command))"; ok=0; fi
  for tool in curl tar zsh python3; do
    if have "$tool"; then print -- "✓ $tool found"; else print -- "✗ $tool missing"; ok=0; fi
  done
  if have clang; then print -- "✓ clang found"; else print -- "! clang missing, C/Objective-C builds will fail"; fi
  if have clang++; then print -- "✓ clang++ found"; else print -- "! clang++ missing, C++ builds will fail"; fi
  if have swiftc; then print -- "✓ swiftc found"; else print -- "! swiftc missing, Swift builds will fail"; fi
  if [ "$(uname -s)" = "Darwin" ]; then
    if xcode_clt_installed; then print -- "✓ Xcode Command Line Tools installed"; else print -- "! Xcode Command Line Tools missing, C/C++/Objective-C/Swift builds will fail (run: xcode-select --install)"; fi
  fi
  if have go; then print -- "✓ go found"; else print -- "! go missing, Go builds will fail"; fi
  if have rustc; then print -- "✓ rustc found"; else print -- "! rustc missing, Rust builds will fail"; fi
  [ "$ok" -eq 1 ] || return 1
}

main() {
  local cmd="${1:-}"
  case "$cmd" in
    install)
      [ "$#" -eq 2 ] || die "usage: tlib install RepoName"
      install_spec "$2"
      ;;
    install-owner)
      [ "$#" -eq 3 ] || die "usage: tlib install-owner Bluegrayfoo RepoName"
      install_spec "$2/$3"
      ;;
    local)
      [ "$#" -eq 2 ] || die "usage: tlib local /path/to/repo"
      run_step "Opening local module" "Opened local module" "Open failed" test -d "$2" || exit 1
      install_repo_dir "$2" "local/${2:t}"
      ;;
    update)
      [ "$#" -eq 2 ] || die "usage: tlib update RepoName"
      update_spec "$2"
      ;;
    updateScan)
      [ "$#" -eq 1 ] || [ "$2" = "--apply" ] || die "usage: tlib updateScan [--apply]"
      update_scan "${2:-}"
      ;;
    uninstall)
      [ "$#" -eq 2 ] || die "usage: tlib uninstall RepoName"
      uninstall_spec "$2"
      ;;
    docs)
      [ "$#" -le 2 ] || die "usage: tlib docs [CommandOrRepo]"
      show_docs "${2:-}"
      ;;
    doctor)
      doctor
      ;;
    --version)
      print -- "TLib 2, TLibH 1"
      ;;
    help|-h|--help|"")
      usage
      ;;
    *)
      die "unknown command: $cmd"
      ;;
  esac
}

main "$@"
