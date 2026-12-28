-- 0103: avisos para los proveedores que cobran una vez por semana (Zecor y Papu)
--   1) al anotar un pago: avisa si lo de esa semana ya figura pagado (para no anotarlo dos veces)
--   2) Alertas del admin: boletas a las que se les paso el dia de cobro sin un pago anotado,
--      con la opcion de pasarlas al proximo dia de cobro (si no paso a cobrar)
-- Solo crea funciones: no cambia ningun dato. Es seguro correrlo mas de una vez.

-- ============================================================ 1) ya figura pagado?
create or replace function public._pago_semanal_repetido(p_proveedor uuid, p_fecha date, p_monto numeric)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_nombre text; v_pct numeric; v_pend int; r record;
begin
  select nombre, coalesce(descuento_efectivo_pct, 0) into v_nombre, v_pct
    from public.proveedores where id = p_proveedor and pago_semanal_dia is not null;
  if not found or p_fecha is null or coalesce(p_monto, 0) <= 0 then return null; end if;

  -- si coincide con boletas pendientes (una sola o las de una semana) es un pago que falta: no se avisa
  select count(*) into v_pend from public.calendario_pagos
   where proveedor_id = p_proveedor and not pagado and total > 0 and (fecha_factura is null or fecha_factura <= p_fecha);
  if exists (
    select 1 from (
      select total as t from public.calendario_pagos
       where proveedor_id = p_proveedor and not pagado and total > 0 and (fecha_factura is null or fecha_factura <= p_fecha)
      union all
      select sum(total) from public.calendario_pagos
       where proveedor_id = p_proveedor and not pagado and total > 0 and (fecha_factura is null or fecha_factura <= p_fecha)
       group by fecha_vencimiento
    ) z where abs(z.t - p_monto) <= 500 or abs(z.t * (1 - v_pct / 100) - p_monto) <= 500
  ) then return null; end if;

  -- lo que ya figura pagado en esa semana, junto por dia de pago
  select x.fecha_pago, x.tot, x.n into r from (
    select fecha_pago, sum(total) as tot, count(*) as n from public.calendario_pagos
     where proveedor_id = p_proveedor and pagado and total > 0 and fecha_pago between p_fecha - 6 and p_fecha + 6
     group by fecha_pago) x
   where v_pend = 0 or abs(x.tot - p_monto) <= 500 or abs(x.tot * (1 - v_pct / 100) - p_monto) <= 500
   order by least(abs(x.tot - p_monto), abs(x.tot * (1 - v_pct / 100) - p_monto)), abs(x.fecha_pago - p_fecha)
   limit 1;
  if not found then return null; end if;
  return jsonb_build_object('proveedor', v_nombre, 'fecha_pago', r.fecha_pago, 'total', r.tot, 'boletas', r.n, 'descuento_pct', v_pct);
end;
$$;
revoke all on function public._pago_semanal_repetido(uuid, date, numeric) from public, anon, authenticated;

create or replace function public.pago_semanal_repetido(p_proveedor uuid, p_fecha date, p_monto numeric)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if coalesce(public.rol_actual()::text, '') not in ('admin', 'encargado') then raise exception 'Sin permiso'; end if;
  return public._pago_semanal_repetido(p_proveedor, p_fecha, p_monto);
end;
$$;
revoke all on function public.pago_semanal_repetido(uuid, date, numeric) from public, anon;
grant execute on function public.pago_semanal_repetido(uuid, date, numeric) to authenticated;

-- ============================================================ 2) paso el dia de cobro y no hay pago
create or replace function public._proximo_cobro(p_dia int)
returns date
language sql stable set search_path = public as $$
  select public.hoy_ar() + ((p_dia - extract(isodow from public.hoy_ar())::int + 7) % 7)
$$;
revoke all on function public._proximo_cobro(int) from public, anon, authenticated;

create or replace function public._pagos_semanales_atrasados()
returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(to_jsonb(g) order by g.vencimiento, g.proveedor), '[]'::jsonb) from (
    select p.id as proveedor_id, p.nombre as proveedor, coalesce(p.descuento_efectivo_pct, 0) as descuento_pct,
           min(c.fecha_vencimiento) as vencimiento, public._proximo_cobro(p.pago_semanal_dia::int) as proximo, sum(c.total) as total,
           jsonb_agg(jsonb_build_object('id', c.id, 'fecha_factura', c.fecha_factura, 'total', c.total) order by c.fecha_factura, c.id) as boletas
      from public.calendario_pagos c join public.proveedores p on p.id = c.proveedor_id
     where p.pago_semanal_dia is not null and not c.pagado and c.total > 0 and c.fecha_vencimiento < public.hoy_ar()
     group by p.id) g
$$;
revoke all on function public._pagos_semanales_atrasados() from public, anon, authenticated;

create or replace function public.pagos_semanales_atrasados()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if coalesce(public.rol_actual()::text, '') <> 'admin' then raise exception 'Solo el administrador.'; end if;
  return public._pagos_semanales_atrasados();
end;
$$;
revoke all on function public.pagos_semanales_atrasados() from public, anon;
grant execute on function public.pagos_semanales_atrasados() to authenticated;

-- "No paso a cobrar": las boletas atrasadas pasan al proximo dia de cobro (se juntan con las de esa semana)
create or replace function public.pago_semanal_pasar(p_boletas uuid[])
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  if coalesce(public.rol_actual()::text, '') <> 'admin' then raise exception 'Solo el administrador.'; end if;
  update public.calendario_pagos c
     set fecha_vencimiento = public._proximo_cobro(p.pago_semanal_dia::int),
         nota = trim(coalesce(c.nota || ' · ', '') || 'No paso a cobrar el ' || to_char(c.fecha_vencimiento, 'DD/MM'))
    from public.proveedores p
   where p.id = c.proveedor_id and p.pago_semanal_dia is not null and c.id = any(p_boletas)
     and not c.pagado and c.fecha_vencimiento < public.hoy_ar();
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'boletas', v_n);
end;
$$;
revoke all on function public.pago_semanal_pasar(uuid[]) from public, anon;
grant execute on function public.pago_semanal_pasar(uuid[]) to authenticated;

-- ============================================================ control (solo lectura)
select public._pagos_semanales_atrasados() as atrasados,
       (select public._pago_semanal_repetido(id, '2026-12-18', 277820) from public.proveedores where nombre = 'PAPU CUISINE') as debe_avisar,
       (select public._pago_semanal_repetido(id, '2026-12-28', 248670) from public.proveedores where nombre = 'PAPU CUISINE') as debe_ser_null;
