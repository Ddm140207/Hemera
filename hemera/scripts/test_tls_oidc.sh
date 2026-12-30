#!/usr/bin/env bash
# OIDC RS256 + JWKS discovery/fetch + TLS front verification.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
EXE="$REPO/hemera"
cd "$REPO"
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }
R="$(mktemp -d /tmp/hemera-tls.XXXXXX)"
mkdir -p "$R/www"
"$EXE" --root "$R" init >/dev/null
"$EXE" --root "$R" daemon >/dev/null 2>&1 & DPID=$!
cleanup() {
  kill -9 "$DPID" 2>/dev/null || true
  if [ "${JWPID:-0}" != "0" ] && [ -n "${JWPID:-}" ]; then kill -9 "$JWPID" 2>/dev/null || true; fi
  sleep 0.2
  rm -rf "$R"
}
trap cleanup EXIT
sleep 0.8
# ---- RS256 + JWKS fetch ----
cd "$R"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out priv.pem 2>/dev/null
MODHEX=$(openssl rsa -in priv.pem -noout -modulus 2>/dev/null | sed 's/^Modulus=//')
python3 - "$R/www/jwks.json" "$MODHEX" <<'PY'
import base64, json, sys
n = base64.urlsafe_b64encode(bytes.fromhex(sys.argv[2])).decode().rstrip('=')
open(sys.argv[1], 'w').write(json.dumps({"keys":[{"kty":"RSA","alg":"RS256","kid":"k1","use":"sig","n":n,"e":"AQAB"}]}))
PY
python3 - "$R/www" <<'PY' > "$R/jwks.port" 2>/dev/null &
import http.server, socketserver, os, sys
os.chdir(sys.argv[1])
class Q(socketserver.TCPServer):
    allow_reuse_address = True
with Q(("127.0.0.1", 0), http.server.SimpleHTTPRequestHandler) as s:
    print(s.server_address[1], flush=True)
    s.serve_forever()
PY
JWPID=$!
for i in $(seq 1 50); do [ -s "$R/jwks.port" ] && break; sleep 0.05; done
JWPORT=$(cat "$R/jwks.port")
printf '{"iss":"hemera-rs","aud":"hemera-api","jwks_uri":"http://127.0.0.1:%s/jwks.json"}' "$JWPORT" > "$R/auth.oidc.json"
for i in $(seq 1 60); do [ -f "$R/auth.jwks.json" ] && break; sleep 0.1; done
if [ -f "$R/auth.jwks.json" ]; then ok "JWKS fetched from jwks_uri into auth.jwks.json"; else bad "JWKS not fetched"; fi
b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
make_rs() {
  local H P S
  H=$(printf '{"alg":"RS256","typ":"JWT","kid":"%s"}' "$3" | b64url)
  P=$(printf '{"iss":"hemera-rs","aud":"%s","exp":%d,"sub":"rs-user"}' "$1" "$(( $(date +%s) + $2 ))" | b64url)
  S="$H.$P"
  printf '%s' "$S" > msg.bin
  openssl dgst -sha256 -sign priv.pem -out sig.bin msg.bin 2>/dev/null
  printf '%s.%s' "$S" "$(base64 -w0 sig.bin | tr '+/' '-_' | tr -d '=')"
}
GOOD=$(make_rs hemera-api 3600 k1)
BAD=$(make_rs wrong-aud 3600 k1)
BADKID=$(make_rs hemera-api 3600 nope)
TAMPER="${GOOD%?}A"
cd "$REPO"
check_ping() { # name expected_token expect_ok
  local out
  out=$(HEMERA_AUTH_TOKEN="$2" "$EXE" --root "$R" ping 2>&1 || true)
  if [ "$3" = "1" ]; then
    case "$out" in pong) ok "$1" ;; *) bad "$1 ($out)" ;; esac
  else
    case "$out" in *E_AUTH*) ok "$1" ;; *) bad "$1 (accepted: $out)" ;; esac
  fi
}
check_ping "RS256 valid JWT accepted" "$GOOD" 1
check_ping "RS256 wrong audience rejected" "$BAD" 0
check_ping "RS256 unknown kid rejected" "$BADKID" 0
check_ping "RS256 tampered signature rejected" "$TAMPER" 0
mkdir -p "$R" >/dev/null
OUT=$(HEMERA_AUTH_TOKEN="$GOOD" "$EXE" --root "$R" actor create rs1 --adapter builtin:counter 2>&1 || true)
case "$OUT" in *"created actor rs1"*) ok "RS256 JWT authorizes mutating RPC" ;; *) bad "RS256 create failed: $OUT" ;; esac
kill $JWPID 2>/dev/null; JWPID=0
# ---- TLS front ----
rm -f "$R/auth.oidc.json" "$R/auth.jwks.json"
cd "$R"
openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 1 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null
printf '{"bind":"127.0.0.1","port":0,"cert":"cert.pem","key":"key.pem"}' > "$R/tls.json"
for i in $(seq 1 60); do [ -s "$R/tls.addr" ] && break; sleep 0.1; done
PORT=$(cat "$R/tls.addr" 2>/dev/null || echo 0)
if [ "$PORT" != "0" ] && [ -n "$PORT" ]; then ok "TLS listener bound (tls.addr=$PORT)"; else bad "TLS listener missing"; fi
python3 - "$PORT" "$R/cert.pem" <<'PY' && ok "TLS ping over verified certificate" || bad "TLS ping failed"
import socket, ssl, json, sys
port = int(sys.argv[1]); cert = sys.argv[2]
ctx = ssl.create_default_context(cafile=cert)
with socket.create_connection(("127.0.0.1", port), timeout=5) as raw:
    with ctx.wrap_socket(raw, server_hostname="localhost") as s:
        s.sendall((json.dumps({"id":1,"method":"ping","name":"","manifest":"","kind":"","payload":"","flag":"","token":"","auth":""})+"\n").encode())
        data = b""
        while not data.endswith(b"\n"):
            ch = s.recv(4096)
            if not ch: break
            data += ch
        resp = json.loads(data.decode().strip())
        assert resp["ok"] and resp["result"] == "pong", resp
PY
python3 - "$PORT" "$R/cert.pem" <<'PY' && ok "TLS chunked request + chunked response end-to-end" || bad "TLS chunked RPC failed"
import socket, ssl, json, sys, base64
port = int(sys.argv[1]); cert = sys.argv[2]
ctx = ssl.create_default_context(cafile=cert)
def call_raw(data):
    with socket.create_connection(("127.0.0.1", port), timeout=10) as raw:
        with ctx.wrap_socket(raw, server_hostname="localhost") as s:
            s.sendall(data)
            out = b""
            while True:
                ch = s.recv(65536)
                if not ch: break
                out += ch
    return out
create = json.dumps({"id":1,"method":"actor.create","name":"tlsnotes","manifest":json.dumps({"name":"tlsnotes","adapter":"builtin:notes"}),"kind":"","payload":"","flag":"","token":"","auth":""}) + "\n"
assert json.loads(call_raw(create.encode()).decode().strip())["ok"]
big = "A" * 300000
req = (json.dumps({"id":2,"method":"actor.send","name":"tlsnotes","manifest":"","kind":"add","payload":json.dumps({"text": big}),"flag":"","token":"","auth":""}) + "\n").encode()
chunks = [req[i:i+49152] for i in range(0, len(req), 49152)]
wire = (f"__HEMERA_CHUNKED__ {len(chunks)} {len(req)}\n").encode() + b"".join(base64.b64encode(c)+b"\n" for c in chunks)
resp = call_raw(wire)
assert json.loads(resp.decode().strip())["ok"], resp[:200]
run_resp = call_raw((json.dumps({"id":3,"method":"actor.run","name":"tlsnotes","manifest":"","kind":"","payload":"","flag":"json","token":"","auth":""}) + "\n").encode())
assert run_resp.startswith(b"__HEMERA_CHUNKED__ "), run_resp[:80]
PY
echo "TLS-OIDC SUMMARY: passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
