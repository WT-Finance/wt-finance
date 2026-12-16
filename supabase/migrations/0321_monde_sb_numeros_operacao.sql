-- ---------------------------------------------------------------------------
-- 0321 — feat(v6.6.3/M4b): Fonte API, etapa 3 — D9: os NÚMEROS de lançamento que a base Operação (robô) cita num
--        intervalo de liquidação, para a carga avulsa que estende o espelho de contas a 10/2022–12/2023.
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ — só UM objeto NOVO: a RPC `public.monde_sb_operacao_numeros(date, date)` (STABLE, SECURITY DEFINER,
--     service_role-only). Lê `raw.lancamentos_operacao` (o último upload do robô) e devolve os números DISTINTOS
--     (`btrim`) de lançamento com `liquidacao` em `[p_de, p_ate)`, mais o total. Só números (D6): nenhum nome,
--     descrição, valor ou venda sai.
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: função nova, ninguém a chama ainda (o chamador é o modo
--     `contas-anterior` da rota de ingestão, desta versão). Nenhuma tabela, coluna, view, função ou dado pré-existente é
--     alterado; nada é escrito.
--   • POR QUE SEM `app.exigir_acesso`: RPC de máquina, chamada só pela rota de ingestão com service_role — a mesma classe
--     de `monde_ct_*` (0313) e `monde_sb_*` (0319/0320). Proteção = GRANT (REVOKE de PUBLIC/anon/authenticated).
--   • ERROS: `22023` nomeado (`INTERVALO_INVALIDO`) para intervalo nulo, invertido ou maior que 3 anos — cita só o
--     limite, nunca conteúdo.
--   • DOWN (manual, destrutivo — comentário `--`):
--       DROP FUNCTION public.monde_sb_operacao_numeros(date, date);
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.monde_sb_operacao_numeros(p_de date, p_ate date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  IF p_de IS NULL OR p_ate IS NULL OR p_ate <= p_de OR p_ate > p_de + interval '3 years' THEN
    RAISE EXCEPTION 'INTERVALO_INVALIDO: p_de < p_ate e no maximo 3 anos' USING ERRCODE = '22023';
  END IF;

  RETURN (
    WITH n AS (
      SELECT DISTINCT btrim(o.lancamento_numero) AS numero
        FROM raw.lancamentos_operacao o
       WHERE o.liquidacao >= p_de
         AND o.liquidacao <  p_ate
         AND btrim(COALESCE(o.lancamento_numero, '')) <> ''
    )
    SELECT jsonb_build_object(
      'numeros', COALESCE(jsonb_agg(n.numero ORDER BY n.numero), '[]'::jsonb),
      'total',   count(*)
    )
    FROM n
  );
END;
$fn$;

REVOKE EXECUTE ON FUNCTION public.monde_sb_operacao_numeros(date, date) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_operacao_numeros(date, date) TO service_role;
COMMENT ON FUNCTION public.monde_sb_operacao_numeros(date, date) IS
  'v6.6.3 (D9): numeros distintos (btrim) de lancamento da base Operacao (raw.lancamentos_operacao, ultimo upload do robo) com liquidacao em [p_de, p_ate). {numeros:[text], total}. Intervalo nulo, invertido ou > 3 anos => 22023. D6: so numeros. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';
