-- Gata Maula: la luz y los impuestos cuentan en el Estado de resultados en el MES EN QUE SE PAGAN.
--   * Vale para lo cargado en la app como deuda (LUZ, IVA, cargas sociales, autonomos, ganancias, ingresos brutos,
--     contribucion municipal, debito y credito). Mientras esta pendiente de pago no cuenta.
--   * Lo importado de las planillas (lote_importacion) queda como esta en el Excel.
--   * El resto de los gastos (mercaderia, etc.) no cambia: cuenta en el mes en que se carga.
-- Correr UNA vez en el SQL Editor. Es seguro correrlo mas de una vez.

create or replace function public.eerr_base(p_desde date, p_hasta date)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v jsonb;
begin
  if public.rol_actual() <> 'admin' then
    raise exception 'Sin permiso';
  end if;
  with c as (
    select date_trunc('month', fecha)::date as mes,
           sum(tarjeta_credito) as tc, sum(tarjeta_debito) as td, sum(transferencia) as tr,
           sum(qr_posnet) as qp, sum(qr_mercado_pago) as mp, sum(efectivo) as efe,
           sum(coalesce(monto_fiscal, tarjeta_credito + tarjeta_debito + transferencia + qr_posnet)) as fiscal
      from public.caja_diaria where fecha between p_desde and p_hasta group by 1
  ), x as (
    select case
             when lote_importacion is null and forma in ('deuda_proveedores', 'otras_deudas')
                  and upper(trim(concepto)) in ('LUZ', 'IVA', 'CARGAS SOCIALES - APORTES Y CONTRIB.', 'AUTONOMOS', 'ANTICIPO GANANCIAS',
                                                'INGRESOS BRUTOS', 'CONTRIBUCION MUNICIPAL', 'IMPUESTO AL DEBITO Y CREDITO')
             then case when estado_pago = 'pendiente' then null else date_trunc('month', coalesce(fecha_pago, fecha))::date end
             else coalesce(to_date(lote_importacion || '-01', 'YYYY-MM-DD'), date_trunc('month', fecha)::date)
           end as mes,
           concepto, forma, monto
      from public.ingresos_egresos
     where forma is not null
  ), e as (
    select mes, concepto as c, forma as f, sum(monto) as t
      from x
     where mes between date_trunc('month', p_desde)::date and p_hasta
     group by 1, 2, 3
  ), d as (
    select date_trunc('month', fecha)::date as mes, sum(coalesce(valor_calculado, 0)) as t
      from public.desperdicio where fecha between p_desde and p_hasta group by 1
  ), m as (
    select mes from c union select mes from e union select mes from d
  )
  select jsonb_build_object('meses', coalesce(jsonb_agg(jsonb_build_object(
      'mes', to_char(m.mes, 'YYYY-MM'),
      'caja', coalesce((select to_jsonb(c) - 'mes' from c where c.mes = m.mes), '{}'::jsonb),
      'egresos', coalesce((select jsonb_agg(jsonb_build_object('c', e.c, 'f', e.f, 't', e.t)) from e where e.mes = m.mes), '[]'::jsonb),
      'desperdicios', coalesce((select d.t from d where d.mes = m.mes), 0)
    ) order by m.mes), '[]'::jsonb)) into v
  from m;
  return v;
end;
$$;
grant execute on function public.eerr_base(date, date) to authenticated;
