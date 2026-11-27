-- Gata Maula: calendario con UNA fila por factura, proveedores unificados con sus plazos, y correcciones de datos.
--   1) CALENDARIO: una factura con varios conceptos es UNA sola fila en el calendario (con el total); en Egresos sigue separada por concepto.
--      Al pagarla desde el calendario quedan pagados todos sus conceptos. Lo ya cargado y pendiente de pago se une (lo pagado no se toca).
--   2) PROVEEDORES: se unen los repetidos (facturas, deudas y alias pasan al nombre que queda; si una factura nueva trae el nombre viejo,
--      entra con el proveedor correcto) y se cargan los plazos de pago que indico mas abajo.
--      Reglas especiales: EPEC toma el vencimiento de la factura; Teheler pendiente vence el lunes siguiente;
--      Soderia del Cielo, Hielo CBA y Tweety Verduleria se pagan en el momento: sus deudas nuevas no van al calendario.
--   3) FACTURA DUPLICADA de Bemov (0002-00002743) = la misma que OPEN 365: se borra la copia de Bemov (calendario, egresos y detalle)
--      y se resta del stock lo que habia sumado.
--   4) LOTES mal cargados por ROCIO (relish 1,27 kg, mostaza antigua 3,015 kg y cherry confitados 1,16 kg se cargaron en kilos con numeros
--      en gramos): se pasan a gramos y se recalcula el stock de la preparacion y de sus ingredientes.
--   5) La factura puede traer concepto por linea (cualquiera del estado de resultados) y fecha de vencimiento propia.
--   6) Al editar un egreso (concepto, monto, fecha, proveedor, forma de pago) el calendario se actualiza solo.
-- ANTES de correrla: bajar una copia de seguridad (Ajustes > Copia de seguridad).
-- Correr UNA vez en el SQL Editor y mandar el resultado. Es seguro correrlo mas de una vez.

-- ============================================================ estructura
alter table public.proveedores add column if not exists regla_vencimiento text check (regla_vencimiento in ('sin_calendario', 'lunes_siguiente', 'factura'));
alter table public.calendario_pagos add column if not exists comprobante_id uuid;
create index if not exists calendario_pagos_comprobante_idx on public.calendario_pagos (comprobante_id) where comprobante_id is not null;
alter table public.ingresos_egresos add column if not exists fecha_vencimiento date;

create table if not exists public.proveedor_alias (
  alias text primary key,
  proveedor_id uuid not null references public.proveedores(id) on delete cascade,
  creado_en timestamptz not null default now()
);
alter table public.proveedor_alias enable row level security;
drop policy if exists proveedor_alias_select on public.proveedor_alias;
create policy proveedor_alias_select on public.proveedor_alias for select using (public.rol_actual() in ('admin', 'encargado'));

-- ============================================================ vencimiento segun el proveedor
create or replace function public._venc_proveedor(p_prov uuid, p_fecha date)
returns date
language sql stable set search_path = public as $$
  select case when pr.pago_semanal_dia is not null
              then date_trunc('week', p_fecha)::date + 7 + (pr.pago_semanal_dia - 1)
              when pr.regla_vencimiento = 'lunes_siguiente'
              then date_trunc('week', p_fecha)::date + 7
              else p_fecha + coalesce(pr.plazo_pago_dias, 7) end
    from (select 1) x left join public.proveedores pr on pr.id = p_prov
$$;

-- ============================================================ cada deuda entra al calendario; las de una misma factura se suman en una sola fila
create or replace function public.trg_deuda_a_calendario()
returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_nombre text; v_regla text; v_cal uuid; v_venc date;
begin
  if new.forma = 'deuda_proveedores' and new.lote_importacion is null then
    select nombre, regla_vencimiento into v_nombre, v_regla from public.proveedores where id = new.proveedor_id;
    if v_regla = 'sin_calendario' then return new; end if;   -- se paga en el momento: no va al calendario
    if new.comprobante_id is not null then
      select id into v_cal from public.calendario_pagos where comprobante_id = new.comprobante_id and not pagado limit 1;
      if v_cal is not null then
        update public.calendario_pagos set total = total + new.monto,
            concepto = case when position(coalesce(new.concepto, '') in coalesce(concepto, '')) > 0 then concepto else left(coalesce(concepto, '') || ' + ' || coalesce(new.concepto, ''), 150) end
          where id = v_cal;
        return new;
      end if;
    end if;
    v_venc := case when v_regla = 'factura' and new.fecha_vencimiento is not null then new.fecha_vencimiento
                   else public._venc_proveedor(new.proveedor_id, new.fecha) end;
    insert into public.calendario_pagos
      (fecha_factura, fecha_vencimiento, nro_factura, proveedor_id, proveedor_texto, concepto, total, facturado, egreso_id, origen, comprobante_id)
    values
      (new.fecha, v_venc, new.factura_numero, new.proveedor_id,
       coalesce(v_nombre, new.concepto), new.concepto, new.monto, case when new.factura_numero is not null then 'SI' else 'NO' end, new.id, 'app', new.comprobante_id);
  end if;
  return new;
end;
$$;

-- ============================================================ si se edita un egreso, el calendario sigue
create or replace function public.trg_egreso_editado_calendario()
returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_tot numeric; v_n int; v_nombre text;
begin
  if new.lote_importacion is not null then return new; end if;
  if new.comprobante_id is not null then
    select coalesce(sum(monto), 0), count(*) into v_tot, v_n from public.ingresos_egresos
     where comprobante_id = new.comprobante_id and forma = 'deuda_proveedores' and estado_pago = 'pendiente';
    if v_n = 0 then
      delete from public.calendario_pagos where comprobante_id = new.comprobante_id and not pagado;
    else
      update public.calendario_pagos set total = v_tot where comprobante_id = new.comprobante_id and not pagado;
    end if;
    if new.forma = 'deuda_proveedores' then
      select nombre into v_nombre from public.proveedores where id = new.proveedor_id;
      update public.calendario_pagos set proveedor_id = new.proveedor_id, proveedor_texto = coalesce(v_nombre, proveedor_texto),
          nro_factura = coalesce(new.factura_numero, nro_factura)
        where comprobante_id = new.comprobante_id and not pagado;
      if new.fecha is distinct from old.fecha then
        update public.calendario_pagos set fecha_factura = new.fecha, fecha_vencimiento = public._venc_proveedor(new.proveedor_id, new.fecha)
          where comprobante_id = new.comprobante_id and not pagado;
      end if;
    end if;
  else
    if new.forma <> 'deuda_proveedores' then
      delete from public.calendario_pagos where egreso_id = new.id and not pagado;
    else
      select nombre into v_nombre from public.proveedores where id = new.proveedor_id;
      update public.calendario_pagos set total = new.monto, concepto = new.concepto, proveedor_id = new.proveedor_id,
          proveedor_texto = coalesce(v_nombre, proveedor_texto), nro_factura = new.factura_numero
        where egreso_id = new.id and not pagado;
      if new.fecha is distinct from old.fecha then
        update public.calendario_pagos set fecha_factura = new.fecha, fecha_vencimiento = public._venc_proveedor(new.proveedor_id, new.fecha)
          where egreso_id = new.id and not pagado;
      end if;
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists ingresos_egresos_editado on public.ingresos_egresos;
create trigger ingresos_egresos_editado after update on public.ingresos_egresos
  for each row
  when (old.monto is distinct from new.monto or old.forma is distinct from new.forma or old.proveedor_id is distinct from new.proveedor_id
        or old.concepto is distinct from new.concepto or old.fecha is distinct from new.fecha or old.factura_numero is distinct from new.factura_numero)
  execute function public.trg_egreso_editado_calendario();

-- ============================================================ pagar desde el calendario: paga todos los conceptos de la factura
create or replace function public.pagar_calendario(p_id uuid, p_forma text, p_fecha date)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  c record;
  v_fecha date := coalesce(p_fecha, public.hoy_ar());
  v_pct numeric := 0; v_desc numeric := 0; v_pago numeric; v_conc text;
begin
  if public.rol_actual() <> 'admin' then
    raise exception 'Sin permiso';
  end if;
  if p_forma not in ('egreso_banco', 'egreso_efectivo') then
    raise exception 'Forma de pago invalida';
  end if;
  select * into c from public.calendario_pagos where id = p_id for update;
  if not found then raise exception 'No se encontro el pago'; end if;
  if c.pagado then raise exception 'Este pago ya figura como pagado'; end if;

  v_pago := c.total;
  if c.egreso_id is not null and p_forma = 'egreso_efectivo' and c.total > 0 then
    select coalesce(descuento_efectivo_pct, 0) into v_pct from public.proveedores where id = c.proveedor_id;
    if v_pct > 0 then v_desc := round(c.total * v_pct / 100, 2); v_pago := c.total - v_desc; end if;
  end if;

  update public.calendario_pagos set pagado = true, fecha_pago = v_fecha,
    medio_pago = case when p_forma = 'egreso_banco' then 'banco' else 'efectivo' end,
    nota = case when v_desc > 0 then trim(coalesce(nota || ' · ', '') || 'Pagado con ' || v_pct || '% de descuento por efectivo') else nota end
  where id = p_id;

  if c.egreso_id is not null then
    perform set_config('app.sin_conciliar', '1', true);
    if v_desc > 0 then
      select concepto into v_conc from public.ingresos_egresos where id = c.egreso_id;
      insert into public.ingresos_egresos (fecha, proveedor_id, concepto, factura_numero, monto, forma, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones, lote_importacion, nc_de_factura)
        values (v_fecha, c.proveedor_id, v_conc, null, -v_desc, 'deuda_proveedores', 'pagado'::estado_pago_tipo, 'descuento por pago en efectivo', v_fecha,
                'manual', auth.uid(), 'Descuento por pago en efectivo (' || v_pct || '%) factura ' || coalesce(c.nro_factura, 's/n'), to_char(v_fecha, 'YYYY-MM'), c.nro_factura);
    end if;
    insert into public.ingresos_egresos
      (fecha, proveedor_id, concepto, factura_numero, monto, forma, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones)
    values
      (v_fecha, c.proveedor_id, 'PAGO DEUDA PROVEEDORES', c.nro_factura, v_pago, p_forma, 'pagado',
       case when p_forma = 'egreso_banco' then 'banco' else 'efectivo' end, v_fecha, 'manual', auth.uid(),
       'Pago de ' || coalesce(c.concepto, '') || ' del ' || coalesce(c.fecha_factura::text, ''));
    update public.ingresos_egresos set estado_pago = 'pagado', fecha_pago = v_fecha
     where id = c.egreso_id or (c.comprobante_id is not null and comprobante_id = c.comprobante_id and forma = 'deuda_proveedores' and estado_pago = 'pendiente');
  end if;
  return jsonb_build_object('ok', true, 'pagado', v_pago, 'descuento', v_desc);
end;
$$;
grant execute on function public.pagar_calendario(uuid, text, date) to authenticated;
create or replace function public._calendario_conciliar(p_egreso_id uuid)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  e record; v_nombre text; v_ids uuid[]; v_tot numeric; v_pct numeric; v_nro text;
  v_dto boolean; c record; v_desc numeric; v_conc text;
begin
  select * into e from public.ingresos_egresos where id = p_egreso_id;
  if not found or e.forma not in ('egreso_efectivo', 'egreso_banco') or e.origen <> 'manual' or e.lote_importacion is not null
     or e.proveedor_id is null or coalesce(e.monto, 0) <= 0 or coalesce(e.observaciones, '') like 'Pago de % del %' then
    return null;
  end if;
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
  select z.ids, z.tot, z.pct, z.nro into v_ids, v_tot, v_pct, v_nro from (
    select array[id] as ids, total as tot, pct, nro_factura as nro, 1 as pri, fecha_vencimiento as fv from cand
    union all
    select array_agg(id order by fecha_vencimiento), sum(total), max(pct), nro_factura, 2, min(fecha_vencimiento)
      from cand where nro_factura is not null group by nro_factura
    union all
    -- proveedores semanales: todas las boletas de un mismo ciclo (mismo dia de cobro) se pagan juntas
    select array_agg(id order by fecha_factura, id), sum(total), max(pct), null::text, 3, fecha_vencimiento
      from cand where semanal > 0 group by fecha_vencimiento
  ) z
  where abs(z.tot - e.monto) < 1
     or (e.forma = 'egreso_efectivo' and z.pct > 0 and abs(round(z.tot * (1 - z.pct / 100), 2) - e.monto) < 1)
  order by z.pri, z.fv limit 1;

  if v_ids is null then return null; end if;
  v_dto := e.forma = 'egreso_efectivo' and v_pct > 0 and abs(v_tot - e.monto) >= 1;

  perform set_config('app.sin_conciliar', '1', true);
  for c in select * from public.calendario_pagos where id = any(v_ids) order by fecha_vencimiento loop
    update public.calendario_pagos set pagado = true, fecha_pago = e.fecha,
        medio_pago = case when e.forma = 'egreso_banco' then 'banco' else 'efectivo' end,
        nota = trim(coalesce(nota || ' · ', '') || 'Se marco pagado solo: pago anotado en Ingresos y egresos el ' || to_char(e.fecha, 'DD/MM') || case when v_dto then ' (con ' || v_pct || '% de descuento por efectivo)' else '' end)
      where id = c.id;
    if c.egreso_id is not null then
      update public.ingresos_egresos set estado_pago = 'pagado', fecha_pago = e.fecha
       where id = c.egreso_id or (c.comprobante_id is not null and comprobante_id = c.comprobante_id and forma = 'deuda_proveedores' and estado_pago = 'pendiente');
      if v_dto then
        v_desc := round(c.total * v_pct / 100, 2);
        select concepto into v_conc from public.ingresos_egresos where id = c.egreso_id;
        insert into public.ingresos_egresos (fecha, proveedor_id, concepto, factura_numero, monto, forma, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones, lote_importacion, nc_de_factura)
          values (e.fecha, c.proveedor_id, v_conc, null, -v_desc, 'deuda_proveedores', 'pagado'::estado_pago_tipo, 'descuento por pago en efectivo', e.fecha,
                  'manual', e.usuario_id, 'Descuento por pago en efectivo (' || v_pct || '%) factura ' || coalesce(c.nro_factura, 's/n'), to_char(e.fecha, 'YYYY-MM'), c.nro_factura);
      end if;
    end if;
  end loop;

  if e.concepto is distinct from 'PAGO DEUDA PROVEEDORES' then
    update public.ingresos_egresos set concepto = 'PAGO DEUDA PROVEEDORES',
        observaciones = trim(coalesce(observaciones || ' | ', '') || 'Pago de ' || case when v_nro is null then 'boletas de la semana' else 'factura ' || v_nro end || ' (concepto que se habia cargado: ' || e.concepto || ')')
      where id = e.id;
  end if;
  return v_ids[1];
end;
$$;
revoke all on function public._calendario_conciliar(uuid) from public;
create or replace function public.registrar_ingreso_factura(p_usuario_id uuid, p_payload jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_proveedor_nombre text := trim(p_payload->>'proveedor');
  v_iva_pct numeric := nullif(p_payload->>'iva_pct','')::numeric;
  v_fecha date := coalesce((p_payload->>'fecha')::date, current_date);
  v_pagado boolean := coalesce((p_payload->>'pagado')::boolean, false);
  v_total_factura numeric := coalesce((p_payload->>'total_factura')::numeric, 0);
  v_comprobante uuid := gen_random_uuid();
  v_fact_num text := nullif(p_payload->>'numero_factura','');
  v_rem_num text := nullif(p_payload->>'numero_remito','');
  v_proveedor_id uuid;
  v_producto jsonb;
  v_categoria text;
  v_nombre_insumo text;
  v_subcategoria subcategoria_insumo;
  v_grupo grupo_insumo;
  v_cantidad numeric;
  v_unidad_txt text;
  v_total_linea numeric;
  v_precio_unit numeric;
  v_precio_neto numeric;
  v_insumo_id uuid;
  v_insumo_existente record;
  v_candidato record;
  v_ingreso_egreso_id uuid;
  v_insumos_resultado jsonb := '[]'::jsonb;
  v_sin_stock jsonb := '[]'::jsonb;
  v_sin_minimo jsonb := '[]'::jsonb;
  v_minimo numeric;
  v_insumo_elegido uuid;
  v_tiene_stock boolean;
  v_sumar boolean;
  v_reemplaza uuid;
  v_reemplazos int := 0;
  v_crear boolean;
  v_clave text;
  v_forma text;
  v_estado estado_pago_tipo := (case when v_pagado then 'pagado' else 'pendiente' end)::estado_pago_tipo;
  v_conc record;
  v_suma_lineas numeric := 0;
  v_filas_ie integer := 0;
  v_monto_fila numeric;
  v_cant_stock numeric;
  v_precio_kg numeric;
  v_u_stock text;
  v_gp numeric;
  v_factor_val numeric;
begin
  if v_proveedor_nombre = '' then
    raise exception 'Falta el nombre del proveedor';
  end if;

  -- Proveedor: alta idempotente por nombre (case-insensitive)
  -- si el nombre es una variante conocida de otro proveedor (alias), se usa el proveedor correcto
  select proveedor_id into v_proveedor_id from public.proveedor_alias where alias = lower(v_proveedor_nombre);
  if v_proveedor_id is null then
    insert into public.proveedores (nombre)
    values (v_proveedor_nombre)
    on conflict (lower(nombre)) do nothing;
    select id into v_proveedor_id from public.proveedores where lower(nombre) = lower(v_proveedor_nombre);
  end if;
  select nombre into v_proveedor_nombre from public.proveedores where id = v_proveedor_id;

  -- Lineas de producto
  for v_producto in select * from jsonb_array_elements(coalesce(p_payload->'productos', '[]'::jsonb))
  loop
    v_categoria := v_producto->>'categoria';
    v_nombre_insumo := trim(coalesce(v_producto->>'marca','') || ' ' || coalesce(v_producto->>'descripcion',''));
    v_cantidad := coalesce((v_producto->>'kg_litros')::numeric, (v_producto->>'unidades')::numeric, 0);
    v_precio_unit := coalesce((v_producto->>'precio_unitario')::numeric, 0);
    v_precio_neto := case when v_iva_pct is not null and v_iva_pct > 0
                          then round(v_precio_unit / (1 + v_iva_pct/100), 2)
                          else v_precio_unit end;
    v_unidad_txt := case when nullif(v_producto->>'kg_litros', '') is not null then 'kg/l'
                         when nullif(v_producto->>'unidades', '') is not null then 'unid' else null end;
    v_total_linea := nullif(v_producto->>'total', '')::numeric;

    v_subcategoria := null;
    v_grupo := null;
    if v_categoria = 'FIAMBRES Y QUESOS' then
      v_grupo := 'cocina';
      v_subcategoria := case when v_nombre_insumo ilike '%queso%' then 'quesos' else 'fiambres' end;
    elsif v_categoria = 'VERMUT' then
      v_grupo := 'bebidas'; v_subcategoria := 'vermut';
    elsif v_categoria in ('CERVEZA Y SIN ALCOHOL', 'BEBIDAS') then
      v_grupo := 'bebidas'; v_subcategoria := 'cerveza y sin alcohol';
    elsif v_categoria = 'COCINA' then
      v_grupo := 'cocina'; v_subcategoria := 'cocina';
    elsif v_categoria = 'PAN' then
      v_grupo := 'cocina'; v_subcategoria := 'panes';
    elsif v_categoria = 'INSUMOS DE LIMPIEZA' then
      v_grupo := 'cocina'; v_subcategoria := 'limpieza';
    elsif v_categoria = 'DESCARTABLES' then
      v_grupo := 'cocina'; v_subcategoria := 'descartables';
    end if;

    if v_subcategoria is null or v_nombre_insumo = '' then
      -- Categoria que no se trackea como insumo/stock (verduleria, comida de personal, etc.)
      v_sin_stock := v_sin_stock || jsonb_build_object('nombre', v_nombre_insumo, 'categoria', v_categoria, 'total', v_producto->>'total');
      insert into public.factura_items (comprobante_id, fecha, proveedor_id, factura_numero, remito_numero, insumo_id, descripcion, categoria, cantidad, unidad, precio_unitario, total)
        values (v_comprobante, v_fecha, v_proveedor_id, v_fact_num, v_rem_num, null, coalesce(nullif(v_nombre_insumo, ''), 'Sin descripción'), v_categoria,
                v_cantidad, v_unidad_txt, v_precio_unit, coalesce(v_total_linea, round(v_cantidad * v_precio_unit, 2)));
      continue;
    end if;

    -- El insumo lo elige la persona en la pantalla de revision (insumo_id) o pide crear uno nuevo (crear_nuevo).
    -- Si la app no lo manda, se busca como antes: exacto o parecido dentro de la misma subcategoria.
    v_insumo_elegido := nullif(v_producto->>'insumo_id', '')::uuid;
    v_crear := coalesce((v_producto->>'crear_nuevo')::boolean, false);
    v_clave := nullif(trim(coalesce(v_producto->>'clave_alias', '')), '');
    v_insumo_existente := null;

    if v_insumo_elegido is not null then
      select id, nombre into v_insumo_existente from public.insumos where id = v_insumo_elegido and not es_preparacion;
      if v_insumo_existente.id is null then
        raise exception 'El insumo elegido para "%" ya no existe', v_nombre_insumo;
      end if;
    elsif not v_crear then
      select id, nombre into v_insumo_existente from public.insumos
        where not es_preparacion
          and subcategoria::text = any(case when v_subcategoria::text = 'cocina' then array['cocina','kutsi'] else array[v_subcategoria::text] end)
          and lower(trim(coalesce(marca, '') || ' ' || nombre)) = lower(v_nombre_insumo)
        limit 1;

      if v_insumo_existente.id is null then
        select id, nombre, public.similitud_palabras(public.normalizar_texto(trim(coalesce(marca, '') || ' ' || nombre)), public.normalizar_texto(v_nombre_insumo)) as score
          into v_candidato
          from public.insumos
          where not es_preparacion
            and subcategoria::text = any(case when v_subcategoria::text = 'cocina' then array['cocina','kutsi'] else array[v_subcategoria::text] end)
          order by score desc limit 1;
        if v_candidato.id is not null and v_candidato.score >= 0.5 then
          v_insumo_existente := v_candidato;
        end if;
      end if;
    end if;

    if v_insumo_existente.id is not null then
      v_insumo_id := v_insumo_existente.id;
      update public.insumos set
        precio_costo_kg = case when coalesce(gramos_paquete, 0) > 0 and v_unidad_txt = 'unid'
                               then round(v_precio_neto * 1000 / gramos_paquete, 2) else v_precio_neto end,
        proveedor_id = coalesce(proveedor_id, v_proveedor_id),
        fecha_ultima_actualizacion = now()
        where id = v_insumo_id;
    else
      insert into public.insumos (nombre, grupo, subcategoria, proveedor_id, precio_costo_kg, origen_alta)
        values (v_nombre_insumo, v_grupo, v_subcategoria, v_proveedor_id, v_precio_neto, 'factura')
        returning id into v_insumo_id;
    end if;

    -- Recordar la equivalencia (texto de ese proveedor en la factura -> insumo) para las proximas facturas
    if v_clave is not null and (v_insumo_elegido is not null or v_crear) then
      insert into public.factura_alias (clave, insumo_id, usuario_id)
        values (v_clave, v_insumo_id, p_usuario_id)
        on conflict (clave) do update set insumo_id = excluded.insumo_id, usuario_id = excluded.usuario_id;
    end if;

    -- Si este producto reemplaza a un insumo que ya se usaba en recetas, las recetas pasan al nuevo
    v_reemplaza := nullif(v_producto->>'reemplaza_insumo_id', '')::uuid;
    if v_reemplaza is not null and v_reemplaza <> v_insumo_id then
      update public.receta_insumos set insumo_id = v_insumo_id where insumo_id = v_reemplaza;
      perform public._recalcular_costo_recetas(v_insumo_id);
      v_reemplazos := v_reemplazos + 1;
    end if;

    -- Producto que viene por paquete (tiene "gramos del paquete") y la factura trae unidades: si el stock se cuenta en kilos, suma los kilos del paquete
    select i.precio_costo_kg, coalesce(st.unidad, i.unidad_medida), i.gramos_paquete into v_precio_kg, v_u_stock, v_gp
      from public.insumos i left join public.stock st on st.insumo_id = i.id where i.id = v_insumo_id;
    v_cant_stock := case when v_unidad_txt = 'unid' and coalesce(v_gp, 0) > 0 and v_u_stock = 'kg' then round(v_cantidad * v_gp / 1000, 3) else v_cantidad end;
    v_factor_val := case when v_u_stock = 'unidad' and coalesce(v_gp, 0) > 0 then v_gp / 1000 else 1 end;
    -- Stock: si el insumo ya esta en el stock, siempre suma; si no, solo cuando la persona eligio sumarlo
    select exists (select 1 from public.stock where insumo_id = v_insumo_id) into v_tiene_stock;
    v_sumar := coalesce((v_producto->>'sumar_stock')::boolean, true);
    if v_tiene_stock or v_sumar then
      insert into public.movimientos_stock (insumo_id, tipo, cantidad, origen, usuario_id)
        values (v_insumo_id, 'ingreso', v_cant_stock, 'factura', p_usuario_id);

      insert into public.stock (insumo_id, cantidad_actual, valorizacion, ultima_actualizacion, proveedor_pedido)
        values (v_insumo_id, v_cant_stock, v_cant_stock * coalesce(v_precio_kg, v_precio_neto) * v_factor_val, now(), v_proveedor_nombre)
        on conflict (insumo_id) do update set
          cantidad_actual = public.stock.cantidad_actual + excluded.cantidad_actual,
          valorizacion = (public.stock.cantidad_actual + excluded.cantidad_actual) * coalesce(v_precio_kg, v_precio_neto) * v_factor_val,
          proveedor_pedido = coalesce(public.stock.proveedor_pedido, excluded.proveedor_pedido),
          ultima_actualizacion = now();

      select stock_minimo into v_minimo from public.stock where insumo_id = v_insumo_id;
      if coalesce(v_minimo, 0) <= 0 then
        v_sin_minimo := v_sin_minimo || jsonb_build_object('id', v_insumo_id, 'nombre', v_nombre_insumo);
      end if;
    end if;

    v_insumos_resultado := v_insumos_resultado || jsonb_build_object(
      'id', v_insumo_id, 'nombre', v_nombre_insumo, 'precio_costo_kg', v_precio_neto, 'cantidad', v_cantidad
    );

    insert into public.factura_items (comprobante_id, fecha, proveedor_id, factura_numero, remito_numero, insumo_id, descripcion, categoria, cantidad, unidad, precio_unitario, total)
      values (v_comprobante, v_fecha, v_proveedor_id, v_fact_num, v_rem_num, v_insumo_id, v_nombre_insumo, v_categoria,
              v_cantidad, v_unidad_txt, v_precio_unit, coalesce(v_total_linea, round(v_cantidad * v_precio_unit, 2)));
  end loop;

  -- Forma del movimiento (las columnas de la hoja EGRESOS): pagado en efectivo, pagado por banco o deuda con el proveedor.
  v_forma := case when v_pagado then
                    (case when coalesce(p_payload->>'medio_pago', '') ilike '%efectivo%' then 'egreso_efectivo' else 'egreso_banco' end)
                  else 'deuda_proveedores' end;

  -- Una fila por concepto del estado de resultados (categoria de cada linea), repartiendo el total de la factura.
  select coalesce(sum(coalesce((p->>'total')::numeric, 0)), 0) into v_suma_lineas
    from jsonb_array_elements(coalesce(p_payload->'productos', '[]'::jsonb)) p;

  for v_conc in
    select coalesce(nullif(trim(p->>'concepto'), ''), public._concepto_eerr(p->>'categoria')) as concepto,
           sum(coalesce((p->>'total')::numeric, 0)) as total
      from jsonb_array_elements(coalesce(p_payload->'productos', '[]'::jsonb)) p
     group by 1
    having sum(coalesce((p->>'total')::numeric, 0)) > 0
  loop
    v_monto_fila := case when v_total_factura > 0 and v_suma_lineas > 0
                         then round(v_conc.total * v_total_factura / v_suma_lineas, 2)
                         else v_conc.total end;
    insert into public.ingresos_egresos (
      fecha, proveedor_id, concepto, factura_numero, remito_numero, monto,
      tiene_iva, iva_pct, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones, forma, comprobante_id, fecha_vencimiento
    ) values (
      v_fecha, v_proveedor_id, v_conc.concepto,
      v_fact_num, v_rem_num,
      v_monto_fila, v_iva_pct is not null, v_iva_pct,
      v_estado,
      nullif(p_payload->>'medio_pago',''),
      case when v_pagado then v_fecha else null end,
      'factura', p_usuario_id, nullif(p_payload->>'observaciones',''), v_forma, v_comprobante, nullif(p_payload->>'fecha_vencimiento', '')::date
    ) returning id into v_ingreso_egreso_id;
    v_filas_ie := v_filas_ie + 1;
  end loop;

  if v_filas_ie = 0 then
    insert into public.ingresos_egresos (
      fecha, proveedor_id, concepto, factura_numero, remito_numero, monto,
      tiene_iva, iva_pct, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones, forma, comprobante_id, fecha_vencimiento
    ) values (
      v_fecha, v_proveedor_id, 'GASTOS DIARIOS NO CLASIFICADOS',
      v_fact_num, v_rem_num,
      v_total_factura, v_iva_pct is not null, v_iva_pct,
      v_estado,
      nullif(p_payload->>'medio_pago',''),
      case when v_pagado then v_fecha else null end,
      'factura', p_usuario_id, nullif(p_payload->>'observaciones',''), v_forma, v_comprobante, nullif(p_payload->>'fecha_vencimiento', '')::date
    ) returning id into v_ingreso_egreso_id;
  end if;

  return jsonb_build_object(
    'proveedor', jsonb_build_object('id', v_proveedor_id, 'nombre', v_proveedor_nombre),
    'insumos', v_insumos_resultado,
    'lineas_sin_stock', v_sin_stock,
    'sin_minimo', v_sin_minimo,
    'reemplazos', v_reemplazos,
    'ingreso_egreso_id', v_ingreso_egreso_id,
    'comprobante_id', v_comprobante
  );
end;
$$;

revoke all on function public.registrar_ingreso_factura(uuid, jsonb) from public;
grant execute on function public.registrar_ingreso_factura(uuid, jsonb) to service_role;

-- ============================================================ DATOS
drop table if exists _res87;
create temp table _res87 (orden serial, seccion text, detalle text, cantidad text);

-- ------------------------------------------------------------ 3) factura duplicada de Bemov (la misma que OPEN 365)
do $$
declare
  v_bem uuid; v_open uuid; v_admin uuid; v_comp uuid; fi record; x numeric; v_gp numeric; v_u text; n_it int := 0; n_eg int := 0;
begin
  select id into v_bem from public.proveedores where public.normalizar_texto(nombre) = 'BEMOV SAS - MOVEX BEBIDAS' limit 1;
  select id into v_open from public.proveedores where public.normalizar_texto(nombre) = 'OPEN 365' limit 1;
  select id into v_admin from public.usuarios where rol = 'admin' and activo order by created_at limit 1;
  if v_bem is null then
    insert into _res87 (seccion, detalle, cantidad) values ('FACTURA DUPLICADA', 'no hay proveedor Bemov: nada que borrar (o ya estaba borrada)', '0');
    return;
  end if;
  if v_open is null or not exists (select 1 from public.ingresos_egresos where proveedor_id = v_open and factura_numero = '0002-00002743') then
    insert into _res87 (seccion, detalle, cantidad) values ('FACTURA DUPLICADA', 'NO encontre la factura 0002-00002743 cargada con OPEN 365: no se borro nada', '0');
    return;
  end if;
  for v_comp in select distinct comprobante_id from public.ingresos_egresos where proveedor_id = v_bem and factura_numero = '0002-00002743' and comprobante_id is not null loop
    -- lo que habia sumado al stock se resta
    for fi in select * from public.factura_items where comprobante_id = v_comp and insumo_id is not null and coalesce(cantidad, 0) > 0 loop
      select i.gramos_paquete, coalesce(st.unidad, i.unidad_medida) into v_gp, v_u
        from public.insumos i join public.stock st on st.insumo_id = i.id where i.id = fi.insumo_id;
      if v_u is null then continue; end if;
      x := case when fi.unidad = 'unid' and coalesce(v_gp, 0) > 0 and v_u = 'kg' then round(fi.cantidad * v_gp / 1000, 3) else fi.cantidad end;
      update public.stock set cantidad_actual = greatest(cantidad_actual - x, 0), ultima_actualizacion = now() where insumo_id = fi.insumo_id;
      insert into public.movimientos_stock (insumo_id, tipo, cantidad, origen, usuario_id) values (fi.insumo_id, 'ajuste', -x, 'manual', v_admin);
      n_it := n_it + 1;
    end loop;
    delete from public.calendario_pagos where comprobante_id = v_comp or egreso_id in (select id from public.ingresos_egresos where comprobante_id = v_comp);
    delete from public.factura_items where comprobante_id = v_comp;
    delete from public.ingresos_egresos where comprobante_id = v_comp;
    get diagnostics n_eg = row_count;
  end loop;
  insert into _res87 (seccion, detalle, cantidad) values ('FACTURA DUPLICADA', 'copia de Bemov borrada (egresos: ' || n_eg || ') y stock restado en productos', n_it::text);
end
$$;

-- ------------------------------------------------------------ 4) lotes de ROCIO cargados en kilos con numeros en gramos
do $$
declare l record; n int := 0;
begin
  for l in
    select pl.id, pi.nombre, pl.cantidad_producida
      from public.produccion_lotes pl join public.produccion_items pi on pi.id = pl.item_id
     where pl.estado = 'activo' and pl.unidad_ingreso = 'kg' and pl.aplicar_stock
       and ((public.normalizar_texto(pi.nombre) = 'RELISH' and pl.cantidad_producida = 1270 and pl.elaborado_el = date '2026-11-26')
         or (public.normalizar_texto(pi.nombre) = 'MOSTAZA' and pl.cantidad_producida = 3015 and pl.elaborado_el = date '2026-11-24')
         or (public.normalizar_texto(pi.nombre) like 'CHERRYS%' and pl.cantidad_producida = 1160 and pl.elaborado_el = date '2026-11-24'))
  loop
    update public.produccion_lotes set unidad_ingreso = 'gr', unidad = 'kg', cantidad_producida = cantidad_producida / 1000, cantidad_merma = cantidad_merma / 1000
     where id = l.id;
    perform public._prod_aplicar_lote(l.id);
    insert into _res87 (seccion, detalle, cantidad) values ('LOTE CORREGIDO', l.nombre || ': de ' || l.cantidad_producida || ' kg a ' || (l.cantidad_producida / 1000) || ' kg', '1');
    n := n + 1;
  end loop;
  if n = 0 then insert into _res87 (seccion, detalle, cantidad) values ('LOTE CORREGIDO', 'no encontre lotes para corregir (o ya estaban corregidos)', '0'); end if;
end
$$;

-- ------------------------------------------------------------ 2) proveedores repetidos
create or replace function pg_temp._unir_prov(p_con text, p_quit text) returns text
language plpgsql as $$
declare v_con uuid; v_q uuid; v_nom text; v_nom_q text;
begin
  select id, nombre into v_con, v_nom from public.proveedores where public.normalizar_texto(nombre) = public.normalizar_texto(p_con) limit 1;
  if v_con is null then return 'NO ENCONTRE "' || p_con || '"'; end if;
  select id, nombre into v_q, v_nom_q from public.proveedores where public.normalizar_texto(nombre) = public.normalizar_texto(p_quit) and id <> v_con limit 1;
  if v_q is null then return 'no hay otra copia (o ya estaba unido)'; end if;
  insert into public.proveedor_alias (alias, proveedor_id) values (lower(v_nom_q), v_con) on conflict (alias) do update set proveedor_id = excluded.proveedor_id;
  update public.ingresos_egresos set proveedor_id = v_con where proveedor_id = v_q;
  update public.calendario_pagos set proveedor_id = v_con, proveedor_texto = v_nom where proveedor_id = v_q;
  update public.factura_items set proveedor_id = v_con where proveedor_id = v_q;
  update public.insumos set proveedor_id = v_con where proveedor_id = v_q;
  update public.stock set proveedor_pedido = v_nom where proveedor_pedido = v_nom_q;
  delete from public.proveedores where id = v_q;
  return 'UNIDO con ' || v_nom;
end
$$;

do $$
declare r record;
begin
  for r in select * from (values
      ('ALQUERIA',                      'ALQUERIA FINCA URBANA (SANTA OLALLA SAS)'),
      ('AMERICAN WINE GRUP',            'AMERICAN WINE'),
      ('IL NONNO ALPINO',               'Il Nonno Alpino - Charcut Colonia S.A.S.'),
      ('HAEDO',                         'Alicia Beatriz Haedo S.R.L.'),
      ('JUAN PABLO',                    'FERMENTUM JUAN PABLO'),
      ('JUAN PABLO',                    'DCh - de Chiarrini Juan Pablo'),
      ('JUAN PABLO',                    'DCh de Chiatrini Juan Pablo'),
      ('JUAN PABLO',                    'DCh Quesos y Vinos (Chitarrini Juan Pablo)'),
      ('LORENZOS',                      'Fermentum Faber S.A.S.'),
      ('PAPU CUISINE',                  'Panqu Cuisine'),
      ('OPEN 365',                      'Bemov SAS - Movex Bebidas'),
      ('OPEN 365',                      'BEMOV'),
      ('VIARAVA VERMUT',                'Viarava - Luciano Peschiutta'),
      ('WARA PALLAY - SABORES GOURMET', 'DISTRIBUIDORA WARA PALAY')
    ) as t(con, quit)
  loop
    insert into _res87 (seccion, detalle, cantidad) values ('PROVEEDOR', r.quit, pg_temp._unir_prov(r.con, r.quit));
  end loop;
end
$$;

-- ------------------------------------------------------------ 2) plazos y reglas de vencimiento
do $$
declare r record; n int;
begin
  for r in select * from (values
      ('JUAN PABLO', 7), ('VERMUT LOMBRONI', 30), ('INTERFERENCIA', 10), ('WARA PALLAY - SABORES GOURMET', 10),
      ('VIARAVA VERMUT', 14), ('JOLGORIO', 30), ('LAS COPLAS', 30)
    ) as t(nombre, dias)
  loop
    update public.proveedores set plazo_pago_dias = r.dias where public.normalizar_texto(nombre) = public.normalizar_texto(r.nombre);
    get diagnostics n = row_count;
    insert into _res87 (seccion, detalle, cantidad) values ('PLAZO', r.nombre || ': ' || r.dias || ' dias', case when n > 0 then 'ok' else 'NO ENCONTRE el proveedor' end);
  end loop;
  for r in select * from (values
      ('TEHILER', 'lunes_siguiente'), ('EPEC', 'factura'),
      ('SODERIA DEL CIELO', 'sin_calendario'), ('HIELO CBA', 'sin_calendario'), ('TWEETY VERDULERIA', 'sin_calendario')
    ) as t(nombre, regla)
  loop
    update public.proveedores set regla_vencimiento = r.regla where public.normalizar_texto(nombre) = public.normalizar_texto(r.nombre);
    get diagnostics n = row_count;
    insert into _res87 (seccion, detalle, cantidad) values ('REGLA', r.nombre || ': ' || r.regla, case when n > 0 then 'ok' else 'NO ENCONTRE el proveedor' end);
  end loop;
end
$$;

-- los pagos pendientes de los proveedores que cambiaron de plazo o recibieron boletas de otro nombre pasan al vencimiento correcto
with cambio as (
  update public.calendario_pagos cp
     set fecha_vencimiento = public._venc_proveedor(cp.proveedor_id, cp.fecha_factura)
    from public.proveedores pr
   where pr.id = cp.proveedor_id and not cp.pagado and cp.fecha_factura is not null and cp.origen <> 'mail'
     and pr.regla_vencimiento is distinct from 'factura'
     and public.normalizar_texto(pr.nombre) in ('JUAN PABLO', 'VERMUT LOMBRONI', 'INTERFERENCIA', 'WARA PALLAY - SABORES GOURMET', 'VIARAVA VERMUT', 'JOLGORIO', 'LAS COPLAS',
                                               'TEHILER', 'PAPU CUISINE', 'LORENZOS', 'OPEN 365', 'ALQUERIA', 'AMERICAN WINE GRUP', 'IL NONNO ALPINO', 'HAEDO')
     and cp.fecha_vencimiento is distinct from public._venc_proveedor(cp.proveedor_id, cp.fecha_factura)
  returning cp.id
)
insert into _res87 (seccion, detalle, cantidad) select 'VENCIMIENTO', 'pagos pendientes con el vencimiento corregido', count(*)::text from cambio;

-- ------------------------------------------------------------ 1) facturas partidas: una sola fila en el calendario (solo pendientes)
update public.calendario_pagos cp set comprobante_id = e.comprobante_id
  from public.ingresos_egresos e
 where e.id = cp.egreso_id and e.comprobante_id is not null and cp.comprobante_id is null;

drop table if exists _g87;
create temp table _g87 as
  select comprobante_id, (array_agg(id order by created_at, id))[1] as conservar, sum(total) as total, string_agg(distinct concepto, ' + ') as conceptos, count(*) as filas
    from public.calendario_pagos
   where comprobante_id is not null and not pagado and origen <> 'mail'
   group by comprobante_id
  having count(*) > 1;

update public.calendario_pagos c set total = g.total, concepto = left(g.conceptos, 150)
  from _g87 g where c.id = g.conservar;
delete from public.calendario_pagos c using _g87 g where c.comprobante_id = g.comprobante_id and not c.pagado and c.id <> g.conservar;
insert into _res87 (seccion, detalle, cantidad) select 'CALENDARIO', 'facturas partidas unidas en una sola fila', count(*)::text from _g87;

-- ============================================================ resultado
select x.seccion, x.detalle, x.cantidad
  from (
    select orden, seccion, detalle, cantidad from _res87
    union all
    select 1000 + row_number() over (order by c.fecha_vencimiento), 'PENDIENTES DEL CALENDARIO (primeros 40)',
           to_char(c.fecha_vencimiento, 'DD/MM') || ' · ' || c.proveedor_texto || ' · ' || coalesce(c.nro_factura, 's/n'), round(c.total)::text
      from (select * from public.calendario_pagos where not pagado order by fecha_vencimiento limit 40) c
  ) x
 order by x.orden;
