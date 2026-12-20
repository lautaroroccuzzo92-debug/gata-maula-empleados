// api/_push.js
// Avisos al celular (notificaciones web push). Las claves VAPID viven en la tabla config_privada (solo la lee el servidor).
// Nunca rompe la respuesta: si algo falla, no se manda el aviso y listo.

import webpush from 'web-push';

async function configurar(admin, req) {
  const { data } = await admin.from('config_privada').select('clave,valor').in('clave', ['vapid_public', 'vapid_private']);
  const pub = (data || []).find((r) => r.clave === 'vapid_public')?.valor;
  const priv = (data || []).find((r) => r.clave === 'vapid_private')?.valor;
  if (!pub || !priv) return false;
  const host = req.headers['x-forwarded-host'] || req.headers.host || 'gatamaula.app';
  webpush.setVapidDetails('https://' + String(host).split(',')[0].trim(), pub, priv);
  return true;
}

// Manda el aviso a todos los celulares de los usuarios con esos roles. Devuelve cuántos se mandaron.
export async function enviarPushRoles(admin, req, roles, payload) {
  try {
    if (!(await configurar(admin, req))) return 0;
    const { data: usuarios } = await admin.from('usuarios').select('id').in('rol', roles).eq('activo', true);
    const ids = (usuarios || []).map((u) => u.id);
    if (!ids.length) return 0;
    return await enviarA(admin, ids, payload);
  } catch (e) {
    return 0;
  }
}

export async function enviarPushUsuario(admin, req, usuarioId, payload) {
  try {
    if (!(await configurar(admin, req))) return 0;
    return await enviarA(admin, [usuarioId], payload);
  } catch (e) {
    return 0;
  }
}

async function enviarA(admin, usuarioIds, payload) {
  const { data: subs } = await admin.from('push_suscripciones').select('id,endpoint,p256dh,auth').in('usuario_id', usuarioIds);
  let n = 0;
  for (const s of subs || []) {
    try {
      await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, JSON.stringify(payload), { TTL: 86400, urgency: 'high' });
      n++;
    } catch (e) {
      // El celular ya no acepta avisos (se desinstaló la app o se revocó el permiso): se borra la suscripción
      if (e && (e.statusCode === 404 || e.statusCode === 410)) {
        await admin.from('push_suscripciones').delete().eq('id', s.id);
      }
    }
  }
  return n;
}
