-- 0101: pagos que anotan los chicos -> boletas del calendario
--   * se acepta hasta $500 de diferencia (Papu cobra $10 menos, los chicos redondean)
--   * cada boleta guarda con que pago se pago (calendario_pagos.pago_id)
--   * los pagos que no coinciden con ninguna boleta quedan en Alertas para que el admin elija
--   * si se edita un pago (se le pone el proveedor o se cambia el monto), se vuelve a buscar la boleta

alter table public.calendario_pagos add column if not exists pago_id uuid references public.ingresos_egresos(id) on delete set null;
alter table public.ingresos_egresos add column if not exists sin_boleta_ok boolean not null default false;

-- ============================================================ marcar boletas pagadas con un pago ya anotado
create or replace function public._calendario_aplicar_pago(p_egreso_id uuid, p_ids uuid[])
returns void
language plpgsql security definer set search_path = public as $$
declare
  e record; c record; v_tot numeric; v_pct numeric; v_dto boolean; v_desc_tot numeric; v_desc numeric; v_acum numeric := 0;
  v_n int; v_i int := 0; v_conc text; v_nro text;
begin
  select * into e from public.ingresos_egresos where id = p_egreso_id;
  select coalesce(sum(total), 0), count(*), max(nro_factura) into v_tot, v_n, v_nro
    from public.calendario_pagos where id = any(p_ids) and not pagado;
  if v_n = 0 then return; end if;
  select coalesce(max(pr.descuento_efectivo_pct), 0) into v_pct
    from public.calendario_pagos cp left join public.proveedores pr on pr.id = cp.proveedor_id where cp.id = any(p_ids);
  -- hubo descuento por efectivo si el pago esta mas cerca del total con descuento que del total
  v_dto := e.forma = 'egreso_efectivo' and v_pct > 0 and e.monto < v_tot
           and abs(v_tot * (1 - v_pct / 100) - e.monto) < abs(v_tot - e.monto);
  v_desc_tot := case when v_dto then v_tot - e.monto else 0 end;   -- el descuento cierra exacto con lo que se pago

  perform set_config('app.sin_conciliar', '1', true);
  for c in select * from public.calendario_pagos where id = any(p_ids) and not pagado order by fecha_vencimiento, fecha_factura, id loop
    v_i := v_i + 1;
    update public.calendario_pagos set pagado = true, fecha_pago = e.fecha, pago_id = e.id,
        medio_pago = case when e.forma = 'egreso_banco' then 'banco' else 'efectivo' end,
        nota = trim(coalesce(nota || ' · ', '') || 'Pagada con el pago anotado en Ingresos y egresos el ' || to_char(e.fecha, 'DD/MM')
               || ' ($' || translate(to_char(e.monto, 'FM999G999G990D00'), ',.', '.,') || ')' || case when v_dto then ' con ' || v_pct || '% de descuento por efectivo' else '' end)
      where id = c.id;
    if c.egreso_id is not null or c.comprobante_id is not null then
      update public.ingresos_egresos set estado_pago = 'pagado', fecha_pago = e.fecha
       where id = c.egreso_id or (c.comprobante_id is not null and comprobante_id = c.comprobante_id and forma = 'deuda_proveedores' and estado_pago = 'pendiente');
    end if;
    if v_dto then
      v_desc := case when v_i = v_n then v_desc_tot - v_acum else round(c.total * v_desc_tot / v_tot, 2) end;
      v_acum := v_acum + v_desc;
      select concepto into v_conc from public.ingresos_egresos where id = c.egreso_id;
      insert into public.ingresos_egresos (fecha, proveedor_id, concepto, factura_numero, monto, forma, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones, lote_importacion, nc_de_factura)
        values (e.fecha, c.proveedor_id, coalesce(v_conc, c.concepto), null, -v_desc, 'deuda_proveedores', 'pagado'::estado_pago_tipo, 'descuento por pago en efectivo', e.fecha,
                'manual', e.usuario_id, 'Descuento por pago en efectivo (' || v_pct || '%) factura ' || coalesce(c.nro_factura, 's/n'), to_char(e.fecha, 'YYYY-MM'), c.nro_factura);
    end if;
  end loop;

  if e.concepto is distinct from 'PAGO DEUDA PROVEEDORES' then
    update public.ingresos_egresos set concepto = 'PAGO DEUDA PROVEEDORES',
        observaciones = trim(coalesce(observaciones || ' | ', '') || 'Pago de ' || case when v_n > 1 or v_nro is null then 'boletas del calendario' else 'factura ' || v_nro end || ' (concepto que se habia cargado: ' || e.concepto || ')')
      where id = e.id;
  end if;
end;
$$;
revoke all on function public._calendario_aplicar_pago(uuid, uuid[]) from public;

-- ============================================================ conciliacion automatica (hasta $500 de diferencia)
create or replace function public._calendario_conciliar(p_egreso_id uuid)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  e record; v_nombre text; v_ids uuid[];
begin
  select * into e from public.ingresos_egresos where id = p_egreso_id;
  if not found or e.forma not in ('egreso_efectivo', 'egreso_banco') or e.origen <> 'manual' or e.lote_importacion is not null
     or e.proveedor_id is null or coalesce(e.monto, 0) <= 0 or coalesce(e.observaciones, '') like 'Pago de % del %' then
    return null;
  end if;
  if exists (select 1 from public.calendario_pagos where pago_id = e.id) then return null; end if;   -- ya se uso
  select nombre into v_nombre from public.proveedores where id = e.proveedor_id;
  if v_nombre is null then return null; end if;

  with cand as (
    select cp.*, coalesce(pr.descuento_efectivo_pct, 0) as pct, coalesce(pr.pago_semanal_dia, 0) as semanal
      from public.calendario_pagos cp left join public.proveedores pr on pr.id = cp.proveedor_id
     where not cp.pagado and cp.total > 0
       and (cp.fecha_factura is null or e.fecha >= cp.fecha_factura)
       and cp.egreso_id is distinct from e.id
       and (cp.proveedor_id = e.proveedor_id
            or public.similitud_palabras(public.normalizar_texto(cp.proveedor_texto), public.normalizar_texto(v_nombre)) >= 0.5)
  )
  select z.ids into v_ids from (
    select array[id] as ids, total as tot, pct, 1 as pri, fecha_vencimiento as fv from cand
    union all
    select array_agg(id order by fecha_vencimiento), sum(total), max(pct), 2, min(fecha_vencimiento)
      from cand where nro_factura is not null group by nro_factura
    union all
    -- proveedores semanales: todas las boletas de un mismo ciclo (mismo dia de cobro) se pagan juntas
    select array_agg(id order by fecha_factura, id), sum(total), max(pct), 3, fecha_vencimiento
      from cand where semanal > 0 group by fecha_vencimiento
  ) z
  where abs(z.tot - e.monto) <= 500
     or (e.forma = 'egreso_efectivo' and z.pct > 0 and abs(round(z.tot * (1 - z.pct / 100), 2) - e.monto) <= 500)
  order by least(abs(z.tot - e.monto), case when e.forma = 'egreso_efectivo' and z.pct > 0 then abs(round(z.tot * (1 - z.pct / 100), 2) - e.monto) else 1e12 end),
           z.pri, z.fv
  limit 1;

  if v_ids is null then return null; end if;
  perform public._calendario_aplicar_pago(e.id, v_ids);
  return v_ids[1];
end;
$$;
revoke all on function public._calendario_conciliar(uuid) from public;

-- si se edita el pago (proveedor, monto o forma), se vuelve a buscar la boleta
create or replace function public.trg_conciliar_pago_editado()
returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(current_setting('app.sin_conciliar', true), '') <> '1' then
    perform public._calendario_conciliar(new.id);
  end if;
  return new;
end;
$$;
drop trigger if exists ingresos_egresos_conciliar_editado on public.ingresos_egresos;
create trigger ingresos_egresos_conciliar_editado
  after update on public.ingresos_egresos
  for each row
  when (old.proveedor_id is distinct from new.proveedor_id or old.monto is distinct from new.monto or old.forma is distinct from new.forma)
  execute function public.trg_conciliar_pago_editado();

-- ============================================================ pagos sin boleta (Alertas del admin)
create or replace function public._pagos_sin_boleta()
returns setof public.ingresos_egresos
language sql stable security definer set search_path = public as $$
  select e.* from public.ingresos_egresos e
   where e.origen = 'manual' and e.forma in ('egreso_efectivo', 'egreso_banco') and e.lote_importacion is null
     and e.proveedor_id is not null and e.monto > 0 and not e.sin_boleta_ok
     and e.created_at >= '2026-12-21'
     and coalesce(e.observaciones, '') not like 'Pago de % del %'
     and not exists (select 1 from public.calendario_pagos c where c.pago_id = e.id)
     and (e.concepto = 'PAGO DEUDA PROVEEDORES'
          or exists (select 1 from public.calendario_pagos c where c.proveedor_id = e.proveedor_id and not c.pagado and c.total > 0
                      and (c.fecha_factura is null or c.fecha_factura <= e.fecha)))
$$;
revoke all on function public._pagos_sin_boleta() from public;

create or replace function public.pagos_sin_boleta_n()
returns int
language sql stable security definer set search_path = public as $$
  select case when public.rol_actual() = 'admin' then (select count(*)::int from public._pagos_sin_boleta()) else 0 end
$$;
grant execute on function public.pagos_sin_boleta_n() to authenticated;

create or replace function public.pagos_sin_boleta()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if public.rol_actual() is distinct from 'admin' then raise exception 'Solo el administrador.'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', e.id, 'fecha', e.fecha, 'monto', e.monto, 'forma', e.forma, 'concepto', e.concepto, 'observaciones', e.observaciones,
      'proveedor', p.nombre, 'descuento_pct', coalesce(p.descuento_efectivo_pct, 0),
      'anoto', (select u.nombre from public.usuarios u where u.id = e.usuario_id),
      'boletas', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'fecha_factura', c.fecha_factura, 'vencimiento', c.fecha_vencimiento,
                                   'nro', c.nro_factura, 'total', c.total, 'concepto', c.concepto) order by c.fecha_vencimiento, c.fecha_factura)
                             from public.calendario_pagos c
                            where not c.pagado and c.total > 0
                              and (c.proveedor_id = e.proveedor_id
                                   or public.similitud_palabras(public.normalizar_texto(c.proveedor_texto), public.normalizar_texto(p.nombre)) >= 0.5)), '[]'::jsonb)
    ) order by e.fecha, e.created_at)
      from public._pagos_sin_boleta() e join public.proveedores p on p.id = e.proveedor_id), '[]'::jsonb);
end;
$$;
grant execute on function public.pagos_sin_boleta() to authenticated;

create or replace function public.pago_asignar_boletas(p_egreso uuid, p_boletas uuid[])
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() is distinct from 'admin' then raise exception 'Solo el administrador.'; end if;
  if coalesce(array_length(p_boletas, 1), 0) = 0 then raise exception 'Elegí al menos una boleta.'; end if;
  if exists (select 1 from public.calendario_pagos where id = any(p_boletas) and pagado) then raise exception 'Alguna de esas boletas ya está pagada.'; end if;
  perform public._calendario_aplicar_pago(p_egreso, p_boletas);
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.pago_asignar_boletas(uuid, uuid[]) to authenticated;

create or replace function public.pago_sin_boleta_descartar(p_egreso uuid)
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() is distinct from 'admin' then raise exception 'Solo el administrador.'; end if;
  update public.ingresos_egresos set sin_boleta_ok = true where id = p_egreso;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.pago_sin_boleta_descartar(uuid) to authenticated;

-- ============================================================ el pago de Papu del 17/12 ($277.820): boletas del 09/12 y 12/12
select public._calendario_conciliar(e.id) as boleta
  from public.ingresos_egresos e join public.proveedores p on p.id = e.proveedor_id
 where p.nombre ilike '%papu%' and e.fecha = '2026-12-17' and e.monto = 277820 and e.forma = 'egreso_efectivo';

select c.fecha_factura, c.fecha_vencimiento, c.total, c.pagado, c.nota
  from public.calendario_pagos c where c.proveedor_texto ilike '%papu%' and c.fecha_factura >= '2026-12-09' order by c.fecha_factura;
