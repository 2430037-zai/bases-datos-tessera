/* ============================================================================
   Tessera.sql
   Proyecto integrador - Fase 1 (Bases de datos en la nube, Unidad 1)
   Caso: Plataforma PaaS de microcredenciales verificables
   Gestor: PostgreSQL 15+ en Neon (DBaaS serverless)
   Tablas: 23 en esta base. xapi_statements (LRS) vive en otra BD (Fase 2: MongoDB).
   La seguridad (roles, privilegios, RLS, cifrado) se implementa en la Fase 2.
   ============================================================================ */

-- 0. BASE DE DATOS -------------------------------------------------------------
-- (El PDF no muestra la sentencia exacta; la bitácora indica el nombre de la base.)
-- Ejecutar SOLA esta sentencia (CREATE DATABASE no corre dentro de una transacción),
-- luego conectarse a la base nueva y ejecutar el resto del script.
-- CREATE DATABASE microcredenciales_equipo;

-- 1. TABLAS (en orden de dependencias) ----------------------------------------

-- 1.1 tenants
-- Empresas clientes (inquilinos) de la plataforma B2B. Es la raíz del aislamiento multi-tenant: todas las demás tablas
-- pertenecen a una empresa.
CREATE TABLE tenants (
    id          uuid         NOT NULL DEFAULT gen_random_uuid(),
    name        varchar(120) NOT NULL,
    slug        varchar(60)  NOT NULL,
    status      varchar(15)  NOT NULL DEFAULT 'active',
    created_at  timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT pk_tenants PRIMARY KEY (id),
    CONSTRAINT uq_tenants_slug UNIQUE (slug),
    CONSTRAINT ck_tenants_slug_formato CHECK (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
    CONSTRAINT ck_tenants_status CHECK (status IN ('active','suspended','closed'))
);

-- 1.2 admin_users
-- Administradores B2B (Recursos Humanos / Capacitación) que configuran cursos, exámenes e insignias de su empresa.
CREATE TABLE admin_users (
    id             uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id      uuid         NOT NULL,
    email          varchar(120) NOT NULL,
    full_name      varchar(120) NOT NULL,
    role           varchar(15)  NOT NULL DEFAULT 'admin',
    status         varchar(15)  NOT NULL DEFAULT 'active',
    created_at     timestamptz  NOT NULL DEFAULT now(),
    password_hash  varchar(255) NOT NULL,
    CONSTRAINT pk_admin_users PRIMARY KEY (id),
    CONSTRAINT uq_admin_users_email UNIQUE (email),
    CONSTRAINT ck_admin_users_email_formato CHECK (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
    CONSTRAINT ck_admin_users_role CHECK (role IN ('owner','admin','editor')),
    CONSTRAINT ck_admin_users_status CHECK (status IN ('active','disabled')),
    CONSTRAINT ck_admin_users_password_hash_len CHECK (char_length(password_hash) >= 20),
    CONSTRAINT fk_admin_users_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_admin_users_tenant_id ON admin_users (tenant_id);

-- 1.3 learners
-- Empleados (usuarios finales) que toman cursos y reciben credenciales. El correo se guarda con una sal propia; el hash
-- para la credencial se calcula al emitirla.
CREATE TABLE learners (
    id            uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id     uuid         NOT NULL,
    external_ref  varchar(60),
    full_name     varchar(120) NOT NULL,
    email         varchar(120) NOT NULL,
    email_salt    bytea        NOT NULL,
    status        varchar(15)  NOT NULL DEFAULT 'active',
    created_at    timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT pk_learners PRIMARY KEY (id),
    CONSTRAINT uq_learners_tenant_email UNIQUE (tenant_id, email),
    CONSTRAINT uq_learners_tenant_external_ref UNIQUE (tenant_id, external_ref),
    CONSTRAINT ck_learners_email_formato CHECK (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
    CONSTRAINT ck_learners_email_salt_len CHECK (octet_length(email_salt) >= 16),
    CONSTRAINT ck_learners_status CHECK (status IN ('active','inactive')),
    CONSTRAINT fk_learners_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);

-- 1.4 issuer_profiles
-- Perfiles de emisor (la empresa como emisor soberano de credenciales) identificados con un DID.
CREATE TABLE issuer_profiles (
    id          uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id   uuid         NOT NULL,
    did         varchar(255) NOT NULL,
    name        varchar(120) NOT NULL,
    url         varchar(255),
    created_at  timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT pk_issuer_profiles PRIMARY KEY (id),
    CONSTRAINT uq_issuer_profiles_did UNIQUE (did),
    CONSTRAINT ck_issuer_profiles_did_formato CHECK (did ~ '^did:(key|web):.+'),
    CONSTRAINT fk_issuer_profiles_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_issuer_profiles_tenant_id ON issuer_profiles (tenant_id);

-- 1.5 signing_keys
-- Llaves públicas de firma Ed25519 de cada emisor. La llave privada nunca se guarda: solo su referencia en el KMS/HSM.
CREATE TABLE signing_keys (
    id           uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id    uuid         NOT NULL,
    issuer_id    uuid         NOT NULL,
    public_key   text         NOT NULL,
    kms_key_ref  varchar(255) NOT NULL,
    algorithm    varchar(15)  NOT NULL DEFAULT 'Ed25519',
    status       varchar(15)  NOT NULL DEFAULT 'active',
    created_at   timestamptz  NOT NULL DEFAULT now(),
    expires_at   timestamptz,
    CONSTRAINT pk_signing_keys PRIMARY KEY (id),
    CONSTRAINT uq_signing_keys_kms_key_ref UNIQUE (kms_key_ref),
    CONSTRAINT ck_signing_keys_algorithm CHECK (algorithm = 'Ed25519'),
    CONSTRAINT ck_signing_keys_status CHECK (status IN ('active','retired','revoked')),
    CONSTRAINT ck_signing_keys_vigencia CHECK (expires_at IS NULL OR expires_at > created_at),
    CONSTRAINT fk_signing_keys_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_signing_keys_issuer FOREIGN KEY (issuer_id)
        REFERENCES issuer_profiles (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_signing_keys_tenant_id ON signing_keys (tenant_id);
CREATE INDEX idx_signing_keys_issuer_id ON signing_keys (issuer_id);

-- 1.6 media_assets
-- Archivos que el administrador sube (video MP4 o PDF) directo al almacenamiento S3 mediante URL pre-firmada (FR-001).
CREATE TABLE media_assets (
    id                uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id         uuid         NOT NULL,
    uploaded_by       uuid,
    original_name     varchar(255) NOT NULL,
    s3_key            varchar(500) NOT NULL,
    mime_type         varchar(100) NOT NULL,
    size_bytes        bigint       NOT NULL,
    duration_seconds  int,
    upload_status     varchar(15)  NOT NULL DEFAULT 'pending',
    created_at        timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT pk_media_assets PRIMARY KEY (id),
    CONSTRAINT uq_media_assets_s3_key UNIQUE (s3_key),
    CONSTRAINT ck_media_assets_mime_type CHECK (mime_type IN ('video/mp4','application/pdf')),
    CONSTRAINT ck_media_assets_size_bytes CHECK (size_bytes > 0),
    CONSTRAINT ck_media_assets_duration CHECK (duration_seconds IS NULL OR duration_seconds >= 0),
    CONSTRAINT ck_media_assets_upload_status CHECK (upload_status IN ('pending','ready','failed')),
    CONSTRAINT fk_media_assets_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_media_assets_uploaded_by FOREIGN KEY (uploaded_by)
        REFERENCES admin_users (id)
        ON DELETE SET NULL ON UPDATE CASCADE
);
CREATE INDEX idx_media_assets_tenant_id ON media_assets (tenant_id);
CREATE INDEX idx_media_assets_uploaded_by ON media_assets (uploaded_by);

-- 1.7 transcode_jobs
-- Trabajos de transcodificación encolados para cada medio (FR-001).
CREATE TABLE transcode_jobs (
    id             uuid        NOT NULL DEFAULT gen_random_uuid(),
    tenant_id      uuid        NOT NULL,
    asset_id       uuid        NOT NULL,
    status         varchar(15) NOT NULL DEFAULT 'queued',
    queued_at      timestamptz NOT NULL DEFAULT now(),
    finished_at    timestamptz,
    error_message  text,
    CONSTRAINT pk_transcode_jobs PRIMARY KEY (id),
    CONSTRAINT ck_transcode_jobs_status CHECK (status IN ('queued','processing','done','failed')),
    CONSTRAINT ck_transcode_jobs_fechas CHECK (finished_at IS NULL OR finished_at >= queued_at),
    CONSTRAINT ck_transcode_jobs_finalizacion CHECK ((status IN ('done','failed')) = (finished_at IS NOT NULL)),
    CONSTRAINT fk_transcode_jobs_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_transcode_jobs_asset FOREIGN KEY (asset_id)
        REFERENCES media_assets (id)
        ON DELETE CASCADE ON UPDATE CASCADE
);
CREATE INDEX idx_transcode_jobs_tenant_id ON transcode_jobs (tenant_id);
CREATE INDEX idx_transcode_jobs_asset_id ON transcode_jobs (asset_id);

-- 1.8 media_renditions
-- Versiones adaptativas (HLS/DASH) generadas por un trabajo de transcodificación.
CREATE TABLE media_renditions (
    id            uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id     uuid         NOT NULL,
    job_id        uuid         NOT NULL,
    protocol      varchar(10)  NOT NULL,
    bitrate_kbps  int          NOT NULL,
    manifest_key  varchar(500) NOT NULL,
    CONSTRAINT pk_media_renditions PRIMARY KEY (id),
    CONSTRAINT uq_media_renditions_job_protocol_bitrate UNIQUE (job_id, protocol, bitrate_kbps),
    CONSTRAINT ck_media_renditions_protocol CHECK (protocol IN ('HLS','DASH')),
    CONSTRAINT ck_media_renditions_bitrate CHECK (bitrate_kbps > 0),
    CONSTRAINT fk_media_renditions_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_media_renditions_job FOREIGN KEY (job_id)
        REFERENCES transcode_jobs (id)
        ON DELETE CASCADE ON UPDATE CASCADE
);
CREATE INDEX idx_media_renditions_tenant_id ON media_renditions (tenant_id);

-- 1.9 courses
-- Cursos que cada empresa arma con sus propios materiales (agnóstico de contenido).
CREATE TABLE courses (
    id           uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id    uuid         NOT NULL,
    title        varchar(150) NOT NULL,
    description  text,
    status       varchar(15)  NOT NULL DEFAULT 'draft',
    created_at   timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT pk_courses PRIMARY KEY (id),
    CONSTRAINT uq_courses_tenant_title UNIQUE (tenant_id, title),
    CONSTRAINT ck_courses_status CHECK (status IN ('draft','published','archived')),
    CONSTRAINT fk_courses_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);

-- 1.10 assessments
-- Exámenes de un curso. La calificación mínima NO vive aquí: está en assignable_units.mastery_score.
CREATE TABLE assessments (
    id                 uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id          uuid         NOT NULL,
    course_id          uuid         NOT NULL,
    title              varchar(150) NOT NULL,
    shuffle_questions  boolean      NOT NULL DEFAULT true,
    shuffle_options    boolean      NOT NULL DEFAULT true,
    CONSTRAINT pk_assessments PRIMARY KEY (id),
    CONSTRAINT uq_assessments_course_title UNIQUE (course_id, title),
    CONSTRAINT fk_assessments_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_assessments_course FOREIGN KEY (course_id)
        REFERENCES courses (id)
        ON DELETE CASCADE ON UPDATE CASCADE
);
CREATE INDEX idx_assessments_tenant_id ON assessments (tenant_id);

-- 1.11 questions
-- Banco de preguntas de un examen.
CREATE TABLE questions (
    id             uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id      uuid         NOT NULL,
    assessment_id  uuid         NOT NULL,
    prompt         text         NOT NULL,
    type           varchar(20)  NOT NULL DEFAULT 'single_choice',
    weight         numeric(5,2) NOT NULL DEFAULT 1.00,
    position       int          NOT NULL,
    CONSTRAINT pk_questions PRIMARY KEY (id),
    CONSTRAINT uq_questions_assessment_position UNIQUE (assessment_id, position),
    CONSTRAINT ck_questions_type CHECK (type IN ('single_choice','true_false')),
    CONSTRAINT ck_questions_weight CHECK (weight > 0),
    CONSTRAINT ck_questions_position CHECK (position > 0),
    CONSTRAINT fk_questions_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_questions_assessment FOREIGN KEY (assessment_id)
        REFERENCES assessments (id)
        ON DELETE CASCADE ON UPDATE CASCADE
);
CREATE INDEX idx_questions_tenant_id ON questions (tenant_id);

-- 1.12 question_options
-- Opciones de respuesta de una pregunta; exactamente una es correcta, el resto son distractores.
CREATE TABLE question_options (
    id           uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id    uuid         NOT NULL,
    question_id  uuid         NOT NULL,
    option_text  varchar(500) NOT NULL,
    is_correct   boolean      NOT NULL DEFAULT false,
    CONSTRAINT pk_question_options PRIMARY KEY (id),
    CONSTRAINT uq_question_options_question_text UNIQUE (question_id, option_text),
    CONSTRAINT uq_question_options_question_id_id UNIQUE (question_id, id),
    CONSTRAINT fk_question_options_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_question_options_question FOREIGN KEY (question_id)
        REFERENCES questions (id)
        ON DELETE CASCADE ON UPDATE CASCADE
);
CREATE INDEX idx_question_options_tenant_id ON question_options (tenant_id);
-- índice único parcial: solo una opción correcta por pregunta
CREATE UNIQUE INDEX uq_question_options_una_correcta ON question_options (question_id) WHERE is_correct;

-- 1.13 assignable_units
-- Unidades Asignables (AU) del cmi5: cada una es un medio (video/PDF) o un examen. Aquí viven moveOn y masteryScore,
-- únicos para el manifiesto (FR-003).
CREATE TABLE assignable_units (
    id             uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id      uuid         NOT NULL,
    course_id      uuid         NOT NULL,
    asset_id       uuid,
    assessment_id  uuid,
    title          varchar(150) NOT NULL,
    move_on        varchar(20)  NOT NULL DEFAULT 'Completed',
    mastery_score  numeric(3,2),
    position       int          NOT NULL,
    CONSTRAINT pk_assignable_units PRIMARY KEY (id),
    CONSTRAINT uq_assignable_units_assessment_id UNIQUE (assessment_id),
    CONSTRAINT uq_assignable_units_course_position UNIQUE (course_id, position),
    CONSTRAINT ck_assignable_units_move_on CHECK (move_on IN
        ('Passed','Completed','CompletedAndPassed','CompletedOrPassed','NotApplicable')),
    CONSTRAINT ck_assignable_units_mastery_score CHECK (mastery_score IS NULL OR mastery_score BETWEEN 0 AND 1),
    CONSTRAINT ck_assignable_units_position CHECK (position > 0),
    CONSTRAINT ck_assignable_units_contenido_xor CHECK (
        (asset_id IS NOT NULL AND assessment_id IS NULL AND mastery_score IS NULL)
        OR (asset_id IS NULL AND assessment_id IS NOT NULL AND mastery_score IS NOT NULL)),
    CONSTRAINT ck_assignable_units_move_on_tipo CHECK (
        (asset_id IS NOT NULL AND move_on IN ('Completed','NotApplicable'))
        OR (assessment_id IS NOT NULL AND move_on IN ('Passed','CompletedAndPassed','CompletedOrPassed'))),
    CONSTRAINT fk_assignable_units_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_assignable_units_course FOREIGN KEY (course_id)
        REFERENCES courses (id)
        ON DELETE CASCADE ON UPDATE CASCADE,
    CONSTRAINT fk_assignable_units_asset FOREIGN KEY (asset_id)
        REFERENCES media_assets (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_assignable_units_assessment FOREIGN KEY (assessment_id)
        REFERENCES assessments (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_assignable_units_tenant_id ON assignable_units (tenant_id);
CREATE INDEX idx_assignable_units_asset_id ON assignable_units (asset_id);

-- 1.14 cmi5_packages
-- Versiones del paquete cmi5 que sintetiza el orquestador. Cada versión es una instantánea inmutable del manifiesto (FR-003).
CREATE TABLE cmi5_packages (
    id            uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id     uuid         NOT NULL,
    course_id     uuid         NOT NULL,
    version       int          NOT NULL,
    manifest_xml  xml          NOT NULL,
    package_key   varchar(500) NOT NULL,
    validated_at  timestamptz,
    created_at    timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT pk_cmi5_packages PRIMARY KEY (id),
    CONSTRAINT uq_cmi5_packages_package_key UNIQUE (package_key),
    CONSTRAINT uq_cmi5_packages_course_version UNIQUE (course_id, version),
    CONSTRAINT ck_cmi5_packages_version CHECK (version > 0),
    CONSTRAINT fk_cmi5_packages_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_cmi5_packages_course FOREIGN KEY (course_id)
        REFERENCES courses (id)
        ON DELETE CASCADE ON UPDATE CASCADE
);
CREATE INDEX idx_cmi5_packages_tenant_id ON cmi5_packages (tenant_id);

-- 1.15 badge_definitions
-- Plantilla de insignia (Open Badges 3.0) que otorga un curso al completarse.
CREATE TABLE badge_definitions (
    id              uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id       uuid         NOT NULL,
    course_id       uuid         NOT NULL,
    name            varchar(150) NOT NULL,
    criteria        text         NOT NULL,
    image_key       varchar(500) NOT NULL,
    renewal_months  int,
    created_at      timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT pk_badge_definitions PRIMARY KEY (id),
    CONSTRAINT uq_badge_definitions_course_name UNIQUE (course_id, name),
    CONSTRAINT ck_badge_definitions_renewal CHECK (renewal_months IS NULL OR renewal_months > 0),
    CONSTRAINT fk_badge_definitions_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_badge_definitions_course FOREIGN KEY (course_id)
        REFERENCES courses (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_badge_definitions_tenant_id ON badge_definitions (tenant_id);

-- 1.16 enrollments
-- TABLA INTERMEDIA N:M entre empleados y cursos. Cada fila es una inscripción con su registration_uuid de cmi5.
CREATE TABLE enrollments (
    id                 uuid        NOT NULL DEFAULT gen_random_uuid(),
    tenant_id          uuid        NOT NULL,
    learner_id         uuid        NOT NULL,
    course_id          uuid        NOT NULL,
    registration_uuid  uuid        NOT NULL DEFAULT gen_random_uuid(),
    status             varchar(15) NOT NULL DEFAULT 'enrolled',
    enrolled_at        timestamptz NOT NULL DEFAULT now(),
    completed_at       timestamptz,
    CONSTRAINT pk_enrollments PRIMARY KEY (id),
    CONSTRAINT uq_enrollments_registration_uuid UNIQUE (registration_uuid),
    CONSTRAINT uq_enrollments_learner_course UNIQUE (learner_id, course_id),
    CONSTRAINT ck_enrollments_status CHECK (status IN ('enrolled','in_progress','completed','withdrawn')),
    CONSTRAINT ck_enrollments_fechas CHECK (completed_at IS NULL OR completed_at >= enrolled_at),
    CONSTRAINT ck_enrollments_completado CHECK ((status = 'completed') = (completed_at IS NOT NULL)),
    CONSTRAINT fk_enrollments_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_enrollments_learner FOREIGN KEY (learner_id)
        REFERENCES learners (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_enrollments_course FOREIGN KEY (course_id)
        REFERENCES courses (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_enrollments_tenant_id ON enrollments (tenant_id);
CREATE INDEX idx_enrollments_course_id ON enrollments (course_id);

-- 1.17 cmi5_sessions
-- Sesiones de lanzamiento de una AU por un empleado (fetch URL → token).
CREATE TABLE cmi5_sessions (
    id                uuid        NOT NULL DEFAULT gen_random_uuid(),
    tenant_id         uuid        NOT NULL,
    enrollment_id     uuid        NOT NULL,
    au_id             uuid        NOT NULL,
    session_uuid      uuid        NOT NULL DEFAULT gen_random_uuid(),
    fetch_token_hash  bytea       NOT NULL,
    started_at        timestamptz NOT NULL DEFAULT now(),
    ended_at          timestamptz,
    result            varchar(15),
    CONSTRAINT pk_cmi5_sessions PRIMARY KEY (id),
    CONSTRAINT uq_cmi5_sessions_session_uuid UNIQUE (session_uuid),
    CONSTRAINT ck_cmi5_sessions_token_len CHECK (octet_length(fetch_token_hash) = 32),
    CONSTRAINT ck_cmi5_sessions_result CHECK (result IS NULL OR result IN
        ('Passed','Failed','Completed','Abandoned','Waived')),
    CONSTRAINT ck_cmi5_sessions_fechas CHECK (ended_at IS NULL OR ended_at >= started_at),
    CONSTRAINT fk_cmi5_sessions_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_cmi5_sessions_enrollment FOREIGN KEY (enrollment_id)
        REFERENCES enrollments (id)
        ON DELETE CASCADE ON UPDATE CASCADE,
    CONSTRAINT fk_cmi5_sessions_au FOREIGN KEY (au_id)
        REFERENCES assignable_units (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_cmi5_sessions_tenant_id ON cmi5_sessions (tenant_id);
CREATE INDEX idx_cmi5_sessions_enrollment_id ON cmi5_sessions (enrollment_id);
CREATE INDEX idx_cmi5_sessions_au_id ON cmi5_sessions (au_id);

-- 1.18 assessment_attempts
-- Intentos de examen. La semilla (seed) genera la permutación única de cada intento (FR-002).
CREATE TABLE assessment_attempts (
    id             uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id      uuid         NOT NULL,
    enrollment_id  uuid         NOT NULL,
    assessment_id  uuid         NOT NULL,
    seed           bigint       NOT NULL,
    score_scaled   numeric(4,3),
    started_at     timestamptz  NOT NULL DEFAULT now(),
    submitted_at   timestamptz,
    CONSTRAINT pk_assessment_attempts PRIMARY KEY (id),
    CONSTRAINT uq_assessment_attempts_enrollment_assessment_seed UNIQUE (enrollment_id, assessment_id, seed),
    CONSTRAINT ck_assessment_attempts_score CHECK (score_scaled IS NULL OR score_scaled BETWEEN 0 AND 1),
    CONSTRAINT ck_assessment_attempts_fechas CHECK (submitted_at IS NULL OR submitted_at >= started_at),
    CONSTRAINT ck_assessment_attempts_entrega_puntaje CHECK ((submitted_at IS NULL) = (score_scaled IS NULL)),
    CONSTRAINT fk_assessment_attempts_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_assessment_attempts_enrollment FOREIGN KEY (enrollment_id)
        REFERENCES enrollments (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_assessment_attempts_assessment FOREIGN KEY (assessment_id)
        REFERENCES assessments (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_assessment_attempts_tenant_id ON assessment_attempts (tenant_id);
CREATE INDEX idx_assessment_attempts_assessment_id ON assessment_attempts (assessment_id);

-- 1.19 attempt_items
-- TABLA INTERMEDIA N:M entre intentos y preguntas: registra el orden presentado y la opción elegida. «is_correct» se
-- calcula en la vista v_attempt_item_results.
CREATE TABLE attempt_items (
    id                  uuid NOT NULL DEFAULT gen_random_uuid(),
    tenant_id           uuid NOT NULL,
    attempt_id          uuid NOT NULL,
    question_id         uuid NOT NULL,
    selected_option_id  uuid,
    presented_order     int  NOT NULL,
    CONSTRAINT pk_attempt_items PRIMARY KEY (id),
    CONSTRAINT uq_attempt_items_attempt_question UNIQUE (attempt_id, question_id),
    CONSTRAINT uq_attempt_items_attempt_order UNIQUE (attempt_id, presented_order),
    CONSTRAINT ck_attempt_items_presented_order CHECK (presented_order > 0),
    CONSTRAINT fk_attempt_items_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_attempt_items_attempt FOREIGN KEY (attempt_id)
        REFERENCES assessment_attempts (id)
        ON DELETE CASCADE ON UPDATE CASCADE,
    CONSTRAINT fk_attempt_items_question FOREIGN KEY (question_id)
        REFERENCES questions (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_attempt_items_selected_option FOREIGN KEY (question_id, selected_option_id)
        REFERENCES question_options (question_id, id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_attempt_items_tenant_id ON attempt_items (tenant_id);
CREATE INDEX idx_attempt_items_question_id ON attempt_items (question_id);
CREATE INDEX idx_attempt_items_question_id_selected_option_id ON attempt_items (question_id, selected_option_id);

-- 1.20 attempt_item_options
-- TABLA INTERMEDIA N:M entre renglones de intento y opciones: guarda el orden en que se mostró cada opción
-- (reemplaza al JSON option_order y respeta 1FN).
CREATE TABLE attempt_item_options (
    attempt_item_id  uuid NOT NULL,
    option_id        uuid NOT NULL,
    tenant_id        uuid NOT NULL,
    position         int  NOT NULL,
    CONSTRAINT pk_attempt_item_options PRIMARY KEY (attempt_item_id, option_id),
    CONSTRAINT uq_attempt_item_options_item_position UNIQUE (attempt_item_id, position),
    CONSTRAINT ck_attempt_item_options_position CHECK (position > 0),
    CONSTRAINT fk_attempt_item_options_attempt_item FOREIGN KEY (attempt_item_id)
        REFERENCES attempt_items (id)
        ON DELETE CASCADE ON UPDATE CASCADE,
    CONSTRAINT fk_attempt_item_options_option FOREIGN KEY (option_id)
        REFERENCES question_options (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_attempt_item_options_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_attempt_item_options_option_id ON attempt_item_options (option_id);
CREATE INDEX idx_attempt_item_options_tenant_id ON attempt_item_options (tenant_id);

-- 1.21 status_lists
-- Listas de estado W3C (bitstring) por emisor para revocar o suspender credenciales sin alterarlas.
CREATE TABLE status_lists (
    id            uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id     uuid         NOT NULL,
    issuer_id     uuid         NOT NULL,
    list_url      varchar(500) NOT NULL,
    purpose       varchar(15)  NOT NULL,
    encoded_list  text         NOT NULL,
    updated_at    timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT pk_status_lists PRIMARY KEY (id),
    CONSTRAINT uq_status_lists_list_url UNIQUE (list_url),
    CONSTRAINT ck_status_lists_purpose CHECK (purpose IN ('revocation','suspension')),
    CONSTRAINT fk_status_lists_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_status_lists_issuer FOREIGN KEY (issuer_id)
        REFERENCES issuer_profiles (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_status_lists_tenant_id ON status_lists (tenant_id);
CREATE INDEX idx_status_lists_issuer_id ON status_lists (issuer_id);

-- 1.22 credentials
-- Credenciales Open Badges 3.0 emitidas, una por inscripción completada (FR-004). El learner y el emisor se obtienen
-- vía enrollment_id y key_id.
CREATE TABLE credentials (
    id                   uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id            uuid         NOT NULL,
    enrollment_id        uuid         NOT NULL,
    badge_definition_id  uuid         NOT NULL,
    key_id               uuid         NOT NULL,
    status_list_id       uuid,
    status_index         int,
    credential_jsonld    jsonb        NOT NULL,
    baked_asset_key      varchar(500),
    issued_at            timestamptz  NOT NULL DEFAULT now(),
    expires_at           timestamptz,
    status               varchar(15)  NOT NULL DEFAULT 'active',
    CONSTRAINT pk_credentials PRIMARY KEY (id),
    CONSTRAINT uq_credentials_enrollment_id UNIQUE (enrollment_id),
    CONSTRAINT uq_credentials_status_list_index UNIQUE (status_list_id, status_index),
    CONSTRAINT ck_credentials_status_index CHECK (status_index IS NULL OR status_index >= 0),
    CONSTRAINT ck_credentials_jsonld_objeto CHECK (jsonb_typeof(credential_jsonld) = 'object'),
    CONSTRAINT ck_credentials_status CHECK (status IN ('active','suspended','revoked')),
    CONSTRAINT ck_credentials_vigencia CHECK (expires_at IS NULL OR expires_at > issued_at),
    CONSTRAINT ck_credentials_status_par CHECK ((status_list_id IS NULL) = (status_index IS NULL)),
    CONSTRAINT fk_credentials_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_credentials_enrollment FOREIGN KEY (enrollment_id)
        REFERENCES enrollments (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_credentials_badge_definition FOREIGN KEY (badge_definition_id)
        REFERENCES badge_definitions (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_credentials_key FOREIGN KEY (key_id)
        REFERENCES signing_keys (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_credentials_status_list FOREIGN KEY (status_list_id)
        REFERENCES status_lists (id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);
CREATE INDEX idx_credentials_tenant_id ON credentials (tenant_id);
CREATE INDEX idx_credentials_badge_definition_id ON credentials (badge_definition_id);
CREATE INDEX idx_credentials_key_id ON credentials (key_id);

-- 1.23 audit_log
-- Bitácora de acciones de los administradores y del sistema (insumo para la auditoría de la Fase 2).
CREATE TABLE audit_log (
    id          uuid         NOT NULL DEFAULT gen_random_uuid(),
    tenant_id   uuid         NOT NULL,
    admin_id    uuid,
    action      varchar(20)  NOT NULL,
    entity      varchar(60)  NOT NULL,
    entity_id   uuid,
    payload     jsonb,
    created_at  timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT pk_audit_log PRIMARY KEY (id),
    CONSTRAINT ck_audit_log_action CHECK (action IN ('create','update','delete','login','issue','revoke','suspend')),
    CONSTRAINT fk_audit_log_tenant FOREIGN KEY (tenant_id)
        REFERENCES tenants (id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    CONSTRAINT fk_audit_log_admin FOREIGN KEY (admin_id)
        REFERENCES admin_users (id)
        ON DELETE SET NULL ON UPDATE CASCADE
);
CREATE INDEX idx_audit_log_tenant_id ON audit_log (tenant_id);
CREATE INDEX idx_audit_log_admin_id ON audit_log (admin_id);

-- 2. VISTAS (valores derivados que se eliminaron de las tablas para cumplir 3FN) -
-- security_invoker = true: la vista respeta las políticas RLS del usuario que consulta (Fase 2).

-- 2.1 is_correct de cada respuesta: se deduce de la opción elegida.
CREATE VIEW v_attempt_item_results WITH (security_invoker = true) AS
SELECT ai.id AS attempt_item_id,
       ai.tenant_id,
       ai.attempt_id,
       ai.question_id,
       ai.selected_option_id,
       COALESCE(qo.is_correct, false) AS is_correct
FROM attempt_items ai
LEFT JOIN question_options qo ON qo.id = ai.selected_option_id;

-- 2.2 passed de cada intento: puntaje escalado >= masteryScore de la AU del examen.
CREATE VIEW v_assessment_attempt_results WITH (security_invoker = true) AS
SELECT aa.id AS attempt_id,
       aa.tenant_id,
       aa.enrollment_id,
       aa.assessment_id,
       aa.seed,
       aa.score_scaled,
       au.mastery_score,
       (aa.score_scaled >= au.mastery_score) AS passed,
       aa.started_at,
       aa.submitted_at
FROM assessment_attempts aa
JOIN assignable_units au ON au.assessment_id = aa.assessment_id;

-- 3. FUNCIONES (autenticación) -----------------------------------------------
-- El login busca por correo antes de conocer la empresa, por lo que debe saltarse RLS: esta función SECURITY
-- DEFINER es la única que lo hace y devuelve al administrador y el estado de su empresa (tenant_status).
CREATE OR REPLACE FUNCTION auth_find_admin(p_email text)
RETURNS TABLE (
    id uuid, tenant_id uuid, email text, role text,
    status text, password_hash varchar, tenant_status text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
    SELECT a.id, a.tenant_id, a.email::text, a.role::text,
           a.status::text, a.password_hash, t.status::text
    FROM admin_users a
    JOIN tenants t ON t.id = a.tenant_id
    WHERE a.email = p_email;
$$;
REVOKE ALL ON FUNCTION auth_find_admin(text) FROM PUBLIC;

-- Fase 2, al crear el rol de la aplicación:
-- GRANT EXECUTE ON FUNCTION auth_find_admin(text) TO app_user;

-- Fin del script de estructura.
