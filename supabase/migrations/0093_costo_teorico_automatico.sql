-- Gata Maula: costo teorico automatico (lo que DEBERIA haber costado la mercaderia segun lo que se vendio).
--   * Por cada producto vendido en Postberry: cantidad x costo de una porcion. El costo sale de la receta del plato (pos_receta)
--     y/o del vinculo con el stock (pos_vinculo: botella, medida, ml). No se cuentan descartables ni limpieza (no son mercaderia).
--   * Precios: los de ese mes (si despues entro una factura con otro precio, el mes cerrado no cambia). Con IVA en vermut,
--     fiambres y quesos, igual que el stock valorizado.
--   * Un producto con costo mayor que su precio de venta, o menor al 3%, es casi seguro un error de carga: NO se cuenta y
--     queda en la lista "para revisar". Los que se regalan (precio menor a $100) si suman su costo.
--   * El porcentaje es costo / ventas de los productos que se pudieron calcular (la "cobertura" dice cuanto de la venta es).
--   * Un producto marcado costo_aparte (ej. una promo que se canjea despues con otro producto) suma su venta con costo 0.
-- Solo el administrador. Correr UNA vez en el SQL Editor. Es seguro correrlo mas de una vez.

alter table public.pos_producto add column if not exists costo_aparte boolean not null default false;

create or replace function public._costo_teorico_mes(p_mes date)
returns jsonb
language sql stable security definer set search_path = public as $$
  with cfg as (
    select coalesce((select valor::numeric from pos_config where clave = 'merma_medida_pct'), 0) as merma,
           greatest(coalesce((select valor::numeric from pos_config where clave = 'medidas_por_soda'), 3), 1) as msoda,
           (select valor::uuid from pos_config where clave = 'insumo_soda') as soda,
           ((p_mes + interval '1 month')::timestamp at time zone 'America/Argentina/Buenos_Aires') as corte
  ), ins as (
    select i.id, trim(coalesce(i.marca || ' ', '') || i.nombre) as nom, i.ml_por_unidad, i.ml_medida, i.subcategoria::text as sub,
           case when i.gramos_paquete > 0 and exists (select 1 from stock st where st.insumo_id = i.id and st.unidad = 'unidad') then i.gramos_paquete / 1000.0 else 1 end as paq,
           coalesce(h.precio_anterior, i.precio_costo_kg, 0)
             * coalesce(i.stock_iva, case when i.subcategoria::text in ('vermut', 'fiambres', 'quesos') then 1.21 else 1.0 end) as precio
      from insumos i
      cross join cfg
      left join lateral (select x.precio_anterior from historial_precios x
                          where x.insumo_id = i.id and x.origen = 'factura' and x.precio_anterior > 0 and x.fecha >= cfg.corte
                          order by x.fecha limit 1) h on true
  ), rec as (
    select ri.receta_id, sum(case when ri.tipo_medida::text = 'unidad' then ri.cantidad else ri.cantidad / 1000.0 end * ins.precio) as costo
      from receta_insumos ri join ins on ins.id = ri.insumo_id
     where coalesce(ins.sub, '') not in ('descartables', 'limpieza')
     group by 1
  ), vin as (
    select v.producto,
           sum(case v.modo when 'unidad' then v.valor * ins.precio * ins.paq
                           when 'ml' then v.valor / nullif(ins.ml_por_unidad, 0) * ins.precio
                           else v.valor * ins.ml_medida * (1 + cfg.merma / 100) / nullif(ins.ml_por_unidad, 0) * ins.precio end
               + case when v.lleva_soda then v.valor / cfg.msoda * coalesce((select s.precio from ins s where s.id = cfg.soda), 0) else 0 end) as costo,
           string_agg(trim(to_char(v.valor, 'FM999990.##'), '.') || ' ' || v.modo || ' de ' || ins.nom, ' + ' order by v.id) as como
      from pos_vinculo v join ins on ins.id = v.insumo_id cross join cfg
     group by 1
  ), vt as (
    select producto, sum(coalesce(cantidad, 0)) as u,
           sum(coalesce(neto, 0) + coalesce(impuestos, 0) - coalesce(descuentos, 0)) as venta
      from pos_lineas
     where not anulado and (fecha - interval '6 hours')::date >= p_mes and (fecha - interval '6 hours')::date < (p_mes + interval '1 month')::date
     group by 1
  ), p as (
    select vt.producto, vt.u, vt.venta, vt.venta / nullif(vt.u, 0) as precio_u,
           coalesce(rec.costo, 0) + coalesce(vin.costo, 0) as costo_u,
           nullif(concat_ws(' + ', case when pr.receta_id is not null then 'receta ' || r.nombre_producto end, vin.como), '') as como_base, pp.nota as nota_pp, coalesce(pp.costo_aparte, false) as aparte
      from vt
      left join pos_receta pr on pr.producto = vt.producto
      left join recetas r on r.id = pr.receta_id
      left join rec on rec.receta_id = pr.receta_id
      left join vin on vin.producto = vt.producto
      left join pos_producto pp on pp.producto = vt.producto
  ), c as (
    select p.*, case when aparte then 'ok' when costo_u <= 0 then 'sin_costo'
                     when coalesce(precio_u, 0) >= 100 and (costo_u > precio_u or costo_u < precio_u * 0.03) then 'revisar'
                     else 'ok' end as estado
      from p
  )
  select jsonb_build_object(
    'mes', to_char(p_mes, 'YYYY-MM'),
    'venta_total', round(coalesce(sum(venta), 0)),
    'venta_calculada', round(coalesce(sum(venta) filter (where estado = 'ok'), 0)),
    'costo', round(coalesce(sum(u * costo_u) filter (where estado = 'ok'), 0)),
    'pct', round(coalesce(sum(u * costo_u) filter (where estado = 'ok') / nullif(sum(venta) filter (where estado = 'ok'), 0), 0), 4),
    'cobertura', round(coalesce(sum(venta) filter (where estado = 'ok') / nullif(sum(venta), 0), 0), 4),
    'productos', coalesce(jsonb_agg(jsonb_build_object('producto', producto, 'unidades', round(u, 1), 'precio', round(precio_u),
                   'costo', round(costo_u), 'como', coalesce(como_base, case when aparte then nota_pp end), 'estado', estado) order by venta desc) filter (where venta > 0 or costo_u > 0), '[]'::jsonb))
    from c
$$;
revoke all on function public._costo_teorico_mes(date) from public, anon, authenticated;

create or replace function public.eerr_costo_teorico(p_desde date, p_hasta date)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if coalesce(public.rol_actual()::text, '') <> 'admin' then raise exception 'Sin permiso'; end if;
  return coalesce((
    select jsonb_agg(public._costo_teorico_mes(m.mes) order by m.mes)
      from (select distinct date_trunc('month', fecha - interval '6 hours')::date as mes from pos_lineas
             where not anulado and (fecha - interval '6 hours')::date between p_desde and p_hasta) m
  ), '[]'::jsonb);
end;
$$;
revoke all on function public.eerr_costo_teorico(date, date) from public, anon;
grant execute on function public.eerr_costo_teorico(date, date) to authenticated;

-- Control: el mes de noviembre, y los vinculos cargados como "medida" con un numero que parece ser ml
select (x->>'mes') as mes, (x->>'pct') as costo_teorico, (x->>'cobertura') as cobertura,
       (select count(*) from jsonb_array_elements(x->'productos') p where p->>'estado' = 'revisar') as para_revisar,
       (select string_agg(v.producto || ' (' || v.valor || ')', '; ') from public.pos_vinculo v where v.modo = 'medida' and v.valor > 20) as medidas_mal_cargadas
  from (select public._costo_teorico_mes('2026-11-01') as x) q;
