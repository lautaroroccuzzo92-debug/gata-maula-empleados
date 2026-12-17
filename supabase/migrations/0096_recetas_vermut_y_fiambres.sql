-- Gata Maula: carga en Recetas los vermuts (medidas, botellas para tomar en el local y botellas para llevar) y los fiambres y quesos
-- que se venden en Postberry (los vendidos en los ultimos 60 dias), con el mismo costeo que el resto de las recetas.
--   * Nombre = el de Postberry. Precio en la carta = el ultimo precio cobrado en Postberry. El vermut sale del vinculo de stock de
--     ese producto (pantalla Descuento de stock); si no tiene vinculo, del insumo de nombre mas parecido.
--   * MEDIDA: la parte de la botella que lleva el vaso (ml de la medida del vermut en la app / ml que trae la botella)
--     + 1 "HIELO + SODA POR MEDIDA" ($830) + 5,83 g de "FRUTA PARA VERMUT" ($70). Margen 30% (35% en los que el PPTO tiene 35%).
--   * BOTELLA PARA TOMAR EN EL LOCAL: 1 botella + 1 soda de 1.250 cc + 600 g de hielo (bolsa de 10 kg a $7.500) + 150 g de fruta. Margen 40%.
--   * BOTELLA PARA LLEVAR: 1 botella + 1 packaging ($270). Margen 30%.
--   * FIAMBRES Y QUESOS (por kilo): 1 kg + 1 packaging ($270). Margen 45% en cocidos, mortadela y lomo a las finas hierbas; 35% el resto.
--   * Se crean 4 insumos nuevos (solo para costear, no entran al stock): HIELO + SODA POR MEDIDA, HIELO (POR KG), FRUTA PARA VERMUT
--     y PACKAGING PARA LLEVAR. Sus precios se cambian en Insumos y precios y las recetas se recalculan solas.
--   * SOLO SUMA: no toca recetas que ya existen, ni el stock, ni los vinculos de Postberry, ni el costo teorico.
--     Si una receta con el mismo nombre y categoria ya existe, no la vuelve a crear (se puede correr mas de una vez).
-- Correr UNA vez en el SQL Editor y mandar el resultado.

do $$
declare
  v_hielo_ref record;
  v_hs uuid; v_hielo_kg uuid; v_fruta uuid; v_pack uuid; v_soda uuid;
  r record; v_rec uuid; v_ml numeric; v_frac numeric;
begin
  perform set_config('app.sin_historial', 'on', true);

  -- ============================================================ insumos para costear
  select grupo, subcategoria into v_hielo_ref from public.insumos where nombre = 'HIELO' limit 1;

  insert into public.insumos (nombre, grupo, subcategoria, precio_costo_kg, unidad_medida, origen_alta)
  select 'HIELO + SODA POR MEDIDA', v_hielo_ref.grupo, v_hielo_ref.subcategoria, 830, 'unidad', 'manual'
   where not exists (select 1 from public.insumos where nombre = 'HIELO + SODA POR MEDIDA');
  insert into public.insumos (nombre, grupo, subcategoria, precio_costo_kg, unidad_medida, origen_alta)
  select 'HIELO (POR KG)', v_hielo_ref.grupo, v_hielo_ref.subcategoria, 750, 'kg', 'manual'
   where not exists (select 1 from public.insumos where nombre = 'HIELO (POR KG)');
  insert into public.insumos (nombre, grupo, subcategoria, precio_costo_kg, unidad_medida, origen_alta)
  select 'PACKAGING PARA LLEVAR', v_hielo_ref.grupo, v_hielo_ref.subcategoria, 270, 'unidad', 'manual'
   where not exists (select 1 from public.insumos where nombre = 'PACKAGING PARA LLEVAR');
  insert into public.insumos (nombre, grupo, subcategoria, precio_costo_kg, unidad_medida, origen_alta)
  select 'FRUTA PARA VERMUT', 'cocina', 'cocina', 12000, 'kg', 'manual'
   where not exists (select 1 from public.insumos where nombre = 'FRUTA PARA VERMUT');

  select id into v_hs from public.insumos where nombre = 'HIELO + SODA POR MEDIDA' limit 1;
  select id into v_hielo_kg from public.insumos where nombre = 'HIELO (POR KG)' limit 1;
  select id into v_pack from public.insumos where nombre = 'PACKAGING PARA LLEVAR' limit 1;
  select id into v_fruta from public.insumos where nombre = 'FRUTA PARA VERMUT' limit 1;
  select id into v_soda from public.insumos where nombre = 'SODA DEL CIELO X 1,250 CC' limit 1;

  -- ============================================================ productos de Postberry -> recetas
  for r in
    with prods as (
      select distinct on (l.producto) l.producto, l.familia, l.precio_unit as precio, public.normalizar_texto(l.producto) as nom
        from public.pos_lineas l
       where l.fecha >= now() - interval '60 days' and not l.anulado and l.precio_unit > 0
       order by l.producto, l.fecha desc
    ), clas as (
      select p.*,
        case
          when p.nom in ('GATA COIN', 'HAPPY HOUR X3 GM', 'SIFONCITO DE SODA') then null
          when p.nom ~ '^MEDIDD?A ' or p.nom ~ '^GM +MEDIDA' then 'Vermut - Medida'
          when p.familia = 'VERMOUTH' and (p.nom ~ '(SODA|SIFON|HIELO|CITRIC)' or p.nom like '%PINGUINO%') then 'Vermut - Botellas para consumo en el local'
          when p.familia = 'VERMOUTH' then 'Vermut - Botellas para llevar'
          when p.familia in ('FIAMBRES', 'QUESOS') then 'Fiambres y quesos'
        end as categoria
        from prods p
    )
    select c.*,
      coalesce(
        -- el vermut / fiambre del vinculo de stock (sin la soda ni la gaseosa)
        (select v.insumo_id from public.pos_vinculo v join public.insumos i on i.id = v.insumo_id
          where v.producto = c.producto and i.nombre !~* '^(SODA|PEPSI|HIELO)' order by v.valor desc limit 1),
        -- productos sin vinculo cuyo nombre no coincide con el insumo
        case when c.nom like 'MALA MARIA%TORINO%' then (select id from public.insumos where nombre = 'MALA MARIA VERMUT ESTILO ITALIANO' limit 1)
             when c.nom like 'SYRAH SIN APURO%' then (select id from public.insumos where nombre = 'SIN APURO VERMUT SYRAH' limit 1)
             when c.nom like '%CROTTIN%' then (select id from public.insumos where nombre ilike '%crottin%' and not es_preparacion order by precio_costo_kg desc limit 1) end,
        case when c.categoria = 'Fiambres y quesos' then public._pos_match_insumo(c.producto, array['fiambres', 'quesos'])
             else public._pos_match_insumo(c.producto, array['vermut', 'cerveza y sin alcohol']) end
      ) as insumo_id,
      (select v.valor from public.pos_vinculo v join public.insumos i on i.id = v.insumo_id
        where v.producto = c.producto and v.modo = 'ml' and i.nombre !~* '^SODA' limit 1) as ml_vinculo
      from clas c
     where c.categoria is not null
       and not exists (select 1 from public.recetas x where x.nombre_producto = c.producto and x.categoria_carta = c.categoria)
  loop
    insert into public.recetas (nombre_producto, categoria_carta, tipo, merma_pct, margen_objetivo, precio_venta_sugerido, creada_por_cocina)
    values (r.producto, r.categoria, 'plato', 0,
            case when r.categoria = 'Vermut - Medida' then (case when r.nom ~ '(SYRAH|ISABELLA|VIARAVA|SALVA GARCIA|SABADO|ROCAMADRE|ROCA MADRE|JOLGORIO)' then 35 else 30 end)
                 when r.categoria = 'Vermut - Botellas para consumo en el local' then 40
                 when r.categoria = 'Vermut - Botellas para llevar' then 30
                 else (case when r.nom ~ '(COCIDO|MORTADEL|FINAS HIERBAS)' then 45 else 35 end) end,
            r.precio, false)
    returning id into v_rec;

    if r.insumo_id is not null then
      select coalesce(nullif(ml_por_unidad, 0), 750) as ml_u, coalesce(r.ml_vinculo, ml_medida, 90) as ml_m into v_ml, v_frac
        from public.insumos where id = r.insumo_id;
      -- v_ml = ml que trae 1 unidad; v_frac = ml del vaso (o los ml del vinculo, ej. pinguino 740 ml)
      insert into public.receta_insumos (receta_id, insumo_id, cantidad, tipo_medida)
      values (v_rec, r.insumo_id,
              case when r.categoria = 'Vermut - Medida' then round(v_frac / v_ml, 6)
                   when r.categoria = 'Vermut - Botellas para consumo en el local' and r.ml_vinculo is not null then round(r.ml_vinculo / v_ml, 6)
                   when r.categoria = 'Fiambres y quesos' then 1000
                   else 1 end,
              case when r.categoria = 'Fiambres y quesos' then 'gramos'::tipo_medida_receta else 'unidad'::tipo_medida_receta end);
    end if;

    if r.categoria = 'Vermut - Medida' then
      insert into public.receta_insumos (receta_id, insumo_id, cantidad, tipo_medida) values
        (v_rec, v_hs, 1, 'unidad'), (v_rec, v_fruta, 5.833333, 'gramos');
      -- el fernet sin alcohol lleva su gaseosa (sale del vinculo de stock)
      insert into public.receta_insumos (receta_id, insumo_id, cantidad, tipo_medida)
      select v_rec, v.insumo_id, v.valor, 'unidad' from public.pos_vinculo v join public.insumos i on i.id = v.insumo_id
       where v.producto = r.producto and i.nombre ~* '^PEPSI' and v.modo = 'unidad';
    elsif r.categoria = 'Vermut - Botellas para consumo en el local' then
      insert into public.receta_insumos (receta_id, insumo_id, cantidad, tipo_medida) values
        (v_rec, v_hielo_kg, 600, 'gramos'), (v_rec, v_fruta, 150, 'gramos');
      if v_soda is not null then
        insert into public.receta_insumos (receta_id, insumo_id, cantidad, tipo_medida) values (v_rec, v_soda, 1, 'unidad');
      end if;
    else
      insert into public.receta_insumos (receta_id, insumo_id, cantidad, tipo_medida) values (v_rec, v_pack, 1, 'unidad');
    end if;

    -- costo variable con la misma cuenta que la app (unidad x precio; gramos / 1000 x precio)
    update public.recetas set costo_total_calculado = (
      select round(coalesce(sum(case when ri.tipo_medida = 'unidad' then ri.cantidad * i.precio_costo_kg
                                     else ri.cantidad / 1000 * i.precio_costo_kg end), 0), 2)
        from public.receta_insumos ri join public.insumos i on i.id = ri.insumo_id where ri.receta_id = v_rec)
     where id = v_rec;
  end loop;
end
$$;

-- resultado: cuantas quedaron por categoria y cuales hay que revisar (sin vermut / fiambre, o con precio $0)
select 1 as orden, r.categoria_carta as categoria, count(*)::text as detalle
  from public.recetas r where r.categoria_carta like 'Vermut - %' or r.categoria_carta = 'Fiambres y quesos'
 group by r.categoria_carta
union all
select 2, 'REVISAR: ' || r.categoria_carta, r.nombre_producto || case when ri.id is null then ' (no se encontro el vermut o fiambre: agregarlo a mano)' else ' (' || trim(coalesce(i.marca || ' ', '') || i.nombre) || ' tiene precio $0)' end
  from public.recetas r
  left join public.receta_insumos ri on ri.receta_id = r.id and ri.insumo_id not in (select id from public.insumos where nombre in ('HIELO + SODA POR MEDIDA', 'HIELO (POR KG)', 'PACKAGING PARA LLEVAR', 'FRUTA PARA VERMUT', 'SODA DEL CIELO X 1,250 CC') or nombre ~* '^PEPSI')
  left join public.insumos i on i.id = ri.insumo_id
 where (r.categoria_carta like 'Vermut - %' or r.categoria_carta = 'Fiambres y quesos')
   and (ri.id is null or coalesce(i.precio_costo_kg, 0) = 0)
 order by 1, 2, 3;
