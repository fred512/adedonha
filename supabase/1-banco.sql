-- ADEDONHA: cole tudo no SQL Editor do Supabase e clique em Run.
-- Pode rodar de novo sem perder nada. Tudo tem o prefixo dd_.

create table if not exists public.dd_salas (
  codigo text primary key,
  estado text not null default 'lobby',        -- lobby, jogando, votando, placar, fim
  modo text not null default 'ambos',          -- stop, tempo, ambos
  tempo int not null default 90,
  total_rodadas int not null default 5,
  letras_dificeis boolean not null default false,
  categorias text[] not null default array['Nome','Cidade','Animal','Comida','Filme','Livro','Objeto','Profissão'],
  rodada int not null default 0,
  letra text,
  letras_usadas text not null default '',
  inicio_em timestamptz,
  fim_em timestamptz,
  parou uuid,
  criador uuid,
  criada_em timestamptz not null default now()
);
create table if not exists public.dd_jogadores (
  id uuid primary key default gen_random_uuid(),
  sala text not null references public.dd_salas on delete cascade,
  nome text not null,
  token uuid not null default gen_random_uuid(),
  pontos int not null default 0,
  ganhou int not null default 0,
  entrou_em timestamptz not null default clock_timestamp(),
  visto_em timestamptz not null default now()
);
create unique index if not exists dd_jogadores_nome on public.dd_jogadores (sala, lower(nome));
create table if not exists public.dd_respostas (
  sala text not null references public.dd_salas on delete cascade,
  rodada int not null,
  jogador uuid not null references public.dd_jogadores on delete cascade,
  categoria int not null,
  texto text not null,
  primary key (sala, rodada, jogador, categoria)
);
create table if not exists public.dd_votos (
  sala text not null references public.dd_salas on delete cascade,
  rodada int not null,
  categoria int not null,
  alvo uuid not null references public.dd_jogadores on delete cascade,
  votante uuid not null references public.dd_jogadores on delete cascade,
  primary key (sala, rodada, categoria, alvo, votante)
);

-- Ninguém lê nem grava direto nas tabelas: só pelas funções abaixo.
alter table public.dd_salas enable row level security;
alter table public.dd_jogadores enable row level security;
alter table public.dd_respostas enable row level security;
alter table public.dd_votos enable row level security;
revoke all on public.dd_salas, public.dd_jogadores, public.dd_respostas, public.dd_votos from anon, authenticated;

---------------------------------------------------------------- internas
-- minúsculas, sem acento, sem pontuação
create or replace function public.dd_norm(t text) returns text
language sql immutable set search_path = public, pg_temp as $$
  select btrim(regexp_replace(regexp_replace(
    translate(lower(coalesce(t,'')), 'áàâãäéèêëíìîïóòôõöúùûüçñ', 'aaaaaeeeeiiiiooooouuuucn'),
    '[^a-z0-9 ]', '', 'g'), ' +', ' ', 'g'));
$$;
-- igual, sem o artigo do começo ("O Rei Leão" = "Rei Leão")
create or replace function public.dd_base(t text) returns text
language sql immutable set search_path = public, pg_temp as $$
  select regexp_replace(public.dd_norm(t), '^(o|a|os|as|um|uma|the) (?=.)', '');
$$;

-- anfitrião: quem criou; se sumir por 90 s, o jogador ativo mais antigo
create or replace function public.dd_host(p_sala text) returns uuid
language sql stable set search_path = public, pg_temp as $$
  select coalesce(
    (select j.id from dd_jogadores j join dd_salas s on s.codigo = j.sala
      where s.codigo = p_sala and j.id = s.criador and j.visto_em > now() - interval '90 seconds'),
    (select id from dd_jogadores where sala = p_sala and visto_em > now() - interval '90 seconds'
      order by entrou_em limit 1),
    (select criador from dd_salas where codigo = p_sala));
$$;

create or replace function public.dd_eu(p_sala text, p_token uuid) returns uuid
language plpgsql set search_path = public, pg_temp as $$
declare v uuid;
begin
  select id into v from dd_jogadores where sala = p_sala and token = p_token;
  if v is null then raise exception 'FORA_DA_SALA'; end if;
  return v;
end $$;

create or replace function public.dd_apuracao(p_sala text, p_rodada int)
returns table (jogador uuid, categoria int, texto text, votos int, letra_ok boolean, valida boolean, pontos int)
language sql stable set search_path = public, pg_temp as $$
  with l as (select lower(letra) as letra from dd_salas where codigo = p_sala),
  r as (
    select a.jogador, a.categoria, a.texto, dd_base(a.texto) as base,
      (dd_norm(a.texto) like l.letra || '%' or dd_base(a.texto) like l.letra || '%') as letra_ok,
      (select count(*)::int from dd_votos v where v.sala = p_sala and v.rodada = p_rodada
        and v.categoria = a.categoria and v.alvo = a.jogador) as votos,
      (select count(*)::int from dd_jogadores j where j.sala = p_sala and j.id <> a.jogador
        and (j.visto_em > now() - interval '60 seconds'
          or exists (select 1 from dd_votos v where v.sala = p_sala and v.rodada = p_rodada
            and v.categoria = a.categoria and v.alvo = a.jogador and v.votante = j.id))) as outros
    from dd_respostas a, l
    where a.sala = p_sala and a.rodada = p_rodada and dd_norm(a.texto) <> ''
  ), v as (select r.*, (r.letra_ok and not (r.votos > 0 and r.votos * 2 > r.outros)) as valida from r)
  select v.jogador, v.categoria, v.texto, v.votos, v.letra_ok, v.valida,
    case when not v.valida then 0
      when exists (select 1 from v o where o.valida and o.categoria = v.categoria
        and o.jogador <> v.jogador and o.base = v.base) then 5
      else 10 end
  from v;
$$;

create or replace function public.dd_gravar(p_sala text, p_jogador uuid, p_respostas jsonb) returns void
language plpgsql set search_path = public, pg_temp as $$
declare s dd_salas;
begin
  select * into s from dd_salas where codigo = p_sala;
  if s.estado <> 'jogando' or now() < s.inicio_em
     or (s.fim_em is not null and now() > s.fim_em + interval '4 seconds') then return; end if;
  if jsonb_typeof(p_respostas) is distinct from 'array' then return; end if;
  insert into dd_respostas (sala, rodada, jogador, categoria, texto)
    select p_sala, s.rodada, p_jogador, (e.n - 1)::int, left(btrim(coalesce(e.t, '')), 60)
    from jsonb_array_elements_text(p_respostas) with ordinality e(t, n)
    where e.n <= cardinality(s.categorias)
  on conflict (sala, rodada, jogador, categoria) do update set texto = excluded.texto;
end $$;

create or replace function public.dd_sortear(p_sala text) returns void
language plpgsql set search_path = public, pg_temp as $$
declare s dd_salas; alfabeto text; l text;
begin
  select * into s from dd_salas where codigo = p_sala;
  alfabeto := 'ABCDEFGIJLMNOPRSTUV' || case when s.letras_dificeis then 'HKQWXYZ' else '' end;
  select x into l from regexp_split_to_table(alfabeto, '') x
    where position(x in s.letras_usadas) = 0 order by random() limit 1;
  if l is null then
    select x into l from regexp_split_to_table(alfabeto, '') x where x <> s.letra order by random() limit 1;
    s.letras_usadas := '';
  end if;
  update dd_salas set estado = 'jogando', rodada = s.rodada + 1, letra = l,
    letras_usadas = s.letras_usadas || l, parou = null,
    inicio_em = now() + interval '5 seconds',
    fim_em = case when s.modo = 'stop' then null
      else now() + interval '5 seconds' + make_interval(secs => s.tempo) end
  where codigo = p_sala;
end $$;

---------------------------------------------------------------- usadas pelo jogo
create or replace function public.dd_criar(p_nome text) returns json
language plpgsql security definer set search_path = public, pg_temp as $$
declare c text; j dd_jogadores; n text := left(btrim(coalesce(p_nome,'')), 20);
begin
  if n = '' then raise exception 'Digite seu nome'; end if;
  delete from dd_salas where criada_em < now() - interval '3 days';
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random()*24)::int, 1), '')
      into c from generate_series(1,5);
    exit when not exists (select 1 from dd_salas where codigo = c);
  end loop;
  insert into dd_salas (codigo) values (c);
  insert into dd_jogadores (sala, nome) values (c, n) returning * into j;
  update dd_salas set criador = j.id where codigo = c;
  return json_build_object('codigo', c, 'token', j.token);
end $$;

create or replace function public.dd_entrar(p_sala text, p_nome text) returns json
language plpgsql security definer set search_path = public, pg_temp as $$
declare j dd_jogadores; c text := upper(btrim(p_sala)); n text := left(btrim(coalesce(p_nome,'')), 20);
begin
  if n = '' then raise exception 'Digite seu nome'; end if;
  perform 1 from dd_salas where codigo = c for update;
  if not found then raise exception 'Sala não encontrada. Confira o código.'; end if;
  select * into j from dd_jogadores where sala = c and lower(nome) = lower(n);
  if found then
    -- mesma pessoa voltando por outro navegador, depois de um tempo sem aparecer
    if j.visto_em > now() - interval '20 seconds' then
      raise exception 'Já tem alguém com esse nome na sala. Use outro.';
    end if;
    update dd_jogadores set token = gen_random_uuid(), visto_em = now() where id = j.id returning * into j;
  else
    if (select count(*) from dd_jogadores where sala = c) >= 30 then raise exception 'A sala está cheia'; end if;
    insert into dd_jogadores (sala, nome) values (c, n) returning * into j;
  end if;
  return json_build_object('codigo', c, 'token', j.token);
end $$;

create or replace function public.dd_estado(p_sala text, p_token uuid) returns json
language plpgsql security definer set search_path = public, pg_temp as $$
declare eu uuid := dd_eu(p_sala, p_token); s dd_salas; revela boolean;
begin
  update dd_jogadores set visto_em = now() where id = eu;
  -- 4 s de folga para as últimas respostas de todos chegarem
  update dd_salas set estado = 'votando'
    where codigo = p_sala and estado = 'jogando' and fim_em is not null and now() > fim_em + interval '4 seconds';
  select * into s from dd_salas where codigo = p_sala;
  revela := s.estado = 'votando';
  return json_build_object(
    'agora', extract(epoch from clock_timestamp()) * 1000,
    'eu', eu, 'host', dd_host(p_sala), 'codigo', s.codigo, 'estado', s.estado,
    'modo', s.modo, 'tempo', s.tempo, 'total', s.total_rodadas, 'dificeis', s.letras_dificeis,
    'categorias', s.categorias, 'rodada', s.rodada, 'letra', s.letra, 'parou', s.parou,
    'inicio', extract(epoch from s.inicio_em) * 1000, 'fim', extract(epoch from s.fim_em) * 1000,
    'jogadores', (select json_agg(json_build_object('id', id, 'nome', nome, 'pontos', pontos, 'ganhou', ganhou,
        'on', visto_em > now() - interval '30 seconds') order by entrou_em)
      from dd_jogadores where sala = p_sala),
    'minhas', (select json_object_agg(categoria, texto) from dd_respostas
      where sala = p_sala and rodada = s.rodada and jogador = eu),
    'respostas', case when revela then (select json_agg(a) from dd_apuracao(p_sala, s.rodada) a) end,
    'meusvotos', case when revela then (select json_agg(categoria || ':' || alvo) from dd_votos
      where sala = p_sala and rodada = s.rodada and votante = eu) end);
end $$;

create or replace function public.dd_configurar(p_sala text, p_token uuid, p jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare eu uuid := dd_eu(p_sala, p_token); cats text[];
begin
  if dd_host(p_sala) <> eu then raise exception 'Só o anfitrião muda as regras'; end if;
  select array_agg(t order by n) into cats from (
    select left(btrim(t), 24) t, min(n) n
      from jsonb_array_elements_text(p->'categorias') with ordinality e(t, n)
      where btrim(t) <> '' group by 1 order by 2 limit 15) x;
  if cats is null then raise exception 'Escolha pelo menos uma categoria'; end if;
  if p->>'modo' not in ('stop','tempo','ambos') then raise exception 'Regra inválida'; end if;
  update dd_salas set categorias = cats, modo = p->>'modo',
    tempo = least(600, greatest(20, (p->>'tempo')::int)),
    total_rodadas = least(26, greatest(1, (p->>'total')::int)),
    letras_dificeis = (p->>'dificeis')::boolean
  where codigo = p_sala and estado = 'lobby';
end $$;

-- começar, encerrar, apurar, proxima, terminar, denovo
create or replace function public.dd_acao(p_sala text, p_token uuid, p_acao text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare eu uuid := dd_eu(p_sala, p_token); s dd_salas;
begin
  select * into s from dd_salas where codigo = p_sala for update;
  if dd_host(p_sala) <> eu then raise exception 'Só o anfitrião pode fazer isso'; end if;
  if p_acao = 'comecar' and s.estado = 'lobby' then
    perform dd_sortear(p_sala);
  elsif p_acao = 'encerrar' and s.estado = 'jogando' and now() > s.inicio_em
        and (s.fim_em is null or s.fim_em > now()) then
    update dd_salas set fim_em = now() where codigo = p_sala;
  elsif p_acao = 'apurar' and s.estado = 'votando' then
    update dd_jogadores set ganhou = 0 where sala = p_sala;
    update dd_jogadores j set pontos = j.pontos + t.p, ganhou = t.p
      from (select a.jogador, sum(a.pontos)::int p from dd_apuracao(p_sala, s.rodada) a group by 1) t
      where j.id = t.jogador;
    update dd_salas set estado = case when s.rodada >= s.total_rodadas then 'fim' else 'placar' end
      where codigo = p_sala;
  elsif p_acao = 'proxima' and s.estado = 'placar' then
    perform dd_sortear(p_sala);
  elsif p_acao = 'terminar' and s.estado = 'placar' then
    update dd_salas set estado = 'fim' where codigo = p_sala;
  elsif p_acao = 'denovo' and s.estado = 'fim' then
    delete from dd_respostas where sala = p_sala;
    delete from dd_votos where sala = p_sala;
    update dd_jogadores set pontos = 0, ganhou = 0 where sala = p_sala;
    delete from dd_jogadores where sala = p_sala and id <> s.criador and visto_em < now() - interval '10 minutes';
    update dd_salas set estado = 'lobby', rodada = 0, parou = null where codigo = p_sala;
  end if;
end $$;

create or replace function public.dd_responder(p_sala text, p_token uuid, p_respostas jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare eu uuid := dd_eu(p_sala, p_token);
begin
  perform dd_gravar(p_sala, eu, p_respostas);
end $$;

create or replace function public.dd_stop(p_sala text, p_token uuid, p_respostas jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare eu uuid := dd_eu(p_sala, p_token); s dd_salas;
begin
  select * into s from dd_salas where codigo = p_sala for update;
  perform dd_gravar(p_sala, eu, p_respostas);
  if s.parou is not null or s.estado <> 'jogando' or s.modo = 'tempo' or now() < s.inicio_em or s.fim_em <= now() then return; end if;
  if (select count(*) from dd_respostas where sala = p_sala and rodada = s.rodada and jogador = eu
      and dd_norm(texto) <> '') < cardinality(s.categorias) then
    raise exception 'Preencha tudo antes do stop';
  end if;
  update dd_salas set fim_em = now(), parou = eu where codigo = p_sala;
end $$;

create or replace function public.dd_votar(p_sala text, p_token uuid, p_categoria int, p_alvo uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare eu uuid := dd_eu(p_sala, p_token); s dd_salas;
begin
  select * into s from dd_salas where codigo = p_sala for share;
  if s.estado <> 'votando' or p_alvo = eu then return; end if;
  if not exists (select 1 from dd_respostas where sala = p_sala and rodada = s.rodada
      and jogador = p_alvo and categoria = p_categoria) then return; end if;
  delete from dd_votos where sala = p_sala and rodada = s.rodada and categoria = p_categoria
    and alvo = p_alvo and votante = eu;
  if not found then
    insert into dd_votos values (p_sala, s.rodada, p_categoria, p_alvo, eu) on conflict do nothing;
  end if;
end $$;

---------------------------------------------------------------- permissões
revoke execute on function public.dd_norm(text), public.dd_base(text), public.dd_host(text),
  public.dd_eu(text, uuid), public.dd_apuracao(text, int), public.dd_gravar(text, uuid, jsonb),
  public.dd_sortear(text) from public, anon, authenticated;
grant execute on function public.dd_criar(text), public.dd_entrar(text, text), public.dd_estado(text, uuid),
  public.dd_configurar(text, uuid, jsonb), public.dd_acao(text, uuid, text),
  public.dd_responder(text, uuid, jsonb), public.dd_stop(text, uuid, jsonb),
  public.dd_votar(text, uuid, int, uuid) to anon;
notify pgrst, 'reload schema';
