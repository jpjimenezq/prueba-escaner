# Escáner de casa + recorrido (prototipo)

Dos piezas:

| Carpeta | Qué es | Dónde corre |
|---|---|---|
| `ios/` | App nativa: escanea con LiDAR (RoomPlan), une habitaciones en una casa, y permite caminar dentro (joystick + mirar arrastrando, con colisiones) | iPhone Pro (LiDAR), iOS 17+ |
| `web/index.html` | Visor de recorrido en el navegador. Trae una casa demo y carga `.glb` / `.usdz` | Cualquier navegador |

## Probar el visor web (ya, sin Mac)
Abre `web/index.html` con un servidor local, por ejemplo:
```
cd web
python -m http.server 8080
```
y entra a `http://localhost:8080`. WASD/flechas = caminar, arrastrar = mirar. En el celular aparece un joystick.

## Compilar la app iOS (requiere Mac con Xcode 15+)
RoomPlan solo funciona en un iPhone físico con LiDAR (no en simulador) y no se puede compilar desde Windows.
```
brew install xcodegen
cd ios
xcodegen        # genera Escaner.xcodeproj
open Escaner.xcodeproj
```
Elige tu iPhone, configura tu Team en *Signing* y ejecuta.

Uso: pestaña **Escanear** → «Escanear habitación», camina despacio → «Terminar habitación» → repite por cada cuarto → «Guardar casa». Luego pestaña **Recorrer**.

## Modo 360° tipo Street View (pestaña 360°)
Te paras en un punto, sostienes el iPhone en vertical y apuntas a ~25 bolitas blancas que se ponen verdes al capturarse (auto-captura con ARKit). `PanoBuilder` proyecta cada dirección de la esfera en la foto que mejor la ve y genera una imagen equirectangular 4096×2048. Cada punto guarda su posición en el mundo de ARKit; en «Ver» arrastras para mirar y tocas las bolitas blancas del piso para saltar a otro punto. Mantén la app abierta entre puntos (la sesión de AR define las posiciones).

## Captura "literal" dentro de la app (pestaña Capturar)
ARKit arma la malla con el LiDAR mientras guarda fotos clave de la cámara (cada ~0.2 m o ~10°). Al terminar, `Baker.swift` elige para cada triángulo la mejor foto y copia sus colores a un atlas de textura (parche de hasta 8×8 texels por triángulo), y guarda `Real_0.usdz`. La pestaña Recorrer lo abre sin iluminación (se ve como la foto). Todo en el iPhone, sin exportar nada.
Límites: la calidad depende de la malla del LiDAR (alcance ~5 m, huecos en vidrio/espejos/superficies oscuras); no hay corrección de exposición entre fotos ni oclusión, así que puede haber parches de color o "fantasmas" en esquinas. Calidad menor que un splat gaussiano.

## Recorrido fotorrealista (`web/splat.html`)
Abre capturas de Gaussian Splatting (`.ply`, `.splat`, `.spz`, `.ksplat`) hechas con una app de captura (Scaniverse, Polycam, Luma…) y las recorre con joystick/WASD, con deslizador de cámara (cerca ↔ lejos) y velocidad. `web/sample/room.splat` es una habitación sintética de prueba (`splat.html?src=sample/room.splat`).
Para usarlo en el celular: en GitHub › Settings › Pages › Deploy from branch `main` / root, y abre `https://<usuario>.github.io/<repo>/web/splat.html`.

## Probar en el iPhone SIN Mac (GitHub Actions + Sideloadly)
1. Crea un repositorio **privado** en GitHub y sube esta carpeta (incluye `.github/workflows/build-ios.yml`).
2. En GitHub: pestaña **Actions** → «Build iOS» → cuando termine (~5-10 min), descarga el artefacto `Escaner-ipa` y descomprímelo para obtener `Escaner.ipa`.
3. En Windows instala **Sideloadly** (sideloadly.io) e iTunes/Apple Devices. Conecta el iPhone por cable, arrastra el `.ipa`, entra con tu Apple ID gratis y pulsa Start.
4. En el iPhone: Ajustes › General › VPN y gestión de dispositivos › confía en tu Apple ID. En Ajustes › Privacidad › Modo desarrollador, actívalo.
5. La app firmada con Apple ID gratis caduca a los 7 días (se vuelve a instalar igual).

Si la compilación falla en Actions, copia el error del log y lo corrijo (el código aún no se ha compilado en una Mac).

## Límites del prototipo
- RoomPlan genera un modelo **paramétrico** (paredes, puertas, ventanas, muebles como cajas), no una malla con texturas fotorrealistas. Para eso haría falta ObjectCapture / Gaussian Splatting / mallas ARKit.
- La unión de habitaciones depende de que la sesión de AR no se pierda entre cuartos; escanea con cuartos contiguos y sin apagar la app.
- El visor web usa `USDZLoader` de three.js, que es limitado; si un USDZ no carga, conviértelo a `.glb` (Blender, o Reality Converter).
- Colisiones: rayos horizontales simples, sin escaleras ni gravedad.
- No hay persistencia de varias casas, ni compartir, ni exportar desde la app (el archivo queda en Documents/Casa.usdz, visible en la app Archivos si activas `UIFileSharingEnabled`).
