#!/bin/bash
# The UTM layer: what layer.sh turns on exists, what the units start exists, and
# the parts that follow the resolution follow it.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
R=utm/rootfs; fail=0
check() { local what=$1; shift; if "$@"; then echo "  ok   $what"; else echo "  bad  $what"; fail=1; fi; }
tmp=$(mktemp -d); trap 'rm -r "$tmp"' EXIT

# A unit we ship that layer.sh never enables and the guide never offers would be
# dead weight; the reverse is a failed build.
shipped=$(find $R/etc/systemd -name '*.service' -exec basename {} \; | sort)
enabled=$({ grep -oE 'omarchy-[a-z-]+\.service' utm/layer.sh; sed -n 's/^systemctl --user enable --now //p' utm/README.md; } | sort -u)
check "every unit shipped is enabled by layer.sh or offered in the guide" [ "$shipped" = "$enabled" ]

while read -r program; do
  check "$program is shipped and executable" [ -x "$R$program" ]
done < <(grep -rhoE '^ExecStart=/usr/local/bin/[a-z-]+' $R | cut -d= -f2)

# usr/local/ in the layer once matched an ignore rule meant for /local/, and a
# clone came without its two programs. Exit 1 is "none ignored"; 128 is "no idea".
find utm | git check-ignore -q --stdin; ignored=$?
check "git ignores nothing in the layer" [ "$ignored" = 1 ]

check "the install answers are valid JSON and leave the owner to the first boot" \
  python3 -I -c 'import json,sys; sys.exit(json.load(open("utm/user_configuration.json"))["omarchy_install"]["defer_provisioning"] is not True)'

# autosize: a burst of events ends in one resize, made after the burst.
mkdir "$tmp/bin"
printf '#!/bin/bash\nfor i in 1 2 3 4 5; do echo event; sleep 0.1; done; sleep 2; echo late\n' > "$tmp/bin/udevadm"
printf '#!/bin/bash\necho "$*" >> "%s/calls"\n' "$tmp" > "$tmp/bin/hyprctl"
chmod +x "$tmp/bin/udevadm" "$tmp/bin/hyprctl"
PATH="$tmp/bin:$PATH" bash $R/usr/local/bin/omarchy-utm-autosize
check "two bursts of window changes make two resizes" [ "$(grep -c 'eval dofile("/usr/share/omarchy-utm/hyprland.lua")' "$tmp/calls")" = 2 ]

# The agent announces a resolution once, again when it changes, and never a guess
# when Hyprland does not answer. vdagentd drops an agent whose message is not 20 bytes.
check "the agent announces every change of resolution, once" python3 -B - <<'PY'
import importlib.machinery, importlib.util
loader = importlib.machinery.SourceFileLoader("agent", "utm/rootfs/usr/local/bin/omarchy-arm-vdagent")
agent = importlib.util.module_from_spec(importlib.util.spec_from_loader("agent", loader)); loader.exec_module(agent)
ag, sent = agent.Agent(None), []
ag.send = lambda kind, width, height, data: sent.append((kind, width, height, len(data)))
for size in ((1920, 1200), (1920, 1200), (2560, 1440), None, (1280, 800)):
    agent.resolution = lambda: size
    agent.announce(ag)
raise SystemExit(sent != [(0, *size, 20) for size in ((1920, 1200), (2560, 1440), (1280, 800))])
PY

# build.sh fills these in, and plutil would add a misspelt one instead of failing.
check "every value build.sh sets is in the template" python3 -I - <<'PY'
import plistlib, re
template, keys = plistlib.load(open("utm/config.plist", "rb")), re.findall(r"^put (\S+)", open("utm/build.sh").read(), re.M)
for key in keys:
    node = template
    for part in key.split("."): node = node[int(part) if part.isdigit() else part]
raise SystemExit(len(keys) < 5)
PY

# hyprland.lua: the first mode listed, at 60 Hz, doubled only on a Retina-sized window.
lua=$(command -v lua || command -v luajit || command -v lua5.4 || true)
[ -n "$lua" ] || { echo "  bad  lua is missing: brew install lua"; exit 1; }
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
