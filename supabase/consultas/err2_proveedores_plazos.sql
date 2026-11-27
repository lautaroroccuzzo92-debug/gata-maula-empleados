-- SOLO MIRA. Proveedores con su plazo de pago actual (dias hasta el vencimiento), para que me digas cuales estan mal.
-- Ordenados por cuanto se les compro en los ultimos 120 dias.
select p.nombre as proveedor,
       p.plazo_pago_dias as plazo_actual_dias,
       case p.pago_semanal_dia when 2 then 'martes' when 4 then 'jueves' when null then null else p.pago_semanal_dia::text end as pago_semanal,
       p.descuento_efectivo_pct as dto_efectivo,
       count(e.id) filter (where e.forma = 'deuda_proveedores') as deudas_120d,
       round(coalesce(sum(e.monto) filter (where e.forma = 'deuda_proveedores'), 0)) as total_120d,
       max(e.fecha) filter (where e.forma = 'deuda_proveedores') as ultima_deuda
  from public.proveedores p
  left join public.ingresos_egresos e on e.proveedor_id = p.id and e.fecha >= (public.hoy_ar() - 120)
 group by p.id, p.nombre, p.plazo_pago_dias, p.pago_semanal_dia, p.descuento_efectivo_pct
having count(e.id) > 0
 order by total_120d desc
 limit 100;
