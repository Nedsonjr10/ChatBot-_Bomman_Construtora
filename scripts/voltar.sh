#!/usr/bin/env bash
# Desfaz a ÚLTIMA atualização feita com atualizar.sh (volta o código à versão anterior).
#
# Uso (dentro da pasta do projeto no servidor):
#   ./scripts/voltar.sh               volta só o CÓDIGO (conversas e login do WhatsApp ficam como estão)
#   ./scripts/voltar.sh --com-dados   volta o código E os bancos para o backup anterior à atualização
#                                     (conversas feitas depois da atualização serão PERDIDAS)
#   ./scripts/voltar.sh -y            sem perguntas
#
# Atenção: depois de voltar, rodar atualizar.sh de novo reaplica a versão que foi desfeita.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
ASSUME_YES=0
WITH_DATA=0
while [ $# -gt 0 ]; do
  case "$1" in
    -y|--sim)    ASSUME_YES=1 ;;
    --com-dados) WITH_DATA=1 ;;
    -h|--help)   sed -n '2,10p' "$0"; exit 0 ;;
    *)           echo "Opção desconhecida: $1 (use --help)"; exit 2 ;;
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

  [ -f "$BACKUP_ROOT/commit_anterior" ] || die "Não há registro de uma atualização anterior (backups/commit_anterior). Nada a desfazer."
  PREV=$(cat "$BACKUP_ROOT/commit_anterior")
  CUR=$(git rev-parse HEAD)
  git cat-file -e "$PREV^{commit}" 2>/dev/null || die "A versão anterior ($PREV) não existe mais neste clone. Chame um desenvolvedor."
  [ "$PREV" != "$CUR" ] || { ok "O servidor já está na versão anterior (${PREV:0:7}). Nada a fazer."; exit 0; }

  if clobber=$(would_clobber_live_files "$PREV"); then
    die "Voltar para ${PREV:0:7} sobrescreveria o arquivo vivo '$clobber' com uma cópia antiga que ainda estava no git. Não vou fazer isso sozinho (nada foi alterado). Chame um desenvolvedor."
  fi

  echo "  Vai voltar de ${CUR:0:7} para ${PREV:0:7}:"
  git log --format='     • desfaz: %s' "$PREV..$CUR"
  if [ "$WITH_DATA" = 1 ]; then
    PRE_BACKUP=$(cat "$BACKUP_ROOT/backup_pre_atualizacao" 2>/dev/null || true)
    [ -d "$PRE_BACKUP" ] || die "Backup anterior à atualização não encontrado. Use sem --com-dados."
    warn "Os bancos voltarão para o backup de ${PRE_BACKUP#"$ROOT"/}: conversas feitas desde então serão perdidas."
  fi
  ask "Confirmar?" || { echo "  Cancelado. Nada foi alterado."; exit 0; }

  check_pm2_processes

  say "1/4  Backup de segurança do estado atual"
  backup_databases "antes-de-voltar"
  ok "guardado em ${BACKUP_DIR#"$ROOT"/}"

  say "2/4  Voltando o código"
  git reset --keep "$PREV" >/dev/null || die "O git recusou. Nada foi alterado. Chame um desenvolvedor."
  sync_deps "$CUR" "$PREV"
  ok "código em ${PREV:0:7}"

  if [ "$WITH_DATA" = 1 ]; then
    say "3/4  Restaurando bancos de dados"
    pm2 stop "$PM2_BACKEND" "$PM2_GATEWAY" >/dev/null
    for f in "${DB_FILES[@]}"; do
      if [ -f "$PRE_BACKUP/$(basename "$f")" ]; then
        cp "$PRE_BACKUP/$(basename "$f")" "$ROOT/$f"
        rm -f "$ROOT/$f-wal" "$ROOT/$f-shm"   # resíduos do banco antigo
        ok "restaurado $f"
      fi
    done
  else
    say "3/4  Bancos de dados mantidos como estão"
  fi

  say "4/4  Reiniciando o bot"
  if [ "$WITH_DATA" = 1 ]; then
    pm2 start "$PM2_BACKEND" "$PM2_GATEWAY" >/dev/null   # estavam parados para restaurar os bancos
  else
    restart_services
  fi
  wait_for "$BOT_BACKEND_URL/health" 30 || die "O backend não subiu. Veja: pm2 logs $PM2_BACKEND"
  ok "backend respondendo"
  report_whatsapp || true

  echo
  ok "Voltou para a versão ${PREV:0:7}."
}

main "$@"
exit $?
