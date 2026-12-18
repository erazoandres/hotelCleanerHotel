-- Base de datos del control de habitaciones.
-- Compatible con la aplicacion React y Supabase.
-- No borra habitaciones ni registros operativos. El acceso del personal ahora
-- utiliza cuentas de Supabase con correo y contrasena.

-- Algunos proyectos restaurados o personalizados no tienen el esquema public.
CREATE SCHEMA IF NOT EXISTS public;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

-- Personal del hotel.
CREATE TABLE IF NOT EXISTS public.personal (
  id_personal TEXT PRIMARY KEY,
  nombre TEXT NOT NULL,
  contacto TEXT NOT NULL,
  correo TEXT,
  auth_user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  activo BOOLEAN NOT NULL DEFAULT TRUE,
  creado_en TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.personal
  ADD COLUMN IF NOT EXISTS correo TEXT;
ALTER TABLE public.personal
  ADD COLUMN IF NOT EXISTS auth_user_id UUID;
ALTER TABLE public.personal
  ADD COLUMN IF NOT EXISTS activo BOOLEAN NOT NULL DEFAULT TRUE;
ALTER TABLE public.personal
  ADD COLUMN IF NOT EXISTS creado_en TIMESTAMPTZ NOT NULL DEFAULT NOW();

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.personal'::regclass
      AND conname = 'personal_auth_user_id_fkey'
  ) THEN
    ALTER TABLE public.personal
      ADD CONSTRAINT personal_auth_user_id_fkey
      FOREIGN KEY (auth_user_id) REFERENCES auth.users(id) ON DELETE SET NULL;
  END IF;
END;
$$;

CREATE UNIQUE INDEX IF NOT EXISTS personal_correo_unico
  ON public.personal (lower(correo))
  WHERE correo IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS personal_auth_user_id_unico
  ON public.personal (auth_user_id)
  WHERE auth_user_id IS NOT NULL;

-- Elimina cualquier clave antigua que haya quedado en texto plano.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'personal'
      AND column_name = 'password'
  ) THEN
    ALTER TABLE public.personal DROP COLUMN password;
  END IF;
END;
$$;

-- Habitaciones, estado actual, huesped y personal asignado.
CREATE TABLE IF NOT EXISTS public.habitaciones (
  id_habitacion TEXT PRIMARY KEY,
  estado TEXT NOT NULL CHECK (
    estado IN ('libre', 'ocupada', 'pendiente', 'limpieza', 'finalizado')
  ),
  nombre_huesped TEXT,
  plan_limpieza TEXT,
  fecha_limpieza_programada DATE,
  estancia_recurrente BOOLEAN NOT NULL DEFAULT FALSE,
  fecha_ancla_limpieza DATE,
  detalles_limpieza TEXT,
  id_personal_asignado TEXT REFERENCES public.personal(id_personal) ON DELETE SET NULL,
  piso TEXT,
  tipo_espacio TEXT DEFAULT 'habitacion',
  tipo_habitacion TEXT DEFAULT 'normal',
  numero_doble TEXT,
  tiempo_limpieza INTEGER DEFAULT 30,
  actualizado_en TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS nombre_huesped TEXT;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS plan_limpieza TEXT;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS fecha_limpieza_programada DATE;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS estancia_recurrente BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS fecha_ancla_limpieza DATE;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS detalles_limpieza TEXT;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS id_personal_asignado TEXT
  REFERENCES public.personal(id_personal) ON DELETE SET NULL;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS tipo_limpieza_asignada TEXT;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS piso TEXT;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS tipo_espacio TEXT DEFAULT 'habitacion';
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS tipo_habitacion TEXT DEFAULT 'normal';
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS numero_doble TEXT;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS tiempo_limpieza INTEGER DEFAULT 30;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS actualizado_en TIMESTAMPTZ NOT NULL DEFAULT NOW();

ALTER TABLE public.habitaciones
  DROP CONSTRAINT IF EXISTS habitaciones_estado_check;
ALTER TABLE public.habitaciones
  ADD CONSTRAINT habitaciones_estado_check
  CHECK (estado IN ('libre', 'ocupada', 'pendiente', 'limpieza', 'finalizado'));

-- Zonas comunes / areas compartidas del hotel (tabla independiente).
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
  tiempo_limpieza INTEGER DEFAULT 30,
  actualizado_en TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Historial de asignacion de habitaciones y zonas comunes a personal.
CREATE TABLE IF NOT EXISTS public.asignaciones_habitacion (
  id_asignacion BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  id_habitacion TEXT NOT NULL,
  id_personal TEXT NOT NULL REFERENCES public.personal(id_personal),
  tipo_limpieza TEXT,
  asignado_en TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  liberado_en TIMESTAMPTZ,
  CHECK (liberado_en IS NULL OR liberado_en >= asignado_en)
);

CREATE UNIQUE INDEX IF NOT EXISTS asignaciones_una_activa_por_habitacion
  ON public.asignaciones_habitacion (id_habitacion)
  WHERE liberado_en IS NULL;
CREATE INDEX IF NOT EXISTS asignaciones_historial_personal
  ON public.asignaciones_habitacion (id_personal, asignado_en DESC);

-- Historial de cambios y movimientos (Cámara de seguridad independiente).
CREATE TABLE IF NOT EXISTS public.eventos (
  id_evento BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  id_habitacion TEXT NOT NULL,
  estado TEXT NOT NULL CHECK (
    estado IN ('libre', 'ocupada', 'pendiente', 'limpieza', 'finalizado')
  ),
  accion TEXT NOT NULL,
  nombre_huesped TEXT,
  responsable TEXT,
  id_personal TEXT REFERENCES public.personal(id_personal) ON DELETE SET NULL,
  tipo_limpieza TEXT,
  creado_en TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Asegurar que eventos no dependa de FK restrictiva para preservar auditoría de espacios eliminados
ALTER TABLE public.eventos
  DROP CONSTRAINT IF EXISTS eventos_id_habitacion_fkey;

ALTER TABLE public.eventos
  ADD COLUMN IF NOT EXISTS nombre_huesped TEXT;
ALTER TABLE public.eventos
  ALTER COLUMN responsable DROP NOT NULL;
ALTER TABLE public.eventos
  DROP CONSTRAINT IF EXISTS eventos_estado_check;
ALTER TABLE public.eventos
  ADD CONSTRAINT eventos_estado_check
  CHECK (estado IN ('libre', 'ocupada', 'pendiente', 'limpieza', 'finalizado'));
CREATE INDEX IF NOT EXISTS eventos_habitacion_fecha
  ON public.eventos (id_habitacion, creado_en DESC);

-- Trabajos terminados por personal de aseo.
CREATE TABLE IF NOT EXISTS public.trabajos_limpieza (
  id_trabajo BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  id_personal TEXT NOT NULL REFERENCES public.personal(id_personal),
  nombre_personal TEXT NOT NULL,
  id_habitacion TEXT NOT NULL,
  tipo_limpieza TEXT,
  remuneracion_eur NUMERIC(12, 2),
  creado_en TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.trabajos_limpieza
  ADD COLUMN IF NOT EXISTS remuneracion_eur NUMERIC(12, 2);

CREATE INDEX IF NOT EXISTS trabajos_limpieza_fecha
  ON public.trabajos_limpieza (creado_en DESC);
CREATE INDEX IF NOT EXISTS trabajos_limpieza_personal_fecha
  ON public.trabajos_limpieza (id_personal, creado_en DESC);

-- Remuneracion por plan de limpieza expresada en euros.
CREATE TABLE IF NOT EXISTS public.tarifas_limpieza (
  tipo_limpieza TEXT PRIMARY KEY CHECK (
    tipo_limpieza IN ('Premium', 'Semanal', 'Mensual')
  ),
  monto_eur NUMERIC(12, 2) NOT NULL CHECK (monto_eur >= 0),
  actualizado_en TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

INSERT INTO public.tarifas_limpieza (tipo_limpieza, monto_eur)
VALUES ('Premium', 20), ('Semanal', 20), ('Mensual', 20)
ON CONFLICT (tipo_limpieza) DO NOTHING;

UPDATE public.trabajos_limpieza t
SET remuneracion_eur = COALESCE((
  SELECT r.monto_eur
  FROM public.tarifas_limpieza r
  WHERE r.tipo_limpieza = CASE
    WHEN lower(COALESCE(t.tipo_limpieza, '')) LIKE '%premium%' THEN 'Premium'
    WHEN lower(COALESCE(t.tipo_limpieza, '')) LIKE '%semanal%' THEN 'Semanal'
    WHEN lower(COALESCE(t.tipo_limpieza, '')) LIKE '%mensual%' THEN 'Mensual'
    ELSE NULL
  END
), 20)
WHERE t.remuneracion_eur IS NULL;

-- Novedades del personal.
CREATE TABLE IF NOT EXISTS public.novedades (
  id_novedad TEXT PRIMARY KEY,
  id_personal TEXT NOT NULL REFERENCES public.personal(id_personal),
  nombre_personal TEXT NOT NULL,
  fecha DATE NOT NULL,
  tipo TEXT NOT NULL,
  etiqueta TEXT NOT NULL,
  notas TEXT,
  minutos_extra INTEGER CHECK (minutos_extra >= 0),
  creado_en TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS novedades_personal_fecha
  ON public.novedades (id_personal, fecha DESC);

-- Comprueba el rol guardado por el administrador en app_metadata de Supabase.
CREATE OR REPLACE FUNCTION public.es_administrador_hotel()
RETURNS BOOLEAN
LANGUAGE SQL
STABLE
AS $$
  SELECT COALESCE(
    auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_admin',
    FALSE
  );
$$;

-- Retira el inicio de sesion anterior basado en telefono y claves locales.
DROP FUNCTION IF EXISTS public.autenticar_aseador(TEXT, TEXT);
DROP FUNCTION IF EXISTS public.habitaciones_aseador(TEXT, TEXT);
DROP FUNCTION IF EXISTS public.finalizar_habitacion_aseador(TEXT, TEXT, TEXT);
DROP FUNCTION IF EXISTS public.crear_aseador(TEXT, TEXT, TEXT, TEXT);
DROP FUNCTION IF EXISTS public.regenerar_clave_aseador(TEXT);
DROP FUNCTION IF EXISTS public.buscar_aseador(TEXT, TEXT);
DROP TABLE IF EXISTS public.personal_credenciales;

-- Devuelve el perfil asociado al usuario Supabase autenticado.
CREATE OR REPLACE FUNCTION public.perfil_aseador()
RETURNS TABLE (id_personal TEXT, nombre TEXT)
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT p.id_personal, p.nombre
  FROM public.personal p
  WHERE p.auth_user_id = auth.uid()
    AND p.activo IS TRUE
    AND auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_cleaner';
$$;

-- Devuelve solo las habitaciones y zonas comunes asignadas al trabajador autenticado.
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
         h.detalles_limpieza, NULL::TEXT AS tipo_limpieza_asignada,
         h.fecha_limpieza_programada
  FROM public.personal p
  JOIN public.habitaciones h ON h.id_personal_asignado = p.id_personal
  WHERE p.auth_user_id = auth.uid()
    AND p.activo IS TRUE
    AND auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_cleaner'

  UNION ALL

  SELECT z.id_zona_comun AS id_habitacion, z.estado, NULL::TEXT AS nombre_huesped,
         z.plan_limpieza, z.detalles_limpieza, NULL::TEXT AS tipo_limpieza_asignada,
         z.fecha_limpieza_programada
  FROM public.personal p
  JOIN public.zonas_comunes z ON z.id_personal_asignado = p.id_personal
  WHERE p.auth_user_id = auth.uid()
    AND p.activo IS TRUE
    AND auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_cleaner'

  ORDER BY id_habitacion;
$$;

-- Devuelve solo el historial del trabajador autenticado.
DROP FUNCTION IF EXISTS public.historial_habitaciones_aseador();
CREATE OR REPLACE FUNCTION public.historial_habitaciones_aseador()
RETURNS TABLE (
  id_trabajo BIGINT,
  id_habitacion TEXT,
  tipo_limpieza TEXT,
  remuneracion_eur NUMERIC,
  creado_en TIMESTAMPTZ
)
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT t.id_trabajo, t.id_habitacion, t.tipo_limpieza,
         t.remuneracion_eur, t.creado_en
  FROM public.trabajos_limpieza t
  JOIN public.personal p ON p.id_personal = t.id_personal
  WHERE p.auth_user_id = auth.uid()
    AND p.activo IS TRUE
    AND auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_cleaner'
  ORDER BY t.creado_en DESC, t.id_trabajo DESC;
$$;

-- El trabajador puede iniciar la limpieza de una habitacion o zona comun asignada.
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

  -- Serializa los iniciados de cada trabajador para impedir carreras.
  PERFORM pg_advisory_xact_lock(hashtextextended(trabajador.id_personal, 0));

  -- El personal solo puede tener una habitacion o zona comun en limpieza.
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
    IF espacio.id_espacio IS NULL THEN
      SELECT h.id_habitacion AS id_espacio, h.estado, h.plan_limpieza AS tipo_limpieza_asignada, h.id_personal_asignado
      INTO espacio
      FROM public.habitaciones h
      WHERE h.id_habitacion = p_id_habitacion;

      IF espacio.id_espacio IS NULL THEN
        SELECT z.id_zona_comun AS id_espacio, z.estado, z.plan_limpieza AS tipo_limpieza_asignada, z.id_personal_asignado
        INTO espacio
        FROM public.zonas_comunes z
        WHERE z.id_zona_comun = p_id_habitacion;
        es_zona_comun := TRUE;
      END IF;
    END IF;

    IF espacio.estado = 'limpieza' THEN
      RETURN TRUE;
    END IF;

    RAISE EXCEPTION 'Debe finalizar la limpieza activa antes de iniciar otra.';
  END IF;

  SELECT h.id_habitacion AS id_espacio, h.estado, h.plan_limpieza AS tipo_limpieza_asignada, h.id_personal_asignado
  INTO espacio
  FROM public.habitaciones h
  WHERE h.id_habitacion = p_id_habitacion;

  IF espacio.id_espacio IS NULL THEN
    SELECT z.id_zona_comun AS id_espacio, z.estado, z.plan_limpieza AS tipo_limpieza_asignada, z.id_personal_asignado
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

  IF espacio.estado = 'finalizado' THEN
    RAISE EXCEPTION 'Este espacio ya se encuentra finalizado.';
  END IF;

  IF es_zona_comun THEN
    UPDATE public.zonas_comunes z
    SET estado = 'limpieza',
        actualizado_en = NOW()
    WHERE z.id_zona_comun = p_id_habitacion
      AND z.id_personal_asignado = trabajador.id_personal
    RETURNING z.plan_limpieza INTO tipo;
  ELSE
    UPDATE public.habitaciones h
    SET estado = 'limpieza',
        actualizado_en = NOW()
    WHERE h.id_habitacion = p_id_habitacion
      AND h.id_personal_asignado = trabajador.id_personal
    RETURNING h.plan_limpieza INTO tipo;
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

CREATE OR REPLACE FUNCTION public.siguiente_fecha_limpieza_recurrente(
  p_plan TEXT,
  p_fecha_programada DATE,
  p_fecha_ancla DATE
)
RETURNS DATE
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, public
AS $$
DECLARE
  fecha_ancla DATE;
  inicio_mes DATE;
  fecha_candidata DATE;
  ultimo_dia DATE;
  ordinal_semana INTEGER;
  dia_semana INTEGER;
BEGIN
  IF p_fecha_programada IS NULL THEN
    RETURN NULL;
  END IF;

  IF lower(btrim(COALESCE(p_plan, ''))) = 'semanal' THEN
    RETURN p_fecha_programada + 7;
  END IF;

  IF lower(btrim(COALESCE(p_plan, ''))) <> 'mensual' THEN
    RETURN NULL;
  END IF;

  fecha_ancla := COALESCE(p_fecha_ancla, p_fecha_programada);
  inicio_mes := (date_trunc('month', p_fecha_programada) + INTERVAL '1 month')::date;
  ordinal_semana := ((EXTRACT(DAY FROM fecha_ancla)::INTEGER - 1) / 7) + 1;
  dia_semana := EXTRACT(ISODOW FROM fecha_ancla)::INTEGER;
  fecha_candidata :=
    inicio_mes
    + ((dia_semana - EXTRACT(ISODOW FROM inicio_mes)::INTEGER + 7) % 7)
    + ((ordinal_semana - 1) * 7);
  ultimo_dia := (inicio_mes + INTERVAL '1 month' - INTERVAL '1 day')::date;

  IF fecha_candidata > ultimo_dia THEN
    fecha_candidata := fecha_candidata - 7;
  END IF;

  RETURN fecha_candidata;
END;
$$;

-- El trabajador solo puede finalizar una habitacion o zona comun asignada.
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
  estado_final TEXT := 'finalizado';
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
  SET estado = CASE
        WHEN h.estancia_recurrente IS TRUE
          AND h.fecha_limpieza_programada IS NOT NULL
          AND lower(btrim(COALESCE(h.plan_limpieza, ''))) IN ('semanal', 'mensual')
          THEN 'ocupada'
        ELSE 'finalizado'
      END,
      fecha_limpieza_programada = CASE
        WHEN h.estancia_recurrente IS TRUE
          AND h.fecha_limpieza_programada IS NOT NULL
          AND lower(btrim(COALESCE(h.plan_limpieza, ''))) IN ('semanal', 'mensual')
          THEN public.siguiente_fecha_limpieza_recurrente(
            h.plan_limpieza,
            h.fecha_limpieza_programada,
            h.fecha_ancla_limpieza
          )
        ELSE h.fecha_limpieza_programada
      END,
      actualizado_en = NOW()
  WHERE h.id_habitacion = p_id_habitacion
    AND h.id_personal_asignado = trabajador.id_personal
    AND h.estado = 'limpieza'
  RETURNING h.plan_limpieza, h.estado INTO tipo, estado_final;

  IF NOT FOUND THEN
    UPDATE public.zonas_comunes z
    SET estado = 'finalizado',
        actualizado_en = NOW()
    WHERE z.id_zona_comun = p_id_habitacion
      AND z.id_personal_asignado = trabajador.id_personal
      AND z.estado = 'limpieza'
    RETURNING z.plan_limpieza, z.estado INTO tipo, estado_final;
  END IF;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'El espacio no esta asignado o ya fue finalizado.';
  END IF;

  INSERT INTO public.trabajos_limpieza (
    id_personal, nombre_personal, id_habitacion, tipo_limpieza, remuneracion_eur
  )
  VALUES (
    trabajador.id_personal,
    trabajador.nombre,
    p_id_habitacion,
    tipo,
    COALESCE((
      SELECT tarifa.monto_eur
      FROM public.tarifas_limpieza tarifa
      WHERE tarifa.tipo_limpieza = CASE
        WHEN lower(COALESCE(tipo, '')) LIKE '%premium%' THEN 'Premium'
        WHEN lower(COALESCE(tipo, '')) LIKE '%semanal%' THEN 'Semanal'
        WHEN lower(COALESCE(tipo, '')) LIKE '%mensual%' THEN 'Mensual'
        ELSE NULL
      END
    ), 20)
  );

  INSERT INTO public.eventos (
    id_habitacion, estado, accion, responsable, id_personal, tipo_limpieza
  )
  VALUES (
    p_id_habitacion, estado_final, 'Limpieza finalizada',
    trabajador.nombre, trabajador.id_personal, tipo
  );

  RETURN TRUE;
END;
$$;

-- Guarda cada asignacion y su liberacion en el historial.
CREATE OR REPLACE FUNCTION public.registrar_cambio_asignacion_habitacion()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.id_personal_asignado IS NOT DISTINCT FROM OLD.id_personal_asignado THEN
      RETURN NEW;
    END IF;

    UPDATE public.asignaciones_habitacion
    SET liberado_en = NOW()
    WHERE id_habitacion = NEW.id_habitacion
      AND liberado_en IS NULL;
  END IF;

  IF NEW.id_personal_asignado IS NOT NULL THEN
    INSERT INTO public.asignaciones_habitacion (
      id_habitacion, id_personal, tipo_limpieza
    )
    VALUES (
      NEW.id_habitacion, NEW.id_personal_asignado,
      NEW.plan_limpieza
    );
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS habitaciones_registrar_cambio_asignacion
  ON public.habitaciones;
CREATE TRIGGER habitaciones_registrar_cambio_asignacion
AFTER INSERT OR UPDATE OF id_personal_asignado
ON public.habitaciones
FOR EACH ROW
EXECUTE FUNCTION public.registrar_cambio_asignacion_habitacion();

CREATE OR REPLACE FUNCTION public.registrar_cambio_asignacion_zona_comun()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.id_personal_asignado IS NOT DISTINCT FROM OLD.id_personal_asignado THEN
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
      NEW.plan_limpieza
    );
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS zonas_comunes_registrar_cambio_asignacion
  ON public.zonas_comunes;
CREATE TRIGGER zonas_comunes_registrar_cambio_asignacion
AFTER INSERT OR UPDATE OF id_personal_asignado
ON public.zonas_comunes
FOR EACH ROW
EXECUTE FUNCTION public.registrar_cambio_asignacion_zona_comun();

-- Seguridad: el administrador solo accede con app_metadata.role = hotel_admin.
ALTER TABLE public.personal ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.habitaciones ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.zonas_comunes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.asignaciones_habitacion ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.eventos ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.trabajos_limpieza ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.novedades ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tarifas_limpieza ENABLE ROW LEVEL SECURITY;

DO $$
DECLARE
  tabla TEXT;
  politica TEXT;
BEGIN
  FOREACH tabla IN ARRAY ARRAY[
    'personal', 'habitaciones', 'zonas_comunes', 'asignaciones_habitacion',
    'eventos', 'trabajos_limpieza', 'novedades', 'tarifas_limpieza'
  ]
  LOOP
    FOR politica IN
      SELECT policyname
      FROM pg_policies
      WHERE schemaname = 'public' AND tablename = tabla
    LOOP
      EXECUTE format('DROP POLICY %I ON public.%I', politica, tabla);
    END LOOP;

    EXECUTE format(
      'CREATE POLICY "Administradores gestionan datos" ON public.%I
       FOR ALL TO authenticated
       USING (public.es_administrador_hotel())
       WITH CHECK (public.es_administrador_hotel())',
      tabla
    );
  END LOOP;
END;
$$;

DROP POLICY IF EXISTS "Usuarios autenticados consultan tarifas"
  ON public.tarifas_limpieza;
CREATE POLICY "Usuarios autenticados consultan tarifas"
  ON public.tarifas_limpieza
  FOR SELECT TO authenticated
  USING (TRUE);

REVOKE ALL ON public.personal, public.habitaciones, public.zonas_comunes,
  public.asignaciones_habitacion, public.eventos,
  public.trabajos_limpieza, public.novedades, public.tarifas_limpieza
  FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.personal, public.habitaciones,
  public.zonas_comunes, public.asignaciones_habitacion,
  public.eventos, public.trabajos_limpieza, public.novedades,
  public.tarifas_limpieza TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.personal TO service_role;
GRANT USAGE, SELECT ON SEQUENCE
  public.asignaciones_habitacion_id_asignacion_seq,
  public.eventos_id_evento_seq,
  public.trabajos_limpieza_id_trabajo_seq
  TO authenticated;

REVOKE ALL ON FUNCTION public.es_administrador_hotel() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.es_administrador_hotel() TO authenticated;

REVOKE ALL ON FUNCTION public.perfil_aseador() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.habitaciones_aseador() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.historial_habitaciones_aseador() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.iniciar_limpieza_aseador(TEXT)
  FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.finalizar_habitacion_aseador(TEXT)
  FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.siguiente_fecha_limpieza_recurrente(TEXT, DATE, DATE)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.perfil_aseador() TO authenticated;
GRANT EXECUTE ON FUNCTION public.habitaciones_aseador() TO authenticated;
GRANT EXECUTE ON FUNCTION public.historial_habitaciones_aseador() TO authenticated;
GRANT EXECUTE ON FUNCTION public.iniciar_limpieza_aseador(TEXT)
  TO authenticated;
GRANT EXECUTE ON FUNCTION public.finalizar_habitacion_aseador(TEXT)
  TO authenticated;

-- Permite que la app reciba cambios en tiempo real cuando existe la publicacion.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    BEGIN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.personal;
    EXCEPTION WHEN duplicate_object THEN NULL;
    END;
    BEGIN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.habitaciones;
    EXCEPTION WHEN duplicate_object THEN NULL;
    END;
    BEGIN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.zonas_comunes;
    EXCEPTION WHEN duplicate_object THEN NULL;
    END;
    BEGIN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.asignaciones_habitacion;
    EXCEPTION WHEN duplicate_object THEN NULL;
    END;
    BEGIN
          EXCEPTION WHEN duplicate_object THEN NULL;
    END;
    BEGIN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.eventos;
    EXCEPTION WHEN duplicate_object THEN NULL;
    END;
    BEGIN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.trabajos_limpieza;
    EXCEPTION WHEN duplicate_object THEN NULL;
    END;
    BEGIN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.novedades;
    EXCEPTION WHEN duplicate_object THEN NULL;
    END;
  END IF;
END;
$$;
