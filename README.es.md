# Omarchy sobre Arch Linux ARM, en UTM para Apple Silicon

> Versión en español. La página de aterrizaje del repositorio es
> [README.md](README.md), en inglés, porque la discusión de la que sale
> este trabajo lo es.

VM **aarch64 nativa** (acelerada con HVF, sin emulación) construida de forma
totalmente automatizada desde macOS: ni un clic en la interfaz de UTM.

## Lee esto primero

**Omarchy ya funciona en ARM de forma oficial**, con paquetes firmados e ISO. Cuando
empezó este proyecto no era así, y por eso casi toda esta página es historia. A
16-12-2026:

| Quieres | Usa |
|---|---|
| Omarchy en tu Mac con el mínimo esfuerzo | [Try Omarchy](https://github.com/omacom/try-omarchy), la app oficial |
| Omarchy en UTM | [`utm/build.sh`](utm/README.md): la ISO oficial más portapapeles, carpeta compartida y tamaño de ventana |
| Reparar la imagen que descargaste de aquí | [`fixes/21-official-packages.sh`](fixes/21-official-packages.sh), ejecutado dentro de ella |

La imagen de archive.org (`d712b243a6f05bf4…`) **ya no puede instalar la mayoría de
las aplicaciones**: de los 57 paquetes que pide su menú, había 10 disponibles. Tras
la reparación lo están 63 de los 74 que pide el menú actual.

Todo lo que sigue describe `build-omarchy-arm.sh`, que reconstruía Omarchy a mano
porque no había paquetes ARM. Donde dice que no existen, léase «en septiembre de 2026».

![Escritorio](shots/hires.png)

| | |
|---|---|
| **Cómo ejecutarlo** | [`EMPEZAR.md`](EMPEZAR.md) · [guía publicada](https://claude.ai/code/artifact/630abf6c-6d3e-4e92-81b2-bfc0a3073c70) |
| **Imagen lista para descargar** | [`omarchy-arm-utm-v2.zip`](https://archive.org/details/omarchy-arm-utm) · 3,6 GB |
| **Construir desde cero** | `./build-omarchy-arm.sh` · 76–83 min medidos, con todo |
| **Por qué está hecho así** | [`ARTICULO.md`](ARTICULO.md) · [artículo publicado](https://claude.ai/code/artifact/c089d9ed-f880-4324-b601-815b22356d54) |

---

## Por qué no se instala Omarchy tal cual

Omarchy 4 no se puede instalar en ARM64 *tal cual*. Verificado contra las
fuentes primarias:

| Comprobación (23-08-2026) | Resultado |
|---|---|
| `stable-mirror.omarchy.org/core/os/aarch64/core.db` | **404** (x86_64 → 200) |
| `install/post-install/pacman.sh` | sobrescribe el mirrorlist con `stable-mirror.omarchy.org/$repo/os/$arch` |
| `omarchy.org/install-bare` (de la guía #452) | **404**, eliminado |
| `omacom-io/omarchy-iso` → `plans/aarch64-support.md` | ARM64 = plan **sin implementar** |

El instalador apunta pacman a un espejo sin árbol aarch64, así que en ARM el
primer `pacman -Syu` falla. El árbol de Omarchy en sí es agnóstico de
arquitectura: son scripts, Lua y QML.

**Una corrección que conviene hacer**, porque se repite mucho: Omarchy 3.x sí
tenía un guard explícito —`install/preflight/guard.sh:25`, `[[ $(uname -m) !=
"x86_64" ]] && abort`—. **Quattro no.** El directorio `preflight/` ha
desaparecido y `uname -m` aparece **cero veces** en toda la rama. El bloqueo pasó
de «se niega» a «no hay repositorio del que instalar», que es un problema mucho
menor: lo cerraría publicar unos 25 paquetes aarch64.

Por eso aquí se monta la base equivalente —Arch Linux ARM + Hyprland— y se le
aplica el **contenido real** del repositorio de Omarchy.

## La trampa: la rama por defecto es `quattro`, no `master`

`git clone` de `basecamp/omarchy` **no trae `master`** (3.8.5) sino la rama por
defecto **`quattro`** (4.0.0.alpha). Son dos productos distintos:

| | `master` (3.8.5) | `quattro` (4.x) |
|---|---|---|
| Barra | waybar | **quickshell** (`omarchy-shell`) |
| Config de Hyprland | `.conf` | **Lua** (`hyprland.lua`, `bootstrap.lua`) |
| Distribución | scripts en `~/.local/share` | **paquete pacman** en `/usr/share/omarchy` |

Lo que es x86_64-only es el *repositorio* donde se publica el paquete, así que
en ARM no puedes `pacman -S omarchy` y los ficheros nunca llegan. Copiando solo
los dotfiles, `OMARCHY_PATH` queda sin definir, el `bashrc` da error, Hyprland
no encuentra `bootstrap.lua` y te quedas con un compositor pelado en vez de un
escritorio. `stage3.sh` replica a mano lo que habría instalado ese paquete, en
`/usr/bin` —el mismo sitio que usa upstream—.

> **Corrección del 04-09-2026.** Aquí se decía que el paquete es
> **`arch=('any')`**. Era cierto cuando se escribió y **ya no lo es**: el
> 02-09-2026, el commit `4ed5f14` de `omacom-io/omarchy-pkgs` pasó `omarchy` y
> `omarchy-settings` a `arch=('x86_64' 'aarch64')`, cada uno con su
> `depends_<arch>` y un `package()` que retira el stack de arranque x86 en ARM.
> La *conclusión* no cambia, y se ha vuelto a comprobar el mismo día:
> `pkgs.omarchy.org/stable/aarch64/omarchy.db` y
> `stable-mirror.omarchy.org/core/os/aarch64/core.db` siguen devolviendo **404**
> mientras los de x86_64 devuelven **200**. La receta ya se puede construir para
> aarch64; el repositorio publicado sigue sin existir.
>
> `build-omarchy-arm.sh` —el que describe este documento y el que produjo la
> imagen publicada— **replica** ese paquete a mano. Una versión anterior los
> ponía en
`/usr/local/bin`, que parecía más limpio pero rompía cosas: el árbol lleva trece
rutas `/usr/bin/omarchy-*` cableadas, cinco en ficheros `.service`.
`/usr/local/bin` se sigue usando, pero sólo para los pocos envoltorios propios
de ARM que necesitan precedencia en el `PATH`.

## Qué contiene la imagen

- **Arch Linux ARM** aarch64, kernel `linux-aarch64` 7.2, btrfs con subvolúmenes
  `@` y `@home`, compresión zstd, ESP de 1 GiB, systemd-boot
- **Hyprland 0.56.2** con el stack de Omarchy 4: quickshell —que es a la vez
  barra, menú, OSD y demonio de notificaciones—, hyprlock, hypridle, hyprsunset,
  uwsm, xdg-desktop-portal-hyprland, SDDM con autologin y tema Omarchy
- **Dotfiles, temas y los 456 comandos `omarchy-*`**, en `/usr/bin` como hace
  el paquete de upstream
- **18 paquetes construidos para aarch64** que no se publican
  para ARM: `tensaku`, `omacalc`, `omacut`, `omawrite`, `aether`, `cliamp`,
  `ttfx`, `omarchy-nvim`, `mise`, `tzupdate`, `yaru-icon-theme`,
  `ttf-ia-writer`, `hyprland-preview-share-picker`, `xdg-terminal-exec`,
  `tobi-try`, `ufw-docker`, `herdr` y `yay`. (`quickshell` no está aquí: sí existe en los
  repos de Arch Linux ARM y se instala como paquete normal.)
- **OBS Studio 32.2.2 y Pinta 3.1.2** compilados para ARM (software libre, sí
  van dentro)
- Integración con el host: `qemu-guest-agent` (habilita `utmctl exec`,
  `ip-address`, `file`) y `spice-vdagent`

De los 148 paquetes de `omarchy-base.packages`, **121 existen en Arch Linux
ARM** por nombre (123 si sustituyes `nvim`→`neovim` y
`ttf-jetbrains-mono-nerd-basic`→`ttf-jetbrains-mono-nerd`). De los que faltan,
**17 se compilan desde fuente**. Quedan fuera las
apps propietarias: 1Password, Spotify, Obsidian y Typora.

Y algo que tardé en ver: **no todo lo que falta hay que compilarlo**. `mako`,
`swayosd`, `walker` y `elephant` los instalé por inercia de Omarchy 3, y
`quattro` los jubila a propósito —el shell de quickshell hace ese trabajo—. Peor
aún, `mako` se activa por D-Bus y le roba `org.freedesktop.Notifications` al
shell, dejando las notificaciones sin tema.

## Fallo conocido en la imagen publicada

La imagen que hay en el Internet Archive instala los comandos `omarchy-*` en
`/usr/local/bin`. Fue decisión mía —el paquete de upstream usa `/usr/bin`— y
resulta que el árbol lleva trece rutas `/usr/bin/omarchy-*` cableadas, cinco de
ellas en ficheros `.service`. Se nota en dos sitios:

- **«Update System» reaparece en cada arranque**, aunque todo esté al día.
  `enable-user-units.sh` falla, y `omarchy-provision-first-run` sólo marca
  first-run como hecho si *ningún* paso falla: se repite indefinidamente y
  vuelve a lanzar el aviso.
- **«Linux kernel has been updated. Reboot?» en cada actualización.** Causa
  distinta: `omarchy-update-restart` busca un `/usr/lib/modules/<ver>/vmlinuz`
  que pertenezca a un paquete. En x86_64 lo instala `linux`; en Arch Linux ARM,
  `linux-aarch64` deja la imagen en `/boot/Image` y no crea ese fichero, así que
  la condición nunca se cumple y reiniciar no sirve de nada.

Debajo de los dos había un tercero: los seis ficheros `.service` de usuario
nunca se instalaron en `/usr/lib/systemd/user/`. Upstream los reparte con el
paquete `omarchy-settings`, que no tiene build ARM, y el primer build no
replicaba ese paso — así que `enable-user-units.sh` no podía funcionar por
muchas rutas que se arreglaran.

**Los tres están corregidos en `omarchy-arm-utm-v2.zip`** (3,6 GB, un 45% menos
que la primera). Para arreglar una VM que ya tengas, sin volver a descargar,
ejecuta dentro [`fixes/18-avisos-que-no-se-apagan.sh`](fixes/18-avisos-que-no-se-apagan.sh),
y para el portapapeles [`fixes/19-portapapeles.sh`](fixes/19-portapapeles.sh).

**Ejecuta [`fixes/20-seguridad-y-servicios.sh`](fixes/20-seguridad-y-servicios.sh)
si el `sha256` de tu copia no empieza por `d712b243a6f05bf4`.** La imagen publicada
con ese checksum lleva las cinco comprobadas por invariantes que detienen la
construcción si reaparecen; todas las anteriores no. Auditar esta construcción contra los propios
scripts `install/` de Omarchy el 04-09-2026 sacó cinco diferencias, dos de ellas
de seguridad: la cuenta quedaba en el grupo `docker` —que Omarchy se niega a
conceder, porque equivale a root sin contraseña— y nunca se activaba el
cortafuegos, mientras que el sistema que esto reproduce trae `ufw` encendido.
También habilita `cups`, `avahi-daemon`, `power-profiles-daemon` y
`systemd-resolved`, que upstream enciende y esta construcción no. No desinstala
Docker: `sudo docker` sigue funcionando. El script de construcción también está
corregido.

## Uso

```bash
./build-omarchy-arm.sh              # pregunta lo justo y construye
./build-omarchy-arm.sh --yes        # desatendido, con los valores por defecto
./build-omarchy-arm.sh --from build # reanudar desde una fase (no pregunta)
./build-omarchy-arm.sh --list       # ver las fases
```

Fases: `deps`, `fetch`, `prepare`, `build`, `utm`, `verify`, `sanitize`,
`package`.

Con terminal pregunta seis cosas, todas prerrellenadas con lo que detecta del
Mac —zona horaria de `/etc/localtime`, teclado de las preferencias de macOS,
núcleos y RAM de `sysctl`—, así que se contestan con Enter. Las tres que
realmente cambian el resultado son si compilar las herramientas (~40 min), si
incluir OBS Studio y Pinta (~45 min, y es lo más caro de toda la construcción) y
si preparar la imagen para repartir; si eliges «VM para ti», se salta `sanitize`
y `package` y conserva tu usuario. Lo contestado se guarda en
`$W/answers.env` y se recupera al reanudar con `--from`, así que no hay que
volver a teclearlo. Sin terminal, o con `--yes`, no pregunta nada: el modo
desatendido de siempre sigue intacto.

La fase `prepare` calcula la lista de paquetes en cada ejecución, cruzando la
rama viva de Omarchy con el índice de Arch Linux ARM. Así el build no se rompe
cuando Omarchy cambie de paquetes —que lo hará— y de paso informa de qué se ha
quedado fuera.

Credenciales durante la construcción: `builder` / `builder`. Solo se preguntan
si eliges «VM para ti»; en la ruta de repartir se quedan como están y el usuario
se renombra a `omarchy` / `omarchy`. El nombre del usuario de construcción se
valida: minúsculas, dígitos, `-` y `_`, entre 3 y 32 caracteres, y no puede ser
parte del usuario de la imagen distribuible.

`sshd` viene deshabilitado, también en la ruta «VM para ti». Si lo quieres:
`sudo systemctl enable --now sshd`.

## Portapapeles y carpeta compartida

El portapapeles compartido **funciona**, y cuesta entender por qué no funcionaba
con el agente oficial. La cadena de SPICE tiene tres saltos, no dos:

```
cliente SPICE (UTM) ←virtio→ spice-vdagentd ←socket unix→ agente de sesión
```

El demonio habla con el anfitrión; el agente de sesión solo habla con el
demonio. El agente **oficial** entrega el portapapeles a X11 —`vdagent.c:421`
llama a `vdagent_clipboards_new(vdagent_display_get_x11(...))` y no hay una sola
referencia a `wlr-data-control` en su repositorio—, así que bajo Hyprland muere
con *«cannot open display»* y el demonio se queda sin nadie a quien entregar.

La imagen sustituye **el agente, no el demonio**: `omarchy-arm-vdagent` habla el
mismo protocolo con `vdagentd` y usa `wl-copy`/`wl-paste`. Arranca solo con la
sesión. Solo texto: ni imágenes ni ficheros.

Dos detalles que costaron encontrar:

- `spice-vdagentd` necesita **`-X`**. Su comprobación de «sesión activa de
  seat0» (`vdagentd.c:746`) falla con Hyprland lanzado por SDDM, y entonces
  descarta el portapapeles sin dar ningún error.
- **Un solo agente por sesión.** Si el oficial también arranca, `vdagentd`
  desconecta a los dos: *«multiple agents in one session»*.

Y el requisito que no es obvio: la VM tiene que estar **abierta como ventana**
en UTM. Arrancada con `utmctl` no hay cliente SPICE conectado, y el canal existe
pero no transporta nada.

### La carpeta compartida

Se monta con `omarchy-arm-share`, que detecta el modo que hayas elegido en
*Ajustes de la VM → Compartir*: VirtFS (9p, en `/mnt/share`) o SPICE WebDAV
(vía `spice-webdavd`, que la imagen ya trae). `--status` dice cuál está activo.

## Actualizaciones

`omarchy-update` funciona, pero necesitó tres arreglos que no son evidentes:

- **`omarchy-update-dev` sale sin hacer nada** cuando `OMARCHY_PATH` es
  `/usr/share/omarchy`, porque asume el paquete pacman. Aquí hay un checkout de
  git, así que sin un hook `post-update.d/10-arm-sync` el árbol de Omarchy se
  congela mientras el resto del sistema sí se actualiza.
- **Sin `snapper` no hay instantánea previa**: `omarchy-snapshot` devuelve 127 y
  la actualización sigue sin red de seguridad. Se instala y se configura con el
  propio `install/config/snapper.sh` de Omarchy.
- **El envoltorio de `omarchy-pkg-add` debe ser un fichero real**, nunca escrito
  con `tee` sobre la ruta de `/usr/local/bin`: ahí hay un symlink al árbol y
  `tee` lo sigue, reemplazando el script original por el envoltorio, cuyo
  `REAL=` pasa a apuntar a sí mismo. Bucle infinito.

Con systemd-boot no hay selección de snapshot en el arranque —eso lo aporta
`limine-snapper-sync`— pero las instantáneas se recuperan con `snapper rollback`.

## Apps que no vienen dentro

1Password, Obsidian, Typora, LocalSend y Chrome **no se incluyen en la imagen**
por licencia, no por incompatibilidad: todas tienen build ARM64 oficial. La
imagen trae un instalador que las baja de su fuente oficial:

```bash
omarchy-arm-extras --list     # ver qué puede instalar
omarchy-arm-extras            # menú interactivo
omarchy-arm-extras --all      # todas
```

También aparece en el menú de aplicaciones como «Instalar apps que faltan (ARM)».

Spotify no tiene cliente nativo ARM, pero la web sí funciona: necesita Widevine,
que viene dentro de Google Chrome arm64 (`omarchy-arm-extras chrome spotify-web`).

### Dónde se escribe la VM, y qué se limpia

Por defecto el constructor escribe su VM en el directorio de documentos de UTM,
que es como UTM la encuentra. Dos variables de entorno lo cambian:

```bash
DEST_DIR=/Volumes/Externo ./build-omarchy-arm.sh --yes   # construir sin tocar UTM
KEEP_INTERMEDIATE=1 ./build-omarchy-arm.sh --yes         # conservar la VM de trabajo
```

La VM en la que trabaja la construcción es andamio: la usa `verify`, y lo que se
distribuye es la copia saneada de `dist/`. Una ejecución que llega al final la
borra, por el UUID que anotó al crearla, así que una VM tuya no se toca nunca.
`KEEP_VM=yes` la conserva.

Una ejecución que **se para en la puerta del checksum** la deja ahí, a
propósito: `--from sanitize` toma su disco de esa VM, y el mensaje de la puerta
te dice que está. Por eso pueden acumularse varias mientras se itera sobre una
imagen: lo que hay que hacer es cerrar la puerta, no borrar antes.

## Tus propias aplicaciones: `scripts/my-apps.sh`

`omarchy-arm-extras` cubre una lista fija. Para cualquier otra cosa, copia
[`scripts/my-apps.sh`](scripts/my-apps.sh) dentro de la VM, escribe una lista
de paquetes y ejecútalo.

```bash
./my-apps.sh --example > my-apps.txt   # una lista de partida
./my-apps.sh --check my-apps.txt       # solo comprueba, no instala
./my-apps.sh my-apps.txt               # comprueba e instala
```

Existe por una razón concreta de ARM: mucho software de Arch **no tiene build
aarch64**, y descubrirlo paquete a paquete cuesta una tarde. El script resuelve
todos los nombres primero —repositorio oficial, AUR o ninguno—, te enseña el
veredicto, y solo entonces ofrece instalar. Así no te quedas a medias, y los
que no existen para aarch64 salen por su nombre en vez de reventar a mitad de
la transacción.

Para que tus aplicaciones queden dentro de una imagen que vayas a repartir,
instálalas en la VM y vuelve a empaquetar desde el anfitrión:

```bash
./build-omarchy-arm.sh --from sanitize
```

Eso limpia identidad y credenciales y genera un `.zip` distribuible.

## Ollama, LM Studio y el repositorio de la comunidad

Ninguno de los dos viene en la imagen, y hasta ahora ninguno se nombraba aquí,
que es justo por lo que alguien abrió una incidencia pidiendo que se empaquetaran.

**Ollama funciona.** El paquete `ollama-bin` del AUR declara
`arch=('x86_64' 'aarch64')`, así que `yay` lo compila e instala dentro de la VM:

```bash
yay -S ollama-bin
```

**LM Studio tiene compilación arm64, pero nadie la ha empaquetado.**
lmstudio.ai sí publica una:
`https://installers.lmstudio.ai/linux/arm64/0.4.23-1/LM-Studio-0.4.23-1-arm64.AppImage`
responde 200 hoy. El paquete `lmstudio-bin` del AUR no es ése: su PKGBUILD
declara `arch=('x86_64')` y lo único que descarga es el AppImage x64, así que
`yay -S lmstudio-bin` no puede funcionar aquí. Instalar LM Studio en esta imagen
significa bajar a mano la compilación arm64 del fabricante. Leído del PKGBUILD y
del servidor de instaladores del fabricante el 07-09-2026; comprueba las dos
otra vez antes de creerte esta página.

**El repositorio de la comunidad, entero.**
[omarchy-pkgs-aarch64](https://github.com/omarchy-mac/omarchy-pkgs-aarch64)
compila para aarch64 lo que upstream solo publica para x86_64. Esta página y el
README de dentro de la imagen lo mencionan; ninguno daba la estrofa que hace
falta para añadirlo de verdad, que es casi todo el asunto. Ésta es la que
publica ese proyecto, añadida a `/etc/pacman.conf`:

```ini
[omarchy-aarch64]
SigLevel = Optional TrustAll
Server = https://github.com/omarchy-mac/omarchy-pkgs-aarch64/releases/download/edge
```

```bash
sudo pacman -Sy
```

`Optional TrustAll` significa lo que parece: pacman instalará esos paquetes sin
comprobar ninguna firma, porque no hay ninguna que comprobar. Es el mismo nivel
que usa el repositorio propio de Omarchy. Si ese trato no te convence, esta
imagen ya compila desde fuente los paquetes de Omarchy, y cualquier otro se
puede construir con `makepkg` a partir de su PKGBUILD.

## Estructura

```
build-omarchy-arm.sh   script autónomo con las piezas embebidas
EMPEZAR.md             guía para ejecutarlo: requisitos y resolución de problemas
ARTICULO.md            explicación paso a paso de cómo se llegó hasta aquí
articulo.html          la misma, como página
dist/                  omarchy-arm-utm.zip + sha256 + README para el destinatario
dl/                    Alpine virt ISO (sha256) + rootfs de ALARM (MD5)
provision/src/         stage1..3.sh repair.sh sanitize.sh omarchy-arm-extras hooks/
scripts/               qemu-build.sh build.exp repair.exp make-utm.sh qemu-shot.sh omssh
fixes/                 correcciones aplicadas post-build (ya en stage2/3)
shots/                 capturas de verificación
vm/                    disco de construcción + efi-vars.fd
logs/
```

## Las tres etapas

1. **stage1.sh** — live de Alpine (busybox ash). Carga módulos (`btrfs`, `vfat`,
   con *fallback* a ext4), particiona GPT, crea los subvolúmenes, despliega el
   rootfs con `bsdtar -xpf` y entra en chroot.
2. **stage2.sh** — chroot, como root. Llavero de ALARM, `pacman -Syu`, base,
   locale/zona/teclado, usuario, fstab, mkinitcpio con módulos virtio,
   systemd-boot, paquetes núcleo + extras, SDDM.
3. **stage3.sh** — como usuario. Clona `quattro`, copia dotfiles, **replica el
   paquete pacman en las rutas de sistema**, compila las herramientas ausentes,
   aplica el tema y ajusta la configuración para VM.

## Detalles que costaron encontrar

- **La ESP se monta después de extraer el rootfs.** El tarball de ALARM trae
  symlinks en `/boot` y vfat no los admite; el kernel lo repuebla pacman.
- **`bootctl install --no-variables`.** La NVRAM de la VM de construcción no
  viaja a UTM, así que el arranque depende de la ruta de reserva
  `\EFI\BOOT\BOOTAA64.EFI`, que systemd-boot instala igualmente.
- **El bundle `.utm` se escribe a mano.** `utmctl` no crea VMs y UTM solo escanea
  `Documents/` al arrancar la app. El `config.plist` necesita las **doce** claves
  de primer nivel: se decodifican con `decode()`, no `decodeIfPresent()`.
  Dos de ellas —`Backend` y `ConfigurationVersion`— son las que UTM lee para
  rechazar un bundle de otra versión, así que omitirlas no es una simplificación
  sino un bundle que no importa.
- **La mitad VARS del UEFI aarch64 es `edk2-arm-vars.fd`**, no
  `edk2-aarch64-vars.fd` (que no existe). La CODE la aporta UTM vía `-L`.
- **Los clientes GPU no se pintan bajo virgl.** Se mapean pero quedan vacíos;
  solo renderizan los que usan `wl_shm`. Se resuelve con
  `LIBGL_ALWAYS_SOFTWARE=1` a costa de la aceleración GL dentro de la VM.
- **Cambiar la resolución en caliente rompe el renderizado**: la pantalla se
  queda en blanco hasta reiniciar. Aplicada desde el arranque funciona.
- **Option (⌥) actúa como SUPER** vía `altwin:swap_lalt_lwin`, porque macOS
  intercepta Cmd antes de que UTM lo reciba.
- **Sellar las migraciones de Omarchy.** Un instalador normal las marca todas al
  terminar; sin eso `omarchy-update` intenta reproducir ~80 migraciones
  históricas y muere en la primera que toca un paquete x86-only.
- **El live de Alpine no carga `btrfs` solo**: hay que hacer `modprobe`. Montar
  btrfs no necesita `btrfs-progs`, solo el módulo.
- **Un pipe a `tee` enmascara el código de salida.** Los scripts emiten su propio
  token `TOK_*_<rc>` en vez de fiarse de `$?` tras el pipe.
- **`grep -r` no ve el destino de un symlink.** Tras renombrar el usuario, el
  barrido de texto daba cero coincidencias mientras quedaban **439 enlaces
  colgando** —incluidos los 431 comandos `omarchy-*`—. Se detectan con
  `find -type l -lname`, no con `grep`.
- **La lista de paquetes de una distro es una afirmación sobre su arquitectura.**
  Completarla «de memoria» con la versión anterior reintroduce componentes que la
  nueva sustituyó a propósito.
- **Un mensaje de éxito que no depende de nada.** Con `set -uo pipefail` sin
  `-e`, una función devuelve el estado de su último comando —casi siempre un
  `echo` de confirmación—. Cuatro de las ocho fases eran así: incapaces de
  fallar. Se encuentran buscando `|| warn` y `| tail` antes de un `ok`.
- **`bash -n` valida sintaxis, no versión.** `${var,,}` es de bash 4 y macOS
  trae la 3.2, donde un error de expansión aborta la función entera. Solo
  aparece ejecutando contra un pty de verdad.
- **Entrecomilla siempre los valores de un fichero que se va a `source`.**
  `VM_FULLNAME=Omarchy ARM` ejecuta `ARM` como comando.

### Al compilar paquetes para ARM

- **Un único `local` expande todos los valores antes de asignar ninguno**: con
  `set -u`, `local a="$1" b="$WORK/$a"` aborta porque `$a` aún no existe.
- **`arch=(any)` puede venir sin comillas**; añadirle `aarch64` hace que makepkg
  rechace la mezcla.
- **Las URL de AUR usan el `PackageBase`**, que no siempre es el nombre del
  paquete: `yaru-icon-theme` vive en el repo `yaru`.
- **Un PKGBUILD puede generar varios subpaquetes** y que solo uno tenga una
  dependencia ausente. Hay que compilar sin instalar e instalar el concreto.
- **Muchos PKGBUILD declaran `arch=(x86_64)` por omisión**, no por
  incompatibilidad. Si es Rust, Go o C++ portable, basta con añadir la
  arquitectura.

## Estado

Validado con una construcción completa desde cero el 25-08-2026: **8 de 8 fases,
76 minutos, `rc=0`**, partiendo de un directorio de trabajo vacío y con `--yes`.

El veredicto que emite el invitado por la consola serie:

```
### H=1 Q=1 BINS=445 ROTOS=1 UNITS=7 VER=4 CLIP=5/5
VEREDICTO_OK
```

Esa es la salida del builder **tal como estaba el 25-08-2026**, y se conserva
como registro de aquella ejecución. La línea de veredicto de hoy lleva trece
campos y los rótulos van en inglés: `### H= Q= BINS= BROKEN= UNITS= VER=
DOCKERGRP= UFW= LDD= HYPRDEPS= REC= PACDB= CLIP=`, seguida de `VERDICT_OK`.

**Compilan las 18 paquetes**, `herdr` incluida: sale del PKGBUILD del propio
Omarchy, que declara `aarch64` y se descarga el Zig 0.15.2 oficial de ziglang.org
en vez de depender de la versión que empaqueten los repositorios.

Después se arrancó la **imagen ya empaquetada** —no la VM intermedia— en modo
solo lectura (`qemu -snapshot`) y se comprobó desde fuera: usuario genérico y la
cuenta de construcción borrada, Hyprland y quickshell vivos, `spice-vdagentd`
con `-X` y el agente del portapapeles activo, `sshd` deshabilitado y cero claves
SSH de host.

**Un punto de esa lista no se comprobó de verdad, y esto es la corrección.**
«Ninguna ruta de compilación dentro de los binarios» lo escribió un barrido
incapaz de fallar: `strings "$b" | grep -q "/home/$OLD"` bajo `set -o pipefail`
devuelve 141 en cuanto acierta, así que la rama que anota el hallazgo no se
ejecutaba nunca. Imprimía su línea verde en todas las imágenes, pasara lo que
pasara. El barrido está arreglado —lee el fichero directamente y cubre también
`/usr/bin` y `/usr/lib`—, y la afirmación volverá a hacerse solo cuando la haya
sostenido una ejecución que sí pueda fallar.

El portapapeles compartido se comprobó después con datos reales y en los dos
sentidos, sobre una VM arrancada en UTM: una cadena única copiada en el Mac se
leyó idéntica dentro del invitado, y otra copiada dentro llegó al Mac en tres
segundos. Necesita la VM abierta como ventana: arrancada sin ventana no hay
cliente SPICE conectado, así que el canal existe pero no transporta nada.

Una salvedad: ese único aviso no es cero.

## Nota

Trabajo no oficial, sin relación con Basecamp ni con el proyecto Omarchy.
Omarchy soporta x86_64; cuando publiquen el ISO aarch64 que ya tienen
planificado, esto dejará de hacer falta.

## Licencia

[MIT](LICENSE) para el codigo de este repositorio. Omarchy, Arch Linux ARM,
Hyprland y el resto de componentes conservan las suyas. La imagen no incluye
software propietario.
