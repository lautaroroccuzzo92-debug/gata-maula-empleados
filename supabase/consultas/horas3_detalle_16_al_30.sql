-- SOLO MIRA. Detalle de turnos del 16 al 30 de noviembre 2026 segun la app (para compararlo con la planilla dia por dia).
select h.fecha, e.nombre as empleado, to_char(h.entrada, 'HH24:MI') as entrada, to_char(h.salida, 'HH24:MI') as salida,
       round(public._horas_turno(h.entrada, h.salida, h.tipo, h.horas_licencia), 2) as horas, h.tipo, coalesce(h.nota, '') as nota
  from public.horas_turnos h join public.empleados e on e.id = h.empleado_id
 where h.fecha between date '2026-11-16' and date '2026-11-30'
 order by h.fecha, e.nombre, h.entrada;
