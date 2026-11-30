/* ============================================================================
 * Tessera · worker de sincronización PostgreSQL -> MongoDB
 *
 * Lee la cola public.sync_outbox de microcredenciales_equipo y aplica los
 * cambios en microcredenciales_nosql:
 *
 *   audit_log     -> audit_details
 *   media_assets  -> media_metadata
 *
 * Uso:
 *   node sync.mjs --once              # procesa un lote y sale
 *   node sync.mjs                     # modo continuo
 *   node sync.mjs --interval=3000     # modo continuo, cada 3 s
 * ========================================================================== */

import { MongoClient } from 'mongodb';
import pg from 'pg';
import dotenv from 'dotenv';
import { fileURLToPath } from 'node:url';

const ENV_PATH = fileURLToPath(new URL('../.env', import.meta.url));
dotenv.config({ path: ENV_PATH, override: true });

const args = process.argv.slice(2);
const once = args.includes('--once');
const intervalArg = args.find((a) => a.startsWith('--interval='));
const intervalMs = intervalArg ? Number(intervalArg.split('=')[1]) : 5000;
const batchSize = 100;

if (!process.env.NEON_DATABASE_URL) throw new Error('Falta NEON_DATABASE_URL en ../.env');
if (!process.env.MONGODB_URI) throw new Error('Falta MONGODB_URI en ../.env');

const mongo = new MongoClient(process.env.MONGODB_URI);

// Neon puede cerrar conexiones inactivas (ECONNRESET). Cada lote abre una
// conexión PG nueva y la cierra al terminar: un reset nunca tumba el worker.
function newSqlClient() {
  return new pg.Client({
    connectionString: process.env.NEON_DATABASE_URL,
    connectionTimeoutMillis: 20000,
  });
}

const auditCol = () => mongo.db(process.env.MONGODB_DB || 'microcredenciales_nosql').collection('audit_details');
const mediaCol = () => mongo.db(process.env.MONGODB_DB || 'microcredenciales_nosql').collection('media_metadata');

function normalizeObject(value) {
  if (value && typeof value === 'object' && !Array.isArray(value)) return value;
  if (value === null || value === undefined) return {};
  return { value };
}

function toAuditDoc(row) {
  const doc = {
    audit_log_id: row.id,
    tenant_id: row.tenant_id,
    action: row.action,
    entity: row.entity,
    created_at: new Date(row.created_at),
    payload: normalizeObject(row.payload),
    synced_at: new Date(),
  };
  if (row.entity_id) doc.entity_id = row.entity_id;
  if (row.admin_id) doc.admin_id = row.admin_id;
  return doc;
}

function toMediaDoc(row) {
  const doc = {
    media_asset_id: row.id,
    tenant_id: row.tenant_id,
    tags: [row.upload_status],
    vistas: 0,
    original_name: row.original_name,
    s3_key: row.s3_key,
    mime_type: row.mime_type,
    size_bytes: Number(row.size_bytes),
    upload_status: row.upload_status,
    synced_at: new Date(),
  };
  if (row.mime_type === 'video/mp4') doc.codec = 'h264';
  if (row.duration_seconds !== null && row.duration_seconds !== undefined) {
    doc.duration_s = Number(row.duration_seconds);
  }
  return doc;
}

async function currentRow(client, entity, id) {
  const table = entity === 'audit_log' ? 'audit_log' : 'media_assets';
  const { rows } = await client.query(`SELECT * FROM public.${table} WHERE id = $1`, [id]);
  return rows[0];
}

async function applyEvent(client, event) {
  const { entity, entity_id: id, op } = event;

  if (entity === 'audit_log') {
    const filter = { audit_log_id: id };
    if (op === 'delete') {
      await auditCol().deleteOne(filter);
      return;
    }
    const row = await currentRow(client, entity, id);
    if (!row) {
      await auditCol().deleteOne(filter);
      return;
    }
    await auditCol().updateOne(filter, { $set: toAuditDoc(row) }, { upsert: true });
    return;
  }

  const filter = { media_asset_id: id };
  if (op === 'delete') {
    await mediaCol().deleteOne(filter);
    return;
  }
  const row = await currentRow(client, entity, id);
  if (!row) {
    await mediaCol().deleteOne(filter);
    return;
  }
  await mediaCol().updateOne(filter, { $set: toMediaDoc(row) }, { upsert: true });
}

async function processBatch() {
  const client = newSqlClient();
  await client.connect();
  try {
    await client.query('BEGIN');

    const { rows: events } = await client.query(
      `SELECT id, entity, entity_id, op
         FROM public.sync_outbox
        WHERE synced_at IS NULL
        ORDER BY id
        LIMIT $1
        FOR UPDATE SKIP LOCKED`,
      [batchSize],
    );

    for (const event of events) {
      await applyEvent(client, event);
    }

    if (events.length) {
      const ids = events.map((e) => e.id);
      await client.query(
        'UPDATE public.sync_outbox SET synced_at = now() WHERE id = ANY($1::bigint[])',
        [ids],
      );
    }

    await client.query('COMMIT');
    return events.length;
  } catch (error) {
    await client.query('ROLLBACK').catch(() => {});
    throw error;
  } finally {
    await client.end().catch(() => {});
  }
}

let running = false;
let stopped = false;

async function tick() {
  if (running || stopped) return;
  running = true;
  try {
    const n = await processBatch();
    if (n > 0) console.log(`[sync] aplicados ${n} evento(s) a las ${new Date().toISOString()}`);
  } catch (error) {
    console.error('[sync] error:', error.message);
  } finally {
    running = false;
  }
}

async function main() {
  await mongo.connect();
  console.log('[sync] conectado a Atlas; Neon se conecta por lote');

  if (once) {
    const n = await processBatch();
    console.log(`[sync] --once: ${n} evento(s) procesado(s)`);
    return;
  }

  console.log(`[sync] modo continuo, intervalo ${intervalMs} ms`);
  while (!stopped) {
    await tick();
    await new Promise((resolve) => setTimeout(resolve, intervalMs));
  }
}

function shutdown() {
  stopped = true;
  console.log('[sync] deteniendo...');
}

process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);

main()
  .catch((error) => {
    console.error('[sync] fallo inicial:', error.message);
    process.exitCode = 1;
  })
  .finally(async () => {
    await mongo.close().catch(() => {});
  });
