#!/usr/bin/env bash
# Stores YOUR passwords in AWS Secrets Manager (the secret CONTAINERS were created by Terraform).
# External Secrets Operator then copies them into Kubernetes. Nothing goes into Git or Terraform state.
#
#   ./scripts/set-secrets.sh              # asks for each value (typing is hidden)
#   ./scripts/set-secrets.sh --generate   # random values instead of asking
#   ./scripts/set-secrets.sh --force      # overwrite secrets that already have a value
#
# Non-interactive: export POSTGRES_APP_USER, POSTGRES_APP_PASSWORD, POSTGRES_DB_NAME, GRAFANA_ADMIN_PASSWORD.
#
# WARNING: Postgres reads its password only when its data volume is first created. Changing the
# secret later does NOT change the password inside an existing database, and the backend stops
# connecting. Choose once, before the first deploy (or delete the postgres PVC if you must change it).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
. scripts/lib.sh

FORCE=0 GENERATE=0
for a in "$@"; do
  case "$a" in
    --force)    FORCE=1 ;;
    --generate) GENERATE=1 ;;
    -h|--help)  sed -n '2,13p' "$0"; exit 0 ;;
    *) die "unknown option: $a" ;;
  esac
done

REGION="$(get_region)"
POSTGRES_SECRET="${POSTGRES_SECRET:-devboard/postgres}"
GRAFANA_SECRET="${GRAFANA_SECRET:-devboard/grafana}"

for bin in aws jq; do command -v "$bin" >/dev/null || die "missing: $bin"; done
[ "$GENERATE" -eq 0 ] || command -v openssl >/dev/null || die "missing: openssl"

has_value() { aws secretsmanager get-secret-value --secret-id "$1" --region "$REGION" >/dev/null 2>&1; }
put()       { aws secretsmanager put-secret-value --secret-id "$1" --region "$REGION" --secret-string "$2" >/dev/null; }

# ask <VARNAME> <prompt>: use the env var if set, otherwise prompt twice (hidden) until both match
ask() {
  local var="$1" label="$2" a b
  if [ -n "${!var:-}" ]; then return 0; fi
  [ -t 0 ] || die "$var is not set and there is no terminal to ask on"
  while :; do
    read -r -s -p "  $label: " a; echo
    read -r -s -p "  $label (again): " b; echo
    [ -n "$a" ] || { warn "empty is not allowed"; continue; }
    [ "$a" = "$b" ] && break
    warn "the two entries differ, try again"
  done
  printf -v "$var" '%s' "$a"
}

say "Postgres credentials ($POSTGRES_SECRET)"
if has_value "$POSTGRES_SECRET" && [ "$FORCE" -eq 0 ]; then
  ok "already set, left alone (use --force to overwrite; read the warning at the top first)"
else
  if [ "$GENERATE" -eq 1 ]; then
    # hex only: the password ends up inside a postgres:// URL
    POSTGRES_APP_PASSWORD="$(openssl rand -hex 24)"
    POSTGRES_APP_USER="${POSTGRES_APP_USER:-devboard}"
    POSTGRES_DB_NAME="${POSTGRES_DB_NAME:-devboard}"
  else
    if [ -z "${POSTGRES_APP_USER:-}" ] && [ -t 0 ]; then
      read -r -p "  Postgres username [devboard]: " POSTGRES_APP_USER
    fi
    POSTGRES_APP_USER="${POSTGRES_APP_USER:-devboard}"
    if [ -z "${POSTGRES_DB_NAME:-}" ] && [ -t 0 ]; then
      read -r -p "  Postgres database name [devboard]: " POSTGRES_DB_NAME
    fi
    POSTGRES_DB_NAME="${POSTGRES_DB_NAME:-devboard}"
    ask POSTGRES_APP_PASSWORD "Postgres password for '$POSTGRES_APP_USER'"
  fi
  put "$POSTGRES_SECRET" "$(jq -nc --arg u "$POSTGRES_APP_USER" --arg p "$POSTGRES_APP_PASSWORD" --arg d "$POSTGRES_DB_NAME" \
      '{username:$u, password:$p, dbname:$d}')"
  ok "stored"
fi

say "Grafana admin login ($GRAFANA_SECRET)"
if has_value "$GRAFANA_SECRET" && [ "$FORCE" -eq 0 ]; then
  ok "already set, left alone"
else
  if [ "$GENERATE" -eq 1 ]; then GRAFANA_ADMIN_PASSWORD="$(openssl rand -hex 16)"; else ask GRAFANA_ADMIN_PASSWORD "Grafana admin password"; fi
  put "$GRAFANA_SECRET" "$(jq -nc --arg p "$GRAFANA_ADMIN_PASSWORD" '{username:"admin", password:$p}')"
  ok "stored (login user: admin)"
fi

echo
echo "Check (prints key names only):"
echo "    aws secretsmanager get-secret-value --secret-id $POSTGRES_SECRET --region $REGION --query SecretString --output text | jq 'keys'"
