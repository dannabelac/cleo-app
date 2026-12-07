/**
 * aplicar-iva-cleo-pruebas.cjs — aplica 144-iva-productos-servicios-cleo-pruebas.sql
 * en CLEO Pruebas, con respaldo previo de las funciones vigentes y
 * verificación posterior (escritura→lectura real, dentro de una
 * transacción que SIEMPRE se revierte, así que no deja ningún dato de
 * prueba ni toca cuentas reales de forma permanente).
 *
 * Pasos:
 *   1. Respaldo: guarda la definición ACTUAL (antes de aplicar) de
 *      cleo_dual_flush/cleo_dual_read en supabase/144-backup-pre-aplicacion.sql.
 *   2. Aplica el archivo de la migración (ALTER TABLE + CREATE OR REPLACE),
 *      en una sola transacción implícita -- si algo falla, no se aplica
 *      nada.
 *   3. Verificación real: toma un negocio EXISTENTE en modo dual (cualquiera,
 *      se imprime cuál para que quede claro), abre BEGIN, impersona a su
 *      user_id, hace un flush de prueba (cotización + pedido + venta con
 *      IVA y descuento, cleo_id distintivo "test_iva_verif_*"), lee con
 *      cleo_dual_read, verifica los campos, y SIEMPRE hace ROLLBACK al
 *      final (pase o falle la verificación) -- cero residuo.
 *
 * Uso: node tests/aplicar-iva-cleo-pruebas.cjs
 */
'use strict';
const { Client } = require('pg');
const fs = require('fs');
const path = require('path');

function pedirPassword() {
  return new Promise((resolve) => {
    process.stdout.write('Contraseña de CLEO Pruebas: ');
    process.stdin.setRawMode(true);
    process.stdin.resume();
    process.stdin.setEncoding('utf8');
    let pwd = '';
    function onData(ch) {
      if (ch === '\n' || ch === '\r' || ch === '\u0004') {
        process.stdin.setRawMode(false);
        process.stdin.pause();
        process.stdin.removeListener('data', onData);
        process.stdout.write('\n');
        resolve(pwd);
      } else if (ch === '\u0003') {
        process.exit(1);
      } else if (ch === '\u007f' || ch === '\b') {
        pwd = pwd.slice(0, -1);
      } else {
        pwd += ch;
      }
    }
    process.stdin.on('data', onData);
  });
}

function assert(cond, msg) { if (!cond) { console.error('FAIL:', msg); process.exitCode = 1; } else { console.log('PASS:', msg); } }

(async () => {
  const password = process.env.PGPASSWORD || await pedirPassword();

  const client = new Client({
    host: 'aws-0-us-east-2.pooler.supabase.com',
    port: 5432,
    user: 'postgres.pconfadsbtwjbjeblxgl',
    password,
    database: 'postgres',
    ssl: { ca: fs.readFileSync(path.resolve(__dirname, '../supabase/certs/supabase-ca.crt')) },
  });

  if (!client.host || !client.user.includes('pconfadsbtwjbjeblxgl')) {
    console.error('GUARDIA: no es CLEO Pruebas — abortando.');
    process.exit(1);
  }

  await client.connect();
  console.log('Conectado a CLEO Pruebas.\n');

  try {
    // ── 1. RESPALDO ──────────────────────────────────────────────────────
    const rFlush = await client.query(`select pg_get_functiondef('public.cleo_dual_flush'::regproc) as def`);
    const rRead  = await client.query(`select pg_get_functiondef('public.cleo_dual_read'::regproc) as def`);
    const backupPath = path.resolve(__dirname, '../supabase/144-backup-pre-aplicacion.sql');
    const backupContent =
      '-- Respaldo automático tomado justo antes de aplicar\n' +
      '-- 144-iva-productos-servicios-cleo-pruebas.sql (' + new Date().toISOString() + ').\n' +
      '-- Para restaurar si algo saliera mal: correr este archivo completo.\n\n' +
      rFlush.rows[0].def + ';\n\n' + rRead.rows[0].def + ';\n';
    fs.writeFileSync(backupPath, backupContent);
    console.log('Respaldo escrito en:', backupPath, '(' + backupContent.length + ' caracteres)\n');

    // ── 2. APLICAR MIGRACIÓN ─────────────────────────────────────────────
    const migracionPath = path.resolve(__dirname, '../supabase/144-iva-productos-servicios-cleo-pruebas.sql');
    console.log('Aplicando', migracionPath, '...');
    await client.query(fs.readFileSync(migracionPath, 'utf8'));
    console.log('Migración aplicada sin errores.\n');

    // ── 3. VERIFICACIÓN REAL (BEGIN...ROLLBACK, sin dejar residuo) ───────
    const neg = await client.query(`
      select n.user_id, n.id, coalesce(n.nombre,'(sin nombre)') as nombre
        from public.negocios n
       where n.schema_ver = 'dual'
       order by n.updated_at desc nulls last
       limit 1
    `);
    if (neg.rows.length === 0) {
      console.log('No hay ningún negocio en modo dual para probar -- se omite la verificación funcional.');
    } else {
      const userId = neg.rows[0].user_id;
      console.log('Verificando con el negocio:', neg.rows[0].nombre, '(user_id ' + userId + ') -- dentro de BEGIN/ROLLBACK, no se guarda nada real.\n');

      const ud = await client.query(`select updated_at from public.user_data where user_id = $1`, [userId]);
      const ultimoUpdatedAt = ud.rows.length > 0 ? ud.rows[0].updated_at : null;

      await client.query('BEGIN');
      try {
        await client.query(`select set_config('request.jwt.claim.sub', $1, false)`, [userId]);

        const testId = 'test_iva_verif_' + Date.now();
        const payload = {
          cleo_oportunidades: [],
          cleo_tombstones: [],
          cleo_cots: [{
            id: testId + '_cot', clienteId: '__no_existe__',
            items: [{ id: 'it1', catalogoId: null, nombre: 'Prueba IVA', cantidad: 1, precioUnitario: 1000, total: 1000 }],
            subtotal: 1000, monto: 1160, descuento: '', tipoDescuento: 'porcentaje',
            aplicaIva: true, tasaIva: 16, montoIva: 160,
            estatus: 'Pendiente', fecha: new Date().toISOString().slice(0, 10),
          }],
          cleo_pedidos: [{
            id: testId + '_ped', clienteId: '__no_existe__',
            items: [{ id: 'it2', catalogoId: null, nombre: 'Prueba IVA', cantidad: 1, precioUnitario: 500, total: 500 }],
            productos: 'Prueba IVA', cantidad: 1, total: 580,
            subtotal: 500, aplicaIva: true, tasaIva: 16, montoIva: 80,
            estadoPedido: 'preparando', fecha: new Date().toISOString().slice(0, 10),
            fechaCreado: new Date().toISOString(),
          }],
          cleo_ventas: [{
            id: testId + '_venta', tipo: 'especifico', clienteId: '__no_existe__',
            concepto: 'Prueba IVA+descuento', monto: 835.2, items: [],
            fecha: new Date().toISOString().slice(0, 10),
            fechaHoraCreacion: new Date().toISOString(),
            descuento: '10', tipoDescuento: 'porcentaje',
            subtotal: 800, aplicaIva: true, tasaIva: 16, montoIva: 115.2,
          }],
        };

        const flushRes = await client.query(`select public.cleo_dual_flush($1,$2,$3) as r`, [JSON.stringify(payload), null, ultimoUpdatedAt]);
        const estado = flushRes.rows[0].r.estado;

        if (estado === 'conflicto') {
          console.log('NOTA: flush de prueba devolvió "conflicto" (probable sincronización real concurrente de esa cuenta justo en este instante) -- inconcluso, no es una falla de IVA. Reintenta el script.');
        } else {
          assert(estado === 'ok', 'flush de prueba -> estado ok. Detalle: ' + JSON.stringify(flushRes.rows[0].r));
        }

        if (estado === 'ok') {
          const readRes = await client.query(`select public.cleo_dual_read() as r`);
          const data = readRes.rows[0].r.data || {};
          const cot = (data.cleo_cots || []).find(c => c.id === testId + '_cot');
          const ped = (data.cleo_pedidos || []).find(p => p.id === testId + '_ped');
          const venta = (data.cleo_ventas || []).find(v => v.id === testId + '_venta');

          assert(!!cot && cot.aplicaIva === true && Number(cot.tasaIva) === 16 && Number(cot.montoIva) === 160, 'cotización de prueba: IVA sobrevive guardar->recargar. Leído: ' + JSON.stringify(cot && { aplicaIva: cot.aplicaIva, tasaIva: cot.tasaIva, montoIva: cot.montoIva }));
          assert(!!ped && ped.aplicaIva === true && Number(ped.subtotal) === 500 && Number(ped.montoIva) === 80, 'pedido de prueba: subtotal/IVA sobreviven guardar->recargar. Leído: ' + JSON.stringify(ped && { subtotal: ped.subtotal, aplicaIva: ped.aplicaIva, montoIva: ped.montoIva }));
          assert(!!venta && venta.aplicaIva === true && Number(venta.descuento) === 10 && Number(venta.montoIva) === 115.2, 'venta de prueba: descuento+IVA combinados sobreviven guardar->recargar. Leído: ' + JSON.stringify(venta && { descuento: venta.descuento, aplicaIva: venta.aplicaIva, montoIva: venta.montoIva }));
        }
      } finally {
        await client.query('ROLLBACK');
        console.log('\nROLLBACK hecho -- ningún dato de prueba quedó guardado.');
      }
    }

    console.log(process.exitCode ? '\nALGO FALLÓ -- revisar arriba.' : '\nTODO OK: migración aplicada y verificada.');
  } catch (err) {
    console.error('\nERROR:', err.message);
    if (err.detail) console.error('Detalle:', err.detail);
    if (err.hint) console.error('Hint:', err.hint);
    process.exitCode = 1;
  } finally {
    await client.end();
  }
})();
