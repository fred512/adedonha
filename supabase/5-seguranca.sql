-- ADEDONHA: segurança (PIN para voltar, limite de tentativas, letra só na hora certa).
-- Rode por último. Cole tudo no SQL Editor do Supabase e clique em Run.
-- Não apaga salas nem pontos e pode rodar de novo.

---------------------------------------------------------------- limite de uso
create table if not exists public.dd_limites (
  chave text not null,
  janela bigint not null,      -- bloco de 10 minutos
  n int not null default 1,
  primary key (chave, janela)
);
alter table public.dd_limites enable row level security;
revoke all on public.dd_limites from anon, authenticated;

-- conta mais um uso e diz se ainda está dentro do limite do bloco de 10 minutos
create or replace function public.dd_limite(p_chave text, p_max int) returns boolean
language plpgsql set search_path = public, pg_temp as $$
declare j bigint := floor(extract(epoch from now()) / 600); v int;
begin
  delete from dd_limites where janela < j;
  insert into dd_limites (chave, janela) values (p_chave, j)
    on conflict (chave, janela) do update set n = dd_limites.n + 1 returning n into v;
  return v <= p_max;
end $$;

-- quem está chamando, embaralhado (o IP não fica guardado); nulo se não der para saber
create or replace function public.dd_origem() returns text
language sql stable set search_path = public, pg_temp as $$
  select md5(coalesce(h->>'cf-connecting-ip', btrim(split_part(h->>'x-forwarded-for', ',', 1))))
  from (select nullif(current_setting('request.headers', true), '')::json h) x;
$$;

-- recusa sem "raise": o raise desfaria a contagem de tentativas
create or replace function public.dd_recusar(p_msg text, p_pin boolean default false) returns json
language plpgsql set search_path = public, pg_temp as $$
begin
  perform set_config('response.status', '400', true);
  return json_build_object('message', p_msg, 'pin', p_pin);
end $$;

---------------------------------------------------------------- PIN
create or replace function public.dd_novo_pin() returns text
language sql volatile set search_path = public, pg_temp as $$
  select lpad((('x' || substr(gen_random_uuid()::text, 1, 8))::bit(32)::bigint % 1000000)::text, 6, '0');
$$;
alter table public.dd_jogadores add column if not exists pin text not null default public.dd_novo_pin();

---------------------------------------------------------------- usadas pelo jogo
create or replace function public.dd_criar(p_nome text) returns json
language plpgsql security definer set search_path = public, pg_temp as $$
declare c text; j dd_jogadores; n text := left(btrim(coalesce(p_nome,'')), 20); antes text; o text := dd_origem();
begin
  if n = '' then raise exception 'Digite seu nome'; end if;
  if o is not null and not dd_limite('criar:' || o, 20) then
    return dd_recusar('Muitas salas criadas. Espere 10 minutos.');
  end if;
  if not dd_limite('criar', 300) then return dd_recusar('Muita gente criando salas. Espere 10 minutos.'); end if;
  -- a sala nova continua de onde a última partida parou, para não repetir letra
  select letras_usadas into antes from dd_salas
    where letras_usadas <> '' order by inicio_em desc nulls last limit 1;
  delete from dd_salas where criada_em < now() - interval '3 days';
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random()*24)::int, 1), '')
      into c from generate_series(1,5);
    exit when not exists (select 1 from dd_salas where codigo = c);
  end loop;
  insert into dd_salas (codigo, letras_usadas) values (c, coalesce(antes, ''));
  insert into dd_jogadores (sala, nome) values (c, n) returning * into j;
  update dd_salas set criador = j.id where codigo = c;
  return json_build_object('codigo', c, 'token', j.token);
end $$;

-- a versão antiga, sem PIN, precisa sair: as duas juntas confundem a API
drop function if exists public.dd_entrar(text, text);
create or replace function public.dd_entrar(p_sala text, p_nome text, p_pin text default null) returns json
language plpgsql security definer set search_path = public, pg_temp as $$
declare j dd_jogadores; c text := upper(btrim(p_sala)); n text := left(btrim(coalesce(p_nome,'')), 20);
  o text := dd_origem();
begin
  if n = '' then raise exception 'Digite seu nome'; end if;
  if o is not null and not dd_limite('entrar:' || o, 60) then
    return dd_recusar('Muitas tentativas. Espere 10 minutos.');
  end if;
  perform 1 from dd_salas where codigo = c for update;
  if not found then return dd_recusar('Sala não encontrada. Confira o código.'); end if;
  select * into j from dd_jogadores where sala = c and lower(nome) = lower(n);
  if found then
    -- mesma pessoa voltando por outro navegador: só com o PIN dela
    if coalesce(btrim(p_pin), '') = '' then
      return dd_recusar('Já tem alguém com esse nome. Se é você, digite seu PIN. Se não, use outro nome.', true);
    end if;
    if not dd_limite('pin:' || j.id, 5) then
      return dd_recusar('Muitas tentativas de PIN. Espere 10 minutos ou use outro nome.', true);
    end if;
    if j.pin <> btrim(p_pin) then return dd_recusar('PIN errado', true); end if;
    update dd_jogadores set token = gen_random_uuid(), visto_em = now() where id = j.id returning * into j;
  else
    if (select count(*) from dd_jogadores where sala = c) >= 30 then return dd_recusar('A sala está cheia'); end if;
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
    'pin', (select pin from dd_jogadores where id = eu),
    'modo', s.modo, 'tempo', s.tempo, 'total', s.total_rodadas, 'dificeis', s.letras_dificeis,
    'categorias', s.categorias, 'rodada', s.rodada, 'parou', s.parou,
    -- a letra só sai do banco quando a tela vai mostrá-la, 3 s antes de começar
    'letra', case when s.estado = 'jogando' and now() < s.inicio_em - interval '3 seconds' then null else s.letra end,
    'inicio', extract(epoch from s.inicio_em) * 1000, 'fim', extract(epoch from s.fim_em) * 1000,
    'jogadores', (select json_agg(json_build_object('id', id, 'nome', nome, 'pontos', pontos, 'ganhou', ganhou,
        'on', visto_em > now() - interval '30 seconds') order by entrou_em)
      from dd_jogadores where sala = p_sala),
    'minhas', (select json_object_agg(categoria, texto) from dd_respostas
      where sala = p_sala and rodada = s.rodada and jogador = eu),
    'respostas', case when revela then (select json_agg(a) from dd_apuracao(p_sala, s.rodada) a) end,
    'meusvotos', case when revela then (select json_agg(categoria || ':' || alvo) from dd_votos
      where sala = p_sala and rodada = s.rodada and votante = eu) end,
    'duplicadas', case when revela then (select json_agg(categoria || ':' || alvo) from dd_duplicadas
      where sala = p_sala and rodada = s.rodada) end);
end $$;

---------------------------------------------------------------- permissões
revoke execute on function public.dd_limite(text, int), public.dd_origem(), public.dd_recusar(text, boolean),
  public.dd_novo_pin() from public, anon, authenticated;
grant execute on function public.dd_entrar(text, text, text) to anon;
notify pgrst, 'reload schema';
