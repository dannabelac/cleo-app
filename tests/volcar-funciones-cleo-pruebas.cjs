/**
 * volcar-funciones-cleo-pruebas.cjs — igual que ejecutar-sql.cjs (misma
 * conexión, mismo guardia de "solo CLEO Pruebas", misma contraseña
 * interactiva) pero en vez de imprimir el resultado en una tabla (que
 * console.table corta en textos largos), escribe la definición completa de
 * cleo_dual_flush y cleo_dual_read a dos archivos .sql locales.
 *
 * Uso: node tests/volcar-funciones-cleo-pruebas.cjs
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
    const r1 = await client.query(`select pg_get_functiondef('public.cleo_dual_flush'::regproc) as def`);
    const r2 = await client.query(`select pg_get_functiondef('public.cleo_dual_read'::regproc) as def`);

    const outDir = path.resolve(__dirname, '../supabase');
    const f1 = path.join(outDir, 'vigente-cleo-pruebas-cleo_dual_flush.sql');
    const f2 = path.join(outDir, 'vigente-cleo-pruebas-cleo_dual_read.sql');
    fs.writeFileSync(f1, r1.rows[0].def + '\n');
    fs.writeFileSync(f2, r2.rows[0].def + '\n');

    console.log('Escrito:', f1, '(' + r1.rows[0].def.length + ' caracteres)');
    console.log('Escrito:', f2, '(' + r2.rows[0].def.length + ' caracteres)');
    console.log('\nListo, sin errores.');
  } catch (err) {
    console.error('\nERROR:', err.message);
    process.exit(1);
  } finally {
    await client.end();
  }
})();
