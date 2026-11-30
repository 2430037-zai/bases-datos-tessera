-- ============================================================================
-- Tessera · Capa de seguridad Fase 2 (reconstruida del Reporte Fase 2)
-- Base destino: microcredenciales_equipo
--
-- Las contraseñas vienen como marcadores __USR_*_PASSWORD__ y se sustituyen
-- en el despliegue desde C:\bases-datos-tessera\.env (never versionar secretos).
--
-- Verificaciones del reporte:
--   pg_policies  -> 23 políticas 'pol_tenant_aislamiento'
--   pg_trigger   -> 37 triggers del informe
--                    (29 trg_tc_*, 6 trg_bit_*, 1 trg_cifra_email,
--                     1 trg_una_correcta)
--   pg_roles     -> 4 roles NOLOGIN + 4 usuarios LOGIN
-- ============================================================================

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ---------------------------------------------------------------------------
-- 1. Columna cifrada y tabla de bitácora
-- ---------------------------------------------------------------------------
ALTER TABLE learners ADD COLUMN IF NOT EXISTS email_cifrado bytea;

CREATE TABLE IF NOT EXISTS bitacora_auditoria (
    id                bigserial    PRIMARY KEY,
    tabla_afectada    varchar(60)  NOT NULL,
    operacion         varchar(10)  NOT NULL CHECK (operacion IN ('INSERT','UPDATE','DELETE')),
    usuario_bd        varchar(60)  NOT NULL,
    fecha_hora        timestamptz  NOT NULL DEFAULT now(),
    tenant_id         uuid,
    valores_anteriores jsonb,
    valores_nuevos     jsonb
);
CREATE INDEX IF NOT EXISTS idx_bitacora_tenant_fecha
    ON bitacora_auditoria (tenant_id, fecha_hora);

-- ---------------------------------------------------------------------------
-- 2. Funciones de trigger
-- ---------------------------------------------------------------------------

-- 2.1 Coherencia de tenant entre padre e hijo (29 relaciones)
CREATE OR REPLACE FUNCTION fn_tenant_coherente() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_parent_table text := TG_ARGV[0];
    v_child_cols   text[] := string_to_array(TG_ARGV[1], ',');
    v_parent_cols  text[] := string_to_array(coalesce(TG_ARGV[2], 'id'), ',');
    v_parent uuid;
    v_val text;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;

    -- Único caso compuesto del modelo: attempt_items -> question_options
    IF array_length(v_child_cols, 1) = 1 THEN
        v_val := to_jsonb(NEW) ->> btrim(v_child_cols[1]);
        IF v_val IS NULL THEN
            RETURN NEW;
        END IF;
        EXECUTE format(
            'SELECT tenant_id FROM public.%I WHERE %I = $1::uuid',
            v_parent_table, btrim(v_parent_cols[1])
        ) INTO v_parent USING v_val;
    ELSIF TG_TABLE_NAME = 'attempt_items'
          AND btrim(v_child_cols[1]) = 'question_id'
          AND btrim(v_child_cols[2]) = 'selected_option_id' THEN
        IF NEW.selected_option_id IS NULL THEN
            RETURN NEW;
        END IF;
        SELECT tenant_id INTO v_parent
          FROM public.question_options
         WHERE question_id = NEW.question_id
           AND id = NEW.selected_option_id;
    ELSE
        RAISE EXCEPTION 'fn_tenant_coherente: caso compuesto no soportado (%)', TG_ARGV[1];
    END IF;

    -- Si el padre no existe, la FK de Fase 1 ya lo reportará.
    IF v_parent IS NOT NULL AND v_parent IS DISTINCT FROM NEW.tenant_id THEN
        RAISE EXCEPTION
            'Tenant incoherente: %.% apunta a % de otra empresa',
            TG_TABLE_NAME, TG_ARGV[1], v_parent_table
            USING ERRCODE = '23514';
    END IF;

    RETURN NEW;
END;
$$;

-- 2.2 Bitácora de auditoría (excluye campos sensibles)
CREATE OR REPLACE FUNCTION fn_bitacora() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_old jsonb;
    v_new jsonb;
    v_tenant uuid;
    v_excluidos text[] := ARRAY[
        'password_hash','email','email_salt','email_cifrado','fetch_token_hash'
    ];
BEGIN
    IF TG_OP = 'DELETE' THEN
        v_old := to_jsonb(OLD) - v_excluidos;
        v_tenant := (to_jsonb(OLD) ->> 'tenant_id')::uuid;
    ELSE
        v_new := to_jsonb(NEW) - v_excluidos;
        v_tenant := (to_jsonb(NEW) ->> 'tenant_id')::uuid;
        IF TG_OP = 'UPDATE' THEN
            v_old := to_jsonb(OLD) - v_excluidos;
        END IF;
    END IF;

    INSERT INTO bitacora_auditoria
        (tabla_afectada, operacion, usuario_bd, fecha_hora,
         tenant_id, valores_anteriores, valores_nuevos)
    VALUES
        (TG_TABLE_NAME, TG_OP, session_user, now(),
         v_tenant, v_old, v_new);

    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

-- 2.3 Cifrado de learners.email
CREATE OR REPLACE FUNCTION fn_cifra_email() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_clave   text;
    v_cifrar  boolean;
BEGIN
    IF TG_OP = 'INSERT' THEN
        v_cifrar := true;
    ELSE
        v_cifrar := NEW.email IS DISTINCT FROM OLD.email;
    END IF;

    IF v_cifrar THEN
        v_clave := current_setting('app.clave_cifrado', true);
        IF v_clave IS NULL OR v_clave = '' THEN
            RAISE EXCEPTION 'app.clave_cifrado no definida; no se guarda el empleado'
                USING ERRCODE = '22023';
        END IF;
        NEW.email_cifrado := pgp_sym_encrypt(NEW.email, v_clave);
    END IF;
    RETURN NEW;
END;
$$;

-- 2.4 Descifrado restringido a rol_admin y a la empresa activa
CREATE OR REPLACE FUNCTION fn_descifra_email(p_learner uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_clave text;
    v_email text;
BEGIN
    IF NOT pg_has_role(session_user, 'rol_admin', 'MEMBER') THEN
        RAISE EXCEPTION 'Sin autorización para descifrar correos'
            USING ERRCODE = '42501';
    END IF;

    v_clave := current_setting('app.clave_cifrado', true);
    IF v_clave IS NULL OR v_clave = '' THEN
        RAISE EXCEPTION 'app.clave_cifrado no definida' USING ERRCODE = '22023';
    END IF;

    SELECT pgp_sym_decrypt(l.email_cifrado, v_clave)
      INTO v_email
      FROM learners l
     WHERE l.id = p_learner
       AND l.tenant_id = nullif(current_setting('app.tenant_id', true), '')::uuid;

    RETURN v_email;
END;
$$;

-- 2.5 Al menos una opción correcta por pregunta (trigger diferido)
CREATE OR REPLACE FUNCTION fn_una_correcta() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_question  uuid;
    v_questions uuid[];
BEGIN
    IF TG_OP = 'DELETE' THEN
        v_questions := ARRAY[OLD.question_id];
    ELSIF TG_OP = 'UPDATE' AND OLD.question_id IS DISTINCT FROM NEW.question_id THEN
        v_questions := ARRAY[OLD.question_id, NEW.question_id];
    ELSE
        v_questions := ARRAY[NEW.question_id];
    END IF;

    FOREACH v_question IN ARRAY v_questions LOOP
        IF NOT EXISTS (
            SELECT 1 FROM question_options qo
             WHERE qo.question_id = v_question AND qo.is_correct
        ) THEN
            RAISE EXCEPTION 'La pregunta % debe tener al menos una opción correcta', v_question
                USING ERRCODE = '23514';
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

-- ---------------------------------------------------------------------------
-- 3. Vista de acceso restringido
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW vw_learners_publico AS
SELECT id, tenant_id, external_ref, status, created_at
  FROM learners
 WHERE tenant_id = nullif(current_setting('app.tenant_id', true), '')::uuid;

-- ---------------------------------------------------------------------------
-- 4. Triggers de coherencia de tenant (29)
--    Parámetros: padre, columna(s) hija(s), columna(s) padre
-- ---------------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_tc_signing_keys_issuer ON signing_keys;
CREATE TRIGGER trg_tc_signing_keys_issuer BEFORE INSERT OR UPDATE ON signing_keys
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('issuer_profiles','issuer_id','id');

DROP TRIGGER IF EXISTS trg_tc_media_assets_uploaded_by ON media_assets;
CREATE TRIGGER trg_tc_media_assets_uploaded_by BEFORE INSERT OR UPDATE ON media_assets
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('admin_users','uploaded_by','id');

DROP TRIGGER IF EXISTS trg_tc_transcode_jobs_asset ON transcode_jobs;
CREATE TRIGGER trg_tc_transcode_jobs_asset BEFORE INSERT OR UPDATE ON transcode_jobs
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('media_assets','asset_id','id');

DROP TRIGGER IF EXISTS trg_tc_media_renditions_job ON media_renditions;
CREATE TRIGGER trg_tc_media_renditions_job BEFORE INSERT OR UPDATE ON media_renditions
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('transcode_jobs','job_id','id');

DROP TRIGGER IF EXISTS trg_tc_assessments_course ON assessments;
CREATE TRIGGER trg_tc_assessments_course BEFORE INSERT OR UPDATE ON assessments
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('courses','course_id','id');

DROP TRIGGER IF EXISTS trg_tc_questions_assessment ON questions;
CREATE TRIGGER trg_tc_questions_assessment BEFORE INSERT OR UPDATE ON questions
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('assessments','assessment_id','id');

DROP TRIGGER IF EXISTS trg_tc_question_options_question ON question_options;
CREATE TRIGGER trg_tc_question_options_question BEFORE INSERT OR UPDATE ON question_options
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('questions','question_id','id');

DROP TRIGGER IF EXISTS trg_tc_assignable_units_course ON assignable_units;
CREATE TRIGGER trg_tc_assignable_units_course BEFORE INSERT OR UPDATE ON assignable_units
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('courses','course_id','id');

DROP TRIGGER IF EXISTS trg_tc_assignable_units_asset ON assignable_units;
CREATE TRIGGER trg_tc_assignable_units_asset BEFORE INSERT OR UPDATE ON assignable_units
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('media_assets','asset_id','id');

DROP TRIGGER IF EXISTS trg_tc_assignable_units_assessment ON assignable_units;
CREATE TRIGGER trg_tc_assignable_units_assessment BEFORE INSERT OR UPDATE ON assignable_units
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('assessments','assessment_id','id');

DROP TRIGGER IF EXISTS trg_tc_cmi5_packages_course ON cmi5_packages;
CREATE TRIGGER trg_tc_cmi5_packages_course BEFORE INSERT OR UPDATE ON cmi5_packages
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('courses','course_id','id');

DROP TRIGGER IF EXISTS trg_tc_badge_definitions_course ON badge_definitions;
CREATE TRIGGER trg_tc_badge_definitions_course BEFORE INSERT OR UPDATE ON badge_definitions
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('courses','course_id','id');

DROP TRIGGER IF EXISTS trg_tc_enrollments_learner ON enrollments;
CREATE TRIGGER trg_tc_enrollments_learner BEFORE INSERT OR UPDATE ON enrollments
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('learners','learner_id','id');

DROP TRIGGER IF EXISTS trg_tc_enrollments_course ON enrollments;
CREATE TRIGGER trg_tc_enrollments_course BEFORE INSERT OR UPDATE ON enrollments
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('courses','course_id','id');

DROP TRIGGER IF EXISTS trg_tc_cmi5_sessions_enrollment ON cmi5_sessions;
CREATE TRIGGER trg_tc_cmi5_sessions_enrollment BEFORE INSERT OR UPDATE ON cmi5_sessions
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('enrollments','enrollment_id','id');

DROP TRIGGER IF EXISTS trg_tc_cmi5_sessions_au ON cmi5_sessions;
CREATE TRIGGER trg_tc_cmi5_sessions_au BEFORE INSERT OR UPDATE ON cmi5_sessions
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('assignable_units','au_id','id');

DROP TRIGGER IF EXISTS trg_tc_assessment_attempts_enrollment ON assessment_attempts;
CREATE TRIGGER trg_tc_assessment_attempts_enrollment BEFORE INSERT OR UPDATE ON assessment_attempts
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('enrollments','enrollment_id','id');

DROP TRIGGER IF EXISTS trg_tc_assessment_attempts_assessment ON assessment_attempts;
CREATE TRIGGER trg_tc_assessment_attempts_assessment BEFORE INSERT OR UPDATE ON assessment_attempts
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('assessments','assessment_id','id');

DROP TRIGGER IF EXISTS trg_tc_attempt_items_attempt ON attempt_items;
CREATE TRIGGER trg_tc_attempt_items_attempt BEFORE INSERT OR UPDATE ON attempt_items
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('assessment_attempts','attempt_id','id');

DROP TRIGGER IF EXISTS trg_tc_attempt_items_question ON attempt_items;
CREATE TRIGGER trg_tc_attempt_items_question BEFORE INSERT OR UPDATE ON attempt_items
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('questions','question_id','id');

DROP TRIGGER IF EXISTS trg_tc_attempt_items_selected_option ON attempt_items;
CREATE TRIGGER trg_tc_attempt_items_selected_option BEFORE INSERT OR UPDATE ON attempt_items
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente(
    'question_options','question_id,selected_option_id','question_id,id'
  );

DROP TRIGGER IF EXISTS trg_tc_attempt_item_options_item ON attempt_item_options;
CREATE TRIGGER trg_tc_attempt_item_options_item BEFORE INSERT OR UPDATE ON attempt_item_options
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('attempt_items','attempt_item_id','id');

DROP TRIGGER IF EXISTS trg_tc_attempt_item_options_option ON attempt_item_options;
CREATE TRIGGER trg_tc_attempt_item_options_option BEFORE INSERT OR UPDATE ON attempt_item_options
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('question_options','option_id','id');

DROP TRIGGER IF EXISTS trg_tc_status_lists_issuer ON status_lists;
CREATE TRIGGER trg_tc_status_lists_issuer BEFORE INSERT OR UPDATE ON status_lists
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('issuer_profiles','issuer_id','id');

DROP TRIGGER IF EXISTS trg_tc_credentials_enrollment ON credentials;
CREATE TRIGGER trg_tc_credentials_enrollment BEFORE INSERT OR UPDATE ON credentials
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('enrollments','enrollment_id','id');

DROP TRIGGER IF EXISTS trg_tc_credentials_badge ON credentials;
CREATE TRIGGER trg_tc_credentials_badge BEFORE INSERT OR UPDATE ON credentials
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('badge_definitions','badge_definition_id','id');

DROP TRIGGER IF EXISTS trg_tc_credentials_key ON credentials;
CREATE TRIGGER trg_tc_credentials_key BEFORE INSERT OR UPDATE ON credentials
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('signing_keys','key_id','id');

DROP TRIGGER IF EXISTS trg_tc_credentials_status_list ON credentials;
CREATE TRIGGER trg_tc_credentials_status_list BEFORE INSERT OR UPDATE ON credentials
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('status_lists','status_list_id','id');

DROP TRIGGER IF EXISTS trg_tc_audit_log_admin ON audit_log;
CREATE TRIGGER trg_tc_audit_log_admin BEFORE INSERT OR UPDATE ON audit_log
  FOR EACH ROW EXECUTE FUNCTION fn_tenant_coherente('admin_users','admin_id','id');

-- ---------------------------------------------------------------------------
-- 5. Triggers de bitácora (6)
-- ---------------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_bit_admin_users ON admin_users;
CREATE TRIGGER trg_bit_admin_users AFTER INSERT OR UPDATE OR DELETE ON admin_users
  FOR EACH ROW EXECUTE FUNCTION fn_bitacora();

DROP TRIGGER IF EXISTS trg_bit_learners ON learners;
CREATE TRIGGER trg_bit_learners AFTER INSERT OR UPDATE OR DELETE ON learners
  FOR EACH ROW EXECUTE FUNCTION fn_bitacora();

DROP TRIGGER IF EXISTS trg_bit_enrollments ON enrollments;
CREATE TRIGGER trg_bit_enrollments AFTER INSERT OR UPDATE OR DELETE ON enrollments
  FOR EACH ROW EXECUTE FUNCTION fn_bitacora();

DROP TRIGGER IF EXISTS trg_bit_credentials ON credentials;
CREATE TRIGGER trg_bit_credentials AFTER INSERT OR UPDATE OR DELETE ON credentials
  FOR EACH ROW EXECUTE FUNCTION fn_bitacora();

DROP TRIGGER IF EXISTS trg_bit_assessment_attempts ON assessment_attempts;
CREATE TRIGGER trg_bit_assessment_attempts AFTER INSERT OR UPDATE OR DELETE ON assessment_attempts
  FOR EACH ROW EXECUTE FUNCTION fn_bitacora();

DROP TRIGGER IF EXISTS trg_bit_status_lists ON status_lists;
CREATE TRIGGER trg_bit_status_lists AFTER INSERT OR UPDATE OR DELETE ON status_lists
  FOR EACH ROW EXECUTE FUNCTION fn_bitacora();

-- ---------------------------------------------------------------------------
-- 6. Cifrado y opción correcta (2)
-- ---------------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_cifra_email ON learners;
CREATE TRIGGER trg_cifra_email BEFORE INSERT OR UPDATE OF email ON learners
  FOR EACH ROW EXECUTE FUNCTION fn_cifra_email();

DROP TRIGGER IF EXISTS trg_una_correcta ON question_options;
CREATE CONSTRAINT TRIGGER trg_una_correcta
  AFTER INSERT OR UPDATE OR DELETE ON question_options
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION fn_una_correcta();

-- ---------------------------------------------------------------------------
-- 7. RLS en 23 tablas (tenants + 22 con tenant_id)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    t text;
    v_tablas text[] := ARRAY[
        'tenants', 'admin_users', 'learners', 'issuer_profiles', 'signing_keys',
        'media_assets', 'transcode_jobs', 'media_renditions', 'courses',
        'assessments', 'questions', 'question_options', 'assignable_units',
        'cmi5_packages', 'badge_definitions', 'enrollments', 'cmi5_sessions',
        'assessment_attempts', 'attempt_items', 'attempt_item_options',
        'status_lists', 'credentials', 'audit_log'
    ];
BEGIN
    FOREACH t IN ARRAY v_tablas LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('DROP POLICY IF EXISTS pol_tenant_aislamiento ON public.%I', t);
        IF t = 'tenants' THEN
            EXECUTE format($p$
                CREATE POLICY pol_tenant_aislamiento ON public.%I
                USING (id = nullif(current_setting('app.tenant_id', true), '')::uuid)
                WITH CHECK (id = nullif(current_setting('app.tenant_id', true), '')::uuid)
            $p$, t);
        ELSE
            EXECUTE format($p$
                CREATE POLICY pol_tenant_aislamiento ON public.%I
                USING (tenant_id = nullif(current_setting('app.tenant_id', true), '')::uuid)
                WITH CHECK (tenant_id = nullif(current_setting('app.tenant_id', true), '')::uuid)
            $p$, t);
        END IF;
    END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 8. Roles y usuarios
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rol_admin') THEN
        CREATE ROLE rol_admin NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rol_operador') THEN
        CREATE ROLE rol_operador NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rol_app') THEN
        CREATE ROLE rol_app NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rol_consulta') THEN
        CREATE ROLE rol_consulta NOLOGIN;
    END IF;

    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'usr_admin') THEN
        EXECUTE format('CREATE ROLE usr_admin LOGIN PASSWORD %L', '__USR_ADMIN_PASSWORD__');
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'usr_operador') THEN
        EXECUTE format('CREATE ROLE usr_operador LOGIN PASSWORD %L', '__USR_OPERADOR_PASSWORD__');
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'usr_app') THEN
        EXECUTE format('CREATE ROLE usr_app LOGIN PASSWORD %L', '__USR_APP_PASSWORD__');
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'usr_consulta') THEN
        EXECUTE format('CREATE ROLE usr_consulta LOGIN PASSWORD %L', '__USR_CONSULTA_PASSWORD__');
    END IF;
END $$;

GRANT rol_admin    TO usr_admin;
GRANT rol_operador TO usr_operador;
GRANT rol_app      TO usr_app;
GRANT rol_consulta TO usr_consulta;

GRANT USAGE ON SCHEMA public TO rol_admin, rol_operador, rol_app, rol_consulta;

-- ---------------------------------------------------------------------------
-- 9. Matriz de privilegios (mínimo privilegio)
-- ---------------------------------------------------------------------------
REVOKE ALL ON ALL TABLES IN SCHEMA public
    FROM rol_admin, rol_operador, rol_app, rol_consulta;

-- tenants
GRANT SELECT ON tenants TO rol_admin, rol_app;

-- admin_users
GRANT SELECT, INSERT, UPDATE ON admin_users TO rol_admin, rol_app;

-- learners
GRANT SELECT, INSERT, UPDATE ON learners TO rol_admin, rol_operador;
GRANT SELECT ON learners TO rol_app;

-- issuer_profiles / signing_keys
GRANT SELECT, INSERT, UPDATE ON issuer_profiles TO rol_admin;
GRANT SELECT ON issuer_profiles TO rol_app;
GRANT SELECT, INSERT, UPDATE ON signing_keys TO rol_admin;
GRANT SELECT ON signing_keys TO rol_app;

-- media_assets
GRANT SELECT, INSERT, UPDATE ON media_assets TO rol_admin;
GRANT SELECT, INSERT ON media_assets TO rol_operador;
GRANT SELECT, INSERT, UPDATE ON media_assets TO rol_app;

-- transcode_jobs / media_renditions
GRANT SELECT ON transcode_jobs, media_renditions TO rol_admin;
GRANT SELECT, INSERT, UPDATE ON transcode_jobs TO rol_app;
GRANT SELECT, INSERT ON media_renditions TO rol_app;

-- courses / assessments / questions / question_options / assignable_units
GRANT SELECT, INSERT, UPDATE, DELETE ON courses, assessments, questions,
    question_options, assignable_units TO rol_admin;
GRANT SELECT, INSERT, UPDATE ON courses, assessments, questions,
    question_options, assignable_units TO rol_operador;
GRANT SELECT ON courses, assessments, questions, question_options,
    assignable_units TO rol_app;
GRANT SELECT ON courses, assessments TO rol_consulta;

-- cmi5_packages / badge_definitions
GRANT SELECT, INSERT, UPDATE, DELETE ON cmi5_packages, badge_definitions TO rol_admin;
GRANT SELECT ON cmi5_packages TO rol_operador;
GRANT SELECT, INSERT, UPDATE ON badge_definitions TO rol_operador;
GRANT SELECT, INSERT ON cmi5_packages TO rol_app;
GRANT SELECT ON badge_definitions TO rol_app, rol_consulta;

-- enrollments / cmi5_sessions / assessment_attempts
GRANT SELECT, INSERT, UPDATE ON enrollments TO rol_admin;
GRANT SELECT, INSERT ON enrollments TO rol_operador;
GRANT SELECT, INSERT, UPDATE ON enrollments TO rol_app;
GRANT SELECT ON enrollments TO rol_consulta;
GRANT SELECT ON cmi5_sessions, assessment_attempts TO rol_admin, rol_operador;
GRANT SELECT, INSERT, UPDATE ON cmi5_sessions, assessment_attempts TO rol_app;
GRANT SELECT ON assessment_attempts TO rol_consulta;

-- attempt_items / attempt_item_options
GRANT SELECT ON attempt_items, attempt_item_options TO rol_admin;
GRANT SELECT, INSERT ON attempt_items, attempt_item_options TO rol_app;

-- status_lists
GRANT SELECT, INSERT, UPDATE ON status_lists TO rol_admin;
GRANT SELECT ON status_lists TO rol_operador, rol_consulta;
GRANT SELECT, UPDATE ON status_lists TO rol_app;

-- credentials: la app solo cambia status y baked_asset_key
GRANT SELECT, INSERT, UPDATE ON credentials TO rol_admin;
GRANT SELECT ON credentials TO rol_operador, rol_consulta;
GRANT SELECT, INSERT ON credentials TO rol_app;
GRANT UPDATE (status, baked_asset_key) ON credentials TO rol_app;

-- audit_log / bitacora / vista
GRANT SELECT ON audit_log TO rol_admin;
GRANT SELECT, INSERT ON audit_log TO rol_app;
GRANT SELECT ON bitacora_auditoria TO rol_admin;
GRANT SELECT ON vw_learners_publico TO rol_consulta;

-- Funciones
GRANT EXECUTE ON FUNCTION auth_find_admin(text) TO rol_admin, rol_app;
REVOKE ALL ON FUNCTION fn_descifra_email(uuid) FROM PUBLIC, rol_app, rol_operador, rol_consulta;
GRANT EXECUTE ON FUNCTION fn_descifra_email(uuid) TO rol_admin;

COMMIT;
