-- Gata Maula: alerta de productos repetidos en el stock.
--   * stock_posibles_repetidos(): pares de productos del stock cuyo nombre es casi el mismo (todas las palabras de uno estan en el otro,
--     ignorando acentos y plurales). Lo ven todos los roles en Stock.
--   * stock_unir_productos(conservar, quitar, sumar): solo admin. Une dos productos: recetas, facturas, ventas y produccion pasan al que queda.
--     Si sumar = true se suman las cantidades de los dos; si no, queda la cantidad del producto que se conserva.
--   * stock_repetidos_descartar(a, b): "no son el mismo producto" (deja de avisar de ese par).
-- Correr UNA vez en el SQL Editor. Es seguro correrlo mas de una vez.

create table if not exists public.stock_repetidos_descartados (
  a uuid not null,
  b uuid not null,
  creado_en timestamptz not null default now(),
  primary key (a, b)
);
alter table public.stock_repetidos_descartados enable row level security;
drop policy if exists stock_repetidos_descartados_select on public.stock_repetidos_descartados;
create policy stock_repetidos_descartados_select on public.stock_repetidos_descartados for select using (public.rol_actual() is not null);

create or replace function public.stock_posibles_repetidos()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if public.rol_actual() is null then raise exception 'Sin permiso'; end if;
  return coalesce((
    with n as (
      select s.insumo_id, trim(coalesce(i.marca || ' ', '') || i.nombre) as nombre, s.cantidad_actual, s.unidad,
             regexp_replace(public.normalizar_texto(trim(coalesce(i.marca || ' ', '') || i.nombre)), 'S\M', '', 'g') as norm
        from public.stock s join public.insumos i on i.id = s.insumo_id
    ), par as (
      select a.insumo_id as ida, b.insumo_id as idb, a.nombre as na, b.nombre as nb, a.cantidad_actual as ca, b.cantidad_actual as cb, a.unidad as ua, b.unidad as ub
        from n a join n b on a.insumo_id < b.insumo_id
       where greatest(public.similitud_palabras(a.norm, b.norm), public.similitud_palabras(b.norm, a.norm)) >= 1
         and least(array_length(string_to_array(a.norm, ' '), 1), array_length(string_to_array(b.norm, ' '), 1)) >= 2
         and not exists (select 1 from public.stock_repetidos_descartados d where (d.a = a.insumo_id and d.b = b.insumo_id) or (d.a = b.insumo_id and d.b = a.insumo_id))
       limit 60
    )
    select jsonb_agg(jsonb_build_object(
             'a', jsonb_build_object('id', ida, 'nombre', na, 'cantidad', ca, 'unidad', ua),
             'b', jsonb_build_object('id', idb, 'nombre', nb, 'cantidad', cb, 'unidad', ub)) order by na)
      from par
  ), '[]'::jsonb);
end;
$$;
grant execute on function public.stock_posibles_repetidos() to authenticated;

create or replace function public.stock_repetidos_descartar(p_a uuid, p_b uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() not in ('admin', 'encargado') then raise exception 'Sin permiso'; end if;
  insert into public.stock_repetidos_descartados (a, b) values (least(p_a, p_b), greatest(p_a, p_b)) on conflict do nothing;
end;
$$;
grant execute on function public.stock_repetidos_descartar(uuid, uuid) to authenticated;

create or replace function public.stock_unir_productos(p_conservar uuid, p_quitar uuid, p_sumar boolean)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_qty numeric; v_nombre text;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  if p_conservar = p_quitar then raise exception 'Son el mismo producto'; end if;
  select trim(coalesce(i.marca || ' ', '') || i.nombre), s.cantidad_actual into v_nombre, v_qty
    from public.insumos i left join public.stock s on s.insumo_id = i.id where i.id = p_conservar;
  if v_nombre is null then raise exception 'No se encontro el producto que se conserva'; end if;
  perform set_config('app.sin_historial', 'on', true);
  update public.recetas set insumo_id = p_conservar where insumo_id = p_quitar;
  update public.factura_items set insumo_id = p_conservar where insumo_id = p_quitar;
  delete from public.pos_vinculo v where v.insumo_id = p_quitar
     and exists (select 1 from public.pos_vinculo x where x.producto = v.producto and x.insumo_id = p_conservar);
  update public.pos_vinculo set insumo_id = p_conservar where insumo_id = p_quitar;
  update public.pos_consumo set insumo_id = p_conservar where insumo_id = p_quitar;
  perform public.insumo_unir_sistema(p_conservar, p_quitar);
  if not p_sumar and v_qty is not null then
    update public.stock set cantidad_actual = v_qty, ultima_actualizacion = now() where insumo_id = p_conservar;
  end if;
  return jsonb_build_object('ok', true, 'producto', v_nombre);
end;
$$;
grant execute on function public.stock_unir_productos(uuid, uuid, boolean) to authenticated;

select 'listo' as resultado;
