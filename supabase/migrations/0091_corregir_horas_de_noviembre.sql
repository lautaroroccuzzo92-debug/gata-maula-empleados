-- Gata Maula: correccion de las horas de noviembre 2026 (segun la planilla de horas y lo que confirmo Lautaro).
--   * 3/11: se carga el dia completo que faltaba (Basti, Manu, Rocio en dos turnos; Facu pasa de un turno vacio de 14:05 a 10:32-15:34).
--   * Lucas: licencia por enfermedad con certificado del 3 al 5/11, 7 horas por dia.
--   * Manu 4/11: el turno de la manana termina 15:47. Manu 7/11: termina 17:43. Manu 10/11 (feriado): entra 20:05.
--   * Rocio 10/11 (feriado): un solo turno de 10:30 a 15:08. Lucas 25/11: entra 10:30.
--   * Manu 20/11: se borra el turno que estaba cargado dos veces. Se borra el turno vacio de Rocio del 28/11.
--   * Alex y Ulises: empleados casuales, $5.000 la hora; se cargan sus 6 turnos de noviembre.
--   (Lucas y Rocio del 26/11 ya estaban bien en la app: el error estaba en la planilla.)
-- ANTES de correrla: bajar una copia de seguridad (Ajustes > Copia de seguridad).
-- Correr UNA vez en el SQL Editor y mandar el resultado. Es seguro correrlo mas de una vez.

drop table if exists _res91;
create temp table _res91 (orden serial, seccion text, detalle text);

create or replace function pg_temp._turno(p_nombre text, p_fecha date, p_ent time, p_sal time) returns text
language plpgsql as $$
declare v uuid;
begin
  select id into v from public.empleados where lower(nombre) = lower(p_nombre);
  if v is null then return 'NO ENCONTRE a ' || p_nombre; end if;
  if exists (select 1 from public.horas_turnos where empleado_id = v and fecha = p_fecha and entrada = p_ent and salida is not distinct from p_sal) then return 'ya estaba cargado'; end if;
  insert into public.horas_turnos (empleado_id, fecha, entrada, salida, tipo, nota)
    values (v, p_fecha, p_ent, p_sal, 'trabajo', 'Cargado desde la planilla de horas (correccion de noviembre)');
  return 'cargado';
end
$$;

create or replace function pg_temp._cambiar(p_nombre text, p_fecha date, p_ent_vieja time, p_sal_vieja time, p_ent_nueva time, p_sal_nueva time) returns text
language plpgsql as $$
declare n int;
begin
  update public.horas_turnos h set entrada = p_ent_nueva, salida = p_sal_nueva
    from public.empleados e
   where e.id = h.empleado_id and lower(e.nombre) = lower(p_nombre) and h.fecha = p_fecha and h.entrada = p_ent_vieja and h.salida is not distinct from p_sal_vieja;
  get diagnostics n = row_count;
  return case when n > 0 then 'corregido' else 'no encontre ese turno (o ya estaba corregido)' end;
end
$$;

do $$
declare n int; v uuid; r record;
begin
  -- ------------------------------------------------------------ Alex y Ulises: casuales a $5.000 la hora
  insert into public.empleados (nombre, casual) select 'Alex', true where not exists (select 1 from public.empleados where lower(nombre) = 'alex');
  insert into public.empleados (nombre, casual) select 'Ulises', true where not exists (select 1 from public.empleados where lower(nombre) = 'ulises');
  update public.empleados set casual = true where lower(nombre) in ('alex', 'ulises') and not casual;
  insert into public.empleado_tarifas (empleado_id, desde, valor_hora)
    select e.id, date '2026-11-01', 5000 from public.empleados e
     where lower(e.nombre) in ('alex', 'ulises') and not exists (select 1 from public.empleado_tarifas t where t.empleado_id = e.id);
  insert into _res91 (seccion, detalle) values ('CASUALES', 'Alex y Ulises dados de alta como casuales ($5.000 la hora, si no tenian otra tarifa)');

  -- ------------------------------------------------------------ turnos que faltaban
  for r in select * from (values
      ('Basti',  date '2026-11-03', time '17:30', time '00:33'),
      ('Manu',   date '2026-11-03', time '17:32', time '00:33'),
      ('Rocío',  date '2026-11-03', time '10:58', time '15:31'),
      ('Rocío',  date '2026-11-03', time '19:25', time '00:33'),
      ('Alex',   date '2026-11-05', time '19:40', time '00:20'),
      ('Alex',   date '2026-11-12', time '19:35', time '23:50'),
      ('Alex',   date '2026-11-18', time '20:08', time '23:30'),
      ('Alex',   date '2026-11-20', time '20:08', time '00:36'),
      ('Alex',   date '2026-11-27', time '19:40', time '00:10'),
      ('Ulises', date '2026-11-29', time '18:28', time '22:48')
    ) as t(quien, dia, ent, sal)
  loop
    insert into _res91 (seccion, detalle) values ('TURNO NUEVO', r.quien || ' ' || to_char(r.dia, 'DD/MM') || ' ' || to_char(r.ent, 'HH24:MI') || ' a ' || to_char(r.sal, 'HH24:MI') || ': ' || pg_temp._turno(r.quien, r.dia, r.ent, r.sal));
  end loop;

  -- Facu 3/11: el turno vacio de 14:05 pasa a 10:32-15:34
  insert into _res91 (seccion, detalle) values ('TURNO CORREGIDO', 'Facu 03/11 14:05-14:05 -> 10:32-15:34: ' || pg_temp._cambiar('Facu', date '2026-11-03', time '14:05', time '14:05', time '10:32', time '15:34'));

  -- ------------------------------------------------------------ Lucas: licencia por enfermedad 3, 4 y 5/11 (7 horas por dia)
  select id into v from public.empleados where lower(nombre) = 'lucas';
  if v is null then
    insert into _res91 (seccion, detalle) values ('LICENCIA', 'NO ENCONTRE a Lucas');
  else
    for r in select d::date as dia from generate_series(date '2026-11-03', date '2026-11-05', interval '1 day') d loop
      if exists (select 1 from public.horas_turnos where empleado_id = v and fecha = r.dia and tipo = 'licencia') then
        insert into _res91 (seccion, detalle) values ('LICENCIA', 'Lucas ' || to_char(r.dia, 'DD/MM') || ': ya estaba cargada');
      else
        insert into public.horas_turnos (empleado_id, fecha, entrada, salida, tipo, horas_licencia, nota)
          values (v, r.dia, null, null, 'licencia', 7, 'Licencia por enfermedad (certificado)');
        insert into _res91 (seccion, detalle) values ('LICENCIA', 'Lucas ' || to_char(r.dia, 'DD/MM') || ': 7 horas de licencia por enfermedad cargadas');
      end if;
    end loop;
  end if;

  -- ------------------------------------------------------------ turnos mal cargados
  insert into _res91 (seccion, detalle) values
    ('TURNO CORREGIDO', 'Manu 04/11 salida 19:39 -> 15:47: ' || pg_temp._cambiar('Manu', date '2026-11-04', time '10:31', time '19:39', time '10:31', time '15:47')),
    ('TURNO CORREGIDO', 'Manu 07/11 salida 19:55 -> 17:43: ' || pg_temp._cambiar('Manu', date '2026-11-07', time '12:03', time '19:55', time '12:03', time '17:43')),
    ('TURNO CORREGIDO', 'Lucas 25/11 entrada 12:20 -> 10:30: ' || pg_temp._cambiar('Lucas', date '2026-11-25', time '12:20', time '16:01', time '10:30', time '16:01')),
    ('TURNO CORREGIDO', 'Manu 10/11 (feriado) entrada 20:26 -> 20:05: ' || pg_temp._cambiar('Manu', date '2026-11-10', time '20:26', time '22:47', time '20:05', time '22:47')),
    ('TURNO CORREGIDO', 'Rocio 10/11 (feriado) primer tramo -> 10:30 a 15:08: ' || pg_temp._cambiar('Rocío', date '2026-11-10', time '10:26', time '11:33', time '10:30', time '15:08'));

  -- Rocio 10/11: el segundo tramo (11:33-15:08) ya quedo incluido en el turno de 10:30 a 15:08
  delete from public.horas_turnos h using public.empleados e
   where e.id = h.empleado_id and lower(e.nombre) = 'rocío' and h.fecha = date '2026-11-10' and h.entrada = time '11:33' and h.salida = time '15:08'
     and exists (select 1 from public.horas_turnos x where x.empleado_id = h.empleado_id and x.fecha = h.fecha and x.entrada = time '10:30' and x.salida = time '15:08');
  get diagnostics n = row_count;
  insert into _res91 (seccion, detalle) values ('TURNO BORRADO', 'Rocio 10/11 tramo 11:33-15:08 (ya incluido): ' || n);

  -- ------------------------------------------------------------ duplicados y turnos vacios
  delete from public.horas_turnos
   where id in (
     select id from (
       select h.id, row_number() over (partition by h.empleado_id, h.fecha, h.entrada, h.salida order by h.created_at, h.id) as k
         from public.horas_turnos h join public.empleados e on e.id = h.empleado_id
        where lower(e.nombre) = 'manu' and h.fecha = date '2026-11-20' and h.entrada = time '17:36' and h.salida = time '01:53'
     ) z where z.k > 1);
  get diagnostics n = row_count;
  insert into _res91 (seccion, detalle) values ('TURNO BORRADO', 'Manu 20/11 turno duplicado: ' || n);

  delete from public.horas_turnos h using public.empleados e
   where e.id = h.empleado_id and lower(e.nombre) = 'rocío' and h.fecha = date '2026-11-28' and h.entrada = time '17:31' and h.salida = time '17:31';
  get diagnostics n = row_count;
  insert into _res91 (seccion, detalle) values ('TURNO BORRADO', 'Rocio 28/11 turno vacio 17:31-17:31: ' || n);
end
$$;

-- ============================================================ resultado: horas de noviembre como las pagaria la app (feriados al doble, licencia aparte)
select x.seccion, x.detalle
  from (
    select orden, seccion, detalle from _res91
    union all
    select 1000 + row_number() over (order by e.nombre), 'HORAS A PAGAR (noviembre)',
           e.nombre || ' · normales ' || round(coalesce(c.hn, 0), 2) || ' · feriado ' || round(coalesce(c.hf, 0), 2) || ' x2 · licencia ' || round(coalesce(c.hl, 0), 2)
           || ' · TOTAL ' || round(coalesce(c.hn, 0) + 2 * coalesce(c.hf, 0) + coalesce(c.hl, 0), 2) || ' h'
           || coalesce(' · $' || to_char(round((coalesce(c.hn, 0) + 2 * coalesce(c.hf, 0) + coalesce(c.hl, 0)) * t.valor_hora), 'FM999G999G999') || ' a $' || round(t.valor_hora) || '/h', '')
      from public.empleados e
      join lateral (
        select sum(public._horas_turno(h.entrada, h.salida, h.tipo, h.horas_licencia)) filter (where h.tipo = 'trabajo' and not coalesce(f.paga_doble, false)) as hn,
               sum(public._horas_turno(h.entrada, h.salida, h.tipo, h.horas_licencia)) filter (where h.tipo = 'trabajo' and coalesce(f.paga_doble, false)) as hf,
               sum(public._horas_turno(h.entrada, h.salida, h.tipo, h.horas_licencia)) filter (where h.tipo = 'licencia') as hl
          from public.horas_turnos h left join public.feriados f on f.fecha = h.fecha
         where h.empleado_id = e.id and h.fecha between date '2026-11-01' and date '2026-11-30'
      ) c on true
      left join lateral (select valor_hora from public.empleado_tarifas t where t.empleado_id = e.id and t.desde <= date '2026-11-30' order by t.desde desc limit 1) t on true
     where c.hn is not null or c.hf is not null or c.hl is not null
  ) x
 order by x.orden;
