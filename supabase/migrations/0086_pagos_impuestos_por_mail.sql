-- Gata Maula: los pagos de impuestos que manda el contador por mail entran al calendario.
--   * Un script en el Gmail de Lautaro manda a la app los PDF del contador; la IA decide si es un pago (cedulon, VEP, boleta) o no
--     (declaracion jurada, constancia, aviso del banco) y lee impuesto, periodo, importe, vencimiento y numero de pago.
--   * Si es un pago claro (importe, vencimiento, numero y concepto bien identificados), entra directo al calendario.
--     Si hay dudas, queda en "Para confirmar" dentro del calendario.
--   * Entra como una deuda (igual que una factura a pagar), con el concepto del estado de resultados que corresponde
--     (Contribucion municipal, Ingresos brutos, IVA...), asi al pagarlo desde el calendario queda todo registrado.
--   * No se duplica: el mismo pago (mismo impuesto, periodo, numero e importe) se carga una sola vez.
-- Correr UNA vez en el SQL Editor. Es seguro correrlo mas de una vez.

-- ============================================================ calendario: origen "mail"
alter table public.calendario_pagos drop constraint if exists calendario_pagos_origen_check;
alter table public.calendario_pagos add constraint calendario_pagos_origen_check check (origen in ('app', 'excel', 'mail'));

-- ============================================================ registro de pagos detectados en mails
create table if not exists public.impuestos_mail (
  id uuid primary key default gen_random_uuid(),
  huella text not null unique,
  mensaje_id text,
  remitente text,
  asunto text,
  archivo text,
  organismo text,
  impuesto text,
  concepto_eerr text,
  periodo text,
  identificador text,
  importe numeric(14,2),
  vencimiento date,
  confianza text,
  resumen text,
  estado text not null check (estado in ('cargado', 'para_confirmar', 'descartado')),
  egreso_id uuid references public.ingresos_egresos(id) on delete set null,
  calendario_id uuid references public.calendario_pagos(id) on delete set null,
  creado_en timestamptz not null default now(),
  resuelto_en timestamptz
);
create index if not exists impuestos_mail_estado_idx on public.impuestos_mail (estado);
alter table public.impuestos_mail enable row level security;
drop policy if exists impuestos_mail_select on public.impuestos_mail;
create policy impuestos_mail_select on public.impuestos_mail for select using (public.rol_actual() = 'admin');

-- mails que ya se leyeron (para no procesar dos veces el mismo)
create table if not exists public.mails_procesados (
  mensaje_id text primary key,
  remitente text,
  asunto text,
  resultado jsonb,
  procesado_en timestamptz not null default now()
);
alter table public.mails_procesados enable row level security;
drop policy if exists mails_procesados_select on public.mails_procesados;
create policy mails_procesados_select on public.mails_procesados for select using (public.rol_actual() = 'admin');

-- ============================================================ pasar un pago registrado al calendario (como deuda)
create or replace function public._impuesto_mail_cargar(p_id uuid)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  r record; v_user uuid; v_eg uuid; v_cal uuid;
begin
  select * into r from public.impuestos_mail where id = p_id for update;
  if not found then raise exception 'No se encontro el pago'; end if;
  if r.estado = 'cargado' then return r.calendario_id; end if;
  if coalesce(r.importe, 0) <= 0 or r.vencimiento is null then raise exception 'Faltan el importe o el vencimiento'; end if;
  select id into v_user from public.usuarios where rol = 'admin' and activo order by created_at limit 1;
  if v_user is null then raise exception 'No hay un administrador activo'; end if;

  insert into public.ingresos_egresos (fecha, concepto, monto, forma, estado_pago, origen, usuario_id, observaciones)
    values (public.hoy_ar(), coalesce(nullif(r.concepto_eerr, ''), 'OTROS EGRESOS'), r.importe, 'deuda_proveedores', 'pendiente', 'manual', v_user,
            left('Impuesto cargado desde el mail del contador: ' || coalesce(r.impuesto, '') || coalesce(' ' || r.periodo, '') || coalesce(' · N° ' || r.identificador, ''), 300))
    returning id into v_eg;

  -- la deuda crea sola su fila en el calendario (con plazo de 7 dias): se corrige con los datos reales del documento
  update public.calendario_pagos set
      fecha_vencimiento = r.vencimiento,
      proveedor_texto = coalesce(nullif(r.organismo, ''), 'Impuestos'),
      concepto = trim(coalesce(r.impuesto, 'Impuesto') || coalesce(' ' || r.periodo, '')),
      nro_factura = r.identificador,
      facturado = null,
      nota = nullif(left(coalesce(r.resumen, ''), 300), ''),
      origen = 'mail'
    where egreso_id = v_eg
    returning id into v_cal;

  update public.impuestos_mail set estado = 'cargado', egreso_id = v_eg, calendario_id = v_cal, resuelto_en = now() where id = p_id;
  return v_cal;
end;
$$;
revoke all on function public._impuesto_mail_cargar(uuid) from public;

-- ============================================================ lo usa el servidor (service_role) por cada pago que detecta la IA
create or replace function public.impuesto_mail_registrar(p_doc jsonb, p_directo boolean)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_org text := nullif(trim(p_doc->>'organismo'), '');
  v_imp text := nullif(trim(p_doc->>'impuesto'), '');
  v_per text := nullif(trim(p_doc->>'periodo'), '');
  v_ident text := nullif(trim(p_doc->>'identificador'), '');
  v_importe numeric := nullif(p_doc->>'importe', '')::numeric;
  v_venc date := nullif(p_doc->>'vencimiento', '')::date;
  v_huella text; v_id uuid; v_directo boolean := p_directo; v_dup int; v_resumen text := p_doc->>'resumen';
begin
  v_huella := md5(lower(coalesce(v_org, '') || '|' || coalesce(v_imp, '') || '|' || coalesce(v_per, '') || '|' || coalesce(v_ident, '') || '|' ||
                        coalesce(round(v_importe, 2)::text, '') || '|' || coalesce(v_venc::text, '')));
  if exists (select 1 from public.impuestos_mail where huella = v_huella) then
    return jsonb_build_object('estado', 'duplicado');
  end if;

  -- mismo impuesto y periodo ya cargado o por confirmar con otro importe: lo revisa una persona
  select count(*) into v_dup from public.impuestos_mail
   where estado in ('cargado', 'para_confirmar') and lower(coalesce(impuesto, '')) = lower(coalesce(v_imp, ''))
     and coalesce(periodo, '') = coalesce(v_per, '') and lower(coalesce(organismo, '')) = lower(coalesce(v_org, ''));
  if v_dup > 0 then
    v_directo := false;
    v_resumen := trim(coalesce(v_resumen, '') || ' · ATENCION: ya hay un pago de este mismo impuesto y periodo con otro importe o numero (puede ser un cedulon nuevo con intereses).');
  end if;
  if coalesce(v_importe, 0) <= 0 or v_venc is null then v_directo := false; end if;

  insert into public.impuestos_mail (huella, mensaje_id, remitente, asunto, archivo, organismo, impuesto, concepto_eerr, periodo, identificador,
                                     importe, vencimiento, confianza, resumen, estado)
    values (v_huella, p_doc->>'mensaje_id', p_doc->>'remitente', p_doc->>'asunto', p_doc->>'archivo', v_org, v_imp,
            nullif(trim(p_doc->>'concepto_eerr'), ''), v_per, v_ident, v_importe, v_venc, p_doc->>'confianza', v_resumen, 'para_confirmar')
    returning id into v_id;

  if v_directo then
    perform public._impuesto_mail_cargar(v_id);
    return jsonb_build_object('estado', 'cargado', 'id', v_id);
  end if;
  return jsonb_build_object('estado', 'para_confirmar', 'id', v_id);
end;
$$;
revoke all on function public.impuesto_mail_registrar(jsonb, boolean) from public;
grant execute on function public.impuesto_mail_registrar(jsonb, boolean) to service_role;

-- ============================================================ "Para confirmar" (solo admin)
create or replace function public.impuesto_mail_confirmar(p_id uuid, p_importe numeric, p_vencimiento date, p_concepto text)
returns uuid
language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  update public.impuestos_mail set importe = p_importe, vencimiento = p_vencimiento, concepto_eerr = coalesce(nullif(trim(p_concepto), ''), concepto_eerr)
   where id = p_id and estado = 'para_confirmar';
  if not found then raise exception 'Ese pago ya no esta para confirmar'; end if;
  return public._impuesto_mail_cargar(p_id);
end;
$$;
grant execute on function public.impuesto_mail_confirmar(uuid, numeric, date, text) to authenticated;

create or replace function public.impuesto_mail_descartar(p_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  update public.impuestos_mail set estado = 'descartado', resuelto_en = now() where id = p_id and estado = 'para_confirmar';
end;
$$;
grant execute on function public.impuesto_mail_descartar(uuid) to authenticated;

select 'listo' as resultado,
       (select count(*) from public.impuestos_mail) as pagos_registrados,
       (select count(*) from public.mails_procesados) as mails_procesados;
