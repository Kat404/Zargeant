# Sandbox — el allowlist efectivo no puede permitir process_vm_readv/writev ni open_by_handle_at

**Feature**: `sandbox-effective-allowlist` (issue #65)
**Mode**: ODD + Strict TDD (RED→GREEN)
**Source-of-truth priority**: code > este doc. Si el código y el doc discrepan, el código gana y el doc se actualiza.
**Branch**: `fix/sandbox-effective-allowlist` (apilada sobre `feat/sandbox-landlock-fail-closed`, porque #64 aún no está mergeada y ambas tocan `src/sandbox.zig`)
**Alcance**: el contenido del allowlist efectivo de syscalls del filtro seccomp y la deny-list del perfil. **Fuera de alcance** (verbatim de la issue): *"Reestructurar la fuente del allowlist (issue propio: `TOOLS_PROFILE` vs `startup_allow_syscalls`)"* y *"La política de red"*.
**Runner**: `zig build test-sandbox-allowlist --summary all` (nuevo) + `zig build test-embedded --summary all` + gate `AGENTS.md` §10.

## Goal

Que el allowlist efectivo del filtro seccomp **no** contenga syscalls que convierten el sandbox en una promesa falsa, y que la deny-list del perfil las cubra de forma explícita. Hoy `process_vm_readv` (310), `process_vm_writev` (311) y `open_by_handle_at` (304) están en el allowlist efectivo y los comentarios del array **afirman lo contrario**.

## Context

Verbatim de la issue #65:

> El allowlist efectivo del filtro seccomp incluye tres syscalls que no deberían estar ahí, y los comentarios del array **afirman lo contrario**: `open_by_handle_at` (304), `process_vm_readv` (310) y `process_vm_writev` (311). Una tool enjaulada puede leer y escribir la memoria de otro proceso y abrir ficheros por handle.

> El allowlist efectivo se construye en `src/sandbox.zig:521-551` como `(startup_allow_syscalls ∪ profile.allowed_syscalls) − profile.denied_syscalls`, y `isDeniedSyscall` (`:513-519`) solo resta la deny-list **del perfil**. Como 304/310/311 no están en esa deny-list, **sobreviven**.

> `startup_allow_syscalls` (`src/sandbox.zig:43-503`) tiene ~455 entradas: prácticamente todo el ABI x86_64.

> `process_vm_readv` y `process_vm_writev` permiten leer y escribir la memoria de otro proceso (incluido el del propio Zargeant, que es quien tiene la API key en memoria). `open_by_handle_at` es un primitivo clásico de escape de contenedor.

Evidencia de comentarios que mienten (verbatim): `src/sandbox.zig:356` — `310, // unshare  -- NO, denied     <- 310 NO es unshare (es 272): es process_vm_readv`; `src/sandbox.zig:357` — `311, // 311 unused                  <- es process_vm_writev`; `src/sandbox.zig:110` — `26,  // ptrace  -- NO, denied      <- 26 NO es ptrace (es 101): es msync`.

## Specs

### S1 — Las syscalls de la lista negra no están en el allowlist efectivo

Verbatim: *"Test RED: `process_vm_readv` (310), `process_vm_writev` (311) y `open_by_handle_at` (304) **no** están en `effective_allow_syscalls`."*

### S2 — Un proceso enjaulado que intenta `process_vm_readv` muere con SIGSYS

Verbatim: *"Test: un proceso enjaulado que intente `process_vm_readv` sobre otro proceso muere con SIGSYS, verificado con un binario de prueba mínimo."*

### S3 — Los comentarios del array no pueden mentir

Verbatim: *"Un test de tabla verifica que **todos** los comentarios del array coinciden con el nombre real de la syscall (o los comentarios por entrada desaparecen)."*

### S4 — La deny-list del perfil cubre explícitamente la lista negra

Verbatim: *"La deny-list del perfil cubre explícitamente la lista negra conocida."*

Lista negra conocida (verbatim del diseño de la issue): `process_vm_readv`, `process_vm_writev`, `open_by_handle_at`, `ptrace`, `mount`, `bpf`, `unshare`, `perf_event_open`, `userfaultfd`, `kexec_load`.

### S5 — Preservación

Verbatim: *"Preservación: `/bin/true`, `/bin/echo` y las tools legítimas siguen funcionando dentro del sandbox."*

## Tasks

| # | Specs | Cambio | Ruta | Riesgo | Commit |
|---|---|---|---|---|---|
| T-1 | S1, S4 | RED primero; quitar del allowlist las syscalls de la lista negra y añadirlas explícitamente a la deny-list del perfil (`default()` y `TOOLS_PROFILE`) | `src/sandbox.zig`, `src/sandbox_profile.zig`, `src/runtime.zig`, `tests/sandbox_allowlist.zig` (nuevo) | item 2 | pendiente |
| T-2 | S3 | Auditoría del array completo contra la tabla del ABI x86_64 y eliminación de los comentarios por entrada (o test de tabla que los verifique) | `src/sandbox.zig`, `tests/sandbox_allowlist.zig` | item 2 | pendiente |
| T-3 | S2 | Binario de prueba mínimo que llame `process_vm_readv` + test que lo lance enjaulado y exija SIGSYS + wiring en el build system | `tests/` (nuevo), `build.zig`, `justfile`, `AGENTS.md` | item 2 | pendiente |
| T-4 | S5 | Test de preservación (`/bin/true`, `/bin/echo`, tools legítimas) + gate §10 completo | `tests/sandbox_allowlist.zig` | item 2 | pendiente |
| T-5 | — | Cierre: Log + commit final (lo hace el padre) | `odd/tasks/` | none | pendiente |

**Riesgo**: item 2 (security: guards y frontera de aislamiento). **Verificador independiente obligatorio** después de los checks propios, además del review nativo RDD.

**Trigger de writer**: T-1..T-4 son **una sola unidad de comportamiento** (el contenido del allowlist, su deny-list y sus tests no se pueden partir) → **un único writer**, nunca dos en paralelo. Razón de la delegación: **backstop de contexto** del padre + la auditoría del ABI es exploración secuencial larga (~455 entradas).

## Log

**L1** (2026-12-04, verbatim del usuario) — "Recupera el estado del repositorio. Verifica dónde nos habíamos quedado para seguir desarrollando Zargeant, dentro del repositorio de GitHub remoto tienes varias issues las cuales fungen como roadmap para seguir avanzando en el desarrollo de Zargeant, atiéndeleas una por una."

**L2** (2026-12-04) — Orden de ataque acordado: numérico ascendente sobre las 40 issues abiertas (#64..#103). #64 quedó cerrada en local (ver `odd/tasks/sandbox-landlock-fail-closed.md`); esta es la siguiente.

**L3** (2026-12-04) — **Decisiones del padre para que el worker no las adivine**: (a) la rama se apila sobre `feat/sandbox-landlock-fail-closed` porque #64 no está mergeada y ambas tocan `src/sandbox.zig`; (b) **fuente de verdad del ABI**: la tabla de syscalls x86_64 del sistema (`/usr/include/asm/unistd_64.h`, o `ausyscall --dump` si está disponible) — no la memoria del modelo; (c) para S3 se elige **eliminar los comentarios por entrada** (la issue lo ofrece como alternativa explícita) y auditar **cada** número del array contra la tabla del ABI del sistema con esta regla: si es una syscall real y está en la lista negra → se quita (S1/S4); si es una syscall real y no está en la lista negra → se queda; si es un **hueco** del ABI (ninguna syscall con ese número) → se quita, porque hoy no concede nada y un kernel futuro podría asignarle una syscall peligrosa (quitar es la dirección fail-closed). Un test de tabla fija el resultado: ninguna syscall de la lista negra en el allowlist efectivo, y ninguna entrada que no exista en el ABI; (d) **no** se restructura la fuente del allowlist (fuera de alcance); (e) el mapa de códigos de salida y el camino fail-closed de #64 no se tocan; (f) el worker **no** commitea y **no** edita este doc: reporta evidencia y el padre escribe el Log y el commit.

**L4** (2026-12-04) — **Worker `gentle-ai-worker`: T-1..T-4 implementadas, RED→GREEN.** Auditoria entrada por entrada contra `/usr/include/asm/unistd_64.h` (385 entradas, 0..471, kernel 7.3.6-zen1), cruzada con `ausyscall --dump` (384 filas) y con `std.os.linux.SYS` (385 campos, mismo conjunto de numeros). Resultado: **458 entradas antes (456 unicas; 186 y 273 duplicadas) → 9 quitadas por lista negra (165 mount, 246 kexec_load, 272 unshare, 298 perf_event_open, 304 open_by_handle_at, 310 process_vm_readv, 311 process_vm_writev, 321 bpf, 323 userfaultfd) → 87 quitadas por huecos del ABI (el rango 337..423) → 360 conservadas.** `ptrace` (101) nunca estuvo en el array; la entrada 26 es `msync` y se queda. Comentarios por entrada borrados; deny-list explicita en `sandbox_profile.default()` (+304/310/311, con su tabla `expected` en lockstep) y en `TOOLS_PROFILE` (`{101,165,179,230,246,272,298,304,310,311,316,321,323}`, conservando 179/230/316). Nuevo `tests/sandbox_allowlist.zig` (11 tests) + fixture `tests/fixtures/process_vm_readv.zig` + step `test-sandbox-allowlist` en `build.zig` (`addOptionPath`, `stdio = .inherit`) + recipe en `justfile` + fila en `AGENTS.md` §9.1.

**L5** (2026-12-04) — **RED del worker** (antes de implementar): `zig build test-sandbox-allowlist --summary all` → `5 passed; 0 skipped; 6 failed` (exit 1). Fallos exactos: `2/11 … blacklisted syscall 310 (process_vm_readv) is ALLOWED by the sandbox filter FAIL (BlacklistedSyscallAllowed)` · `3/11 … allowlist entry 337 is a HOLE: no syscall with that number in the x86_64 ABI FAIL (AllowlistEntryIsAnAbiHole)` · `4/11 … default profile does not deny 310 FAIL (BlacklistNotDenied)` · `5/11 … TOOLS_PROFILE does not deny 310 FAIL (BlacklistNotDenied)` · `6/11 … startup_allow_syscalls still carries per-entry comments FAIL (AllowlistCarriesComments)` · `8/11 … jailed process_vm_readv was NOT killed: exited=true code=42 FAIL (JailedProcessVmReadvSurvived)`. **GREEN**: `All 11 tests passed.` · `Build Summary: 5/5 steps succeeded` · exit 0. PRESERVE: `test-sandbox-fail-closed` 14/14 · `test-embedded` **226/226** · `zig build check` limpio · `zig build` y `-Doptimize=ReleaseSafe` exit 0.

**L6** (2026-12-04) — **Revision del padre (spot check + diff).** Superficie: solo ficheros autorizados. Spot check del padre: `zig build test-sandbox-allowlist --summary all` → exit 0. Tres observaciones que el padre deja asentadas:
- **Cambio de comportamiento real por los huecos**: un proceso que sondee un numero sin syscall en 337..423 ahora recibe **SIGSYS** en vez de **ENOSYS**. Ningun binario real de las suites lo hace (todo verde), pero es un cambio de politica.
- **`effective_allow_syscalls` pasa a `pub`** (unico cambio de API, aditivo) para que el test verifique la politica que el filtro instala de verdad en vez de re-derivarla.
- **io_uring (425 `io_uring_setup`, 426 `io_uring_enter`, 427 `io_uring_register`) sigue en el allowlist.** NO esta en la lista negra de la issue #65 y la regla cerrada L3(c) dice "syscall real no blacklisted → se queda", asi que el worker hizo lo correcto; pero io_uring es un vector conocido para esquivar filtros seccomp (seccomp no puede filtrar las operaciones individuales de io_uring). **Es un follow-up que el padre escala al usuario**, no un defecto de este slice.

**L7** (2026-12-04) — **Decision del usuario: denegar io_uring en este slice.** El padre escalo la observacion de L6 (io_uring seguia permitido) y el usuario eligio *"Denegarlo ahora"*. Aplicado: `425 io_uring_setup`, `426 io_uring_enter` y `427 io_uring_register` salen del array, entran en `default_deny_syscalls` (con su fila en la tabla `expected`), en `TOOLS_PROFILE.denied_syscalls` y en la tabla `blacklist` de `tests/sandbox_allowlist.zig`; el doc-comment del array explica el motivo (seccomp no puede filtrar las operaciones individuales que envia un `io_uring_enter`). `just fmt` aplicado **antes** de cualquier freeze de review. Evidencia: `zig build test-sandbox-allowlist --summary all` → `All 11 tests passed` (exit 0) · `zig build test-embedded --summary all` → exit 0.

**L8** (2026-12-04) — **Estado del slice.** Commit `e3c487e` (T-1..T-4 del worker) + commit de endurecimiento de io_uring. Gate §10 en curso. **Pendiente**: verificador independiente (obligatorio: Risk item 2), review nativo RDD del slice, y push/PR. Follow-ups que este slice deja abiertos: `effective_allow_syscalls` solo resta `default_profile.denied_syscalls`, asi que la deny-list de `TOOLS_PROFILE` es inerte para el filtro comptime (es la issue #84: *"el perfil declarado no es la fuente del filtro"*); el cambio de politica de los huecos (SIGSYS en vez de ENOSYS en 337..423) queda asentado en L6.

**L9** (2026-12-05) — **El verificador independiente de este slice NO pudo completarse: el proveedor termino la sesion por limite de uso del plan ("The Token Plan usage limit has been reached", error 2067), no por el codigo.** Consecuencia honesta segun el contrato de verificacion: **este slice queda SIN veredicto independiente** (S1..S5 sin confirmar por un verificador externo). El gate del padre si esta en verde: `zig build test-sandbox-allowlist` 11/11 · `test-sandbox-fail-closed` 14/14 · `test-embedded` 226/226 · gate §10 exit 0 · `just fmt` limpio. El worktree que el verificador dejo en `/tmp/opencode/zg-head-Yd2n30` se descarta. **Pendiente para poder cerrar el slice**: re-ejecutar el verificador (Risk item 2) cuando haya cuota.

**L10** (2026-12-05) — **Decision de alcance del padre: este slice NO se publica hoy.** El usuario eligio ("Diagnosticarlo ahora pero paremos de construir por hoy") diagnosticar el fallo restante del CI de #64 y parar. Estado de las ramas: `feat/sandbox-landlock-fail-closed` (PR #104) con el diagnostico del runner asentado en su logbook (L24/L25) y push hecho (`137b6d7`); `fix/sandbox-effective-allowlist` (este slice) con dos commits firmados (`e3c487e` auditoria + `52b6306` io_uring) **sin push**. Follow-ups vivos: el verificador de este slice (L9), la issue #84 (la deny-list de `TOOLS_PROFILE` es inerte para el filtro comptime) y la semantica inode-based de Landlock descubierta en el runner (`odd/tasks/sandbox-landlock-fail-closed.md` L24).

**L11** (2026-12-06) — **Rebase y publicacion de este slice.** `fix/sandbox-effective-allowlist` rebasada sobre `feat/sandbox-landlock-fail-closed` @ `93d437d` (que ya lleva los 9 arreglos de CodeRabbit y el fix del test del runner). Rebase **sin conflictos**: los commits de este slice tocan el array, las deny-lists y ficheros nuevos; los de #64 tocan el TOCTOU del aplicador, la sanitizacion del diagnostico y los fixtures. Verificado tras el rebase: `zig build test-sandbox-allowlist` **11/11** · `test-sandbox-fail-closed` **15/15** (con los arreglos de CodeRabbit) · `test-embedded` **226/226** · gate §10 exit 0. El array conserva la auditoria (360 - 3 de io_uring = 357 entradas, 424 seguido de 428) y las dos deny-lists siguen con la lista negra completa.

**L12** (2026-12-06) — **PR de este slice (apilado).** Base: `feat/sandbox-landlock-fail-closed` (no `main`): mientras #64 no este mergeada, un PR a `main` desde esta rama incluiria tambien el diff de #64 y ocultaria el de #65. Cuando #64 entre en `main`, la base de este PR pasa a `main` y la rama se rebasa. El PR esta enlazado con la issue #65 (`Closes #65`). Se relanza el **verificador independiente** (el anterior murio por limite de cuota del plan, L9): es obligatorio por el Risk item 2 y su veredicto se anade a este log antes de cerrar el slice.

**L13** (2026-12-06) — **Verificador independiente (segunda ronda): S1·S2·S3·S4·S5 MET, sin blockers.** Evidencia: S1 — re-derivacion propia del allowlist efectivo → **0 blacklisted y 0 huecos**, y el mapa del kernel muestra `F 304/310/311 → 31` (SIGSYS). S2 — dos probes enjaulados (un `syscall(310)` generico y un `process_vm_readv(getppid(), …)` contra **otro** proceso) mueren con SIGSYS dentro del jail, mientras el control fuera del jail los ALCANZA. S3 — los comentarios por entrada del array desaparecen; ademas el verificador comprobo que los comentarios que QUEDAN en las dos deny-lists nombran la syscall real (19 + 16 entradas, todas correctas). S4 — las dos deny-lists cubren los 13 nombres (10 de la issue + 3 de io_uring). S5 — dentro del jail: `/bin/true` → 0, `/bin/echo PRESERVED` → 0 con stdout `PRESERVED\n`, `/bin/sh -c "echo RAN"` → 0 con `RAN\n`; 22 syscalls legitimas siguen alcanzables. **Prueba cruzada**: el allowlist declarado y el conjunto REALMENTE alcanzado por el kernel coinciden exactamente (354 == 354 en HEAD, 447 == 447 en la base) → la politica declarada y el filtro instalado no se separan. Radio de impacto: 93 numeros cambiados (304/310/311 + 425/426/427 + los 87 huecos) y nada mas. Los 3 probes durables del verificador (`tests/sandbox_allowlist_abi.zig`, `tests/sandbox_allowlist_kernel.zig`, `tests/fixtures/syscall_matrix.zig` + su wiring) quedan commiteados como tests de regresion.

**L14** (2026-12-06) — **CodeRabbit reviso el diff completo del PR (apilado) y dejo 9 hallazgos nuevos: los 9 eran validos y los 9 estan corregidos.** Como el PR #106 apila la #64 sobre la #64, CodeRabbit reviso tambien el codigo de la #64 y encontro defects que la #64 todavia no tenia: (1) **argv sin NUL** — `execve` leia `argv[0]` como cadena C sin terminador (el byte siguiente podia ser distinto de 0) ⇒ ahora hay **una copia NUL-terminada por argumento**, usada tanto para la regla de ejecucion como para `execve`, y un argumento que no cabe o lleva NUL aborta con **127**; (2) `openPath` **truncaba en silencio** un path con NUL embebido ⇒ ahora es **EINVAL** fail-closed; (3) `ApplyReport` **mintia**: una regla fallida se leia como `.absent` ⇒ ahora `RuleState` distingue `.failed` y `.unvisited` y `rule_count` es el declarado; (4) `writeDiagnostic` **descartaba el resultado** del `write(2)` ⇒ ahora reintenta con tope (EINTR → reintenta, write corto → avanza el offset); (5) `wait4` sin retry de EINTR en los tests; (6) T-1 se gateaba por la **version del kernel** en vez de por la capacidad de crear un ruleset ⇒ ahora `canCreateLandlockRuleset()` y las demas usan `canEnforceSandbox()`, todas saltando con `error.SkipZigTest`; (7) T-2 no cruzaba el symlink de directorio; (8) V-R3/V-R4 no comprobaban el path largo; (9) el doc del mapa de codigos decia mas de lo que la garantia. **Politica de fix-forward**: los hallazgos que tocan ficheros de la #64 (argv, perfil, diagnostico, fixtures) se corrigen **en este PR apilado** y aterrizan con el PR dependiente; la #64 conserva el candidato que el review nativo ya aprobo y quemo, sin re-verificar un arbol ya aprobado.

