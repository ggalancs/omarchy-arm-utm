# Omarchy en Apple Silicon, en una máquina virtual

*[In English](README.md)*

[Omarchy](https://omarchy.org) ya funciona en ARM de forma oficial, así que hoy tienes
opciones mejores que las que había cuando empezó este proyecto. Esta página te dice cuál
elegir.

## Empieza por Try Omarchy

**[Try Omarchy](https://github.com/omacom/try-omarchy) es la app oficial y la que
recomiendo.** Ejecuta el Omarchy completo en su propia máquina virtual, en cualquier Mac
con Apple Silicon y macOS 15 o posterior, incluidos los M3, M4 y M5. Descarga la app,
ábrela y pulsa Launch Omarchy. Trae su propio portapapeles, carpeta compartida, cámara,
Touch ID y gráficos.

## Si prefieres UTM

[`utm/build.sh`](utm/README.md) crea una máquina de UTM a partir de la ISO oficial de
Omarchy, sin modificarla, y añade lo que le falta dentro de UTM: portapapeles, una
carpeta compartida en la que se puede escribir, un escritorio que sigue el tamaño de la
ventana y el teclado del Mac.

```bash
brew install qemu
git clone https://github.com/ggalancs/omarchy-arm-utm.git
cd omarchy-arm-utm
utm/build.sh
```

Necesitas UTM 5. Tiene sentido si ya usas UTM para otras máquinas, si quieres varias de
Omarchy o el disco cifrado, o si tu macOS es anterior al 15.

## Si descargaste la imagen de Internet Archive

Esa imagen (`omarchy-arm-utm-v2.zip`) está obsoleta: ya no puede instalar la mayoría de
las aplicaciones. Puedes reparar la máquina que tienes sin perder tus ficheros.
Duplícala antes en UTM y ejecuta esto dentro de ella:

```bash
curl -fsSL https://raw.githubusercontent.com/ggalancs/omarchy-arm-utm/main/fixes/21-official-packages.sh | bash
```

Si tu imagen es anterior a septiembre de 2026, ejecuta también
[`fixes/19`](fixes/19-portapapeles.sh), para el portapapeles, y
[`fixes/20`](fixes/20-seguridad-y-servicios.sh), para el cortafuegos.

## El proyecto original, archivado

En agosto de 2026 Omarchy no tenía paquetes para ARM, así que este repositorio lo
reconstruía a mano: un script de 7.000 líneas que compilaba 18 paquetes y tardaba más de
una hora. **Ya no le hace falta a nadie.** Sigue en la rama
[`legacy`](https://github.com/ggalancs/omarchy-arm-utm/tree/legacy), entero y tal como
era, por transparencia y para quien quiera estudiarlo o reutilizarlo. Allí está también
[la historia de cómo se resolvió](https://github.com/ggalancs/omarchy-arm-utm/blob/legacy/ARTICULO.md).

## Por qué sigue aquí este repositorio

Nació para llevar Omarchy a los Mac que nadie más cubría. Ahora los cubre el propio
Omarchy, que es el mejor final posible. El repositorio se queda abierto y a la espera,
por si algún azar del destino lo vuelve a hacer necesario o útil.

## Licencia

[MIT](LICENSE). Omarchy es de sus autores; este proyecto no está afiliado con ellos.
