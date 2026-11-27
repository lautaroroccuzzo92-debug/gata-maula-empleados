-- SOLO MIRA. Todo lo de EPEC de los ultimos 60 dias: lo que hay en Egresos y lo que hay en el Calendario de pagos.
select 'EGRESO' as donde, e.fecha, e.factura_numero as factura, e.concepto, e.forma || ' / ' || e.estado_pago::text as forma_y_estado,
       round(e.monto) as monto, e.fecha_vencimiento::text as vencimiento,
       coalesce(e.medio_pago, '') || case when e.comprobante_id is not null then ' · factura con detalle' else ' · cargado a mano' end as nota
  from public.ingresos_egresos e join public.proveedores p on p.id = e.proveedor_id
 where public.normalizar_texto(p.nombre) = 'EPEC' and e.fecha >= (public.hoy_ar() - 60)
union all
select 'CALENDARIO', c.fecha_factura, c.nro_factura, c.concepto, case when c.pagado then 'pagado' else 'PENDIENTE' end,
       round(c.total), c.fecha_vencimiento::text, coalesce(c.medio_pago, '') || ' · origen ' || c.origen
  from public.calendario_pagos c join public.proveedores p on p.id = c.proveedor_id
 where public.normalizar_texto(p.nombre) = 'EPEC' and coalesce(c.fecha_factura, c.fecha_vencimiento) >= (public.hoy_ar() - 60)
order by 1, 2 desc nulls last;
