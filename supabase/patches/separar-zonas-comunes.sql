-- Migración: separar zonas comunes en su propia tabla public.zonas_comunes
-- Ejecutar en el Editor SQL de Supabase.

-- 1. Crear tabla independiente para zonas comunes
CREATE TABLE IF NOT EXISTS public.zonas_comunes (
  id_zona_comun TEXT PRIMARY KEY,
  estado TEXT NOT NULL DEFAULT 'pendiente' CHECK (
    estado IN ('pendiente', 'limpieza', 'finalizado')
  ),
  piso TEXT,
  plan_limpieza TEXT,
  fecha_limpieza_programada DATE,
  detalles_limpieza TEXT,
  id_personal_asignado TEXT REFERENCES public.personal(id_personal) ON DELETE SET NULL,
  tipo_limpieza_asignada TEXT,
  tiempo_limpieza INTEGER DEFAULT 30,
  actualizado_en TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 2. Desvincular claves foráneas estrictas hacia habitaciones en asignaciones_habitacion y trabajos_limpieza
--    para que tanto habitaciones como zonas comunes compartan historial y reportes de personal.
ALTER TABLE public.asignaciones_habitacion
  DROP CONSTRAINT IF EXISTS asignaciones_habitacion_id_habitacion_fkey;

ALTER TABLE public.trabajos_limpieza
  DROP CONSTRAINT IF EXISTS trabajos_limpieza_id_habitacion_fkey;

DO $$
DECLARE
  fk_record RECORD;
BEGIN
  FOR fk_record IN
    SELECT tc.table_name, tc.constraint_name
    FROM information_schema.table_constraints tc
    JOIN information_schema.constraint_column_usage ccu
      ON ccu.constraint_name = tc.constraint_name
     AND ccu.table_schema = tc.table_schema
    WHERE tc.constraint_type = 'FOREIGN KEY'
      AND tc.table_schema = 'public'
      AND ccu.table_name = 'habitaciones'
      AND tc.table_name IN ('asignaciones_habitacion', 'trabajos_limpieza', 'eventos')
  LOOP
    EXECUTE format(
      'ALTER TABLE public.%I DROP CONSTRAINT IF EXISTS %I',
      fk_record.table_name,
      fk_record.constraint_name
    );
  END LOOP;
END;
$$;

-- 3. Migrar zonas comunes existentes desde public.habitaciones hacia public.zonas_comunes
DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'habitaciones'
      AND column_name = 'tipo_espacio'
  ) THEN
    INSERT INTO public.zonas_comunes (
      id_zona_comun,
      estado,
      piso,
      plan_limpieza,
      fecha_limpieza_programada,
      detalles_limpieza,
      id_personal_asignado,
      tipo_limpieza_asignada,
      tiempo_limpieza,
      actualizado_en
    )
    SELECT
      h.id_habitacion,
      CASE
        WHEN h.estado IN ('pendiente', 'limpieza', 'finalizado') THEN h.estado
        ELSE 'pendiente'
      END,
      h.piso,
      h.plan_limpieza,
      h.fecha_limpieza_programada,
      h.detalles_limpieza,
      h.id_personal_asignado,
      h.tipo_limpieza_asignada,
      COALESCE(h.tiempo_limpieza, 30),
      h.actualizado_en
    FROM public.habitaciones h
    WHERE h.tipo_espacio = 'zona_comun'
    ON CONFLICT (id_zona_comun) DO UPDATE
    SET estado = EXCLUDED.estado,
        piso = EXCLUDED.piso,
        plan_limpieza = EXCLUDED.plan_limpieza,
        fecha_limpieza_programada = EXCLUDED.fecha_limpieza_programada,
        detalles_limpieza = EXCLUDED.detalles_limpieza,
        id_personal_asignado = EXCLUDED.id_personal_asignado,
        tipo_limpieza_asignada = EXCLUDED.tipo_limpieza_asignada,
        tiempo_limpieza = EXCLUDED.tiempo_limpieza,
        actualizado_en = EXCLUDED.actualizado_en;

    DELETE FROM public.habitaciones
    WHERE tipo_espacio = 'zona_comun';
  END IF;
END;
$$;

-- 4. Trigger de historial de asignaciones para zonas_comunes
CREATE OR REPLACE FUNCTION public.registrar_cambio_asignacion_zona_comun()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.id_personal_asignado IS NOT DISTINCT FROM OLD.id_personal_asignado
       AND NEW.tipo_limpieza_asignada IS NOT DISTINCT FROM OLD.tipo_limpieza_asignada THEN
      RETURN NEW;
    END IF;

    UPDATE public.asignaciones_habitacion
    SET liberado_en = NOW()
    WHERE id_habitacion = NEW.id_zona_comun
      AND liberado_en IS NULL;
  END IF;

  IF NEW.id_personal_asignado IS NOT NULL THEN
    INSERT INTO public.asignaciones_habitacion (
      id_habitacion, id_personal, tipo_limpieza
    )
    VALUES (
      NEW.id_zona_comun, NEW.id_personal_asignado,
      NEW.tipo_limpieza_asignada
    );
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS zonas_comunes_registrar_cambio_asignacion
  ON public.zonas_comunes;
CREATE TRIGGER zonas_comunes_registrar_cambio_asignacion
AFTER INSERT OR UPDATE OF id_personal_asignado, tipo_limpieza_asignada
ON public.zonas_comunes
FOR EACH ROW
EXECUTE FUNCTION public.registrar_cambio_asignacion_zona_comun();

-- 5. Seguridad RLS y permisos para zonas_comunes (espejo de public.habitaciones)
ALTER TABLE public.zonas_comunes ENABLE ROW LEVEL SECURITY;

DO $$
DECLARE
  politica TEXT;
  usa_acceso_abierto BOOLEAN := FALSE;
BEGIN
  FOR politica IN
    SELECT policyname
    FROM pg_policies
    WHERE schemaname = 'public' AND tablename = 'zonas_comunes'
  LOOP
    EXECUTE format('DROP POLICY %I ON public.zonas_comunes', politica);
  END LOOP;

  SELECT EXISTS (
    SELECT 1
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'habitaciones'
      AND (qual = 'true' OR policyname = 'Acceso total habitaciones')
  )
  INTO usa_acceso_abierto;

  IF usa_acceso_abierto THEN
    GRANT ALL ON TABLE public.zonas_comunes TO anon, authenticated, service_role;
    CREATE POLICY "Acceso total zonas_comunes" ON public.zonas_comunes
      FOR ALL TO anon, authenticated, service_role
      USING (true)
      WITH CHECK (true);
  ELSE
    REVOKE ALL ON public.zonas_comunes FROM PUBLIC, anon;
    GRANT SELECT, INSERT, UPDATE, DELETE ON public.zonas_comunes TO authenticated;
    CREATE POLICY "Administradores gestionan datos" ON public.zonas_comunes
      FOR ALL TO authenticated
      USING (public.es_administrador_hotel())
      WITH CHECK (public.es_administrador_hotel());
  END IF;
END;
$$;

-- 6. Actualizar funciones RPC del portal de aseo para incluir habitaciones y zonas comunes
DROP FUNCTION IF EXISTS public.habitaciones_aseador();
CREATE OR REPLACE FUNCTION public.habitaciones_aseador()
RETURNS TABLE (
  id_habitacion TEXT,
  estado TEXT,
  nombre_huesped TEXT,
  plan_limpieza TEXT,
  detalles_limpieza TEXT,
  tipo_limpieza_asignada TEXT,
  fecha_limpieza_programada DATE
)
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT h.id_habitacion, h.estado, h.nombre_huesped, h.plan_limpieza,
         h.detalles_limpieza, h.tipo_limpieza_asignada,
         h.fecha_limpieza_programada
  FROM public.personal p
  JOIN public.habitaciones h ON h.id_personal_asignado = p.id_personal
  WHERE p.auth_user_id = auth.uid()
    AND p.activo IS TRUE
    AND auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_cleaner'

  UNION ALL

  SELECT z.id_zona_comun AS id_habitacion, z.estado, NULL::TEXT AS nombre_huesped,
         z.plan_limpieza, z.detalles_limpieza, z.tipo_limpieza_asignada,
         z.fecha_limpieza_programada
  FROM public.personal p
  JOIN public.zonas_comunes z ON z.id_personal_asignado = p.id_personal
  WHERE p.auth_user_id = auth.uid()
    AND p.activo IS TRUE
    AND auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_cleaner'

  ORDER BY id_habitacion;
$$;

CREATE OR REPLACE FUNCTION public.iniciar_limpieza_aseador(
  p_id_habitacion TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  trabajador RECORD;
  espacio RECORD;
  es_zona_comun BOOLEAN := FALSE;
  tipo TEXT;
BEGIN
  SELECT p.id_personal, p.nombre
  INTO trabajador
  FROM public.personal p
  WHERE p.auth_user_id = auth.uid()
    AND p.activo IS TRUE
    AND auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_cleaner';

  IF trabajador.id_personal IS NULL THEN
    RAISE EXCEPTION 'No hay una cuenta de aseo activa asociada a esta sesion.';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(trabajador.id_personal, 0));

  SELECT h.id_habitacion AS id_espacio, h.estado, h.tipo_limpieza_asignada, h.id_personal_asignado
  INTO espacio
  FROM public.habitaciones h
  WHERE h.id_habitacion = p_id_habitacion;

  IF espacio.id_espacio IS NULL THEN
    SELECT z.id_zona_comun AS id_espacio, z.estado, z.tipo_limpieza_asignada, z.id_personal_asignado
    INTO espacio
    FROM public.zonas_comunes z
    WHERE z.id_zona_comun = p_id_habitacion;
    es_zona_comun := TRUE;
  END IF;

  IF espacio.id_espacio IS NULL THEN
    RAISE EXCEPTION 'El espacio no existe.';
  END IF;

  IF espacio.id_personal_asignado IS DISTINCT FROM trabajador.id_personal THEN
    RAISE EXCEPTION 'Este espacio no esta asignado a este trabajador.';
  END IF;

  IF espacio.estado = 'limpieza' THEN
    RETURN TRUE;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.habitaciones h
    WHERE h.id_personal_asignado = trabajador.id_personal
      AND h.estado = 'limpieza'
  ) OR EXISTS (
    SELECT 1
    FROM public.zonas_comunes z
    WHERE z.id_personal_asignado = trabajador.id_personal
      AND z.estado = 'limpieza'
  ) THEN
    RAISE EXCEPTION 'Debe finalizar la limpieza activa antes de iniciar otra.';
  END IF;

  IF espacio.estado = 'finalizado' THEN
    RAISE EXCEPTION 'Este espacio ya se encuentra finalizado.';
  END IF;

  IF es_zona_comun THEN
    UPDATE public.zonas_comunes z
    SET estado = 'limpieza',
        actualizado_en = NOW()
    WHERE z.id_zona_comun = p_id_habitacion
      AND z.id_personal_asignado = trabajador.id_personal
    RETURNING z.tipo_limpieza_asignada INTO tipo;
  ELSE
    UPDATE public.habitaciones h
    SET estado = 'limpieza',
        actualizado_en = NOW()
    WHERE h.id_habitacion = p_id_habitacion
      AND h.id_personal_asignado = trabajador.id_personal
    RETURNING h.tipo_limpieza_asignada INTO tipo;
  END IF;

  INSERT INTO public.eventos (
    id_habitacion, estado, accion, responsable, id_personal, tipo_limpieza
  )
  VALUES (
    p_id_habitacion, 'limpieza', 'Limpieza iniciada por personal',
    trabajador.nombre, trabajador.id_personal, COALESCE(tipo, espacio.tipo_limpieza_asignada)
  );

  RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.finalizar_habitacion_aseador(
  p_id_habitacion TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  trabajador RECORD;
  tipo TEXT;
BEGIN
  SELECT p.id_personal, p.nombre
  INTO trabajador
  FROM public.personal p
  WHERE p.auth_user_id = auth.uid()
    AND p.activo IS TRUE
    AND auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_cleaner';

  IF trabajador.id_personal IS NULL THEN
    RAISE EXCEPTION 'No hay una cuenta de aseo activa asociada a esta sesion.';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(trabajador.id_personal, 0));

  UPDATE public.habitaciones h
  SET estado = 'finalizado',
      actualizado_en = NOW()
  WHERE h.id_habitacion = p_id_habitacion
    AND h.id_personal_asignado = trabajador.id_personal
    AND h.estado <> 'finalizado'
  RETURNING h.tipo_limpieza_asignada INTO tipo;

  IF NOT FOUND THEN
    UPDATE public.zonas_comunes z
    SET estado = 'finalizado',
        actualizado_en = NOW()
    WHERE z.id_zona_comun = p_id_habitacion
      AND z.id_personal_asignado = trabajador.id_personal
      AND z.estado <> 'finalizado'
    RETURNING z.tipo_limpieza_asignada INTO tipo;
  END IF;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'El espacio no esta asignado o ya fue finalizado.';
  END IF;

  INSERT INTO public.trabajos_limpieza (
    id_personal, nombre_personal, id_habitacion, tipo_limpieza
  )
  VALUES (trabajador.id_personal, trabajador.nombre, p_id_habitacion, tipo);

  INSERT INTO public.eventos (
    id_habitacion, estado, accion, responsable, id_personal, tipo_limpieza
  )
  VALUES (
    p_id_habitacion, 'finalizado', 'Limpieza finalizada',
    trabajador.nombre, trabajador.id_personal, tipo
  );

  RETURN TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.habitaciones_aseador() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.iniciar_limpieza_aseador(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.finalizar_habitacion_aseador(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.habitaciones_aseador() TO authenticated;
GRANT EXECUTE ON FUNCTION public.iniciar_limpieza_aseador(TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.finalizar_habitacion_aseador(TEXT) TO authenticated;

-- 7. Agregar public.zonas_comunes a supabase_realtime y recargar PostgREST
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    BEGIN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.zonas_comunes;
    EXCEPTION WHEN duplicate_object THEN NULL;
    END;
  END IF;
END;
$$;

NOTIFY pgrst, 'reload schema';
