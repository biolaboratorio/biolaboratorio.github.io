#!/usr/bin/env bash
# Executa as tarefas de backup e restauração do Biolaboratório (chamado por .github/workflows/backup-banco.yml).
#   tarefas.sh verificar <modo>   → escreve precisa=1 em $GITHUB_OUTPUT se houver trabalho
#   tarefas.sh executar  <modo>   → faz o trabalho
# modo: agendado (18h) | github (botão Run workflow) | fila (pedidos feitos na tela Cadastro › Backup)
set -euo pipefail
ACAO="${1:?}"; MODO="${2:?}"
: "${SUPABASE_DB_URL:?}" "${BACKUP_SENHA:?}"
export PGCONNECT_TIMEOUT=20 TZ=America/Sao_Paulo
RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-0}"
W="${RUNNER_TEMP:-/tmp}/backup"; mkdir -p "$W"; chmod 700 "$W"; umask 077
# tabelas que a restauração não mexe: o próprio controle de backup, a auditoria e as sessões
PRESERVAR="backup_tarefas eventos acessos presenca"

sql()  { psql "$SUPABASE_DB_URL" -X -q -At -v ON_ERROR_STOP=1 "$@"; }
# roda SQL com variáveis do psql (:'nome'), lido da entrada padrão
sqlv() { local q="$1"; shift; printf '%s\n' "$q" | psql "$SUPABASE_DB_URL" -X -q -At -v ON_ERROR_STOP=1 "$@"; }

TEM=$(sql -c "select to_regclass('public.backup_tarefas') is not null")

if [ "$ACAO" = verificar ]; then
  precisa=1
  if [ "$MODO" = fila ]; then
    precisa=0
    if [ "$TEM" = t ]; then
      # tarefa presa (rotina caiu no meio) vira erro depois de 2 horas
      sql -c "update public.backup_tarefas set status='erro', concluido_em=now(), mensagem='A rotina parou no meio (mais de 2 horas sem terminar).' where status='executando' and iniciado_em < now() - interval '2 hours'"
      [ "$(sql -c "select count(*) from public.backup_tarefas where status='solicitado'")" != 0 ] && precisa=1
    fi
  fi
  echo "precisa=$precisa" >> "${GITHUB_OUTPUT:-/dev/null}"; echo "precisa=$precisa"; exit 0
fi

# releases em rascunho não são achados pela busca por tag: procura na lista
release_json() { gh api "repos/$GITHUB_REPOSITORY/releases?per_page=100" --paginate --jq ".[] | select(.tag_name == \"$1\")"; }

# ---------- backup ----------
# fazer_backup <id da tarefa> <guardar por: "30 days" ou ""> <rótulo>
fazer_backup() {
  local id="$1" guarda="$2" rotulo="$3" d="$W/bk-$1" stamp nome tag
  rm -rf "$d"; mkdir -p "$d"; cd "$d"
  supabase db dump --db-url "$SUPABASE_DB_URL" -f roles.sql --role-only
  supabase db dump --db-url "$SUPABASE_DB_URL" -f schema.sql
  supabase db dump --db-url "$SUPABASE_DB_URL" -f data.sql --use-copy --data-only -x "storage.buckets_vectors" -x "storage.vector_indexes"
  local ex=(); for t in $PRESERVAR; do ex+=(-x "public.$t"); done
  supabase db dump --db-url "$SUPABASE_DB_URL" -f publico.sql --use-copy --data-only -s public "${ex[@]}"
  for f in roles.sql schema.sql data.sql publico.sql; do [ -s "$f" ] || { echo "O arquivo $f saiu vazio."; return 1; }; done
  grep -Eq 'CREATE TABLE (IF NOT EXISTS )?"public"\."itens"' schema.sql || { echo "A estrutura não tem a tabela de itens: confira o SUPABASE_DB_URL."; return 1; }
  stamp=$(date +%Y-%m-%d_%H%M); nome="backup-$id-$stamp.tar.gz.gpg"; tag="backup-$id-$stamp"
  tar -czf - roles.sql schema.sql data.sql publico.sql \
    | gpg --batch --yes --pinentry-mode loopback --passphrase-file <(printf '%s' "$BACKUP_SENHA") --symmetric --cipher-algo AES256 -o "$nome"
  rm -f roles.sql schema.sql data.sql publico.sql
  gpg --batch --pinentry-mode loopback --passphrase-file <(printf '%s' "$BACKUP_SENHA") -d "$nome" 2>/dev/null | tar -tzf - >/dev/null
  gh release create "$tag" "$nome" --repo "$GITHUB_REPOSITORY" --draft \
    --title "Backup nº $id · $(date '+%d/%m/%Y %H:%M') · $rotulo" \
    --notes "Backup criptografado (AES-256) com a senha BACKUP_SENHA. Contém roles.sql, schema.sql, data.sql (banco inteiro) e publico.sql (dados usados pela restauração da tela Backup)." >/dev/null
  if [ "$TEM" = t ] && [ "$id" != 0 ]; then
    sqlv "update public.backup_tarefas set status='concluido', concluido_em=now(), arquivo=:'nome', tamanho=:'tam'::bigint, release_tag=:'tag',
            guardado_ate = now() + nullif(:'guarda', '')::interval, mensagem='' where id = :'id'::bigint" \
      -v nome="$nome" -v tam="$(stat -c %s "$nome")" -v tag="$tag" -v guarda="$guarda" -v id="$id"
  fi
  rm -f "$nome"; cd "$W"
  echo "Backup nº $id concluído: $nome"
}

# ---------- restauração ----------
restaurar() {
  local id="$1" bid="$2" tag sid d="$W/rs-$1"
  tag=$(sqlv "select release_tag from public.backup_tarefas where id = :'b'::bigint and status='concluido' and not removido" -v b="$bid")
  [ -n "$tag" ] || { echo "O backup nº $bid não está disponível."; return 1; }
  # 1) backup de segurança do estado atual, sem prazo, para poder desfazer
  sid=$(sqlv "insert into public.backup_tarefas (tipo, origem, status, motivo, solicitado_por, iniciado_em, run_url)
              select 'backup', 'seguranca', 'executando', 'Antes da restauração nº ' || id, solicitado_por, now(), :'run' from public.backup_tarefas where id = :'id'::bigint returning id" -v id="$id" -v run="$RUN_URL")
  sqlv "update public.backup_tarefas set seguranca_id = :'s'::bigint where id = :'id'::bigint" -v s="$sid" -v id="$id"
  set +e; ( set -euo pipefail; fazer_backup "$sid" "" "segurança antes da restauração nº $id" ); local rc=$?; set -e
  if [ $rc != 0 ]; then sqlv "update public.backup_tarefas set status='erro', concluido_em=now(), mensagem='Falhou o backup de segurança.' where id=:'s'::bigint" -v s="$sid"; echo "Falhou o backup de segurança; nada foi restaurado."; return 1; fi
  # 2) baixa e abre o backup escolhido
  rm -rf "$d"; mkdir -p "$d"; cd "$d"
  local asset; asset=$(release_json "$tag" | jq -r '.assets[] | select(.name | endswith(".gpg")) | .id' | head -n1)
  [ -n "$asset" ] || { echo "Arquivo do backup nº $bid não encontrado em Releases."; return 1; }
  gh api -H 'Accept: application/octet-stream' "repos/$GITHUB_REPOSITORY/releases/assets/$asset" > "$d/backup.tar.gz.gpg"
  gpg --batch --pinentry-mode loopback --passphrase-file <(printf '%s' "$BACKUP_SENHA") -d ./*.gpg 2>/dev/null | tar -xzf - publico.sql \
    || { echo "Não foi possível abrir o backup (senha BACKUP_SENHA diferente ou arquivo antigo sem publico.sql)."; return 1; }
  sed -i -E '/^\\(restrict|unrestrict)( |$)/d' publico.sql
  # 3) troca os dados numa transação só: se der qualquer erro, nada muda
  local lista; lista=$(printf "'%s'," $PRESERVAR); lista="${lista%,}"
  cat > restaurar.sql <<EOF
\\set ON_ERROR_STOP on
begin;
set session_replication_role = replica;
do \$\$ declare t text; begin
  for t in select format('%I.%I', schemaname, tablename) from pg_tables where schemaname = 'public' and tablename not in ($lista) loop
    execute 'delete from ' || t;
  end loop;
end \$\$;
\\i publico.sql
-- as tabelas preservadas continuam numerando de onde estavam (o backup traz a numeração antiga)
do \$\$ declare r record; begin
  for r in select c.relname as tab, a.attname as col, pg_get_serial_sequence(format('public.%I', c.relname), a.attname) as seq
             from pg_class c join pg_namespace n on n.oid = c.relnamespace join pg_attribute a on a.attrelid = c.oid and a.attnum > 0
            where n.nspname = 'public' and c.relname in ($lista) and pg_get_serial_sequence(format('public.%I', c.relname), a.attname) is not null loop
    execute format('select setval(%L, greatest(coalesce((select max(%I) from public.%I), 0), 1))', r.seq, r.col, r.tab);
  end loop;
end \$\$;
set session_replication_role = origin;
commit;
EOF
  psql "$SUPABASE_DB_URL" -X -q -v ON_ERROR_STOP=1 -f restaurar.sql >/dev/null
  cd "$W"; rm -rf "$d"
  sqlv "update public.backup_tarefas set status='concluido', concluido_em=now(), mensagem='Dados restaurados do backup nº ' || :'b' || '. Backup de segurança: nº ' || :'s' || '.' where id = :'id'::bigint" -v b="$bid" -v s="$sid" -v id="$id"
  sqlv "insert into public.eventos (unidade_id, autor, area, acao, alvo, detalhes)
        select null, solicitado_por, 'backup', 'Restauração concluída', 'Tarefa nº ' || id,
               jsonb_build_object('mudancas', jsonb_build_array('restaurado o backup nº ' || :'b', 'backup de segurança antes: nº ' || :'s'))
          from public.backup_tarefas where id = :'id'::bigint" -v b="$bid" -v s="$sid" -v id="$id"
  echo "Restauração nº $id concluída."
}

# executa uma tarefa guardando o log; se falhar, marca erro com o final do log
rodar() {
  local id="$1"; shift; local log="$W/log-$id.txt"
  set +e; ( set -euo pipefail; "$@" ) > >(tee "$log") 2>&1; local rc=$?; set -e
  [ $rc = 0 ] && return 0
  sleep 1
  local msg; msg=$(grep -v '^\s*$' "$log" | grep -v 'hint:' | tail -n 2 | cut -c1-300 | tr '\n' ' ')
  [ "$TEM" = t ] && sqlv "update public.backup_tarefas set status='erro', concluido_em=now(), mensagem=left(:'m', 600) where id = :'id'::bigint and status='executando'" -v m="${msg:-Erro sem mensagem.}" -v id="$id" || true
  echo "::error::Tarefa nº $id falhou: $msg"; FALHOU=1
}

# apaga os backups diários que passaram do prazo de guarda
limpar() {
  [ "$TEM" = t ] || return 0
  sql -c "select id || '|' || release_tag from public.backup_tarefas where tipo='backup' and status='concluido' and not removido and guardado_ate < now()" | while IFS='|' read -r id tag; do
    rid=$(release_json "$tag" | jq -r '.id' | head -n1)
    [ -n "$rid" ] && gh api -X DELETE "repos/$GITHUB_REPOSITORY/releases/$rid" >/dev/null 2>&1 || true
    sqlv "update public.backup_tarefas set removido = true where id = :'id'::bigint" -v id="$id"
  done
}

FALHOU=0
case "$MODO" in
  agendado|github)
    origem=$MODO; guarda=""; [ "$MODO" = agendado ] && guarda="30 days"
    id=0
    if [ "$TEM" = t ]; then
      id=$(sqlv "insert into public.backup_tarefas (tipo, origem, status, motivo, iniciado_em, run_url) values ('backup', :'o', 'executando', :'m', now(), :'r') returning id" \
        -v o="$origem" -v m="${MOTIVO:-$([ "$MODO" = agendado ] && echo 'Backup diário das 18h' || echo 'Pelo GitHub (Run workflow)')}" -v r="$RUN_URL")
    fi
    rodar "$id" fazer_backup "$id" "$guarda" "$([ "$MODO" = agendado ] && echo 'diário' || echo 'manual pelo GitHub')"
    [ "$MODO" = agendado ] && limpar
    ;;
  fila)
    [ "$TEM" = t ] || exit 0
    for _ in 1 2 3; do
      linha=$(sqlv "update public.backup_tarefas set status='executando', iniciado_em=now(), run_url=:'r'
                    where id = (select id from public.backup_tarefas where status='solicitado' order by id limit 1 for update skip locked)
                    returning id || '|' || tipo || '|' || coalesce(backup_id::text, '')" -v r="$RUN_URL")
      [ -n "$linha" ] || break
      IFS='|' read -r id tipo bid <<< "$linha"
      if [ "$tipo" = backup ]; then rodar "$id" fazer_backup "$id" "" "ponto de restauração"
      else rodar "$id" restaurar "$id" "$bid"; fi
    done
    ;;
esac
exit $FALHOU
