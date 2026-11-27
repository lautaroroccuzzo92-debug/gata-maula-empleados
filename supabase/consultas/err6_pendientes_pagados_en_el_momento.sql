-- SOLO MIRA. Deudas pendientes de los proveedores que se pagan en el momento (Soderia del Cielo, Hielo CBA, Tweety Verduleria, Tehiler):
-- para decidir como dejarlas (pagadas en efectivo o por banco).
select e.id, e.fecha, pr.nombre as proveedor, e.concepto, e.factura_numero as factura, round(e.monto) as monto, e.forma, e.estado_pago
  from public.ingresos_egresos e
  join public.proveedores pr on pr.id = e.proveedor_id
 where e.forma = 'deuda_proveedores' and e.estado_pago = 'pendiente'
   and public.normalizar_texto(pr.nombre) in ('SODERIA DEL CIELO', 'HIELO CBA', 'TWEETY VERDULERIA', 'TEHILER')
 order by pr.nombre, e.fecha;
