-- Gata Maula: Produccion muestra cuanto se vendio de cada lote y avisa los faltantes.
--   * produccion_saldos(): por cada producto elaborado que se lleva en el stock (y tuvo lotes en los ultimos 60 dias),
--     el stock actual (ya incluye lo elaborado, la merma y lo vendido por Postberry) y la porcion que se vende.
--     La pantalla reparte ese stock entre los lotes activos (se gasta primero el mas viejo) y muestra "Vendido" y "Queda".
--   * Si el stock da negativo en mas de 1 porcion (dip: 90 g; platos armados: 1 unidad; sin porcion fija: 10% de lo producido),
--     sale un aviso en Produccion y tienen que responder que paso. Las respuestas quedan en produccion_faltantes.
--   * produccion_responder_faltante(): anota la respuesta. Si no es "lo hicimos y no lo cargamos", termina los lotes activos
--     de ese producto (sin cambiar su merma) y deja el stock en 0 a partir de ahora (como un conteo).
--   * produccion_faltante_visto(): el administrador o el encargado lo marcan como visto en Alertas.
-- Correr UNA vez en el SQL Editor. Es seguro correrlo mas de una vez. No cambia lotes, stock ni ventas existentes.

create table if not exists public.produccion_faltantes (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.produccion_items(id) on delete cascade,
  insumo_id uuid references public.insumos(id) on delete set null,
  cantidad numeric(14,3) not null,
  unidad text not null,
  motivo text not null check (motivo in ('no_cargado', 'racion', 'postberry', 'otro')),
  detalle text,
  creado_por uuid references public.usuarios(id) on delete set null,
  created_at timestamptz not null default now(),
  visto_el timestamptz,
  visto_por uuid references public.usuarios(id) on delete set null
);
create index if not exists produccion_faltantes_fecha_idx on public.produccion_faltantes (created_at desc);
alter table public.produccion_faltantes enable row level security;
drop policy if exists produccion_faltantes_select on public.produccion_faltantes;
create policy produccion_faltantes_select on public.produccion_faltantes for select using (public.rol_actual() in ('admin', 'encargado'));

-- ============================================================ saldo de cada producto elaborado
create or replace function public.produccion_saldos()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if public.rol_actual() is null then raise exception 'Sin permiso'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('item_id', x.id, 'stock', round(x.stock, 3), 'unidad', x.unidad, 'porcion', x.porcion))
      from (
        select pi.id, s.cantidad_actual as stock, coalesce(s.unidad, i.unidad_medida) as unidad,
               case when coalesce(s.unidad, i.unidad_medida) = 'unidad' then 1
                    else (select min(ri.cantidad) / 1000 from public.receta_insumos ri
                           where ri.insumo_id = pi.insumo_id and ri.tipo_medida::text = 'gramos' and ri.cantidad > 0
                             and ri.receta_id in (select receta_id from public.pos_receta)) end as porcion
          from public.produccion_items pi
          join public.insumos i on i.id = pi.insumo_id
          join public.stock s on s.insumo_id = pi.insumo_id
         where coalesce(s.unidad, i.unidad_medida) in ('kg', 'unidad')
           and exists (select 1 from public.produccion_lotes l where l.item_id = pi.id and l.aplicar_stock
                        and (l.estado = 'activo' or l.elaborado_el >= public.hoy_ar() - 60))
      ) x
  ), '[]'::jsonb);
end;
$$;
grant execute on function public.produccion_saldos() to authenticated;

-- ============================================================ responder un faltante
create or replace function public.produccion_responder_faltante(p_item uuid, p_motivo text, p_detalle text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare it record; v_stock numeric; v_unid text; v_id uuid; l record; v_cerrados int := 0;
begin
  if public.rol_actual() is null then raise exception 'Sin permiso'; end if;
  if p_motivo not in ('no_cargado', 'racion', 'postberry', 'otro') then raise exception 'Motivo no valido'; end if;
  if p_motivo = 'otro' and nullif(trim(coalesce(p_detalle, '')), '') is null then raise exception 'Escribí qué pasó'; end if;
  select * into it from public.produccion_items where id = p_item;
  if not found or it.insumo_id is null then raise exception 'Ese producto no se lleva en el stock'; end if;
  select s.cantidad_actual, coalesce(s.unidad, i.unidad_medida) into v_stock, v_unid
    from public.stock s join public.insumos i on i.id = s.insumo_id where s.insumo_id = it.insumo_id for update of s;
  if not found then raise exception 'Ese producto no se lleva en el stock'; end if;
  if v_stock >= 0 then raise exception 'Ya no hay faltante de %', it.nombre; end if;

  insert into public.produccion_faltantes (item_id, insumo_id, cantidad, unidad, motivo, detalle, creado_por)
    values (p_item, it.insumo_id, -v_stock, v_unid, p_motivo, nullif(trim(coalesce(p_detalle, '')), ''), auth.uid())
    returning id into v_id;

  if p_motivo <> 'no_cargado' then
    -- se vendio todo: los lotes activos se terminan (la merma que ya tenian no cambia) y el stock queda en 0 desde ahora
    for l in select id from public.produccion_lotes where item_id = p_item and estado = 'activo' loop
      perform public.produccion_cerrar_lote(l.id, null, null);
      v_cerrados := v_cerrados + 1;
    end loop;
    perform public._contar_uno(it.insumo_id, 0, now(), auth.uid());
  end if;
  return jsonb_build_object('ok', true, 'id', v_id, 'faltante', round(-v_stock, 3), 'lotes_cerrados', v_cerrados);
end;
$$;
grant execute on function public.produccion_responder_faltante(uuid, text, text) to authenticated;

create or replace function public.produccion_faltante_visto(p_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() not in ('admin', 'encargado') then raise exception 'Sin permiso'; end if;
  update public.produccion_faltantes set visto_el = now(), visto_por = auth.uid() where id = p_id and visto_el is null;
end;
$$;
grant execute on function public.produccion_faltante_visto(uuid) to authenticated;

-- ============================================================ resultado: como quedaria hoy cada producto
select pi.nombre as producto, (s->>'stock')::numeric as stock, s->>'unidad' as unidad, (s->>'porcion')::numeric as porcion,
       case when (s->>'stock')::numeric < 0 then 'FALTANTE' else '' end as aviso
  from jsonb_array_elements((
    select coalesce(jsonb_agg(jsonb_build_object('item_id', x.id, 'stock', x.stock, 'unidad', x.unidad, 'porcion', x.porcion)), '[]'::jsonb)
      from (
        select pi.id, s.cantidad_actual as stock, coalesce(s.unidad, i.unidad_medida) as unidad,
               case when coalesce(s.unidad, i.unidad_medida) = 'unidad' then 1
                    else (select min(ri.cantidad) / 1000 from public.receta_insumos ri
                           where ri.insumo_id = pi.insumo_id and ri.tipo_medida::text = 'gramos' and ri.cantidad > 0
                             and ri.receta_id in (select receta_id from public.pos_receta)) end as porcion
          from public.produccion_items pi join public.insumos i on i.id = pi.insumo_id join public.stock s on s.insumo_id = pi.insumo_id
         where coalesce(s.unidad, i.unidad_medida) in ('kg', 'unidad')
           and exists (select 1 from public.produccion_lotes l where l.item_id = pi.id and l.aplicar_stock and (l.estado = 'activo' or l.elaborado_el >= public.hoy_ar() - 60))
      ) x)) s
  join public.produccion_items pi on pi.id = (s->>'item_id')::uuid
 order by (s->>'stock')::numeric;
