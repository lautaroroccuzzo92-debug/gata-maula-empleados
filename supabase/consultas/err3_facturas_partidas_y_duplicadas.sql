-- SOLO MIRA. Facturas del calendario con mas de una fila (mismo proveedor y mismo numero).
--   iguales  = las filas tienen el mismo total  -> parece una factura DUPLICADA
--   partidas = las filas tienen totales distintos -> parece una factura PARTIDA por concepto
select c.proveedor_texto as proveedor, c.nro_factura as numero, count(*) as filas,
       case when count(distinct c.total) = 1 then 'iguales (duplicada?)' else 'partidas por concepto' end as parece,
       string_agg(round(c.total)::text, ' + ' order by c.total desc) as totales,
       round(sum(c.total)) as suma,
       min(c.fecha_factura) as fecha_factura,
       count(*) filter (where c.pagado) as pagadas,
       count(*) filter (where not c.pagado) as pendientes
  from public.calendario_pagos c
 where coalesce(trim(c.nro_factura), '') <> ''
 group by c.proveedor_texto, c.nro_factura
having count(*) > 1
 order by min(c.fecha_factura) desc nulls last
 limit 100;
