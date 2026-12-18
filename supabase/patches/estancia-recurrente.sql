-- Ejecutar en el Editor SQL de Supabase para habilitar estancias recurrentes.
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS estancia_recurrente BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.habitaciones
  ADD COLUMN IF NOT EXISTS fecha_ancla_limpieza DATE;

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
          AND NULLIF(btrim(h.nombre_huesped), '') IS NOT NULL
          AND h.fecha_limpieza_programada IS NOT NULL
          AND lower(btrim(COALESCE(h.plan_limpieza, ''))) IN ('semanal', 'mensual')
          THEN 'ocupada'
        ELSE 'finalizado'
      END,
      fecha_limpieza_programada = CASE
        WHEN h.estancia_recurrente IS TRUE
          AND NULLIF(btrim(h.nombre_huesped), '') IS NOT NULL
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
    RAISE EXCEPTION 'El espacio no esta asignado o no tiene una limpieza activa.';
  END IF;

  INSERT INTO public.trabajos_limpieza (
    id_personal, nombre_personal, id_habitacion, tipo_limpieza
  )
  VALUES (trabajador.id_personal, trabajador.nombre, p_id_habitacion, tipo);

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

REVOKE ALL ON FUNCTION public.siguiente_fecha_limpieza_recurrente(TEXT, DATE, DATE)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.finalizar_habitacion_aseador(TEXT)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finalizar_habitacion_aseador(TEXT)
  TO authenticated;

NOTIFY pgrst, 'reload schema';
