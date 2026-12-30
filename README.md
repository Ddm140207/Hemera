# Hemera

### El runtime donde tus agentes nunca pierden el hilo.

**10.000 eventos durables en 8,4 ms. Un actor despierta en 0,27 ms. Y si el daemon muere con `kill -9`, el estado sobrevive.**

Un solo binario · estado durable · recuperación crash-safe · adaptadores políglotas aislados · open source.

![Runtime](https://img.shields.io/badge/runtime-actores%20persistentes-blueviolet?style=for-the-badge)
![Speed](https://img.shields.io/badge/10k%20eventos-8.4%20ms-00c853?style=for-the-badge)
![Tests](https://img.shields.io/badge/checks-602%20verdes-success?style=for-the-badge)
![Binary](https://img.shields.io/badge/binario-~1.5%20MB-blue?style=for-the-badge)
![Platforms](https://img.shields.io/badge/Linux%20%7C%20Windows%20%7C%20macOS-lightgrey?style=for-the-badge)
![Status](https://img.shields.io/badge/0.1-prototipo%20open%20source-orange?style=for-the-badge)

---

## 01 · Benchmark primero. Los números hablan.

> **La tesis de Hemera en una línea:** los agentes no necesitan un contenedor de 400 ms ni un clúster para recordar lo que estaban haciendo. Necesitan un runtime que haga del estado durable algo casi gratis.

### El gráfico que lo resume todo

Tiempo de pared para **10.000 eventos durables** (incluye commit a disco, snapshot atómico y recuperación preparada). Menor es mejor.

```mermaid
xychart-beta
    title "10.000 eventos durables — tiempo de pared p50 (ms)"
    x-axis ["Hemera Linux", "Hemera Windows", "Node.js (outer)", "Docker (run durable)"]
    y-axis "milisegundos" 0 --> 400
    bar [8.4, 20.2, 35.75, 373.8]
```

```text
10.000 eventos durables · tiempo de pared p50
────────────────────────────────────────────────────────────────────
Hemera Linux     ▌ 8,4 ms        ████████████████████████████████ 1,19M ev/s
Hemera Windows   █ 20,2 ms       ████████████████████████████████ 496k ev/s
Node.js (outer)  ██ 35,8 ms      ████████████████████████████████ 280k ev/s efectivo
Docker durable   ██████████████████████████████████████████████ 373,8 ms (~45× más lento)
────────────────────────────────────────────────────────────────────
```

**Lo que significa:** un contenedor tarda más en *arrancar* (362 ms incluso con imagen caliente) que Hemera en procesar **45 veces** un lote completo de 10.000 eventos.

### Hemera por dentro: ¿de dónde salen esos 8,4 ms?

| Fase de un run de 10k eventos (Linux) | Tiempo | Qué ocurre |
|---|---:|---|
| Encolar 10.000 eventos (`send-batch`) | 16,9 ms | mailbox durable + `fsync` + secuencias |
| **Ejecutar el actor** (`run`) | **8,4 ms** | restore + batch + journal `fsync` + snapshot atómico |
| ├─ despertar del actor | **0,267 ms** | sin arranque de proceso ni container |
| ├─ procesar 10.000 eventos | ~5 ms | builtin en un pase, `apply_batch` O(N) |
| └─ checkpoint durable | ~3,0 ms | 1 `fsync` de journal + snapshot atómico |
| Throughput efectivo | **1.194.675 ev/s** | y estado de 140 KB para `notes` |
| Estado en disco (`notes` 10k) | **281 KB** | 140 KB blob deduplicado + 140 KB workspace |

Sin trucos: el commit es real (`journal.log` + `fsync` + `meta.json` atómico). Lo que desaparece es el costo de **un commit por evento** y de **un proceso por tarea**.

### La segunda curva: adaptadores políglotas despiertan en caliente

```mermaid
xychart-beta
    title "Adaptador Python real — 10k eventos mixtos (ms, menor = mejor)"
    x-axis ["Linux cold", "Linux warm", "Windows cold", "Windows warm"]
    y-axis "ms" 0 --> 230
    bar [126.1, 57.4, 211.5, 93.1]
```

| Worker Python sandboxeado | Frío | **Caliente (pool)** | Throughput warm |
|---|---:|---:|---:|
| Linux | 126,1 ms | **57,4 ms** | **174.218 ev/s** |
| Windows | 211,5 ms | **93,1 ms** | **107.463 ev/s** |
| vs Python en Docker (frío) | 416,7 ms | — | ~3,3× más lento que Hemera Linux, ~2,0× que Windows |

El pool mantiene workers sandboxeados vivos entre runs. El primer evento paga el arranque; los siguientes despiertan en **~1,5 ms (Linux) / ~15–18 ms (Windows)**.

### Tercera curva: escala multi-actor sin multiplicar procesos

```mermaid
xychart-beta
    title "100 actores × 100 eventos = 10.000 eventos durables (ms)"
    x-axis ["Crear 100", "Enviar 10k", "Run-all 100"]
    y-axis "ms" 0 --> 300
    bar [21.7, 270.8, 102.0]
```

| Operación | Linux | Windows |
|---|---:|---:|
| Crear 100 actores | **21,7 ms** | 170,6 ms |
| Encolar 10.000 eventos entre 100 actores | **270,8 ms** | 387,1 ms |
| Ejecutar los 100 actores (`run-all`) | **102,0 ms** (98k ev/s) | 338,3 ms (30k ev/s) |

**Una sola llamada RPC para cada fase.** Cero scripts orquestando 100 CLIs.

### Tabla completa del benchmark 10k

| Escenario | Linux | Windows |
|---|---:|---:|
| counter run / send | **8,4 ms** / 16,9 ms | 20,2 ms / 37,9 ms |
| notes 140 KB run / send | **11,7 ms** / 19,2 ms | 24,0 ms / 42,4 ms |
| crash restart (`kill -9` + recuperación) | **10,5 ms** | 22,4 ms |
| adapter Python cold / warm | **126,1 / 57,4 ms** | 211,5 / 93,1 ms |
| multi 100 actores create / send / run | **21,7 / 270,8 / 102,0 ms** | 170,6 / 387,1 / 338,3 ms |
| directorio de datos `notes` 10k | **281 KB** | ~282 KB |

**Hemera vs Node.js:** Hemera completa el run durable + RPC + recuperación en **8,4 ms**; lanzar un proceso Node para el mismo kernel cuesta **35,8 ms** de pared (aunque su cómputo puro sea 3,7 ms). Hemera es **~4,3× más rápido end-to-end**.
**Hemera vs Docker:** **8,4 ms vs 373,8 ms** por run durable → **~45×**. Un contenedor por evento haría 10.000 eventos en ~**3.738 s**; Hemera los hace en **8,4 ms**.

> **Cómo reproducir:** `hemera/scripts/bench_10k.py`, `bench_node_runtimes.py`, `bench_docker_windows.py`; informes completos en [`hemera/tests/HEMERA_VS_NODE_DOCKER.md`](hemera/tests/HEMERA_VS_NODE_DOCKER.md) y [`hemera/tests/BENCHMARK_10K.md`](hemera/tests/BENCHMARK_10K.md).
> **Caveats:** host compartido (Intel Core Ultra 7 155U, WSL2 Ubuntu 24.04 / Windows 11); Docker medido en Windows host con Docker Desktop (backend WSL2) y estado efímero sin volumen host — comparación direccional que además favorece a Docker.

---

## 02 · Casos de uso: dónde Hemera cambia las reglas

### El problema que resuelve

Los agentes de IA son cada vez más capaces… y más frágiles. Viven en memoria, en scripts, en contenedores efímeros. Cuando el proceso muere, cuando el turno se corta o cuando hay que esperar horas por una aprobación humana, **el agente olvida**. La solución habitual es montar media infraestructura (DB + cola + scheduler + contenedores) para algo que debería ser un primitivo.

**Hemera convierte “estado persistente de agente” en un primitivo del sistema operativo.**

| Antes (sin Hemera) | Después (con Hemera) |
|---|---|
| Estado en RAM o archivos sueltos | `meta.json` + `journal` + `mailbox` por actor, atómicos y recuperables |
| Un contenedor/VM por tarea (~370 ms) | **8,4 ms** para 10.000 eventos durables |
| Reintentos manuales, duplicados | `seq` durable + replay sin pérdida ni duplicados |
| Cron + cola + DB + orquestador | Timers, outbox, DLQ y métricas dentro del mismo binario |
| Un intérprete caro por cada ejecución | Pool caliente de adaptadores sandboxeados (57 ms / 10k warm) |

### Trabajos donde Hemera brilla

| Intención | Por qué encaja | Escenario real |
|---|---|---|
| **Agentes de código de larga vida** | Sobreviven a cortes del daemon, revisión humana y cambios de contexto; workspace propio | Agente que edita un repo durante días, mantiene un plan y no pierde progreso |
| **Servidores MCP y tool agents** | Cada herramienta es un actor barato de crear y dormir; miles caben en MiB | 100 herramientas MCP con estado propio y métricas unificadas |
| **Workflows locales-first / edge** | Un binario, sin K8s/Redis/Postgres; ideal para portátil, VM pequeña o on-prem air-gapped | Pipeline local de ingesta + enriquecimiento + notificaciones |
| **Adaptadores políglotas aislados** | Python/C/Go/Node hablan AAP v1 sobre stdio dentro de un sandbox real | Worker Python de ML con pool caliente y límites de memoria/PIDs |
| **Automatización con timers y efectos** | Timers durables, outbox at-least-once y DLQ sin cron externo | Recordatorios, webhooks con reintentos, tareas diferidas |
| **Replicación local y continuidad** | Réplica async primario→standby + lease/fencing con failover automático de lease | Box primario + standby que toma el relevo si el primario cae |

### Cuándo NO usar Hemera (aún)

- **Multi-tenancy hostil con imágenes OCI/rootfs aislado**: para eso siguen siendo mejores Docker/Kata/Firecracker/gVisor; Hemera es aislamiento *process-class*.
- **Snapshots de memoria completa (heap, fds, sockets)**: Hemera cubre F0–F2 cooperativo; F3 requiere CRIU/root o microVM.
- **Clúster con consenso fuerte**: hay réplica async, lease POSIX y fencing, pero no Raft multi-máquina.
- **Cómputo CPU-bound masivamente paralelo**: el daemon serializa runs; usa workers nativos para eso.

---

## 03 · Cómo está construido

### Arquitectura en un vistazo

```mermaid
flowchart LR
    subgraph Clientes["Consumidores"]
        CLI["hemera CLI"]
        APPS["Apps vía JSON-RPC\nUDS / TCP+TLS"]
        STANDBY["Standby / réplica"]
    end

    subgraph Hemera["Hemera daemon — un solo binario"]
        RPC["RPC + streaming\npeer-UID / token / TLS"]
        AUTH["Auth\nstatic · EdDSA · RS256+JWKS"]
        HA["HA gate\nlease + fencing + réplica"]
        LIFE["Kernel de actores\nrun · run-all · batch\ntimers"]
        FID["Fidelity gate\nF0 · F1 · F2"]
    end

    subgraph Execution["Ejecución aislada"]
        BUILT["Builtins\nnotes · counter · echo"]
        BOX["hemesandbox\nLinux: ns+seccomp+Landlock+cgroup\nWindows: Job + AppContainer"]
        ADP["Adaptador de proceso\nAAP v1 (cualquier lenguaje)"]
        POOL["Broker\nauto-reposición · warm pool · timers\ntimers · JWKS · TLS · réplica"]
    end

    subgraph Storage["Estado durable por actor"]
        META["meta.json\nsnapshot atómico"]
        JOURNAL["journal.log\ncommit + fsync"]
        MAILBOX["mailbox.log\neventos + seq"]
        BLOBS["blobs/<sha256>\ndedupe + GC"]
        AUX["workspace\ntimers · outbox · dlq"]
    end

    CLI --> RPC
    APPS --> RPC
    STANDBY --> RPC
    RPC --> AUTH --> HA --> LIFE --> FID
    FID --> BUILT
    FID --> BOX --> ADP
    FID -.-> POOL
    LIFE --> META & JOURNAL & MAILBOX & BLOBS & AUX
```

### Un run, paso a paso

```mermaid
sequenceDiagram
    participant C as Cliente
    participant D as hemerad
    participant A as Actor
    participant S as Store durable

    C->>D: actor.send-batch (10.000 eventos)
    D->>S: mailbox.log + next_seq + fsync
    D-->>C: queued 10000
    C->>D: actor.run --json
    D->>S: load meta.json + mailbox
    D->>A: restore(state) + deliver_batch
    A-->>D: ack_batch(state, reply, effects)
    D->>S: journal.log commit + fsync (1 por run)
    D->>S: meta.json atómico + blobs SHA-256
    D-->>C: RunResult { processed, wake, checkpoint, reply }
```

**La decisión de diseño que lo cambia todo:** un `run` hace **un fsync de journal y un snapshot atómico**, no un commit síncrono por evento. El mailbox ya es durable; si el daemon muere a mitad de run, al reiniciar se reprocesan exactamente los eventos con `seq > last_processed_seq`. El estado grande se guarda una vez en `blobs/<sha256>` y se referencia por hash.

### Ciclo de vida del actor

```mermaid
stateDiagram-v2
    [*] --> SUSPENDED: actor.create
    SUSPENDED --> RUNNING: run / resume / run-all
    RUNNING --> SUSPENDED: checkpoint (generation+1)
    RUNNING --> SUSPENDED: error del adapter (evento pendiente)
    SUSPENDED --> SUSPENDED: suspend / inspect / outbox / dlq
    SUSPENDED --> [*]: actor.delete

    note right of SUSPENDED
      Eventos con seq > last_processed_seq
      se reprocesan en el siguiente run.
      Un crash a mitad de run se recupera
      al arrancar el daemon.
    end note
```

### Anatomía de la durabilidad

```text
<root>/
├─ hemerad.sock / hemerad.addr       transporte local (UDS / TCP+token)
├─ adapter-pool.sock / .addr         broker de pool caliente
├─ tls.addr                          front TLS opcional
├─ replica.addr · repl.log · repl.ack  réplica async primario→standby
├─ ha.json · leader.active           lease/fencing POSIX
├─ auth.token / auth.oidc.json      auth estática / OIDC JWT
├─ blobs/<sha256>                    estado deduplicado (GC con `hemera gc`)
└─ actors/<name>/
   ├─ meta.json                      snapshot atómico del ActorMeta
   ├─ journal.log                    commits append-only + fsync
   ├─ mailbox.log                    eventos durables (seq monotónica)
   ├─ timers.json · outbox.log · dlq.log
   └─ workspace/                     archivos del actor
```

### Aislamiento: seguridad de procesos, sin el peso de un contenedor

```mermaid
flowchart TB
    P["Adaptador de proceso"] -->|write workspace| OK1["✅ permitido"]
    P -->|write fuera| NO1["❌ denegado"]
    P -->|read allowlist / read-jail| OK2["✅ permitido"]
    P -->|read fuera| NO2["❌ denegado"]
    P -->|write volumen rw| OK3["✅ permitido"]
    P -->|write volumen ro| NO3["❌ denegado"]
    P -->|excede memoria / pids| KILL["💥 limitado / terminado"]
```

| Plataforma | Mecanismo | Qué garantiza |
|---|---|---|
| **Linux** | `hemesandbox` | Namespaces user/mount/pid/net/uts/ipc, `no_new_privs`, caps drop, seccomp allowlist, rlimits, Landlock write-jail + read-jail allowlist, volúmenes `--volume`/`--volume-ro`, cgroup v2 memoria/pids, `PDEATHSIG` |
| **Windows** | `hemesandbox.exe` | Job Objects (memoria job/proceso, procesos activos, CPU, kill-on-close, watchdog padre); `--appcontainer` opt-in con perfil AppContainer + ACL workspace + `SECURITY_CAPABILITIES` |
| **macOS** | spawn directo | Ruta de compatibilidad UDS + proceso hijo; sin sandbox, sin hardware Apple para verificar |

---

## 04 · Lo que trae la caja

| Capacidad | Estado | Qué te llevas |
|---|---|---|
| **Actores durables** | ✅ | `create/list/inspect/send/send-batch/run/resume/suspend/delete`, `run-all`, `actors create-batch/send-batch` |
| **Crash recovery** | ✅ | Replay sin pérdida ni duplicados (117/117 checks de crash con `kill -9`) |
| **Builtins nativos** | ✅ | `notes`, `counter`, `echo`; `apply_batch` O(N) |
| **Adaptadores políglotas** | ✅ | AAP v1 (JSON-lines sobre stdio), `hello`/`deliver_batch`/`ack_batch`, `emit` → outbox |
| **Warm pool** | ✅ | Broker + shim nativo Linux/Windows; workers sandboxeados reutilizados |
| **Timers durables** | ✅ | `actor schedule`, `timers.json`, `tick`, disparo en background con daemon idle |
| **Outbox / effects** | ✅ | Efectos durables at-least-once con ids monótonos (`actor outbox`) |
| **Dead-letter queue** | ✅ | `actor deadletter` + `actor dlq` para eventos fallidos |
| **Streaming RPC** | ✅ | Requests y replies >256 KiB chunked (`__HEMERA_CHUNKED__`), 300 KB probados |
| **Auth / OIDC** | ✅ | Token estático, JWT EdDSA y RS256 con descubrimiento JWKS (`jwks_uri`) |
| **TLS** | ✅ | Front TLS 1.2+ (`tls.json`) con proxy al daemon local |
| **Dedupe + GC** | ✅ | Blobs SHA-256 content-addressed + `hemera gc` de blobs sin referencia |
| **Replicación / HA** | ✅ POSIX | Réplica async + lease `flock` + fencing term + auto-promoción + `E_NOT_LEADER` |
| **Observabilidad** | ✅ | `metrics` Prometheus/JSON, `workers list`, `doctor` |

### Fidelidad: hasta dónde puede volver un actor

| Nivel | Qué sobrevive | Hemera 0.1 |
|---|---|---|
| **F0 logical** | Estado serializado del actor | ✅ builtins y adapters |
| **F1 workspace** | F0 + archivos del workspace | ✅ |
| **F2 process** | F1 + estado serializable vía `quiesce/restore` | ✅ builtins y adapters cooperativos (sin heap/fds) |
| **F3 memory** | Heap, file descriptors, sockets, trabajo en vuelo | ❌ bloqueado (requiere CRIU/root o VM/gVisor) |

---

## 05 · Quickstart: de cero a tu primer actor en 60 segundos

```bash
cd hemera
bash scripts/build.sh                 # Linux/WSL: hemera + bin/hemesandbox + bin/hemepool
# Windows: pwsh -File scripts/build_windows.ps1 -BloodDir <dir> -LlvmBin <dir>

./hemera --root /tmp/demo init
./hemera --root /tmp/demo daemon &
./hemera --root /tmp/demo actor create notas --adapter builtin:notes

printf 'add\t{"text":"hola hemera"}\n' > /tmp/ev.tsv
./hemera --root /tmp/demo actor send-batch notas --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run notas --json
```

```bash
# Adaptador Python sandboxeado (AAP)
./hemera --root /tmp/demo actor create py --adapter process \
  --command "python3 $PWD/adapters/python_adapter.py" --fidelity process
./hemera --root /tmp/demo actor send-batch py --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run py --json

# 100 actores en una llamada
./hemera --root /tmp/demo actors create-batch worker --count 100 --adapter builtin:counter
./hemera --root /tmp/demo actors send-batch eventos-multi.tsv   # actor<TAB>kind<TAB>payload
./hemera --root /tmp/demo run-all --json

# Timers, outbox, DLQ, GC, métricas
./hemera --root /tmp/demo actor schedule notas --delay-ms 500 --kind tick --payload '{}'
./hemera --root /tmp/demo tick --run
./hemera --root /tmp/demo actor outbox notas [--clear]
./hemera --root /tmp/demo actor deadletter notas && ./hemera --root /tmp/demo actor dlq notas
./hemera --root /tmp/demo gc && ./hemera --root /tmp/demo doctor
```

Requisitos: Linux (WSL2 Ubuntu 24.04 probado) o Windows 11 con Visual Studio Build Tools + LLVM/Clang; toolchain nativa en `~/blood`. Sin dependencias de runtime más allá de libc y los helpers C incluidos.

---

## 06 · Verificación: confianza medida, no prometida

| Suite | Resultado | Qué cubre |
|---|---:|---|
| Integración Linux | **149 / 149** | CLI, RPC, lifecycle, batch, métricas, errores |
| Crash/replay (`kill -9`, exactly-once) | **117 / 117** | cortes a mitad de run, recuperación, leases |
| Bench QA Linux | **49 / 49** | latencia/throughput/RSS |
| Sandbox Linux | **130 / 130** | namespaces, seccomp, Landlock, cgroups, rlimits |
| Read-jail + volúmenes | **14 / 14** | allowlist de lectura, `--volume` rw/ro |
| Advanced | **31 / 31** | timers, F2/F3, dedupe, streaming, auth, HA, GC |
| TLS + OIDC RS256/JWKS | **9 / 9** | validez, aud/exp/kid/firma, TLS + chunked RPC |
| Adapter Python AAP | **17 / 17** | protocolo, batch, errores, EOF |
| Unit tests del core | **26 / 26** | lógica de actores y utilidades |
| Windows core | **27 / 27** | CLI, RPC TCP, seguridad, persistencia |
| Windows sandbox helper | **28 / 28** | Job Objects, límites, watchdog |
| Windows AppContainer jail | **5 / 5** | escritura dentro permitida, fuera denegada |

**602 checks verdes** en Linux + Windows, más 10k benchmarks correctos en ambas plataformas.

---

## 07 · Transparencia: límites y bloqueos

1. **F3 memoria completa** — requiere CRIU con root o microVM/gVisor; ausente en este entorno. F2 cooperativo sí está implementado y verificado.
2. **macOS** — sin sandbox y sin verificación en hardware Apple; solo ruta de compatibilidad.
3. **OCI images / volúmenes de contenedor** — no implementados (sin runtime OCI/root en el entorno). Los volúmenes Hemera son paths allowlist de Landlock (`--volume` / `--volume-ro`).
4. **HA** — réplica async + lease POSIX + fencing + auto-promoción verificados; sin consenso multi-máquina ni lease HA en Windows.
5. **Windows AppContainer** — opt-in (`HEMERA_WIN_APP_CONTAINER=1`); intérpretes como Python requieren ACL de lectura/ejecución para el SID AppContainer.
6. **Prototipo 0.1** — toolchain nativa pre-alpha; no es producción endurecida.

---

## 08 · Documentación y mapa del proyecto

```text
HEMERA/
├─ README.md                       ← esta portada
├─ docs/
│  ├─ 01–12                        ← investigación y diseño de fase 0
│  ├─ 13-implementation-report.md  ← informe de implementación (§1–21)
│  └─ 14-code-review.md            ← revisión adversarial
└─ hemera/                         ← runtime completo
   ├─ src/                         ← daemon, runtime, store, actores, RPC
   ├─ adapters/                    ← adapter Python AAP + broker warm pool
   ├─ c/                           ← hemesandbox Linux/Windows, hemepool shims, tests
   ├─ scripts/                     ← build, tests, benchmarks
   ├─ tests/                       ← informes y JSON de benchmarks
   ├─ comparisons/                 ← kernels de comparación
   ├─ docs/REFERENCE.md            ← referencia CLI/RPC/AAP/almacenamiento
   └─ README.md                    ← guía técnica detallada
```

| Documento | Contenido |
|---|---|
| [`hemera/README.md`](hemera/README.md) | Guía técnica, CLI, manifiestos, arquitectura y límites |
| [`hemera/docs/REFERENCE.md`](hemera/docs/REFERENCE.md) | Flags, RPC, AAP v1, almacenamiento, códigos de error |
| [`hemera/tests/BENCHMARK_10K.md`](hemera/tests/BENCHMARK_10K.md) | Bench 10k detallado por ronda (Updates 1–7) |
| [`hemera/tests/HEMERA_VS_NODE_DOCKER.md`](hemera/tests/HEMERA_VS_NODE_DOCKER.md) | Hemera vs Node.js v22 vs Docker |
| [`hemera/tests/COMPARISON.md`](hemera/tests/COMPARISON.md) | Comparativas vs SQLite/Python/Docker |
| [`hemera/tests/PLATFORM_BENCHMARKS.md`](hemera/tests/PLATFORM_BENCHMARKS.md) | Linux vs Windows vs macOS IR |
| [`docs/13-implementation-report.md`](docs/13-implementation-report.md) | Mapeo de requisitos y evolución |
| [`docs/14-code-review.md`](docs/14-code-review.md) | Revisión adversarial |

---

### Hemera 0.1

**El estado de tus agentes deja de ser un problema de infraestructura.**

*Runtime de actores persistentes · open source · hecho para durar más que el proceso.*

**https://github.com/Ddm140207/Hemera**
