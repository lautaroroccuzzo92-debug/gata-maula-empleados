-- SOLO MIRA. Busca de donde salen los 8 millones: los movimientos mas grandes de los ultimos meses (cualquier proveedor o sin proveedor)
-- y cuanto suma el concepto LUZ en cada mes.
select 'MOVIMIENTO GRANDE' as que, e.fecha::text as cuando, coalesce(p.nombre, '(sin proveedor)') as proveedor, e.concepto,
       e.forma || ' / ' || e.estado_pago::text as forma_y_estado, round(e.monto) as monto,
       coalesce(e.lote_importacion, '') || case when e.comprobante_id is not null then ' factura con detalle' else ' cargado a mano o importado' end as nota
  from public.ingresos_egresos e left join public.proveedores p on p.id = e.proveedor_id
 where e.fecha >= date '2026-09-01' and e.monto >= 3000000
union all
select 'LUZ POR MES', to_char(date_trunc('month', e.fecha), 'YYYY-MM'), count(*)::text || ' movimientos', 'LUZ', '', round(sum(e.monto)), ''
  from public.ingresos_egresos e
 where upper(trim(e.concepto)) = 'LUZ' and e.fecha >= date '2026-08-01'
 group by date_trunc('month', e.fecha)
order by 1, 6 desc;
