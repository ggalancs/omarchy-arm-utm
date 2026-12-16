#!/bin/bash
# The UTM layer: what layer.sh turns on exists, what the units start exists, and
# the two scripts that decide the resolution decide it right.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
R=utm/rootfs; fail=0
check() { local what=$1; shift; if "$@"; then echo "  ok   $what"; else echo "  bad  $what"; fail=1; fi; }
tmp=$(mktemp -d); trap 'rm -r "$tmp"' EXIT

# Units we ship and layer.sh never enables would be dead weight; the reverse is a failed build.
shipped=$(find $R/etc/systemd -name '*.service' -exec basename {} \; | sort)
enabled=$(grep -oE 'omarchy-[a-z-]+\.service' utm/layer.sh | sort -u)
check "layer.sh enables exactly the units it ships" [ "$shipped" = "$enabled" ]

while read -r program; do
  check "$program is shipped and executable" [ -x "$R$program" ]
done < <(grep -rhoE '^ExecStart=/usr/local/bin/[a-z-]+' $R | cut -d= -f2)

# usr/local/ in the layer once matched an ignore rule meant for /local/, and a
# clone came without its two programs. Exit 1 is "none ignored"; 128 is "no idea".
find utm | git check-ignore -q --stdin; ignored=$?
check "git ignores nothing in the layer" [ "$ignored" = 1 ]

# The clipboard agent is a symlink to its one source: the archive must carry the file.
tar -czhf "$tmp/payload.tgz" -C utm layer.sh rootfs && mkdir "$tmp/out" && tar -xzf "$tmp/payload.tgz" -C "$tmp/out"
check "the payload carries the agent itself, not a link" cmp -s "$tmp/out/rootfs/usr/local/bin/omarchy-arm-vdagent" provision/src/omarchy-arm-vdagent
check "the agent in the payload is a regular file" [ ! -L "$tmp/out/rootfs/usr/local/bin/omarchy-arm-vdagent" ]

check "the install answers are valid JSON and leave the owner to the first boot" \
  python3 -I -c 'import json,sys; sys.exit(json.load(open("utm/user_configuration.json"))["omarchy_install"]["defer_provisioning"] is not True)'

# autosize: a burst of events ends in one resize, made after the burst.
mkdir "$tmp/bin"
printf '#!/bin/bash\nfor i in 1 2 3 4 5; do echo event; sleep 0.1; done; sleep 2; echo late\n' > "$tmp/bin/udevadm"
printf '#!/bin/bash\necho "$*" >> "%s/calls"\n' "$tmp" > "$tmp/bin/hyprctl"
chmod +x "$tmp/bin/udevadm" "$tmp/bin/hyprctl"
PATH="$tmp/bin:$PATH" bash $R/usr/local/bin/omarchy-utm-autosize
check "two bursts of window changes make two resizes" [ "$(grep -c 'eval dofile("/usr/share/omarchy-utm/hyprland.lua")' "$tmp/calls")" = 2 ]

# hyprland.lua: the first mode listed, at 60 Hz, doubled only on a Retina-sized window.
lua=$(command -v lua || command -v luajit || command -v lua5.4 || true)
[ -n "$lua" ] || { echo "  SKIP the resolution rule: no lua on this machine"; exit $((fail ? 1 : 77)); }
mode_for() {
  "$lua" - "$1" <<'LUA'
local offered = arg[1]
hl = { monitor = function(m) print(m.mode .. " x" .. m.scale) end }
io.open = function(path)
  if offered == "" or not path:find("card0", 1, true) then return nil end
  return { read = function() return offered end, close = function() end }
end
dofile("utm/rootfs/usr/share/omarchy-utm/hyprland.lua")
LUA
}
check "a 1440p window gets its own size"    [ "$(mode_for 2560x1440)" = "2560x1440@60 x1" ]
check "a Retina window is drawn at scale 2" [ "$(mode_for 3456x2234)" = "3456x2234@60 x2" ]
check "no UTM display, no rule"             [ -z "$(mode_for '')" ]
exit $fail
