// api/certificado.js
// Certificados médicos: el PDF ya está subido al bucket privado "documentos" (certificados/<empleado>/<archivo>.pdf).
// Acá la IA lo lee (fechas y días de reposo, motivo, profesional, matrícula), se controla el plazo
// (hasta 48 h después del último día de reposo, salvo que el admin lo habilite) y se avisa al celular del admin.
// También sirve para mandar un aviso de prueba al celular del admin ({ probar: true }).

import { supabaseAdmin, requireUsuario } from './_auth.js';
import { esErrorSinCredito, avisarSinCredito, avisoSinCreditoResuelto } from './_ia.js';
import { enviarPushRoles, enviarPushUsuario } from './_push.js';

const PROMPT = `Sos un asistente que lee certificados médicos de empleados de un bar en Argentina (Gata Maula).
Devolvé SOLO un JSON (sin texto antes ni después, sin markdown) con estos campos:
{
  "es_certificado_medico": true/false,
  "fecha_certificado": "YYYY-MM-DD" o null (la fecha en que el profesional firmó o emitió el certificado),
  "fecha_inicio_reposo": "YYYY-MM-DD" o null (primer día de reposo o licencia; si no lo dice, el día del certificado),
  "fecha_fin_reposo": "YYYY-MM-DD" o null (último día de reposo; si dice "X días de reposo", contá desde el primer día incluido),
  "dias_reposo": número o null,
  "horas_reposo": número o null (solo si indica horas en vez de días),
  "motivo": texto corto o null (diagnóstico o motivo, tal cual figura),
  "profesional": nombre o null,
  "matricula": número de matrícula (M.P./M.N.) o null,
  "especialidad": texto o null,
  "firma_visible": true/false/null,
  "sello_visible": true/false/null,
  "legible": true/false,
  "observaciones": texto corto o null (cualquier cosa rara: enmiendas, fechas que no cierran, datos ilegibles)
}
Reglas: las fechas argentinas se escriben día/mes/año. Si el año no figura, usá el año más cercano a la fecha de hoy que se indica.
Nunca inventes datos: si algo no aparece, null.`;

function hoyAR() {
  return new Date(Date.now() - 3 * 3600 * 1000).toISOString().slice(0, 10);
}
function sumarDias(iso, n) {
  const [y, m, d] = iso.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, d + n)).toISOString().slice(0, 10);
}
function fechaValida(s) {
  return typeof s === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(s) ? s : null;
}
function ddmm(iso) {
  const [y, m, d] = iso.split('-');
  return `${d}/${m}/${y}`;
}

export default async function handler(req, res) {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'POST, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization');
  if (req.method === 'OPTIONS') return res.status(200).end();
  if (req.method !== 'POST') return res.status(405).json({ error: 'Método no permitido' });

  try {
    const admin = supabaseAdmin();
    const u = await requireUsuario(req, admin);
    const body = req.body || {};

    // Aviso de prueba al celular de quien lo pide (solo admin)
    if (body.probar) {
      if (u.rol !== 'admin') return res.status(403).json({ error: 'Solo el administrador.' });
      const n = await enviarPushUsuario(admin, req, u.usuario_id, {
        title: '🔔 Gata Maula', body: '¡Listo! Los avisos llegan a este celular.', url: '/', tag: 'prueba'
      });
      return res.status(200).json({ ok: true, enviados: n });
    }

    const { empleado_id, path, nombre_archivo } = body;
    if (!path || typeof path !== 'string' || !path.startsWith('certificados/')) {
      return res.status(400).json({ error: 'Falta el archivo del certificado.' });
    }
    const gestor = ['admin', 'encargado'].includes(u.rol);
    let q = admin.from('empleados').select('id,nombre,cert_fuera_plazo_hasta');
    q = empleado_id && gestor ? q.eq('id', empleado_id) : q.eq('usuario_id', u.usuario_id);
    const { data: emp } = await q.maybeSingle();
    if (!emp) {
      return res.status(400).json({ error: 'Tu usuario no está vinculado a una persona del personal. Pedile a un encargado que suba el certificado por vos.' });
    }
    if (path.split('/')[1] !== emp.id) {
      return res.status(400).json({ error: 'El archivo no corresponde a esa persona.' });
    }

    const { data: blob, error: errDesc } = await admin.storage.from('documentos').download(path);
    if (errDesc || !blob) return res.status(400).json({ error: 'No encontré el archivo subido. Probá de nuevo.' });
    const base64 = Buffer.from(await blob.arrayBuffer()).toString('base64');

    // Lectura con IA (si falla, igual se guarda y Lautaro lo revisa a mano)
    let ia = null;
    let iaError = null;
    const apiKey = process.env.ANTHROPIC_API_KEY;
    if (apiKey) {
      try {
        const r = await fetch('https://api.anthropic.com/v1/messages', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', 'x-api-key': apiKey, 'anthropic-version': '2023-06-01' },
          body: JSON.stringify({
            model: 'claude-sonnet-5',
            max_tokens: 1024,
            system: PROMPT,
            messages: [{
              role: 'user',
              content: [
                { type: 'document', source: { type: 'base64', media_type: 'application/pdf', data: base64 } },
                { type: 'text', text: `Hoy es ${ddmm(hoyAR())}. Leé este certificado y devolvé el JSON.` }
              ]
            }]
          })
        });
        const data = await r.json();
        if (!r.ok) {
          if (esErrorSinCredito(data.error?.message)) await avisarSinCredito(admin, 'lectura de certificados');
          iaError = data.error?.message || 'error de la IA';
        } else {
          await avisoSinCreditoResuelto(admin);
          const txt = ((data.content || []).find((b) => b.type === 'text')?.text || '').trim()
            .replace(/^```json/i, '').replace(/^```/, '').replace(/```$/, '').trim();
          ia = JSON.parse(txt);
        }
      } catch (e) {
        iaError = 'No se pudo leer el certificado con la IA';
      }
    } else {
      iaError = 'Falta ANTHROPIC_API_KEY';
    }

    // Período de reposo y plazo: hasta 48 h después de que termina el último día de reposo
    let desde = fechaValida(ia?.fecha_inicio_reposo) || fechaValida(ia?.fecha_certificado);
    let hasta = fechaValida(ia?.fecha_fin_reposo);
    if (!hasta && desde) {
      const dias = Number(ia?.dias_reposo);
      hasta = dias >= 1 ? sumarDias(desde, Math.round(dias) - 1) : desde;
    }
    if (desde && hasta && hasta < desde) hasta = desde;
    let enPlazo = null;
    let limiteTxt = null;
    if (hasta) {
      const fin = sumarDias(hasta, 3); // 00:00 del tercer día después = fin del plazo
      const [y, m, d] = fin.split('-').map(Number);
      const limite = Date.UTC(y, m - 1, d, 3, 0, 0); // medianoche de Argentina (UTC-3)
      enPlazo = Date.now() <= limite;
      limiteTxt = ddmm(sumarDias(hasta, 2));
    }

    let autorizado = false;
    if (enPlazo === false) {
      const hab = emp.cert_fuera_plazo_hasta ? new Date(emp.cert_fuera_plazo_hasta).getTime() : 0;
      if (hab > Date.now()) {
        autorizado = true;
        await admin.from('empleados').update({ cert_fuera_plazo_hasta: null }).eq('id', emp.id);
      } else {
        await admin.storage.from('documentos').remove([path]);
        return res.status(422).json({
          error: `El certificado es por ${desde === hasta ? 'el ' + ddmm(desde) : 'del ' + ddmm(desde) + ' al ' + ddmm(hasta)}. ` +
            `Se podía presentar hasta el ${limiteTxt} a las 23:59 (48 horas después del último día de reposo), así que ya no se puede subir. ` +
            'Si hubo un motivo, hablalo con Lautaro: él puede habilitarte para presentarlo.'
        });
      }
    }

    const { data: cert, error: errIns } = await admin.from('certificados').insert({
      empleado_id: emp.id, subido_por: u.usuario_id, path, nombre_archivo: nombre_archivo || null,
      ia: ia ? { ...ia, ...(iaError ? { error: iaError } : {}) } : (iaError ? { error: iaError } : null),
      fecha_desde: desde, fecha_hasta: hasta, en_plazo: enPlazo, fuera_plazo_autorizado: autorizado
    }).select('id').single();
    if (errIns) return res.status(500).json({ error: 'No se pudo guardar el certificado: ' + errIns.message });

    const periodo = desde ? (desde === hasta ? ddmm(desde) : `${ddmm(desde)} al ${ddmm(hasta)}`) : 'fecha sin leer';
    await enviarPushRoles(admin, req, ['admin'], {
      title: '🩺 Nuevo certificado médico',
      body: `${emp.nombre} subió un certificado (${periodo}). Tocá para revisarlo.`,
      url: '/?ir=certificados', tag: 'cert-' + cert.id,
      actions: [{ action: 'ahora', title: 'Lo leo ahora' }, { action: 'despues', title: 'Lo leo después' }]
    });

    return res.status(200).json({
      ok: true, id: cert.id, nombre: emp.nombre, desde, hasta, en_plazo: enPlazo, autorizado,
      leido: !!ia, motivo: ia?.motivo || null, es_certificado: ia ? ia.es_certificado_medico !== false : null
    });
  } catch (err) {
    return res.status(err.status || 500).json({ error: err.status ? err.message : 'Error interno: ' + err.message });
  }
}
