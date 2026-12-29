-- ADEDONHA: atualização do botão Duplicado.
-- Cole tudo no SQL Editor do Supabase e clique em Run. Não apaga salas nem pontos.

create table if not exists public.dd_duplicadas (
  sala text not null references public.dd_salas on delete cascade,
  rodada int not null,
  categoria int not null,
  alvo uuid not null references public.dd_jogadores on delete cascade,
  primary key (sala, rodada, categoria, alvo)
);
alter table public.dd_duplicadas enable row level security;
revoke all on public.dd_duplicadas from anon, authenticated;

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
      when exists (select 1 from dd_duplicadas d where d.sala = p_sala and d.rodada = p_rodada
        and d.categoria = v.categoria and d.alvo = v.jogador) then 5
      else 10 end
  from v;
$$;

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
      where sala = p_sala and rodada = s.rodada and votante = eu) end,
    'duplicadas', case when revela then (select json_agg(categoria || ':' || alvo) from dd_duplicadas
      where sala = p_sala and rodada = s.rodada) end);
end $$;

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
    delete from dd_duplicadas where sala = p_sala;
    update dd_jogadores set pontos = 0, ganhou = 0 where sala = p_sala;
    delete from dd_jogadores where sala = p_sala and id <> s.criador and visto_em < now() - interval '10 minutes';
    update dd_salas set estado = 'lobby', rodada = 0, parou = null where codigo = p_sala;
  end if;
end $$;

create or replace function public.dd_duplicar(p_sala text, p_token uuid, p_categoria int, p_alvo uuid, p_marcar boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare eu uuid := dd_eu(p_sala, p_token); s dd_salas;
begin
  select * into s from dd_salas where codigo = p_sala for share;
  if s.estado <> 'votando' then return; end if;
  if not p_marcar then
    delete from dd_duplicadas where sala = p_sala and rodada = s.rodada and categoria = p_categoria and alvo = p_alvo;
  elsif exists (select 1 from dd_respostas where sala = p_sala and rodada = s.rodada
      and jogador = p_alvo and categoria = p_categoria) then
    insert into dd_duplicadas values (p_sala, s.rodada, p_categoria, p_alvo) on conflict do nothing;
  end if;
end $$;

revoke execute on function public.dd_apuracao(text, int) from public, anon, authenticated;
grant execute on function public.dd_duplicar(text, uuid, int, uuid, boolean) to anon;
notify pgrst, 'reload schema';
