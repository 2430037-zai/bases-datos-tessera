// Despliegue seguro de la capa Fase 2.
// Nunca imprime contraseñas. Las genera/lee desde ../.env y sustituye los
// marcadores __USR_*_PASSWORD__ del SQL antes de ejecutarlo.
//
// Uso:
//   node deploy.mjs --render-only
//   node deploy.mjs --prepare-test
//   node deploy.mjs --apply --target microcredenciales_equipo --confirm-real

import { createRequire } from 'node:module';
import { readFileSync, writeFileSync, appendFileSync } from 'node:fs';
import { randomBytes } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const require = createRequire(new URL('../sync/package.json', import.meta.url));
const pg = require('pg');

const ROOT = fileURLToPath(new URL('../', import.meta.url));
const ENV_FILE = path.join(ROOT, '.env');
const TEMPLATE = path.join(ROOT, 'fase-2-seguridad', 'ProyectoF2_Tessera.sql');
const TEST_DB = 'microcredenciales_equipo_test';
const REAL_DB = 'microcredenciales_equipo';

const argv = process.argv.slice(2);
const flag = (name) => argv.includes(name);
const value = (name) => {
  const i = argv.indexOf(name);
  return i >= 0 ? argv[i + 1] : undefined;
};

function loadEnv() {
  const env = {};
  const text = readFileSync(ENV_FILE, 'utf8');
  for (const line of text.split(/\r?\n/)) {
    const i = line.indexOf('=');
    if (i < 0) continue;
    const key = line.slice(0, i).trim();
    if (!/^[A-Z0-9_]+$/.test(key)) continue;
    if (!env[key]) env[key] = line.slice(i + 1).trim();
  }
  return env;
}

function appendEnv(name, secret) {
  const current = readFileSync(ENV_FILE, 'utf8');
  const prefix = current.endsWith('\n') ? '' : '\n';
  appendFileSync(ENV_FILE, `${prefix}${name}=${secret}\n`, 'utf8');
}

function newSecret() {
  return randomBytes(24).toString('base64url');
}

function passwordFromUrl(raw) {
  if (!raw) return undefined;
  try {
    return decodeURIComponent(new URL(raw).password);
  } catch {
    return undefined;
  }
}

function ensurePasswords(env) {
  const generated = [];
  const out = {};

  for (const [envName, key] of [
    ['F2_USR_ADMIN_PASSWORD', 'USR_ADMIN'],
    ['F2_USR_OPERADOR_PASSWORD', 'USR_OPERADOR'],
    ['F2_USR_CONSULTA_PASSWORD', 'USR_CONSULTA'],
  ]) {
    let value = env[envName];
    if (!value) {
      value = newSecret();
      appendEnv(envName, value);
      generated.push(envName);
    }
    out[key] = value;
  }

  // usr_app ya existe en el clúster por iam_db: se reutiliza su password
  // para no romper el servicio JWT. Nunca se cambia.
  let appPassword = env.F2_USR_APP_PASSWORD || passwordFromUrl(env.IAM_DATABASE_URL_APP);
  if (!appPassword) {
    appPassword = newSecret();
    generated.push('F2_USR_APP_PASSWORD');
  }
  if (!env.F2_USR_APP_PASSWORD) appendEnv('F2_USR_APP_PASSWORD', appPassword);
  out.USR_APP = appPassword;

  return { out, generated };
}

function sqlLiteralInner(secret) {
  // El template usa format('%L', '__PLACEHOLDER__'); el valor se sustituye
  // dentro de una literal SQL, por eso se duplican las comillas simples.
  return String(secret).replace(/'/g, "''");
}

function renderTemplate(passwords) {
  let sql = readFileSync(TEMPLATE, 'utf8');
  for (const [key, secret] of Object.entries(passwords)) {
    const marker = `__${key}_PASSWORD__`;
    if (!sql.includes(marker)) throw new Error(`Marcador no encontrado: ${marker}`);
    sql = sql.replaceAll(marker, sqlLiteralInner(secret));
  }
  return sql;
}

function urlFor(baseUrl, { database, username, password } = {}) {
  const url = new URL(baseUrl);
  if (database) url.pathname = `/${database}`;
  if (username !== undefined) url.username = encodeURIComponent(username);
  if (password !== undefined) url.password = encodeURIComponent(password);
  return url.toString();
}

async function withClient(connectionString, fn) {
  const client = new pg.Client({
    connectionString,
    connectionTimeoutMillis: 20000,
  });
  await client.connect();
  try {
    return await fn(client);
  } finally {
    await client.end().catch(() => {});
  }
}

async function executeSqlFile(connectionString, file) {
  const sql = readFileSync(path.join(ROOT, file), 'utf8');
  await withClient(connectionString, async (client) => {
    await client.query(sql);
  });
}

async function prepareTest(env, renderedSql) {
  const adminUrl = urlFor(env.NEON_DATABASE_URL, { database: 'postgres' });
  await withClient(adminUrl, async (client) => {
    await client.query(`DROP DATABASE IF EXISTS ${TEST_DB} WITH (FORCE)`);
    await client.query(`CREATE DATABASE ${TEST_DB}`);
  });

  const testUrl = urlFor(env.NEON_DATABASE_URL, { database: TEST_DB });
  await executeSqlFile(testUrl, 'fase-1-tessera/Tessera.sql');
  await executeSqlFile(testUrl, 'sync/001_sync_outbox.sql');
  await withClient(testUrl, async (client) => {
    await client.query(renderedSql);
  });

  console.log(`PREPARE_TEST=${TEST_DB}=OK`);
}

async function applyToTarget(env, renderedSql, target) {
  if (target === REAL_DB && !flag('--confirm-real')) {
    throw new Error(`Para aplicar a ${REAL_DB} se requiere --confirm-real`);
  }
  const targetUrl = urlFor(env.NEON_DATABASE_URL, { database: target });
  await withClient(targetUrl, async (client) => {
    await client.query(renderedSql);
  });
  console.log(`APPLY=${target}=OK`);
}

async function main() {
  const env = loadEnv();
  if (!env.NEON_DATABASE_URL) throw new Error('Falta NEON_DATABASE_URL en .env');

  const { out: passwords, generated } = ensurePasswords(env);
  const renderedSql = renderTemplate(passwords);
  const output = path.join(ROOT, 'fase-2-seguridad', '.rendered.sql');
  writeFileSync(output, renderedSql, 'utf8');

  if (generated.length) {
    console.log('SECRETOS_GENERADOS=' + generated.join(',') + ' (guardados en .env, no impresos)');
  }
  console.log('SQL_RENDERED=' + path.relative(ROOT, output));

  if (flag('--render-only')) return;
  if (flag('--prepare-test')) return prepareTest(env, renderedSql);

  const target = value('--target') || REAL_DB;
  return applyToTarget(env, renderedSql, target);
}

main().catch((error) => {
  console.error('ERROR:', error.message);
  process.exitCode = 1;
});
