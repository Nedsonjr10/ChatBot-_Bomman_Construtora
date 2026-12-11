#!/usr/bin/env bash
# Funções compartilhadas por atualizar.sh e voltar.sh.  (Não execute direto.)
# Quem faz `source` deste arquivo precisa definir ROOT (raiz do projeto)
# e ASSUME_YES (0 ou 1) antes.

BACKUP_ROOT="$ROOT/backups"
PM2_BACKEND="${PM2_BACKEND:-bomman-backend}"
PM2_GATEWAY="${PM2_GATEWAY:-bomman-gateway}"
BOT_BACKEND_URL="${BOT_BACKEND_URL:-http://127.0.0.1:8000}"
BOT_GATEWAY_URL="${BOT_GATEWAY_URL:-http://127.0.0.1:3000}"

# Bancos SQLite que NUNCA podem se perder (estado das conversas e login do WhatsApp)
DB_FILES=("data/sessions.db" "whatsapp-gateway/whatsapp_auth.db")

# ID do cliente no gateway: variável de ambiente > .env > "bomman"
if [ -z "${CLIENT_ID:-}" ] && [ -f "$ROOT/.env" ]; then
  CLIENT_ID=$(grep -E '^CLIENT_ID=' "$ROOT/.env" | tail -1 | cut -d= -f2- | tr -d '\r"'"'"' ' || true)
fi
CLIENT_ID="${CLIENT_ID:-bomman}"

PY="$ROOT/.venv/bin/python3"
[ -x "$PY" ] || PY="$(command -v python3 || true)"

say()  { printf '\n\033[1m▶ %s\033[0m\n' "$*"; }
ok()   { printf '  ✅ %s\n' "$*"; }
warn() { printf '  ⚠️  %s\n' "$*"; }
die()  { printf '  ❌ %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "Programa '$1' não encontrado neste servidor."; }

ask() {  # ask "pergunta" -> sucesso se respondeu s/sim
  [ "${ASSUME_YES:-0}" = 1 ] && return 0
  local a=""
  read -r -p "  $1 [s/N] " a || return 1
  [[ "$a" =~ ^[sSyY]$ ]]
}

check_pm2_processes() {
  local p
  for p in "$PM2_BACKEND" "$PM2_GATEWAY"; do
    pm2 describe "$p" >/dev/null 2>&1 \
      || die "O PM2 não tem um processo chamado '$p'. Rode 'pm2 status' e, se o nome for outro, use: PM2_BACKEND=nome PM2_GATEWAY=nome $0"
  done
}

# Backup consistente dos bancos (usa a API de backup do SQLite, que é segura
# mesmo com o bot rodando e com arquivos -wal; copiar o .db "no braço" não é).
# Resultado: pasta do backup em $BACKUP_DIR
backup_databases() {
  local label="${1:-}" f src dst
  BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)${label:+-$label}"
  mkdir -p "$BACKUP_DIR"
  for f in "${DB_FILES[@]}"; do
    src="$ROOT/$f"; dst="$BACKUP_DIR/$(basename "$f")"
    if [ -f "$src" ]; then
      "$PY" - "$src" "$dst" <<'PYEOF' || die "Falha no backup de $f. Nada foi alterado."
import sqlite3, sys
src = sqlite3.connect(sys.argv[1])
dst = sqlite3.connect(sys.argv[2])
with dst:
    src.backup(dst)
ok = dst.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
src.close(); dst.close()
sys.exit(0 if ok else 1)
PYEOF
      ok "backup de $f"
    else
      warn "$f não existe neste servidor (pulando)"
    fi
  done
  # mantém só os 10 backups mais recentes
  ls -1dt "$BACKUP_ROOT"/*/ 2>/dev/null | tail -n +11 | xargs -r rm -rf || true
}

# Arquivos "vivos" do servidor que hoje estão (indevidamente) versionados no git.
# Quando uma versão nova deixa de versioná-los, o git recusaria a atualização
# (o arquivo do servidor está modificado) ou apagaria o arquivo. Tratamos os dois casos.
LIVE_PATHS=(
  "data/sessions.db" "data/sessions.json"
  "whatsapp-gateway/whatsapp_auth.db" "whatsapp-gateway/whatsapp_auth.db-wal" "whatsapp-gateway/whatsapp_auth.db-shm"
  "whatsapp-gateway/auth_info"
)

# Aplica a atualização (merge sem conflito). Se a versão nova TIRA arquivos vivos do git,
# o git recusaria (arquivo modificado) ou apagaria o banco do servidor. Nesse caso: para o
# bot, tira os arquivos do caminho, faz o merge e DEVOLVE os arquivos (mesmo se o merge falhar).
merge_update() {
  local ref="$1" p rc=0 swap="$BACKUP_ROOT/_troca" moved=()
  for p in "${LIVE_PATHS[@]}"; do
    if [ -n "$(git ls-files -- "$p")" ] && [ -z "$(git ls-tree -r --name-only "$ref" -- "$p")" ] && [ -e "$ROOT/$p" ]; then
      moved+=("$p")
    fi
  done

  if [ "${#moved[@]}" -eq 0 ]; then
    git merge --ff-only "$ref" >/dev/null
    return
  fi

  warn "A versão nova tira arquivos de dados do git (${moved[*]})."
  warn "Parando o bot por alguns segundos para fazer a troca com segurança."
  pm2 stop "$PM2_BACKEND" "$PM2_GATEWAY" >/dev/null
  rm -rf "$swap"; mkdir -p "$swap"
  for p in "${moved[@]}"; do
    mkdir -p "$swap/$(dirname "$p")"
    mv "$ROOT/$p" "$swap/$p"
  done
  git merge --ff-only "$ref" >/dev/null || rc=$?
  for p in "${moved[@]}"; do          # devolve os arquivos, aconteça o que acontecer
    mkdir -p "$ROOT/$(dirname "$p")"
    mv "$swap/$p" "$ROOT/$p"
  done
  rm -rf "$swap"
  [ "$rc" -eq 0 ] || pm2 start "$PM2_BACKEND" "$PM2_GATEWAY" >/dev/null
  return "$rc"
}

# Verdadeiro se voltar para $1 sobrescreveria um arquivo vivo (que a versão atual não versiona)
would_clobber_live_files() {
  local target="$1" p
  for p in "${LIVE_PATHS[@]}"; do
    if [ -n "$(git ls-tree -r --name-only "$target" -- "$p")" ] && [ -z "$(git ls-files -- "$p")" ] && [ -e "$ROOT/$p" ]; then
      echo "$p"; return 0
    fi
  done
  return 1
}

# Se algum banco sumiu (ex.: o git removeu), traz de volta do backup
restore_missing_databases() {
  local dir="$1" f
  for f in "${DB_FILES[@]}"; do
    if [ ! -f "$ROOT/$f" ] && [ -f "$dir/$(basename "$f")" ]; then
      cp "$dir/$(basename "$f")" "$ROOT/$f"
      warn "$f tinha sumido — restaurado do backup"
    fi
  done
}

# Reinstala dependências só se os arquivos de dependência mudaram entre dois commits
sync_deps() {
  local from="$1" to="$2" changed
  changed=$(git diff --name-only "$from" "$to" 2>/dev/null || true)
  if grep -qx 'requirements.txt' <<<"$changed"; then
    say "Instalando dependências Python (requirements.txt mudou)"
    "$ROOT/.venv/bin/pip" install -q -r "$ROOT/requirements.txt" || die "Falha ao instalar dependências Python."
  fi
  if grep -q '^whatsapp-gateway/package' <<<"$changed"; then
    say "Instalando dependências Node (package.json mudou)"
    (cd "$ROOT/whatsapp-gateway" && npm install --no-audit --no-fund --loglevel=error) || die "Falha ao instalar dependências Node."
  fi
}

wait_for() {  # wait_for URL [tentativas de 1s]
  local url="$1" tries="${2:-30}" i
  for ((i = 0; i < tries; i++)); do
    curl -fsS --max-time 3 "$url" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

restart_services() {
  pm2 restart "$PM2_BACKEND" "$PM2_GATEWAY" --update-env >/dev/null
}

# O gateway NÃO reabre o WhatsApp sozinho ao reiniciar: é preciso chamar /session/connect.
connect_whatsapp() {
  local i st
  curl -fsS --max-time 10 -X POST "$BOT_GATEWAY_URL/session/connect/$CLIENT_ID" >/dev/null 2>&1 || return 1
  for ((i = 0; i < 60; i++)); do
    st=$(curl -fsS --max-time 3 "$BOT_GATEWAY_URL/session/status/$CLIENT_ID" 2>/dev/null || true)
    case "$st" in
      *'"status":"open"'*) return 0 ;;
      *'"qr":true'*) return 2 ;;   # pediu QR Code: login do WhatsApp foi perdido
    esac
    sleep 1
  done
  return 1
}

report_whatsapp() {
  local rc=0
  connect_whatsapp || rc=$?
  case "$rc" in
    0) ok "WhatsApp conectado (cliente '$CLIENT_ID')" ;;
    2) warn "O WhatsApp está pedindo QR Code: o login foi perdido. Isso NÃO é causado pela atualização de código — chame um desenvolvedor (guia: README, seção 'Connect WhatsApp')." ;;
    *) warn "O WhatsApp não confirmou conexão em 60s. Confira: pm2 logs $PM2_GATEWAY   e   curl $BOT_GATEWAY_URL/session/status/$CLIENT_ID" ;;
  esac
  return "$rc"
}
