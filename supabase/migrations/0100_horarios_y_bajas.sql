-- Gata Maula: horarios mensuales del equipo, baja de usuarios con fecha y liquidacion final.
--   * Horario: cada dia tiene turno manana y/o tarde (o cerrado), con su horario. El encargado (o el admin) asigna a cada persona fija,
--     lo publica y lo puede cambiar cuando quiera; los cambios despues de publicar le aparecen a todos en la app.
--   * Cada uno ve su horario y con quien trabaja. Pueden pedir cambios de turno: los aprueba el encargado o el admin
--     (o quien el admin designe como reemplazo por unas fechas).
--   * Usuarios con "acceso_hasta": despues de esa fecha ya no pueden entrar (sus datos quedan).
--   * Personal con "fecha_egreso": deja de aparecer en el horario y, al dia siguiente, pasa a "ya no trabaja".
-- Es seguro correrlo mas de una vez. Sin datos personales (los montos van aparte).

-- ===== Bajas =====
alter table public.usuarios add column if not exists acceso_hasta timestamptz;
alter table public.empleados add column if not exists fecha_egreso date;

-- Un usuario inactivo o vencido no tiene rol: no ve ni cambia nada
create or replace function public.rol_actual() returns rol_usuario
language sql stable security definer set search_path = public as $$
  select rol from public.usuarios where id = auth.uid() and activo and (acceso_hasta is null or acceso_hasta > now())
$$;

-- Lo corre el cron de todas las noches
create or replace function public.tareas_diarias()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_u int; v_e int;
begin
  update public.usuarios set activo = false where activo and acceso_hasta is not null and acceso_hasta <= now();
  get diagnostics v_u = row_count;
  update public.empleados set activo = false where activo and fecha_egreso is not null and fecha_egreso < (now() at time zone 'America/Argentina/Cordoba')::date;
  get diagnostics v_e = row_count;
  return jsonb_build_object('usuarios_dados_de_baja', v_u, 'personal_dado_de_baja', v_e);
end;
$$;
revoke execute on function public.tareas_diarias() from public, anon, authenticated;
grant execute on function public.tareas_diarias() to service_role;

-- El recibo de quien se va en ese mes dice "Liquidacion final"
create or replace function public._recibo_json(p public.sueldos_pagos)
returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(p) || jsonb_build_object(
    'nombre', e.nombre,
    'liquidacion_final', p.tipo = 'sueldo' and e.fecha_egreso is not null and date_trunc('month', e.fecha_egreso)::date = p.mes,
    'fecha_egreso', e.fecha_egreso,
    'archivos', public._archivos_de('pago', p.id))
  from public.empleados e where e.id = p.empleado_id
$$;

-- ===== Horarios =====
create table if not exists public.horario_dias (
  fecha date primary key,
  manana boolean not null,
  tarde boolean not null,
  man_ini time, man_fin time, tar_ini time, tar_fin time,
  actualizado_por uuid references public.usuarios(id),
  actualizado_el timestamptz not null default now()
);
create table if not exists public.horario_asignaciones (
  id uuid primary key default gen_random_uuid(),
  empleado_id uuid not null references public.empleados(id) on delete cascade,
  fecha date not null,
  turno text not null check (turno in ('manana', 'tarde')),
  entrada time,
  salida time,
  creado_por uuid references public.usuarios(id),
  creado_el timestamptz not null default now(),
  unique (empleado_id, fecha, turno)
);
create index if not exists horario_asig_fecha_idx on public.horario_asignaciones (fecha);
create table if not exists public.horario_meses (
  mes date primary key,
  publicado_el timestamptz,
  publicado_por uuid references public.usuarios(id)
);
create table if not exists public.horario_cambios (
  id uuid primary key default gen_random_uuid(),
  mes date not null,
  texto text not null,
  creado_por uuid references public.usuarios(id),
  creado_el timestamptz not null default now()
);
create table if not exists public.horario_vistos (
  usuario_id uuid primary key references public.usuarios(id) on delete cascade,
  visto_el timestamptz not null default now()
);
create table if not exists public.horario_pedidos (
  id uuid primary key default gen_random_uuid(),
  empleado_id uuid not null references public.empleados(id) on delete cascade,
  fecha date not null,
  turno text not null check (turno in ('manana', 'tarde')),
  con_empleado uuid references public.empleados(id) on delete cascade,
  fecha_b date,
  turno_b text check (turno_b in ('manana', 'tarde')),
  nota text,
  estado text not null default 'pendiente' check (estado in ('pendiente', 'aprobado', 'rechazado')),
  motivo text,
  creado_por uuid references public.usuarios(id),
  creado_el timestamptz not null default now(),
  resuelto_por uuid references public.usuarios(id),
  resuelto_el timestamptz
);
create table if not exists public.horario_reemplazos (
  id uuid primary key default gen_random_uuid(),
  usuario_id uuid not null references public.usuarios(id) on delete cascade,
  desde date not null,
  hasta date not null check (hasta >= desde),
  creado_el timestamptz not null default now()
);
alter table public.horario_dias enable row level security;
alter table public.horario_asignaciones enable row level security;
alter table public.horario_meses enable row level security;
alter table public.horario_cambios enable row level security;
alter table public.horario_vistos enable row level security;
alter table public.horario_pedidos enable row level security;
alter table public.horario_reemplazos enable row level security;

-- Horario de cada dia: lo guardado, o el de siempre
-- Martes a viernes: manana 10:30-15:30. Sabado: manana 12:30-17:30. Domingo: sin manana.
-- Tarde: martes, miercoles y domingo 17:30-00:30; jueves, viernes y sabado 17:30-01:30. Lunes cerrado.
create or replace function public._horario_dia(p_fecha date)
returns table (fecha date, manana boolean, tarde boolean, man_ini time, man_fin time, tar_ini time, tar_fin time, guardado boolean)
language sql stable security definer set search_path = public as $$
  with d as (select extract(isodow from p_fecha)::int as dow)
  select p_fecha,
         coalesce(h.manana, d.dow between 2 and 6),
         coalesce(h.tarde, d.dow <> 1),
         coalesce(h.man_ini, case when d.dow = 6 then time '12:30' else time '10:30' end),
         coalesce(h.man_fin, case when d.dow = 6 then time '17:30' else time '15:30' end),
         coalesce(h.tar_ini, time '17:30'),
         coalesce(h.tar_fin, case when d.dow in (4, 5, 6) then time '01:30' else time '00:30' end),
         h.fecha is not null
    from d left join public.horario_dias h on h.fecha = p_fecha
$$;

create or replace function public._horas_entre(a time, b time)
returns numeric language sql immutable as $$
  select round((extract(epoch from (b - a)) / 3600.0 + case when b <= a then 24 else 0 end)::numeric, 2)
$$;

-- Quien puede armar el horario y aprobar cambios
create or replace function public._horario_editor()
returns boolean language sql stable security definer set search_path = public as $$
  select public._es_gestor()
$$;
create or replace function public._horario_aprobador()
returns boolean language sql stable security definer set search_path = public as $$
  select public._es_gestor() or (public.rol_actual() is not null and exists (
    select 1 from public.horario_reemplazos r where r.usuario_id = auth.uid()
       and (now() at time zone 'America/Argentina/Cordoba')::date between r.desde and r.hasta))
$$;

-- Personal que entra en el horario de ese mes (fijos, activos o que se van ese mes)
create or replace function public._horario_personas(p_ini date, p_fin date)
returns table (id uuid, nombre text, fecha_ingreso date, fecha_egreso date, usuario_id uuid)
language sql stable security definer set search_path = public as $$
  select e.id, e.nombre, e.fecha_ingreso, e.fecha_egreso, e.usuario_id from public.empleados e
   where not e.casual
     and (e.activo or (e.fecha_egreso is not null and e.fecha_egreso >= p_ini))
     and (e.fecha_egreso is null or e.fecha_egreso >= p_ini)
     and (e.fecha_ingreso is null or e.fecha_ingreso <= p_fin)
   order by e.nombre
$$;

create or replace function public.horario_mes(p_mes date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date; v_fin date := (date_trunc('month', p_mes) + interval '1 month - 1 day')::date;
        v_editor boolean := public._horario_editor(); v_pub timestamptz;
begin
  if public.rol_actual() is null then raise exception 'Sin permiso'; end if;
  select publicado_el into v_pub from public.horario_meses where mes = v_ini;
  return jsonb_build_object(
    'mes', v_ini, 'publicado_el', v_pub, 'editor', v_editor, 'aprobador', public._horario_aprobador(),
    'admin', public.rol_actual() = 'admin', 'yo', public._empleado_actual(),
    'dias', (select jsonb_agg(to_jsonb(d) order by d.fecha) from generate_series(v_ini, v_fin, interval '1 day') g cross join lateral public._horario_dia(g::date) d),
    'personas', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nombre', p.nombre, 'fecha_ingreso', p.fecha_ingreso, 'fecha_egreso', p.fecha_egreso,
                   'vacaciones', (select coalesce(jsonb_agg(jsonb_build_object('desde', v.desde, 'hasta', v.hasta)), '[]'::jsonb) from public.vacaciones v
                                   where v.empleado_id = p.id and v.hasta >= v_ini and v.desde <= v_fin))), '[]'::jsonb)
                 from public._horario_personas(v_ini, v_fin) p),
    'asignaciones', case when v_editor or v_pub is not null or public.rol_actual() = 'admin' then
                 (select coalesce(jsonb_agg(jsonb_build_object('empleado_id', a.empleado_id, 'fecha', a.fecha, 'turno', a.turno, 'entrada', a.entrada, 'salida', a.salida) order by a.fecha, a.turno), '[]'::jsonb)
                    from public.horario_asignaciones a where a.fecha between v_ini and v_fin)
               else '[]'::jsonb end);
end;
$$;
grant execute on function public.horario_mes(date) to authenticated;

create or replace function public._horario_cambio(p_fecha date, p_texto text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.horario_meses where mes = date_trunc('month', p_fecha)::date and publicado_el is not null) then
    insert into public.horario_cambios (mes, texto, creado_por) values (date_trunc('month', p_fecha)::date, p_texto, auth.uid());
  end if;
end;
$$;

create or replace function public._fecha_txt(d date)
returns text language sql immutable as $$
  select (array['lunes','martes','miércoles','jueves','viernes','sábado','domingo'])[extract(isodow from d)::int] || ' ' || to_char(d, 'DD/MM')
$$;
create or replace function public._turno_txt(t text)
returns text language sql immutable as $$ select case when t = 'manana' then 'mañana' else 'tarde' end $$;

-- Configurar dias (varios a la vez): que turnos abren y en que horario
create or replace function public.horario_dias_guardar(p_fechas date[], p_manana boolean, p_tarde boolean,
  p_man_ini time default null, p_man_fin time default null, p_tar_ini time default null, p_tar_fin time default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare d date; x record; v_n int := 0;
begin
  if not public._horario_editor() then raise exception 'Sin permiso'; end if;
  foreach d in array p_fechas loop
    select * into x from public._horario_dia(d);
    insert into public.horario_dias (fecha, manana, tarde, man_ini, man_fin, tar_ini, tar_fin, actualizado_por, actualizado_el)
      values (d, p_manana, p_tarde, coalesce(p_man_ini, x.man_ini), coalesce(p_man_fin, x.man_fin), coalesce(p_tar_ini, x.tar_ini), coalesce(p_tar_fin, x.tar_fin), auth.uid(), now())
      on conflict (fecha) do update set manana = excluded.manana, tarde = excluded.tarde, man_ini = excluded.man_ini, man_fin = excluded.man_fin,
        tar_ini = excluded.tar_ini, tar_fin = excluded.tar_fin, actualizado_por = excluded.actualizado_por, actualizado_el = now();
    -- si un turno se cierra, se sacan las personas asignadas
    if not p_manana then delete from public.horario_asignaciones where fecha = d and turno = 'manana'; end if;
    if not p_tarde then delete from public.horario_asignaciones where fecha = d and turno = 'tarde'; end if;
    v_n := v_n + 1;
  end loop;
  if v_n = 1 then
    perform public._horario_cambio(p_fechas[1], 'El ' || public._fecha_txt(p_fechas[1]) || ' abre: ' ||
      case when p_manana and p_tarde then 'mañana y tarde' when p_manana then 'solo a la mañana' when p_tarde then 'solo a la tarde' else 'cerrado' end || '.');
  elsif v_n > 1 then
    perform public._horario_cambio(p_fechas[1], 'Cambió el horario de apertura de ' || v_n || ' días.');
  end if;
  return jsonb_build_object('ok', true, 'dias', v_n);
end;
$$;
grant execute on function public.horario_dias_guardar(date[], boolean, boolean, time, time, time, time) to authenticated;

-- Volver un dia al horario de siempre
create or replace function public.horario_dias_restaurar(p_fechas date[])
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._horario_editor() then raise exception 'Sin permiso'; end if;
  delete from public.horario_dias where fecha = any(p_fechas);
  delete from public.horario_asignaciones a using unnest(p_fechas) f(d)
   where a.fecha = f.d and ((a.turno = 'manana' and not (select manana from public._horario_dia(f.d))) or (a.turno = 'tarde' and not (select tarde from public._horario_dia(f.d))));
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.horario_dias_restaurar(date[]) to authenticated;

create or replace function public._horario_validar(p_empleado uuid, p_fecha date, p_turno text)
returns void language plpgsql stable security definer set search_path = public as $$
declare x record; v_nombre text; v_eg date; v_ing date;
begin
  select * into x from public._horario_dia(p_fecha);
  if p_turno = 'manana' and not x.manana then raise exception 'El % no abre a la mañana.', public._fecha_txt(p_fecha); end if;
  if p_turno = 'tarde' and not x.tarde then raise exception 'El % no abre a la tarde.', public._fecha_txt(p_fecha); end if;
  select nombre, fecha_egreso, fecha_ingreso into v_nombre, v_eg, v_ing from public.empleados where id = p_empleado;
  if exists (select 1 from public.vacaciones v where v.empleado_id = p_empleado and p_fecha between v.desde and v.hasta) then
    raise exception '% está de vacaciones el %.', v_nombre, public._fecha_txt(p_fecha);
  end if;
  if v_eg is not null and p_fecha > v_eg then raise exception '% trabaja hasta el %.', v_nombre, to_char(v_eg, 'DD/MM/YYYY'); end if;
  if v_ing is not null and p_fecha < v_ing then raise exception '% empieza el %.', v_nombre, to_char(v_ing, 'DD/MM/YYYY'); end if;
end;
$$;

-- Poner o sacar a una persona de un turno (con horario especial opcional)
create or replace function public.horario_asignar(p_empleado uuid, p_fecha date, p_turno text, p_poner boolean, p_entrada time default null, p_salida time default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_nombre text; v_habia boolean;
begin
  if not public._horario_editor() then raise exception 'Sin permiso'; end if;
  select nombre into v_nombre from public.empleados where id = p_empleado;
  v_habia := exists (select 1 from public.horario_asignaciones where empleado_id = p_empleado and fecha = p_fecha and turno = p_turno);
  if p_poner then
    perform public._horario_validar(p_empleado, p_fecha, p_turno);
    insert into public.horario_asignaciones (empleado_id, fecha, turno, entrada, salida, creado_por)
      values (p_empleado, p_fecha, p_turno, p_entrada, p_salida, auth.uid())
      on conflict (empleado_id, fecha, turno) do update set entrada = excluded.entrada, salida = excluded.salida;
    perform public._horario_cambio(p_fecha, v_nombre || case when v_habia then ' tiene horario especial' else ' trabaja' end || ' el ' || public._fecha_txt(p_fecha) || ' a la ' || public._turno_txt(p_turno)
      || case when p_entrada is not null or p_salida is not null then ' (' || coalesce(to_char(p_entrada, 'HH24:MI'), '') || ' a ' || coalesce(to_char(p_salida, 'HH24:MI'), '') || ')' else '' end || '.');
  else
    delete from public.horario_asignaciones where empleado_id = p_empleado and fecha = p_fecha and turno = p_turno;
    if v_habia then perform public._horario_cambio(p_fecha, v_nombre || ' ya no trabaja el ' || public._fecha_txt(p_fecha) || ' a la ' || public._turno_txt(p_turno) || '.'); end if;
  end if;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.horario_asignar(uuid, date, text, boolean, time, time) to authenticated;

-- Copiar: cada dia destino toma lo del mismo dia de la semana, p_dias_atras antes (7 = semana anterior, 28 = 4 semanas)
-- Solo llena los dias destino que estan vacios; salta vacaciones, turnos cerrados y personas que ya no estan.
create or replace function public.horario_copiar(p_desde date, p_hasta date, p_dias_atras int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a record; v_n int := 0; v_saltados int := 0;
begin
  if not public._horario_editor() then raise exception 'Sin permiso'; end if;
  if p_dias_atras % 7 <> 0 or p_dias_atras <= 0 then raise exception 'Hay que copiar semanas completas'; end if;
  for a in select s.empleado_id, s.fecha + p_dias_atras as fecha, s.turno, s.entrada, s.salida
             from public.horario_asignaciones s
            where s.fecha between p_desde - p_dias_atras and p_hasta - p_dias_atras
              and not exists (select 1 from public.horario_asignaciones t where t.fecha = s.fecha + p_dias_atras) loop
    begin
      perform public._horario_validar(a.empleado_id, a.fecha, a.turno);
      insert into public.horario_asignaciones (empleado_id, fecha, turno, entrada, salida, creado_por)
        values (a.empleado_id, a.fecha, a.turno, a.entrada, a.salida, auth.uid()) on conflict do nothing;
      v_n := v_n + 1;
    exception when others then v_saltados := v_saltados + 1;
    end;
  end loop;
  if v_n > 0 then perform public._horario_cambio(p_desde, 'Se cargó el horario del ' || to_char(p_desde, 'DD/MM') || ' al ' || to_char(p_hasta, 'DD/MM') || '.'); end if;
  return jsonb_build_object('ok', true, 'copiados', v_n, 'saltados', v_saltados);
end;
$$;
grant execute on function public.horario_copiar(date, date, int) to authenticated;

create or replace function public.horario_borrar_rango(p_desde date, p_hasta date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  if not public._horario_editor() then raise exception 'Sin permiso'; end if;
  delete from public.horario_asignaciones where fecha between p_desde and p_hasta;
  get diagnostics v_n = row_count;
  if v_n > 0 then perform public._horario_cambio(p_desde, 'Se borró el horario del ' || to_char(p_desde, 'DD/MM') || ' al ' || to_char(p_hasta, 'DD/MM') || '.'); end if;
  return jsonb_build_object('ok', true, 'borrados', v_n);
end;
$$;
grant execute on function public.horario_borrar_rango(date, date) to authenticated;

create or replace function public.horario_publicar(p_mes date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date;
begin
  if not public._horario_editor() then raise exception 'Sin permiso'; end if;
  insert into public.horario_meses (mes, publicado_el, publicado_por) values (v_ini, now(), auth.uid())
    on conflict (mes) do update set publicado_el = coalesce(public.horario_meses.publicado_el, now()), publicado_por = coalesce(public.horario_meses.publicado_por, auth.uid());
  insert into public.horario_cambios (mes, texto, creado_por)
    values (v_ini, 'Ya está el horario de ' || (array['enero','febrero','marzo','abril','mayo','junio','julio','agosto','septiembre','octubre','noviembre','diciembre'])[extract(month from v_ini)::int] || '.', auth.uid());
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.horario_publicar(date) to authenticated;

-- Avisos de cambios (para todos, en el inicio)
create or replace function public.horario_novedades()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_visto timestamptz;
begin
  if public.rol_actual() is null then return '[]'::jsonb; end if;
  select visto_el into v_visto from public.horario_vistos where usuario_id = auth.uid();
  return coalesce((select jsonb_agg(jsonb_build_object('mes', c.mes, 'texto', c.texto, 'creado_el', c.creado_el) order by c.creado_el desc)
    from (select * from public.horario_cambios c
           where c.creado_el > coalesce(v_visto, now() - interval '14 days') and c.creado_por is distinct from auth.uid()
             and c.mes >= date_trunc('month', now() - interval '1 month')
           order by c.creado_el desc limit 20) c), '[]'::jsonb);
end;
$$;
grant execute on function public.horario_novedades() to authenticated;

create or replace function public.horario_novedades_visto()
returns void language sql security definer set search_path = public as $$
  insert into public.horario_vistos (usuario_id, visto_el) values (auth.uid(), now()) on conflict (usuario_id) do update set visto_el = now()
$$;
grant execute on function public.horario_novedades_visto() to authenticated;

-- ===== Pedidos de cambio de turno =====
create or replace function public.horario_pedir_cambio(p_fecha date, p_turno text, p_con uuid, p_fecha_b date default null, p_turno_b text default null, p_nota text default null, p_empleado uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_emp uuid := case when public._horario_editor() and p_empleado is not null then p_empleado else public._empleado_actual() end;
begin
  if v_emp is null then raise exception 'Tu usuario no está vinculado a una persona del personal.'; end if;
  if not exists (select 1 from public.horario_asignaciones where empleado_id = v_emp and fecha = p_fecha and turno = p_turno) then
    raise exception 'No tenés ese turno en el horario.';
  end if;
  if p_con is null or p_con = v_emp then raise exception 'Elegí con quién cambiás.'; end if;
  if p_fecha_b is not null and not exists (select 1 from public.horario_asignaciones where empleado_id = p_con and fecha = p_fecha_b and turno = p_turno_b) then
    raise exception 'Esa persona no tiene ese turno en el horario.';
  end if;
  insert into public.horario_pedidos (empleado_id, fecha, turno, con_empleado, fecha_b, turno_b, nota, creado_por)
    values (v_emp, p_fecha, p_turno, p_con, p_fecha_b, p_turno_b, nullif(trim(coalesce(p_nota, '')), ''), auth.uid());
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.horario_pedir_cambio(date, text, uuid, date, text, text, uuid) to authenticated;

create or replace function public.horario_pedidos_listar()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_emp uuid := public._empleado_actual(); v_apr boolean := public._horario_aprobador();
begin
  if public.rol_actual() is null then raise exception 'Sin permiso'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'empleado_id', p.empleado_id, 'nombre', a.nombre, 'fecha', p.fecha, 'turno', p.turno,
             'con_empleado', p.con_empleado, 'con_nombre', b.nombre, 'fecha_b', p.fecha_b, 'turno_b', p.turno_b, 'nota', p.nota,
             'estado', p.estado, 'motivo', p.motivo, 'creado_el', p.creado_el, 'resuelto_el', p.resuelto_el) order by (p.estado = 'pendiente') desc, p.creado_el desc)
    from public.horario_pedidos p join public.empleados a on a.id = p.empleado_id left join public.empleados b on b.id = p.con_empleado
   where (v_apr or p.empleado_id = v_emp or p.con_empleado = v_emp)
     and (p.estado = 'pendiente' or p.creado_el > now() - interval '45 days')), '[]'::jsonb);
end;
$$;
grant execute on function public.horario_pedidos_listar() to authenticated;

create or replace function public.horario_resolver_pedido(p_id uuid, p_aprobar boolean, p_motivo text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p record; v_a text; v_b text;
begin
  if not public._horario_aprobador() then raise exception 'Sin permiso'; end if;
  select * into p from public.horario_pedidos where id = p_id;
  if not found or p.estado <> 'pendiente' then raise exception 'Ese pedido ya fue resuelto'; end if;
  if p_aprobar then
    select nombre into v_a from public.empleados where id = p.empleado_id;
    select nombre into v_b from public.empleados where id = p.con_empleado;
    if not exists (select 1 from public.horario_asignaciones where empleado_id = p.empleado_id and fecha = p.fecha and turno = p.turno) then
      raise exception '% ya no tiene ese turno en el horario.', v_a;
    end if;
    delete from public.horario_asignaciones where empleado_id = p.empleado_id and fecha = p.fecha and turno = p.turno;
    perform public._horario_validar(p.con_empleado, p.fecha, p.turno);
    insert into public.horario_asignaciones (empleado_id, fecha, turno, creado_por) values (p.con_empleado, p.fecha, p.turno, auth.uid()) on conflict do nothing;
    if p.fecha_b is not null then
      delete from public.horario_asignaciones where empleado_id = p.con_empleado and fecha = p.fecha_b and turno = p.turno_b;
      perform public._horario_validar(p.empleado_id, p.fecha_b, p.turno_b);
      insert into public.horario_asignaciones (empleado_id, fecha, turno, creado_por) values (p.empleado_id, p.fecha_b, p.turno_b, auth.uid()) on conflict do nothing;
    end if;
    perform public._horario_cambio(p.fecha, 'Cambio de turno: ' || v_b || ' cubre a ' || v_a || ' el ' || public._fecha_txt(p.fecha) || ' a la ' || public._turno_txt(p.turno)
      || case when p.fecha_b is not null then ' y ' || v_a || ' cubre a ' || v_b || ' el ' || public._fecha_txt(p.fecha_b) || ' a la ' || public._turno_txt(p.turno_b) else '' end || '.');
  end if;
  update public.horario_pedidos set estado = case when p_aprobar then 'aprobado' else 'rechazado' end, motivo = nullif(trim(coalesce(p_motivo, '')), ''),
         resuelto_por = auth.uid(), resuelto_el = now() where id = p_id;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.horario_resolver_pedido(uuid, boolean, text) to authenticated;

create or replace function public.horario_pedido_cancelar(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  delete from public.horario_pedidos where id = p_id and estado = 'pendiente' and (creado_por = auth.uid() or public._horario_aprobador());
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.horario_pedido_cancelar(uuid) to authenticated;

-- ===== Reemplazo para aprobar cambios (cuando el encargado esta de vacaciones) =====
create or replace function public.horario_reemplazos_listar()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  return jsonb_build_object(
    'reemplazos', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'nombre', u.nombre, 'desde', r.desde, 'hasta', r.hasta) order by r.desde desc), '[]'::jsonb)
                     from public.horario_reemplazos r join public.usuarios u on u.id = r.usuario_id where r.hasta >= current_date - 30),
    'usuarios', (select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'nombre', u.nombre) order by u.nombre), '[]'::jsonb)
                   from public.usuarios u where u.activo and u.rol <> 'admin' and (u.acceso_hasta is null or u.acceso_hasta > now())));
end;
$$;
grant execute on function public.horario_reemplazos_listar() to authenticated;

create or replace function public.horario_reemplazo_guardar(p_usuario uuid, p_desde date, p_hasta date)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  if p_hasta < p_desde then raise exception 'Revisá las fechas'; end if;
  insert into public.horario_reemplazos (usuario_id, desde, hasta) values (p_usuario, p_desde, p_hasta);
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.horario_reemplazo_guardar(uuid, date, date) to authenticated;

create or replace function public.horario_reemplazo_borrar(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  delete from public.horario_reemplazos where id = p_id;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.horario_reemplazo_borrar(uuid) to authenticated;

-- ===== Resumen para el admin: horas del horario, costo estimado y comparacion con lo fichado =====
create or replace function public.horario_resumen(p_mes date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date; v_fin date := (date_trunc('month', p_mes) + interval '1 month - 1 day')::date;
        v_hoy date := (now() at time zone 'America/Argentina/Cordoba')::date;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  return jsonb_build_object(
    'personas', (select coalesce(jsonb_agg(z order by z->>'nombre'), '[]'::jsonb) from (
      select jsonb_build_object('empleado_id', p.id, 'nombre', p.nombre,
        'turnos', (select count(*) from public.horario_asignaciones a where a.empleado_id = p.id and a.fecha between v_ini and v_fin),
        'horas_horario', hh.h,
        'valor_hora', vh.v,
        'costo_estimado', round(coalesce(hh.h, 0) * coalesce(vh.v, 0), 2),
        'horas_fichadas', (select round(coalesce(sum(public._horas_turno(t.entrada, t.salida, t.tipo, t.horas_licencia)), 0), 2) from public.horas_turnos t
                            where t.empleado_id = p.id and t.tipo = 'trabajo' and t.fecha between v_ini and v_fin),
        'horas_horario_hasta_hoy', hh.h_hoy) as z
      from public._horario_personas(v_ini, v_fin) p
      cross join lateral (
        select round(coalesce(sum(public._horas_entre(
                 coalesce(a.entrada, case when a.turno = 'manana' then d.man_ini else d.tar_ini end),
                 coalesce(a.salida, case when a.turno = 'manana' then d.man_fin else d.tar_fin end))
                 * case when exists (select 1 from public.feriados f where f.fecha = a.fecha and coalesce(f.tipo, 'nacional') <> 'no_laborable') then 2 else 1 end), 0), 2) as h,
               round(coalesce(sum(public._horas_entre(
                 coalesce(a.entrada, case when a.turno = 'manana' then d.man_ini else d.tar_ini end),
                 coalesce(a.salida, case when a.turno = 'manana' then d.man_fin else d.tar_fin end))) filter (where a.fecha < v_hoy), 0), 2) as h_hoy
          from public.horario_asignaciones a cross join lateral public._horario_dia(a.fecha) d
         where a.empleado_id = p.id and a.fecha between v_ini and v_fin) hh
      cross join lateral (select coalesce((select t.valor_hora from public.empleado_tarifas t where t.empleado_id = p.id and t.desde <= v_fin order by t.desde desc limit 1),
                                          (select t.valor_hora from public.empleado_tarifas t where t.empleado_id = p.id order by t.desde limit 1)) as v) vh) q),
    -- dias pasados: tenia turno y no ficho / ficho y no tenia turno
    'diferencias', (select coalesce(jsonb_agg(x order by x->>'fecha', x->>'nombre'), '[]'::jsonb) from (
        select jsonb_build_object('fecha', a.fecha, 'nombre', e.nombre, 'turno', a.turno, 'tipo', 'no_ficho') as x
          from public.horario_asignaciones a join public.empleados e on e.id = a.empleado_id
         where a.fecha between v_ini and least(v_fin, v_hoy - 1)
           and not exists (select 1 from public.horas_turnos t where t.empleado_id = a.empleado_id and t.fecha = a.fecha
                            and (t.tipo = 'licencia' or (case when t.entrada < time '16:00' then 'manana' else 'tarde' end) = a.turno))
        union all
        select jsonb_build_object('fecha', t.fecha, 'nombre', e.nombre, 'turno', case when t.entrada < time '16:00' then 'manana' else 'tarde' end, 'tipo', 'sin_turno')
          from public.horas_turnos t join public.empleados e on e.id = t.empleado_id
         where t.tipo = 'trabajo' and t.fecha between v_ini and least(v_fin, v_hoy - 1) and not e.casual
           and exists (select 1 from public.horario_asignaciones h where h.fecha between v_ini and v_fin)
           and not exists (select 1 from public.horario_asignaciones a where a.empleado_id = t.empleado_id and a.fecha = t.fecha
                            and a.turno = case when t.entrada < time '16:00' then 'manana' else 'tarde' end)) w));
end;
$$;
grant execute on function public.horario_resumen(date) to authenticated;

-- Certificados: la app ya sabe que turno le tocaba (si estaba en el horario)
create or replace function public.certificado_turno_horario(p_id uuid)
returns text language sql stable security definer set search_path = public as $$
  select a.turno from public.certificados c join public.horario_asignaciones a on a.empleado_id = c.empleado_id and a.fecha = c.fecha_desde
   where c.id = p_id and public._es_gestor() order by a.turno desc limit 1
$$;
grant execute on function public.certificado_turno_horario(uuid) to authenticated;

-- Aviso al encargado que arma el horario (una sola vez): solo quien es encargado y no tiene baja programada
create or replace function public.horario_aviso_encargado()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.usuarios u where u.id = auth.uid() and u.rol = 'encargado' and u.activo and u.acceso_hasta is null)
     and not exists (select 1 from public.avisos_usuario a where a.usuario_id = auth.uid() and a.clave = 'horarios-encargado')
$$;
grant execute on function public.horario_aviso_encargado() to authenticated;

select 'horarios ok' as estado, (select count(*) from public._horario_dia('2027-01-05')) as prueba;
