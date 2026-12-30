<p align="center">
  <img src="assets/logo.png" alt="Hemera logo" width="170">
</p>

# Hemera

<p align="center">
  <img src="assets/logo_banner.svg" alt="Hemera: persistent actor runtime for agents" width="100%">
</p>

### The runtime where agents never lose the thread.

**10,000 durable events in 8.4 ms. Actor wake up in 0.27 ms. State that survives `kill 9`.**

One tiny binary. Durable memory. Isolated workers. Open source.

***

## 🤔 What is Hemera? (plain English, no jargon)

Imagine you hire a brilliant assistant to work on a long task for days. They make a plan, open tools, keep notes, wait for your approval and keep going. Now imagine the office loses power. A normal assistant forgets everything. **Hemera is the system that makes sure your assistant remembers everything, even if the power goes out.**

If you have never heard the word **runtime**, think of it like this: your app is the driver, and Hemera is the engine. It sits underneath your AI agents and tools, keeps each one's memory and desk safe, wakes them instantly when needed, and protects your computer from mistakes those tools might make.

Hemera is a small program you install once. You create **actors**: tiny digital workers, each with its own memory, files, inbox, timers and task history. You send them work. They do it. They go to sleep. Later, they wake up with everything they remembered still there.

### Why is Hemera so good?

<ul>
<li><b>It never forgets.</b> Memory, files and progress are saved safely. Kill the program, restart the computer, come back tomorrow: the actor continues where it stopped.</li>
<li><b>It wakes up instantly.</b> No container boot, no heavy framework. An actor wakes in a fraction of a millisecond and handles 10,000 durable events in 8.4 ms.</li>
<li><b>It is dramatically faster than the usual stack.</b> About 45 times faster per task than a Docker container, and about 4.3 times faster end to end than launching Node.js for the same work.</li>
<li><b>It works with any language.</b> Built in actors plus Python, or any process you already have, all behind a simple protocol and a real sandbox.</li>
<li><b>It is one small file.</b> No Kubernetes, no Redis, no Postgres, no cloud account. One binary and one folder of data.</li>
</ul>

### Why is it important and revolutionary?

AI is moving from <b>chatbots that answer once</b> to <b>digital workers that stay alive for hours or days</b>. Those workers need something nobody wants to build again and again: persistent memory, safe tools, timers, retries, crash recovery and scale. Hemera turns all of that into a foundation you can install in seconds. It makes long lived AI workers practical on a laptop, an edge box or a single server, without a platform team.

***

## 🏆 Head to head: why Hemera wins

<p align="center">
  <img src="assets/head_to_head.svg" alt="Hemera head to head comparison" width="100%">
</p>

<table>
<tr><th>Matchup</th><th>Result</th><th>What it means for you</th></tr>
<tr><td><b>Hemera vs Docker</b></td><td><b>About 45 times faster per task</b><br>8.4 ms vs 373.8 ms</td><td>You do not pay 370 ms of container startup for every small task</td></tr>
<tr><td><b>Hemera vs Node.js</b></td><td><b>About 4.3 times faster end to end</b><br>8.4 ms vs 35.8 ms</td><td>A warm durable runtime beats launching a fresh process for every task</td></tr>
<tr><td><b>Hemera vs Python in Docker</b></td><td><b>3.3 times faster cold start</b> on Linux<br><b>2.0 times faster</b> on Windows</td><td>Polyglot workers without the container startup tax</td></tr>
<tr><td><b>Hemera vs cold workers</b></td><td><b>126 ms to 57 ms</b> for 10,000 Python events</td><td>The warm pool makes the next run dramatically cheaper</td></tr>
<tr><td><b>Hemera vs 100 processes</b></td><td><b>102 ms</b> to run 100 actors</td><td>One call scales to a whole fleet of small actors</td></tr>
</table>

> **The bottom line:** other runtimes charge you the most for the exact workload AI agents create: many small, long lived, stateful workers. Hemera removes the two taxes everyone else pays: **one disk commit per event** and **one process or container per task**.

***

## 🎨 The numbers in color

<p align="center">
  <img src="assets/hero_benchmark.svg" alt="10,000 durable events benchmark" width="100%">
</p>

**Read the chart:** 10,000 durable events finish in **8.4 ms on Linux** and **20.2 ms on Windows**, and that includes the durable inbox, disk flush, atomic snapshot and recovery ready state. A warm Docker container takes **362 ms just to start**, before doing any work at all.

<p align="center">
  <img src="assets/terminal_benchmark.svg" alt="Colored benchmark terminal" width="100%">
</p>

### More proof at a glance

<p align="center">
  <img src="assets/adapter_pool.svg" alt="Polyglot workers cold vs warm pool" width="100%">
</p>

<p align="center">
  <img src="assets/multi_actor.svg" alt="Multi actor scale" width="100%">
</p>

<table>
<tr><th>10,000 event scenario</th><th>Linux</th><th>Windows</th></tr>
<tr><td>Counter actor: run / send</td><td><b>8.4 ms</b> / 16.9 ms</td><td>20.2 ms / 37.9 ms</td></tr>
<tr><td>Notes actor with 140 KB state: run / send</td><td><b>11.7 ms</b> / 19.2 ms</td><td>24.0 ms / 42.4 ms</td></tr>
<tr><td>Crash and restart recovery</td><td><b>10.5 ms</b></td><td>22.4 ms</td></tr>
<tr><td>Sandboxed Python worker: cold / warm</td><td><b>126.1 / 57.4 ms</b></td><td>211.5 / 93.1 ms</td></tr>
<tr><td>100 actors: create / send / run</td><td><b>21.7 / 270.8 / 102.0 ms</b></td><td>170.6 / 387.1 / 338.3 ms</td></tr>
<tr><td>Disk used by 10,000 notes</td><td><b>281 KB</b></td><td>about 282 KB</td></tr>
</table>

**Throughput:** **1.19 million events per second** on durable actor runs on Linux. **174 thousand events per second** with a warm sandboxed Python worker. **98 thousand events per second** running 100 actors at the same time.

<details>
<summary><b>How we measured (and honest caveats)</b></summary>
<br>
<ul>
<li>Test machine: Intel Core Ultra 7 155U, 14 logical CPUs. Linux numbers from WSL2 Ubuntu 24.04. Windows numbers from Windows 11.</li>
<li>Docker was measured on the Windows host with Docker Desktop (WSL2 backend), warm images, networking disabled and ephemeral state with no host volume. That setup favors Docker, so treat the comparison as directional.</li>
<li>Node.js is a single process kernel doing the same durable workload, not a persistent actor runtime. Its “outer” time includes process startup.</li>
<li>Every Hemera 10k run verifies the resulting state. Scripts: <code>hemera/scripts/bench_10k.py</code>, <code>bench_node_runtimes.py</code>, <code>bench_docker_windows.py</code>.</li>
<li>Full reports: <a href="hemera/tests/HEMERA_VS_NODE_DOCKER.md">Hemera vs Node.js vs Docker</a> and <a href="hemera/tests/BENCHMARK_10K.md">10k benchmark log</a>.</li>
</ul>
</details>

***

## 💡 What you can build with Hemera

Hemera is for anything that needs to remember what it was doing.

<table>
<tr><th>You want to build</th><th>Hemera gives you</th><th>Example</th></tr>
<tr><td><b>Long running AI agents</b></td><td>Memory, files and progress that survive restarts and human review</td><td>A coding agent that works on a repo for days without losing its plan</td></tr>
<tr><td><b>MCP servers and tool servers</b></td><td>Hundreds of cheap, isolated actors with their own state and metrics</td><td>100 tools living as actors, asleep at almost zero cost</td></tr>
<tr><td><b>Local first workflows</b></td><td>One binary. No Kubernetes, no Redis, no Postgres</td><td>A laptop or edge box running ingestion, enrichment and alerts</td></tr>
<tr><td><b>Sandboxed polyglot tools</b></td><td>Python, C, Go or Node workers inside a real process sandbox plus a warm pool</td><td>A Python worker with memory limits running at 174k events per second warm</td></tr>
<tr><td><b>Timers, webhooks and retries</b></td><td>Durable timers, an outbox with retries and a dead letter queue</td><td>Reminders, deferred jobs and reliable webhooks with no cron</td></tr>
<tr><td><b>Continuity and failover</b></td><td>Async replica, leader lease, fencing and automatic lease failover</td><td>A standby machine takes over if the primary dies</td></tr>
</table>

### Why teams choose Hemera instead of gluing a stack together

<table>
<tr><th>Without Hemera</th><th>With Hemera</th></tr>
<tr><td>Agent state in memory or loose scripts</td><td>Durable actor state, safe against crashes</td></tr>
<tr><td>Database plus queue plus scheduler plus containers</td><td>One binary of about 1.5 MB plus one data folder</td></tr>
<tr><td>About 370 ms container startup per task</td><td>8.4 ms for 10,000 durable events</td></tr>
<tr><td>Manual retries and duplicated side effects</td><td>Sequence replay, outbox and dead letter queue built in</td></tr>
<tr><td>Custom glue for auth, TLS and metrics</td><td>OIDC, TLS, Prometheus metrics and a doctor command built in</td></tr>
</table>

### When should you NOT use Hemera yet?

<ul>
<li><b>Hostile multi tenant workloads that need OCI images and full root filesystem isolation.</b> Use Docker, Kata, Firecracker or gVisor. Hemera offers process class isolation.</li>
<li><b>Full memory snapshots of heap, open files and sockets.</b> Hemera supports F0 to F2 cooperative checkpoints. F3 needs CRIU with root or microVMs.</li>
<li><b>Strong multi machine consensus.</b> Hemera has async replication, a POSIX leader lease and fencing. It does not have Raft or Paxos yet.</li>
<li><b>Massively parallel CPU bound compute.</b> The daemon runs actors one at a time. Use native worker pools for that.</li>
</ul>

***

## 🧠 How it works, in one picture

<p align="center">
  <img src="assets/architecture.svg" alt="How Hemera works" width="100%">
</p>

1. **You send events to an actor.** Hemera stores them safely in the actor inbox with a monotonic sequence number.
2. **Hemera runs the actor.** It restores memory and files, applies the whole batch in one pass and commits.
3. **One durable checkpoint per run.** One journal flush plus one atomic snapshot, not one commit per event.
4. **A crash is not a disaster.** On restart, events after the last processed sequence replay automatically. No lost work, no duplicates.
5. **Big state is deduplicated.** Identical states are stored once by SHA 256 hash and cleaned up with the garbage collector.

<details>
<summary><b>For operators: full runtime capabilities and isolation details</b></summary>
<br>

### Runtime capabilities

<ul>
<li><b>Actors:</b> create, list, inspect, send, send batch, run, resume, suspend, delete, run all, and batch creation and sending across actors.</li>
<li><b>Durability:</b> atomic metadata snapshot, append only journal with disk flush, durable mailbox, sequence dedupe and crash recovery.</li>
<li><b>Builtins:</b> notes, counter and echo, with O(N) batch apply.</li>
<li><b>Polyglot workers:</b> Actor Adapter Protocol v1 over standard input and output, batch delivery and acknowledgement, durable effects, and a warm worker pool with native shims on Linux and Windows.</li>
<li><b>Coordination:</b> durable timers fired in the background, an outbox for effects and a dead letter queue.</li>
<li><b>Networking and security:</b> JSON RPC over a Unix socket with peer UID checks, or TCP loopback with a token. Optional TLS 1.2 or newer front. Static token, EdDSA JWT or RS256 with JWKS discovery. Chunked streaming for requests and replies above 256 KiB.</li>
<li><b>Scale out:</b> async primary to standby replication and a POSIX file lock leader lease with a fencing term, automatic promotion and a write gate that rejects non leaders.</li>
<li><b>Observability:</b> Prometheus or JSON metrics, worker listing and a doctor health command.</li>
</ul>

### Isolation

<table>
<tr><th>Platform</th><th>Mechanism</th><th>What it guarantees</th></tr>
<tr><td><b>Linux</b></td><td>hemesandbox</td><td>User, mount, PID, network, UTS and IPC namespaces. Capability drop, no new privileges, seccomp allowlist, rlimits. Landlock write jail and read allowlist. Read write and read only volumes. Cgroup v2 memory and PID limits. Parent death signal.</td></tr>
<tr><td><b>Windows</b></td><td>hemesandbox.exe</td><td>Job Objects for job and process memory, active process count, CPU time, kill on close and a parent watchdog. Optional AppContainer filesystem jail with workspace ACL and security capabilities.</td></tr>
<tr><td><b>macOS</b></td><td>Direct spawn</td><td>Compatibility path only. No sandbox and not verified on Apple hardware.</td></tr>
</table>

### Fidelity ladder

<table>
<tr><th>Level</th><th>What survives</th><th>Status in Hemera 0.1</th></tr>
<tr><td><b>F0 logical</b></td><td>Serialized actor state</td><td>Supported</td></tr>
<tr><td><b>F1 workspace</b></td><td>F0 plus workspace files</td><td>Supported</td></tr>
<tr><td><b>F2 process</b></td><td>F1 plus serializable process state through quiesce and restore</td><td>Supported, cooperative only, no heap or file descriptors</td></tr>
<tr><td><b>F3 memory</b></td><td>Heap, file descriptors, sockets and in flight work</td><td>Blocked, needs CRIU with root or a VM backend</td></tr>
</table>

</details>

***

## 🚀 Quickstart: your first actor in 60 seconds

```bash
cd hemera
bash scripts/build.sh

./hemera --root /tmp/demo init
./hemera --root /tmp/demo daemon &
./hemera --root /tmp/demo actor create notes --adapter builtin:notes

printf 'add\t{"text":"hello hemera"}\n' > /tmp/ev.tsv
./hemera --root /tmp/demo actor send-batch notes --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run notes --json
```

```bash
# 100 actors in one call
./hemera --root /tmp/demo actors create-batch worker --count 100 --adapter builtin:counter
./hemera --root /tmp/demo actors send-batch eventos_multi.tsv
./hemera --root /tmp/demo run-all --json

# Sandboxed Python worker
./hemera --root /tmp/demo actor create py --adapter process \
  --command "python3 $PWD/adapters/python_adapter.py" --fidelity process
./hemera --root /tmp/demo actor send-batch py --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run py --json
```

Requirements: Linux, tested on WSL2 Ubuntu 24.04, or Windows 11 with Visual Studio Build Tools and LLVM or Clang. No runtime dependencies beyond libc and the bundled C helpers.

***

## ✅ Trust: 602 checks green

<table>
<tr><th>Area</th><th>Checks</th></tr>
<tr><td>Linux integration, crash and replay, QA benchmark</td><td><b>149 · 117 · 49</b></td></tr>
<tr><td>Linux sandbox, read jail and volumes, advanced features, TLS and OIDC</td><td><b>130 · 14 · 31 · 9</b></td></tr>
<tr><td>Python adapter and core unit tests</td><td><b>17 · 26</b></td></tr>
<tr><td>Windows core, sandbox helper, AppContainer jail</td><td><b>27 · 28 · 5</b></td></tr>
<tr><td><b>Total</b></td><td><b>602 green</b></td></tr>
</table>

Every 10k benchmark is verified correct on both Linux and Windows. Kill the daemon in the middle of a run with a hard kill: state recovers, pending events replay and deterministic actors never duplicate work.

***

## 🧭 Honest limits

1. **F3 full memory snapshots** need CRIU with root or a microVM or gVisor backend. That is not available in this environment.
2. **macOS** has no sandbox and has not been verified on Apple hardware.
3. **OCI images and container volumes** are not implemented. Hemera volumes are Landlock path allowlists for read write and read only access.
4. **High availability** covers async replication, a POSIX leader lease, fencing and automatic promotion. It does not include multi machine consensus or a Windows leader lease yet.
5. **Windows AppContainer** is optional and needs ACL setup for interpreters like Python.
6. **Version 0.1** is an open source prototype on a pre alpha toolchain. It is not hardened production yet.

***

## 📚 Docs and links

<table>
<tr><th>Resource</th><th>What is inside</th></tr>
<tr><td><a href="hemera/README.md">hemera/README.md</a></td><td>Full technical guide, CLI, manifests, architecture and limits</td></tr>
<tr><td><a href="hemera/docs/REFERENCE.md">hemera/docs/REFERENCE.md</a></td><td>CLI flags, RPC methods, adapter protocol, storage layout and errors</td></tr>
<tr><td><a href="hemera/tests/BENCHMARK_10K.md">hemera/tests/BENCHMARK_10K.md</a></td><td>Detailed 10k benchmarks across all optimization rounds</td></tr>
<tr><td><a href="hemera/tests/HEMERA_VS_NODE_DOCKER.md">hemera/tests/HEMERA_VS_NODE_DOCKER.md</a></td><td>Full Hemera vs Node.js vs Docker report</td></tr>
<tr><td><a href="hemera/tests/COMPARISON.md">hemera/tests/COMPARISON.md</a></td><td>Comparisons against SQLite, Python and Docker baselines</td></tr>
<tr><td><a href="hemera/tests/PLATFORM_BENCHMARKS.md">hemera/tests/PLATFORM_BENCHMARKS.md</a></td><td>Linux vs Windows vs macOS intermediate representation</td></tr>
<tr><td><a href="docs/">docs/</a></td><td>Research, implementation report and adversarial code review</td></tr>
</table>

```text
HEMERA/
├─ README.md                       this page
├─ assets/                         colored benchmark and architecture SVGs
├─ scripts/gen_readme_assets.py    regenerates every graphic
├─ docs/                           research, implementation report, review
└─ hemera/                         runtime: core, adapters, sandbox helpers, tests, benches
```

***

<p align="center">
  <b>Hemera 0.1</b><br>
  Stop operating a distributed stack just to remember what your agents were doing.<br>
  <i>Persistent actor runtime. Open source. Built to outlive the process.</i><br><br>
  <a href="https://github.com/Ddm140207/Hemera">github.com/Ddm140207/Hemera</a>
</p>
