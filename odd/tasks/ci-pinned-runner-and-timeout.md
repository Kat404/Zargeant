# CI — imagen de runner fijada y techo por job

**Feature**: `ci-pinned-runner-and-timeout` (issue #66)
**Mode**: ODD + Strict TDD (RED→GREEN)
**Source-of-truth priority**: code > este doc. Si el código y el doc discrepan, el código gana y el doc se actualiza.
**Branch**: `ci/pinned-runner-and-timeout` (desde `main` @ `4a2f026`)
**Alcance**: el workflow de CI (`.github/workflows/ci.yml`), el guard que lo vigila (`tests/toolchain_pins.zig`) y la documentacion de la decisión (`AGENTS.md` §10). **Fuera de alcance** (verbatim de la issue): *"Reestructurar el gate o el número de veces que corre la suite"* y el arreglo del sandbox (*"este issue solo elimina el disparador externo"*).
**Runner**: `zig build test-toolchain-pins --summary all` (nuevo guard) + `zig build test-embedded --summary all` + gate `AGENTS.md` §10.

## Goal

Que el gate de CI **no se rompa solo** porque GitHub mueva una etiqueta de imagen, y que níngún job pueda colgarse consumiendo la hora del runner.

## Context

Verbatim de la issue #66:

> El job de CI corre sobre `ubuntu-latest`, una etiqueta flotante. Cuando GitHub actualiza esa imagen, el entorno cambia **sin que el repo cambie** y el gate se rompe solo. Ya pasó: `main` lleva en rojo desde 2026-10-30 por un cambio de imagen, no por un cambio de código.

> No hay `timeout-minutes` en ningún job → el techo efectivo es el default de GitHub (360 min).

La causa ráíz del rojo de octubre ya **esta corregida** (issue #64, PR #104): el diagnóstico fail-closed permitio medir en el runner que `/usr/bin/cat` es un symlink a `/usr/lib/cargo/bin/coreutils` (fuera del árbol concedido) y que Landlock engancha la regla al inode final. Ese fix **también** demostro que el runner actual ejecuta la suite en verde. Este issue deja de depender de la imagen flotante.

## Specs

### S1 — Ninguna etiqueta de runner flotante

Verbatim: *"Ningún `runs-on` del workflow usa una etiqueta flotante."*

### S2 — Cada job declara `timeout-minutes`

Verbatim: *"Cada job declara `timeout-minutes`."*

### S3 — Un guard falla si vuelve una etiqueta flotante

Verbatim: *"Un guard (test o paso de CI) falla si alguien vuelve a poner `ubuntu-latest` — en la línea de `tests/toolchain_pins.zig`, que ya pinea versiones."*

### S4 — La decisión esta documentada

Verbatim: *"Documentar en `AGENTS.md` §10 (o en el `## Log` del feature doc) **por qué** la imagen está fijada y cómo se actualiza (es una decisión de entorno, no un detalle cosmético)."*

## Tasks

| # | Specs | Cambio | Ruta | Riesgo | Commit |
|---|---|---|---|---|---|
| T-1 | S3 | Guard nuevo en `tests/toolchain_pins.zig`: ninguna etiqueta flotante y un `timeout-minutes` por job (RED primero) | `tests/toolchain_pins.zig` | item 5 | pendiente |
| T-2 | S1, S2 | Workflow: `ubuntu-24.04` explícito en los dos jobs + `timeout-minutes` por job | `.github/workflows/ci.yml` | item 5 | pendiente |
| T-3 | S4 | Documentar **por que** la imagen esta fijada y **como** se actualiza | `AGENTS.md` | none | pendiente |
| T-4 | — | Cierre: Log + commit final (lo hace el padre) | `odd/tasks/` | none | pendiente |

**Riesgo**: item 5 (delivery or environment: CI). **Verificador independiente obligatorio** después de los checks propios, además del review nativo RDD.

**Trigger de writer**: T-1..T-3 son **una sola unidad de comportamiento** (una imagen fijada y vigilada) → un único writer o inline; nunca dos en paralelo. Razon de la delegacion: ninguna; el padre lo hace inline (cambio pequeno y entendido, ~20 lineas).

## Log

**L1** (2026-12-07, verbatim del usuario) — "Mergea el #104 y #106 si es que ya no hay más comentarios de CodeRabbit (o de CI) por corregir y sigue procediendo mediante question tool" — y la decisión que abrio este slice: *"Abrir las 3 advisories y seguir con #66 (Recomendado)"*.

**L2** (2026-12-07) — Las 3 advisories del verificador se abrieron como issues del roadmap antes de este slice: **#107** (`438 pidfd_getfd` roba un fd de otro proceso), **#108** (la API moderna de mount y `clone3(CLONE_NEWUSER)` llegan a lo mismo que `mount`/`unshare` denegados) y **#109** (`allowed_net_endpoints` se declara pero nunca se consume: la red saliente no esta restringida). Con eso, el roadmap tiene 41 issues y este slice es la **#66**.

**L3** (2026-12-07) — **RED del guard (antes de tocar el workflow)**: `zig build test-toolchain-pins --summary all` → `9 passed; 0 skipped; 1 failed` con `[S7] .github/workflows/ci.yml uses the floating runner tag 'ubuntu-latest'` → `FAIL (FloatingRunnerTag)`. Ojo: la primera versión del guard buscaba la etiqueta en **todo** el fichero, así que también la encontraba en el **comentario** que la nombra; el guard definitivo solo mira las lineas que **declaran** el runner (`runs-on:` o `os: [`), que es donde la etiqueta flotante es mortal. **GREEN**: `All 10 tests passed` tras fijar `os: [ubuntu-24.04]` y `runs-on: ubuntu-24.04` y anadir `timeout-minutes` (30 al job `test`, que corre la suite tres veces, y 10 al job `strict-tdd`, que es un grep). **Dientes probados por mutacion**: con `os: [ubuntu-latest]` de vuelta el guard falla con `[S7] .github/workflows/ci.yml:31 declares the floating runner tag 'ubuntu-latest'` → `FAIL (FloatingRunnerTag)`; restaurado, vuelve a `All 10 tests passed`. La segunda mitad del guard (un `timeout-minutes` por job) se cuenta contra el número de `runs-on:` del workflow: el base tiene 2 jobs y 0 timeouts, así que también falla sin la implementacion.

**L4** (2026-12-07) — **Verificador independiente (`gentle-ai-verify`): S1..S4 MET, sin blockers, con 6 avisos.** El verificador midio con PyYAML (sin depender del helper del cambio): el YAML es valido, 2 jobs (`test`, `strict-tdd`), `test` con `runs-on=${{ matrix.os }}` y `os=['ubuntu-24.04']`, `strict-tdd` con `runs-on: ubuntu-24.04`; 2 jobs con `timeout-minutes` (30 y 10) frente a 0 en la base; el guard corre en el CI (el `setCwd(b.path("."))` del build hace que `zig build verify` — el comando exacto del job `test` — lo ejecute, y lo midio en **236 s**, o sea que `timeout-minutes: 30` tiene ~7x de margen). **Avisos y como se resolvieron**: (A1) **el guard solo miraba la MISMA linea que `runs-on:`/`os: [`**, así que una matriz en **estilo bloque** (`os:` + `- ubuntu-latest`), que es YAML valido y si decide donde corre el job, pasaba el guard ⇒ **S1 se podia violar con la gate en verde**. El guard ahora recoge las tres formas de declaracion (flujo, bloque y `runs-on:` literal) y salta las lineas de comentario ⇒ **cerrado**, y el verificador lo reprodujo con su propia mutacion. (A2) `### 10.1` estaba **antes** de `## 10.` ⇒ se renderizaba como subseccion de §9 ⇒ movida al final de §10. (A3) el comentario del workflow pedia editar también el guard, pero el guard es **agnostico de versión** (solo prohibe las etiquetas flotantes) ⇒ comentario corregido. (A4) los tres errores nuevos no estaban en el `GuardError` explícito del fichero ⇒ añadidos. (A5) el conteo de jobs por ocurrencias de `"runs-on:"` era sensible a comentarios y no contaba un job declarado con `uses:` ⇒ ahora se parsean los **jobs por bloque** (clave a dos espacios bajo `jobs:`) y se exige el timeout **de cada** job. (A6) seis sitios seguian describiendo la imagen como `ubuntu-latest` (ficheros de `src/`, `tests/`, `build.zig` y `docs/`) ⇒ actualizados a `ubuntu-24.04`.
**Dientes del guard, verificados por mutacion (el propio padre, sobre el fichero del repo, restaurado después)**: sin mutacion → `All 10 tests passed` · `os: [ubuntu-latest]` → `FAIL (FloatingRunnerTag)` · `runs-on: ubuntu-latest` → `FAIL (FloatingRunnerTag)` · **matriz en estilo bloque** → `FAIL (FloatingRunnerTag)` · la etiqueta solo en un comentario → `All 10 tests passed` (sin falso positivo) · sin `timeout-minutes` → `FAIL (JobWithoutTimeout)` · el workflow de la base → `FAIL (FloatingRunnerTag)`.
**Decisión del padre sobre los probes durables del verificador**: el verificador entrego un fichero de test nuevo (`tests/ci_runner_pin.zig`, 4 tests) con las mismas comprobaciones. **No se anade como fichero paralelo**: el guard del slice ya vive en `tests/toolchain_pins.zig` (donde la issue pide el guard) y ahora cubre esos casos con más fuerza (estilo bloque, timeout por job, conjunto de errores explícito). Anadir un segundo fichero con la misma politica duplicaria el guard que este slice existe para unificar.

**L5** (2026-12-07) — **Review nativo RDD de este slice: correction_required y luegoTransaction atascada por un defecto del proveedor; slice cerrado con la evidencia disponible.** Consentimiento concedido; transaccion `review-ff476f3048acf96e`, 4 lentes (risk · resilience · readability · reliability) y `correction_budget=147`. Las 4 lentes准入: la de fiabilidad levanto **3 CRITICAL** sobre el guard S7 recien escrito (un `timeout-minutes` **de paso** satisfacia el del job; una clave de job con comentario no se registraba; y solo se comparaba el valor **exacto**, asi que una etiqueta con texto extra escapaba) y las otras tres anadieron avisos de legibilidad y resiliencia. El **refuter corroboró los 3**. **Correccion acotada aplicada** (30 lineas de las 147 ofrecidas): la comprobacion de la etiqueta flotante **deja de parsear YAML** (la etiqueta esta prohibida **en todo el fichero**, asi que toda forma queda cubierta) y el conteo de timeouts pasa a ser **por job y en el nivel del job** (el nivel se deduce de la indentacion bajo `jobs:`, las claves se reconocen tras quitar el comentario, y solo cuenta un timeout **del job**, no de un paso), ademas de **fallar cerrado** si no se lee ningun job, si un job no tiene techo o si hay mas jobs de los que el guard acepta. El **validador dirigido dio veredicto APROBADO tres veces** (criterio original cumplido + sin regresion, con la evidencia leida del arbol congelado por la ruta sancionada), pero **las tres capturas fueron rechazadas por el transporte** (`output_refused (cause: role_capture_failed)` y `provider_failed`): es el defecto canonico **#4972**, reportado como ocurrencia. La declinacion capturada quedo `stale` (la correccion movio el arbol) y la via manual (`capture-validation --input`) **no existe para el runtime OpenCode**, asi que, **con la autorizacion del mantenedor**, se libero la transicion con `gentle-ai review abandon` (binding de 8 lineas leido y aprobado por el humano; la transicion pasa a la **cuarentena auditada**, no se borra nada). **Estado final del slice**: la evidencia lo sostienen el **verificador independiente (S1..S4 met, sin blockers)**, el **validador dirigido (aprobado x3, sin registro del proveedor)**, el **CI del runner en verde** y **CodeRabbit en verde**; el **review nativo no dejo recibo** por el defecto del proveedor, ya reportado.

**L6** (2026-12-07) — **La imagen fijada destapo un hueco real en el allowlist del sandbox (la #65), y queda corregido aqui.** Con el runner en `ubuntu-24.04` (kernel 6.8) el guard del ABI **ahora si encuentra el header** (la ruta `/usr/include/x86_64-linux-gnu/asm/unistd_64.h`, que es donde lo tiene el runner) y fallo con `effective allowlist entry 335 is an ABI HOLE`. Contrastando con la fuente del kernel (`arch/x86/entry/syscalls/syscall_64.tbl` de v6.8 y de v5.13) el allowlist traia **17 numeros que no existen en la ABI de 5.13** (el minimo del README): `335` y `336` (los mas nuevos, de kernel 7.x), `443` (`quotactl_fd`, 6.5) y `447..460` (5.14+). **Regla aplicada**: el allowlist contiene **solo las syscalls asignadas en el kernel mas antiguo soportado (5.13)**, asi la politica es **identica en cualquier host soportado** en vez de depender de los headers del kernel; una syscall que solo existe en un kernel mas nuevo no se permite (fail-closed). Con la regla, el allowlist baja de 357 a **340** entradas, y el guard del ABI deja de depender de la version de headers del host: pasa en el runner (6.8) y en mi maquina (7.3) por la misma razon. Nota: `335`/`336` no son un agujero *permanente* (son syscalls reales en 7.x), pero una lista estatica no puede depender de la version del kernel sin volverse no determinista.
