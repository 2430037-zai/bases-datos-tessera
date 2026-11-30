# bases-datos-tessera

Scripts de creación de las bases del proyecto integrador Tessera. Cada carpeta es una
base de datos distinta y sus scripts **no se mezclan**.

Plataformas recomendadas (según el análisis del equipo):

| Capa | Motor | Plataforma | Base |
|---|---|---|---|
| Relacional (Fase 1) | PostgreSQL 15+ | Neon (Free) | `microcredenciales_equipo` |
| Relacional (Fase 2 / IAM) | PostgreSQL 15+ | Neon (Free) | `iam_db` |
| Documental (Fase 2) | MongoDB 7 | MongoDB Atlas M0 | `microcredenciales_nosql` |
| Binarios (Fase 3) | S3 compatible | Cloudflare R2 / Supabase Storage | buckets de medios |

## Dónde poner las credenciales

En este repositorio, en `C:\bases-datos-tessera\.env` (copiando `.env.example`).
Ese archivo está ignorado por git y es el único que se lee para desplegar las BDs.
**No** pegar estas credenciales en `C:\iam-jwt-service\.env`: ahí solo van las
variables de ejecución del servicio IAM (`DATABASE_URL`, claves JWT, etc.).

## Estructura

```text
bases-datos-tessera/
├── fase-1-tessera/
│   └── Tessera.sql                       # 23 tablas + 2 vistas + auth_find_admin
├── fase-2-iam-jwt/
│   ├── 000_init_schema.sql               # tenants + admin_users + RLS
│   ├── 001_add_auth_to_admin_users.sql   # migración para bases creadas en Fase 1
│   └── 003_seed_dev.sql                  # datos de prueba (solo desarrollo)
└── fase-2-mongodb/
    └── Tessera_MongoDB.js                # mongosh: 4 colecciones + 8 índices + ejemplos
```

## Base 1 — `fase-1-tessera` (PostgreSQL / Neon)

- 23 tablas normalizadas en 3FN, 2 vistas con `security_invoker`, función
  `auth_find_admin` como `SECURITY DEFINER`.
- Incluye: tenants, admin_users, learners, issuer_profiles, signing_keys,
  media_assets, courses, assessments, questions, cmi5, badge_definitions,
  enrollments, credentials, audit_log, etc.
- `xapi_statements` **no** está aquí: vive en MongoDB.

```bash
createdb microcredenciales_equipo
psql -d microcredenciales_equipo -f fase-1-tessera/Tessera.sql
```

## Base 2 — `fase-2-iam-jwt` (PostgreSQL / Neon)

- Servicio IAM JWT: `tenants`, `admin_users`, `password_hash` argon2id,
  `auth_find_admin` y RLS por `app.tenant_id`.
- Código: <https://github.com/2430037-zai/iam-jwt-service>.

```bash
psql -d iam_db -f fase-2-iam-jwt/000_init_schema.sql
psql -d iam_db -f fase-2-iam-jwt/003_seed_dev.sql   # opcional, solo dev
```

Si la base ya venía del DDL de Fase 1, aplicar en su lugar:

```bash
psql -d iam_db -f fase-2-iam-jwt/001_add_auth_to_admin_users.sql
```

> En PostgreSQL el dueño y los superusuarios no están sujetos a RLS. Conectar el
> backend con un rol no dueño (`usr_app`, miembro de `rol_app`), nunca con el dueño.
> Si se usa el pooler de Neon, ejecutar `set_config('app.tenant_id', ..., true)`
> dentro de `BEGIN ... COMMIT` para que el contexto no se filtre entre peticiones.

> El servicio valida el `tenant_id` del JWT con `z.string().uuid()`. El seed usa
> `3f2b1c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d` (UUID v4). No usar IDs como
> `00000000-0000-0000-0000-000000000001`: el login emite token, pero `/auth/me`,
> `/auth/refresh` y `/protected/tenant` devuelven 401.

### Verificación realizada

Con el servicio apuntando a `iam_db` y conectado como `usr_app`:

| Endpoint | Resultado |
|---|---|
| `GET /api/health` | `200 {"status":"ok","database":"connected"}` |
| `POST /api/auth/login` | `200` con `accessToken` y `refreshToken` |
| `GET /api/auth/me` | `200` con el usuario del tenant |
| `POST /api/auth/refresh` | `200` con token nuevo |
| `GET /api/protected/tenant` | `200` con `current_user = usr_app` y el `app.tenant_id` correcto |

## Base 3 — `fase-2-mongodb` (MongoDB Atlas M0)

- Base: `microcredenciales_nosql`.
- 4 colecciones con validadores `$jsonSchema` estrictos:
  `xapi_statements`, `player_telemetry`, `audit_details`, `media_metadata`.
- 8 índices (3 únicos + 5 compuestos) y documentos de ejemplo.

```bash
mongosh "mongodb+srv://<usuario>:<password>@<cluster>.mongodb.net/microcredenciales_nosql" \
  --file fase-2-mongodb/Tessera_MongoDB.js
```

En Atlas crear un usuario exclusivo de la app con permisos de lectura/escritura
solo sobre `microcredenciales_nosql`, y configurar la lista de IP.

## ¿Están "conectadas" entre sí?

Sí, para las dos relaciones **1:1** hay sincronización automática
**PostgreSQL → MongoDB** mediante un *outbox* y un worker:

| PostgreSQL (`microcredenciales_equipo`) | MongoDB (`microcredenciales_nosql`) |
|---|---|
| `audit_log.id` | `audit_log_id` en `audit_details` |
| `media_assets.id` | `media_asset_id` en `media_metadata` |

Un `INSERT`, `UPDATE` o `DELETE` en esas tablas de PostgreSQL dispara un trigger
que escribe en `public.sync_outbox`. El worker `sync/sync.mjs` consume la cola y
aplica `updateOne`/`deleteOne` en Atlas. Es idempotente: si se cae a mitad, al
reiniciar vuelve a aplicar el evento sin duplicar documentos.

Las demás claves siguen siendo relación **lógica**, no replicación:

| PostgreSQL | MongoDB |
|---|---|
| `tenants.id` | `tenant_id` |
| `enrollments.registration_uuid` | `registration_uuid` |
| `assignable_units.id` | `au_id` |

`xapi_statements` y `player_telemetry` son **nativos de MongoDB**: no tienen tabla
contraparte en PostgreSQL, por eso no se sincronizan de vuelta. El backend de Fase 3
debe escribirlos directamente en Atlas.

### Instalar y ejecutar la sincronización

```bash
# 1. Aplicar el outbox y los triggers en Neon (una sola vez)
psql "$NEON_DATABASE_URL" -f sync/001_sync_outbox.sql

# 2. Instalar dependencias
cd sync && npm install

# 3. Probar un lote
node sync.mjs --once

# 4. Dejarlo corriendo
node sync.mjs
```

El worker lee `NEON_DATABASE_URL` y `MONGODB_URI` desde `../.env`. Se conecta a
Neon con `neondb_owner` (el dueño omite RLS, correcto para un servicio de
infraestructura) y a Atlas con el usuario de la app.

## Pendiente de conciliación con el informe del compañero

El informe menciona elementos que **no están en los scripts actuales**: tabla
`bitacora_auditoria` (aquí se llama `audit_log`), política RLS
`pol_tenant_aislamiento` en 23 tablas, extensión `pgcrypto`, 37 triggers,
4 roles y `set_config('app.clave_cifrado', ...)`. Confirmar con el equipo si esos
elementos viven en otro DDL que aún no se subió.
