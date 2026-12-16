# Omarchy in UTM, from the official ISO

`utm/build.sh` makes a UTM machine out of Omarchy's own ARM ISO, unmodified, and
adds what Omarchy lacks inside UTM. Nothing is compiled and nothing is copied
from Omarchy's tree: the system updates itself like any other Omarchy.

```bash
brew install qemu
utm/build.sh
```

You need an Apple Silicon Mac, **UTM 5** and 20 GB of free disk. The ISO is a
6 GB download; with it on disk, a build took 38 to 48 seconds on an M3 Max.

The machine gets half of the Mac's memory, 8 GB at most. You can change it later in UTM.

On its first boot the machine asks for your language, keyboard, time zone and
account. The password you choose also unlocks the disk, at every start. To stop
being asked, turn on Passwordless Login in Omarchy's menu, under Setup, Security.

Build your own; do not hand a finished machine to other people. The disk's master
key is made during the build, so every copy of one machine shares it, whatever
password each owner chooses.

## What the layer adds

| | Official ISO in UTM | With the layer |
|---|---|---|
| Clipboard | does not work | both ways, text only |
| Shared folder | mounted by hand, read only | mounts by itself in `/mnt/share`, read and write |
| Window size | fixed | the desktop and the pointer follow the window |
| Super key | Cmd, which macOS partly keeps | the left Option key |
| Animated screensaver | on | off: without a GPU it kept three cores busy |

The first three rows of the middle column are
[Starry Hope's measurements](https://www.starryhope.com/linux/omarchy-mac-vm-compare/)
of November 2026. `layer.sh` is the whole of it, and it also runs inside a
machine you installed yourself: `sudo bash utm/layer.sh $USER`.

## Graphics, or suspend: UTM gives you one

The machine uses the Mac's GPU. On an M3 Max, glmark2 scored 1045 with it and 177
without. UTM cannot suspend such a machine. If you would rather suspend, change
the display card to `virtio-gpu-pci` in the machine's settings; some programs,
Zed among them, then warn that there is no GPU.

With UTM's default renderer, Alacritty shows no text and kitty and Ghostty do not
start. Omarchy's own terminal, foot, is fine. Alacritty and kitty work after you
choose *Apple Core OpenGL* as the renderer in UTM's own settings.

## If something looks wrong

- **Black bars in full screen.** UTM does not tell a machine its size when it
  opens it directly in full screen. Leave full screen and enter it again
  (Ctrl+Cmd+F, twice). UTM remembers the size from then on.
- **A file from the Mac will not save.** You can read it, and create, rename and
  delete files in the shared folder, but not change in place a file the Mac
  created. Save it under another name.
- **Pale colours in UTM's thumbnails.** Only the thumbnail is wrong.

## Applications people asked about

```bash
sudo pacman -S thunderbird protonmail-bridge   # Flathub has no ARM Thunderbird
yay -S tabby-electron-bin                      # the command is tabby-electron
```

All 63 ARM packages that the Install menu offered on 2026-12-16 were installed
one by one in one of these machines. Wine, Epic Games, Heroic and Edge have no
ARM package.
