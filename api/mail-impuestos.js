// api/mail-impuestos.js
// Recibe los mails del contador que manda el script de Gmail de Lautaro (Google Apps Script), le pide a la IA que decida si cada
// documento es un PAGO (cedulon, VEP, boleta con importe y vencimiento) o no (declaracion jurada, constancia, aviso del banco),
// y carga los pagos al calendario. Si hay dudas, quedan en "Para confirmar".
//
// No usa la sesion de un usuario: se protege con una clave compartida (variable MAIL_WEBHOOK_SECRET de Vercel).
// Los PDF se mandan a la IA para leerlos y NO se guardan: solo queda lo que se carga al calendario.

import crypto from 'crypto';
import { supabaseAdmin } from './_auth.js';
import { esErrorSinCredito, avisarSinCredito, avisoSinCreditoResuelto, MSG_SIN_CREDITO_USUARIO } from './_ia.js';

// Conceptos del estado de resultados que pueden corresponder a un pago de impuestos o servicios
const CONCEPTOS = [
  'IVA', 'INGRESOS BRUTOS', 'CONTRIBUCION MUNICIPAL', 'AUTONOMOS', 'ANTICIPO GANANCIAS',
  'CARGAS SOCIALES - APORTES Y CONTRIB.', 'SINDICATO', 'HONORARIOS PROFESIONALES', 'SEGUROS', 'SADAIC', 'BROMATOLOGA',
  'ADICAPIF', 'RECOLECCION BASURA', 'IMPUESTO AL DEBITO Y CREDITO', 'GASTOS BANCARIOS', 'ALQUILER', 'LUZ', 'AGUA', 'GAS',
  'INTERNET, TELEFONIA, NUBES'
];

const SYSTEM_PROMPT = `Sos el asistente administrativo de un local gastronómico de Córdoba, Argentina. Te llegan los mails que manda el contador (texto del mail y adjuntos PDF o imágenes) con documentos de impuestos y cargas. Tu trabajo es decidir qué es cada documento y, si es un PAGO A REALIZAR, extraer sus datos.

Devolvé SOLO un JSON, sin texto antes ni después ni bloques de código, con esta forma:
{"documentos":[{"archivo":"nombre del adjunto o 'cuerpo del mail'","clasificacion":"pago|ddjj_ingresos_brutos|pago_realizado|gastos_bancarios|declaracion|informativo|otro","organismo":"quién cobra (ej. Municipalidad de Córdoba, ARCA, Rentas de Córdoba, Banco...)","impuesto":"nombre del impuesto o tasa (ej. Comercio e Industria, Ingresos Brutos, IVA, F.931 Cargas sociales, Autónomos)","concepto_eerr":"uno de la lista permitida o null","periodo":"AAAA-MM si es mensual, o el texto del período","identificador":"número de cedulón, VEP, boleta, declaración o pago, o null","importe":0,"vencimiento":"AAAA-MM-DD o null","fecha_pago":"AAAA-MM-DD o null","confianza":"alta|media|baja","resumen":"una frase corta en español"}]}

Reglas de clasificación (muy importantes):
- "pago": un cedulón de pago, VEP, boleta, volante o liquidación que pide pagar un importe MAYOR A CERO con una fecha de vencimiento, y que TODAVÍA NO se pagó. Un mismo PDF con varios pagos genera un documento por cada pago.
- "ddjj_ingresos_brutos": la declaración jurada mensual de Ingresos Brutos (ej. "IIBB Local Córdoba Mensual", SIFERE, Rentas). En "importe" va el IMPUESTO DETERMINADO del mes (el impuesto antes de restar retenciones, percepciones y saldos a favor), NO el "total a pagar" ni el "total a favor". En "periodo" va el mes declarado como AAAA-MM (ej. "Anticipo 202610" o "período 10-2026" = "2026-10"). concepto_eerr = INGRESOS BRUTOS.
- "pago_realizado": el comprobante o recibo de un impuesto o servicio que YA se pagó (con fecha de pago, "pagado", "comprobante de pago"). En "importe" va lo pagado y en "fecha_pago" la fecha en que se pagó. Si el mismo mail trae el cedulón y también su comprobante de pago, devolvé SOLO el "pago_realizado" (no el "pago"), porque ya está pagado.
- "gastos_bancarios": el comprobante fiscal o liquidación electrónica mensual que manda un banco con las comisiones y gastos que cobró de la cuenta. En "importe" va el TOTAL con IVA, en "fecha_pago" la fecha del comprobante y en "periodo" el mes AAAA-MM. concepto_eerr = GASTOS BANCARIOS.
- "declaracion": cualquier otra declaración jurada o constancia de presentación (que no sea de Ingresos Brutos). NO es un pago, aunque muestre montos.
- "informativo": avisos, novedades, cambios de comisiones o tarifas, comunicados del banco o de organismos. No hay nada que pagar.
- "otro": cualquier otra cosa.
- Si dudás entre "pago" y otra clase, elegí la otra y poné confianza "baja".

Reglas de datos:
- "importe": número en pesos con punto decimal, sin símbolo ni separador de miles (ej. 248719.70). Los números argentinos usan punto para miles y coma para decimales: "248.719,70" es 248719.70.
- "vencimiento" y "fecha_pago": en formato AAAA-MM-DD (las fechas argentinas son DD/MM/AAAA). Si el documento muestra varios vencimientos con distinto importe, usá el primero (el menor importe sin recargos).
- "concepto_eerr": elegí el más parecido de esta lista o null si ninguno corresponde: ${CONCEPTOS.join(' | ')}. Ejemplos: tasa de Comercio e Industria de la Municipalidad = CONTRIBUCION MUNICIPAL; Ingresos Brutos de Rentas de Córdoba = INGRESOS BRUTOS; IVA = IVA; F.931 o SUSS = CARGAS SOCIALES - APORTES Y CONTRIB.
- "confianza": "alta" solo si el documento dice con claridad que es un pago a realizar y se leen sin ambigüedad el importe, el vencimiento y el número de pago. Si algo es dudoso o ilegible, "media" o "baja".
- No inventes datos: si algo no está, null.
- No copies en el resumen datos personales como CUIT, DNI ni domicilio.`;

function claveValida(recibida) {
  const esperada = process.env.MAIL_WEBHOOK_SECRET || '';
  if (!esperada || !recibida) return false;
  const a = Buffer.from(String(recibida));
  const b = Buffer.from(esperada);
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

const esFechaIso = (s) => /^\d{4}-\d{2}-\d{2}$/.test(String(s || '')) && !isNaN(Date.parse(s));
// '2026-10' -> '2026-10-31'
const ultimoDiaDelMes = (aaaamm) => {
  const [a, m] = aaaamm.split('-').map(Number);
  return aaaamm + '-' + String(new Date(Date.UTC(a, m, 0)).getUTCDate()).padStart(2, '0');
};

export default async function handler(req, res) {
  if (req.method !== 'POST') return res.status(405).json({ error: 'Método no permitido' });
  if (!process.env.MAIL_WEBHOOK_SECRET) return res.status(500).json({ error: 'Falta cargar MAIL_WEBHOOK_SECRET en las variables de entorno de Vercel.' });
  if (!claveValida(req.headers['x-webhook-secret'])) return res.status(401).json({ error: 'Clave incorrecta.' });

  try {
    const admin = supabaseAdmin();
    const apiKey = process.env.ANTHROPIC_API_KEY;
    if (!apiKey) return res.status(500).json({ error: 'Falta cargar ANTHROPIC_API_KEY en las variables de entorno de Vercel.' });

    const { mensaje_id, de, asunto, fecha, cuerpo, adjuntos } = req.body || {};
    if (!mensaje_id) return res.status(400).json({ error: 'Falta el id del mensaje.' });

    // un mail ya leido no se vuelve a procesar
    const { data: previo } = await admin.from('mails_procesados').select('mensaje_id').eq('mensaje_id', mensaje_id).maybeSingle();
    if (previo) return res.status(200).json({ ok: true, ya_procesado: true });

    const archivos = (Array.isArray(adjuntos) ? adjuntos : []).filter(a => a && a.base64 && /^(application\/pdf|image\/(jpeg|png|webp|gif))$/.test(a.mediaType || '')).slice(0, 5);
    const bloques = [];
    archivos.forEach((a) => {
      bloques.push({ type: 'text', text: 'Adjunto: ' + (a.nombre || 'sin nombre') });
      bloques.push(a.mediaType === 'application/pdf'
        ? { type: 'document', source: { type: 'base64', media_type: 'application/pdf', data: a.base64 } }
        : { type: 'image', source: { type: 'base64', media_type: a.mediaType, data: a.base64 } });
    });
    bloques.push({
      type: 'text',
      text: `Hoy es ${new Date().toISOString().slice(0, 10)}.\nMail de: ${String(de || '').slice(0, 200)}\nAsunto: ${String(asunto || '').slice(0, 300)}\nFecha: ${String(fecha || '').slice(0, 40)}\nTexto del mail:\n${String(cuerpo || '').slice(0, 5000)}\n\nClasificá cada documento y devolvé el JSON.`
    });

    const resp = await fetch('https://api.anthropic.com/v1/messages', {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-api-key': apiKey, 'anthropic-version': '2023-06-01' },
      body: JSON.stringify({ model: process.env.ANTHROPIC_MODEL || 'claude-sonnet-5-5', max_tokens: 3000, system: SYSTEM_PROMPT, messages: [{ role: 'user', content: bloques }] })
    });
    const data = await resp.json();
    if (!resp.ok) {
      if (esErrorSinCredito(data?.error?.message)) {
        await avisarSinCredito(admin, 'mails del contador');
        return res.status(503).json({ error: MSG_SIN_CREDITO_USUARIO });
      }
      return res.status(502).json({ error: data?.error?.message || 'Error al consultar a la IA.' });
    }
    await avisoSinCreditoResuelto(admin);

    const texto = ((data.content || []).find(b => b.type === 'text') || {}).text || '';
    let parsed;
    try {
      const limpio = texto.trim().replace(/^```json/i, '').replace(/^```/, '').replace(/```$/, '').trim();
      parsed = JSON.parse(limpio);
    } catch (e) {
      const m = texto.match(/\{[\s\S]*\}/);
      try { parsed = m ? JSON.parse(m[0]) : null; } catch (e2) { parsed = null; }
    }
    if (!parsed || !Array.isArray(parsed.documentos)) return res.status(502).json({ error: 'No se pudo interpretar la respuesta de la IA.' });

    const resultados = [];
    const docs = parsed.documentos;
    // si el mismo mail trae el comprobante de pago, el cedulon de ese mismo concepto ya esta pagado: no va al calendario
    const pagadosEnElMail = new Set(docs.filter(d => d.clasificacion === 'pago_realizado' && d.concepto_eerr).map(d => d.concepto_eerr));
    for (const d of docs) {
      const clase = String(d.clasificacion || 'otro');
      if (clase === 'ddjj_ingresos_brutos' || clase === 'pago_realizado' || clase === 'gastos_bancarios') {
        // gastos que NO se pagan desde el calendario: se anotan directo como gasto del mes
        const importe = Number(d.importe);
        const concepto = clase === 'ddjj_ingresos_brutos' ? 'INGRESOS BRUTOS' : clase === 'gastos_bancarios' ? 'GASTOS BANCARIOS'
          : (CONCEPTOS.includes(d.concepto_eerr) ? d.concepto_eerr : null);
        const periodo = /^\d{4}-\d{2}$/.test(String(d.periodo || '')) ? d.periodo : (d.periodo || null);
        // la declaracion de IIBB cuenta el ultimo dia del mes declarado; el resto, el dia en que se pago
        const fecha = clase === 'ddjj_ingresos_brutos'
          ? (/^\d{4}-\d{2}$/.test(String(periodo || '')) ? ultimoDiaDelMes(periodo) : null)
          : (esFechaIso(d.fecha_pago) ? d.fecha_pago : null);
        const directo = d.confianza === 'alta' && importe > 0 && !!fecha && !!concepto;
        const { data: r, error } = await admin.rpc('impuesto_mail_gasto', {
          p_doc: {
            tipo: clase === 'ddjj_ingresos_brutos' ? 'ddjj_iibb' : 'pagado',
            mensaje_id, remitente: String(de || '').slice(0, 200), asunto: String(asunto || '').slice(0, 300), archivo: d.archivo || null,
            organismo: d.organismo || null, impuesto: d.impuesto || null, concepto_eerr: concepto, periodo, identificador: d.identificador ? String(d.identificador).trim() : null,
            importe: importe > 0 ? importe : null, fecha, confianza: d.confianza || null, resumen: d.resumen || null
          },
          p_directo: directo
        });
        if (error) return res.status(500).json({ error: 'No se pudo anotar el gasto: ' + error.message });
        resultados.push({ archivo: d.archivo, clasificacion: clase, importe: importe || null, fecha, estado: r?.estado });
        continue;
      }
      if (clase !== 'pago') { resultados.push({ archivo: d.archivo, clasificacion: clase }); continue; }
      if (d.concepto_eerr && pagadosEnElMail.has(d.concepto_eerr)) { resultados.push({ archivo: d.archivo, clasificacion: 'pago', estado: 'ya_pagado_en_el_mail' }); continue; }
      const importe = Number(d.importe);
      const concepto = CONCEPTOS.includes(d.concepto_eerr) ? d.concepto_eerr : null;
      const identificador = d.identificador ? String(d.identificador).trim() : null;
      // entra directo solo si es un pago claro: importe, vencimiento, numero de pago y concepto bien identificados
      const directo = d.confianza === 'alta' && importe > 0 && esFechaIso(d.vencimiento) && !!identificador && !!concepto;
      const { data: r, error } = await admin.rpc('impuesto_mail_registrar', {
        p_doc: {
          mensaje_id, remitente: String(de || '').slice(0, 200), asunto: String(asunto || '').slice(0, 300), archivo: d.archivo || null,
          organismo: d.organismo || null, impuesto: d.impuesto || null, concepto_eerr: concepto, periodo: d.periodo || null, identificador,
          importe: importe > 0 ? importe : null, vencimiento: esFechaIso(d.vencimiento) ? d.vencimiento : null,
          confianza: d.confianza || null, resumen: d.resumen || null
        },
        p_directo: directo
      });
      if (error) return res.status(500).json({ error: 'No se pudo registrar el pago: ' + error.message });
      resultados.push({ archivo: d.archivo, clasificacion: 'pago', impuesto: d.impuesto, importe: importe || null, vencimiento: d.vencimiento || null, estado: r?.estado });
    }

    await admin.from('mails_procesados').upsert({ mensaje_id, remitente: String(de || '').slice(0, 200), asunto: String(asunto || '').slice(0, 300), resultado: resultados });
    return res.status(200).json({ ok: true, resultados });
  } catch (err) {
    return res.status(err.status || 500).json({ error: err.message || 'Error interno.' });
  }
}
