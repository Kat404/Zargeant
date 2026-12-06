# Sandbox fail-closed — que la política aplicada sea la política declarada

**Feature**: `sandbox-landlock-fail-closed`
**Mode**: ODD + Strict TDD (RED→GREEN)
**Source-of-truth priority**: code > este doc. Si el código y el doc discrepan, el código gana y el doc se actualiza.
**Branch**: `feat/sandbox-landlock-fail-closed` (desde `main` @ `7cca3f3`)
**Alcance**: la aplicación de las reglas Landlock del sandbox y su observabilidad. Fuera de alcance: el filtro seccomp, la política en sí (qué syscalls o rutas se permiten), el port a macOS y cualquier cambio de permisos.

## Goal

Que el sandbox **falle cerrado** cuando no puede aplicar la política que dice aplicar, y que el fallo sea **diagnosticable**: hoy una regla que no se aplica degrada el sandbox en silencio, y el síntoma aparece como un `EACCES` puzzling en un entorno ajeno.

## Context

El 2026-11-21, el CI de GitHub empezó a fallar 3 tests del sandbox en el runner de `ubuntu-latest`:

```
106/226 runtime.test.tools thread spawns /bin/sleep N and waitpid returns after N ms...FAIL
175/226 sandbox.test.Sandbox.spawnToolSubprocess child /etc/shadow EACCES.../bin/sh: 1: exec: cat: Permission denied
223 passed; 0 skipped; 3 failed.
```

**Prueba de que no es del bump a Zig 0.17.1**: se re-ejecutó el run verde de `main` (commit `c9c9654`, Zig **0.17.0**, código intacto) en el runner de hoy → falla con **los mismos 3 tests y los mismos mensajes**. Además, el mismo código pasa 226/226 en un contenedor `ubuntu:24.04` limpio con 0.17.0 y con 0.17.1.

**Mecanismo**: el hijo enjaulado arranca (`/bin/true` pasa, test 173) pero su `exec` de la herramienta da `EACCES`. Es decir: la regla que concede `FS_EXECUTE` sobre `/usr/bin` no está surtiendo efecto en el runner, y lo que falla es el `execve` del binario (el intérprete ELF se abre con `FMODE_EXEC`, así que sin `EXECUTE` el `execve` falla con `EACCES`).

**El defecto de fondo** (`src/sandbox_profile.zig:186` y `:196`):

```zig
const fd = std.posix.openat(..., .{ .PATH = true, .CLOEXEC = true }, 0) catch continue;
...
sandbox_linux.Landlock.addPathBeneathRule(ruleset_fd, fd, allowed_access) catch continue;
```

Si el `openat` de una regla falla, o si `addPathBeneathRule` falla, la regla **se salta sin error y sin log**. El sandbox sigue vivo con una política más laxa de la declarada: un **fail-open silencioso** en una frontera de seguridad. El propio código lo dice en otro sitio: *"Fail-closed is the only correct posture on a security boundary"* (`src/sandbox.zig`, S1/WU-1.1).

**Hoy el diagnóstico es imposible**: no queda rastro de qué regla falló ni con qué errno. Peor: el test `sandbox_profile does not write to stdout or stderr` es un **placeholder** (`try testing.expect(true)`), o sea que ni siquiera afirma lo que su nombre promete.

## Specs

### S1 — Una regla que no se aplica debe fallar cerrado, no degradar en silencio

Requisito: si el `openat` de una regla o su `addPathBeneathRule` falla, el hijo **aborta** con un código de salida distinguible. El sandbox nunca continúa con una política incompleta.

Código nuevo reservado: **125 = "regla Landlock no aplicada"**. Mapa completo de los códigos de **preparación** del hijo: `1` = fallo legado de `buildFromProfile` · `123` = filtro seccomp no instalado · `124` = `landlock_restrict_self` falló · **`125` = regla Landlock no aplicada (nuevo)** · `126` = `PR_SET_NO_NEW_PRIVS` falló · `127` = `execve` falló. Esses códigos son distintos **entre sí**; **no** son distintos del código de salida de la propia herramienta: una tool que termine con 125 es indistinguible de un fallo de preparación (el padre solo ve un exit distinto de cero).

Verbatim del usuario: *"Cerrar el fail-open del sandbox y recuperar el CI"* y *"fail-closed: si una regla no se aplica, el hijo aborta con codigo distinguible"*.

### S2 — El diagnóstico dice QUÉ regla falló y con qué errno

Requisito: cuando una regla no se aplica, el fallo nombra la ruta de la regla y el errno. Sin ese dato, el siguiente CI vuelve a ser un misterio.

Restricción: el diagnóstico no puede contaminar la stdout del hijo (es la salida de la herramienta) ni el TUI en producción. Verbatim: *"un guard que fije la equivalencia"* (política declarada == aplicada).

**Contrato cerrado (lo decide el padre; el worker no lo reinterpreta)**:
- `src/sandbox_profile.zig` **no escribe nada** a stdout ni stderr: sigue siendo un módulo sin I/O (ese es elmerkeno del test placeholder de L5). La información de qué regla falló viaja como **dato de retorno**, no como impresión.
- `src/sandbox.zig` (el camino del hijo) es quien escribe **una sola línea de diagnóstico por stderr (fd 2)** y luego `exit_group(125)`. stderr es heredado por el hijo hoy (los tests existentes capturan ahí el error de la shell), así que la línea llega al log del CI y a la terminal sin cambiar la topología de pipes.
- La línea dice: qué ruta de regla falló y qué errno. Formato fijo, sin asignaciones, un solo write.

### S3 — La regla de EXECUTE debe cubrir la ruta real del binario, no solo el directorio declarado

Requisito: granting `FS_EXECUTE` debe llegar al binario aunque la distro lo exponga por un symlink o con otro layout (`/bin` → `/usr/bin`, `/usr/bin` → `/bin`, `/opt/...`). El sandbox no puede depender de que el directorio declarado coincida con el directorio real.

### S4 — La política aplicada debe ser verificable contra la declarada

Requisito: un guard que falle si el sandbox puede ejecutar un binario que la política declarada no autoriza, y que falle si una política declarada no llega a aplicarse. La equivalencia "declarado == aplicado" tiene que ser observable, no una creencia.

### S5 — El fallo fail-closed no puede ser un fail-open disfrazado

Requisito: el camino fail-closed **no** puede dejar al hijo sin sandbox y sin restringir (degradar a "sin Landlock" sería peor que no sandboxear). El hijo que aborta por una regla ausente no ejecuta la herramienta.

Verbatim del usuario: *"Efecto: CI de main vuelve a verde"*.

## Tasks

| # | Specs | Cambio | Ruta | Riesgo | Commit |
|---|---|---|---|---|---|
| T-1 | S1, S2 | Fail-closed: `buildFromProfile` propaga el fallo de regla; el hijo aborta con 125 y escribe el diagnóstico (ruta + errno) por un canal que no contamine stdout ni el TUI | `src/sandbox_profile.zig`, `src/sandbox.zig` | item 2 | bcc32fd |
| T-2 | S3 | Cobertura de `FS_EXECUTE` sobre la ruta real: resolver la ruta real de cada directorio con EXECUTE y del binario de `argv[0]` antes de añadir la regla | `src/sandbox_profile.zig`, `src/sandbox.zig` | item 2 | bcc32fd |
| T-3 | S4 | Guard de equivalencia: la política declarada y la aplicada coinciden; una regla no aplicada se detecta | `tests/sandbox_fail_closed.zig` (nuevo) | item 2 | bcc32fd |
| T-4 | S1..S5 | Wiring de los tests en el build system y en el runner | `build.zig`, `justfile`, `AGENTS.md` | item 3 | este commit |
| T-5 | S1..S5 | Cierre: Log + commit final | `odd/tasks/` | none | este commit |

**Riesgo**: item 2 (security). La Spec S1 nombra item 2 → **verificador independiente obligatorio** (además del review nativo RDD).

**Trigger de writer**: T-1 y T-2 son una sola unidad de comportamiento (no se pueden partir: el fix del fail-open y el de la cobertura de EXECUTE tocan la misma función de aplicación de reglas) → **inline o un único writer**, nunca dos en paralelo.

## Log

**L1** (2026-11-21, verbatim, decisión del usuario en el question tool) — "Cerrar el fail-open del sandbox y recuperar el CI"

**L2** (2026-11-21) — **La causa raíz del CI rojo sigue sin determinarse, y eso es justamente lo que hay que arreglar**: el runner de GitHub rompe el sandbox enjaulado y el código se traga el motivo. Con S1+S2 el próximo run del CI **dirá** qué regla falló y con qué errno; con S3 el sandbox deja de depender del layout de directorios de la distro.

**L3** (2026-11-21) — **Evidencia acumulada del incidente** (para no perderla): `main` re-ejecutado hoy (commit `c9c9654`, Zig 0.17.0, código intacto) → mismos 3 fallos, mismos mensajes. Contenedor `ubuntu:24.04` limpio con Zig 0.17.0 y 0.17.1 → 226/226 verdes. Podman local (Alpine, imagen re-horneada con 0.17.1) → 14/14 steps, 226/226. ⇒ el fallo es del **entorno del runner**, no del código del bump.

**L4** (2026-11-21) — **Lo que NO es la causa** (descartado con medición): (a) el filtro seccomp mata con `KILL_PROCESS` (SIGSYS), no con `EACCES`; (b) el stdlib de syscalls crudos es prácticamente idéntico entre 0.17.0 y 0.17.1 (`std/os/linux.zig`: 1 línea; `std/posix.zig`: solo `cmsghdr`); (c) las reglas Landlock se construyen con `handled_access_fs` de bits v1, así que el kernel infiere ABI v1 en cualquier kernel ≥5.13 (semántica de fichero idéntica en todos ellos); (d) `landlock_create_ruleset` con `flags = 0` + `path_beneath_attr` de 16 bytes es v1 en todos los kernels.

**L6** (2026-11-21) — **Decisiones de diseño que el padre cierra para que el worker no las adivine**: (a) el código de salida nuevo es **125**; (b) `sandbox_profile.zig` sigue siendo un módulo **sin I/O** y reporta el fallo de regla **como dato**; (c) la escritura del diagnóstico vive en el camino del hijo de `src/sandbox.zig` y va a **stderr (fd 2)**, heredado como hoy, en **una sola línea**; (d) el mecanismo de transporte del dato es libre (error + out-param, o un result union) — lo que importa es que no se pierda y que el módulo siga sin I/O; (e) la cobertura de `FS_EXECUTE` de S3 se resuelve **resolviendo la ruta real** (realpath) de cada directorio con EXECUTE y del binario de `argv[0]`, añadiendo la regla sobre la ruta resuelta (Landlock adjunta la regla al inodo final, asi que la regla sobre la ruta resuelta cubre el acceso por el symlink).

**L5** (2026-11-21) — **Placeholder que este feature debe reemplazar**: `src/sandbox_profile.zig:339` — `test "sandbox_profile does not write to stdout or stderr" { try testing.expect(true); }` afirma nada. Si S2 introduce una escritura de diagnóstico, ese test debe volverse real (y la escritura debe ir por un canal que no sea stdout ni stderr del hijo).


**L7** (2026-11-21) — **Worker `mwpplxod-1-383c`: T-1, T-2 y T-3 implementadas y en verde** (sin commit al momento de la pausa). Mecanismo: `buildFromProfile` devuelve el fallo de regla **como dato** (`RuleFailure{ path, errno, stage }`; `RuleState{ applied, absent }` por regla; `ApplyReport` con contadores) y el modulo `sandbox_profile.zig` **sigue sin I/O**. El camino del hijo en `src/sandbox.zig` escribe **una** linea por stderr (fd 2, un solo `write(2)`, buffer fijo) con el marcador `landlock rule not applied`, nombrando ruta y errno, y sale con `exit_group(125)`. Cobertura de `FS_EXECUTE`: `resolveRealPath()` (O_PATH + `readlink("/proc/self/fd/N")`, con fallback a la ruta declarada si no hay `/proc`) y `addToolExecuteRule()` que adjunta **READ|EXECUTE** sobre la ruta real del binario de `argv[0]` (READ es obligatorio: el kernel abre el binario con `FMODE_EXEC` ⊃ `FMODE_READ`).

**L8** (2026-11-21) — **RED del worker** (antes de implementar): `1/3 T-1 ... FAIL (TestExpectedEqual)` · `2/3 T-2 ... expected 0, found 127` · `3/3 T-3 ... /tmp/…/other/tool: Permission denied` → `1 passed; 0 skipped; 2 failed` (exit 1). **GREEN**: `1/6 … 6/6 … All 6 tests passed` · `zig build test-embedded` → **All 226 tests passed** · `zig build test` exit 0 · `zig build check` limpio. Ficheros: `src/sandbox_profile.zig` +334/−29 · `src/sandbox.zig` +134/−11 · `src/sandbox_linux.zig` +16/−2 · `src/runtime.zig` +8/−5 · `tests/sandbox_fail_closed.zig` nuevo (528 lineas, 6 tests).

**L9** (2026-11-21) — **Desviacion de S1 que el padre ACEPTA** (con el motivo del worker, que es correcto): una ruta declarada **inexistente** es `absent`, no fallo, **solo si la regla se marca `optional = true`** (campo nuevo en `PathRule`). Motivo: los perfiles declaran 4 candidatos de loader por distro y en Arch 3 de los 4 no existen → tratar ENOENT como fatal abortaria **cada** tool sandboxeado en **cada** host y el CI seguiria rojo. Todo lo demas (EACCES/ENOTDIR/EMFILE/EINVAL…) → **125**. El mecanismo del caso `absent` queda **reportado** en el `ApplyReport`, no silencioso.

**L10** (2026-11-21) — **PAUSA de la sesion.**  Estado: T-1/T-2/T-3 implementadas y verdes; **falta T-4** (cablear `tests/sandbox_fail_closed.zig` en `build.zig` con un import `sandbox` → `lib_mod`, la receta en `justfile` y la fila en la tabla de `AGENTS.md`) y **T-5** (volcado final al Log + commit de cierre). El test nuevo **no corre en el CI hasta que se cablee**. Memoria de traspaso: observacion Engram **#4331** (proyecto `zargeant`, topic `odd/sandbox-landlock-fail-closed`). Respaldo del WIP: `/tmp/wip-sandbox-fail-closed/` (`wip.patch` + los dos ficheros nuevos). NO se corrio el review nativo RDD de este slice, NO se corrio el **verificador independiente** (obligatorio: la Spec nombra item 2) y NO se corrio `just ci` en el runner: la causa real del fallo del runner sigue sin determinarse, pero con S1+S2 el proximo run **dira** que regla falla y con que errno. Retomar: (1) leer el RED/GREEN del worker, (2) T-4, (3) gate AGENTS.md §10 completo, (4) review nativo RDD del slice, (5) verificador independiente, (6) commit + push + PR.

**L11** (2026-12-04) — **T-4 hecha por el padre** (wiring, ruta inline). `build.zig`: nuevo step `test-sandbox-fail-closed` (module con `imports = &.{.{ .name = "sandbox", .module = lib_mod }}`, y `run_...stdio = .inherit` por la misma razon que T-10). `justfile`: recipe `test-sandbox-fail-closed` + entrada en `just test`. `AGENTS.md`: fila en la tabla §9.1. Evidencia: `zig build test-sandbox-fail-closed --summary all` → `1/6 … 6/6 … All 6 tests passed`, `Build Summary: 3/3 steps succeeded`, exit 0. **El test ya corre en el CI.**

**L12** (2026-12-04) — **Gate §10 en verde** (orden de `AGENTS.md` §10, sin atajos): `just build` · `just build-safe` · `just build-fast` · `just check` · `just test-all` → `GATE_EXIT=0`. Detalle: `test-embedded` **226/226**; `test-sandbox-fail-closed` 6/6; `test-sandbox-order` 2/2; `test-cancel-path` 2/2; `test-tui-screen-grid` 34/34; `test-cancel-e2e` 3/3; `test-toolchain-pins` 9/9; `test-ci-stale-image` success. Log completo: `/tmp/opencode/gate-sandbox-fail-closed.log` (fuera del worktree).

**L13** (2026-12-04) — **Desviacion respecto de la AC de la issue #64, decision del padre** (a asentarse al cerrar la issue): la AC pide que una regla opcional ausente "deje una entrada de log con la ruta y el errno"; la implementacion la reporta **como dato** en `ApplyReport` (`absent_count` + `states[i] = .absent`), sin escribir en el logger. Motivo: S2 prohibe contaminar la stdout/stderr del hijo y el TUI en produccion, y L6-b obliga a que `sandbox_profile.zig` siga siendo un modulo sin I/O; el stderr del hijo se hereda hoy, asi que una linea por regla ausente por cada tool sandboxeado seria ruido en el TUI. El dato es observable y verificable por tests (`applied_count + absent_count == path_count`).

**L14** (2026-12-04) — **Estado de cierre.** T-1..T-5 hechas; commit de cierre en la rama `feat/sandbox-landlock-fail-closed`. **Pendiente**: verificador independiente (obligatorio: Risk item 2), review nativo RDD del slice (RDD `on` por `global`), y push/PR (decision del humano). La causa raiz real del CI rojo del runner **sigue sin determinarse**: el proximo run del CI con S1+S2 dira que regla falla y con que errno.

**L15** (2026-12-04) — **Verificador independiente (gentle-ai-verify) sobre S1..S5: 1 blocker + 7 advisories.** Veredicto: S1 met · S3 met · S4 met · S5 met · **S2 UNMET (blocker)**. Blocker: `writeRuleFailure` hacia `bufPrint` sobre un buffer de 512 bytes con `catch return`, asi que una ruta de regla >= ~434 bytes producia **cero** lineas de diagnostico (medido: 431 B -> linea; 440/460/600 B y un `argv[0]` de 650 B -> `stderr_len=0`). Alcanzable desde entrada real: `argv[0]` viene de la linea de comandos de la tool (`src/runtime.zig:904` -> `src/sandbox.zig:863`). El fail-closed se mantenia (125, la tool no corre); lo que se perdia era el diagnostico. Advisories: A1 fuga del `ruleset_fd` en el camino `.failed` (20 llamadas fallidas -> `/proc/self/fd` 12->32) · A2 invariante obsoleto en `src/sandbox.zig:12` + placeholder `expect(true)` en `:1092` · A3 `>64` reglas aborta con exit 1 **sin** diagnostico · A4 `errnoName` imprimia `EUNKNOWN` para 42 (ENOMSG) · A5 los codigos de la propia tool colisionan con el mapa del sandbox (`runtime.zig` solo reporta "subprocess exited with code N") · A6 en produccion solo se pipea fd 1 y fd 2 se hereda (decision del padre, L6-c) · A7 la regla de `argv[0]` (READ|EXECUTE) no aparece en el `ApplyReport` (L6-e lo acepta).

**L16** (2026-12-04) — **Batch de correccion (un solo batch, todo lo reportado como bloqueante + los advisories baratos de la misma clase).**
- **Blocker S2**: `writeRuleFailure` **siempre** escribe exactamente una linea: buffer de 2048, ruta truncada a 1024 bytes con sufijo ` (truncated)`, errno y stage nunca se pierden; ademas neutraliza un `\n` dentro de la ruta (la ruta puede venir de un `argv[0]` generado por el modelo) para que la linea siga siendo UNA. Nuevo `writeDiagnostic` como **unico** punto de escritura a fd 2.
- **A1**: `ruleFailed()` cierra el `ruleset_fd` antes de devolver `.failed` (3 returns).
- **A2**: el invariante del modulo pasa a "nunca escribe a fd 1; escribe a fd 2 solo desde los diagnosticos" y el placeholder `expect(true)` se convierte en un guard estatico real sobre su propio fuente (`@embedFile` + needles partidos).
- **A3**: el camino de error de `buildFromProfile` escribe una linea (`writeApplyError`: `error=<name> rules=<n>`) antes del `exit_group(1)` legado.
- **A4**: `errnoName` reconoce 42 = ENOMSG.
- **Probes durables del verificador anadidos** a `tests/sandbox_fail_closed.zig` (V-R1..V-R7 + helpers): 6 -> **13 tests**. Evidencia: `zig build test-sandbox-fail-closed --summary all` -> **All 13 tests passed**, exit 0.
- **No corregidos (fuera del batch, follow-ups)**: A5 (colision de codigos de salida en `runtime.zig`), A6 (topologia de fds en produccion), A7 (`argv[0]` fuera del `ApplyReport`).

**L17** (2026-12-04) — **Recheck pendiente**: el verificador debe verificar SOLO el blocker S2 (V-R3/V-R4) y sus regresiones directas (V-R1/V-R5 + A1/A2/A3/A4), nunca un barrido nuevo.

**L18** (2026-12-04) — **Recheck del verificador (alcance limitado al blocker): S2 CERRADO.** 14/14 probes en una copia scratch de `f476b23` (y 14/14 en `-OReleaseSafe`); los mismos probes contra `48cdf95` dan **12 fallos** (`errlen=0` en toda ruta larga). Casos verificados: 600 B, 1024 B (justo en el corte), 1025 B, 2048 B, 4095 B, 5000 B (→ `ENAMETOOLONG`), `argv[0]` de 651 B, y rutas con 1 y 3 bytes `\n` → en todos: `exit=125`, `stdout=0`, `nl=1`, marcador + `errno=` + `stage=` presentes, tool no ejecutada. Linea maxima observada **1122 B** sobre el buffer de 2048 (maximo teorico 1137) ⇒ `catch unreachable` no puede dispararse. Regresiones directas: V-R1, V-R5 y V-R6 verdes (fuga: `delta=0`, sin doble close de un fd reutilizado); el guard estatico pasa sin mutar y **falla** bajo las dos mutaciones que el verificador inyecto (un `write(1,` extra y un segundo `write(2,`). El recheck descubrio ademas un defecto que no habia reportado: en `48cdf95` un `\n` en la ruta partia el diagnostico en 2-4 lineas. **Sin defectos nuevos causedos por la correccion**; dos advisories preexistentes: A8 (un `\r` no se neutralizaba) y A9 (el guard solo cubre los literales `std.os.linux.write(1,` / `(2,`).

**L19** (2026-12-04) — **Cierre de A8 + probe de la neutralizacion** (batch minimo, sin defecto nuevo): `writeRuleFailure` neutraliza tambien `\r`, y se committea **V-R8** (`tests/sandbox_fail_closed.zig`, 13 → **14 tests**) que fija el contrato de "exactamente una linea" para rutas con `\n` y `\r`. Evidencia: `zig build test-sandbox-fail-closed --summary all` → **All 14 tests passed**, exit 0. A9 queda como follow-up (ampliar el guard a `std.posix.write` / `std.debug.print` / fd en variable).

**L20** (2026-12-04) — **Estado final del slice.** 4 commits sobre `main`: `bcc32fd` (T-1..T-3) · `48cdf95` (T-4) · `f476b23` (correccion del blocker + A1/A2/A3/A4 + probes V-R1..V-R7) · `257a892` (A8 + V-R8). Verificador independiente: **S1 met · S2 met (tras correccion) · S3 met · S4 met · S5 met**, sin blockers abiertos. **Pendiente**: review nativo RDD del slice y push/PR (decision del humano). **Follow-ups abiertos**: A5 (codigos de salida de la tool colisionan con el mapa del sandbox), A6 (fd 2 heredado por el TUI en produccion), A7 (la regla de `argv[0]` no aparece en el `ApplyReport`), A9 (cobertura del guard estatico). El fix del CI rojo del runner sigue **sin verificar**: falta `zig build test` en GitHub Actions `ubuntu-latest`.

**L21** (2026-12-04) — **Review nativo RDD del slice: APROBADO y acknowledged (autoridad quemada).** `assess` con `--escalate-item 2` → `risk=high`, `review_due=true (high_risk)`, 9 paths / 1801 lineas. Consentimiento del usuario: **granted** ("Revisar este cambio"). Transaccion `review-11deca20aaf32998`, 4 lentes (`review-risk`, `review-resilience`, `review-readability`, `review-reliability`), `correction_budget=200`. Resultado: **1 CRITICAL refutado** por el batch de refutacion (`R1-argv0-execute-grant`: la regla READ|EXECUTE sobre `argv[0]` es el contrato que el propio pedido cerro en L6-e, no una regresion) + **25 findings informational** (ninguno abrio correccion). Cierre: `gentle-ai review acknowledge-approved` → `authority: burned`, `consumed_revision sha256:40ea3ebd…`.

**L22** (2026-12-04) — **Dos falsedades de documentacion corregidas** (de los findings informational, las unicas que son errores propios de este slice): **R2-1** — el doc-comment largo de `buildFromProfile` habia quedado pegado a `ruleFailed` al insertar el helper; `ruleFailed` se mueve despues de `buildFromProfile` y el doc-comment vuelve a su simbolo. **R2-9** — el comentario del recipe decia "6 tests" cuando el fichero tiene 14. Verificado: `zig build check` exit 0 · `zig build test-sandbox-fail-closed --summary all` exit 0.

**L23** (2026-12-04) — **Follow-ups abiertos que deja el review (no bloqueantes, trabajo aparte)**: `R1-diagnostic-control-bytes` y `R3-5` (bytes de control distintos de `\n`/`\r` llegan a la terminal: secuencias de escape) · `R1-fail-closed-signal-forgeable` y `R4-4` (el codigo 125 y el marcador son forjables por la propia tool; sin senal legible por la maquina en el padre) · `R3-1` (`openPath` sin retry: EINTR aborta con 125 y `errnoName` no conoce el errno 4) · `R3-2` (el limite de 64 reglas no tiene test de frontera) · `R3-3` (`countOpenFds` pasa en vacio sin procfs) · `R3-4` (las fixtures asumen no-root y `/tmp` ejecutable) · `R3-7`/`R2-8` (los guards estaticos son fragiles: cuentan literales) · `R2-3` (tabla `errnoName` parcial) · `R2-5`/`R3-8` (semantica de `ApplyReport` en el camino `.failed`) · `R4-1` (el resultado del `write(2)` se descarta) · `R4-2`/`R4-3` (el fallo estructurado y el reporte se descartan en ambos callers) · `R2-6` (fallbacks silenciosos de `resolveRealPath`) · `R2-7` (secuencia de aplicacion de regla duplicada) · `R2-10` (wrapper duplicado en `sandbox_linux.zig`) · `R2-11` (dos helpers de path casi identicos en el test).

**L24** (2026-12-04) — **DIAGNOSTICO DEL FALLO RESTANTE DEL CI (runner `ubuntu-latest`), medido en el runner.** El PR #104 bajo de **3 fallos a 1**: los dos tests de `runtime` (spawn de tools) ya pasan gracias a S3 (regla propia sobre la ruta real de `argv[0]`). El que queda es `sandbox.test.Sandbox.spawnToolSubprocess child /etc/shadow EACCES` → `/bin/sh: 1: exec: cat: Permission denied` (esperaba 1, obtuvo 126). El diagnostico fail-closed **no aparece** en el log ⇒ ninguna regla fallo al aplicarse: el hijo SI llego a ejecutar el shell.

Evidencia medida en el runner (PR draft #105, ya cerrado; rama remota y worktree eliminados; logs en el run 47611083643):

| invocacion dentro del sandbox | resultado |
|---|---|
| `exec cat /etc/shadow` | exit 126 (EACCES) |
| `exec /usr/bin/cat /etc/shadow` | exit 126 (EACCES) |
| `exec /bin/cat /etc/shadow` | exit 126 (EACCES) |
| `exec /usr/bin/true` | **exit 0** |
| `exec /bin/true` | **exit 0** |
| `exec /usr/bin/dash -c true` | **exit 0** |
| `command -v cat` → `/usr/bin/cat`; `command -v ls` → `/usr/bin/ls` | existen y estan en el PATH |

Rutas canonicas vistas por el padre en el runner:

| ruta declarada | canonica en el runner | dentro del arbol concedido |
|---|---|---|
| `/usr/bin/cat` | **`/usr/lib/cargo/bin/coreutils/cat`** | **NO** |
| `/usr/bin/ls` | **`/usr/lib/cargo/bin/coreutils/ls`** | **NO** |
| `/usr/bin/true` | `/usr/bin/gnutrue` | si |
| `/usr/bin/sh` | `/usr/bin/dash` | si |
| `/bin` | `/usr/bin` | si |

**CAUSA RAIZ**: la imagen del runner tiene `/usr/bin/cat` y `/usr/bin/ls` como **symlinks a los coreutils de Rust** (`/usr/lib/cargo/bin/coreutils/`), que estan **fuera** del arbol que el perfil concede. Las reglas de Landlock se aplican al **inode final** de la ruta resuelta: la regla de directorio sobre `/usr/bin` (READ|EXECUTE) cubre `/usr/bin/true` y `/usr/bin/dash`, pero **no** el inode al que apunta `/usr/bin/cat`. Por eso `cat` y `ls` reciben EACCES y `true`/`dash`/`sh` no. No es un fallo del fail-closed: es la semantica inode-based de Landlock (la misma que S3 aplica al binario de la tool).

**Consecuencia de producto (mas grave que el test)**: en una imagen con ese layout, los comandos que una tool enjaulada lanza **a traves de una shell** (o de otra tool) quedan **negados**, porque la shell resuelve el comando por PATH a un symlink fuera del arbol concedido. Una tool **despachada directamente** (su `argv[0]`) no se ve afectada: el sandbox le concede su propia regla de ejecucion sobre el inode real (S3). Lo que no puede es depender del layout de la distro para los comandos que la tool lanza.

**Opciones (decision del usuario PENDIENTE, nada implementado hoy)**:
(a) **Politica**: anadir al perfil las rutas reales donde la imagen guarda los coreutils (regla `optional`) → arregla ese runner, fragil ante otra imagen.
(b) **Test independiente del layout**: que el test mida "el hijo NO puede leer /etc/shadow" con un mecanismo que no dependa de donde vive `cat`, y documentar la limitacion inode-based.
(c) **Estructural**: resolver en el aplicador las rutas reales de los binarios que la shell resolvera por PATH (p. ej. conceder EXECUTE sobre la ruta real de cada binario del PATH del host) → cubre el caso general, con coste de resolucion.
(d) Combinaciones de (a), (b) y (c).

**L25** (2026-12-04) — **Estado del PR #104**: abierto, `MERGEABLE`, con la desviacion de tamano explicada (1801 lineas) y la desviacion de AC documentadas. `just verify` exit 0 (3 modos). El CI del runner queda en **1 fallo**, ya diagnosticado en L24. El worktree de diagnostico y la rama `diag/runner-cat-exec` fueron eliminados; la rama `feat/sandbox-landlock-fail-closed` local y remota quedan sin el diagnostico.

**L26** (2026-12-05) — **Ocho hallazgos de CodeRabbit revisados uno a uno: los ocho eran validos y los ocho se corrigen.** (1) **TOCTOU (Major, Security)**: el aplicador cerraba el descriptor de la resolucion y **reabria el nombre**, de modo que la regla podia quedar pegada a un inode distinto del que usaria `execve`. Ahora `buildFromProfile` y `addToolExecuteRule` adjuntan la regla al **inode que devolvio el open O_PATH** (que sigue el symlink final) y no hay segunda apertura; `resolveRealPath`/`ResolveOutcome` se quedan sin llamadores y se eliminan. (2) **Injection (Minor, Security)**: el diagnostico solo neutralizaba `\n` y `\r`; ahora se neutralizan **todos los bytes de control C0 y DEL** del path, para que un `argv[0]` generado por el modelo no inyecte secuencias de escape en la terminal del operador. (3) **BusyBox (Major)**: las fixtures copiaban `/bin/true` y `/bin/sh` a ficheros llamados `tool`, y BusyBox elige el applet por el basename de `argv[0]`: en la imagen Alpine salian con 127 en vez de ejecutarse. Los basenames pasan a ser `true` y `sh`, en directorios distintos para conservar los casos de symlink y de arbol externo. (4) **T-3 solo comprobaba salida no nula**, que tambien cumple un fallo de arranque del sandbox: ahora captura el stderr del hijo, exige el mensaje de exec de la propia shell y anade un control que ejecuta un binario autorizado. (5) El test de "sin I/O" aceptaba cualquier salida sin el marcador: ahora exige **ambos flujos vacios**. (6) **Los fixtures EACCES no pueden dar EACCES en una ejecucion con privilegios** (modo 000 es transitable con `CAP_DAC_OVERRIDE`): esos casos se saltan cuando hay una capability de bypass de DAC y el resto sigue corriendose. (7) `expectFailClosed` ahora rechaza tambien el `\r` del diagnostico. (8) El doc (L24) sobreedecia el impacto: se limita a los comandos que la tool lanza **a traves de una shell**, no a las tools despachadas directamente (que reciben su propia regla por `argv[0]`).

**L27** (2026-12-05) — **Arreglado el test que quedaba rojo en el runner**: `child /etc/shadow EACCES` despacha ahora `cat` **directamente** (`argv[0] = /bin/cat`) en vez de a traves de una shell. El sandbox concede al binario de la tool su propia regla de ejecucion sobre el inode real (S3), asi que el test ya no depende de donde guarda la distro el `cat` (en el runner `/usr/bin/cat` es un symlink a los coreutils de Rust, fuera del arbol concedido). La limitacion de fondo (una shell que resuelve un comando por PATH a un symlink fuera del arbol concedido lo ve denegado) queda documentada en L24 y es una decision de politica pendiente. Evidencia: `test-sandbox-fail-closed` 14/14 · `test-embedded` 226/226 · gate §10 exit 0.





**L28** (2026-12-06) — **CodeRabbit reviso el diff completo del PR apilado (#106, que incluye esta slice) y encontro 9 defectos mas en el codigo de esta slice.** Todos son validos y todos estan corregidos, pero **con fix-forward**: los arreglos viven en el PR #106 (que apila esta slice) y aterrizan con el PR dependiente, para que esta slice conserve el candidato que el review nativo ya aprobo y quemo (`review-11deca20aaf32998`, autoridad quemada) sin re-verificar un arbol ya aprobado. Los nueve: **argv sin terminador NUL** (`execve` leia `argv[0]` como cadena C y el byte siguiente podia ser distinto de 0 — ahora hay una copia NUL-terminada por argumento, usada para la regla de ejecucion y para `execve`; un argumento que no cabe o lleva NUL sale con **127**) · **NUL embebido en un path de regla** (truncado en silencio — ahora **EINVAL** fail-closed) · **`ApplyReport` miente** (una regla fallida se leia como `.absent`; ahora `RuleState` distingue `.failed` y `.unvisited`, y `rule_count` es el declarado) · **`writeDiagnostic` descartaba el resultado** del `write(2)` (ahora reintenta con tope: EINTR reintenta, write corto avanza el offset) · **`wait4` sin retry de EINTR** en los tests · **T-1 gateado por la version del kernel** en vez de por la capacidad de crear un ruleset (ahora `canCreateLandlockRuleset()`, y el resto con `canEnforceSandbox()`: saltan con `error.SkipZigTest`, nunca fallan) · **T-2 no cruzaba el symlink de directorio** · **V-R3/V-R4 no comprobaban el path largo** · **el doc del mapa de codigos** sobreedecia la garantia (125 es distinto de los OTROS codigos de SETUP, no del codigo de salida de la tool). Detalle y evidencia de RED/GREEN en `odd/tasks/sandbox-effective-allowlist.md` (L14).
