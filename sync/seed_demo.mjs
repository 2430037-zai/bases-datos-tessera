// Datos demo de sincronización PostgreSQL -> MongoDB.
// Inserta/actualiza un tenant, un audit_log y un media_assets en Neon,
// espera a que el worker los refleje en Atlas y verifica ambos documentos.
//
// Uso:
//   node seed_demo.mjs

import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const require = createRequire(new URL('./package.json', import.meta.url));
const pg = require('pg');
const { MongoClient } = require('mongodb');

const ROOT = fileURLToPath(new URL('../', import.meta.url));
const ENV_FILE = path.join(ROOT, '.env');

const IDS = {
  tenant: '11111111-1111-4111-8111-111111111111',
  audit: 'cafebabe-cafe-4abe-8abe-cafebabecafe',
  media: 'feedface-feed-4eed-8eed-feedfacefeed',
};

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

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

async function poll(label, predicate) {
  for (let i = 0; i < 30; i += 1) {
    if (await predicate()) {
      console.log(`${label}=OK`);
      return true;
    }
    await sleep(1000);
  }
  console.log(`${label}=TIMEOUT`);
  return false;
}

const env = loadEnv();
if (!env.NEON_DATABASE_URL || !env.MONGODB_URI) {
  throw new Error('Faltan NEON_DATABASE_URL o MONGODB_URI en .env');
}

const pgClient = new pg.Client({
  connectionString: env.NEON_DATABASE_URL,
  connectionTimeoutMillis: 20000,
});
const mongo = new MongoClient(env.MONGODB_URI, {
  serverSelectionTimeoutMS: 20000,
});

await pgClient.connect();
await mongo.connect();

let ok = true;
try {
  await pgClient.query(
    `INSERT INTO public.tenants (id, name, slug)
     VALUES ($1, 'Empresa Demo', 'empresa-demo')
     ON CONFLICT (id) DO NOTHING`,
    [IDS.tenant]
  );

  await pgClient.query(
    `INSERT INTO public.audit_log (id, tenant_id, action, entity, entity_id, payload)
     VALUES ($1, $2, 'create', 'demo_desde_neon', $1, '{"mensaje":"demo desde Neon"}'::jsonb)
     ON CONFLICT (id) DO NOTHING`,
    [IDS.audit, IDS.tenant]
  );

  await pgClient.query(
    `INSERT INTO public.media_assets (
       id, tenant_id, original_name, s3_key, mime_type, size_bytes, upload_status
     )
     VALUES ($1, $2, 'video-demo.mp4', 'demo/video-demo.mp4', 'video/mp4', 1024000, 'ready')
     ON CONFLICT (id) DO NOTHING`,
    [IDS.media, IDS.tenant]
  );

  // UPDATE explícito para garantizar un evento en sync_outbox también al repetir.
  await pgClient.query(
    `UPDATE public.audit_log
        SET payload = '{"mensaje":"verificado desde Neon"}'::jsonb
      WHERE id = $1`,
    [IDS.audit]
  );
  await pgClient.query(
    `UPDATE public.media_assets SET upload_status = 'ready' WHERE id = $1`,
    [IDS.media]
  );

  const db = mongo.db(env.MONGODB_DB || 'microcredenciales_nosql');
  const auditCol = db.collection('audit_details');
  const mediaCol = db.collection('media_metadata');

  ok = (await poll('DEMO_AUDIT_SYNC', async () => {
    const doc = await auditCol.findOne({ audit_log_id: IDS.audit });
    return doc?.payload?.mensaje === 'verificado desde Neon';
  })) && ok;

  ok = (await poll('DEMO_MEDIA_SYNC', async () => {
    const doc = await mediaCol.findOne({ media_asset_id: IDS.media });
    return doc?.upload_status === 'ready' && doc?.original_name === 'video-demo.mp4';
  })) && ok;

  console.log(JSON.stringify({
    tenant_id: IDS.tenant,
    audit_log_id: IDS.audit,
    media_asset_id: IDS.media,
    colecciones: ['audit_details', 'media_metadata'],
  }, null, 2));
} finally {
  await mongo.close().catch(() => {});
  await pgClient.end().catch(() => {});
}

if (!ok) process.exitCode = 1;
