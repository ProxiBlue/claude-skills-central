#!/bin/bash
# Tests for ollama-gpu-watch.py: pure decide() cases, then end-to-end runs against a
# fake Ollama (/api/ps + /api/generate) with a sandboxed log/state and a fixed GPU free value.
# Run: bash ollama-gpu-watch.test.sh
DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$DIR/ollama-gpu-watch.py"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok   $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL $1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3' got '$2')"; fi; }

# --- decide() ---------------------------------------------------------------
out=$(python3 - "$SCRIPT" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("w", sys.argv[1]); w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
GB = 2**30
cpu  = {"name": "q", "size": 5.19*GB, "size_vram": 0.11*GB}   # 0/29 layers
gpu  = {"name": "q", "size": 5.19*GB, "size_vram": 4.05*GB}   # 25/29 layers
d = w.decide
def r(x): return ",".join(n for n, _ in x)
c,u,b = d([gpu], 500, 0, 10_000);              print("gpu_ok", c == [] and u == [] and b == [])
c,u,b = d([cpu], 4600, 0, 10_000);             print("cpu_room", r(u) == "q" and c == ["q"])
c,u,b = d([cpu], 600, 0, 10_000);              print("cpu_busy", u == [] and "gpu busy" in b[0][1])
c,u,b = d([cpu], 4600, 9_900, 10_000);         print("cooldown", u == [] and "cooldown" in b[0][1])
c,u,b = d([cpu], 3900, 0, 10_000);             print("room_counts_own_vram", r(u) == "q")   # 3900 + ~113 MiB held
c,u,b = d([], 4600, 0, 10_000);                print("nothing_loaded", c == [] and u == [])
c,u,b = d([{"name": "z", "size": 0}], 4600, 0, 10_000); print("zero_size_ignored", c == [])
PY
)
while read -r name res; do check "decide: $name" "$res" True; done <<<"$out"

# --- end to end against a fake Ollama ---------------------------------------
H=$(mktemp -d); trap 'kill "$SRV_PID" 2>/dev/null; rm -rf "$H"' EXIT
cat > "$H/srv.py" <<'PY'
import http.server, json, pathlib, sys
H = pathlib.Path(sys.argv[2])
class Hd(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, body):
        b = json.dumps(body).encode(); self.send_response(200)
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        self.reply(json.loads((H / "ps.json").read_text()))
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); body = self.rfile.read(n).decode()
        with open(H / "requests", "a") as f: f.write(self.path + " " + body + "\n")
        if not (H / "busy").exists():                     # busy = Ollama ignores soft unload
            (H / "ps.json").write_text('{"models": []}')   # unloaded
        self.reply({"done": True})
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Hd).serve_forever()
PY
echo '{"models":[{"name":"qwen2.5:7b-instruct","size":5192128920,"size_vram":116779909}]}' > "$H/ps.json"
PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
python3 "$H/srv.py" "$PORT" "$H" & SRV_PID=$!
for _ in $(seq 50); do curl -s "http://127.0.0.1:$PORT/" >/dev/null 2>&1 && break; sleep 0.1; done
run() { OLLAMA_URL="http://127.0.0.1:$PORT" GPU_WATCH_LOG="$H/log.jsonl" GPU_WATCH_STATE="$H/state.json" GPU_WATCH_FREE_MIB="$1" python3 "$SCRIPT" >/dev/null; }
ev()  { python3 -c 'import json,sys;print(" ".join(json.loads(l)["event"] for l in open(sys.argv[1])))' "$H/log.jsonl"; }

run 600;  check "e2e: busy gpu -> no unload" "$(cat "$H/requests" 2>/dev/null)" ""
check "e2e: spell + waiting logged once" "$(ev)" "cpu_detected waiting"
run 600;  check "e2e: waiting not repeated" "$(ev)" "cpu_detected waiting"
run 4700; check "e2e: room -> keep_alive 0 sent" "$(cat "$H/requests")" '/api/generate {"model": "qwen2.5:7b-instruct", "keep_alive": 0}'
check "e2e: unload logged" "$(ev)" "cpu_detected waiting unload"
run 4700; check "e2e: restored after unload" "$(ev)" "cpu_detected waiting unload gpu_restored"
check "e2e: report" "$(GPU_WATCH_LOG="$H/log.jsonl" python3 "$SCRIPT" --report | cut -d' ' -f1-2)" "spells=1 unloads=1"

# Busy Ollama: soft unload doesn't take -> hard step (fake pkill clears the model).
CPU_PS='{"models":[{"name":"qwen2.5:7b-instruct","size":5192128920,"size_vram":116779909}]}'
echo "$CPU_PS" > "$H/ps.json"; touch "$H/busy"; : > "$H/log.jsonl"; rm -f "$H/state.json"
printf '#!/bin/sh\necho killed >> "%s/hard"\necho "{\\"models\\": []}" > "%s/ps.json"\n' "$H" "$H" > "$H/fake-pkill"; chmod +x "$H/fake-pkill"
hrun() { GPU_WATCH_HARD_AFTER_S="$2" GPU_WATCH_HARD_CMD="$3" run "$1"; }
hrun 4700 9999 "$H/fake-pkill"; check "hard: soft first" "$(ev)" "cpu_detected unload"
hrun 4700 9999 "$H/fake-pkill"; check "hard: not before grace" "$(cat "$H/hard" 2>/dev/null)" ""
hrun 4700 0 "$H/fake-pkill";    check "hard: runner stopped after grace" "$(cat "$H/hard" 2>/dev/null)" "killed"
check "hard: logged" "$(ev)" "cpu_detected unload hard_unload"
hrun 4700 0 "$H/fake-pkill";    check "hard: restored" "$(ev)" "cpu_detected unload hard_unload gpu_restored"

# No sudoers line: hard step fails -> logged once, no crash.
echo "$CPU_PS" > "$H/ps.json"; : > "$H/log.jsonl"; rm -f "$H/state.json"
hrun 4700 0 false; hrun 4700 0 false; hrun 4700 0 false; rc=$?
check "hard: missing sudo logged once" "$(ev)" "cpu_detected unload hard_unavailable"
check "hard: missing sudo exit 0" "$rc" 0
rm -f "$H/busy"
kill "$SRV_PID"; wait "$SRV_PID" 2>/dev/null
OLLAMA_URL="http://127.0.0.1:$PORT" GPU_WATCH_LOG="$H/log2.jsonl" GPU_WATCH_STATE="$H/s2.json" GPU_WATCH_FREE_MIB=4700 python3 "$SCRIPT"; rc=$?
check "e2e: ollama down -> exit 0" "$rc" 0

echo "--- $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
