#!/usr/bin/env bash
#
#  build-omarchy-arm.sh
#  ────────────────────────────────────────────────────────────────────────────
#  Builds, unattended and end to end, a UTM virtual machine running Arch Linux
#  ARM (native aarch64, HVF-accelerated) + Hyprland + the Omarchy 4
#  configuration, and packages it for distribution.
#
#  Omarchy 4 cannot be installed on ARM64, but not for the reason usually
#  given. The uname -m guard lives in install/preflight/guard.sh, which exists
#  in master (3.x) and NOT in quattro, where uname -m does not appear once. And
#  its pacman package is arch=('any'): what is x86_64-only is the repository it
#  is published in. What is missing is the mirror:
#  stable-mirror.omarchy.org/core/os/aarch64/ returns 404 while x86_64 returns
#  200, and post-install/pacman.sh points pacman there. This rebuilds the
#  equivalent on Arch Linux ARM and applies the real contents of the Omarchy
#  repository to it.
#
#  Usage:
#    ./build-omarchy-arm.sh                  # every phase
#    ./build-omarchy-arm.sh --from build     # resume from a phase
#    ./build-omarchy-arm.sh --only package   # run a single phase
#    ./build-omarchy-arm.sh --list           # list the phases
#    ./build-omarchy-arm.sh --yes            # take every default, ask nothing
#
#  Phases:
#    deps      check the host's dependencies
#    fetch     download the Alpine ISO + ALARM rootfs (MD5 verified)
#    prepare   compute the package list from Omarchy's live branch
#    build     build the disk (headless, QEMU + HVF, three stages in a chroot)
#    utm       create the .utm bundle and register it with UTM
#    verify    boot and verify over the serial console
#    sanitize  clean a copy for distribution
#    package   compact, compress and sign with sha256
#
#  Requirements: macOS on Apple Silicon, Homebrew, UTM 4.7+, Command Line Tools
#  (git, python3) and ~40 GB free. No sudo needed.
#  ────────────────────────────────────────────────────────────────────────────
set -uo pipefail

# ───────────────────────────────── parameters ──────────────────────────────
# Which variables the environment already carries, BEFORE the ':=' below fill
# them in. Without this there is no way to tell "the user passed it" from "that
# is the default", and detect_from_host overwrote what the user had set:
# `UTM_MEM=16384 ./build-omarchy-arm.sh --yes` built with a different figure.
SET_BY_ENV=""
for _v in VM_TIMEZONE VM_KEYMAP VM_XKB UTM_CPUS UTM_MEM; do
  [ -n "${!_v:-}" ] && SET_BY_ENV="$SET_BY_ENV $_v"
done
unset _v
from_env() { case " $SET_BY_ENV " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

: "${W:=$HOME/omarchy-arm-build}"        # working directory
: "${VM_NAME:=Omarchy ARM}"              # name of the VM in UTM
: "${VM_USER:=builder}"                  # account used while building
: "${VM_PASSWORD:=builder}"              # asked for; the distributable image renames it
: "${VM_FULLNAME:=Omarchy ARM}"
: "${VM_EMAIL:=user@example.com}"
: "${VM_HOSTNAME:=omarchy}"
: "${VM_TIMEZONE:=Europe/Madrid}"
: "${VM_KEYMAP:=es}"                     # text console
: "${VM_XKB:=es}"                        # Hyprland/Wayland
: "${VM_LOCALE:=en_US.UTF-8}"
: "${VM_LOCALE_EXTRA:=es_ES.UTF-8}"
: "${DISK_SIZE:=80G}"
: "${BUILD_SMP:=8}"                      # vCPUs while building
: "${BUILD_MEM:=8192}"                   # MiB while building
: "${UTM_CPUS:=6}"                       # vCPUs of the final VM
: "${UTM_MEM:=6144}"                     # MiB of the final VM
: "${OMARCHY_REF:=quattro}"              # Omarchy branch (NOT master!)
: "${DIST_NEW_USER:=omarchy}"            # account in the distributable image
# CAREFUL with this name: `omarchy-arm-utm.zip` belongs to the FIRST release on
# archive.org, and it stays frozen there so the links and sha256 sums published
# in August still resolve to the exact bytes they were written for. It used to
# be hardcoded here, so the builder produced a file with that same name:
# uploading it meant overwriting the original.
: "${DIST_ZIP:=omarchy-arm-utm-v2.zip}"  # name of the zip that gets handed around
: "${ALPINE_VER:=v3.24}"
: "${ALPINE_ISO:=alpine-virt-3.24.1-aarch64.iso}"
: "${ALARM_URL:=http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz}"

UTMCTL=/Applications/UTM.app/Contents/MacOS/utmctl
DOCS="$HOME/Library/Containers/com.utmapp.UTM/Data/Documents"
PHASES=(deps fetch prepare build utm verify sanitize package)

# ─────────────────────────────────── output ────────────────────────────────
c_ok=$'\033[32m'; c_warn=$'\033[33m'; c_err=$'\033[31m'; c_hi=$'\033[1;36m'; c_off=$'\033[0m'
phase() { echo; echo "${c_hi}━━━ $* ━━━${c_off}"; }
info()  { echo "  $*"; }
ok()    { echo "  ${c_ok}✓${c_off} $*"; }
warn()  { echo "  ${c_warn}!${c_off} $*" >&2; }
die()   { echo "  ${c_err}✗ $*${c_off}" >&2; exit 1; }

# ── interaction ─────────────────────────────────────────────────────────────
# The script was born unattended and must stay that way: with no terminal, or
# with --yes, nothing is asked and the defaults apply. With a terminal it asks
# about what is genuinely a decision, and nothing else.
INTERACTIVE=0
[[ -t 0 && -t 1 ]] && INTERACTIVE=1
[[ -n ${ASSUME_YES:-} ]] && INTERACTIVE=0

# The questionnaire's answers are saved in $W/answers.env so --from and
# --only do not throw them away. Resuming used to regenerate config.env with
# the defaults: the VM ended up with the 'builder' account and its password
# even though the user had typed something else, with no warning at all.
ANSWER_VARS=(VM_NAME VM_USER VM_PASSWORD VM_FULLNAME VM_EMAIL VM_HOSTNAME
                 VM_TIMEZONE VM_KEYMAP VM_XKB VM_LOCALE VM_LOCALE_EXTRA
                 OMARCHY_REF DIST_NEW_USER DISK_SIZE UTM_CPUS UTM_MEM
                 BUILD_TOOLS BUILD_FREE_APPS BUILD_DIST)

shq() { printf "%s" "${1-}" | sed "s/'/'\\\\''/g"; }

save_answers() {
  mkdir -p "$W" 2>/dev/null || return 0
  local v
  for v in "${ANSWER_VARS[@]}"; do
    printf "%s='%s'\n" "$v" "$(shq "${!v-}")"
  done > "$W/answers.env"
}

load_answers() {
  [[ -f "$W/answers.env" ]] || return 0
  # What was saved must NOT overwrite what the user has just put in the
  # environment: `UTM_MEM=16384 ./build-omarchy-arm.sh --from utm` has to
  # respect that 16384. It is sourced in a subshell, the values are read, and
  # only the ones that did not come from the environment get assigned.
  local v val
  for v in "${ANSWER_VARS[@]}"; do
    from_env "$v" && continue
    val=$(. "$W/answers.env" >/dev/null 2>&1; printf '%s' "${!v-}")
    printf -v "$v" '%s' "$val"
  done
  # CAREFUL: PHASES is NOT touched here. Trimming it at this point broke four
  # things at once -- worst of all, phase-name validation runs BEFORE it, so
  # `--from sanitize` (exactly the escape hatch ph_verify's die suggests) was
  # validated and then ran nothing, exiting with rc=0. The trim is decided at
  # the end of main, once the final answer is known.
  return 0
}

ask() {  # ask <variable> <question> [default]
  local var="$1" q="$2" def="${3:-}" cur ans
  cur="${!var:-$def}"
  if (( ! INTERACTIVE )); then printf -v "$var" '%s' "$cur"; return; fi
  read -r -p "  $q [${cur}]: " ans </dev/tty || ans=""
  printf -v "$var" '%s' "${ans:-$cur}"
}

confirm() {  # confirm <question> <yes|no default>
  local q="$1" def="${2:-yes}" ans
  if (( ! INTERACTIVE )); then [[ $def == yes ]]; return; fi
  read -r -p "  $q [$([[ $def == yes ]] && echo 'Y/n' || echo 'y/N')]: " ans </dev/tty || ans=""
  ans="${ans:-$def}"
  # ${var,,} is bash 4 and macOS ships bash 3.2: there it is an expansion error
  # that aborts the whole function, and confirm returned "yes" by accident.
  ans=$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]')
  # Spanish y/yes are still accepted: the questionnaire is answered by hand
    # and a Spanish speaker typing "s" should not be read as "no".
    case "$ans" in s|si|sí|y|yes) return 0 ;; *) return 1 ;; esac
}

# Defaults taken from the Mac itself, so most questions are answered with Enter
# instead of forcing anyone to look up a timezone name. What is detected from
# the Mac is a better DEFAULT, not an order: if the user set the variable in
# the environment, theirs wins. It used to be assigned unconditionally and,
# since the unattended mode's `return` comes AFTER this call,
# `UTM_MEM=16384 ./build-omarchy-arm.sh --yes` ended up building with 8192.
detect_from_host() {
  local tz kb ncpu ram
  if ! from_env VM_TIMEZONE; then
    tz=$(readlink /etc/localtime 2>/dev/null | sed 's#.*/zoneinfo/##')
    [[ -n $tz ]] && VM_TIMEZONE="$tz"
  fi
  # The two are independent: setting only VM_XKB must not leave VM_KEYMAP on
  # the layout hardcoded at the top.
  if ! from_env VM_KEYMAP || ! from_env VM_XKB; then
    kb=$(defaults read ~/Library/Preferences/com.apple.HIToolbox.plist AppleSelectedInputSources 2>/dev/null \
         | sed -n 's/.*"KeyboardLayout Name" = "\{0,1\}\([^";]*\)"\{0,1\};.*/\1/p' | head -1)
    # The value is quoted only when it needs to be. `defaults read` prints
    # `= "Spanish - ISO";` but `= German;` -- old-style plist quoting, applied
    # per value. A pattern requiring the quotes matched nothing for every
    # single-word layout (German, French, Italian, Portuguese...), and the
    # fallback below selects the Spanish layout, so those builds shipped it
    # without saying so. That is issue #1 of this repository, reached
    # by a second route. Reported by Lawiak in issue #15; reproduced here by
    # writing a plist with a single-word name and reading it back.
    local km="" xk=""
    case "$kb" in
      Spanish*)  km=es; xk=es ;;
      U.S.*|ABC*|US*) km=us; xk=us ;;
      British*)  km=uk; xk=gb ;;
      German*)   km=de; xk=de ;;
      French*)   km=fr; xk=fr ;;
      Portuguese*) km=pt; xk=pt ;;
      Italian*)  km=it; xk=it ;;
    esac
    [[ -n $km ]] && ! from_env VM_KEYMAP && VM_KEYMAP="$km"
    [[ -n $xk ]] && ! from_env VM_XKB    && VM_XKB="$xk"
    # Say so when the layout is not one of the seven above, or when nothing
    # could be read at all. Without this the build keeps whatever VM_KEYMAP was
    # hardcoded at the top and never mentions it -- the same silence the
    # quoting bug produced, one step further along: an image shipping a layout
    # its builder never chose.
    if [[ -z $km ]] && ! from_env VM_KEYMAP; then
      if [[ -n $kb ]]; then
        echo "  keyboard: host layout '$kb' is not one this script maps;" >&2
      else
        echo "  keyboard: could not read the host layout;" >&2
      fi
      echo "            using VM_KEYMAP=$VM_KEYMAP VM_XKB=$VM_XKB. Set them to override." >&2
    fi
  fi
  ncpu=$(sysctl -n hw.perflevel0.logicalcpu 2>/dev/null || sysctl -n hw.ncpu)
  ram=$(( $(sysctl -n hw.memsize) / 1024 / 1024 ))
  from_env UTM_CPUS || { (( ncpu > 2 )) && UTM_CPUS=$(( ncpu / 2 )); }
  if ! from_env UTM_MEM; then
    (( ram >= 16384 )) && UTM_MEM=8192
    (( ram >= 32768 )) && UTM_MEM=12288
  fi
  # BUILD_SMP and BUILD_MEM are not on the list: they belong to the build VM,
  # not the result, and there the point is to squeeze the Mac.
  BUILD_SMP=$(( ncpu > 8 ? 8 : ncpu ))
  (( ram >= 16384 )) && BUILD_MEM=8192
  return 0
}

# ─────────────────────────────── phase: deps ───────────────────────────────
ph_deps() {
  phase "deps - host dependencies"
  [[ $(uname -s) == Darwin ]] || die "this only runs on macOS"
  [[ $(uname -m) == arm64  ]] || die "Apple Silicon is required (HVF for aarch64)"
  command -v brew >/dev/null || die "Homebrew is missing: https://brew.sh"
  for f in qemu expect aria2; do
    brew list --formula "$f" >/dev/null 2>&1 || { info "installing $f..."; brew install "$f" >/dev/null; }
  done
  command -v qemu-system-aarch64 >/dev/null || die "qemu-system-aarch64 is missing"
  command -v expect >/dev/null || die "expect is missing"
  # aria2c is the ONLY downloader ph_fetch has -- there is no curl fallback --
  # and it was installed above without ever being checked, unlike its two
  # neighbours. A brew install that failed, or an installed-but-unlinked keg
  # (which `brew list --formula` accepts), surfaced two phases later as
  # "could not download Alpine <url>": a mirror blamed for a missing binary.
  command -v aria2c >/dev/null || die "aria2c is missing (brew install aria2)"
  # git and python3 come from the Command Line Tools, and `command -v` cannot
  # see whether they work: /usr/bin/git, /usr/bin/python3 and /usr/bin/clang are
  # ONE hardlinked xcode-select shim that macOS ships whether or not the tools
  # are installed. So that loop passed on a Mac whose developer directory is
  # missing or stale -- after a major upgrade, say -- and the build died forty
  # minutes later in ph_prepare, blaming Omarchy's branch for a toolchain that
  # was never there. They are RUN here, which is the only thing that answers.
  for c in zip shasum curl hdiutil; do
    command -v "$c" >/dev/null || die "missing '$c'"
  done
  for c in git python3; do
    command -v "$c" >/dev/null \
      || die "missing '$c' (did you run 'xcode-select --install'?)"
    "$c" --version >/dev/null 2>&1 \
      || die "'$c' is the xcode-select shim and does not work: the Command Line Tools are not installed, or the developer directory is stale. Run: xcode-select --install"
  done
  [[ -x $UTMCTL ]] || die "UTM is missing: brew install --cask utm"
  # Measured on a real build: the disk reaches 9.5 GB, the copy for sanitizing
  # another 6.5, and the zip 4. With APFS clones the peak is around 30.
  # $W, not $HOME. Every large artifact is written under $W, which EMPEZAR.md
  # documents as overridable precisely so the build can go on an external
  # volume -- and this measured the internal disk, so a 20 GB external drive
  # passed a gate reporting 500 GB and the build died forty minutes later as an
  # ENOSPC from qemu-img, or as expect reporting that Alpine never booted.
  # $W may not exist yet (ensure_dirs runs after this), so the nearest existing
  # ancestor is what gets measured.
  local spacedir="$W"
  while [ ! -d "$spacedir" ] && [ "$spacedir" != / ]; do spacedir=$(dirname "$spacedir"); done
  local free; free=$(df -g "$spacedir" | tail -1 | awk '{print $4}')
  (( free > 40 )) || die "~40 GB of free space are needed under $W (there are ${free} GB on $spacedir)"
  ok "qemu $(qemu-system-aarch64 --version | head -1 | awk '{print $4}'), UTM $(defaults read /Applications/UTM.app/Contents/Info.plist CFBundleShortVersionString), ${free} GB free on $spacedir"
}

# Any phase can be run on its own with --only/--from, so the directories cannot
# depend on deps having run.
ensure_dirs() { mkdir -p "$W"/{dl,vm,provision,scripts,logs,dist,shots}; }

# Compares an artifact against the reviewed pin in checksums/base-images.sha256.
# The vendor's own published checksum, which the download already checks, only
# proves the transfer: replace the file upstream and the published checksum is
# replaced with it. This compares against a value reviewed here and committed,
# so an upstream change stops the build instead of being absorbed in silence.
# Proposed by Fail-Safe in PR #6.
PINS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/checksums/base-images.sha256"
check_pin() {
  local file="$1" name="$2" want got
  # Three answers, not two. "compared and matched" is return 0; "could not
  # compare at all" is return 2 and the caller must not claim a check; and "the
  # pins file is here and does not list this artifact" is FATAL, because that
  # means something was downloaded that nobody reviewed.
  #
  # No pins file is the one tolerable case: README.md tells the reader they can
  # copy this single script to another Mac, and there is no checksums/
  # directory there.
  [[ -r $PINS ]] || { warn "no $PINS: base images left unpinned"; return 2; }
  want=$(awk -v n="$name" '$2 == n {print $1}' "$PINS")
  # This returned 0 -- "a check that cannot fail", in the words of the comment
  # forty lines below, which fixed the sibling hole and left this one. A fresh
  # Alpine point release resolves its name from the CDN index, is compared only
  # against the checksum that same server publishes, and then walked past this
  # line with a warning nobody was going to act on.
  [[ -n $want ]] || die "$name is not in checksums/base-images.sha256.
       Nothing has reviewed these bytes. Look at what changed upstream, then:
       scripts/update-base-image-pins.sh \"$W\""
  got=$(shasum -a 256 "$file" | awk '{print $1}')
  if [[ $want != "$got" ]]; then
    warn "$name does not match its reviewed pin"
    warn "  expected $want"
    warn "  got      $got"
    die  "upstream changed this artifact. Look at why, then: scripts/update-base-image-pins.sh \"$W\""
  fi
  info "$name matches its reviewed pin"
}

# ─────────────────────────────── phase: fetch ──────────────────────────────
ph_fetch() {
  phase "fetch · base images"
  local iso="$W/dl/alpine-virt-aarch64.iso"
  local tgz="$W/dl/alarm-rootfs.tgz"

  if [[ ! -s $iso ]]; then
    # Alpine REMOVES old point releases from the CDN when the next one lands,
    # so pinning 3.24.1 expires by itself. The latest aarch64 virt image on the
    # branch is resolved from the index, with ALPINE_ISO as the fallback.
    local base="https://dl-cdn.alpinelinux.org/alpine/$ALPINE_VER/releases/aarch64"
    local latest
    latest=$(curl -fsSL --max-time 30 "$base/" 2>/dev/null \
             | grep -oE 'alpine-virt-[0-9.]+-aarch64\.iso' | sort -V | tail -1)
    [[ -n $latest ]] || { warn "could not read Alpine's index; using $ALPINE_ISO"; latest="$ALPINE_ISO"; }
    info "Alpine $latest (live environment for the bootstrap)"
    aria2c -x8 -s8 -c --file-allocation=none -q -d "$W/dl" -o "$(basename "$iso").partial" \
      "$base/$latest" || die "could not download Alpine ($base/$latest)"
    # Verified against the published sha256 before being trusted: an
    # interrupted download leaves a non-empty file that would be reused
    # forever.
    local wsha gsha
    wsha=$(curl -fsSL --max-time 30 "$base/$latest.sha256" 2>/dev/null | awk '{print $1}')
    gsha=$(shasum -a 256 "$W/dl/$(basename "$iso").partial" | awk '{print $1}')
    if [[ -n $wsha && $wsha != "$gsha" ]]; then
      rm -f "$W/dl/$(basename "$iso").partial"
      die "the Alpine ISO does not match its published sha256"
    fi
    mv "$W/dl/$(basename "$iso").partial" "$iso"
    [[ -n $wsha ]] && info "sha256 verified" || warn "no published sha256: not verified"
  fi
  # When the ISO was already on disk from an earlier run, $latest was never
  # set, so this pinned against the hardcoded ALPINE_ISO name. If the cached
  # file was a different point release, that name is not in the pins file,
  # check_pin warned and RETURNED 0 -- a check that cannot fail, which is the
  # one thing this project keeps promising not to ship. The reviewed name comes
  # from the pins file itself.
  if [[ -z ${latest:-} && -r $PINS ]]; then
    latest=$(awk '$2 ~ /^alpine-virt-.*-aarch64\.iso$/ {print $2; exit}' "$PINS")
  fi
  if check_pin "$iso" "${latest:-$ALPINE_ISO}"; then
    ok "Alpine $(du -h "$iso" | cut -f1), checked against the local pin"
  else
    ok "Alpine $(du -h "$iso" | cut -f1), UNVERIFIED (see the warning above)"
  fi

  if [[ ! -s $tgz ]]; then
    info "Arch Linux ARM rootfs (~800 MB)"
    # To a .partial and moved on success, the way the Alpine download above
    # already does it. Written straight to the final name, an interrupted
    # transfer left a non-empty file that `[[ ! -s $tgz ]]` accepts as complete
    # for ever -- and offline, the pin then fails and check_pin blames upstream,
    # pointing at a script that would commit the truncated file's sha256 as a
    # reviewed pin.
    aria2c -x8 -s8 -c --file-allocation=none -q -d "$W/dl" -o "$(basename "$tgz").partial" \
      "$ALARM_URL" || die "could not download the ALARM rootfs"
    mv "$W/dl/$(basename "$tgz").partial" "$tgz"
  fi
  # The tarball is rebuilt every few weeks: verified against the published MD5
  local want got
  want=$(curl -fsSL --max-time 30 "$ALARM_URL.md5" | awk '{print $1}')
  got=$(md5 -q "$tgz")
  if [[ -z $want ]]; then
    # It used to announce "MD5 verified" even when the checksum curl failed.
    # And then it left the file unverified while a reviewed sha256 for it sat
    # in checksums/base-images.sha256, needing no network at all: the check
    # that could still run was skipped because a different one had failed.
    # This is the same hole the Alpine branch above was fixed for.
    warn "could not read $ALARM_URL.md5; falling back to the reviewed local pin"
    if check_pin "$tgz" "ArchLinuxARM-aarch64-latest.tar.gz"; then
      ok "rootfs ALARM $(du -h "$tgz" | cut -f1), checked against the local pin"
    else
      ok "rootfs ALARM $(du -h "$tgz" | cut -f1), UNVERIFIED (see the warning above)"
    fi
  elif [[ $want != "$got" ]]; then
    warn "MD5 mismatch (expected $want, got $got); downloading again"
    rm -f "$tgz"
    [[ ${FETCH_RETRY:-0} -ge 1 ]] && die "the ALARM rootfs still does not match after retrying"
    FETCH_RETRY=1 ph_fetch; return
  else
    if check_pin "$tgz" "ArchLinuxARM-aarch64-latest.tar.gz"; then
      ok "rootfs ALARM $(du -h "$tgz" | cut -f1), MD5 verified and pinned"
    else
      ok "rootfs ALARM $(du -h "$tgz" | cut -f1), MD5 verified but NOT pinned (see above)"
    fi
  fi
}

# ────────────────────────────── phase: prepare ─────────────────────────────
ph_prepare() {
  phase "prepare - package list"
  # quattro is a pre-release branch: when it gets merged or deleted, everything
  # downstream fails without saying why. It is checked first, falling back to
  # the repository's default branch with a warning.
  if ! git ls-remote --exit-code --heads https://github.com/basecamp/omarchy.git "$OMARCHY_REF" >/dev/null 2>&1; then
    local defref
    defref=$(git ls-remote --symref https://github.com/basecamp/omarchy.git HEAD 2>/dev/null \
             | sed -n 's#^ref: refs/heads/\([^\t ]*\).*#\1#p' | head -1)
    [[ -n $defref ]] || die "branch '$OMARCHY_REF' does not exist and Omarchy's default branch could not be read"
    warn "branch '$OMARCHY_REF' no longer exists in Omarchy; using '$defref'"
    warn "check the structure has not changed: this build assumes Omarchy 4"
    OMARCHY_REF="$defref"
    # Written down. OMARCHY_REF is in ANSWER_VARS but save_answers was never
    # called from here, so a later `--from build` -- which skips this phase --
    # reloaded the branch that no longer exists, regenerated config.env with
    # it, and stage3's `git clone --branch` failed after the rootfs, the
    # partitioning and a full -Syu. Only this line changes; the rest of
    # answers.env is left alone, for the reason ph_utm's rename records.
    if [ -f "$W/answers.env" ]; then
      sed -i '' "/^OMARCHY_REF=/d" "$W/answers.env" 2>/dev/null || true
      printf "OMARCHY_REF='%s'\n" "$(shq "$OMARCHY_REF")" >> "$W/answers.env"
    fi
  fi
  # The list is computed against Omarchy's LIVE branch, intersected with what
  # exists in Arch Linux ARM. Doing it here rather than from a fixed list keeps
  # the build from breaking when Omarchy changes its packages.
  local base=/tmp/om-base.$$ core=/tmp/alarm-core.$$ extra=/tmp/alarm-extra.$$
  curl -fsSL --max-time 60 \
    "https://raw.githubusercontent.com/basecamp/omarchy/$OMARCHY_REF/install/omarchy-base.packages" \
    -o "$base" || die "could not read Omarchy's package list"
  curl -fsSL --max-time 120 http://mirror.archlinuxarm.org/aarch64/core/core.db   -o "$core"  || die "the Arch Linux ARM mirror is not responding"
  curl -fsSL --max-time 180 http://mirror.archlinuxarm.org/aarch64/extra/extra.db -o "$extra" || die "the Arch Linux ARM mirror is not responding"

  local d=/tmp/alarmdb.$$; rm -rf "$d"; mkdir -p "$d"; ( cd "$d" && tar -xzf "$core"; tar -xzf "$extra" )
  ls -1 "$d" | sed -E 's/-[^-]+-[^-]+$//' | sort -u > /tmp/alarm-pkgs.$$

  # quickshell-git does not exist in ALARM; quickshell 0.3.x replaces it.
  # nvim and ttf-jetbrains-mono-nerd-basic are Omarchy's own names.
  python3 - "$base" /tmp/alarm-pkgs.$$ "$W/provision" <<'PYEOF'
import sys, pathlib
base, alarm_f, out = sys.argv[1], sys.argv[2], pathlib.Path(sys.argv[3])
alarm = set(open(alarm_f).read().split())
subs = {'quickshell-git':'quickshell','ttf-jetbrains-mono-nerd-basic':'ttf-jetbrains-mono-nerd','nvim':'neovim'}
pkgs = [l.strip() for l in open(base) if l.strip() and not l.startswith('#')]
infra = """mesa vulkan-swrast vulkan-icd-loader xorg-xwayland qt6-wayland qt5-wayland
pipewire pipewire-pulse pipewire-alsa pipewire-jack wireplumber xdg-user-dirs xdg-utils polkit
sddm uwsm hypridle hyprlock hyprpaper hyprshot swaybg wl-clipboard slurp satty
noto-fonts noto-fonts-cjk noto-fonts-emoji terminus-font woff2-font-awesome
go nodejs npm python openssh htop wget curl unzip zip rsync mesa-utils wayland-utils pacman-contrib
phodav davfs2
networkmanager btrfs-progs efibootmgr spice-vdagent qemu-guest-agent""".split()
heavy = set("""libreoffice-fresh kdenlive signal-desktop obs-studio moonlight-qt tesseract
tesseract-data-eng gpu-screen-recorder xournalpp evince system-config-printer cups cups-browsed
cups-filters cups-pdf docker docker-buildx docker-compose rust ruby clang llvm luarocks
mariadb-libs postgresql-libs python-poetry-core tree-sitter-cli usage fcitx5 fcitx5-gtk
fcitx5-qt bolt kernel-modules-hook ffmpegthumbnailer lazydocker firefox dotnet-runtime""".split())
# ufw is deliberately absent from that list. It used to be, which made it
# best-effort: if it failed to install nothing stopped, and the image shipped
# with no firewall while claiming to reproduce a system that ships one on. It
# is small, it is in Arch Linux ARM, and Omarchy lists it in
# omarchy-base.packages -- so a build that cannot install it should stop at
# minute ten rather than fail its own invariants at minute ninety.
core, ext, miss = [], [], []
for p in pkgs + infra:
    p = subs.get(p, p)
    if p not in alarm: miss.append(p); continue
    (ext if p in heavy else core).append(p)
def dd(xs):
    s=set(); o=[]
    for x in xs:
        if x not in s: s.add(x); o.append(x)
    return o
core, ext = dd(core), dd(ext)
(out/'packages-core.txt').write_text("# core\n"+"\n".join(core)+"\n")
(out/'packages-extra.txt').write_text("# extras best-effort\n"+"\n".join(ext)+"\n")
print(f"  core={len(core)}  extras={len(ext)}  no ARM equivalent={len(set(miss))}")
print("  not available:", " ".join(sorted(set(miss))))
PYEOF
  rm -rf "$d" "$base" "$core" "$extra" /tmp/alarm-pkgs.$$
  # Without this a write failure would go unnoticed and the build would die
  # late, far from the cause.
  [ -s "$W/provision/packages-core.txt" ] || die "the package lists could not be written"
  # The comment above says ufw is deliberately not "heavy" so that it lands in
  # core and a build that cannot install it stops early. That is a claim about
  # generated output, so check the output rather than trusting the claim: the
  # committed snapshot in provision/src had ufw in extras for months while the
  # comment said otherwise, which made the firewall best-effort in every run
  # that went through scripts/run-build.sh.
  grep -qx 'ufw' "$W/provision/packages-core.txt" \
    || die "ufw is not in the core list: the firewall would be best-effort (found in extras: $(grep -qx 'ufw' "$W/provision/packages-extra.txt" && echo yes || echo no))"
  ok "lists generated against branch '$OMARCHY_REF': $(grep -cvE '^#|^$' "$W/provision/packages-core.txt") in core, $(grep -cvE '^#|^$' "$W/provision/packages-extra.txt") extras"

  # Ten seconds here against forty minutes there. On 2026-09-04 a build got as
  # far as unpacking the rootfs, partitioning, installing a base system and
  # running a full -Syu before pacman said hyprland could not be installed at
  # all: Arch Linux ARM had aquamarine providing libaquamarine.so=14-64 while
  # hyprland and hyprtoolkit, in the same repository, were still built against
  # =13-64. Nothing this build does afterwards can work around that, so ask
  # before spending the forty minutes.
  local SATCHECK; SATCHECK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/check-alarm-satisfiable.py"
  if [ "${ALARM_SKIP_SAT:-}" = 1 ]; then
    warn "satisfiability pre-check skipped (ALARM_SKIP_SAT=1)"
  elif [ ! -r "$SATCHECK" ]; then
    # It was `-x`, and the line below runs it as `python3 "$SATCHECK"`, which
    # needs -r. It was also an if/elif with no else, so a missing file skipped
    # a ten-second gate before a forty-minute build without saying a word --
    # and README.md tells the reader they may copy this one script to another
    # Mac, where the file genuinely is not there. Every other check in this
    # function announces when it did not run; this one now does too.
    warn "$SATCHECK is not readable: the satisfiability pre-check did not run"
    warn "the build will start without knowing whether the core list resolves"
  else
    info "checking Arch Linux ARM can actually satisfy the core list..."
    # Four outcomes, not two. Treating every non-zero as fatal would refuse to
    # start over exactly the breakage stage2 knows how to compile around, and
    # treating the network-failure path as success would print a green line for
    # a check that never ran.
    local SATRC=0
    python3 "$SATCHECK" "$W/provision/packages-core.txt" || SATRC=$?
    case "$SATRC" in
      0) ;;
      1) warn "the aarch64 repository cannot install hyprland or hyprtoolkit right now"
         warn "stage2 will compile both from Arch's own recipes inside the guest"
         warn "to refuse that and stop instead: OMARCHY_ARM_NO_LOCAL_HYPR=1" ;;
      3) warn "the satisfiability check could not read the index: it did not pass, it did not run" ;;
      *) die "Arch Linux ARM cannot satisfy the core package list, in a shape this build does not know how to work around (see above)." ;;
    esac
    # NOTHING is passed down to the guest from here. prepare and stage2 are
    # about forty minutes apart against a mirror that can move underneath, so
    # the host only decides whether starting is worth the time; the guest
    # decides what to do from its own freshly synced database.
  fi
}

# ────────────────────────── payloads (written into $W) ─────────────────────
write_payloads() {
  # The provisioning files and the expect harnesses are materialised here so
  # this script is self-contained: one file reproduces the entire process.
mkdir -p "$W/provision"
cat > "$W/provision/stage1.sh" <<'__PAYLOAD_PROVISION_STAGE1_SH__'
#!/bin/sh
# Stage 1 - runs on the Alpine live system (busybox ash).
# Partitions the disk, unpacks the Arch Linux ARM rootfs and chroots into it.
set -eu
PROV=/media/prov
log()  { echo ""; echo "==> [stage1] $*"; }
warn() { echo "!!  [stage1] $*"; }

# A reliable exit marker: piping into tee masks the return code, so the
# script emits the token itself.
trap 'rc=$?; [ "$rc" -ne 0 ] && echo "TOK_BUILD_$rc"' EXIT

log "network"
ip link set eth0 up 2>/dev/null || true
udhcpc -i eth0 -q -n -t 15 >/dev/null 2>&1 || true
ip -4 addr show eth0 | grep -o 'inet [0-9.]*' || echo "  (no IPv4)"

# Name resolution, probed rather than assumed. This is issue #9, and the first
# answer to it -- adding `dns=10.0.2.3` to the QEMU command line -- was inert:
# 10.0.2.3 is already slirp's default, which QEMU itself proves by rejecting
# `host=10.0.2.3` with "DNS must be different from host". That option sets the
# address ADVERTISED to the guest; the upstream slirp forwards to comes from
# the host's own resolv.conf and cannot be chosen from the command line.
#
# On a dual-stack Mac that list starts with IPv6 nameservers, which a guest
# with no IPv6 route cannot reach: DHCP succeeds, `inet 10.0.2.15` comes up,
# and every lookup fails. Diagnosed by wouter1981.
#
# slirp NATs outbound UDP, so a resolver named here is reachable directly.
# OM_DNS4 carries the host's own IPv4 resolvers, computed per build.
[ -f "$PROV/config.env" ] && . "$PROV/config.env"
dns_works() { nslookup dl-cdn.alpinelinux.org >/dev/null 2>&1; }
if dns_works; then
  echo "  resolution works with what DHCP handed down"
else
  warn "name resolution failed with the DHCP resolver (issue #9); rewriting"
  : > /etc/resolv.conf
  for _ns in ${OM_DNS4:-} 1.1.1.1 8.8.8.8 9.9.9.9; do
    case "$_ns" in *[!0-9.]*|"") continue ;; esac
    echo "nameserver $_ns" >> /etc/resolv.conf
  done
  sed 's/^/    /' /etc/resolv.conf
  if dns_works; then
    echo "  resolution works now"
  else
    warn "still cannot resolve: this is not the IPv6-first case, look further"
  fi
fi

log "Alpine repositories and tools"
V=$(cut -d. -f1,2 < /etc/alpine-release)
cat > /etc/apk/repositories <<EOF
https://dl-cdn.alpinelinux.org/alpine/v$V/main
https://dl-cdn.alpinelinux.org/alpine/v$V/community
EOF
apk update >/dev/null
apk add --no-cache parted dosfstools btrfs-progs libarchive-tools e2fsprogs >/dev/null
echo "  ok: $(parted --version | head -1)"

log "loading filesystem modules from the live kernel"
for m in btrfs vfat fat nls_cp437 nls_iso8859-1 nls_utf8 crc32c-generic xxhash_generic; do
  modprobe "$m" 2>/dev/null || true
done
if grep -qw btrfs /proc/filesystems; then
  ROOTFS=btrfs
else
  warn "btrfs unavailable in the live kernel -> ext4 will be used for the root"
  ROOTFS=ext4
fi
grep -qw vfat /proc/filesystems || warn "vfat not listed in /proc/filesystems"
echo "  root: $ROOTFS   filesystems: $(tr '\n' ' ' < /proc/filesystems | tr -s ' ')"

log "partitioning $DISK (GPT: ESP 1GiB + root $ROOTFS)"
umount -R /mnt 2>/dev/null || true
wipefs -a "$DISK" >/dev/null 2>&1 || true
parted -s "$DISK" mklabel gpt
parted -s "$DISK" mkpart OMBOOT fat32 1MiB 1025MiB
parted -s "$DISK" set 1 esp on
parted -s "$DISK" mkpart OMROOT "$ROOTFS" 1025MiB 100%
sync; sleep 1
mkfs.vfat -F32 -n OMBOOT "${DISK}1" >/dev/null
if [ "$ROOTFS" = btrfs ]; then
  mkfs.btrfs -f -L OMROOT "${DISK}2" >/dev/null
else
  mkfs.ext4 -qF -L OMROOT "${DISK}2"
fi
sync
parted -s "$DISK" print

MOPT_ROOT=""
if [ "$ROOTFS" = btrfs ]; then
  log "btrfs subvolumes @ and @home"
  mount -t btrfs "${DISK}2" /mnt
  btrfs subvolume create /mnt/@     >/dev/null
  btrfs subvolume create /mnt/@home >/dev/null
  umount /mnt
  MOPT="rw,noatime,compress=zstd:3"
  mount -t btrfs -o "$MOPT,subvol=@" "${DISK}2" /mnt
  mkdir -p /mnt/home
  mount -t btrfs -o "$MOPT,subvol=@home" "${DISK}2" /mnt/home
  MOPT_ROOT="$MOPT,subvol=@"
else
  mount -t ext4 "${DISK}2" /mnt
  mkdir -p /mnt/home
  MOPT_ROOT="rw,noatime"
fi
df -h /mnt

log "unpacking the Arch Linux ARM rootfs (bsdtar -xpf, preserves xattr/ACL)"
# The ESP is mounted LATER: vfat cannot hold the symlinks /boot carries in the
# tarball. pacman repopulates the kernel in stage2 onto the mounted ESP.
bsdtar -xpf "$PROV/alarm-rootfs.tgz" -C /mnt
echo "  contents: $(ls /mnt | tr '\n' ' ')"
[ -d /mnt/etc ] && [ -d /mnt/usr ] || { warn "the unpacked rootfs is incomplete: /mnt/etc or /mnt/usr is missing"; exit 1; }

log "mounting the ESP at /boot"
rm -rf /mnt/boot
mkdir -p /mnt/boot
mount -t vfat "${DISK}1" /mnt/boot
df -h /mnt /mnt/boot

log "chroot mounts"
for d in proc sys dev run tmp; do mkdir -p "/mnt/$d"; done
mount -t proc  none /mnt/proc
mount -t sysfs none /mnt/sys
mount --rbind /dev /mnt/dev
mount --make-rslave /mnt/dev
mount -t tmpfs none /mnt/run
mount -t tmpfs -o size=4G none /mnt/tmp
mkdir -p /mnt/dev/pts && mount -t devpts none /mnt/dev/pts 2>/dev/null || true

log "DNS inside the chroot"
# For the CHROOT only. This file used to survive into the shipped image, so
# every copy went out carrying two hardcoded public resolvers that nobody chose
# and nothing removed. sanitize clears it now, and asserts that it did.
rm -f /mnt/etc/resolv.conf
{ echo "# Temporary, for the build chroot. Cleared before the image ships."
  for _ns in ${OM_DNS4:-} 1.1.1.1 8.8.8.8; do
    case "$_ns" in *[!0-9.]*|"") continue ;; esac
    echo "nameserver $_ns"
  done
} > /mnt/etc/resolv.conf

log "copying payload"
mkdir -p /mnt/root/prov
cp "$PROV/stage2.sh" "$PROV/stage3.sh" "$PROV/config.env" \
   "$PROV/packages-core.txt" "$PROV/packages-extra.txt" /mnt/root/prov/
# No silent `&&` anywhere in this table. Five of these lines used to be
# `[ -f x ] && cp x y`, which under `set -eu` is a skip that says nothing --
# and the comment that used to sit here recorded exactly what that costs:
# user.sh was added to the payload generator but not to the hand-maintained
# copy list, stage1 found no file, the guard swallowed it, and eighty-two
# minutes of build ended with an image missing the command. The five loud
# lines were added afterwards and the five quiet ones were left alone, so the
# same trap stayed open next to its own warning. One table, one rule.
#
# It is still a hand-maintained list: adding a payload means adding a line
# here AND in build-omarchy-arm.sh's cp list. The difference is that
# forgetting now prints a warning instead of nothing.
while IFS='|' read -r _src _dst; do
  [ -n "$_src" ] || continue
  if [ -f "$PROV/$_src" ]; then
    cp "$PROV/$_src" "/mnt/root/prov/$_dst"
  else
    echo "  !! $_src missing from the ISO: the image will ship without $_dst"
  fi
done <<'PAYLOADS'
extras.sh|omarchy-arm-extras
armsync.sh|10-arm-sync
clipbrd.sh|omarchy-arm-clipboard
vdagent.py|omarchy-arm-vdagent
share.sh|omarchy-arm-share
user.sh|omarchy-arm-user
gpu.sh|omarchy-arm-gpu
hyprcheck.sh|omarchy-arm-hypr-check
display.sh|omarchy-arm-display
hyprlocal.sh|omarchy-arm-hypr-local
PAYLOADS
cat > /mnt/root/prov/fsinfo.env <<EOF
ROOTFS=$ROOTFS
ROOT_MOUNT_OPTS=$MOPT_ROOT
EOF
chmod +x /mnt/root/prov/stage2.sh /mnt/root/prov/stage3.sh

log "entering chroot -> stage2"
set +e
chroot /mnt /bin/bash /root/prov/stage2.sh
rc=$?
set -e

log "unmounting"
sync
umount -R /mnt/tmp /mnt/run /mnt/dev /mnt/sys /mnt/proc 2>/dev/null || true
umount -R /mnt/boot 2>/dev/null || true
umount -R /mnt 2>/dev/null || umount -l /mnt
sync
echo "==> [stage1] finished rc=$rc"
echo "TOK_BUILD_$rc"
trap - EXIT
exit $rc
__PAYLOAD_PROVISION_STAGE1_SH__
chmod +x "$W/provision/stage1.sh"

mkdir -p "$W/provision"
cat > "$W/provision/stage2.sh" <<'__PAYLOAD_PROVISION_STAGE2_SH__'
#!/bin/bash
# Stage 2 - inside the Arch Linux ARM chroot, as root.
# Base system, kernel, UEFI boot, the Omarchy package stack and login.
set -euo pipefail
. /root/prov/config.env
. /root/prov/fsinfo.env
export LANG=C LC_ALL=C

log()  { echo ""; echo "==> [stage2] $*"; }
warn() { echo "!!  [stage2] $*"; }

trap 'warn "failed at line $LINENO"; exit 1' ERR

# ---------------------------------------------------------------- pacman
log "initialising the Arch Linux ARM keyring"
pacman-key --init
pacman-key --populate archlinuxarm

# An hour-long build cannot die because a mirror stalls for ten seconds. This
# actually happened: "failed retrieving file noto-fonts-...: Operation too
# slow. Less than 1 bytes/sec transferred the last 10 seconds" -> the bulk
# install fell over, the one-by-one retry left pipewire-jack out, and the stage
# aborted on its ERR trap with 40 minutes already spent.
#
# --disable-download-timeout removes that minimum-speed limit, which is what
# aborted. A second Server is added too: the ALARM mirrorlist ships only the
# geo-balancer, so if the node you land on is unwell there is nowhere to fall
# back to. An extra mirror is not a risk: pacman verifies every package
# signature against the archlinuxarm keyring.
if ! grep -q 'de.mirror.archlinuxarm.org' /etc/pacman.d/mirrorlist 2>/dev/null; then
  echo 'Server = http://de.mirror.archlinuxarm.org/$arch/$repo' >> /etc/pacman.d/mirrorlist
fi
# DisableDownloadTimeout goes in pacman.conf rather than as a loose flag, so
# EVERY invocation inherits it -- including the one makepkg -s makes internally
# to resolve build dependencies.
grep -q '^DisableDownloadTimeout' /etc/pacman.conf \
  || sed -i 's/^\[options\]/[options]\nDisableDownloadTimeout\nParallelDownloads = 5/' /etc/pacman.conf

# A retrying wrapper: mirrors fail in bursts, not steadily.
pac() {
  local try_n
  for try_n in 1 2 3; do
    if pacman -S --noconfirm --needed --disable-download-timeout "$@"; then return 0; fi
    warn "pacman failed (attempt $try_n/3); retrying in ${try_n}0 s"
    sleep "${try_n}0"
    pacman -Sy --noconfirm --disable-download-timeout >/dev/null 2>&1 || true
  done
  return 1
}

log "updating the system (the tarball is from August, the repos are current)"
pacman -Syu --noconfirm --needed --disable-download-timeout \
  || pacman -Syu --noconfirm --needed --disable-download-timeout

log "base system"
# linux-firmware is left out on purpose: ~800 MB of no use in a VM
pac base base-devel linux-aarch64 \
  sudo git vim networkmanager openssh which man-db man-pages less \
  btrfs-progs dosfstools e2fsprogs efibootmgr \
  rsync wget curl unzip zip

# ---------------------------------------------------------------- locale
log "timezone, locales, keyboard, hostname"
ln -sf "/usr/share/zoneinfo/$VM_TIMEZONE" /etc/localtime
sed -i "s/^#\(${VM_LOCALE} \)/\1/; s/^#\(${VM_LOCALE_EXTRA} \)/\1/" /etc/locale.gen
grep -q "^${VM_LOCALE} " /etc/locale.gen || echo "${VM_LOCALE} UTF-8" >> /etc/locale.gen
locale-gen
echo "LANG=$VM_LOCALE" > /etc/locale.conf
# Hyprland reads XKBLAYOUT from here (default/hypr/input.lua); KEYMAP only
# covers the text console.
printf 'KEYMAP=%s\nXKBLAYOUT=%s\n' "$VM_KEYMAP" "$VM_XKB" > /etc/vconsole.conf
echo "$VM_HOSTNAME" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   $VM_HOSTNAME.localdomain $VM_HOSTNAME
EOF
systemd-machine-id-setup || true

# ---------------------------------------------------------------- fstab
log "fstab"
if [ "$ROOTFS" = btrfs ]; then
cat > /etc/fstab <<EOF
LABEL=OMROOT  /      btrfs  rw,noatime,compress=zstd:3,subvol=@         0 0
LABEL=OMROOT  /home  btrfs  rw,noatime,compress=zstd:3,subvol=@home     0 0
LABEL=OMBOOT  /boot  vfat   rw,noatime,fmask=0137,dmask=0027,utf8=true  0 2
EOF
KERNEL_ROOTFLAGS="rootflags=subvol=@"
else
cat > /etc/fstab <<EOF
LABEL=OMROOT  /      ext4   rw,noatime                                  0 1
LABEL=OMBOOT  /boot  vfat   rw,noatime,fmask=0137,dmask=0027,utf8=true  0 2
EOF
KERNEL_ROOTFLAGS=""
fi
cat /etc/fstab

# ---------------------------------------------------------------- user
log "user $VM_USER"
userdel -r alarm 2>/dev/null || true
if ! id -u "$VM_USER" >/dev/null 2>&1; then
  useradd -m -G wheel,video,audio,input,storage,network,lp -s /bin/bash -c "$VM_FULLNAME" "$VM_USER"
fi
echo "$VM_USER:$VM_PASSWORD" | chpasswd
echo "root:$VM_PASSWORD"     | chpasswd
install -m 0440 /dev/stdin /etc/sudoers.d/10-wheel <<<'%wheel ALL=(ALL:ALL) ALL'
# passwordless only while the install runs; removed at the end
install -m 0440 /dev/stdin /etc/sudoers.d/99-install <<<"$VM_USER ALL=(ALL:ALL) NOPASSWD: ALL"

# ---------------------------------------------------------------- initramfs
log "mkinitcpio (virtio + btrfs modules)"
sed -i 's/^MODULES=.*/MODULES=(virtio virtio_pci virtio_blk virtio_scsi virtio_net virtio_gpu 9p 9pnet 9pnet_virtio btrfs ext4)/' /etc/mkinitcpio.conf
grep -q '^MODULES=' /etc/mkinitcpio.conf || echo 'MODULES=(virtio virtio_pci virtio_blk virtio_gpu 9p 9pnet_virtio btrfs)' >> /etc/mkinitcpio.conf
mkinitcpio -P
echo "  /boot:"; ls -la /boot

# ---------------------------------------------------------------- UEFI boot
log "systemd-boot on the ESP"
# --no-variables: we do not write NVRAM; UTM boots from the fallback path
# \EFI\BOOT\BOOTAA64.EFI, which bootctl installs anyway.
bootctl --esp-path=/boot --no-variables install

# The ESP is mounted empty AFTER the rootfs is unpacked, so /boot has no
# kernel. "pacman -S --needed" will not put it back when the installed version
# already matches the repository, so the package is reinstalled by force.
if [ ! -f /boot/Image ] && [ ! -f /boot/vmlinuz-linux-aarch64 ]; then
  echo "  /boot empty: reinstalling linux-aarch64 to repopulate it"
  pacman -S --noconfirm --disable-download-timeout linux-aarch64 || warn "could not reinstall the kernel"
  mkinitcpio -P || warn "mkinitcpio failed after reinstalling"
fi

KERNEL_IMG=""
for c in /boot/Image /boot/vmlinuz-linux-aarch64 /boot/Image.gz; do
  [ -f "$c" ] && { KERNEL_IMG="/$(basename "$c")"; break; }
done
[ -n "$KERNEL_IMG" ] || { warn "cannot find the kernel image in /boot"; ls -la /boot; exit 1; }

INITRD=""
for c in /boot/initramfs-linux-aarch64.img /boot/initramfs-linux.img; do
  [ -f "$c" ] && { INITRD="/$(basename "$c")"; break; }
done
[ -n "$INITRD" ] || { warn "cannot find the initramfs"; ls -la /boot; exit 1; }

mkdir -p /boot/loader/entries
cat > /boot/loader/loader.conf <<EOF
default  omarchy.conf
timeout  1
console-mode keep
editor   no
EOF
cat > /boot/loader/entries/omarchy.conf <<EOF
title    Arch Linux ARM — Omarchy
linux    $KERNEL_IMG
initrd   $INITRD
options  root=LABEL=OMROOT $KERNEL_ROOTFLAGS rw quiet loglevel=3
EOF
cat > /boot/loader/entries/omarchy-verbose.conf <<EOF
title    Arch Linux ARM — Omarchy (verbose)
linux    $KERNEL_IMG
initrd   $INITRD
options  root=LABEL=OMROOT $KERNEL_ROOTFLAGS rw
EOF
echo "  kernel=$KERNEL_IMG initrd=$INITRD"
echo "  ESP:"; find /boot/EFI /boot/loader -maxdepth 3 | sort

# ---------------------------------------------------------------- network
log "network: NetworkManager (the tarball's systemd-networkd is disabled)"
systemctl disable systemd-networkd.service systemd-networkd.socket 2>/dev/null || true
rm -f /etc/systemd/network/*.network 2>/dev/null || true
systemctl enable NetworkManager.service
# systemd-resolved is ENABLED, not disabled. It used to be disabled here,
# alongside networkd, which reads as one decision but is two: Omarchy turns
# resolved on (install/config/enable-services.sh) and ships drop-ins for it in
# /etc/systemd/resolved.conf.d/, so with it off those files did nothing.
# NetworkManager detects resolved and hands DNS to it; the stub file below is
# the pairing Arch documents for that.
systemctl enable systemd-resolved.service 2>/dev/null || true
# The /etc/resolv.conf stub symlink resolved expects is NOT created here. It
# points at /run/systemd/resolve/stub-resolv.conf, which does not exist inside
# this chroot, and everything after this line -- around 1,500 packages and the
# whole of stage3 -- still needs working DNS. It is created at the end of the
# stage, once nothing else has to resolve a name.
systemctl enable systemd-timesyncd.service 2>/dev/null || true

# ---------------------------------------------------------------- desktop
log "installing the desktop stack (Hyprland + Omarchy's tools)"
install_list() {
  local file="$1" label="$2" fatal="$3"
  mapfile -t PKGS < <(grep -vE '^\s*#|^\s*$' "$file")
  echo "  $label: ${#PKGS[@]} packages"
  if pac "${PKGS[@]}"; then return 0; fi
  warn "$label: batch install failed after 3 attempts; trying one at a time"
  local FAILED=()
  for p in "${PKGS[@]}"; do
    pacman -S --noconfirm --needed --disable-download-timeout "$p" >/dev/null 2>&1 && continue
    # A second pass over whatever failed: it is almost always the mirror, not
    # the package.
    sleep 3
    pacman -S --noconfirm --needed --disable-download-timeout "$p" >/dev/null 2>&1 || FAILED+=("$p")
  done
  if [ ${#FAILED[@]} -gt 0 ]; then
    warn "$label not installed: ${FAILED[*]}"
    printf '%s\n' "${FAILED[@]}" >> /root/failed-packages.txt
    [ "$fatal" = fatal ] && return 1
  fi
  return 0
}

# ─────────────── hyprland and hyprtoolkit, compiled here ───────────────────
#
# Arch Linux ARM's own repository can, from time to time, be unable to install
# its own desktop. On 2026-09-04 it rebuilt hyprtoolkit-0.5.4-5 at 06:14:39 UTC
# against the aquamarine it still had, then published aquamarine-0.15.0-2 at
# 06:45:49 UTC -- thirty-one minutes later. From that moment
# extra/hyprland-0.56.1-3 and extra/hyprtoolkit-0.5.4-5 both require
# libaquamarine.so=13-64 and the only aquamarine in the index provides
# libaquamarine.so=14-64. pacman refuses, and there is no archive of older
# aarch64 packages to fall back on.
#
# This block compiles those two from ARCH LINUX'S OWN RECIPES, pinned by tag and
# by sha256, changing one line in each (the release number, so pacman can tell
# our build from the distribution's). Arch already builds both against exactly
# this aquamarine on x86_64, so the recipes are proven; what happens here is
# compiling them for a processor hyprland already declares support for.
#
# EVERYTHING ABOUT IT IS CONDITIONAL. When the repository can resolve the core
# list, none of this runs and nothing needs editing for that to happen. The test
# is the resolution install_list is about to perform, asked of pacman itself.
#
# The order is not free: makepkg resolves `depends` BEFORE `makedepends`, and
# hyprland depends on hyprland-guiutils, which needs the broken hyprtoolkit. So
# hyprtoolkit is built and PUBLISHED first, or hyprland cannot even start.
#
# To refuse all of this and stop instead:  OMARCHY_ARM_NO_LOCAL_HYPR=1

HYPR_RECORD=/usr/local/share/omarchy-arm/built-from-source.txt
HYPR_WORK=/var/cache/omarchy-arm-build
HYPR_LOCALREPO=/var/cache/omarchy-arm-localrepo
HYPR_PACKAGER='omarchy-arm-utm build <https://github.com/ggalancs/omarchy-arm-utm>'

# Written on EVERY build, before any guard, and this matters: sanitize makes the
# file's absence fatal, so it must exist even when nothing is compiled.
#
# CAREFUL, the emptiness convention here is the OPPOSITE of
# build-failures.txt. That file is written empty when all is well and any
# content means failure. This one always carries a header, and no entries
# below it is the normal, healthy case. Do not mirror guest-check's `[ -s ]`
# idiom onto it or you write a check that is red for ever.
install -d -m 0755 /usr/local/share/omarchy-arm
cat > "$HYPR_RECORD" <<'RECHDR'
# Packages compiled during this build instead of installed from Arch Linux ARM.
#
# NO ENTRIES BELOW THE HEADER IS THE NORMAL CASE. This file is written on every
# build so that a missing file can never be mistaken for "nothing was compiled".
# Read it with `grep -vE '^#|^[[:space:]]*$'`; a bare `grep -v '^#'` counts the
# blank line and reports entries that are not there.
#
# name<TAB>version<TAB>recipe<TAB>tag<TAB>pkgbuild-sha256<TAB>source-sha256<TAB>built-utc<TAB>reason
RECHDR

log "checking whether Arch Linux ARM can install the core list"
mapfile -t HYPR_CORE < <(grep -vE '^\s*#|^\s*$' /root/prov/packages-core.txt)
# The resolution install_list is about to run, asked as a dry run. No downloads,
# and the sync database is fresh from the -Syu above. It cannot pass vacuously
# because it IS the resolver install_list uses.
# --noconfirm is not optional: without it a multi-provider dependency prompts on
# a serial console nobody is watching, and build.exp reports a stall 5400 s later.
HYPR_DRY=$(pacman -Sp --noconfirm --print-format '%r/%n' --needed "${HYPR_CORE[@]}" 2>&1) && HYPR_RC=0 || HYPR_RC=$?

if [ "$HYPR_RC" -eq 0 ]; then
  echo "  the repository resolves the core list; nothing to compile"
else
  # `unable to satisfy dependency '<dep>' required by <pkg>` is pacman's exact
  # wording (src/pacman/sync.c), and it prints every pair, not just the first.
  HYPR_PAIRS=$(printf '%s\n' "$HYPR_DRY" \
    | sed -n "s/.*unable to satisfy dependency '\([^']*\)' required by \(.*\)/\2 \1/p")
  if printf '%s\n' "$HYPR_DRY" | grep -q 'target not found'; then
    # A stale database or a sick mirror, NOT a resolution fault. install_list's
    # one-at-a-time retry already recovers from this; aborting here would turn a
    # condition the build survives today into a hard death.
    warn "pacman reports a target not found: treating it as a mirror problem and letting install_list retry"
  elif [ -z "$HYPR_PAIRS" ]; then
    warn "the core list does not resolve, and pacman named no unsatisfied dependency:"
    printf '%s\n' "$HYPR_DRY" | tail -20
    warn "guessing here would attach a true symptom to the wrong cause"
    exit 1
  else
    # pacman reports the WHOLE transitive closure, not just the root cause, and
    # the first version of this accepted only the two direct pairs -- so the
    # real thing looked like this:
    #
    #   hyprland          libaquamarine.so=13-64     <- the root
    #   hyprtoolkit       libaquamarine.so=13-64     <- the root
    #   hyprland-guiutils hyprtoolkit                <- a consequence
    #   hyprland-guiutils libhyprtoolkit.so=5-64     <- a consequence
    #   hyprland          hyprland-guiutils          <- a consequence
    #   hyprpaper         hyprtoolkit                <- a consequence
    #   hyprpaper         libhyprtoolkit.so=5-64     <- a consequence
    #
    # and five of those seven made it declare "a shape this build does not know
    # how to work around" about the exact breakage it was written for. Building
    # hyprtoolkit and publishing it resolves every one of the consequences.
    #
    # So the rule is the STACK, not two names: the package that cannot be
    # installed has to belong to it, and what it is missing has to be either the
    # aquamarine soname that started this or something inside that same stack --
    # which the local build is about to publish. Anything else is a different
    # problem and still stops the build here.
    #
    # This gate does not have to be exactly right, and must not pretend to be:
    # the assertion after the compile re-runs the same resolution and refuses to
    # go on if the local packages did not actually fix it.
    HYPR_FOREIGN=0
    while read -r p d; do
      case "$p" in hypr*) ;; *) HYPR_FOREIGN=1 ;; esac
      case "$d" in
        libaquamarine.so=*-64|libhypr*.so=*-64|hypr*) ;;
        *) HYPR_FOREIGN=1 ;;
      esac
    done <<< "$HYPR_PAIRS"
    if [ "$HYPR_FOREIGN" = 1 ]; then
      warn "the core list cannot be resolved, in a shape this build does not know how to work around:"
      printf '%s\n' "$HYPR_PAIRS" | sed 's/^/      /'
      exit 1
    fi
    if [ "${OMARCHY_ARM_NO_LOCAL_HYPR:-}" = 1 ]; then
      warn "hyprland and hyprtoolkit cannot be installed from the repository, and"
      warn "OMARCHY_ARM_NO_LOCAL_HYPR=1 refuses to compile them here. Stopping."
      exit 1
    fi

    log "compiling hyprtoolkit and hyprland from Arch's recipes"
    printf '%s\n' "$HYPR_PAIRS" | sed 's/^/      unmet: /'

    # ---- the pinned recipes. A moved tag stops the build; it does not get
    # ---- absorbed. The sha256 sums were fetched and verified by hand.
    HYPR_BASE=https://gitlab.archlinux.org/archlinux/packaging/packages
    HYPR_TK_TAG=0.5.4-5
    HYPR_TK_SHA=f621f85f44ff74db690175b6bca5f0b4437922e8bba11f0a2c243ba4ba880856
    HYPR_TK_SRC=2fb59789f231c1c4e9154ceffc1e7524c0cae154807c0d57e6166806255b570f
    HYPR_TK_VER=0.5.4-5.1
    HYPR_HL_TAG=0.56.2-2
    HYPR_HL_SHA=284b4e4fe5f2f2806accd92b3f39db45832bc1d61284da744456f8ad8f43cf36
    HYPR_HL_SRC=03ad3f5ef152ff44116ffd56fcf808486211ecabf4f0ba567108ee746ba5cd2e
    HYPR_HL_VER=0.56.2-0.1

    # ---- two gates, BEFORE any compilation, so a stale pin costs ten seconds
    # ---- rather than forty-five minutes and a message naming the wrong cause.
    # hyprtoolkit 0.5.4-5.1 sorts above extra's 0.5.4-5 and below a future -6.
    # hyprland 0.56.2-0.1 sorts above extra's 0.56.1-3 and below any 0.56.2-N,
    # so the distribution's own rebuild will replace ours the moment it lands.
    # WHICH of the two, decided by the index rather than by this file.
    #
    # On 2026-09-08 Arch Linux ARM published hyprtoolkit 0.5.4-6, rebuilt against
    # the aquamarine it actually ships, and hyprland stayed on the old soname. So
    # half the breakage repaired itself -- and the guard below stopped the build,
    # correctly, because our 0.5.4-5.1 no longer sorts above extra's version. The
    # comment on that guard had said all along what should happen next: "the
    # distribution's own rebuild will replace ours the moment it lands."
    #
    # Compiling only what is still unmet is that, made automatic. Nothing is
    # removed: the recipe, the pins and the whole local path stay exactly where
    # they are, for whichever package needs them next time.
    HYPR_LOCAL=""
    while read -r p d; do
      [ -n "$p" ] || continue
      case " $HYPR_LOCAL " in *" $p "*) ;; *) HYPR_LOCAL="$HYPR_LOCAL $p" ;; esac
    done <<< "$HYPR_PAIRS"
    HYPR_LOCAL="${HYPR_LOCAL# }"
    [ -n "$HYPR_LOCAL" ] || { warn "nothing is unmet, yet the local path was entered"; exit 1; }
    echo "  building locally: $HYPR_LOCAL"
    echo "  taking from the repository: $(for _q in hyprtoolkit hyprland; do
           case " $HYPR_LOCAL " in *" $_q "*) ;; *) printf '%s ' "$_q" ;; esac; done)"

    for _spec in "hyprtoolkit $HYPR_TK_VER" "hyprland $HYPR_HL_VER"; do
      case " $HYPR_LOCAL " in *" ${_spec%% *} "*) ;; *) continue ;; esac
      _p=${_spec%% *}; _v=${_spec#* }
      # `|| _e=""` is what makes the next line reachable. Under `set -e` plus
      # pipefail a pacman that cannot find the package takes the whole stage
      # down on THIS line, so the guard below -- and its specific message --
      # could never run: the operator got "stage2 failed at line 326" instead
      # of being told the index does not carry the package.
      _e=$(pacman -Si "extra/$_p" 2>/dev/null | awk '/^Version/{print $3; exit}') || _e=""
      [ -n "$_e" ] || { warn "extra/$_p is not in the index at all; refusing to guess"; exit 1; }
      if [ "$(vercmp "$_v" "$_e")" -le 0 ]; then
        warn "extra/$_p is now $_e, which is not below the pinned $_v."
        warn "The pinned recipe in stage2 is stale: bump the tag, or drop this workaround."
        exit 1
      fi
      echo "  $_p: ours $_v sorts above extra's $_e"
    done

    # ---- workspace. Not /tmp (a 4 GB tmpfs out of the same 8 GB of RAM, and
    # ---- stage3 already records a shared /tmp tree filling and killing an
    # ---- unrelated build) and not $HOME (a source path carrying the builder's
    # ---- username can survive into .rodata even after stripping).
    rm -rf "$HYPR_WORK" "$HYPR_LOCALREPO"
    install -d -m 0755 -o "$VM_USER" -g "$VM_USER" "$HYPR_WORK" "$HYPR_LOCALREPO"

    # ---- cap the compiler. hyprland's `make release` passes an explicit -j
    # ---- `nproc` that beats MAKEFLAGS, so the cap has to be nproc itself.
    # ---- Eight concurrent C++26 translation units against 8 GB with no swap
    # ---- is the shape of an out-of-memory kill.
    HYPR_J=${OMARCHY_ARM_HYPR_JOBS:-$(n=$(nproc 2>/dev/null || echo 4); [ "$n" -lt 4 ] && echo "$n" || echo 4)}
    HYPR_SHIM="$HYPR_WORK/shim"
    install -d -m 0755 -o "$VM_USER" -g "$VM_USER" "$HYPR_SHIM"
    printf '#!/bin/sh\necho %s\n' "$HYPR_J" > "$HYPR_SHIM/nproc"
    chmod 0755 "$HYPR_SHIM/nproc"
    echo "  building with $HYPR_J parallel jobs"

    hypr_publish() {
      repo-add --quiet "$HYPR_LOCALREPO/omarchy-arm-local.db.tar.gz" "$HYPR_LOCALREPO"/*.pkg.tar.* >/dev/null 2>&1 || true
      if ! grep -q '^\[omarchy-arm-local\]' /etc/pacman.conf; then
        # AHEAD of [core]: resolvedep() walks the configured databases in order
        # and takes the first name match, which is what makes pacman choose ours
        # over the repository's broken one.
        awk '/^\[core\]/ && !done {
               print "[omarchy-arm-local]";
               print "SigLevel = Optional TrustAll";
               print "Server = file:///var/cache/omarchy-arm-localrepo";
               print ""; done=1 } { print }' /etc/pacman.conf > /etc/pacman.conf.new
        mv /etc/pacman.conf.new /etc/pacman.conf
        grep -q '^\[omarchy-arm-local\]' /etc/pacman.conf \
          || { warn "could not add the local repository to pacman.conf"; exit 1; }
      fi
      pacman -Sy --noconfirm >/dev/null 2>&1 || true
    }

    hypr_build() {   # hypr_build <pkg> <tag> <pkgbuild-sha256> <sed-expr> <new-version> [extra makepkg args]
      local pkg="$1" tag="$2" sha="$3" sedexpr="$4" newver="$5" extra="${6:-}"
      local dir="$HYPR_WORK/$pkg" got rc=0 t=0 bg
      install -d -m 0755 -o "$VM_USER" -g "$VM_USER" "$dir"
      curl -fsSL --max-time 120 "$HYPR_BASE/$pkg/-/raw/$tag/PKGBUILD" -o "$dir/PKGBUILD" \
        || { warn "could not fetch Arch's recipe for $pkg at tag $tag"; exit 1; }
      got=$(sha256sum "$dir/PKGBUILD" | awk '{print $1}')
      if [ "$got" != "$sha" ]; then
        warn "Arch's recipe for $pkg at tag $tag is not the one this build was written against"
        warn "  expected $sha"
        warn "  got      $got"
        exit 1
      fi
      # One line changed, and the change is verified: a sed that matched nothing
      # is how a package ships carrying the wrong version.
      sed -i "$sedexpr" "$dir/PKGBUILD"
      grep -q "^pkgrel=${newver#*-}$" "$dir/PKGBUILD" \
        || { warn "$pkg: the pkgrel edit did not take"; exit 1; }
      chown -R "$VM_USER:$VM_USER" "$dir"

      echo "  $pkg $newver: compiling (this is the slow part)"
      su - "$VM_USER" -c "cd '$dir' && PATH=\"$HYPR_SHIM:\$PATH\" PACKAGER='$HYPR_PACKAGER' PKGDEST='$HYPR_LOCALREPO' CMAKE_BUILD_PARALLEL_LEVEL=$HYPR_J MAKEFLAGS=-j$HYPR_J timeout 5400 makepkg -s --noconfirm --noprogressbar --nocheck $extra" >"$dir/build.log" 2>&1 &
      bg=$!
      # A silent build and a stalled one look the same from outside. One line
      # a minute makes a hung compile visible AND re-arms build.exp's clock --
      # the second half only became true on 2026-09-05: expect's timeout is a
      # budget for the whole command, not an inactivity timer, so until that
      # harness grew a catch-all with exp_continue this heartbeat bought
      # nothing at all, whatever this comment used to claim.
      while kill -0 "$bg" 2>/dev/null; do
        sleep 60; t=$((t+60))
        echo "    [$pkg] ${t}s  free=$(awk '/^MemAvailable/{print $2}' /proc/meminfo)kB  $(tail -1 "$dir/build.log" 2>/dev/null | cut -c1-80)"
      done
      wait "$bg" || rc=$?
      if [ "$rc" -ne 0 ]; then
        warn "$pkg failed to build (makepkg rc=$rc); last 20 lines:"
        tail -20 "$dir/build.log" | sed 's/^/      /'
        # Retry ONLY what a retry can fix: 6 is a source download or checksum,
        # 8 is a dependency install, both usually a mirror. 4/5/12 are the build
        # itself and 124 is the timeout -- retrying those costs another
        # forty-five minutes and fails identically.
        case "$rc" in
          6|8) warn "$pkg: retrying once (that code is transient)"
               # 1800, not 5400, and in the background with the same heartbeat
               # as the first attempt. The retry used to run in the foreground
               # with both streams redirected: nothing reached the console
               # while it ran, which is precisely what build.exp kills after
               # 5400 s of silence. A retry that burned its own 5400 s cap
               # therefore lost the race with the harness, and the operator got
               # "THE BUILD STALLED" instead of the makepkg exit code that says
               # what actually happened. rc=6 is a mirror that will not serve
               # the sources; half an hour is already generous for that.
               su - "$VM_USER" -c "cd '$dir' && PATH=\"$HYPR_SHIM:\$PATH\" PACKAGER='$HYPR_PACKAGER' PKGDEST='$HYPR_LOCALREPO' CMAKE_BUILD_PARALLEL_LEVEL=$HYPR_J MAKEFLAGS=-j$HYPR_J timeout 1800 makepkg -s --noconfirm --noprogressbar --nocheck $extra" >>"$dir/build.log" 2>&1 &
               bg=$!; t=0
               while kill -0 "$bg" 2>/dev/null; do
                 sleep 60; t=$((t+60))
                 echo "    [$pkg retry] ${t}s  $(tail -1 "$dir/build.log" 2>/dev/null | cut -c1-80)"
               done
               wait "$bg" || { warn "$pkg failed again"; exit 1; } ;;
          *)   exit 1 ;;
        esac
      fi
      echo "  $pkg: built"
    }

    # ---- what Arch's recipe does not declare, and this chroot therefore does
    # ---- not have.
    #
    # hyprtoolkit's PKGBUILD at tag 0.5.4-5 carries `makedepends=(cmake)` and
    # nothing else, while its CMakeLists.txt line 23 is
    # `find_package(hyprwayland-scanner 0.4.0 REQUIRED)`. makepkg -s installs
    # only what the recipe declares, so in a clean chroot cmake failed at
    # configure time -- sixty seconds in, rc=4, with a message about an SDK.
    # On Arch's own builders the tool is present for other reasons; here it is
    # not. Arch Linux ARM publishes 0.4.6-1, which satisfies the constraint.
    #
    # hyprland's recipe DOES declare it, in depends, so this is only about
    # hyprtoolkit. Installed --asdeps so the orphan sweep can take it back.
    HYPR_UNDECLARED=(hyprwayland-scanner)
    pacman -S --needed --noconfirm --asdeps "${HYPR_UNDECLARED[@]}" >/dev/null 2>&1 \
      || { warn "could not install what Arch's recipe leaves undeclared: ${HYPR_UNDECLARED[*]}"; exit 1; }
    for _t in "${HYPR_UNDECLARED[@]}"; do
      pacman -Q "$_t" >/dev/null 2>&1 \
        || { warn "$_t is still not installed after pacman reported success"; exit 1; }
    done
    echo "  installed what the recipe omits: ${HYPR_UNDECLARED[*]} ($(pacman -Q hyprwayland-scanner | awk '{print $2}'))"

    # THE ORDER. hyprtoolkit first and published immediately, because makepkg
    # resolves hyprland's `depends` (which include hyprland-guiutils, which needs
    # hyprtoolkit) before it ever looks at makedepends.
    case " $HYPR_LOCAL " in *" hyprtoolkit "*)
      hypr_build hyprtoolkit "$HYPR_TK_TAG" "$HYPR_TK_SHA" 's/^pkgrel=5$/pkgrel=5.1/' "$HYPR_TK_VER" --ignorearch
      hypr_publish ;;
    *) echo "  hyprtoolkit: taking extra's $(pacman -Si extra/hyprtoolkit 2>/dev/null | awk '/^Version/{print $3; exit}'), which is no longer unmet" ;;
    esac
    case " $HYPR_LOCAL " in *" hyprland "*)
      hypr_build hyprland    "$HYPR_HL_TAG" "$HYPR_HL_SHA" 's/^pkgrel=2$/pkgrel=0.1/' "$HYPR_HL_VER"
      hypr_publish ;;
    *) echo "  hyprland: taking extra's $(pacman -Si extra/hyprland 2>/dev/null | awk '/^Version/{print $3; exit}'), which is no longer unmet" ;;
    esac

    # ---- the assertions that must hold before install_list is allowed to run
    HYPR_DRY2=$(pacman -Sp --noconfirm --print-format '%r/%n' --needed "${HYPR_CORE[@]}" 2>&1) && HYPR_RC2=0 || HYPR_RC2=$?
    [ "$HYPR_RC2" -eq 0 ] || { warn "the core list still does not resolve after the local build:"; printf '%s\n' "$HYPR_DRY2" | tail -20; exit 1; }
    # Only the ones we actually built. Taking hyprtoolkit from `extra` is now the
    # CORRECT outcome -- 0.5.4-6 is rebuilt against the aquamarine that ships --
    # and a blanket refusal of `extra/hyprtoolkit` would reject the repair.
    for _p in $HYPR_LOCAL; do
      if printf '%s\n' "$HYPR_DRY2" | grep -qE "^(extra|core)/$_p\$"; then
        warn "pacman still intends to install the repository's broken $_p:"
        printf '%s\n' "$HYPR_DRY2" | grep -E "/$_p\$" | sed 's/^/      /'
        exit 1
      fi
      printf '%s\n' "$HYPR_DRY2" | grep -q "^omarchy-arm-local/$_p\$" \
        || { warn "pacman does not intend to take $_p from the local repository"; exit 1; }
    done
    echo "  pacman will take$(for _p in $HYPR_LOCAL; do printf ' %s' "$_p"; done) from the local build"

    HYPR_WHEN=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    # The reason, read off the index at build time rather than frozen in a
    # string: it named both packages, and one of them has since been repaired.
    HYPR_WHY="unmet at build time: $(printf '%s\n' "$HYPR_PAIRS" | tr '\n' ';' | sed 's/;$//')"
    for _spec in "hyprtoolkit $HYPR_TK_VER $HYPR_TK_TAG $HYPR_TK_SHA $HYPR_TK_SRC" \
                 "hyprland $HYPR_HL_VER $HYPR_HL_TAG $HYPR_HL_SHA $HYPR_HL_SRC"; do
      set -- $_spec
      # Recorded only if it was built here. A package taken from the repository
      # has no local file to look for, and demanding one would fail the build
      # over the very thing that got fixed upstream.
      case " $HYPR_LOCAL " in *" $1 "*) ;; *) continue ;; esac
      # Each built file must actually be where PKGDEST was told to put it: this
      # is the loud detector for an environment variable lost across `su -`.
      ls "$HYPR_LOCALREPO/$1-"*.pkg.tar.* >/dev/null 2>&1 \
        || { warn "$1: nothing landed in the local repository (PKGDEST was lost?)"; exit 1; }
      bsdtar -xOqf "$(ls "$HYPR_LOCALREPO/$1-"*.pkg.tar.* | head -1)" .PKGINFO 2>/dev/null \
        | grep -q "^packager = $HYPR_PACKAGER" \
        || { warn "$1: the built package does not carry our packager marker"; exit 1; }
      printf '%s\t%s\t%s/%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$1" "$2" "$HYPR_BASE" "$1" "$3" "$4" "$5" "$HYPR_WHEN" "$HYPR_WHY" >> "$HYPR_RECORD"
    done
    echo "  recorded in $HYPR_RECORD"
  fi
fi
install_list /root/prov/packages-core.txt  "core" fatal

# The install reasons, repaired. libalpm returns from its `--needed` branch
# BEFORE the line that marks a package explicit, so anything makepkg pulled in
# with --asdeps stays a dependency even though the core list asks for it by
# name. Left alone, a later orphan sweep can propose removing packages the
# image needs.
if [ -s "$HYPR_RECORD" ] && grep -qvE '^#|^[[:space:]]*$' "$HYPR_RECORD"; then
  log "repairing install reasons after the local build"
  HYPR_EXPL=()
  for _p in "${HYPR_CORE[@]}"; do pacman -Q "$_p" >/dev/null 2>&1 && HYPR_EXPL+=("$_p"); done
  [ ${#HYPR_EXPL[@]} -gt 0 ] && pacman -D --asexplicit "${HYPR_EXPL[@]}" >/dev/null 2>&1 || true
  echo "  ${#HYPR_EXPL[@]} core packages marked explicit"
fi
set +e
install_list /root/prov/packages-extra.txt "extras" soft
set -e

log "system services"
systemctl enable sddm.service 2>/dev/null || warn "sddm not available"
# UTM integration: utmctl ip-address/exec/file need the guest agent
systemctl enable qemu-guest-agent.service 2>/dev/null || true
# The Arch Linux ARM rootfs ships with sshd started, and this stage installs
# openssh and gives the user and root the same trivial password. A personal VM
# (without the sanitize phase, which held the only disable) was left listening
# with omarchy/omarchy. It is off by default; if you want it:
#   sudo systemctl enable --now sshd
systemctl disable sshd.service 2>/dev/null || true
systemctl disable sshd.socket  2>/dev/null || true
# The SPICE clipboard has THREE pieces, not two:
#   SPICE client (UTM) <-virtio port-> spice-vdagentd <-unix socket-> agent
# The daemon is the one that talks to the host; the session agent only talks to
# the daemon. That is why spice-vdagentd has to stay alive even though its own
# stock agent (X11) is useless under Hyprland: what gets replaced is the
# agent, not the daemon.
#
# -X is required: the "active seat0 session" check (vdagentd.c:746,
# systemd-login.c:272) fails with Hyprland launched by SDDM, and the daemon
# then discards clipboard traffic silently, without logging anything.
#
# It is passed through the environment variable rather than by overriding
# ExecStart: Arch's own unit already reads /etc/conf.d/spice-vdagentd and
# appends $SPICE_VDAGENTD_EXTRA_ARGS, which is the extension point it provides.
# That way any change Arch makes to the unit keeps working.
#
# And CAREFUL about what is NOT set here: there used to be a `-f`, which is
# NOT "foreground" -- that is `-x` -- but `--fake-uinput`: it treats
# /dev/uinput as fake and skips the ioctls that configure the device. With it,
# the daemon never created the virtual absolute pointer and then failed with
# "write /dev/uinput: Invalid argument" on every boot. The mouse stopped
# behaving the way it used to.
rm -rf /etc/systemd/system/spice-vdagentd.service.d
printf 'SPICE_VDAGENTD_EXTRA_ARGS=-X\n' > /etc/conf.d/spice-vdagentd
systemctl enable spice-vdagentd.service 2>/dev/null || true
systemctl enable spice-vdagentd.socket 2>/dev/null || true
echo "  spice-vdagentd with -X (required under Hyprland)"

# NO udev rule is installed for /dev/virtio-ports/com.redhat.spice.0.
# There used to be one, and it was wrong twice over: omarchy-arm-vdagent never
# opens that port -- it speaks over the unix socket
# /run/spice-vdagentd/spice-vdagent-sock, as stage3 itself explains -- and the
# port is opened exclusively by the daemon. Handing the seat user an ACL with
# TAG+="uaccess" only made it possible for something to take it away from the
# daemon and leave it without a channel ("Device or resource busy"), which is
# exactly the first dead end this problem led to.
# MODE="0660" did nothing either: without GROUP= the group stays root.

# UTM's shared folder has TWO modes and the user picks one:
#   VirtFS -> a 9p device with mount_tag "share"
#   SPICE WebDAV -> the org.spice-space.webdav.0 virtio port, served by
#     spice-webdavd (phodav package) at http://localhost:9843/
# Both are prepared: each only activates if its device exists.
# Reported, not asserted. The enable is tolerated because the unit only exists
# when phodav is installed -- but the line under it used to claim success
# either way, which made it a statement that could not be wrong. The image can
# legitimately ship without SPICE WebDAV; what it must not do is say it has it.
if systemctl enable spice-webdavd.service 2>/dev/null; then
  echo "  spice-webdavd enabled (UTM SPICE WebDAV mode)"
else
  echo "  !! spice-webdavd not enabled: the phodav package is not installed,"
  echo "     so the SPICE WebDAV route to the shared folder will not work"
fi

# UTM's shared folder. The bundle declares DirectoryShareMode=VirtFS, but that
# only exposes the device: the guest has to mount it. The tag is
# "share" (UTM, Configuration/UTMQemuConfiguration+Arguments.swift:1234).
# nofail so a boot with no folder configured does not drop to emergency, and
# x-systemd.automount so we do not pay for the mount when it is unused.
mkdir -p /mnt/share
# A notice in /mnt, NOT inside /mnt/share. Putting it under the automount
# point was tried and it is NOT visible: with autofs active and nothing behind
# it,
# `ls /mnt/share` returns "No such file or directory" and never reaches the
# real directory underneath.
cat > /mnt/README-no-shared-folder.txt <<'NOTICE'
If you can see this file, NO shared folder is mounted here.

That is not a fault in the image: UTM is not offering one, or it is offering it
in a mode other than the automatic mount in /etc/fstab expects (VirtFS).

  1. Power the VM off: Sharing changes take effect when it starts.
     (The path showing in light grey in UTM is NORMAL, whether the VM is
     running or stopped. It does not mean the setting is disabled.)
  2. UTM -> VM Settings -> Sharing -> pick a folder on the host.
     Select it again even if the name is already showing: the permission
     macOS grants UTM is tied to each VM and is NOT inherited when you
     import another one.
  3. Start the VM.
  4. VirtFS mounts on its own. With SPICE WebDAV, run:

       omarchy-arm-share

  If /mnt/share mounts but every access is "Permission denied", the host
  ownership does not match this account: 9p passes the Mac's uid (usually 501)
  straight through and yours is 1000. Run `omarchy-arm-share` and it claims the
  mount for you; the fix is stored on the host side and survives reboots.

     To see what is going on:

       omarchy-arm-share --status
NOTICE
# The fstab entry only covers VirtFS, and the user may have picked SPICE
# WebDAV. Rather than fixing a mode, omarchy-arm-share is installed and works
# out which one is active. The fstab entry stays anyway, with nofail: if the 9p
# device exists, it mounts on its own at boot.
if ! grep -q '^share ' /etc/fstab; then
  cat >> /etc/fstab <<'FSTAB'

# UTM shared folder in VirtFS mode. If you picked SPICE WebDAV, this line does
# nothing (nofail) and omarchy-arm-share mounts it instead.
share  /mnt/share  9p  trans=virtio,version=9p2000.L,rw,nofail,x-systemd.automount,_netdev,msize=512000  0  0
FSTAB
fi
echo "  /mnt/share prepared (VirtFS through fstab, WebDAV with omarchy-arm-share)"
systemctl enable bluetooth.service 2>/dev/null || true

# ---------------------------------------------------------------- docker
# The user is NOT added to the docker group, and that is the whole point of
# this block. It used to be, and it was wrong: Omarchy 4 refuses to do it and
# says why in install/config/docker.sh --
#
#   "The Docker daemon runs as root and its socket is root-owned, so membership
#    in the docker group is equivalent to passwordless root: any process in it
#    can `docker run -v /:/host` and rewrite the host as root. We therefore do
#    NOT add the install user to the docker group by default."
#
# Every image published before 2026-09-04 shipped that membership, so the
# account handed to strangers had root without a password. Removing it here
# fixes future builds; fixes/20-seguridad-y-servicios.sh fixes the images that
# are already out there.
#
# Anyone who wants the convenience back opts in, behind a warning, with
# `omarchy-setup-security-sudoless-docker` (Setup > Security > Sudoless Docker).
#
# docker.socket, not docker.service: socket activation is what upstream enables
# (install/config/enable-services.sh), and it does not hold up boot.
systemctl disable docker.service 2>/dev/null || true
systemctl enable docker.socket 2>/dev/null || true
echo "  docker: socket activation, and the user is NOT in the docker group"

# ------------------------------------------------- the rest of enable-services
# install/config/enable-services.sh, minus what a VM cannot have. These were
# simply missing: without power-profiles-daemon the Omarchy power menu has
# nobody to talk to, and without cups/avahi there is no printing or discovery.
# Each one is best-effort: a name that is not installed is a no-op, not a
# failure.
for _svc in cups.service avahi-daemon.service power-profiles-daemon.service \
            linux-modules-cleanup.service; do
  systemctl enable "$_svc" 2>/dev/null && echo "  enabled $_svc" || echo "  (absent) $_svc"
done

# ---------------------------------------------------------------- firewall
# install/config/firewall.sh: allow nothing in, everything out, plus the two
# LocalSend ports. The image used to ship with no firewall at all while the
# distribution it reproduces ships one turned on. ufw allows loopback by
# default, so the SPICE WebDAV share on localhost:9843 is unaffected.
if command -v ufw >/dev/null 2>&1; then
  # No --force here. It is documented for enable/reset/delete, not for
  # `default`, and with `|| true` after it a rejected flag would leave the
  # policy unset without a word. install/config/firewall.sh calls it plainly,
  # so this does too. The policy is verified in sanitize rather than assumed.
  ufw default deny incoming  >/dev/null 2>&1 || warn "could not set the incoming policy"
  ufw default allow outgoing >/dev/null 2>&1 || warn "could not set the outgoing policy"
  ufw allow 53317/udp >/dev/null 2>&1 || true
  ufw allow 53317/tcp >/dev/null 2>&1 || true
  # Configured to come up on the installed system rather than mutating the
  # firewall of the environment this chroot is running in.
  sed -i 's/^ENABLED=.*/ENABLED=yes/' /etc/ufw/ufw.conf 2>/dev/null || true
  systemctl enable ufw 2>/dev/null || true
  echo "  ufw: deny incoming, allow outgoing, LocalSend 53317, enabled at boot"
else
  warn "ufw is not installed: the image will ship without a firewall"
fi

# ---------------------------------------------------------------- dotfiles
log "stage 3: Omarchy dotfiles as $VM_USER"
chmod +x /root/prov/stage3.sh
install -d -o "$VM_USER" -g "$VM_USER" "/home/$VM_USER"
# stage3 runs as a normal user and /root is 0750: any test of its own against
# /root/prov comes back false without erroring. It gets a readable copy in its
# own home.
PROVDIR="/home/$VM_USER/.omarchy-arm-prov"
mkdir -p "$PROVDIR"
for f in omarchy-arm-extras 10-arm-sync omarchy-arm-clipboard omarchy-arm-vdagent omarchy-arm-share; do
  [ -f "/root/prov/$f" ] && install -m 0644 "/root/prov/$f" "$PROVDIR/$f"
done
cp /root/prov/stage3.sh /root/prov/config.env "/home/$VM_USER/"
chown -R "$VM_USER:$VM_USER" "$PROVDIR"
chown "$VM_USER:$VM_USER" "/home/$VM_USER/stage3.sh" "/home/$VM_USER/config.env"
echo "  available to stage3: $(ls "$PROVDIR" | tr '\n' ' ')"
# stage3's outcome has to reach the host: it used to degrade to a warning and
# stage2 emitted its success token anyway, so a stage3 that failed outright
# produced a disk without a single Omarchy dotfile, declared OK.
# CAREFUL: with `set -e` + an ERR trap, writing `su ...; RC=$?` does NOT work:
# if su returns non-zero the trap fires and the stage dies BEFORE the
# assignment, so the TOK_STAGE3_<rc> token was only emitted in the zero case
# and the host never got to see stage3's specific failure. With `|| RC=$?` the
# command is
# in a tested context and set -e does not step in.
STAGE3_RC=0
su - "$VM_USER" -c "bash ~/stage3.sh" || STAGE3_RC=$?
[ $STAGE3_RC -eq 0 ] || warn "stage3 finished with errors (rc=$STAGE3_RC)"
echo "TOK_STAGE3_$STAGE3_RC"
rm -f "/home/$VM_USER/stage3.sh" "/home/$VM_USER/config.env"
rm -rf "$PROVDIR"

# ---------------------------------------------------------------- login SDDM
log "SDDM: Omarchy session with autologin"
OM="/home/$VM_USER/.local/share/omarchy"
mkdir -p /usr/local/share/wayland-sessions /etc/sddm.conf.d /usr/share/sddm
if [ -f "$OM/default/wayland-sessions/omarchy.desktop" ]; then
  cp "$OM/default/wayland-sessions/omarchy.desktop" /usr/local/share/wayland-sessions/omarchy.desktop
  SESSION=omarchy
else
  SESSION=hyprland-uwsm
fi
[ -f "$OM/default/sddm/hyprland.conf" ] && cp "$OM/default/sddm/hyprland.conf" /usr/share/sddm/hyprland.conf
cat > /etc/sddm.conf.d/10-wayland.conf <<EOF
[General]
DisplayServer=wayland
EOF
cat > /etc/sddm.conf.d/autologin.conf <<EOF
[Autologin]
User=$VM_USER
Session=$SESSION
EOF
# Switch the autologin without editing files by hand. Without this, anyone who
# creates a second account keeps logging in as the first: the Omarchy SDDM
# theme paints the last user, not a list to pick from.
if [ -f /root/prov/omarchy-arm-user ]; then
  install -Dm755 /root/prov/omarchy-arm-user /usr/local/bin/omarchy-arm-user
  echo "  omarchy-arm-user installed"
fi
# Hardware GL is a host-version decision the guest cannot make: UTM 4.7 needs
# the software flag, UTM 5.0.x does not, and the QEMU machine type does not
# reveal which is hosting us. One command either way beats guessing for
# everyone. Reported by @gillesgoetsch (#7) and @Fail-Safe (PR #8).
if [ -f /root/prov/omarchy-arm-gpu ]; then
  install -Dm755 /root/prov/omarchy-arm-gpu /usr/local/bin/omarchy-arm-gpu
  echo "  omarchy-arm-gpu installed"
fi
if [ -f /root/prov/omarchy-arm-display ]; then
  install -Dm755 /root/prov/omarchy-arm-display /usr/local/bin/omarchy-arm-display
  echo "  omarchy-arm-display installed"
fi
# The bootstrap-line guard, plus the profile.d hook that runs it. It has to
# live outside Hyprland's own config chain: when the bootstrap line is gone,
# autostart.lua is never read either, so anything started from there would be
# just as absent as the bindings. A login shell is what the user still has.
if [ -f /root/prov/omarchy-arm-hypr-check ]; then
  install -Dm755 /root/prov/omarchy-arm-hypr-check /usr/local/bin/omarchy-arm-hypr-check
  cat > /etc/profile.d/omarchy-arm-hypr-check.sh <<'HOOK'
# Silent unless the Hyprland session config has lost its bootstrap line, in
# which case the desktop is inert and this terminal is the way back.
[ -n "${PS1:-}" ] && command -v omarchy-arm-hypr-check >/dev/null 2>&1 \
  && omarchy-arm-hypr-check || true
HOOK
  chmod 644 /etc/profile.d/omarchy-arm-hypr-check.sh
  echo "  omarchy-arm-hypr-check installed"
fi
# The same shape, for the packages this build may have compiled itself. It goes
# in /etc/profile.d and NOT in ~/.config/omarchy/hooks/post-update.d, and the
# reason is specific rather than stylistic: omarchy-update-perform runs under
# `set -e` and reaches its post-update hook only after
# `omarchy-update-system-pkgs`, which is `pacman -Syyu`. Any failed sysupgrade
# aborts the pipeline before the hook -- including the exact class of breakage
# this notice exists for. A login shell is what the user still has.
if [ -f /root/prov/omarchy-arm-hypr-local ]; then
  install -Dm755 /root/prov/omarchy-arm-hypr-local /usr/local/bin/omarchy-arm-hypr-local
  cat > /etc/profile.d/omarchy-arm-hypr-local.sh <<'HOOK'
# Silent on an image that compiled nothing: the first test is one grep on a
# record whose normal state is a header and no entries. It only ever reports;
# it never runs pacman by itself.
if [ -n "${PS1:-}" ] && [ -f /usr/local/share/omarchy-arm/built-from-source.txt ]    && grep -qvE '^#|^[[:space:]]*$' /usr/local/share/omarchy-arm/built-from-source.txt 2>/dev/null; then
  command -v omarchy-arm-hypr-local >/dev/null 2>&1 && omarchy-arm-hypr-local || true
fi
HOOK
  chmod 644 /etc/profile.d/omarchy-arm-hypr-local.sh
  echo "  omarchy-arm-hypr-local installed"
else
  echo "  !! omarchy-arm-hypr-local missing from the ISO: the image ships without it"
fi
sed -i '/-auth.*pam_gnome_keyring\.so/d;/-password.*pam_gnome_keyring\.so/d' /etc/pam.d/sddm 2>/dev/null || true
echo "  session=$SESSION"
ls /usr/local/share/wayland-sessions /usr/share/wayland-sessions 2>/dev/null

# --------------------------------------------------------- VM-specific bits
log "virtual-machine specific settings"
# Hardware cursors and DRM modifiers misbehave on virtio-gpu
mkdir -p /etc/environment.d
cat > /etc/environment.d/90-vm-graphics.conf <<'EOF'
# virtio-gpu (virgl) under UTM/QEMU
WLR_NO_HARDWARE_CURSORS=1
AQ_NO_MODIFIERS=1
WLR_RENDERER_ALLOW_SOFTWARE=1
# Without this, GPU clients (alacritty, chromium) map their windows but never
# paint: virgl does not hand over buffers Hyprland can compose. Only clients
# using wl_shm (foot) render at all. With llvmpipe they all work.
# Confirmed NOT to fix it: AQ_NO_MODIFIERS, render:cm_enabled=false,
# render:explicit_sync (removed in Hyprland 0.56).
LIBGL_ALWAYS_SOFTWARE=1
EOF
# serial console, handy for debugging from the host
systemctl enable serial-getty@ttyAMA0.service 2>/dev/null || true

log "DNS"
# The stub symlink resolved documents is NOT created, and that is a decision
# taken from evidence rather than from the manual.
#
# Measured on the published image after enabling systemd-resolved on it: the
# service comes up, NetworkManager notices it, `resolvectl status` reports
# "resolv.conf mode: foreign", and names resolve. NetworkManager keeps writing
# /etc/resolv.conf itself and everything works.
#
# Pointing /etc/resolv.conf at /run/systemd/resolve/stub-resolv.conf would be
# the tidier pairing, and it carries a failure mode this one does not: if
# resolved ever fails to start, that symlink dangles and the shipped image has
# no DNS at all, on a machine somebody else is holding. The tidier arrangement
# is not worth that on an image that goes out to strangers, and no build has
# been able to run since the change was written to prove otherwise.
#
# What matters for parity is that resolved is enabled -- Omarchy ships
# drop-ins in /etc/systemd/resolved.conf.d/ that did nothing with it off --
# and that is done in the network block above.
echo "  systemd-resolved enabled; NetworkManager keeps managing /etc/resolv.conf"

log "cleanup"
rm -f /etc/sudoers.d/99-install
# The build-time repository goes where the build-time privilege goes. This also
# deletes the compile logs, deliberately: what makes the build reproducible is
# the pinned tag and the two recorded sha256 sums, not unsigned binaries left at
# an odd path inside an image handed to someone else.
if grep -q '^\[omarchy-arm-local\]' /etc/pacman.conf 2>/dev/null; then
  sed -i '/^\[omarchy-arm-local\]/,/^$/d' /etc/pacman.conf
  grep -q '^\[omarchy-arm-local\]' /etc/pacman.conf \
    && warn "the local repository stanza is still in pacman.conf" \
    || echo "  local repository removed from pacman.conf"
fi
rm -rf /var/cache/omarchy-arm-localrepo /var/cache/omarchy-arm-build
# pacman -Sy refreshes what is configured; it does not delete the sync database
# of a repository that has just been removed from pacman.conf. Without this the
# image ships a database named after us while claiming nothing unsigned is left.
rm -f /var/lib/pacman/sync/omarchy-arm-local.db*
pacman -Sy --noconfirm >/dev/null 2>&1 || true
paccache -rk1 2>/dev/null || true
rm -rf /var/cache/pacman/pkg/* 2>/dev/null || true

log "summary"
echo "  kernel:    $(pacman -Q linux-aarch64 2>/dev/null || echo '?')"
echo "  hyprland:  $(pacman -Q hyprland 2>/dev/null || echo 'NOT INSTALLED')"
echo "  sddm:      $(pacman -Q sddm 2>/dev/null || echo 'NOT INSTALLED')"
echo "  mesa:      $(pacman -Q mesa 2>/dev/null || echo '?')"
echo "  user:      $(id "$VM_USER")"
echo "  dotfiles:  $(ls -d /home/$VM_USER/.config/hypr 2>/dev/null || echo 'MISSING')"
sync
touch /root/STAGE2_OK
echo ""
echo "==> [stage2] COMPLETED"
__PAYLOAD_PROVISION_STAGE2_SH__
chmod +x "$W/provision/stage2.sh"

mkdir -p "$W/provision"
cat > "$W/provision/stage3.sh" <<'__PAYLOAD_PROVISION_STAGE3_SH__'
#!/bin/bash
# Stage 3 - as a normal user inside the chroot.
# Omarchy dotfiles, theme, and the pieces that only exist in AUR.
set -uo pipefail   # no -e: this stage is best-effort in places
. ~/config.env

log()  { echo ""; echo "==> [stage3] $*"; }
warn() { echo "!!  [stage3] $*"; }

export OMARCHY_PATH="$HOME/.local/share/omarchy"
export OMARCHY_INSTALL="$OMARCHY_PATH/install"
export PATH="$OMARCHY_PATH/bin:$PATH:$HOME/.local/bin"
export OMARCHY_CHROOT_INSTALL=1

# ---------------------------------------------------------- the Omarchy repo
log "cloning basecamp/omarchy (branch ${OMARCHY_REF:-quattro} = Omarchy 4; master is 3.8.5)"
rm -rf "$OMARCHY_PATH"
mkdir -p "$(dirname "$OMARCHY_PATH")"
git clone --depth 1 --branch "${OMARCHY_REF:-quattro}" https://github.com/basecamp/omarchy.git "$OMARCHY_PATH" || { warn "clone failed"; exit 1; }
# core.fileMode=false BEFORE the chmod: otherwise the permission changes leave
# the checkout dirty and `git pull --ff-only` then refuses to update it.
git -C "$OMARCHY_PATH" config core.fileMode false
find "$OMARCHY_PATH/bin" -type f -exec chmod +x {} \; 2>/dev/null
echo "  version: $(cat "$OMARCHY_PATH/version" 2>/dev/null)"

# ------------------------------------------------------------ dotfiles
# Equivalent to install/config/config.sh
log "copying dotfiles to ~/.config"
mkdir -p ~/.config
cp -R "$OMARCHY_PATH"/config/* ~/.config/
cp "$OMARCHY_PATH/default/bashrc" ~/.bashrc
ls ~/.config | tr '\n' ' '; echo

# ------------------------------------------------------------ AUR
log "AUR: Omarchy pieces that are not in the Arch Linux ARM repositories"
mkdir -p /tmp/aur
aur_install() {
  local p="$1"
  echo "  --- $p"
  rm -rf "/tmp/aur/$p"
  git clone --depth 1 -q "https://aur.archlinux.org/$p.git" "/tmp/aur/$p" || { warn "clone $p"; return 1; }
  ( cd "/tmp/aur/$p" && makepkg -si --noconfirm --needed --noprogressbar ) >"/tmp/aur/$p.log" 2>&1 \
    || { warn "makepkg $p failed (log: /tmp/aur/$p.log)"; tail -15 "/tmp/aur/$p.log"; return 1; }
  echo "  ok: $p"
}

AUR_OK=(); AUR_KO=()
# xdg-terminal-exec resolves $TERMINAL. walker and elephant are NOT installed:
# quattro retires them (see bin/omarchy-upgrade-to-quattro); the launcher and
# the menu are quickshell panels (`omarchy-shell shell toggle omarchy.menu`).
for p in yay xdg-terminal-exec; do
  if aur_install "$p"; then AUR_OK+=("$p"); else AUR_KO+=("$p"); fi
done
echo "  AUR ok:    ${AUR_OK[*]:-none}"
echo "  AUR failed: ${AUR_KO[*]:-none}"

# A stand-in if xdg-terminal-exec did not build: Omarchy uses
# $TERMINAL=xdg-terminal-exec
if ! command -v xdg-terminal-exec >/dev/null 2>&1; then
  warn "xdg-terminal-exec missing: installing a wrapper over alacritty"
  sudo install -m 0755 /dev/stdin /usr/local/bin/xdg-terminal-exec <<'EOF'
#!/bin/sh
# A minimal wrapper: Omarchy exports TERMINAL=xdg-terminal-exec.
# The fallback is foot, which IS in quattro's omarchy-base.packages
# (alacritty is not: pointing there left $TERMINAL broken).
T=$(command -v foot || command -v alacritty || command -v xterm) || exit 127
if [ "$#" -eq 0 ]; then exec "$T"; fi
exec "$T" -e "$@"
EOF
fi

# Default terminal: Omarchy prefers ghostty, which does not exist on aarch64.
# The fallback is foot, which IS in quattro's omarchy-base.packages (and
# alacritty is NOT: it is in neither that list nor the infra one). Naming
# Alacritty.desktop here pointed at a .desktop that is not in the image, and
# xdg-terminal-exec ended up choosing by elimination. They are listed in order
# of preference, and only the ones actually installed.
: > ~/.config/xdg-terminals.list
# Literal names, no ${t^}: that is bash 4, and even though bash 5 runs in
# here, it is not worth leaving a bash-4-ism in a payload that is also read on
# a Mac with bash 3.2.
for f in com.mitchellh.ghostty.desktop ghostty.desktop \
         foot.desktop Alacritty.desktop alacritty.desktop xterm.desktop; do
  for d in /usr/share/applications /usr/local/share/applications "$HOME/.local/share/applications"; do
    [ -f "$d/$f" ] && { echo "$f" >> ~/.config/xdg-terminals.list; break; }
  done
done
[ -s ~/.config/xdg-terminals.list ] || printf 'foot.desktop\n' > ~/.config/xdg-terminals.list
echo "  preferred terminal: $(head -1 ~/.config/xdg-terminals.list)"

# ------------------------------------------------- system integration
# Omarchy 4 ships as a pacman package that puts the tree in
# /usr/share/omarchy, the binaries on the system PATH and hooks in
# /etc/profile.d and /usr/share/uwsm/env.d. That package only exists for
# x86_64, so it is reproduced by hand here. Without it OMARCHY_PATH is empty
# and Hyprland comes up in emergency mode, unable to find
# default/hypr/bootstrap.lua.
log "wiring Omarchy into the system paths (stands in for the pacman package)"
sudo ln -sfn "$OMARCHY_PATH" /usr/share/omarchy
# The commands go to /usr/bin, which is where upstream's package() puts them.
# Putting them in /usr/local/bin looked cleaner (no clash with pacman) but
# breaks things: the tree has 13 hardcoded /usr/bin/omarchy-* paths, five of
# them in .service files. enable-user-units.sh failed for that reason, and
# since first-run is only marked done when NO step fails, it repeated on every
# login, re-sending the "Update System" notice forever.
# Checked: none of the 433 names collides with an ALARM package.
sudo mkdir -p /usr/bin
# The links point at /usr/share/omarchy, NOT at $OMARCHY_PATH. Here they are
# the same thing (the first is a symlink to the second), but sanitization turns
# /usr/share/omarchy into a real directory and renames the user: a link to
# /home/<builder>/... is left dangling and takes all 433 commands with it.
# /usr/share/omarchy is the only stable path of the two.
n=0
for f in "$OMARCHY_PATH"/bin/*; do
  [ -f "$f" ] || continue
  chmod +x "$f"
  sudo ln -sfn "/usr/share/omarchy/bin/$(basename "$f")" "/usr/bin/$(basename "$f")" && n=$((n+1))
done
echo "  $n binaries in /usr/bin -> /usr/share/omarchy/bin"
# User units go in /usr/lib/systemd/user/, which is where systemd looks for
# them. They are installed by the omarchy-settings package, which does not
# exist for ARM either. Without this, install/user/first-run/enable-user-units.sh
# fails on every login, and since omarchy-provision-first-run is only marked
# done when NO step fails, first-run repeats forever, re-sending the
# "Update System" notice.
# Source: docs/file-layout.md, "systemd/user/*.service → /usr/lib/systemd/user/".
if [ -d "$OMARCHY_PATH/default/systemd/user" ]; then
  sudo install -d /usr/lib/systemd/user
  sudo cp -a "$OMARCHY_PATH/default/systemd/user/." /usr/lib/systemd/user/
  echo "  $(ls "$OMARCHY_PATH/default/systemd/user"/*.service 2>/dev/null | wc -l) user units in /usr/lib/systemd/user"
fi
for d in system-sleep zram-generator.conf.d; do
  [ -d "$OMARCHY_PATH/default/systemd/$d" ] && \
    sudo cp -a "$OMARCHY_PATH/default/systemd/$d" /usr/lib/systemd/ 2>/dev/null || true
done
sudo install -Dm644 "$OMARCHY_PATH/etc/profile.d/omarchy.sh" /etc/profile.d/omarchy.sh
sudo install -Dm644 "$OMARCHY_PATH/default/uwsm/env.d/10-omarchy" /usr/share/uwsm/env.d/10-omarchy
sudo cp -a "$OMARCHY_PATH/etc/sysctl.d/." /etc/sysctl.d/ 2>/dev/null || true
sudo cp -a "$OMARCHY_PATH/etc/security/." /etc/security/ 2>/dev/null || true
for d in system.conf.d user.conf.d logind.conf.d oomd.conf.d; do
  [ -d "$OMARCHY_PATH/etc/systemd/$d" ] && sudo cp -a "$OMARCHY_PATH/etc/systemd/$d" /etc/systemd/ 2>/dev/null || true
done
[ -d "$OMARCHY_PATH/etc/fastfetch" ] && sudo cp -a "$OMARCHY_PATH/etc/fastfetch" /etc/ 2>/dev/null || true
[ -d "$OMARCHY_PATH/etc/gnupg" ] && sudo cp -a "$OMARCHY_PATH/etc/gnupg/." /etc/gnupg/ 2>/dev/null || true
# systemd-oomd comes configured in etc/systemd/oomd.conf.d but has to be
# enabled; NetworkManager-wait-online delays boot without contributing anything
# in a VM on user-mode networking.
sudo systemctl enable systemd-oomd.service 2>/dev/null || true
sudo systemctl mask NetworkManager-wait-online.service 2>/dev/null || true
# gnome-keyring in SDDM's PAM stack blocks autologin with no keyring set up
for pf in /etc/pam.d/sddm /etc/pam.d/sddm-autologin /etc/pam.d/sddm-greeter; do
  [ -f "$pf" ] && sudo sed -i '/-auth.*pam_gnome_keyring\.so/d;/-password.*pam_gnome_keyring\.so/d' "$pf"
done

log "SDDM: Omarchy theme and session"
sudo mkdir -p /usr/share/sddm/themes /usr/local/share/wayland-sessions
sudo cp -a "$OMARCHY_PATH/default/sddm/omarchy" /usr/share/sddm/themes/ 2>/dev/null || true
[ -f "$OMARCHY_PATH/default/sddm/hyprland.lua" ] && sudo cp -a "$OMARCHY_PATH/default/sddm/hyprland.lua" /usr/share/sddm/hyprland.lua
sudo install -Dm644 "$OMARCHY_PATH/etc/sddm.conf.d/10-theme.conf"   /etc/sddm.conf.d/10-theme.conf
sudo install -Dm644 "$OMARCHY_PATH/etc/sddm.conf.d/10-wayland.conf" /etc/sddm.conf.d/10-wayland.conf
sudo install -Dm644 "$OMARCHY_PATH/default/wayland-sessions/omarchy.desktop" /usr/local/share/wayland-sessions/omarchy.desktop
sudo bash "$OMARCHY_PATH/install/config/theme-system.sh" 2>&1 | tail -2 || true

export OMARCHY_PATH=/usr/share/omarchy
export PATH="/usr/local/bin:$PATH"

# ------------------------------------------------------------ theme
log "applying the Tokyo Night theme"
mkdir -p ~/.config/omarchy/themes
if command -v omarchy-theme-set >/dev/null 2>&1; then
  omarchy-theme-set "Tokyo Night" || warn "omarchy-theme-set failed; linking by hand"
fi
# The fallback goes where quattro actually looks. It used to write
# ~/.config/omarchy/current/theme -- the Omarchy 3 path, which nothing in this
# image reads -- so when omarchy-theme-set failed (tolerated by the `|| warn`
# above) the image ended up with no ~/.local/state/omarchy/current at all, a
# dangling btop link, and a summary line that still printed a theme path,
# because it was reading the decorative link this block had just made.
if [ ! -e ~/.local/state/omarchy/current/theme ]; then
  warn "omarchy-theme-set left no active theme; linking tokyo-night by hand"
  mkdir -p ~/.local/state/omarchy/current
  ln -snf "$OMARCHY_PATH/themes/tokyo-night" ~/.local/state/omarchy/current/theme
fi
# The background comes with the theme and is what the lock screen and the
# desktop read. Without it hyprpaper starts with nothing.
if [ ! -e ~/.local/state/omarchy/current/background ]; then
  _bg=$(find -L "$OMARCHY_PATH/themes/tokyo-night/backgrounds" -maxdepth 1 -type f 2>/dev/null | sort | head -1)
  if [ -n "$_bg" ]; then
    ln -snf "$_bg" ~/.local/state/omarchy/current/background
    echo "  background linked by hand: $_bg"
  else
    warn "the theme carries no background: the desktop will come up with none"
  fi
fi
# Per-app theme links. In quattro the active theme lives in
# ~/.local/state/omarchy/current/theme (bin/omarchy-theme-set:12), not in
# ~/.config/omarchy/current, which is the Omarchy 3 path and does not exist here.
# There is no mako link: quattro has no external notification daemon.
mkdir -p ~/.config/btop/themes
ln -snf ~/.local/state/omarchy/current/theme/btop.theme ~/.config/btop/themes/current.theme
ls -l ~/.local/state/omarchy/current/ 2>/dev/null

# ------------------------------------------------------------ VM tweaks
log "virtual machine tweaks"
# quattro uses Lua configuration: writing monitors.conf would do nothing.
cat > ~/.config/hypr/monitors.lua <<'LUA'
-- See https://wiki.hypr.land/Configuring/Basics/Monitors/
-- Available modes:  hyprctl monitors all
--
-- VM in UTM/QEMU with virtio-gpu. Two changes from Omarchy's own values:
--
--  1. Scale 1 (Omarchy assumes 2x retina panels; in a VM that is huge).
--  2. Fixed 1920x1200 instead of "preferred", which negotiates 1280x800.
--
-- Changing the mode with `hyprctl reload` works: measured on the packaged
-- image under UTM 4.7.5, the session survives with every binding intact. This
-- comment used to say the opposite -- that a hot change blanks the desktop
-- under virgl -- three lines from `omarchy-arm-display`, a shipped command
-- whose entire method is that reload. Two statements in one image, one of them
-- wrong. Corrected 2026-09-05.
--
-- To make the resolution follow the size of the UTM window:
--   hl.monitor({ output = "", mode = "preferred", position = "auto", scale = 1 })
hl.env("GDK_SCALE", "1")
hl.monitor({ output = "Virtual-1", mode = "1920x1200@60", position = "0x0", scale = 1 })
LUA
rm -f ~/.config/hypr/monitors.conf ~/.config/hypr/autostart.conf

# Clipboard shared with the UTM host
cat > ~/.config/hypr/autostart.lua <<'LUA'
-- Extra processes started with the session.
hl.on("hyprland.start", function()
  -- spice-vdagent is NOT started: its clipboard is X11 and under Hyprland it
  -- dies with "cannot open display". Worse, if it starts, vdagentd sees two
  -- in the same session and disconnects both of them ("multiple agents in one
  -- session"). The clipboard is handled by omarchy-arm-vdagent, as a user
  -- of the user.
end)
LUA

# --- seal the migrations: a clean install is born at the final state -------
# Without this, omarchy-update tries to replay ~80 historical migrations and
# dies on the first one that installs an Omarchy package (x86_64 only).
mkdir -p ~/.local/state/omarchy/migrations
for f in "$OMARCHY_PATH"/migrations/*.sh; do
  [ -f "$f" ] && : > ~/.local/state/omarchy/migrations/"$(basename "$f")"
done
echo "  migrations sealed:   $(ls -1 ~/.local/state/omarchy/migrations | wc -l)"

# --- branding (about + screensaver) --------------------------------------
mkdir -p ~/.config/omarchy/branding
cp "$OMARCHY_PATH/icon.txt" ~/.config/omarchy/branding/about.txt 2>/dev/null || true
cp "$OMARCHY_PATH/logo.txt" ~/.config/omarchy/branding/screensaver.txt 2>/dev/null || true

# --- omarchy-pkg-add, tolerant of what does not exist on ARM -------------
# CRITICAL: /usr/local/bin/omarchy-pkg-add is a symlink into the tree. Writing
# with `tee` would follow it and replace Omarchy's ORIGINAL script with this
# wrapper, whose REAL would then point at itself: an infinite loop. It has to
# delete the symlink and create a real file.
sudo rm -f /usr/local/bin/omarchy-pkg-add
sudo install -Dm755 /dev/stdin /usr/local/bin/omarchy-pkg-add <<'WRAP'
#!/bin/bash
# A wrapper for Arch Linux ARM: Omarchy's own packages (tensaku, omarchy-nvim,
# ttfx...) and several proprietary apps only exist for x86_64. The original
# aborts if any is missing, which takes down the whole of omarchy-update and
# leaves the migrations half applied. Here they are skipped with a warning and
# the rest is installed.
REAL=/usr/share/omarchy/bin/omarchy-pkg-add
# Without this the failure is a bare "exec: not found" from inside a wrapper
# the user never installed knowingly, in the middle of omarchy-update.
[ -x "$REAL" ] || { printf 'omarchy-pkg-add: %s is missing\n' "$REAL" >&2; exit 127; }
# The AUR counts as existing -- but it is NOT installed by the same command.
#
# pacman knows nothing about the AUR, so every AUR package used to be reported
# as missing and skipped, ollama-bin among them, which does have an aarch64
# build and which the user then had to discover by hand. The fix for that
# carried a false premise, written here in a comment that said "the script this
# wraps installs through yay". It does not: upstream's omarchy-pkg-add runs
# `pacman -S --noconfirm --needed "$@" || exit 1` and nothing else, and AUR
# installs go through a separate omarchy-pkg-aur-add. So handing it an AUR-only
# name made pacman fail with "target not found" and exit 1 -- taking down the
# whole of omarchy-update, which is precisely what this wrapper exists to
# prevent, for exactly the packages the change was meant to help.
#
# Three destinations, not two: what pacman has, what only the AUR has, and what
# neither has.
REAL_AUR=/usr/share/omarchy/bin/omarchy-pkg-aur-add
HELPER=""
for h in yay paru; do command -v "$h" >/dev/null 2>&1 && { HELPER=$h; break; }; done
pac=(); aur=(); skip=()
for p in "$@"; do
  if pacman -Q "$p" &>/dev/null || pacman -Si "$p" &>/dev/null; then
    pac+=("$p")
  elif [ -n "$HELPER" ] && "$HELPER" -Si "$p" &>/dev/null; then
    aur+=("$p")
  else
    skip+=("$p")
  fi
done
((${#skip[@]})) && printf '\033[33mSkipped, not in Arch Linux ARM nor the AUR: %s\033[0m\n' "${skip[*]}" >&2
rc=0
# The repository half keeps upstream's exit status: a package that genuinely
# exists and still fails is a real failure and must not be hidden.
((${#pac[@]})) && { "$REAL" "${pac[@]}" || rc=$?; }
# The AUR half is best-effort by nature -- it compiles -- and a build failure
# here must not take down an update that has already applied its migrations. It
# says so loudly instead.
if ((${#aur[@]})); then
  if [ -x "$REAL_AUR" ]; then
    "$REAL_AUR" "${aur[@]}" || printf '\033[33mAUR install failed, continuing: %s\033[0m\n' "${aur[*]}" >&2
  elif [ -n "$HELPER" ]; then
    "$HELPER" -S --noconfirm --needed "${aur[@]}" \
      || printf '\033[33mAUR install failed, continuing: %s\033[0m\n' "${aur[*]}" >&2
  else
    printf '\033[33mIn the AUR but no helper is installed: %s\033[0m\n' "${aur[*]}" >&2
  fi
fi
exit "$rc"
WRAP

# --- Omarchy tools that are not published for aarch64 --------------------
# Almost none of them is incompatible: they are Rust, Go or Qt/C++ and simply
# need someone to build them. Several declare arch=(x86_64) by omission rather
# than because the code is not portable; in those cases adding the architecture
# is enough. They build in order of increasing cost, and none is fatal.
build_omarchy_tool() {                 # build_omarchy_tool <aur|omapkgs> <pkg>
  # A single `local` expands every value before assigning any of them,
  # so $pkg does not exist yet while $dir is being built. They must be split.
  local src="$1" pkg="$2"
  # On disk, not in /tmp: /tmp is tmpfs (RAM/2 = 4 GB with the build VM's
  # 8 GB) and a single large Rust project gets close to that limit.
  # ~/.cache is wiped by sanitization, so it leaves no trace in the image.
  # NOT under $HOME. The build path survives inside compiled binaries -- Rust
  # writes it into panic strings in .rodata, and it is not only Rust: the four
  # that shipped with /home/builder in them were herdr (Zig), tensaku,
  # hyprland-preview-share-picker and tzupdate. stage2 already builds outside
  # $HOME for exactly this reason and says so; stage3 did not, and the sweep
  # that should have caught it could not fail.
  #
  # /var/tmp, not /tmp: /tmp is a tmpfs out of the same 8 GB of RAM this guest
  # has, and the comment further down records it filling up and killing a build.
  # Setting RUSTFLAGS was not enough on its own -- makepkg.conf defines RUSTFLAGS
  # and is sourced after the environment -- and it only ever covered Rust.
  local dir="/var/tmp/omabuild/$pkg"
  pacman -Q "$pkg" >/dev/null 2>&1 && return 0
  rm -rf "$dir"; mkdir -p "$dir"
  case "$src" in
    aur)
      # AUR URLs use the PackageBase, which is not always the name of the
      # package (yaru-icon-theme lives in the "yaru" repo).
      local base
      base=$(curl -fsSL --max-time 20 "https://aur.archlinux.org/rpc/v5/info?arg[]=$pkg" \
             | sed -n 's/.*"PackageBase":"\([^"]*\)".*/\1/p' | head -1)
      [ -n "$base" ] || base="$pkg"
      git clone -q "https://aur.archlinux.org/$base.git" "$dir" 2>/dev/null || return 1 ;;
    omapkgs)
      git clone --depth 1 --filter=blob:none --sparse -q \
        https://github.com/omacom-io/omarchy-pkgs.git "$dir/repo" || return 1
      ( cd "$dir/repo" && git sparse-checkout set "pkgbuilds/$pkg" >/dev/null 2>&1 )
      cp -a "$dir/repo/pkgbuilds/$pkg/." "$dir/" 2>/dev/null || return 1
      rm -rf "$dir/repo" ;;
  esac
  [ -f "$dir/PKGBUILD" ] || return 1
  # 'any' may come unquoted; mixing it with concrete architectures is a
  # makepkg error, so this only patches when it is neither 'any' nor already
  # carrying aarch64.
  grep -qE "^arch=\(.*\b(aarch64|any)\b" "$dir/PKGBUILD" || \
    sed -i "s/^arch=(\(.*\))/arch=(\1 'aarch64')/" "$dir/PKGBUILD"
  # A PKGBUILD can produce several subpackages where only one of them has a
  # dependency missing on ARM (yaru-gtk-theme needs gtk-engine-murrine). It is
  # built without installing, and afterwards only the requested subpackage is
  # installed.
  # -s installs the build dependencies. Without it most of these PKGBUILDs
  # fail at the first step on missing makedepends. -i is not used because the
  # install happens afterwards, subpackage by subpackage.
  # When it fails, the log is the only thing that explains why, and until now
  # it was lost to the `rm -rf /var/tmp/omabuild` two lines below: the
  # build said "failed to build: X" and there was no way to learn anything
  # more.
  # The speed limit is lifted by DisableDownloadTimeout in /etc/pacman.conf
  # (set by stage2), so the pacman that makepkg -s launches for its
  # dependencies inherits it too. Passing it through the PACMAN variable does
  # not work, because makepkg invokes it quoted and a string with arguments is
  # looked up as if it were the executable's name.
  # A heartbeat, for the same reason stage2 has one -- and now for a reason
  # that is actually true. The whole of makepkg goes into a file, so this loop
  # said nothing for as long as a tool took to compile; the run of 2026-09-05
  # was killed by build.exp during exactly this phase. That harness now re-arms
  # its clock on every line it receives, which is what makes a line a minute
  # worth printing: it is the difference between a slow compile and a hang.
  # `timeout` is what keeps this bounded, and it became REQUIRED today rather
  # than merely prudent. Until this morning build.exp's clock was a budget for
  # the whole run, so a wedged tool was killed at ninety minutes whatever it
  # did. Now that clock re-arms on every line -- correctly -- and the heartbeat
  # below prints a line a minute whether makepkg is progressing or wedged, so
  # between them the two fixes removed the only upper bound this loop had. A
  # stall here is not hypothetical: the comment further up records that pacman
  # inherits DisableDownloadTimeout and waits rather than failing, which is the
  # twenty-hour hang build.exp was written for.
  #
  # 3600 s per attempt, and there are two attempts. stage2 uses 5400 for
  # hyprland, which is a far bigger compile than anything in this list.
  local _t=0 _bg
  # The same remapping ttfx gets, for every tool that happens to be Rust.
  #
  # Rust writes the source path into panic messages in .rodata, where strip does
  # not reach, and makepkg builds under $HOME -- so the image handed to
  # strangers named whoever built it. ttfx was given --remap-path-prefix when
  # that was discovered and the other tools were not, and the sweep that would
  # have caught them could not report a hit (see sanitize.sh). Four /usr/bin
  # executables shipped with /home/builder inside.
  #
  # Harmless for a PKGBUILD that is not Rust: RUSTFLAGS is simply unused.
  # Every cache out of $HOME too, not just the source directory.
  #
  # Moving the build out of $HOME is necessary and not sufficient: cargo embeds
  # the paths of the DEPENDENCIES it compiled, and those live under CARGO_HOME,
  # which defaults to ~/.cargo. This project already knew that -- ttfx is built
  # with CARGO_HOME in /tmp and the comment above it says exactly why -- and the
  # eighteen tools built through makepkg were never given the same treatment.
  # Go and Zig cache the same way, and herdr is Zig.
  #
  # RUSTFLAGS is kept as a third line of defence, though makepkg.conf defines it
  # and is sourced after the environment, so it may well never arrive.
  ( cd "$dir" \
    && CARGO_HOME=/var/tmp/omabuild/.cargo \
       GOPATH=/var/tmp/omabuild/.go \
       GOCACHE=/var/tmp/omabuild/.gocache \
       XDG_CACHE_HOME=/var/tmp/omabuild/.cache \
       RUSTFLAGS="--remap-path-prefix=$HOME=. ${RUSTFLAGS:-}" \
       timeout 3600 makepkg -s --noconfirm --needed --noprogressbar --nocheck ) >"$dir/build.log" 2>&1 &
  _bg=$!
  while kill -0 "$_bg" 2>/dev/null; do
    sleep 60; _t=$((_t+60))
    echo "    [$pkg] ${_t}s  free=$(awk '/^MemAvailable/{print $2}' /proc/meminfo)kB  $(tail -1 "$dir/build.log" 2>/dev/null | cut -c1-70)"
  done
  if wait "$_bg"; then
    local built
    built=$(ls "$dir/$pkg"-*.pkg.tar.* 2>/dev/null | head -1)
    [ -n "$built" ] || built=$(ls "$dir"/*.pkg.tar.* 2>/dev/null | head -1)
    # theme-system.sh already created symlinks inside /usr/share/icons/Yaru
    # because the theme was missing: the real package collides with them.
    # --overwrite settles it.
    [ -n "$built" ] && sudo pacman -U --noconfirm --needed \
      --overwrite '/usr/share/icons/*' "$built" >>"$dir/build.log" 2>&1
    # Freed NOW, not at the end of the loop. /tmp/omabuild accumulated the
    # build tree of all 17 tools at once; in /tmp, which is tmpfs and
    # therefore RAM, that is several GB. When herdr joined it filled up and
    # the next one died with "No space left on device", with the failure
    # having nothing to do with it.
    rm -rf "$dir"
  else
    mkdir -p "$HOME/.omarchy-arm-prov/failures"
    cp "$dir/build.log" "$HOME/.omarchy-arm-prov/failures/$pkg.log" 2>/dev/null || true
    echo "  --- $pkg failed; last lines of makepkg ---"
    tail -20 "$dir/build.log" 2>/dev/null | sed 's/^/      /'
    echo "  --- (full log in ~/.omarchy-arm-prov/failures/$pkg.log) ---"
    rm -rf "$dir"
    return 1
  fi
}

# This used to link /opt/zig0.15 to the system zig, for herdr's AUR PKGBUILD,
# which invokes it by that fixed path. It could never have worked:
# libghostty-vt demands EXACTLY 0.15.2 -- it compares major, minor and patch --
# and the repositories package 0.16. It also installed ~180 MB of zig into the
# image for nothing. herdr now builds from omarchy-pkgs, which brings its own
# Zig.

# Declared HERE, above the branch, because the failure record below runs
# outside it. `${#TOOLS_KO[@]:-0}` looks like a defaulting expansion and is not:
# the `:-0` is inert inside `${#...}`, so with BUILD_TOOLS=no -- a real
# questionnaire answer -- that line hit an unbound variable and printed an
# error instead of the count.
TOOLS_OK=(); TOOLS_KO=()

if [ "${BUILD_TOOLS:-yes}" != "yes" ]; then
  warn "tool building disabled: ttfx, tensaku, omacalc,"
  warn "omacut, omawrite, aether, cliamp and omarchy-nvim (they can be added later"
  warn "with: yay -S <package>)"
else
log "building the Omarchy tools that are missing on aarch64"
TOOLS_OK=(); TOOLS_KO=()
for spec in \
  "aur:yaru-icon-theme" "aur:ttf-ia-writer" "aur:tzupdate" "aur:ufw-docker" \
  "omapkgs:omarchy-nvim" "omapkgs:tobi-try" "aur:mise-bin" \
  "aur:aether" "aur:cliamp" \
  "omapkgs:omacalc" "omapkgs:omacut" "omapkgs:omawrite" \
  "omapkgs:herdr" "omapkgs:tensaku" "omapkgs:hyprland-preview-share-picker"; do
  src=${spec%%:*}; pkg=${spec#*:}
  # A second attempt before giving up. The two real failures we have seen --
  # herdr and ttf-ia-writer -- were GitHub downloads that fell over, not code
  # that will not compile: retrying fixes them, and not retrying forces a
  # 70-minute rebuild over one lost network package.
  if build_omarchy_tool "$src" "$pkg"; then
    TOOLS_OK+=("$pkg")
  else
    echo "  retrying $pkg (the first attempt failed)"
    sleep 5
    if build_omarchy_tool "$src" "$pkg"; then
      TOOLS_OK+=("$pkg")
      # The failed attempt's log is removed: if it stayed, the "nothing
      # failed to build" check would go red over something that did make it in.
      rm -f "$HOME/.omarchy-arm-prov/failures/$pkg.log"
    else
      TOOLS_KO+=("$pkg")
    fi
  fi
done
echo "  built: ${TOOLS_OK[*]:-none}"
[ ${#TOOLS_KO[@]} -gt 0 ] && warn "failed to build: ${TOOLS_KO[*]}"
rm -rf /var/tmp/omabuild "$HOME/.cache/omabuild"

fi

# Recorded at a FIXED system path, not in $HOME: the distributable image renames
# the build account, so a trace left there vanishes and the check that read it
# could never fail.
#
# And OUTSIDE the BUILD_TOOLS guard, which is what makes "written always" true.
# It used to sit inside the else-branch, so a build with BUILD_TOOLS=no produced
# no file at all -- and a missing file is precisely what this record exists to
# stop anyone reading as "nothing failed". TOOLS_KO is unset on that path, so
# the expansion below writes an empty file, which is the healthy state.
sudo install -d -m755 /usr/local/share/omarchy-arm
printf '%s\n' "${TOOLS_KO[@]:-}" | sed '/^$/d' \
  | sudo tee /usr/local/share/omarchy-arm/build-failures.txt >/dev/null
echo "  failure record: /usr/local/share/omarchy-arm/build-failures.txt (${#TOOLS_KO[@]} entries)"
# Omarchy deliberately swaps two Yaru icons for the Adwaita ones; if Yaru has
# just been installed, that has to be applied again.
sudo bash "$OMARCHY_PATH/install/config/theme-system.sh" >/dev/null 2>&1 || true

# herdr builds from omarchy-pkgs and NOT from AUR. The AUR PKGBUILD invokes
# /opt/zig0.15/zig and depends on a zig0.15 package that does not exist on ARM
# (the AUR one is arch=(x86_64) and compiles LLVM from source). Omarchy's
# declares arch=('x86_64' 'aarch64') and downloads the official tarball
# zig-aarch64-linux-0.15.2.tar.xz from ziglang.org -sha256 958ed7d1e00d0ea7...-,
# which is the only version libghostty-vt accepts.

# --- the kernel reboot prompt, which on ARM never goes away ---------------
# omarchy-update-restart decides whether the kernel changed by looking for a
# vmlinuz inside /usr/lib/modules/<version>/ that belongs to a package. On Arch
# x86_64 the linux package installs one there; on Arch Linux ARM,
# linux-aarch64 leaves the image in /boot/Image and does NOT create that
# vmlinuz. The loop finds nothing, the variable stays "true" and it asks for a
# reboot on every update, forever.
# This wrapper compares what actually matters: uname -r against the modules
# directory owned by the kernel package. /usr/local/bin comes before /usr/bin
# on the PATH, so it stands in for the original without touching the tree.
log "omarchy-update-restart wrapper (kernel notice on ALARM)"
sudo install -Dm755 /dev/stdin /usr/local/bin/omarchy-update-restart <<'KRN'
#!/bin/bash
# On Arch Linux ARM the kernel leaves no vmlinuz in /usr/lib/modules/<ver>/,
# which is what the original looks for: without it, it always asks for a
# reboot. This compares uname -r against the modules directory that belongs to
# the kernel package.
if [ -z "${OMARCHY_SKIP_KERNEL_CHECK:-}" ]; then
  # modules.dep is generated by depmod and belongs to no package.
  # modules.builtin does ship with linux-aarch64, so it tells us whether the
  # running kernel's modules directory is the installed package's.
  pkg=$(pacman -Qoq /usr/lib/modules/"$(uname -r)"/modules.builtin 2>/dev/null \
        || pacman -Qoq /usr/lib/modules/"$(uname -r)"/modules.order 2>/dev/null || true)
  if [ -n "$pkg" ]; then
    # The running kernel's modules directory belongs to the installed
    # package: there is no new kernel waiting on a reboot.
    export OMARCHY_KERNEL_CURRENT=1
  fi
fi
REAL=/usr/bin/omarchy-update-restart
[ -x "$REAL" ] || exit 0
if [ -n "${OMARCHY_KERNEL_CURRENT:-}" ]; then
  # Only the kernel block is skipped; the rest (Hyprland, services, shell) is
  # left intact by running the original with that check already settled.
  sed 's#^kernel_updated=true$#kernel_updated=false#' "$REAL" | bash -s -- "$@"
else
  exec "$REAL" "$@"
fi
KRN
echo "  /usr/local/bin/omarchy-update-restart"

# --- ttfx: screensaver text effects (Rust, ~12 min) ----------------------
if ! command -v ttfx >/dev/null 2>&1 && command -v cargo >/dev/null 2>&1; then
  log "building ttfx from source (it does not exist for aarch64)"
  rm -rf /tmp/ttfx-src
  # The build path stays INSIDE the binary: Rust puts the source path into
  # panic messages (.rodata), where strip does not reach. Built from $HOME, the
  # image that gets handed out ends up naming whoever built it. It is built in
  # /tmp, with CARGO_HOME in /tmp so dependency paths do not go through the
  # home either, and with --remap-path-prefix in case one slips through
  # anyway.
  if git clone --depth 1 -q https://github.com/omacom-io/ttfx.git /tmp/ttfx-src \
     && ( cd /tmp/ttfx-src \
          && CARGO_HOME=/tmp/cargo-ttfx \
             RUSTFLAGS="--remap-path-prefix=/tmp/ttfx-src=ttfx --remap-path-prefix=/tmp/cargo-ttfx=cargo --remap-path-prefix=$HOME=." \
             cargo build --release -q ); then
    sudo install -Dm755 /tmp/ttfx-src/target/release/ttfx /usr/local/bin/ttfx
    echo "  ttfx $(ttfx --version 2>/dev/null | head -1)"
  else
    warn "ttfx did not build; the screensaver will show the logo without effects"
  fi
  rm -rf /tmp/ttfx-src /tmp/cargo-ttfx
fi

# The contract: these 18 have to be installed when the build claims success.
# Recording a failure and carrying on is how an image once shipped without
# `herdr` while the documentation claimed 17 tools and listed 16. Nothing
# compared what was built against what was meant to be. This asks pacman what
# is actually installed, which is the only answer that is not a restatement of
# what the build loop already believes about itself.
#
# It sits HERE, after ttfx, and not up with the package loop where it was
# first written: ttfx is built from source seventy lines further down, so the
# check ran before the thing it checks for existed and failed every build on
# a tool that was about to be compiled. Twenty-six minutes to find that out.
# Contract proposed by Fail-Safe in PR #6.
if [ "${BUILD_TOOLS:-yes}" = yes ]; then
  CONTRACT=(yaru-icon-theme ttf-ia-writer tzupdate ufw-docker omarchy-nvim
            tobi-try mise-bin aether cliamp omacalc omacut omawrite herdr
            tensaku hyprland-preview-share-picker yay xdg-terminal-exec ttfx)
  MISSING=()
  for pkg in "${CONTRACT[@]}"; do
    if [ "$pkg" = ttfx ]; then
      # Built from source with cargo, not packaged: ask the binary.
      command -v ttfx >/dev/null 2>&1 || MISSING+=("$pkg")
    else
      pacman -Q "$pkg" >/dev/null 2>&1 || MISSING+=("$pkg")
    fi
  done
  echo "TOOLS_CONTRACT verified=$(( ${#CONTRACT[@]} - ${#MISSING[@]} ))/${#CONTRACT[@]}"
  if [ ${#MISSING[@]} -gt 0 ]; then
    warn "the tool contract is not met, missing: ${MISSING[*]}"
    if [ "${ALLOW_PARTIAL_TOOLS:-no}" = yes ]; then
      warn "continuing anyway: ALLOW_PARTIAL_TOOLS=yes"
    else
      warn "set ALLOW_PARTIAL_TOOLS=yes to build an image without them"
      exit 1
    fi
  fi
fi

# --- keyboard: the chosen layout, and a Super key usable from macOS ------
# macOS intercepts Cmd before UTM ever sees it (Cmd+Space opens Spotlight), so
# Omarchy's SUPER shortcuts would be unreachable. altwin:swap_lalt_lwin swaps
# Alt and Super: the Mac's Option key acts as SUPER.
cat > ~/.config/hypr/input.lua <<LUA
hl.config({
  input = {
    kb_layout  = "$VM_XKB",
    kb_options = "compose:caps,shift:both_capslock_cancel,altwin:swap_lalt_lwin",
  },
})
LUA

# --- no blur: rendering goes through llvmpipe (see 90-vm-graphics.conf) ---
cat > ~/.config/hypr/looknfeel.lua <<'LUA'
hl.config({
  decoration = {
    blur   = { enabled = false },
    shadow = { enabled = false },
  },
})
LUA

# --- environment reinforcement for apps launched by uwsm -----------------
mkdir -p ~/.config/uwsm/env.d
cat > ~/.config/uwsm/env.d/20-vm-graphics <<'ENVEOF'
export LIBGL_ALWAYS_SOFTWARE=1
ENVEOF

# User directories
xdg-user-dirs-update 2>/dev/null || true
mkdir -p ~/Pictures/Screenshots ~/Videos ~/Desktop ~/Documents ~/Downloads

# ------------------------------------------------------------ git
# --- optional installer for apps not shipped in the image ----------------
# Several apps (1Password, Obsidian, Typora, LocalSend) DO have an arm64 build
# official builds, but they are proprietary: including them in an image that
# gets redistributed would mean redistributing third-party binaries. The
# installer is left behind instead.
if [ -f "$HOME/.omarchy-arm-prov/omarchy-arm-extras" ]; then
  log "optional-app installer (omarchy-arm-extras)"
  sudo install -Dm755 "$HOME/.omarchy-arm-prov/omarchy-arm-extras" /usr/local/bin/omarchy-arm-extras
  sudo install -Dm644 /dev/stdin /usr/local/share/applications/omarchy-arm-extras.desktop <<'DESK'
[Desktop Entry]
Name=Install missing apps (ARM)
Comment=1Password, Obsidian, Typora, LocalSend, Google Chrome
Exec=xdg-terminal-exec omarchy-arm-extras
Icon=system-software-install
Terminal=false
Type=Application
Categories=System;PackageManager;
DESK
  echo "  available as a command and in the application menu"
fi

# --- clipboard shared with the host --------------------------------------
# The SPICE clipboard travels in three hops:
#   SPICE client (UTM) <-virtio-> spice-vdagentd <-unix socket-> agent
# The daemon talks to the host; the session agent only talks to the daemon.
# daemon. The STOCK agent delivers the clipboard to X11 (vdagent.c:421 ->
# vdagent_clipboards_new(vdagent_display_get_x11(...)), zero references to
# wlr-data-control) and under Hyprland it dies with "cannot open display".
#
# omarchy-arm-vdagent fills that gap: the same udscs protocol with the daemon,
# but wl-copy/wl-paste on the other side. The daemon stays as it is (with -X,
# see stage2): we replace the agent, NOT the daemon. Trying to speak over the
# virtio port directly leaves the daemon without a channel ("Device or resource
# busy") and the host ignores everything.
if [ -f "$HOME/.omarchy-arm-prov/omarchy-arm-vdagent" ]; then
  log "clipboard agent for Wayland"
  sudo install -Dm755 "$HOME/.omarchy-arm-prov/omarchy-arm-vdagent" /usr/local/bin/omarchy-arm-vdagent
  # The stock agent must not start: vdagentd disconnects both if it sees two
  # agents in the same session ("multiple agents in one session").
  sudo systemctl --global mask spice-vdagent.service 2>/dev/null || true
  mkdir -p ~/.config/systemd/user
  cat > ~/.config/systemd/user/omarchy-arm-vdagent.service <<'UNIT'
[Unit]
Description=Shared clipboard with the host (SPICE over Wayland)
After=graphical-session.target
PartOf=graphical-session.target
ConditionEnvironment=WAYLAND_DISPLAY
# With no SPICE channel from the host (UTM with clipboard sharing off, or a
# different hypervisor) the agent has nobody to talk to. Skipping cleanly
# beats failing and being restarted every few seconds for the whole session.
# Reported by mphaxise in #13.
ConditionPathExists=/dev/virtio-ports/com.redhat.spice.0

[Service]
Type=simple
# The socket is created by spice-vdagentd on start; if it is not there yet,
# retry.
ExecStartPre=/bin/sh -c 'for i in 1 2 3 4 5 6 7 8 9 10; do [ -S /run/spice-vdagentd/spice-vdagent-sock ] && exit 0; sleep 2; done; exit 1'
ExecStart=/usr/local/bin/omarchy-arm-vdagent
Restart=on-failure
RestartSec=5

[Install]
WantedBy=graphical-session.target
UNIT
  systemctl --user daemon-reload 2>/dev/null || true
  systemctl --user enable omarchy-arm-vdagent.service 2>/dev/null || true
  echo "  /usr/local/bin/omarchy-arm-vdagent + user service"
fi
# A shared-folder bridge, as a fallback when the SPICE channel is unavailable
# (with Apple's virtualization backend, for instance).
if [ -f "$HOME/.omarchy-arm-prov/omarchy-arm-clipboard" ]; then
  sudo install -Dm755 "$HOME/.omarchy-arm-prov/omarchy-arm-clipboard" /usr/local/bin/omarchy-arm-clipboard
  echo "  /usr/local/bin/omarchy-arm-clipboard (shared-folder fallback)"
fi
if [ -f "$HOME/.omarchy-arm-prov/omarchy-arm-share" ]; then
  sudo install -Dm755 "$HOME/.omarchy-arm-prov/omarchy-arm-share" /usr/local/bin/omarchy-arm-share
  echo "  /usr/local/bin/omarchy-arm-share (mounts the folder, VirtFS or WebDAV)"

  # OBS Studio and Pinta are free software: they can travel inside the image,
  # and that is how it is distributed. They are installed with the same
  # installer so its logic is not duplicated (OBS needs the browser plugin
  # removed, whose CEF is x86-only; Pinta needs Microsoft's arm64 .NET, which
  # Arch does not package).
  # This is the most expensive part of the build: ~45 min. BUILD_FREE_APPS=no
  # skips it.
  if [ "${BUILD_FREE_APPS:-yes}" = "yes" ]; then
    log "OBS Studio and Pinta (free software, they ship inside the image; ~45 min)"
    if /usr/local/bin/omarchy-arm-extras pinta obs; then
      echo "  pinta: $(pacman -Q pinta 2>/dev/null || echo MISSING)"
      echo "  obs:   $(pacman -Q obs-studio 2>/dev/null || echo MISSING)"
    else
      warn "OBS or Pinta did not install; they can be added later with:"
      warn "  omarchy-arm-extras pinta obs"
      # And write it down. The failure record is assembled two hundred lines
      # above this, before either of these is attempted, so a failure here
      # reached the log and nothing else -- which is how an image shipped with
      # an empty record while the README inside its own zip listed both as
      # installed. Appended per package, and only for the one actually missing.
      for _p in pinta obs-studio; do
        pacman -Q "$_p" >/dev/null 2>&1 \
          || echo "$_p" | sudo tee -a /usr/local/share/omarchy-arm/build-failures.txt >/dev/null
      done
    fi
  else
    echo "  OBS and Pinta skipped (BUILD_FREE_APPS=no)"
  fi
fi

# --- updates: making "Update System" work, and be reversible --------------
# a) snapper: without it, omarchy-snapshot returns 127 and every update runs
#    with no prior snapshot, which means with no way back.
# b) post-update hook: omarchy-update-dev only runs `git pull` when
#    OMARCHY_PATH points OUTSIDE /usr/share/omarchy, and here it points exactly
#    there. Without the hook the system gets packages but the Omarchy tree
#    (scripts, themes, configuration) stays frozen at the cloned version.
log "updates: snapper + post-update hook"
sudo pacman -S --noconfirm --needed --disable-download-timeout snapper >/dev/null 2>&1 || warn "snapper not available"
if command -v snapper >/dev/null 2>&1; then
  sudo bash -euo pipefail "$OMARCHY_PATH/install/config/snapper.sh" >/dev/null 2>&1 \
    && echo "  snapper configured: a snapshot before every update" \
    || warn "could not configure snapper"
fi
if [ -f "$HOME/.omarchy-arm-prov/10-arm-sync" ]; then
  install -Dm755 "$HOME/.omarchy-arm-prov/10-arm-sync" ~/.config/omarchy/hooks/post-update.d/10-arm-sync
  echo "  post-update hook installed"
fi

log "git"
git config --global user.name  "$VM_FULLNAME"
git config --global user.email "$VM_EMAIL"
git config --global init.defaultBranch master

# ------------------------------------------------------------ summary
log "summary"
echo "  omarchy:   $(ls -d "$OMARCHY_PATH" 2>/dev/null || echo MISSING)"
echo "  ~/.config: $(ls ~/.config | wc -l) entries"
echo "  theme:     $(readlink -f ~/.local/state/omarchy/current/theme 2>/dev/null || echo 'NOT LINKED')"
echo "  background: $(readlink -f ~/.local/state/omarchy/current/background 2>/dev/null || echo 'NOT LINKED')"
echo "  hyprland:  $(command -v Hyprland || command -v hyprland || echo 'NO')"
echo "  omarchy-shell: $(command -v omarchy-shell || echo 'NO')"
echo "  terminal:  $(command -v xdg-terminal-exec || echo 'NO')"
echo ""
echo "==> [stage3] COMPLETED"
__PAYLOAD_PROVISION_STAGE3_SH__
chmod +x "$W/provision/stage3.sh"

mkdir -p "$W/provision"
cat > "$W/provision/repair.sh" <<'__PAYLOAD_PROVISION_REPAIR_SH__'
#!/bin/sh
# Reopens the system already installed on /dev/vda and runs a script inside the
# chroot, without repartitioning or downloading anything. For iterating after a
# one-off failure.
set -eu
PROV=/media/prov
log() { echo ""; echo "==> [repair] $*"; }
trap 'rc=$?; [ "$rc" -ne 0 ] && echo "TOK_REPAIR_$rc"' EXIT

log "kernel modules"
# Mounting btrfs/vfat only needs the kernel module, not the userspace tools:
# this stage does NOT depend on having a network.
for m in btrfs vfat fat nls_cp437 nls_iso8859-1 nls_utf8 crc32c-generic xxhash_generic; do
  modprobe "$m" 2>/dev/null || true
done
grep -qw btrfs /proc/filesystems || { echo "!! the live kernel does not support btrfs"; exit 1; }
echo "  filesystems: $(tr '\n' ' ' < /proc/filesystems | tr -s ' ')"

log "network (best-effort, purely for convenience)"
ip link set eth0 up 2>/dev/null || true
udhcpc -i eth0 -q -n -t 8 >/dev/null 2>&1 || true
ip -4 addr show eth0 2>/dev/null | grep -o 'inet [0-9.]*' || echo "  (no network; continuing anyway)"

log "mounting the installed system"
umount -R /mnt 2>/dev/null || true
if mount -t btrfs -o rw,noatime,compress=zstd:3,subvol=@ /dev/vda2 /mnt 2>/dev/null; then
  mount -t btrfs -o rw,noatime,compress=zstd:3,subvol=@home /dev/vda2 /mnt/home
else
  mount -t ext4 /dev/vda2 /mnt
fi
mount -t vfat /dev/vda1 /mnt/boot
for d in proc sys dev run tmp; do mkdir -p "/mnt/$d"; done
mount -t proc none /mnt/proc
mount -t sysfs none /mnt/sys
mount --rbind /dev /mnt/dev
mount --make-rslave /mnt/dev
mount -t tmpfs none /mnt/run
mount -t tmpfs -o size=4G none /mnt/tmp
mkdir -p /mnt/dev/pts && mount -t devpts none /mnt/dev/pts 2>/dev/null || true
rm -f /mnt/etc/resolv.conf
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /mnt/etc/resolv.conf
df -h /mnt /mnt/boot

log "running $FIXSCRIPT inside the chroot"
mkdir -p /mnt/root/prov
cp "$PROV/$FIXSCRIPT" /mnt/root/prov/
[ -f "$PROV/config.env" ] && cp "$PROV/config.env" /mnt/root/prov/
[ -f "$PROV/extras.sh" ] && cp "$PROV/extras.sh" /mnt/root/prov/omarchy-arm-extras
[ -f "$PROV/armsync.sh" ] && cp "$PROV/armsync.sh" /mnt/root/prov/10-arm-sync
[ -f "$PROV/clipbrd.sh" ] && cp "$PROV/clipbrd.sh" /mnt/root/prov/omarchy-arm-clipboard
[ -f "$PROV/vdagent.py" ] && cp "$PROV/vdagent.py" /mnt/root/prov/omarchy-arm-vdagent
[ -f "$PROV/share.sh" ] && cp "$PROV/share.sh" /mnt/root/prov/omarchy-arm-share
[ -f "$PROV/user.sh" ] && cp "$PROV/user.sh" /mnt/root/prov/omarchy-arm-user
[ -f "$PROV/fsinfo.env" ] && cp "$PROV/fsinfo.env" /mnt/root/prov/
[ -f "$PROV/stage3.sh" ] && cp "$PROV/stage3.sh" /mnt/root/prov/
[ -f "$PROV/packages-core.txt" ] && cp "$PROV/packages-core.txt" /mnt/root/prov/
[ -f "$PROV/packages-extra.txt" ] && cp "$PROV/packages-extra.txt" /mnt/root/prov/
chmod +x /mnt/root/prov/*.sh
set +e
chroot /mnt /bin/bash "/root/prov/$FIXSCRIPT"
rc=$?
set -e

# The working directory must not stay inside the system: every repair script
# from every pass would pile up in there.
log "removing /root/prov from the installed system"
ls /mnt/root/prov 2>/dev/null | tr '\n' ' '; echo
rm -rf /mnt/root/prov

log "unmounting"
sync
umount -R /mnt/tmp /mnt/run /mnt/dev /mnt/sys /mnt/proc 2>/dev/null || true
umount -R /mnt/boot 2>/dev/null || true
umount -R /mnt 2>/dev/null || umount -l /mnt
sync
echo "TOK_REPAIR_$rc"
trap - EXIT
exit $rc
__PAYLOAD_PROVISION_REPAIR_SH__
chmod +x "$W/provision/repair.sh"

mkdir -p "$W/provision"
cat > "$W/provision/sanitize.sh" <<'__PAYLOAD_PROVISION_SANITIZE_SH__'
#!/bin/bash
# Sanitization for distribution: strips everything that identifies the system
# and leaves a generic user. Runs as ROOT inside the chroot.
set -uo pipefail
# config.env is left inside the guest by stage1: it is the only channel the
# host has to tell us the build account. Without it, changing VM_USER made
# sanitization rename a user that does not exist.
[ -f /root/prov/config.env ] && . /root/prov/config.env
OLD="${DIST_OLD_USER:-${VM_USER:-}}"
NEW="${DIST_NEW_USER:-omarchy}"
[ -n "$OLD" ] || { echo "sanitize: no idea which user to start from" >&2; exit 1; }
getent passwd "$OLD" >/dev/null || { echo "sanitize: user '$OLD' does not exist" >&2; exit 1; }
# NEW is checked too, and not only for existence: it is pasted into about
# fifteen paths below, several of them arguments to `rm -rf` running as root.
# A value like '../../etc' would have walked straight out of /home. The caller
# validates it as well; this is the copy that runs with the power to do damage.
case "$NEW" in
  *[!a-z0-9_-]*|"" ) echo "sanitize: '$NEW' is not a valid account name" >&2; exit 1 ;;
  [!a-z_]* )         echo "sanitize: '$NEW' must start with a letter" >&2; exit 1 ;;
esac
log()  { echo ""; echo "==> $*"; }
warn() { echo "!!  $*" >&2; }

log "1/10 detaching /usr/share/omarchy from the user's home"
# It used to be a symlink to /home/<user>/.local/share/omarchy, which ties the
# system to that account. It becomes a real directory (as the pacman package
# would leave it) and the home now points at that instead.
if [ -L /usr/share/omarchy ]; then
  TARGET=$(readlink -f /usr/share/omarchy)
  rm -f /usr/share/omarchy
  # Without set -e, a half-finished cp (typically a full disk: we have just
  # duplicated the tree) did not stop the rm -rf below. The original was
  # deleted and an incomplete /usr/share/omarchy was left behind: a desktop
  # with no themes and no commands, with the phase reporting OK. The original
  # is now removed only once the copy is complete.
  # The rollback has to leave the system EXACTLY as it was, or the next
  # attempt finds /usr/share/omarchy already turned into a half-built
  # directory, skips this whole block (the guard is [ -L ... ]) and calls the
  # image good. That is why the partial copy is deleted before the link is
  # restored: 'ln -sfn' onto a real directory creates the link INSIDE it.
  roll_back() {
    warn "$1"
    rm -rf /usr/share/omarchy
    ln -sfn "$TARGET" /usr/share/omarchy
    exit 1
  }
  cp -a "$TARGET" /usr/share/omarchy \
    || roll_back "could not copy $TARGET to /usr/share/omarchy"
  chown -R root:root /usr/share/omarchy
  N_ORIGINAL=$(find "$TARGET" -mindepth 1 | wc -l)
  N_COPY=$(find /usr/share/omarchy -mindepth 1 | wc -l)
  [ "$N_COPY" -ge "$N_ORIGINAL" ] \
    || roll_back "the copy came out incomplete ($N_COPY of $N_ORIGINAL entries)"
  rm -rf "$TARGET"
  echo "  /usr/share/omarchy is now a real directory ($(du -sh /usr/share/omarchy | cut -f1), $N_COPY entries)"
fi

log "2/10 renaming the user $OLD -> $NEW"
if id -u "$OLD" >/dev/null 2>&1; then
  pkill -u "$OLD" 2>/dev/null || true
  usermod -l "$NEW" -d "/home/$NEW" -m "$OLD"
  groupmod -n "$NEW" "$OLD" 2>/dev/null || true
  echo "$NEW:$NEW" | chpasswd
  echo "root:$NEW"  | chpasswd
fi
id "$NEW"
# the user's home points at the system tree
install -d -o "$NEW" -g "$NEW" "/home/$NEW/.local/share"
rm -rf "/home/$NEW/.local/share/omarchy"
ln -sfn /usr/share/omarchy "/home/$NEW/.local/share/omarchy"
chown -h "$NEW:$NEW" "/home/$NEW/.local/share/omarchy"

log "3/10 SDDM: autologin as the generic user"
# The session name is READ, not assumed. stage2 deliberately falls back to
# hyprland-uwsm when omarchy.desktop is absent, so hardcoding "omarchy" here
# names a session that may not exist, and the two files then disagree.
#
# The ordering claim that used to sit here was backwards, and it matters enough
# to record. It said this file "sorts AFTER the one stage2 wrote". It does not:
# stage2 writes /etc/sddm.conf.d/autologin.conf, this writes 20-autologin.conf,
# and 2 sorts before a. SDDM reads the directory alphabetically
# (QDir::LocaleAware) and each file's setValue overwrites the last, so stage2's
# file is the one that decides -- the hardcoded value here was being overridden,
# not winning.
#
# Which means this cannot have been the cause of issue #2 either. Reading the
# name is still right: two files disagreeing about the session is a trap
# whichever of them wins, and the guest-check assertion below refuses an image
# whose autologin names a session nobody installed. But the report on #2 --
# a password accepted, a black screen, and the greeter again -- has no
# confirmed cause in this repository. The keyboard layout offered there cannot
# produce it either: a wrong password was rejected immediately in the same
# report, so the credentials were accepted -- and the Spanish and US layouts
# place every letter of "omarchy" in the same position anyway, both being
# QWERTY, so switching between them changes nothing anyone types.
SESSION_NAME=omarchy
if [ ! -f /usr/local/share/wayland-sessions/omarchy.desktop ] \
   && [ ! -f /usr/share/wayland-sessions/omarchy.desktop ]; then
  SESSION_NAME=$(grep -h '^Session=' /etc/sddm.conf.d/*.conf 2>/dev/null | tail -1 | cut -d= -f2)
  [ -n "$SESSION_NAME" ] || SESSION_NAME=hyprland-uwsm
  warn "omarchy.desktop is not installed; autologin will name '$SESSION_NAME'"
fi
cat > /etc/sddm.conf.d/20-autologin.conf <<EOF
[Autologin]
User=$NEW
Session=$SESSION_NAME
EOF
grep -rl "$OLD" /etc/sddm.conf.d/ 2>/dev/null | while read -r f; do sed -i "s/\b$OLD\b/$NEW/g" "$f"; done
cat /etc/sddm.conf.d/20-autologin.conf

log "4/10 credentials and keys"
rm -rf "/home/$NEW/.ssh"
rm -f /etc/ssh/ssh_host_*        # they regenerate themselves on first boot
systemctl disable sshd.service 2>/dev/null || true
rm -f /etc/systemd/system/multi-user.target.wants/sshd.service
rm -f /etc/sudoers.d/99-fix /etc/sudoers.d/99-install
rm -rf "/home/$NEW/.gnupg" "/home/$NEW/.local/share/keyrings" "/home/$NEW/.password-store"
echo "  sshd: $(systemctl is-enabled sshd 2>&1)"

log "4b/10 the resolver the build used"
# stage1 writes nameservers into the chroot so the build can resolve anything.
# They are the BUILD's resolvers, not the recipient's, and every image shipped
# so far carried them. NetworkManager rewrites this file on first boot, so
# clearing it costs nothing and stops the image asserting a DNS choice nobody
# made. The invariant below checks it stayed clear.
: > /etc/resolv.conf
echo "  /etc/resolv.conf emptied ($(wc -c < /etc/resolv.conf) bytes)"

log "5/10 machine identity"
: > /etc/machine-id
rm -f /var/lib/dbus/machine-id
ln -sf /etc/machine-id /var/lib/dbus/machine-id
rm -f /etc/hostname; echo omarchy > /etc/hostname
cat > /etc/hosts <<'EOF'
127.0.0.1   localhost
::1         localhost
127.0.1.1   omarchy.localdomain omarchy
EOF

log "6/10 personal identity (git, histories, cache)"
rm -f "/home/$NEW/.gitconfig" "/home/$NEW/.config/git/config"
rm -f "/home/$NEW/.bash_history" "/home/$NEW/.zsh_history" "/home/$NEW/.local/share/fish/fish_history"
rm -rf "/home/$NEW/.cache" "/home/$NEW/.local/state/omarchy/first-run.log"
rm -rf "/home/$NEW/.local/share/omarchy-"* 2>/dev/null || true
rm -rf "/home/$NEW/shots" "/home/$NEW"/*.sh "/home/$NEW/config.env" 2>/dev/null || true
# NetworkManager: drop saved wifi networks
rm -f /etc/NetworkManager/system-connections/* 2>/dev/null || true

log "7b/10 proprietary apps out of the distributable image"
# These get installed with omarchy-arm-extras on the end user's own machine.
# Packing them into a .zip that gets redistributed would mean redistributing
# third-party binaries, so they are removed even if the source VM had them.
for pkg in 1password 1password-cli typora localsend-bin google-chrome obsidian-bin; do
  pacman -Q "$pkg" >/dev/null 2>&1 && { pacman -Rns --noconfirm "$pkg" >/dev/null 2>&1 && echo "  removed $pkg"; }
done
for d in /opt/1Password /opt/obsidian /opt/typora; do
  [ -e "$d" ] && { rm -rf "$d"; echo "  removed $d"; }
done
rm -f /usr/local/bin/obsidian /usr/local/share/applications/obsidian.desktop 2>/dev/null || true
# Removing /opt/1Password leaves its /usr/bin links pointing at nothing. The
# same oversight as always: a text sweep does not see where a link points.
# read -r, not `for l in $(find ...)`: a name with a space became two tokens,
# and this loop removes files as root.
find /usr/bin /usr/local/bin -maxdepth 1 -xtype l -print0 2>/dev/null |
while IFS= read -r -d "" l; do
  case "$(readlink "$l")" in
    /opt/1Password/*|/opt/obsidian/*|/opt/typora/*)
      rm -f "$l"; echo "  dangling link removed: $l" ;;
  esac
done
# The traces they leave when installed: if Chrome goes, so must the shortcut
# and the Spotify web app launcher, both of which invoke it. Otherwise the
# image ships a SUPER+SHIFT+M pointing at a binary that is not there.
BIND="/home/$NEW/.config/hypr/bindings.lua"
if [ -f "$BIND" ] && grep -q "open.spotify.com" "$BIND"; then
  sed -i '/^-- Spotify has no native aarch64 client/,/^o.bind("SUPER + SHIFT + M", "Spotify"/d' "$BIND"
  sed -i '/open\.spotify\.com/d' "$BIND"
  echo "  removed the SUPER+SHIFT+M shortcut for the Spotify web app"
fi
rm -f "/home/$NEW/.local/share/applications/Spotify.desktop" \
      "/home/$NEW/.local/share/applications/spotify.desktop" 2>/dev/null || true
rm -rf "/home/$NEW/.local/share/omarchy/webapps" 2>/dev/null || true
echo "  (reinstall them with: omarchy-arm-extras)"

log "7c/10 slimming: what was only needed to build"
# Building the tools leaves whole toolchains behind (the .NET SDK alone is
# 425 MiB) plus Rust and Go in the home directory. None of it is needed to use
# the image, and it accounts for ~2 GB of the zip.
# ONE transaction, and let pacman work out the order. Removed one at a time in
# the order written here, `dotnet-targeting-pack-bin` came before
# `aspnet-targeting-pack-bin`, which requires it -- so pacman refused, the `&&`
# swallowed the refusal, no line was printed, and the package shipped. It is in
# the image that was packaged: `pacman -Q` on it returns
# dotnet-targeting-pack-bin 10.0.11.sdk400-1. About 51 MiB of .NET reference
# assemblies that exist only to compile against.
SLIM=()
for p in dotnet-sdk-bin aspnet-targeting-pack-bin dotnet-targeting-pack-bin; do
  pacman -Q "$p" >/dev/null 2>&1 && SLIM+=("$p")
done
if [ "${#SLIM[@]}" -gt 0 ]; then
  if pacman -Rns --noconfirm "${SLIM[@]}" >/dev/null 2>&1; then
    echo "  removed ${SLIM[*]}"
  else
    # Not silent this time. A refusal here is why the last image shipped 51 MiB
    # it did not need, and the invariant further down now fails on it.
    echo "  !! could not remove ${SLIM[*]}"
    pacman -Rns --noconfirm "${SLIM[@]}" 2>&1 | tail -3 | sed 's/^/     /'
  fi
fi
# Omarchy 4 retires these four: quickshell is the bar, the menu, the OSD and
# the notification daemon. mako additionally steals
# org.freedesktop.Notifications through D-Bus activation and leaves
# notifications unthemed. They should not be installed at all, but if a future
# version of the list brings them back, out they go.
for p in mako swayosd walker elephant; do
  pacman -Q "$p" >/dev/null 2>&1 && { pacman -Rns --noconfirm "$p" >/dev/null 2>&1 && echo "  retired $p"; }
done
rm -rf "/home/$NEW/.config/mako" "/home/$NEW/.config/walker" "/home/$NEW/.config/swayosd"
rm -f  /usr/local/bin/walker
orph=$(pacman -Qdtq 2>/dev/null | tr '\n' ' ')
[ -n "${orph// /}" ] && { echo "  orphans: $orph"; pacman -Rns --noconfirm $orph >/dev/null 2>&1; }
rm -rf "/home/$NEW/.cargo" "/home/$NEW/go" "/home/$NEW/.rustup" "/home/$NEW/.npm" 2>/dev/null
# This line used to print a missing-package marker and carry straight on to
# SANITIZE_OK: an echo dressed as a check, five lines after the orphan sweep
# that could have removed the very thing it names. It is a real invariant now,
# down in the block that can fail.
echo "  desktop packages: $(for p in hyprland quickshell sddm; do printf '%s ' "$(pacman -Q "$p" 2>/dev/null | awk '{print $1"-"$2}' || echo "MISSING-$p")"; done)"

log "7d/10 slimming: what a VM cannot possibly need"
# Measured on a real image: 675 MiB of firmware for hardware that cannot exist
# in a QEMU VM with virtio devices. linux-firmware is deliberately not
# installed, but the per-vendor splits come in as dependencies.
FW=$(pacman -Qq 2>/dev/null | grep -E '^linux-firmware-(intel|nvidia|amdgpu|atheros|broadcom|realtek|mediatek|marvell|qcom|qlogic|liquidio|bnx2x|mellanox|nfp|other)$' | tr '\n' ' ')
if [ -n "${FW// /}" ]; then
  echo "  firmware for absent hardware: $FW"
  # -Rdd: the splits are claimed by the linux-firmware metapackage, which is
  # not needed either. If anything objects, leave it as it is and break
  # nothing.
  pacman -Rdd --noconfirm $FW linux-firmware >/dev/null 2>&1 \
    && echo "  removed" || echo "  (could not be removed; leaving them)"
fi
# Documentation and manuals: 469 MiB. This is an image for trying out a
# desktop, not a server where you would sit and read man pages. Omarchy's own
# .md files are NOT touched.
for d in /usr/share/doc /usr/share/man /usr/share/info /usr/share/gtk-doc; do
  [ -d "$d" ] && { echo "  $d: $(du -shx "$d" 2>/dev/null | cut -f1)"; rm -rf "$d"; }
done
mkdir -p /usr/share/man /usr/share/doc
echo "  usage after the trim: $(df -h / | awk 'NR==2{print $3}')"

log "7/10 system logs and caches"
rm -rf /var/log/journal/* /var/log/omarchy* /var/log/pacman.log
find /var/log -type f -name "*.log" -delete 2>/dev/null || true
rm -rf /var/cache/pacman/pkg/* /var/tmp/* /tmp/* 2>/dev/null || true
# CAREFUL: /root/prov is NOT deleted here. Steps 8a and 8b read the update
# hook and the optional-app installer from it; deleting it earlier left the
# image without either of them, silently. repair.sh removes it on the way out
# of the chroot, which is where it belongs.
rm -rf /root/.bash_history /root/.cache 2>/dev/null || true
rm -f /root/STAGE2_OK 2>/dev/null || true
# stage2 writes this when a package fails to install. On an image that gets
# handed to someone else, it tells the recipient what failed for the builder.
rm -f /root/failed-packages.txt 2>/dev/null || true
# The verify phase boots the VM before sanitizing, and that boot leaves a
# random seed and a credentials secret behind: identical in every copy.
rm -f /var/lib/systemd/random-seed /var/lib/systemd/credential.secret 2>/dev/null || true
: > /var/log/wtmp 2>/dev/null || true
: > /var/log/btmp 2>/dev/null || true
: > /var/log/lastlog 2>/dev/null || true

log "8/10 notice for the recipient"
# NOT a quoted heredoc any more. These two lines named "omarchy" literally
# while the account and its password both come from $NEW, which is a
# questionnaire answer: with DIST_NEW_USER=arch the image's own motd and the
# README on the desktop documented an account that does not exist, and the real
# password appeared nowhere. Autologin still worked, so the failure surfaced at
# the first sudo, the lock screen or a reboot -- the worst possible moments to
# discover the only credentials you were given are wrong.
cat > /etc/motd <<EOF

  Omarchy on Arch Linux ARM (aarch64) - a UTM image for Apple Silicon

  User: $NEW   Password: $NEW   (root too)

  >> CHANGE THE PASSWORD NOW:  passwd

  Keys: the Mac's Option key acts as SUPER.
        Option+Space  Omarchy menu      Option+Return  terminal

  Missing 1Password, Obsidian, Typora, Spotify or LocalSend?
  They are not inside for licensing reasons, but all have official ARM64
  builds:

      omarchy-arm-extras --list     see what it can install
      omarchy-arm-extras            interactive menu

EOF
install -d -o "$NEW" -g "$NEW" "/home/$NEW/Desktop"
# If anything was compiled during this build, the image says so on the way in.
# The guard is `grep -qvE '^#|^[[:space:]]*$'`, NOT `grep -qv '^#'`: a header
# plus the single trailing blank line makes the latter return 0, so a build that
# correctly compiled nothing would ship a motd claiming that it had.
HYPR_REC=/usr/local/share/omarchy-arm/built-from-source.txt
if [ -f "$HYPR_REC" ] && grep -qvE '^#|^[[:space:]]*$' "$HYPR_REC"; then
  _when=$(grep -vE '^#|^[[:space:]]*$' "$HYPR_REC" | head -1 | cut -f7)
  # The names come from the record, field 1, not from a fixed string.
  #
  # This used to read "Hyprland and hyprtoolkit ... were COMPILED", whatever the
  # build had actually compiled. Once Arch Linux ARM shipped a hyprtoolkit
  # that pacman could install, only hyprland was built here -- and every login was still told
  # both had been, contradicted by the very file the next line points at.
  _names=$(grep -vE '^#|^[[:space:]]*$' "$HYPR_REC" | cut -f1 | sort -u | tr '\n' ' ')
  _names=${_names% }
  # "a b c" -> "a, b and c", with a loop rather than a chain of sed expressions.
  # The chain was tried first: BSD sed rejects the `2g` flag it needed, and the
  # version that parsed returned an EMPTY string, which would have shipped a
  # motd naming no packages at all. A counter cannot get that wrong.
  _total=0; for _w in $_names; do _total=$((_total + 1)); done
  _list=""; _i=0
  for _w in $_names; do
    _i=$((_i + 1))
    if   [ "$_i" -eq 1 ];       then _list="$_w"
    elif [ "$_i" -eq "$_total" ]; then _list="$_list and $_w"
    else                             _list="$_list, $_w"
    fi
  done
  _names="$_list"
  if [ "$_total" -eq 1 ]; then _verb="was"; _it="it"
  else                         _verb="were"; _it="them"
  fi
  cat >> /etc/motd <<MOTDEOF

  $_names in this image $_verb COMPILED during the build, on
  ${_when%T*}, from Arch Linux's own recipes, because Arch Linux ARM could not
  install $_it. See /usr/local/share/omarchy-arm/built-from-source.txt
  and run: omarchy-arm-hypr-local

MOTDEOF
  echo "  motd records the locally compiled packages"
  # Only a warning here: ok_ and bad do not exist yet at this point in the file,
  # and calling them would have printed "command not found" while leaving
  # FAILURES untouched -- a check that cannot fail, which is the one thing this
  # script is not allowed to contain. The invariant that can stop the image is
  # in the block at the end, where those two are defined.
  [ -x /usr/local/bin/omarchy-arm-hypr-local ] \
    || warn "the motd points at omarchy-arm-hypr-local, which is not installed"
fi
cp /etc/motd "/home/$NEW/Desktop/README.txt"
chown "$NEW:$NEW" "/home/$NEW/Desktop/README.txt"

log "8a/10 update hook for ARM"
# omarchy-update-dev does not update the tree when OMARCHY_PATH is
# /usr/share/omarchy, which is our case: without this hook Omarchy freezes.
if [ -f /root/prov/10-arm-sync ]; then
  install -Dm755 /root/prov/10-arm-sync "/home/$NEW/.config/omarchy/hooks/post-update.d/10-arm-sync"
  chown -R "$NEW:$NEW" "/home/$NEW/.config/omarchy/hooks" 2>/dev/null || true
  echo "  post-update.d/10-arm-sync"
fi
# The checkout must not get dirtied by permission changes, or the pull fails
git -C /usr/share/omarchy config core.fileMode false 2>/dev/null || true
git -C /usr/share/omarchy checkout -- . 2>/dev/null || true
echo "  clean checkout: $(git -C /usr/share/omarchy status --porcelain 2>/dev/null | wc -l) files"

log "8b/10 optional-app installer"
# repair.sh copies extras.sh as omarchy-arm-extras, but if that copy did not
# happen the whole block was skipped in silence and the image shipped without
# the menu entry. Both names are accepted, and a missing one is reported.
EXTRAS_SRC=""
for c in /root/prov/omarchy-arm-extras /root/prov/extras.sh; do
  [ -f "$c" ] && { EXTRAS_SRC="$c"; break; }
done
if [ -n "$EXTRAS_SRC" ]; then
  install -Dm755 "$EXTRAS_SRC" /usr/local/bin/omarchy-arm-extras
  install -Dm644 /dev/stdin /usr/local/share/applications/omarchy-arm-extras.desktop <<'DESK'
[Desktop Entry]
Name=Install missing apps (ARM)
Comment=1Password, Obsidian, Typora, LocalSend, Chrome, OBS, Pinta
Exec=xdg-terminal-exec omarchy-arm-extras
Icon=system-software-install
Terminal=false
Type=Application
Categories=System;PackageManager;
DESK
  chown "$NEW:$NEW" /usr/local/share/applications/omarchy-arm-extras.desktop 2>/dev/null || true
  echo "  /usr/local/bin/omarchy-arm-extras + menu entry"
else
  warn "the optional app installer was not on the ISO: the image will ship without it"
fi

# The image must not ship the builder's keyboard. stage3 writes
# kb_layout = "$VM_XKB" into the user's input.lua, and nothing reset it: every
# image published so far went out with a Spanish layout. On any other keyboard
# the symbols move, and the trap closes on itself -- a user reported losing two
# and a half hours because he could not type ':' in nvim to edit the very file
# that sets the layout, and another could not log in because his QWERTZ 'y'
# typed 'z' in the password.
#
# 'us' is the neutral default. kb_options is left alone so
# altwin:swap_lalt_lwin (Option = SUPER on a Mac) keeps working.
log "8c/10 neutral keyboard layout for distribution"
INPUT="/home/$NEW/.config/hypr/input.lua"
if [ -f "$INPUT" ]; then
  sed -i 's/^\([[:space:]]*kb_layout[[:space:]]*=[[:space:]]*\)"[^"]*"/\1"us"/' "$INPUT"
  echo "  input.lua: $(grep -o 'kb_layout[^,]*' "$INPUT" | head -1)"
else
  echo "  !! $INPUT not found: the image would ship the builder's layout"
fi
printf 'KEYMAP=us\n' > /etc/vconsole.conf
echo "  /etc/vconsole.conf: KEYMAP=us"

# The builder's timezone must not travel either. stage2 writes VM_TIMEZONE into
# /etc/localtime, VM_TIMEZONE defaults to whatever the build host has, and
# nothing reset it: every image published so far went out on Europe/Madrid.
# Reported by mphaxise in #14, and it is the same defect as the layout above --
# the maintainer's own configuration baked into an image for strangers, showing
# up as nothing more alarming than a clock that is wrong.
#
# UTC is the neutral default; the user sets theirs with
# 'sudo timedatectl set-timezone <zone>'.
log "8d/10 neutral timezone for distribution"
ln -sf /usr/share/zoneinfo/UTC /etc/localtime
echo "  /etc/localtime -> $(readlink /etc/localtime)"

log "9/10 checking nothing is still tied to $OLD"
echo "  references in /etc:"; grep -rl "\b$OLD\b" /etc 2>/dev/null | head -5 || echo "    none"
echo "  home:"; ls -ld "/home/$NEW"; ls /home/
# `find | head || echo` is dead: find returns 0 when it matches nothing and so
# does head, so the reassuring branch could only be reached by find ITSELF
# erroring -- it printed "all correct" exactly when the check had not run. The
# line above it works only because grep, unlike find, exits 1 on no match.
STRAY=$(find /home/$NEW -maxdepth 2 ! -user "$NEW" 2>/dev/null | head -3)
if [ -n "$STRAY" ]; then
  echo "  owner of stray files:"; printf '%s\n' "$STRAY" | sed 's/^/    /'
else
  echo "  owner of stray files:    none"
fi

log "orphan packages"
# Build dependencies left behind by makepkg -s, and firmware for hardware a VM
# does not have. If they stay, the user's VERY FIRST update prompts them about
# it, which is an odd welcome for a freshly installed image. `-Qtdq` lists only
# what was installed as a dependency and is no longer required by anything:
# removing it cannot break anything installed on purpose.
# The loop is because removing one can orphan the next.
for _round in 1 2 3 4; do
  mapfile -t ORPHANS < <(pacman -Qtdq 2>/dev/null || true)
  [ "${#ORPHANS[@]}" -gt 0 ] && [ -n "${ORPHANS[0]:-}" ] || break
  echo "  round $_round: ${ORPHANS[*]}"
  pacman -Rns --noconfirm "${ORPHANS[@]}" >/dev/null 2>&1 \
    || { warn "could not remove: ${ORPHANS[*]}"; break; }
done
echo "  orphans left:       $(pacman -Qtdq 2>/dev/null | wc -l)"

# The logs, again, and the git reflogs.
#
# Step 7 wipes /var/log at the top, and everything after it that touches pacman
# writes the log straight back: the orphan sweep, the .NET slimming, every
# `pacman -Rns` above. The shipped image therefore carried a /var/log/pacman.log
# describing its own sanitisation, in a step whose own heading says the logs are
# gone. Wiped here instead, after the last transaction.
#
# And /usr/share/omarchy/.git/logs, which nothing in this project has ever
# touched. Reflogs record who did each operation, so the clone made during the
# build leaves an identity in a file that ships to strangers. They are local
# bookkeeping: `omarchy-update` pulls perfectly well without them.
log "9b/10 logs written after the wipe, and the git reflogs"
rm -rf /var/log/journal/* /var/log/omarchy* /var/log/pacman.log
find /var/log -type f -name "*.log" -delete 2>/dev/null || true
rm -rf /usr/share/omarchy/.git/logs
echo "  /var/log cleared again ($(find /var/log -type f | wc -l | tr -d ' ') files left)"
echo "  omarchy git reflogs: $([ -d /usr/share/omarchy/.git/logs ] && echo STILL THERE || echo gone)"

log "10/10 freeing unused space (so it compresses better)"
sync
fstrim -av 2>&1 | head -3 || true
echo ""
log "usermod backup files (they carry the old username and hash)"
rm -f /etc/passwd- /etc/shadow- /etc/group- /etc/gshadow-
# NOTE: this is not the last word. The chfn further down changes the GECOS
# field, and shadow-utils writes /etc/passwd- from the old file every time the
# passwd database changes -- so the file comes back, carrying the builder's
# real name. It is removed again after that, below.
log "subuid/subgid"
sed -i "s/^$OLD:/$NEW:/" /etc/subuid /etc/subgid 2>/dev/null || true
cat /etc/subuid /etc/subgid 2>/dev/null

log "final sweep for references to $OLD"
echo "  /etc:"; grep -rl "\b$OLD\b" /etc 2>/dev/null || echo "    none"
echo "  /home:"; grep -rl "\b$OLD\b" /home/$NEW/.config /home/$NEW/.bashrc 2>/dev/null | head -5 || echo "    none"
echo "  /usr/local/bin:"; grep -rl "\b$OLD\b" /usr/local/bin 2>/dev/null | head -5 || echo "    none"
echo "  broken links in /usr/bin: $(find /usr/bin -xtype l 2>/dev/null | wc -l)"
echo "  /usr/share/omarchy (must not point into /home):"; ls -ld /usr/share/omarchy

log "system coherence"
echo "  passwd: $(getent passwd $NEW)"
echo "  home:   $(ls -ld /home/$NEW | awk '{print $3, $4, $9}')"
echo "  symlink omarchy: $(readlink /home/$NEW/.local/share/omarchy)"
echo "  autologin: $(grep -h User= /etc/sddm.conf.d/*.conf 2>/dev/null | tr '\n' ' ')"
echo "  omarchy binaries: $(find /usr/bin -maxdepth 1 -name 'omarchy-*' | wc -l) in /usr/bin"
echo "  ttfx: $(command -v ttfx || echo NO)"
echo "  migrations sealed:   $(ls -1 /home/$NEW/.local/state/omarchy/migrations 2>/dev/null | wc -l)"
sync
echo ""
log "Nautilus/GTK bookmarks pointing at the old home"
for f in /home/$NEW/.config/gtk-3.0/bookmarks /home/$NEW/.config/gtk-4.0/bookmarks; do
  [ -f "$f" ] && { sed -i "s#/home/$OLD#/home/$NEW#g" "$f"; echo "  $f:"; cat "$f"; }
done

log "real name in passwd (it shows in the greeter)"
chfn -f "Omarchy" "$NEW" 2>/dev/null || usermod -c "Omarchy" "$NEW"
getent passwd "$NEW"
# And now the backup that the line above just recreated. shadow-utils rewrites
# /etc/passwd- from the previous contents on every change, so the file deleted
# in step 10 came straight back holding `<user>:x:1000:1000:<the builder's real
# name>`. Nothing downstream could see it: the sweeps grep for the old
# USERNAME, and this line carries the new one; the filename check matches names
# containing the old user, and "passwd-" does not. It was the one surviving
# copy of the builder's identity in the distributed image.
rm -f /etc/passwd- /etc/shadow- /etc/group- /etc/gshadow-

log "user-dirs with absolute paths"
for f in /home/$NEW/.config/user-dirs.dirs; do
  [ -f "$f" ] && sed -i "s#/home/$OLD#/home/$NEW#g" "$f"
done

log "symlinks pointing at the old home"
# grep -rl only looks at file CONTENT: a symlink's target is not content, so
# the text sweep declares them clean. Omarchy stores the active theme and
# wallpaper as links (~/.local/state/omarchy/current/{theme,background}), so a
# dangling link leaves the desktop grey and unstyled with no visible error.
mapfile -t BADLINKS < <(find /home/$NEW /etc /usr/bin /usr/local /opt -xdev -type l \
  -lname "*/home/$OLD/*" 2>/dev/null)
echo "  found: ${#BADLINKS[@]}"
for l in "${BADLINKS[@]:-}"; do
  [ -n "$l" ] || continue
  tgt=$(readlink "$l")
  ln -sfn "${tgt//\/home\/$OLD\//\/home\/$NEW\/}" "$l"
  echo "  $l -> $(readlink "$l")"
done
chown -h $NEW:$NEW "${BADLINKS[@]:-/home/$NEW}" 2>/dev/null || true

log "final sweep"
echo "  /etc:   $(grep -rl "\b$OLD\b" /etc 2>/dev/null | wc -l) matches"
echo "  /home:  $(grep -rl "\b$OLD\b" /home/$NEW/.config /home/$NEW/.bashrc /home/$NEW/.bash_profile 2>/dev/null | wc -l) matches"
echo "  links to /home/$OLD: $(find /home/$NEW /etc /usr/bin /usr/local /opt -xdev -type l -lname "*/home/$OLD/*" 2>/dev/null | wc -l)"
echo "  broken links in the home: $(find /home/$NEW -xdev -type l ! -exec test -e {} \; -print 2>/dev/null | wc -l)"
echo "  broken links in /usr/bin: $(find /usr/bin -xtype l 2>/dev/null | wc -l)"
echo "  active background: $(readlink -f /home/$NEW/.local/state/omarchy/current/background 2>/dev/null || echo NONE)"
# ttfx is built from source inside the VM, and the binary keeps the build path
# in its debug info: /home/<builder>/... That is exactly what this phase exists
# to remove, so it gets stripped rather than declared harmless, which is what
# used to happen.
for b in /usr/local/bin/ttfx /usr/local/bin/omarchy-arm-vdagent; do
  [ -f "$b" ] || continue
  case "$(file -b "$b" 2>/dev/null)" in
    *ELF*) strip --strip-unneeded "$b" 2>/dev/null || true ;;
  esac
done
# Same trap as the sweep below: `strings | grep -q` under pipefail returns 141
# on a match, so this could only ever take the else branch and print a true
# sentence for a false reason.
if [ -f /usr/local/bin/ttfx ] && LC_ALL=C grep -qa "$OLD" /usr/local/bin/ttfx; then
  echo "  ttfx: STILL mentions '$OLD' after the strip"
else
  echo "  ttfx: no trace of the build account"
fi

log "final state for distribution"
echo "  user:       $(getent passwd $NEW | cut -d: -f1,5,6)"
echo "  autologin:  $(grep -h User= /etc/sddm.conf.d/*.conf 2>/dev/null | sort -u | tr '\n' ' ')"
echo "  sshd:       $(systemctl is-enabled sshd 2>&1)"
echo "  optional installer:  $(test -x /usr/local/bin/omarchy-arm-extras && echo yes || echo MISSING)"
echo "  menu entry:          $(test -f /usr/local/share/applications/omarchy-arm-extras.desktop && echo yes || echo MISSING)"
echo "  machine-id: $(wc -c < /etc/machine-id) bytes (empty = regenerated)"
echo ""
echo "  WARNING: from here on the image must not be booted again. The first"
echo "  boot regenerates machine-id, the random seed and the logs, and those"
echo "  would be identical across every distributed copy. If it has to be"
echo "  booted to verify something, run this phase again afterwards."
echo "  host ssh keys:   $(ls /etc/ssh/ssh_host_* 2>/dev/null | wc -l) (0 = regenerated)"
echo "  hostname:   $(cat /etc/hostname)"
sync
fstrim -av 2>&1 | head -2 || true

# ─────────────────── invariants: this part CAN actually fail ────────────────
# Everything above was an `echo`: the script runs without -e and always ended
# on an echo, so its rc was 0 no matter what happened. repair.sh picked up that
# 0, the host saw TOK_REPAIR_0 and called the image clean. If usermod failed,
# an image went out carrying the builder's username and password.
log "invariants of the distributable image"
FAILURES=0
bad() { echo "  ✗ $*"; FAILURES=$((FAILURES+1)); }
ok_() { echo "  ✓ $*"; }

getent passwd "$NEW" >/dev/null && ok_ "user $NEW exists" || bad "no user $NEW exists"
if [ "$OLD" != "$NEW" ]; then
  getent passwd "$OLD" >/dev/null && bad "the build account ($OLD) is still there" \
                                  || ok_ "the build account no longer exists"
fi
[ -d /usr/share/omarchy ] && [ ! -L /usr/share/omarchy ] \
  && ok_ "/usr/share/omarchy is a real directory" \
  || bad "/usr/share/omarchy is not a real directory"

N_CMD=$(find /usr/bin -maxdepth 1 -name 'omarchy-*' | wc -l)
[ "$N_CMD" -ge 400 ] && ok_ "$N_CMD omarchy-* commands" || bad "only $N_CMD omarchy-* commands (expected >=400)"

N_DANGLING=$(find /usr/bin /usr/local/bin /home/"$NEW" -xdev -xtype l 2>/dev/null | wc -l)
[ "$N_DANGLING" -le 5 ] && ok_ "$N_DANGLING dangling links" || bad "$N_DANGLING dangling links"

# Filenames, not just content: the sweep above uses grep -rl, which looks
# inside files. A file that CARRIES the builder's name in its own path (mise
# keeps one per trusted directory) passed as clean and travelled inside the
# image.
if [ "$OLD" != "$NEW" ]; then
  # CAREFUL: as a WORD, never as a substring. With "*$OLD*" and VM_USER=dev
  # this matched /etc/udev and the rm -rf left the image without a single udev
  # rule; with VM_USER=arch it matched all of /home/omarchy. The build account
  # name is settable from the environment, so the pattern has to require $OLD
  # to appear delimited by something non-alphanumeric.
  RX_OLD=".*/([^/]*[^[:alnum:]])?$OLD([^[:alnum:]][^/]*)?"
  mapfile -t BY_NAME < <(find /home/"$NEW" /etc /usr/local /opt -xdev -mindepth 1 \
      -regextype posix-extended -regex "$RX_OLD" 2>/dev/null)
  if [ "${#BY_NAME[@]}" -gt 0 ] && [ -n "${BY_NAME[0]:-}" ]; then
    echo "  removing ${#BY_NAME[@]} file(s) whose NAME carries '$OLD':"
    for f in "${BY_NAME[@]}"; do echo "    $f"; rm -rf "$f"; done
  fi
  REMAINING=$(find /home/"$NEW" /etc /usr/local /opt -xdev -mindepth 1 \
      -regextype posix-extended -regex "$RX_OLD" 2>/dev/null | wc -l)
  [ "$REMAINING" -eq 0 ] && ok_ "no filename mentions $OLD" || bad "$REMAINING names still mention $OLD"
fi

# The clipboard: the five pieces that can break it.
[ -x /usr/local/bin/omarchy-arm-vdagent ] && ok_ "clipboard agent installed" || bad "/usr/local/bin/omarchy-arm-vdagent is missing"
# We are in a chroot here and the daemon is not running, so this checks the
# file that passes it the flag. On the booted image the process itself is
# checked, which is stronger (scripts/guest-check.sh).
grep -qs -- '-X' /etc/conf.d/spice-vdagentd \
  && ok_ "spice-vdagentd will get -X" || bad "spice-vdagentd without -X: the clipboard will not work"
[ -e /etc/systemd/system/spice-vdagentd.service.d/override.conf ] \
  && bad "the old spice-vdagentd override is still there" || ok_ "no old override left"
[ -e "/home/$NEW/.config/systemd/user/graphical-session.target.wants/omarchy-arm-vdagent.service" ] \
  && ok_ "agent enabled in the graphical session" \
  || bad "the agent was not enabled for $NEW"
if grep -vs -- '^[[:space:]]*--' "/home/$NEW/.config/hypr/autostart.lua" 2>/dev/null | grep -qs spice-vdagent; then
  bad "autostart.lua launches the stock agent: vdagentd will disconnect both"
else
  ok_ "autostart.lua does not launch the stock agent"
fi

[ "$(ls /etc/ssh/ssh_host_* 2>/dev/null | wc -l)" -eq 0 ] && ok_ "no ssh host keys" || bad "ssh host keys left behind"
# The build's own resolvers must not travel. Every image so far shipped the two
# public nameservers stage1 wrote for the chroot.
# The motd tells the user to run omarchy-arm-hypr-local whenever anything was
# compiled during the build. stage2's failure path for installing it is a bare
# `echo`, so the image can reach here carrying a notice that points at a
# command it does not have -- which makes it look broken at first login,
# exactly when it is trying to explain itself.
if grep -q 'omarchy-arm-hypr-local' /etc/motd 2>/dev/null; then
  [ -x /usr/local/bin/omarchy-arm-hypr-local ] \
    && ok_ "the motd points at omarchy-arm-hypr-local, and it is installed" \
    || bad "the motd tells the user to run omarchy-arm-hypr-local, which is not installed"
fi

# The builder's identity, in the one place every sweep in this file is blind
# to. shadow-utils rewrites /etc/passwd- on every change to the passwd
# database, so the chfn that neutralises the GECOS field puts the file back
# carrying the builder's real name. The sweeps look for the old USERNAME and
# this line has the new one; the filename check looks for names containing the
# old user and "passwd-" does not. Both checks below can go red on their own.
if [ -e /etc/passwd- ] || [ -e /etc/shadow- ] || [ -e /etc/group- ] || [ -e /etc/gshadow- ]; then
  bad "shadow-utils backup files are back in /etc: $(ls /etc/passwd- /etc/shadow- /etc/group- /etc/gshadow- 2>/dev/null | tr '\n' ' ')"
else
  ok_ "no shadow-utils backup files left in /etc"
fi
# VM_FULLNAME comes from config.env, which this script sources. Skipped when it
# is empty or already the neutral value, because then there is nothing to find
# and a check with nothing to look for is not a check.
if [ -n "${VM_FULLNAME:-}" ] && [ "${VM_FULLNAME:-}" != "Omarchy" ]; then
  if grep -rqs -- "$VM_FULLNAME" /etc/passwd /etc/passwd- /etc/shadow 2>/dev/null; then
    bad "the builder's real name is still in the passwd database"
  else
    ok_ "the builder's real name is nowhere in the passwd database"
  fi
fi

# The theme and its background, at the path quattro actually reads. stage3
# tolerates omarchy-theme-set failing, and the fallback used to write the
# Omarchy 3 path instead -- so an image could ship with no active theme at all
# while the build summary printed one, and nothing here or in guest-check ever
# asked. hyprpaper with no background is a desktop that comes up blank.
for _s in theme background; do
  if [ -e "/home/$NEW/.local/state/omarchy/current/$_s" ]; then
    ok_ "the active $_s resolves: $(readlink -f "/home/$NEW/.local/state/omarchy/current/$_s")"
  else
    bad "there is no active $_s under /home/$NEW/.local/state/omarchy/current"
  fi
done

# The session the greeter will start must exist as a file. A greeter that
# accepts the password and returns to itself is what issue #2 reported, and a
# named-but-absent session produces exactly that.
SESS=$(grep -h '^Session=' /etc/sddm.conf.d/*.conf 2>/dev/null | tail -1 | cut -d= -f2)
if [ -z "$SESS" ]; then
  bad "no Session= in /etc/sddm.conf.d: the greeter has nothing to start"
elif [ -f "/usr/local/share/wayland-sessions/$SESS.desktop" ] \
  || [ -f "/usr/share/wayland-sessions/$SESS.desktop" ]; then
  ok_ "the autologin session '$SESS' exists as a desktop file"
else
  bad "autologin names session '$SESS', and no such .desktop file is installed"
fi
[ ! -s /etc/resolv.conf ] && ok_ "no resolver baked into the image" \
  || bad "/etc/resolv.conf still carries the build's nameservers: $(tr '\n' ' ' < /etc/resolv.conf)"

# ---- the desktop itself. Promoted from an echo further up, and placed AFTER
# ---- the orphan sweep so it can actually catch that sweep removing something.
for _p in hyprland hyprtoolkit hyprland-guiutils hyprpaper quickshell sddm; do
  pacman -Q "$_p" >/dev/null 2>&1 && ok_ "$_p installed" || bad "$_p is not installed"
done

# ---- logs and reflogs, which are written after the step that clears them
[ ! -s /var/log/pacman.log ] && ok_ "no pacman log in the image" \
  || bad "/var/log/pacman.log is back: $(wc -l < /var/log/pacman.log) lines describing this build"
[ ! -d /usr/share/omarchy/.git/logs ] && ok_ "no git reflog under /usr/share/omarchy" \
  || bad "/usr/share/omarchy/.git/logs ships, and reflogs name whoever ran the clone"

# ---- nothing that exists only to build with
# The slimming step above used to fail silently, so this asks the question again
# at the end, where a red line stops the image instead of scrolling past.
for _p in dotnet-sdk-bin aspnet-targeting-pack-bin dotnet-targeting-pack-bin; do
  pacman -Q "$_p" >/dev/null 2>&1 \
    && bad "$_p is still installed: it exists only to compile against" \
    || ok_ "$_p is gone"
done

# ---- packages compiled during the build rather than installed
# The record must EXIST on every image. Its absence is a defect, not a silence:
# with no file at all there is no way to tell it apart from a build that
# compiled nothing.
# CAREFUL: no entries below the header is the NORMAL case, which is the opposite
# convention to build-failures.txt. Read it with -E and the blank-line pattern.
HYPR_REC=/usr/local/share/omarchy-arm/built-from-source.txt
if [ ! -f "$HYPR_REC" ]; then
  bad "$HYPR_REC is missing: cannot tell whether anything was compiled here"
else
  ok_ "the built-from-source record exists"
  HYPR_MARK='omarchy-arm-utm build <https://github.com/ggalancs/omarchy-arm-utm>'
  mapfile -t HYPR_NAMES < <(grep -vE '^#|^[[:space:]]*$' "$HYPR_REC" | cut -f1)
  if [ "${#HYPR_NAMES[@]}" -eq 0 ]; then
    ok_ "nothing was compiled during this build (the healthy case)"
    # Nothing may claim otherwise, either.
    grep -qs 'COMPILED during the build' /etc/motd \
      && bad "the motd claims packages were compiled, and the record lists none" \
      || ok_ "the motd makes no claim about compiled packages"
  else
    ok_ "${#HYPR_NAMES[@]} package(s) compiled during the build: ${HYPR_NAMES[*]}"
    # Both directions. Forward: everything the record names is installed and
    # carries our marker. Reverse: nothing else carries the marker. One
    # direction alone can pass while the image is wrong.
    for _p in "${HYPR_NAMES[@]}"; do
      if ! pacman -Q "$_p" >/dev/null 2>&1; then
        bad "the record names $_p, which is not installed"
      elif pacman -Qi "$_p" 2>/dev/null | grep -q "^Packager *: $HYPR_MARK"; then
        ok_ "$_p carries the build marker"
      else
        bad "$_p is in the record but was not built here (packager does not match)"
      fi
    done
    while IFS= read -r _p; do
      printf '%s\n' "${HYPR_NAMES[@]}" | grep -qxF "$_p" \
        || bad "$_p carries the build marker but is not in the record"
    done < <(pacman -Qq | while read -r _q; do
               pacman -Qi "$_q" 2>/dev/null | grep -q "^Packager *: $HYPR_MARK" && echo "$_q"
             done)
    grep -qs 'COMPILED during the build' /etc/motd \
      && ok_ "the motd says packages were compiled here" \
      || bad "packages were compiled here and the motd does not say so"
  fi
fi

# ---- the package graph itself. `pacman -Dk` needs no root (needs_root()
# ---- returns false for the database operation), and it is the one check that
# ---- would notice a dependency broken by the orphan sweep or by a local build.
if pacman -Dk >/dev/null 2>&1; then
  ok_ "pacman -Dk: the package graph is consistent"
else
  bad "pacman -Dk reports a broken package graph:"
  pacman -Dk 2>&1 | head -10 | sed 's/^/      /'
fi

# ---- nothing unsigned may remain configured
grep -qs '^\[omarchy-arm-local\]' /etc/pacman.conf \
  && bad "the build-time local repository is still configured in pacman.conf" \
  || ok_ "no build-time repository left in pacman.conf"
[ -e /var/lib/pacman/sync/omarchy-arm-local.db ] \
  && bad "the build-time repository database is still in /var/lib/pacman/sync" \
  || ok_ "no build-time repository database left"

# The three decisions that separate this image from the one shipped before
# 2026-09-04. Checked here, on the finished filesystem, and not only in the
# source: a static test proves the build script says the right thing, and this
# proves the image actually came out that way.
#
# systemctl is not usable in a chroot, so these read the enable symlinks
# directly. A unit masked to /dev/null is a symlink too, and does not count.
unit_enabled() {
  local u rc=1
  while IFS= read -r u; do
    [ "$(readlink "$u")" = /dev/null ] && continue
    rc=0
  done < <(find /etc/systemd/system -name "$1" -type l 2>/dev/null)
  return $rc
}

# The one that mattered most: membership of the docker group is equivalent to
# passwordless root, and every image published before 2026-09-04 granted it.
if getent group docker >/dev/null 2>&1; then
  if getent group docker | cut -d: -f4 | tr "," "\n" | grep -qx "$NEW"; then
    bad "$NEW is in the docker group: that is passwordless root, and upstream refuses it"
  else
    ok_ "$NEW is not in the docker group"
  fi
fi
# Not guarded by "if ufw is installed". Guarding it that way is how a check
# stops being able to fail: no ufw, no check, and the image goes out with no
# firewall and a green report. Its absence is the defect.
if [ -d /etc/ufw ]; then
  unit_enabled ufw.service && ok_ "ufw will start at boot" \
    || bad "ufw is not enabled: the image would ship with no firewall"
  grep -qs "^ENABLED=yes" /etc/ufw/ufw.conf && ok_ "ufw.conf says ENABLED=yes" \
    || bad "ufw.conf does not say ENABLED=yes: ufw would start and do nothing"
  # The policy itself, not just that ufw runs. `ufw default ...` is called with
  # its failure tolerated, so this is the line that decides whether the image
  # actually denies anything.
  # DEFAULT_INPUT_POLICY="DROP" is what the ufw PACKAGE already ships, so
  # asserting it proves nothing about whether our `ufw default deny incoming`
  # ran -- it reads identically on a pristine install and on a failed one.
  # The LocalSend rules do not exist unless `ufw allow 53317` actually
  # executed, so they are the evidence that the configuration step ran.
  grep -qs '^DEFAULT_INPUT_POLICY="DROP"' /etc/default/ufw \
    && ok_ "ufw denies incoming by default" \
    || bad "ufw does not deny incoming: the firewall would run and allow everything"
  grep -qs '53317' /etc/ufw/user.rules \
    && ok_ "the LocalSend rules are present, so ufw was configured here" \
    || bad "no LocalSend rule in /etc/ufw/user.rules: the ufw configuration step did not run"
else
  bad "ufw is not installed: the image would ship with no firewall"
fi
unit_enabled systemd-resolved.service && ok_ "systemd-resolved enabled" \
  || bad "systemd-resolved is not enabled, and Omarchy ships drop-ins that need it"
# The layout that ships. Not a cosmetic detail: with the builder's layout, a
# user could not type ':' in nvim to fix it, and another could not type his own
# password. Both cost hours and both were silent.
# Not just the file the sed above rewrote: EVERY file in the image that names a
# layout. Checking only input.lua meant checking our own sed, which passes by
# construction. The console keymap and any other hypr config are what a user
# actually meets, and they are covered here too.
# One expression, and one grep can compile it. The first form here was
# `"(?!us)`, a PCRE lookahead inside grep -E: that is not an ERE, grep exited 2
# every single time, 2>/dev/null hid the syntax error, and the `||` fallback
# ran on every build. So the primary check never once executed -- and the
# fallback it silently handed over to asks a weaker question ("does this file
# mention us anywhere"), which any file naming both a us and a non-us layout
# passes clean.
#
# What is asked now: list every .lua that names a layout, and keep the ones
# whose kb_layout value is not exactly "us". No lookahead, no fallback, and no
# suppressed error.
NONUS=""
while IFS= read -r f; do
  [ -n "$f" ] || continue
  grep -oE 'kb_layout[[:space:]]*=[[:space:]]*"[^"]*"' "$f" \
    | grep -qvE 'kb_layout[[:space:]]*=[[:space:]]*"us"' && NONUS="$NONUS $f"
done <<EOF
$(grep -rls 'kb_layout' --include='*.lua' "/home/$NEW/.config" 2>/dev/null)
EOF
NONUS=${NONUS# }
[ -z "$NONUS" ] && ok_ "no config in the home names a layout other than us" \
                || bad "these still name a non-us layout: $NONUS"
grep -qs '^KEYMAP=us$' /etc/vconsole.conf \
  && ok_ "the text console keymap is us" \
  || bad "/etc/vconsole.conf does not say KEYMAP=us: $(grep -s KEYMAP /etc/vconsole.conf)"
KBL=$(grep -o 'kb_layout[^,]*' "/home/$NEW/.config/hypr/input.lua" 2>/dev/null | head -1)
case "$KBL" in
  *'"us"'*) ok_ "neutral keyboard layout (us)" ;;
  "")       bad "input.lua has no kb_layout: cannot tell what ships" ;;
  *)        bad "the image ships the builder's layout: $KBL" ;;
esac

# Same question for the clock. A wrong timezone is quieter than a wrong layout
# -- nothing fails, the times are just wrong -- so it survived every check
# until someone outside reported it.
TZL=$(readlink /etc/localtime 2>/dev/null)
case "$TZL" in
  */zoneinfo/UTC) ok_ "neutral timezone (UTC)" ;;
  "")             bad "/etc/localtime is not a symlink: cannot tell what ships" ;;
  *)              bad "the image ships the builder's timezone: ${TZL##*/zoneinfo/}" ;;
esac

# Binaries built inside the VM: the build path stays in their debug info.
# grep -rl does not see them because it looks at text, not symbols.
if [ "$OLD" != "$NEW" ]; then
  # strings may be absent (it ships in binutils); if it is, say so and do not
  # invents a verdict.
  if ! command -v strings >/dev/null 2>&1; then
    echo "  ? /usr/local/bin binaries: without 'strings' this cannot be checked"
  else
    # /usr/bin too, not only /usr/local/bin. The build path can survive in the
    # debug info of ANYTHING compiled here, and after the local Hyprland work
    # the compiled set is no longer confined to /usr/local/bin: hyprland,
    # hyprtoolkit and the eighteen tools are installed as packages, into
    # /usr/bin. Scanning one directory that happens to hold one compiled binary
    # made this close to a check that cannot fail.
    #
    # Only files that are actually ELF are read: /usr/bin holds ~450 shell
    # wrappers and symlinks, and `strings` on each of them is minutes wasted.
    # `grep -qa` on the file, NOT `strings | grep -q`.
    #
    # This file runs under `set -uo pipefail`, and `grep -q` exits at the first
    # match. That kills `strings` with SIGPIPE, the pipeline returns 141, and
    # `&& DIRTY=...` never fires. The check could only ever print its green
    # line: structurally incapable of reporting a hit, in the sweep that exists
    # to keep the builder's home directory out of a public image. Measured
    # rather than reasoned: `yes /home/builder/x | grep -q /home/builder && D=1`
    # gives rc=141 and an empty D with pipefail, rc=0 and D=1 without it.
    #
    # It found nothing for as long as it existed, and the image it last passed
    # ships four /usr/bin executables with /home/builder in their .rodata.
    #
    # /usr/lib as well: nothing in this project has ever looked there, and OBS
    # puts its plugins in it.
    DIRTY=""
    for b in /usr/local/bin/* /usr/bin/* /usr/lib/*.so*; do
      [ -f "$b" ] || continue
      [ -L "$b" ] && continue
      head -c 4 "$b" 2>/dev/null | grep -qa 'ELF' || continue
      LC_ALL=C grep -qa "/home/$OLD" "$b" && DIRTY="$DIRTY $b"
    done
    [ -z "$DIRTY" ] && ok_ "no compiled binary in /usr/bin, /usr/local/bin or /usr/lib mentions the build account" \
                     || bad "binaries carrying the build path inside:$DIRTY (see RUSTFLAGS/CARGO_HOME in stage3)"

    # And the text files, which the sweep above skips: it requires ELF, and
    # almost everything this build adds to /usr/local is a shell script -- the
    # omarchy-arm-* commands, the hooks, the records. A builder path left in one
    # of those shipped unseen. Found by negative-test-2, which plants exactly
    # that and then watched every check on this list stay green.
    #
    # Scoped to what this build writes: /usr/bin holds thousands of distribution
    # files that cannot mention a path invented on this machine.
    DIRTYTXT=""
    while IFS= read -r _f; do
      [ -f "$_f" ] || continue
      [ -L "$_f" ] && continue
      head -c 4 "$_f" 2>/dev/null | grep -qa 'ELF' && continue
      LC_ALL=C grep -qa "/home/$OLD" "$_f" 2>/dev/null && DIRTYTXT="$DIRTYTXT $_f"
    done < <(find /usr/local /usr/share/omarchy-arm "/home/$NEW/.config" -xdev -type f 2>/dev/null)
    [ -z "$DIRTYTXT" ] && ok_ "no shipped script or config mentions the builder" \
                       || bad "text files carrying the build path:$DIRTYTXT"
  fi
fi
[ -f /root/failed-packages.txt ] && bad "/root/failed-packages.txt left behind" \
                                 || ok_ "no build-account leftovers in /root"

N_ORPHANS=$(pacman -Qtdq 2>/dev/null | wc -l)
[ "$N_ORPHANS" -eq 0 ] && ok_ "no orphan packages" \
                     || bad "$N_ORPHANS orphan packages: the first update will prompt about them"

echo ""
if [ "$FAILURES" -ne 0 ]; then
  echo "==> SANITIZE_FAILED: $FAILURES broken invariant(s); this image must NOT be distributed"
  exit 1
fi
echo ""
echo "==> SANITIZE_OK"
__PAYLOAD_PROVISION_SANITIZE_SH__
chmod +x "$W/provision/sanitize.sh"

mkdir -p "$W/provision"
cat > "$W/provision/extras.sh" <<'__PAYLOAD_PROVISION_EXTRAS_SH__'
#!/bin/bash
#
#  omarchy-arm-extras - installs apps on Arch Linux ARM that the image omits
#  ───────────────────────────────────────────────────────────────────────────
#  The proprietary ones are deliberately NOT shipped inside: packing them into
#  a .zip that gets redistributed would mean redistributing third-party
#  binaries. This script
#  fetches them from their OFFICIAL source, on your machine, at your call.
#
#  Almost all of them have an official arm64 build. The ones already inside the
#  image (free software) are marked as installed and skipped.
#
#  Usage:
#    omarchy-arm-extras                    interactive menu
#    omarchy-arm-extras --list             see what it can install
#    omarchy-arm-extras 1password obsidian install specific items
#    omarchy-arm-extras --all              everything still missing
#    omarchy-arm-extras --force <key>      reinstall even if already present
#
set -uo pipefail

# The help text is the file's own header, and its END is where the comments
# stop -- not a line number counted by hand. Every one of these ranges either
# overshot and printed a shell directive as the last line of the help, or
# undershot and cut a sentence in half. Computed, so it cannot drift again.
usage_header() { awk 'NR>2 && /^#/ {sub(/^#{0,2} ?/,""); print; next} NR>2 {exit}' "$0"; }


c_ok=$'\033[32m'; c_warn=$'\033[33m'; c_err=$'\033[31m'; c_hi=$'\033[1;36m'; c_dim=$'\033[2m'; c_off=$'\033[0m'
title() { echo; echo "${c_hi}━━━ $* ━━━${c_off}"; }
info()  { echo "  $*"; }
ok()    { echo "  ${c_ok}✓${c_off} $*"; }
warn()  { echo "  ${c_warn}!${c_off} $*" >&2; }
fail()  { echo "  ${c_err}✗${c_off} $*" >&2; }

# /tmp is tmpfs and bounded by RAM: building .NET or OBS there runs out of
# space halfway. The work happens on real disk.
WORK="${XDG_CACHE_HOME:-$HOME/.cache}/omarchy-arm-extras"
OK_LIST=(); KO_LIST=()

# ── catalogue ───────────────────────────────────────────────────────────────
#  key|title|description
CATALOG=(
  "1password|1Password|Password manager. Official arm64 tarball from AgileBits"
  "1password-cli|1Password CLI|The op command. Official static arm64 binary"
  "obsidian|Obsidian|Markdown notes. Official arm64 build"
  "typora|Typora|WYSIWYG markdown editor. Official arm64 package via AUR"
  "localsend|LocalSend|Send files between devices. Official arm64 build"
  "chrome|Google Chrome|Brings Widevine for arm64: enables Spotify and Netflix on the web"
  "spotify-web|Spotify (webapp)|Launcher for open.spotify.com + rebinds SUPER+SHIFT+M"
  "pinta|Pinta|Image editor. Built with Microsoft's arm64 .NET"
  "obs|OBS Studio|Capture and streaming. Built without the browser plugin"
)

catalog_keys()  { printf '%s\n' "${CATALOG[@]}" | cut -d'|' -f1; }
catalog_title() { printf '%s\n' "${CATALOG[@]}" | awk -F'|' -v k="$1" '$1==k{print $2}'; }
catalog_desc()  { printf '%s\n' "${CATALOG[@]}" | awk -F'|' -v k="$1" '$1==k{print $3}'; }

# ── helpers ─────────────────────────────────────────────────────────────────
have() { command -v "$1" >/dev/null 2>&1; }

# Pinta and OBS Studio are free software and travel inside the image; the rest
# do not. Without this check, `--all` would rebuild the whole of OBS (half an
# hour) to reinstall what is already there.
is_installed() {
  case "$1" in
    # NOT `[ -d /opt/1Password ]`: do_1password creates that directory before
    # it copies anything, so a failed install left it behind and the tool then
    # answered "already installed in this image" for ever -- contradicting the
    # "failed: 1password" it had printed a minute earlier. The test here is the
    # same one do_1password itself accepts as success.
    1password)     pacman -Q 1password >/dev/null 2>&1 || have 1password ;;
    1password-cli) have op ;;
    # The BINARY, not the directory: an empty /opt/obsidian is what a failed
    # install used to leave behind, and it read as success.
    obsidian)      [ -x /opt/obsidian/obsidian ] ;;
    typora)        pacman -Q typora           >/dev/null 2>&1 ;;
    localsend)     pacman -Q localsend-bin    >/dev/null 2>&1 ;;
    chrome)        pacman -Q google-chrome    >/dev/null 2>&1 || have google-chrome-stable ;;
    spotify-web)   grep -q "open.spotify.com" "$HOME/.config/hypr/bindings.lua" 2>/dev/null ;;
    pinta)         pacman -Q pinta            >/dev/null 2>&1 ;;
    obs)           pacman -Q obs-studio       >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

need_sudo() {
  sudo -n true 2>/dev/null && return 0
  info "sudo is needed to install packages."
  sudo -v || { fail "no privileges"; return 1; }
}

# Builds an AUR package, working around the usual ARM traps:
#  - the clone URL uses the PackageBase, which is not always the name
#  - many PKGBUILDs declare arch=(x86_64) by omission, not incompatibility
#  - a PKGBUILD can produce several subpackages with only one having the
#    broken dependency
aur_build() {
  # A single `local` expands ALL values before assigning any, so $pkg would not
  # exist while $dir is built, and with set -u the script aborts.
  local pkg="$1" want="${2:-$1}"
  local dir="$WORK/$pkg" base
  # FORCE has to reach here too, or `--force <aur item>` is a documented flag
  # that silently does nothing: this short-circuit ran before any of the build.
  # Written as a plain `if` rather than an && || chain, whose precedence is the
  # kind of thing that reads correct and is not.
  if [ "${FORCE:-0}" != 1 ] && pacman -Q "$want" >/dev/null 2>&1; then
    ok "$want already installed"
    return 0
  fi

  base=$(curl -fsSL --max-time 20 "https://aur.archlinux.org/rpc/v5/info?arg[]=$pkg" \
         | sed -n 's/.*"PackageBase":"\([^"]*\)".*/\1/p' | head -1)
  [ -n "$base" ] || base="$pkg"

  rm -rf "$dir"; mkdir -p "$WORK"
  git clone -q "https://aur.archlinux.org/$base.git" "$dir" 2>/dev/null
  [ -f "$dir/PKGBUILD" ] || { fail "could not clone $pkg (base: $base)"; return 1; }

  # Several PKGBUILDs verify the upstream signature in check(). If the key is
  # not in the keyring, makepkg aborts. The ones the PKGBUILD itself declares
  # are imported, rather than skipping verification.
  local keys k
  keys=$(sed -n '/^validpgpkeys=(/,/)/p' "$dir/PKGBUILD" | grep -oE '[0-9A-Fa-f]{40}')
  for k in $keys; do
    [ ${#k} -ge 16 ] || continue
    gpg --list-keys "$k" >/dev/null 2>&1 && continue
    info "importing GPG key ${k: -8}"
    gpg --keyserver keyserver.ubuntu.com --recv-keys "$k" >/dev/null 2>&1 \
      || gpg --keyserver keys.openpgp.org --recv-keys "$k" >/dev/null 2>&1 \
      || warn "could not import ${k: -8}: signature verification will fail"
  done

  if ! grep -qE "^arch=\(.*\b(aarch64|any)\b" "$dir/PKGBUILD"; then
    sed -i "s/^arch=(\(.*\))/arch=(\1 'aarch64')/" "$dir/PKGBUILD"
    info "arch= patched to include aarch64"
  fi

  ( cd "$dir" && makepkg -si --noconfirm --needed --noprogressbar ) >"$dir/build.log" 2>&1 && return 0
  fail "build failed for $pkg - log: $dir/build.log"
  tail -5 "$dir/build.log" | sed 's/^/      /'
  return 1
}

# Downloads that upstream publishes no signature or checksum for. Obsidian,
# Pinta and the .NET runtime are fetched over TLS from their vendor and then
# installed, and nothing proves the bytes are the ones the vendor built.
#
# The options are to pin a hash -- which breaks on every upstream release, for
# an installer whose whole job is fetching the latest -- or to say so and let
# the person decide. This says so. Fail-closed behaviour proposed by Fail-Safe
# in PR #6.
unverified_gate() {
  local what="$1"
  if [ "${ALLOW_UNVERIFIED:-no}" = yes ]; then
    warn "$what: installing UNVERIFIED (ALLOW_UNVERIFIED=yes)"
    return 0
  fi
  fail "$what: upstream publishes no signature or checksum for this artifact"
  info "TLS proves who served it, not what they built. To install it anyway:"
  info "    ALLOW_UNVERIFIED=yes omarchy-arm-extras $what"
  return 1
}

# ── installers ──────────────────────────────────────────────────────────────

do_1password() {
  title "1Password"
  info "AgileBits publishes arm64 ONLY as a tarball: there is no .deb or .rpm for this architecture."
  local url=https://downloads.1password.com/linux/tar/stable/aarch64/1password-latest.tar.gz
  mkdir -p "$WORK"; rm -rf "$WORK/1p"; mkdir -p "$WORK/1p"
  curl -fL --progress-bar "$url" -o "$WORK/1p/1p.tar.gz" || { fail "download failed"; return 1; }
  # It is a password manager: the signature is verified before installing.
  local KEY=3FEF9748469ADBE15DA7CA80AC2D62742012EA22
  if curl -fsSL "$url.sig" -o "$WORK/1p/1p.tar.gz.sig" 2>/dev/null; then
    gpg --list-keys "$KEY" >/dev/null 2>&1 \
      || gpg --keyserver keyserver.ubuntu.com --recv-keys "$KEY" >/dev/null 2>&1 \
      || gpg --keyserver keys.openpgp.org --recv-keys "$KEY" >/dev/null 2>&1
    if gpg --verify "$WORK/1p/1p.tar.gz.sig" "$WORK/1p/1p.tar.gz" >/dev/null 2>&1; then
      ok "AgileBits GPG signature verified"
    else
      fail "SIGNATURE DOES NOT VERIFY - install aborted"; return 1
    fi
  elif [ "${ALLOW_UNVERIFIED:-no}" = yes ]; then
    warn "no .sig available, and ALLOW_UNVERIFIED=yes: installing UNVERIFIED"
  else
    # This used to warn and install anyway. For a password manager that is not
    # a warning, it is a decision taken on the user's behalf. If AgileBits is
    # not serving the signature, the right answer is to stop.
    fail "no .sig available: refusing to install a password manager unverified"
    info "to install it anyway: ALLOW_UNVERIFIED=yes omarchy-arm-extras 1password"
    return 1
  fi
  tar -xzf "$WORK/1p/1p.tar.gz" -C "$WORK/1p" || { fail "could not extract"; return 1; }
  local src; src=$(find "$WORK/1p" -maxdepth 1 -type d -name '1password-*' | head -1)
  [ -n "$src" ] || { fail "the tarball is not shaped as expected"; return 1; }
  sudo mkdir -p /opt/1Password
  sudo cp -a "$src"/. /opt/1Password/
  ( cd /opt/1Password && sudo ./after-install.sh ) >/dev/null 2>&1 || warn "after-install.sh reported errors (usually harmless)"
  have 1password && ok "$(1password --version 2>/dev/null | head -1 || echo installed)" || { fail "did not end up on the PATH"; return 1; }
  info "${c_dim}Under Hyprland it is best launched with --ozone-platform=wayland${c_off}"
}

do_1password_cli() { title "1Password CLI"; aur_build 1password-cli && ok "$(op --version 2>/dev/null)"; }

do_obsidian() {
  title "Obsidian"
  info "Official arm64 AppImage and tarball both exist. The tarball is used: it does not need fuse2."
  # CAREFUL: releases/latest can be an Android-ONLY release (a lone .apk).
  # We have to find the most recent one that actually publishes the arm64
  # desktop tarball.
  local url
  url=$(curl -fsSL --max-time 30 "https://api.github.com/repos/obsidianmd/obsidian-releases/releases?per_page=15" \
        | grep -oE '"browser_download_url": *"[^"]*obsidian-[0-9.]+-arm64\.tar\.gz"' \
        | head -1 | sed 's/.*"\(https[^"]*\)"/\1/')
  [ -n "$url" ] || { fail "no arm64 tarball found in the recent releases"; return 1; }
  info "$(basename "$url")"
  unverified_gate obsidian || return 1
  mkdir -p "$WORK"; curl -fL --progress-bar "$url" -o "$WORK/obsidian.tar.gz" || { fail "download failed"; return 1; }
  # Extract FIRST, swap after. This used to `rm -rf /opt/obsidian` and then
  # extract into it: a truncated download or a bad tarball left an empty
  # directory where a working install had been -- and is_installed() tests for
  # the directory, so the wreckage then read as "already installed" to the
  # menu, to --all and to the summary.
  rm -rf "$WORK/obsidian.new"; mkdir -p "$WORK/obsidian.new"
  tar -xzf "$WORK/obsidian.tar.gz" -C "$WORK/obsidian.new" --strip-components=1 \
    || { fail "could not extract"; rm -rf "$WORK/obsidian.new"; return 1; }
  [ -x "$WORK/obsidian.new/obsidian" ] \
    || { fail "the tarball carries no obsidian binary"; rm -rf "$WORK/obsidian.new"; return 1; }
  sudo rm -rf /opt/obsidian
  sudo mv "$WORK/obsidian.new" /opt/obsidian || { fail "could not install into /opt/obsidian"; return 1; }
  sudo ln -sfn /opt/obsidian/obsidian /usr/local/bin/obsidian
  sudo install -Dm644 /dev/stdin /usr/local/share/applications/obsidian.desktop <<'DESK'
[Desktop Entry]
Name=Obsidian
Exec=obsidian --ozone-platform-hint=auto %u
Icon=obsidian
Type=Application
Categories=Office;
MimeType=x-scheme-handler/obsidian;
DESK
  [ -f /opt/obsidian/resources/app.asar ] && sudo find /opt/obsidian -name 'icon.png' -exec \
    sudo install -Dm644 {} /usr/local/share/icons/hicolor/512x512/apps/obsidian.png \; 2>/dev/null
  ok "Obsidian installed in /opt/obsidian ($(basename "$url"))"
}

do_typora() {
  title "Typora"
  info "The 'typora' AUR package fetches the official arm64 .deb. Do not use typora-electron: it wants electron42, which does not exist on ARM."
  aur_build typora && ok "$(pacman -Q typora)"
}

do_localsend() { title "LocalSend"; aur_build localsend-bin localsend-bin && ok "$(pacman -Q localsend-bin)"; }

do_chrome() {
  title "Google Chrome"
  info "Chrome arm64 includes Widevine (the DRM Spotify and Netflix on the web require)."
  info "The repositories' Chromium does NOT carry it, and chromium-widevine is x86_64 only."
  aur_build google-chrome || return 1
  ok "$(pacman -Q google-chrome)"
  info "${c_dim}Check DRM at chrome://components → 'Widevine Content Decryption Module'${c_off}"
}

do_spotify_web() {
  title "Spotify (webapp)"
  # Omarchy treats Spotify as a native package rather than a web app - and that
  # package is x86_64. On ARM the route that works is the web app, which needs
  # Widevine.
  if ! have google-chrome-stable; then
    warn "without Google Chrome the Spotify web app will not play: install 'chrome' first"
  fi
  # The failure has to be reported AND returned. `&& ok` said nothing when the
  # command failed, the function went on to return 0, and the run's summary
  # listed Spotify as installed over a menu entry that was never created.
  if have omarchy-webapp-install; then
    if omarchy-webapp-install "Spotify" "https://open.spotify.com" \
         "https://cdn.jsdelivr.net/gh/homarr-labs/dashboard-icons/png/spotify.png" \
         "$(have google-chrome-stable && echo 'google-chrome-stable --app=https://open.spotify.com')" \
         >/dev/null 2>&1; then
      ok "launcher added to the application menu"
    else
      fail "omarchy-webapp-install could not create the launcher"
      return 1
    fi
  else
    fail "omarchy-webapp-install is not available on this image"
    return 1
  fi
  # Rebind SUPER+SHIFT+M, which in Omarchy points at the native binary
  local f="$HOME/.config/hypr/bindings.lua"
  if [ -f "$f" ] && ! grep -q "open.spotify.com" "$f"; then
    cat >> "$f" <<'LUA'

-- Spotify has no native aarch64 client: SUPER+SHIFT+M opens the web app.
-- It needs Google Chrome, which is what carries Widevine on arm64.
o.bind("SUPER + SHIFT + M", "Spotify", o.launch("google-chrome-stable --app=https://open.spotify.com"))
LUA
    ok "SUPER+SHIFT+M rebound (log out and back in to apply)"
  fi
  info "${c_dim}Terminal alternative, from the AUR: yay -S spotify-player${c_off}"
}

do_pinta() {
  title "Pinta"
  info "Microsoft does publish .NET for linux-arm64; Arch only packages it for x86_64."
  info "The runtime is installed from the official tarball, then Pinta's package, which is arch=any."
  # The package and its signature FIRST, before the .NET runtime. Whichever way
  # the verdict goes, this reaches it in seconds; the other order reaches it
  # after forty minutes of compiling a runtime for something that may be
  # refused -- which is what used to happen, and the build log proves it:
  # sanitize is left removing dotnet-sdk-bin and the targeting packs for a
  # Pinta that never installed.
  local url=https://geo.mirror.pkgbuild.com/extra/os/x86_64/
  local file; file=$(curl -fsSL --max-time 30 "$url" | grep -o 'pinta-[0-9][^"]*-any\.pkg\.tar\.zst' | sort -V | tail -1)
  [ -n "$file" ] || { fail "could not find the Pinta package"; return 1; }
  info "$file  ${c_dim}(the path says x86_64 but the package is arch=any)${c_off}"
  mkdir -p "$WORK"; curl -fL --progress-bar "$url$file" -o "$WORK/$file" || return 1
  # This went straight to `unverified_gate pinta`, whose refusal reads "upstream
  # publishes no signature or checksum for this artifact". That was asserted and
  # never checked, and it is false: the mirror serves a detached .sig beside
  # every package, 566 bytes for this one. So a refusal written for artifacts
  # that CANNOT be verified was turned on one that can, Pinta failed to install
  # on every default run, and the README inside the distributed zip went on
  # listing it as "Already installed".
  #
  # pacman-key --verify checks the detached signature against the pacman
  # keyring, and Arch Linux ARM ships archlinux-keyring for aarch64, which is
  # what holds the Arch packager keys. The signature is passed alone, with the
  # package beside it: that is the form every pacman version accepts.
  #
  # Anything that goes wrong here -- no keyring, a key that is not in it, a
  # tampered download -- falls through to precisely the refusal that was here
  # before, so this cannot end up more permissive than what it replaces.
  # The keyring this needs is not the one the build set up. stage2 runs
  # `pacman-key --populate archlinuxarm` and stops there, so the image holds the
  # Arch Linux ARM developers' keys and not one of the Arch packagers' -- and an
  # Arch packager is who signs this file. Without the two lines below the
  # verification fails for want of a key rather than for anything wrong with the
  # download, falls through to the gate, and Pinta quietly does not install:
  # exactly the outcome this change exists to end, reached by a different road.
  #
  # Arch Linux ARM serves archlinux-keyring for aarch64, so this is a package
  # from the image's own mirrors, not a third party. Adding it is additive: the
  # ALARM keys stay where they are.
  if ! pacman -Q archlinux-keyring >/dev/null 2>&1; then
    info "installing archlinux-keyring (the Arch packager keys are not in this image)"
    sudo pacman -S --needed --noconfirm archlinux-keyring >/dev/null 2>&1 \
      || warn "archlinux-keyring did not install; the signature check below will fail closed"
  fi
  sudo pacman-key --populate archlinux >/dev/null 2>&1 || true
  if curl -fsSL --max-time 30 "$url$file.sig" -o "$WORK/$file.sig" 2>/dev/null \
     && sudo pacman-key --verify "$WORK/$file.sig" >/dev/null 2>&1; then
    ok "Arch packager signature verified"
  else
    fail "$file: the signature does not verify against the pacman keyring"
    # The failing signature must NOT stay beside the package. `pacman -U` picks
    # up a detached <package>.sig sitting next to what it is installing, and
    # LocalFileSigLevel is Optional, which forgives a MISSING signature and not
    # a present untrusted one: it aborts with "invalid or corrupted package".
    # So leaving the file here disables the documented escape hatch -- someone
    # who runs ALLOW_UNVERIFIED=yes waits out the whole .NET runtime build and
    # is then told "pacman -U failed", blaming the installer for a file this
    # function left behind.
    rm -f "$WORK/$file.sig"
    unverified_gate pinta || return 1
  fi
  aur_build dotnet-runtime-bin dotnet-runtime-bin || { fail "without the .NET runtime there is no way to continue"; return 1; }
  sudo pacman -U --noconfirm "$WORK/$file" >/dev/null 2>&1 && ok "$(pacman -Q pinta)" || { fail "pacman -U failed"; return 1; }
  warn "outside the update manager: every new version has to be repeated by hand"
}

do_obs() {
  title "OBS Studio"
  info "OBS builds fine on aarch64. The only thing blocking it on Arch Linux ARM is the"
  info "browser subpackage, whose 'cef' only exists for x86_64. It is disabled."
  warn "building Qt6 + OBS inside the VM takes a good while"
  local dir="$WORK/obs-studio"
  rm -rf "$dir"; mkdir -p "$WORK"
  git clone -q --depth 1 https://gitlab.archlinux.org/archlinux/packaging/packages/obs-studio.git "$dir" \
    || { fail "could not clone Arch's PKGBUILD"; return 1; }
  cd "$dir" || return 1
  sed -i "s/^arch=(\(.*\))/arch=(\1 'aarch64')/" PKGBUILD
  # CAREFUL: 'cef' sits on the SAME line as makedepends=, not on one of its
  # own, so it has to be removed as a token and not as a whole line.
  sed -i "s/'cef'[[:space:]]*//g" PKGBUILD
  sed -i "/cef_api_versions\.h/d; /-DCEF_API_VERSION/d; /_cef_api_version/d" PKGBUILD
  sed -i 's/-DENABLE_BROWSER=ON/-DENABLE_BROWSER=OFF/' PKGBUILD
  # package_obs-studio() moves the browser plugin's files aside for the
  # separate subpackage. Without browser those files do not exist and the `mv`
  # aborts packaging AFTER everything has been compiled: those two lines have
  # to go.
  sed -i '/mv \$pkgdir\/usr\/lib\/obs-plugins\/{obs-browser-page,obs-browser.so}/d' PKGBUILD
  sed -i '/mv \$pkgdir\/usr\/share\/obs\/obs-plugins\/obs-browser /d' PKGBUILD
  # and the plugin's patches, which no longer apply to anything
  sed -i '/patch -d plugins\/obs-browser/d' PKGBUILD
  # source=() and sha256sums=() are NOT touched: deleting entries from one and
  # not the other makes makepkg abort with "Integrity checks differ in size
  # from the source array". Downloading obs-browser needlessly is only
  # bandwidth.
  sed -i '/INSTALL_RPATH.*cef/d' PKGBUILD
  # The browser subpackage is no longer produced
  sed -i '/^package_obs-studio-plugin-browser()/,/^}/d' PKGBUILD
  sed -i "s/^pkgname=(.*)/pkgname=('obs-studio')/" PKGBUILD
  info "PKGBUILD patched: aarch64, no CEF, no browser plugin"
  if makepkg -si --noconfirm --needed --noprogressbar >"$dir/build.log" 2>&1; then
    ok "$(pacman -Q obs-studio)"
    info "${c_dim}No hardware acceleration in the VM: it will encode with x264 on the CPU${c_off}"
  else
    fail "build failed - log: $dir/build.log"
    tail -6 "$dir/build.log" | sed 's/^/      /'
    return 1
  fi
}

run_item() {
  local k="$1"
  if [ "${FORCE:-0}" != "1" ] && is_installed "$k"; then
    title "$(catalog_title "$k")"
    ok "already installed in this image (--force to reinstall)"
    return 0
  fi
  case "$k" in
    1password)     do_1password ;;
    1password-cli) do_1password_cli ;;
    obsidian)      do_obsidian ;;
    typora)        do_typora ;;
    localsend)     do_localsend ;;
    chrome)        do_chrome ;;
    spotify-web)   do_spotify_web ;;
    pinta)         do_pinta ;;
    obs)           do_obs ;;
    *) fail "unknown item '$k'"; return 1 ;;
  esac
}

show_list() {
  echo
  echo "${c_hi}Apps installed from their official source${c_off}"
  echo "${c_dim}The proprietary ones are deliberately not inside: redistributing their"
  echo "binaries in an image that gets handed out would be a problem. Here they are"
  echo "downloaded on your machine, from the vendor's site.${c_off}"
  echo
  local k
  while read -r k; do
    if is_installed "$k"; then
      printf "  ${c_hi}%-15s${c_off} %s ${c_dim}[already installed]${c_off}\n" "$k" "$(catalog_desc "$k")"
    else
      printf "  ${c_hi}%-15s${c_off} %s\n" "$k" "$(catalog_desc "$k")"
    fi
  done < <(catalog_keys)
  echo
  echo "${c_dim}Usage: omarchy-arm-extras <key> [key...]   -   --all for everything${c_off}"
  echo
}

# ── main ────────────────────────────────────────────────────────────────────
SELECTED=()
FORCE=0
if [ "${1:-}" = "--force" ] || [ "${1:-}" = "-f" ]; then FORCE=1; shift; fi
case "${1:-}" in
  --list|-l) show_list; exit 0 ;;
  --all|-a)  mapfile -t SELECTED < <(catalog_keys) ;;
  -h|--help) usage_header; exit 0 ;;
  "")
    if have gum; then
      show_list
      mapfile -t SELECTED < <(
        while read -r k; do printf '%s — %s\n' "$k" "$(catalog_title "$k")"; done < <(catalog_keys) \
        | gum choose --no-limit --header "Pick what to install (space selects, enter confirms)" \
        | cut -d' ' -f1
      )
    else
      show_list; exit 0
    fi ;;
  *) SELECTED=("$@") ;;
esac

[ ${#SELECTED[@]} -gt 0 ] || { info "nothing selected"; exit 0; }

need_sudo || exit 1
mkdir -p "$WORK"

for k in "${SELECTED[@]}"; do
  [ -z "$k" ] && continue
  if run_item "$k"; then OK_LIST+=("$k"); else KO_LIST+=("$k"); fi
done

title "Summary"
[ ${#OK_LIST[@]} -gt 0 ] && ok "installed: ${OK_LIST[*]}"
if [ ${#KO_LIST[@]} -gt 0 ]; then
  fail "failed: ${KO_LIST[*]}"
  # The working directory is not deleted: the build.log files are in there,
  # and they are the only way to work out why it failed.
  info "logs in $WORK/<package>/build.log"
else
  rm -rf "$WORK"
fi
echo
# The exit status has to carry the failures. This script ends in a bare `echo`
# and runs without `set -e`, so it returned 0 no matter what: stage3 calls it
# inside an `if` and took the success branch over `✗ failed: pinta`, and its
# warn branch was unreachable for the one thing it was written for. A scripted
# caller got a false success too.
[ "${#KO_LIST[@]}" -eq 0 ] || exit 1
__PAYLOAD_PROVISION_EXTRAS_SH__
chmod +x "$W/provision/extras.sh"

mkdir -p "$W/provision"
cat > "$W/provision/armsync.sh" <<'__PAYLOAD_PROVISION_ARMSYNC_SH__'
#!/bin/bash
# Post-update hook for ARM installations.
#
# On this installation Omarchy does not come from its pacman package (which
# only exists for x86_64) but from a git checkout. omarchy-update-dev only runs
# `git pull` when OMARCHY_PATH points OUTSIDE /usr/share/omarchy, and here it
# points exactly there, so without this hook the Omarchy tree would never
# update: the system would receive new packages but Omarchy's scripts, themes
# and configuration would stay frozen at the cloned version.
set -uo pipefail
TREE=/usr/share/omarchy

# The tree may belong to the user (development VM) or to root (shipped image)
if [ -w "$TREE/.git" ]; then GIT=(git -C "$TREE"); else GIT=(sudo git -C "$TREE"); fi

# The gate runs through $GIT, and it has to. Run unprivileged against the
# root-owned tree of a distributed image, git refuses with "detected dubious
# ownership" and exits 128 -- so `|| exit 0` swallowed it and the hook silently
# did nothing on exactly the images it was written for. The next line already
# knew the tree might be root's; the check above it did not.
if ! "${GIT[@]}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "  $TREE is not a git checkout, or git will not read it; the Omarchy tree is NOT being updated" >&2
  exit 0
fi

echo -e "\e[32m\nUpdate the Omarchy tree (git checkout)\e[0m"
before=$("${GIT[@]}" rev-parse --short HEAD 2>/dev/null)
if ! "${GIT[@]}" pull --ff-only 2>&1 | sed 's/^/  /'; then
  echo "  could not fast-forward; the tree is left as it was"
  exit 0
fi
after=$("${GIT[@]}" rev-parse --short HEAD 2>/dev/null)
if [ "$before" = "$after" ]; then echo "  was already up to date ($after)"; exit 0; fi
echo "  $before → $after"

# Link the new binaries, respecting the ARM-specific wrappers
# (omarchy-pkg-add is a real file, not a link: it must not be overwritten).
n=0
for f in "$TREE"/bin/*; do
  [ -f "$f" ] || continue
  b=$(basename "$f"); t="/usr/bin/$b"
  [ -e "$t" ] && [ ! -L "$t" ] && continue
  [ -L "$t" ] && continue
  # To /usr/share/omarchy, not to $TREE: that path survives the user rename
  # the sanitizer performs (see stage3).
  sudo ln -sfn "/usr/share/omarchy/bin/$b" "$t" 2>/dev/null && n=$((n+1))
done
[ "$n" -gt 0 ] && echo "  $n new binaries linked into /usr/bin"
# Links pointing at commands already removed from the tree -- OURS, and only
# ours. This was `find /usr/bin -xtype l -delete` with no restriction, so it
# deleted every broken symlink in /usr/bin as root, silently: one left by a
# third-party installer, or a pacman-owned link whose target had gone, went
# with them. This hook creates links into /usr/share/omarchy/bin and those are
# the only ones it may remove.
sudo find /usr/bin -maxdepth 1 -xtype l -lname '/usr/share/omarchy/*' -print -delete 2>/dev/null \
  | sed 's|^|  removed stale link: |' || true
exit 0
__PAYLOAD_PROVISION_ARMSYNC_SH__
chmod +x "$W/provision/armsync.sh"

cat > "$W/provision/clipbrd.sh" <<'__PAYLOAD_PROVISION_CLIPBRD_SH__'
#!/bin/bash
#
#  omarchy-arm-clipboard - clipboard shared with the Mac, through the shared
#  UTM shared folder.
#
#  WHY IT IS NEEDED
#  UTM offers "Share clipboard", but that only works if the guest runs
#  spice-vdagent, and spice-vdagent's clipboard is pure X11: its clipboard.c
#  delegates everything to vdagent_x11_* and there is not a single reference to
#  wlr-data-control in its code. Under Hyprland (native Wayland) it cannot
#  work, however happily the service starts.
#
#  HOW IT WORKS
#  Watches /mnt/share/.clipboard in both directions: if the file changes, it
#  copies it to the guest clipboard; if the guest clipboard changes, it writes
#  it to the file. On the Mac an equivalent script does the same with
#  pbcopy/pbpaste. Text only.
#
#  Usage
#    omarchy-arm-clipboard             watch (started by the user service)
#    omarchy-arm-clipboard --install   install the service and start it
#    omarchy-arm-clipboard --host      print the script for the Mac
#
set -uo pipefail

SHARE="${OMARCHY_CLIPBOARD_DIR:-/mnt/share}"
FILE="$SHARE/.clipboard"
INTERVAL="${OMARCHY_CLIPBOARD_INTERVAL:-1}"

# The help text is the file's own header, and its END is where the comments
# stop -- not a line number counted by hand. Every one of these ranges either
# overshot and printed a shell directive as the last line of the help, or
# undershot and cut a sentence in half. Computed, so it cannot drift again.
usage() { awk 'NR>2 && /^#/ {sub(/^#{0,2} ?/,""); print; next} NR>2 {exit}' "$0"; }

do_install() {
  mkdir -p ~/.config/systemd/user
  cat > ~/.config/systemd/user/omarchy-arm-clipboard.service <<'UNIT'
[Unit]
Description=Shared clipboard with the host (via UTM shared folder)
After=graphical-session.target
PartOf=graphical-session.target
ConditionEnvironment=WAYLAND_DISPLAY
# The condition must name what THIS unit needs, and this one never opens a
# SPICE channel: it watches a directory in the shared folder. It was carrying a
# verbatim copy of the vdagent unit's condition -- the SPICE virtio port --
# which is the very thing whose absence is the reason this fallback exists. So
# on the machines it was written for it started, found its condition unmet,
# skipped, and `systemctl --user enable --now` returned 0 while the line below
# announced the service was active.
#
# A condition there must be: watch_folder exits 1 when the share is missing and
# the unit restarts on failure every five seconds, which is the loop the
# original comment was written to avoid. Reported by mphaxise in #13.
ConditionPathIsDirectory=/mnt/share

[Service]
Type=simple
ExecStart=/usr/local/bin/omarchy-arm-clipboard
Restart=on-failure
RestartSec=5

[Install]
WantedBy=graphical-session.target
UNIT
  systemctl --user daemon-reload
  # Reported, not asserted: enable --now returns 0 for a unit that skipped on
  # an unmet condition, so "active" was a claim that could not be wrong.
  systemctl --user enable --now omarchy-arm-clipboard.service || true
  if systemctl --user is-active --quiet omarchy-arm-clipboard.service; then
    echo "  service active"
  else
    echo "  !! the service is not running. Its condition is a shared folder at"
    echo "     /mnt/share; if there is none, mount it first (omarchy-arm-share)."
  fi
  systemctl --user --no-pager status omarchy-arm-clipboard.service | head -5
}

host_script() {
  cat <<'MACEOF'
#!/bin/bash
# Run this ON THE MAC. Syncs the clipboard with the VM through whichever
# folder you have shared in the VM's UTM settings.
#   ./clipboard-mac.sh ~/path/to/the/shared/folder
set -uo pipefail
DIR="${1:?usage: $0 <folder shared with the VM>}"
F="$DIR/.clipboard"
mkdir -p "$DIR"; touch "$F"
last_local=""; last_remote="$(cat "$F" 2>/dev/null || true)"
while :; do
  actual="$(pbpaste 2>/dev/null || true)"
  if [ "$actual" != "$last_local" ] && [ -n "$actual" ]; then
    printf '%s' "$actual" > "$F"; last_local="$actual"; last_remote="$actual"
  fi
  remote_sum="$(cat "$F" 2>/dev/null || true)"
  if [ "$remote_sum" != "$last_remote" ] && [ -n "$remote_sum" ]; then
    printf '%s' "$remote_sum" | pbcopy; last_remote="$remote_sum"; last_local="$remote_sum"
  fi
  sleep 1
done
MACEOF
}

watch_folder() {
  command -v wl-paste >/dev/null || { echo "wl-clipboard is missing" >&2; exit 1; }
  if [ ! -d "$SHARE" ]; then
    echo "there is no shared folder at $SHARE." >&2
    echo "In UTM: VM Settings -> Sharing -> pick a folder, then restart." >&2
    exit 1
  fi
  touch "$FILE" 2>/dev/null || { echo "cannot write to $FILE" >&2; exit 1; }
  local last_local last_remote actual remote_sum
  # --type text, always. Without it wl-paste hands back whatever the source
  # offers first, so an image selection came through as PNG bytes: command
  # substitution strips the NULs, bash logs "ignored null byte in input" into
  # the journal once a second for as long as that selection lives, and the
  # mangled remains are pushed to the Mac's clipboard. The header of this file
  # says "Text only"; the sibling agent already gets this right.
  last_local="$(wl-paste --no-newline --type text 2>/dev/null || true)"
  last_remote="$(cat "$FILE" 2>/dev/null || true)"
  while :; do
    # guest -> file
    actual="$(wl-paste --no-newline --type text 2>/dev/null || true)"
    if [ "$actual" != "$last_local" ] && [ -n "$actual" ]; then
      printf '%s' "$actual" > "$FILE"
      last_local="$actual"; last_remote="$actual"
    fi
    # file -> guest
    remote_sum="$(cat "$FILE" 2>/dev/null || true)"
    if [ "$remote_sum" != "$last_remote" ] && [ -n "$remote_sum" ]; then
      printf '%s' "$remote_sum" | wl-copy
      last_remote="$remote_sum"; last_local="$remote_sum"
    fi
    sleep "$INTERVAL"
  done
}

case "${1:-}" in
  --install) do_install ;;
  --host)    host_script ;;
  -h|--help) usage ;;
  "")        watch_folder ;;
  *)         echo "unknown option: $1" >&2; usage >&2; exit 1 ;;
esac
__PAYLOAD_PROVISION_CLIPBRD_SH__
chmod +x "$W/provision/clipbrd.sh"

cat > "$W/provision/vdagent.py" <<'__PAYLOAD_PROVISION_VDAGENT_PY__'
#!/usr/bin/env python3
"""
omarchy-arm-vdagent -- shared clipboard between the host and Hyprland.

HOW THE SPICE CLIPBOARD WORKS, AND WHY THIS EXISTS

    The host's SPICE client does NOT talk to the session agent: it talks to
    the spice-vdagentd daemon over the virtio port. The daemon in turn
    multiplexes out to the session agents over a Unix socket
    (/run/spice-vdagentd/spice-vdagent-sock). That is what makes it work in
    every other VM.

    The official agent (spice-vdagent) implements that side, but hands the
    clipboard to X11: vdagent.c:421 calls
    vdagent_clipboards_new(vdagent_display_get_x11(...)) and there is not one
    reference to wlr-data-control anywhere in its repository. Under Hyprland it
    dies with "cannot open display".

    This program fills exactly that gap: it speaks the udscs protocol to
    spice-vdagentd just as the official agent does, and on the other side uses
    wl-copy/wl-paste. The daemon is still the one talking to the host.

    One detail that matters: vdagentd only serves the agent of the ACTIVE
    session of seat0 (vdagentd.c:746). In a VM with Hyprland started by SDDM
    that check usually fails, so the daemon has to be started with -X
    (disable-session-integration, vdagentd.c:1258).

    Text only. No images, no files.
"""
import os, sys, socket, struct, subprocess, threading, time, signal

SOCK = os.environ.get("VDAGENTD_SOCK", "/run/spice-vdagentd/spice-vdagent-sock")

# vdagentd-proto.h
GUEST_XORG_RESOLUTION = 0
MONITORS_CONFIG       = 1
CLIPBOARD_GRAB        = 2
CLIPBOARD_REQUEST     = 3
CLIPBOARD_DATA        = 4
CLIPBOARD_RELEASE     = 5
VERSION               = 6
CLIENT_DISCONNECTED   = 12

SEL_CLIPBOARD = 0          # VD_AGENT_CLIPBOARD_SELECTION_CLIPBOARD
TYPE_UTF8     = 1          # VD_AGENT_CLIPBOARD_UTF8_TEXT

DEBUG = bool(os.environ.get("VDAGENT_DEBUG"))
def log(*a):
    if DEBUG: print("[vdagent]", *a, file=sys.stderr, flush=True)


class Agent:
    def __init__(self, sock):
        self.s = sock
        self.lock = threading.Lock()
        self.last_local = None
        self.waiting = threading.Event()
        self.received = None

    def send(self, kind, arg1=0, arg2=0, data=b""):
        header = struct.pack("<IIII", kind, arg1, arg2, len(data))
        with self.lock:
            self.s.sendall(header + data)
        log("→", kind, arg1, arg2, len(data))

    def _read(self, n):
        b = b""
        while len(b) < n:
            t = self.s.recv(n - len(b))
            if not t: raise EOFError
            b += t
        return b

    def loop(self):
        while True:
            try:
                kind, a1, a2, size = struct.unpack("<IIII", self._read(16))
                data = self._read(size) if size else b""
            except (EOFError, OSError) as e:
                log("socket closed:", e); return
            log("←", kind, a1, a2, size)

            if kind == CLIPBOARD_GRAB:
                # the host is offering something: ask for it
                self.send(CLIPBOARD_REQUEST, SEL_CLIPBOARD, TYPE_UTF8)

            elif kind == CLIPBOARD_REQUEST:
                text = read_clipboard() or ""
                self.send(CLIPBOARD_DATA, SEL_CLIPBOARD, TYPE_UTF8,
                            text.encode("utf-8"))

            elif kind == CLIPBOARD_DATA:
                if a2 == TYPE_UTF8:
                    text = data.decode("utf-8", "replace")
                    write_clipboard(text)
                    self.last_local = text
                    log("  received from the host:", len(text), "bytes")

            elif kind == VERSION:
                log("  vdagentd version:", data.decode("utf8", "replace").strip())


def read_clipboard():
    try:
        r = subprocess.run(["wl-paste", "--no-newline", "--type", "text/plain"],
                           capture_output=True, timeout=5)
        return r.stdout.decode("utf-8", "replace") if r.returncode == 0 else None
    except Exception:
        return None


def write_clipboard(text):
    try:
        subprocess.run(["wl-copy", "--type", "text/plain;charset=utf-8"],
                       input=text.encode("utf-8"), timeout=5)
    except Exception as e:
        log("wl-copy failed:", e)


def resolution():
    """The real resolution if hyprctl is available; otherwise a sane default."""
    try:
        r = subprocess.run(["hyprctl", "monitors", "-j"], capture_output=True, timeout=4)
        if r.returncode == 0:
            import json
            m = json.loads(r.stdout)[0]
            return int(m["width"]), int(m["height"])
    except Exception:
        pass
    return 1920, 1200


def watch(ag):
    """If the user copies inside the VM, offer it to the host."""
    while True:
        t = read_clipboard()
        if t is not None and t != ag.last_local:
            ag.last_local = t
            if t:
                ag.send(CLIPBOARD_GRAB, SEL_CLIPBOARD, 0,
                          struct.pack("<I", TYPE_UTF8))
        time.sleep(1)


def main():
    for c in ("wl-paste", "wl-copy"):
        if subprocess.run(["sh", "-c", f"command -v {c}"],
                          capture_output=True).returncode != 0:
            print(f"{c} is missing (wl-clipboard package)", file=sys.stderr); return 1
    if not os.path.exists(SOCK):
        print(f"{SOCK} does not exist.", file=sys.stderr)
        print("Start the daemon:  sudo systemctl start spice-vdagentd",
              file=sys.stderr)
        return 1

    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(SOCK)
    ag = Agent(s)

    # The stock agent announces its resolution as soon as it connects;
    # vdagentd uses that to know a live graphical session is behind it.
    # struct vdagentd_guest_xorg_resolution = 5 ints: width, height, x, y,
    # display_id (vdagentd-proto.h:51). If the size does not match exactly,
    # vdagentd drops the agent without a word (vdagentd.c:1088).
    width, height = resolution()
    ag.send(GUEST_XORG_RESOLUTION, width, height,
              struct.pack("<iiiii", width, height, 0, 0, 0))

    ag.last_local = read_clipboard()
    threading.Thread(target=watch, args=(ag,), daemon=True).start()
    try:
        ag.loop()
    except KeyboardInterrupt:
        pass
    finally:
        s.close()
    return 0


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    sys.exit(main())
__PAYLOAD_PROVISION_VDAGENT_PY__
chmod +x "$W/provision/vdagent.py"

cat > "$W/provision/share.sh" <<'__PAYLOAD_PROVISION_SHARE_SH__'
#!/bin/bash
#
#  omarchy-arm-share — mounts the folder you share from UTM.
#
#  UTM has two modes and you pick one in VM Settings -> Sharing:
#
#    VirtFS       a 9p device with mount_tag "share". Mounted directly.
#    SPICE WebDAV the org.spice-space.webdav.0 virtio port. spice-webdavd
#                 serves it on http://localhost:9843/ and davfs2 mounts it.
#
#  This detects which one is active and does the right thing. With no
#  arguments it mounts; --umount unmounts; --status reports what it sees.
#
set -uo pipefail

# The help text is the file's own header, and its END is where the comments
# stop -- not a line number counted by hand. Every one of these ranges either
# overshot and printed a shell directive as the last line of the help, or
# undershot and cut a sentence in half. Computed, so it cannot drift again.
usage_header() { awk 'NR>2 && /^#/ {sub(/^#{0,2} ?/,""); print; next} NR>2 {exit}' "$0"; }

MOUNT_POINT="${OMARCHY_SHARE_MNT:-/mnt/share}"
TAG=share
WEBDAV_PORT=/dev/virtio-ports/org.spice-space.webdav.0
URL=http://localhost:9843/

has_9p()     { grep -qw 9p /proc/filesystems 2>/dev/null && [ -e /sys/bus/virtio/drivers/9pnet_virtio ]; }
has_webdav() { [ -e "$WEBDAV_PORT" ]; }
# CAREFUL: `mountpoint -q` will NOT do here. The fstab entry carries
# x-systemd.automount, so /mnt/share is ALWAYS a mount point -- the autofs one
# -- even with nothing behind it. With mountpoint, this script answered
# "already mounted" and never mounted anything: in SPICE WebDAV mode it could
# not work at all, and the user saw "No such device" when listing it.
is_mounted() {
  local t
  t=$(findmnt -n -o FSTYPE "$MOUNT_POINT" 2>/dev/null | tail -1)
  [ -n "$t" ] && [ "$t" != autofs ]
}

show_state() {
  echo "  mount point:   $MOUNT_POINT"
  echo "  mounted:       $(is_mounted && echo yes || echo no)"
  echo "  VirtFS (9p):   $(has_9p && echo available || echo no)"
  echo "  SPICE WebDAV:  $(has_webdav && echo available || echo no)"
  if has_webdav; then
    echo "  spice-webdavd:    $(systemctl is-active spice-webdavd 2>&1)"
  fi
  is_mounted && { echo "  contents:"; ls -la "$MOUNT_POINT" 2>/dev/null | head -6 | sed 's/^/    /'; }
}

# The account the mount is FOR. Under `sudo omarchy-arm-share` every `id -u`
# in this file answers 0, so the davfs mount below was handed uid=0,gid=0 and
# the desktop account was locked out of its own share with nothing saying so.
# SUDO_UID/SUDO_GID are what sudo leaves behind for exactly this question.
TGT_UID=${SUDO_UID:-$(id -u)}
TGT_GID=${SUDO_GID:-$(id -g)}

do_mount() {
  is_mounted && { echo "already mounted on $MOUNT_POINT"; return 0; }
  sudo mkdir -p "$MOUNT_POINT"

  # 1) VirtFS: the simplest one, if the device is there
  if sudo mount -t 9p -o trans=virtio,version=9p2000.L,rw,msize=512000 "$TAG" "$MOUNT_POINT" 2>/dev/null; then
    # 9p passes host ownership straight through (security_model=mapped-xattr),
    # and UTM's default share is the Mac user's home: uid 501, mode 0750. The
    # guest account is uid 1000, so the mount succeeds and every access is
    # denied -- a failure mode that looks like the share not working at all.
    #
    # The chown is written back as user.virtfs.uid/gid xattrs on the host side,
    # so it is a one-time fix that survives reboots rather than a per-boot
    # hack. Reported and verified end-to-end by RBeach (@BeachFrontMT) in
    # omacom/omarchy discussion #7956.
    # An OWNERSHIP comparison, not an access test. root's access() grants
    # R_OK and W_OK whatever the mode says, so under sudo both tests were
    # unconditionally true, this whole block was skipped, and the next line
    # announced the mount was ready while the desktop account still could not
    # read it.
    if [ "$(stat -c %u "$MOUNT_POINT" 2>/dev/null)" != "$TGT_UID" ]; then
      echo "  host ownership does not match this account; claiming the mount"
      sudo chown "$TGT_UID:$TGT_GID" "$MOUNT_POINT" 2>/dev/null \
        && echo "  chown applied (stored as xattrs on the host: it persists)" \
        || echo "  ! chown failed; the share may be read-only for you"
    fi
    echo "mounted over VirtFS (9p) on $MOUNT_POINT"; return 0
  fi

  # 2) SPICE WebDAV
  if has_webdav; then
    # The fstab autofs owns the mount point and only knows how to mount 9p.
    # While it sits there, davfs cannot mount on top. Release it; if you later
    # pick VirtFS, it comes back on the next boot.
    sudo systemctl stop mnt-share.automount 2>/dev/null || true
    sudo mkdir -p "$MOUNT_POINT"
    sudo systemctl start spice-webdavd 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      curl -s -m 2 -o /dev/null "$URL" && break
      sleep 1
    done
    if ! curl -s -m 3 -o /dev/null "$URL"; then
      echo "spice-webdavd is not answering on $URL" >&2
      echo "  systemctl status spice-webdavd" >&2
      return 1
    fi
    # davfs2 asks for a username and password: neither is needed here
    if printf '\n\n' | sudo mount -t davfs -o rw,uid="$TGT_UID",gid="$TGT_GID" "$URL" "$MOUNT_POINT" 2>/dev/null; then
      echo "mounted over SPICE WebDAV on $MOUNT_POINT"; return 0
    fi
    echo "davfs2 could not mount $URL" >&2
    return 1
  fi

  echo "no shared folder found." >&2
  echo "In UTM: VM Settings -> Sharing -> pick a folder (VirtFS or SPICE WebDAV)," >&2
  echo "then power the VM off and on again." >&2
  return 1
}

case "${1:-}" in
  --umount|-u) sudo umount "$MOUNT_POINT" && echo "unmounted" ;;
  --status|-s) show_state ;;
  -h|--help)   usage_header ;;
  "")          do_mount ;;
  *)           echo "unknown option: $1" >&2; exit 1 ;;
esac
__PAYLOAD_PROVISION_SHARE_SH__
chmod +x "$W/provision/share.sh"

cat > "$W/provision/user.sh" <<'__PAYLOAD_PROVISION_USER_SH__'
#!/bin/bash
#
#  omarchy-arm-user — which account the VM logs in as
#  ────────────────────────────────────────────────────────────────────────────
#  The image logs in as 'omarchy' on its own. If you create another account the
#  VM keeps logging in as the first one, and there is no obvious way to change
#  it: the Omarchy SDDM theme paints the last user, not a list to pick from.
#
#  This switches the autologin without editing files by hand.
#
#    omarchy-arm-user              who it logs in as now
#    omarchy-arm-user ana          log in as 'ana' from the next boot
#    omarchy-arm-user --ask        do not log in on its own; ask for
#                                     username and password
#  ────────────────────────────────────────────────────────────────────────────
set -uo pipefail

# The help text is the file's own header, and its END is where the comments
# stop -- not a line number counted by hand. Every one of these ranges either
# overshot and printed a shell directive as the last line of the help, or
# undershot and cut a sentence in half. Computed, so it cannot drift again.
usage_header() { awk 'NR>2 && /^#/ {sub(/^#{0,2} ?/,""); print; next} NR>2 {exit}' "$0"; }

CONF=/etc/sddm.conf.d/autologin.conf

accounts() { awk -F: '$3>=1000 && $3<65000 {print $1}' /etc/passwd | sort; }
# Every file under /etc/sddm.conf.d that sets an autologin user, in the order
# SDDM reads them, so the last one wins here as it does there. Reading only
# $CONF was wrong in both directions: the shipped image carries TWO of them --
# stage2 writes autologin.conf and sanitize writes 20-autologin.conf -- and
# 'a' sorts after '2', so the file this tool knew about is the one that wins
# while the other stays in force behind it.
autologin_files() { grep -ls '^\[Autologin\]' /etc/sddm.conf.d/*.conf 2>/dev/null; }
current()  { grep -h '^User=' /etc/sddm.conf.d/*.conf 2>/dev/null | tail -1 | cut -d= -f2; }

case "${1:-}" in
  -h|--help) usage_header; exit 0 ;;

  "")
    A=$(current)
    if [ -n "$A" ]; then echo "Logs in automatically as: $A"
    else echo "No autologin: SDDM asks for username and password."; fi
    echo
    echo "Accounts on this machine:"
    accounts | sed "s/^/  /"
    echo
    echo "Change it:  omarchy-arm-user <account>   |   omarchy-arm-user --ask"
    ;;

  # --preguntar was an undocumented Spanish alias; the documented spelling is
  # --ask, and it is the only one now.
  --ask)
    # ALL of them. Removing one of two left the other's [Autologin] block in
    # force: the machine went on logging in without a password while this
    # command reported it had stopped, and `omarchy-arm-user` with no argument
    # agreed with it, because both read the same single file.
    FILES=$(autologin_files)
    [ -n "$FILES" ] || { echo "It was already asking for username and password."; exit 0; }
    for f in $FILES; do
      sudo rm -f "$f" || exit 1
      echo "  removed $f"
    done
    [ -z "$(current)" ] || { echo "!! something still sets an autologin user; not done." >&2; exit 1; }
    echo "Done: from the next boot SDDM will ask for username and password."
    echo
    echo "NOTE: the Omarchy SDDM theme shows the last user who logged in. If it"
    echo "does not let you type a different name, set the autologin again with:"
    echo "    omarchy-arm-user <account>"
    ;;

  *)
    U="$1"
    id "$U" >/dev/null 2>&1 || { echo "no such account '$U'. Available:"; accounts | sed "s/^/  /"; exit 2; }
    [ "$(id -u "$U")" -ge 1000 ] || { echo "'$U' is a system account; it cannot be used to log in."; exit 2; }
    # Keep whatever session was already set: if the bundle was built with
    # 'omarchy' and Session=omarchy is in there, switching user must not
    # switch desktop.
    SES=$([ -f "$CONF" ] && sed -n 's/^Session=//p' "$CONF" | tail -1)
    # find, not `ls | grep`: the session directories are ours, but parsing ls
    # output breaks on any name the shell would have to quote, and the two
    # directories are searched in the order SDDM reads them rather than in
    # whatever order ls happens to concatenate them.
    if [ -z "$SES" ]; then
      for _d in /usr/local/share/wayland-sessions /usr/share/wayland-sessions; do
        [ -d "$_d" ] || continue
        SES=$(find "$_d" -maxdepth 1 -name '*.desktop' -type f 2>/dev/null | sort | head -1)
        [ -n "$SES" ] && { SES=${SES##*/}; SES=${SES%.desktop}; break; }
      done
    fi
    [ -n "$SES" ] || SES=hyprland-uwsm
    printf '[Autologin]\nUser=%s\nSession=%s\n' "$U" "$SES" | sudo tee "$CONF" >/dev/null || exit 1
    echo "Done: from the next boot it logs in as '$U' (session $SES)."
    ;;
esac
__PAYLOAD_PROVISION_USER_SH__
chmod +x "$W/provision/user.sh"

cat > "$W/provision/gpu.sh" <<'__PAYLOAD_PROVISION_GPU_SH__'
#!/bin/bash
#
#  omarchy-arm-gpu - turn hardware GL on or off inside the VM
#  ────────────────────────────────────────────────────────────────────────────
#  The image ships LIBGL_ALWAYS_SOFTWARE=1. That is not a preference: under
#  UTM 4.7 GPU clients map their windows and never paint them, so alacritty and
#  chromium come up black. llvmpipe renders everything correctly, at the cost of
#  the GPU.
#
#  On UTM 5.0.x that bug does not reproduce. Two independent reports -- issue #7
#  and PR #8 on ggalancs/omarchy-arm-utm -- measured a fully GPU-composited
#  desktop with the flag removed, Hyprland's idle CPU dropping from ~17% to ~3%.
#
#  So the right setting depends on the host's UTM version, which the guest
#  cannot reliably detect: the QEMU machine type is not a UTM version indicator.
#  Rather than guess for you, this makes it one command either way, and tells
#  you how to find out which one you want.
#
#    omarchy-arm-gpu           what is set now
#    omarchy-arm-gpu --on      try hardware GL (UTM 5.0.x)
#    omarchy-arm-gpu --off     back to software rendering (safe everywhere)
#  ────────────────────────────────────────────────────────────────────────────
set -uo pipefail

# The help text is the file's own header, and its END is where the comments
# stop -- not a line number counted by hand. Every one of these ranges either
# overshot and printed a shell directive as the last line of the help, or
# undershot and cut a sentence in half. Computed, so it cannot drift again.
usage_header() { awk 'NR>2 && /^#/ {sub(/^#{0,2} ?/,""); print; next} NR>2 {exit}' "$0"; }

CONF=/etc/environment.d/90-vm-graphics.conf

# systemd's environment.d is NOT one file. Every *.conf across four directories
# is applied in lexical order by BASENAME, so ~/.config/environment.d/99-gl.conf
# overrides the file this command edits, and the same basename in a
# higher-priority directory replaces the lower one outright. Reading only $CONF
# meant `--off` could print "software rendering restored" while the session
# still came up on hardware GL -- and the user, told the machine was in the
# safe state, had no reason to look anywhere else. That is the shape of issue
# #7: black windows with the tool reporting everything as it should be.
#
# Priority order for identical basenames, highest first (systemd.environment-
# generator(7)); across different basenames the LAST one lexically wins.
ENVDIRS=("${XDG_CONFIG_HOME:-$HOME/.config}/environment.d" /etc/environment.d /run/environment.d /usr/lib/environment.d)

# And then uwsm, which is not systemd's environment.d at all and beats all of it.
#
# The session is started by `uwsm start`, and uwsm sources uwsm/env, uwsm/env.d/*
# and their per-desktop variants INTO the systemd user manager, on top of
# whatever environment.d already produced. The build writes
# ~/.config/uwsm/env.d/20-vm-graphics with `export LIBGL_ALWAYS_SOFTWARE=1` in
# it, so that file has the last word for the whole graphical session -- and this
# tool could not see it. `--on` commented out the systemd file, found nothing
# else setting the variable, announced hardware GL, and changed nothing: uwsm
# put it straight back at the next login. That is issue #7's symptom exactly,
# reached by the one path the tool was blind to.
#
# These are shell fragments, not *.conf, and they are read last, so they are
# appended after everything above.
UWSM_ENVD="${XDG_CONFIG_HOME:-$HOME/.config}/uwsm/env.d"
uwsm_files() {
  [ -d "$UWSM_ENVD" ] || return 0
  find "$UWSM_ENVD" -maxdepth 1 -type f 2>/dev/null | sort
}

# Every *.conf that will actually be read, in the order systemd reads them.
# Deliberately without an associative array: it must stay runnable on bash 3.2 so
# it can be tested on the machine that builds the image, not only inside it.
env_files() {
  local d b
  for b in $(for d in "${ENVDIRS[@]}"; do
               [ -d "$d" ] || continue
               find "$d" -maxdepth 1 -name '*.conf' -type f -exec basename {} \; 2>/dev/null
             done | sort -u); do
    # First directory in priority order to offer that basename owns it; the
    # copies below are shadowed outright, not merged.
    for d in "${ENVDIRS[@]}"; do
      [ -f "$d/$b" ] && { printf '%s\n' "$d/$b"; break; }
    done
  done
  # Last, because they are applied last.
  uwsm_files
}

# The file that has the last word on LIBGL_ALWAYS_SOFTWARE, and what it says.
# Empty output means nothing sets it anywhere.
# The two file kinds do not accept the same syntax, and reading them with one
# pattern gets one of them wrong.
#
# systemd's environment.d REJECTS a line beginning with `export`: it is not a
# shell, and such a line sets nothing. This project's own test pins that -- and
# broke the moment a single permissive pattern was used for everything, which is
# how this comment came to exist. uwsm's fragments are sourced BY a shell, where
# `export` is the normal form and is exactly what the build writes.
pat_for() {
  case "$1" in
    "$UWSM_ENVD"/*) printf '%s' '^[[:space:]]*(export[[:space:]]+)?LIBGL_ALWAYS_SOFTWARE[[:space:]]*=' ;;
    *)              printf '%s' '^[[:space:]]*LIBGL_ALWAYS_SOFTWARE=' ;;
  esac
}

decider() {
  local f last=""
  while read -r f; do
    grep -qE "$(pat_for "$f")" "$f" 2>/dev/null && last=$f
  done < <(env_files)
  [ -n "$last" ] || return 1
  printf '%s\t%s\n' "$last" \
    "$(grep -E "$(pat_for "$last")" "$last" | tail -1 | cut -d= -f2- | tr -d '\"'"'"' ')"
}

state() {
  local d v
  if d=$(decider); then
    v=${d#*$'\t'}
    case "$v" in 1|true|yes) echo software ;; *) echo hardware ;; esac
  else
    echo hardware
  fi
}

# Says nothing when $CONF is the decider, which is the normal case. When it is
# not, it names the file that wins, because editing $CONF will not help.
warn_override() {
  local d f
  d=$(decider) || return 0
  f=${d%%$'\t'*}
  [ "$f" = "$CONF" ] && return 0
  echo
  echo "  NOTE: $CONF is not what decides this."
  echo "        $f is read later and wins. Edit that one,"
  echo "        or remove its LIBGL_ALWAYS_SOFTWARE line."
}

# Applied to the systemd file AND to the uwsm fragments. Whichever of the two
# this tool leaves alone is the one that decides, and until today it always left
# uwsm alone: --on edited $CONF, saw nothing else setting the variable because it
# was not looking there, and reported success over a session that came back
# software-rendered.
sed_all() {
  local expr=$1; shift
  local f
  for f in "$@"; do
    [ -f "$f" ] || continue
    if [ -w "$f" ]; then
      sed -i -E "$expr" "$f" || return 1
    else
      sudo sed -i -E "$expr" "$f" || return 1
    fi
  done
}

case "${1:-}" in
  -h|--help) usage_header; exit 0 ;;

  "")
    echo "Rendering: $(state)"
    echo
    if [ "$(state)" = software ]; then
      echo "  Windows are drawn by llvmpipe on the CPU. Correct everywhere, but"
      echo "  blur and shadows are off and video is not smooth."
      echo "  On UTM 5.0.x you can probably do better:  omarchy-arm-gpu --on"
    else
      echo "  Hardware GL through virgl. If terminal or browser windows come up"
      echo "  black, your UTM is too old for it:  omarchy-arm-gpu --off"
    fi
    warn_override
    ;;

  --on)
    # Commented rather than deleted: --off has to be able to put it back
    # without knowing what the line said.
    #
    # The pattern mirrors exactly what state() accepts -- leading blanks, an
    # optional quote, and 1/true/yes -- because it was anchored on the literal
    # `^LIBGL_ALWAYS_SOFTWARE=1` while state() has always read the wider set.
    # Against `LIBGL_ALWAYS_SOFTWARE="1"`, which this project's own test asserts
    # must count as software rendering, the sed matched nothing, exited 0, and
    # the line below announced hardware GL was enabled.
    sed_all 's/^([[:space:]]*)((export[[:space:]]+)?LIBGL_ALWAYS_SOFTWARE[[:space:]]*=[[:space:]]*"?(1|true|yes)"?)/\1#\2/' \
            "$CONF" $(uwsm_files) || exit 1
    # Checked, not assumed, the same way --off is.
    if [ "$(state)" = software ]; then
      echo "!! nothing changed: $CONF still selects software rendering." >&2
      warn_override
      exit 1
    fi
    echo "Hardware GL enabled. Log out and back in for it to apply."
    echo
    echo "How to tell whether it worked, once you are back:"
    echo "  glxinfo -B 2>/dev/null | grep -i renderer     # should not say llvmpipe"
    echo "  open a terminal and a browser                 # neither should be black"
    echo
    echo "If anything renders black, undo it:  omarchy-arm-gpu --off"
    warn_override
    ;;

  --off)
    sed_all 's/^([[:space:]]*)#+[[:space:]]*((export[[:space:]]+)?LIBGL_ALWAYS_SOFTWARE[[:space:]]*=)/\1\2/' \
            "$CONF" $(uwsm_files) || exit 1
    grep -q '^LIBGL_ALWAYS_SOFTWARE=1' "$CONF" \
      || printf 'LIBGL_ALWAYS_SOFTWARE=1\n' | sudo tee -a "$CONF" >/dev/null
    echo "Software rendering restored. Log out and back in for it to apply."
    # Checked, not assumed: --off is the escape hatch from a black screen, and
    # an escape hatch that reports success without working is worse than none.
    if [ "$(state)" != software ]; then
      echo "  !! and yet the effective setting is still hardware GL."
    fi
    warn_override
    ;;

  *) echo "unknown option: $1" >&2; exit 1 ;;
esac
__PAYLOAD_PROVISION_GPU_SH__
chmod +x "$W/provision/gpu.sh"

cat > "$W/provision/hyprcheck.sh" <<'__PAYLOAD_PROVISION_HYPRCHECK_SH__'
#!/bin/bash
#
#  omarchy-arm-hypr-check - tells you when the session config lost its
#  bootstrap line, and gives you the one command that puts it back.
#  ────────────────────────────────────────────────────────────────────────────
#  Omarchy's whole session -- every keybinding, the bar, the menu -- is loaded
#  by one line at the end of ~/.config/hypr/hyprland.lua:
#
#    dofile((os.getenv("OMARCHY_PATH") or "/usr/share/omarchy") .. "/default/hypr/bootstrap.lua")
#
#  Without it Hyprland starts with no binds registered. Nothing crashes and
#  nothing is logged: the desktop is simply inert, and SUPER+anything does
#  nothing. The trap closes because the obvious reactions -- SUPER+R, `uwsm
#  stop` -- land on the SDDM greeter, and SDDM only auto-logs-in when the
#  service starts, so getting back in needs a password.
#
#  This does NOT rewrite the file on its own. In the case it was written for
#  the line had been deleted by hand, in the user's own editing session, and a
#  guard that silently restores what somebody chose to delete is its own bug.
#  It says what is wrong and offers --fix.
#
#  Usage:
#    omarchy-arm-hypr-check          report only
#    omarchy-arm-hypr-check --fix    append the line and reload
#
#  Runs from /etc/profile.d on login, where it is silent unless something is
#  actually wrong -- and a terminal is exactly what you still have when the
#  desktop is inert.
set -u

# The help text is the file's own header, and its END is where the comments
# stop -- not a line number counted by hand. Every one of these ranges either
# overshot and printed a shell directive as the last line of the help, or
# undershot and cut a sentence in half. Computed, so it cannot drift again.
usage_header() { awk 'NR>2 && /^#/ {sub(/^#{0,2} ?/,""); print; next} NR>2 {exit}' "$0"; }


CONF="${HYPRLAND_LUA:-$HOME/.config/hypr/hyprland.lua}"
LINE='dofile((os.getenv("OMARCHY_PATH") or "/usr/share/omarchy") .. "/default/hypr/bootstrap.lua")'

case "${1:-}" in
  -h|--help) usage_header; exit 0 ;;
esac

[ -f "$CONF" ] || exit 0          # not an Omarchy session; say nothing

# Only the bootstrap call matters, not the exact spelling: a user may have
# written their own OMARCHY_PATH or split it over lines.
#
# But it has to be a CALL, not a mention. A bare match accepted a Lua-commented
# `-- dofile(... bootstrap.lua)`, and `--fix` -- run from the inert desktop this
# tool exists for -- answered "already loads bootstrap.lua; nothing to do" about
# a file that loads nothing at all. The pattern below still tolerates the split
# form: a continuation line starts with `..`, whose first character is not a
# space and not the `-` of a Lua comment.
if grep -qE '^[[:space:]]*[^-[:space:]].*bootstrap\.lua' "$CONF"; then
  [ "${1:-}" = "--fix" ] && echo "  $CONF already loads bootstrap.lua; nothing to do"
  exit 0
fi

if [ "${1:-}" = "--fix" ]; then
  cp -a "$CONF" "$CONF.bak.$(date +%s)" 2>/dev/null
  printf '\n%s\n' "$LINE" >> "$CONF"
  echo "  bootstrap line appended to $CONF (previous copy kept as $CONF.bak.*)"
  if command -v hyprctl >/dev/null 2>&1 && hyprctl reload >/dev/null 2>&1; then
    echo "  hyprctl reload done"
  else
    echo "  run 'hyprctl reload' inside the session to apply it"
  fi
  exit 0
fi

cat <<EOF

  Hyprland has no bindings: $CONF does not load Omarchy's bootstrap.
  That is why SUPER and the menu do nothing. To put it back:

      omarchy-arm-hypr-check --fix

  Do NOT press SUPER+R or run 'uwsm stop' first. Both land you on the SDDM
  greeter, which asks for a password you may not be able to type from there.

EOF
exit 1
__PAYLOAD_PROVISION_HYPRCHECK_SH__
chmod +x "$W/provision/hyprcheck.sh"

cat > "$W/provision/display.sh" <<'__PAYLOAD_PROVISION_DISPLAY_SH__'
#!/bin/bash
#
#  omarchy-arm-display - switches the guest between the shipped 1920x1200
#  desktop and a Retina 3840x2400 at scale 2.
#  ────────────────────────────────────────────────────────────────────────────
#  Proposed as the default by Fail-Safe in PR #8, corroborated independently by
#  gillesgoetsch in issue #7. Measured here on the packaged image under UTM
#  4.7.5: the mode is in the virtual output's availableModes, `hyprctl reload`
#  applies it with no restart, and the session survives intact -- 228 binds,
#  no errors. The claim in that PR is correct, and it holds on 4.7 as well as
#  on the 5.0.4 beta it was tested on.
#
#  It is not the default, for one reason the reports do not mention: the image
#  renders in software (LIBGL_ALWAYS_SOFTWARE=1, because GPU clients come up
#  black under UTM 4.7). 3840x2400 is 9,216,000 pixels against 2,304,000 --
#  four times as many, through llvmpipe, for every user who has not turned the
#  GPU on. Crisp text is worth that on a machine that can afford it and is not
#  worth it on one that cannot, and only the person at the keyboard knows
#  which they have.
#
#  Usage:
#    omarchy-arm-display --retina    3840x2400 at scale 2
#    omarchy-arm-display --default   1920x1200 at scale 1
#    omarchy-arm-display --status    what is in effect
#
#  Enable "Retina Mode" in the VM's Display settings in UTM first, or macOS
#  scales the 4K framebuffer down and the sharpness is lost.
#
#  Pairs with `omarchy-arm-gpu --on` where the host supports it: that is what
#  makes the extra pixels cheap.
set -u

# The help text is the header, and the range has to stop at the last line of
# it. Written as a literal `3,31p` it ran one line past and printed `set -u` as
# the last line of --help. Six shipped commands did the same thing; the range
# is computed here instead of counted by hand.
usage() {
  awk 'NR>2 && /^#/ {sub(/^#{0,2} ?/,""); print; next} NR>2 {exit}' "$0"
}

# --help before the session check. Asking a command how to use it must work
# from anywhere, and this exited 1 with "is this an Omarchy session?" for
# anyone reading the help over ssh or from a TTY.
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

MON="$HOME/.config/hypr/monitors.lua"
[ -f "$MON" ] || { echo "  $MON not found: is this an Omarchy session?" >&2; exit 1; }

show() {
  echo "  config: $(grep -vE '^\s*--' "$MON" | grep -o 'mode = "[^"]*", position = "[^"]*", scale = [0-9]*' | head -1)"
  echo "  GDK_SCALE: $(grep -vE '^\s*--' "$MON" | grep -o 'GDK_SCALE", "[0-9]*' | head -1 | grep -o '[0-9]*$')"
  # timeout, because hyprctl blocks when it cannot reach a session: called from
  # outside the graphical session -- over the guest agent, or from a serial
  # console -- `--status` hung with no output at all rather than saying it
  # could not ask.
  if command -v hyprctl >/dev/null 2>&1; then
    local live
    # `timeout` is coreutils and the guest has it; guarded so this file can be
    # exercised on a machine that does not, which is where it gets written.
    if command -v timeout >/dev/null 2>&1; then
      live=$(timeout 5 hyprctl monitors 2>/dev/null)
    else
      live=$(hyprctl monitors 2>/dev/null)
    fi
    if [ -n "$live" ]; then
      echo "  live:   $(printf '%s' "$live" | grep -E '^[[:space:]]+[0-9]+x[0-9]+@' | head -1 | tr -s ' ')"
      echo "  scale:  $(printf '%s' "$live" | grep -m1 'scale:' | tr -s ' ')"
    else
      echo "  live:   (no Hyprland session reachable from here)"
    fi
  fi
}

apply() {
  local mode="$1" scale="$2" gdk="$3" tmp
  # A temporary file and mv rather than `sed -i`: in-place editing needs an
  # empty argument on BSD sed and no argument on GNU, so `sed -i` would only
  # run on one of them. This runs on the guest, but a script that cannot be
  # tested on the machine that writes it does not get shipped.
  tmp=$(mktemp) || { echo "  cannot create a temporary file" >&2; return 1; }
  # `[0-9]*x[0-9]*@[0-9]*` did not match the word "preferred", so once the mode
  # was that -- by --auto, by fixes/03, or by hand -- no later --retina or
  # --default could change it back: the pattern found nothing and the user was
  # told the mode had been applied.
  #
  # `-E`, not an escaped alternation. `\|` is a GNU extension that BSD sed does
  # not implement, and the first version of this fix used it: correct in the
  # guest, and silently a no-op anywhere else. ERE is understood by both, and
  # tested here in all nine directions between the three modes.
  sed -E -e "s/mode = \"(preferred|[0-9]+x[0-9]+@[0-9]+)\"/mode = \"$mode\"/" \
      -e "s/(position = \"0x0\", scale = )[0-9]+/\1$scale/" \
      -e "s/hl\.env\(\"GDK_SCALE\", \"[0-9]+\"\)/hl.env(\"GDK_SCALE\", \"$gdk\")/" \
      "$MON" > "$tmp" || { rm -f "$tmp"; echo "  could not rewrite $MON" >&2; return 1; }
  # sed exits 0 when it matches NOTHING, so this reported success over a file
  # it had not touched. monitors.lua legitimately comes in other shapes -- the
  # `mode = "preferred"` form is documented inside the very file this edits, and
  # fixes/03 writes it -- and against those none of the three expressions match.
  # The user was told the resolution had been applied and reloaded, and one line
  # later show() printed the old configuration back at them.
  # Two different reasons for "the file did not change", and they need
  # different answers: the sed matched nothing, or it matched and the value was
  # already what was asked for. The guard added to catch the first one reported
  # the second one as an unrecognisable file -- so `--default` on a stock image
  # told the user to restore the stock file they already had, and exited 1.
  if cmp -s "$MON" "$tmp" \
     && grep -q "mode = \"$mode\"" "$MON" \
     && grep -q "scale = $scale" "$MON"; then
    rm -f "$tmp"
    echo "  already set: $mode at scale $scale"
    show
    return 0
  fi
  if cmp -s "$MON" "$tmp"; then
    rm -f "$tmp"
    echo "  !! nothing changed: $MON is not in the shape this tool edits."
    echo "     It looks for mode, position and scale written as the shipped"
    echo "     file writes them. Edit it by hand, or restore the stock file."
    show
    return 1
  fi
  # The backup is taken HERE, once we know the file is about to change. Taken
  # at the top of the function it accumulated one copy per invocation, including
  # every run that changed nothing and returned 1.
  cp -a "$MON" "$MON.bak.$(date +%s)"
  mv "$tmp" "$MON" || { rm -f "$tmp"; echo "  could not rewrite $MON" >&2; return 1; }
  if command -v hyprctl >/dev/null 2>&1 && hyprctl reload >/dev/null 2>&1; then
    echo "  applied and reloaded"
  else
    echo "  written; run 'hyprctl reload' inside the session to apply it"
  fi
  show
}

case "${1:-}" in
  --retina)
    # 3840x2400, not the 3840x2160 the PR proposed: 2160 is 16:9 and every
    # Mac panel this image targets is 16:10, so a 4K-television mode letterboxes
    # the window with black bars top and bottom. 3840x2400 is exactly the
    # shipped 1920x1200 doubled -- same aspect, four times the pixels, and the
    # logical desktop stays 1920x1200. Confirmed on a 3456x2234 MacBook panel.
    #
    # It is not in the output's availableModes and works anyway: virtio-gpu
    # takes arbitrary modes, which is also how gillesgoetsch reached 4112x2570.
    #
    # GDK_SCALE stays 1: Hyprland's scale already handles GTK apps, and setting
    # both doubles twice, which is how you get comically large windows.
    # The advice only makes sense if the mode was actually applied.
    apply 3840x2400@60 2 1 || exit 1
    echo "  enable Retina Mode in UTM's Display settings if you have not"
    ;;
  --default)  apply 1920x1200@60 1 1 || exit 1 ;;
    --auto)
      # Hands the mode back to the guest, so the desktop follows the UTM window
      # instead of staying at the size this image ships. That is what removes the
      # black bars when the window is dragged to a monitor of a different shape:
      # 1920x1200 is 16:10, and on a 16:9 panel a fixed mode can only be
      # letterboxed. It also restores a 1:1 pointer mapping, since an absolute
      # SPICE pointer drifts when the guest and the window disagree on size.
      #
      # The cost is real and measured, which is why this is an option and not the
      # default: with "preferred" the session comes up at 1280x800@75. Measured
      # inside UTM on 2026-09-09 by reloading a published image with the mode set
      # this way. That is the same 1280x800 the comment in stage3.sh has always
      # named, so the reason the mode was pinned has not expired.
      #
      # UTM's own "Resize display to window" has to be on for the following part
      # to work; the bundle ships DynamicResolution enabled.
      apply preferred 1 1 || exit 1
      echo "  the desktop now follows the UTM window; it starts at 1280x800"
      echo "  and resizes as the window changes. --default pins it back."
      ;;
  --status)   show ;;
  -h|--help)  usage ;;
  *)          usage; exit 1 ;;
esac
__PAYLOAD_PROVISION_DISPLAY_SH__
chmod +x "$W/provision/display.sh"

cat > "$W/provision/hyprlocal.sh" <<'__PAYLOAD_PROVISION_HYPRLOCAL_SH__'
#!/bin/bash
#
#  omarchy-arm-hypr-local - reports on the packages this image compiled during
#  its build instead of installing them, and puts the distribution's back.
#  ────────────────────────────────────────────────────────────────────────────
#  Arch Linux ARM's repository can be unable to install its own desktop. On
#  2026-09-04 it rebuilt hyprtoolkit at 06:14:39 UTC against the aquamarine it
#  still had, then published aquamarine 0.15.0-2 thirty-one minutes later. From
#  that moment hyprland and hyprtoolkit both asked for libaquamarine.so=13-64
#  and the only aquamarine in the index provided =14-64. There is no archive of
#  older aarch64 packages to fall back on, so this image compiled the two of
#  them from Arch Linux's own recipes.
#
#  The two are NOT symmetrical, and that is the thing worth understanding:
#
#    hyprland 0.56.2-0.1  sorts BELOW any 0.56.2-N the distribution could
#                         publish, so an ordinary update replaces it by itself.
#    hyprtoolkit 0.5.4-5.1 sorts ABOVE the 0.5.4-5 in the repository. The likely
#                         repair upstream is a rebuild carrying that same
#                         version string, and pacman does not act on an equal
#                         version. That one waits for --replace.
#
#  This does NOT act on its own, for the same reason omarchy-arm-hypr-check does
#  not: replacing the compositor and its toolkit under a live session, with
#  hyprpaper and the dialogs running against the old library, is a logout, not
#  an upgrade. It reports; --replace acts when you ask.
#
#  Usage:
#    omarchy-arm-hypr-local            what is installed, what the repository
#                                      has, and whether it can be resolved yet
#    omarchy-arm-hypr-local --replace  put the distribution's packages back,
#                                      for whichever of them is possible today
#    omarchy-arm-hypr-local --force    with --replace, do it even inside a
#                                      running Hyprland session
#    omarchy-arm-hypr-local --recipe   print how these were built, so anyone
#                                      can reproduce or repeat it
#  ────────────────────────────────────────────────────────────────────────────
set -uo pipefail

REC=/usr/local/share/omarchy-arm/built-from-source.txt
c_ok=$'\033[32m'; c_warn=$'\033[33m'; c_hi=$'\033[1;36m'; c_off=$'\033[0m'

# The help text is the file's own header, and its END is where the comments
# stop -- not a line number counted by hand. Every one of these ranges either
# overshot and printed a shell directive as the last line of the help, or
# undershot and cut a sentence in half. Computed, so it cannot drift again.
usage() { awk 'NR>2 && /^#/ {sub(/^#{0,2} ?/,""); print; next} NR>2 {exit}' "$0"; }

entries() { [ -f "$REC" ] && grep -vE '^#|^[[:space:]]*$' "$REC" || true; }

# Options BEFORE the record guards. An image that compiled nothing -- which is
# the healthy, normal case, and the one stage2 writes a header-only record for
# on every build -- answered `--help` with "Nothing was compiled during this
# build" and exit 0, and answered a typo the same way. Asking a command how to
# use it, and being told when you have misspelled a flag, must not depend on
# what the machine happens to contain. Same ordering as omarchy-arm-display.
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  ""|--replace|--recipe|--force) : ;;
  *) echo "unknown option: $1" >&2; usage >&2; exit 1 ;;
esac

if [ ! -f "$REC" ]; then
  echo "  No record at $REC."
  echo "  This image does not carry one, so nothing here was compiled locally."
  exit 0
fi
if [ -z "$(entries)" ]; then
  echo "  ${c_ok}Nothing was compiled during this build.${c_off}"
  echo "  Every package came from Arch Linux ARM. There is nothing to replace."
  exit 0
fi

MODE=report; FORCE=0
while (($#)); do
  case "$1" in
    --replace) MODE=replace; shift ;;
    --recipe)  MODE=recipe; shift ;;
    --force)   FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [ "$MODE" = recipe ]; then
  echo
  echo "  How these packages were built. Everything is pinned, so anyone can"
  echo "  fetch the same bytes and check them."
  echo
  while IFS=$'\t' read -r name ver recipe tag pbsha srcsha when why; do
    cat <<RECIPE
  ${c_hi}$name $ver${c_off}
    recipe   $recipe/-/raw/$tag/PKGBUILD
    tag      $tag
    PKGBUILD sha256  $pbsha
    source   sha256  $srcsha
    built    $when
    reason   $why

    curl -fsSL '$recipe/-/raw/$tag/PKGBUILD' -o PKGBUILD
    sha256sum PKGBUILD          # must be $pbsha
    # then the one line this build changed:
    #   pkgrel -> ${ver#*-}
    makepkg -s --noconfirm --nocheck$([ "$name" = hyprtoolkit ] && echo ' --ignorearch')

RECIPE
  done < <(entries)
  exit 0
fi

# ---------------------------------------------------------------- report
echo
echo "  ${c_hi}Packages compiled during this image's build${c_off}"
echo
NOW=$(date -u +%s)
HANDBACK=()
while IFS=$'\t' read -r name ver recipe tag pbsha srcsha when why; do
  inst=$(pacman -Q "$name" 2>/dev/null | awk '{print $2}')
  repo=$(pacman -Si "extra/$name" 2>/dev/null | awk '/^Version/{print $3; exit}')
  # Age from the record, because "the repositories have not caught up" is the
  # answer this will most often have to give, and a number makes it useful.
  age=""
  if built=$(date -u -d "$when" +%s 2>/dev/null) || built=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$when" +%s 2>/dev/null); then
    age=" ($(( (NOW - built) / 86400 )) days ago)"
  fi
  printf '  %-14s installed %-12s repository %-12s\n' "$name" "${inst:-none}" "${repo:-absent}"
  printf '                 built %s%s\n' "$when" "$age"
  # Two separate questions, and a package is only ready to hand back when both
  # answer yes. Appending on the first and trying to remove on the second is how
  # this was written first, and ${ARRAY[@]/x} rewrites a substring rather than
  # dropping an element -- it left a mangled entry behind.
  # Compared against the TAG this was built from, not against what is
  # installed. Our pkgrel carries a local suffix on purpose -- hyprtoolkit
  # ships as 0.5.4-5.1 over upstream's 0.5.4-5 -- so measuring the repository
  # against the installed version meant our own suffix always won, repo_ahead
  # stayed 0 for ever, and `--replace` answered "Nothing to replace" in exactly
  # the case it exists for. The line further down says so itself: "an equal
  # version must still be replaced, which is exactly the hyprtoolkit case this
  # command exists for". The gate contradicted the action.
  #
  # Arch Linux ARM normally rebuilds a package without touching its pkgrel, so
  # "caught up" here means: the repository now offers at least the upstream
  # version we based ours on. Whether it can actually be installed is the
  # separate question below, and both have to answer yes.
  repo_ahead=0; pac_ok=0
  if [ -z "$repo" ]; then
    echo "                 ${c_warn}the repository does not carry it at all${c_off}"
  elif [ "$(vercmp "$repo" "${tag:-0}")" -lt 0 ]; then
    echo "                 ${c_warn}the repository is still behind $tag${c_off}"
  else
    echo "                 ${c_ok}the repository has caught up${c_off}"
    repo_ahead=1
  fi
  # Whether it RESOLVES is a different question from whether a version exists:
  # the original breakage was a version that existed and could not be installed.
  if pacman -Sp --noconfirm "extra/$name" >/dev/null 2>&1; then
    echo "                 pacman can resolve extra/$name today"
    pac_ok=1
  else
    echo "                 ${c_warn}pacman still cannot resolve extra/$name${c_off}"
  fi
  [ "$repo_ahead" = 1 ] && [ "$pac_ok" = 1 ] && HANDBACK+=("$name")
  echo
done < <(entries)

if [ "$MODE" = report ]; then
  if [ "${#HANDBACK[@]}" -gt 0 ] && [ -n "${HANDBACK[0]:-}" ]; then
    echo "  ${c_ok}Ready to hand back to the distribution:${c_off} ${HANDBACK[*]}"
    echo "    omarchy-arm-hypr-local --replace"
  else
    echo "  Nothing can be handed back yet. Arch Linux ARM has not published a"
    echo "  build that supersedes these, or still cannot resolve them."
    echo "  There is no deadline: that index carries soname breaks years old."
  fi
  echo
  echo "  Verify any of this yourself:"
  echo "    pacman -Qi hyprland | grep -E 'Version|Packager|Validated'"
  echo "    cat $REC"
  echo "    pacman -Dk"
  exit 0
fi

# ---------------------------------------------------------------- replace
if [ "${#HANDBACK[@]}" -eq 0 ] || [ -z "${HANDBACK[0]:-}" ]; then
  echo "  Nothing to replace: the repository has not superseded any of these yet."
  exit 1
fi
if pgrep -x Hyprland >/dev/null 2>&1 && [ "$FORCE" != 1 ]; then
  echo "  ${c_warn}Hyprland is running.${c_off}"
  # Name what is actually being handed back. This said "/usr/bin/Hyprland and
  # /usr/lib/libhyprtoolkit.so.5" whatever HANDBACK held -- the same fixed-string
  # habit that had the motd announcing a hyprtoolkit build that never happened.
  echo "  Replacing ${HANDBACK[*]} underneath a live session, with hyprpaper and"
  echo "  the dialogs linked against the libraries being swapped, is a logout"
  echo "  rather than an upgrade. Log out to a TTY and run it there, or pass"
  echo "  --force if you know what you are doing."
  exit 1
fi
echo "  Syncing first: without it this can target a version the mirror no"
echo "  longer carries."
sudo pacman -Sy --noconfirm >/dev/null || { echo "  could not sync"; exit 1; }
for p in "${HANDBACK[@]}"; do
  echo "  $p: $(pacman -Q "$p" 2>/dev/null | awk '{print $2}') -> $(pacman -Si "extra/$p" 2>/dev/null | awk '/^Version/{print $3; exit}')"
done
# Explicit -S with no --needed: an equal version must still be replaced, which
# is exactly the hyprtoolkit case this command exists for.
sudo pacman -S --noconfirm "${HANDBACK[@]}" || { echo "  the replacement failed; nothing was changed for the rest"; exit 1; }
echo
echo "  ${c_ok}Done.${c_off} Log out and back in so the session picks up the new libraries."
echo "  The record at $REC is left as it is: it documents what this image shipped."
__PAYLOAD_PROVISION_HYPRLOCAL_SH__
chmod +x "$W/provision/hyprlocal.sh"

mkdir -p "$W/scripts"
cat > "$W/scripts/build.exp" <<'__PAYLOAD_SCRIPTS_BUILD_EXP__'
#!/usr/bin/expect -f
# Drives the build over the Alpine live system's serial console.
set timeout 900
log_user 1
match_max 400000

# UNBUFFERED to disk. The builder redirects this script's stdout into
# $W/logs/build.log, and a redirected stdout is block-buffered: during a quiet
# stretch -- stage3 compiling a tool, every line of makepkg going to a file --
# the log stops moving and a healthy build is indistinguishable from a hung
# one. check-image.sh already says this in its own words; neither harness had
# it.
if {[info exists env(TRANSCRIPT)]} {
  log_file -a $env(TRANSCRIPT)
} else {
  log_file -a "/tmp/omarchy-build-session.log"
}

proc die {code msg} { puts "\n!! $msg"; exit $code }
proc wait_for {pat code msg {t 900}} {
    set timeout $t
    expect {
        -ex $pat {}
        timeout  { die $code "TIMEOUT: $msg" }
        eof      { die [expr {$code+40}] "unexpected EOF: $msg" }
    }
}

# write_payloads substitutes @OMARM_ROOT@ when it deploys this file. If the
# marker is still there, it is running from a clone of the repository: the root
# then comes from OMARM_ROOT or the current directory.
set ROOT "@OMARM_ROOT@"
if {[string match "@*@" $ROOT]} {
  set ROOT [expr {[info exists env(OMARM_ROOT)] ? $env(OMARM_ROOT) : [pwd]}]
}
# Braced, not bare. Tcl word-splits an unbraced $ROOT, so a build directory
# with a space in it spawned the wrong argv and expect reported a login
# timeout that never mentioned the path.
spawn -noecho "$ROOT/scripts/qemu-build.sh"

# --- Alpine live login (root, no password)
wait_for "localhost login:" 10 "the Alpine live environment never reached the login" 300
send "root\r"
wait_for "localhost:~#" 11 "no root shell in Alpine" 120

send "export PS1='RDY> '; echo TOK_SH_\$?\r"
wait_for "TOK_SH_0" 12 "could not set the prompt" 60

# --- locate and mount the provisioning ISO
send "mkdir -p /media/prov; for d in /dev/vd? /dev/sr?; do mount -t iso9660 -o ro \$d /media/prov 2>/dev/null && \[ -f /media/prov/stage1.sh \] && break; umount /media/prov 2>/dev/null; done; ls /media/prov; echo TOK_PROV_\$?\r"
wait_for "TOK_PROV_0" 13 "the provisioning ISO was not found" 120

send "test -s /media/prov/alarm-rootfs.tgz; echo TOK_TGZ_\$?\r"
wait_for "TOK_TGZ_0" 14 "the Arch Linux ARM rootfs is missing from the ISO" 60

# --- the full build (partitioning + chroot + packages + dotfiles)
#
# NOT `set timeout -1`. It used to be, and a stalled mirror hung a build for
# twenty hours in "Retrieving packages...": pacman runs with
# DisableDownloadTimeout -- deliberately, so a ten-second stall does not abort
# an hour of work -- which means it waits forever rather than failing, and with
# no timeout here nothing above it noticed either. Removing the abort on slow
# downloads traded spurious failures for infinite hangs.
#
# This is an inactivity timeout, not a total one: expect resets it on every
# byte received, so a long-but-progressing build is safe and only true silence
# trips it.
#
# 90 minutes. Set twice too low before this, and both times against a number
# already written down: 20 minutes died on the tool builds, then 45 died
# compiling Qt6 + OBS -- which stage3's own comment puts at ~45 min on its own,
# so 45 was the one figure guaranteed to be too small. A bound below the
# longest legitimate silence is not a safety net, it is a second way to lose a
# build, and it cost two.
#
# The number that matters is the longest stretch with NO output, not the
# longest step. OBS compiles for the better part of an hour without a line
# reaching the serial console. 90 minutes clears that with room, and is still
# thirteen times shorter than the twenty hours the unbounded version hung for.
#
# The silence is not incidental: omarchy-arm-extras runs makepkg with
# --noprogressbar, so a long compile prints nothing at all. One run did the
# whole build including OBS in 57 minutes; another spent more than 45 inside
# OBS alone. Compile time varies enough that no bound can distinguish slow from
# stuck.
#
# So this is a bound, not a diagnosis -- which is exactly why it asks the guest
# what it was doing before giving up. That question is what settled it: the
# answer came back `cc1plus ... VolumeMeter.cpp.o` and `makepkg -si`, which is
# a healthy build, not a stalled mirror. Without it there was only a guess, and
# the guess was wrong twice in a row.
#
# And when it does fire, it asks the guest what it was doing before giving up.
# Otherwise the report is a guess -- "a mirror has probably stalled" -- which is
# exactly what it was, and a guess is not evidence.
set timeout 5400
# stage1.sh emits the TOK_BUILD_<rc> token itself (piping into tee would mask
# the return code).
send "export DISK=/dev/vda; sh /media/prov/stage1.sh 2>&1 | tee /tmp/build.log\r"

# A TRUE inactivity timer, which this was not. Measured on 2026-09-05 with a
# five-line expect script: `set timeout 5` against a process printing every two
# seconds expires at five seconds anyway. expect's timeout is a budget for the
# whole `expect` command; incoming output does not reset it.
#
# So this was "the three stages have 90 minutes in total", not "90 minutes of
# silence" -- and the run that found it was killed at 22:49 while stage3 was
# quietly compiling Omarchy's tools, with the guest perfectly healthy. Adding
# the local Hyprland compile (~30 min) is what pushed the total past the
# budget; the heartbeat stage2 prints once a minute did nothing to prevent it,
# although its comment says it does.
#
# The catch-all at the end is what fixes it: exp_continue resets the timeout
# timer, so any output re-arms the 5400 s. It matches a NEWLINE rather than
# `.+` on purpose -- expect consumes what it matches, and `.+` can eat a buffer
# ending in a half-arrived "TOK_BUI" so the token never matches. Matching \n
# consumes only up to the first line break and leaves the rest in the buffer.
# The token patterns are listed first, so a chunk carrying one still wins.
expect {
    timeout {
        puts "\n\n!!!!!! THE BUILD STALLED !!!!!!"
        puts "No output for 90 minutes. Asking the guest what it was doing:\n"
        # Ctrl-C the foreground job, then look. Whatever answers here is the
        # difference between "a mirror stalled" and "a compile was quiet".
        send "\003"
        set timeout 60
        expect { -re {[#$] $} {} timeout {} }
        send "ps ax | grep -aE 'curl|wget|git|pacman|makepkg|cc1|rustc|zig' | grep -v grep | head -20; echo TOK_DIAG_\$?\r"
        expect { -ex "TOK_DIAG_" {} timeout { puts "  (the guest does not answer: it is hung, not slow)" } }
        send "tail -n 25 /tmp/build.log; echo TOK_TAIL2_\$?\r"
        expect { -ex "TOK_TAIL2_" {} timeout {} }
        exit 22
    }
    -ex "TOK_BUILD_0" {
        puts "\n\n==========================================="
        puts "   BUILD COMPLETE"
        puts "===========================================\n"
    }
    -re {TOK_BUILD_[1-9][0-9]*} {
        puts "\n\n!!!!!! THE BUILD FAILED !!!!!!\n"
        set timeout 300
        send "echo; echo ---- last 80 lines ----; tail -n 80 /tmp/build.log; echo TOK_TAIL_\$?\r"
        catch { wait_for "TOK_TAIL_" 15 "tail" 300 }
        exit 20
    }
    eof { die 16 "EOF during the build" }
    # Any other line: keep waiting, and re-arm the clock. See the block comment
    # above -- without this the timeout is a total budget for the whole build.
    -re {\n} { exp_continue }
}

# --- verification of the resulting disk
set timeout 600
send "mount -o subvol=@ /dev/vda2 /mnt 2>/dev/null || mount /dev/vda2 /mnt; mount /dev/vda1 /mnt/boot 2>/dev/null; echo '==== VERIFICATION ===='; echo '-- ESP --'; find /mnt/boot -maxdepth 3 | head -40; echo '-- kernel --'; ls -la /mnt/boot/Image* /mnt/boot/initramfs* 2>/dev/null; echo '-- user --'; ls -la /mnt/home/; echo '-- dotfiles --'; for h in /mnt/home/*/; do echo \"  \$h:\"; ls \"\$h/.config\" 2>/dev/null | tr '\\n' ' '; echo; done; echo; echo '-- hyprland --'; ls -la /mnt/usr/bin/Hyprland 2>/dev/null; echo TOK_VERIFY_\$?\r"
# TOK_VERIFY_0, not the prefix. `wait_for "TOK_VERIFY_"` matched TOK_VERIFY_2
# -- Hyprland absent from the installed system -- exactly as happily as
# TOK_VERIFY_0, so the one post-install probe for the compositor binary could
# never report its absence.
#
# And NOT `catch { wait_for ... }`. The comment used to say the catch made this
# a report rather than a gate; it did not. wait_for's failure paths call `die`,
# which calls `exit`, and Tcl's exit is process termination, not a TCL_ERROR --
# `catch` cannot intercept it. So a missing Hyprland aborted the script here
# and skipped the `sync; umount -R /mnt; poweroff -f` on the next line, on a
# disk QEMU has open with cache=writeback. The report was a gate, and one that
# left the image unflushed.
# A TOKEN, not just a note. The whole of expect's output goes into
# $W/logs/build.log, which the caller only prints inside its two die branches,
# so a `puts` here was written where nothing reads it: the arm could report a
# missing compositor and still not turn anything red. The token below is
# grepped by ph_build, which is what makes this a check rather than a remark.
# (The run would still have died two phases later at verify, on the same
# condition; what was lost is the cheap early signal, and the utm phase runs
# for nothing in between.)
# Wrapped, because there are two ways this can lose the verdict and only one of
# them is an `eof` arm. If the guest dies DURING this expect, eof fires and the
# arm runs. If it died earlier, the spawn is already closed and `expect` itself
# raises "spawn id expN not open" -- no arm runs at all, and the script dies
# here. Both were measured with expect 5.45.4 rather than reasoned about; the
# second one is what a minimal reproduction actually produced.
if {[catch {
    expect {
        -ex "TOK_VERIFY_0"          {}
        -re {TOK_VERIFY_[1-9][0-9]*} { puts "\n!! the post-install check reported a problem (Hyprland missing?)"; set VERIFY_BAD 1 }
        timeout                      { puts "\n!! the post-install check timed out"; set VERIFY_BAD 1 }
        eof                          { puts "\n!! EOF during the post-install check"
                                       set VERIFY_BAD 1; set SPAWN_GONE 1 }
    }
} _err]} {
    puts "\n!! the post-install check could not run: $_err"
    set VERIFY_BAD 1; set SPAWN_GONE 1
}

# Ask it to power off, wait, and then do not depend on the answer.
#
# `expect eof` on its own is a trap with a very long fuse. expect's exit closes
# the spawn and WAITS for it, and qemu-build.sh ends in `exec qemu-system-...`,
# so this pid is QEMU itself: a guest that never reaches poweroff leaves this
# script blocked for ever on a child that will not die -- with the build long
# finished and the verdict already decided. check-image.sh hung exactly like
# this for twelve hours, and fixing it there left the same shape standing here
# in the harness that matters most.
# Nothing below may be allowed to prevent the verdict from being printed.
#
# The eof arm above sets VERIFY_BAD and fell straight into this send. After EOF
# the spawn is gone, `send` on a closed spawn raises an uncaught Tcl error, and
# the script died right here -- before line 212, where TOK_VERIFY_BAD is
# printed. The caller reads tokens and not exit codes, so it saw TOK_BUILD_0,
# found no TOK_VERIFY_BAD, and reported "disk built" for a build whose guest had
# vanished before anything checked it. Reproduced with expect 5.45.4.
#
# So: skip the shutdown when the guest is already gone, and wrap what remains in
# catch, because any other way the spawn can close early would cost the verdict
# in exactly the same way.
if {[info exists SPAWN_GONE]} {
    puts "\n!! the guest is already gone; there is nothing to power off"
} else {
  catch {
send "sync; umount -R /mnt 2>/dev/null; poweroff -f\r"
set timeout 600
expect {
    eof     { puts "\n===== BUILD VM POWERED OFF =====" }
    timeout {
        # Not merely a cleanup problem, which is why this marks the build bad
        # instead of shipping quietly: the disk is this build's product, and if
        # the guest would not power off 600 s after the sync then nobody can
        # say what state the image on it is in.
        puts "\n!! the guest did not power off 600 s after the sync"
        puts "!! killing QEMU; THE DISK IMAGE MAY BE INCONSISTENT"
        set VERIFY_BAD 1
        catch { exec kill -TERM [exp_pid] }
        sleep 3
        catch { exec kill -KILL [exp_pid] }
    }
}
catch { close }
catch { wait -nowait }
  }
}
# AFTER the flush and the poweroff, so a failed probe still leaves a consistent
# disk -- that is why this is a token and not an early exit. Reached on every
# path now, including the one where the guest died before it could be asked.
if {[info exists VERIFY_BAD]} { puts "TOK_VERIFY_BAD" }
exit 0
__PAYLOAD_SCRIPTS_BUILD_EXP__
chmod +x "$W/scripts/build.exp"

mkdir -p "$W/scripts"
cat > "$W/scripts/repair.exp" <<'__PAYLOAD_SCRIPTS_REPAIR_EXP__'
#!/usr/bin/expect -f
# Usage: scripts/repair.exp <script-inside-the-ISO.sh>
# Boots Alpine with the disk ALREADY installed and runs that script in the chroot.
set timeout 900

# UNBUFFERED to disk, which stdout redirected to a file is not. The builder
# runs this as `expect -f repair.exp sanitize.sh > $W/logs/sanitize.log`, and a
# phase that produces little output leaves its last chunk sitting in the
# buffer: on 2026-09-06 that log had not moved for an hour while sanitize was
# working perfectly, and the run was killed on the strength of it. check-image
# already carries this lesson in its own words -- "hours have gone into reading
# a frozen log, believing the guest was hung when it had already finished" --
# and this file never got it.
if {[info exists env(TRANSCRIPT)]} {
  log_file -a $env(TRANSCRIPT)
} else {
  log_file -a "/tmp/omarchy-repair-session.log"
}
log_user 1
match_max 400000
set FIX [lindex $argv 0]
if {$FIX eq ""} { puts "usage: repair.exp <fix.sh>"; exit 1 }

proc wait_for {pat code msg {t 900}} {
    set timeout $t
    expect { -ex $pat {} timeout { puts "\n!! TIMEOUT: $msg"; exit $code }
             eof { puts "\n!! EOF: $msg"; exit [expr {$code+40}] } }
}
# write_payloads substitutes @OMARM_ROOT@ when it deploys this file. If the
# marker is still there, it is running from a clone of the repository: the root
# then comes from OMARM_ROOT or the current directory.
set ROOT "@OMARM_ROOT@"
if {[string match "@*@" $ROOT]} {
  set ROOT [expr {[info exists env(OMARM_ROOT)] ? $env(OMARM_ROOT) : [pwd]}]
}
# Braced, not bare. Tcl word-splits an unbraced $ROOT, so a build directory
# with a space in it spawned the wrong argv and expect reported a login
# timeout that never mentioned the path.
spawn -noecho "$ROOT/scripts/qemu-build.sh"
wait_for "localhost login:" 10 "the Alpine login" 300
send "root\r"
wait_for "localhost:~#" 11 "the root shell" 120
send "export PS1='RDY> '; echo TOK_SH_\$?\r"
wait_for "TOK_SH_0" 12 "prompt" 60
send "mkdir -p /media/prov; for d in /dev/vd? /dev/sr?; do mount -t iso9660 -o ro \$d /media/prov 2>/dev/null && \[ -f /media/prov/repair.sh \] && break; umount /media/prov 2>/dev/null; done; ls /media/prov; echo TOK_PROV_\$?\r"
wait_for "TOK_PROV_0" 13 "provisioning ISO" 120

# NOT `set timeout -1`, and build.exp says why in its own words: it used to be
# that, and a stalled mirror hung a build for twenty hours in "Retrieving
# packages...". That lesson was applied there and never here, in the file that
# runs sanitize -- which removes 469 MB of documentation, walks the whole
# filesystem twice and runs fstrim. Any of those stalling used to mean waiting
# for ever, with no output and no way to tell a slow run from a dead one.
#
# 3600 s is generous for a phase that takes about three minutes, and it is a
# number. A run that reaches it has hung.
#
# And it is 3600 s of SILENCE, which needed the catch-all below to be true:
# expect's timeout is a budget for the whole command, not an inactivity timer.
# Measured, not assumed -- `set timeout 5` against a process printing every two
# seconds expires at five. build.exp carried the same mistake and it killed a
# healthy build at the ninety-minute mark on 2026-09-05.
set timeout 3600
send "export FIXSCRIPT=$FIX; sh /media/prov/repair.sh 2>&1 | tee /tmp/repair.log\r"
expect {
    -ex "TOK_REPAIR_0" { puts "\n\n===== REPAIR COMPLETED =====\n" }
    -re {TOK_REPAIR_[1-9][0-9]*} { puts "\n\n!!!!! THE REPAIR FAILED !!!!!\n"; exit 20 }
    timeout { puts "\n!! the repair produced nothing for 3600 s: it has hung, not stalled"; exit 21 }
    eof { puts "\n!! EOF"; exit 16 }
    # Any other line re-arms the clock. A newline, not `.+`: expect consumes
    # what it matches, and `.+` can eat a buffer ending in a half-arrived
    # "TOK_REPAI" so the token never matches afterwards.
    -re {\n} { exp_continue }
}
# Same trap as build.exp, same reason it is not just `expect eof`: this pid is
# QEMU (qemu-build.sh execs it), and expect's exit waits for it. A guest that
# cannot power itself off would hang the caller for ever with the repair
# already done.
set timeout 300
send "sync; poweroff -f\r"
expect {
    eof     { }
    timeout {
        puts "\n!! the guest did not power off 300 s after the sync"
        puts "!! killing QEMU; THE DISK IMAGE MAY BE INCONSISTENT"
        catch { exec kill -TERM [exp_pid] }
        sleep 3
        catch { exec kill -KILL [exp_pid] }
        catch { close }
        catch { wait -nowait }
        exit 22
    }
}
catch { close }
catch { wait -nowait }
exit 0
__PAYLOAD_SCRIPTS_REPAIR_EXP__
chmod +x "$W/scripts/repair.exp"

mkdir -p "$W/scripts"
cat > "$W/scripts/qemu.sh" <<'__PAYLOAD_SCRIPTS_QEMU_SH__'
#!/bin/bash
# Build VM: NATIVE aarch64 with HVF (no emulation) on Apple Silicon.
# Alpine live over the serial console + a provisioning ISO with the ALARM rootfs.
set -e
# The root is set by write_payloads when it deploys this file.
ROOT=@OMARM_ROOT@
cd "$ROOT"
: "${VM_SMP:=8}"
: "${VM_MEM:=8192}"
FW=$(brew --prefix qemu)/share/qemu/edk2-aarch64-code.fd
: "${PROV_ISO:=provision/provision.iso}"
: "${DISK_IMG:=vm/omarchy-arm.qcow2}"

[ -f vm/efi-vars.fd ] || dd if=/dev/zero of=vm/efi-vars.fd bs=1m count=64 status=none

# CAREFUL: no comments inside the exec below. Its lines are joined with
# backslashes, and a comment line terminates the command: QEMU then started
# without networking, without the RNG and without -nographic, so there was no
# serial console at all and the harness timed out on "Alpine never reached the
# login". `bash -n` does not catch it -- it is valid syntax, just a different
# command.
#
# dns=10.0.2.3 below pins the guest resolver to slirp's own forwarder instead
# of letting it inherit whatever the Mac lists first. On a dual-stack ISP macOS
# puts IPv6 nameservers at the top of resolv.conf, slirp hands those to a guest
# with no IPv6 route, and every lookup fails: `apk update` dies with "DNS:
# transient error" while DHCP looks fine and the guest holds a valid 10.0.2.15.
# Diagnosed by @wouter1981 in issue #9.
exec qemu-system-aarch64 \
  -accel hvf -cpu host -smp "$VM_SMP" -m "$VM_MEM" \
  -M virt,highmem=on,gic-version=3 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file="$FW" \
  -drive if=pflash,format=raw,unit=1,file=vm/efi-vars.fd \
  -drive if=none,id=hd,file="$DISK_IMG",format=qcow2,cache=writeback,discard=unmap \
  -device virtio-blk-pci,drive=hd \
  -drive if=none,id=live,file=dl/alpine-virt-aarch64.iso,format=raw,media=cdrom,readonly=on \
  -device virtio-blk-pci,drive=live,bootindex=0 \
  -drive if=none,id=prov,file="$PROV_ISO",format=raw,media=cdrom,readonly=on \
  -device virtio-blk-pci,drive=prov \
  -netdev user,id=n0,dns=10.0.2.3 -device virtio-net-pci,netdev=n0 \
  -device virtio-rng-pci \
  -nographic

__PAYLOAD_SCRIPTS_QEMU_SH__
chmod +x "$W/scripts/qemu.sh"

mkdir -p "$W/scripts"
cat > "$W/scripts/make-utm.sh" <<'__PAYLOAD_SCRIPTS_MAKE-UTM_SH__'
#!/bin/bash
# Builds the .utm bundle by hand and registers it with UTM.
#
# UTM 4.7 only scans ~/Library/Containers/com.utmapp.UTM/Data/Documents/ once,
# when the app starts (listRefresh() is called from ContentView.onAppear), so
# UTM has to be quit, the bundle written, and the app opened again.
# config.plist requires all TWELVE top-level keys: they are decoded with decode(),
# not decodeIfPresent(), and omitting any one makes UTM reject it.
set -euo pipefail

# The root is derived from the script's own location, so the repo can be
# cloned anywhere without editing anything.
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DOCS="$HOME/Library/Containers/com.utmapp.UTM/Data/Documents"
NAME="${1:-Omarchy ARM}"
: "${DEST_DIR:=$DOCS}"
BUNDLE="$DEST_DIR/$NAME.utm"
: "${SRC_QCOW:=$ROOT/vm/omarchy-arm.qcow2}"
VARS_TPL=/Applications/UTM.app/Contents/Resources/qemu/edk2-arm-vars.fd
: "${UTM_CPUS:=8}"
: "${UTM_MEM:=8192}"

[ -f "$SRC_QCOW" ] || { echo "!! $SRC_QCOW is missing"; exit 1; }
[ -f "$VARS_TPL" ] || { echo "!! the UEFI NVRAM template $VARS_TPL is missing"; exit 1; }

# Identifiers: random by default, DERIVED when UTM_SEED is set.
#
# The bundle that ships used to mint a fresh VM UUID, disk UUID and MAC on
# every run, so the zip's sha256 was different every time. ph_package refuses
# to finish while the six documents that publish that checksum disagree with
# it, and told the operator to "put $NEWSUM in the files above and package
# again" -- which produced yet another hash. The instruction described a loop
# that could not be closed, and the only way out was to stop believing the
# gate.
#
# With a seed the same image packages to the same bytes, so the checksum can
# be written down once. The build VM registered in UTM keeps random ones: two
# VMs sharing a UUID in the same UTM library is a real collision, and that one
# is not published anyway.
if [ -n "${UTM_SEED:-}" ]; then
  # Version and variant nibbles are forced so the result is a well-formed v4
  # UUID and not merely 32 hex characters with dashes in them.
  _seeded_uuid() {
    local h
    h=$(printf '%s\0%s' "$UTM_SEED" "$1" | shasum -a 256 | cut -c1-32)
    printf '%s-%s-4%s-8%s-%s' "${h:0:8}" "${h:8:4}" "${h:13:3}" "${h:17:3}" "${h:20:12}"
  }
  VM_UUID=$(_seeded_uuid vm)
else
  VM_UUID=$(uuidgen)
fi
# Whoever receives the bundle reads these notes in UTM before starting it:
# they have to state the real credentials, not the builder's.
NOTES_USER="${NOTES_USER:-omarchy}"
NOTES_PASS="${NOTES_PASS:-$NOTES_USER}"
# These two go inside XML. A '&' or a '<' in the password broke config.plist,
# and since `plutil -lint` runs at the end, the failure arrived AFTER the whole
# disk had been copied: nine gigabytes spent to die with a message that never
# mentioned the password at all.
xmlq() { printf "%s" "${1-}" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
NOTES_USER=$(xmlq "$NOTES_USER")
NOTES_PASS=$(xmlq "$NOTES_PASS")
NOTES=$(xmlq "${NOTES:-}")
: "${NOTES:=Arch Linux ARM (aarch64) + Hyprland + Omarchy 4 dotfiles.
User: ${NOTES_USER} · Password: ${NOTES_PASS} (root too). Change it with passwd.
The Option key (⌥) acts as SUPER. Read README.md.}"

if [ -n "${UTM_SEED:-}" ]; then
  DISK_UUID=$(_seeded_uuid disk)
  # Locally administered unicast, same as the random branch: the 02 prefix is
  # what makes it legal to invent one at all.
  _m=$(printf '%s\0mac' "$UTM_SEED" | shasum -a 256 | cut -c1-10)
  MAC=$(printf '02:%s:%s:%s:%s:%s' "${_m:0:2}" "${_m:2:2}" "${_m:4:2}" "${_m:6:2}" "${_m:8:2}" | tr 'a-f' 'A-F')
else
  DISK_UUID=$(uuidgen)
  MAC=$(printf '02:%02X:%02X:%02X:%02X:%02X' $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)))
fi

# UTM only scans Documents when the app starts, so it has to be restarted for
# the bundle to be recognised. But quitting it by force takes down whatever VMs
# the user has running, so that is checked first.
if [ "$DEST_DIR" = "$DOCS" ] && pgrep -x UTM >/dev/null; then
  UTMCTL=/Applications/UTM.app/Contents/MacOS/utmctl
  VMS_RUNNING=$("$UTMCTL" list 2>/dev/null | awk '$2=="started"{print $3" "$4}' | grep -v "^$" || true)
  if [ -n "$VMS_RUNNING" ]; then
    echo "==> THERE ARE VMs RUNNING in UTM:"
    echo "$VMS_RUNNING" | sed 's/^/      /'
    echo "    Registering the bundle needs UTM restarted, and that would cut them off."
    if [ -t 0 ] && [ "${ASSUME_YES:-}" != "1" ]; then
      # The question goes to /dev/tty, where the answer is read from. The
      # builder runs this with stdout AND stderr redirected into a log file and
      # stdin left on the terminal, so a prompt printed the ordinary way is
      # invisible: the operator sees the phase banner, then nothing, for ever,
      # after a two-hour build.
      printf "    Close them and restart UTM? [y/N]: " > /dev/tty 2>/dev/null \
        || printf "    Close them and restart UTM? [y/N]: "
      read -r R </dev/tty || R=""
      case "$(printf '%s' "$R" | tr '[:upper:]' '[:lower:]')" in
        s|si|y|yes) : ;;
        *) echo "==> UTM not restarted: import the bundle by hand with File -> Import"; SKIP_RESTART=1 ;;
      esac
    else
      echo "==> unattended mode: UTM is NOT closed. Import the bundle by hand."
      SKIP_RESTART=1
    fi
  fi
  if [ "${SKIP_RESTART:-0}" != "1" ]; then
    echo "==> quitting UTM so it rescans Documents"
    osascript -e 'quit app "UTM"' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x UTM >/dev/null || break; sleep 1; done
    pgrep -x UTM >/dev/null && { pkill -x UTM || true; sleep 2; }
  fi
fi

echo "==> creating $BUNDLE"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Data"
echo "    copying disk ($(du -h "$SRC_QCOW" | cut -f1))"
cp -c "$SRC_QCOW" "$BUNDLE/Data/$DISK_UUID.qcow2" 2>/dev/null || cp "$SRC_QCOW" "$BUNDLE/Data/$DISK_UUID.qcow2"
# The VARS half of the aarch64 UEFI uses the edk2-ARM-vars.fd template (not
# aarch64);
# UTM supplies edk2-aarch64-code.fd at run time via -L.
install -m 0644 "$VARS_TPL" "$BUNDLE/Data/efi_vars.fd"

cat > "$BUNDLE/config.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Backend</key>
	<string>QEMU</string>
	<key>ConfigurationVersion</key>
	<integer>4</integer>
	<key>Information</key>
	<dict>
		<key>Name</key>
		<string>$(xmlq "$NAME")</string>
		<key>UUID</key>
		<string>$VM_UUID</string>
		<key>IconCustom</key>
		<false/>
		<key>Icon</key>
		<string>arch-linux</string>
		<key>Notes</key>
		<string>$NOTES</string>
	</dict>
	<key>System</key>
	<dict>
		<key>Architecture</key>
		<string>aarch64</string>
		<key>Target</key>
		<string>virt</string>
		<key>CPU</key>
		<string>default</string>
		<key>CPUFlagsAdd</key>
		<array/>
		<key>CPUFlagsRemove</key>
		<array/>
		<key>CPUCount</key>
		<integer>$UTM_CPUS</integer>
		<key>ForceMulticore</key>
		<false/>
		<key>MemorySize</key>
		<integer>$UTM_MEM</integer>
		<key>JITCacheSize</key>
		<integer>0</integer>
	</dict>
	<key>QEMU</key>
	<dict>
		<key>DebugLog</key>
		<false/>
		<key>UEFIBoot</key>
		<true/>
		<key>RNGDevice</key>
		<true/>
		<key>BalloonDevice</key>
		<false/>
		<key>TPMDevice</key>
		<false/>
		<key>Hypervisor</key>
		<true/>
		<key>RTCLocalTime</key>
		<false/>
		<key>PS2Controller</key>
		<false/>
		<key>AdditionalArguments</key>
		<array/>
	</dict>
	<key>Input</key>
	<dict>
		<key>UsbBusSupport</key>
		<string>3.0</string>
		<key>UsbSharing</key>
		<false/>
		<key>MaximumUsbShare</key>
		<integer>3</integer>
	</dict>
	<key>Sharing</key>
	<dict>
		<key>DirectoryShareMode</key>
		<string>VirtFS</string>
		<key>DirectoryShareReadOnly</key>
		<false/>
		<key>ClipboardSharing</key>
		<true/>
	</dict>
	<key>Display</key>
	<array>
		<dict>
			<key>Hardware</key>
			<string>virtio-gpu-gl-pci</string>
			<key>DynamicResolution</key>
			<true/>
			<key>NativeResolution</key>
			<false/>
			<key>UpscalingFilter</key>
			<string>Nearest</string>
			<key>DownscalingFilter</key>
			<string>Linear</string>
		</dict>
	</array>
	<key>Drive</key>
	<array>
		<dict>
			<key>Identifier</key>
			<string>$DISK_UUID</string>
			<key>ImageName</key>
			<string>$DISK_UUID.qcow2</string>
			<key>ImageType</key>
			<string>Disk</string>
			<key>Interface</key>
			<string>VirtIO</string>
			<key>InterfaceVersion</key>
			<integer>1</integer>
			<key>ReadOnly</key>
			<false/>
		</dict>
	</array>
	<key>Network</key>
	<array>
		<dict>
			<key>Mode</key>
			<string>Shared</string>
			<key>Hardware</key>
			<string>virtio-net-pci</string>
			<key>MacAddress</key>
			<string>$MAC</string>
			<key>IsolateFromHost</key>
			<false/>
			<key>PortForward</key>
			<array/>
		</dict>
	</array>
	<key>Serial</key>
	<array>
		<dict>
			<key>Mode</key>
			<string>Ptty</string>
			<key>Target</key>
			<string>Auto</string>
		</dict>
	</array>
	<key>Sound</key>
	<array>
		<dict>
			<key>Hardware</key>
			<string>intel-hda</string>
		</dict>
	</array>
</dict>
</plist>
PLIST

echo "==> validating the plist"
plutil -lint "$BUNDLE/config.plist"
du -sh "$BUNDLE"
ls -la "$BUNDLE" "$BUNDLE/Data"

if [ "$DEST_DIR" = "$DOCS" ]; then
  echo "==> opening UTM so it registers the bundle"
  open -a UTM
  sleep 6
  /Applications/UTM.app/Contents/MacOS/utmctl list || true
else
  echo "==> bundle created outside UTM's folder (it is not registered)"
fi

echo ""
echo "Bundle:  $BUNDLE"
echo "UUID:    $VM_UUID"
echo "Start it: /Applications/UTM.app/Contents/MacOS/utmctl start \"$NAME\""
__PAYLOAD_SCRIPTS_MAKE-UTM_SH__
chmod +x "$W/scripts/make-utm.sh"
  # Every value is quoted: config.env is consumed with "source" and any of
  # them can contain spaces (VM_FULLNAME is the obvious case, but so is a
  # password or a VM name). Unquoted, the second word runs as a command and the
  # chroot dies with 127.
  # SINGLE quotes, not double. Double quoting only solved the spaces: the guest
  # runs `. config.env` and expands the contents again, so a password with '$'
  # or a backtick arrived altered (or executed something). With single quotes,
  # and ' escaped as '\'', the value travels literally.
  cfgq() { printf "%s" "${1-}" | sed "s/'/'\\\\''/g"; }
  # The host's own IPv4 resolvers, for issue #9. slirp forwards guest DNS to
  # whatever the Mac lists in resolv.conf, and on a dual-stack ISP macOS puts
  # IPv6 nameservers first -- which a guest with no IPv6 route cannot reach.
  # `-netdev user,dns=...` cannot fix that: it sets the address ADVERTISED to
  # the guest, and 10.0.2.3 is already its default (QEMU rejects host=10.0.2.3
  # with "DNS must be different from host", which can only fire because dns
  # already holds that value). The upstream slirp forwards to is not settable
  # from the command line, so the guest is handed resolvers it can reach.
  local OM_DNS4
  OM_DNS4=$(scutil --dns 2>/dev/null \
            | awk '/nameserver\[[0-9]+\]/{print $3}' \
            | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u | head -3 | tr '\n' ' ')
  [ -n "$OM_DNS4" ] && info "host IPv4 resolvers passed to the guest: $OM_DNS4" \
                    || info "no IPv4 resolver on this Mac; the guest uses public ones"
  cat > "$W/provision/config.env" <<CFGEOF
OM_DNS4='$(cfgq "$OM_DNS4")'
VM_USER='$(cfgq "$VM_USER")'
VM_PASSWORD='$(cfgq "$VM_PASSWORD")'
VM_FULLNAME='$(cfgq "$VM_FULLNAME")'
VM_EMAIL='$(cfgq "$VM_EMAIL")'
VM_HOSTNAME='$(cfgq "$VM_HOSTNAME")'
VM_TIMEZONE='$(cfgq "$VM_TIMEZONE")'
VM_KEYMAP='$(cfgq "$VM_KEYMAP")'
VM_XKB='$(cfgq "$VM_XKB")'
VM_LOCALE='$(cfgq "$VM_LOCALE")'
VM_LOCALE_EXTRA='$(cfgq "$VM_LOCALE_EXTRA")'
DISK='/dev/vda'
OMARCHY_REF='$(cfgq "$OMARCHY_REF")'
DIST_OLD_USER='$(cfgq "$VM_USER")'
DIST_NEW_USER='$(cfgq "$DIST_NEW_USER")'
BUILD_TOOLS='$(cfgq "$BUILD_TOOLS")'
BUILD_FREE_APPS='$(cfgq "$BUILD_FREE_APPS")'
# Two escape hatches the guest scripts print at the operator and that had no way
# of reaching the guest. stage2 says "to refuse the local Hyprland build and
# stop instead: OMARCHY_ARM_NO_LOCAL_HYPR=1", and stage3 says to set
# ALLOW_PARTIAL_TOOLS=yes to ship without a tool that failed -- and neither name
# was ever assigned anywhere, in any file. The guest sources only this file, so
# both guards were permanently false and both instructions were dead letters.
# They are host environment variables, carried in here.
OMARCHY_ARM_NO_LOCAL_HYPR='$(cfgq "${OMARCHY_ARM_NO_LOCAL_HYPR:-}")'
ALLOW_PARTIAL_TOOLS='$(cfgq "${ALLOW_PARTIAL_TOOLS:-}")'
CFGEOF
  # The harnesses carry the root as the marker @OMARM_ROOT@, substituted when
  # they are deployed. It used to be the literal path of the Mac they were
  # written on.
  # The substitution goes into shell source, so it has to survive a path with a
  # space: `ROOT=/Users/x/om build` parses as an assignment plus the command
  # `build`, and under the `set -e` those harnesses use, the run dies with
  # "build: command not found" and never mentions the path. # and & are also
  # rejected outright rather than escaped: both are sed metacharacters here and
  # neither belongs in a build directory.
  case "$W" in
    *'#'*|*'&'*) die "the working directory must not contain '#' or '&': $W" ;;
    *\'*) die "the working directory must not contain a single quote: $W" ;;
  esac
  sed -i '' "s#@OMARM_ROOT@#$W#g" \
    "$W/scripts/build.exp" "$W/scripts/repair.exp" "$W/scripts/qemu.sh" "$W/scripts/make-utm.sh" 2>/dev/null || true
  sed -i '' "s#scripts/qemu-build.sh#scripts/qemu.sh#g" "$W/scripts/build.exp" "$W/scripts/repair.exp" 2>/dev/null || true
  sed -i '' "s#^ROOT=.*#ROOT='$W'#" "$W/scripts/qemu.sh" "$W/scripts/make-utm.sh" 2>/dev/null || true
}

make_iso() {  # make_iso <target.iso> <file...>
  local out="$1"; shift
  local d; d=$(mktemp -d)
  # Every one of these was unchecked. A missing payload produced a short ISO,
  # a failed hdiutil produced none at all, and in both cases the phase printed
  # its ok line and QEMU later refused to start with a message that never
  # mentions the ISO -- which reads, from the log, exactly like a guest that
  # failed to boot.
  local f
  for f in "$@"; do
    [ -f "$f" ] || { rm -rf "$d"; die "make_iso: $f does not exist"; }
  done
  cp "$@" "$d"/ || { rm -rf "$d"; die "make_iso: could not stage the files for $out"; }
  rm -f "$out"
  hdiutil makehybrid -iso -joliet -default-volume-name PROVISION -o "$out" "$d" >/dev/null \
    || { rm -rf "$d"; die "make_iso: hdiutil could not create $out"; }
  rm -rf "$d"
  [ -s "$out" ] || die "make_iso: $out came out empty"
}

# ─────────────────────────────── phase: build ──────────────────────────────
ph_build() {
  phase "build - disk build (headless, QEMU + HVF)"
  write_payloads
  # Short names: hdiutil truncates long ones in the ISO9660 tree
  make_iso "$W/provision/provision.iso" \
    "$W/provision/stage1.sh" "$W/provision/stage2.sh" "$W/provision/stage3.sh" \
    "$W/provision/config.env" "$W/provision/packages-core.txt" "$W/provision/packages-extra.txt"
  # A hardlink to the 800 MB rootfs used to be made in /tmp here. Nothing ever
  # read it: the guest gets the tarball from the provisioning ISO, which is
  # built below. It only meant that an operator clearing $W/dl to free space
  # got 800 MB less back than they expected, in a build documented to need 40.
  # the rootfs travels inside the provisioning ISO
  local d; d=$(mktemp -d)
  cp "$W/provision"/{stage1.sh,stage2.sh,stage3.sh,config.env,packages-core.txt,packages-extra.txt} "$d"/ \
    || { rm -rf "$d"; die "could not stage the core payloads for the provisioning ISO"; }
  # CAREFUL: this list is maintained BY HAND and forgives no omissions.
  # `user.sh` was left out when it was added: the payload was generated, stage1
  # ran `[ -f "$PROV/user.sh" ] && cp ...`, the file was not there, and the
  # guard swallowed it in silence. Eighty-two minutes of build to discover the
  # new command was not inside. If you add a payload, add it here.
  cp "$W/provision"/{extras.sh,armsync.sh,clipbrd.sh,vdagent.py,share.sh,user.sh,gpu.sh,hyprcheck.sh,display.sh,hyprlocal.sh} "$d"/ \
    || { rm -rf "$d"; die "could not stage the shipped commands for the provisioning ISO"; }
  ln "$W/dl/alarm-rootfs.tgz" "$d/alarm-rootfs.tgz" 2>/dev/null || cp "$W/dl/alarm-rootfs.tgz" "$d/" \
    || { rm -rf "$d"; die "could not put the ALARM rootfs on the provisioning ISO"; }
  rm -f "$W/provision/provision.iso"
  # This is the ISO the guest actually boots from, and it was the one written
  # with no check at all. make_iso above was hardened and then its output
  # deleted three lines later: the guards protected a file nothing reads. The
  # two are not equivalent -- this one carries the 800 MB rootfs, so a volume
  # that fills mid-build fails HERE, after make_iso has already succeeded --
  # and the failure surfaced as QEMU exiting with build.exp reporting that
  # Alpine never reached its login prompt.
  hdiutil makehybrid -iso -joliet -default-volume-name PROVISION -o "$W/provision/provision.iso" "$d" >/dev/null \
    || { rm -rf "$d"; die "hdiutil could not write the provisioning ISO (no space in $(dirname "$d")?)"; }
  rm -rf "$d"
  [ -s "$W/provision/provision.iso" ] || die "the provisioning ISO came out empty"
  ok "provisioning ISO $(du -h "$W/provision/provision.iso" | cut -f1)"

  # Rebuilding discards the previous disk, which is ~40 min of work. If there
  # one and the session is interactive, ask; otherwise a copy is kept.
  if [[ -s $W/vm/omarchy-arm.qcow2 ]]; then
    if confirm "A built disk already exists ($(du -h "$W/vm/omarchy-arm.qcow2" | cut -f1)). Discard it and rebuild?" no; then
      rm -f "$W/vm/omarchy-arm.qcow2"
    else
      mv "$W/vm/omarchy-arm.qcow2" "$W/vm/omarchy-arm.qcow2.previous"
      info "the previous one is kept at $W/vm/omarchy-arm.qcow2.previous"
    fi
  fi
  rm -f "$W/vm/efi-vars.fd"
  qemu-img create -f qcow2 "$W/vm/omarchy-arm.qcow2" "$DISK_SIZE" >/dev/null
  dd if=/dev/zero of="$W/vm/efi-vars.fd" bs=1m count=64 status=none

  info "starting the builder (Alpine live -> chroot -> 3 stages)"
  info "this takes ~40 min depending on the network; the full log is in $W/logs/build.log"
  # TRANSCRIPT makes the harness write the session to that same file
  # UNBUFFERED, through expect's log_file. The redirect alone is block
  # buffered, so a quiet phase leaves the log frozen and a working build looks
  # exactly like a hung one from outside. (This comment sits ABOVE the command:
  # between two backslash-continued lines it truncates it, which is what the
  # lint-cont check exists for, and what it caught here.)
  VM_SMP=$BUILD_SMP VM_MEM=$BUILD_MEM PROV_ISO="$W/provision/provision.iso" \
    TRANSCRIPT="$W/logs/build.log" expect -f "$W/scripts/build.exp" > "$W/logs/build.log" 2>&1
  local rc=$?
  # stage2 emits TOK_STAGE3_<rc>: without checking it, a stage3 that failed
  # outright (no dotfiles, no tools, no theme) passed as a correct build.
  if grep -qa "TOK_STAGE3_" "$W/logs/build.log" && ! grep -qa "TOK_STAGE3_0" "$W/logs/build.log"; then
    sed 's/\x1b\[[0-9;?=]*[a-zA-Z]//g' "$W/logs/build.log" | grep -aE "^(!!|==>)" | tail -25
    die "stage3 failed: the disk exists but has no Omarchy configuration. Log: $W/logs/build.log"
  fi
  # The post-install probe inside the guest. It reports a missing compositor by
  # emitting this token after the poweroff; without reading it, the run went on
  # to build the UTM bundle and only failed two phases later at verify.
  grep -qa "TOK_VERIFY_BAD" "$W/logs/build.log" && {
    sed 's/\x1b\[[0-9;?=]*[a-zA-Z]//g' "$W/logs/build.log" | grep -aE "^!!" | tail -10
    die "the post-install check inside the guest failed (Hyprland missing?); check $W/logs/build.log"
  }
  grep -qa "TOK_BUILD_0" "$W/logs/build.log" || {
    sed 's/\x1b\[[0-9;?=]*[a-zA-Z]//g' "$W/logs/build.log" | tail -40
    die "the build failed (rc=$rc); check $W/logs/build.log"
  }
  ok "disk built: $(du -h "$W/vm/omarchy-arm.qcow2" | cut -f1)"
}

# ──────────────────────────────── phase: utm ───────────────────────────────
ph_utm() {
  phase "utm · bundle .utm"
  write_payloads
  [[ -s $W/vm/omarchy-arm.qcow2 ]] || die "there is no built disk; run the build phase"
  # Deleting a VM of the same name destroys its disk. If one already exists,
  # ask; with no terminal, pick another name rather than destroy anything.
  if "$UTMCTL" list 2>/dev/null | grep -q "  $VM_NAME$"; then
    if confirm "A VM named '$VM_NAME' already exists in UTM. Delete and replace it?" no; then
      "$UTMCTL" delete "$VM_NAME" >/dev/null 2>&1 || true; sleep 2
    else
      VM_NAME="$VM_NAME $(date +%H%M)"
      info "it will be registered as '$VM_NAME'"
      # Written down, or it lives only in this process: a later `--from
      # sanitize` reloads the OLD name from answers.env and looks for a bundle
      # under it.
      #
      # ONLY the VM_NAME line, not the whole file. save_answers rewrites all
      # eighteen answers from what is in memory, and by this point
      # detect_from_host has already overwritten the timezone and the memory
      # size with what it read off this Mac -- values load_answers had
      # correctly restored from an earlier interactive run. Calling it here
      # persisted that damage into answers.env for every run after.
      if [ -f "$W/answers.env" ]; then
        sed -i '' "/^VM_NAME=/d" "$W/answers.env" 2>/dev/null || true
        printf "VM_NAME='%s'\n" "$(shq "$VM_NAME")" >> "$W/answers.env"
      else
        save_answers
      fi
    fi
  fi
  local ulog="$W/logs/make-utm.log"
  if ! SRC_QCOW="$W/vm/omarchy-arm.qcow2" UTM_CPUS=$UTM_CPUS UTM_MEM=$UTM_MEM \
       NOTES_USER="$VM_USER" NOTES_PASS="$VM_PASSWORD" ASSUME_YES="${ASSUME_YES:-}" \
       bash "$W/scripts/make-utm.sh" "$VM_NAME" > "$ulog" 2>&1; then
    tail -20 "$ulog"
    die "make-utm.sh failed; full log in $ulog"
  fi
  tail -4 "$ulog"
  [[ -f "$DOCS/$VM_NAME.utm/config.plist" ]] || die "the bundle did not end up in $DOCS"
  ok "bundle created in $DOCS/$VM_NAME.utm"
}

# ─────────────────────────────── phase: verify ─────────────────────────────
ph_verify() {
  phase "verify - boot and check"
  "$UTMCTL" start "$VM_NAME" >/dev/null 2>&1 || true
  info "waiting for boot..."
  sleep 60
  local pty; pty=$("$UTMCTL" attach "$VM_NAME" 2>&1 | grep -o '/dev/ttys[0-9]*' | head -1)
  # This used to be "warn + return 0": with no serial port there is no
  # verification possible, and going on to sanitize/package packaged an image
  # nobody has
  # looked at. If you really want to skip it: --from sanitize.
  [[ -n $pty ]] || die "could not open the serial port for '$VM_NAME'; without it no verification is possible (to carry on anyway: --from sanitize)"
  # This phase used to collect metrics and compare them with nothing, so it
  # ended in "ok" no matter what. Now the guest emits a verdict and the host
  # checks it. thirteen conditions, all required:
  #   H  Hyprland alive
  #   Q  quickshell alive (if it were waybar, this would be Omarchy 3)
  #   B  >=400 omarchy-* commands in /usr/bin (counted by name, not by the
  #      directory total: /usr/bin holds ~2900 system files and "ls | wc -l"
  #      would clear any threshold even with none of them present)
  #   R  <=5 broken links. Today there is exactly one:
  #      /usr/bin/QtWebEngineProcess6, which belongs to qt6-webengine 6.11.2-1
  #      and points at /usr/lib/qt6/bin/QtWebEngineProcess, a file its own
  #      package does not install on aarch64. That is an Arch Linux ARM
  #      packaging fault, not ours; confirmed with pacman -Qo.
  #   U  >=6 user units installed: without them first-run fails in a loop
#   V  the tree's version starts with 4
#   G  the account is NOT in the docker group. Every image published
#      before 2026-09-04 put it there, which upstream refuses to do
#      because it is equivalent to passwordless root. Checked on the
#      booted image, not only in the build script, so it cannot come
#      back quietly.
#   F  ufw is enabled. The same images shipped with no firewall while
#      the system they reproduce ships one turned on.
#   L  `ldd -r Hyprland` reports no missing or undefined symbol. When a
#      package is compiled here against a library the repository moved
#      under it, this is the condition that would notice.
#   P  the same for hyprpaper and hyprland-dialog, which are the
#      distribution's own and are deliberately NOT rebuilt. Nothing
#      else anywhere tests them, so a dead wallpaper daemon used to
#      ship inside a VERDICT_OK.
#   S  the built-from-source record exists. Its absence is not silence:
#      it means the image cannot say what it did or did not compile.
#   D  `pacman -Dk` is clean on the RUNNING system, not just in the
#      chroot. It needs no root.
  # The previous threshold looked at /usr/local/bin, where the commands no
  # longer go: a guaranteed false positive the moment they moved to /usr/bin.
  local vlog="$W/logs/verify.log"
  # The heredoc is QUOTED. Unquoted, the host's bash expands the $(...) before
  # expect ever sees them, and the checks run on the Mac instead of inside the
  # VM (pgrep with BSD syntax, no systemctl at all). The three values actually
  # needed come in through the environment and are read with $env(...), which
  # is Tcl's business and not bash's.
  PTY="$pty" GUSER="$VM_USER" GPASS="$VM_PASSWORD" \
  expect > "$vlog" 2>&1 <<'EXPEOF'
set timeout 180
log_user 1
set fd [open $env(PTY) w+]
fconfigure $fd -mode 115200,n,8,1 -translation binary -buffering none
spawn -open $fd
send "\r"
sleep 2
expect {
  -re {login:} { send "$env(GUSER)\r"; expect -re {[Pp]assword:}; send "$env(GPASS)\r"; sleep 5 }
  -re {\$ $} {}
  -re {❯} {}
  timeout {}
}
# CAREFUL: no `ls` here. Omarchy aliases ls to eza in long format, and the
# alias is live because this runs in an interactive shell over the serial
# console. In long format the line starts with the permissions, so
# `grep '^omarchy-'` counts zero and verify declares KO over a perfectly good
# image. find is not aliased and does not depend on output format either.
# KNOWN LIMIT: this validates the FIRST boot. A defect that only appeared on
# reboot -- like the one fixes/19 repairs on the old images, where the stock
# agent came back from autostart.lua -- would not show here. It was checked by
# hand that the current image does survive a reboot: the agent starts with the
# graphical session. That is why NO second pass is added, which would be a
# fixed cost on every build against a hypothesis. If a defect of that kind ever
# reappears, this is the place to reboot and repeat the verdict.
#
# CAREFUL 2: the token is SPLIT (VERD\"ICT_OK\"). The serial console echoes the
# command, so if the token travelled whole the log would contain the string
# VERDICT_OK before the guest had answered anything, and the host's `grep`
# would find it there: the phase reported OK always, no matter what. Split, the
# echo shows VERD"ICT_OK" and only the real answer matches.
#
# C counts the five known ways the clipboard can die. None of them
# needs a connected SPICE client, so they can all be checked here.
send "H=\$(pgrep -c Hyprland); Q=\$(pgrep -c quickshell); B=\$(find /usr/bin -maxdepth 1 -name 'omarchy-*' | wc -l); R=\$(find /usr/bin /usr/local/bin -xtype l | wc -l); U=\$(find /usr/lib/systemd/user -maxdepth 1 -name 'omarchy-*.service' | wc -l); V=\$(cat /usr/share/omarchy/version 2>/dev/null | cut -d. -f1); G=\$(id -nG | grep -qw docker && echo 1 || echo 0); F=\$(systemctl is-enabled ufw >/dev/null 2>&1 && echo 1 || echo 0); L=\$(ldd -r \$(command -v Hyprland) 2>&1 | grep -cE 'not found|undefined symbol'); if \[ -x /usr/bin/hyprpaper ] && \[ -x /usr/bin/hyprland-dialog ]; then P=\$(ldd -r /usr/bin/hyprpaper /usr/bin/hyprland-dialog 2>&1 | grep -cE 'not found|undefined symbol'); else P=99; fi; S=\$(test -f /usr/local/share/omarchy-arm/built-from-source.txt && echo 1 || echo 0); D=\$(pacman -Dk >/dev/null 2>&1 && echo 1 || echo 0); C=0; test -x /usr/local/bin/omarchy-arm-vdagent && C=\$((C+1)); pgrep -af spice-vdagentd | grep -q -- ' -X' && C=\$((C+1)); systemctl is-active --quiet spice-vdagentd && C=\$((C+1)); systemctl --user is-active --quiet omarchy-arm-vdagent.service && C=\$((C+1)); grep -vs -- '^\[\[:space:]]*--' ~/.config/hypr/autostart.lua | grep -qs spice-vdagent || C=\$((C+1)); echo \"### H=\$H Q=\$Q BINS=\$B BROKEN=\$R UNITS=\$U VER=\$V DOCKERGRP=\$G UFW=\$F LDD=\$L HYPRDEPS=\$P REC=\$S PACDB=\$D CLIP=\$C/5\"; if \[ \$H -ge 1 ] && \[ \$Q -ge 1 ] && \[ \$B -ge 400 ] && \[ \$R -le 5 ] && \[ \$U -ge 6 ] && \[ \"\$V\" = 4 ] && \[ \$G -eq 0 ] && \[ \$F -eq 1 ] && \[ \$L -eq 0 ] && \[ \$P -eq 0 ] && \[ \$S -eq 1 ] && \[ \$D -eq 1 ] && \[ \$C -eq 5 ]; then echo VERD\"ICT_OK\"; else echo VERD\"ICT_KO\"; fi\r"
expect { -re {VERDICT_(OK|KO)} {} timeout {} }
EXPEOF
  sed 's/\x1b\[[0-9;?=]*[a-zA-Z]//g' "$vlog" | grep -aE "^###" | tail -1
  if grep -qa "^VERDICT_OK" "$vlog"; then
    ok "VM '$VM_NAME' verified: Omarchy 4, Hyprland + quickshell up, commands and units in place, clipboard working"
  elif grep -qa "^VERDICT_KO" "$vlog"; then
    sed 's/\x1b\[[0-9;?=]*[a-zA-Z]//g' "$vlog" | tail -20
    die "the VM boots but the desktop is incomplete; log in $vlog"
  else
    # This cannot be a warning either: if the guest does not answer, we know
    # nothing about the image, and the next step would be packaging and
    # shipping it.
    sed 's/\x1b\[[0-9;?=]*[a-zA-Z]//g' "$vlog" | tail -20
    die "the guest emitted no verdict over the serial port; log in $vlog"
  fi
}

# ────────────────────────────── phase: sanitize ────────────────────────────
ph_sanitize() {
  phase "sanitize - a clean copy for distribution"
  write_payloads
  "$UTMCTL" stop "$VM_NAME" >/dev/null 2>&1 || true
  # Bounded. This used to be an unconditional loop: a guest that never finished
  # shutting down left the build spinning silently for ever, with no output to
  # tell it apart from a slow one.
  local _waited=0
  while [[ $("$UTMCTL" status "$VM_NAME" 2>/dev/null) == started ]]; do
    sleep 3; _waited=$((_waited+3))
    if (( _waited >= 180 )); then
      warn "'$VM_NAME' has not stopped after 180 s; forcing it"
      "$UTMCTL" stop "$VM_NAME" --force >/dev/null 2>&1 || true
      sleep 10
      break
    fi
  done
  [[ $("$UTMCTL" status "$VM_NAME" 2>/dev/null) == started ]] \
    && die "'$VM_NAME' will not stop; sanitising a running disk would copy an inconsistent filesystem"

  # The two disks are NOT interchangeable. make-utm.sh copies the built image
  # into the bundle, so $W/vm/omarchy-arm.qcow2 is the state BEFORE first boot
  # -- not the disk ph_verify booted and approved. Falling back to it silently
  # meant sanitising and shipping an image nothing had ever verified, and the
  # only line printed said a working copy had been made. The path is reachable:
  # ph_verify's own error message advertises `--from sanitize`, which skips the
  # check that the bundle exists.
  local src; src=$(find "$DOCS/$VM_NAME.utm/Data" -name '*.qcow2' 2>/dev/null | head -1)
  if [[ -s $src ]]; then
    info "source: the disk registered in UTM as '$VM_NAME'"
  else
    die "there is no UTM bundle called '$VM_NAME' to sanitize.
       The disk at $W/vm/omarchy-arm.qcow2 is the state before first boot, which
       no phase has verified, so it is not used as a substitute. Run the utm and
       verify phases, or pass --from utm."
  fi
  rm -f "$W/dist/dist.qcow2"
  cp -c "$src" "$W/dist/dist.qcow2" 2>/dev/null || cp "$src" "$W/dist/dist.qcow2"
  [[ -s "$W/dist/dist.qcow2" ]] || die "the working copy of $src could not be made"
  ok "working copy made (the original VM is untouched)"

  make_iso "$W/provision/repair.iso" "$W/provision/repair.sh" "$W/provision/sanitize.sh" \
           "$W/provision/config.env" "$W/provision/extras.sh" "$W/provision/armsync.sh"
  info "cleaning (generic user, no keys, no identity)..."
  PROV_ISO="$W/provision/repair.iso" DISK_IMG="$W/dist/dist.qcow2" \
  DIST_OLD_USER="$VM_USER" DIST_NEW_USER="$DIST_NEW_USER" \
    TRANSCRIPT="$W/logs/sanitize.log" expect -f "$W/scripts/repair.exp" sanitize.sh > "$W/logs/sanitize.log" 2>&1
  # TOK_REPAIR_0 only says the chroot did not blow up, and sanitize.sh runs
  # without -e: it returned 0 even when usermod had failed and the image still
  # carried the builder's account. The token that means something is
  # SANITIZE_OK, which sanitize.sh now prints only if its invariants hold.
  if grep -qa "SANITIZE_FAILED" "$W/logs/sanitize.log"; then
    sed 's/\x1b\[[0-9;?=]*[a-zA-Z]//g' "$W/logs/sanitize.log" | grep -aE "✗|SANITIZE_FAILED" | tail -20
    die "the image did not pass the distribution invariants; check $W/logs/sanitize.log"
  fi
  grep -qa "SANITIZE_OK" "$W/logs/sanitize.log" || {
    sed 's/\x1b\[[0-9;?=]*[a-zA-Z]//g' "$W/logs/sanitize.log" | tail -30
    die "the cleanup did not reach the end; check $W/logs/sanitize.log"
  }
  grep -qa "TOK_REPAIR_0" "$W/logs/sanitize.log" || {
    sed 's/\x1b\[[0-9;?=]*[a-zA-Z]//g' "$W/logs/sanitize.log" | tail -30
    die "the cleanup failed; check $W/logs/sanitize.log"
  }
  ok "image sanitized, with the distribution invariants verified"
}

# ────────────────────────────── phase: package ─────────────────────────────
ph_package() {
  phase "package - compact and compress"
  # Every other phase that runs something out of $W deploys it first; this one
  # did not, and it runs $W/scripts/make-utm.sh. `git pull` a newer builder and
  # then `--only package` on an existing $W and the bundle that ships is
  # written by the PREVIOUS version of make-utm.sh, while the plist check below
  # can only inspect what that old script produced.
  write_payloads
  [[ -s $W/dist/dist.qcow2 ]] || die "there is no sanitized image; run the sanitize phase"
  info "compacting and compressing the qcow2's clusters..."
  rm -f "$W/dist/slim.qcow2"
  # -c compresses inside the qcow2 itself: the image takes half the space on
  # the recipient's disk too, unpacked. It decompresses on read.
  qemu-img convert -c -O qcow2 "$W/dist/dist.qcow2" "$W/dist/slim.qcow2" || die "qemu-img convert failed"
  qemu-img check "$W/dist/slim.qcow2" >/dev/null || die "the compacted image does not validate"
  ok "$(du -h "$W/dist/dist.qcow2" | cut -f1) → $(du -h "$W/dist/slim.qcow2" | cut -f1)"

  # The bundle that ships does NOT carry $VM_NAME. That name belongs to the
  # builder and can be anything ("Omarchy ARM v5" on one of the runs), and it
  # travelled inside the zip as a directory name and as <key>Name</key>, so
  # importing it into UTM showed the internal versioning of whoever made it.
  # The README also says "double-click Omarchy ARM.utm", which back then did
  # not exist.
  # The name whoever imports it into UTM will see. It carries the version on
  # purpose: a bare "Omarchy ARM" would distinguish nothing the day Omarchy 5
  # lands, and it is the same name announced in the UTM gallery.
  local DNAME="${DIST_VM_NAME:-Omarchy 4 ARM64}"
  rm -rf "$W/dist/$DNAME.utm"
  # The seed that makes the shipped bundle reproducible. Derived from what
  # actually ships -- the compacted image and the name on the bundle -- so the
  # same image packages to the same UUIDs, the same MAC and therefore the same
  # zip. Without it the sha256 changed on every run and the gate at the end of
  # this phase asked for something no operator could deliver.
  info "hashing the image to seed the bundle's identifiers..."
  local SEED; SEED=$(shasum -a 256 "$W/dist/slim.qcow2" | cut -d' ' -f1)
  [ ${#SEED} -eq 64 ] || die "could not hash $W/dist/slim.qcow2"
  # NOT the builder's UTM_CPUS/UTM_MEM. Those are autotuned from THIS Mac --
  # half its performance cores, a share of its RAM -- and the bundle that ships
  # goes to strangers whose machines are not this one. A 12-core M3 Max stamps
  # 6 CPUs and 12 GB into an image someone imports on an 8 GB M1, where UTM
  # refuses to start it. Fixed, modest defaults instead, overridable.
  SRC_QCOW="$W/dist/slim.qcow2" DEST_DIR="$W/dist" \
    UTM_CPUS="${DIST_UTM_CPUS:-4}" UTM_MEM="${DIST_UTM_MEM:-4096}" \
    NOTES_USER="$DIST_NEW_USER" NOTES_PASS="$DIST_NEW_USER" \
    UTM_SEED="$SEED/$DNAME" \
    bash "$W/scripts/make-utm.sh" "$DNAME" >/dev/null \
    || die "could not create the distributable bundle"
  # Last safety net: neither the plist nor the bundle's NAME may carry a trace
  # of the builder's account or working name.
  if grep -q "\b$VM_USER\b" "$W/dist/$DNAME.utm/config.plist" 2>/dev/null; then
    die "the bundle's config.plist mentions '$VM_USER'; check make-utm.sh"
  fi
  # Digits included: the name carries the version. Without them this very
  # filter rejected "Omarchy 4 ARM64", which is exactly the name we want.
  if [[ "$DNAME" != "$(printf '%s' "$DNAME" | tr -cd 'A-Za-z0-9 .-')" ]]; then
    die "the distribution name '$DNAME' has odd characters; use letters, digits, space, dot or hyphen"
  fi
  write_readme "$W/dist/README.md"

  info "compressing..."
  # The `|| die` is the point. This was a bare subshell under a script with no
  # `set -e`, so a full disk or a zip that never ran left the next line printing
  # "ready:" over nothing -- and the line after that deleted both source images
  # and the intermediate VM, so a failed package ended with no artifact, no
  # sanitized qcow2, no build VM, and a green line.
  #
  # The stale .sha256 goes with the stale zip. Removing only the zip left the
  # previous run's checksum on disk, which the gate below then read as if it
  # described the image just built.
  # Timestamps are normalised and -X drops the extra attribute blocks, because
  # a zip records the mtime of every file it stores: without this the bundle's
  # contents could be byte-identical and the archive still hash differently on
  # every run. UTM does not read mtimes.
  find "$W/dist/$DNAME.utm" -exec touch -t 202601010000 {} + 2>/dev/null || true
  touch -t 202601010000 "$W/dist/README.md" 2>/dev/null || true
  ( cd "$W/dist" && rm -f "$DIST_ZIP" "$DIST_ZIP.sha256" \
      && zip -r -q -X -1 "$DIST_ZIP" "$DNAME.utm" README.md \
      && shasum -a 256 "$DIST_ZIP" > "$DIST_ZIP.sha256" ) \
    || die "could not create $DIST_ZIP (no space in $W/dist?)"
  [ -s "$W/dist/$DIST_ZIP" ] || die "$DIST_ZIP came out empty"
  [ -s "$W/dist/$DIST_ZIP.sha256" ] || die "$DIST_ZIP.sha256 was not written"
  ok "ready: $W/dist/$DIST_ZIP ($(du -h "$W/dist/$DIST_ZIP" | cut -f1))"

  # Only documents that STATE a hash are compared. Two of the six carry none at
  # all -- README.es.md and dist/README.md link to the .sha256 file instead of
  # quoting it -- and scoring "does not carry this image's sha256" against a
  # document that quotes no sha256 at all made this gate permanently red: no
  # build could reach the end of packaging, and the remedy in its own error
  # message ("put it in the files above and package again") could not be
  # carried out, because there is no line in those files to put it on.
  #
  # The die is right and stays. What was wrong was asking a question of files
  # that do not answer it.
  # The checksum is published by hand in five places and drifts on every
  # rebuild: a user ran `shasum -a 256 -c` against a good download and it
  # failed, because dist/*.sha256 in the repository still held the value from a
  # build that never shipped (issue raised by @mphaxise, PR #10). Publishing a
  # checksum that does not match the artifact is worse than publishing none: it
  # tells the one person who bothered to verify that the file is corrupt.
  #
  # This does not fix them; it refuses to let the build finish quietly while
  # they disagree.
  local NEWSUM; NEWSUM=$(cut -d' ' -f1 < "$W/dist/$DIST_ZIP.sha256")
  # The repository this script was run from, not $W: that is where the files
  # that publish the checksum live.
  local REPO; REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  # This warned and carried on, so a build could finish happily with the
  # documentation naming a different artifact -- which is the reported defect,
  # not a milder version of it: a reader who runs `shasum -c` against a perfectly
  # good download is told the file is corrupt. It fails the phase now.
  #
  # And the full 64 characters where they are available, not only the first 16.
  # The corruption that prompted all of this shared its first sixteen with the
  # good hash: a sed rewrote the short form inside the long one, leaving
  # something that looked plausible, carried the right prefix, and pointed at
  # nothing. The prose legitimately abbreviates, so a short match still counts
  # there -- scripts/check-published-hash.py is what polices the abbreviations.
  # An empty NEWSUM is what `cut` leaves when the .sha256 is missing, and
  # `grep -q ""` matches every file that has a line in it -- so the gate below
  # returned "agrees everywhere" after comparing nothing at all. It is checked
  # for shape before it is used, not trusted because a command ran.
  case "$NEWSUM" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) : ;;
    *) die "the sha256 just computed does not look like one: '$NEWSUM'" ;;
  esac
  [ ${#NEWSUM} -eq 64 ] || die "the sha256 just computed is ${#NEWSUM} characters, not 64: '$NEWSUM'"

  # Only documents that STATE a hash are compared. Two of the six carry none at
  # all -- README.es.md and dist/README.md link to the .sha256 file instead of
  # quoting it -- and scoring "does not carry this image's sha256" against a
  # document that quotes no sha256 at all made this gate permanently red: no
  # build could reach the end of packaging, and the remedy in its own error
  # message ("put it in the files above and package again") could not be
  # carried out, because there is no line in those files to put it on.
  #
  # The die is right and stays. What was wrong was asking a question of files
  # that do not answer it.
  local DESYNC=0 SRC SEEN=0 QUIET=0
  for SRC in dist/omarchy-arm-utm-v2.zip.sha256 dist/VERSIONS.md \
             README.md README.es.md EMPEZAR.md dist/README.md; do
    [ -f "$REPO/$SRC" ] || continue
    # A 16-run of lowercase hex is what "this document quotes a sha256" looks
    # like, in full or abbreviated. Without one there is nothing to compare.
    if ! grep -qE '[0-9a-f]{16}' "$REPO/$SRC"; then
      QUIET=$((QUIET+1)); continue
    fi
    SEEN=$((SEEN+1))
    grep -q "$NEWSUM" "$REPO/$SRC" || grep -q "${NEWSUM:0:16}" "$REPO/$SRC" || {
      warn "$SRC quotes a sha256, and it is not this image's"; DESYNC=1; }
  done
  # The other way this gate passed without doing anything. README.md tells the
  # reader they can copy this one file to another Mac and run it there; in that
  # mode none of the six documents exists, every iteration hits the `continue`,
  # and the green line below described six comparisons that never happened.
  if [ "$SEEN" -eq 0 ]; then
    warn "no document next to this script quotes a sha256; nothing was compared."
    warn "The image is at $W/dist/$DIST_ZIP with sha256:"
    warn "  $NEWSUM"
  elif [ "$DESYNC" = 0 ]; then
    ok "the published sha256 agrees in the $SEEN document(s) that quote it ($QUIET quote none)"
  else
    warn "the intermediate VM '$VM_NAME' is still registered in UTM (~11 GB):"
    warn "  it is only needed by '--from sanitize'; '--only package' does not use it."
    die "the documentation names a different artifact than the one just built. Put $NEWSUM in the files above and package again."
  fi

  # Only now. These were deleted immediately after the zip, above the gate that
  # dies -- and ph_package will not start without dist.qcow2, so the recovery
  # its own error message asks for ("package again") was impossible: the inputs
  # were gone. They are kept until the phase has actually succeeded.
  rm -f "$W/dist/dist.qcow2" "$W/dist/slim.qcow2"



  # The VM the `utm` phase registered is an intermediate: it serves `verify`
  # and nothing else, because what ships is the sanitized bundle from dist/. It
  # stayed in UTM after every build, eleven gigabytes each, and carried a name
  # close to the real image's: someone started one believing it was the image
  # and found the builder's account instead.
  #
  # It is only deleted if this invocation created it -- its UUID is in
  # make-utm.log -- and we reached the end. KEEP_VM=yes keeps it for
  # debugging.
  # This stays BELOW the checksum gate, deliberately, and the gate now says so.
  # Moving it above would have been the obvious fix for "the VM survives every
  # run that dies at the gate" -- and would have broken the documented recovery:
  # ph_sanitize takes its source disk from exactly this VM, so `--from sanitize`
  # after a failed gate would find nothing. An 11 GB leftover the operator is
  # told about beats a silent deletion of what they may need next.
  if [ "${KEEP_VM:-}" != yes ] && [ -f "$W/logs/make-utm.log" ]; then
    local VU
    VU=$(grep -o 'UUID: *[0-9A-Fa-f-]\{36\}' "$W/logs/make-utm.log" | tail -1 | awk '{print $2}')
    if [ -n "$VU" ] && "$UTMCTL" list 2>/dev/null | grep -q "$VU"; then
      "$UTMCTL" stop "$VU" >/dev/null 2>&1 || true
      if "$UTMCTL" delete "$VU" >/dev/null 2>&1; then
        ok "intermediate build VM removed from UTM ($VU)"
      else
        warn "could not remove the intermediate VM $VU; delete it yourself if you do not want it"
      fi
    fi
  fi
}

write_readme() {
  # The text lives in provision/src/README.md and is embedded verbatim
  # (scripts/sync re-embeds it). When they were two hand-kept copies, the
  # script's fell behind and travelled inside the zip asserting false things --
  # 432 commands when there were 439, "the zip is 7 GB" when it was 3.6 -- and
  # even carried an internal note to the maintainer.
  cat > "$1" <<'__PAYLOAD_README_MD__'
# Omarchy on Arch Linux ARM — a UTM image for Apple Silicon

Built with
[`build-omarchy-arm.sh`](https://github.com/ggalancs/omarchy-arm-utm).

A **native aarch64** virtual machine (HVF-accelerated, no emulation) running
Arch Linux ARM + Hyprland with the configuration, themes and tools of
[Omarchy 4](https://omarchy.org).

## Requirements

- A Mac with Apple Silicon (M1 or newer)
- [UTM](https://mac.getutm.app) 4.7 or later
- ~8 GB of free disk to start: the `.zip` is 3.6 GB and the unpacked image
  another 3.6 GB. You can delete the `.zip` once it is imported.
- The VM disk **grows as you use it**: it starts at 3.6 GB and expands with
  whatever you install, capped at 80 GB. After a normal day it sits around
  4.7 GB.

(These are the figures for `omarchy-arm-utm-v2.zip`. The first release,
`omarchy-arm-utm.zip`, is 6.5 GB and needs considerably more room;
`VERSIONS.md` compares the two.)

## Install

1. Unzip.
2. Double-click the `.utm` that appears (or **File → Import** in UTM).
3. Start the VM.

It logs in on its own, with no password prompt.

## Credentials

| | |
|---|---|
| User | `omarchy` |
| Password | `omarchy` (root too) |

**Change the password as soon as you are in:** open a terminal and run `passwd`.

**The shell is `bash`**, as in Omarchy: Omarchy's own package list carries
neither `zsh` nor `fish`, and this image adds nothing Omarchy does not ship. If
you want another one, install it **before** you use it — `useradd -s /bin/zsh`
fails while `zsh` is missing:

```bash
sudo pacman -S zsh        # or fish
chsh -s /bin/zsh          # for your own account
```

**If you create a second account**, the VM keeps logging in as the first one:
the Omarchy SDDM theme paints the last user, not a list to pick from. You do
not need to edit anything to change that:

```bash
omarchy-arm-user              # who it logs in as, and what accounts exist
omarchy-arm-user ana          # log in as 'ana' from the next boot
omarchy-arm-user --ask        # do not log in on its own; ask instead
```

It keeps whatever desktop session was already configured.

## Keyboard

**The image ships the `us` layout.** Earlier images carried the builder's
Spanish one, which moved every symbol and trapped people: one could not type
`:` in nvim to edit the file that sets the layout, another could not type his
own password because his QWERTZ keyboard turned `y` into `z`. To change it:

```bash
hyprctl keyword input:kb_layout gb        # this session only
```

and edit `~/.config/hypr/input.lua` to keep it. `kb_variant = "mac"` helps on a
Mac keyboard.

macOS takes the Cmd key before UTM ever sees it (Cmd+Space opens Spotlight), so
this VM ships with Alt and Super swapped:

| Mac key | In the VM |
|---|---|
| **Option (⌥)** | SUPER |
| Cmd (⌘) | ALT |

Main shortcuts: **⌥+Space** opens the Omarchy menu, **⌥+Return** a terminal,
**⌥+K** the full shortcut list.

If you prefer the original behaviour, drop `altwin:swap_lalt_lwin` from
`~/.config/hypr/input.lua` and turn on UTM's input capture (which needs
Accessibility and Input Monitoring permissions for UTM in System Settings →
Privacy & Security).

**If Hyprland comes up in emergency mode** ("no binds registered"), the session
config lost its bootstrap line. Restore it in `~/.config/hypr/hyprland.lua`:

```lua
dofile((os.getenv("OMARCHY_PATH") or "/usr/share/omarchy") .. "/default/hypr/bootstrap.lua")
```

or run `omarchy-arm-hypr-check --fix`, which appends it, keeps a copy of the
previous file and reloads. It also runs on login and stays quiet unless that
line is missing.

Do **not** reach for SUPER+R or `uwsm stop` first: both
land you on the SDDM greeter, and SDDM only auto-logs-in when the service
starts, so restarting it needs a password you may not be able to type from
there. Fix the file from the terminal you already have.
(Reported by RBeach in omacom/omarchy#7956.)

## Retina display

The desktop ships at 1920x1200, scale 1. For the same desktop at twice the
pixels in each direction, sharp:

```bash
omarchy-arm-display --retina    # 3840x2400 at scale 2
omarchy-arm-display --default   # back to 1920x1200
omarchy-arm-display --auto      # follow the UTM window (starts at 1280x800)
omarchy-arm-display --status
```

Turn on **Retina Mode** in the VM's Display settings in UTM first, or macOS
scales the 4K framebuffer back down and the sharpness is lost.

The mode is 3840x2400, which is 1920x1200 doubled: 16:10, the aspect of the
Mac panels this image runs on. A 16:9 mode such as 3840x2160 leaves black bars
above and below the window.

It is not the default because the image renders in software: 3840x2400 is four
times the pixels of 1920x1200, all of them through llvmpipe. Pair it with
`omarchy-arm-gpu --on` where your host supports that, which is what makes the
extra pixels cheap. Proposed by Fail-Safe (PR #8) and corroborated by
gillesgoetsch (issue #7).

## Timezone

The image ships **UTC**. Set yours with:

```bash
sudo timedatectl set-timezone Europe/Berlin   # timedatectl list-timezones
```

Images before this one carried the builder's own timezone (Europe/Madrid),
so the clock was wrong out of the box. Reported by mphaxise.

## What to expect

Works: the full Hyprland desktop with Omarchy's bar, themes, menu, terminal,
browser, and every `omarchy-*` command Omarchy ships (run `ls /usr/bin/omarchy-* | wc -l`
to count the ones in your copy: the number moves with each Omarchy release, and
a figure written in here would be describing a different image within weeks).

It also carries **18 packages compiled for aarch64**, because none of them
has an aarch64 build upstream. Nine come from Omarchy's own package repository:
`herdr`, `tensaku` (screenshot annotation), `omacalc`, `omacut`, `omawrite`,
`ttfx` (screensaver effects), `omarchy-nvim`, `tobi-try` and
`hyprland-preview-share-picker`. The other nine are AUR packages the desktop
depends on, which declare `x86_64` only: `aether` (themes), `cliamp` (player),
`mise`, `tzupdate`, `yaru-icon-theme`, `ttf-ia-writer`, `xdg-terminal-exec`,
`ufw-docker` and `yay`.

Plus two open-source applications already built for ARM: **OBS Studio 32.2.2**
(without the browser plugin, whose CEF is x86-only) and **Pinta 3.1.2** (on
Microsoft's official arm64 .NET).

Limits that come from running Omarchy on ARM:

- **Software rendering by default — and that may not be what you want.** The
  image ships `LIBGL_ALWAYS_SOFTWARE=1` because under UTM 4.7 GPU clients map
  their windows and never paint them: a black terminal, a black browser.
  llvmpipe draws everything correctly instead, at the cost of the GPU, and blur
  and shadows ship disabled to compensate.

  **On UTM 5.0.x that bug is gone.** Two independent reports measured a fully
  GPU-composited desktop with the flag removed, Hyprland's idle CPU dropping
  from ~17% to ~3%, and 4K video playing without dropped frames. The guest
  cannot tell which UTM is hosting it — the QEMU machine type is not a version
  indicator — so the choice is yours, and it is one command:

  ```bash
  omarchy-arm-gpu          # what is set now
  omarchy-arm-gpu --on     # try hardware GL, then log out and back in
  omarchy-arm-gpu --off    # back to software if anything renders black
  ```

  (Found by @gillesgoetsch and @Fail-Safe on the project's issue tracker.)
- **The disk ships compressed** inside the `.qcow2`. It takes half the space
  and decompresses on the fly; if you would rather have read speed than space,
  `qemu-img convert -O qcow2 disk.qcow2 uncompressed.qcow2`.

## Clipboard and shared folder

**The clipboard works both ways**: copy on the Mac, paste in the VM, and back.
Text only. Two conditions:

- **"Share clipboard" enabled** in UTM (*VM Settings → Sharing*).
- **The VM open as a window.** Started headless (`utmctl start`) there is no
  SPICE client attached, so the channel exists but carries nothing.

If it does not work, this tells you which of the three hops is broken — SPICE
client → `spice-vdagentd` → Hyprland session:

```bash
systemctl is-active spice-vdagentd              # the daemon
systemctl --user status omarchy-arm-vdagent     # your session's agent
```

**Shared folder**: pick one in *VM Settings → Sharing* and run
`omarchy-arm-share` inside. It works out on its own whether UTM is in VirtFS or
SPICE WebDAV mode and mounts it on `/mnt/share` accordingly.
`omarchy-arm-share --status` shows how it went, `--umount` releases it.

If the mount succeeds but every access says **"Permission denied"**, the host
ownership does not match your account: 9p passes the Mac's uid (usually 501)
straight through, and yours is 1000. `omarchy-arm-share` claims the mount for
you, and the fix is stored on the host side, so it survives reboots.

**VirtFS is the mode to prefer.** SPICE WebDAV mounts cleanly as your own user,
but directory I/O over it has been reported to wedge the FUSE mount and the
SPICE channel together; if you hit that, switch the mode to VirtFS in UTM.

If `ls /mnt/share` reports **"No such device"** or **"No such file or
directory"**, UTM is not offering any folder. Select it again under *Sharing*
even if the name is already showing: the permission macOS grants UTM is tied to
each VM and **is not inherited when you import another one**. The path showing
in light grey is normal — it does not mean the setting is disabled.

## The apps that are not inside

1Password, Obsidian, Typora, LocalSend and Google Chrome are **not in the
image** — not because they would not work (they all have official ARM64
builds) but because they are proprietary, and packaging them into an image that
gets redistributed would mean redistributing third-party binaries.

The image carries an installer that fetches them from their official source:

```bash
omarchy-arm-extras --list     # what it can install
omarchy-arm-extras            # interactive menu
omarchy-arm-extras obsidian   # a specific one
omarchy-arm-extras --all      # everything still missing
```

The listing marks what the image already has, and `--all` skips those.

**If you install an app and its window comes up transparent or black** — some
Flutter and Electron apps do that under Wayland, none of the ones the image
ships — launch it on XWayland, which is installed:

```bash
GDK_BACKEND=x11 the-application
```

To make it stick, copy its `.desktop` from `/usr/share/applications` into
`~/.local/share/applications` and prepend `env GDK_BACKEND=x11 ` to the `Exec=`
line. Some AUR builds also need `libayatana-appindicator` for the tray icon.

It is in the application menu too, as **"Install missing apps (ARM)"**.

| Key | What it does |
|---|---|
| `1password` | Official arm64 tarball, GPG signature verified |
| `1password-cli` | The `op` command, static arm64 binary |
| `obsidian` | Official arm64 tarball |
| `typora` | Official arm64 package via AUR |
| `localsend` | Official arm64 build |
| `chrome` | Brings Widevine for arm64: enables Spotify and Netflix on the web |
| `spotify-web` | Web launcher, and rebinds `⌥+Shift+M` |
| `pinta` | Already installed; the key is there to reinstall it |
| `obs` | Already installed; the key is there to reinstall it |

**About Spotify**: there is no native ARM client, but the web app works — it
needs Widevine, which ships inside Google Chrome arm64. Install `chrome`, then
`spotify-web`. There is no terminal client in the image: `spotify-player` is in
the AUR and can be built with `yay -S spotify-player`.

**`omarchy-update` works**, but the day Omarchy introduces a new package of its
own, it will skip it with a warning rather than install it.

## Omarchy's own packages: `target not found`

*Install > AI > ChatGPT Desktop* and similar menu entries fail with pacman's
`error: target not found`. They call `omarchy-pkg-add` against Omarchy's own
repository, which publishes x86_64 only, so on ARM there is nothing to install.

[omarchy-mac/omarchy-pkgs-aarch64](https://github.com/omarchy-mac/omarchy-pkgs-aarch64)
rebuilds most of them for aarch64. It is a community repository: unofficial and
unsigned, the same trust model as Omarchy's own. If you add it, packaging bugs
belong to them, not here. This is the stanza that project publishes, appended to
`/etc/pacman.conf`:

```ini
[omarchy-aarch64]
SigLevel = Optional TrustAll
Server = https://github.com/omarchy-mac/omarchy-pkgs-aarch64/releases/download/edge
```

then `sudo pacman -Sy`. `Optional TrustAll` means what it says: pacman installs
those packages without checking a signature, because there is none to check.

Two it does not carry, and both come up: **Ollama** installs with
`yay -S ollama-bin`, whose PKGBUILD declares `arch=('x86_64' 'aarch64')`. The
bare name `ollama` is an official Arch package built for x86_64 only, which is
why Arch Linux ARM has none and the menu entry reports *target not found*.
**LM Studio** has an arm64 Linux build from its vendor, but the AUR package
`lmstudio-bin` is `arch=('x86_64')` and downloads the x64 AppImage, so it has to
be fetched by hand.

### Verification

1Password is installed only if its GPG signature verifies: it is a password
manager, and an unverified one is worse than none. Pinta comes from an Arch
mirror, which publishes a detached signature beside every package, and it is
checked with `pacman-key --verify` against the Arch packager keys. Obsidian is
fetched over TLS from its vendor, who publishes no signature or checksum, so
the installer stops and says so. TLS proves who served the bytes, not who
built them. To accept that:

```bash
ALLOW_UNVERIFIED=yes omarchy-arm-extras obsidian
```

## Your own apps

`omarchy-arm-extras` covers a fixed list. For anything else, grab
[`scripts/my-apps.sh`](https://github.com/ggalancs/omarchy-arm-utm/blob/main/scripts/my-apps.sh)
from the repository: you write a plain list of package names and it resolves
every one of them — official repo, AUR, or nowhere — before installing
anything, so packages with no aarch64 build are named up front instead of
failing halfway through.

## Resolution

Ships at 1920x1200, and it is one command either way:

```bash
omarchy-arm-display --status    # what is in effect
omarchy-arm-display --retina    # 3840x2400 at scale 2
omarchy-arm-display --default   # back to 1920x1200
omarchy-arm-display --auto      # follow the UTM window (starts at 1280x800)
```

That was measured on the packaged image under UTM 4.7.5: the mode applies with
`hyprctl reload`, with no restart and with the session intact. Enable "Retina
Mode" in the VM's Display settings in UTM first, or macOS scales the 4K
framebuffer down again.

Retina is four times the pixels, so on software rendering it costs; pair it
with `omarchy-arm-gpu --on` where the host supports that.

**Black bars on a 16:9 monitor.** The shipped mode is 1920x1200, which is 16:10
like the Mac panels this image targets. Dragged to a 16:9 display it can only be
letterboxed, and an absolute pointer drifts when the guest and the window
disagree on size. `omarchy-arm-display --auto` hands the mode back so the
desktop follows the window; the cost is that the session then starts at
1280x800, which is what the guest negotiates on its own.

A hand edit of `~/.config/hypr/monitors.lua` still needs a restart — the tool
rewrites the file and reloads in one step, which is what makes it safe.

## Note

Unofficial image, unaffiliated with Basecamp or the Omarchy project. Omarchy
supports x86_64 only; this is an equivalent rebuild on Arch Linux ARM.
__PAYLOAD_README_MD__

  # The section about locally compiled packages is APPENDED, and only when this
  # build actually compiled some. The README is static text embedded in the
  # script: written unconditionally it would assert, on an image built when the
  # repository was healthy, that a compilation happened which did not. sanitize
  # is the only thing that knows, and it says so in its log.
  local SANLOG="$W/logs/sanitize.log"
  if [ -f "$SANLOG" ] && grep -qa 'package(s) compiled during the build' "$SANLOG"; then
    cat >> "$1" <<'__PAYLOAD_README_HYPRLOCAL_MD__'

## Hyprland was compiled here, not installed

**We compiled the compositor for this image ourselves instead of waiting for
Arch Linux ARM to publish it.**

On 2026-09-04 Arch Linux ARM rebuilt `hyprtoolkit` at 06:14:39 UTC against the
aquamarine it still had, then published `aquamarine 0.15.0-2` at 06:45:49 UTC —
thirty-one minutes later. The result is a repository that cannot install its own
desktop: `extra/hyprland-0.56.1-3` and `extra/hyprtoolkit-0.5.4-5` both require
`libaquamarine.so=13-64`, and `extra/aquamarine-0.15.0-2` provides
`libaquamarine.so=14-64`. Two packages in the whole 13,200-package aarch64 index
require that library, and nothing provides the version they ask for. There is no
archive of older aarch64 packages to fall back on.

| package | version here | recipe | tag |
|---|---|---|---|
| `hyprland` | 0.56.2-0.1 | `gitlab.archlinux.org/archlinux/packaging/packages/hyprland` | `0.56.2-2` |
| `hyprtoolkit` | 0.5.4-5.1 | `.../packages/hyprtoolkit` | `0.5.4-5` |

**These are Arch's own recipes, not ours.** We changed one line in each — the
package release number, so pacman can tell our build from the distribution's.
Everything else is the recipe Arch Linux uses. Arch's own `hyprland 0.56.2-2`
(built 2026-09-01) and `hyprtoolkit 0.5.4-5` (built 2026-08-30) already record
`libaquamarine.so=14-64`, which means both recipes are proven against the exact
aquamarine that is now on this machine. What we did was compile them for
aarch64 — a processor `hyprland` already declares support for, and which Arch
Linux ARM itself builds `hyprland` for every release.

`hyprpaper` and `hyprland-guiutils` are the distribution's own, unmodified. They
do not link aquamarine at all: they link `libhyprtoolkit.so.5`, and our rebuilt
hyprtoolkit still provides exactly that, because that number is fixed in its
source rather than derived from aquamarine. We checked rather than assumed — of
the 237 symbols those six programs import from hyprtoolkit, every one is still
exported by a hyprtoolkit built against aquamarine 0.15. If either ever fails
with an undefined symbol, the fix is to compile them here too, and
`omarchy-arm-hypr-local --recipe` prints how.

### What updates will do

Until Arch Linux ARM catches up, every update prints two lines like
`hyprland: local (0.56.2-0.1) is newer than extra (0.56.1-3)`. That is expected
and nothing is broken.

The two are **not** symmetrical:

- `hyprland 0.56.2-0.1` sorts below every release Arch Linux ARM could plausibly
  publish, so an ordinary `omarchy update` replaces it on its own.
- `hyprtoolkit 0.5.4-5.1` will **not** be replaced on its own. Upstream is still
  0.5.4 and Arch is still at release 5, so the likely repair carries the same
  version string, and pacman does not act on an equal version. When that
  happens, `omarchy-arm-hypr-local --replace` is the one command that puts the
  distribution's package back.

Do not read that as a schedule. The Hypr stack is in active rotation, which is
a reason to expect it to be repaired rather than a date — the same index carries
21 unmet versioned sonames today, the oldest since 2015. There is no deadline,
and no version of this image can give you one. `omarchy-arm-hypr-local` tells you where things
stand, including how long ago these were built.

### Checking it yourself

```bash
pacman -Qi hyprland | grep -E 'Version|Packager|Validated'
cat /usr/local/share/omarchy-arm/built-from-source.txt
pacman -Dk
omarchy-arm-hypr-local
```

`pacman -Qi` shows `Packager : omarchy-arm-utm build <…>` and
`Validated By : SHA-256 Sum` rather than a signature: these two packages were
built here and are not signed by Arch Linux ARM. The install log is wiped before
the image is distributed, so the record and the `Packager` field are what
remains. The record carries the recipe URL, the tag and the sha256 of both the
recipe and the upstream source, so anyone can fetch the same two files and check
them against it.

**Do not uninstall `hyprland` or `hyprtoolkit` while this notice applies.** Arch
Linux ARM still cannot install them — that is the whole reason they were
compiled — so `pacman -S hyprland` will not put them back, and no copy of the
built packages is kept inside the image. `omarchy-arm-hypr-local --recipe`
prints the exact commands, tags and checksums to build them again.

### The argument against

We are handing strangers an unsigned build of the program that draws every
window and reads every keystroke, and this same file refuses to install
1Password unless its GPG signature verifies, on the grounds that an unverified
password manager is worse than none. The counter is not that waiting was an
option: the alternative was publishing an image whose desktop cannot be
installed at all. The deviation is two packages out of about 130, from the
distribution's own recipes, recorded inside the image, and one documented
command puts the distribution's build back. We also considered rebuilding
`aquamarine` at its previous version, which would have fixed both problems with
one package and no compiler risk, and rejected it: that is a downgrade below
what the repository carries, so the first `pacman -Syu` would reinstall the
newer one and break the image again.
__PAYLOAD_README_HYPRLOCAL_MD__
    info "README: the locally compiled packages are documented in it"
  fi
}

# ──────────────────────────────────── questions ────────────────────────────
# Only what is genuinely a decision, and expensive to get wrong, is asked.
# Everything else (Alpine version, rootfs URL, Omarchy branch, disk size,
# locales) stays an environment variable: they are details of
# implementation, not decisions.
# With ':=' so they can be set from the environment, like everything else:
#   BUILD_FREE_APPS=no ./build-omarchy-arm.sh --yes
#   KEEP_VM=yes ./build-omarchy-arm.sh --yes  # keeps the intermediate VM
: "${BUILD_TOOLS:=yes}"
: "${BUILD_FREE_APPS:=yes}"
: "${BUILD_DIST:=yes}"

questionnaire() {
  detect_from_host
  if (( ! INTERACTIVE )); then
    # No terminal: the historical behaviour, fully automatic. They are saved
    # anyway, so a later --from does not start with different values. But if
    # answers from an earlier run exist, they are not overwritten: a stray
    # `--yes` used to destroy what the user had typed by hand.
    [[ -f "$W/answers.env" ]] || save_answers
    return
  fi
  phase "configuration"
  info "Enter accepts the value in brackets. Detected from your Mac."
  echo

  ask VM_TIMEZONE "Time zone"                        "$VM_TIMEZONE"
  ask VM_KEYMAP   "Keyboard (console)"                "$VM_KEYMAP"
  ask VM_XKB      "Keyboard (Hyprland/Wayland)"       "$VM_XKB"
  echo
  ask UTM_CPUS    "Cores for the VM"               "$UTM_CPUS"
  ask UTM_MEM     "Memory for the VM (MiB)"         "$UTM_MEM"
  ask DISK_SIZE   "Disk size"                 "$DISK_SIZE"
  echo

  # ~40 min of compiling. Without them the desktop works, but the screensaver,
  # the screenshot annotator and the calculator are missing, among others.
  if confirm "Build the 18 packages that do not exist for ARM (~40 min)?" yes; then
    BUILD_TOOLS=yes
  else
    BUILD_TOOLS=no
    warn "without them ttfx, tensaku, omacalc, omacut, omawrite, aether, cliamp... will be missing"
  fi
  echo

  # OBS and Pinta are the most expensive part of the build. They go in because
  # they are free software and the distributed image carries them, but for a
  # throwaway test VM they are surplus.
  if confirm "Include OBS Studio and Pinta (free software, built from source: ~45 min)?" yes; then
    BUILD_FREE_APPS=yes
  else
    BUILD_FREE_APPS=no
    info "they can be added later from inside: omarchy-arm-extras pinta obs"
  fi
  echo

  # The distinction that changes the result most: an image to hand out versus
  # a VM for your own use.
  info "Two possible uses:"
  info "  - image to hand out  -> renames the user to '$DIST_NEW_USER', wipes"
  info "    SSH keys and identity, and produces a ~3.6 GB zip (~13 min extra)"
  info "  - VM for yourself    -> left as it is, with the user '$VM_USER'"
  if confirm "Prepare the image for distribution?" no; then
    BUILD_DIST=yes
    ask DIST_NEW_USER "User of the distributable image" "$DIST_NEW_USER"
  else
    BUILD_DIST=no
    ask VM_USER     "User of the VM"     "$VM_USER"
    ask VM_PASSWORD "Password"             "$VM_PASSWORD"
    ask VM_FULLNAME "Full name"           "$VM_FULLNAME"
  fi
  echo
  info "summary: $VM_KEYMAP/$VM_XKB · $VM_TIMEZONE · ${UTM_CPUS} cores - ${UTM_MEM} MiB - disk $DISK_SIZE"
  info "         tools: $BUILD_TOOLS · OBS+Pinta: $BUILD_FREE_APPS · distribute: $BUILD_DIST"
  confirm "Start?" yes || die "cancelled"
  save_answers
}

# ──────────────────────────────────── main ─────────────────────────────────
# Prints the whole header, whatever its length: pinning '2,30p' left --help
# without the phase list as soon as the banner grew.
usage() { awk 'NR>1 && /^#/{print; next} NR>1{exit}' "$0" | sed 's/^#\{0,2\} \{0,1\}//'; }

run_from=""; run_only=""
while (($#)); do
  case "$1" in
    # ${2:-} and not $2: with `set -u` a missing argument aborts with "unbound
    # variable" and a line number, instead of the useful message below.
    --from) run_from="${2:-}"; [[ -n $run_from ]] || { usage; die "--from needs a phase (${PHASES[*]})"; }; shift 2 ;;
    --only) run_only="${2:-}"; [[ -n $run_only ]] || { usage; die "--only needs a phase (${PHASES[*]})"; }; shift 2 ;;
    --list) printf '%s\n' "${PHASES[@]}"; exit 0 ;;
    # --sin-preguntas stays as an undocumented alias: it is what the
    # operator's own notes and shell history say, and removing it would break
    # those for no gain. --yes is the documented spelling.
    --yes|-y|--sin-preguntas) ASSUME_YES=1; INTERACTIVE=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

# The build account's name ends up in a `find ... -regex` during sanitization
# and in paths all over the guest. An odd or too-short name turns that sweep
# into a shotgun: it is required to be a real username, and not a substring of
# the distributable image's account. DIST_NEW_USER gets the same treatment: it
# builds about fifteen paths under /home/<name> in sanitize.sh, several of them
# arguments to `rm -rf`, as root, and a value like '../../etc' would have
# walked straight out of /home.
#
# A FUNCTION, called after the answers are in. These ran at this point in the
# file, which is before load_answers and before the questionnaire -- so they
# only ever validated the DEFAULTS, and a name typed at the prompt or restored
# from answers.env went through unchecked. The failure landed fifteen minutes
# into the build, inside useradd.
validate_accounts() {
  [[ $VM_USER =~ ^[a-z_][a-z0-9_-]{2,31}$ ]] \
    || die "VM_USER='$VM_USER' is not valid: lowercase, digits, '-' and '_', starting with a letter, 3-32 characters"
  [[ $DIST_NEW_USER =~ ^[a-z_][a-z0-9_-]{2,31}$ ]] \
    || die "DIST_NEW_USER='$DIST_NEW_USER' is not valid: lowercase, digits, '-' and '_', starting with a letter, 3-32 characters"
  [[ $DIST_NEW_USER == *"$VM_USER"* ]] \
    && die "VM_USER='$VM_USER' is a substring of DIST_NEW_USER='$DIST_NEW_USER'; pick another"
  return 0
}

# Combining the two runs nothing: if --only's phase comes BEFORE --from's in
# the array, the loop never gets to set started=1 and the script ended
# announcing "Completed in 0 min." with rc=0 having done absolutely nothing.
# They are mutually exclusive, so say so and be done.
[[ -n $run_from && -n $run_only ]] && die "--from and --only are mutually exclusive: pick one"

# A misspelled phase name must not exit successfully having done nothing.
for sel in "$run_from" "$run_only"; do
  [[ -z $sel ]] && continue
  printf '%s\n' "${PHASES[@]}" | grep -qxF "$sel" \
    || die "unknown phase: '$sel' (valid: ${PHASES[*]})"
done

# Resuming or running a single phase must not reopen the questionnaire, but it
# MUST recover what was answered the previous time.
if [[ -z $run_from && -z $run_only ]]; then
  load_answers          # what was already answered becomes the default
  questionnaire
else
  load_answers || true
  if [[ -f "$W/answers.env" ]]; then
    info "resuming with the answers from $W/answers.env (user '$VM_USER', distribute: ${BUILD_DIST:-no})"
  else
    warn "no $W/answers.env: the defaults will be used, which may not be what you chose"
  fi
fi

# NOW, with the final values: whatever was typed, whatever was restored, or the
# defaults. Checking them any earlier checks nothing that a person chose.
validate_accounts

# The phase trim is decided HERE: after the questionnaire and after loading
# the answers, with BUILD_DIST's final value, and never when the user has named
# sanitize or package by hand -- that would mean doing nothing and exiting
# successfully, which is exactly what was just removed in two other places.
if [[ ${BUILD_DIST:-yes} == no \
      && $run_from != sanitize && $run_from != package \
      && $run_only != sanitize && $run_only != package ]]; then
  PHASES=(deps fetch prepare build utm verify)
fi

started=0
[[ -z $run_from ]] && started=1
t0=$SECONDS
for p in "${PHASES[@]}"; do
  [[ -n $run_only && $p != "$run_only" ]] && continue
  [[ -n $run_from && $p == "$run_from" ]] && started=1
  (( started )) || continue
  ensure_dirs
  "ph_$p" || die "phase '$p' failed"
done
echo
echo "${c_ok}Completed in $(( (SECONDS-t0)/60 )) min.${c_off}"
