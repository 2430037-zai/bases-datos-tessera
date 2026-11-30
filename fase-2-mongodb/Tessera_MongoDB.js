/* ============================================================================
   Tessera_MongoDB.js  (ejecutar con mongosh)
   Proyecto integrador - Fase 2 (Bases de datos en la nube)
   Base no relacional: microcredenciales_nosql (MongoDB 7)
   Colecciones: xapi_statements, player_telemetry, audit_details, media_metadata
   Validadores: validationLevel "strict" y validationAction "error".

   NOTA: el PDF del Reporte Fase 2 describe el diseño (diccionario, índices y
   documentos de ejemplo) pero no incluye el código de setup-mongo.ts. Este script
   es una reconstrucción fiel al diccionario de colecciones (sec. 11.4), a los
   índices (sec. 12.1) y a las pruebas descritas (sec. 11.6 y Figura A22).
   ============================================================================ */

use("microcredenciales_nosql");

const UUID_RE = "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$";
const uuid = { bsonType: "string", pattern: UUID_RE };

function crearOActualizar(nombre, schema) {
  const opts = {
    validator: { $jsonSchema: schema },
    validationLevel: "strict",
    validationAction: "error"
  };
  const existe = db.getCollectionNames().includes(nombre);
  if (existe) {
    db.runCommand({ collMod: nombre, ...opts });
  } else {
    db.createCollection(nombre, opts);
  }
  print("Colección lista: " + nombre);
}

// 1. VALIDADORES ---------------------------------------------------------------

// 1.1 xapi_statements: declaraciones xAPI del LRS.
// Embebe actor, verb, object, result y context. Referencia registration_uuid y au_id.
crearOActualizar("xapi_statements", {
  bsonType: "object",
  required: ["statement_id", "tenant_id", "registration_uuid", "actor", "verb", "object", "timestamp", "stored_at"],
  properties: {
    statement_id:      uuid,
    tenant_id:         uuid,
    registration_uuid: uuid,
    au_id:             uuid,
    actor:   { bsonType: "object" },
    verb:    { bsonType: "object" },
    object:  { bsonType: "object" },
    result: {
      bsonType: "object",
      properties: {
        score: {
          bsonType: "object",
          properties: { scaled: { bsonType: ["double", "int", "long", "decimal"], minimum: 0, maximum: 1 } }
        },
        success:    { bsonType: "bool" },
        completion: { bsonType: "bool" }
      }
    },
    context:   { bsonType: "object" },
    timestamp: { bsonType: "date" },
    stored_at: { bsonType: "date" }
  }
});

// 1.2 player_telemetry: eventos del reproductor (sin modificaciones, escritura constante).
crearOActualizar("player_telemetry", {
  bsonType: "object",
  required: ["tenant_id", "registration_uuid", "au_id", "session_uuid", "event", "ts"],
  properties: {
    tenant_id:         uuid,
    registration_uuid: uuid,
    au_id:             uuid,
    session_uuid:      uuid,
    event:      { enum: ["play", "pause", "seek", "ended", "heartbeat"] },
    position_s: { bsonType: ["double", "int", "long", "decimal"], minimum: 0 },
    from_s:     { bsonType: ["double", "int", "long", "decimal"], minimum: 0 },
    to_s:       { bsonType: ["double", "int", "long", "decimal"], minimum: 0 },
    ts:         { bsonType: "date" }
  }
});

// 1.3 audit_details: detalle de auditoría (1 a 1 con audit_log.id de PostgreSQL).
crearOActualizar("audit_details", {
  bsonType: "object",
  required: ["audit_log_id", "tenant_id", "action", "entity", "created_at", "payload"],
  properties: {
    audit_log_id: uuid,
    tenant_id:    uuid,
    action:     { enum: ["create", "update", "delete", "login", "issue", "revoke", "suspend"] },
    entity:     { bsonType: "string", maxLength: 60 },
    created_at: { bsonType: "date" },
    payload:    { bsonType: "object" }
  }
});

// 1.4 media_metadata: metadatos variables de medios (1 a 1 con media_assets.id).
// Esquema flexible: codec/resolution/duration_s aplican a video; pages aplica a PDF.
crearOActualizar("media_metadata", {
  bsonType: "object",
  required: ["media_asset_id", "tenant_id"],
  properties: {
    media_asset_id: uuid,
    tenant_id:      uuid,
    codec:      { bsonType: "string" },
    resolution: { bsonType: "string" },
    pages:      { bsonType: ["int", "long"], minimum: 1 },
    tags:       { bsonType: "array", items: { bsonType: "string" } },
    duration_s: { bsonType: ["double", "int", "long", "decimal"], minimum: 0 },
    vistas:     { bsonType: ["int", "long"], minimum: 0 }
  }
});

// 2. ÍNDICES (sec. 12.1) -------------------------------------------------------

// xapi_statements
db.xapi_statements.createIndex({ statement_id: 1 }, { unique: true, name: "uq_xapi_statement_id" });
db.xapi_statements.createIndex({ tenant_id: 1, registration_uuid: 1, timestamp: 1 }, { name: "idx_xapi_tenant_reg_ts" });
db.xapi_statements.createIndex({ tenant_id: 1, "verb.id": 1, timestamp: 1 }, { name: "idx_xapi_tenant_verb_ts" });

// player_telemetry
db.player_telemetry.createIndex({ tenant_id: 1, session_uuid: 1, ts: 1 }, { name: "idx_tel_tenant_session_ts" });
db.player_telemetry.createIndex({ tenant_id: 1, au_id: 1, event: 1 }, { name: "idx_tel_tenant_au_event" });

// audit_details
db.audit_details.createIndex({ audit_log_id: 1 }, { unique: true, name: "uq_audit_log_id" });
db.audit_details.createIndex({ tenant_id: 1, created_at: 1 }, { name: "idx_audit_tenant_created" });

// media_metadata
db.media_metadata.createIndex({ media_asset_id: 1 }, { unique: true, name: "uq_media_asset_id" });

print("Colecciones e índices listos en microcredenciales_nosql");

// 3. DOCUMENTOS DE EJEMPLO (sec. 11.3) ----------------------------------------

db.xapi_statements.insertOne({
  statement_id: "7c1e0a52-3b9d-4f1e-8a6b-2d4c9e1f0a11",
  tenant_id: "000000a1-0000-4000-8000-000000000001",
  registration_uuid: "9d2e5f7a-1111-4c3b-9a22-5e6f7a8b9c01",
  au_id: "4a5b6c7d-2222-4e8f-8b33-0a1b2c3d4e02",
  actor: { objectType: "Agent", account: { homePage: "https://tessera.example", name: "f3a1..." } },
  verb: { id: "http://adlnet.gov/expapi/verbs/passed", display: { "es-MX": "aprobó" } },
  object: { id: "https://tessera.example/au/4a5b6c7d", objectType: "Activity" },
  result: { score: { scaled: 0.85 }, success: true, completion: true },
  timestamp: ISODate("2026-11-03T16:20:00Z"),
  stored_at: ISODate("2026-11-03T16:20:01Z")
});

db.player_telemetry.insertOne({
  tenant_id: "000000a1-0000-4000-8000-000000000001",
  registration_uuid: "9d2e5f7a-1111-4c3b-9a22-5e6f7a8b9c01",
  au_id: "4a5b6c7d-2222-4e8f-8b33-0a1b2c3d4e02",
  session_uuid: "e5f6a7b8-3333-4d9e-8c44-1a2b3c4d5e03",
  event: "seek",
  from_s: 120.5,
  to_s: 45.0,
  ts: ISODate("2026-11-03T16:05:12Z")
});

db.audit_details.insertOne({
  audit_log_id: "c4d5e6f7-4444-4a0b-9d55-2b3c4d5e6f04",
  tenant_id: "000000a1-0000-4000-8000-000000000001",
  action: "update",
  entity: "courses",
  created_at: ISODate("2026-11-03T15:58:40Z"),
  payload: { before: { status: "draft" }, after: { status: "published" } }
});

db.media_metadata.insertOne({
  media_asset_id: "d6e7f8a9-5555-4b1c-8e66-3c4d5e6f7a05",
  tenant_id: "000000a1-0000-4000-8000-000000000001",
  codec: "h264",
  resolution: "1920x1080",
  tags: ["seguridad", "onboarding"]
});

print("Documentos de ejemplo insertados");
