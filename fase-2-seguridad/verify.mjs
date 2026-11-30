// Verificación del informe Fase 2 y pruebas D1/D2/E1/F1 (más A/B/C).
// Uso:
//   node verify.mjs --target microcredenciales_equipo_test --tests
//   node verify.mjs --target microcredenciales_equipo --confirm-real

import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const require = createRequire(new URL('../sync/package.json', import.meta.url));
const pg = require('pg');

const ROOT = fileURLToPath(new URL('../', import.meta.url));
const ENV_FILE = path.join(ROOT, '.env');
const TEST_DB = 'microcredenciales_equipo_test';

const argv = process.argv.slice(2);
const flag = (name) => argv.includes(name);
const value = (name) => {
  const i = argv.indexOf(name);
  return i >= 0 ? argv[i + 1] : undefined;
};

const IDS = {
  tenantA: '11111111-1111-4111-8111-111111111111',
  tenantB: '22222222-2222-4222-8222-222222222222',
  adminA: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  adminB: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  learnerA: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
  courseA: 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
  assessmentA: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
  questionA1: 'ffffffff-ffff-4fff-8fff-ffffffffffff',
  optionCorrect: '01010101-0101-4101-8101-010101010101',
  optionWrong: '02020202-0202-4202-8202-020202020202',
  questionA2: '03030303-0303-4303-8303-030303030303',
};

const TEST_KEY = 'clave-prueba-f2-tessera';

function loadEnv() {
  const env = {};
  for (const line of readFileSync(ENV_FILE, 'utf8').split(/\r?\n/)) {
    const i = line.indexOf('=');
    if (i < 0) continue;
    const key = line.slice(0, i).trim();
    if (/^[A-Z0-9_]+$/.test(key) && !env[key]) env[key] = line.slice(i + 1).trim();
  }
  return env;
}

function urlFor(baseUrl, { database, username, password } = {}) {
  const url = new URL(baseUrl);
  if (database) url.pathname = `/${database}`;
  if (username !== undefined) url.username = encodeURIComponent(username);
  if (password !== undefined) url.password = encodeURIComponent(password);
  return url.toString();
}

async function withClient(connectionString, fn) {
  const client = new pg.Client({ connectionString, connectionTimeoutMillis: 20000 });
  await client.connect();
  try {
    return await fn(client);
  } finally {
    await client.end().catch(() => {});
  }
}

const results = [];
async function check(name, fn) {
  try {
    const detail = await fn();
    results.push({ prueba: name, ok: true, detalle: detail ?? 'OK' });
  } catch (error) {
    results.push({ prueba: name, ok: false, detalle: error.message });
  }
}

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

async function expectDbError(name, fn, matcher) {
  return check(name, async () => {
    let error;
    try {
      await fn();
    } catch (e) {
      error = e;
    }
    assert(error, 'Se esperaba un error de base de datos');
    assert(
      matcher.test(error.message),
      `Error inesperado: ${error.message}`
    );
    return error.message;
  });
}

async function main() {
  const env = loadEnv();
  if (!env.NEON_DATABASE_URL) throw new Error('Falta NEON_DATABASE_URL en .env');

  const target = value('--target') || TEST_DB;
  if (flag('--tests') && target !== TEST_DB && !flag('--confirm-real')) {
    throw new Error(`Para correr pruebas sobre ${target} se requiere --confirm-real`);
  }

  const ownerUrl = urlFor(env.NEON_DATABASE_URL, { database: target });
  const passwords = {
    usr_admin: env.F2_USR_ADMIN_PASSWORD,
    usr_operador: env.F2_USR_OPERADOR_PASSWORD,
    usr_app: env.F2_USR_APP_PASSWORD,
    usr_consulta: env.F2_USR_CONSULTA_PASSWORD,
  };

  if (flag('--tests')) {
    for (const [role, password] of Object.entries(passwords)) {
      if (!password) throw new Error(`Falta password de ${role} en .env; ejecuta deploy.mjs primero`);
    }
  }

  await check('VERIFICACION_ESQUEMA', async () => {
    return withClient(ownerUrl, async (client) => {
      const { rows } = await client.query(`
        SELECT
          (SELECT count(*)::int FROM pg_policies
            WHERE schemaname='public' AND policyname='pol_tenant_aislamiento') AS rls_policies,
          (SELECT count(*)::int FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
            WHERE NOT t.tgisinternal AND c.relnamespace='public'::regnamespace) AS triggers_total,
          (SELECT count(*)::int FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
            WHERE NOT t.tgisinternal AND c.relnamespace='public'::regnamespace
              AND starts_with(t.tgname,'trg_tc_')) AS triggers_tc,
          (SELECT count(*)::int FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
            WHERE NOT t.tgisinternal AND c.relnamespace='public'::regnamespace
              AND starts_with(t.tgname,'trg_bit_')) AS triggers_bit,
          (SELECT count(*)::int FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
            WHERE NOT t.tgisinternal AND c.relnamespace='public'::regnamespace
              AND t.tgname IN ('trg_cifra_email','trg_una_correcta')) AS triggers_otros,
          (SELECT count(*)::int FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
            WHERE NOT t.tgisinternal AND c.relnamespace='public'::regnamespace
              AND starts_with(t.tgname,'trg_sync_outbox_')) AS triggers_sync,
          (SELECT count(*)::int FROM pg_extension WHERE extname='pgcrypto') AS pgcrypto,
          (SELECT count(*)::int FROM information_schema.columns
            WHERE table_schema='public' AND table_name='learners'
              AND column_name='email_cifrado') AS email_cifrado,
          (SELECT count(*)::int FROM information_schema.tables
            WHERE table_schema='public' AND table_name='bitacora_auditoria') AS bitacora,
          (SELECT count(*)::int FROM information_schema.views
            WHERE table_schema='public' AND table_name='vw_learners_publico') AS vista,
          (SELECT count(*)::int FROM pg_roles
            WHERE rolname IN ('rol_admin','rol_operador','rol_app','rol_consulta')
              AND NOT rolcanlogin) AS roles_nologin,
          (SELECT count(*)::int FROM pg_roles
            WHERE rolname IN ('usr_admin','usr_operador','usr_app','usr_consulta')
              AND rolcanlogin) AS usuarios_login
      `);
      const r = rows[0];
      assert(r.rls_policies === 23, `RLS=${r.rls_policies}, esperado 23`);
      assert(r.triggers_tc === 29, `trg_tc=${r.triggers_tc}, esperado 29`);
      assert(r.triggers_bit === 6, `trg_bit=${r.triggers_bit}, esperado 6`);
      assert(r.triggers_otros === 2, `triggers otros=${r.triggers_otros}, esperado 2`);
      assert(r.triggers_total === 39, `triggers totales=${r.triggers_total}, esperado 39 (37 + 2 sync)`);
      assert(r.triggers_sync === 2, `triggers sync=${r.triggers_sync}, esperado 2`);
      assert(r.pgcrypto === 1, 'Falta pgcrypto');
      assert(r.email_cifrado === 1, 'Falta learners.email_cifrado');
      assert(r.bitacora === 1, 'Falta bitacora_auditoria');
      assert(r.vista === 1, 'Falta vw_learners_publico');
      assert(r.roles_nologin === 4, `roles NOLOGIN=${r.roles_nologin}, esperado 4`);
      assert(r.usuarios_login === 4, `usuarios LOGIN=${r.usuarios_login}, esperado 4`);
      return r;
    });
  });

  if (!flag('--tests')) {
    console.log(JSON.stringify({ target, results }, null, 2));
    if (results.some((r) => !r.ok)) process.exitCode = 1;
    return;
  }

  async function withRole(role, tenant, fn) {
    const password = passwords[role];
    const roleUrl = urlFor(env.NEON_DATABASE_URL, {
      database: target,
      username: role,
      password,
    });
    return withClient(roleUrl, async (client) => {
      await client.query('BEGIN');
      if (tenant) {
        await client.query("SELECT set_config('app.tenant_id',$1,true)", [tenant]);
      }
      await client.query("SELECT set_config('app.clave_cifrado',$1,true)", [TEST_KEY]);
      try {
        const result = await fn(client);
        await client.query('COMMIT');
        return result;
      } catch (error) {
        await client.query('ROLLBACK').catch(() => {});
        throw error;
      }
    });
  }

  await check('SEMILLA', async () => {
    return withClient(ownerUrl, async (client) => {
      await client.query('BEGIN');
      await client.query("SELECT set_config('app.clave_cifrado',$1,true)", [TEST_KEY]);

      await client.query(`
        INSERT INTO tenants (id,name,slug) VALUES ($1,'Aurora','aurora')
        ON CONFLICT (id) DO UPDATE SET name=EXCLUDED.name, slug=EXCLUDED.slug
      `, [IDS.tenantA]);
      await client.query(`
        INSERT INTO tenants (id,name,slug) VALUES ($1,'Andina','andina')
        ON CONFLICT (id) DO UPDATE SET name=EXCLUDED.name, slug=EXCLUDED.slug
      `, [IDS.tenantB]);

      const hash = 'hash-de-prueba-no-usar-en-produccion-1234567890';
      await client.query(`
        INSERT INTO admin_users (id,tenant_id,email,full_name,password_hash)
        VALUES ($1,$2,'admin@aurora.com','Admin Aurora',$3)
        ON CONFLICT (id) DO UPDATE SET tenant_id=EXCLUDED.tenant_id, email=EXCLUDED.email
      `, [IDS.adminA, IDS.tenantA, hash]);
      await client.query(`
        INSERT INTO admin_users (id,tenant_id,email,full_name,password_hash)
        VALUES ($1,$2,'admin@andina.com','Admin Andina',$3)
        ON CONFLICT (id) DO UPDATE SET tenant_id=EXCLUDED.tenant_id, email=EXCLUDED.email
      `, [IDS.adminB, IDS.tenantB, hash]);

      await client.query(`
        INSERT INTO learners (id,tenant_id,full_name,email,email_salt)
        VALUES ($1,$2,'Empleado Aurora','empleado@aurora.com',decode('a1b2c3d4e5f60718293a4b5c6d7e8f90','hex'))
        ON CONFLICT (id) DO UPDATE SET email=EXCLUDED.email
      `, [IDS.learnerA, IDS.tenantA]);

      await client.query(`
        INSERT INTO courses (id,tenant_id,title) VALUES ($1,$2,'Curso Aurora')
        ON CONFLICT (id) DO UPDATE SET title=EXCLUDED.title
      `, [IDS.courseA, IDS.tenantA]);
      await client.query(`
        INSERT INTO assessments (id,tenant_id,course_id,title) VALUES ($1,$2,$3,'Examen Aurora')
        ON CONFLICT (id) DO UPDATE SET title=EXCLUDED.title
      `, [IDS.assessmentA, IDS.tenantA, IDS.courseA]);
      await client.query(`
        INSERT INTO questions (id,tenant_id,assessment_id,prompt,position)
        VALUES ($1,$2,$3,'¿Correcta?',1)
        ON CONFLICT (id) DO UPDATE SET prompt=EXCLUDED.prompt
      `, [IDS.questionA1, IDS.tenantA, IDS.assessmentA]);
      await client.query(`
        INSERT INTO question_options (id,tenant_id,question_id,option_text,is_correct)
        VALUES ($1,$2,$3,'Sí',true)
        ON CONFLICT (id) DO UPDATE SET is_correct=true
      `, [IDS.optionCorrect, IDS.tenantA, IDS.questionA1]);
      await client.query(`
        INSERT INTO question_options (id,tenant_id,question_id,option_text,is_correct)
        VALUES ($1,$2,$3,'No',false)
        ON CONFLICT (id) DO UPDATE SET is_correct=false
      `, [IDS.optionWrong, IDS.tenantA, IDS.questionA1]);
      await client.query(`
        INSERT INTO questions (id,tenant_id,assessment_id,prompt,position)
        VALUES ($1,$2,$3,'Pregunta sin opción correcta',2)
        ON CONFLICT (id) DO UPDATE SET prompt=EXCLUDED.prompt
      `, [IDS.questionA2, IDS.tenantA, IDS.assessmentA]);

      await client.query('COMMIT');
      return { tenantA: IDS.tenantA, learnerA: IDS.learnerA };
    });
  });

  await expectDbError(
    'A1 rol_consulta DELETE credentials',
    () => withRole('usr_consulta', IDS.tenantA, (c) => c.query('DELETE FROM credentials')),
    /permission denied for table credentials/
  );
  await expectDbError(
    'A2 rol_consulta SELECT learners',
    () => withRole('usr_consulta', IDS.tenantA, (c) => c.query('SELECT * FROM learners')),
    /permission denied for table learners/
  );
  await check('A3 vista sin tenant', async () => {
    const { rows } = await withRole('usr_consulta', undefined, (c) =>
      c.query('SELECT * FROM vw_learners_publico')
    );
    assert(rows.length === 0, `Filas=${rows.length}, esperado 0`);
    return '0 filas';
  });
  await check('B1 rol_app admin_users sin tenant', async () => {
    const { rows } = await withRole('usr_app', undefined, (c) =>
      c.query('SELECT * FROM admin_users')
    );
    assert(rows.length === 0, `Filas=${rows.length}, esperado 0`);
    return '0 filas';
  });
  await check('B2 rol_app solo Aurora', async () => {
    const { rows } = await withRole('usr_app', IDS.tenantA, (c) =>
      c.query('SELECT email FROM admin_users ORDER BY email')
    );
    assert(rows.length === 1 && rows[0].email === 'admin@aurora.com', JSON.stringify(rows));
    return rows[0].email;
  });
  await check('B3 UPDATE de Andina con tenant Aurora', async () => {
    const result = await withRole('usr_app', IDS.tenantA, (c) =>
      c.query('UPDATE admin_users SET full_name=$1 WHERE id=$2', ['No debe cambiar', IDS.adminB])
    );
    assert(result.rowCount === 0, `UPDATE ${result.rowCount}, esperado 0`);
    return 'UPDATE 0';
  });
  await expectDbError(
    'B4 INSERT de Andina con tenant Aurora',
    () => withRole('usr_app', IDS.tenantA, (c) =>
      c.query(
        `INSERT INTO admin_users (tenant_id,email,full_name,password_hash)
         VALUES ($1,'insert-andina@test.com','Insert Andina',$2)`,
        [IDS.tenantB, 'hash-de-prueba-no-usar-en-produccion-1234567890']
      )
    ),
    /row-level security|violates row-level security policy|new row violates/
  );
  await expectDbError(
    'C1 rol_operador DELETE courses',
    () => withRole('usr_operador', IDS.tenantA, (c) => c.query('DELETE FROM courses')),
    /permission denied for table courses/
  );

  await check('D1 usr_admin descifra correo de su empresa', async () => {
    const { rows } = await withRole('usr_admin', IDS.tenantA, (c) =>
      c.query('SELECT fn_descifra_email($1::uuid) AS email', [IDS.learnerA])
    );
    assert(rows[0].email === 'empleado@aurora.com', JSON.stringify(rows));
    return rows[0].email;
  });
  await expectDbError(
    'D2 usr_consulta sin autorización para descifrar',
    () => withRole('usr_consulta', IDS.tenantA, (c) =>
      c.query('SELECT fn_descifra_email($1::uuid)', [IDS.learnerA])
    ),
    /permission denied for function fn_descifra_email|Sin autorización/
  );

  await check('E1 bitácora con usr_admin y usr_app', async () => {
    const a = await withRole('usr_admin', IDS.tenantA, (c) =>
      c.query('UPDATE admin_users SET full_name=$1 WHERE id=$2', ['Actualizado por admin', IDS.adminA])
    );
    const b = await withRole('usr_app', IDS.tenantA, (c) =>
      c.query('UPDATE admin_users SET full_name=$1 WHERE id=$2', ['Actualizado por app', IDS.adminA])
    );
    assert(a.rowCount === 1 && b.rowCount === 1, `UPDATEs: ${a.rowCount}/${b.rowCount}`);
    const { rows } = await withClient(ownerUrl, (c) =>
      c.query(
        `SELECT usuario_bd FROM bitacora_auditoria
          WHERE tabla_afectada='admin_users' AND operacion='UPDATE'
            AND tenant_id=$1 AND usuario_bd IN ('usr_admin','usr_app')`,
        [IDS.tenantA]
      )
    );
    const usuarios = [...new Set(rows.map((r) => r.usuario_bd))].sort();
    assert(
      usuarios.includes('usr_admin') && usuarios.includes('usr_app'),
      JSON.stringify(usuarios)
    );
    return usuarios.join(',');
  });

  await check('F1 pregunta sin opción correcta falla al COMMIT', async () => {
    const client = new pg.Client({ connectionString: ownerUrl, connectionTimeoutMillis: 20000 });
    await client.connect();
    let error;
    try {
      await client.query('BEGIN');
      await client.query("SELECT set_config('app.tenant_id',$1,true)", [IDS.tenantA]);
      await client.query(`
        INSERT INTO question_options (tenant_id,question_id,option_text,is_correct)
        VALUES ($1,$2,'Incorrecta sin correcta',false)
      `, [IDS.tenantA, IDS.questionA2]);
      try {
        await client.query('COMMIT');
      } catch (e) {
        error = e;
        await client.query('ROLLBACK').catch(() => {});
      }
    } finally {
      await client.end().catch(() => {});
    }
    assert(error, 'El COMMIT debía fallar');
    assert(/al menos una opción correcta/.test(error.message), error.message);
    return error.message;
  });

  console.log(JSON.stringify({ target, results }, null, 2));
  if (results.some((r) => !r.ok)) process.exitCode = 1;
}

main().catch((error) => {
  console.error('ERROR:', error.message);
  process.exitCode = 1;
});
