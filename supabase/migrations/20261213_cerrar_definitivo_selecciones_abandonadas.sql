-- V110: cierre definitivo de selecciones abandonadas. Nunca cancelar mesas con manos.

-- Cierre definitivo de una selección abandonada, sin borrar filas ni marcadores.
CREATE OR REPLACE FUNCTION public.torneo_v2_admin_cancelar_seleccion(p_partida_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
 v_torneo public.torneos_v2%ROWTYPE;
 v_partida public.torneo_v2_partidas%ROWTYPE;
 v_relleno jsonb;
BEGIN
 IF NOT public.torneo_v2_es_admin() THEN
   RETURN jsonb_build_object('success',false,'error','Solo administración puede cerrar selecciones.');
 END IF;
 IF p_partida_id IS NULL THEN
   RETURN jsonb_build_object('success',false,'error','Falta la selección.');
 END IF;
 SELECT t.* INTO v_torneo
 FROM public.torneos_v2 t
 JOIN public.torneo_v2_partidas p ON p.torneo_id=t.id
 WHERE p.id=p_partida_id
 FOR UPDATE OF t;
 IF NOT FOUND OR v_torneo.estado<>'en_curso'
    OR v_torneo.modalidad<>'rotando_frente'
    OR coalesce(nullif(v_torneo.configuracion->>'rotando_modo',''),'completo')<>'completo'
 THEN
   RETURN jsonb_build_object('success',false,'error','Solo se pueden cerrar selecciones de Rotando Frente en curso.');
 END IF;

 SELECT * INTO v_partida FROM public.torneo_v2_partidas
 WHERE id=p_partida_id FOR UPDATE;
 IF v_partida.estado='cancelada' THEN
   RETURN jsonb_build_object('success',true,'ya_cancelada',true,'message','La selección ya está cerrada.');
 END IF;
 IF v_partida.estado NOT IN ('pendiente','en_curso')
    OR v_partida.mesa_id IS NOT NULL
    OR coalesce(v_partida.puntos_a,0)<>0
    OR coalesce(v_partida.puntos_b,0)<>0
    OR coalesce(v_partida.es_desempate,false)
 THEN
   RETURN jsonb_build_object('success',false,'error',
     'No se puede cerrar esta selección: tiene mesa abierta, marcador o ya se jugó. No se alteraron resultados.');
 END IF;
 IF NOT (
   v_partida.pausa_administrativa
   OR EXISTS (
      SELECT 1 FROM public.torneo_v2_partida_jugadores pj
      JOIN public.torneo_v2_participantes tp
        ON tp.torneo_id=v_torneo.id AND tp.jugador_id=pj.jugador_id
      WHERE pj.partida_id=p_partida_id AND tp.pausado=true
   )
 ) THEN
   RETURN jsonb_build_object('success',false,'error',
     'La selección no contiene jugadores pausados. Se conservó por seguridad.');
 END IF;

 UPDATE public.torneo_v2_partidas SET
   estado='cancelada',
   cola_activa=false,
   pausa_administrativa=false,
   pausa_reanudacion_solicitada=false
 WHERE id=p_partida_id;

 SELECT public.torneo_v5_rotando_rellenar_mesas(v_torneo.id) INTO v_relleno;
 IF v_relleno->>'success'='false' THEN
   RAISE EXCEPTION 'No se pudo completar la nueva rotación: %',
      coalesce(v_relleno->>'error','error desconocido');
 END IF;
 RETURN jsonb_build_object('success',true,'cancelada',true,
   'message','Selección cerrada definitivamente sin jugar. Sus jugadores disponibles quedan libres para nuevas mesas.');
END;
$function$;

REVOKE ALL ON FUNCTION public.torneo_v2_admin_cancelar_seleccion(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.torneo_v2_admin_cancelar_seleccion(uuid) TO authenticated;

-- Compatibilidad con la versión anterior de la PWA, cuyo botón decía
-- "Pausar selección": ahora cierra efectivamente la selección abandonada.
CREATE OR REPLACE FUNCTION public.torneo_v2_admin_pausar_seleccion(
 p_partida_id uuid, p_jugador_ausente_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
 v_torneo_id uuid;
 v_partida public.torneo_v2_partidas%ROWTYPE;
 v_respuesta jsonb;
BEGIN
 IF NOT public.torneo_v2_es_admin() THEN
   RETURN jsonb_build_object('success',false,'error','Solo administración puede cerrar selecciones.');
 END IF;
 SELECT * INTO v_partida
 FROM public.torneo_v2_partidas WHERE id=p_partida_id;
 IF NOT FOUND OR v_partida.mesa_id IS NOT NULL
    OR v_partida.estado NOT IN ('pendiente','en_curso')
    OR coalesce(v_partida.puntos_a,0)<>0 OR coalesce(v_partida.puntos_b,0)<>0
 THEN
   RETURN jsonb_build_object('success',false,'error','La selección no está disponible para cierre sin jugar.');
 END IF;
 IF NOT EXISTS(
   SELECT 1 FROM public.torneo_v2_partida_jugadores
   WHERE partida_id=p_partida_id AND jugador_id=p_jugador_ausente_id
 ) THEN
   RETURN jsonb_build_object('success',false,'error','El jugador indicado no pertenece a la selección.');
 END IF;

 SELECT public.torneo_v2_admin_pausar_jugador(
    v_partida.torneo_id,p_jugador_ausente_id,true)
 INTO v_respuesta;
 IF v_respuesta->>'success'<>'true' THEN
   RETURN v_respuesta;
 END IF;
 IF EXISTS(SELECT 1 FROM public.torneo_v2_partidas
           WHERE id=p_partida_id AND estado<>'cancelada') THEN
    RETURN jsonb_build_object('success',false,'error',
      'No se pudo cerrar la selección. No se realizaron cambios.');
 END IF;
 RETURN jsonb_build_object('success',true,'cancelada',true,
   'message','Selección cancelada definitivamente. El jugador ausente no entra en próximos cruces.');
END;
$function$;

REVOKE ALL ON FUNCTION public.torneo_v2_admin_pausar_seleccion(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.torneo_v2_admin_pausar_seleccion(uuid,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.torneo_v2_admin_pausar_jugador(p_torneo_id uuid, p_jugador_id uuid, p_pausar boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_torneo record;
    v_participante record;
    v_ya_asignado boolean;
    v_relleno jsonb;
    v_canceladas integer := 0;
BEGIN
    IF NOT public.torneo_v2_es_admin() THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error','Solo un administrador puede pausar o reactivar jugadores.');
    END IF;
    IF p_torneo_id IS NULL OR p_jugador_id IS NULL OR p_pausar IS NULL THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error','Selecciona un jugador y una acción válida.');
    END IF;

    -- Misma fila bloqueada por el generador de mesas y la inscripción tardía.
    SELECT * INTO v_torneo
    FROM public.torneos_v2 WHERE id=p_torneo_id FOR UPDATE;
    IF NOT FOUND OR v_torneo.estado <> 'en_curso'
        OR v_torneo.modalidad <> 'rotando_frente' THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error','La pausa solo está disponible en Rotando Frentes en curso.');
    END IF;
    IF coalesce(nullif(v_torneo.configuracion->>'rotando_modo',''),'completo')<>'completo' THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error','La pausa está habilitada para Rotación Completa; los torneos limitados tienen objetivos fijos.');
    END IF;

    SELECT * INTO v_participante
    FROM public.torneo_v2_participantes
    WHERE torneo_id=p_torneo_id AND jugador_id=p_jugador_id AND estado='inscrito'
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error','El jugador no figura inscrito en este torneo.');
    END IF;

    IF v_participante.pausado = p_pausar AND NOT p_pausar THEN
        RETURN pg_catalog.jsonb_build_object('success',true,'sin_cambios',true,
            'pausado',p_pausar,'message','El jugador ya tiene ese estado.');
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM public.torneo_v2_partida_jugadores pj
        JOIN public.torneo_v2_partidas p ON p.id=pj.partida_id
        WHERE p.torneo_id=p_torneo_id AND pj.jugador_id=p_jugador_id
          AND p.estado IN ('pendiente','en_curso')
    ) INTO v_ya_asignado;

    UPDATE public.torneo_v2_participantes
    SET pausado=p_pausar
    WHERE id=v_participante.id;

    IF p_pausar THEN
        -- Una selección con este jugador que NO inició una mesa no puede
        -- seguir ocupando una plaza si el jugador se retiró.
        -- Nunca se toca una mesa con manos o puntos.
        UPDATE public.torneo_v2_partidas ga
        SET estado='cancelada',
            cola_activa=false,
            pausa_administrativa=false,
            pausa_reanudacion_solicitada=false,
            pausa_ausente_jugador_id=p_jugador_id,
            pausa_en=coalesce(ga.pausa_en,now())
        WHERE ga.torneo_id=p_torneo_id
          AND ga.estado IN ('pendiente','en_curso')
          AND ga.mesa_id IS NULL
          AND coalesce(ga.puntos_a,0)=0 AND coalesce(ga.puntos_b,0)=0
          AND coalesce(ga.es_desempate,false)=false
          AND EXISTS (
            SELECT 1 FROM public.torneo_v2_partida_jugadores pj
            WHERE pj.partida_id=ga.id AND pj.jugador_id=p_jugador_id
          );
        GET DIAGNOSTICS v_canceladas=ROW_COUNT;

        SELECT public.torneo_v5_rotando_rellenar_mesas(p_torneo_id) INTO v_relleno;
        IF v_relleno->>'success'='false' THEN
          RAISE EXCEPTION 'No se pudo actualizar la rotación: %',
            coalesce(v_relleno->>'error','error desconocido');
        END IF;
    ELSE
        -- Al reactivar, ocupar cualquier cupo libre sin interrumpir mesas.
        SELECT public.torneo_v5_rotando_rellenar_mesas(p_torneo_id) INTO v_relleno;
        IF v_relleno->>'success'='false' THEN
            RAISE EXCEPTION 'No se pudieron preparar las rotaciones: %',
                coalesce(v_relleno->>'error','Error desconocido');
        END IF;
    END IF;

    RETURN pg_catalog.jsonb_build_object(
        'success',true,
        'pausado',p_pausar,
        'mesa_ya_asignada',v_ya_asignado,
        'selecciones_canceladas',v_canceladas,
        'message',CASE WHEN p_pausar
            THEN 'Jugador pausado. Las selecciones sin mesa donde participaba fueron canceladas definitivamente; las partidas con manos siguen intactas.'
            ELSE 'Jugador reactivado: vuelve a estar disponible para las próximas rotaciones.' END
    );
END;
$function$;
