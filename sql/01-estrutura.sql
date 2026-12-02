-- ============================================================
-- ESTOQUE IGUÁ — Construtora Axial (contrato Iguá, CC 39)
-- 01 — ESTRUTURA COMPLETA DO BANCO (projeto novo)
-- ============================================================
-- Onde rodar: Supabase → SQL Editor → New query → cole TUDO → Run.
-- Pode rodar de novo sem estragar nada ("if not exists" / "or replace").
--
-- Regras deste app:
--   • DATA E HORA DA RETIRADA SÃO DO SERVIDOR. A retirada entra só pela
--     função registrar_retirada(), que grava criado_em = now().
--   • Quem é admin é decidido pelo BANCO (tabela perfis), não pela tela.
--   • Nada é apagado de verdade: retirada cancelada fica com cancelada_em;
--     colaborador que saiu fica com situacao = 'desligado'.
--   • Toda alteração do admin fica na auditoria.
--   • Rubricas ficam num bucket PRIVADO (LGPD). Só quem tem login vê, por
--     link temporário.
--   • A baixa no Sienge NÃO é feita pelo navegador (a senha do Sienge nunca
--     vem para cá). Um script no computador do escritório lê as retiradas
--     pendentes e grava aqui o número do movimento (colunas sienge_*).
--   • Anônimo (sem login) não lê nada. Só existe o ping() do keepalive.
-- ============================================================


-- ============================================================
-- 1. TABELAS
-- ============================================================

-- Perfis: 1 linha por pessoa do Auth. O id É o id do Auth.
--   admin      → tudo (materiais, efetivo, usuários, relatórios)
--   almoxarife → registra retiradas, consulta estoque e imprime
create table if not exists public.perfis (
  id             uuid primary key references auth.users(id) on delete cascade,
  nome           text not null default '',
  email          text not null default '',
  funcao         text not null default '',
  papel          text not null default 'almoxarife'
                 check (papel in ('admin','almoxarife')),
  rubrica_path   text,                           -- rubrica do almoxarife (bucket rubricas)
  ativo          boolean not null default true,
  removido_em    timestamptz,
  criado_em      timestamptz not null default now(),
  atualizado_em  timestamptz not null default now()
);

-- Efetivo (importado da planilha do RH). Matrícula é TEXTO, sem zeros à esquerda.
create table if not exists public.colaboradores (
  id             uuid primary key default gen_random_uuid(),
  matricula      text unique,
  nome           text not null,
  funcao         text not null default '',
  situacao       text not null default 'ativo' check (situacao in ('ativo','desligado')),
  admissao       date,
  importado_em   timestamptz,
  criado_em      timestamptz not null default now(),
  atualizado_em  timestamptz not null default now()
);

-- Materiais. codigo_sienge = id do insumo no Sienge (resourceId).
--   almoxarifado = false → aplicação direta (asfalto, brita, frete…):
--   não aparece na retirada nem no estoque do almoxarifado.
create table if not exists public.materiais (
  id              uuid primary key default gen_random_uuid(),
  codigo_sienge   int unique,
  descricao       text not null,
  unidade         text not null default 'un',
  categoria       text not null default 'Consumo'
                  check (categoria in ('EPI','Ferramenta','Consumo','Aplicação direta')),
  almoxarifado    boolean not null default true,
  estoque_minimo  numeric(14,4) not null default 0,
  saldo_sienge    numeric(14,4),                 -- última leitura do Sienge (CC 39)
  custo_medio     numeric(14,4),
  saldo_lido_em   timestamptz,
  ativo           boolean not null default true,
  criado_em       timestamptz not null default now(),
  atualizado_em   timestamptz not null default now()
);

-- Retirada de material (uma "linha de rubrica" no Reg. 7.5.5 01).
create table if not exists public.retiradas (
  id                   uuid primary key,          -- gerado no aparelho (evita duplicar ao reenviar)
  numero               bigint generated always as identity unique,
  colaborador_id       uuid references public.colaboradores(id) on delete set null,
  colaborador_nome     text not null,             -- cópias no momento da retirada
  colaborador_matricula text not null default '',
  colaborador_funcao   text not null default '',
  almoxarife_id        uuid references public.perfis(id) on delete set null,
  almoxarife_nome      text not null default '',
  rubrica_path         text not null,             -- rubrica do colaborador
  rubrica_almox_path   text,                      -- rubrica do almoxarife (cópia do perfil)
  observacao           text not null default '',
  -- baixa no Sienge (preenchida pelo script do escritório)
  sienge_status        text not null default 'pendente'
                       check (sienge_status in ('pendente','lancada','erro','nao_lancar')),
  sienge_movimento     text,
  sienge_data          date,
  sienge_responsavel   text,
  sienge_erro          text,
  cancelada_em         timestamptz,
  cancelada_motivo     text,
  criado_em            timestamptz not null default now(),
  atualizado_em        timestamptz not null default now()
);

create table if not exists public.retirada_itens (
  id             uuid primary key default gen_random_uuid(),
  retirada_id    uuid not null references public.retiradas(id) on delete cascade,
  material_id    uuid references public.materiais(id) on delete set null,
  codigo_sienge  int,
  descricao      text not null,
  unidade        text not null default '',
  quantidade     numeric(14,4) not null check (quantidade > 0),
  ordem          int not null default 0
);

-- Registro de alterações (só o admin lê; quem grava são os gatilhos).
create table if not exists public.auditoria (
  id            bigint generated always as identity primary key,
  quando        timestamptz not null default now(),
  usuario_id    uuid,
  usuario_nome  text,
  acao          text not null,
  tabela        text not null,
  registro_id   text,
  resumo        text
);

create index if not exists idx_retiradas_criado  on public.retiradas (criado_em desc);
create index if not exists idx_retiradas_colab   on public.retiradas (colaborador_id, criado_em desc);
create index if not exists idx_retiradas_sienge  on public.retiradas (sienge_status) where cancelada_em is null;
create index if not exists idx_itens_retirada    on public.retirada_itens (retirada_id);
create index if not exists idx_itens_material    on public.retirada_itens (material_id);
create index if not exists idx_colab_nome        on public.colaboradores (nome);
create index if not exists idx_auditoria_quando  on public.auditoria (quando desc);


-- ============================================================
-- 2. FUNÇÕES DE APOIO ÀS REGRAS DE ACESSO
-- ============================================================
create or replace function public.ei_ativo()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select ativo and removido_em is null
                   from public.perfis where id = auth.uid()), false);
$$;

create or replace function public.ei_eh_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select papel = 'admin' and ativo and removido_em is null
                   from public.perfis where id = auth.uid()), false);
$$;

-- Keepalive: o GitHub chama 3x por dia para o Supabase gratuito não pausar.
create table if not exists public.batimento (
  id     int primary key default 1 check (id = 1),
  quando timestamptz not null default now()
);
alter table public.batimento enable row level security;

create or replace function public.ping()
returns text language plpgsql security definer set search_path = public as $$
begin
  insert into public.batimento (id, quando) values (1, now())
  on conflict (id) do update set quando = excluded.quando;
  return 'ok ' || to_char(now(), 'YYYY-MM-DD HH24:MI:SS');
end $$;


-- ============================================================
-- 3. REGISTRAR RETIRADA (a única porta de entrada da retirada)
-- ------------------------------------------------------------
-- p = { id, colaborador_id, rubrica_path, observacao,
--       itens: [{material_id, quantidade}] }
-- Data/hora, almoxarife e cópias de nome/código vêm do SERVIDOR.
-- Reenviar o mesmo id não duplica (fila offline do aparelho).
-- ============================================================
create or replace function public.registrar_retirada(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_id     uuid := nullif(p->>'id','')::uuid;
  v_col    public.colaboradores%rowtype;
  v_eu     public.perfis%rowtype;
  v_itens  jsonb := coalesce(p->'itens', '[]'::jsonb);
  v_rub    text  := coalesce(p->>'rubrica_path', '');
  v_num    bigint;
  v_i      jsonb;
  v_mat    public.materiais%rowtype;
  v_q      numeric;
  v_ordem  int := 0;
begin
  if auth.uid() is null or not public.ei_ativo() then
    raise exception 'Acesso não autorizado.';
  end if;
  if v_id is null then raise exception 'Retirada sem identificador.'; end if;

  -- já recebida antes? devolve o mesmo número (fila offline reenviando)
  select numero into v_num from public.retiradas where id = v_id;
  if found then return jsonb_build_object('numero', v_num, 'repetida', true); end if;

  select * into v_col from public.colaboradores where id = nullif(p->>'colaborador_id','')::uuid;
  if not found then raise exception 'Colaborador não encontrado no efetivo.'; end if;
  if v_rub = '' or v_rub not like 'retiradas/%' then raise exception 'Falta a rubrica do colaborador.'; end if;
  if jsonb_typeof(v_itens) <> 'array' or jsonb_array_length(v_itens) = 0 then
    raise exception 'Inclua pelo menos um material.';
  end if;
  if jsonb_array_length(v_itens) > 40 then raise exception 'Máximo de 40 materiais por retirada.'; end if;

  select * into v_eu from public.perfis where id = auth.uid();

  insert into public.retiradas (id, colaborador_id, colaborador_nome, colaborador_matricula, colaborador_funcao,
                                almoxarife_id, almoxarife_nome, rubrica_path, rubrica_almox_path, observacao)
  values (v_id, v_col.id, v_col.nome, coalesce(v_col.matricula,''), v_col.funcao,
          v_eu.id, v_eu.nome, v_rub, v_eu.rubrica_path, left(coalesce(p->>'observacao',''), 500))
  returning numero into v_num;

  for v_i in select * from jsonb_array_elements(v_itens) loop
    select * into v_mat from public.materiais where id = nullif(v_i->>'material_id','')::uuid;
    if not found then raise exception 'Material não encontrado.'; end if;
    v_q := nullif(v_i->>'quantidade','')::numeric;
    if v_q is null or v_q <= 0 then raise exception 'Quantidade inválida em %.', v_mat.descricao; end if;
    v_ordem := v_ordem + 1;
    insert into public.retirada_itens (retirada_id, material_id, codigo_sienge, descricao, unidade, quantidade, ordem)
    values (v_id, v_mat.id, v_mat.codigo_sienge, v_mat.descricao, v_mat.unidade, v_q, v_ordem);
  end loop;

  return jsonb_build_object('numero', v_num);
end $$;

-- Cancelar retirada (só admin). Não apaga: marca e guarda o motivo.
create or replace function public.cancelar_retirada(p_id uuid, p_motivo text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.ei_eh_admin() then raise exception 'Somente o administrador cancela retiradas.'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Informe o motivo do cancelamento.'; end if;
  if exists (select 1 from public.retiradas where id = p_id and sienge_status = 'lancada') then
    raise exception 'Esta retirada já foi baixada no Sienge. Estorne lá primeiro.';
  end if;
  update public.retiradas set cancelada_em = now(), cancelada_motivo = left(p_motivo, 300)
  where id = p_id and cancelada_em is null;
end $$;


-- ============================================================
-- 4. GATILHOS
-- ============================================================

-- Pessoa criada no Auth → nasce o perfil (almoxarife, BLOQUEADO).
-- O admin libera em "Usuários". Assim, mesmo que alguém consiga se
-- cadastrar sozinho pela API, não enxerga nada até ser liberado.
create or replace function public.ei_novo_usuario()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.perfis (id, email, nome, ativo)
  values (new.id, coalesce(new.email,''),
          coalesce(nullif(new.raw_user_meta_data->>'nome',''), split_part(coalesce(new.email,''),'@',1)), false)
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists ei_ao_criar_usuario on auth.users;
create trigger ei_ao_criar_usuario
  after insert on auth.users
  for each row execute function public.ei_novo_usuario();

-- atualizado_em automático. Na retirada, o que foi assinado NUNCA muda.
create or replace function public.ei_carimbar()
returns trigger language plpgsql as $$
begin
  new.atualizado_em := now();
  if tg_op = 'UPDATE' and tg_table_name = 'retiradas' then
    new.criado_em := old.criado_em;
    new.colaborador_id := old.colaborador_id;
    new.colaborador_nome := old.colaborador_nome;
    new.colaborador_matricula := old.colaborador_matricula;
    new.almoxarife_id := old.almoxarife_id;
    new.almoxarife_nome := old.almoxarife_nome;
    new.rubrica_path := old.rubrica_path;
    new.rubrica_almox_path := old.rubrica_almox_path;
  end if;
  return new;
end $$;

drop trigger if exists ei_carimbo on public.perfis;
create trigger ei_carimbo before insert or update on public.perfis for each row execute function public.ei_carimbar();
drop trigger if exists ei_carimbo on public.colaboradores;
create trigger ei_carimbo before insert or update on public.colaboradores for each row execute function public.ei_carimbar();
drop trigger if exists ei_carimbo on public.materiais;
create trigger ei_carimbo before insert or update on public.materiais for each row execute function public.ei_carimbar();
drop trigger if exists ei_carimbo on public.retiradas;
create trigger ei_carimbo before insert or update on public.retiradas for each row execute function public.ei_carimbar();

-- Itens de retirada não mudam depois de assinados: o app só tem SELECT
-- em retirada_itens (ver grants). Errou? Cancele e faça outra retirada.

-- Usuário comum não muda o próprio papel nem se desbloqueia.
create or replace function public.ei_proteger_perfil()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.ei_eh_admin() then
    if new.papel is distinct from old.papel
       or new.ativo is distinct from old.ativo
       or new.removido_em is distinct from old.removido_em then
      raise exception 'Somente o administrador altera permissões.';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists ei_protecao on public.perfis;
create trigger ei_protecao before update on public.perfis for each row execute function public.ei_proteger_perfil();

-- Auditoria.
create or replace function public.ei_auditar()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_nome   text;
  v_linha  jsonb := to_jsonb(coalesce(new, old));
  v_acao   text := case tg_op when 'INSERT' then 'criou' when 'UPDATE' then 'editou' else 'apagou' end;
  v_resumo text;
begin
  if auth.uid() is null then return coalesce(new, old); end if;   -- script do escritório / SQL
  select nome into v_nome from public.perfis where id = auth.uid();
  if tg_table_name = 'retiradas' then
    v_resumo := 'Retirada nº ' || (v_linha->>'numero') || ' — ' || coalesce(v_linha->>'colaborador_nome','');
    if tg_op = 'UPDATE' and (to_jsonb(old)->>'cancelada_em') is null and (v_linha->>'cancelada_em') is not null then
      v_acao := 'cancelou (' || coalesce(v_linha->>'cancelada_motivo','') || ')';
    end if;
  else
    v_resumo := coalesce(v_linha->>'descricao', v_linha->>'nome', '');
  end if;
  insert into public.auditoria (usuario_id, usuario_nome, acao, tabela, registro_id, resumo)
  values (auth.uid(), v_nome, v_acao, tg_table_name, v_linha->>'id', left(v_resumo, 200));
  return coalesce(new, old);
end $$;

drop trigger if exists ei_auditoria on public.retiradas;
create trigger ei_auditoria after insert or update on public.retiradas for each row execute function public.ei_auditar();
drop trigger if exists ei_auditoria on public.materiais;
create trigger ei_auditoria after insert or update on public.materiais for each row execute function public.ei_auditar();


-- ============================================================
-- 5. PERMISSÕES (GRANTS)
-- ============================================================
grant usage on schema public to anon, authenticated, service_role;

revoke all on all tables    in schema public from anon;
revoke all on all functions in schema public from anon, public;
revoke truncate on all tables in schema public from authenticated;

grant all on all tables    in schema public to service_role;
grant all on all sequences in schema public to service_role;
grant execute on all functions in schema public to service_role;

grant select, update                 on public.perfis          to authenticated;
grant select, insert, update         on public.colaboradores   to authenticated;
grant select, insert, update         on public.materiais       to authenticated;
grant select, update                 on public.retiradas       to authenticated;  -- insert só via registrar_retirada()
grant select                         on public.retirada_itens  to authenticated;
grant select                         on public.auditoria       to authenticated;

grant execute on function public.ping() to anon, authenticated;
grant execute on function public.ei_ativo(), public.ei_eh_admin(),
                         public.registrar_retirada(jsonb), public.cancelar_retirada(uuid, text)
  to authenticated;


-- ============================================================
-- 6. REGRAS DE ACESSO (RLS)
-- ============================================================
alter table public.perfis          enable row level security;
alter table public.colaboradores   enable row level security;
alter table public.materiais       enable row level security;
alter table public.retiradas       enable row level security;
alter table public.retirada_itens  enable row level security;
alter table public.auditoria       enable row level security;

-- perfis: cada um vê e edita o seu (nome, rubrica); admin vê e edita todos.
drop policy if exists perfis_ler on public.perfis;
create policy perfis_ler on public.perfis for select to authenticated
  using (id = auth.uid() or public.ei_eh_admin());
drop policy if exists perfis_editar on public.perfis;
create policy perfis_editar on public.perfis for update to authenticated
  using (id = auth.uid() or public.ei_eh_admin()) with check (id = auth.uid() or public.ei_eh_admin());

-- colaboradores: ativos leem; admin importa e edita.
drop policy if exists colab_ler on public.colaboradores;
create policy colab_ler on public.colaboradores for select to authenticated using (public.ei_ativo());
drop policy if exists colab_admin_cria on public.colaboradores;
create policy colab_admin_cria on public.colaboradores for insert to authenticated with check (public.ei_eh_admin());
drop policy if exists colab_admin_edita on public.colaboradores;
create policy colab_admin_edita on public.colaboradores for update to authenticated
  using (public.ei_eh_admin()) with check (public.ei_eh_admin());

-- materiais: ativos leem; admin cria e edita.
drop policy if exists mat_ler on public.materiais;
create policy mat_ler on public.materiais for select to authenticated using (public.ei_ativo());
drop policy if exists mat_admin_cria on public.materiais;
create policy mat_admin_cria on public.materiais for insert to authenticated with check (public.ei_eh_admin());
drop policy if exists mat_admin_edita on public.materiais;
create policy mat_admin_edita on public.materiais for update to authenticated
  using (public.ei_eh_admin()) with check (public.ei_eh_admin());

-- retiradas e itens: ativos leem (o almoxarife precisa imprimir); só admin edita.
drop policy if exists ret_ler on public.retiradas;
create policy ret_ler on public.retiradas for select to authenticated using (public.ei_ativo());
drop policy if exists ret_admin_edita on public.retiradas;
create policy ret_admin_edita on public.retiradas for update to authenticated
  using (public.ei_eh_admin()) with check (public.ei_eh_admin());
drop policy if exists itens_ler on public.retirada_itens;
create policy itens_ler on public.retirada_itens for select to authenticated using (public.ei_ativo());

-- auditoria: só o admin lê.
drop policy if exists auditoria_admin_le on public.auditoria;
create policy auditoria_admin_le on public.auditoria for select to authenticated using (public.ei_eh_admin());


-- ============================================================
-- 7. STORAGE — bucket PRIVADO de rubricas
-- ------------------------------------------------------------
-- 300 KB por arquivo, só PNG.
--   retiradas/<uuid>.png  → rubrica do colaborador em cada retirada
--   perfis/<uid>.png      → rubrica do almoxarife (desenhada 1 vez)
-- ============================================================
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('rubricas', 'rubricas', false, 307200, array['image/png'])
on conflict (id) do update
  set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists ei_rub_enviar on storage.objects;
create policy ei_rub_enviar on storage.objects for insert to authenticated
  with check (bucket_id = 'rubricas' and public.ei_ativo()
              and ((storage.foldername(name))[1] = 'retiradas'
                   or name = 'perfis/' || auth.uid()::text || '.png'));

drop policy if exists ei_rub_trocar on storage.objects;
create policy ei_rub_trocar on storage.objects for update to authenticated
  using (bucket_id = 'rubricas' and name = 'perfis/' || auth.uid()::text || '.png');

drop policy if exists ei_rub_ler on storage.objects;
create policy ei_rub_ler on storage.objects for select to authenticated
  using (bucket_id = 'rubricas' and public.ei_ativo());


-- ============================================================
-- 8. [CONFERIR] — rode no fim e veja se está tudo certo
-- ============================================================
select jsonb_pretty(jsonb_build_object(
  'tabelas_com_rls', (select jsonb_object_agg(tablename, rowsecurity) from pg_tables where schemaname = 'public'),
  'policies_com_delete', (select coalesce(jsonb_agg(tablename||'.'||policyname), '[]'::jsonb)
                          from pg_policies where schemaname = 'public' and cmd in ('DELETE','ALL')),
  'bucket', (select jsonb_build_object('publico', public, 'limite', file_size_limit) from storage.buckets where id = 'rubricas'),
  'ping', public.ping()
));
-- Esperado: todas as tabelas "true"; policies_com_delete vazio; bucket publico=false.
