-- =====================================================================
-- Tessera · Sincronización PostgreSQL -> MongoDB
-- Base: microcredenciales_equipo
--
-- Crea una cola de salida (outbox) y triggers sobre las dos tablas que
-- tienen réplica 1:1 en MongoDB:
--   audit_log     -> audit_details
--   media_assets  -> media_metadata
--
-- xapi_statements y player_telemetry son nativos de MongoDB y no tienen
-- contraparte relacional, por eso no se sincronizan de vuelta.
--
-- Este script es aditivo: no modifica columnas ni datos existentes.
-- =====================================================================

CREATE TABLE IF NOT EXISTS public.sync_outbox (
    id          bigserial   PRIMARY KEY,
    entity      text        NOT NULL CHECK (entity IN ('audit_log', 'media_assets')),
    entity_id   uuid        NOT NULL,
    op          text        NOT NULL CHECK (op IN ('upsert', 'delete')),
    created_at  timestamptz NOT NULL DEFAULT now(),
    synced_at   timestamptz
);

CREATE INDEX IF NOT EXISTS idx_sync_outbox_pending
    ON public.sync_outbox (id) WHERE synced_at IS NULL;

-- ---------------------------------------------------------------------
-- Trigger para audit_log
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_sync_outbox_audit_log()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        INSERT INTO public.sync_outbox (entity, entity_id, op)
        VALUES ('audit_log', OLD.id, 'delete');
        RETURN OLD;
    END IF;

    INSERT INTO public.sync_outbox (entity, entity_id, op)
    VALUES ('audit_log', NEW.id, 'upsert');
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_outbox_audit_log ON public.audit_log;
CREATE TRIGGER trg_sync_outbox_audit_log
    AFTER INSERT OR UPDATE OR DELETE ON public.audit_log
    FOR EACH ROW EXECUTE FUNCTION public.fn_sync_outbox_audit_log();

-- ---------------------------------------------------------------------
-- Trigger para media_assets
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_sync_outbox_media_assets()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        INSERT INTO public.sync_outbox (entity, entity_id, op)
        VALUES ('media_assets', OLD.id, 'delete');
        RETURN OLD;
    END IF;

    INSERT INTO public.sync_outbox (entity, entity_id, op)
    VALUES ('media_assets', NEW.id, 'upsert');
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_outbox_media_assets ON public.media_assets;
CREATE TRIGGER trg_sync_outbox_media_assets
    AFTER INSERT OR UPDATE OR DELETE ON public.media_assets
    FOR EACH ROW EXECUTE FUNCTION public.fn_sync_outbox_media_assets();

-- ---------------------------------------------------------------------
-- Backfill: encolar filas que ya existían antes de instalar los triggers
-- ---------------------------------------------------------------------
INSERT INTO public.sync_outbox (entity, entity_id, op)
SELECT 'audit_log', a.id, 'upsert'
FROM public.audit_log a
WHERE NOT EXISTS (
    SELECT 1 FROM public.sync_outbox s
    WHERE s.entity = 'audit_log' AND s.entity_id = a.id AND s.op = 'upsert'
);

INSERT INTO public.sync_outbox (entity, entity_id, op)
SELECT 'media_assets', m.id, 'upsert'
FROM public.media_assets m
WHERE NOT EXISTS (
    SELECT 1 FROM public.sync_outbox s
    WHERE s.entity = 'media_assets' AND s.entity_id = m.id AND s.op = 'upsert'
);
