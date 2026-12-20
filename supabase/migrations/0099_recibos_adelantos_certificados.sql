-- Gata Maula: pago de sueldos persona por persona con recibo y comprobantes, adelantos, vacaciones (promedio de 6 meses),
-- certificados medicos con lectura por IA y aprobacion, avisos al celular (notificaciones) y aviso unico al entrar.
--   * "Confirmar mes" ahora solo CIERRA las horas. Cada sueldo se paga despues con "Pagar" (fecha, transferencia/efectivo):
--     crea el egreso PERSONAL de esa persona con fecha del ultimo dia del mes trabajado y el recibo que ve el trabajador.
--   * Aguinaldo: cada pago queda como recibo y egreso por persona.
--   * Adelantos: se cargan antes (egreso ADELANTOS) y se descuentan en el sueldo del mes (o en cuotas).
--   * Archivos (PDF): bucket privado "documentos": pagos/<pago>/..., adelantos/<adelanto>/..., certificados/<empleado>/...
--   * Certificados: el trabajador (o un encargado o el admin) sube el PDF; la IA lee fechas y dias de reposo;
--     se acepta hasta 48 h despues del ultimo dia de reposo (o si el admin lo habilita). Al aprobar se cargan las horas de licencia.
-- Es seguro correrlo mas de una vez.

-- ===== La otra Rocio (2024) queda como persona aparte =====
insert into public.empleados (nombre, casual, activo)
select 'Rocío (2024)', false, false where not exists (select 1 from public.empleados where lower(nombre) = lower('Rocío (2024)'));
update public.sueldos_historial h set empleado_id = (select id from public.empleados where lower(nombre) = lower('Rocío (2024)'))
 where h.mes < '2025-01-01'
   and h.empleado_id = (select id from public.empleados where translate(lower(nombre), 'íáéóú', 'iaeou') = 'rocio');

-- ===== Tablas =====
create table if not exists public.sueldos_pagos (
  id uuid primary key default gen_random_uuid(),
  empleado_id uuid not null references public.empleados(id) on delete cascade,
  tipo text not null check (tipo in ('sueldo', 'aguinaldo')),
  mes date not null,
  fecha_pago date not null,
  horas numeric(10,2),
  valor_hora numeric(12,2),
  basico numeric(14,2) not null default 0,
  vacaciones numeric(14,2) not null default 0,
  vacaciones_dias numeric(6,2),
  bono numeric(14,2) not null default 0,
  adelanto numeric(14,2) not null default 0,
  otros_descuentos numeric(14,2) not null default 0,
  aguinaldo_mejor_mes date,
  aguinaldo_mejor_monto numeric(14,2),
  aguinaldo_dias int,
  aguinaldo_dias_semestre int,
  total numeric(14,2) not null,
  transferencia numeric(14,2) not null default 0,
  efectivo numeric(14,2) not null default 0,
  visto_el timestamptz,
  creado_por uuid references public.usuarios(id),
  creado_el timestamptz not null default now(),
  unique (empleado_id, tipo, mes)
);

create table if not exists public.adelantos (
  id uuid primary key default gen_random_uuid(),
  empleado_id uuid not null references public.empleados(id) on delete cascade,
  fecha date not null,
  monto numeric(14,2) not null check (monto > 0),
  forma text not null check (forma in ('efectivo', 'transferencia')),
  cuotas int not null default 1 check (cuotas between 1 and 12),
  creado_por uuid references public.usuarios(id),
  creado_el timestamptz not null default now()
);
create table if not exists public.adelanto_cuotas (
  id uuid primary key default gen_random_uuid(),
  adelanto_id uuid not null references public.adelantos(id) on delete cascade,
  mes date not null,
  monto numeric(14,2) not null,
  pago_id uuid references public.sueldos_pagos(id) on delete set null,
  unique (adelanto_id, mes)
);

create table if not exists public.documentos_archivos (
  id uuid primary key default gen_random_uuid(),
  tipo text not null check (tipo in ('pago', 'adelanto')),
  ref_id uuid not null,
  path text not null unique,
  nombre text,
  subido_por uuid references public.usuarios(id),
  subido_el timestamptz not null default now()
);
create index if not exists documentos_archivos_ref_idx on public.documentos_archivos (tipo, ref_id);

create table if not exists public.certificados (
  id uuid primary key default gen_random_uuid(),
  empleado_id uuid not null references public.empleados(id) on delete cascade,
  subido_por uuid references public.usuarios(id),
  subido_el timestamptz not null default now(),
  path text not null,
  nombre_archivo text,
  ia jsonb,
  fecha_desde date,
  fecha_hasta date,
  en_plazo boolean,
  fuera_plazo_autorizado boolean not null default false,
  estado text not null default 'pendiente' check (estado in ('pendiente', 'aprobado', 'rechazado')),
  leer_despues boolean not null default false,
  motivo_rechazo text,
  turno text,
  horas_por_dia numeric(6,2),
  revisado_por uuid references public.usuarios(id),
  revisado_el timestamptz
);
alter table public.horas_turnos add column if not exists certificado_id uuid references public.certificados(id) on delete set null;
alter table public.empleados add column if not exists cert_fuera_plazo_hasta timestamptz;
alter table public.sueldos_ajustes add column if not exists vacaciones_dias numeric(6,2);

create table if not exists public.push_suscripciones (
  id uuid primary key default gen_random_uuid(),
  usuario_id uuid not null references public.usuarios(id) on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  creado_el timestamptz not null default now()
);
-- Claves privadas (avisos al celular): solo las lee el servidor
create table if not exists public.config_privada (clave text primary key, valor text not null);
create table if not exists public.avisos_usuario (
  usuario_id uuid not null references public.usuarios(id) on delete cascade,
  clave text not null,
  visto_el timestamptz not null default now(),
  primary key (usuario_id, clave)
);

alter table public.sueldos_pagos enable row level security;
alter table public.adelantos enable row level security;
alter table public.adelanto_cuotas enable row level security;
alter table public.documentos_archivos enable row level security;
alter table public.certificados enable row level security;
alter table public.push_suscripciones enable row level security;
alter table public.config_privada enable row level security;
alter table public.avisos_usuario enable row level security;

-- ===== Archivos (PDF) =====
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('documentos', 'documentos', false, 20971520, array['application/pdf'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

create or replace function public._doc_puede_ver(p_name text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare v_dir text := split_part(p_name, '/', 1); v_ref text := split_part(p_name, '/', 2);
begin
  if public.rol_actual() = 'admin' then return true; end if;
  if v_dir = 'pagos' then
    return exists (select 1 from public.sueldos_pagos p join public.empleados e on e.id = p.empleado_id where p.id::text = v_ref and e.usuario_id = auth.uid());
  elsif v_dir = 'adelantos' then
    return exists (select 1 from public.adelantos a join public.empleados e on e.id = a.empleado_id where a.id::text = v_ref and e.usuario_id = auth.uid());
  elsif v_dir = 'certificados' then
    return public._es_gestor() or exists (select 1 from public.empleados e where e.id::text = v_ref and e.usuario_id = auth.uid());
  end if;
  return false;
end;
$$;
create or replace function public._doc_puede_subir(p_name text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare v_dir text := split_part(p_name, '/', 1); v_ref text := split_part(p_name, '/', 2);
begin
  if public.rol_actual() = 'admin' then return true; end if;
  if v_dir = 'certificados' then
    return public._es_gestor() or exists (select 1 from public.empleados e where e.id::text = v_ref and e.usuario_id = auth.uid());
  end if;
  return false;
end;
$$;
drop policy if exists "documentos_ver" on storage.objects;
drop policy if exists "documentos_subir" on storage.objects;
drop policy if exists "documentos_borrar" on storage.objects;
create policy "documentos_ver" on storage.objects for select to authenticated using (bucket_id = 'documentos' and public._doc_puede_ver(name));
create policy "documentos_subir" on storage.objects for insert to authenticated with check (bucket_id = 'documentos' and public._doc_puede_subir(name));
create policy "documentos_borrar" on storage.objects for delete to authenticated using (bucket_id = 'documentos' and public.rol_actual() = 'admin');

create or replace function public._archivos_de(p_tipo text, p_ref uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'path', d.path, 'nombre', d.nombre, 'subido_el', d.subido_el) order by d.subido_el), '[]'::jsonb)
    from public.documentos_archivos d where d.tipo = p_tipo and d.ref_id = p_ref
$$;

create or replace function public.documento_registrar(p_tipo text, p_ref uuid, p_path text, p_nombre text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  insert into public.documentos_archivos (tipo, ref_id, path, nombre, subido_por) values (p_tipo, p_ref, p_path, p_nombre, auth.uid())
    on conflict (path) do nothing;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.documento_registrar(text, uuid, text, text) to authenticated;

create or replace function public.documento_borrar(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_path text;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  delete from public.documentos_archivos where id = p_id returning path into v_path;
  return jsonb_build_object('ok', true, 'path', v_path);
end;
$$;
grant execute on function public.documento_borrar(uuid) to authenticated;

-- ===== Confirmar mes = cerrar las horas (los egresos se crean al pagar a cada uno) =====
create or replace function public.sueldos_confirmar_mes(p_mes date)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date; v_ab int; v_sin_tarifa text;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  if public._mes_confirmado(v_ini) then raise exception 'Ese mes ya esta cerrado'; end if;
  select coalesce(sum(abiertos), 0) into v_ab from public._sueldos_calculo(v_ini);
  if v_ab > 0 then raise exception 'Hay % turnos con entrada sin salida. Corregilos antes de cerrar el mes.', v_ab; end if;
  select string_agg(nombre, ', ') into v_sin_tarifa from public._sueldos_calculo(v_ini) where valor_hora is null and (h_normales + h_feriado + h_licencia) > 0;
  if v_sin_tarifa is not null then raise exception 'Falta el valor hora de: %', v_sin_tarifa; end if;
  insert into public.sueldos_meses (mes, estado, confirmado_el, confirmado_por) values (v_ini, 'confirmado', now(), auth.uid())
    on conflict (mes) do update set estado = 'confirmado', confirmado_el = now(), confirmado_por = auth.uid();
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.sueldos_confirmar_mes(date) to authenticated;

create or replace function public.sueldos_reabrir_mes(p_mes date)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date; v_lote text := to_char(date_trunc('month', p_mes), 'YYYY-MM'); v_txt text := to_char(date_trunc('month', p_mes), 'MM/YYYY');
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  if exists (select 1 from public.sueldos_pagos where mes = v_ini and tipo = 'sueldo') then
    raise exception 'Ya hay sueldos pagados de ese mes. Anulá esos pagos antes de reabrir.';
  end if;
  -- egresos del sistema anterior (confirmar cargaba todo junto)
  delete from public.ingresos_egresos
   where lote_importacion = v_lote and origen = 'manual'
     and ((concepto = 'PERSONAL' and observaciones like 'Sueldos de ' || v_txt || ' (%')
       or (concepto = 'AGUINALDOS, VACACIONES' and observaciones like 'Aguinaldo y vacaciones de ' || v_txt || ',%'));
  update public.sueldos_meses set estado = 'abierto', confirmado_el = null, confirmado_por = null where mes = v_ini;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.sueldos_reabrir_mes(date) to authenticated;

-- Dias de vacaciones que se pagan en el mes (para el recibo)
create or replace function public.sueldos_vacaciones_dias_guardar(p_mes date, p_empleado uuid, p_dias numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  insert into public.sueldos_ajustes (empleado_id, mes, vacaciones_dias) values (p_empleado, v_ini, p_dias)
    on conflict (empleado_id, mes) do update set vacaciones_dias = excluded.vacaciones_dias;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.sueldos_vacaciones_dias_guardar(date, uuid, numeric) to authenticated;

-- Vacaciones: horas trabajadas en los 6 meses anteriores / dias trabajados = horas por dia; x dias de vacaciones x valor hora
create or replace function public.sueldos_vacaciones_sugerida(p_mes date)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date; v_fin_mes date := (date_trunc('month', p_mes) + interval '1 month - 1 day')::date;
        v_anio int := extract(year from p_mes)::int; v_cierre date;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  v_cierre := make_date(v_anio, 12, 31);
  return coalesce((
    select jsonb_agg(jsonb_build_object('empleado_id', z.id, 'nombre', z.nombre, 'fecha_ingreso', z.fecha_ingreso, 'dias', z.dias, 'dias_base', z.dias_base,
              'proporcional', z.proporcional, 'prom_horas_dia', round(z.prom, 2), 'valor_hora', z.vh,
              'horas_6m', round(z.h6, 2), 'dias_6m', z.d6,
              'monto', case when z.dias is null or z.vh is null then null else round(z.vh * z.prom * z.dias, 2) end) order by z.nombre)
      from (
        select e.id, e.nombre, e.fecha_ingreso,
               case when e.fecha_ingreso is null then null
                    when v_cierre <= e.fecha_ingreso + interval '5 years' then 14
                    when v_cierre <= e.fecha_ingreso + interval '10 years' then 21
                    when v_cierre <= e.fecha_ingreso + interval '20 years' then 28 else 35 end as dias_base,
               (e.fecha_ingreso is not null and e.fecha_ingreso > make_date(v_anio, 7, 2)) as proporcional,
               (select count(distinct t.fecha) from public.horas_turnos t where t.empleado_id = e.id and t.tipo = 'trabajo' and t.fecha >= make_date(v_anio, 1, 1) and t.fecha <= v_fin_mes) as dias_trabajados,
               s6.h6, s6.d6, coalesce(s6.h6 / nullif(s6.d6, 0), 0) as prom,
               coalesce((select t.valor_hora from public.empleado_tarifas t where t.empleado_id = e.id and t.desde <= v_fin_mes order by t.desde desc limit 1),
                        (select t.valor_hora from public.empleado_tarifas t where t.empleado_id = e.id order by t.desde asc limit 1)) as vh
          from public.empleados e
          cross join lateral (select sum(public._horas_turno(t.entrada, t.salida, t.tipo, t.horas_licencia)) as h6, count(distinct t.fecha) as d6
                                from public.horas_turnos t where t.empleado_id = e.id and t.tipo = 'trabajo'
                                 and t.fecha >= (v_ini - interval '6 months')::date and t.fecha < v_ini) s6
         where exists (select 1 from public.horas_turnos t where t.empleado_id = e.id and t.fecha >= (v_ini - interval '6 months')::date and t.fecha <= v_fin_mes)
           and not e.casual
      ) q
      cross join lateral (select q.id, q.nombre, q.fecha_ingreso, q.prom, q.vh, q.dias_base, q.proporcional, q.h6, q.d6,
                                 case when q.dias_base is null then null
                                      when q.proporcional then floor(q.dias_trabajados / 20.0)::int
                                      else q.dias_base end as dias) z
  ), '[]'::jsonb);
end;
$$;
grant execute on function public.sueldos_vacaciones_sugerida(date) to authenticated;

-- ===== Adelantos =====
create or replace function public.adelanto_crear(p_empleado uuid, p_fecha date, p_monto numeric, p_forma text, p_cuotas int default 1, p_mes_desde date default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_n int := greatest(coalesce(p_cuotas, 1), 1); v_desde date := date_trunc('month', coalesce(p_mes_desde, p_fecha))::date;
        v_cuota numeric; v_nombre text; i int;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  if coalesce(p_monto, 0) <= 0 then raise exception 'Poné el monto del adelanto'; end if;
  if p_forma not in ('efectivo', 'transferencia') then raise exception 'Forma de pago invalida'; end if;
  if exists (select 1 from public.sueldos_pagos where empleado_id = p_empleado and tipo = 'sueldo' and mes = v_desde) then
    raise exception 'El sueldo de ese mes ya esta pagado: elegí descontarlo desde el mes siguiente.';
  end if;
  select nombre into v_nombre from public.empleados where id = p_empleado;
  insert into public.adelantos (empleado_id, fecha, monto, forma, cuotas, creado_por) values (p_empleado, p_fecha, round(p_monto, 2), p_forma, v_n, auth.uid()) returning id into v_id;
  v_cuota := round(p_monto / v_n, 2);
  for i in 0 .. v_n - 1 loop
    insert into public.adelanto_cuotas (adelanto_id, mes, monto)
      values (v_id, (v_desde + make_interval(months => i))::date, case when i = v_n - 1 then round(p_monto, 2) - v_cuota * (v_n - 1) else v_cuota end);
  end loop;
  insert into public.ingresos_egresos (fecha, concepto, monto, forma, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones, lote_importacion)
    values (p_fecha, 'ADELANTOS', round(p_monto, 2), case when p_forma = 'transferencia' then 'egreso_banco' else 'egreso_efectivo' end, 'pagado',
            case when p_forma = 'transferencia' then 'banco' else 'efectivo' end, p_fecha, 'manual', auth.uid(),
            'Adelanto de sueldo a ' || v_nombre || case when v_n > 1 then ' (' || v_n || ' cuotas)' else '' end, 'adelanto-' || v_id);
  return jsonb_build_object('ok', true, 'id', v_id);
end;
$$;
grant execute on function public.adelanto_crear(uuid, date, numeric, text, int, date) to authenticated;

create or replace function public.adelanto_anular(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_paths jsonb;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  if exists (select 1 from public.adelanto_cuotas where adelanto_id = p_id and pago_id is not null) then
    raise exception 'Ese adelanto ya se descontó (al menos una cuota) en un sueldo pagado. Anulá primero ese pago.';
  end if;
  select coalesce(jsonb_agg(path), '[]'::jsonb) into v_paths from public.documentos_archivos where tipo = 'adelanto' and ref_id = p_id;
  delete from public.documentos_archivos where tipo = 'adelanto' and ref_id = p_id;
  delete from public.ingresos_egresos where lote_importacion = 'adelanto-' || p_id;
  delete from public.adelantos where id = p_id;
  return jsonb_build_object('ok', true, 'paths', v_paths);
end;
$$;
grant execute on function public.adelanto_anular(uuid) to authenticated;

create or replace function public.adelantos_listar()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', a.id, 'empleado_id', a.empleado_id, 'nombre', e.nombre, 'fecha', a.fecha, 'monto', a.monto, 'forma', a.forma,
             'cuotas', (select jsonb_agg(jsonb_build_object('mes', c.mes, 'monto', c.monto, 'descontada', c.pago_id is not null) order by c.mes) from public.adelanto_cuotas c where c.adelanto_id = a.id),
             'pendiente', (select coalesce(sum(c.monto), 0) from public.adelanto_cuotas c where c.adelanto_id = a.id and c.pago_id is null),
             'archivos', public._archivos_de('adelanto', a.id))
           order by a.fecha desc, a.creado_el desc)
      from public.adelantos a join public.empleados e on e.id = a.empleado_id
     where a.fecha >= current_date - 120 or exists (select 1 from public.adelanto_cuotas c where c.adelanto_id = a.id and c.pago_id is null)), '[]'::jsonb);
end;
$$;
grant execute on function public.adelantos_listar() to authenticated;

-- ===== Sueldo de una persona en un mes (lo que va al recibo) =====
create or replace function public._sueldo_detalle(p_mes date, p_empleado uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date; c record; v_adel numeric; v_vd numeric;
begin
  select * into c from public._sueldos_calculo(v_ini) x where x.empleado_id = p_empleado;
  if not found then return null; end if;
  select coalesce(sum(q.monto), 0) into v_adel from public.adelanto_cuotas q join public.adelantos a on a.id = q.adelanto_id
   where a.empleado_id = p_empleado and q.pago_id is null and q.mes <= v_ini;
  select vacaciones_dias into v_vd from public.sueldos_ajustes where empleado_id = p_empleado and mes = v_ini;
  return jsonb_build_object('empleado_id', p_empleado, 'nombre', c.nombre, 'mes', v_ini,
    'horas', round(c.h_normales + c.h_feriado * 2 + c.h_licencia, 2), 'h_feriado', c.h_feriado, 'h_licencia', c.h_licencia,
    'valor_hora', c.valor_hora, 'basico', c.bruto, 'vacaciones', c.vacaciones, 'vacaciones_dias', v_vd, 'bono', c.bono,
    'adelanto', v_adel, 'otros_descuentos', c.descuentos,
    'total', c.bruto + c.vacaciones + c.bono - v_adel - c.descuentos);
end;
$$;

create or replace function public.sueldos_mes_pagos(p_mes date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  return coalesce((
    select jsonb_object_agg(c.empleado_id::text, jsonb_build_object(
             'detalle', public._sueldo_detalle(v_ini, c.empleado_id),
             'pago', (select to_jsonb(p) || jsonb_build_object('archivos', public._archivos_de('pago', p.id)) from public.sueldos_pagos p
                       where p.empleado_id = c.empleado_id and p.tipo = 'sueldo' and p.mes = v_ini)))
      from public._sueldos_calculo(v_ini) c), '{}'::jsonb);
end;
$$;
grant execute on function public.sueldos_mes_pagos(date) to authenticated;

-- Egresos de un pago (sueldo: PERSONAL y vacaciones aparte; aguinaldo: AGUINALDOS, VACACIONES)
create or replace function public._pago_egresos(p_pago uuid)
returns void language plpgsql security definer set search_path = public as $$
declare p record; v_nombre text; v_fecha date; v_txt text; v_vac numeric; v_sue numeric; v_tr_vac numeric; v_tr_sue numeric; v_conc text;
begin
  select * into p from public.sueldos_pagos where id = p_pago;
  select nombre into v_nombre from public.empleados where id = p.empleado_id;
  delete from public.ingresos_egresos where lote_importacion = 'pago-' || p.id;
  if p.tipo = 'sueldo' then
    v_fecha := (p.mes + interval '1 month - 1 day')::date;
    v_txt := 'Sueldo de ' || v_nombre || ' ' || to_char(p.mes, 'MM/YYYY');
    v_vac := least(p.vacaciones, greatest(p.total, 0));
  else
    v_fecha := p.fecha_pago;
    v_txt := 'Aguinaldo de ' || v_nombre || ' (' || case when extract(month from p.mes) = 6 then '1er' else '2do' end || ' semestre ' || extract(year from p.mes) || ')';
    v_vac := p.total;
  end if;
  v_sue := p.total - v_vac;
  v_tr_vac := case when p.total > 0 then round(p.transferencia * v_vac / p.total, 2) else 0 end;
  v_tr_sue := p.transferencia - v_tr_vac;
  for v_conc in select unnest(array['PERSONAL', 'AGUINALDOS, VACACIONES']) loop
    declare v_ba numeric := case when v_conc = 'PERSONAL' then v_tr_sue else v_tr_vac end;
            v_ef numeric := case when v_conc = 'PERSONAL' then v_sue - v_tr_sue else v_vac - v_tr_vac end;
    begin
      if v_ba > 0 then
        insert into public.ingresos_egresos (fecha, concepto, monto, forma, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones, lote_importacion)
          values (v_fecha, v_conc, v_ba, 'egreso_banco', 'pagado', 'banco', p.fecha_pago, 'manual', coalesce(auth.uid(), p.creado_por), v_txt || ', por transferencia', 'pago-' || p.id);
      end if;
      if v_ef > 0 then
        insert into public.ingresos_egresos (fecha, concepto, monto, forma, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones, lote_importacion)
          values (v_fecha, v_conc, v_ef, 'egreso_efectivo', 'pagado', 'efectivo', p.fecha_pago, 'manual', coalesce(auth.uid(), p.creado_por), v_txt || ', en efectivo', 'pago-' || p.id);
      end if;
    end;
  end loop;
end;
$$;

create or replace function public.sueldo_pagar(p_mes date, p_empleado uuid, p_fecha date, p_transferencia numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date; d jsonb; v_id uuid; v_tot numeric; v_tr numeric;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  if not public._mes_confirmado(v_ini) then raise exception 'Primero cerrá las horas del mes (botón "Cerrar horas del mes").'; end if;
  if exists (select 1 from public.sueldos_pagos where empleado_id = p_empleado and tipo = 'sueldo' and mes = v_ini) then raise exception 'Ese sueldo ya está pagado'; end if;
  d := public._sueldo_detalle(v_ini, p_empleado);
  if d is null then raise exception 'Esa persona no tiene horas en ese mes'; end if;
  v_tot := (d->>'total')::numeric;
  if v_tot < 0 then raise exception 'El adelanto es mayor que el sueldo del mes. Dividilo en cuotas.'; end if;
  v_tr := round(least(greatest(coalesce(p_transferencia, 0), 0), v_tot), 2);
  insert into public.sueldos_pagos (empleado_id, tipo, mes, fecha_pago, horas, valor_hora, basico, vacaciones, vacaciones_dias, bono, adelanto, otros_descuentos, total, transferencia, efectivo, creado_por)
    values (p_empleado, 'sueldo', v_ini, coalesce(p_fecha, current_date), (d->>'horas')::numeric, (d->>'valor_hora')::numeric, (d->>'basico')::numeric,
            (d->>'vacaciones')::numeric, (d->>'vacaciones_dias')::numeric, (d->>'bono')::numeric, (d->>'adelanto')::numeric, (d->>'otros_descuentos')::numeric,
            v_tot, v_tr, v_tot - v_tr, auth.uid())
    returning id into v_id;
  update public.adelanto_cuotas q set pago_id = v_id from public.adelantos a
   where a.id = q.adelanto_id and a.empleado_id = p_empleado and q.pago_id is null and q.mes <= v_ini;
  perform public._pago_egresos(v_id);
  return jsonb_build_object('ok', true, 'id', v_id);
end;
$$;
grant execute on function public.sueldo_pagar(date, uuid, date, numeric) to authenticated;

create or replace function public.pago_anular(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p record; v_paths jsonb;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  select * into p from public.sueldos_pagos where id = p_id;
  if not found then raise exception 'No encontré ese pago'; end if;
  select coalesce(jsonb_agg(path), '[]'::jsonb) into v_paths from public.documentos_archivos where tipo = 'pago' and ref_id = p_id;
  delete from public.documentos_archivos where tipo = 'pago' and ref_id = p_id;
  delete from public.ingresos_egresos where lote_importacion = 'pago-' || p_id;
  update public.adelanto_cuotas set pago_id = null where pago_id = p_id;
  if p.tipo = 'aguinaldo' then
    delete from public.sueldos_historial where empleado_id = p.empleado_id and mes = p.mes and concepto = 'aguinaldo' and origen = 'pago';
  end if;
  delete from public.sueldos_pagos where id = p_id;
  return jsonb_build_object('ok', true, 'paths', v_paths);
end;
$$;
grant execute on function public.pago_anular(uuid) to authenticated;

-- ===== Aguinaldo: cada pago queda como recibo y egreso por persona =====
create or replace function public._aguinaldo_registrar(p_mes date, p_fecha date, p_items jsonb, p_usuario uuid)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_ini date := date_trunc('month', p_mes)::date;
  v_sem text := case when extract(month from date_trunc('month', p_mes)) = 6 then '1er' else '2do' end || ' semestre ' || extract(year from p_mes)::int;
  v_calc jsonb := public._aguinaldo_calculo(p_mes);
  r record; c jsonb; v_id uuid; v_n int := 0; v_rep text;
begin
  if extract(month from v_ini) not in (6, 12) then raise exception 'El aguinaldo se paga en junio o diciembre'; end if;
  select string_agg(e.nombre, ', ') into v_rep
    from jsonb_array_elements(p_items) i join public.empleados e on e.id = (i->>'empleado_id')::uuid
   where exists (select 1 from public.sueldos_historial h where h.empleado_id = e.id and h.mes = v_ini and h.concepto = 'aguinaldo')
      or exists (select 1 from public.sueldos_pagos p where p.empleado_id = e.id and p.mes = v_ini and p.tipo = 'aguinaldo');
  if v_rep is not null then raise exception 'Ya tiene el aguinaldo de este semestre registrado: %', v_rep; end if;
  for r in select (i->>'empleado_id')::uuid as emp, round((i->>'monto')::numeric, 2) as monto,
                  round(least(greatest(coalesce((i->>'transferencia')::numeric, 0), 0), (i->>'monto')::numeric), 2) as tr
             from jsonb_array_elements(p_items) i where coalesce((i->>'monto')::numeric, 0) > 0 loop
    select x into c from jsonb_array_elements(v_calc) x where x->>'empleado_id' = r.emp::text;
    insert into public.sueldos_pagos (empleado_id, tipo, mes, fecha_pago, aguinaldo_mejor_mes, aguinaldo_mejor_monto, aguinaldo_dias, aguinaldo_dias_semestre,
                                      total, transferencia, efectivo, creado_por)
      values (r.emp, 'aguinaldo', v_ini, p_fecha, (c->>'mes_mejor')::date, (c->>'mejor_mes')::numeric, (c->>'dias')::int, (c->>'dias_semestre')::int,
              r.monto, r.tr, r.monto - r.tr, p_usuario)
      returning id into v_id;
    insert into public.sueldos_historial (empleado_id, mes, concepto, monto, fecha_pago, origen, nota)
      values (r.emp, v_ini, 'aguinaldo', r.monto, p_fecha, 'pago',
              'Aguinaldo ' || v_sem || case when r.tr >= r.monto then ' (transferencia)' when r.tr <= 0 then ' (efectivo)' else ' (' || r.tr || ' por transferencia)' end);
    perform public._pago_egresos(v_id);
    v_n := v_n + 1;
  end loop;
  if v_n = 0 then raise exception 'No hay montos para registrar'; end if;
  return jsonb_build_object('ok', true, 'personas', v_n);
end;
$$;

-- Aguinaldos ya registrados antes de esta version: pasan a recibos y a un egreso por persona
do $$
declare h record; c jsonb; v_id uuid; v_meses date[] := '{}';
begin
  for h in select * from public.sueldos_historial s where s.origen = 'pago' and s.concepto = 'aguinaldo'
             and not exists (select 1 from public.sueldos_pagos p where p.empleado_id = s.empleado_id and p.mes = s.mes and p.tipo = 'aguinaldo') loop
    select x into c from jsonb_array_elements(public._aguinaldo_calculo(h.mes)) x where x->>'empleado_id' = h.empleado_id::text;
    insert into public.sueldos_pagos (empleado_id, tipo, mes, fecha_pago, aguinaldo_mejor_mes, aguinaldo_mejor_monto, aguinaldo_dias, aguinaldo_dias_semestre,
                                      total, transferencia, efectivo, creado_por)
      values (h.empleado_id, 'aguinaldo', h.mes, coalesce(h.fecha_pago, current_date), (c->>'mes_mejor')::date, (c->>'mejor_mes')::numeric, (c->>'dias')::int, (c->>'dias_semestre')::int,
              h.monto, case when h.nota like '%(efectivo)' then 0 else h.monto end, case when h.nota like '%(efectivo)' then h.monto else 0 end,
              (select id from public.usuarios where rol = 'admin' order by created_at limit 1))
      returning id into v_id;
    perform public._pago_egresos(v_id);
    v_meses := array_append(v_meses, h.mes);
  end loop;
  delete from public.ingresos_egresos where lote_importacion in (select 'aguinaldo-' || to_char(m, 'YYYY-MM') from unnest(v_meses) m);
end;
$$;

create or replace function public.aguinaldo_pagos(p_mes date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  return coalesce((select jsonb_object_agg(p.empleado_id::text, to_jsonb(p) || jsonb_build_object('archivos', public._archivos_de('pago', p.id)))
                     from public.sueldos_pagos p where p.tipo = 'aguinaldo' and p.mes = date_trunc('month', p_mes)::date), '{}'::jsonb);
end;
$$;
grant execute on function public.aguinaldo_pagos(date) to authenticated;

-- ===== Recibos (cada uno ve solo los suyos; el admin ve todos) =====
create or replace function public._recibo_json(p public.sueldos_pagos)
returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(p) || jsonb_build_object('nombre', (select nombre from public.empleados where id = p.empleado_id), 'archivos', public._archivos_de('pago', p.id))
$$;

create or replace function public.recibos_listar(p_empleado uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_emp uuid := coalesce(p_empleado, public._empleado_actual());
begin
  if v_emp is null then return jsonb_build_object('sin_empleado', true); end if;
  if v_emp is distinct from public._empleado_actual() and public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  return jsonb_build_object(
    'nombre', (select nombre from public.empleados where id = v_emp),
    'recibos', coalesce((select jsonb_agg(public._recibo_json(p) order by p.fecha_pago desc, p.creado_el desc) from public.sueldos_pagos p where p.empleado_id = v_emp), '[]'::jsonb),
    'adelantos', coalesce((select jsonb_agg(jsonb_build_object('fecha', a.fecha, 'monto', a.monto, 'mes', q.mes, 'cuota', q.monto, 'cuotas', a.cuotas) order by q.mes, a.fecha)
                             from public.adelanto_cuotas q join public.adelantos a on a.id = q.adelanto_id where a.empleado_id = v_emp and q.pago_id is null), '[]'::jsonb));
end;
$$;
grant execute on function public.recibos_listar(uuid) to authenticated;

create or replace function public.recibo_obtener(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare p public.sueldos_pagos;
begin
  select * into p from public.sueldos_pagos where id = p_id;
  if not found then raise exception 'No encontré ese recibo'; end if;
  if p.empleado_id is distinct from public._empleado_actual() and public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  return public._recibo_json(p);
end;
$$;
grant execute on function public.recibo_obtener(uuid) to authenticated;

create or replace function public.recibo_visto(p_id uuid)
returns void language sql security definer set search_path = public as $$
  update public.sueldos_pagos set visto_el = now() where id = p_id and visto_el is null and empleado_id = public._empleado_actual()
$$;
grant execute on function public.recibo_visto(uuid) to authenticated;

create or replace function public.recibos_sin_ver()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'tipo', p.tipo, 'mes', p.mes, 'total', p.total, 'fecha_pago', p.fecha_pago) order by p.fecha_pago), '[]'::jsonb)
    from public.sueldos_pagos p where p.empleado_id = public._empleado_actual() and p.visto_el is null
$$;
grant execute on function public.recibos_sin_ver() to authenticated;

-- ===== Certificados medicos =====
create or replace function public.certificados_listar()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_emp uuid := public._empleado_actual(); v_gestor boolean := public._es_gestor();
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', c.id, 'empleado_id', c.empleado_id, 'nombre', e.nombre, 'subido_el', c.subido_el,
             'subido_por', (select nombre from public.usuarios where id = c.subido_por), 'path', c.path, 'nombre_archivo', c.nombre_archivo,
             'ia', c.ia, 'fecha_desde', c.fecha_desde, 'fecha_hasta', c.fecha_hasta, 'en_plazo', c.en_plazo, 'fuera_plazo_autorizado', c.fuera_plazo_autorizado,
             'estado', c.estado, 'leer_despues', c.leer_despues, 'motivo_rechazo', c.motivo_rechazo, 'turno', c.turno, 'horas_por_dia', c.horas_por_dia,
             'revisado_el', c.revisado_el)
           order by (c.estado = 'pendiente') desc, c.subido_el desc)
      from public.certificados c join public.empleados e on e.id = c.empleado_id
     where v_gestor or c.empleado_id = v_emp), '[]'::jsonb);
end;
$$;
grant execute on function public.certificados_listar() to authenticated;

create or replace function public.certificados_pendientes_n()
returns int language sql stable security definer set search_path = public as $$
  select case when public._es_gestor() then (select count(*)::int from public.certificados where estado = 'pendiente') else 0 end
$$;
grant execute on function public.certificados_pendientes_n() to authenticated;

create or replace function public.certificado_leer_despues(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  update public.certificados set leer_despues = true where id = p_id and estado = 'pendiente';
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.certificado_leer_despues(uuid) to authenticated;

-- Horas que suele trabajar en ese turno (promedio de los ultimos 6 meses; manana = entra antes de las 16)
create or replace function public.certificado_horas_sugeridas(p_id uuid, p_turno text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c record; v numeric; n int;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  select * into c from public.certificados where id = p_id;
  select avg(h), count(*) into v, n from (
    select t.fecha, sum(public._horas_turno(t.entrada, t.salida, t.tipo, t.horas_licencia)) as h
      from public.horas_turnos t
     where t.empleado_id = c.empleado_id and t.tipo = 'trabajo' and t.salida is not null
       and t.fecha >= (coalesce(c.fecha_desde, current_date) - interval '6 months')::date and t.fecha < coalesce(c.fecha_desde, current_date)
       and (case when p_turno = 'manana' then t.entrada < time '16:00' else t.entrada >= time '16:00' end)
     group by t.fecha) z;
  return jsonb_build_object('horas', round(coalesce(v, 0), 2), 'turnos', n);
end;
$$;
grant execute on function public.certificado_horas_sugeridas(uuid, text) to authenticated;

create or replace function public.certificado_aprobar(p_id uuid, p_desde date, p_hasta date, p_turno text, p_horas_dia numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c record; d date; v_n int := 0;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  select * into c from public.certificados where id = p_id;
  if not found then raise exception 'No encontré el certificado'; end if;
  if c.estado <> 'pendiente' then raise exception 'Ese certificado ya fue revisado'; end if;
  if p_desde is null or p_hasta is null or p_hasta < p_desde then raise exception 'Revisá las fechas de la licencia'; end if;
  if p_hasta - p_desde > 60 then raise exception 'La licencia no puede ser de más de 60 días de una vez'; end if;
  if coalesce(p_horas_dia, 0) <= 0 then raise exception 'Poné cuántas horas por día se pagan'; end if;
  for d in select g::date from generate_series(p_desde, p_hasta, interval '1 day') g loop
    if public._mes_confirmado(d) then raise exception 'Las horas de % ya están cerradas. Reabrí ese mes en Sueldos para cargar la licencia.', to_char(d, 'MM/YYYY'); end if;
    if not exists (select 1 from public.horas_turnos t where t.empleado_id = c.empleado_id and t.fecha = d and t.tipo = 'licencia') then
      insert into public.horas_turnos (empleado_id, fecha, tipo, horas_licencia, nota, creado_por, certificado_id)
        values (c.empleado_id, d, 'licencia', round(p_horas_dia, 2), 'Licencia médica (certificado)', auth.uid(), p_id);
      v_n := v_n + 1;
    end if;
  end loop;
  update public.certificados set estado = 'aprobado', fecha_desde = p_desde, fecha_hasta = p_hasta, turno = p_turno, horas_por_dia = round(p_horas_dia, 2),
         leer_despues = false, revisado_por = auth.uid(), revisado_el = now() where id = p_id;
  return jsonb_build_object('ok', true, 'dias', v_n);
end;
$$;
grant execute on function public.certificado_aprobar(uuid, date, date, text, numeric) to authenticated;

create or replace function public.certificado_rechazar(p_id uuid, p_motivo text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  if nullif(trim(coalesce(p_motivo, '')), '') is null then raise exception 'Escribí el motivo'; end if;
  update public.certificados set estado = 'rechazado', motivo_rechazo = trim(p_motivo), leer_despues = false, revisado_por = auth.uid(), revisado_el = now()
   where id = p_id and estado = 'pendiente';
  if not found then raise exception 'Ese certificado ya fue revisado'; end if;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.certificado_rechazar(uuid, text) to authenticated;

-- Volver a revisar (deshace la aprobacion: borra las horas de licencia que cargo, si el mes sigue abierto)
create or replace function public.certificado_volver_a_pendiente(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  if exists (select 1 from public.horas_turnos t where t.certificado_id = p_id and public._mes_confirmado(t.fecha)) then
    raise exception 'Las horas de esa licencia ya están cerradas en Sueldos.';
  end if;
  delete from public.horas_turnos where certificado_id = p_id;
  update public.certificados set estado = 'pendiente', motivo_rechazo = null, revisado_por = null, revisado_el = null where id = p_id;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.certificado_volver_a_pendiente(uuid) to authenticated;

create or replace function public.certificado_habilitar_fuera_de_plazo(p_empleado uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  update public.empleados set cert_fuera_plazo_hasta = now() + interval '48 hours' where id = p_empleado;
  return jsonb_build_object('ok', true, 'hasta', now() + interval '48 hours');
end;
$$;
grant execute on function public.certificado_habilitar_fuera_de_plazo(uuid) to authenticated;

-- Personas a las que se les puede subir un certificado (encargados y admin eligen; los demas, solo el suyo)
create or replace function public.certificado_personas()
returns jsonb language sql stable security definer set search_path = public as $$
  select case when public._es_gestor() then
    coalesce((select jsonb_agg(jsonb_build_object('id', e.id, 'nombre', e.nombre) order by e.nombre) from public.empleados e where e.activo and not e.casual), '[]'::jsonb)
  else coalesce((select jsonb_agg(jsonb_build_object('id', e.id, 'nombre', e.nombre)) from public.empleados e where e.id = public._empleado_actual()), '[]'::jsonb) end
$$;
grant execute on function public.certificado_personas() to authenticated;

-- ===== Avisos al celular =====
create or replace function public.push_clave_publica()
returns text language sql stable security definer set search_path = public as $$
  select valor from public.config_privada where clave = 'vapid_public'
$$;
grant execute on function public.push_clave_publica() to authenticated;

create or replace function public.push_suscribir(p_endpoint text, p_p256dh text, p_auth text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sin sesión'; end if;
  insert into public.push_suscripciones (usuario_id, endpoint, p256dh, auth) values (auth.uid(), p_endpoint, p_p256dh, p_auth)
    on conflict (endpoint) do update set usuario_id = excluded.usuario_id, p256dh = excluded.p256dh, auth = excluded.auth;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.push_suscribir(text, text, text) to authenticated;

create or replace function public.push_estado()
returns int language sql stable security definer set search_path = public as $$
  select count(*)::int from public.push_suscripciones where usuario_id = auth.uid()
$$;
grant execute on function public.push_estado() to authenticated;

-- ===== Aviso que cada usuario ve una sola vez =====
create or replace function public.aviso_usuario_pendiente(p_clave text)
returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and not exists (select 1 from public.avisos_usuario where usuario_id = auth.uid() and clave = p_clave)
$$;
grant execute on function public.aviso_usuario_pendiente(text) to authenticated;

create or replace function public.aviso_usuario_visto(p_clave text)
returns void language sql security definer set search_path = public as $$
  insert into public.avisos_usuario (usuario_id, clave) values (auth.uid(), p_clave) on conflict do nothing
$$;
grant execute on function public.aviso_usuario_visto(text) to authenticated;

-- Control
select (select count(*) from public.sueldos_pagos) as recibos, (select count(*) from public.ingresos_egresos where lote_importacion like 'pago-%') as egresos_por_persona,
       (select count(*) from storage.buckets where id = 'documentos') as bucket;
