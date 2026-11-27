-- SOLO MIRA. Que productos hacen que el stock valorizado de 55 millones: los 30 que mas pesan.
-- (valor = cantidad x precio por kilo x peso del paquete, si cuenta por unidad, x IVA del rubro)
select trim(coalesce(i.marca || ' ', '') || i.nombre) as producto, i.subcategoria::text as rubro, s.unidad,
       s.cantidad_actual as cantidad, round(i.precio_costo_kg) as precio_kg, i.gramos_paquete as g_paquete, i.stock_iva as iva_cargado,
       round(greatest(s.cantidad_actual, 0) * coalesce(i.precio_costo_kg, 0)
             * (case when coalesce(s.unidad, i.unidad_medida) = 'unidad' and coalesce(i.gramos_paquete, 0) > 0 then i.gramos_paquete / 1000.0 else 1 end)
             * coalesce(i.stock_iva, case when i.subcategoria::text in ('vermut', 'fiambres', 'quesos') then 1.21 else 1.0 end)) as valor,
       i.es_preparacion as preparacion
  from public.stock s join public.insumos i on i.id = s.insumo_id
 order by valor desc
 limit 30;
