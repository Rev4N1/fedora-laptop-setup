# fedora-laptop-setup

One script that **sets up, updates and maintains** Fedora GNOME on a laptop.
A common part runs everywhere; hardware extras are kept per machine and loaded
only on the laptop they are for:

| Machine | File | Detected by |
| --- | --- | --- |
| ThinkPad (written on a T14 Gen 1 AMD, Ryzen 4000 / Renoir) | [`machines/thinkpad.sh`](machines/thinkpad.sh) | DMI product version contains `ThinkPad` |
| T2 MacBook (2018–2020 Intel) running [KAIT2EN Fedora](https://kait2en.org) | [`machines/macbook-t2.sh`](machines/macbook-t2.sh) | Apple DMI vendor + the T2 bridge on PCI (`106b:1801`/`1802`) |
| anything else | — | gets the common stages only |

On a fresh install, open a terminal and paste:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Rev4N1/fedora-laptop-setup/main/fedora-setup.sh)
```

It clones this repo to `~/fedora-laptop-setup` (installing `git` if needed)
and runs from there. After that, the one command for everything is:

```bash
fedora-setup
```

That is the whole workflow. The same command on a fresh install sets the
machine up; later it updates everything, checks the machine's health and
cleans up. Preferences are set on the first install only, so later runs
never change a setting you picked yourself (see below). It also updates *itself* from git
before it starts. Run it whenever you like — monthly is plenty; GNOME Software
keeps installing security updates in between.

## What a run does

| Stage | What it does |
| --- | --- |
| `config` | dnf tuning, optional hostname, installs the `fedora-setup` command |
| `update` | system upgrade, fwupd metadata refresh |
| `rpmfusion` | RPM Fusion free/nonfree, AppStream data, OpenH264 repo |
| `flatpak` | Flathub with the full catalogue (clears the stock filter) |
| `gpu` | VA-API hardware video decode drivers for AMD and Intel GPUs (both on a hybrid laptop). `amd` still works as the old name |
| `media` | full ffmpeg, `@multimedia`, GStreamer codecs, OpenH264, Bluetooth aptX |
| `apps` | VS Code, Helium, Spotifast, Nuvio, Discord, archive tools, Gear Lever (AppImages) |
| `audio` | the machine's speaker setup: EasyEffects + Dolby profile on a T14 Gen 1, KAIT2EN's DSP check on a T2 Mac, nothing elsewhere |
| `vpn` | imports `wireguard/*.conf` into NetworkManager |
| `gnome` | touchpad, Night Light, keyboard, battery %, extensions, Ptyxis |
| `laptop` | tuned, TRIM, faster boot, battery charge limit, then the machine's extras |
| `sweep` | final dnf/Flatpak/firmware pass, extensions from extensions.gnome.org |
| `health` | health report (services, kernel, battery, disk, the machine's own checks) and a monthly btrfs scrub on AC power |
| `cleanup` | autoremove, journal, Flatpak runtimes, package cache |

Optional, not part of a plain run:

```bash
fedora-setup release   # upgrade to the next Fedora release
fedora-setup session   # re-apply the desktop-only steps (runs itself at login when needed)
```

`release` brings the current release up to date, downloads the next one with
`dnf system-upgrade`, and asks before rebooting into the offline upgrade. If
the next release is not out yet, it changes nothing. Run `fedora-setup` once
more after the upgrade.

## Every day use

```bash
fedora-setup                # set up, or maintain
fedora-setup --dry-run      # print every command, change nothing
fedora-setup --yes          # no confirmation prompt
fedora-setup --quiet        # warnings and errors only
fedora-setup health         # just the health report
fedora-setup gpu media      # only those stages
fedora-setup --skip vpn     # everything except vpn
fedora-setup --reapply-settings   # set every preference again, over yours
fedora-setup --help
```

`config` links `~/.local/bin/fedora-setup` to the script in your checkout, so
the command works from any directory and still finds your `wireguard/`
folder. Each run first does
`git pull --ff-only` on the checkout; disable that with `--no-self-update`.
(`./fedora-setup.sh` inside the checkout is the same thing.)

**Settings are applied once.** GNOME preferences (touchpad, keyboard,
Night Light, button layout, enabled extensions, Caffeine, terminal
transparency), the default browser, the hostname, and on the ThinkPad the
fingerprint login and the EasyEffects service and routing are set on the
first install only. Re-runs still install, update and repair software, but
leave every setting as it is now, so nobody's own choices get undone. If
the configuration got messed up and you want the script's settings back,
run `fedora-setup --reapply-settings`: it sets all of them again on top of
what is there, ThinkPad EasyEffects presets included.

Every real run is logged to `~/.local/state/fedora-setup/logs/` (last 20 kept),
and a lock prevents two runs overlapping. Runs need your sudo password, so
there is no cron job: just run it yourself now and then.

## Settings

There is no config file: the few settings live at the top of
`fedora-setup.sh`, so the script is the only file you touch.

| Setting | Default | Meaning |
| --- | --- | --- |
| `CFG_HOSTNAME` | empty | leave the hostname alone, or set one |
| `CFG_BROWSER` | `helium` | `helium` or `none` |
| `CFG_TOUCHPAD_SPEED` | `0.45` | `-1.0` .. `1.0` |
| `CFG_EXTRA_PACKAGES` | empty | extra dnf packages, space separated |
| `REBOOT_PROMPT` | `1` | ask before rebooting at the end |
| `CFG_AUDIO` | `auto` | ThinkPad: `auto` (T14 Gen 1), `off`, `force` (any ThinkPad) |
| `CFG_FPRINT_FIX` | `keepalive` | ThinkPad: `keepalive`, `usb`, `both`, `off` (see fingerprint below) |
| `CFG_CARDREADER_FIX` | `on` | ThinkPad: `on`, `off`: keep the Realtek SD card reader awake, or it misses inserted cards |

Edit them in this repo and push: every machine picks the change up on its
next run through the self-update. Local edits on the laptop itself make
`git pull` refuse, and the script then warns and runs the copy it has.

## WireGuard

Drop your tunnel files in `wireguard/` next to the script and they are imported
into NetworkManager, so they appear in the GNOME network menu. The folder and
`*.conf` are git-ignored because the files contain private keys. The script
warns if a tunnel file is readable by other users.

## Machines

### ThinkPad

- **EasyEffects** runs as a user service. The T14 Gen 1 Dolby impulse responses
  are downloaded once, a `ThinkPad T14 Speakers` preset (convolver + limiter)
  is written, and autoload profiles pick it for the internal speakers and a
  flat preset for headphones/HDMI. No GUI steps.
- **Fingerprint reader**: `fprintd` and the PAM feature, plus the first-touch
  fix (`CFG_FPRINT_FIX`).
- **SD card reader** kept out of runtime suspend (`CFG_CARDREADER_FIX`).
- **Deep sleep** check: warns while the BIOS is on `s2idle`.

### T2 MacBook (KAIT2EN)

[KAIT2EN](https://kait2en.org) provides every T2 driver — keyboard, trackpad,
audio, Wi-Fi, fans, suspend — as DKMS and patched modules on the stock Fedora
kernel. Install KAIT2EN first; this script then runs on top of it and never
touches what KAIT2EN owns (kernel arguments, drivers, power tuning, audio).
What it does differently on a T2 Mac:

- **Reboot guard.** After a kernel update it checks that the T2 DKMS modules
  were built for the new kernel. If one is missing it does not offer the
  reboot and tells you how to build it, because booting without them leaves
  you without keyboard and trackpad.
- **Three kernels kept** instead of two, so there is always a known-good one
  to boot from the GRUB menu.
- **`dnf autoremove` only lists** what it would remove, so no KAIT2EN package
  goes by accident.
- **No power optimizers.** Warns if TLP, powertop or LACT is installed (the
  KAIT2EN FAQ says not to use them).
- **No EasyEffects.** The speakers use KAIT2EN's DSP; the audio stage only
  reports whether it is set up.
- **KAIT2EN updates** are reported, not run: when GitHub has a newer KAIT2EN
  the script tells you to run `kait2en-install` (no sudo) and reboot.
- **Health**: T2 modules built for the newest kernel, `t2-fancontrol`
  running, deep sleep active.
- **`fedora-setup release`** warns that KAIT2EN does not document release
  upgrades, asks before going on, and refuses under `--yes`.
- **Night Light** is left alone while KAIT2EN's True Tone is enabled (True
  Tone switches it off and would otherwise be fought on every run).
- **Hardware video decode comes from KAIT2EN.** Where KAIT2EN has a
  script for something, this script runs KAIT2EN's instead of its own, so
  the people who maintain the T2 hardware keep it right. The `gpu` stage
  runs KAIT2EN's `install-hardware-video-decoding.sh` on the first setup
  and again whenever KAIT2EN has been updated.

#### Manual steps on a T2 MacBook (KAIT2EN)

KAIT2EN installs everything, but several of the best features stay **off
until you turn them on**, and some need macOS or a reboot. Neither KAIT2EN
nor this script can do them for you. Work through this list once after the
KAIT2EN install has finished both phases. Checked against the
[KAIT2EN documentation](https://kait2en.org/documentation.html) for a
16-inch MacBook Pro 2019 (`MacBookPro16,1`); other models may differ.

**Do these**

- [ ] **Finish both installer phases.** Phase 1 → reboot → phase 2 → reboot
      again. If the terminal never appeared, run `kait2en-install` (no sudo).
- [ ] **Hybrid graphics** (`MacBookPro16,1`, `16,4`): open **T2 Hybrid GPU
      Control**, enable **Hybrid graphics**, reboot. The Intel GPU then
      drives the screen and the Radeon sleeps until an app needs it — much
      cooler and longer battery. (Use *T2 GPU Control* only on other models.)
- [ ] **True Tone**: open **T2 TrueTone**, press **Start** next to *Service*.
      It keeps running after login. While it runs, GNOME Night Light,
      automatic brightness and idle dimming are off; KAIT2EN's own *Auto
      Brightness* extension replaces automatic brightness.
- [ ] **Touch ID**: needs macOS. Boot macOS, enroll a finger in
      *System Settings › Touch ID*, then reboot into Fedora. Check with
      `fprintd-list $USER`. After a crash or a power cut, log into macOS once
      or Touch ID stays off.
- [ ] **Battery charge limit**: *Settings › Power › Battery Charging ›
      Preserve Battery Health*. KAIT2EN lifts the limit now and then for a
      full charge so the gauge stays calibrated; leave that alone.
- [ ] **Check the speakers**: `wpctl status` should show **DSP Speakers** as
      the active output. If it says *Apple Internal Speakers*, the DSP
      (`t2-dsp`) is not active: rerun `kait2en-install` and reboot.

**Good to have (optional)**

- [ ] **AirDrop / Quick Share**: open **T2 AirShare**, switch on *Visible to
      nearby devices*. Bluetooth must be on; the iPhone or Mac sending must
      set AirDrop to *Everyone*. Give the Mac a unique name: trust is by
      name only.
- [ ] **Touch Bar**: if you said no during the install, add it from
      **KaiT2en Update › Optional**. Reboot once after the first install.
      Layout in `/etc/kait2en/touchbar.toml`, up to four personal keys in
      `~/.config/kait2en-touchbar/keys.toml` (icons with `t2-dfr-creator`).
- [ ] **Fans**: **T2 Fan Control** — switch on for a custom curve, off to
      let the SMC run them as in macOS. The service already runs.
- [ ] **Keyboard backlight timeout**: off after 30 s idle by default; change
      `/etc/kait2en/kbd-backlight.toml`, then
      `sudo systemctl restart t2-kbd-backlight`.
- [ ] **Force Click**: **T2 Force Click** sets click firmness and what a
      force click does.
- [ ] **Modifier keys** (Cmd/Ctrl/Option/Fn swaps), one at a time, each
      followed by a reboot:
      `sudo grubby --update-kernel=ALL --args="t2hid.swap_ctrl_cmd=1"`
      (also `t2hid.swap_fn_leftctrl=1`, `t2hid.swap_opt_cmd=1`; `0` undoes
      it). Never set the same swap in GNOME Tweaks too: they cancel out.
- [ ] **Power use in the top bar**: the *T2 Power Indicator* extension comes
      with **KaiT2en Vornehm** (GNOME theme, optional; install as your
      user from `/usr/local/src/KaiT2en-Fedora/scripts/fedora/install-vornehm.sh`).
- [ ] **Browser video decode** (the drivers come from `fedora-setup`): Brave/Chromium — *Use graphics acceleration
      when available*. Firefox — `about:config`, `media.av1.enabled = false`
      (T2 Macs cannot decode AV1 in hardware, so YouTube falls back to VP9
      or H.264).

**Leave alone**

- TLP, powertop, LACT — KAIT2EN's drivers already do the power tuning.
- **T2 Power Tune** — only with a good reason, one change at a time.
- `/usr/local/src/KaiT2en-Fedora` — never edit it by hand.
- macOS — keep it: Touch ID and firmware updates come from it.
- Keep the **KAIT2EN USB stick**: `sudo kait2en-rescue` from it repairs a
  Fedora that no longer boots.

### Adding a machine

Write `machines/<name>.sh` and teach `detect_machine` in `fedora-setup.sh` to
recognise it. The file overrides only the hooks it needs: `stage_audio`,
`machine_preflight`, `machine_laptop`, `machine_health`, `machine_session`,
`machine_reboot_ok`, `machine_release_ok`, `machine_notes`, and the
`MACHINE_INSTALLONLY_LIMIT` / `MACHINE_AUTOREMOVE` defaults.

## What is applied everywhere
- **GNOME extensions** (Dash to Dock, Blur my Shell, Caffeine, AppIndicator for a system tray) are installed from Fedora
  and added to `enabled-extensions`. While Fedora's Blur my Shell is older
  than v77 (v75 leaves opaque squares in the rounded corners of popups), the extensions.gnome.org build is also installed per
  user and takes precedence. Caffeine keeps the screen on while you switch
  it on in Quick Settings, or while an app plays media (not for every
  fullscreen app). Apps open before the tray was enabled need a
  full restart to show their icon. Extension Manager (Flatpak) is the one
  extensions app: GNOME's Extensions app, which Fedora pulls in as a
  recommended package, is removed unless you installed it yourself.
- **Desktop-only work** (GNOME keys, extension activation, starting the audio
  service) is queued in `~/.config/autostart` when the script runs without a
  session — e.g. over SSH or from a TTY — and applied once at your next login.

## What cannot be automated

A few things need a human, a finger, or the firmware setup screen. The script
tells you when they apply and never pretends otherwise:

1. **Fingerprint enrollment** (ThinkPad) — `fprintd-enroll` needs your finger on the
   reader. The PAM feature (`authselect ... with-fingerprint`) is enabled for
   you, so the first finger you enroll works for login and sudo immediately.
   `CFG_FPRINT_FIX` fixes the reader ignoring the first touch for a few
   seconds: `keepalive` (default, free) keeps `fprintd` running and restarts it after
   each resume (the sensor is reset on wake), `usb` keeps
   the sensor out of USB autosuspend (costs some battery), `both`, or `off`.
2. **Secure Boot / DKMS** (only for the separate UScreen installer's `evdi` module) —
   enrolling the DKMS signing key needs a one-time reboot and password.
3. **BIOS sleep state** (ThinkPad) — `BIOS > Config > Power > Sleep State: Linux` enables
   deep S3 suspend on the T14 Gen 1. Firmware settings are not writable from
   Linux; the health check warns if you are on `s2idle`.
4. **KAIT2EN itself** (T2 Mac) — installing and updating it is
   `kait2en-install`, run by you. Touch ID, the Touch Bar and the dGPU mode
   are set up in KAIT2EN's own apps.

## Requirements

- Fedora **41 or newer** (dnf5), Workstation or another GNOME spin. Built and
  tested on Fedora Workstation / GNOME. Atomic editions (Silverblue) are refused.
- Run as your normal user, **not** with `sudo`. The script asks for sudo itself.
- x86_64. GPU, machine and battery steps are detected and skipped if absent.
- On a T2 Mac: [KAIT2EN Fedora](https://kait2en.org) installed first.

## Extras

`install-uscreen-fedora.sh` installs
[UScreen](https://github.com/majmichu1/UScreen) with the `evdi` DKMS module.
It is a separate script, not part of `fedora-setup`: run it yourself when you
want it, and re-run it to update UScreen. The PC package and the tablet app
must be the same version, so they are updated as a pair: the APK is saved to
`~/Downloads/uscreen-<version>.apk` and installed over USB (adb) on the
tablet if it is plugged in — otherwise the next run with the tablet attached
does it. A new PC package is never installed without its APK.

```bash
./install-uscreen-fedora.sh
```

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `another fedora-setup run is already in progress` | wait for it to finish (the lock is released automatically when a run exits, even if it crashed) |
| `Permission denied` on `./fedora-setup.sh` | `chmod +x fedora-setup.sh`, or run `bash fedora-setup.sh` |
| A stage failed | the error names the stage; rerun just it, e.g. `fedora-setup media` |
| Audio profile not active | `systemctl --user status easyeffects`, then `fedora-setup audio` |
| `fedora-setup: command not found` | open a new terminal (`~/.local/bin` joins PATH at login), or use `~/fedora-laptop-setup/fedora-setup.sh` |
| T2 Mac: "do not reboot yet: these T2 drivers are not built" | `sudo dkms autoinstall -k <kernel>` (or `kait2en-install`), run `fedora-setup health`, then reboot |
| Older checkout in `~/fedora-thinkpad-setup` | keeps working: GitHub redirects the old repo name, and the bootstrap reuses that folder |
| Extensions absent after setup | log out and back in (Wayland cannot reload the shell live) |
| Self-update warns | local edits or offline; `git status`, then rerun |
| Want to see exactly what changes | `fedora-setup --dry-run` |
| Settings messed up, want the script's back | `fedora-setup --reapply-settings` |

## Credits

- [wz790/Fedora-Noble-Setup](https://github.com/wz790/Fedora-Noble-Setup) — the
  post-install guide most of the base setup follows.
- [RobertKDavis/Fedora-Setup](https://github.com/RobertKDavis/Fedora-Setup) —
  fork of the above, used as the starting point for these scripts.
- [shuhaowu/linux-thinkpad-speaker-improvements](https://github.com/shuhaowu/linux-thinkpad-speaker-improvements)
  — the T14 Gen 1 impulse response files (Dolby profiles).
- [majmichu1/UScreen](https://github.com/majmichu1/UScreen) and
  [DisplayLink/evdi](https://github.com/DisplayLink/evdi) — what the UScreen
  installer sets up.
- [RPM Fusion](https://rpmfusion.org/Howto/Multimedia) — codec and freeworld
  driver instructions.
- [KAIT2EN Fedora](https://kait2en.org) — the T2 MacBook drivers the
  `macbook-t2` machine file is built around.

## License

GPL-3.0, the same as the guides this is based on. See [LICENSE](LICENSE).

Not official Fedora documentation — read the script before you run it.
