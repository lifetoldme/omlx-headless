#!/bin/bash
# =============================================================
# update.sh
# Update the headless oMLX LLM server.
#
# Usage:
#   ./scripts/update.sh              # update everything (default)
#   ./scripts/update.sh --omlx       # update oMLX via Homebrew only
#   ./scripts/update.sh --models     # re-download primary model only
#
# After oMLX updates, the brew service is restarted automatically.
# =============================================================

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()    { echo -e "${BLUE}[INFO]${NC}  $1"; }
log_success() { echo -e "${GREEN}[OK]${NC}    $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

# Build oMLX's native custom kernels from the release sdist into the venv.
# Homebrew's --with-custom-kernel needs full Xcode.app, which this box does
# not have (CommandLineTools + Apple's Metal.xctoolchain from
# scripts/setup-metal-toolchain.sh). A brew upgrade/reinstall wipes these
# kernels, so update.sh rebuilds them after the upgrade when they were
# present before it.
build_custom_kernels() {
  local version="$1"
  local venv
  venv="$(brew --prefix omlx)/libexec"
  local work
  work="$(mktemp -d /tmp/omlx-kernels.XXXXXX)"
  local url="https://github.com/jundot/omlx/archive/refs/tags/v${version}.tar.gz"
  log_info "Building oMLX ${version} custom kernels from source..."
  if ! "$venv/bin/pip" install --no-input --quiet "cmake>=3.27" "nanobind==3.1.0"; then
    log_warn "cmake/nanobind install failed"; rm -rf "$work"; return 1
  fi
  if ! curl -fsSL "$url" -o "$work/src.tar.gz"; then
    log_warn "could not download $url"; rm -rf "$work"; return 1
  fi
  mkdir -p "$work/src"
  tar -xzf "$work/src.tar.gz" -C "$work/src" --strip-components=1
  if ! ( cd "$work/src" && PATH="$venv/bin:$PATH" OMLX_WITH_CUSTOM_KERNEL=1 \
      CMAKE_ARGS="-DPython_EXECUTABLE=$venv/bin/python" \
      "$venv/bin/pip" wheel --no-deps --no-build-isolation --wheel-dir "$work/wheel" . ); then
    log_warn "custom kernel wheel build failed"; rm -rf "$work"; return 1
  fi
  if ! "$venv/bin/pip" install --no-input --no-deps --ignore-installed "$work"/wheel/omlx-*.whl; then
    log_warn "custom kernel wheel install failed"; rm -rf "$work"; return 1
  fi
  mkdir -p "$HOME/.omlx/kernels"
  cp "$work"/wheel/omlx-*.whl "$HOME/.omlx/kernels/" 2>/dev/null || true
  rm -rf "$work"
  if "$venv/bin/python" -c 'from omlx.custom_kernels import native_kernel_status as s; st=s(); assert st and all(r.get("available") for r in st.values())' >/dev/null 2>&1; then
    log_success "Custom kernels built and available"
    return 0
  fi
  log_warn "Custom kernel build finished but kernels did not all load"
  return 1
}

# Config
MODEL_DIR="/opt/models"
PRIMARY_MODEL_REPO="MLXBits/Qwen4-35B-A3B-Uncensored-oQ3.5e-mlx"
PRIMARY_MODEL_DIR="${MODEL_DIR}/qwen4-35b-a3b-uncensored-oq3.5e"
OMLX_PORT="8000"

# Parse args — default to all if none provided
UPDATE_OMLX=false
UPDATE_MODELS=false
if [ $# -eq 0 ]; then
  UPDATE_OMLX=true
  UPDATE_MODELS=true
else
  for arg in "$@"; do
    case "$arg" in
      --all)    UPDATE_OMLX=true; UPDATE_MODELS=true ;;
      --omlx)   UPDATE_OMLX=true ;;
      --models) UPDATE_MODELS=true ;;
      --help|-h)
        echo "Usage: $0 [--all | --omlx | --models]"
        exit 0
        ;;
      *) log_error "Unknown argument: $arg (use --all, --omlx, or --models)" ;;
    esac
  done
fi

echo ""
echo "=============================================="
echo "  Headless oMLX LLM Server — Update"
echo "=============================================="
echo ""

# --------------------------------------------------------------
# Update oMLX via Homebrew
# --------------------------------------------------------------
if [ "$UPDATE_OMLX" = true ]; then
  echo "--- oMLX ---"
  log_info "Updating Homebrew formulae..."
  brew update

  # Name the tap formula: the separate `omlx` cask (the macOS app) now shares
  # the short name. The brew upgrade replaces the Cellar venv, dropping both
  # the Qwen4 tokenizer deps and the custom kernels; re-add them below.
  OMLX_VENV="$(brew --prefix omlx)/libexec"
  HAVE_KERNELS=false
  if [ -x "$OMLX_VENV/bin/python" ]; then
    if "$OMLX_VENV/bin/python" -c 'from omlx.custom_kernels import native_kernel_status as s; st=s(); assert st and all(r.get("available") for r in st.values())' >/dev/null 2>&1; then
      HAVE_KERNELS=true
    fi
  fi
  log_info "Upgrading oMLX (jundot/omlx/omlx)..."
  if brew upgrade jundot/omlx/omlx; then
    log_success "oMLX upgraded"
    log_info "Installed version: $(brew info jundot/omlx/omlx | head -1)"
  else
    log_error "brew upgrade jundot/omlx/omlx failed — check \$(brew --prefix)/var/log/omlx.log"
  fi

  # A brew upgrade/reinstall replaces the Cellar venv. The Qwen4 tokenizer
  # needs xgrammar + tiktoken, so reinstall them or Qwen4 fails to load.
  if [ -x "$OMLX_VENV/bin/pip" ]; then
    log_info "Installing Qwen4 tokenizer dependencies into the oMLX venv..."
    "$OMLX_VENV/bin/pip" install --no-input --quiet xgrammar tiktoken \
      || log_warn "xgrammar/tiktoken install failed — Qwen4 models will not load until fixed"
  fi

  # Rebuild the custom kernels the upgrade wiped (only when they were present).
  if [ "$HAVE_KERNELS" = true ]; then
    if xcrun -sdk macosx metal --version >/dev/null 2>&1; then
      OMLX_VERSION="$(brew list --versions jundot/omlx/omlx | awk '{print $2}' | tail -1)"
      build_custom_kernels "$OMLX_VERSION" || log_warn "continuing without custom kernels — run scripts/update.sh --omlx again after fixing the build"
    else
      log_warn "Custom kernels were present before the upgrade but xcrun metal is missing — run scripts/setup-metal-toolchain.sh, then scripts/update.sh --omlx again"
    fi
  else
    log_warn "No custom kernels in this install (Qwen4 runs on slow generic paths). For kernels: scripts/setup-metal-toolchain.sh, then run update.sh --omlx twice or rebuild as described in README"
  fi

  log_info "Restarting oMLX brew service..."
  brew services restart omlx
  log_success "oMLX service restarted"

  # Re-allowlist the interpreter after upgrade — the Python binary path
  # changes on each omlx upgrade, so the old firewall rule no longer applies.
  # Only relevant when the macOS Application Firewall is enabled.
  sleep 5  # let the service come up and bind the port
  FW_STATE=$(/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null || echo "unknown")
  if echo "$FW_STATE" | grep -qi "disabled"; then
    log_success "Application Firewall is disabled — no rule refresh needed"
  elif pgrep -f "omlx serve" >/dev/null 2>&1; then
    OMLX_PID=$(pgrep -f "omlx serve" | head -1)
    OMLX_BIN=$(ps -p "$OMLX_PID" -o comm= 2>/dev/null || echo "")
    if [ -n "$OMLX_BIN" ] && [ -x "$OMLX_BIN" ]; then
      log_info "Re-allowlisting oMLX listener in macOS firewall..."
      if sudo -n /usr/libexec/ApplicationFirewall/socketfilterfw --add "$OMLX_BIN" 2>/dev/null \
        && sudo -n /usr/libexec/ApplicationFirewall/socketfilterfw --unblock "$OMLX_BIN" 2>/dev/null; then
        log_success "Firewall rule refreshed for: ${OMLX_BIN}"
      else
        log_warn "Firewall refresh needs sudo — run manually:"
        log_warn "  sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add \"$OMLX_BIN\""
        log_warn "  sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblock \"$OMLX_BIN\""
      fi
    else
      log_warn "Could not find oMLX listener binary to re-allowlist"
      log_warn "Run manually: sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add \$(ps -p \$(pgrep -f 'omlx serve' | head -1) -o comm=)"
    fi
  else
    log_warn "oMLX process not found after restart — firewall rule not refreshed"
  fi
  echo ""
fi

# --------------------------------------------------------------
# Re-download primary model (catches upstream revisions)
# --------------------------------------------------------------
if [ "$UPDATE_MODELS" = true ]; then
  echo "--- Models ---"
  if ! command -v hf >/dev/null 2>&1; then
    log_warn "huggingface-cli not found — skipping model update"
  else
    log_info "Re-downloading primary model (idempotent — only fetches changes)..."
    log_info "  ${PRIMARY_MODEL_REPO} → ${PRIMARY_MODEL_DIR}"
    hf download "$PRIMARY_MODEL_REPO" --local-dir "$PRIMARY_MODEL_DIR"
    log_success "Primary model is up to date"
  fi
  echo ""
fi

# --------------------------------------------------------------
# Post-update health check
# --------------------------------------------------------------
echo "=============================================="
echo "  Post-update Health Check"
echo "=============================================="

log_info "Waiting 10 seconds for oMLX to settle..."
sleep 10

if brew services info omlx 2>/dev/null | grep -qi "running"; then
  log_success "oMLX brew service is running"
else
  log_warn "oMLX brew service not reporting as running"
fi

if curl -sf --max-time 10 "http://localhost:${OMLX_PORT}/v1/models" >/dev/null 2>&1; then
  log_success "oMLX API responding on :${OMLX_PORT}"
else
  log_warn "oMLX API not responding — model may still be loading"
fi

echo ""
echo "=============================================="
echo "  Update complete!"
echo "=============================================="
echo ""