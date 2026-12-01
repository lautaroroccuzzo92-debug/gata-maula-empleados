-- SOLO MIRA. Horas de noviembre 2026 por persona, segun la app (turnos de trabajo + licencias).
select e.nombre as empleado,
       count(*) filter (where h.tipo = 'trabajo') as turnos,
       round(sum(public._horas_turno(h.entrada, h.salida, h.tipo, h.horas_licencia)) filter (where h.tipo = 'trabajo'), 2) as horas_trabajadas,
       count(*) filter (where h.tipo = 'licencia') as dias_licencia,
       round(coalesce(sum(public._horas_turno(h.entrada, h.salida, h.tipo, h.horas_licencia)) filter (where h.tipo = 'licencia'), 0), 2) as horas_licencia,
       round(sum(public._horas_turno(h.entrada, h.salida, h.tipo, h.horas_licencia)), 2) as horas_total,
       e.casual
  from public.horas_turnos h join public.empleados e on e.id = h.empleado_id
 where h.fecha between date '2026-11-01' and date '2026-11-30'
 group by e.id, e.nombre, e.casual
 order by e.nombre;
