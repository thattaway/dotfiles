#!/usr/bin/env bash
# Set up 9Router and connect pyharness and OpenCode to it.
#
#   9router-setup.sh server   Run inside the 9Router LXC (as root): installs
#                             9Router and runs it as a systemd service.
#   9router-setup.sh client   Run on your computer: stores one API key per
#                             combo, tests them, and adds the combos to
#                             pyharness and OpenCode.
#
# Settings (environment variables, all optional):
#   NINEROUTER_URL     9Router address        (default http://172.16.10.145:20128)
#   NINEROUTER_PORT    port for `server`      (default 20128)
#   NINEROUTER_USER    service user, `server` (default thattaway if it exists, else root)
set -euo pipefail

NINEROUTER_URL="${NINEROUTER_URL:-http://172.16.10.145:20128}"
NINEROUTER_PORT="${NINEROUTER_PORT:-20128}"
KEY_DIR="$HOME/.config/9router/keys"     # one file per combo; the tools read these
KEYS_FILE="$HOME/.config/9router/keys.env"  # the same keys as shell variables

# combo name and the context window (tokens) pyharness compacts against;
# keep this in step with the combos created in the 9Router dashboard
COMBOS=(code think max fast free free-fast)
declare -A CONTEXT=(
  [code]=1000000 [think]=1000000 [max]=1000000
  [fast]=1000000 [free]=1000000 [free-fast]=262144
)

say() { printf '\033[1m%s\033[0m\n' "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
key_var() { local name="${1^^}"; echo "NINEROUTER_KEY_${name//-/_}"; }

server() {
  [ "$(id -u)" -eq 0 ] || die "run the server setup as root inside the LXC"
  local user="${NINEROUTER_USER:-}"
  if [ -z "$user" ]; then
    if id thattaway >/dev/null 2>&1; then user=thattaway; else user=root; fi
  fi
  id "$user" >/dev/null 2>&1 || die "user $user does not exist (create it with: adduser $user)"

  say "Installing Node.js and 9Router"
  apt-get update -qq
  apt-get install -y -qq nodejs npm curl >/dev/null
  local major
  major="$(node -p 'process.versions.node.split(".")[0]')"
  [ "$major" -ge 18 ] || die "9Router needs Node.js 18 or newer (found $(node -v))"
  npm install -g 9router >/dev/null
  local bin
  bin="$(command -v 9router)" || die "9router was installed but is not on PATH"

  say "Creating the 9router service (runs as $user on port $NINEROUTER_PORT)"
  cat > /etc/systemd/system/9router.service <<EOF
[Unit]
Description=9Router
After=network-online.target
Wants=network-online.target

[Service]
User=$user
ExecStart=$bin --port $NINEROUTER_PORT
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now 9router
  sleep 3
  systemctl is-active --quiet 9router || die "the service did not start: journalctl -u 9router -n 50"

  local ip
  ip="$(hostname -I | awk '{print $1}')"
  say "9Router is running on port $NINEROUTER_PORT"
  cat <<EOF

Next steps:
  1. From your computer, open an SSH tunnel so provider sign-ins (Claude,
     Antigravity, Codex) can complete:
       ssh -L $NINEROUTER_PORT:localhost:$NINEROUTER_PORT $user@$ip
     then open http://localhost:$NINEROUTER_PORT and connect your providers.
  2. Create the combos (${COMBOS[*]}) and one API key per combo,
     each restricted to its combo.
  3. On your computer, run:
       NINEROUTER_URL=http://$ip:$NINEROUTER_PORT $0 client
EOF
}

ask_keys() {
  umask 077
  mkdir -p "$KEY_DIR"
  chmod 700 "$(dirname "$KEY_DIR")" "$KEY_DIR"
  # shellcheck disable=SC1090
  [ -f "$KEYS_FILE" ] && . "$KEYS_FILE"
  say "Enter the API key for each combo (input is hidden; press Enter to keep the saved one)"
  local combo var value
  local tmp
  tmp="$(mktemp "$KEYS_FILE.XXXXXX")"
  chmod 600 "$tmp"
  echo "# 9Router API keys, one per combo. Written by 9router-setup.sh." > "$tmp"
  for combo in "${COMBOS[@]}"; do
    var="$(key_var "$combo")"
    read -r -s -p "  $combo: " value
    echo
    value="${value:-${!var:-}}"
    [ -n "$value" ] || die "no key for $combo"
    printf '%s' "$value" > "$KEY_DIR/$combo"
    chmod 600 "$KEY_DIR/$combo"
    printf "export %s='%s'\n" "$var" "$value" >> "$tmp"
    export "$var=$value"
  done
  mv "$tmp" "$KEYS_FILE"
  echo "  saved to $KEY_DIR/ (readable only by you)"
}

load_keys_from_shell() {
  local line="[ -f \"$KEYS_FILE\" ] && . \"$KEYS_FILE\""
  local rc
  for rc in "$HOME/.zshrc" "$HOME/.bashrc"; do
    [ -f "$rc" ] || continue
    grep -qF "$KEYS_FILE" "$rc" || printf '\n# 9Router API keys\n%s\n' "$line" >> "$rc"
  done
}

test_keys() {
  say "Testing each key against its combo"
  local combo code failed=0
  for combo in "${COMBOS[@]}"; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 60 \
      "$NINEROUTER_URL/v1/chat/completions" \
      -H "Authorization: Bearer $(cat "$KEY_DIR/$combo")" -H 'Content-Type: application/json' \
      -d "{\"model\":\"$combo\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":5}")" || code=000
    if [ "$code" = 200 ]; then
      echo "  $combo: ok"
    else
      echo "  $combo: failed (HTTP $code)"
      failed=1
    fi
  done
  [ "$failed" -eq 0 ] || echo "  Some keys failed: check the key, its restriction, and that the combo exists."
}

write_configs() {
  say "Adding the combos to pyharness and OpenCode"
  local combos_json="{"
  local combo
  for combo in "${COMBOS[@]}"; do
    combos_json+="\"$combo\": ${CONTEXT[$combo]},"
  done
  combos_json="${combos_json%,}}"
  COMBOS_JSON="$combos_json" NINEROUTER_URL="$NINEROUTER_URL" python3 - <<'EOF'
import json, os, pathlib, shutil

base = os.environ["NINEROUTER_URL"].rstrip("/") + "/v1"
combos = json.loads(os.environ["COMBOS_JSON"])
home = pathlib.Path.home()

def load(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        shutil.copy(path, path.with_name(path.name + ".bak"))
        return json.loads(path.read_text())
    return {}

ph_path = home / ".pyharness" / "models.json"
oc_path = home / ".config" / "opencode" / "opencode.json"
ph, oc = load(ph_path), load(oc_path)
oc.setdefault("$schema", "https://opencode.ai/" + "config.json")
ph_providers = ph.setdefault("providers", {})
oc_providers = oc.setdefault("provider", {})

# both tools read the key from its file, so they work however they are
# started (a launcher has no shell variables)
for combo, ctx in combos.items():
    key_file = "~/.config/9router/keys/" + combo
    ph_providers["9router-" + combo] = {
        "baseUrl": base, "apiKey": "!cat " + key_file, "api": "openai-completions",
        "models": [{"id": combo, "name": "9router " + combo, "contextWindow": ctx}],
    }
    oc_providers["9router-" + combo] = {
        "npm": "@ai-sdk/openai-compatible", "name": "9Router " + combo,
        "options": {"baseURL": base, "apiKey": "{file:" + key_file + "}"},
        "models": {combo: {"name": combo, "limit": {"context": ctx, "output": 64000}}},
    }

ph_path.write_text(json.dumps(ph, indent=2) + "\n")
oc_path.write_text(json.dumps(oc, indent=2) + "\n")
print(f"  updated {ph_path} (backup: {ph_path.name}.bak)")
print(f"  updated {oc_path} (backup: {oc_path.name}.bak)")

# OpenCode ignores auth.json keys for these custom providers; drop any an
# earlier version stored there and keep everything else
data_home = pathlib.Path(os.environ.get("XDG_DATA_HOME") or home / ".local" / "share")
auth_path = data_home / "opencode" / "auth.json"
if auth_path.exists():
    auth = json.loads(auth_path.read_text() or "{}")
    stale = [k for k in auth if k.startswith("9router-")]
    if stale:
        for k in stale:
            del auth[k]
        auth_path.write_text(json.dumps(auth, indent=2) + "\n")
        os.chmod(auth_path, 0o600)
        print(f"  removed {len(stale)} old 9router entries from {auth_path}")
EOF
}

client() {
  command -v python3 >/dev/null || die "python3 is required"
  command -v curl >/dev/null || die "curl is required"
  curl -s -o /dev/null --max-time 10 "$NINEROUTER_URL" || die "cannot reach 9Router at $NINEROUTER_URL"
  ask_keys
  load_keys_from_shell
  test_keys
  write_configs
  say "Done"
  cat <<EOF

Restart the tools so they pick up the models:
  pyharness:  pkill -x pyharness; then start pyharness and choose a combo with /model
  OpenCode:   quit and start it again; choose "9Router code" (etc.) with /models
The keys are also shell variables (NINEROUTER_KEY_*) in new terminals.
EOF
}

case "${1:-}" in
  server) server ;;
  client) client ;;
  *) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 1 ;;
esac
