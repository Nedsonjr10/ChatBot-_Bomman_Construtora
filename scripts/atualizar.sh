#!/usr/bin/env bash
# Atualiza o bot NO SERVIDOR: backup -> baixa o código novo -> reinicia -> confere.
# Se o backend não subir depois da atualização, volta sozinho à versão anterior.
#
# Uso (dentro da pasta do projeto no servidor):
#   ./scripts/atualizar.sh              pergunta antes de aplicar
#   ./scripts/atualizar.sh -y           aplica sem perguntar
#   ./scripts/atualizar.sh --branch X   usa outra branch (ex.: para testar um PR)
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
BRANCH="main"
ASSUME_YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    -y|--sim)   ASSUME_YES=1 ;;
    --branch)   BRANCH="${2:?Informe o nome da branch}"; shift ;;
    -h|--help)  sed -n '2,9p' "$0"; exit 0 ;;
    *)          echo "Opção desconhecida: $1 (use --help)"; exit 2 ;;
  esac
  shift
done

# Todo o trabalho fica dentro de main(): o bash lê a função INTEIRA antes de executar,
# então é seguro que o próprio script seja substituído pelo git durante a atualização.
main() {
  # shellcheck source=scripts/_deploy_common.sh
  source "$ROOT/scripts/_deploy_common.sh"

  need git; need pm2; need curl
  [ -n "$PY" ] || die "python3 não encontrado."
  [ -d "$ROOT/.git" ] || die "Esta pasta não é um clone do git."

  say "1/6  Verificando novidades no GitHub"
  current=$(git rev-parse --abbrev-ref HEAD)
  [ "$current" = "$BRANCH" ] || die "O servidor está na branch '$current', mas o pedido foi '$BRANCH'."
  git fetch --quiet origin "$BRANCH" || die "Não consegui falar com o GitHub (rede ou permissão)."
  PREV=$(git rev-parse HEAD)
  NEW=$(git rev-parse "origin/$BRANCH")
  if [ "$PREV" = "$NEW" ]; then ok "Já está na versão mais recente. Nada a fazer."; exit 0; fi
  git merge-base --is-ancestor "$PREV" "$NEW" \
    || die "O servidor tem alterações que não estão no GitHub. Não vou sobrescrever — chame um desenvolvedor."

  # Arquivos de código modificados à mão no servidor (bancos vivos são esperados e ignorados aqui)
  dirty=$(git status --porcelain --untracked-files=no \
    | grep -vE ' (data/sessions\.(db|json)|whatsapp-gateway/whatsapp_auth\.db(-wal|-shm)?|whatsapp-gateway/auth_info/.*)$' || true)
  [ -z "$dirty" ] || die "Há arquivos de código alterados direto no servidor:
  $dirty
  Chame um desenvolvedor antes de atualizar."

  echo "  Mudanças que serão aplicadas:"
  git log --format='     • %s' "$PREV..$NEW"
  echo
  echo "  ⏱  O bot fica alguns segundos sem responder durante o reinício."
  ask "Aplicar a atualização agora?" || { echo "  Cancelado. Nada foi alterado."; exit 0; }

  say "2/6  Backup dos bancos de dados"
  check_pm2_processes
  backup_databases "pre-atualizacao"
  PRE_BACKUP="$BACKUP_DIR"
  echo "$PREV" > "$BACKUP_ROOT/commit_anterior"
  echo "$PRE_BACKUP" > "$BACKUP_ROOT/backup_pre_atualizacao"
  ok "versão atual guardada: ${PREV:0:7}   (backup em ${PRE_BACKUP#"$ROOT"/})"

  say "3/6  Baixando o código novo"
  merge_update "origin/$BRANCH" \
    || die "O git recusou a atualização. Nada foi alterado (seus dados estão intactos). Chame um desenvolvedor."
  restore_missing_databases "$PRE_BACKUP"
  ok "código atualizado: ${PREV:0:7} → ${NEW:0:7}"

  say "4/6  Dependências"
  sync_deps "$PREV" "$NEW"
  ok "ok"

  say "5/6  Reiniciando o bot"
  restart_services
  if ! wait_for "$BOT_BACKEND_URL/health" 30; then
    warn "O backend NÃO subiu com a versão nova. Voltando automaticamente à versão anterior..."
    if clobber=$(would_clobber_live_files "$PREV"); then
      die "Voltar sobrescreveria o arquivo vivo '$clobber', então NÃO voltei (seus dados estão intactos). Chame um desenvolvedor. Veja: pm2 logs $PM2_BACKEND"
    fi
    git reset --keep "$PREV" >/dev/null \
      || die "Não consegui voltar sozinho. Chame um desenvolvedor. Versão anterior: $PREV"
    sync_deps "$NEW" "$PREV"
    restart_services
    wait_for "$BOT_BACKEND_URL/health" 30 \
      || die "Mesmo na versão anterior o backend não sobe. Veja: pm2 logs $PM2_BACKEND"
    ok "Versão anterior restaurada e funcionando."
    report_whatsapp || true
    die "ATUALIZAÇÃO REVERTIDA. Mande a saída deste comando e 'pm2 logs $PM2_BACKEND --lines 50' a um desenvolvedor."
  fi
  ok "backend respondendo"

  say "6/6  Reconectando o WhatsApp"
  report_whatsapp || true

  echo
  ok "Atualização concluída: ${PREV:0:7} → ${NEW:0:7}"
  echo "  Para desfazer: ./scripts/voltar.sh"
}

main "$@"
exit $?
