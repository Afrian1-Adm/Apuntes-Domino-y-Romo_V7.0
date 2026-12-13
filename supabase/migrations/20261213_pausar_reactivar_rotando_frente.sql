-- Pausa reversible de participantes de Rotando Frentes.
-- No borra partidas, no altera puntos, ni desinscribe a nadie.
ALTER TABLE public.torneo_v2_participantes
  ADD COLUMN IF NOT EXISTS pausado boolean NOT NULL DEFAULT false;

-- RPC administrativo: las mesas ya asignadas no se cancelan.
CREATE OR REPLACE FUNCTION public.torneo_v2_admin_pausar_jugador(
    p_torneo_id uuid, p_jugador_id uuid, p_pausar boolean
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
    v_torneo record;
    v_participante record;
    v_ya_asignado boolean;
    v_relleno jsonb;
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

    IF v_participante.pausado = p_pausar THEN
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

    IF NOT p_pausar THEN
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
        'message',CASE WHEN p_pausar
            THEN 'Jugador en pausa: no recibirá nuevas rotaciones; su mesa asignada puede terminar normalmente.'
            ELSE 'Jugador reactivado: vuelve a estar disponible para las próximas rotaciones.' END
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.torneo_v2_admin_pausar_jugador(uuid,uuid,boolean)
    FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.torneo_v2_admin_pausar_jugador(uuid,uuid,boolean)
    TO authenticated;


-- Excluir pausados solamente de futuras asignaciones.
CREATE OR REPLACE FUNCTION public.torneo_v5_rotando_rellenar_mesas(p_torneo_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_torneo record;

    v_n integer;
    v_n_activos integer;
    v_max_mesas integer;
    v_objetivo_pj integer;
    v_total_objetivo integer;
    v_modo text;

    v_activas integer;
    v_reservados uuid[] := ARRAY[]::uuid[];

    v_a uuid;
    v_b uuid;
    v_c uuid;
    v_d uuid;

    v_ronda_num integer;
    v_ronda_id uuid;
    v_partida_id uuid;

    v_desempate_activo boolean;
    v_tiebreak_id uuid;
    v_tiebreak_players uuid[];
BEGIN

    -- Una sola decisión de cola a la vez por torneo.
    SELECT *
    INTO v_torneo
    FROM public.torneos_v2
    WHERE id=p_torneo_id
    FOR UPDATE;


    IF NOT FOUND
       OR v_torneo.modalidad<>'rotando_frente'
       OR v_torneo.estado<>'en_curso'
    THEN
        RETURN jsonb_build_object(
            'success',true,
            'aplica',false
        );
    END IF;


    SELECT COUNT(*)
    INTO v_n
    FROM public.torneo_v2_participantes
    WHERE torneo_id=p_torneo_id
      AND estado='inscrito';

    -- Pausar no retira a nadie del torneo: la meta global sigue intacta.
    SELECT COUNT(*)
    INTO v_n_activos
    FROM public.torneo_v2_participantes
    WHERE torneo_id=p_torneo_id
      AND estado='inscrito'
      AND COALESCE(pausado,false)=false;


    IF v_n<4 THEN
        RETURN jsonb_build_object(
            'success',false,
            'error','Rotando Frentes necesita al menos 4 jugadores.'
        );
    END IF;


    v_modo :=
        COALESCE(
            NULLIF(v_torneo.configuracion->>'rotando_modo',''),
            'completo'
        );


    -- ---------------------------------------------------------
    -- MODO COMPLETO
    --
    -- Cada jugador debe haber sido compañero de todos los demás.
    -- Cuando n mod 4 = 2 o 3 hacen falta repeticiones mínimas para que
    -- todos terminen con la misma cantidad de PJ y las mesas sean 2 vs 2.
    -- ---------------------------------------------------------
    IF v_modo='completo' THEN

        v_objetivo_pj :=
            CASE MOD(v_n,4)
                WHEN 0 THEN v_n-1
                WHEN 1 THEN v_n-1
                WHEN 2 THEN v_n
                WHEN 3 THEN v_n+1
            END;


    -- ---------------------------------------------------------
    -- MODO LIMITADO
    --
    -- Administración establece cuántas partidas EXACTAS jugará cada
    -- jugador. Solo puede usarse una cantidad que permita repartir las
    -- plazas de forma totalmente equitativa.
    -- ---------------------------------------------------------
    ELSE

        v_objetivo_pj :=
            COALESCE(v_torneo.rondas_rotando,0);


        IF v_objetivo_pj<1 THEN
            RETURN jsonb_build_object(
                'success',false,
                'error','Debes configurar la cantidad de partidas por jugador.'
            );
        END IF;


        IF v_objetivo_pj>=v_n THEN
            RETURN jsonb_build_object(
                'success',false,
                'error','La cantidad limitada debe ser menor que la cantidad de jugadores.'
            );
        END IF;


        IF MOD(v_n*v_objetivo_pj,4)<>0 THEN
            RETURN jsonb_build_object(
                'success',false,
                'error','La cantidad configurada no puede repartirse exactamente entre mesas de cuatro jugadores.'
            );
        END IF;

    END IF;


    -- Las mesas asignadas siguen siendo válidas, incluso si se pausa uno
    -- de sus integrantes. El límite de nuevas mesas considera solo disponibles.
    v_max_mesas := GREATEST(FLOOR(v_n_activos/4.0)::integer,0);


    v_total_objetivo := (v_n*v_objetivo_pj)/4;


    -- Una partida terminada no ocupa cupo.
    UPDATE public.torneo_v2_partidas
    SET cola_activa=false
    WHERE torneo_id=p_torneo_id
      AND cola_activa=true
      AND estado NOT IN ('pendiente','en_curso');


    -- Jugadores actualmente reservados en mesas visibles.
    SELECT COALESCE(
        array_agg(DISTINCT pj.jugador_id),
        ARRAY[]::uuid[]
    )
    INTO v_reservados
    FROM public.torneo_v2_partidas p
    JOIN public.torneo_v2_partida_jugadores pj
      ON pj.partida_id=p.id
    WHERE p.torneo_id=p_torneo_id
      AND p.cola_activa=true
      AND p.estado IN ('pendiente','en_curso');


    SELECT COUNT(*)
    INTO v_activas
    FROM public.torneo_v2_partidas
    WHERE torneo_id=p_torneo_id
      AND cola_activa=true
      AND estado IN ('pendiente','en_curso');


    v_desempate_activo :=
        COALESCE(v_torneo.configuracion->>'desempate_activo','')='rotando';


    -- =================================================================
    -- A) DESEMPATE
    --
    -- Los desempates ya son creados por su función específica.
    -- Aquí solamente activamos los que caben AHORA y no comparten jugador
    -- con otra mesa activa.
    -- =================================================================

    IF v_desempate_activo THEN

        WHILE v_activas<v_max_mesas LOOP

            v_tiebreak_id:=NULL;
            v_tiebreak_players:=NULL;


            SELECT p.id
            INTO v_tiebreak_id
            FROM public.torneo_v2_partidas p
            WHERE p.torneo_id=p_torneo_id
              AND COALESCE(p.es_desempate,false)=true
              AND p.estado='pendiente'
              AND COALESCE(p.cola_activa,false)=false

              AND NOT EXISTS (
                  SELECT 1
                  FROM public.torneo_v2_partida_jugadores pj
                  WHERE pj.partida_id=p.id
                    AND pj.jugador_id=ANY(v_reservados)
              )

            ORDER BY
                p.created_at,
                p.numero

            LIMIT 1;


            EXIT WHEN v_tiebreak_id IS NULL;


            UPDATE public.torneo_v2_partidas
            SET
                cola_activa=true,
                cola_activada_at=now()
            WHERE id=v_tiebreak_id;


            SELECT COALESCE(
                array_agg(jugador_id),
                ARRAY[]::uuid[]
            )
            INTO v_tiebreak_players
            FROM public.torneo_v2_partida_jugadores
            WHERE partida_id=v_tiebreak_id;


            v_reservados :=
                v_reservados
                ||
                COALESCE(v_tiebreak_players,ARRAY[]::uuid[]);


            v_activas:=v_activas+1;

        END LOOP;


        RETURN jsonb_build_object(
            'success',true,
            'aplica',true,
            'fase','desempate',
            'max_mesas',v_max_mesas,
            'mesas_activas',v_activas
        );

    END IF;


    -- =================================================================
    -- B) ROTACIONES NORMALES
    --
    -- Crear SOLO las partidas necesarias para llenar los cupos actuales.
    -- =================================================================

    WHILE v_activas<v_max_mesas LOOP

        v_a:=NULL;
        v_b:=NULL;
        v_c:=NULL;
        v_d:=NULL;


        -- --------------------------------------------------------------
        -- Elegir DOS parejas de compañeros disjuntas.
        --
        -- planned:
        --   PJ ya jugadas + mesas actuales programadas.
        --
        -- unique_count:
        --   cantidad de compañeros diferentes ya jugados/programados.
        --
        -- Una repetición se permite únicamente si:
        --   slots_remaining > unique_remaining
        --
        -- Eso evita gastar una PJ en repetir si todavía hace falta ese
        -- espacio para conocer un compañero nuevo.
        -- --------------------------------------------------------------

        WITH pair_hist AS (
            SELECT
                LEAST(a.jugador_id,b.jugador_id) AS j1,
                GREATEST(a.jugador_id,b.jugador_id) AS j2,
                COUNT(*)::integer AS veces

            FROM public.torneo_v2_partida_jugadores a

            JOIN public.torneo_v2_partida_jugadores b
              ON b.partida_id=a.partida_id
             AND b.lado=a.lado
             AND b.posicion>a.posicion

            JOIN public.torneo_v2_partidas p
              ON p.id=a.partida_id

            WHERE p.torneo_id=p_torneo_id
              AND COALESCE(p.es_desempate,false)=false
              AND p.estado<>'cancelada'

            GROUP BY
                LEAST(a.jugador_id,b.jugador_id),
                GREATEST(a.jugador_id,b.jugador_id)
        ),

        unique_by_player AS (
            SELECT jugador_id,COUNT(*)::integer AS cantidad
            FROM (
                SELECT j1 AS jugador_id
                FROM pair_hist

                UNION ALL

                SELECT j2 AS jugador_id
                FROM pair_hist
            ) x
            GROUP BY jugador_id
        ),

        planned AS (
            SELECT
                tp.jugador_id,

                COUNT(pj.partida_id) FILTER (
                    WHERE pa.id IS NOT NULL
                      AND COALESCE(pa.es_desempate,false)=false
                      AND pa.estado<>'cancelada'
                )::integer AS pj_plan,

                COALESCE(u.cantidad,0)::integer AS unique_count

            FROM public.torneo_v2_participantes tp

            LEFT JOIN public.torneo_v2_partida_jugadores pj
              ON pj.jugador_id=tp.jugador_id

            LEFT JOIN public.torneo_v2_partidas pa
              ON pa.id=pj.partida_id
             AND pa.torneo_id=p_torneo_id

            LEFT JOIN unique_by_player u
              ON u.jugador_id=tp.jugador_id

            WHERE tp.torneo_id=p_torneo_id
              AND tp.estado='inscrito'
              AND COALESCE(tp.pausado,false)=false

            GROUP BY
                tp.jugador_id,
                u.cantidad
        ),

        edges AS (
            SELECT
                x.jugador_id AS j1,
                y.jugador_id AS j2,

                x.pj_plan AS pj1,
                y.pj_plan AS pj2,

                COALESCE(ph.veces,0)::integer AS veces,

                (v_objetivo_pj-x.pj_plan)::integer AS slots1,
                (v_objetivo_pj-y.pj_plan)::integer AS slots2,

                ((v_n-1)-x.unique_count)::integer AS unique1,
                ((v_n-1)-y.unique_count)::integer AS unique2

            FROM planned x

            JOIN planned y
              ON x.jugador_id<y.jugador_id

            LEFT JOIN pair_hist ph
              ON ph.j1=x.jugador_id
             AND ph.j2=y.jugador_id

            WHERE x.pj_plan<v_objetivo_pj
              AND y.pj_plan<v_objetivo_pj

              AND NOT (x.jugador_id=ANY(v_reservados))
              AND NOT (y.jugador_id=ANY(v_reservados))

              AND (
                  COALESCE(ph.veces,0)=0

                  OR (
                      (v_objetivo_pj-x.pj_plan) > ((v_n-1)-x.unique_count)
                      AND
                      (v_objetivo_pj-y.pj_plan) > ((v_n-1)-y.unique_count)
                  )
              )
        ),

        combos AS (
            SELECT
                e1.j1 AS a,
                e1.j2 AS b,
                e2.j1 AS c,
                e2.j2 AS d,

                (e1.veces+e2.veces)::integer AS repeticiones,

                GREATEST(
                    e1.pj1,
                    e1.pj2,
                    e2.pj1,
                    e2.pj2
                )::integer AS mayor_pj,

                (
                    e1.pj1+
                    e1.pj2+
                    e2.pj1+
                    e2.pj2
                )::integer AS suma_pj

            FROM edges e1

            JOIN edges e2
              ON e1.j1<>e2.j1
             AND e1.j1<>e2.j2
             AND e1.j2<>e2.j1
             AND e1.j2<>e2.j2

             AND (
                 e1.j1::text||'|'||e1.j2::text
                 <
                 e2.j1::text||'|'||e2.j2::text
             )
        )

        SELECT
            a,b,c,d
        INTO
            v_a,v_b,v_c,v_d
        FROM combos

        ORDER BY
            repeticiones ASC,
            mayor_pj ASC,
            suma_pj ASC,
            random()

        LIMIT 1;


        -- No existe otra mesa compatible mientras las actuales siguen
        -- ocupando jugadores. No esperamos "todas": simplemente dejamos
        -- el cupo libre hasta que una mesa libere una combinación viable.
        EXIT WHEN v_a IS NULL;


        SELECT COALESCE(MAX(numero),0)+1
        INTO v_ronda_num
        FROM public.torneo_v2_rondas
        WHERE torneo_id=p_torneo_id;


        INSERT INTO public.torneo_v2_rondas(
            torneo_id,
            numero,
            nombre,
            estado
        )
        VALUES(
            p_torneo_id,
            v_ronda_num,
            'Rotación '||v_ronda_num::text,
            'pendiente'
        )
        RETURNING id INTO v_ronda_id;


        INSERT INTO public.torneo_v2_partidas(
            torneo_id,
            ronda_id,
            numero,
            cola_activa,
            cola_activada_at,
            serie_numero,
            serie_total
        )
        VALUES(
            p_torneo_id,
            v_ronda_id,
            1,
            true,
            now(),
            1,
            1
        )
        RETURNING id INTO v_partida_id;


        INSERT INTO public.torneo_v2_partida_jugadores(
            partida_id,
            jugador_id,
            lado,
            posicion,
            cuenta_individual
        )
        VALUES
            (v_partida_id,v_a,1,1,true),
            (v_partida_id,v_b,1,2,true),
            (v_partida_id,v_c,2,1,true),
            (v_partida_id,v_d,2,2,true);


        v_reservados :=
            v_reservados
            ||
            ARRAY[v_a,v_b,v_c,v_d]::uuid[];


        v_activas:=v_activas+1;

    END LOOP;


    RETURN jsonb_build_object(
        'success',true,
        'aplica',true,
        'fase','rotaciones',
        'modo',v_modo,
        'jugadores',v_n,
        'pj_objetivo',v_objetivo_pj,
        'total_objetivo',v_total_objetivo,
        'max_mesas',v_max_mesas,
        'mesas_activas',v_activas
    );

END;
$function$;


-- No finalizar automáticamente con jugadores pendientes por pausa.
CREATE OR REPLACE FUNCTION public.torneo_v2_finalizar_rotando(p_torneo_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_max_pg integer;
    v_empatados uuid[];
    v_count integer;
    v_campeon uuid;
BEGIN

    -- Evitar proclamar campeón si quedan jugadores pausados que no han
    -- podido disputar todavía sus partidas objetivo. Se reanuda al volver.
    IF EXISTS (
        SELECT 1
        FROM public.torneo_v2_participantes tp
        JOIN public.torneos_v2 t ON t.id=tp.torneo_id
        WHERE tp.torneo_id=p_torneo_id
          AND tp.estado='inscrito'
          AND COALESCE(tp.pausado,false)=true
          AND (
              SELECT COUNT(*)
              FROM public.torneo_v2_partida_jugadores pj
              JOIN public.torneo_v2_partidas p ON p.id=pj.partida_id
              WHERE p.torneo_id=p_torneo_id
                AND pj.jugador_id=tp.jugador_id
                AND p.estado='finalizada'
                AND COALESCE(p.es_desempate,false)=false
          ) < COALESCE(NULLIF(t.configuracion->>'rotando_pj_por_jugador','')::integer,0)
    ) THEN
        RETURN NULL;
    END IF;

    -- Bloquear la fila del torneo durante la decisión.
    PERFORM 1
    FROM public.torneos_v2
    WHERE id=p_torneo_id
    FOR UPDATE;


    IF NOT FOUND THEN
        RETURN NULL;
    END IF;


    SELECT MAX(pg)
    INTO v_max_pg
    FROM public.vw_torneo_v2_rotando_stats
    WHERE torneo_id=p_torneo_id;


    IF v_max_pg IS NULL THEN
        RETURN NULL;
    END IF;


    SELECT array_agg(jugador_id ORDER BY jugador_id)
    INTO v_empatados
    FROM public.vw_torneo_v2_rotando_stats
    WHERE torneo_id=p_torneo_id
      AND pg=v_max_pg;


    v_count:=COALESCE(array_length(v_empatados,1),0);


    -- ---------------------------------------------------------
    -- ÚNICO LÍDER EN PG = CAMPEÓN
    -- ---------------------------------------------------------
    IF v_count=1 THEN

        v_campeon:=v_empatados[1];


        UPDATE public.torneos_v2
        SET
            estado='finalizado',
            campeon_jugador_id=v_campeon,
            configuracion=
                COALESCE(configuracion,'{}'::jsonb)
                - 'desempate_activo'
                - 'desempate_numero'
                - 'resultado'
                - 'empatados_jugador_ids'
        WHERE id=p_torneo_id;


        RETURN v_campeon;

    END IF;


    -- ---------------------------------------------------------
    -- SIGUE EMPATADO = NO HAY CAMPEÓN
    -- ---------------------------------------------------------
    IF v_count>1 THEN

        UPDATE public.torneos_v2
        SET
            estado='en_curso',
            campeon_jugador_id=NULL,
            configuracion=
                jsonb_set(
                    COALESCE(configuracion,'{}'::jsonb),
                    '{desempate_activo}',
                    '"rotando"'::jsonb,
                    true
                )
        WHERE id=p_torneo_id;


        PERFORM public.torneo_v3_generar_desempate_rotando(
            p_torneo_id,
            v_empatados
        );

    END IF;


    RETURN NULL;

END;
$function$;
