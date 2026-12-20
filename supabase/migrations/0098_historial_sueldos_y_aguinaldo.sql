-- Gata Maula: historial de sueldos (lo que cobro cada uno, mes por mes) y aguinaldo con el criterio de Lautaro.
--   * Tabla sueldos_historial: sueldo, aguinaldo, bono y vacaciones por persona y mes. Se carga con la planilla SUELDOS (2023 a 2026)
--     y, desde ahora, se completa sola al confirmar un mes en Sueldos (lo que vino de la planilla no se pisa).
--   * Aguinaldo (junio y diciembre) = 50% del mes que mas cobro (solo sueldo, sin aguinaldo ni bono), proporcional a los dias
--     del semestre si entro en el semestre. Diciembre mira de enero a noviembre; junio mira de diciembre (año anterior) a mayo.
--   * Registrar el pago del aguinaldo: queda en el historial y como egreso AGUINALDOS, VACACIONES con la fecha del pago.
-- Los datos (historial de la planilla y el pago de diciembre 2026) NO estan en el repo (es publico): van en un archivo aparte que se corre despues.
-- Es seguro correrlo mas de una vez.

create table if not exists public.sueldos_historial (
  id uuid primary key default gen_random_uuid(),
  empleado_id uuid not null references public.empleados(id) on delete cascade,
  mes date not null,
  concepto text not null check (concepto in ('sueldo', 'aguinaldo', 'bono', 'vacaciones')),
  quincena smallint not null default 0 check (quincena in (0, 1, 2)),
  horas numeric(10,2),
  valor_hora numeric(12,2),
  monto numeric(14,2) not null default 0,
  descuentos numeric(14,2) not null default 0,
  fecha_pago date,
  origen text not null default 'app' check (origen in ('planilla', 'app', 'horas', 'pago')),
  nota text,
  created_at timestamptz not null default now(),
  unique (empleado_id, mes, concepto, quincena)
);
alter table public.sueldos_historial enable row level security;

-- ===== Sueldo de un mes para el aguinaldo: lo del historial (sueldo + vacaciones); si no hay, lo que calcula la app por horas =====
create or replace function public._sueldo_del_mes(p_empleado uuid, p_mes date)
returns numeric
language plpgsql stable security definer set search_path = public as $$
declare v numeric;
begin
  select sum(monto) into v from public.sueldos_historial
   where empleado_id = p_empleado and mes = date_trunc('month', p_mes)::date and concepto in ('sueldo', 'vacaciones');
  if v is not null then return v; end if;
  select c.bruto + c.vacaciones into v from public._sueldos_calculo(date_trunc('month', p_mes)::date) c where c.empleado_id = p_empleado;
  return coalesce(v, 0);
end;
$$;

-- Calculo interno (sin control de permisos): junio y diciembre
create or replace function public._aguinaldo_calculo(p_mes date)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_ini date := date_trunc('month', p_mes)::date;
  v_y int := extract(year from v_ini)::int;
  v_desde date; v_hasta date; v_sem_ini date; v_sem_fin date; v_total int;
begin
  if extract(month from v_ini) not in (6, 12) then raise exception 'El aguinaldo se calcula solo en junio y diciembre'; end if;
  if extract(month from v_ini) = 12 then
    v_desde := make_date(v_y, 1, 1); v_hasta := make_date(v_y, 11, 1); v_sem_ini := make_date(v_y, 7, 1); v_sem_fin := make_date(v_y, 12, 31);
  else
    v_desde := make_date(v_y - 1, 12, 1); v_hasta := make_date(v_y, 5, 1); v_sem_ini := make_date(v_y, 1, 1); v_sem_fin := make_date(v_y, 6, 30);
  end if;
  v_total := v_sem_fin - v_sem_ini + 1;
  return coalesce((
    select jsonb_agg(jsonb_build_object('empleado_id', z.id, 'nombre', z.nombre, 'mejor_mes', z.mejor, 'mes_mejor', z.mes_mejor,
              'dias', z.dias, 'dias_semestre', v_total, 'desde', v_desde, 'hasta', v_hasta,
              'aguinaldo', round(z.mejor / 2.0 * z.dias / v_total, 2),
              'ya_pagado', (select sum(h.monto) from public.sueldos_historial h where h.empleado_id = z.id and h.mes = v_ini and h.concepto = 'aguinaldo'))
            order by z.nombre)
      from (
        select e.id, e.nombre, m.mejor, m.mes_mejor,
               v_sem_fin - greatest(v_sem_ini, coalesce(e.fecha_ingreso, (select min(t.fecha) from public.horas_turnos t where t.empleado_id = e.id), v_sem_ini)) + 1 as dias
          from public.empleados e
          cross join lateral (
            select s.monto as mejor, s.mes as mes_mejor
              from (select g.d::date as mes, public._sueldo_del_mes(e.id, g.d::date) as monto
                      from generate_series(v_desde, v_hasta, interval '1 month') g(d)) s
             order by s.monto desc, s.mes limit 1) m
         where e.activo and not e.casual and m.mejor > 0
           and coalesce(e.fecha_ingreso, v_sem_ini) <= v_sem_fin
      ) z
     where z.dias > 0), '[]'::jsonb);
end;
$$;

create or replace function public.sueldos_aguinaldo_sugerido(p_mes date)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  return public._aguinaldo_calculo(p_mes);
end;
$$;
grant execute on function public.sueldos_aguinaldo_sugerido(date) to authenticated;

-- ===== Registrar el pago del aguinaldo =====
-- p_items: [{"empleado_id": "...", "monto": 123.45, "transferencia": 123.45}] (lo que no va por transferencia es efectivo)
create or replace function public._aguinaldo_registrar(p_mes date, p_fecha date, p_items jsonb, p_usuario uuid)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_ini date := date_trunc('month', p_mes)::date;
  v_sem text := case when extract(month from date_trunc('month', p_mes)) = 6 then '1er' else '2do' end || ' semestre ' || extract(year from p_mes)::int;
  r record; v_ba numeric := 0; v_ef numeric := 0; v_n int := 0; v_rep text;
begin
  if extract(month from v_ini) not in (6, 12) then raise exception 'El aguinaldo se paga en junio o diciembre'; end if;
  select string_agg(e.nombre, ', ') into v_rep
    from jsonb_array_elements(p_items) i join public.empleados e on e.id = (i->>'empleado_id')::uuid
   where exists (select 1 from public.sueldos_historial h where h.empleado_id = e.id and h.mes = v_ini and h.concepto = 'aguinaldo');
  if v_rep is not null then raise exception 'Ya tiene el aguinaldo de este semestre registrado: %', v_rep; end if;
  for r in select (i->>'empleado_id')::uuid as emp, round((i->>'monto')::numeric, 2) as monto,
                  round(least(coalesce((i->>'transferencia')::numeric, 0), (i->>'monto')::numeric), 2) as tr
             from jsonb_array_elements(p_items) i where coalesce((i->>'monto')::numeric, 0) > 0 loop
    insert into public.sueldos_historial (empleado_id, mes, concepto, monto, fecha_pago, origen, nota)
      values (r.emp, v_ini, 'aguinaldo', r.monto, p_fecha, 'pago',
              'Aguinaldo ' || v_sem || case when r.tr >= r.monto then ' (transferencia)' when r.tr <= 0 then ' (efectivo)' else ' (' || r.tr || ' por transferencia)' end);
    v_ba := v_ba + r.tr; v_ef := v_ef + (r.monto - r.tr); v_n := v_n + 1;
  end loop;
  if v_n = 0 then raise exception 'No hay montos para registrar'; end if;
  if v_ba > 0 then
    insert into public.ingresos_egresos (fecha, concepto, monto, forma, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones, lote_importacion)
      values (p_fecha, 'AGUINALDOS, VACACIONES', v_ba, 'egreso_banco', 'pagado', 'banco', p_fecha, 'manual', p_usuario,
              'Aguinaldo ' || v_sem || ' (' || v_n || ' personas), parte por transferencia', 'aguinaldo-' || to_char(v_ini, 'YYYY-MM'));
  end if;
  if v_ef > 0 then
    insert into public.ingresos_egresos (fecha, concepto, monto, forma, estado_pago, medio_pago, fecha_pago, origen, usuario_id, observaciones, lote_importacion)
      values (p_fecha, 'AGUINALDOS, VACACIONES', v_ef, 'egreso_efectivo', 'pagado', 'efectivo', p_fecha, 'manual', p_usuario,
              'Aguinaldo ' || v_sem || ' (' || v_n || ' personas), parte en efectivo', 'aguinaldo-' || to_char(v_ini, 'YYYY-MM'));
  end if;
  return jsonb_build_object('ok', true, 'personas', v_n, 'banco', v_ba, 'efectivo', v_ef);
end;
$$;

create or replace function public.aguinaldo_registrar_pago(p_mes date, p_fecha date, p_items jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  return public._aguinaldo_registrar(p_mes, coalesce(p_fecha, current_date), p_items, auth.uid());
end;
$$;
grant execute on function public.aguinaldo_registrar_pago(date, date, jsonb) to authenticated;

-- ===== Historial para la pantalla Sueldos =====
create or replace function public.sueldos_historial_listar(p_empleado uuid)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('mes', h.mes, 'concepto', h.concepto, 'quincena', h.quincena, 'horas', h.horas, 'valor_hora', h.valor_hora,
             'monto', h.monto, 'descuentos', h.descuentos, 'fecha_pago', h.fecha_pago, 'origen', h.origen, 'nota', h.nota)
           order by h.mes desc, h.concepto, h.quincena)
      from public.sueldos_historial h where h.empleado_id = p_empleado), '[]'::jsonb);
end;
$$;
grant execute on function public.sueldos_historial_listar(uuid) to authenticated;

-- ===== Al confirmar un mes, lo pagado queda en el historial; al reabrirlo se saca (lo de la planilla no se toca) =====
create or replace function public._sueldos_historial_al_confirmar()
returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.estado = 'confirmado' and (tg_op = 'INSERT' or old.estado is distinct from 'confirmado') then
    delete from public.sueldos_historial where mes = new.mes and origen = 'app';
    insert into public.sueldos_historial (empleado_id, mes, concepto, horas, valor_hora, monto, descuentos, fecha_pago, origen)
    select c.empleado_id, new.mes, x.concepto, case when x.concepto = 'sueldo' then c.h_normales + c.h_feriado * 2 + c.h_licencia end,
           case when x.concepto = 'sueldo' then c.valor_hora end, x.monto, case when x.concepto = 'sueldo' then c.descuentos else 0 end,
           (date_trunc('month', new.mes) + interval '1 month - 1 day')::date, 'app'
      from public._sueldos_calculo(new.mes) c
      cross join lateral (values ('sueldo', c.bruto), ('aguinaldo', c.aguinaldo), ('vacaciones', c.vacaciones), ('bono', c.bono)) as x(concepto, monto)
     where x.monto <> 0
    on conflict (empleado_id, mes, concepto, quincena) do nothing;
  elsif new.estado = 'abierto' and tg_op = 'UPDATE' and old.estado = 'confirmado' then
    delete from public.sueldos_historial where mes = new.mes and origen = 'app';
  end if;
  return new;
end;
$$;
drop trigger if exists sueldos_meses_historial on public.sueldos_meses;
create trigger sueldos_meses_historial after insert or update on public.sueldos_meses
  for each row execute function public._sueldos_historial_al_confirmar();

