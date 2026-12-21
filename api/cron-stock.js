// api/cron-stock.js
// Lo llama Vercel todas las noches (ver vercel.json) para sacar la "foto" del stock valorizado del dia
// y aplicar las bajas programadas de usuarios y personal.
// Se protege con la variable CRON_SECRET (Vercel la manda sola en el encabezado Authorization).

import { supabaseAdmin } from './_auth.js';

export default async function handler(req, res) {
  const secreto = process.env.CRON_SECRET;
  if (!secreto || req.headers['authorization'] !== 'Bearer ' + secreto) {
    return res.status(401).json({ error: 'No autorizado' });
  }
  try {
    const admin = supabaseAdmin();
    // Bajas programadas (usuarios con acceso hasta una fecha, personal que dejó de trabajar)
    const { data: bajas } = await admin.rpc('tareas_diarias');
    const { data, error } = await admin.rpc('registrar_stock_valorizado');
    if (error) return res.status(500).json({ error: error.message });
    return res.status(200).json({ ok: true, total: data?.total, bajas });
  } catch (err) {
    return res.status(500).json({ error: err.message || 'Error interno.' });
  }
}
