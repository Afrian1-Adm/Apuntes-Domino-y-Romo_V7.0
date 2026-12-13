-- Inscripción tardía, exclusivamente para administradores de Rotando Frentes en
-- Rotación Completa. No modifica mesas ni partidos en marcha.
CREATE OR REPLACE FUNCTION public.torneo_v2_admin_inscribir_tarde(
    p_torneo_id uuid, p_jugador_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
    v_torneo public.torneos_v2%ROWTYPE;
    v_estado_previo text;
    v_n integer;
    v_objetivo integer;
    v_total integer;
    v_modo text;
BEGIN
    IF NOT public.torneo_v2_es_admin() THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error','Solo administración puede incorporar jugadores durante un torneo.');
    END IF;

    IF p_torneo_id IS NULL OR p_jugador_id IS NULL THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error','Selecciona un torneo y un jugador.');
    END IF;

    -- Misma fila bloqueada que utiliza el generador de rotaciones.
    -- Nunca reconstruir o editar los partidos que ya están asignados.
    SELECT * INTO v_torneo
    FROM public.torneos_v2
    WHERE id=p_torneo_id
    FOR UPDATE;

    IF NOT FOUND OR v_torneo.estado <> 'en_curso'
       OR v_torneo.modalidad <> 'rotando_frente' THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error','Solo se permite inscripción tardía en un torneo Rotando Frentes que esté en curso.');
    END IF;

    v_modo := pg_catalog.coalesce(pg_catalog.nullif(v_torneo.configuracion->>'rotando_modo',''),'completo');
    IF v_modo <> 'completo' THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error',
          'La inscripción tardía requiere Rotación Completa. La cantidad limitada de partidas no puede cambiarse después de iniciar.');
    END IF;

    IF v_torneo.configuracion->>'desempate_activo' IN ('rotando','true')
       OR EXISTS (SELECT 1 FROM public.torneo_v2_partidas
                  WHERE torneo_id=p_torneo_id AND es_desempate=true) THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error',
          'No se puede incorporar un jugador cuando ha comenzado el desempate.');
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.perfiles
        WHERE id=p_jugador_id AND pg_catalog.lower(pg_catalog.coalesce(estado::text,''))='aprobado'
    ) THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error','Solo se pueden inscribir jugadores con perfil aprobado.');
    END IF;

    SELECT estado INTO v_estado_previo
    FROM public.torneo_v2_participantes
    WHERE torneo_id=p_torneo_id AND jugador_id=p_jugador_id
    FOR UPDATE;

    IF FOUND AND v_estado_previo='inscrito' THEN
        RETURN pg_catalog.jsonb_build_object('success',true,'ya_inscrito',true,
            'message','El jugador ya está inscrito.');
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.torneo_v2_partida_jugadores pj
        JOIN public.torneo_v2_partidas p ON p.id=pj.partida_id
        WHERE p.torneo_id=p_torneo_id AND pj.jugador_id=p_jugador_id
    ) THEN
        RETURN pg_catalog.jsonb_build_object('success',false,'error',
          'El jugador ya tiene partidas asignadas en este torneo; no se puede reinscribir de esta manera.');
    END IF;

    INSERT INTO public.torneo_v2_participantes(torneo_id,jugador_id,estado)
    VALUES (p_torneo_id,p_jugador_id,'inscrito')
    ON CONFLICT(torneo_id,jugador_id) DO UPDATE SET estado='inscrito';

    SELECT count(*)::integer INTO v_n
    FROM public.torneo_v2_participantes
    WHERE torneo_id=p_torneo_id AND estado='inscrito';

    v_objetivo := CASE mod(v_n,4)
        WHEN 0 THEN v_n-1
        WHEN 1 THEN v_n-1
        WHEN 2 THEN v_n
        ELSE v_n+1 END;
    v_total := v_n*v_objetivo/4;

    UPDATE public.torneos_v2
    SET configuracion =
        pg_catalog.jsonb_set(
            pg_catalog.jsonb_set(configuracion,
                '{rotando_pj_por_jugador}',pg_catalog.to_jsonb(v_objetivo),true),
            '{rotando_total_partidas}',pg_catalog.to_jsonb(v_total),true
        )
    WHERE id=p_torneo_id;

    -- Las mesas en curso/pendientes se conservan intactas.
    -- v5_rotando_rellenar_mesas tendrá en cuenta al nuevo jugador
    -- al generarse la próxima rotación al cerrar una mesa.
    RETURN pg_catalog.jsonb_build_object(
        'success',true,'inscrito',true,'participantes',v_n,
        'pj_por_jugador',v_objetivo,'total_partidas',v_total,
        'message','Jugador incorporado. Participará en las próximas rotaciones disponibles.'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.torneo_v2_admin_inscribir_tarde(uuid,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.torneo_v2_admin_inscribir_tarde(uuid,uuid) TO authenticated;
