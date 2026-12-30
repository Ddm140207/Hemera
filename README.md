# Hemera — Runtime de actores persistentes para agentes

> **Actores que sobreviven al tiempo, a los reinicios y a `kill -9`.**
> Un solo binario nativo · estado durable · recuperación crash-safe · adaptadores políglotas · aislamiento de procesos · ejecuciones de 10k eventos en **8,4 ms**.

![Runtime](https://img.shields.io/badge/runtime-actores%20persistentes-blueviolet)
![Binary](https://img.shields.io/badge/binario-~1.5%20MB%20single--binary-blue)
![Platforms](https://img.shields.io/badge/plataformas-Linux%20%7C%20Windows%20%7C%20macOS%20(compat)-lightgrey)
![Throughput](https://img.shields.io/badge/10k%20eventos-8.4%20ms%20(1.19M%20ev%2Fs)-brightgreen)
![Tests](https://img.shields.io/badge/tests-602%20checks%20verdes-success)
![OIDC](https://img.shields.io/badge/auth-token%20%7C%20JWT%20EdDSA%20%7C%20RS256%20JWKS-informational)
![Status](https://img.shields.io/badge/estado-prototipo%200.1-orange)

---

## ¿Qué es Hemera?

**Hemera es un runtime de actores persistentes** para agentes de IA, servidores MCP, herramientas y workflows de larga duración. Cada actor tiene su propio estado durable, workspace, mailbox de eventos, timers, outbox y ciclo de vida; el runtime garantiza que el progreso sobreviva a suspensión, caídas del daemon y reinicios del host.

No es un lenguaje ni un framework de orquestación en la nube: es un **kernel de ejecución local-first**, un único binario que corre en tu máquina o servidor y expone CLI + JSON-RPC (UDS/TCP/TLS), con adaptadores para procesos escritos en cualquier lenguaje.

```mermaid
flowchart LR
    subgraph Uso["Lo que construyes"]
        AG["Agentes de código\ny asistentes largos"]
        MCP["Servidores MCP\ny tool agents"]
        WF["Workflows locales\ncon estado"]
        PY["Workers Python /\nprocesos externos"]
    end

    subgraph Hemera["Hemera Runtime (single binary)"]
        API["CLI + JSON-RPC\nUDS | TCP+TLS\nstreaming chunked"]
        KERNEL["Kernel de actores\nrun · run-all · batch\nscheduler de timers"]
        STATE["Durabilidad\njournal + fsync\nsnapshot atómico\nmailbox por seq\nblobs SHA-256"]
        ISO["Aislamiento\nnamespaces + seccomp\nLandlock + cgroup\nJob Object / AppContainer"]
        EXTRA["Auth/OIDC · HA lease\nreplicación · outbox\nDLQ · warm pool"]
    end

    AG --> API
    MCP --> API
    WF --> API
    PY --> API
    API --> KERNEL --> STATE
    KERNEL --> ISO
    API --> EXTRA
```

### Por qué importa

| Sin Hemera | Con Hemera |
|---|---|
| Estado del agente en RAM o en scripts frágiles | Estado durable por actor con commit crash-safe |
| Un contenedor/VM por tarea (~370 ms de arranque) | **8,4 ms** para 10.000 eventos durables en un actor |
| Reintentos manuales tras fallo | Recuperación tras `kill -9` con dedupe por secuencia |
| Servicios dispersos (DB + cola + scheduler) | Un binario: actores, timers, outbox, DLQ, métricas |
| Un proceso Python/Node caro por cada tarea | Pool caliente de workers sandboxeados (wake ~1,5 ms Linux) |

---

## ¿Para qué usar Hemera? — intenciones de uso

### Casos ideales

| Intención | Qué te da Hemera | Ejemplo |
|---|---|---|
| **Agentes de código de larga vida** | El agente mantiene estado/workspace entre turnos aunque el daemon se reinicie | Planificación de tareas que dura horas o días |
| **Servidores MCP y tool agents** | Muchas herramientas = muchos actores baratos de crear y dormir | 100 herramientas con contadores/notas/colas propias |
| **Workflows locales-first / edge** | Cero dependencias de Kubernetes/DB/Redis; un binario y un data root | Pipeline de ingesta y enriquecimiento en un portátil |
| **Adaptadores políglotas aislados** | Procesos Python/C/Go/Node con AAP v1 y sandbox real | Worker Python de ML con pool caliente (174k ev/s warm) |
| **Muchos agentes dormidos** | Cientos/miles de actores suspendidos con RSS bajo (~MiB) | 1.000 asistentes esperando un evento |
| **Automatización con timers y efectos** | Timers durables, outbox at-least-once y dead-letter queue | Recordatorios, webhooks y reintentos sin cron externo |

### Cuándo NO usar Hemera (aún)

- **Multi-tenancy hostil con imágenes OCI/rootfs aislado**: para eso usa Docker/Kata/Firecracker/gVisor; Hemera ofrece aislamiento *process-class*.
- **Snapshots de memoria completa (heap/fds/sockets)**: Hemera cubre F0–F2 cooperativo; F3 requiere CRIU/root o microVM.
- **Clúster con consenso fuerte**: hay réplica async, lease/fencing POSIX y failover, pero no Raft multi-máquina.
- **Cómputo CPU-bound masivamente paralelo**: el daemon serializa runs; usa workers nativos para eso.

---

## Arquitectura

```mermaid
flowchart TB
    subgraph Clientes
        CLI["hemera CLI"]
        TLS["Cliente TLS"]
        PEER["CLI/RPC remoto"]
    end

    subgraph Daemon["hemera daemon"]
        RPC["JSON-RPC\npeer-UID (UDS)\ntoken local (TCP)\nstreaming >256 KiB"]
        AUTH["Auth\nstatic token\nEdDSA / RS256+JWKS"]
        HA["HA gate\nE_NOT_LEADER\nreplica=1"]
        LIFE["Lifecycle\nrun / run-all / batch\ntimers / tick"]
        FID["Fidelity gate\nF0 logical · F1 workspace\nF2 process cooperativo"]
    end

    subgraph Ejecucion["Ejecución"]
        BUILT["Builtins\nnotes · counter · echo"]
        SAND["Sandbox\nLinux: ns+seccomp+Landlock+cgroup\nWindows: Job + AppContainer opt-in"]
        ADP["Adaptador de proceso\nAAP v1: Python, etc."]
        BROKER["Broker de apoyo\nwarm pool · timers\nJWKS · TLS · réplica · HA"]
    end

    subgraph Datos["Durabilidad por actor"]
        META["meta.json\nsnapshot atómico"]
        JOUR["journal.log\ncommit + fsync"]
        MAIL["mailbox.log\neventos + seq"]
        BLOB["blobs/<sha256>\ndedupe de estado"]
        AUX["workspace/\ntimers · outbox · dlq"]
    end

    CLI --> RPC
    TLS --> BROKER --> RPC
    PEER --> RPC
    RPC --> AUTH --> HA --> LIFE --> FID
    FID --> BUILT
    FID --> SAND --> ADP
    FID -.-> BROKER
    LIFE --> META & JOUR & MAIL & BLOB & AUX
```

### Ciclo de vida de un actor

```mermaid
stateDiagram-v2
    [*] --> SUSPENDED: actor.create
    SUSPENDED --> RUNNING: actor.run / resume / run-all
    RUNNING --> SUSPENDED: checkpoint (generation+1)
    RUNNING --> SUSPENDED: error de adapter (evento pendiente)
    SUSPENDED --> SUSPENDED: suspend / inspect / outbox / dlq
    SUSPENDED --> [*]: actor.delete

    note right of SUSPENDED
      Eventos con seq > last_processed_seq
      se reprocesan al siguiente run.
      Un crash a mitad de run se recupera
      al arrancar el daemon.
    end note
```

### Flujo de un run durable

```mermaid
sequenceDiagram
    participant C as Cliente
    participant D as hemerad
    participant A as Actor
    participant S as Store

    C->>D: actor.send-batch (10k eventos)
    D->>S: mailbox.log + seq persistido + fsync
    D-->>C: queued 10000
    C->>D: actor.run --json
    D->>S: load meta + mailbox
    D->>A: restore(state) + deliver_batch
    A-->>D: ack_batch(state, reply, effects)
    D->>S: journal commit + fsync (1 por run)
    D->>S: meta.json atómico + blob SHA-256 si state>4 KiB
    D-->>C: RunResult {processed:10000, wake, checkpoint}
```

**Un run = un fsync de journal + un snapshot atómico**, no un commit síncrono por evento. Los estados grandes >4 KiB se deduplican por SHA-256 y los blobs sin referencia se limpian con `hemera gc`.

---

## Características

| Capacidad | Detalle |
|---|---|
| **Actores durables** | `meta.json` atómico + `journal.log` append-only con fsync + mailbox por `seq`; recuperación de `RUNNING` tras crash |
| **Recuperación crash-safe** | Replay sin pérdida ni duplicados para handlers deterministas; dedupe por secuencia |
| **Builtins nativos** | `builtin:notes`, `builtin:counter`, `builtin:echo` con `apply_batch` O(N) |
| **Adaptadores políglotas** | AAP v1 sobre stdio (JSON-lines): `hello`/`deliver_batch`/`ack_batch`, `emit` |
| **Warm pool** | Broker + shim nativo Linux/Windows; wake Linux ~1,5 ms; 10k eventos warm en 57 ms |
| **Batch multi-actor** | `actors create-batch`, `actors send-batch`, `run-all`: 100 actores × 100 eventos en 102 ms |
| **Timers durables** | `actor schedule`, `actor timers`, `tick [--run]`; disparo en background con daemon idle |
| **Outbox / effects** | `emit` → `outbox.log` con ids monótonos at-least-once; `actor outbox [--clear]` |
| **Dead-letter queue** | `actor deadletter` mueve fallidos a `dlq.log`; `actor dlq [--clear]` |
| **Streaming RPC** | Requests y replies >256 KiB por chunks (`__HEMERA_CHUNKED__`), probado 300 KB |
| **Auth y OIDC** | `auth.token`, JWT EdDSA o RS256 con descubrimiento JWKS (`jwks_uri`), claims iss/aud/exp/kid |
| **TLS** | Front TLS 1.2+ opcional (`tls.json`), proxy al daemon local |
| **Aislamiento Linux** | Namespaces user/mount/pid/net/uts/ipc, seccomp, rlimits, Landlock write+read allowlist, cgroup v2 memoria/pids |
| **Aislamiento Windows** | Job Objects (memoria/procesos/CPU/kill-on-close/watchdog) + AppContainer filesystem jail opt-in |
| **Volúmenes** | `HEMERA_VOLUMES` / `--volume` (rw) y `--volume-ro` (ro) sobre Landlock |
| **Dedupe + GC** | Blobs content-addressed SHA-256; `hemera gc` / `admin.gc` |
| **Replicación y HA** | `replica.addr` → réplica async primario→standby; `ha.json` lease `flock` + fencing term + auto-promoción + `E_NOT_LEADER` |
| **Observabilidad** | `metrics` Prometheus/JSON, `workers list`, `doctor` |

### CLI esencial

```bash
hemera --root /tmp/mi-root init
hemera --root /tmp/mi-root daemon &
hemera --root /tmp/mi-root actor create agente --adapter builtin:notes
hemera --root /tmp/mi-root actor send-batch agente --file eventos.tsv   # kind<TAB>payload
hemera --root /tmp/mi-root actor run agente --json
hemera --root /tmp/mi-root actor inspect agente
hemera --root /tmp/mi-root metrics
```

```bash
# Multi-actor en una llamada
hemera actors create-batch worker --count 100 --adapter builtin:counter
hemera actors send-batch eventos-multi.tsv      # actor<TAB>kind<TAB>payload
hemera run-all --json

# Timers, outbox, DLQ, GC
hemera actor schedule agente --delay-ms 500 --kind tick --payload '{"ok":true}'
hemera tick --run
hemera actor outbox agente [--clear]
hemera actor deadletter agente && hemera actor dlq agente
hemera gc
```

---

## Quickstart

```bash
cd hemera
bash scripts/build.sh                 # Linux/WSL: hemera + bin/hemesandbox + bin/hemepool
# Windows:
# pwsh -File scripts/build_windows.ps1 -BloodDir <dir> -LlvmBin <dir>

./hemera --root /tmp/demo init
./hemera --root /tmp/demo daemon &
./hemera --root /tmp/demo actor create notas --adapter builtin:notes
printf 'add\t{"text":"hola hemera"}\n' > /tmp/ev.tsv
./hemera --root /tmp/demo actor send-batch notas --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run notas --json
# Adaptador Python sandboxeado
./hemera --root /tmp/demo actor create py --adapter process \
  --command "python3 $PWD/adapters/python_adapter.py" --fidelity process
./hemera --root /tmp/demo actor send-batch py --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run py --json
```

Requisitos: Linux (WSL2 Ubuntu 24.04 probado) o Windows 11 con Visual Studio Build Tools + LLVM/Clang. El build usa toolchain nativa (`~/blood`). No hay dependencias de runtime salvo libc y los helpers C incluidos.

---

## Benchmarks

Host: Intel Core Ultra 7 155U (14 CPUs lógicas), WSL2 Ubuntu 24.04, Windows 11. Host compartido: cifras direccionales, reproducibles con `hemera/scripts/bench_10k.py`, `bench_node_runtimes.py`, `bench_docker_windows.py`.

### Hemera — 10.000 eventos durables

| Escenario | Linux | Windows |
|---|---:|---:|
| counter run / send | **8,4 ms** (1,19M ev/s) / 16,9 ms | 20,2 ms (496k ev/s) / 37,9 ms |
| notes 140 KB run / send | **11,7 ms** (852k ev/s) / 19,2 ms | 24,0 ms (416k ev/s) / 42,4 ms |
| crash restart | 10,5 ms, correcto | 22,4 ms, correcto |
| adapter Python 10k cold / warm | **126,1 / 57,4 ms** (174k ev/s warm) | 211,5 / 93,1 ms (107k ev/s warm) |
| multi 100 actores create / send / run | **21,7 / 270,8 / 102,0 ms** (98k ev/s) | 170,6 / 387,1 / 338,3 ms |
| notes data dir | **281 KB** (140 KB blob + 140 KB workspace) | ~282 KB |

```mermaid
xychart-beta
    title "10k eventos durables — wall time p50 (ms, menor = mejor)"
    x-axis ["Hemera Linux", "Hemera Windows", "Node.js outer", "Docker durable"]
    y-axis "ms" 0 --> 400
    bar [8.4, 20.2, 35.75, 373.8]
```

### Hemera vs otros runtimes

| Runtime / workload 10k | Tiempo | Throughput / notas |
|---|---:|---|
| **Hemera Linux** counter run | **8,4 ms** | **1.194.675 ev/s**; wake 267 µs, checkpoint 3,0 ms |
| **Hemera Linux** notes run | **11,7 ms** | 851.956 ev/s |
| **Hemera** adapter Python cold / warm | **126 / 57 ms** (Linux) | 79k / 174k ev/s; pool caliente |
| **Node.js v22** kernel mismo workload (inner / outer) | 3,7 / 35,8 ms | 2,70M ev/s compute; 1 proceso por tarea |
| **Docker** `alpine:3.20 true` (imagen caliente) | **362,5 ms p50** | baseline contenedor-por-run |
| **Docker** `alpine` estado durable + sync | **373,8 ms p50** | ~45× más lento que Hemera por run |
| **Docker** `python:3.12-alpine` cold | **416,7 ms p50** | Python en Docker ~3,3× más lento que adapter Hemera |

**Lectura:** Hemera hace un run durable de 10k eventos en **8,4 ms** — ~4,3× más rápido que lanzar Node de punta a punta (35,8 ms), ~45× más rápido que un contenedor Docker por run (373,8 ms), y con arranque políglota sandboxeado ~3,3× más rápido que Python-en-Docker. Docker sigue ganando en OCI/rootfs/red/volúmenes; Hemera gana en latencia y densidad de actores pequeños durables.

Caveats: Docker se midió en Windows host con Docker Desktop (backend WSL2) vs Hemera/Node Linux WSL2; el estado dentro del contenedor es efímero (sin volumen host), lo que favorece a Docker.

---

## Fidelidad F0–F3

| Nivel | Qué sobrevive | Hemera 0.1 |
|---|---|---|
| **F0 logical** | Estado serializado del actor | ✅ builtins y adapters |
| **F1 workspace** | F0 + archivos del workspace | ✅ |
| **F2 process** | F1 + estado serializable vía `quiesce/restore` | ✅ builtins y adapters cooperativos (sin heap/fds) |
| **F3 memory** | Heap, file descriptors, sockets, trabajo en vuelo | ❌ bloqueado (requiere CRIU/root o VM/gVisor) |

Con `fidelity memory` + `on_degrade=fail` el run devuelve `E_ADAPTER` y deja los eventos pendientes; con `notify` degrada a `workspace` y suma `degraded_count`.

---

## Aislamiento

| Plataforma | Mecanismo | Cobertura | Límites |
|---|---|---|---|
| **Linux** | `hemesandbox` | Namespaces user/mount/pid/net/uts/ipc, `no_new_privs`, caps drop, seccomp allowlist, rlimits, Landlock write-jail + read-jail allowlist, volúmenes `--volume`/`--volume-ro`, cgroup v2 memoria/pids, `PDEATHSIG` | Sin OCI/overlayfs; sin cuotas CPU/IO de cgroup; read-jail depende de allowlist |
| **Windows** | `hemesandbox.exe` | Job Objects (memoria/procesos/CPU/kill-on-close/watchdog), `--appcontainer` opt-in con ACL workspace + SID AppContainer | AppContainer no default; Python requiere ACL en su directorio; sin política de red |
| **macOS** | spawn directo | UDS + proceso hijo | Sin sandbox; sin hardware Apple para verificar |
| **Docker (referencia)** | contenedor | rootfs OCI completo, volúmenes, red, cgroups maduros | ~363–374 ms por arranque de contenedor |

```mermaid
flowchart TB
    P["Proceso adapter"] -->|write workspace| OK1["✅ permitido"]
    P -->|write fuera| NO1["❌ denegado"]
    P -->|read allowlist/read-jail| OK2["✅ permitido"]
    P -->|read fuera| NO2["❌ denegado"]
    P -->|write volumen rw| OK3["✅ permitido"]
    P -->|write volumen ro| NO3["❌ denegado"]
    P -->|excede memoria/pids| KILL["💥 limitado/terminado"]
```

---

## Verificación

| Suite | Resultado | Comando |
|---|---:|---|
| Integración Linux | **149 / 149** | `hemera/scripts/integration_test.sh` |
| Crash/replay (`kill -9`, exactly-once) | **117 / 117** | `hemera/scripts/crash_test.sh` |
| Bench QA Linux | **49 / 49** | `hemera/scripts/bench.sh` |
| Sandbox Linux | **130 / 130** | `hemera/c/test_sandbox.sh` |
| Read-jail + volúmenes | **14 / 14** | `hemera/c/test_read_jail.sh` |
| Advanced (timers, F2/F3, dedupe, streaming, auth, HA, GC) | **31 / 31** | `hemera/scripts/test_advanced.sh` |
| TLS + OIDC RS256/JWKS | **9 / 9** | `hemera/scripts/test_tls_oidc.sh` |
| Adapter Python AAP | **17 / 17** | `hemera/adapters/test_python_adapter.py` |
| Unit tests del core | **26 / 26** | unit tests nativos en `hemera/` |
| Windows core | **27 / 27** | `hemera/scripts/test_windows.ps1` |
| Windows sandbox helper | **28 / 28** | `hemera/c/test_sandbox_win.ps1` |
| Windows AppContainer jail | **5 / 5** | `hemera/c/test_appcontainer_win.ps1` |

Total: **602 checks verdes** en Linux + Windows, más 10k benchmarks correctos en ambas plataformas.

---

## Límites honestos

1. **F3 memoria completa** requiere CRIU con root o microVM/gVisor; no está disponible en este entorno (F2 cooperativo sí está implementado y verificado).
2. **macOS** sin sandbox y sin verificación en hardware Apple.
3. **OCI images / volúmenes de contenedor** no implementados (no hay runtime OCI/root en WSL; volúmenes Hemera = allowlist de Landlock).
4. **HA**: réplica async + lease `flock` + fencing + auto-promoción POSIX verificados; sin consenso multi-máquina ni lease HA en Windows.
5. **Windows AppContainer** es opt-in (`HEMERA_WIN_APP_CONTAINER=1`) y requiere ACL de lectura/ejecución para intérpretes como Python.
6. **Prototipo 0.1**: el core usa una toolchain nativa pre-alpha que cambia con frecuencia; no es producción endurecida.

---

## Mapa del repositorio

```text
HEMERA/
├─ README.md                       ← este documento (Hemera runtime)
├─ docs/
│  ├─ 01–12                        ← investigación y diseño de fase 0
│  ├─ 13-implementation-report.md  ← informe de implementación (§1–21)
│  └─ 14-code-review.md            ← revisión adversarial
└─ hemera/                         ← implementación del runtime
   ├─ src/                         ← daemon, runtime, store, actores, RPC
   ├─ adapters/                    ← adapter Python AAP, broker warm pool
   ├─ c/                           ← hemesandbox Linux/Windows, hemepool shims, tests
   ├─ scripts/                     ← build, tests, benchmarks
   ├─ tests/                       ← informes y JSON de benchmarks
   ├─ comparisons/                 ← kernels de comparación
   ├─ docs/REFERENCE.md            ← referencia CLI/RPC/AAP/almacenamiento
   └─ README.md                    ← guía técnica detallada
```

## Documentación

- [`hemera/README.md`](hemera/README.md) — guía técnica, CLI, manifiestos, arquitectura y límites.
- [`hemera/docs/REFERENCE.md`](hemera/docs/REFERENCE.md) — flags, RPC, AAP v1, almacenamiento, errores.
- [`docs/13-implementation-report.md`](docs/13-implementation-report.md) — mapeo de requisitos y rondas de implementación.
- [`docs/14-code-review.md`](docs/14-code-review.md) — revisión adversarial.
- [`hemera/tests/BENCHMARK_10K.md`](hemera/tests/BENCHMARK_10K.md) — bench 10k detallado (Updates 1–7).
- [`hemera/tests/HEMERA_VS_NODE_DOCKER.md`](hemera/tests/HEMERA_VS_NODE_DOCKER.md) — Hemera vs Node.js vs Docker.
- [`hemera/tests/COMPARISON.md`](hemera/tests/COMPARISON.md) — comparativas vs SQLite/Python/Docker.
- [`hemera/tests/PLATFORM_BENCHMARKS.md`](hemera/tests/PLATFORM_BENCHMARKS.md) — Linux vs Windows vs macOS IR.

---

*Hemera 0.1 — runtime de actores persistentes. Prototipo de ingeniería, no producción. 30 de diciembre de 2026.*
