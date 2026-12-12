#!/bin/sh
# End-to-end smoke test for plico: real git repo, real docker compose, real
# sops+age encryption. Run it with `mise run smoke` (needs git, docker, and
# the mise-pinned sops/age in PATH).
#
# Covers:
#   - clone/fetch + deploy on git delta, hook context (F11), healthz, state
#   - repo-side .plico/ recipe: [sops] env (partial encryption, sops exec-env),
#     ordered pre/post hooks, [compose] profiles/up_args, and (Linux) [secrets]
#     files decrypted to tmpfs and bind-mounted via $PLICO_SECRETS_DIR — all
#     declared IN the repo, secrets never touching base_dir/logs/notifications
#   - backup gate (F12/F14): failing pre-deploy hook blocks the new revision
#   - drift detection, monorepo path-scoping
set -u

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PLICO="$REPO_ROOT/bin/plico"
# Portable across GNU and BSD mktemp (GNU requires XXXXXX in the template).
WS="$(mktemp -d "${TMPDIR:-/tmp}/plico-smoke.XXXXXX")"
# Everything below builds paths from $WS: refuse to run with an empty one,
# otherwise the script would operate on / and on the plico checkout itself.
[ -n "$WS" ] && [ -d "$WS" ] || { echo "mktemp failed"; exit 1; }
ORIGIN="$WS/origin.git"
WORK="$WS/work"
BASE="$WS/base"
MARKER="$WS/marker"
LOG="$WS/plico.log"
PORT=19444
SECRET="s3cret-from-sops-42"
TLS_SECRET="tls-key-material-99"
IS_LINUX=""; [ "$(uname -s)" = Linux ] && IS_LINUX=1
FAILURES=""

fail() { FAILURES="$FAILURES\n- $1"; echo "FAIL: $1"; }
ok() { echo "OK: $1"; }

cleanup() {
  [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null
  [ -n "${MONO_PID:-}" ] && kill "$MONO_PID" 2>/dev/null
  [ -n "${NTFY_PID:-}" ] && kill "$NTFY_PID" 2>/dev/null
  [ -n "${HB_PID:-}" ] && kill "$HB_PID" 2>/dev/null
  docker compose -p smoke down --timeout 2 >/dev/null 2>&1
  docker compose -p mono-a down --timeout 2 >/dev/null 2>&1
  docker compose -p mono-b down --timeout 2 >/dev/null 2>&1
  rm -rf "$WS"
}
trap cleanup EXIT

command -v sops >/dev/null || { echo "sops not in PATH (run via: mise run smoke)"; exit 1; }
command -v age-keygen >/dev/null || { echo "age-keygen not in PATH (run via: mise run smoke)"; exit 1; }
[ -x "$PLICO" ] || { echo "bin/plico missing (run: mise run build)"; exit 1; }

mkdir -p "$BASE"

# ── 1. age key + origin repo with sops-encrypted secrets ───────────────
age-keygen -o "$WS/age.key" 2>/dev/null
RECIPIENT=$(age-keygen -y "$WS/age.key")

git init -q --bare -b main "$ORIGIN"
git init -q -b main "$WORK"
cd "$WORK" || exit 1
git config user.email smoke@test && git config user.name smoke

# The whole deployment RECIPE lives in the repo under .plico/ (the server config
# only knows the stack + repo). On Linux we also exercise an encrypted FILE
# bind-mounted via ${PLICO_SECRETS_DIR} (tmpfs-only, so gated).
SECRET_VOLUME=""
if [ -n "$IS_LINUX" ]; then
  SECRET_VOLUME='    volumes:
      - ${PLICO_SECRETS_DIR}/tls.key:/etc/tls/tls.key:ro'
fi

cat > docker-compose.yml <<EOF
services:
  app:
    image: alpine:3.20
    command: ["sleep", "300"]
    environment:
      SECRET_MESSAGE: \${SECRET_MESSAGE}
      PUBLIC_MESSAGE: \${PUBLIC_MESSAGE}
${SECRET_VOLUME}
  extra:
    image: alpine:3.20
    command: ["sleep", "300"]
    profiles: ["extra"]
EOF

# Partial encryption, the diff-friendly workflow: .sops.yaml declares which
# keys must be encrypted (encrypted_regex); everything else stays readable
# in git diffs. mac_only_encrypted lets cleartext values be edited without
# going through `sops edit`. The .key rule fully encrypts the cert file.
cat > .sops.yaml <<EOF
creation_rules:
  - path_regex: secrets/.*\.enc\.env\$
    encrypted_regex: "(SECRET|PASSWORD|TOKEN|KEY)"
    mac_only_encrypted: true
    age: $RECIPIENT
  - path_regex: secrets/.*\.enc\.key\$
    age: $RECIPIENT
EOF

mkdir -p secrets .plico
printf 'PUBLIC_MESSAGE=hello-in-clear\nSECRET_MESSAGE=%s\n' "$SECRET" > secrets/app.enc.env
sops encrypt --in-place secrets/app.enc.env
grep -q "SECRET_MESSAGE=ENC\[" secrets/app.enc.env \
  && ok "secret key is encrypted in the committed file" \
  || fail "SECRET_MESSAGE not encrypted (encrypted_regex not applied?)"
grep -q "PUBLIC_MESSAGE=hello-in-clear" secrets/app.enc.env \
  && ok "non-secret key stays readable for git diff" \
  || fail "PUBLIC_MESSAGE should stay in clear (partial encryption)"

# .plico/ recipe: sops env + ordered pre/post hooks + compose options.
cat > .plico/plico.toml <<EOF
pre_deploy  = [".plico/pre-deploy.sh"]
post_deploy = [".plico/post.sh"]

[compose]
profiles = ["extra"]
up_args  = ["--wait"]

[sops]
files = ["secrets/app.enc.env"]
mode  = "exec-env"
EOF

# Linux only: an encrypted FILE decrypted to tmpfs and bind-mounted RO.
if [ -n "$IS_LINUX" ]; then
  printf -- '-----BEGIN KEY-----\n%s\n-----END KEY-----\n' "$TLS_SECRET" > secrets/tls.enc.key
  sops encrypt --in-place secrets/tls.enc.key
  printf '\n[secrets]\nfiles = ["secrets/tls.enc.key"]\n' >> .plico/plico.toml
fi

cat > .plico/pre-deploy.sh <<EOF
#!/bin/sh
echo "backup for \$DEPLOY_STACK: \$DEPLOY_OLD_SHA -> \$DEPLOY_NEW_SHA" >> "$MARKER"
# Env scoping: SOPS_AGE_KEY_FILE is a daemon secret and must NOT be visible
# to a repo-controlled hook; PLICO_SMOKE_PASS is opt-in via env_passthrough.
echo "age=[\${SOPS_AGE_KEY_FILE:-}] pass=[\${PLICO_SMOKE_PASS:-}]" >> "$MARKER"
exit 0
EOF
cat > .plico/post.sh <<EOF
#!/bin/sh
echo "post-hook ran for \$DEPLOY_STACK" >> "$MARKER"
exit 0
EOF
chmod +x .plico/pre-deploy.sh .plico/post.sh
git add -A && git commit -qm "v1"
git remote add origin "$ORIGIN"
git push -q origin main
SHA1=$(git rev-parse HEAD)

# ── 2. local ntfy capture: notifications are validated END TO END ──────
NTFY_LOG=$WS/ntfy-capture.log
NTFY_PORT=${PLICO_SMOKE_NTFY_PORT:-19555}
: >"$NTFY_LOG"
python3 -c '
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(n).decode(errors="replace")
        with open(sys.argv[1], "a") as f:
            f.write(self.headers.get("Title", "") + "|" + body.replace("\n", " ") + "\n")
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[2])), H).serve_forever()
' "$NTFY_LOG" "$NTFY_PORT" &
NTFY_PID=$!

# ── 2b. local heartbeat capture: the liveness push is validated too ────
HB_LOG=$WS/heartbeat-capture.log
HB_PORT=${PLICO_SMOKE_HB_PORT:-19556}
: >"$HB_LOG"
python3 -c '
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(sys.argv[1], "a") as f:
            f.write("beat\n")
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[2])), H).serve_forever()
' "$HB_LOG" "$HB_PORT" &
HB_PID=$!

# ── 3. plico config with sops and ntfy enabled on the stack ────────────
cat > "$WS/config.toml" <<EOF
base_dir = "$BASE"
poll_interval = "5s"
run_timeout = "5m"
drift_interval = "5s"

[health]
listen = "127.0.0.1:$PORT"

[api]
# Explicit: the Linux default lives in /run/plico, which only systemd creates.
socket = "$BASE/plico.sock"

[heartbeat]
url = "http://127.0.0.1:$HB_PORT/push"
interval = "5s"

[ntfy]
url = "http://127.0.0.1:$NTFY_PORT/plico"
events = ["all"]

[hooks]
# PLICO_SMOKE_PASS is opted in for the hook; SOPS_AGE_KEY_FILE is NOT.
env_passthrough = ["PLICO_SMOKE_PASS"]
# Global operator hooks: run on EVERY stack, in addition to the repo's hooks.
pre_deploy = ["$WS/global-pre.sh"]
post_deploy = ["$WS/global-post.sh"]

# sops, hooks, compose options, secret files: all declared in the repo's
# .plico/plico.toml — the server config only names the stack + repo.
[[stack]]
name = "smoke"
repo = "file://$ORIGIN"
verify_timeout = "60s"
EOF

# Global operator hooks (server-side absolute paths), append to the marker so we
# can assert they ran AND that the global pre runs before the repo pre.
cat > "$WS/global-pre.sh" <<EOF
#!/bin/sh
echo "global-pre for \$DEPLOY_STACK" >> "$MARKER"
EOF
cat > "$WS/global-post.sh" <<EOF
#!/bin/sh
echo "global-post for \$DEPLOY_STACK" >> "$MARKER"
EOF
chmod +x "$WS/global-pre.sh" "$WS/global-post.sh"

# ── 4. daemon: the age key reaches sops through plico's environment ────
SOPS_AGE_KEY_FILE="$WS/age.key" PLICO_SMOKE_PASS="passed-through" "$PLICO" serve --config "$WS/config.toml" > "$LOG" 2>&1 &
DAEMON_PID=$!

i=0
while [ $i -lt 90 ]; do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/healthz" 2>/dev/null || echo 000)
  if [ "$code" = "200" ] && grep -q '"last_status": *"success"' "$BASE/state.json" 2>/dev/null; then
    break
  fi
  i=$((i+1)); sleep 1
done
[ "$code" = "200" ] && ok "healthz returns 200" || fail "healthz never returned 200 (last: $code)"

grep -q "$SHA1" "$BASE/state.json" 2>/dev/null \
  && ok "state.json records SHA1" || fail "state.json missing SHA1"
grep -q "backup for smoke:  -> $SHA1" "$MARKER" 2>/dev/null \
  && ok "pre-deploy hook ran with deploy context" || fail "hook marker missing/wrong"
# Env scoping: the age key must be withheld, the passthrough var present.
grep -q "age=\[\] pass=\[passed-through\]" "$MARKER" 2>/dev/null \
  && ok "hook env scoped: age key withheld, passthrough var present" \
  || fail "hook env scoping wrong: $(grep '^age=' "$MARKER" 2>/dev/null)"
docker compose -p smoke ps --format '{{.Service}} {{.State}}' 2>/dev/null | grep -q "app running" \
  && ok "container app is running" || fail "container not running"
# Repo manifest applied: the profile-gated "extra" service only runs if plico
# read .plico.toml and passed --profile extra.
docker compose -p smoke ps --format '{{.Service}} {{.State}}' 2>/dev/null | grep -q "extra running" \
  && ok "repo .plico.toml applied (profile-gated service is up)" \
  || fail "profile-gated service not running — manifest not applied"
# Ordered manifest hooks: pre (backup marker, above) AND post both ran.
grep -q "post-hook ran for smoke" "$MARKER" 2>/dev/null \
  && ok "manifest post-deploy hook ran" || fail "post-deploy hook marker missing"
# Layered hooks: the global operator hooks ran IN ADDITION to the repo hooks,
# global pre BEFORE repo pre, global post AFTER repo post.
gp=$(grep -n "global-pre for smoke" "$MARKER" 2>/dev/null | head -1 | cut -d: -f1)
bl=$(grep -n "^backup for smoke" "$MARKER" 2>/dev/null | head -1 | cut -d: -f1)
{ [ -n "$gp" ] && [ -n "$bl" ] && [ "$gp" -lt "$bl" ]; } \
  && ok "global pre-hook ran before the repo pre-hook" \
  || fail "global pre-hook ordering wrong (global-pre=$gp backup=$bl)"
pp=$(grep -n "post-hook ran for smoke" "$MARKER" 2>/dev/null | head -1 | cut -d: -f1)
gpo=$(grep -n "global-post for smoke" "$MARKER" 2>/dev/null | head -1 | cut -d: -f1)
{ [ -n "$pp" ] && [ -n "$gpo" ] && [ "$pp" -lt "$gpo" ]; } \
  && ok "global post-hook ran after the repo post-hook" \
  || fail "global post-hook ordering wrong (repo-post=$pp global-post=$gpo)"

# ── 5. SOPS and notification assertions ────────────────────────────────
CID=$(docker compose -p smoke ps -q app)
CONTAINER_ENV=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$CID" 2>/dev/null)
echo "$CONTAINER_ENV" | grep -q "SECRET_MESSAGE=$SECRET" \
  && ok "decrypted secret injected into container env via sops exec-env" \
  || fail "SECRET_MESSAGE not present in container env"
echo "$CONTAINER_ENV" | grep -q "PUBLIC_MESSAGE=hello-in-clear" \
  && ok "clear value from the same file injected too" \
  || fail "PUBLIC_MESSAGE not present in container env"
# [secrets]: an encrypted FILE, decrypted to tmpfs and bind-mounted RO (Linux).
if [ -n "$IS_LINUX" ]; then
  docker exec "$CID" cat /etc/tls/tls.key 2>/dev/null | grep -q "$TLS_SECRET" \
    && ok "encrypted file decrypted + bind-mounted into the container" \
    || fail "secret file not decrypted/mounted in the container"
  if grep -R -q "$TLS_SECRET" "$BASE" 2>/dev/null; then
    fail "cleartext secret FILE found under base_dir"
  else
    ok "no cleartext secret file under base_dir"
  fi
fi
if grep -R -q "$SECRET" "$BASE" 2>/dev/null; then
  fail "cleartext secret found under base_dir"
else
  ok "no cleartext secret under base_dir"
fi
if grep -q "$SECRET" "$LOG" 2>/dev/null; then
  fail "cleartext secret leaked into plico log"
else
  ok "no cleartext secret in plico log"
fi
grep -q "smoke: deploy_success" "$NTFY_LOG" 2>/dev/null \
  && ok "deploy_success notification received end to end" \
  || fail "deploy_success never reached the ntfy capture"
if grep -q "$SECRET" "$NTFY_LOG" 2>/dev/null; then
  fail "cleartext secret leaked into a notification"
else
  ok "no cleartext secret in notifications"
fi
# Liveness heartbeat: the daemon is healthy with a 5s beat. Wait up to two
# intervals for the first outbound push (the deploy can finish faster than
# one beat when the image is cached).
i=0
while [ $i -lt 12 ] && [ ! -s "$HB_LOG" ]; do i=$((i+1)); sleep 1; done
[ -s "$HB_LOG" ] \
  && ok "liveness heartbeat pushed while healthy" \
  || fail "no heartbeat reached the capture"

# ── 5b. drift detection: kill a container, expect drift_detected, then ──
#        restart it and expect drift_resolved. Proves the periodic health
#        re-check end to end — and that plico does NOT auto-remediate (the
#        container stays down until WE restart it; no git delta = no redeploy).
docker kill "$CID" >/dev/null 2>&1
i=0
while [ $i -lt 20 ] && ! grep -q "smoke: drift_detected" "$NTFY_LOG" 2>/dev/null; do i=$((i+1)); sleep 1; done
grep -q "smoke: drift_detected" "$NTFY_LOG" 2>/dev/null \
  && ok "drift_detected notification after a container died" \
  || fail "drift never detected after docker kill"
# No remediation: the killed container must still be down (plico did not up it).
docker inspect --format '{{.State.Running}}' "$CID" 2>/dev/null | grep -q false \
  && ok "no auto-remediation: drifted container left down for the human" \
  || fail "container was resurrected — plico must not auto-remediate"
docker start "$CID" >/dev/null 2>&1
i=0
while [ $i -lt 20 ] && ! grep -q "smoke: drift_resolved" "$NTFY_LOG" 2>/dev/null; do i=$((i+1)); sleep 1; done
grep -q "smoke: drift_resolved" "$NTFY_LOG" 2>/dev/null \
  && ok "drift_resolved notification after the container recovered" \
  || fail "drift never resolved after docker start"

# ── 6. client CLI over the unix socket ─────────────────────────────────
"$PLICO" validate --config "$WS/config.toml" >/dev/null 2>&1 \
  && ok "validate accepts the config" || fail "validate failed"
"$PLICO" status --config "$WS/config.toml" 2>/dev/null | grep -q "smoke.*success" \
  && ok "status reports the stack over the socket" || fail "status did not report success"
"$PLICO" dry-run --stack smoke --config "$WS/config.toml" 2>/dev/null | grep -q "up to date" \
  && ok "dry-run reports up to date" || fail "dry-run wrong"
DN=$("$PLICO" deploy-now --stack smoke --force --config "$WS/config.toml" 2>&1)
echo "$DN" | grep -q "smoke: deployed" \
  && ok "deploy-now --force redeploys via the socket" || fail "deploy-now: $DN"
"$PLICO" deploy-now --stack smoke --skip-pre --config "$WS/config.toml" >/dev/null 2>&1 \
  && fail "--skip-pre without --force must be refused (F30)" \
  || ok "--skip-pre without --force refused (F30)"

# ── 7. gate test: failing pre-deploy hook must block the new revision ──
cd "$WORK" || exit 1
sed -i.bak 's/"300"/"301"/' docker-compose.yml && rm -f docker-compose.yml.bak
cat > .plico/pre-deploy.sh <<'EOF'
#!/bin/sh
echo "pg_dump: connection refused" >&2
exit 1
EOF
chmod +x .plico/pre-deploy.sh
git add -A && git commit -qm "v2 with broken backup" && git push -q origin main

i=0
while [ $i -lt 60 ]; do
  grep -q '"last_status": *"pre_hook_failed"' "$BASE/state.json" 2>/dev/null && break
  i=$((i+1)); sleep 1
done
grep -q '"last_status": *"pre_hook_failed"' "$BASE/state.json" \
  && ok "gate failure recorded in state" || fail "pre_hook_failed never recorded"
grep -q "\"last_deployed_sha\": *\"$SHA1\"" "$BASE/state.json" \
  && ok "SHA stays at v1 after gate failure (F12)" || fail "state SHA moved despite failed gate"
docker inspect --format '{{join .Args " "}}' "$CID" 2>/dev/null | grep -q "300" \
  && ok "running container still v1 (sleep 300)" || fail "container was redeployed despite failed gate"
grep -q "pre-deploy hook failed" "$LOG" \
  && ok "failure logged" || fail "no failure log entry"
grep -q "pg_dump: connection refused" "$LOG" \
  && ok "hook stderr captured in log (F14)" || fail "hook stderr not in log"
grep -q "smoke: pre_hook_failed" "$NTFY_LOG" 2>/dev/null \
  && grep "smoke: pre_hook_failed" "$NTFY_LOG" | grep -q "pg_dump: connection refused" \
  && ok "pre_hook_failed notification carries the hook stderr end to end" \
  || fail "pre_hook_failed notification missing or without hook stderr"

# ── 7b. decommission: stop for good, never redeployed, worktree kept ──
# Prompt first: a mismatched confirmation must stop nothing.
echo "not-the-name" | "$PLICO" decommission --stack smoke --config "$WS/config.toml" >/dev/null 2>&1 \
  && fail "decommission accepted a mismatched confirmation" \
  || ok "decommission refuses a mismatched confirmation"
[ -n "$(docker compose -p smoke ps -q 2>/dev/null)" ] \
  && ok "stack still running after the refused confirmation" \
  || fail "refused decommission stopped the stack"

"$PLICO" decommission --stack smoke --yes --config "$WS/config.toml" >/dev/null 2>&1 \
  && ok "decommission --yes succeeds" || fail "decommission --yes failed"
[ -z "$(docker compose -p smoke ps -q -a 2>/dev/null)" ] \
  && ok "decommission stopped every container of the stack" \
  || fail "containers of the decommissioned stack are still present"
[ -d "$BASE/smoke/.git" ] \
  && ok "decommission keeps the worktree" || fail "decommission removed the worktree"
grep -q '"decommissioned": *true' "$BASE/state.json" \
  && ok "tombstone recorded in state" || fail "no decommission tombstone in state"

# The stop is notified end to end, through the real ntfy channel.
i=0
while [ $i -lt 10 ]; do
  grep -q "smoke: stack_decommissioned" "$NTFY_LOG" 2>/dev/null && break
  i=$((i+1)); sleep 1
done
grep -q "smoke: stack_decommissioned" "$NTFY_LOG" 2>/dev/null \
  && ok "decommission notified over ntfy" || fail "no stack_decommissioned notification"

# A new revision upstream must not bring the stack back (two poll ticks, 5s each).
sed -i.bak 's/"301"/"302"/' docker-compose.yml && rm -f docker-compose.yml.bak
git add -A && git commit -qm "v3 after decommission" && git push -q origin main
sleep 12
[ -z "$(docker compose -p smoke ps -q -a 2>/dev/null)" ] \
  && ok "decommissioned stack is not redeployed by a new revision" \
  || fail "decommissioned stack was redeployed"

# ── 8. monorepo: two stacks in one repo, path-scoped change detection ──
# One repo, two subdirs (a/, b/), each a stack via `path`. Proves end to end
# (real git diff, real compose cwd) that a commit touching only a/ redeploys
# stack "a" alone and leaves "b" untouched — the guarantee that makes `path`
# usable in a monorepo.
MONO_ORIGIN="$WS/mono-origin.git"
MONO_WORK="$WS/mono-work"
MONO_BASE="$WS/mono-base"
MONO_MDIR="$WS/mono-markers"   # per-stack hook markers, one line per hook run
MONO_PORT=19446
mkdir -p "$MONO_BASE" "$MONO_MDIR"

git init -q --bare -b main "$MONO_ORIGIN"
git init -q -b main "$MONO_WORK"
cd "$MONO_WORK" || exit 1
git config user.email smoke@test && git config user.name smoke
for s in a b; do
  mkdir -p "$s/.plico"
  cat > "$s/docker-compose.yml" <<'EOF'
services:
  app:
    image: alpine:3.20
    command: ["sleep", "300"]
EOF
  # Default single hook under .plico/ (no manifest): keys its marker by
  # $DEPLOY_STACK and records its cwd, which must be the subdir (proves the
  # content root moved) — and proves a .plico/ with only hooks needs no manifest.
  cat > "$s/.plico/pre-deploy.sh" <<EOF
#!/bin/sh
echo "\$DEPLOY_STACK cwd=\$(pwd)" >> "$MONO_MDIR/\$DEPLOY_STACK"
exit 0
EOF
  chmod +x "$s/.plico/pre-deploy.sh"
done
git add -A && git commit -qm "mono v1"
git remote add origin "$MONO_ORIGIN"
git push -q origin main

cat > "$WS/mono.toml" <<EOF
base_dir = "$MONO_BASE"
poll_interval = "5s"
run_timeout = "5m"
[api]
# A short socket path: the unix-socket staging dir lives under dirname(socket)
# and the whole thing must fit macOS's ~104-char sun_path limit — the deep
# mktemp workspace + "mono-base/" would otherwise overflow it.
socket = "$WS/m.sock"
[health]
listen = "127.0.0.1:$MONO_PORT"
[[stack]]
name = "mono-a"
repo = "file://$MONO_ORIGIN"
path = "a"
verify_timeout = "60s"
[[stack]]
name = "mono-b"
repo = "file://$MONO_ORIGIN"
path = "b"
verify_timeout = "60s"
EOF

"$PLICO" serve --config "$WS/mono.toml" > "$WS/mono.log" 2>&1 &
MONO_PID=$!

i=0
while [ $i -lt 90 ]; do
  n=$(grep -c '"last_status": *"success"' "$MONO_BASE/state.json" 2>/dev/null || echo 0)
  [ "$n" -ge 2 ] && break
  i=$((i+1)); sleep 1
done
[ "${n:-0}" -ge 2 ] \
  && ok "both monorepo stacks deployed from one repo" \
  || fail "monorepo stacks did not both reach success (got ${n:-0}/2)"
# Each hook ran once, with its cwd at its own subdirectory.
grep -q "cwd=.*/a$" "$MONO_MDIR/mono-a" 2>/dev/null \
  && grep -q "cwd=.*/b$" "$MONO_MDIR/mono-b" 2>/dev/null \
  && ok "each stack's hook ran with cwd at its subdirectory" \
  || fail "hook cwd not rooted at the subdirectory"

A_BEFORE=$(wc -l < "$MONO_MDIR/mono-a" 2>/dev/null | tr -d ' ')
B_BEFORE=$(wc -l < "$MONO_MDIR/mono-b" 2>/dev/null | tr -d ' ')

# Commit touching ONLY a/. The repo HEAD moves for both stacks, but only "a"
# has a change under its subtree.
sed -i.bak 's/"300"/"301"/' a/docker-compose.yml && rm -f a/docker-compose.yml.bak
git add -A && git commit -qm "mono v2: change a only" && git push -q origin main

i=0
while [ $i -lt 60 ]; do
  A_NOW=$(wc -l < "$MONO_MDIR/mono-a" 2>/dev/null | tr -d ' ')
  [ "${A_NOW:-0}" -gt "${A_BEFORE:-0}" ] && break
  i=$((i+1)); sleep 1
done
# Give b at least two more poll ticks (5s each) to (wrongly) redeploy if the
# filter leaks.
sleep 12
A_NOW=$(wc -l < "$MONO_MDIR/mono-a" 2>/dev/null | tr -d ' ')
B_NOW=$(wc -l < "$MONO_MDIR/mono-b" 2>/dev/null | tr -d ' ')
[ "${A_NOW:-0}" -gt "${A_BEFORE:-0}" ] \
  && ok "commit under a/ redeployed stack a (hook re-ran)" \
  || fail "stack a did not redeploy on a change to its subtree"
[ "${B_NOW:-0}" -eq "${B_BEFORE:-0}" ] \
  && ok "commit under a/ did NOT redeploy stack b (path-scoped detection)" \
  || fail "stack b redeployed despite no change under its path (b: $B_BEFORE -> $B_NOW)"

# ── verdict ────────────────────────────────────────────────────────────
if [ -z "$FAILURES" ]; then
  echo PASS
  exit 0
fi
echo "FAIL"; printf '%b\n' "$FAILURES"
exit 1
