-- SOLO MIRA. Cuanto se fue a "GASTOS DIARIOS NO CLASIFICADOS" en los ultimos 90 dias, por proveedor,
-- y que decia la descripcion de lo que se compro (para ver que conceptos faltan en la factura).
select coalesce(pr.nombre, '(sin proveedor)') as proveedor, count(distinct e.id) as movimientos, round(sum(e.monto)) as total,
       (select string_agg(distinct left(fi.descripcion, 40), ' | ')
          from public.factura_items fi where fi.comprobante_id = any (array_agg(distinct e.comprobante_id)) and fi.insumo_id is null) as que_se_compro
  from public.ingresos_egresos e
  left join public.proveedores pr on pr.id = e.proveedor_id
 where e.concepto = 'GASTOS DIARIOS NO CLASIFICADOS' and e.fecha >= (public.hoy_ar() - 90) and e.monto > 0
 group by pr.nombre
 order by sum(e.monto) desc
 limit 40;
