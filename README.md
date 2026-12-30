# Hemera — Persistent Agent Execution Infrastructure

> **A persistent actor kernel for long-lived AI agents and tool workloads.**
> Single binary · durable state · crash recovery · polyglot adapters · process-class isolation · sub-10 ms actor runs.

![Status](https://img.shields.io/badge/status-prototype%20(Hemera%200.1)-blue)
![Language](https://img.shields.io/badge/core-Blood%200.0.27-purple)
![Platforms](https://img.shields.io/badge/platforms-Linux%20%7C%20Windows%20%7C%20macOS%20(compat)-lightgrey)
![Tests](https://img.shields.io/badge/tests-602%20checks%20green-brightgreen)
![Throughput](https://img.shields.io/badge/10k%20events-8.4%20ms%20(1.19M%20ev%2Fs)-success)
![License](https://img.shields.io/badge/license-blueprint%20%2B%20prototype-informational)

---

## En 60 segundos

**Hemera** mantiene actores persistentes: agentes, herramientas o workers que sobreviven a suspensión, reinicios y `kill -9`, con estado durable y recuperación exacta de secuencia (`seq`). Está escrito en **Blood** (un solo binario ~1.5 MB), corre en Linux y Windows, habla JSON-RPC por UDS/TCP y ejecuta adaptadores políglotas (Python, cualquier proceso vía AAP) dentro de un sandbox de procesos.

- **10.000 eventos durables en 8,4 ms** (1,19M ev/s) con un actor built-in; 57,4 ms warm con un adaptador Python real (174k ev/s).
- **Rust ≈ Blood** en cómputo nativo (1,16–1,20 ms en 10k sync); Python 3,4–4,2 ms; Node.js 3,7–7,5 ms.
- **~45× más rápido por ejecución** que un contenedor Docker por actor (374 ms → 8,4 ms), y **3,3× más rápido** que Python-en-Docker en arranque frío sandboxeado.
- **Recuperación verificada**: 117/117 checks de crash (`kill -9` a mitad de run, replay sin pérdida ni duplicados); 149/149 integración; 130/130 sandbox Linux; 27/27 Windows + 28/28 sandbox Windows + AppContainer 5/5.
- **Límites honestos**: F3 (memoria completa tipo CRIU) bloqueado por entorno; macOS sin probar en hardware Apple; OCI images/volúmenes de contenedor no implementados (sin root/runtime OCI aquí); HA con lease/fencing POSIX + failover manual, sin consenso distribuido.

**TL;DR (English):** Hemera is a local-first, single-binary persistent actor kernel. 10k durable events in **8.4 ms** (1.19M ev/s) on Linux, crash-safe (`kill -9` verified), with polyglot sandboxed adapters, timers, outbox/DLQ, OIDC/TLS, streaming RPC, content-addressed dedupe, replication and POSIX leader-lease fencing. Rust-class native speed, Docker-class isolation limits documented honestly.

---

## Tabla de contenidos

1. [¿Para qué sirve? — intenciones de uso](#-para-qué-sirve--intenciones-de-uso)
2. [Arquitectura en un vistazo](#-arquitectura-en-un-vistazo)
3. [Ciclo de vida de un actor](#-ciclo-de-vida-de-un-actor)
4. [Quickstart](#-quickstart)
5. [Benchmarks finales con gráficos](#-benchmarks-finales-con-gráficos)
6. [Características implementadas](#-características-implementadas)
7. [Fidelidad F0–F3](#-fidelidad-f0f3)
8. [Aislamiento y sandbox](#-aislamiento-y-sandbox)
9. [Verificación y evidencia](#-verificación-y-evidencia)
10. [Límites honestos y bloqueos verificados](#-límites-honestos-y-bloqueos-verificados)
11. [Mapa del repositorio](#-mapa-del-repositorio)
12. [Documentación y evidencia](#-documentación-y-evidencia)

---

## 🎯 ¿Para qué sirve? — intenciones de uso

### Casos de uso ideales

| Intención | Por qué Hemera encaja | Ejemplo concreto |
|---|---|---|
| **Agentes de código de larga vida** | El actor sobrevive entre turnos; estado durable y workspace propio; `kill -9` no rompe nada | Sesión de agente que mantiene plan, archivos y progreso durante horas/días |
| **Servidores MCP y tool agents** | Muchas herramientas = muchos actores con estado aislado y bajo costo de wake (~0,26 ms) | 100 herramientas MCP como actores con contadores/notas/colas propias |
| **Workflows locales-first / edge** | Un binario, sin dependencias, sin Kubernetes; SQLite/JVM/Node no necesarios | Pipeline local de ingesta + agentes en un portátil o VM pequeña |
| **Adaptadores políglotas con sandbox** | Procesos Python/C/Go/Node hablando AAP sobre stdio, aislados con `hemesandbox` (Linux) o Job Object/AppContainer (Windows) | Worker Python de ML/enriquecimiento con pool caliente (57 ms warm / 10k eventos) |
| **Muchos actores pequeños e idle** | Daemon RSS bajo (~MiB), cientos/miles de actores suspendidos sin costo de cómputo | 1.000 agentes dormidos esperando un evento |

### Cuándo NO usar Hemera (todavía)

- **Multi-tenancy hostil a nivel VM/OCI**: Docker/Kata/Firecracker/gVisor ofrecen rootfs aislado, imágenes OCI, cuotas de CPU/IO y redes definidas; Hemera es aislamiento *process-class*.
- **Snapshots de memoria completa F3** (heap, fds, sockets): requiere CRIU/root o microVM/gVisor; hoy Hemera ofrece F0–F2 cooperativo.
- **Clúster grande con consenso**: hay replicación async primario→standby, lease/fencing POSIX y failover automático de lease, pero no Raft/Paxos multi-máquina.
- **Cómputo paralelo pesado**: Hemera serializa runs por daemon; para CPU-bound paralelo usa workers/rayon/Ray.
- **Producción endurecida**: Blood 0.0.27 es pre-alpha (rompe sintaxis entre versiones); el propio runtime está en grado prototipo con 350+ checks.

### Personalidades de usuario

- **Desarrollador de agentes** que quiere estado persistente sin montar Temporal/Redis/Postgres.
- **Ingeniero de plataformas** que quiere un runtime local mínimo con métricas Prometheus, `doctor`, TLS/OIDC y sandbox.
- **Investigador de sistemas** interesado en un kernel de actores escrito en Blood con contratos de fidelidad explícitos.

---

## 🧭 Arquitectura en un vistazo

```mermaid
flowchart LR
    subgraph Clients["Clientes"]
        CLI["hemera CLI"]
        TLS["Cliente TLS :tls.addr"]
        HA["Standby / RPC replica"]
    end

    subgraph Daemon["hemerad (Blood, single binary)"]
        RPC["JSON-RPC\nUDS peer-UID | TCP+token\nAuth token / OIDC JWT\nStreaming chunked"]
        SCHED["Actor lifecycle\nrun / run-all\nTimers / tick"]
        GATE["Fidelity gate\nF0/F1/F2"]
        AUTH["Auth\nstatic token\nEdDSA / RS256 JWKS"]
        HA2["HA\nreplica.log\nE_NOT_LEADER"]
    end

    subgraph Execution["Ejecución"]
        B["Builtin actors\nnotes · counter · echo"]
        SB["hemesandbox\nLinux: ns+seccomp+Landlock+cgroup\nWindows: Job · AppContainer opt-in"]
        PA["Proceso adapter\nAAP v1 (Python, etc.)"]
        BR["Adapter pool broker\nwarm workers · timers\ntimers · JWKS · TLS · replication"]
    end

    subgraph Storage["Durabilidad"]
        M["meta.json\nsnapshot atómico"]
        J["journal.log\ncommit seq + fsync"]
        MB["mailbox.log\neventos durables"]
        BLOB["blobs/<sha256>\ndedupe de estado"]
        AUX["timers.json\noutbox.log · dlq.log\nworkspace/"]
    end

    CLI --> RPC
    TLS --> BR --> RPC
    HA --> RPC
    RPC --> AUTH --> HA2 --> SCHED
    SCHED --> GATE
    GATE --> B
    GATE --> SB --> PA
    GATE -. pool .-> BR
    SCHED --> M & J & MB
    B --> BLOB & AUX
    BR -. eventos durables .-> MB
```

### Flujo de commit

```mermaid
sequenceDiagram
    participant C as Cliente (CLI/RPC)
    participant D as hemerad
    participant A as Actor (builtin o adapter)
    participant S as Store durable

    C->>D: actor.send-batch (eventos)
    D->>S: next_seq snapshot + mailbox.log + fsync
    D-->>C: queued N
    C->>D: actor.run / run-all
    D->>S: load meta + mailbox
    D->>A: restore(state) + deliver_batch
    A-->>D: ack_batch(state, reply, effects)
    D->>S: journal.log commit + fsync (1 por run)
    D->>S: meta.json atómico (temp+rename)
    D->>S: blobs[sha256] (estado >4 KiB) + outbox/workspace
    D-->>C: RunResult (wake/checkpoint/processed)
```

> **Clave:** un `run` hace **un solo fsync de journal** y un snapshot atómico (no un commit síncrono por evento); el estado grande se deduplica por SHA-256 en `blobs/` y el journal se trunca tras snapshot grande (GC con `hemera gc`).

---

## 🔄 Ciclo de vida de un actor

```mermaid
stateDiagram-v2
    [*] --> SUSPENDED: actor.create
    SUSPENDED --> RUNNING: actor.run / actor.resume (hay eventos)
    RUNNING --> SUSPENDED: éxito → checkpoint (generation)
    RUNNING --> SUSPENDED: error de adapter → record_error (evento queda pendiente)
    SUSPENDED --> SUSPENDED: actor.suspend / actor.inspect
    RUNNING --> SUSPENDED: crash del daemon → recover_actors al arrancar
    SUSPENDED --> [*]: actor.delete

    note right of SUSPENDED
      Estado durable: meta.json + journal
      Mailbox: eventos con seq monotónica
      Reintento: eventos > last_processed_seq
    end note
```

### Pares de comandos clave

```bash
# Crear actor built-in y procesar eventos en lote
hemera actor create pedidos --adapter builtin:notes
hemera actor send-batch pedidos --file eventos.tsv      # kind<TAB>payload
hemera actor run pedidos --json

# 100 actores en una llamada + run-all + métricas
hemera actors create-batch worker --count 100 --adapter builtin:counter
hemera actors send-batch eventos-multi.tsv
hemera run-all --json
hemera workers list && hemera metrics
```

---

## ⚡ Quickstart

```bash
# 1. Build (Linux/WSL)
cd hemera
bash scripts/build.sh            # blood build + bin/hemesandbox + bin/hemepool
# Windows:
# pwsh -File scripts/build_windows.ps1 -BloodDir <blood> -LlvmBin <llvm>

# 2. Daemon + actor
./hemera --root /tmp/demo init
./hemera --root /tmp/demo daemon &
./hemera --root /tmp/demo actor create notes --adapter builtin:notes
printf 'add\t{"text":"hola hemera"}\n' > /tmp/ev.tsv
./hemera --root /tmp/demo actor send-batch notes --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run notes --json

# 3. Adaptador Python sandboxeado (AAP)
./hemera --root /tmp/demo actor create py --adapter process \
  --command "python3 $PWD/adapters/python_adapter.py" --fidelity process
./hemera --root /tmp/demo actor send-batch py --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run py --json

# 4. Extensiones
./hemera --root /tmp/demo actor schedule notes --delay-ms 500 --kind timer --payload '{}'
./hemera --root /tmp/demo tick --run
./hemera --root /tmp/demo gc
./hemera --root /tmp/demo doctor
```

Requisitos: Linux (WSL2 Ubuntu 24.04 probado) o Windows 11 con Visual Studio Build Tools + LLVM/Clang; Blood 0.0.27 (`~/blood`). No hay dependencias de runtime más allá de libc y los helpers C incluidos.

---

## 📊 Benchmarks finales con gráficos

Todos los datos son de ejecuciones reales en un Intel Core Ultra 7 155U (14 CPUs lógicas), WSL2 Ubuntu 24.04 (kernel 6.6.87.2) y Windows 11; benchmarks reproducibles con los scripts incluidos. El host es compartido: cifras direccionales, no publicación formal.

### 1) Blood vs Rust vs Python vs Node.js — mismo kernel de actor (10k eventos sync)

Mismo workload en los 4 lenguajes: leer TSV, aplicar counter/notes, JSON compacto, append a `journal.log` + `fdatasync`, snapshot atómico `meta.json`. Inner p50 en milisegundos (menor = mejor).

```mermaid
xychart-beta
    title "Kernel de actor 10k eventos sync (inner p50, ms)"
    x-axis ["Blood", "Rust", "Python", "Node.js"]
    y-axis "ms" 0 --> 8
    bar [1.201, 1.163, 3.651, 3.709]
```

```text
counter 10k sync, inner p50 (ms)
Blood   ██ 1.201   (~8.3M ev/s)
Rust    ██ 1.163   (~8.6M ev/s)
Python  ███████ 3.651  (~2.7M ev/s)
Node.js ███████ 3.709  (~2.7M ev/s)

notes 140 KB 10k sync, inner p50 (ms)
Blood   ██ 1.632   (~6.1M ev/s)
Rust    ██ 1.530   (~6.5M ev/s)
Python  ████████ 4.219 (~2.4M ev/s)
Node.js ██████████████ 7.521 (~1.3M ev/s)
```

| 10k eventos (inner p50 / outer p50) | **Blood 0.0.27** | **Rust 1.101** | **Python 3.12** | **Node.js v22** |
|---|---:|---:|---:|---:|
| counter sync | **1.201 / 1.87 ms** | **1.163 / 1.88 ms** | 3.651 / 40.80 ms | 3.709 / 35.75 ms |
| counter nosync | **0.067 / 0.56 ms** | 0.079 / 0.61 ms | 1.802 / 37.54 ms | 1.897 / 34.46 ms |
| notes sync | 1.632 / 2.30 ms | **1.530 / 2.36 ms** | 4.219 / 42.42 ms | 7.521 / 41.37 ms |
| notes nosync | **0.314 / 0.90 ms** | 0.325 / 0.95 ms | 2.333 / 38.11 ms | 5.479 / 38.85 ms |

| 100k eventos (inner p50) | **Blood** | **Rust** | **Python** | **Node.js** |
|---|---:|---:|---:|---:|
| counter sync | 1.524 ms | **1.513 ms** | 19.811 ms | 6.205 ms |
| counter nosync | **0.417 ms** | 0.510 ms | 17.471 ms | 4.675 ms |
| notes sync | 5.745 ms | **4.912 ms** | 27.782 ms | 29.620 ms |
| notes nosync | 2.881 ms | **2.642 ms** | 23.159 ms | 26.184 ms |

**Build / binario / arranque (10k sync):**

| Métrica | Blood | Rust | Python | Node.js |
|---|---:|---:|---:|---:|
| Build | 1.375 s | **602 ms** | 0 ms | 0 ms (interpretado) |
| Binario | **252 KB** | 361 KB | 1,9 KB script (+ intérprete) | 0 (script + Node 22) |
| Startup (outer − inner p50) | **0.49–0.69 ms** | 0.54–0.85 ms | 35.7–38.3 ms | ~31–34 ms |

**Lectura:** Blood y Rust están en la misma liga nativa (±5–17% según workload); Blood gana `counter nosync` 10k/100k, Rust gana timelines de `notes` y build; ambos son **~2,3–6,2× más rápidos que Python** en kernel a 10k y **~3,5–13×** a 100k, y **~20–45×** contando arranque. Node.js es competitivo con Python en `counter` y ~4,6× más lento que Blood en `notes` 10k; su outer wall (~36 ms) lo hace ~19× más lento que Blood/Rust en procesos de un solo tiro.

Fuentes: `hemera/tests/BLOOD_VS_RUST_VS_PYTHON.md`, `hemera/tests/bench-languages-linux.json`, `scripts/bench_languages.py`.

### 2) Hemera vs Node.js vs Docker — runtime completo (10k eventos durables)

```mermaid
xychart-beta
    title "10k eventos durables, wall time p50 (ms) — menor = mejor"
    x-axis ["Hemera Linux\n(actor run)", "Hemera Windows\n(actor run)", "Node kernel\n(outer)", "Docker\n(durable run)"]
    y-axis "ms" 0 --> 400
    bar [8.4, 20.2, 35.75, 373.8]
```

```text
Tiempo pared para 10k eventos durables (escala logarítmica visual)
Hemera Linux    ▌ 8.4 ms          (1.19M ev/s; send 16.9 ms)
Hemera Windows  █ 20.2 ms         (496k ev/s)
Node outer      ██ 35.8 ms        (kernel 3.7 ms + ~32 ms startup)
Docker durable  ██████████████████████████████████████████████ 373.8 ms
```

| Runtime / workload 10k | Tiempo | Throughput / notas |
|---|---:|---|
| **Hemera Linux** counter run | **8.4 ms** (send 16.9 ms) | **1.194.675 ev/s**; wake 267 µs, checkpoint 3,0 ms |
| **Hemera Linux** notes 140 KB run | **11.7 ms** (send 19.2 ms) | **851.956 ev/s** |
| **Hemera Windows** counter / notes | **20.2 / 24.0 ms** | 496k / 416k ev/s |
| **Hemera** adapter Python 10k cold / warm (Linux) | **126.1 / 57.4 ms** | 79.3k / **174.2k ev/s** |
| **Hemera** adapter Python 10k cold / warm (Windows) | **211.5 / 93.1 ms** | 47.3k / **107.5k ev/s** |
| Node.js v22 kernel counter (inner / outer) | 3.71 / 35.75 ms | 2.70M ev/s compute; 1 proceso por tarea |
| Node.js v22 kernel notes (inner / outer) | 7.52 / 41.37 ms | 1.33M ev/s compute |
| Docker `alpine:3.20 true` (warm, `--network none`) | **362.5 ms p50** / 388.3 p95 | baseline contenedor-por-run |
| Docker `alpine` durable state append+sync | **373.8 ms p50** / 436.0 p95 | contenedor-por-evento/run |
| Docker `python:3.12-alpine` cold | **416.7 ms p50** / 459.6 p95 | sandbox políglota frío |

**Ratios clave:**

- **Hemera vs Node.js:** Hemera completa un run durable de 10k en 8,4 ms vs 35,8 ms de lanzar Node (~**4,3× más rápido end-to-end**) y solo tarda **2,3×** más que el cómputo puro de Node (3,7 ms) añadiendo daemon, RPC, mailbox, recovery y snapshot. En notas: 11,7 ms vs 7,5 ms inner / 41,4 ms outer.
- **Hemera vs Docker:** **~45× más rápido por run** (8,4 vs 373,8 ms). Si se usara un contenedor por evento, 10k eventos costarían ~**3.738 s** extrapolados vs **8,4 ms** de Hemera (~445.000× en esa política).
- **Sandbox políglota frío:** Hemera Python adapter **126 ms Linux / 211 ms Windows** vs Python-en-Docker **417 ms** → **3,3× / 2,0× más rápido**; con pool caliente Linux baja a **57,4 ms** para 10k eventos.
- **Trade-off:** Docker gana en OCI/imágenes, rootfs completo, volúmenes y política de red; Hemera gana en latencia/throughput de actores durables pequeños con aislamiento process-class. Node.js no tiene aislamiento ni persistencia de actor.

**Caveats:** Docker se midió en el host Windows con Docker Desktop (backend WSL2) mientras Hemera/Node Linux corren en WSL2; comparación direccional. El estado dentro del contenedor es efímero y sin volumen host (Docker sale favorecido). Fuentes: `hemera/tests/HEMERA_VS_NODE_DOCKER.md`, `tests/bench-runtimes-linux.json`, `tests/bench-docker-windows.json`, `scripts/bench_node_runtimes.py`, `scripts/bench_docker_windows.py`.

---

## ✅ Características implementadas

| Capacidad | Estado | Detalle breve |
|---|---|---|
| **Actor lifecycle** | ✅ | `init`, `create/list/inspect/send/send-batch/run/resume/suspend/delete`, `run-all`, batch create/send, `workers list`, `metrics`, `doctor` |
| **Durabilidad crash-safe** | ✅ | Journal append-only + fsync por run, snapshot atómico, mailbox durable con `seq`, recuperación de `RUNNING`, dedupe exactly-once para estado determinista |
| **Builtins nativos** | ✅ | `builtin:notes`, `builtin:counter`, `builtin:echo`; `apply_batch` O(N) |
| **Adaptadores políglotas** | ✅ | AAP v1 stdio JSON-lines; `hello`/`deliver_batch`/`ack_batch`; adapter Python de referencia; `emit` → outbox |
| **Warm adapter pool** | ✅ | Broker + shim nativo (`hemepool` Linux, `hemepool.exe` Windows); workers sandboxeados reutilizados; wake warm Linux ~1,5 ms, Windows ~15–18 ms |
| **Fidelidad** | ✅ F0–F2 | `logical`, `workspace`, `process` cooperativo; F3 `memory` falla/degrada explícitamente |
| **Timers durables** | ✅ | `actor schedule`, `timers.json`, `tick`, `run-all`; disparo en background por broker aun con daemon idle |
| **Outbox / effects** | ✅ | `emit` durable en `outbox.log` con ids monótonos, at-least-once; `actor outbox [--clear]` |
| **DLQ** | ✅ | `actor deadletter` mueve pendientes fallidos a `dlq.log`; `actor dlq [--clear]` |
| **Streaming** | ✅ | Requests y replies >256 KiB chunked (`__HEMERA_CHUNKED__`), >300 KB verificados |
| **Auth / OIDC / TLS** | ✅ | Token estático, JWT EdDSA y RS256 con JWKS discovery (`jwks_uri`), TLS 1.2+ front (`tls.json`) |
| **Aislamiento Linux** | ✅ process-class | user/mount/pid/net/uts/ipc namespaces, seccomp allowlist, rlimits, Landlock write-jail + read-jail allowlist, volúmenes `--volume`/`--volume-ro`, cgroup v2 memory/pids |
| **Aislamiento Windows** | ✅ proces-class | Job Objects (memoria/procesos/CPU, kill-on-close, watchdog); AppContainer filesystem jail opt-in verificado (`--appcontainer`) |
| **Replicación / HA** | ✅ POSIX | `replica.addr` → `repl.log` async a standby, `replica status`; `ha.json` flock leader lease + fencing term + auto-promoción + `E_NOT_LEADER` |
| **Dedupe de estado** | ✅ | Blobs SHA-256 content-addressed para estados >4 KiB; `hemera gc` recolecta blobs sin referencia |
| **MacOS** | ⚠️ compat | UDS + spawn directo sin sandbox; sin hardware Apple para verificar |
| **Persistencia de estado** | ✅ | `meta.json` + `journal.log` + `mailbox.log` + `blobs/` + `workspace/`; ~281 KB para 10k notas (140 KB blob + 140 KB workspace) |

### API CLI y RPC (resumen)

```text
hemera [--root DIR] [--json] <command>
  init | daemon [--allow-trusted] | version | doctor | ping
  actor create <name> [-f file.json | --adapter A --command C ...]
  actor list | inspect | send | send-batch <file> | run | resume | suspend | delete
  actor schedule <name> --delay-ms N [--kind K] [--payload P]
  actor timers <name> | actor outbox <name> [--clear] | actor dlq <name> [--clear]
  actor deadletter <name>
  actors create-batch <prefix> --count N [--adapter A]
  actors send-batch <file>          (actor<TAB>kind<TAB>payload)
  run-all | tick [--run] | gc | replica status | workers list | metrics
```

Todos los comandos tienen equivalente JSON-RPC (`actor.*`, `actors.*`, `replication.status`, `admin.gc`, `metrics`, `doctor`, `workers.list`, `ping`). Referencia completa: [`hemera/docs/REFERENCE.md`](hemera/docs/REFERENCE.md).

---

## 🪜 Fidelidad F0–F3

| Nivel | Nombre | Qué sobrevive | Hemera 0.1 | Verificación |
|---|---|---|---|---|
| **F0** | logical | Estado serializado del actor | ✅ builtins y adapters AAP | `fidelity logica` en docs/tests |
| **F1** | workspace | F0 + archivos del workspace | ✅ `meta.json` + `workspace/` | tests de notes/workspace + crash |
| **F2** | process (cooperativo) | F1 + estado serializable del proceso vía `quiesce/restore` (sin heap/fds) | ✅ builtins y AAP process | `fidelity process`, `degraded=0`, resume tras `kill -9` (advanced 31/31) |
| **F3** | memory | Heap, file descriptors, sockets, trabajo en vuelo | ❌ **bloqueado** | Requiere CRIU/root o VM/gVisor; ausente en este entorno (sin `criu`, `sudo` pide contraseña, sin gVisor/KVM) |

Con `fidelity memory` y `on_degrade=fail`, `run` devuelve `E_ADAPTER` con mensaje explícito y los eventos quedan pendientes; con `notify` degrada a `workspace` e incrementa `degraded_count`.

---

## 🛡️ Aislamiento y sandbox

| Plataforma | Tecnología | Qué bloquea / garantiza | Huecos honestos |
|---|---|---|---|
| **Linux** | `hemesandbox` | namespaces user/mount/pid/net/uts/ipc, uid/gid maps, `no_new_privs`, caps drop, seccomp allowlist x86-64, rlimits, Landlock write-jail + read-jail allowlist, cgroup v2 `memory.max`/`pids.max`/`oom.group`, `PDEATHSIG` | Lecturas fuera de allowlist bloqueadas solo con read-jail activo (default sí; `HEMERA_READ_JAIL=0` lo apaga); sin imágenes OCI/overlayfs; sin cuotas CPU/IO de cgroup |
| **Windows** | `hemesandbox.exe` | Job Objects (memoria job/proceso, procesos activos, CPU time, kill-on-close, watchdog padre), handle-list stdio; `--appcontainer` opt-in con perfil + ACL workspace + `SECURITY_CAPABILITIES` | AppContainer no es default (requiere ACL de lectura/ejecución sobre el intérprete Python; cmd/System32 funciona directo); sin red restringida por política |
| **macOS** | spawn directo | UDS + proceso hijo | Sin sandbox; no verificado en hardware Apple |
| **Docker (referencia)** | contenedor | rootfs completo, OCI, volúmenes, red, cgroups maduros | ~363–374 ms por arranque de contenedor; overhead enorme por actor pequeño |

```mermaid
flowchart TB
    A[Proceso adapter] -->|write fuera de workspace| DENY[❌ EACCES / Access denied]
    A -->|write inside workspace| WS[✅ workspace/]
    A -->|read allowlist / read-jail| OK[✅ allowlist paths]
    A -->|read outside allowlist| DENY
    A -->|write volumen rw| VOL[✅ --volume path]
    A -->|write volumen ro| DENY
    A -->|memoria > cgroup/Job| OOM[💥 OOM / limit]
```

`hemesandbox` se construye con el resto (`scripts/build.sh` → `bin/hemesandbox` Linux y `bin/hemepool`; `scripts/build_windows.ps1` → `bin/hemesandbox.exe` y `bin/hemepool.exe`). Si falta `hemesandbox` en Linux, el runtime falla cerrado salvo `HEMERA_ALLOW_UNSANDBOXED=1` (solo desarrollo).

---

## 🧪 Verificación y evidencia

| Suite | Resultado | Comando |
|---|---:|---|
| Integración Linux | **149 / 149** | `bash hemera/scripts/integration_test.sh` |
| Crash/replay (`kill -9`, exactly-once, lease) | **117 / 117** | `bash hemera/scripts/crash_test.sh` |
| Bench QA Linux | **49 / 49** | `bash hemera/scripts/bench.sh` |
| Sandbox Linux | **130 / 130** | `bash hemera/c/test_sandbox.sh` |
| Read-jail + volúmenes Linux | **14 / 14** | `bash hemera/c/test_read_jail.sh` |
| Advanced (timers, F2/F3, dedupe, streaming, auth, HA, GC) | **31 / 31** | `bash hemera/scripts/test_advanced.sh` |
| TLS + OIDC RS256/JWKS | **9 / 9** | `bash hemera/scripts/test_tls_oidc.sh` |
| Adapter Python AAP | **17 / 17** | `python3 hemera/adapters/test_python_adapter.py` |
| Blood unit tests | **26 / 26** | `blood test` en `hemera/` |
| Windows core | **27 / 27** | `pwsh hemera/scripts/test_windows.ps1` |
| Windows sandbox helper | **28 / 28** | `pwsh hemera/c/test_sandbox_win.ps1` |
| Windows AppContainer jail | **5 / 5** | `pwsh hemera/c/test_appcontainer_win.ps1` |
| Bench 10k Linux + Windows | **todos `correct=true`** | `python3 hemera/scripts/bench_10k.py --label linux --out …` |
| Benchmark kernels Blood/Rust/Python | OK | `scripts/bench_languages.py` |
| Benchmark Node.js | OK | `scripts/bench_node_runtimes.py` |
| Benchmark Docker (Windows host) | OK | `python scripts/bench_docker_windows.py` |

**10k final (durable, todos correctos):**

| Escenario | Linux | Windows |
|---|---:|---:|
| counter run / send | **8,4 ms** / 16,9 ms | 20,2 ms / 37,9 ms |
| notes run / send | **11,7 ms** / 19,2 ms | 24,0 ms / 42,4 ms |
| crash restart | 10,5 ms | 22,4 ms |
| adapter Python cold / warm | **126,1 / 57,4 ms** | 211,5 / 93,1 ms |
| multi 100 actores create / send / run | **21,7 / 270,8 / 102,0 ms** | 170,6 / 387,1 / 338,3 ms |
| notes data dir | **281 KB** (blob 140 KB + workspace 140 KB) | ~282 KB |

Binarios finales: Linux `hemera` 1.472.928 B, `hemesandbox` 40.544 B, `hemepool` 16.960 B; Windows `hemera.exe` 1.461.248 B, `hemesandbox.exe` 150.528 B, `hemepool.exe` 142.336 B.

---

## 🚧 Límites honestos y bloqueos verificados

1. **F3 memoria completa** — requiere CRIU con root o microVM/gVisor; en este entorno no hay `criu`, `sudo` pide contraseña y no hay gVisor. F2 cooperativo sí está implementado y probado.
2. **macOS** — no hay hardware Apple para ejecutar/verificar; queda la ruta de compatibilidad sin sandbox.
3. **OCI images / volúmenes de contenedor** — no implementado: no hay `docker/podman/runc/buildah/ctr/nerdctl` dentro de WSL, uid 1000 sin sudo, sin overlayfs/root; los volúmenes Hemera son paths allowlist de Landlock (`--volume`/`--volume-ro`).
4. **HA** — lease POSIX (`flock`) + fencing + auto-promoción de lease y replicación async primario→standby verificados; **no** hay consenso multi-máquina (Raft/Paxos), ni lease HA en Windows, ni fencing de almacenamiento distribuido.
5. **Windows AppContainer** — opt-in (`HEMERA_WIN_APP_CONTAINER=1`); un intérprete Python necesita ACL de lectura/ejecución para el SID AppContainer (requiere admin); binarios System32 funcionan directo.
6. **Blood 0.0.27** — pre-alpha, cambios diarios de sintaxis; runtime en grado prototipo.
7. **Blob GC** — `hemera gc` recolecta blobs sin referencia; no hay GC incremental automático en background.

---

## 🗂️ Mapa del repositorio

```text
HEMERA/
├─ README.md                      ← este documento (visión, uso, benchmarks, límites)
├─ docs/
│  ├─ 01-competitive-landscape.md … 12-blood-validation.md   ← blueprint fase 0
│  ├─ 13-implementation-report.md  ← informe de implementación (§1–21)
│  └─ 14-code-review.md            ← revisión adversarial
└─ hemera/                        ← implementación Blood + C + Python
   ├─ src/
   │  ├─ main.blood / cli.blood / client.blood
   │  ├─ daemon.blood             ← RPC, auth/OIDC, timers, streaming, HA gate
   │  ├─ runtime.blood            ← run builtin/process, AAP, fidelity, pool
   │  ├─ store.blood              ← journal, snapshots, blobs, GC, aux logs
   │  ├─ actors.blood             ← builtins notes/counter/echo + apply_batch
   │  ├─ protocol.blood / util.blood / transport.blood / tests
   ├─ adapters/
   │  ├─ python_adapter.py        ← adapter AAP de referencia (batch, emit)
   │  ├─ adapter_pool.py          ← broker warm pool + timers + JWKS + TLS + HA
   │  └─ test_python_adapter.py
   ├─ c/
   │  ├─ hemesandbox.c + sandbox_*.c   ← sandbox Linux (ns/seccomp/Landlock/cgroup)
   │  ├─ hemepool.c                    ← shim nativo Linux
   │  ├─ hemesandbox_win.c             ← Job Object + AppContainer opt-in
   │  ├─ hemepool_win.c                ← shim nativo Windows
   │  └─ test_sandbox.sh · test_read_jail.sh · test_sandbox_win.ps1 · test_appcontainer_win.ps1
   ├─ scripts/                    ← build.sh, build_windows.ps1, tests, benches
   ├─ tests/                      ← informes y JSON de benchmarks
   ├─ comparisons/                ← kernel_blood / kernel_rust / kernel_python / kernel_node
   ├─ docs/REFERENCE.md           ← referencia exacta CLI/RPC/AAP/almacenamiento
   └─ README.md                   ← detalle técnico de Hemera 0.1
```

---

## 📚 Documentación y evidencia

| Documento | Contenido |
|---|---|
| [`hemera/README.md`](hemera/README.md) | Guía técnica completa, CLI, manifiestos, arquitectura y límites |
| [`hemera/docs/REFERENCE.md`](hemera/docs/REFERENCE.md) | Flags, métodos RPC, protocolo AAP v1, layout de almacenamiento, errores |
| [`docs/13-implementation-report.md`](docs/13-implementation-report.md) | Mapeo FR-1..FR-40/NFR y rondas de implementación (§1–21) |
| [`docs/14-code-review.md`](docs/14-code-review.md) | Revisión adversarial y hallazgos |
| [`hemera/tests/BENCHMARK_10K.md`](hemera/tests/BENCHMARK_10K.md) | Bench 10k detallado por ronda (Updates 1–7) |
| [`hemera/tests/BLOOD_VS_RUST_VS_PYTHON.md`](hemera/tests/BLOOD_VS_RUST_VS_PYTHON.md) | Benchmark final Blood vs Rust vs Python |
| [`hemera/tests/HEMERA_VS_NODE_DOCKER.md`](hemera/tests/HEMERA_VS_NODE_DOCKER.md) | Benchmark final Hemera vs Node.js vs Docker |
| [`hemera/tests/COMPARISON.md`](hemera/tests/COMPARISON.md) | Comparativas vs SQLite/Python/Docker y teardown de Substrate |
| [`hemera/tests/PLATFORM_BENCHMARKS.md`](hemera/tests/PLATFORM_BENCHMARKS.md) | Benchmarks Linux vs Windows + macOS IR |
| [`docs/01`](docs/01-competitive-landscape.md)–[`docs/12`](docs/12-blood-validation.md) | Blueprint de fase 0: panorama, teardown, Blood, problema, arquitectura, riesgos, roadmap |

### Blueprint original (breve)

El análisis original concluyó que la posición defendible no es clonar Agent Substrate, sino un **kernel de actores portable y consciente de fidelidad** (F0–F3) para un solo nodo, con un **Actor Contract** explícito (manifest, AAP, checkpoint/commit, effect journal), empezando por Linux local-first. Blood es la apuesta de lenguaje para el núcleo (binario pequeño, arranque sub-ms, tipos lineales y disciplinas de capacidad), con la seguridad delegada a `hemesandbox`/C y a backends externos para F3. Los detalles y la evidencia de la fase 0 están en `docs/01`–`12`.

---

*Hemera 0.1 — prototipo de ingeniería, no producción. Fecha: 30 de diciembre de 2026.*
