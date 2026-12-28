-- 0102: el Estado de resultados no abria: invalid value "pago" for "YYYY".
--   Los recibos de sueldo, aguinaldos y adelantos (0099) guardan en lote_importacion 'pago-<id>' o 'adelanto-<id>',
--   y eerr_base / eerr_financiero leian siempre ese dato como un mes (AAAA-MM).
--   Ahora solo se usa como mes si tiene esa forma; si no, cuenta la fecha del egreso.
--   Cambia solo esa linea en las dos funciones de lectura: no toca ningun dato. Es seguro correrlo mas de una vez.
do $mig$
declare f regprocedure; d text; n text;
begin
  foreach f in array array['public.eerr_base(date,date)'::regprocedure, 'public.eerr_financiero(date,date)'::regprocedure] loop
    d := pg_get_functiondef(f);
    n := regexp_replace(d, 'to_date\(((ie\.)?lote_importacion) \|\| ''-01''', 'to_date(substring(\1 from ''^[0-9]{4}-[0-9]{2}$'') || ''-01''', 'g');
    if n <> d then execute n;
    elsif position('substring(' in d) = 0 then raise exception 'No encontre la linea a corregir en %', f;
    end if;
  end loop;
end
$mig$;
select p.proname as funcion, position('{4}-[0-9]{2}$' in pg_get_functiondef(p.oid)) > 0 as corregida
  from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname in ('eerr_base', 'eerr_financiero');
