<p align="center">
  <img src="images/hero.svg" alt="winbuild: aplicaciones de Windows, compiladas en tu Mac. Sin máquina virtual, sin PC con Windows, con un solo comando." width="100%">
</p>

<p align="center">
  <a href="../README.md">English</a> · <a href="README.ko.md">한국어</a> · <a href="README.ja.md">日本語</a> · <a href="README.zh-CN.md">简体中文</a> · <b>Español</b>
</p>

## Instálalo con IA

Pega esto en tu agente de programación, en la carpeta de tu proyecto. Lo instala todo y compila tu aplicación.

```text
Instala winbuild siguiendo https://github.com/ezBuilder/winbuild/blob/main/docs/AGENT_INSTALL.md
Después compila el proyecto de esta carpeta para Windows (x64 y arm64) y dime dónde están los archivos.
Hazlo todo tú. Pregúntame solo por términos de licencia o contraseñas.
```

Normalmente solo tienes que decir si aceptas los términos de licencia de Microsoft. El agente hace el resto. En nuestra prueba, partiendo solo de Xcode, Homebrew, CMake, Ninja y Flutter, la aplicación de Flutter para x64 y arm64 estuvo lista en unos 10 minutos.

## winbuild

winbuild convierte un proyecto de Flutter, Rust, C++ o .NET en programas e instaladores de Windows, directamente en un Mac con Apple silicon. Usa el runtime de Microsoft C++ y el Windows SDK auténticos, compila con herramientas que se ejecutan de forma nativa en macOS y comprueba cada archivo antes de dar la compilación por buena.

- **Un solo comando.** `winbuild build <folder>` averigua qué tipo de proyecto es y lo compila.
- **x64, arm64 y x86.** Compila varias a la vez con `--arch x64,arm64`.
- **Sin fallos silenciosos.** Una DLL que falta, una arquitectura equivocada o un archivo truncado es un error, y tu salida anterior se queda donde está.
- **Pensado para scripts y agentes de programación.** `--json` imprime exactamente un objeto con los archivos, los errores con números de línea y el siguiente comando que hay que ejecutar.

<p align="center">
  <img src="images/build.svg" alt="Terminal: winbuild compila un programa de Rust para x64 y arm64, y ambos superan la comprobación." width="760">
</p>

## Instálalo a mano

Necesitas un Mac con Apple silicon, [Homebrew](https://brew.sh), [Rust](https://rustup.rs) y 10 GB de espacio libre. Las herramientas instaladas ocupan unos 3 GB.

```bash
git clone https://github.com/ezBuilder/winbuild.git ~/.local/share/winbuild
mkdir -p ~/.local/bin && ln -s ~/.local/share/winbuild/bin/winbuild ~/.local/bin/winbuild
brew install cmake ninja makensis
winbuild bootstrap
```

`bootstrap` se detiene y te muestra los términos de licencia de Microsoft antes de descargar nada. Si los aceptas, ejecuta `winbuild bootstrap --accept-license`. Descarga varios GB en `~/.winbuild`, no necesita `sudo` y puede volver a ejecutarse en cualquier momento para reparar la instalación. Después:

```bash
winbuild doctor
winbuild build path/to/your/app --arch x64,arm64
```

Si no se encuentra `winbuild`, añade `~/.local/bin` a tu `PATH`. Los proyectos de Flutter y .NET necesitan además su propio SDK (`brew install --cask flutter`, `brew install dotnet`).

**Inno Setup:** se ejecuta en Wine, que necesita Rosetta. Ejecuta `softwareupdate --install-rosetta` antes de `bootstrap`, o vuelve a ejecutar `bootstrap` después. Una vez hecho el paso de Flutter de abajo, todo lo demás funciona sin Rosetta.

**Flutter:** ejecuta `winbuild gen-snapshot path/to/your/app` una vez por cada versión de Flutter. Compila para macOS el compilador de Windows de Flutter, lo que requiere Xcode, y a partir de entonces las compilaciones de Flutter no usan Wine.

## Qué compila

| Proyecto | Arquitecturas | Necesita Wine |
|---|---|---|
| Flutter, con plugins y recursos nativos | x64, arm64 | No, después de `gen-snapshot` |
| Rust | x64, arm64, x86 | No |
| C y C++ con CMake | x64, arm64, x86 | No |
| .NET: consola, WinForms, WPF | x64, arm64, x86 | No |
| Instaladores NSIS | el propio instalador es x86 | No |
| Instaladores Inno Setup | según lo indicado en el script | Sí |

**No compatibles:** los proyectos de WinUI 3, MFC, C++/CLI, .NET Framework y C++ de Visual Studio necesitan Windows. Go, Tauri y Electron todavía no son compatibles. winbuild lo avisa de inmediato en lugar de fallar a mitad de camino.

## Funciona en un Windows real

<p align="center">
  <img src="images/windows-11.jpg" alt="Una aplicación de prueba de Flutter en Windows 11. El título indica que se superaron todas las comprobaciones de winbuild; debajo aparecen los resultados de sqlite3, shared_preferences, url_launcher, FFI, código asíncrono, excepciones, matemáticas y JSON." width="760">
</p>

Una aplicación de Flutter compilada en un Mac y ejecutándose en Windows 11 para ARM. El encabezado en coreano significa «comprobación de winbuild: todo superado». Windows todavía se identifica ante los programas como «Windows 10».

Resultados del 23 de diciembre de 2026 en Windows 11 Pro ARM64 (compilación 26300):

| Compilado en el Mac | arm64 | x64, emulado |
|---|---|---|
| Flutter con sqlite3, shared_preferences, url_launcher y FFI | Superado | Superado |
| C++20 con excepciones y recursos en idiomas distintos del inglés | Superado | Superado |
| Rust con hilos, rutas Unicode y panics | Superado | Superado |
| .NET WPF | Superado | Superado |
| Instaladores NSIS e Inno Setup: instalar, ejecutar, desinstalar | Superado | No probado |

winbuild todavía no se ha ejecutado en un PC con procesador Intel o AMD. Pruébalo en uno antes de publicar tu versión.

## Cómo funciona

<p align="center">
  <img src="images/pipeline.svg" alt="Un proyecto se compila con herramientas nativas del Mac, se comprueban la arquitectura, las DLL que faltan, el runtime, la integridad y la protección de memoria, y solo entonces se publica." width="100%">
</p>

Los programas usan la ABI de MSVC, no la de MinGW, así que funcionan con las mismas bibliotecas que los programas compilados en Visual Studio. De forma predeterminada no necesitan Visual C++ Redistributable. Las aplicaciones de Flutter pasan por los mismos pasos de `flutter assemble` de Flutter. [Arquitectura](ARCHITECTURE.md) explica las partes y las reglas en las que se basan.

## Para agentes de programación

winbuild es un comando con un archivo de skill breve, no un servidor. El agente solo mantiene en su contexto una descripción corta. Lee [SKILL.md](../skills/winbuild/SKILL.md) (6 KB) cuando una tarea lo requiere, ejecuta un comando y recibe un objeto JSON. Para la compilación de dos arquitecturas de arriba, ese objeto ocupa 1.2 KB, por largo que sea el registro de compilación.

<p align="center">
  <img src="images/agent.svg" alt="Resultado JSON de una compilación fallida con el código de salida, el código de error y el archivo, la línea y el mensaje del fallo." width="760">
</p>

Enlaza el skill en la carpeta donde tu agente busca los skills:

```bash
ln -s ~/.local/share/winbuild/skills/winbuild <skills-folder>/winbuild
```

El [esquema del resultado](../schema/winbuild.result.v1.json) y los códigos de salida son estables dentro de la versión 1. Si un entorno aislado (sandbox) bloquea un paso, el resultado indica qué comando hay que ejecutar fuera de él.

## Comandos

| Comando | Qué hace |
|---|---|
| `winbuild build [folder]` | Detectar, compilar, comprobar |
| `winbuild detect [folder]` | Mostrar qué se compilaría |
| `winbuild doctor` | Comprobar las herramientas de este Mac |
| `winbuild verify <folder>` | Comprobar archivos de Windows compilados en otro sitio |
| `winbuild sign <folder>` | Firmar con un .pfx, o con tu propio comando de firma en un HSM o en la nube |
| `winbuild gc --dry-run` | Mostrar qué se puede borrar para liberar espacio |
| `winbuild explain <CODE>` | Explicar un código de error |
| `winbuild help` | Todo lo demás |

**Tus propias recetas.** Pon un script en `~/.winbuild/recipes/my-app.sh` y se convertirá en `winbuild my-app`. Úsalo para compilaciones con varios pasos, como tres DLL y un instalador. Una receta se detiene en el primer comando que falla.

## Conviene saber

- **Superar la comprobación no es una prueba de ejecución.** Significa que el programa tiene lo que necesita para arrancar en un PC limpio. Ejecútalo en Windows antes de publicarlo.
- **Para firmar necesitas tu propio certificado.** winbuild todavía no firma el desinstalador que va dentro de un instalador.
- **Wine tiene fecha de caducidad.** Necesita Rosetta, y macOS 27 es la última versión que admite Rosetta para Wine. Solo Inno Setup depende de él, así que elige NSIS para los instaladores nuevos.
- **Los términos de Microsoft los aceptas tú.** winbuild no contiene ni redistribuye archivos de Microsoft. No hemos encontrado ninguna declaración pública sobre si los términos permiten su uso en un ordenador que no ejecuta Windows, así que léelos para tu caso.

## Contribuir

Los informes de errores y las pull requests son bienvenidos. [CONTRIBUTING.md](../CONTRIBUTING.md) explica cómo ejecutar las pruebas.

winbuild está disponible bajo la [licencia MIT](../LICENSE). Los [avisos de terceros](../THIRD_PARTY_NOTICES.md) enumeran las partes que tienen otras licencias. winbuild no está afiliado a Microsoft, Google ni Apple.
