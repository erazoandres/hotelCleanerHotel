-- Ejecutar en Supabase SQL Editor para configurar remuneraciones en euros.
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS estancia_recurrente BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS fecha_ancla_limpieza DATE;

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

ALTER TABLE public.trabajos_limpieza
  ADD COLUMN IF NOT EXISTS remuneracion_eur NUMERIC(12, 2);

UPDATE public.trabajos_limpieza trabajo
SET remuneracion_eur = COALESCE((
  SELECT tarifa.monto_eur
  FROM public.tarifas_limpieza tarifa
  WHERE tarifa.tipo_limpieza = CASE
    WHEN lower(COALESCE(trabajo.tipo_limpieza, '')) LIKE '%premium%' THEN 'Premium'
    WHEN lower(COALESCE(trabajo.tipo_limpieza, '')) LIKE '%semanal%' THEN 'Semanal'
    WHEN lower(COALESCE(trabajo.tipo_limpieza, '')) LIKE '%mensual%' THEN 'Mensual'
    ELSE NULL
  END
), 20)
WHERE trabajo.remuneracion_eur IS NULL;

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
    p_id_habitacion, estado_final, 'Limpieza finalizada por personal',
    trabajador.nombre, trabajador.id_personal, tipo
  );

  RETURN TRUE;
END;
$$;

DROP FUNCTION IF EXISTS public.historial_habitaciones_aseador();
CREATE FUNCTION public.historial_habitaciones_aseador()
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

ALTER TABLE public.tarifas_limpieza ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Administradores gestionan tarifas"
  ON public.tarifas_limpieza;
CREATE POLICY "Administradores gestionan tarifas"
  ON public.tarifas_limpieza
  FOR ALL TO authenticated
  USING (public.es_administrador_hotel())
  WITH CHECK (public.es_administrador_hotel());
DROP POLICY IF EXISTS "Usuarios autenticados consultan tarifas"
  ON public.tarifas_limpieza;
CREATE POLICY "Usuarios autenticados consultan tarifas"
  ON public.tarifas_limpieza
  FOR SELECT TO authenticated
  USING (TRUE);

REVOKE ALL ON public.tarifas_limpieza FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.tarifas_limpieza TO authenticated;
REVOKE ALL ON FUNCTION public.siguiente_fecha_limpieza_recurrente(TEXT, DATE, DATE)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.finalizar_habitacion_aseador(TEXT)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finalizar_habitacion_aseador(TEXT)
  TO authenticated;
REVOKE ALL ON FUNCTION public.historial_habitaciones_aseador()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.historial_habitaciones_aseador()
  TO authenticated;

NOTIFY pgrst, 'reload schema';
