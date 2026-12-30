# shellcheck shell=bash
# shellcheck disable=SC2154,SC2034  # shares variables with fedora-setup.sh
#
# machines/macbook-t2.sh — T2 MacBook extras for fedora-setup.sh
#
# Loaded by fedora-setup.sh on an Intel Mac with a T2 chip (2018-2020). It
# expects KAIT2EN Fedora (kait2en.org), which provides every T2 driver
# (keyboard, trackpad, audio, Wi-Fi, fans, suspend) as DKMS modules and
# patched kernel modules on the stock Fedora kernel. KAIT2EN owns all of that:
# this file never changes kernel arguments, drivers, power tuning or audio. It
# only keeps the common stages from getting in KAIT2EN's way and checks that
# its drivers survive kernel updates.
#
# It overrides the default hooks of fedora-setup.sh:
#   stage_audio         reports KAIT2EN's speaker DSP (no EasyEffects on top)
#   machine_preflight   KAIT2EN present? power optimizers KAIT2EN forbids?
#   machine_laptop      KAIT2EN update check
#   machine_health      T2 drivers built for every kernel, fans, deep sleep
#   machine_reboot_ok   no reboot offer while the new kernel lacks T2 drivers
#   machine_release_ok  warns and asks before a Fedora release upgrade
#   machine_notes       first-run checks to try after the reboot
#   machine_night_light_ok  leaves Night Light alone while True Tone runs
#   machine_gpu         runs KAIT2EN's own video decode script
#
# Not runnable on its own: it uses the helpers of the main script.

# A spare kernel is the way back when a driver fails to build for a new one,
# and the newest installed kernel may not have been booted yet: keep three.
MACHINE_INSTALLONLY_LIMIT=3
# Packages KAIT2EN installed can look "unneeded" to dnf. Only list them.
MACHINE_AUTOREMOVE=0

KAIT2EN_SRC=/usr/local/src/KaiT2en-Fedora
KAIT2EN_REPO=https://github.com/kaiT2en/KaiT2en-Fedora.git

kait2en_installed() { have kait2en-install || [[ -x /usr/local/bin/kait2en-install ]]; }

# t2_dkms_missing KERNEL — print the DKMS modules that are installed for the
# running kernel but not for KERNEL, one per line. Nothing printed = all there.
# `dkms status` lines look like: "name/version, 6.12.5-200.fc41.x86_64, x86_64: installed"
t2_dkms_missing() {
  local kernel=$1 running status mods m
  have dkms || return 0
  running="$(uname -r)"
  status="$(dkms status 2>/dev/null || true)"
  [[ -n $status ]] || return 0
  mods="$(awk -F', ' -v k="$running" '$2 == k && /: installed/ { split($1, a, "/"); print a[1] }' <<<"$status" | sort -u)"
  for m in $mods; do
    awk -F', ' -v k="$kernel" -v m="$m" \
      'index($1, m "/") == 1 && $2 == k && /: installed/ { found = 1 } END { exit !found }' <<<"$status" \
      || printf '%s\n' "$m"
  done
}

# ------------------------------------------------------------- preflight ---

machine_preflight() {
  if kait2en_installed; then
    ok "KAIT2EN installed"
  else
    warn "KAIT2EN is not installed: the keyboard, trackpad, audio, Wi-Fi and fans need its drivers."
    warn "install it first (kait2en.org); this script only adds what KAIT2EN leaves out."
  fi

  # KAIT2EN's FAQ: its drivers already tune power management, and these tools
  # fight them (suspend, the dGPU and the T2 bridge break in odd ways).
  local p
  for p in tlp powertop lact; do
    if installed "$p"; then
      warn "$p is installed — KAIT2EN says not to use power optimizers on T2 Macs."
      warn "  remove it with: sudo dnf remove $p"
    fi
  done
}

# ----------------------------------------------------------------- audio ---

# KAIT2EN ships the speaker DSP (t2-dsp, a PipeWire filter chain) for the
# models that have one. EasyEffects on top would process the sound twice.
stage_audio() {
  step "8. Audio"
  if compgen -G '/etc/pipewire/pipewire.conf.d/*t2-dsp*.conf' >/dev/null; then
    ok "speakers use KAIT2EN's T2 DSP (\"DSP Speakers\" in the sound settings)"
  else
    ok "KAIT2EN's speaker DSP (t2-dsp) is not set up — optional, see the KAIT2EN documentation"
  fi
}

# ---------------------------------------------------------- laptop extras ---

machine_laptop() {
  log "T2 MacBook: $MACHINE_MODEL"

  if ! kait2en_installed; then
    warn "KAIT2EN not installed — nothing to check"
    return 0
  fi

  # KAIT2EN updates itself only when you run kait2en-install (as your user,
  # not sudo; it asks for the password and may want a reboot), so say when
  # there is something new. Read-only: the checkout belongs to root, hence
  # safe.directory. A detached checkout (a tag) is left alone.
  local git_ro=(git -c safe.directory="$KAIT2EN_SRC" -C "$KAIT2EN_SRC")
  local branch here there
  branch="$("${git_ro[@]}" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  here="$("${git_ro[@]}" rev-parse HEAD 2>/dev/null || true)"
  if [[ -n $branch ]]; then
    there="$(GIT_TERMINAL_PROMPT=0 timeout 30 git ls-remote "$KAIT2EN_REPO" "refs/heads/$branch" 2>/dev/null || true)"
    there="${there%%[[:space:]]*}"
  fi
  if [[ -z $here || -z $branch || -z ${there:-} ]]; then
    ok "could not compare KAIT2EN with GitHub — skipping its update check"
  elif [[ $here == "$there" ]]; then
    ok "KAIT2EN is up to date (${here:0:7})"
  else
    warn "a newer KAIT2EN is out (${here:0:7} -> ${there:0:7})."
    warn "  update it with: kait2en-install   (no sudo), then reboot"
  fi
}

# ---------------------------------------------------------------- health ---

machine_health() {
  log "T2 drivers (KAIT2EN)"

  local kernel missing
  kernel="$(newest_kernel)"
  if ! have dkms; then
    issue "dkms not found — KAIT2EN's T2 drivers are DKMS modules; rerun kait2en-install"
  elif [[ -z $kernel ]]; then
    ok "could not tell the newest kernel — skipping the driver check"
  else
    missing="$(t2_dkms_missing "$kernel")"
    if [[ -z $missing ]]; then
      ok "T2 DKMS modules built for kernel $kernel"
    else
      issue "T2 DKMS modules missing for kernel $kernel: ${missing//$'\n'/ }"
      warn "  build them with: sudo dkms autoinstall -k $kernel   (or run kait2en-install)"
    fi
  fi

  local unit=t2-fancontrol.service state
  state="$(systemctl is-active "$unit" 2>/dev/null || true)"
  case $state in
    active) ok "$unit running" ;;
    inactive|failed) issue "$unit is $state — fans fall back to the T2's own curve: sudo systemctl enable --now $unit" ;;
    *) ok "$unit not installed" ;;
  esac

  # KAIT2EN boots with mem_sleep_default=deep: s2idle here means its kernel
  # arguments were lost (for example by a hand-edited GRUB entry).
  if grep -q '\[deep\]' /sys/power/mem_sleep 2>/dev/null; then
    ok "suspend uses deep sleep"
  else
    issue "suspend is not using deep sleep: $(cat /sys/power/mem_sleep 2>/dev/null || echo '?')"
    warn "  KAIT2EN sets mem_sleep_default=deep; check with: sudo grubby --info=DEFAULT"
  fi
}

# ---------------------------------------------------------------- reboot ---

# DKMS builds the T2 modules while dnf installs a kernel. If that failed,
# booting the new kernel leaves the Mac without its keyboard and trackpad
# (and often Wi-Fi), so hold back the reboot offer until they are there.
machine_reboot_ok() {
  local kernel missing
  kernel="$(newest_kernel)"
  [[ -n $kernel ]] || return 0
  missing="$(t2_dkms_missing "$kernel")"
  [[ -z $missing ]] && return 0
  warn "do not reboot yet: these T2 drivers are not built for kernel $kernel:"
  warn "  ${missing//$'\n'/ }"
  warn "without them the keyboard, trackpad or Wi-Fi may not work after the reboot."
  warn "build them with: sudo dkms autoinstall -k $kernel   (or run kait2en-install), then reboot."
  return 1
}

# --------------------------------------------------------------- release ---

machine_release_ok() {
  local next
  next=$(( $(rpm -E %fedora) + 1 ))
  warn "T2 MacBook: KAIT2EN's documentation does not cover Fedora release upgrades."
  warn "its drivers (DKMS, patched AMDGPU and Wi-Fi) must rebuild for Fedora $next's kernel."
  warn "before you go on: check KAIT2EN supports Fedora $next, keep a USB keyboard at hand,"
  warn "and keep the KAIT2EN USB stick for 'sudo kait2en-rescue' if it does not boot."
  (( DRY_RUN )) && return 0
  if (( ASSUME_YES )); then
    warn "not upgrading under --yes on this machine — run 'fedora-setup release' without --yes."
    return 1
  fi
  if ! ask_yes "Upgrade to Fedora $next anyway? [y/N] "; then
    ok "release upgrade skipped — nothing was changed"
    return 1
  fi
}

# ------------------------------------------------------------------- gpu ---

# KAIT2EN ships its own VA-API setup (RPM Fusion + intel-media-driver +
# mesa-va-drivers-freeworld, then a vainfo check per GPU). Its maintainers
# track the T2 hardware, so it is used instead of the common gpu stage. It
# refreshes all dnf metadata, so it runs on the first setup and again only
# after KAIT2EN itself changed (or when a driver went missing).
machine_gpu() {
  local script="$KAIT2EN_SRC/scripts/fedora/install-hardware-video-decoding.sh"
  if [[ ! -r $script ]]; then
    warn "KAIT2EN's video decode script not found — using the common gpu stage"
    return 1
  fi

  local stamp="$STATE_DIR/kait2en-video.rev" rev
  rev="$(git -c safe.directory="$KAIT2EN_SRC" -C "$KAIT2EN_SRC" rev-parse HEAD 2>/dev/null || echo unknown)"
  if [[ "$(cat "$stamp" 2>/dev/null || true)" == "$rev" ]] \
     && installed intel-media-driver && installed mesa-va-drivers-freeworld; then
    ok "KAIT2EN video decode drivers in place (KAIT2EN ${rev:0:7})"
  else
    log "KAIT2EN hardware video decode (scripts/fedora/install-hardware-video-decoding.sh)"
    if run sudo bash "$script"; then
      (( DRY_RUN )) || printf '%s\n' "$rev" >"$stamp"
    else
      warn "KAIT2EN's video decode script failed — see above; the next run tries again"
    fi
  fi
  dnf_try vulkan-tools
  return 0
}

# ----------------------------------------------------------- night light ---

# KAIT2EN's T2 TrueTone app turns GNOME Night Light off while its service
# runs; switching Night Light back on every run would fight it.
machine_night_light_ok() {
  local state
  state="$(systemctl --user is-enabled t2-truetone.service 2>/dev/null || true)"
  if [[ $state == enabled || $state == enabled-runtime ]] \
     || systemctl --user is-active --quiet t2-truetone.service 2>/dev/null; then
    ok "True Tone (KAIT2EN) manages the screen colour — Night Light left alone"
    return 1
  fi
  return 0
}

# ----------------------------------------------------------------- notes ---

machine_notes() {
  cat <<'EOT'
    # and work through "Manual steps on a T2 MacBook" in the README:
    # hybrid graphics, True Tone, Touch ID, AirShare, ...
    systemctl status t2-fancontrol   # fans (tune them in the T2 Fan Control app)
    wpctl status | grep -i dsp       # KAIT2EN's speaker DSP
    kait2en-install                  # update KAIT2EN's drivers and apps (no sudo)
EOT
}
