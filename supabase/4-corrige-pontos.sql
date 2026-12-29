-- ADEDONHA: junta na contagem de pontos as regras de 2-atualiza-banco.sql (uma letra só não vale)
-- e de 3-atualizacao-banco.sql (botão Duplicado). Rode por último, depois dos dois.
-- Cole tudo no SQL Editor do Supabase e clique em Run. Não apaga nada e pode rodar de novo.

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
      when exists (select 1 from dd_duplicadas d where d.sala = p_sala and d.rodada = p_rodada
        and d.categoria = v.categoria and d.alvo = v.jogador) then 5
      else 10 end
  from v;
$$;

revoke execute on function public.dd_apuracao(text, int) from public, anon, authenticated;
notify pgrst, 'reload schema';
