#!/usr/bin/env bash
cd /mnt/c/Users/pator/Desktop/HEMERA/hemera
R=/tmp/htest_rbac
rm -rf "$R"; mkdir -p "$R/tenants"
printf 'adm:admin:*\nacme:writer:acme\nacro:reader:acme\nbeta:writer:beta\n' > "$R/auth.tokens"
echo 2 > "$R/tenants/acme.quota"
./hemera --root "$R" init >/dev/null
./hemera --root "$R" daemon >/tmp/rbac_daemon.log 2>&1 & DPID=$!
sleep 0.8
ping() { HEMERA_AUTH_TOKEN="$1" ./hemera --root "$R" ping 2>&1; }
echo "no token: $(HEMERA_AUTH_TOKEN= ./hemera --root "$R" ping 2>&1)"
echo "admin ping: $(HEMERA_AUTH_TOKEN=adm ./hemera --root "$R" ping 2>&1)"
echo "admin create acme.a1: $(HEMERA_AUTH_TOKEN=adm ./hemera --root "$R" actor create acme.a1 --adapter builtin:counter 2>&1)"
echo "admin create acme.a2: $(HEMERA_AUTH_TOKEN=adm ./hemera --root "$R" actor create acme.a2 --adapter builtin:counter 2>&1)"
echo "admin create acme.a3 (quota expect E_QUOTA): $(HEMERA_AUTH_TOKEN=adm ./hemera --root "$R" actor create acme.a3 --adapter builtin:counter 2>&1)"
echo "beta create beta.b1: $(HEMERA_AUTH_TOKEN=beta ./hemera --root "$R" actor create beta.b1 --adapter builtin:counter 2>&1)"
echo "beta cross-tenant create (expect E_FORBIDDEN): $(HEMERA_AUTH_TOKEN=beta ./hemera --root "$R" actor create acme.x --adapter builtin:counter 2>&1)"
echo "acme cross-tenant inspect beta.b1 (expect E_FORBIDDEN): $(HEMERA_AUTH_TOKEN=acme ./hemera --root "$R" actor inspect beta.b1 2>&1)"
echo "acme inspect acme.a1: $(HEMERA_AUTH_TOKEN=acme ./hemera --root "$R" actor inspect acme.a1 2>&1 | head -n 1)"
HEMERA_AUTH_TOKEN=acme ./hemera --root "$R" actor send acme.a1 --kind inc --payload '{"by":1}' >/dev/null
echo "acme run: $(HEMERA_AUTH_TOKEN=acme ./hemera --root "$R" actor run acme.a1 --json 2>&1)"
echo "reader list count: $(HEMERA_AUTH_TOKEN=acro ./hemera --root "$R" actor list --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d), sorted(x['name'] for x in d))")"
echo "reader send (expect E_FORBIDDEN): $(HEMERA_AUTH_TOKEN=acro ./hemera --root "$R" actor send acme.a1 --kind inc --payload '{}' 2>&1)"
echo "reader inspect acme.a1 ok: $(HEMERA_AUTH_TOKEN=acro ./hemera --root "$R" actor inspect acme.a1 2>&1 | head -n 1)"
echo "reader verify ok: $(HEMERA_AUTH_TOKEN=acro ./hemera --root "$R" verify --json 2>&1)"
kill $DPID 2>/dev/null; sleep 0.3
rm -rf "$R"
