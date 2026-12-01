-- SOLO MIRA. ¿Ya estan anotados en Egresos los pagos del dia a Alex y Ulises (casuales)? Busca los gastos de personal de noviembre
-- de entre $15.000 y $25.000 (los montos que corresponden a un turno de 3 a 5 horas a $5.000 la hora).
select e.fecha, e.concepto, round(e.monto) as monto, e.forma || ' / ' || e.estado_pago::text as forma_y_estado,
       coalesce(pr.nombre, '(sin proveedor)') as proveedor, coalesce(e.observaciones, '') as observaciones
  from public.ingresos_egresos e left join public.proveedores pr on pr.id = e.proveedor_id
 where e.fecha between date '2026-11-01' and date '2026-11-30'
   and upper(e.concepto) like 'PERSONAL%'
   and e.monto between 15000 and 25000
 order by e.fecha, e.monto;
