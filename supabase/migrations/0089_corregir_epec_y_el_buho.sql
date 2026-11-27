-- Gata Maula: correcciones de datos del 27/11.
--   1) EPEC: se borra el pago mal cargado de $8.837.415 (era un error de tipeo; el de $70.000 se deja porque es real).
--      Las dos facturas de EPEC (0007-13970753 por $353.539 y 0007-13970521 por $518.482) quedan PAGADAS por banco el 27/11:
--      el gasto pasa de "no clasificado" a LUZ y cada pago se anota como PAGO DEUDA PROVEEDORES (asi no se cuenta dos veces).
--   2) El Buho: se borra la carga duplicada que quedo con la fecha 2025-11-26 ($410.562, error de año). Queda la del 2026-11-25.
--      Se borra del calendario, de Egresos y del detalle, y se resta del stock lo que habia sumado esa copia.
-- ANTES de correrla: bajar una copia de seguridad (Ajustes > Copia de seguridad).
-- Correr UNA vez en el SQL Editor y mandar el resultado. Es seguro correrlo mas de una vez.

drop table if exists _res89;
create temp table _res89 (orden serial, seccion text, detalle text, cantidad text);

do $$
declare
  v_epec uuid; v_buho uuid; v_admin uuid; r record; fi record; n int; v_comp uuid; v_gp numeric; v_u text; x numeric; n_it int := 0; v_otra boolean;
begin
  perform set_config('app.sin_conciliar', '1', true);
  select id into v_admin from public.usuarios where rol = 'admin' and activo order by created_at limit 1;

  -- ------------------------------------------------------------ 1) EPEC
  select id into v_epec from public.proveedores where public.normalizar_texto(nombre) = 'EPEC' limit 1;
  if v_epec is null then
    insert into _res89 (seccion, detalle, cantidad) values ('EPEC', 'NO ENCONTRE el proveedor EPEC', '0');
  else
    delete from public.ingresos_egresos
     where proveedor_id = v_epec and fecha = date '2026-11-27' and forma = 'egreso_banco' and monto = 8837415 and lower(concepto) = 'luz';
    get diagnostics n = row_count;
    insert into _res89 (seccion, detalle, cantidad) values ('EPEC', 'pago mal cargado de $8.837.415 borrado', n::text);

    n := 0;
    for r in
      select e.id, e.monto, e.comprobante_id, e.factura_numero, e.fecha
        from public.ingresos_egresos e
       where e.proveedor_id = v_epec and e.forma = 'deuda_proveedores' and e.estado_pago = 'pendiente'
         and e.factura_numero in ('0007-13970753', '0007-13970521')
    loop
      update public.calendario_pagos set pagado = true, fecha_pago = date '2026-11-27', medio_pago = 'banco',
             nota = trim(coalesce(nota || ' · ', '') || 'Pagada por banco el 27/11')
       where egreso_id = r.id or (r.comprobante_id is not null and comprobante_id = r.comprobante_id);
      update public.ingresos_egresos set concepto = 'LUZ', estado_pago = 'pagado', fecha_pago = date '2026-11-27' where id = r.id;
      insert into public.ingresos_egresos (fecha, proveedor_id, concepto, factura_numero, monto, forma, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones)
        values (date '2026-11-27', v_epec, 'PAGO DEUDA PROVEEDORES', r.factura_numero, r.monto, 'egreso_banco', 'pagado', 'banco', date '2026-11-27', 'manual', v_admin,
                'Pago de LUZ del ' || r.fecha::text);
      n := n + 1;
    end loop;
    insert into _res89 (seccion, detalle, cantidad) values ('EPEC', 'facturas pagadas por banco el 27/11 y pasadas a LUZ', n::text);
  end if;

  -- ------------------------------------------------------------ 2) El Buho: carga duplicada con año 2025
  select id into v_buho from public.proveedores where public.normalizar_texto(nombre) = 'EL BUHO' limit 1;
  if v_buho is null then
    insert into _res89 (seccion, detalle, cantidad) values ('EL BUHO', 'NO ENCONTRE el proveedor El Buho', '0');
  else
    select exists (select 1 from public.ingresos_egresos where proveedor_id = v_buho and fecha = date '2026-11-25' and monto = 410562 and forma = 'deuda_proveedores') into v_otra;
    if not v_otra then
      insert into _res89 (seccion, detalle, cantidad) values ('EL BUHO', 'no encontre la carga correcta de 2026-11-25: no se borro nada', '0');
    else
      for r in select id, comprobante_id from public.ingresos_egresos
                where proveedor_id = v_buho and fecha = date '2025-11-26' and monto = 410562 and forma = 'deuda_proveedores'
      loop
        if r.comprobante_id is not null then
          for fi in select * from public.factura_items where comprobante_id = r.comprobante_id and insumo_id is not null and coalesce(cantidad, 0) > 0 loop
            select i.gramos_paquete, coalesce(st.unidad, i.unidad_medida) into v_gp, v_u
              from public.insumos i join public.stock st on st.insumo_id = i.id where i.id = fi.insumo_id;
            if v_u is null then continue; end if;
            x := case when fi.unidad = 'unid' and coalesce(v_gp, 0) > 0 and v_u = 'kg' then round(fi.cantidad * v_gp / 1000, 3) else fi.cantidad end;
            update public.stock set cantidad_actual = greatest(cantidad_actual - x, 0), ultima_actualizacion = now() where insumo_id = fi.insumo_id;
            insert into public.movimientos_stock (insumo_id, tipo, cantidad, origen, usuario_id) values (fi.insumo_id, 'ajuste', -x, 'manual', v_admin);
            n_it := n_it + 1;
          end loop;
          delete from public.calendario_pagos where comprobante_id = r.comprobante_id or egreso_id = r.id;
          delete from public.factura_items where comprobante_id = r.comprobante_id;
          delete from public.ingresos_egresos where comprobante_id = r.comprobante_id;
        else
          delete from public.calendario_pagos where egreso_id = r.id;
          delete from public.ingresos_egresos where id = r.id;
        end if;
      end loop;
      insert into _res89 (seccion, detalle, cantidad) values ('EL BUHO', 'carga duplicada de 2025 borrada; productos del stock restados', n_it::text);
    end if;
  end if;
end
$$;

-- resultado: EPEC y El Buho como quedaron
select x.seccion, x.detalle, x.cantidad
  from (
    select orden, seccion, detalle, cantidad from _res89
    union all
    select 1000 + row_number() over (order by e.fecha desc, e.created_at desc), 'EPEC: COMO QUEDO',
           e.fecha::text || ' · ' || coalesce(e.factura_numero, 's/n') || ' · ' || e.concepto || ' · ' || e.forma || '/' || e.estado_pago::text, round(e.monto)::text
      from public.ingresos_egresos e join public.proveedores p on p.id = e.proveedor_id
     where public.normalizar_texto(p.nombre) = 'EPEC' and e.fecha >= date '2026-10-01'
    union all
    select 2000 + row_number() over (order by e.fecha desc), 'EL BUHO: COMO QUEDO',
           e.fecha::text || ' · ' || e.concepto || ' · ' || e.forma || '/' || e.estado_pago::text, round(e.monto)::text
      from public.ingresos_egresos e join public.proveedores p on p.id = e.proveedor_id
     where public.normalizar_texto(p.nombre) = 'EL BUHO' and e.fecha >= date '2025-11-01' and e.monto = 410562
  ) x
 order by x.orden;
