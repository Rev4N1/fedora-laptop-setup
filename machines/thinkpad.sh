# shellcheck shell=bash
# shellcheck disable=SC2154,SC2034  # shares variables with fedora-setup.sh
#
# machines/thinkpad.sh — ThinkPad extras for fedora-setup.sh
#
# Loaded by fedora-setup.sh when the firmware reports a ThinkPad (DMI
# product_version). Written on a T14 Gen 1 AMD (Ryzen 4000 / Renoir); every
# step checks for its hardware first, so other ThinkPads only get what fits.
#
# It overrides the default hooks of fedora-setup.sh:
#   stage_audio      EasyEffects + the T14 Gen 1 Dolby speaker profile
#   machine_laptop   deep-sleep check, fingerprint reader, SD card reader
#   machine_session  per-user audio steps that need a desktop session
#   machine_notes    first-run checks to try after the reboot
#
# Not runnable on its own: it uses the helpers and CFG_* settings of the main
# script.

# ---------------------------------------------------------------- 8. audio ---

# Impulse responses recorded from the T14 Gen 1's Windows Dolby profiles,
# from github.com/shuhaowu/linux-thinkpad-speaker-improvements. Applied with
# EasyEffects' convolver, they get rid of most of the tinny, hollow sound the
# speakers have on Linux.
SPEAKER_IRS_REPO="shuhaowu/linux-thinkpad-speaker-improvements"
SPEAKER_IRS_MODEL="ThinkPadT14Gen1"
SPEAKER_IRS=(DolbyMusicBalanced DolbyMovieBalanced DolbyVoiceBalanced DolbyGameBalanced)
SPEAKER_PRESET="ThinkPad T14 Speakers"
FLAT_PRESET="Flat (headphones)"

is_t14g1() {
  local v
  v="$(cat /sys/class/dmi/id/product_version 2>/dev/null || true)"
  contains "$v" "ThinkPad T14 Gen 1"
}

ee_preset_json() {
  cat <<'JSON'
{
    "output": {
        "blocklist": [],
        "plugins_order": ["convolver#0", "limiter#0"],
        "convolver#0": {
            "bypass": false,
            "input-gain": 0.0,
            "output-gain": 0.0,
            "kernel-name": "DolbyMusicBalanced",
            "ir-width": 100,
            "autogain": true
        },
        "limiter#0": {
            "bypass": false,
            "input-gain": 0.0,
            "output-gain": 0.0,
            "mode": "Herm Thin",
            "oversampling": "None",
            "dithering": "None",
            "threshold": -1.0,
            "attack": 5.0,
            "release": 5.0,
            "lookahead": 5.0,
            "stereo-link": 100.0,
            "gain-boost": true
        }
    }
}
JSON
}

download_irs() {
  local data="$HOME/.local/share/easyeffects" name src

  for name in "${SPEAKER_IRS[@]}"; do
    if [[ -s "$data/irs/$name.irs" ]]; then
      ok "$name.irs already in place"
      continue
    fi
    src="https://raw.githubusercontent.com/$SPEAKER_IRS_REPO/main/$SPEAKER_IRS_MODEL/$name.irs"
    if (( DRY_RUN )); then
      run_sh "curl -fsSL -o '$data/irs/$name.irs' '$src'"
    elif ! curl -fsSL --max-time 60 -o "$data/irs/$name.irs" "$src" \
         || [[ ! -s "$data/irs/$name.irs" ]]; then
      rm -f "$data/irs/$name.irs"
      warn "could not download $name.irs"
    fi
  done
}

# Write a preset only if it does not exist yet, so tweaks made in the
# EasyEffects UI survive maintenance runs.
ee_write_preset() {
  local path=$1
  if [[ -f "$path" ]] && (( ! FORCE_SETTINGS )); then
    ok "preset exists — leaving your version alone: $(basename "$path")"
    return 0
  fi
  ee_preset_json | write_file "$path"
  (( DRY_RUN )) || ok "wrote $(basename "$path")"
}

ee_write_flat_preset() {
  local data="$HOME/.local/share/easyeffects"
  local path="$data/output/$FLAT_PRESET.json"
  [[ -f "$path" ]] && (( ! FORCE_SETTINGS )) && return 0
  write_file "$path" <<'JSON'
{
    "output": {
        "blocklist": [],
        "plugins_order": []
    }
}
JSON
}

# Create an autoload profile: EasyEffects reads ~/.local/share/easyeffects/
# autoload/output/<device>:<route>.json when the output device or route
# changes, and loads the named preset for it. This is what makes switching
# between speakers and headphones automatic — no GUI step.
_ee_autoload_one() {
  local data=$1 device=$2 devdesc=$3 route=$4 preset
  local file
  if [[ "$route" == *[Ss]peaker* || "$route" == *[Ii]nternal* ]]; then
    preset="$SPEAKER_PRESET"
  else
    preset="$FLAT_PRESET"
  fi
  file="$data/autoload/output/${device//\//_}:${route//\//_}.json"
  [[ -f "$file" ]] && (( ! FORCE_SETTINGS )) && return 0
  local esc_desc="${devdesc//\\/\\\\}" esc_route="${route//\\/\\\\}"
  esc_desc="${esc_desc//\"/\\\"}"
  esc_route="${esc_route//\"/\\\"}"
  write_file "$file" <<JSON
{
    "device": "$device",
    "device-description": "$esc_desc",
    "device-profile": "$esc_route",
    "preset-name": "$preset"
}
JSON
}

ee_write_autoload() {
  local data="$HOME/.local/share/easyeffects"
  local list line name="" desc="" rest pdesc written=0

  if ! have pactl; then
    warn "pactl not found — skipping EasyEffects autoload profiles"
    return 1
  fi
  if ! list="$(pactl list sinks 2>/dev/null)"; then
    return 1
  fi
  [[ -n "$list" ]] || return 1

  while IFS= read -r line; do
    if [[ "$line" == 'Sink #'* ]]; then
      name=""; desc=""
    elif [[ "$line" == $'\t'Name:* ]]; then
      name="${line#*Name: }"
    elif [[ "$line" == $'\t'Description:* ]]; then
      desc="${line#*Description: }"
    elif [[ "$line" == $'\t\t'*": "*" (type: "* ]]; then
      # A port line: "<port-name>: <route description> (type: ...)". The
      # ' (type: ' test is what tells it apart from other indented keys such as
      # the "Formats:" block, whose entries have no separator at all.
      rest="${line#$'\t\t'}"
      pdesc="${rest#*: }"
      pdesc="${pdesc%% (type:*}"
      [[ -n "$name" && -n "$pdesc" ]] || continue
      _ee_autoload_one "$data" "$name" "$desc" "$pdesc"
      written=$(( written + 1 ))
    fi
  done <<<"$list"

  (( written )) || return 1
  ok "autoload profiles ready for $written output route(s)"
}

ee_write_service() {
  local dir="$HOME/.config/systemd/user"
  local unit="$dir/easyeffects.service"
  local bin
  bin="$(command -v easyeffects 2>/dev/null || echo /usr/bin/easyeffects)"

  run mkdir -p "$dir"
  if [[ -f "$unit" ]] && (( ! FORCE_SETTINGS )) && ! grep -q -- '--service-mode' "$unit"; then
    # Never overwrite a unit you wrote yourself unless it is clearly not ours.
    ok "keeping your existing easyeffects.service"
    return 0
  fi
  write_file "$unit" <<EOF
[Unit]
Description=EasyEffects (service mode)
Documentation=man:easyeffects(1)
PartOf=graphical-session.target
After=pipewire.service wireplumber.service

[Service]
Type=simple
ExecStart=$bin --service-mode --hide-window
Restart=on-failure
RestartSec=3

[Install]
WantedBy=graphical-session.target
EOF
}

# Returns 1 when there is no desktop session yet, so the caller can queue the
# work for the next login instead of telling the user to do it by hand.
audio_session_start() {
  if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
    return 1
  fi
  if (( DRY_RUN )); then
    run systemctl --user enable --now easyeffects.service
    return 0
  fi
  systemctl --user daemon-reload || return 1
  systemctl --user enable easyeffects.service || return 1

  # Only start it when it is not already running: restarting on every
  # maintenance pass would cut the audio for a moment for no reason.
  local started=0
  if ! systemctl --user is-active --quiet easyeffects.service; then
    if systemctl --user start easyeffects.service; then
      started=1
    else
      warn "EasyEffects service did not start — check 'systemctl --user status easyeffects'"
      return 0
    fi
  fi

  # A freshly started instance has no preset loaded yet. `--load-preset` is
  # handled by the running (primary) instance over its local socket, which is
  # exactly what a second invocation is for. Doing this only on a fresh start
  # means maintenance runs never overwrite a preset you picked yourself.
  if (( started )); then
    sleep 2
    easyeffects --load-preset "$SPEAKER_PRESET" >/dev/null 2>&1 || true
  fi
  return 0
}

audio_wanted() {
  case "$CFG_AUDIO" in
    off)   return 1 ;;
    force) return 0 ;;   # any ThinkPad: this file is only loaded on one
    *)     is_t14g1 ;;
  esac
}

stage_audio() {
  step "8. Audio (EasyEffects + T14 Gen 1 speaker profile)"

  if ! audio_wanted; then
    ok "speaker profile not applied (CFG_AUDIO=$CFG_AUDIO, auto = T14 Gen 1 only, force = any ThinkPad)"
    return 0
  fi

  dnf_install easyeffects

  local data="$HOME/.local/share/easyeffects"
  run mkdir -p "$data/irs" "$data/output" "$data/autoload/output"

  log "Impulse response files"
  download_irs

  log "Output presets"
  ee_write_preset "$data/output/$SPEAKER_PRESET.json"
  ee_write_flat_preset

  log "Service + autoload"
  if ! fresh_install; then
    ok "existing install — EasyEffects service and routing left as they are"
    return 0
  fi
  ee_write_service
  ee_write_autoload || warn "could not read the audio devices — autoload will be retried at next login"

  if ! audio_session_start; then
    SESSION_PENDING=1
  fi

  if (( FIRST_RUN )); then
    cat <<EOT

  The speaker profile is applied automatically: EasyEffects runs as a user
  service, loads "$SPEAKER_PRESET" for the internal speakers and a flat
  preset for headphones/HDMI. Swap Music / Movie / Voice / Game any time in
  the Convolver, or edit the preset in the EasyEffects window — re-runs never
  overwrite it.

EOT
  fi
}

# --------------------------------------------------------- laptop extras ---

machine_laptop() {
  log "ThinkPad extras: $MACHINE_MODEL"

  # T14 Gen 1 AMD exposes both s2idle and deep S3, but which one is active is
  # decided by the BIOS "Sleep State" setting (Linux = S3, Windows = s2idle).
  # S3 uses far less battery in suspend; it cannot be changed from userspace.
  if grep -q '\[deep\]' /sys/power/mem_sleep 2>/dev/null; then
    ok "suspend uses deep sleep (S3)"
  else
    warn "suspend is not using deep sleep: $(cat /sys/power/mem_sleep 2>/dev/null || echo '?')"
    warn "set BIOS > Config > Power > Sleep State to 'Linux' for much lower battery drain while suspended."
  fi

  log "Fingerprint reader"
  dnf_try fprintd fprintd-pam
  # No 'systemctl enable fprintd': the unit is static (no [Install] section)
  # because it is D-Bus activated — it starts on demand and exits when idle.

  # Enabling the PAM feature costs nothing and means the first finger you
  # enroll is already usable for login and sudo. 'authselect current' is
  # checked first because enable-feature is not idempotent on older releases.
  local cur enrolled
  cur="$(authselect current 2>/dev/null || true)"
  if fresh_install && ! contains "$cur" "with-fingerprint"; then
    run sudo authselect enable-feature with-fingerprint \
      || warn "could not enable the fingerprint PAM feature (authselect)"
  fi

  fprint_fix

  log "SD card reader"
  cardreader_fix

  enrolled="$(fprintd-list "$USER" 2>/dev/null || true)"
  if grep -q ' - #[0-9]' <<<"$enrolled"; then
    ok "fingerprint enrolled and enabled for login/sudo"
  else
    warn "no finger enrolled yet — this one needs your finger on the reader:"
    warn "  fprintd-enroll"
  fi
}

# fprint_fix — the reader often ignores the first touch for a few seconds.
# Three delays stack up before the sensor is armed; a touch before that is lost:
#   1. fprintd exits after ~30 s idle and must be D-Bus activated again.
#   2. the Synaptics sensor (USB 06cb:*) is runtime-suspended (libfprint's
#      hwdb enables autosuspend) and has to resume.
#   3. fprintd opens and initialises the sensor on every Claim. Nothing
#      short of patching libfprint removes this one.
# CFG_FPRINT_FIX picks what to remove:
#   keepalive  --no-timeout keeps fprintd running (fixes 1). An idle daemon
#              does not touch the sensor, so it costs no measurable power.
#   usb        keeps the sensor out of autosuspend (fixes 2). An awake USB
#              device draws power all the time — tens of mW for the sensor,
#              plus keeping its xHCI controller awake.
# keepalive is the default: it is free. usb trades battery for a little more.
# Files for the option that is not selected are removed, so switching the
# setting and re-running the laptop stage is enough.
fprint_fix() {
  local mode=$CFG_FPRINT_FIX
  case $mode in
    keepalive|usb|both|off) ;;
    *) warn "CFG_FPRINT_FIX='$mode' is not keepalive|usb|both|off — skipping"; return 0 ;;
  esac

  local dropin=/etc/systemd/system/fprintd.service.d/50-fedora-setup-no-timeout.conf
  local rule=/etc/udev/rules.d/99-fedora-setup-fprint-no-autosuspend.rules
  local rule_line='ACTION=="add|change", SUBSYSTEM=="usb", ATTR{idVendor}=="06cb", TEST=="power/control", ATTR{power/control}="on"'
  local resume_name=fedora-setup-fprint-resume.service
  local resume=/etc/systemd/system/$resume_name
  local sleep_targets="suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target"
  local reload_units=0 reload_udev=0 reset_usb=0 keep=0

  # --- keep fprintd running ---
  # The firmware resets the sensor on resume; a kept-alive fprintd then holds a
  # dead handle and the reader stays silent until the daemon restarts. A stock
  # fprintd heals by exiting when idle, so keep-alive comes with a restart
  # after every resume.
  if [[ $mode == keepalive || $mode == both ]]; then
    local bin help want
    bin="$(sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' /usr/lib/systemd/system/fprintd.service 2>/dev/null | head -n1)"
    help="$([[ -x $bin ]] && "$bin" --help 2>&1 || true)"
    want="# Managed by fedora-setup.sh (CFG_FPRINT_FIX): keep fprintd running so the
# first fingerprint touch is not lost while the daemon starts.
[Service]
ExecStart=
ExecStart=$bin --no-timeout"
    if [[ -z $bin || ! -x $bin ]]; then
      warn "could not find fprintd's ExecStart in fprintd.service — skipping keep-alive"
    elif ! contains "$help" "--no-timeout"; then
      warn "$bin --help does not list --no-timeout — skipping keep-alive"
    elif [[ -f $dropin && "$(cat "$dropin")" == "$want" ]]; then
      keep=1
      ok "fprintd keep-alive already set"
    else
      run sudo mkdir -p "${dropin%/*}"
      write_root_file "$dropin" <<<"$want"
      keep=1 reload_units=1
      ok "fprintd keep-alive set"
    fi
  fi
  if (( keep )); then
    want="# Managed by fedora-setup.sh (CFG_FPRINT_FIX): the fingerprint sensor is reset
# on resume and a kept-alive fprintd would keep its dead handle.
[Unit]
Description=Restart fprintd after resume (fedora-setup)
After=$sleep_targets

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl try-restart fprintd.service

[Install]
WantedBy=$sleep_targets"
    if [[ ! -f $resume || "$(cat "$resume")" != "$want" ]]; then
      write_root_file "$resume" <<<"$want"
      reload_units=1
      ok "fprintd restart after resume set"
    fi
  else
    if [[ -f $dropin ]]; then
      run sudo rm -f "$dropin"
      reload_units=1
      ok "fprintd keep-alive removed"
    fi
    if [[ -f $resume ]]; then
      run sudo systemctl disable "$resume_name" || true
      run sudo rm -f "$resume"
      reload_units=1
    fi
  fi
  if (( reload_units )); then
    run sudo systemctl daemon-reload
    # Restarts only a running fprintd; otherwise the next D-Bus start picks it up.
    run sudo systemctl try-restart fprintd.service || true
  fi
  if (( keep )); then
    local en
    en="$(systemctl is-enabled "$resume_name" 2>/dev/null || true)"
    [[ $en == enabled ]] || run sudo systemctl enable "$resume_name"
  fi

  # --- keep the USB sensor powered ---
  if [[ $mode == usb || $mode == both ]]; then
    want="# Managed by fedora-setup.sh (CFG_FPRINT_FIX): keep the Synaptics fingerprint
# sensor powered so it answers the first touch. Costs some battery while awake.
$rule_line"
    reset_usb=0
    if [[ -f $rule && "$(cat "$rule")" == "$want" ]]; then
      ok "fingerprint USB autosuspend already off"
      (( reload_udev )) || return 0
    else
      write_root_file "$rule" <<<"$want"
      ok "fingerprint USB autosuspend off"
    fi
    run sudo udevadm control --reload || true
    run sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=06cb || true
  else
    if [[ -f $rule ]]; then
      run sudo rm -f "$rule"
      reload_udev=1 reset_usb=1
      ok "fingerprint USB autosuspend back to default"
    fi
    (( reload_udev )) && { run sudo udevadm control --reload || true; }
    # Removing the rule doesn't undo power/control; put the default back.
    if (( reset_usb )); then
      run_sh 'for d in /sys/bus/usb/devices/*; do [ "$(cat "$d/idVendor" 2>/dev/null)" = 06cb ] && [ -e "$d/power/control" ] && echo auto | sudo tee "$d/power/control" >/dev/null; done; true'
    fi
  fi
  return 0
}

# cardreader_fix — the T14's Realtek RTS522A reader (PCI 10ec:522a, rtsx_pci)
# goes into runtime suspend and then misses card insertions: a card stays
# invisible until something touches the device (lspci -vv wakes it). Keeping
# it out of runtime PM fixes that, for a little idle power. Applies to any
# Realtek PCIe card reader (vendor 0x10ec, class 0xff0000 — not the NICs).
cardreader_fix() {
  local rule=/etc/udev/rules.d/99-fedora-setup-cardreader-awake.rules
  local d found=""
  for d in /sys/bus/pci/devices/*; do
    [[ "$(cat "$d/vendor" 2>/dev/null)" == 0x10ec && "$(cat "$d/class" 2>/dev/null)" == 0xff0000 ]] && found=$d
  done
  case $CFG_CARDREADER_FIX in
    on|off) ;;
    *) warn "CFG_CARDREADER_FIX='$CFG_CARDREADER_FIX' is not on|off — skipping"; return 0 ;;
  esac
  if [[ $CFG_CARDREADER_FIX == off || -z $found ]]; then
    [[ -z $found ]] && ok "no Realtek PCIe card reader — nothing to do"
    if [[ -f $rule ]]; then
      run sudo rm -f "$rule"
      run sudo udevadm control --reload || true
      # Removing the rule doesn't undo power/control; put the default back.
      [[ -n $found ]] && run_sh "echo auto | sudo tee $found/power/control >/dev/null"
      ok "card reader power management back to default"
    fi
    return 0
  fi
  local want='# Managed by fedora-setup.sh (CFG_CARDREADER_FIX): keep the Realtek card
# reader out of runtime suspend, where it misses inserted SD cards.
ACTION=="add|bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10ec", ATTR{class}=="0xff0000", ATTR{power/control}="on"'
  if [[ -f $rule && "$(cat "$rule")" == "$want" ]]; then
    ok "card reader already kept awake"
  else
    write_root_file "$rule" <<<"$want"
    run sudo udevadm control --reload || true
    ok "card reader kept awake (sees SD cards as soon as they go in)"
  fi
  if [[ "$(cat "$found/power/control" 2>/dev/null || true)" != "on" ]]; then
    run_sh "echo on | sudo tee '$found/power/control' >/dev/null"
  fi
  return 0
}

# --------------------------------------------------------------- session ---

# Per-user half of the audio stage, run at login by the 'session' stage.
# Returns 1 when it still needs a desktop session.
machine_session() {
  audio_wanted && installed easyeffects || return 0
  ee_write_autoload || return 1
  audio_session_start || return 1
}

machine_notes() {
  cat <<'EOT'
    tuned-adm active             # power profile
    cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver   # acpi-cpufreq is expected on a T14 Gen 1
    fprintd-enroll               # enroll a finger for login and sudo
EOT
}
