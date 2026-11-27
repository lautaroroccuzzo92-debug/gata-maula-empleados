-- SOLO MIRA. Todo lo que se cargo en Egresos en los ultimos 3 dias (con el proveedor y el vencimiento que quedo),
-- para encontrar donde quedaron las facturas de EPEC de diciembre.
select (e.created_at at time zone 'America/Argentina/Buenos_Aires')::text as cargado,
       coalesce(p.nombre, '(sin proveedor)') as proveedor, e.fecha, e.factura_numero as factura, e.concepto,
       e.forma || ' / ' || e.estado_pago::text as forma_y_estado, round(e.monto) as monto,
       e.fecha_vencimiento::text as vence_en_la_factura,
       (select string_agg(distinct c.fecha_vencimiento::text, ', ') from public.calendario_pagos c where c.egreso_id = e.id or (e.comprobante_id is not null and c.comprobante_id = e.comprobante_id)) as vence_en_calendario
  from public.ingresos_egresos e
  left join public.proveedores p on p.id = e.proveedor_id
 where e.created_at >= now() - interval '3 days'
 order by e.created_at desc
 limit 80;
