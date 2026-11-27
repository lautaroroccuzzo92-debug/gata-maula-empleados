-- SOLO MIRA. Como llegaron mostaza antigua, cherry confitados y relish a miles de kilos:
-- los ultimos movimientos de esos tres productos (conteos de stock, lotes de produccion, ingresos por factura).
select * from (
  select (m.fecha at time zone 'America/Argentina/Buenos_Aires')::text as cuando,
         trim(coalesce(i.marca || ' ', '') || i.nombre) as producto,
         'conteo/ajuste/factura: ' || m.tipo::text as que,
         m.cantidad as cantidad, u.nombre as quien, m.origen::text as detalle
    from public.movimientos_stock m
    join public.insumos i on i.id = m.insumo_id
    left join public.usuarios u on u.id = m.usuario_id
   where public.normalizar_texto(trim(coalesce(i.marca || ' ', '') || i.nombre)) similar to '(%MOSTAZA ANTIGUA%|CHERRY CONFITADOS%|RELISH%)'
  union all
  select (pm.created_at at time zone 'America/Argentina/Buenos_Aires')::text,
         trim(coalesce(i.marca || ' ', '') || i.nombre),
         'lote de produccion: ' || pm.tipo,
         pm.cantidad,
         l.producido_por,
         'elaborado ' || l.elaborado_el || ' · cargado como ' || coalesce(l.unidad_ingreso, '?') || ' · estado ' || l.estado
    from public.produccion_movimientos pm
    join public.insumos i on i.id = pm.insumo_id
    join public.produccion_lotes l on l.id = pm.lote_id
   where public.normalizar_texto(trim(coalesce(i.marca || ' ', '') || i.nombre)) similar to '(%MOSTAZA ANTIGUA%|CHERRY CONFITADOS%|RELISH%)'
) x
order by cuando desc
limit 60;
