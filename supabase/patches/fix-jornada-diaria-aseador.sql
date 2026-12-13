-- Parche: Jornada diaria del personal de aseo
-- Incluye actualizado_en y asignado_en en habitaciones_aseador() para:
-- 1. Ocultar habitaciones/zonas finalizadas en días anteriores (conservando solo las finalizadas de hoy y el historial completo en trabajos_limpieza).
-- 2. Detectar asignaciones pendientes de días anteriores como "Vencidas".
-- Ejecuta este script en el Editor SQL de Supabase.

DROP FUNCTION IF EXISTS public.habitaciones_aseador();

CREATE OR REPLACE FUNCTION public.habitaciones_aseador()
RETURNS TABLE (
  id_habitacion TEXT,
  estado TEXT,
  nombre_huesped TEXT,
  plan_limpieza TEXT,
  detalles_limpieza TEXT,
  tipo_limpieza_asignada TEXT,
  fecha_limpieza_programada DATE,
  actualizado_en TIMESTAMPTZ,
  asignado_en TIMESTAMPTZ
)
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT
    h.id_habitacion,
    h.estado,
    h.nombre_huesped,
    h.plan_limpieza,
    h.detalles_limpieza,
    h.tipo_limpieza_asignada,
    h.fecha_limpieza_programada,
    h.actualizado_en,
    COALESCE(asig.asignado_en, h.actualizado_en) AS asignado_en
  FROM public.personal p
  JOIN public.habitaciones h ON h.id_personal_asignado = p.id_personal
  LEFT JOIN LATERAL (
    SELECT a.asignado_en
    FROM public.asignaciones_habitacion a
    WHERE a.id_habitacion = h.id_habitacion
      AND a.id_personal = p.id_personal
      AND a.liberado_en IS NULL
    ORDER BY a.asignado_en DESC
    LIMIT 1
  ) asig ON TRUE
  WHERE p.auth_user_id = auth.uid()
    AND p.activo IS TRUE
    AND auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_cleaner'
    AND (
      h.estado <> 'finalizado'
      OR h.actualizado_en >= NOW() - INTERVAL '36 hours'
    )

  UNION ALL

  SELECT
    z.id_zona_comun AS id_habitacion,
    z.estado,
    NULL::TEXT AS nombre_huesped,
    z.plan_limpieza,
    z.detalles_limpieza,
    z.tipo_limpieza_asignada,
    z.fecha_limpieza_programada,
    z.actualizado_en,
    COALESCE(asig.asignado_en, z.actualizado_en) AS asignado_en
  FROM public.personal p
  JOIN public.zonas_comunes z ON z.id_personal_asignado = p.id_personal
  LEFT JOIN LATERAL (
    SELECT a.asignado_en
    FROM public.asignaciones_habitacion a
    WHERE a.id_habitacion = z.id_zona_comun
      AND a.id_personal = p.id_personal
      AND a.liberado_en IS NULL
    ORDER BY a.asignado_en DESC
    LIMIT 1
  ) asig ON TRUE
  WHERE p.auth_user_id = auth.uid()
    AND p.activo IS TRUE
    AND auth.jwt() -> 'app_metadata' ->> 'role' = 'hotel_cleaner'
    AND (
      z.estado <> 'finalizado'
      OR z.actualizado_en >= NOW() - INTERVAL '36 hours'
    )

  ORDER BY id_habitacion;
$$;

REVOKE ALL ON FUNCTION public.habitaciones_aseador() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.habitaciones_aseador() TO authenticated;

NOTIFY pgrst, 'reload schema';
