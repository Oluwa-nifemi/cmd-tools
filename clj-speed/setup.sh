#!/bin/bash
# One-command installer for clj-speed (fastlein + clojure-lsp-fast) on macOS and Linux.
# Idempotent: safe to re-run after git pull or JDK upgrades. Does not mutate editor configs.
set -eu
unset CDPATH

ROOT=$(cd "$(dirname "$0")" && pwd -P)
REPL_PREFIX="${HOME}/.local/share/fastlein"
LSP_DIR="${HOME}/.local/clojure-lsp-fast"
LINK_DIR=""
EXPLICIT_JAVA_HOME=""
SKIP_REPL=0
SKIP_LSP=0
CHECK_ONLY=0
PRINT_EDITOR_CONFIG=0

usage() {
  cat <<'EOF'
Usage: setup.sh [OPTIONS]

Install fastlein (fast Clojure REPL startup) and clojure-lsp-fast (AOT-cached LSP).

Options:
  --repl-prefix DIR      Install directory for fastlein (default: ~/.local/share/fastlein)
  --lsp-dir DIR          Install directory for clojure-lsp-fast (default: ~/.local/clojure-lsp-fast)
  --link-dir DIR         Optional PATH directory to symlink fastlein (e.g. ~/.local/bin)
  --java-home DIR        Explicit JDK home (default: auto-detected JDK >= 25)
  --skip-repl            Skip installing fastlein
  --skip-lsp             Skip building and installing clojure-lsp-fast
  --check-only           Run prerequisite checks and JDK detection without installing
  --print-editor-config  Print copy-pasteable editor snippets (Zed, VS Code/Calva, Emacs, Neovim)
  -h, --help             Show this help message
EOF
}

die() {
  echo "setup.sh: $*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repl-prefix) [ $# -gt 1 ] || die "--repl-prefix requires a directory"; REPL_PREFIX="$2"; shift 2 ;;
    --repl-prefix=*) REPL_PREFIX="${1#*=}"; shift ;;
    --lsp-dir) [ $# -gt 1 ] || die "--lsp-dir requires a directory"; LSP_DIR="$2"; shift 2 ;;
    --lsp-dir=*) LSP_DIR="${1#*=}"; shift ;;
    --link-dir) [ $# -gt 1 ] || die "--link-dir requires a directory"; LINK_DIR="$2"; shift 2 ;;
    --link-dir=*) LINK_DIR="${1#*=}"; shift ;;
    --java-home) [ $# -gt 1 ] || die "--java-home requires a directory"; EXPLICIT_JAVA_HOME="$2"; shift 2 ;;
    --java-home=*) EXPLICIT_JAVA_HOME="${1#*=}"; shift ;;
    --skip-repl) SKIP_REPL=1; shift ;;
    --skip-lsp) SKIP_LSP=1; shift ;;
    --check-only) CHECK_ONLY=1; shift ;;
    --print-editor-config) PRINT_EDITOR_CONFIG=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (run with --help)" ;;
  esac
done

fastlein_cmd() {
  if [ -n "$LINK_DIR" ]; then
    printf '%s/fastlein\n' "${LINK_DIR%/}"
  else
    printf '%s/fastlein\n' "${REPL_PREFIX%/}"
  fi
}

print_editor_config() {
  local lsp_bin="${LSP_DIR%/}/clojure-lsp"
  local fl_bin
  fl_bin="$(fastlein_cmd)"
  cat <<EOF
=== Editor Configuration Snippets ===
(Nothing was written to your editor configs. Copy the snippet for your editor.)

--- Zed (~/.config/zed/settings.json) ---
{
  "lsp": {
    "clojure-lsp": {
      "binary": {
        "path": "${lsp_bin}"
      }
    }
  }
}

--- VS Code / Calva (settings.json) ---
{
  "calva.clojureLspPath": "${lsp_bin}"
}

--- Emacs (eglot) ---
(with-eval-after-load 'eglot
  (add-to-list 'eglot-server-programs
               '((clojure-mode clojurescript-mode clojurec-mode clojure-ts-mode)
                 "${lsp_bin}")))

--- Emacs (lsp-mode) ---
(setq lsp-clojure-custom-server-command '("${lsp_bin}"))

--- Neovim (0.11+ vim.lsp.config) ---
vim.lsp.config('clojure_lsp', {
  cmd = { '${lsp_bin}' },
})
vim.lsp.enable('clojure_lsp')

-- Older nvim-lspconfig:
-- require('lspconfig').clojure_lsp.setup({ cmd = { '${lsp_bin}' } })

--- REPL (fastlein) ---
Command: ${fl_bin} repl :headless
Status:  ${fl_bin} :status
Prepare: cd /path/to/your/clojure-repo && ${fl_bin} :prepare
EOF
}

if [ "$PRINT_EDITOR_CONFIG" -eq 1 ] && [ "$CHECK_ONLY" -eq 0 ]; then
  print_editor_config
  exit 0
fi

resolve_java_home() {
  local java_bin="$1"
  [ -x "$java_bin" ] || return 1
  local jh
  jh="$("$java_bin" -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java\.home = //p' | head -n 1)"
  if [ -n "$jh" ] && [ -x "$jh/bin/java" ]; then
    printf '%s\n' "$jh"
    return 0
  fi
  return 1
}

java_major_version() {
  local java_bin="$1"
  local ver
  ver="$("$java_bin" -version 2>&1 | sed -n 's/.*version "\([^"]*\)".*/\1/p' | head -n 1)"
  case "$ver" in
    1.*) printf '%s\n' "$ver" | cut -d. -f2 ;;
    *)   printf '%s\n' "$ver" | sed 's/[^0-9].*//' ;;
  esac
}

detect_jdk() {
  if [ -n "$EXPLICIT_JAVA_HOME" ]; then
    resolve_java_home "$EXPLICIT_JAVA_HOME/bin/java"
    return $?
  fi
  sh "$ROOT/lsp/auto-repair.sh" --print-jdk 2>/dev/null
}

OS_NAME="$(uname -s)"
MISSING_ITEMS=""
add_missing() {
  if [ -z "$MISSING_ITEMS" ]; then
    MISSING_ITEMS="$1"
  else
    MISSING_ITEMS="$MISSING_ITEMS $1"
  fi
}

check_cmd() {
  local name="$1"
  local required="$2"
  local path
  if path="$(command -v "$name" 2>/dev/null)"; then
    printf '  [ok]      %-10s %s\n' "$name" "$path"
  elif [ "$required" = "1" ]; then
    printf '  [missing] %-10s not found on PATH\n' "$name"
    add_missing "$name"
  else
    printf '  [skip]    %-10s not required with current flags\n' "$name"
  fi
}

print_install_hints() {
  echo ""
  echo "Install missing prerequisites:"
  if [ "$OS_NAME" = "Darwin" ]; then
    local brew_pkgs=""
    for item in $MISSING_ITEMS; do
      case "$item" in
        git)     brew_pkgs="$brew_pkgs git" ;;
        rustc|cargo)
          case " $brew_pkgs " in *" rust "*) ;; *) brew_pkgs="$brew_pkgs rust" ;; esac ;;
        lein)    brew_pkgs="$brew_pkgs leiningen" ;;
        clojure) brew_pkgs="$brew_pkgs clojure/tools/clojure" ;;
        jdk)     brew_pkgs="$brew_pkgs openjdk" ;;
      esac
    done
    echo "  # macOS (Homebrew):"
    echo "  brew install${brew_pkgs}"
    case " $MISSING_ITEMS " in
      *" jdk "*)
        echo "  # Then ensure JDK >= 25 is visible (or pass --java-home):"
        echo "  export JAVA_HOME=\"\$(brew --prefix openjdk)/libexec/openjdk.jdk/Contents/Home\""
        ;;
    esac
  else
    echo "  # Linux:"
    for item in $MISSING_ITEMS; do
      case "$item" in
        git)
          echo "  # git:      sudo apt-get install -y git   (or: sudo dnf install -y git)" ;;
        rustc|cargo)
          echo "  # rust:     curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh && source \"\$HOME/.cargo/env\"" ;;
        lein)
          echo "  # lein:     curl -fsSL https://codeberg.org/leiningen/leiningen/raw/branch/stable/bin/lein -o ~/.local/bin/lein && chmod +x ~/.local/bin/lein" ;;
        clojure)
          echo "  # clojure:  curl -fsSL https://github.com/clojure/brew-install/releases/latest/download/linux-install.sh | sudo bash" ;;
        jdk)
          echo "  # JDK >=25: sdk install java 27-open   (via https://sdkman.io)  or install OpenJDK 25+ and set JAVA_HOME" ;;
      esac
    done
  fi
}

DETECTED_JDK=""
DETECTED_JDK_MAJOR=0

run_preflight() {
  echo "clj-speed preflight (${OS_NAME} $(uname -m))"
  check_cmd git 1
  if [ "$SKIP_REPL" -eq 0 ]; then
    check_cmd rustc 1
    check_cmd lein 1
  else
    check_cmd rustc 0
    check_cmd lein 0
  fi
  if [ "$SKIP_LSP" -eq 0 ]; then
    check_cmd cargo 1
    check_cmd clojure 1
  else
    check_cmd cargo 0
    check_cmd clojure 0
  fi

  if DETECTED_JDK="$(detect_jdk)" && [ -n "$DETECTED_JDK" ] && [ -x "$DETECTED_JDK/bin/java" ]; then
    DETECTED_JDK_MAJOR="$(java_major_version "$DETECTED_JDK/bin/java")"
    case "$DETECTED_JDK_MAJOR" in
      ''|*[!0-9]*) DETECTED_JDK_MAJOR=0 ;;
    esac
    if [ "$DETECTED_JDK_MAJOR" -ge 25 ]; then
      printf '  [ok]      %-10s JDK %s (%s)\n' "jdk" "$DETECTED_JDK_MAJOR" "$DETECTED_JDK"
      if [ "$SKIP_REPL" -eq 0 ] && [ "$DETECTED_JDK_MAJOR" -lt 27 ]; then
        printf '  [warn]    %-10s fastlein expects JDK 27 for image AOT; clojure-lsp-fast works on JDK 25+\n' "jdk"
      fi
    else
      printf '  [missing] %-10s found JDK %s at %s, but JDK >= 25 is required\n' "jdk" "$DETECTED_JDK_MAJOR" "$DETECTED_JDK"
      add_missing jdk
    fi
  else
    printf '  [missing] %-10s no JDK >= 25 found\n' "jdk"
    add_missing jdk
  fi

  if [ -n "$MISSING_ITEMS" ]; then
    print_install_hints
    return 1
  fi
  echo "Preflight passed."
  return 0
}

if ! run_preflight; then
  exit 1
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
  if [ "$PRINT_EDITOR_CONFIG" -eq 1 ]; then
    echo ""
    print_editor_config
  fi
  exit 0
fi

if [ "$SKIP_REPL" -eq 1 ] && [ "$SKIP_LSP" -eq 1 ]; then
  echo "Both --skip-repl and --skip-lsp were set; nothing to install."
  exit 0
fi

if [ "$SKIP_REPL" -eq 0 ]; then
  echo ""
  echo "==> Installing fastlein into ${REPL_PREFIX}"
  if [ -n "$LINK_DIR" ]; then
    mkdir -p "$LINK_DIR"
    bash "$ROOT/repl/install.sh" --prefix "$REPL_PREFIX" --link "$LINK_DIR"
  else
    bash "$ROOT/repl/install.sh" --prefix "$REPL_PREFIX"
  fi
fi

if [ "$SKIP_LSP" -eq 0 ]; then
  echo ""
  echo "==> Building clojure-lsp-fast"
  bash "$ROOT/lsp/build.sh"
  echo ""
  echo "==> Installing clojure-lsp-fast into ${LSP_DIR} (JDK: ${DETECTED_JDK})"
  bash "$ROOT/lsp/install.sh" "$LSP_DIR" "$DETECTED_JDK"
fi

echo ""
echo "=== Setup Complete ==="
if [ "$SKIP_REPL" -eq 0 ]; then
  echo "  fastlein:         $(fastlein_cmd)"
fi
if [ "$SKIP_LSP" -eq 0 ]; then
  echo "  clojure-lsp-fast: ${LSP_DIR%/}/clojure-lsp"
fi
echo ""
echo "Next steps:"
echo "  1. Print editor snippets: bash ${ROOT}/setup.sh --print-editor-config --lsp-dir \"${LSP_DIR}\" --repl-prefix \"${REPL_PREFIX}\""
echo "  2. Verify installation:   python3 ${ROOT}/health-check.py --smoke"
if [ "$SKIP_REPL" -eq 0 ]; then
  echo "  3. Warm a repo image:     cd /path/to/repo && $(fastlein_cmd) :prepare"
fi
