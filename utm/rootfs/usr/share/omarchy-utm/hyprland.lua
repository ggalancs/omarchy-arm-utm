-- UTM offers the size of its window as the first display mode, but Hyprland only
-- knows the modes it read when it started, so name the mode instead of "preferred".
-- Loaded through ~/.local/state/omarchy/toggles/hypr/utm.lua, after your own
-- configuration: delete that file to choose a fixed resolution in monitors.lua.
for card = 0, 1 do
  local modes = io.open("/sys/class/drm/card" .. card .. "-Virtual-1/modes")
  local mode = modes and modes:read("l")
  if modes then modes:close() end
  if mode then
    -- Wider than 3000 pixels means UTM's Retina mode, where scale 1 is tiny.
    local scale = tonumber(mode:match("^%d+")) > 3000 and 2 or 1
    hl.monitor({ output = "Virtual-1", mode = mode .. "@60", position = "auto", scale = scale })
  end
end
