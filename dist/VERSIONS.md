# Which file should I download?

**`omarchy-arm-utm-v2.zip`** — smaller, and everything works.

| | `omarchy-arm-utm-v2.zip` | `omarchy-arm-utm.zip` |
|---|---|---|
| | **← download this one** | the first release |
| Size | 3.6 GB (3.8 GB unpacked) | 6.5 GB (13 GB unpacked) |
| Published | 2026-09-09 | 2026-08-23 |
| Shared clipboard | **works, verified both ways** | does not work |
| "Update System" notification | gone | repeats on every boot |
| "Reboot?" after each update | gone | repeats forever |
| `sshd` | disabled | enabled, with a trivial password |
| `sha256` | `d712b243a6f05bf4f81f40bbe53df83ea46b08e2f92ed5704786e88d9733cd8e` | `9d6afb16843bd868c9503dbfdaaa5f1ff7634b23f9a972b344ec27ca0a795fb4` |

The plain name belongs to the first release and keeps it, so links and checksums
published back in August still resolve to the exact bytes they were written
for. That is the only reason the better file is the one with `-v2` in its name.

**`omarchy-arm-utm-v2.zip` has been replaced under the same name more than
once**, on 2, 3, 8 and 9 September, while the community's reports were being
worked through. If you downloaded during those days and `shasum -a 256 -c` now fails,
that is this file changing underneath the name, not a corrupt download: fetch
it again and it will match. The published sha256 always describes the bytes
that are on archive.org today. (This table said 2026-09-02 for a while, which
is the date of a version that was superseded the next day.)

```bash
shasum -a 256 -c omarchy-arm-utm-v2.zip.sha256
unzip omarchy-arm-utm-v2.zip
open *.utm
```

User `omarchy`, password `omarchy` (also root). **Change it with `passwd`.**

Arch Linux ARM aarch64 · Hyprland 0.56.2 · the Omarchy 4 desktop · 456
`omarchy-*` commands · 18 packages built for ARM · OBS Studio and Pinta.

## What changed on 2026-09-09

**hyprtoolkit comes from Arch Linux ARM again.** It republished 0.5.4-6 on
8 September at 13:41 CEST, rebuilt against the aquamarine it actually ships, so
only `hyprland` is still compiled here. Which packages get compiled is read from
the repository index at build time rather than written into the build script, so
the next repair applies itself. `hyprland` has not been rebuilt since
2026-08-01, five weeks before aquamarine moved, so there is no visible horizon
for that half.

**`mise-bin` moved from 2026.9.2 to 2026.9.3** between one build and the next.
Everything not in Arch Linux ARM is fetched at its current version on every
build rather than pinned, which is why this is a version bump and not a repair.

**A keyboard fix for people who build their own image.** `defaults read` quotes
a layout name only when it needs to -- `"Spanish - ISO"` but `German` -- and the
host detection required the quotes, so every single-word layout matched nothing
and the build fell back to the Spanish layout without saying so. Published
images were never affected: the sanitising step forces a neutral `us` layout and
asserts it. Reported in issue #15.

**The login message names a package this image did not compile.** `/etc/motd`
greets you with "Hyprland and hyprtoolkit in this image were COMPILED during the
build". That sentence was a fixed string, and it is the one thing the change
above did not carry with it: this image compiled `hyprland` alone. The record it
sends you to, `/usr/local/share/omarchy-arm/built-from-source.txt`, lists what
was actually built, and `omarchy-arm-hypr-local` reports the same -- so the file
and the sentence disagree, and the file is the one that is right. The build
script now reads the names out of that record instead of naming them in the
sentence, so an image built from it says what it compiled. This one predates
that.

## What changed on 2026-09-08

**Pinta is in the image.** It was refused on every build since 3 September by a
gate whose message read "upstream publishes no signature or checksum for this
artifact" -- a sentence written without checking. The Arch mirror serves a
detached signature beside every package. It is verified now with
`pacman-key --verify` against the Arch packager keys, and the image installs
`archlinux-keyring` first, because the build populates only the Arch Linux ARM
keyring and the key that signs Pinta is not in it. The previous release's README
listed Pinta as installed while the image did not carry it.

**`omarchy-arm-gpu --on` works.** It could not before, for a reason unrelated to
anyone's hardware: the session is started by `uwsm`, which sources
`~/.config/uwsm/env.d/*` on top of `environment.d`, and the build writes
`LIBGL_ALWAYS_SOFTWARE=1` there. The tool only knew the four `environment.d`
directories, so it commented out the systemd file, found nothing else, reported
success and changed nothing.

**An AUR-only package no longer takes `omarchy-update` down.** The wrapper that
skips packages with no aarch64 build was taught that "the AUR counts as
existing", on the premise that the script it wraps installs through `yay`. It
does not -- it runs `pacman -S` -- so an AUR-only name reached pacman, died as
*target not found*, and aborted the update, which is the exact failure that
wrapper exists to prevent.

**51 MiB of .NET reference assemblies are gone.** The slimming step removed the
three build-only packages one at a time, in an order where one came before the
package that requires it; pacman refused, the `&&` swallowed the refusal, and
nothing was printed. It is one transaction now, and an invariant fails the build
if any of them survives.

**hyprtoolkit comes from Arch Linux ARM again.** It republished 0.5.4-6 on
8 September, rebuilt against the aquamarine it ships. Only hyprland is still
compiled here, and which packages get compiled is now read from the index rather
than written into the build script.

**And a correction about the previous releases.** They were published with a
sweep that could not fail: the check for the builder's home directory inside
compiled binaries piped `strings` into `grep -q` under `set -o pipefail`, which
returns 141 the moment it matches, so the branch that records a hit never ran.
It printed a green line on every image regardless, and the release before this
one ships four `/usr/bin` executables with `/home/builder` in them. The sweep
reads the files directly now, covers `/usr/bin` and `/usr/lib` as well, and the
Rust tools are compiled with `--remap-path-prefix` so the path is not there to
find.

## What changed on 2026-09-02

Everything here came from people who used the image and reported what broke.

- **The image no longer ships the builder's keyboard.** It shipped `es` — mine —
  because the step that prepares it for distribution never reset the layout. On
  any other keyboard every symbol moves, and the trap closes on itself: one user
  spent two and a half hours unable to type `:` in nvim to edit the very file
  that sets the layout, and another could not log in at all because his QWERTZ
  keyboard typed `omarchz` for the password. It now ships `us`, `kb_options` is
  untouched so Option-as-SUPER still works, and a build invariant fails if an
  image is ever about to go out with the builder's layout again.
  (@schpengle, @snirt, @gillesgoetsch, and the fix from @mphaxise.)
- **`omarchy-arm-gpu`.** The README used to state flatly that there is no GL
  acceleration in the VM. On UTM 5.0.x that is wrong: two independent reports
  measured a fully GPU-composited desktop with `LIBGL_ALWAYS_SOFTWARE=1`
  removed, with Hyprland's idle CPU dropping from ~17% to ~3%. The flag stays as
  the safe default, because under UTM 4.7 the black-window bug is real and the
  guest cannot tell which host it is on. It is now one command either way:
  `omarchy-arm-gpu --on` / `--off`. (@gillesgoetsch, @Fail-Safe.)
- **Shared folders in VirtFS mode mounted but denied every access.** 9p passes
  the host's uid straight through, so UTM's default share arrives owned by 501
  while the guest account is 1000. `omarchy-arm-share` now claims the mount; the
  change is stored as host-side xattrs, so it is a one-time fix rather than a
  per-boot hack. (RBeach, @BeachFrontMT.)
- **`omarchy-arm-user`.** The image logs in on its own and the Omarchy SDDM theme
  shows the last user rather than a list, so a second account left you stuck. One
  command switches the autologin or turns it off, keeping the desktop session.
- **The build no longer fails on dual-stack hosts.** `apk update` died with
  "DNS: transient error" because slirp handed the Mac's IPv6-first resolvers to
  an IPv4-only guest. (@wouter1981.)
- **The published checksum could not drift again.** It is written by hand in
  five places, and `shasum -c` failed against a good download because one of
  them lagged a rebuild. The build now refuses to finish quietly while they
  disagree with the artifact. (@mphaxise.)
- Documented: the community aarch64 repository for Omarchy's own packages, so
  *Install > AI > …* stops failing with `target not found`; that SPICE WebDAV
  I/O has been reported to wedge, and VirtFS is the mode to prefer; and how to
  recover from Hyprland's emergency mode without landing on a login screen you
  cannot get past.
- The tool count was wrong everywhere: **18 packages, not 17**, and the list we
  published omitted `herdr` — the one that took longest to get building.

## What changed on 2026-09-01

- **Shared folders work in SPICE WebDAV mode.** They never had. `omarchy-arm-share`
  asked `mountpoint -q /mnt/share` before mounting, and the `fstab` entry carries
  `x-systemd.automount`, so that path is *always* a mount point — the autofs one —
  even with nothing behind it. The script answered "already mounted" and mounted
  nothing, while `ls` said `No such device`. It now checks the filesystem type and
  ignores autofs, and releases the automount before handing the point to davfs.
  Verified on a real VM: mounts, writes, and syncs both ways.
- **`omarchy-arm-user`.** The image logs in as `omarchy` on its own, and the
  Omarchy SDDM theme paints the last user rather than a list to pick from — so
  creating a second account left you stuck on the first. One command now switches
  the autologin, or turns it off, without editing files. It keeps whatever desktop
  session was configured.
- **A note where you will actually find it.** `/mnt/share` exists even when nothing
  is shared, so an empty or erroring directory looked like a broken feature.
  `/mnt/README-no-shared-folder.txt` explains what to do. It sits in `/mnt`, not
  inside `/mnt/share`, because with autofs active and nothing behind it that
  directory cannot even be listed.
- **A build that fails is a build that fails.** Tools that did not compile were
  recorded in the build user's home, which does not survive the rename to
  `omarchy` — so nothing checked them, and images shipped without `herdr` once and
  without `ttf-ia-writer` another time. The list now lives at
  `/usr/local/share/omarchy-arm/build-failures.txt`, is always written, and the
  image check fails if it is missing or non-empty. Downloads are also retried
  once: both real failures were GitHub timing out, not code that would not build.
- Documented, from a user's report: the shell is `bash` as in Omarchy (so
  `useradd -s /bin/zsh` fails until you install it), and Flutter/Electron apps that
  render transparent under Wayland can be launched with `GDK_BACKEND=x11`.

## What changed on 2026-08-29

- **The VM is now called `Omarchy 4 ARM64`** when you import it, instead of
  `Omarchy ARM`. The old name carried no version, which would say nothing the
  day Omarchy 5 lands, and it did not match the name the UTM gallery announces.

- **The mouse behaves like a mouse again.** Two releases ago the clipboard fix
  passed `-f` to `spice-vdagentd` believing it meant "foreground". It does not
  — that is `-x`, which was already there. `-f` is `--fake-uinput`: the daemon
  skips the ioctls that set up `/dev/uinput` and then fails on every write
  (`write /dev/uinput: Invalid argument`, eight times per boot). The agent still
  announced itself, so UTM stopped grabbing the pointer, but nothing replaced
  the grab. The flag is gone, and the `-X` the clipboard does need now travels
  through `/etc/conf.d/spice-vdagentd`, the extension point Arch's own unit
  already reads. If you are on an affected image, `fixes/19-portapapeles.sh`
  undoes it in place.
- **All 18 packages now build.** `herdr` was the one that never did; it now comes
  from Omarchy's own PKGBUILD, which declares `aarch64` and fetches the official
  Zig 0.15.2 instead of relying on the version the repos happen to ship. Its
  desktop shortcuts stop being dead links.
- **No orphaned packages.** The image used to ship three (`asio` and two
  `linux-firmware-*` for hardware a VM does not have), so the very first
  `omarchy-update` greeted you with a prompt about them. They are gone.

## What changed on 2026-08-26

The newer file was rebuilt. Same desktop, same size; what changed is what the
image no longer carries and what was proven about it:

- **`sshd` comes disabled.** The previous build left it listening with
  `omarchy`/`omarchy`. Enable it yourself if you want it:
  `sudo systemctl enable --now sshd`.
- **No trace of the build account.** The bundle is named `Omarchy 4 ARM64.utm`
  instead of carrying an internal version number, `ttfx` no longer has the
  build path compiled into it, and files whose *name* mentioned the build user
  are gone.
- **The preferred terminal points at something that exists.** It named
  `Alacritty.desktop`, which is not in the image; it now lists what is.
- **A udev rule was removed** that handed the session user access to the port
  `spice-vdagentd` owns exclusively — it did nothing useful and could take the
  daemon's channel away.
- **The clipboard was verified with real data**, both directions, on a VM
  booted in UTM — not inferred from the pieces being in place.

## What the newer file fixes

- **Shared clipboard, both ways.** Text only. Needs "Share clipboard" enabled in
  UTM, and the VM **open as a window**: started headless there is no SPICE
  client attached, so the channel exists but carries nothing. The first release
  could not do this at all — `spice-vdagentd` only honours clipboard traffic
  from the agent it considers to be in the active seat0 session, which SDDM +
  Hyprland never satisfied, and the stock session agent is an X11 program with
  no Wayland selection to take.
- **Shared folders.** Pick one in *VM Settings → Sharing*, then run
  `omarchy-arm-share` in the guest — it handles both VirtFS and SPICE WebDAV.
- **Two notifications that never went away.** "Update System" on every boot (the
  six user `.service` files were never installed, so first-run never completed),
  and "Linux kernel has been updated. Reboot?" after every update (Omarchy looks
  for a package-owned `/usr/lib/modules/<ver>/vmlinuz`; `linux-aarch64` puts the
  image in `/boot/Image` and ships none, so the check can never pass).
- **45% smaller** — 675 MB of firmware for hardware a VM cannot have, 458 MB of
  documentation, and the .NET SDK only needed to *build* Pinta and OBS. Go stays;
  Rust does not -- the orphan sweep removes it once nothing depends on it, and a
  `pacman -Q` on the shipped image finds `go` and no `rust`. `yay` still works,
  and pulls whatever toolchain an AUR package needs when you build one. (This
  said "the Rust and Go toolchains stay" for two releases.)

## Images published before `d712b243a6f05bf4…`: run this one

**2026-09-04.** The releases before the current one ship five differences from
Omarchy 4, and two of them are about security. The image whose `sha256` begins
`d712b243a6f05bf4` is not among them: it has all five verified by invariants that
fail the build if they regress, and the run that produced it reported them
green. Auditing the build against Omarchy's own
`install/` scripts turned them up:

- **The account is in the `docker` group.** Omarchy 4 refuses to grant it and
  says why in `install/config/docker.sh`: *"membership in the docker group is
  equivalent to passwordless root: any process in it can `docker run -v /:/host`
  and rewrite the host as root"*. The build granted it and the sanitising step
  never took it away.
- **No firewall.** `install/config/firewall.sh` turns `ufw` on with "deny
  incoming, allow outgoing" plus the LocalSend ports. The build never enabled
  it, so the image shipped with the firewall off.
- `cups`, `avahi-daemon`, `power-profiles-daemon` and `linux-modules-cleanup`
  were never enabled — without the third, Omarchy's power menu has nobody to
  talk to.
- `systemd-resolved` was disabled, while Omarchy enables it and ships drop-ins
  for it that therefore did nothing.

Run this inside the VM. It does not remove Docker and `sudo docker` keeps
working:

```bash
curl -fsSL https://raw.githubusercontent.com/ggalancs/omarchy-arm-utm/legacy/fixes/20-seguridad-y-servicios.sh | bash
```

The build script is fixed too, so images built from now on are born correct.

## Already downloaded the first one?

You do not need to fetch 3.6 GB. Run these inside the VM:

```bash
curl -fsSL https://raw.githubusercontent.com/ggalancs/omarchy-arm-utm/legacy/fixes/18-avisos-que-no-se-apagan.sh | bash
curl -fsSL https://raw.githubusercontent.com/ggalancs/omarchy-arm-utm/legacy/fixes/19-portapapeles.sh | bash
```

## What does not work in either

- **Software rendering by default, under UTM 4.7** — not a limitation of the
  image. Under UTM 5.0.x the GPU works: `omarchy-arm-gpu --on`.
- **Ships at 1920x1200**, changed at runtime with `omarchy-arm-display
  --retina` / `--default`. A hand edit of `~/.config/hypr/monitors.lua` still
  needs a restart; the command does not.
- Single monitor.
- Proprietary apps are not bundled, on purpose. `omarchy-arm-extras` fetches
  1Password, Obsidian, Typora, LocalSend and Chrome from their official source.

---

Build script, documentation and the full write-up:
https://github.com/ggalancs/omarchy-arm-utm

Unofficial work, unaffiliated with Basecamp or the Omarchy project.
