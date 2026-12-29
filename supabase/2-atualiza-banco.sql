-- ADEDONHA: atualização do banco (letras sem repetir + resposta de uma letra só não vale).
-- Cole tudo no SQL Editor do Supabase e clique em Run. Não apaga nada e pode rodar de novo.

create or replace function public.dd_sortear(p_sala text) returns void
language plpgsql set search_path = public, pg_temp as $$
declare s dd_salas; alfabeto text; l text; hist text; n int; k int;
begin
  select * into s from dd_salas where codigo = p_sala;
  alfabeto := 'ABCDEFGIJLMNOPRSTUV' || case when s.letras_dificeis then 'HKQWXYZ' else '' end;
  n := length(alfabeto);
  -- histórico em ordem, só com as letras que valem nesta partida
  hist := regexp_replace(s.letras_usadas, '[^' || alfabeto || ']', '', 'g');
  -- ficam de fora todas as letras desta partida e as últimas das partidas anteriores
  k := least(n - 1, greatest(s.rodada, n - 4));
  select x into l from regexp_split_to_table(alfabeto, '') x
    where position(x in right(hist, k)) = 0 order by random() limit 1;
  update dd_salas set estado = 'jogando', rodada = s.rodada + 1, letra = l,
    letras_usadas = right(s.letras_usadas || l, 60), parou = null,
    inicio_em = now() + interval '5 seconds',
    fim_em = case when s.modo = 'stop' then null
      else now() + interval '5 seconds' + make_interval(secs => s.tempo) end
  where codigo = p_sala;
end $$;

create or replace function public.dd_criar(p_nome text) returns json
language plpgsql security definer set search_path = public, pg_temp as $$
declare c text; j dd_jogadores; n text := left(btrim(coalesce(p_nome,'')), 20); antes text;
begin
  if n = '' then raise exception 'Digite seu nome'; end if;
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

-- resposta de uma letra só: "A", "O A" ou "AAAA"
create or replace function public.dd_curta(t text) returns boolean
language sql immutable set search_path = public, pg_temp as $$
  select replace(public.dd_base(t), ' ', '') ~ '^(.)\1*$';
$$;
revoke execute on function public.dd_curta(text) from public, anon, authenticated;

create or replace function public.dd_apuracao(p_sala text, p_rodada int)
returns table (jogador uuid, categoria int, texto text, votos int, letra_ok boolean, valida boolean, pontos int)
language sql stable set search_path = public, pg_temp as $$
  with l as (select lower(letra) as letra from dd_salas where codigo = p_sala),
  r as (
    select a.jogador, a.categoria, a.texto, dd_base(a.texto) as base,
      (not dd_curta(a.texto) and (dd_norm(a.texto) like l.letra || '%' or dd_base(a.texto) like l.letra || '%')) as letra_ok,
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

create or replace function public.dd_stop(p_sala text, p_token uuid, p_respostas jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare eu uuid := dd_eu(p_sala, p_token); s dd_salas;
begin
  select * into s from dd_salas where codigo = p_sala for update;
  perform dd_gravar(p_sala, eu, p_respostas);
  if s.parou is not null or s.estado <> 'jogando' or s.modo = 'tempo' or now() < s.inicio_em or s.fim_em <= now() then return; end if;
  if (select count(*) from dd_respostas where sala = p_sala and rodada = s.rodada and jogador = eu
      and dd_norm(texto) <> '' and not dd_curta(texto)) < cardinality(s.categorias) then
    raise exception 'Preencha tudo antes do stop. Uma letra só não vale.';
  end if;
  update dd_salas set fim_em = now(), parou = eu where codigo = p_sala;
end $$;

notify pgrst, 'reload schema';
