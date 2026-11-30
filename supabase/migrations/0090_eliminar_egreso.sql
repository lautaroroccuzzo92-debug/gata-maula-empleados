-- Gata Maula: el administrador puede ELIMINAR un movimiento de Egresos (por ejemplo un pago duplicado).
--   * Solo admin. Queda guardada una copia en egresos_eliminados (quien, cuando y el motivo), por si hay que recuperarlo.
--   * Si el movimiento era parte de una factura a pagar, el total del calendario se ajusta solo (si era el ultimo concepto, sale del calendario).
--   * Un movimiento que no es de una factura y estaba pendiente en el calendario, sale del calendario.
-- Correr UNA vez en el SQL Editor. Es seguro correrlo mas de una vez.

create table if not exists public.egresos_eliminados (
  id bigserial primary key,
  egreso_id uuid,
  datos jsonb not null,
  motivo text,
  usuario_id uuid references public.usuarios(id) on delete set null,
  creado_en timestamptz not null default now()
);
alter table public.egresos_eliminados enable row level security;
drop policy if exists egresos_eliminados_select on public.egresos_eliminados;
create policy egresos_eliminados_select on public.egresos_eliminados for select using (public.rol_actual() = 'admin');

create or replace function public.egreso_eliminar(p_id uuid, p_motivo text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  e record; v_tot numeric; v_n int;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  select * into e from public.ingresos_egresos where id = p_id;
  if not found then raise exception 'No se encontro el movimiento (puede que ya se haya eliminado)'; end if;

  insert into public.egresos_eliminados (egreso_id, datos, motivo, usuario_id) values (p_id, to_jsonb(e), nullif(trim(coalesce(p_motivo, '')), ''), auth.uid());

  if e.comprobante_id is not null then
    delete from public.ingresos_egresos where id = p_id;   -- la fila del calendario que apuntaba a este movimiento queda sin vinculo
    select coalesce(sum(monto), 0), count(*) into v_tot, v_n from public.ingresos_egresos
     where comprobante_id = e.comprobante_id and forma = 'deuda_proveedores' and estado_pago = 'pendiente';
    if v_n = 0 then
      delete from public.calendario_pagos where comprobante_id = e.comprobante_id and not pagado;
    else
      update public.calendario_pagos set total = v_tot where comprobante_id = e.comprobante_id and not pagado;
    end if;
  else
    delete from public.calendario_pagos where egreso_id = p_id and not pagado;
    delete from public.ingresos_egresos where id = p_id;
  end if;
  return jsonb_build_object('ok', true);
end;
$$;
grant execute on function public.egreso_eliminar(uuid, text) to authenticated;

select 'listo' as resultado;
