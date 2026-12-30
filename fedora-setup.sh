#!/usr/bin/env bash
#
# fedora-setup.sh — set up, update and maintain Fedora GNOME with one command
#
# Target:  Fedora 41+ (dnf5), Workstation or another GNOME spin, on a laptop.
#          This file is the common part. Hardware extras live in machines/
#          and are loaded only on the machine they are for:
#            machines/thinkpad.sh    ThinkPad (written on a T14 Gen 1 AMD)
#            machines/macbook-t2.sh  T2 MacBook running KAIT2EN Fedora
#          Anything else gets the common stages only.
#
# Usage:
#   ./fedora-setup.sh                  set up a fresh install, or maintain it
#   ./fedora-setup.sh --dry-run        show every change, make none
#   ./fedora-setup.sh --yes            no confirmation prompt
#   ./fedora-setup.sh --quiet          only warnings and errors
#   ./fedora-setup.sh --reapply-settings  set every preference again, over yours
#   ./fedora-setup.sh gpu media apps   run only those stages
#   ./fedora-setup.sh --skip audio     run everything except audio
#   ./fedora-setup.sh health           read-only health report
#   ./fedora-setup.sh release          upgrade to the next Fedora release
#   ./fedora-setup.sh --help           this text
#
# Fresh install, nothing cloned yet:
#   bash <(curl -fsSL https://raw.githubusercontent.com/Rev4N1/fedora-laptop-setup/main/fedora-setup.sh)
#
# Every stage checks what is already done and skips it, so the same plain run
# both installs and maintains. Re-running updates dnf, Flatpak, firmware and
# the GitHub-only apps, checks the machine, and cleans up. Preferences are set
# on the first install only, so a re-run never changes your own choices;
# --reapply-settings sets them all again. It also updates itself from git
# before doing anything.
#
# Stages:
#   config     dnf tuning, optional hostname, install `fedora-setup` in ~/.local/bin
#   update     system upgrade, fwupd refresh
#   rpmfusion  RPM Fusion free/nonfree, AppStream data, OpenH264 repo
#   flatpak    Flathub (full repo), drop duplicate Fedora remotes
#   gpu        VA-API hardware video decode drivers for AMD and Intel GPUs
#   media      full ffmpeg, multimedia group, GStreamer codecs
#   apps       VS Code, Helium, Spotifast, Nuvio, Discord, archive tools
#   audio      speaker profile, if the machine has one (ThinkPad T14 Gen 1)
#   vpn        import wireguard/*.conf into NetworkManager
#   gnome      GNOME preferences, extensions, terminal transparency
#   laptop     tuned, TRIM, boot, battery, then the machine's own extras
#   sweep      final dnf/Flatpak/GNOME extension/firmware update pass
#   health     read-only health report
#   cleanup    autoremove, journal, Flatpak runtimes, package cache
#
# Internal stage:
#   session    re-applies the desktop-only steps at the next login
#
# Optional stage (not part of a full run):
#   release    upgrade to the next Fedora release (dnf system-upgrade)
#
# Settings: edit the block at the top of this script — there is no config file.
# Logs: ~/.local/state/fedora-setup/logs/
# WireGuard: put *.conf in wireguard/ next to this script (git-ignored).
#
# Read this before you run it. Not official Fedora documentation.

set -Eeuo pipefail

VERSION="3.3"

# ---------------------------------------------------------------- settings ---

# Your settings. Edit them here: there is no separate config file.
CFG_HOSTNAME=""              # hostname to set; empty = leave it alone
CFG_BROWSER="helium"         # default browser on first install: helium | none
CFG_TOUCHPAD_SPEED="0.45"    # GNOME pointer speed, -1.0 (slow) .. 1.0 (fast)
CFG_EXTRA_PACKAGES=""        # extra dnf packages, space separated
REBOOT_PROMPT=1              # ask "reboot now?" when a new kernel waits: 1 | 0

# ThinkPad only (machines/thinkpad.sh):
# shellcheck disable=SC2034  # read by the machine file
CFG_AUDIO="auto"             # speaker profile: auto (T14 Gen 1) | off | force (any ThinkPad)
# shellcheck disable=SC2034
CFG_FPRINT_FIX="keepalive"   # fingerprint wake-up delay fix: keepalive | usb | both | off
# shellcheck disable=SC2034
CFG_CARDREADER_FIX="on"      # keep the Realtek SD card reader awake so it sees cards: on | off

# ------------------------------------------------------------------ state ---

DRY_RUN=0
ASSUME_YES=0
QUIET=0
SELF_UPDATE=1
NO_REBOOT=0
FORCE_SETTINGS=0

STAGES=()
SKIP_STAGES=()
ORIG_ARGS=("$@")

# Stages run by a plain invocation, in order. "session" is deliberately not in
# this list: it only makes sense after a graphical login and is scheduled by
# the script itself when a step needs a desktop session.
DEFAULT_STAGES=(config update rpmfusion flatpak gpu media apps audio vpn gnome laptop sweep health cleanup)
EXTRA_STAGES=(session release)
ALL_STAGES=("${DEFAULT_STAGES[@]}" "${EXTRA_STAGES[@]}")

# Resolve the script's real path, following the ~/.local/bin/fedora-setup
# symlink back into the checkout so wireguard/ and git
# self-update all work from either entry point. Under `bash <(curl ...)` or
# `curl ... | bash` there is no file: main() then bootstraps a checkout.
SELF_PATH=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SELF_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
  SCRIPT_DIR="$(dirname "$SELF_PATH")"
else
  SCRIPT_DIR="$PWD"
fi

REPO_URL="https://github.com/Rev4N1/fedora-laptop-setup.git"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/fedora-setup"
INSTALLED_PATH="${XDG_BIN_HOME:-$HOME/.local/bin}/fedora-setup"
FIRST_DONE="$STATE_DIR/first-setup.done"
FIRST_RUN=1
[[ -f "$FIRST_DONE" ]] && FIRST_RUN=0
# Preferences (GNOME, hostname, login, audio routing) are set on the first
# install only: re-runs install and update software but never change a
# setting someone may have picked since. When the first run has no desktop
# session, this marker carries "first install" over to the login run that
# applies the desktop preferences.
SETTINGS_PENDING="$STATE_DIR/first-settings.pending"
fresh_install() {
  (( FIRST_RUN || FORCE_SETTINGS )) || [[ -f "$SETTINGS_PENDING" ]]
}

# Set when a stage could not do its desktop-only work (no session bus), so the
# script can queue a one-shot autostart entry instead of asking you to do it.
SESSION_PENDING=0
EXT_UPDATES_STAGED=0

# ---------------------------------------------------------------- plumbing ---

if [[ -t 1 ]]; then
  C_OK=$'\033[1;32m'; C_INFO=$'\033[1;34m'; C_WARN=$'\033[1;33m'
  C_ERR=$'\033[1;31m'; C_DIM=$'\033[2m';    C_OFF=$'\033[0m'
else
  C_OK=''; C_INFO=''; C_WARN=''; C_ERR=''; C_DIM=''; C_OFF=''
fi

log()  { (( QUIET )) || printf '%s==>%s %s\n' "$C_INFO" "$C_OFF" "$*"; }
ok()   { (( QUIET )) || printf '%s  ok%s %s\n'  "$C_OK"   "$C_OFF" "$*"; }
warn() { printf '%s  !!%s %s\n'  "$C_WARN" "$C_OFF" "$*" >&2; }
die()  { printf '%s ERR%s %s\n'  "$C_ERR"  "$C_OFF" "$*" >&2; exit 1; }

step() { (( QUIET )) || printf '\n%s────── %s ──────%s\n' "$C_INFO" "$*" "$C_OFF"; }

# run CMD... — echoes then executes, or just echoes under --dry-run
run() {
  (( QUIET )) || printf '%s  $ %s%s\n' "$C_DIM" "$*" "$C_OFF"
  (( DRY_RUN )) && return 0
  "$@"
}

# run_sh 'shell string' — for commands needing brace expansion, globs or pipes
run_sh() {
  (( QUIET )) || printf '%s  $ %s%s\n' "$C_DIM" "$1" "$C_OFF"
  (( DRY_RUN )) && return 0
  bash -c "$1"
}

# report 'shell string' 'warning' — run a read-only check and only print its
# output, plus the warning, when it found something. Keeps re-runs quiet.
report() {
  (( QUIET )) || printf '%s  $ %s%s\n' "$C_DIM" "$1" "$C_OFF"
  (( DRY_RUN )) && return 0
  local out
  out="$(bash -c "$1" 2>/dev/null || true)"
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out"
    warn "$2"
  else
    ok "nothing found"
  fi
}

have()      { command -v "$1" >/dev/null 2>&1; }
installed() { rpm -q "$1" >/dev/null 2>&1; }

# The newest installed kernel, in uname -r form.
newest_kernel() {
  rpm -q kernel-core --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null | sort -V | tail -n1 || true
}

# ask_yes PROMPT — a y/N question that still works after stdout/stderr have
# been piped through tee. The prompt is written straight to the controlling
# terminal, otherwise tee's buffering can swallow it and the script looks
# frozen while it waits for an answer nobody can see.
ask_yes() {
  local reply=""
  if [[ -r /dev/tty ]]; then
    read -rp "$1" reply </dev/tty 2>/dev/tty || reply=""
  else
    read -rp "$1" reply || reply=""
  fi
  [[ "$reply" =~ ^[Yy]$ ]]
}

# contains 'haystack' 'needle'
# grep -q in a pipeline is dangerous under `set -o pipefail`: grep exits at the
# first match, the producer gets SIGPIPE, and the whole pipeline is reported as
# failed even though the match succeeded. Capture first, then test the string.
contains() { [[ $1 == *"$2"* ]]; }

# write_file PATH <<'EOF' ... — write a user file, honouring --dry-run.
write_file() {
  local path=$1
  if (( DRY_RUN )); then
    (( QUIET )) || printf '%s  $ write %s%s\n' "$C_DIM" "$path" "$C_OFF"
    cat >/dev/null
    return 0
  fi
  cat >"$path"
}

# write_root_file PATH <<'EOF' ... — same, but through sudo.
write_root_file() {
  local path=$1
  if (( DRY_RUN )); then
    (( QUIET )) || printf '%s  $ write %s%s\n' "$C_DIM" "$path" "$C_OFF"
    cat >/dev/null
    return 0
  fi
  sudo tee "$path" >/dev/null
}

# gset SCHEMA KEY VALUE — a GNOME preference for the *current user*.
# Never call this under sudo: it would write to root's dconf, not yours.
GSETTINGS_SCHEMAS=""
GSETTINGS_SCHEMAS_READ=0
gset() {
  if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
    warn "no session bus — skipping GNOME setting: $1 $2"
    return 0
  fi
  if (( ! GSETTINGS_SCHEMAS_READ )); then
    GSETTINGS_SCHEMAS="$(gsettings list-schemas 2>/dev/null || true)"
    GSETTINGS_SCHEMAS_READ=1
  fi
  if ! grep -qx "$1" <<<"$GSETTINGS_SCHEMAS"; then
    ok "schema $1 not on this system, skipping $2"
    return 0
  fi
  if ! gsettings writable "$1" "$2" >/dev/null 2>&1; then
    warn "not writable on this system, skipping: $1 $2"
    return 0
  fi
  run gsettings set "$1" "$2" "$3"
}

# Install only what is missing, so re-runs stay quiet and fast.
dnf_install() {
  local missing=() present=() p
  for p in "$@"; do
    if installed "$p"; then present+=("$p"); else missing+=("$p"); fi
  done
  (( ${#present[@]} == 0 )) || dnf_keep "${present[@]}"
  if (( ${#missing[@]} == 0 )); then
    ok "already installed: $*"
    return 0
  fi
  run sudo dnf install -y "${missing[@]}"
}

# dnf_keep PKG... — a package that came in as a dependency (of a desktop
# app, or of another tool) stays marked that way when the script asks for
# it later, so 'dnf autoremove' would take it away and the next run put it
# back. Mark the ones the script wants as installed on purpose. The list of
# unneeded packages is read once per run.
UNNEEDED=""
UNNEEDED_READ=0
dnf_keep() {
  if (( ! UNNEEDED_READ )); then
    UNNEEDED="$(dnf repoquery --unneeded --qf '%{name}\n' 2>/dev/null || true)"
    UNNEEDED_READ=1
  fi
  [[ -n $UNNEEDED ]] || return 0
  local p keep=()
  for p in "$@"; do
    grep -qxF -- "$p" <<<"$UNNEEDED" && keep+=("$p")
  done
  (( ${#keep[@]} )) || return 0
  run sudo dnf mark user "${keep[@]}" || { warn "could not mark as wanted: ${keep[*]}"; return 0; }
  # Drop newly marked packages from the cached list so another stage asking
  # for the same package (e.g. libva-utils) does not mark it twice.
  if (( ! DRY_RUN )); then
    local remaining="" line
    while IFS= read -r line; do
      [[ -n $line ]] || continue
      for p in "${keep[@]}"; do [[ $line == "$p" ]] && continue 2; done
      remaining+="$line"$'\n'
    done <<<"$UNNEEDED"
    UNNEEDED="$remaining"
  fi
}

# Same, but a failure is a warning: one unavailable optional package must not
# stop a maintenance run.
dnf_try() {
  dnf_install "$@" || warn "could not install: $*"
}

# repo_enabled ID — compare against captured output, never a live pipe.
repo_enabled() {
  local list
  list="$(dnf repolist --enabled 2>/dev/null || true)"
  [[ $list == *"$1"* ]]
}

flatpak_installed() {
  local list
  list="$(flatpak list --app --columns=application 2>/dev/null || true)"
  grep -qxF -- "$1" <<<"$list"
}

flatpak_install() {
  local missing=() p scope=""
  for p in "$@"; do
    flatpak_installed "$p" || missing+=("$p")
  done
  if (( ${#missing[@]} == 0 )); then
    ok "flatpaks already installed: $*"
    return 0
  fi
  scope="$(flatpak_remote_scope flathub || true)"
  if [[ $scope == user ]]; then
    run flatpak install -y --noninteractive --user flathub "${missing[@]}" \
      || warn "could not install Flatpaks: ${missing[*]}"
    return 0
  fi
  run sudo flatpak install -y --noninteractive --system flathub "${missing[@]}" \
    || run flatpak install -y --noninteractive --user flathub "${missing[@]}" \
    || warn "could not install Flatpaks: ${missing[*]}"
}

# gh_rpm NAME REPO ASSET_REGEX [INSTALLED_NAME_PREFIX]
# Install or upgrade an app that is only published as an RPM on GitHub Releases
# (no dnf repo, so 'dnf upgrade' never sees new versions). The installed release
# tag is remembered, so re-runs skip the download unless a newer release is out.
gh_rpm() {
  local pkg="$1" repo="$2" pattern="$3" prefix="${4:-$1}"
  local stamp="$STATE_DIR/$pkg.tag" json tag url namelist cached_tag="" latest_url=""
  local -a dnf_args=()

  # Lower-cased: upstream RPM names do not always match the repo's casing.
  namelist="$(rpm -qa --qf '%{NAME}\n' 2>/dev/null || true)"
  cached_tag="$(cat "$stamp" 2>/dev/null || true)"
  if [[ -n "$cached_tag" ]] && grep -qiE "^${prefix}" <<<"$namelist"; then
    # Check the HTML redirect first: unlike api.github.com (60 req/hr), it is
    # not rate-limited and lets up-to-date maintenance runs skip the API call.
    latest_url="$(curl -fsSIL --max-time 15 -o /dev/null -w '%{url_effective}' \
      "https://github.com/$repo/releases/latest" 2>/dev/null || true)"
    if [[ "$latest_url" == *"/releases/tag/$cached_tag" ]]; then
      ok "$pkg $cached_tag is current"
      return 0
    fi
  fi

  if ! json="$(curl -fsSL --max-time 30 "https://api.github.com/repos/$repo/releases/latest")"; then
    warn "could not reach GitHub for $pkg — skipping (try again later)"
    return 0
  fi
  tag="$(grep -m1 '"tag_name"' <<<"$json" | cut -d'"' -f4 || true)"
  url="$(grep -m1 -oE "https://[^\"]+/$pattern" <<<"$json" || true)"
  if [[ -z "$url" ]]; then
    warn "no RPM matching '$pattern' in $repo release ${tag:-?} — skipping $pkg"
    return 0
  fi

  if [[ -n "$tag" && "$cached_tag" == "$tag" ]] && grep -qiE "^${prefix}" <<<"$namelist"; then
    ok "$pkg $tag is current"
    return 0
  fi

  # A locally downloaded RPM is unsigned; allow it for this one transaction only
  # so a signature-less GitHub build is not rejected by the localpkg check.
  dnf_args=(install -y --setopt=localpkg_gpgcheck=0 "$url")
  run sudo dnf "${dnf_args[@]}" || { warn "could not install $pkg $tag"; return 0; }
  (( DRY_RUN )) || printf '%s\n' "$tag" >"$stamp"
}

# ------------------------------------------------------------------- args ---

usage() {
  if [[ -f "$0" ]]; then
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); if (length($0)) print; next } NR > 1 { exit }' "$0"
  else
    printf '%s\n' "fedora-setup.sh — set up, update and maintain Fedora GNOME with one command"
  fi
}

valid_stage() {
  local s
  for s in "${ALL_STAGES[@]}"; do [[ "$s" == "$1" ]] && return 0; done
  return 1
}

# 'amd' was the old name of the gpu stage; keep it working in muscle memory
# and old notes.
stage_alias() { [[ $1 == amd ]] && printf 'gpu' || printf '%s' "$1"; }

while (( $# )); do
  case "$1" in
    --dry-run|--check) DRY_RUN=1 ;;
    -y|--yes)          ASSUME_YES=1 ;;
    -q|--quiet)        QUIET=1 ;;
    --no-self-update)  SELF_UPDATE=0 ;;
    --no-reboot)       NO_REBOOT=1 ;;
    --reapply-settings) FORCE_SETTINGS=1 ;;
    -h|--help)         usage; exit 0 ;;
    -V|--version)      printf 'fedora-setup %s\n' "$VERSION"; exit 0 ;;
    --skip)
      [[ $# -ge 2 ]] || die "--skip needs a stage name"
      IFS=, read -r -a _skips <<<"$2"
      for _s in "${_skips[@]}"; do
        _s="$(stage_alias "$_s")"
        valid_stage "$_s" || die "unknown stage in --skip: $_s"
        SKIP_STAGES+=("$_s")
      done
      shift ;;
    --skip=*)
      IFS=, read -r -a _skips <<<"${1#*=}"
      for _s in "${_skips[@]}"; do
        _s="$(stage_alias "$_s")"
        valid_stage "$_s" || die "unknown stage in --skip: $_s"
        SKIP_STAGES+=("$_s")
      done ;;
    --) shift; while (( $# )); do
          _s="$(stage_alias "$1")"
          valid_stage "$_s" || die "unknown stage: $1 (valid: ${ALL_STAGES[*]})"
          STAGES+=("$_s"); shift
        done; break ;;
    -*) die "unknown flag: $1 (see --help)" ;;
    *)
      _s="$(stage_alias "$1")"
      valid_stage "$_s" || die "unknown stage: $1 (valid: ${ALL_STAGES[*]})"
      STAGES+=("$_s") ;;
  esac
  shift
done

(( NO_REBOOT )) && REBOOT_PROMPT=0

# A plain run (no stage names given) is what marks the first setup as complete,
# even when some stages are skipped. Partial runs never do, so the one-time
# advice is not lost.
if (( ${#STAGES[@]} == 0 )); then
  STAGES=("${DEFAULT_STAGES[@]}")
  FULL_RUN=1
else
  FULL_RUN=0
fi

# Remove skipped stages from the selection.
if (( ${#SKIP_STAGES[@]} )); then
  _kept=()
  for _s in "${STAGES[@]}"; do
    _skip=0
    for _x in "${SKIP_STAGES[@]}"; do [[ "$_s" == "$_x" ]] && _skip=1; done
    (( _skip )) || _kept+=("$_s")
  done
  STAGES=("${_kept[@]}")
fi
(( ${#STAGES[@]} )) || die "every selected stage is skipped — nothing to do."

# Called from main() after self-update, so a restart into a newer script does
# not tee its output into a second log through the first one.
start_log() {
  (( DRY_RUN )) && return 0
  mkdir -p "$STATE_DIR/logs"
  LOG="$STATE_DIR/logs/$(date +%Y-%m-%d_%H%M%S).log"
  exec > >(tee -a "$LOG") 2>&1
  # Keep the 20 most recent logs. '|| true': with pipefail a glob that matches
  # only the log just created (or nothing yet) must not abort the run.
  # shellcheck disable=SC2012  # names are our own timestamps
  ls -1t "$STATE_DIR"/logs/*.log 2>/dev/null | tail -n +21 | xargs -r rm -f || true
}

wants() {
  local s
  for s in "${STAGES[@]}"; do [[ "$s" == "$1" ]] && return 0; done
  return 1
}

# ----------------------------------------------------------------- machine ---

# Hardware extras live in machines/<name>.sh. detect_machine picks at most one
# from the firmware (DMI) and the PCI bus, and load_machine sources it after
# the self-update, so a pulled change to a machine file is used at once. A
# machine file overrides the hooks below; everything else keeps these
# defaults, which do nothing.
MACHINE="generic"
MACHINE_MODEL=""
MACHINE_INSTALLONLY_LIMIT=2   # kernels kept installed: the running one + a spare
MACHINE_AUTOREMOVE=1          # 0 = only list what 'dnf autoremove' would remove

machine_preflight()  { :; }
machine_laptop()     { ok "no extras for this machine"; }
machine_health()     { :; }
machine_session()    { return 0; }   # per-user, login time; 1 = still pending
machine_notes()      { :; }
# Return 1 when something else manages the screen colour (T2 True Tone).
machine_night_light_ok() { return 0; }
# Return 0 when the machine set up the video decode drivers itself (KAIT2EN);
# 1 = use the common gpu stage.
machine_gpu() { return 1; }
# Return 1, after saying why, to hold back the reboot offer or a release upgrade.
machine_reboot_ok()  { return 0; }
machine_release_ok() { return 0; }

detect_machine() {
  local vendor product version d
  vendor="$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)"
  product="$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
  version="$(cat /sys/class/dmi/id/product_version 2>/dev/null || true)"

  if contains "$version" "ThinkPad"; then
    MACHINE=thinkpad MACHINE_MODEL="$version"
    return 0
  fi

  # Intel Macs with a T2 chip: the T2 bridge (PCI 106b:1801, or 106b:1802 for
  # its secure enclave) is on the bus whether or not its drivers are loaded.
  if [[ $vendor == "Apple Inc." ]]; then
    for d in /sys/bus/pci/devices/*; do
      if [[ "$(cat "$d/vendor" 2>/dev/null)" == 0x106b \
            && "$(cat "$d/device" 2>/dev/null)" == 0x180[12] ]]; then
        MACHINE=macbook-t2 MACHINE_MODEL="$product"
        return 0
      fi
    done
  fi

  MACHINE_MODEL="${vendor:+$vendor }${product:-unknown}"
}

load_machine() {
  detect_machine
  [[ $MACHINE == generic ]] && return 0
  local f="$SCRIPT_DIR/machines/$MACHINE.sh"
  [[ -r $f ]] || die "missing $f — is the checkout complete? (git -C $SCRIPT_DIR status)"
  # shellcheck source=/dev/null
  source "$f"
}

# --------------------------------------------------------------- preflight ---

preflight() {
  step "Preflight"

  [[ $EUID -ne 0 ]] || die "run as your normal user, not root — the script calls sudo itself."
  have dnf || die "dnf not found. Is this actually Fedora?"
  [[ ! -e /run/ostree-booted ]] \
    || die "Atomic/ostree system (Silverblue etc.) — this script is for the dnf-based Workstation/GNOME spin."

  local ver major
  ver="$(rpm -E %fedora)"
  major="${ver%%.*}"
  if [[ ! "$major" =~ ^[0-9]+$ ]]; then
    die "could not determine the Fedora release (rpm -E %fedora returned '$ver')."
  fi
  if (( major < 41 )); then
    die "Fedora $ver is too old: this script needs dnf5 (Fedora 41 or newer)."
  fi
  ok "Fedora $ver detected"

  local dnfver
  dnfver="$(dnf --version 2>/dev/null | head -n1 || true)"
  if [[ $dnfver == dnf5* ]]; then
    ok "dnf5 in use"
  else
    warn "dnf5 not detected ($dnfver) — 'config-manager setopt' may fail."
  fi

  local pci="" gpus=""
  have lspci && pci="$(lspci 2>/dev/null || true)"
  # grep -Ei here consumes all of lspci, so there is no SIGPIPE to fight with
  # under `set -o pipefail`; the word-boundary test then runs on a here-string.
  [[ -n "$pci" ]] && gpus="$(grep -Ei '(VGA compatible|3D|Display) controller' <<<"$pci" || true)"
  if [[ -n "$gpus" ]]; then
    ok "GPU: ${gpus//$'\n'/; }"
  else
    ok "no GPU listed by lspci — the 'gpu' stage will skip itself"
  fi

  if [[ $MACHINE == generic ]]; then
    ok "machine: $MACHINE_MODEL (no machine extras, common stages only)"
  else
    ok "machine: $MACHINE_MODEL (extras from machines/$MACHINE.sh)"
  fi
  machine_preflight

  have curl || die "curl not found — it is needed to fetch the GitHub-only apps."
  have flock || die "flock not found (util-linux) — needed to prevent concurrent runs."

  if (( DRY_RUN )); then
    warn "DRY RUN — nothing will be changed."
  else
    log "Stages to run: ${STAGES[*]}"
    log "Logging to: $LOG"
  fi

  if (( ! DRY_RUN && ! ASSUME_YES )); then
    # This also covers a double-click or a .desktop launcher: there 'read'
    # gets EOF, and the window would close before the error could be read.
    if ! ask_yes "Proceed? [y/N] "; then
      die "aborted — nothing was changed.
     (no terminal? use --yes for unattended runs, or --dry-run to preview)"
    fi
  fi

  # The login-time 'session' stage only touches your own settings; it must not
  # ask for sudo, because it runs from autostart with no terminal to answer.
  local s needs_root=0
  for s in "${STAGES[@]}"; do [[ "$s" == session ]] || needs_root=1; done

  if (( ! DRY_RUN && needs_root )); then
    # Cache sudo up front and keep it warm for the whole run.
    sudo -v || die "sudo is needed for these stages (run from a terminal, or as a user with sudo rights)."
    # '|| true' + 'trap - ERR': the loop inherits the ERR trap (set -E), and
    # a single failed refresh must not print a bogus "script failed".
    ( trap - ERR
      exec 9>&-   # do not hold the run lock after the script exits
      while true; do sudo -n true 2>/dev/null || true; sleep 60; kill -0 "$$" 2>/dev/null || exit 0; done ) &
    SUDO_KEEPALIVE=$!
    trap 'kill "$SUDO_KEEPALIVE" 2>/dev/null || true' EXIT
  fi
}

# Report the failing STAGE, not the line inside the run() helper where the
# error surfaces — otherwise every failure reads "line 46: $@", which says
# nothing about what actually broke.
on_err() {
  local code=$? cmd="$BASH_COMMAND" i stage=""
  for (( i = 0; i < ${#FUNCNAME[@]}; i++ )); do
    case "${FUNCNAME[i]}" in
      stage_*|preflight|self_update|bootstrap) stage="${FUNCNAME[i]}"; break ;;
    esac
  done
  printf '\n%s ERR%s %s failed (exit %d)\n' "$C_ERR" "$C_OFF" "${stage:-script}" "$code" >&2
  printf '%s ERR%s command: %s\n' "$C_ERR" "$C_OFF" "$cmd" >&2
  if [[ -n "$stage" && "$stage" == stage_* ]]; then
    printf '%s ERR%s fix it, then resume with: %s %s\n' \
      "$C_ERR" "$C_OFF" "$0" "${stage#stage_}" >&2
  fi
  exit "$code"
}
trap on_err ERR

# ------------------------------------------------------------ self-update ---

# Run without a file (`bash <(curl ...)` on a fresh install): get a real
# checkout first, then hand over to it. From then on everything — the script,
# wireguard/, self-update — lives in that one directory.
bootstrap() {
  local dest="$HOME/fedora-laptop-setup"
  # Checkouts made before the repo was renamed keep their old folder name.
  [[ -d "$HOME/fedora-thinkpad-setup/.git" ]] && dest="$HOME/fedora-thinkpad-setup"
  [[ $EUID -ne 0 ]] || die "run as your normal user, not root — the script calls sudo itself."
  step "Bootstrap"
  if (( DRY_RUN )); then
    ok "would clone $REPO_URL into $dest and run it from there"
    exit 0
  fi
  have git || sudo dnf install -y git
  if [[ -d "$dest/.git" ]]; then
    ok "checkout already at $dest"
  else
    git clone --quiet "$REPO_URL" "$dest"
  fi
  ok "running $dest/fedora-setup.sh"
  # Give the new process the terminal as stdin: under `curl | bash` stdin is
  # still the rest of the downloaded script.
  if [[ -r /dev/tty ]]; then
    exec "$dest/fedora-setup.sh" "${ORIG_ARGS[@]}" </dev/tty
  fi
  exec "$dest/fedora-setup.sh" "${ORIG_ARGS[@]}"
}

# ~/.local/bin/fedora-setup is a symlink into the checkout, never a copy: a
# copy would look for wireguard/ in ~/.local/bin and could not
# update itself.
install_self() {
  local dest="$INSTALLED_PATH"
  if [[ -L "$dest" && "$(readlink -f "$dest")" == "$SELF_PATH" ]]; then
    ok "'fedora-setup' command points at this checkout"
  else
    run mkdir -p "$(dirname "$dest")"
    run ln -sfn "$SELF_PATH" "$dest"
  fi
  if ! contains ":${PATH:-}:" ":$(dirname "$dest"):"; then
    warn "$(dirname "$dest") is not in PATH yet — open a new terminal to use the 'fedora-setup' command"
  fi
}

# exec into the freshly updated copy, keeping the original flags. --yes is only
# forwarded if it was given: self-update runs *before* the confirmation prompt,
# so passing it unconditionally would skip the prompt on a first run (and could
# pull a newer script that then changes the machine unasked).
self_exec() {
  local -a again=(--no-self-update)
  (( ASSUME_YES )) && again+=(--yes)
  exec "$SELF_PATH" "${again[@]}" "${ORIG_ARGS[@]}"
}

# Pull a newer script before doing anything else. A plain run therefore both
# maintains the machine and keeps the tool itself current.
self_update() {
  (( SELF_UPDATE )) || return 0
  (( DRY_RUN )) && { ok "would check for a newer script"; return 0; }
  [[ -n "$SELF_PATH" ]] || return 0

  if [[ ! -d "$SCRIPT_DIR/.git" ]]; then
    ok "not a git checkout — self-update off (clone the repo to get it)"
    return 0
  fi
  have git || { warn "git not found — skipping self-update"; return 0; }
  local before after
  before="$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || true)"
  # GIT_TERMINAL_PROMPT=0: never hang on a credential prompt nobody can see.
  if ! GIT_TERMINAL_PROMPT=0 git -C "$SCRIPT_DIR" pull --ff-only --quiet >/dev/null 2>&1; then
    warn "self-update failed (offline or local changes) — continuing with this copy"
    return 0
  fi
  after="$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || true)"
  if [[ -n "$after" && "$before" != "$after" ]]; then
    ok "script updated (${before:0:7}..${after:0:7}) — restarting it"
    self_exec
  fi
  ok "script is up to date"
}

# ------------------------------------------------------------ 1. dnf config ---

stage_config() {
  step "1. dnf, hostname, installed command"

  # dnf5's config-manager is idempotent and writes a proper [main] section,
  # unlike appending to /etc/dnf/dnf.conf by hand on every run.
  run sudo dnf config-manager setopt max_parallel_downloads=10 installonly_limit="$MACHINE_INSTALLONLY_LIMIT"

  if ! fresh_install; then
    ok "hostname left alone (only set on the first install)"
  elif [[ -n "$CFG_HOSTNAME" ]]; then
    local current
    current="$(hostnamectl --static 2>/dev/null || true)"
    if [[ "$current" == "$CFG_HOSTNAME" ]]; then
      ok "hostname already '$CFG_HOSTNAME'"
    else
      run sudo hostnamectl set-hostname "$CFG_HOSTNAME"
    fi
  else
    ok "hostname left alone (set CFG_HOSTNAME at the top of the script to change it)"
  fi

  install_self

  if [[ -n "$CFG_EXTRA_PACKAGES" ]]; then
    local -a extra
    read -r -a extra <<<"$CFG_EXTRA_PACKAGES"
    dnf_try "${extra[@]}"
  fi
}

# --------------------------------------------------------------- 2. update ---

stage_update() {
  step "2. System + firmware update"

  # A broken third-party repo or a temporary conflict must not stop the
  # Flatpak, firmware and app updates that follow.
  run sudo dnf upgrade --refresh -y || warn "dnf upgrade failed — see above; the sweep stage tries again"

  # Firmware is fetched here and installed once, in the sweep stage. Laptop
  # firmware updates are the ones that actually matter — battery, charging,
  # thermals and EC bugs all ship as fwupd payloads, and Lenovo publishes
  # ThinkPad BIOS updates to LVFS. Best-effort: some devices expose nothing
  # (Macs get their firmware from macOS updates, not from fwupd).
  dnf_try fwupd
  # No --force: fwupd skips a refresh that is still fresh (its own daily timer
  # usually did it), which also respects LVFS's rate limits.
  run_sh "sudo fwupdmgr refresh >/dev/null 2>&1 || true"
}

# ----------------------------------------------------------- 3. rpm fusion ---

stage_rpmfusion() {
  step "3. RPM Fusion"

  if installed rpmfusion-free-release && installed rpmfusion-nonfree-release; then
    ok "RPM Fusion already enabled"
  else
    run_sh 'sudo dnf install -y \
      "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$(rpm -E %fedora).noarch.rpm" \
      "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-$(rpm -E %fedora).noarch.rpm"' \
      || warn "could not enable RPM Fusion — codecs and freeworld drivers will be skipped"
  fi

  # Since dnf5 (F41+) RPM Fusion can no longer extend Fedora's comps groups,
  # so the AppStream metadata must be installed explicitly for GNOME Software.
  # Not fatal: only the GUI catalogue is affected.
  dnf_try rpmfusion-free-appstream-data rpmfusion-nonfree-appstream-data

  # Cisco OpenH264 repo — dnf5 syntax. The old '--set-enabled' form is gone.
  run sudo dnf config-manager setopt fedora-cisco-openh264.enabled=1 \
    || warn "could not enable the OpenH264 repo — openh264 will be skipped"

  # No 'dnf upgrade' here: the sweep stage updates everything, RPM Fusion
  # packages included, once all repos are in place.
}

# -------------------------------------------------------------- 4. flatpak ---

flatpak_remote_scope() {
  local remote=$1 scope list
  for scope in system user; do
    list="$(flatpak remotes --"$scope" --columns=name 2>/dev/null || true)"
    if grep -qx -- "$remote" <<<"$list"; then
      printf '%s\n' "$scope"
      return 0
    fi
  done
  return 1
}

stage_flatpak() {
  step "4. Flathub"

  dnf_install flatpak

  # Fedora's own remote duplicates and shadows Flathub apps. Remove it, but
  # never orphan an app that was installed from it.
  local r=fedora scope origins
  origins="$(flatpak list --app --columns=origin 2>/dev/null || true)"
  if ! scope="$(flatpak_remote_scope "$r")"; then
    ok "remote '$r' not present"
  elif grep -qx -- "$r" <<<"$origins"; then
    warn "remote '$r' still provides installed Flatpaks — leaving it enabled"
  elif [[ "$scope" == system ]]; then
    run sudo flatpak remote-delete --force --system "$r"
  else
    run flatpak remote-delete --force --user "$r"
  fi

  # The stock Fedora remote is filtered to a handful of apps. Adding Flathub
  # and clearing the filter is what actually gives you the full repository.
  local flathub_scope=""
  flathub_scope="$(flatpak_remote_scope flathub || true)"
  if [[ "$flathub_scope" == system ]]; then
    ok "flathub remote already present"
  elif [[ "$flathub_scope" == user ]]; then
    ok "flathub remote already present (user scope)"
  else
    run sudo flatpak remote-add --if-not-exists --system flathub \
      https://dl.flathub.org/repo/flathub.flatpakrepo
    flathub_scope=system
  fi
  # A user-scoped remote has no system filter to clear; skip it there.
  if [[ "$flathub_scope" == system ]]; then
    run sudo flatpak remote-modify --system --no-filter --enable flathub || \
      warn "could not clear the Flathub filter (older flatpak?)"
  fi

  # No 'flatpak update' here: the sweep stage updates both scopes.
}

# ------------------------------------------------------------------ 5. gpu ---

# lspci's display controllers, matched on a here-string: grep -q on a live
# pipe would SIGPIPE lspci under `set -o pipefail`.
gpu_lines() {
  local pci=""
  have lspci && pci="$(lspci 2>/dev/null || true)"
  [[ -n "$pci" ]] && grep -Ei '(VGA compatible|3D|Display) controller' <<<"$pci" || true
}
amd_gpu()   { grep -qiE '\b(amd|ati|radeon)\b' <<<"$(gpu_lines)"; }
intel_gpu() { grep -qiE '\bintel\b' <<<"$(gpu_lines)"; }

stage_gpu() {
  step "5. GPU (VA-API hardware video decode)"

  # A machine whose own tooling maintains these drivers does it instead.
  if machine_gpu; then
    return 0
  fi

  # Hardware H.264/H.265 decode is what keeps video playback cheap on battery,
  # and Fedora ships its VA-API drivers with those codecs disabled. RPM
  # Fusion's builds (enabled in stage 3) put them back. A hybrid laptop
  # (Intel + AMD, like the 16" MacBook Pro) gets both.
  local any=0

  if amd_gpu; then
    any=1
    log "AMD"
    # Fedora 41+ moved VA-API into mesa-dri-drivers, so the freeworld driver
    # installs alongside on Workstation, or swaps in if mesa-va-drivers exists.
    if installed mesa-va-drivers-freeworld; then
      ok "mesa-va-drivers-freeworld already installed"
    elif installed mesa-va-drivers; then
      run sudo dnf swap -y mesa-va-drivers mesa-va-drivers-freeworld --allowerasing \
        || warn "could not swap in mesa-va-drivers-freeworld"
    else
      dnf_try mesa-va-drivers-freeworld
    fi
    # Deliberately omitted:
    #   - mesa-vulkan-drivers-freeworld: only adds Vulkan Video codecs, which
    #     nothing on a laptop desktop uses (decode goes through VA-API), and
    #     its exact-version pin on mesa can hold back Fedora's mesa updates.
    #   - mesa-vdpau-drivers-freeworld: VDPAU is legacy.
  fi

  if intel_gpu; then
    any=1
    log "Intel"
    # Fedora's libva-intel-media-driver is the codec-stripped build; RPM
    # Fusion's intel-media-driver is the full one and replaces it. It covers
    # Broadwell (gen 8) and newer, which is every Intel GPU on a supported
    # laptop of this age.
    if installed intel-media-driver; then
      ok "intel-media-driver already installed"
    elif installed libva-intel-media-driver; then
      run sudo dnf swap -y libva-intel-media-driver intel-media-driver --allowerasing \
        || warn "could not swap in intel-media-driver"
    else
      dnf_try intel-media-driver
    fi
  fi

  if (( any )); then
    dnf_try vulkan-tools libva-utils
  else
    ok "no AMD or Intel GPU — nothing to do"
  fi
}

# ---------------------------------------------------------------- 6. media ---

stage_media() {
  step "6. Codecs and hardware acceleration"

  # Fedora ships the codec-stripped ffmpeg-free; swap in the full RPM Fusion build.
  if installed ffmpeg; then
    ok "full ffmpeg already installed"
  elif ! run sudo dnf swap -y ffmpeg-free ffmpeg --allowerasing; then
    warn "ffmpeg swap failed — trying a direct install instead"
    run sudo dnf install -y --allowerasing ffmpeg || warn "could not install the full ffmpeg build"
  fi

  # 'install', not the old 'groupupdate' — that subcommand is gone in dnf5.
  # Once installed, its packages update with the sweep stage, so skip the slow
  # group resolve on re-runs. Fall back to the explicit list if the group is
  # unavailable (comps data missing, or a minimal spin).
  local groups
  # --hidden: multimedia is not a user-visible group, so a plain list never
  # shows it and the group would be "installed" again on every run.
  groups="$(dnf group list --installed --hidden 2>/dev/null || true)"
  if grep -qw multimedia <<<"$groups"; then
    ok "@multimedia group already installed"
  else
    run_sh 'sudo dnf install -y @multimedia \
        --setopt="install_weak_deps=False" \
        --exclude=PackageKit-gstreamer-plugin' \
      || dnf_try gstreamer1-plugins-good gstreamer1-plugins-bad-free \
                 gstreamer1-plugins-base gstreamer1-plugins-good-extras
  fi

  # dnf5 cannot pull RPM Fusion packages into Fedora's groups (see stage 3),
  # so the patent-encumbered GStreamer plugins — what GNOME apps use for
  # H.264/H.265/AAC — have to be asked for by name.
  dnf_try gstreamer1-plugins-bad-freeworld gstreamer1-plugins-ugly

  dnf_try libva libva-utils

  # Bluetooth headphones: Fedora's PipeWire already does SBC, mSBC, AAC and
  # LDAC; aptX / aptX HD (what Windows offers too) are a separate package.
  dnf_try pipewire-codec-aptx

  # Cisco OpenH264 (repo enabled in stage 3) for GStreamer apps. Helium is
  # Chromium-based and brings its own codecs, so it does not need this.
  dnf_try openh264 gstreamer1-plugin-openh264
}

# ----------------------------------------------------------------- 7. apps ---

set_default_browser() {
  fresh_install || return 0
  case "$CFG_BROWSER" in
    helium)
      [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]] || return 1
      if have xdg-settings; then
        local d
        d="$(compgen -G '/usr/share/applications/*helium*.desktop' | head -n1 || true)"
        [[ -n $d ]] && run xdg-settings set default-web-browser "$(basename "$d")" || true
      fi ;;
    none)
      ok "default browser left alone (CFG_BROWSER=none)" ;;
    *)
      warn "unknown CFG_BROWSER '$CFG_BROWSER' — leaving the default browser alone" ;;
  esac
  return 0
}

stage_apps() {
  step "7. Applications"

  log "Archive + AppImage support"
  # Fedora 42+ replaced p7zip with 7zip, which provides the old names; check
  # by what is provided so re-runs do not try the old packages each time.
  local zip=(p7zip p7zip-plugins)
  rpm -q --whatprovides p7zip p7zip-plugins >/dev/null 2>&1 && zip=()
  dnf_try "${zip[@]}" unrar fuse fuse-libs
  # Gear Lever opens AppImages on a double-click (a download is not
  # executable), and can add them to the app grid and keep them updated.
  flatpak_install it.mijorus.gearlever

  log "Visual Studio Code"
  # Keyed on the repo file, not the package: without the repo 'dnf upgrade'
  # would never update an installed code.
  if [[ -f /etc/yum.repos.d/vscode.repo ]]; then
    ok "VS Code repo present"
    dnf_try code
  elif run sudo rpm --import https://packages.microsoft.com/keys/microsoft.asc; then
    write_root_file /etc/yum.repos.d/vscode.repo <<'REPO'
[code]
name=Visual Studio Code
baseurl=https://packages.microsoft.com/yumrepos/vscode
enabled=1
autorefresh=1
type=rpm-md
gpgcheck=1
gpgkey=https://packages.microsoft.com/keys/microsoft.asc
REPO
    dnf_try code
  else
    warn "could not import the Microsoft signing key — skipping VS Code"
  fi

  log "Desktop integration tools"
  dnf_try xdg-utils

  log "Helium browser"
  # Official COPR from imput (the Helium devs). Helium deliberately ships no
  # Flatpak — Chromium's sandbox cannot work inside one. Being a dnf repo,
  # it updates with every 'dnf upgrade' from here on.
  if repo_enabled 'imput:helium'; then
    ok "Helium COPR already enabled"
  else
    run sudo dnf copr enable -y imput/helium || warn "could not enable the Helium COPR"
  fi
  dnf_try helium-bin

  # Make it the default browser — only on first install (or with
  # --reapply-settings), so a later choice of yours is never overridden.
  if fresh_install && ! set_default_browser; then
    ok "no desktop session — default browser queued for your next login"
    SESSION_PENDING=1
    run mkdir -p "$STATE_DIR"
    run touch "$SETTINGS_PENDING"
  fi

  log "Spotifast + Nuvio (GitHub releases)"
  # Neither has a dnf repo or Flathub listing, so 'dnf upgrade' cannot update
  # them. gh_rpm checks for a newer release on every run instead — this is why
  # re-running the script is how they stay updated.
  # Spotifast needs Spotify Premium to play (free accounts can only browse).
  # Nuvio is alpha software — expect frequent releases.
  gh_rpm spotifast crmne/spotifast          'spotifast-[0-9.]+-[0-9]+\.x86_64\.rpm' spotifast
  gh_rpm nuvio     NuvioMedia/NuvioDesktop  'Nuvio-Linux-x86_64-[^"/]+\.rpm'          nuvio

  log "Discord"
  # Flatpak: Discord ships no Fedora package, and its tarball self-updates in a
  # way that breaks under a package manager.
  flatpak_install com.discordapp.Discord
}

# ---------------------------------------------------------------- 8. audio ---

# Only machines with a known speaker fix override this (machines/thinkpad.sh).
stage_audio() {
  step "8. Audio"
  ok "no speaker profile for this machine — PipeWire's defaults are used"
}

# ------------------------------------------------------------------ 9. vpn ---

stage_vpn() {
  step "9. WireGuard"

  # NetworkManager talks to the kernel's built-in WireGuard directly and reads
  # the .conf files itself, so no extra package is needed. Tunnels show up in
  # GNOME's network menu. (wireguard-tools would only add the 'wg' debug CLI.)
  local dir="$SCRIPT_DIR/wireguard" f name

  if ! compgen -G "$dir/*.conf" >/dev/null; then
    ok "no tunnel configs in $dir — drop *.conf files there to import them"
    return 0
  fi

  local existing
  existing="$(nmcli -g NAME connection show 2>/dev/null || true)"

  # Import each tunnel once. The connection takes the file's name, so keep
  # names to 15 characters or fewer (the Linux interface-name limit).
  for f in "$dir"/*.conf; do
    name="$(basename "$f" .conf)"
    if grep -qxF -- "$name" <<<"$existing"; then
      ok "tunnel '$name' already imported"
    else
      run sudo nmcli connection import type wireguard file "$f" \
        || warn "could not import $f"
    fi
    # The files hold private keys: only nag when they are readable by others.
    if [[ -n "$(find "$f" -maxdepth 0 -perm /077 -print -quit 2>/dev/null)" ]]; then
      warn "$f is readable by others — it holds a private key: chmod 600 '$f'"
    fi
  done
}

# --------------------------------------------------------------- 10. gnome ---

gnome_extension_enable() {
  local uuid=$1 current
  current="$(gsettings get org.gnome.shell enabled-extensions 2>/dev/null || echo '@as []')"
  if contains "$current" "'$uuid'"; then
    ok "extension already enabled: $uuid"
    return 0
  fi
  if [[ "$current" == "@as []" || "$current" == "[]" ]]; then
    current="['$uuid']"
  else
    current="${current%]}, '$uuid']"
  fi
  run gsettings set org.gnome.shell enabled-extensions "$current"
  if have gnome-extensions; then
    run_sh "gnome-extensions enable '$uuid' 2>/dev/null || true"
  fi
  return 0
}

# ego_install UUID — put the extensions.gnome.org build for the running shell
# in ~/.local/share/gnome-shell/extensions. Skipped when a user copy already
# exists: gnome_extensions_update keeps that one current.
ego_install() {
  local uuid=$1 shell zip
  local userdir="${XDG_DATA_HOME:-$HOME/.local/share}/gnome-shell/extensions"
  if [[ -d "$userdir/$uuid" ]]; then
    ok "user copy of $uuid present — updated with the other user extensions"
    return 0
  fi
  have gnome-shell && have gnome-extensions || return 0
  shell="$(gnome-shell --version 2>/dev/null | grep -oE '[0-9]+' | head -n1 || true)"
  [[ -n "$shell" ]] || { warn "could not read the GNOME Shell version"; return 0; }
  (( DRY_RUN )) && { run gnome-extensions install --force "$uuid.zip"; return 0; }
  zip="$(mktemp --suffix=.zip)"
  if curl -fsSL -o "$zip" \
      "https://extensions.gnome.org/download-extension/$uuid.shell-extension.zip?shell_version=$shell" \
      && run gnome-extensions install --force "$zip"; then
    ok "installed $uuid from extensions.gnome.org (active after your next login)"
  else
    warn "could not install $uuid from extensions.gnome.org; keeping the Fedora package"
  fi
  rm -f "$zip"
  return 0
}

not_gnome() {
  [[ -n "${XDG_CURRENT_DESKTOP:-}" && "${XDG_CURRENT_DESKTOP:-}" != *GNOME* ]]
}

# Extensions installed from extensions.gnome.org (by the browser, Extension
# Manager or by hand) live in ~/.local/share/gnome-shell/extensions and are
# invisible to dnf, so 'dnf upgrade' never updates them. After a release
# upgrade they are the ones that go OUT OF DATE. Ask GNOME Shell itself to
# fetch the versions built for the running shell: it downloads them into
# extension-updates/ and swaps them in at the next login (Wayland cannot
# reload extensions live). Needs a session bus; returns 1 without one.
gnome_extensions_update() {
  [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]] || return 1
  have gdbus || return 1

  local userdir="${XDG_DATA_HOME:-$HOME/.local/share}/gnome-shell/extensions"
  local stagedir="${XDG_DATA_HOME:-$HOME/.local/share}/gnome-shell/extension-updates"

  if [[ ! -d "$userdir" ]] || [[ -z "$(ls -A "$userdir" 2>/dev/null)" ]]; then
    ok "no user-installed extensions — Fedora-packaged ones update with dnf"
    return 0
  fi

  if ! run_sh "gdbus call --session --dest org.gnome.Shell.Extensions \
      --object-path /org/gnome/Shell/Extensions \
      --method org.gnome.Shell.Extensions.CheckForUpdates >/dev/null"; then
    warn "GNOME Shell did not answer the extension update check"
    return 0
  fi
  (( DRY_RUN )) && return 0

  # The D-Bus call only starts the check; the downloads land asynchronously.
  local i staged=""
  for (( i = 0; i < 10; i++ )); do
    staged="$(ls -A "$stagedir" 2>/dev/null || true)"
    [[ -n "$staged" ]] && break
    sleep 1
  done

  if [[ -n "$staged" ]]; then
    ok "extension updates downloaded — applied at your next login:"
    sed 's/^/       /' <<<"$staged"
    EXT_UPDATES_STAGED=1
  else
    ok "user extensions are current"
  fi

  # Anything still unusable has no release for this shell yet (or is broken).
  if have gnome-extensions; then
    local uuid state bad=""
    for uuid in $(gnome-extensions list --user 2>/dev/null); do
      state="$(gnome-extensions info "$uuid" 2>/dev/null | sed -n 's/^ *State: *//p' || true)"
      case "$state" in
        *"OUT OF DATE"*|*ERROR*) bad+="       $uuid ($state)"$'\n' ;;
      esac
    done
    if [[ -n "$bad" ]]; then
      printf '%s' "$bad"
      if [[ -n "$staged" ]]; then
        ok "if they are among the downloaded updates, they will work after you log in again"
      else
        warn "extension(s) above do not work on this GNOME Shell and have no update on extensions.gnome.org yet"
      fi
    fi
  fi
  return 0
}

stage_gnome() {
  step "10. GNOME"

  dnf_try gnome-tweaks
  flatpak_install com.mattjakeman.ExtensionManager

  log "Extensions: Dash to Dock + Blur my Shell + Caffeine + AppIndicator"
  # All are packaged by Fedora, so use those rather than
  # extensions.gnome.org: they are built against the shell Fedora ships, and
  # update with the system instead of breaking on a shell upgrade.
  dnf_try \
    gnome-shell-extension-dash-to-dock \
    gnome-shell-extension-blur-my-shell \
    gnome-shell-extension-caffeine \
    gnome-shell-extension-appindicator

  # gnome-shell-extension-common recommends GNOME's Extensions app, which only
  # does part of what Extension Manager does: drop it when it came in that
  # way, so there is one extensions app. One installed on purpose stays.
  local ext_reason
  ext_reason="$(dnf repoquery --installed --qf '%{reason}' gnome-extensions-app 2>/dev/null || true)"
  if [[ $ext_reason == "Weak Dependency" ]]; then
    run sudo dnf remove -y gnome-extensions-app
  fi

  # Fedora packages Blur my Shell 75, whose dynamic blur needs the separate
  # gnome-rounded-blur library for rounded corners; without it popups such as
  # Quick Settings get opaque square blocks in their corners. 77+ draws the
  # corners itself, so until Fedora ships 77+ install the extensions.gnome.org
  # build per user: it takes precedence over the system copy, which stays as a
  # fallback, and stays current through gnome_extensions_update.
  local bms_ver
  bms_ver="$(rpm -q --qf '%{VERSION}' gnome-shell-extension-blur-my-shell 2>/dev/null || true)"
  if [[ "$bms_ver" =~ ^([0-9]+) ]] && (( BASH_REMATCH[1] >= 77 )); then
    ok "Fedora's Blur my Shell ($bms_ver) draws rounded corners itself"
  else
    not_gnome || ego_install blur-my-shell@aunetx
  fi

  if not_gnome; then
    ok "desktop is ${XDG_CURRENT_DESKTOP}, not GNOME — skipping GNOME settings"
    return 0
  fi

  if ! gnome_settings; then
    ok "no desktop session — GNOME preferences queued for your next login"
    SESSION_PENDING=1
    run mkdir -p "$STATE_DIR"
    run touch "$SETTINGS_PENDING"
  fi

  (( FIRST_RUN )) || return 0
  cat <<'EOT'

  Log out and back in once if this was the first run: GNOME cannot load new
  shell extensions live on Wayland. Everything else is already applied.

EOT
}

# The per-user part of the GNOME stage: needs a session bus, never sudo, so
# the login-time 'session' stage can run it on its own. Returns 1 without a
# session so the caller can queue it.
gnome_settings() {
  if ! fresh_install; then
    ok "existing install — GNOME preferences left as they are"
    return 0
  fi
  [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]] || return 1
  have gsettings || return 1

  local schemas
  schemas="$(gsettings list-schemas 2>/dev/null || true)"

  log "Touchpad"
  # GNOME ships tap-to-click OFF by default, which surprises most laptop users.
  gset org.gnome.desktop.peripherals.touchpad tap-to-click true
  gset org.gnome.desktop.peripherals.touchpad natural-scroll true
  # Pointer speed runs -1.0 (slowest) .. 1.0 (fastest); 0.0 is the default.
  gset org.gnome.desktop.peripherals.touchpad speed "$CFG_TOUCHPAD_SPEED"

  log "Desktop"
  gset org.gnome.desktop.interface show-battery-percentage true
  gset org.gnome.desktop.wm.preferences button-layout 'appmenu:minimize,maximize,close'

  log "Night Light"
  if machine_night_light_ok; then
    gset org.gnome.settings-daemon.plugins.color night-light-enabled true
    gset org.gnome.settings-daemon.plugins.color night-light-schedule-automatic true
    # This key is a uint32, so the type has to be stated explicitly.
    gset org.gnome.settings-daemon.plugins.color night-light-temperature 'uint32 3700'
  fi

  log "Keyboard"
  # Repeat delay in ms before a held key starts repeating (GNOME default 500).
  # 250 is the "short" end of the Settings slider without being twitchy.
  gset org.gnome.desktop.peripherals.keyboard delay 'uint32 250'
  gset org.gnome.desktop.peripherals.keyboard repeat-interval 'uint32 30'

  log "Extensions"
  if grep -qx 'org.gnome.shell' <<<"$schemas"; then
    gset org.gnome.shell disable-user-extensions false
    gnome_extension_enable dash-to-dock@micxgx.gmail.com
    gnome_extension_enable blur-my-shell@aunetx
    gnome_extension_enable caffeine@patapon.info
    # Caffeine keeps the screen awake while media plays, not for every
    # fullscreen app (its defaults are the other way round).
    gset org.gnome.shell.extensions.caffeine enable-fullscreen false
    gset org.gnome.shell.extensions.caffeine enable-mpris true
    # System tray: GNOME has none, so apps such as Discord would only show
    # under Background Apps in Quick Settings.
    gnome_extension_enable appindicatorsupport@rgcjonas.gmail.com
  fi

  # Ptyxis is the default GNOME terminal since F41. The widely-copied
  # transparency snippet relies on $PTYXIS_PROFILE, which only exists *inside*
  # a running Ptyxis — so resolve the default profile UUID properly instead.
  if grep -qx 'org.gnome.Ptyxis' <<<"$schemas"; then
    local uuid
    uuid="$(gsettings get org.gnome.Ptyxis default-profile-uuid 2>/dev/null || true)"
    uuid="${uuid//\'/}"
    uuid="${uuid//\"/}"
    if [[ -n "$uuid" ]]; then
      run gsettings set \
        "org.gnome.Ptyxis.Profile:/org/gnome/Ptyxis/Profiles/$uuid/" opacity 0.90
    else
      warn "could not resolve the Ptyxis default profile; skipping transparency."
    fi
  else
    ok "Ptyxis not available in this session — skipping terminal transparency"
  fi
  return 0
}

# -------------------------------------------------------------- 11. laptop ---

stage_laptop() {
  step "11. Laptop (power, SSD, firmware, boot)"

  log "Power management"
  # Fedora 41+ replaced power-profiles-daemon with tuned + the tuned-ppd
  # shim, so GNOME's power slider talks to tuned now.
  dnf_try tuned tuned-ppd
  run sudo systemctl enable --now tuned || warn "could not enable tuned"
  run_sh "tuned-adm active    || true"
  run_sh "tuned-adm recommend || true"

  # Report the cpufreq driver. Intel CPUs show intel_pstate; on a ThinkPad
  # T14 Gen 1 AMD (Renoir) it WILL
  # say 'acpi-cpufreq', not 'amd-pstate-epp': Lenovo's firmware on T14 Gen 1-3
  # AMD never exposed the ACPI _CPC object, so amd-pstate cannot bind and the
  # kernel logs "_CPC in PCC is not supported". That is a firmware limitation,
  # not a misconfiguration — adding amd_pstate=active to the kernel cmdline
  # does not fix it. tuned still manages governors fine on acpi-cpufreq.
  run_sh "cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null || true"

  log "SSD TRIM"
  local fstrim_state
  fstrim_state="$(systemctl is-enabled fstrim.timer 2>/dev/null || true)"
  if [[ "$fstrim_state" == "enabled" ]]; then
    ok "fstrim.timer already enabled"
  else
    run sudo systemctl enable --now fstrim.timer || warn "could not enable fstrim.timer"
  fi

  log "Boot time"
  # NetworkManager-wait-online holds boot until the network is fully up. It
  # only matters for servers mounting network shares at boot; on a laptop it
  # just adds seconds (more on Wi-Fi). WireGuard via NetworkManager does not
  # need it either.
  if [[ "$(systemctl is-enabled NetworkManager-wait-online.service 2>/dev/null || true)" == "enabled" ]]; then
    run sudo systemctl disable NetworkManager-wait-online.service || warn "could not disable NetworkManager-wait-online"
  else
    ok "NetworkManager-wait-online already disabled"
  fi

  log "Swap (Fedora uses zram by default — no swap partition needed)"
  run_sh "zramctl || true"

  log "SSD health tool"
  dnf_try smartmontools

  log "Battery charge limit"
  local thr
  thr="$(compgen -G '/sys/class/power_supply/BAT*/charge_control_end_threshold' | head -n1 || true)"
  if [[ -n $thr && -r $thr ]]; then
    ok "battery charge limit: $(<"$thr")%"
    if (( FIRST_RUN )); then
      ok "to stop charging at 80%: Settings > Power > Battery Charging > Preserve Battery Health"
    fi
  else
    ok "this battery has no charge limit setting"
  fi

  machine_laptop
}

# -------------------------------------------------------------- 12. session ---

# Everything that needs a live desktop session is queued here. The main run
# writes a one-shot autostart entry when it cannot do this work itself, so the
# user never has to run anything manually after the first reboot.
schedule_session_finalize() {
  if (( DRY_RUN )); then
    ok "would queue the desktop-only steps for the next login"
    return 0
  fi

  local runner=""
  if [[ -n "$SELF_PATH" ]]; then
    runner="$SELF_PATH"
  elif [[ -x "$HOME/.local/bin/fedora-setup" ]]; then
    runner="$HOME/.local/bin/fedora-setup"
  else
    warn "cannot queue the desktop-only steps: no script path to run at login"
    return 0
  fi

  local wrapper="$STATE_DIR/finish-session.sh"
  local entry="$HOME/.config/autostart/fedora-setup-session.desktop"

  mkdir -p "$STATE_DIR" "$(dirname "$entry")"
  cat >"$wrapper" <<EOF
#!/usr/bin/env bash
# Written by fedora-setup.sh — applies the desktop-only steps once, then goes away.
exec $(printf '%q' "$runner") session --yes --quiet --no-self-update
EOF
  chmod 0755 "$wrapper"

  cat >"$entry" <<EOF
[Desktop Entry]
Type=Application
Name=Fedora setup (finish session)
Comment=Applies the GNOME and EasyEffects settings that need a logged-in desktop
Exec="$wrapper"
Terminal=false
NoDisplay=true
X-GNOME-Autostart-enabled=true
EOF

  ok "desktop-only steps queued for your next login (nothing for you to do)"
}

stage_session() {
  step "Session finalisation"

  local entry="$HOME/.config/autostart/fedora-setup-session.desktop"

  if not_gnome; then
    ok "desktop is ${XDG_CURRENT_DESKTOP}, not GNOME — nothing to finalise"
    run rm -f "$entry" "$SETTINGS_PENDING"
    return 0
  fi

  if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
    warn "no desktop session yet — queued for the next login"
    return 0
  fi

  # Only the per-user halves of the apps, gnome and audio stages: this runs
  # from autostart, where there is no terminal to answer a sudo prompt.
  SESSION_PENDING=0
  # The marker goes as soon as the preferences are in, so an audio retry at a
  # later login does not set them again.
  if set_default_browser && gnome_settings; then
    run rm -f "$SETTINGS_PENDING"
  else
    SESSION_PENDING=1
  fi
  machine_session || SESSION_PENDING=1

  if (( SESSION_PENDING == 0 )); then
    run rm -f "$entry" "$STATE_DIR/finish-session.sh"
    ok "desktop settings applied"
  else
    warn "some desktop steps still need a session — will retry at next login"
  fi
}

# --------------------------------------------------------------- 13. sweep ---

# Versions of the packages behind long-running services, compared before and
# after the run's upgrades.
service_pkgs() { rpm -q easyeffects fprintd libfprint 2>/dev/null || true; }
PKGS_AT_START=""

stage_sweep() {
  step "13. Final update sweep"

  # Stage 2 updated the system as it was *then*. Since it, we enabled RPM
  # Fusion, swapped ffmpeg and mesa, and added the Helium, VS Code and
  # Flathub repos — all of which can pull newer dependencies. One last pass
  # over every source guarantees the machine is genuinely current.
  log "RPM packages"
  run sudo dnf upgrade -y || warn "dnf upgrade failed — see above; the next run retries"   # metadata is fresh from stage 2

  # Daemons that never exit keep running their old binary after an upgrade
  # (fprintd does not time out when CFG_FPRINT_FIX keeps it alive). Restart
  # the ones whose packages changed during this run; try-restart leaves a
  # stopped service stopped.
  if [[ "$(service_pkgs)" != "$PKGS_AT_START" ]]; then
    run sudo systemctl try-restart fprintd.service || true
    if [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
      run systemctl --user try-restart easyeffects.service || true
    fi
  fi

  # System and user Flatpak installations are separate scopes and a plain
  # 'flatpak update' only covers the one you have rights to.
  log "Flatpaks (system + user scopes)"
  run_sh "sudo flatpak update -y --noninteractive || true"
  run_sh "flatpak update -y --noninteractive || true"

  # GNOME extensions from extensions.gnome.org — dnf does not see these.
  log "GNOME extensions (extensions.gnome.org)"
  if not_gnome; then
    ok "desktop is ${XDG_CURRENT_DESKTOP}, not GNOME — skipping"
  elif ! gnome_extensions_update; then
    ok "no desktop session — skipping (run again from the desktop to update extensions)"
  fi

  # Metadata was refreshed in the update stage (and by Fedora's own
  # fwupd-refresh timer). --no-reboot-check: '-y' would otherwise also answer
  # "Restart now?" and reboot the laptop in the middle of the script. Many
  # laptops apply firmware during the next boot, not while running.
  log "Firmware"
  if (( DRY_RUN )); then
    run sudo fwupdmgr update -y
  else
    local help="" ; local -a fwargs=(-y)
    help="$(sudo fwupdmgr update --help 2>&1 || true)"
    contains "$help" "--no-reboot-check" && fwargs+=(--no-reboot-check)
    run sudo fwupdmgr update "${fwargs[@]}" || true
  fi
}

# -------------------------------------------------------------- 14. health ---

HEALTH_ISSUES=0
issue() { HEALTH_ISSUES=$(( HEALTH_ISSUES + 1 )); warn "$@"; }

stage_health() {
  step "14. Health check"

  # Report-only. Nothing here changes configuration.

  log "Failed system services"
  local failed
  failed="$(systemctl --failed --no-legend --plain 2>/dev/null || true)"
  if [[ -z "$failed" ]]; then
    ok "no failed services"
  else
    printf '%s\n' "$failed"
    issue "inspect with: systemctl status <unit>   and   journalctl -u <unit> -b"
  fi
  failed="$(systemctl --user --failed --no-legend --plain 2>/dev/null || true)"
  if [[ -n "$failed" ]]; then
    printf '%s\n' "$failed"
    issue "failed user services above"
  fi

  log "Errors logged since this boot (last 15)"
  run_sh "journalctl -b -p err --no-pager -q 2>/dev/null | tail -n 15 || true"

  log "Reboot needed?"
  local running newest
  running="$(uname -r)"
  newest="$(newest_kernel)"
  if [[ -n "$newest" && "$running" != "$newest" ]]; then
    issue "running kernel $running, but $newest is installed — reboot to use it."
  else
    ok "running the newest installed kernel ($running)"
  fi

  log "Battery health"
  # energy_* (µWh) on most laptops, charge_* (µAh) on some, Macs included.
  local bat full="" design=""
  bat="$(compgen -G '/sys/class/power_supply/BAT*' | head -n1 || true)"
  if [[ -r $bat/energy_full && -r $bat/energy_full_design ]]; then
    full="$(<"$bat/energy_full")"; design="$(<"$bat/energy_full_design")"
  elif [[ -r $bat/charge_full && -r $bat/charge_full_design ]]; then
    full="$(<"$bat/charge_full")"; design="$(<"$bat/charge_full_design")"
  fi
  if [[ -n $full && -n $design ]]; then
    if (( design > 0 )); then
      ok "capacity: $(( full * 100 / design ))% of design, $(cat "$bat/cycle_count" 2>/dev/null || echo '?') cycles"
    fi
  else
    ok "no battery info exposed"
  fi

  log "Disk"
  run_sh "df -h / /home 2>/dev/null | awk '!seen[\$0]++' || true"
  local use
  use="$(df --output=pcent / 2>/dev/null | tail -n1 | tr -dc '0-9' || true)"
  if [[ -n "$use" ]] && (( use >= 85 )); then
    issue "root filesystem is ${use}% full — performance and updates suffer past ~90%."
  fi

  # Fedora uses btrfs but schedules no scrub. A monthly scrub verifies every
  # block's checksum and catches a failing SSD before it eats your files.
  # It reads the whole disk once (a few minutes on an NVMe drive), so it only
  # runs on mains power and at idle I/O priority; on battery it waits.
  if [[ "$(findmnt -no FSTYPE / 2>/dev/null)" == btrfs ]]; then
    log "Btrfs scrub (monthly, on AC power)"
    local stamp="$STATE_DIR/btrfs-scrub.last" last=0 now ac=1 f seen_ac=0 any_online=0
    now="$(date +%s)"
    last="$(cat "$stamp" 2>/dev/null || echo 0)"
    for f in /sys/class/power_supply/A*/online; do
      [[ -r $f ]] || continue
      seen_ac=1
      [[ "$(<"$f")" == 1 ]] && any_online=1
    done
    (( seen_ac )) && ac=$any_online
    if (( now - last > 30 * 86400 )) && [[ $ac != 1 ]]; then
      ok "scrub due, but on battery — it runs on the next run on AC power"
    elif (( now - last > 30 * 86400 )); then
      # Errors found are reported, not fatal — cleanup still has to run.
      run_sh "sudo ionice -c3 btrfs scrub start -B / || echo '  !! scrub reported errors — see: sudo btrfs scrub status /'"
      (( DRY_RUN )) || printf '%s\n' "$now" >"$stamp"
    else
      ok "last scrub $(( (now - last) / 86400 )) days ago — not due yet"
    fi
    run_sh "sudo btrfs device stats / | grep -v ' 0\$' || true"
  fi

  log "SSD health"
  local disks="" d
  # zram (compressed swap in RAM) is listed as a disk too, and often first;
  # prefer internal drives over plugged-in USB sticks when checking SMART.
  disks="$(lsblk -ndo NAME,TYPE,TRAN 2>/dev/null | awk '$2=="disk" && $1 !~ /^zram/ && $3 != "usb" {print $1}' || true)"
  if [[ -z "$disks" ]]; then
    disks="$(lsblk -ndo NAME,TYPE 2>/dev/null | awk '$2=="disk" && $1 !~ /^zram/ {print $1; exit}' || true)"
  fi
  if [[ -n "$disks" ]]; then
    for d in $disks; do
      run_sh "sudo smartctl -H /dev/$d 2>/dev/null | grep -iE 'result|status' || true"
    done
  else
    ok "no disk device found"
  fi

  machine_health
}

# ------------------------------------------------------------- 15. cleanup ---

stage_cleanup() {
  step "15. Cleanup"

  # Order matters: everything that needs repo metadata runs FIRST, and
  # 'dnf clean all' is dead last. Cleaning the cache up front would force
  # every later dnf command to re-download all metadata.

  log "Tools needed for the checks below"
  dnf_try rpmconf remove-retired-packages clean-rpm-gpg-pubkey symlinks

  log "Stale config files left by upgrades (.rpmnew / .rpmsave)"
  # Report only — merging configs is interactive and must be your decision.
  # Searched for directly: rpmconf has no list-only mode, and with its errors
  # hidden it would always look like "nothing found".
  report "sudo find /etc \\( -name '*.rpmnew' -o -name '*.rpmsave' \\) -print" \
    "merge the files above by running: sudo rpmconf -a"

  # Retired packages only appear after a release upgrade, so this
  # is only mentioned on the first run after the Fedora version changes.
  local ver last_ver stamp="$STATE_DIR/fedora-version"
  ver="$(rpm -E %fedora)"
  last_ver="$(cat "$stamp" 2>/dev/null || echo "$ver")"
  if [[ "$ver" != "$last_ver" ]]; then
    log "Retired packages (dropped by Fedora $ver, no longer getting updates)"
    warn "upgraded from Fedora $last_ver: run 'remove-retired-packages' by hand — it is interactive."
  fi
  (( DRY_RUN )) || printf '%s\n' "$ver" >"$stamp"

  log "Duplicate packages left behind by a failed release upgrade"
  report "sudo dnf repoquery --duplicates" "remove them with: sudo dnf remove --duplicates"

  log "Packages no longer provided by any enabled repo"
  # spotifast and nuvio come from GitHub, not a repo, so they always show up
  # here and are meant to; old kernels are handled by installonly_limit.
  report "dnf repoquery --extras 2>/dev/null | grep -vE '^(spotifast|nuvio|kernel|kmod-)'" \
    "review the list above before removing anything — RPMs you installed by hand show up here too."

  # installonly_limit=2 (stage 1) prunes old kernels on each kernel update;
  # the spare one to boot from is deliberate, so nothing is force-removed.
  log "Installed kernels"
  run_sh "rpm -q kernel | sort -V || true"

  log "Orphaned dependencies"
  if (( MACHINE_AUTOREMOVE )); then
    run sudo dnf autoremove -y || warn "dnf autoremove failed"
  else
    # Machines whose drivers come from outside Fedora (KAIT2EN) only get a
    # list: removing the wrong "unneeded" package there can cost the keyboard.
    report "dnf repoquery --unneeded 2>/dev/null" \
      "these would go with 'sudo dnf autoremove' — check none of them belongs to your drivers first"
  fi

  log "Old RPM signing keys from previous releases"
  run_sh "sudo clean-rpm-gpg-pubkey || true"

  log "Dangling symlinks under /usr"
  report "sudo symlinks -r /usr | grep dangling" "remove them with: sudo symlinks -r -d /usr"

  log "Unused Flatpak runtimes (both scopes) and repo integrity"
  run_sh "sudo flatpak uninstall --unused -y --noninteractive || true"
  run_sh "flatpak uninstall --unused -y --noninteractive || true"
  # flatpak repair re-hashes the whole OSTree repo; run it monthly like btrfs
  # scrub so regular maintenance runs stay fast.
  local fp_stamp="$STATE_DIR/flatpak-repair.last" fp_last=0 fp_now
  fp_now="$(date +%s)"
  fp_last="$(cat "$fp_stamp" 2>/dev/null || echo 0)"
  if (( fp_now - fp_last > 30 * 86400 )); then
    run_sh "sudo flatpak repair || true"
    (( DRY_RUN )) || { mkdir -p "$STATE_DIR"; printf '%s\n' "$fp_now" >"$fp_stamp"; }
  else
    ok "last flatpak repair $(( (fp_now - fp_last) / 86400 )) days ago — not due yet"
  fi

  log "Journal trim (2 weeks / 500M)"
  run sudo journalctl --vacuum-time=2weeks --vacuum-size=500M || true

  log "Saved crash dumps"
  run_sh "coredumpctl --no-pager list 2>/dev/null | tail -5 || true"

  log "Your user cache (reported, not deleted — apps rebuild these but it is your data)"
  run_sh "du -sh ~/.cache 2>/dev/null || true"

  # Last, now that nothing else needs the metadata. 'packages', not 'all':
  # wiping the repo metadata too would make the next dnf command re-download
  # all of it, and this runs on every maintenance pass.
  log "Package cache"
  run sudo dnf clean packages || true

  log "Disk usage after cleanup"
  run_sh "df -h /"
}

# ------------------------------------------------------------- 16. release ---

# Optional, never part of a plain run: moving to the next Fedora release is a
# decision, not maintenance. Downloads everything first; the actual upgrade
# happens during a reboot (dnf5 offline upgrade). Run the script once more
# afterwards to re-check everything on the new release.
stage_release() {
  step "Fedora release upgrade"

  machine_release_ok || return 0

  local cur next
  cur="$(rpm -E %fedora)"
  next=$(( cur + 1 ))

  log "Bring Fedora $cur fully up to date first"
  run sudo dnf upgrade --refresh -y

  log "Download Fedora $next"
  if ! run sudo dnf system-upgrade download -y --releasever="$next"; then
    warn "Fedora $next could not be downloaded (not released yet, or a repo/package conflict above)."
    warn "nothing was changed — you stay on Fedora $cur."
    return 0
  fi

  ok "Fedora $next is downloaded and installs during the next reboot."
  ok "after it, run fedora-setup once more to re-check everything."
  if (( DRY_RUN )); then
    return 0
  fi
  if (( ! ASSUME_YES )) && ask_yes "Reboot now and install Fedora $next? [y/N] "; then
    run sudo dnf offline reboot -y
  else
    ok "when ready: sudo dnf offline reboot"
  fi
}

# ------------------------------------------------------------------- main ---

need_reboot() {
  local newest
  newest="$(newest_kernel)"
  [[ -n "$newest" && "$(uname -r)" != "$newest" ]]
}

REBOOT_BLOCKED=0

finish() {
  step "Done"

  # Asked once: a machine may refuse the reboot (and say why) when the new
  # kernel is missing drivers it cannot boot without.
  if need_reboot && ! machine_reboot_ok; then
    REBOOT_BLOCKED=1
  fi

  if (( HEALTH_ISSUES > 0 )); then
    warn "$HEALTH_ISSUES health issue(s) found — see the health stage above."
  fi

  (( DRY_RUN )) || [[ -z "${LOG:-}" ]] || ok "full log: $LOG"

  if (( SESSION_PENDING )); then
    schedule_session_finalize
  fi

  if (( EXT_UPDATES_STAGED )); then
    ok "log out and back in to load the updated GNOME extensions."
  fi

  if (( FIRST_RUN && FULL_RUN && ! DRY_RUN )); then
    date >"$FIRST_DONE"
    ok "first full setup finished."
    cat <<'EOT'

  Post-reboot checks (all optional, they only print information):
    vainfo | grep -i h264        # hardware video decode
    vulkaninfo --summary         # Vulkan driver
    ffmpeg -codecs | grep 264    # full ffmpeg
EOT
    machine_notes
    echo
  elif need_reboot && (( ! REBOOT_BLOCKED )); then
    ok "reboot when convenient to use the newest kernel."
  fi

  # Explicit: a trailing 'x && y' would make the function return 1 for the
  # whole script under 'set -e' whenever the check was negative.
  return 0
}

main() {
  # No file to run from (fresh install via `bash <(curl ...)`): clone first.
  [[ -n "$SELF_PATH" ]] || bootstrap

  # One run at a time, taken before self-update so two runs cannot both pull
  # and restart. The kernel drops the lock when the process exits; the restart
  # into a newer copy re-opens fd 9, which releases and re-takes it.
  if (( ! DRY_RUN )); then
    mkdir -p "$STATE_DIR"
    exec 9>"$STATE_DIR/lock"
    flock -n 9 || die "another fedora-setup run is already in progress."
  fi

  # Pull a newer version of this script first: the same plain run then also
  # keeps the tool itself current.
  self_update
  start_log
  load_machine

  preflight
  PKGS_AT_START="$(service_pkgs)"

  wants config    && stage_config
  wants update    && stage_update
  wants rpmfusion && stage_rpmfusion
  wants flatpak   && stage_flatpak
  wants gpu       && stage_gpu
  wants media     && stage_media
  wants apps      && stage_apps
  wants audio     && stage_audio
  wants vpn       && stage_vpn
  wants gnome     && stage_gnome
  wants laptop    && stage_laptop
  wants sweep     && stage_sweep
  wants health    && stage_health
  wants cleanup   && stage_cleanup
  wants session   && stage_session
  wants release   && stage_release

  finish

  # Offer a reboot only when it is genuinely useful and a human is there.
  if (( REBOOT_PROMPT && ! ASSUME_YES && ! DRY_RUN && ! REBOOT_BLOCKED )) && need_reboot; then
    ask_yes "Reboot now to finish the kernel/driver update? [y/N] " && run sudo systemctl reboot
  fi

  exit 0
}

main "$@"
