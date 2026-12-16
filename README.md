# Omarchy on Apple Silicon, in a virtual machine

*[En español](README.es.md)*

[Omarchy](https://omarchy.org) runs on ARM officially now, so you have better options
than the ones this project started with. This page tells you which one to take.

## Start with Try Omarchy

**[Try Omarchy](https://github.com/omacom/try-omarchy) is the official app, and the one
I recommend.** It runs the complete Omarchy in its own virtual machine on any Apple
Silicon Mac with macOS 15 or newer, M3, M4 and M5 included. Download the app, open it
and press Launch Omarchy. It brings clipboard, shared folder, camera, Touch ID and
graphics of its own.

## If you would rather use UTM

[`utm/build.sh`](utm/README.md) makes a UTM machine from the official Omarchy ISO,
unmodified, and adds what the ISO lacks inside UTM: clipboard, a shared folder you can
write to, a desktop that follows the window, and the Mac keyboard.

```bash
brew install qemu
git clone https://github.com/ggalancs/omarchy-arm-utm.git
cd omarchy-arm-utm
utm/build.sh
```

You need UTM 5. It makes sense if you already keep your machines in UTM, want several
Omarchy machines or an encrypted disk, or have a macOS older than 15.

## If you downloaded the image from the Internet Archive

That image (`omarchy-arm-utm-v2.zip`) is obsolete: most applications no longer install
on it. You can repair the machine you have without losing your files. Duplicate it in
UTM first, then run this inside it:

```bash
curl -fsSL https://raw.githubusercontent.com/ggalancs/omarchy-arm-utm/main/fixes/21-official-packages.sh | bash
```

If your image is older than September 2026, run
[`fixes/19`](fixes/19-portapapeles.sh) for the clipboard and
[`fixes/20`](fixes/20-seguridad-y-servicios.sh) for the firewall as well.

## The original project, archived

In August 2026 Omarchy had no ARM packages, so this repository rebuilt it by hand: a
7,000-line script that compiled 18 packages and took over an hour. **Nobody needs it any
more.** It stays in the [`legacy`](https://github.com/ggalancs/omarchy-arm-utm/tree/legacy)
branch, whole and as it was, for transparency and for whoever wants to study or reuse it.
[The story of how it was worked out](https://github.com/ggalancs/omarchy-arm-utm/blob/legacy/ARTICULO.md)
is there too, in Spanish.

## Why this repository is still here

It was born to run Omarchy on the Macs nothing else covered. Omarchy covers them now,
which is the best way this could have ended. The repository stays open and waiting, in
case some twist of fate makes it necessary or useful again.

## Licence

[MIT](LICENSE). Omarchy belongs to its authors; this project is not affiliated with them.
