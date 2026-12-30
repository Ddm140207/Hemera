#!/usr/bin/env python3
"""Generate colored SVG graphics for the Hemera launch README.
Run: python3 scripts/gen_readme_assets.py   (writes assets/*.svg)
"""
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "assets")
os.makedirs(OUT, exist_ok=True)

FONT = "'Segoe UI', 'Inter', 'Helvetica Neue', Arial, sans-serif"
MONO = "'Cascadia Code', 'Fira Code', Consolas, monospace"
BG = "#0B1020"
PANEL = "#121A2E"
GRID = "#1F2A44"
TXT = "#E6EDF7"
MUTED = "#8FA3BF"
VIOLET = "#8B5CF6"
CYAN = "#22D3EE"
GREEN = "#34D399"
AMBER = "#FBBF24"
PINK = "#F472B6"
BLUE = "#60A5FA"

def esc(s):
    return (s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
             .replace('"', "&quot;"))

def svg(name, w, h, body, defs=""):
    doc = f'''<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}" role="img">
<defs>
  <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
    <stop offset="0" stop-color="#0B1020"/><stop offset="1" stop-color="#111827"/>
  </linearGradient>
  <linearGradient id="hero" x1="0" y1="0" x2="1" y2="0">
    <stop offset="0" stop-color="#8B5CF6"/><stop offset="0.55" stop-color="#22D3EE"/><stop offset="1" stop-color="#34D399"/>
  </linearGradient>
  <linearGradient id="barHemera" x1="0" y1="0" x2="1" y2="0">
    <stop offset="0" stop-color="#8B5CF6"/><stop offset="1" stop-color="#22D3EE"/>
  </linearGradient>
  <linearGradient id="barWin" x1="0" y1="0" x2="1" y2="0">
    <stop offset="0" stop-color="#60A5FA"/><stop offset="1" stop-color="#22D3EE"/>
  </linearGradient>
  <linearGradient id="barNode" x1="0" y1="0" x2="1" y2="0">
    <stop offset="0" stop-color="#34D399"/><stop offset="1" stop-color="#A3E635"/>
  </linearGradient>
  <linearGradient id="barBad" x1="0" y1="0" x2="1" y2="0">
    <stop offset="0" stop-color="#FBBF24"/><stop offset="1" stop-color="#F472B6"/>
  </linearGradient>
  <linearGradient id="barWorse" x1="0" y1="0" x2="1" y2="0">
    <stop offset="0" stop-color="#F472B6"/><stop offset="1" stop-color="#FB7185"/>
  </linearGradient>
  <filter id="shadow" x="-20%" y="-20%" width="140%" height="140%">
    <feDropShadow dx="0" dy="6" stdDeviation="10" flood-color="#000000" flood-opacity="0.35"/>
  </filter>
  <pattern id="dots" width="24" height="24" patternUnits="userSpaceOnUse">
    <circle cx="2" cy="2" r="1" fill="#1E293B"/>
  </pattern>
  {defs}
</defs>
<rect width="{w}" height="{h}" fill="url(#bg)"/>
<rect width="{w}" height="{h}" fill="url(#dots)" opacity="0.55"/>
{body}
</svg>'''
    with open(os.path.join(OUT, name), "w", encoding="utf-8", newline="\n") as f:
        f.write(doc)
    print("wrote", os.path.join("assets", name))

# ---------------------------------------------------------------- logo banner
b = []
b.append(f'<rect x="0" y="0" width="1200" height="300" fill="url(#bg)"/>')
b.append(f'<circle cx="1020" cy="40" r="190" fill="#8B5CF6" opacity="0.16"/>')
b.append(f'<circle cx="1130" cy="240" r="150" fill="#22D3EE" opacity="0.12"/>')
b.append('<rect x="60" y="58" width="6" height="78" rx="3" fill="url(#hero)"/>')
b.append(f'<text x="86" y="104" font-family="{FONT}" font-size="62" font-weight="800" fill="{TXT}" letter-spacing="2">HEMERA</text>')
b.append(f'<text x="88" y="138" font-family="{FONT}" font-size="19" font-weight="600" fill="{CYAN}" letter-spacing="3">PERSISTENT ACTOR RUNTIME FOR AGENTS</text>')
b.append(f'<text x="62" y="196" font-family="{FONT}" font-size="22" fill="{TXT}">The runtime where agents never lose the thread.</text>')
chips = [("8.4 ms", "10k durable events", GREEN), ("1.19M/s", "actor throughput", CYAN), ("602", "green checks", VIOLET), ("~1.5 MB", "single binary", AMBER)]
x = 62
for val, label, col in chips:
    b.append(f'<rect x="{x}" y="222" width="246" height="46" rx="12" fill="{PANEL}" stroke="{col}" stroke-opacity="0.55"/>')
    b.append(f'<text x="{x+16}" y="251" font-family="{FONT}" font-size="20" font-weight="800" fill="{col}">{esc(val)}</text>')
    b.append(f'<text x="{x+16}" y="262" font-family="{FONT}" font-size="9" fill="{MUTED}"> </text>')
    b.append(f'<text x="{x+102}" y="250" font-family="{FONT}" font-size="13" fill="{MUTED}">{esc(label)}</text>')
    x += 262
svg("logo-banner.svg", 1200, 300, "\n".join(b))

# ---------------------------------------------------------------- head to head
b = []
b.append(f'<text x="56" y="58" font-family="{FONT}" font-size="34" font-weight="800" fill="{TXT}">HEAD-TO-HEAD: HOW MUCH FASTER IS HEMERA?</text>')
b.append(f'<text x="56" y="86" font-family="{FONT}" font-size="16" fill="{MUTED}">Same host family · 10,000 durable events per run · higher x = Hemera advantage</text>')
cards = [
    ("45×", "faster than Docker", "8.4 ms vs 373.8 ms\nper durable actor run", VIOLET, CYAN),
    ("4.3×", "faster than Node.js", "8.4 ms full Hemera run\nvs 35.8 ms outer wall", BLUE, CYAN),
    ("3.3×", "faster Python cold start", "126 ms Hemera Linux vs\n417 ms Python-in-Docker", GREEN, CYAN),
    ("2.0×", "faster on Windows too", "211 ms Hemera Windows vs\n417 ms Python-in-Docker", AMBER, PINK),
]
x = 56
for big, title, sub, c1, c2 in cards:
    b.append(f'<rect x="{x}" y="112" width="258" height="168" rx="18" fill="{PANEL}" stroke="{c1}" stroke-opacity="0.55" filter="url(#shadow)"/>')
    b.append(f'<rect x="{x}" y="112" width="258" height="6" rx="3" fill="{c1}"/>')
    b.append(f'<text x="{x+20}" y="176" font-family="{FONT}" font-size="52" font-weight="900" fill="{c1}">{esc(big)}</text>')
    b.append(f'<text x="{x+20}" y="205" font-family="{FONT}" font-size="16" font-weight="700" fill="{TXT}">{esc(title)}</text>')
    for i, line in enumerate(sub.split("\n")):
        b.append(f'<text x="{x+20}" y="232" font-family="{FONT}" font-size="12.5" fill="{MUTED}"><tspan x="{x+20}" dy="{i*17}">{esc(line)}</tspan></text>')
    x += 272
# bottom strip: throughput comparison
b.append(f'<rect x="56" y="304" width="1088" height="2" fill="{GRID}"/>')
b.append(f'<text x="56" y="342" font-family="{FONT}" font-size="15" font-weight="700" fill="{TXT}">Effective 10k-event throughput</text>')
items = [("Hemera Linux", 100, "1.19M ev/s", "url(#barHemera)"), ("Node.js outer", 23.5, "280k ev/s", "url(#barNode)"), ("Docker durable", 2.2, "26.7k ev/s", "url(#barWorse)")]
y = 360
for label, pct, val, grad in items:
    b.append(f'<text x="56" y="{y+15}" font-family="{FONT}" font-size="13" fill="{MUTED}">{esc(label)}</text>')
    b.append(f'<rect x="220" y="{y}" width="700" height="20" rx="8" fill="{GRID}"/>')
    b.append(f'<rect x="220" y="{y}" width="{max(14, 700*pct/100):.1f}" height="20" rx="8" fill="{grad}"/>')
    b.append(f'<text x="940" y="{y+15}" font-family="{MONO}" font-size="13" font-weight="700" fill="{TXT}">{esc(val)}</text>')
    y += 32
svg("head-to-head.svg", 1200, 480, "\n".join(b))

# ---------------------------------------------------------------- hero benchmark
b = []
b.append(f'<text x="56" y="56" font-family="{FONT}" font-size="32" font-weight="800" fill="{TXT}">10,000 DURABLE EVENTS — WALL TIME</text>')
b.append(f'<text x="56" y="84" font-family="{FONT}" font-size="16" fill="{MUTED}">Lower is better · includes durable mailbox, journal fsync, atomic snapshot · p50</text>')
rows = [("Hemera Linux", 8.4, "8.4 ms · 1.19M ev/s", "url(#barHemera)", "1.0"),
        ("Hemera Windows", 20.2, "20.2 ms · 496k ev/s", "url(#barWin)", "1.0"),
        ("Node.js (outer wall)", 35.8, "35.8 ms · 280k ev/s", "url(#barNode)", "1.0"),
        ("Docker durable container", 373.8, "373.8 ms · 26.7k ev/s", "url(#barWorse)", "1.0")]
import math
maxv = 430.0
x0, w = 280, 760
y = 126
for label, val, txt, grad, _ in rows:
    b.append(f'<text x="56" y="{y+25}" font-family="{FONT}" font-size="17" font-weight="700" fill="{TXT}">{esc(label)}</text>')
    b.append(f'<rect x="{x0}" y="{y}" width="{w}" height="36" rx="10" fill="{GRID}"/>')
    bw = max(18, w * val / maxv)
    b.append(f'<rect x="{x0}" y="{y}" width="{bw:.1f}" height="36" rx="10" fill="{grad}"/>')
    tx = x0 + bw + 14
    if tx + 260 > 1180:
        tx = 1150 - 210
        b.append(f'<text x="{tx}" y="{y+24}" font-family="{MONO}" font-size="14" font-weight="700" fill="{TXT}">{esc(txt)}</text>')
    else:
        b.append(f'<text x="{tx}" y="{y+24}" font-family="{MONO}" font-size="14" font-weight="700" fill="{TXT}">{esc(txt)}</text>')
    y += 62
b.append(f'<rect x="56" y="392" width="1088" height="1" fill="{GRID}"/>')
b.append(f'<text x="56" y="424" font-family="{FONT}" font-size="14" fill="{MUTED}">Hemera does one journal fsync + one atomic snapshot per run, not one synchronous commit per event.</text>')
b.append(f'<text x="56" y="448" font-family="{FONT}" font-size="13" fill="{VIOLET}">~45× faster per run than a Docker container-per-actor policy · ~4.3× faster end-to-end than spawning Node.js</text>')
svg("hero-benchmark.svg", 1200, 480, "\n".join(b))

# ---------------------------------------------------------------- terminal colored ASCII chart
lines = [
    ("$ hemera bench 10k --durable", MUTED),
    ("", TXT),
    ("10,000 DURABLE EVENTS · WALL TIME p50", TXT),
    ("", TXT),
    ("Hemera Linux    ", GREEN, "8.4 ms   ", "████████████████████████████████  ", "1.19M ev/s"),
    ("Hemera Windows  ", CYAN, "20.2 ms  ", "███████████████████████████████   ", "496k ev/s"),
    ("Node.js outer   ", BLUE, "35.8 ms  ", "████████████████████████████      ", "280k ev/s"),
    ("Docker durable  ", PINK, "373.8 ms ", "████████████████████              ", "26.7k ev/s"),
    ("", TXT),
    ("WINNER: HEMERA  ·  ~45× faster than Docker per durable run", AMBER),
    ("                  ~4.3× faster end-to-end than Node.js", AMBER),
]
b = []
b.append(f'<rect x="20" y="20" width="1160" height="430" rx="18" fill="#070B14" stroke="{GRID}"/>')
b.append(f'<circle cx="52" cy="50" r="7" fill="#FB7185"/><circle cx="76" cy="50" r="7" fill="{AMBER}"/><circle cx="100" cy="50" r="7" fill="{GREEN}"/>')
b.append(f'<text x="590" y="55" text-anchor="middle" font-family="{MONO}" font-size="12" fill="{MUTED}">hemera — benchmark terminal</text>')
y = 98
for item in lines:
    if len(item) == 2:
        txt, col = item
        if txt:
            b.append(f'<text x="52" y="{y}" font-family="{MONO}" font-size="18" font-weight="700" fill="{col}">{esc(txt)}</text>')
        y += 30
    else:
        name, c, val, bar, tail = item
        # bar chars colored
        b.append(f'<text x="52" y="{y}" font-family="{MONO}" font-size="19" font-weight="700" fill="{c}">{esc(name)}</text>')
        b.append(f'<text x="248" y="{y}" font-family="{MONO}" font-size="19" font-weight="700" fill="{TXT}">{esc(val)}</text>')
        # use colored block glyphs; SVG font renders blocks as solid blocks
        b.append(f'<text x="360" y="{y}" font-family="{MONO}" font-size="19" fill="{c}">{esc(bar)}</text>')
        b.append(f'<text x="820" y="{y}" font-family="{MONO}" font-size="17" fill="{MUTED}">{esc(tail)}</text>')
        y += 42
svg("terminal-benchmark.svg", 1200, 470, "\n".join(b))

# ---------------------------------------------------------------- adapter pool
b = []
b.append(f'<text x="56" y="56" font-family="{FONT}" font-size="32" font-weight="800" fill="{TXT}">POLYGLOT WORKERS — COLD VS WARM POOL</text>')
b.append(f'<text x="56" y="84" font-family="{FONT}" font-size="16" fill="{MUTED}">Sandboxed Python adapter · 10k mixed events · wall time ms (lower is better)</text>')
groups = [("Linux", 126.1, 57.4, "126 ms", "57 ms", "174k ev/s warm"), ("Windows", 211.5, 93.1, "211 ms", "93 ms", "107k ev/s warm")]
maxv = 240.0
x = 110
for name, cold, warm, cl, wl, note in groups:
    b.append(f'<text x="{x+120}" y="126" text-anchor="middle" font-family="{FONT}" font-size="20" font-weight="800" fill="{TXT}">{esc(name)}</text>')
    for i, (val, lab, grad, col) in enumerate([(cold, cl, "url(#barWorse)", PINK), (warm, wl, "url(#barHemera)", GREEN)]):
        h = 230 * val / maxv
        bx = x + i * 130
        by = 380 - h
        b.append(f'<rect x="{bx}" y="{by:.1f}" width="92" height="{h:.1f}" rx="12" fill="{grad}"/>')
        b.append(f'<text x="{bx+46}" y="{by-12:.1f}" text-anchor="middle" font-family="{MONO}" font-size="18" font-weight="800" fill="{col}">{esc(lab)}</text>')
    b.append(f'<text x="{x+64}" y="408" text-anchor="middle" font-family="{FONT}" font-size="13" fill="{MUTED}">cold</text>')
    b.append(f'<text x="{x+194}" y="408" text-anchor="middle" font-family="{FONT}" font-size="13" fill="{GREEN}">warm pool</text>')
    b.append(f'<text x="{x+130}" y="438" text-anchor="middle" font-family="{MONO}" font-size="12" fill="{CYAN}">{esc(note)}</text>')
    x += 440
b.append(f'<rect x="820" y="140" width="300" height="110" rx="14" fill="{PANEL}" stroke="{PINK}" stroke-opacity="0.5"/>')
b.append(f'<text x="840" y="172" font-family="{FONT}" font-size="14" font-weight="700" fill="{TXT}">Reference: Python-in-Docker</text>')
b.append(f'<text x="840" y="204" font-family="{FONT}" font-size="34" font-weight="900" fill="{PINK}">417 ms</text>')
b.append(f'<text x="840" y="230" font-family="{FONT}" font-size="12.5" fill="{MUTED}">cold start · Hemera is 3.3× faster Linux</text>')
svg("adapter-pool.svg", 1200, 470, "\n".join(b))

# ---------------------------------------------------------------- multi actor
b = []
b.append(f'<text x="56" y="56" font-family="{FONT}" font-size="32" font-weight="800" fill="{TXT}">MULTI-ACTOR SCALE — 100 ACTORS × 100 EVENTS</text>')
b.append(f'<text x="56" y="84" font-family="{FONT}" font-size="16" fill="{MUTED}">Linux · one RPC per phase · 10,000 durable events total · ms</text>')
ops = [("Create 100 actors", 21.7, "21.7 ms", "url(#barHemera)"), ("Enqueue 10k events", 270.8, "270.8 ms", "url(#barWin)"), ("Run-all 100 actors", 102.0, "102.0 ms", "url(#barNode)")]
y = 130
maxv = 320.0
for label, val, txt, grad in ops:
    b.append(f'<text x="56" y="{y+24}" font-family="{FONT}" font-size="17" font-weight="700" fill="{TXT}">{esc(label)}</text>')
    b.append(f'<rect x="320" y="{y}" width="680" height="34" rx="10" fill="{GRID}"/>')
    bw = max(18, 680 * val / maxv)
    b.append(f'<rect x="320" y="{y}" width="{bw:.1f}" height="34" rx="10" fill="{grad}"/>')
    b.append(f'<text x="{320+bw+14:.1f}" y="{y+23}" font-family="{MONO}" font-size="15" font-weight="800" fill="{TXT}">{esc(txt)}</text>')
    y += 64
b.append(f'<text x="56" y="356" font-family="{FONT}" font-size="14" fill="{CYAN}">98k events/s running 100 actors in parallel — without 100 CLI processes or 100 containers.</text>')
svg("multi-actor.svg", 1200, 400, "\n".join(b))

# ---------------------------------------------------------------- simple architecture (non-technical)
b = []
b.append(f'<text x="56" y="52" font-family="{FONT}" font-size="30" font-weight="800" fill="{TXT}">HOW HEMERA WORKS — IN ONE PICTURE</text>')
boxes = [
    (56, 110, 250, 120, "YOUR AGENTS & APPS", "CLI · JSON-RPC · TLS\nDocker-style API simplicity", VIOLET),
    (370, 110, 280, 120, "HEMERA RUNTIME", "Actors · timers · batches\nauth · streaming · HA", CYAN),
    (720, 110, 240, 120, "ISOLATED WORKERS", "Builtins or any language\nsandboxed & pooled", GREEN),
    (1024, 110, 120, 120, "STATE", "Durable\n+ dedupe", AMBER),
]
for x, y, w, h, title, sub, col in boxes:
    b.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="16" fill="{PANEL}" stroke="{col}" stroke-opacity="0.6" filter="url(#shadow)"/>')
    b.append(f'<text x="{x+w/2}" y="{y+40}" text-anchor="middle" font-family="{FONT}" font-size="14" font-weight="800" fill="{col}">{esc(title)}</text>')
    for i, line in enumerate(sub.split("\n")):
        b.append(f'<text x="{x+w/2}" y="{y+68+i*20}" text-anchor="middle" font-family="{FONT}" font-size="12.5" fill="{MUTED}">{esc(line)}</text>')
for x1, x2 in [(306, 370), (650, 720), (960, 1024)]:
    b.append(f'<path d="M{x1} 170 H{x2-8}" stroke="{CYAN}" stroke-width="2.5"/><path d="M{x2-12} 163 L{x2-2} 170 L{x2-12} 177" fill="{CYAN}"/>')
b.append(f'<rect x="56" y="270" width="1088" height="68" rx="14" fill="{PANEL}" stroke="{GRID}"/>')
b.append(f'<text x="80" y="300" font-family="{FONT}" font-size="14" font-weight="700" fill="{TXT}">One run = one fsync + one atomic snapshot.</text>')
b.append(f'<text x="80" y="322" font-family="{FONT}" font-size="13" fill="{MUTED}">Crash mid-run? On restart, events with seq &gt; last_processed_seq replay automatically. No lost work, no duplicates.</text>')
svg("architecture.svg", 1200, 370, "\n".join(b))
print("all assets generated in", OUT)
