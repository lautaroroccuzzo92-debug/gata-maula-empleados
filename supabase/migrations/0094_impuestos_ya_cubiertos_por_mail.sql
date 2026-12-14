-- Gata Maula: impuestos y gastos que llegan por mail y que NO hay que pagar desde el calendario.
--   * Ingresos Brutos: el contador manda la declaracion jurada. Casi nunca hay que pagar (las retenciones y el saldo a favor
--     lo cubren), pero el impuesto del mes es un costo real: se anota el "Impuesto determinado" de la declaracion como
--     INGRESOS BRUTOS en el mes del periodo (ej. la de octubre, el 31/10).
--   * Pagos ya hechos (ej. Tasa de Comercio e Industria con su comprobante de pago): se anotan como gasto pagado en la fecha del pago.
--   * Comprobante fiscal mensual del banco (comisiones y mantenimiento de cuenta): GASTOS BANCARIOS, en la fecha del comprobante.
--   * Entran como egreso pagado por banco: NO van al calendario y NO marcan como pagada ninguna factura del calendario.
--   * No se duplica: el mismo gasto (concepto, periodo, importe y fecha) se anota una sola vez; si ya hay uno del mismo
--     concepto y periodo con otro importe (ej. una rectificativa), queda en "Para confirmar".
-- Correr UNA vez en el SQL Editor. Es seguro correrlo mas de una vez.

alter table public.impuestos_mail add column if not exists tipo text not null default 'pago';

create or replace function public._impuesto_mail_anotar_gasto(p_id uuid)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  r record; v_user uuid; v_eg uuid;
begin
  select * into r from public.impuestos_mail where id = p_id for update;
  if not found then raise exception 'No se encontro el gasto'; end if;
  if r.estado = 'cargado' then return r.egreso_id; end if;
  if coalesce(r.importe, 0) <= 0 or r.vencimiento is null or nullif(r.concepto_eerr, '') is null then
    raise exception 'Faltan el importe, la fecha o el concepto';
  end if;
  select id into v_user from public.usuarios where rol = 'admin' and activo order by created_at limit 1;
  if v_user is null then raise exception 'No hay un administrador activo'; end if;

  -- que no se "concilie" con una factura del calendario del mismo importe
  perform set_config('app.sin_conciliar', '1', true);
  insert into public.ingresos_egresos (fecha, concepto, monto, forma, estado_pago, fecha_pago, medio_pago, origen, usuario_id, observaciones)
    values (r.vencimiento, r.concepto_eerr, r.importe, 'egreso_banco', 'pagado', r.vencimiento,
            case when r.tipo = 'ddjj_iibb' then 'retenciones y saldo a favor' else 'banco' end, 'manual', v_user,
            left(case when r.tipo = 'ddjj_iibb' then 'Impuesto del mes según la declaración jurada del contador: '
                      else 'Gasto ya pagado, desde el mail: ' end
                 || coalesce(r.impuesto, '') || coalesce(' ' || r.periodo, '') || coalesce(' · N° ' || r.identificador, ''), 300))
    returning id into v_eg;
  perform set_config('app.sin_conciliar', '', true);

  update public.impuestos_mail set estado = 'cargado', egreso_id = v_eg, resuelto_en = now() where id = p_id;
  return v_eg;
end;
$$;
revoke all on function public._impuesto_mail_anotar_gasto(uuid) from public;

-- lo usa el servidor (service_role) por cada declaracion de IIBB, pago ya hecho o comprobante del banco que detecta la IA.
-- p_doc: tipo ('ddjj_iibb' | 'pagado'), concepto_eerr, periodo, importe, fecha (AAAA-MM-DD), organismo, impuesto, identificador,
--        confianza, resumen, mensaje_id, remitente, asunto, archivo
create or replace function public.impuesto_mail_gasto(p_doc jsonb, p_directo boolean)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_tipo text := coalesce(nullif(trim(p_doc->>'tipo'), ''), 'pagado');
  v_conc text := nullif(trim(p_doc->>'concepto_eerr'), '');
  v_per text := nullif(trim(p_doc->>'periodo'), '');
  v_importe numeric := nullif(p_doc->>'importe', '')::numeric;
  v_fecha date := nullif(p_doc->>'fecha', '')::date;
  v_resumen text := p_doc->>'resumen';
  v_directo boolean := p_directo; v_huella text; v_id uuid;
begin
  v_huella := md5(lower('gasto|' || v_tipo || '|' || coalesce(v_conc, '') || '|' || coalesce(v_per, '') || '|' ||
                        coalesce(round(v_importe, 2)::text, '') || '|' || coalesce(v_fecha::text, '')));
  if exists (select 1 from public.impuestos_mail where huella = v_huella) then
    return jsonb_build_object('estado', 'duplicado');
  end if;

  if exists (select 1 from public.impuestos_mail where tipo = v_tipo and estado in ('cargado', 'para_confirmar')
               and coalesce(concepto_eerr, '') = coalesce(v_conc, '') and coalesce(periodo, '') = coalesce(v_per, '')
               and v_tipo = 'ddjj_iibb') then
    v_directo := false;
    v_resumen := trim(coalesce(v_resumen, '') || ' · ATENCION: ya hay una declaracion de este mismo periodo (puede ser una rectificativa).');
  end if;
  if coalesce(v_importe, 0) <= 0 or v_fecha is null or v_conc is null then v_directo := false; end if;

  insert into public.impuestos_mail (huella, tipo, mensaje_id, remitente, asunto, archivo, organismo, impuesto, concepto_eerr, periodo,
                                     identificador, importe, vencimiento, confianza, resumen, estado)
    values (v_huella, v_tipo, p_doc->>'mensaje_id', p_doc->>'remitente', p_doc->>'asunto', p_doc->>'archivo',
            nullif(trim(p_doc->>'organismo'), ''), nullif(trim(p_doc->>'impuesto'), ''), v_conc, v_per,
            nullif(trim(p_doc->>'identificador'), ''), v_importe, v_fecha, p_doc->>'confianza',
            trim(coalesce(v_resumen, '') || ' · Ya pagado o cubierto: al confirmarlo se anota como gasto, no va al calendario.'), 'para_confirmar')
    returning id into v_id;

  if v_directo then
    perform public._impuesto_mail_anotar_gasto(v_id);
    return jsonb_build_object('estado', 'cargado', 'id', v_id);
  end if;
  return jsonb_build_object('estado', 'para_confirmar', 'id', v_id);
end;
$$;
revoke all on function public.impuesto_mail_gasto(jsonb, boolean) from public;
grant execute on function public.impuesto_mail_gasto(jsonb, boolean) to service_role;

-- "Para confirmar": un gasto ya pagado se anota como gasto; un pago a realizar va al calendario (como antes)
create or replace function public.impuesto_mail_confirmar(p_id uuid, p_importe numeric, p_vencimiento date, p_concepto text)
returns uuid
language plpgsql security definer set search_path = public as $$
declare v_tipo text;
begin
  if public.rol_actual() <> 'admin' then raise exception 'Sin permiso'; end if;
  update public.impuestos_mail set importe = p_importe, vencimiento = p_vencimiento, concepto_eerr = coalesce(nullif(trim(p_concepto), ''), concepto_eerr)
   where id = p_id and estado = 'para_confirmar'
   returning tipo into v_tipo;
  if not found then raise exception 'Ese pago ya no esta para confirmar'; end if;
  if v_tipo in ('ddjj_iibb', 'pagado') then return public._impuesto_mail_anotar_gasto(p_id); end if;
  return public._impuesto_mail_cargar(p_id);
end;
$$;
grant execute on function public.impuesto_mail_confirmar(uuid, numeric, date, text) to authenticated;

select 'listo' as resultado, (select count(*) from public.impuestos_mail) as registrados;
