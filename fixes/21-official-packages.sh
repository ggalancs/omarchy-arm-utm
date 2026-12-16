#!/bin/bash
#
# 21 - Omarchy's own ARM packages, so applications install again
#
# Run INSIDE the VM, as your user. Duplicate the VM in UTM first.
#   curl -fsSL https://raw.githubusercontent.com/ggalancs/omarchy-arm-utm/main/fixes/21-official-packages.sh | bash
#
# THE PROBLEM
#   These images copied Omarchy from its git tree, because it had no ARM
#   packages. It does now. Without its repository most of the Install menu ends
#   in "target not found", and "Update System" compiles for twenty minutes and
#   then fails.
#
# THE FIX
#   Add Omarchy's signed repository and its Arch Linux ARM mirror, replace the
#   copied tree with the real packages, and run the pending migrations.
#   Everything is downloaded and verified before anything is replaced.
#   Your files stay, and the old tree is kept in /usr/share/omarchy.replica.
#
set -euo pipefail

KEY=40DFB630FF42BCFFB047046CF0134EE680CAC571   # pinned by omarchy-update-keyring
PKGS=(omarchy-keyring omarchy omarchy-settings)
export OMARCHY_PATH=/usr/share/omarchy
die() { echo "!! $*" >&2; exit 1; }

[ "$(uname -m)" = aarch64 ] || die "this is for the ARM image"
[ "$(id -u)" -ne 0 ] || die "run it as your user, without sudo"
[ "$(df --output=avail -k / | tail -1)" -gt 12000000 ] || die "12 GB of free disk are needed"

echo "==> 1/5 repositories"
if ! sudo pacman-key --list-keys "$KEY" >/dev/null 2>&1; then
  GNUPGHOME=$(mktemp -d); export GNUPGHOME
  gpg --batch --quiet --auto-key-locate clear,nodefault,wkd --locate-external-keys pkgs@omarchy.org >/dev/null
  gpg --batch --export "$KEY" > "$GNUPGHOME/omarchy.gpg"
  sudo pacman-key --add "$GNUPGHOME/omarchy.gpg"
  unset GNUPGHOME
fi
sudo pacman-key --lsign-key "$KEY" >/dev/null
if ! grep -q '^\[omarchy\]' /etc/pacman.conf; then
  sudo cp -n /etc/pacman.conf /etc/pacman.conf.before-21
  sudo cp -n /etc/pacman.d/mirrorlist /etc/pacman.d/mirrorlist.before-21
  # shellcheck disable=SC2016  # $arch and $repo are pacman's, not the shell's
  sudo sed -i -e '/^\[aur\]/,/^Include/d' \
    -e 's|^\[core\]|[omarchy]\nServer = https://pkgs.omarchy.org/stable/$arch\n\n[core]|' /etc/pacman.conf
  # shellcheck disable=SC2016
  echo 'Server = https://arm-stable-mirror.omarchy.org/$arch/$repo' | sudo tee /etc/pacman.d/mirrorlist >/dev/null
fi

# Once installed, Omarchy refuses upgrades made behind its back, and a second run
# only has to finish the account.
if ! pacman -Q omarchy >/dev/null 2>&1; then
  echo "==> 2/5 download"
  # --ask 4 accepts replacing a package that conflicts, as omarchy-channel-set does.
  sudo pacman -Syyuw --noconfirm --ask 4 "${PKGS[@]}"

  echo "==> 3/5 install"
  sudo find /usr/bin /usr/local/bin -maxdepth 1 -type l -lname '/usr/share/omarchy/*' -delete
  # Our overrides of commands the packages now provide, and the tools that
  # compiled or fetched what the repository now carries.
  sudo rm -f /usr/local/bin/omarchy-pkg-add /usr/local/bin/omarchy-update-restart /usr/local/bin/ttfx \
    /usr/local/bin/omarchy-arm-extras /usr/local/bin/omarchy-arm-hypr-local /usr/local/bin/omarchy-arm-hypr-check
  [ ! -d /usr/share/omarchy ] || sudo mv -T /usr/share/omarchy /usr/share/omarchy.replica
  # The files listed are the ones the image wrote by hand and the packages own.
  sudo pacman -Su --noconfirm --ask 4 \
    --overwrite '/etc/profile.d/omarchy.sh,/usr/lib/systemd/*,/usr/local/share/wayland-sessions/omarchy.desktop,/usr/share/uwsm/env.d/10-omarchy' \
    "${PKGS[@]}"
  hash -r
fi

echo "==> 4/5 your account"
# This hook pulled the copied tree, which is gone.
rm -f ~/.config/omarchy/hooks/post-update.d/10-arm-sync
[ -f ~/.local/share/keyrings/default ] || bash "$OMARCHY_PATH/install/user/default-keyring.sh"
# Without a GPU the animated screensaver keeps three cores busy while you are away.
omarchy-toggle screensaver-off on
OMARCHY_UPDATE_UNATTENDED=1 omarchy-migrate

echo "==> 5/5 checking what the system says now"
fail=0
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then echo "  ok  $what"; else echo "  !!  $what"; fail=1; fi; }
check "Omarchy comes from its package"        pacman -Qo "$OMARCHY_PATH/version"
check "no package has a missing dependency"   pacman -Dk
check "Visual Studio Code can be installed"   pacman -Sp visual-studio-code-bin
check "Zed can be installed"                  pacman -Sp zed
check "no migration is pending"               bash -c '! omarchy-migrate --pending'
[ "$fail" = 0 ] || die "the lines marked !! did not take; running this again is safe"
echo "Done. Reboot now."
rings=~/.local/share/keyrings
if ! grep -q '^\[keyring\]' "$rings/$(cat "$rings/default").keyring" 2>/dev/null; then
  echo
  echo "Your keyring has a password. Omarchy now opens the browser when you log in, so"
  echo "you will be asked for it at every start. To have none, as new installations do:"
  echo "  sudo pacman -S seahorse && seahorse"
  echo "then right-click the keyring, Change Password, and leave the new one empty."
fi
