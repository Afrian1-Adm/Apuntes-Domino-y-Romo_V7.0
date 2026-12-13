-- Permite pausar una selección que todavía NO ha abierto mesa.
-- Los partidos y sus registros históricos permanecen intactos.
ALTER TABLE public.torneo_v2_partidas
    ADD COLUMN IF NOT EXISTS pausa_administrativa boolean NOT NULL DEFAULT false,
    ADD COLUMN IF NOT EXISTS pausa_ausente_jugador_id uuid,
    ADD COLUMN IF NOT EXISTS pausa_en timestamptz;

CREATE OR REPLACE FUNCTION public.torneo_v2_admin_pausar_seleccion(
    p_partida_id uuid, p_jugador_ausente_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
    v_torneo record;
    v_partida public.torneo_v2_partidas%ROWTYPE;
    v_participante public.torneo_v2_participantes%ROWTYPE;
    v_relleno jsonb;
BEGIN
    IF NOT public.torneo_v2_es_admin() THEN
        RETURN jsonb_build_object('success',false,'error','Solo administración puede pausar una selección.');
    END IF;
    IF p_partida_id IS NULL OR p_jugador_ausente_id IS NULL THEN
        RETURN jsonb_build_object('success',false,'error','Debes identificar la selección y el jugador que se retiró.');
    END IF;

    SELECT t.* INTO v_torneo
    FROM public.torneos_v2 t
    JOIN public.torneo_v2_partidas p ON p.torneo_id=t.id
    WHERE p.id=p_partida_id FOR UPDATE OF t;

    IF NOT FOUND OR v_torneo.estado <> 'en_curso'
        OR v_torneo.modalidad <> 'rotando_frente'
        OR coalesce(nullif(v_torneo.configuracion->>'rotando_modo',''),'completo') <> 'completo'
    THEN
        RETURN jsonb_build_object('success',false,'error',
            'La pausa de selecciones requiere Rotando Frente en curso con Rotación Completa.');
    END IF;

    SELECT * INTO v_partida
    FROM public.torneo_v2_partidas WHERE id=p_partida_id FOR UPDATE;

    IF v_partida.pausa_administrativa THEN
        RETURN jsonb_build_object('success',true,'ya_pausada',true,
            'message','Esta selección ya está pausada.');
    END IF;
    IF NOT COALESCE(v_partida.cola_activa,false)
        OR v_partida.estado NOT IN ('pendiente','en_curso')
        OR v_partida.mesa_id IS NOT NULL
        OR v_partida.puntos_a <> 0 OR v_partida.puntos_b <> 0
        OR COALESCE(v_partida.es_desempate,false)
    THEN
        RETURN jsonb_build_object('success',false,'error',
            'Solo puede pausarse una selección activa antes de abrir mesa y registrar puntos.');
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.torneo_v2_partida_jugadores
        WHERE partida_id=p_partida_id AND jugador_id=p_jugador_ausente_id
    ) THEN
        RETURN jsonb_build_object('success',false,'error',
            'El jugador señalado no pertenece a esta selección.');
    END IF;

    SELECT * INTO v_participante
    FROM public.torneo_v2_participantes
    WHERE torneo_id=v_torneo.id AND jugador_id=p_jugador_ausente_id
      AND estado='inscrito'
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success',false,'error',
            'El jugador ausente no figura inscrito en este torneo.');
    END IF;

    -- En una selección sin mesa, "en_curso" sin mesa_id es un estado
    -- inconsistente; devolverlo a pendiente permite abrirla al reanudar.
    UPDATE public.torneo_v2_partidas
    SET pausa_administrativa=true,
        pausa_ausente_jugador_id=p_jugador_ausente_id,
        pausa_en=now(),
        cola_activa=false,
        estado='pendiente'
    WHERE id=p_partida_id;

    UPDATE public.torneo_v2_participantes
    SET pausado=true WHERE id=v_participante.id;

    -- Deja que los otros tres jugadores puedan entrar en próximos cruces.
    -- La selección original permanece reservada para reanudarse después.
    SELECT public.torneo_v5_rotando_rellenar_mesas(v_torneo.id) INTO v_relleno;
    IF v_relleno->>'success'='false' THEN
        RAISE EXCEPTION 'No fue posible actualizar la rotación: %',
            coalesce(v_relleno->>'error','error desconocido');
    END IF;

    RETURN jsonb_build_object('success',true,'pausada',true,
        'message','Selección pausada. El jugador ausente queda fuera de nuevos cruces y se conservan los cuatro integrantes originales.');
END;
$function$;

CREATE OR REPLACE FUNCTION public.torneo_v2_admin_reanudar_seleccion(
    p_partida_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
    v_torneo record;
    v_partida public.torneo_v2_partidas%ROWTYPE;
    v_ocupadas integer;
    v_disponibles integer;
    v_objetivo_mesas integer;
BEGIN
    IF NOT public.torneo_v2_es_admin() THEN
        RETURN jsonb_build_object('success',false,'error','Solo administración puede reanudar una selección.');
    END IF;
    IF p_partida_id IS NULL THEN
        RETURN jsonb_build_object('success',false,'error','No se indicó la selección.');
    END IF;

    SELECT t.* INTO v_torneo
    FROM public.torneos_v2 t
    JOIN public.torneo_v2_partidas p ON p.torneo_id=t.id
    WHERE p.id=p_partida_id FOR UPDATE OF t;

    IF NOT FOUND OR v_torneo.modalidad <> 'rotando_frente'
        OR v_torneo.estado <> 'en_curso' THEN
        RETURN jsonb_build_object('success',false,'error','El torneo debe estar en curso.');
    END IF;
    SELECT * INTO v_partida
    FROM public.torneo_v2_partidas WHERE id=p_partida_id FOR UPDATE;
    IF NOT v_partida.pausa_administrativa THEN
        RETURN jsonb_build_object('success',true,'ya_reanudada',true,
            'message','La selección no está pausada.');
    END IF;
    IF v_partida.mesa_id IS NOT NULL OR v_partida.estado <> 'pendiente' THEN
        RETURN jsonb_build_object('success',false,'error',
            'La selección ya fue abierta o cambió de estado; revisa administración.');
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.torneo_v2_partida_jugadores pj
        JOIN public.torneo_v2_participantes tp
            ON tp.torneo_id=v_torneo.id AND tp.jugador_id=pj.jugador_id
        WHERE pj.partida_id=p_partida_id
          AND (tp.estado <> 'inscrito'
               OR (tp.pausado AND tp.jugador_id IS DISTINCT FROM v_partida.pausa_ausente_jugador_id))
    ) THEN
        RETURN jsonb_build_object('success',false,'error',
            'Otro integrante sigue pausado o retirado. Reactívalo antes de recuperar esta selección.');
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.torneo_v2_partida_jugadores pj
        JOIN public.torneo_v2_partida_jugadores otro
          ON otro.jugador_id=pj.jugador_id AND otro.partida_id<>p_partida_id
        JOIN public.torneo_v2_partidas p ON p.id=otro.partida_id
        WHERE pj.partida_id=p_partida_id AND p.torneo_id=v_torneo.id
          AND p.cola_activa=true
          AND p.estado IN ('pendiente','en_curso')
    ) THEN
        RETURN jsonb_build_object('success',false,'error',
            'Uno de los integrantes está en otra mesa activa. Reanuda cuando quede libre.');
    END IF;

    SELECT count(*) INTO v_ocupadas
    FROM public.torneo_v2_partidas
    WHERE torneo_id=v_torneo.id
      AND cola_activa=true AND estado IN ('pendiente','en_curso');

    SELECT count(*) INTO v_disponibles
    FROM public.torneo_v2_participantes
    WHERE torneo_id=v_torneo.id AND estado='inscrito'
      AND (NOT pausado OR jugador_id=v_partida.pausa_ausente_jugador_id);

    v_objetivo_mesas := floor(v_disponibles/4.0)::integer;
    IF v_ocupadas>=v_objetivo_mesas THEN
        RETURN jsonb_build_object('success',false,'error',
            'Las mesas disponibles están ocupadas. Reanuda después de que termine otra mesa.');
    END IF;

    -- Un mismo jugador no puede ser el "ausente" de otra selección pausada.
    IF EXISTS (
        SELECT 1 FROM public.torneo_v2_partidas
        WHERE torneo_id=v_torneo.id AND id<>p_partida_id
          AND pausa_administrativa=true
          AND pausa_ausente_jugador_id=v_partida.pausa_ausente_jugador_id
    ) THEN
        RETURN jsonb_build_object('success',false,'error',
            'El jugador figura ausente en otra selección pausada.');
    END IF;

    UPDATE public.torneo_v2_participantes
    SET pausado=false
    WHERE torneo_id=v_torneo.id
      AND jugador_id=v_partida.pausa_ausente_jugador_id;

    UPDATE public.torneo_v2_partidas
    SET pausa_administrativa=false,
        pausa_ausente_jugador_id=NULL,
        pausa_en=NULL,
        cola_activa=true,
        cola_activada_at=now()
    WHERE id=p_partida_id;

    RETURN jsonb_build_object('success',true,'reanudada',true,
        'message','Selección reanudada. Sus cuatro integrantes pueden abrir la mesa original.');
END;
$function$;

REVOKE ALL ON FUNCTION public.torneo_v2_admin_pausar_seleccion(uuid,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.torneo_v2_admin_reanudar_seleccion(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.torneo_v2_admin_pausar_seleccion(uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.torneo_v2_admin_reanudar_seleccion(uuid) TO authenticated;

-- La RPC original puede abrir también una selección rotando sin mesa
-- marcada erróneamente en curso, pero jamás una selección pausada.
CREATE OR REPLACE FUNCTION public.torneo_v2_abrir_partida(p_partida_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_partida record;
    v_torneo record;
    v_perfil uuid;
    v_es_jugador boolean;
    v_j1 uuid;
    v_j2 uuid;
    v_j3 uuid;
    v_j4 uuid;
    v_count integer;
    v_mesa uuid;
BEGIN

    -- Limpiar mesas que ya terminaron por puntos pero quedaron abiertas.
    IF to_regprocedure(
        'public.torneo_v3_cerrar_mesas_vencidas()'
    ) IS NOT NULL THEN
        PERFORM public.torneo_v3_cerrar_mesas_vencidas();
    END IF;


    SELECT *
    INTO v_partida
    FROM public.torneo_v2_partidas
    WHERE id=p_partida_id
    FOR UPDATE;


    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success',false,
            'error','La partida no existe.'
        );
    END IF;


    SELECT *
    INTO v_torneo
    FROM public.torneos_v2
    WHERE id=v_partida.torneo_id;


    -- Las selecciones pausadas no pueden convertirse en mesas activas.
    IF COALESCE(v_partida.pausa_administrativa,false) THEN
        RETURN jsonb_build_object('success',false,
            'error','Esta selección está pausada. Administración debe reanudarla antes de abrir mesa.');
    END IF;

    -- Una partida futura de Rotando no puede abrirse por RPC directa.
    IF v_torneo.modalidad='rotando_frente'
       AND COALESCE(v_partida.cola_activa,false)=false
    THEN
        RETURN jsonb_build_object(
            'success',false,
            'error','Esta partida todavía no está habilitada. Termina una de las mesas actuales para liberar el siguiente turno.'
        );
    END IF;


    IF v_partida.mesa_id IS NOT NULL THEN

        IF EXISTS (
            SELECT 1
            FROM public.mesas
            WHERE id=v_partida.mesa_id
              AND estado='abierta'
        ) THEN
            RETURN jsonb_build_object(
                'success',true,
                'mesa_id',v_partida.mesa_id,
                'ya_existia',true
            );
        END IF;


        PERFORM public.torneo_v2_procesar_mesa(
            v_partida.mesa_id
        );


        SELECT *
        INTO v_partida
        FROM public.torneo_v2_partidas
        WHERE id=p_partida_id
        FOR UPDATE;


        IF v_partida.estado='finalizada' THEN
            RETURN jsonb_build_object(
                'success',false,
                'error','Esta partida ya fue finalizada.'
            );
        END IF;

    END IF;


    IF v_partida.estado<>'pendiente'
       AND NOT (
           v_torneo.modalidad='rotando_frente'
           AND v_partida.estado='en_curso'
           AND v_partida.mesa_id IS NULL
       )
    THEN
        RETURN jsonb_build_object(
            'success',false,
            'error','La partida no está disponible para abrir mesa.'
        );
    END IF;


    PERFORM public.torneo_v2_preparar_jugadores_partida(
        p_partida_id
    );


    SELECT COUNT(*)
    INTO v_count
    FROM public.torneo_v2_partida_jugadores
    WHERE partida_id=p_partida_id;


    IF v_count<>4 THEN
        RETURN jsonb_build_object(
            'success',false,
            'error','La partida todavía no tiene sus cuatro jugadores.'
        );
    END IF;


    v_perfil := public.torneo_v2_perfil_actual();


    SELECT EXISTS (
        SELECT 1
        FROM public.torneo_v2_partida_jugadores
        WHERE partida_id=p_partida_id
          AND jugador_id=v_perfil
    )
    INTO v_es_jugador;


    IF NOT public.torneo_v2_es_admin()
       AND NOT COALESCE(v_es_jugador,false)
    THEN
        RETURN jsonb_build_object(
            'success',false,
            'error','Solo administración o los jugadores de esta partida pueden iniciarla.'
        );
    END IF;


    SELECT jugador_id INTO v_j1
    FROM public.torneo_v2_partida_jugadores
    WHERE partida_id=p_partida_id
      AND lado=1
      AND posicion=1;


    SELECT jugador_id INTO v_j3
    FROM public.torneo_v2_partida_jugadores
    WHERE partida_id=p_partida_id
      AND lado=1
      AND posicion=2;


    SELECT jugador_id INTO v_j2
    FROM public.torneo_v2_partida_jugadores
    WHERE partida_id=p_partida_id
      AND lado=2
      AND posicion=1;


    SELECT jugador_id INTO v_j4
    FROM public.torneo_v2_partida_jugadores
    WHERE partida_id=p_partida_id
      AND lado=2
      AND posicion=2;


    IF EXISTS (
        SELECT 1
        FROM public.mesas m
        WHERE m.estado='abierta'
          AND (
              m.jugador1_id IN (v_j1,v_j2,v_j3,v_j4)
              OR m.jugador2_id IN (v_j1,v_j2,v_j3,v_j4)
              OR m.jugador3_id IN (v_j1,v_j2,v_j3,v_j4)
              OR m.jugador4_id IN (v_j1,v_j2,v_j3,v_j4)
          )
    ) THEN
        RETURN jsonb_build_object(
            'success',false,
            'error','Uno de los jugadores está participando en otra mesa realmente activa.'
        );
    END IF;


    INSERT INTO public.mesas(
        jugador1_id,
        jugador2_id,
        jugador3_id,
        jugador4_id,
        limite_puntos,
        estado,
        torneo_v2_id,
        cuenta_tabla_general
    )
    VALUES(
        v_j1,
        v_j2,
        v_j3,
        v_j4,
        v_torneo.limite_puntos,
        'abierta',
        v_torneo.id,
        COALESCE(v_torneo.cuenta_tabla_general,true)
    )
    RETURNING id INTO v_mesa;


    UPDATE public.torneo_v2_partidas
    SET
        mesa_id=v_mesa,
        estado='en_curso'
    WHERE id=p_partida_id;


    UPDATE public.torneo_v2_rondas
    SET estado='en_curso'
    WHERE id=v_partida.ronda_id
      AND estado='pendiente';


    RETURN jsonb_build_object(
        'success',true,
        'mesa_id',v_mesa,
        'torneo_id',v_partida.torneo_id,
        'cuenta_tabla_general',
        COALESCE(v_torneo.cuenta_tabla_general,true)
    );


EXCEPTION
    WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success',false,
            'error','Error abriendo mesa: '||SQLERRM,
            'sqlstate',SQLSTATE
        );
END;
$function$;
