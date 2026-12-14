#!/usr/bin/env python3
"""Ollama GPU watchdog (host cron, every 2 min).

RETIRED 2026-12-07: a second GPU (GTX 1070) went in. Ollama is pinned to it alone
(ollama.service.d/40-gpu.conf) and voice-local to the 1660 Ti (compose device_ids),
so the two no longer fight over one card. The cron line is commented out. Kept in
case the host goes back to one shared card. If it is revived, gpu_free_mib() must
read only Ollama's card (`nvidia-smi -i <uuid>`), not the max across all cards.

Ollama decides GPU vs CPU placement once, when it loads a model. If the GPU is
busy at that moment (the voice-local TTS service holds ~4 GB of the 6 GB 1660 Ti
while it voices a video), the model lands in system RAM and STAYS there for as
long as requests keep it alive, even after the GPU frees up. Measured 2026-12-04:
generation 4.7 tok/s on CPU vs 22-26 tok/s on GPU, ~8 CPU cores and 11 GB RAM
busy; 3 such spells in 12 h, ~7 h CPU-only.

Each run: if a loaded model is mostly in RAM and the GPU now has room for it:
  1. soft: ask Ollama to unload it (keep_alive 0). Clean, but Ollama only unloads
     once no request is running, and a busy Graphiti queue never lets it idle.
  2. hard (still on CPU HARD_AFTER_S later): stop the llama-server runner as the
     `ollama` user. Needs one sudoers line (Lucas adds it):
       lucas ALL=(ollama) NOPASSWD: /usr/bin/pkill -x llama-server
     The request in flight gets an error and Graphiti retries it (max_retries 3);
     the retry reloads the model onto the GPU in ~4 s.

Event log (JSON lines, only when something changes): ~/monitor/ollama-gpu-watch.jsonl
  cpu_detected  model found mostly in RAM (spell starts)
  unload        soft unload sent (keep_alive 0)
  hard_unload   runner stopped (soft unload didn't take)
  hard_unavailable  (once per spell) soft didn't take and the sudoers line is missing
  gpu_restored  spell over; cpu_s = how long it ran on CPU
  waiting       (once per spell) GPU still too full to move it back
`--report` prints spell totals from the log.
"""
import json
import os
import subprocess
import sys
import time
import urllib.request

OLLAMA = os.environ.get("OLLAMA_URL", "http://127.0.0.1:11434")
LOG = os.environ.get("GPU_WATCH_LOG", os.path.expanduser("~/monitor/ollama-gpu-watch.jsonl"))
STATE = os.environ.get("GPU_WATCH_STATE", os.path.expanduser("~/.local/state/ollama-gpu-watch.json"))
# qwen2.5:7b at 25/29 layers needs ~4.0 GB (weights 3.6 + KV 0.3 + compute 0.1).
MIN_ROOM_MIB = int(os.environ.get("GPU_WATCH_MIN_ROOM_MIB", "4000"))
# Below this share of the model in VRAM it counts as "on CPU". 25/29 layers = ~0.78.
SHARE_MIN = float(os.environ.get("GPU_WATCH_SHARE_MIN", "0.6"))
# Never unload twice within this window (stops flapping if the GPU fills again on reload).
COOLDOWN_S = int(os.environ.get("GPU_WATCH_COOLDOWN_S", "600"))
# Give the soft unload this long before stopping the runner.
HARD_AFTER_S = int(os.environ.get("GPU_WATCH_HARD_AFTER_S", "180"))
HARD_CMD = os.environ.get("GPU_WATCH_HARD_CMD", "sudo -n -u ollama /usr/bin/pkill -x llama-server").split()
FREE_MIB_OVERRIDE = os.environ.get("GPU_WATCH_FREE_MIB")  # tests only


def decide(models, free_mib, last_unload, now, min_room=MIN_ROOM_MIB, share_min=SHARE_MIN, cooldown=COOLDOWN_S):
    # cooldown applies between soft unloads; the hard step is timed separately in main().
    """Pure decision. Returns (cpu_models, to_unload, blocked).

    cpu_models: names mostly in RAM. to_unload: [(name, detail)] to unload now.
    blocked: [(name, detail)] on CPU but the GPU has no room yet (or cooldown).
    """
    cpu, unload, blocked = [], [], []
    for m in models:
        size = m.get("size") or 0
        vram = m.get("size_vram") or 0
        if size <= 0:
            continue
        share = vram / size
        if share >= share_min:
            continue
        name = m.get("name") or m.get("model") or "?"
        cpu.append(name)
        room = free_mib + vram / 2**20  # unloading also frees what it holds now
        detail = f"share={share:.2f} room={room:.0f}MiB"
        if room < min_room:
            blocked.append((name, detail + " (gpu busy)"))
        elif now - last_unload < cooldown:
            blocked.append((name, detail + " (cooldown)"))
        else:
            unload.append((name, detail))
    return cpu, unload, blocked


def http_json(path, body=None, timeout=10):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(OLLAMA + path, data=data, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or b"{}")


def gpu_free_mib():
    if FREE_MIB_OVERRIDE is not None:
        return int(FREE_MIB_OVERRIDE)
    out = subprocess.run(
        ["nvidia-smi", "--query-gpu=memory.free", "--format=csv,noheader,nounits"],
        capture_output=True, text=True, timeout=15, check=True,
    ).stdout
    # Most free on any one card (Ollama may split, but one card with room is the useful case).
    return max(int(x) for x in out.split())


def load_state():
    try:
        with open(STATE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {"last_unload": 0, "spell_start": None, "waiting_logged": False, "soft_at": None, "hard_missing_logged": False}


def save_state(st):
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, STATE)


def log(event, **kw):
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    rec = {"ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "event": event, **kw}
    with open(LOG, "a") as f:
        f.write(json.dumps(rec) + "\n")
    print(json.dumps(rec))


def report():
    spells, unloads = [], 0
    try:
        with open(LOG) as f:
            for line in f:
                r = json.loads(line)
                if r["event"] == "gpu_restored":
                    spells.append(r.get("cpu_s", 0))
                elif r["event"] == "unload":
                    unloads += 1
    except OSError:
        pass
    total = sum(spells)
    print(f"spells={len(spells)} unloads={unloads} cpu_time={total/3600:.2f}h "
          f"longest={max(spells, default=0)/60:.0f}min median={sorted(spells)[len(spells)//2]/60 if spells else 0:.0f}min")


def main():
    if "--report" in sys.argv:
        report()
        return 0
    try:
        models = http_json("/api/ps").get("models", [])
    except OSError:
        return 0  # Ollama down or restarting: nothing to do
    now = time.time()
    st = load_state()
    free = gpu_free_mib()
    cpu, unload, blocked = decide(models, free, st.get("last_unload", 0), now)

    if cpu and not st.get("spell_start"):
        st["spell_start"] = now
        st["waiting_logged"] = False
        log("cpu_detected", models=cpu, free_mib=free)
    if not cpu and st.get("spell_start"):
        log("gpu_restored", cpu_s=round(now - st["spell_start"]), free_mib=free)
        st["spell_start"] = None
        st["waiting_logged"] = False
        st["soft_at"] = None
        st["hard_missing_logged"] = False

    soft_at = st.get("soft_at")
    room_now = [n for n, d in blocked if "cooldown" in d]  # on CPU, room exists, soft already sent
    if soft_at and room_now and now - soft_at >= HARD_AFTER_S:
        r = subprocess.run(HARD_CMD, capture_output=True, text=True, timeout=30)
        if r.returncode == 0:
            st["soft_at"] = None
            st["last_unload"] = now
            log("hard_unload", models=room_now, after_s=round(now - soft_at))
        elif not st.get("hard_missing_logged"):
            st["hard_missing_logged"] = True
            log("hard_unavailable", rc=r.returncode, err=(r.stderr or r.stdout).strip()[:200])
    for name, detail in unload:
        # No prompt + keep_alive 0 = unload once no request is running.
        http_json("/api/generate", {"model": name, "keep_alive": 0}, timeout=120)
        st["last_unload"] = now
        st["soft_at"] = now
        log("unload", model=name, detail=detail)
    if blocked and not unload and not room_now and not st.get("waiting_logged"):
        st["waiting_logged"] = True
        log("waiting", models=[f"{n} {d}" for n, d in blocked])

    save_state(st)
    return 0


if __name__ == "__main__":
    sys.exit(main())
