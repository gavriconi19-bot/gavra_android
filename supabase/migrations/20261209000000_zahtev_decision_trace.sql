-- Trace-abilnost odluke nad zahtevom (za monitoring ekrane):
-- Do sada su tri razlicita završetka izgledala identicno u redu:
--   'odbijeno' + updated_by=sistem + alternativa_*=null
--   a) cron odbio (nema mesta / nema alternative / termin prosao)
--   b) putnik ODBIO ponudjenu alternativu
--   c) alternativa ponuda ISTEKLA (10 min bez odgovora)
--
-- Nova konvencija:
--   * fn_v3_alternativa_action upisuje updated_by = v_zahtev.created_by na
--     SVIM granama koje pokrece putnik (reject alternativa/mesto, accept
--     alternativa/mesto/upgrade) — updated_by = pravi poslednji akter.
--   * expiry putanje (inline expiry + cron expire_unanswered_alternativa_10m
--     + selected_slot_past) ZADRZAVAJU alternativa_offered_at kao marker
--     "bila je ponuda" (pre/posle se i dalje ciste).
--
-- Matrica citanja na monitoring ekranima (status='odbijeno'):
--   updated_by=sistem + alternativa_offered_at IS NULL -> cron odbio
--   updated_by=sistem + alternativa_offered_at NOT NULL -> ponuda istekla
--   updated_by=created_by                              -> putnik odbio ponudu
--   updated_by=<drugi auth id>                         -> odbio admin/vozac
--
-- Bezbednost: svi citaci alternativa_offered_at (app putnik_profil, server
-- expiry check-ovi) su gate-ovani na status='alternativa', pa zadrzati
-- timestamp na 'odbijeno' redu ne menja ponasanje. fn_v3_putnik_polazak
-- vec cisti kolonu pri resubmission-u.

CREATE OR REPLACE FUNCTION public.fn_v3_alternativa_action(
  p_zahtev_id uuid,
  p_action text,
  p_device_token text DEFAULT ''::text,
  p_hardware_id text DEFAULT ''::text,
  p_installation_id text DEFAULT ''::text
) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $function$

DECLARE
  v_zahtev public.v3_zahtevi%ROWTYPE;
  v_auth public.v3_auth%ROWTYPE;
  v_auth_found boolean;
  v_status text;
  v_is_mesto boolean;
  v_is_upgrade boolean;
  v_is_posiljka boolean;
  v_selected text;
  v_old_vreme text;
  v_grad text;
  v_max integer := 0;
  v_occupied integer := 0;
  v_device_ok boolean;
  v_has_device_identity boolean;
  v_offer_kind text := '';
  v_now_bg timestamp;
BEGIN
  IF p_zahtev_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'missing_zahtev_id');
  END IF;

  IF p_action IS NULL OR p_action NOT IN ('accept_pre', 'accept_posle', 'reject') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_action');
  END IF;

  SELECT * INTO v_zahtev
  FROM public.v3_zahtevi z
  WHERE z.id = p_zahtev_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'zahtev_not_found');
  END IF;

  SELECT * INTO v_auth FROM public.v3_auth a WHERE a.id = v_zahtev.created_by;
  v_auth_found := FOUND;

  IF v_auth_found THEN
    v_device_ok := coalesce(
      (btrim(coalesce(p_device_token, '')) <> '' AND p_device_token IN (
        v_auth.push_token, v_auth.push_token_2, v_auth.push_token_3, v_auth.push_token_hms, v_auth.push_token_hms_2, v_auth.push_token_hms_3))
      OR (btrim(coalesce(p_hardware_id, '')) <> '' AND p_hardware_id IN (
        v_auth.hardware_id, v_auth.hardware_id_2, v_auth.hardware_id_3))
      OR (btrim(coalesce(p_installation_id, '')) <> '' AND p_installation_id IN (
        v_auth.installation_id, v_auth.installation_id_2, v_auth.installation_id_3)),
      false
    );

    v_has_device_identity :=
      btrim(coalesce(v_auth.push_token, '')) <> ''
      OR btrim(coalesce(v_auth.push_token_2, '')) <> ''
      OR btrim(coalesce(v_auth.push_token_3, '')) <> ''
      OR btrim(coalesce(v_auth.push_token_hms, '')) <> ''
      OR btrim(coalesce(v_auth.push_token_hms_2, '')) <> ''
      OR btrim(coalesce(v_auth.push_token_hms_3, '')) <> ''
      OR btrim(coalesce(v_auth.hardware_id, '')) <> ''
      OR btrim(coalesce(v_auth.hardware_id_2, '')) <> ''
      OR btrim(coalesce(v_auth.hardware_id_3, '')) <> ''
      OR btrim(coalesce(v_auth.installation_id, '')) <> ''
      OR btrim(coalesce(v_auth.installation_id_2, '')) <> ''
      OR btrim(coalesce(v_auth.installation_id_3, '')) <> '';

    IF v_has_device_identity AND NOT v_device_ok THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'unauthorized');
    END IF;
  END IF;

  v_status := lower(btrim(coalesce(v_zahtev.status, '')));
  v_is_mesto := coalesce(v_zahtev.mesto_ponuda, false) AND v_status = 'odbijeno';
  -- Upgrade ponuda: odobren zahtev (drugi termin) sa mesto_ponuda flagom.
  v_is_upgrade := coalesce(v_zahtev.mesto_ponuda, false) AND v_status = 'odobreno';

  IF v_is_mesto OR v_is_upgrade THEN
    v_offer_kind := 'mesto_oslobodjeno';
  END IF;

  IF v_status <> 'alternativa' AND NOT v_is_mesto AND NOT v_is_upgrade THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'zahtev_not_in_alternativa', 'status', v_status);
  END IF;

  -- Inline expiry i za obicnu 'alternativa' ponudu — ne oslanjamo se samo na
  -- cron (expire_unanswered_alternativa_10m); zastarela ponuda se zatvara
  -- odmah, identicno cron putanji. alternativa_offered_at se ZADRZAVA kao
  -- marker "ponuda istekla" (decision trace na monitoring ekranima).
  IF v_status = 'alternativa'
     AND coalesce(v_zahtev.alternativa_offered_at, v_zahtev.updated_at) <= now() - interval '10 minutes' THEN
    UPDATE public.v3_zahtevi
    SET status = 'odbijeno',
        alternativa_pre_at = null,
        alternativa_posle_at = null,
        updated_at = now()
    WHERE id = v_zahtev.id;

    RETURN jsonb_build_object('ok', false, 'reason', 'offer_expired', 'offer_kind', 'alternativa');
  END IF;

  IF (v_is_mesto OR v_is_upgrade)
     AND coalesce(v_zahtev.mesto_ponuda_at, v_zahtev.updated_at) <= now() - interval '10 minutes' THEN
    -- Expired (cooldown), ne odbijena — putnik se vraca u red posle 30 min.
    UPDATE public.v3_zahtevi
    SET mesto_ponuda = false,
        mesto_ponuda_expired_at = now(),
        mesto_ponuda_at = null,
        updated_at = now()
    WHERE id = v_zahtev.id;

    IF v_zahtev.datum IS NOT NULL
       AND btrim(coalesce(v_zahtev.grad, '')) <> ''
       AND v_zahtev.trazeni_polazak_at IS NOT NULL THEN
      BEGIN
        PERFORM public.fn_v3_offer_freed_seats(
          v_zahtev.datum,
          v_zahtev.grad::text,
          public.v3_norm_hhmm(v_zahtev.trazeni_polazak_at::text)
        );
      EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'fn_v3_alternativa_action offer next: %', SQLERRM;
      END;
    END IF;

    RETURN jsonb_build_object('ok', false, 'reason', 'offer_expired', 'offer_kind', 'mesto_oslobodjeno');
  END IF;

  IF p_action = 'reject' THEN
    IF v_is_mesto OR v_is_upgrade THEN
      UPDATE public.v3_zahtevi
      SET mesto_ponuda = false,
          mesto_ponuda_odbijena = true,
          mesto_ponuda_at = null,
          updated_at = now(),
          updated_by = v_zahtev.created_by
      WHERE id = v_zahtev.id;

      IF v_zahtev.datum IS NOT NULL
         AND btrim(coalesce(v_zahtev.grad, '')) <> ''
         AND v_zahtev.trazeni_polazak_at IS NOT NULL THEN
        BEGIN
          PERFORM public.fn_v3_offer_freed_seats(
            v_zahtev.datum,
            v_zahtev.grad::text,
            public.v3_norm_hhmm(v_zahtev.trazeni_polazak_at::text)
          );
        EXCEPTION WHEN OTHERS THEN
          RAISE WARNING 'fn_v3_alternativa_action offer next: %', SQLERRM;
        END;
      END IF;

      RETURN jsonb_build_object('ok', true, 'action', 'reject', 'zahtev_id', v_zahtev.id, 'offer_kind', 'mesto_oslobodjeno');
    END IF;

    -- Putnik odbio ponudjenu alternativu: updated_by=created_by (pravi akter),
    -- alternativa_offered_at ostaje kao marker da je ponuda postojala.
    UPDATE public.v3_zahtevi
    SET status = 'odbijeno',
        alternativa_pre_at = null,
        alternativa_posle_at = null,
        updated_at = now(),
        updated_by = v_zahtev.created_by
    WHERE id = v_zahtev.id;

    RETURN jsonb_build_object('ok', true, 'action', 'reject', 'zahtev_id', v_zahtev.id);
  END IF;

  v_selected := CASE
    WHEN v_is_mesto OR v_is_upgrade THEN public.v3_norm_hhmm(v_zahtev.trazeni_polazak_at::text)
    WHEN p_action = 'accept_pre' THEN public.v3_norm_hhmm(v_zahtev.alternativa_pre_at::text)
    ELSE public.v3_norm_hhmm(v_zahtev.alternativa_posle_at::text)
  END;

  IF v_selected = '' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'selected_alternativa_missing', 'action', p_action);
  END IF;

  -- Termin koji je vec prosao (po Beogradu) ne sme biti prihvacen — ista
  -- granica kao u fn_v3_offer_freed_seats. Ponuda se pritom zatvara:
  -- alternativa -> 'odbijeno' (kao expiry), mesto ponuda -> cisti se flag.
  v_now_bg := timezone('Europe/Belgrade', now());
  IF v_zahtev.datum IS NOT NULL
     AND (v_zahtev.datum::date < v_now_bg::date
          OR (v_zahtev.datum::date = v_now_bg::date
              AND v_selected <= to_char(v_now_bg, 'HH24:MI'))) THEN
    IF v_is_mesto OR v_is_upgrade THEN
      UPDATE public.v3_zahtevi
      SET mesto_ponuda = false, mesto_ponuda_expired_at = now(), mesto_ponuda_at = null, updated_at = now()
      WHERE id = v_zahtev.id;
    ELSIF v_status = 'alternativa' THEN
      UPDATE public.v3_zahtevi
      SET status = 'odbijeno',
          alternativa_pre_at = null,
          alternativa_posle_at = null,
          updated_at = now()
      WHERE id = v_zahtev.id;
    END IF;

    RETURN jsonb_build_object('ok', false, 'reason', 'selected_slot_past',
                              'selected_time', v_selected, 'offer_kind', v_offer_kind);
  END IF;

  v_is_posiljka := v_auth_found AND lower(btrim(coalesce(v_auth.tip, ''))) = 'posiljka';
  v_grad := upper(btrim(coalesce(v_zahtev.grad, '')));

  IF NOT v_is_posiljka THEN
    PERFORM 1
    FROM public.v3_kapacitet_slots ks
    WHERE upper(btrim(ks.grad)) = v_grad
      AND ks.datum = v_zahtev.datum
      AND public.v3_norm_hhmm(ks.vreme::text) = v_selected
    FOR UPDATE;

    SELECT COALESCE(MAX(ks.max_mesta), 0)
    INTO v_max
    FROM public.v3_kapacitet_slots ks
    WHERE upper(btrim(ks.grad)) = v_grad
      AND ks.datum = v_zahtev.datum
      AND public.v3_norm_hhmm(ks.vreme::text) = v_selected;

    IF v_max <= 0 THEN
      IF v_is_mesto OR v_is_upgrade THEN
        UPDATE public.v3_zahtevi
        SET mesto_ponuda = false, mesto_ponuda_expired_at = now(), mesto_ponuda_at = null, updated_at = now()
        WHERE id = v_zahtev.id;
      END IF;
      RETURN jsonb_build_object('ok', false, 'reason', 'no_capacity_slot', 'selected_time', v_selected,
                                'offer_kind', v_offer_kind);
    END IF;

    SELECT COUNT(*)::int
    INTO v_occupied
    FROM public.v3_operativna_nedelja o
    LEFT JOIN public.v3_auth a ON a.id = o.created_by
    WHERE o.datum = v_zahtev.datum
      AND upper(btrim(coalesce(o.grad, ''))) = v_grad
      AND public.v3_norm_hhmm(o.polazak_at::text) = v_selected
      AND o.otkazano_at IS NULL
      AND lower(btrim(coalesce(a.tip, ''))) <> 'posiljka';

    IF v_occupied >= v_max THEN
      IF v_is_mesto OR v_is_upgrade THEN
        UPDATE public.v3_zahtevi
        SET mesto_ponuda = false, mesto_ponuda_expired_at = now(), mesto_ponuda_at = null, updated_at = now()
        WHERE id = v_zahtev.id;
      END IF;
      RETURN jsonb_build_object('ok', false, 'reason', 'selected_slot_full', 'selected_time', v_selected,
                                'max_mesta', v_max, 'occupied', v_occupied,
                                'offer_kind', v_offer_kind);
    END IF;
  END IF;

  IF v_is_upgrade THEN
    -- polazak_at cast-ovati u text PRE coalesce — ''::time u parse-fazi pada.
    v_old_vreme := public.v3_norm_hhmm(coalesce(v_zahtev.polazak_at::text, ''));

    -- Premestanje je nemoguce kad je vožnja vec pripremljena: putnik ima
    -- dodelu za svoj termin ili je ciljni slot vec u v3_trenutna_dodela_slot.
    -- NAPOMENA: v3_trenutna_dodela.termin_id pokazuje na operativnu stavku
    -- (FK -> v3_operativna_nedelja.id), ne na zahtev — zato join kroz nju.
    IF EXISTS (
         SELECT 1
         FROM public.v3_trenutna_dodela d
         JOIN public.v3_operativna_nedelja o ON o.id = d.termin_id
         WHERE o.created_by = v_zahtev.created_by
           AND o.datum = v_zahtev.datum::date
           AND o.otkazano_at IS NULL
           AND upper(btrim(coalesce(o.grad, ''))) = v_grad
       )
       OR EXISTS (SELECT 1 FROM public.v3_trenutna_dodela_slot s
                  WHERE s.datum = v_zahtev.datum::date
                    AND upper(btrim(coalesce(s.grad, ''))) = v_grad
                    AND public.v3_norm_hhmm(s.vreme::text) = v_selected) THEN
      UPDATE public.v3_zahtevi
      SET mesto_ponuda = false, mesto_ponuda_expired_at = now(), mesto_ponuda_at = null, updated_at = now()
      WHERE id = v_zahtev.id;
      RETURN jsonb_build_object('ok', false, 'reason', 'upgrade_too_late', 'offer_kind', v_offer_kind);
    END IF;

    -- Aktivna operativna stavka mora postojati — ako je putniku vožnja u
    -- medjuvremenu otkazana, nemamo sta da pomeramo.
    IF NOT EXISTS (SELECT 1 FROM public.v3_operativna_nedelja o
                   WHERE o.created_by = v_zahtev.created_by
                     AND o.datum = v_zahtev.datum::date
                     AND upper(btrim(coalesce(o.grad, ''))) = v_grad
                     AND o.otkazano_at IS NULL) THEN
      UPDATE public.v3_zahtevi
      SET mesto_ponuda = false, mesto_ponuda_expired_at = now(), mesto_ponuda_at = null, updated_at = now()
      WHERE id = v_zahtev.id;
      RETURN jsonb_build_object('ok', false, 'reason', 'upgrade_operativna_missing', 'offer_kind', v_offer_kind);
    END IF;

    -- Status ostaje 'odobreno'; samo se termin pomera na oslobođeni (trazeni).
    -- Trigger transfer_to_operativna_nedelja pomera i operativnu stavku.
    UPDATE public.v3_zahtevi
    SET polazak_at = v_selected::time,
        mesto_ponuda = false,
        mesto_ponuda_at = null,
        mesto_ponuda_expired_at = null,
        updated_at = now(),
        updated_by = v_zahtev.created_by
    WHERE id = v_zahtev.id;

    -- Kaskada: staro mesto se oslobodilo — ponudi ga sledećem u redu.
    IF v_old_vreme <> '' AND v_old_vreme <> v_selected THEN
      BEGIN
        PERFORM public.fn_v3_offer_freed_seats(
          v_zahtev.datum::date,
          v_grad,
          v_old_vreme
        );
      EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'fn_v3_alternativa_action upgrade cascade: %', SQLERRM;
      END;
    END IF;

    RETURN jsonb_build_object('ok', true, 'action', p_action, 'zahtev_id', v_zahtev.id,
                              'selected_time', v_selected, 'previous_time', v_old_vreme,
                              'offer_kind', v_offer_kind);
  END IF;

  UPDATE public.v3_zahtevi
  SET status = 'odobreno',
      polazak_at = v_selected::time,
      alternativa_pre_at = null,
      alternativa_posle_at = null,
      alternativa_offered_at = null,
      mesto_ponuda = false,
      mesto_ponuda_at = null,
      mesto_ponuda_expired_at = null,
      updated_at = now(),
      updated_by = v_zahtev.created_by
  WHERE id = v_zahtev.id;

  RETURN jsonb_build_object('ok', true, 'action', p_action, 'zahtev_id', v_zahtev.id,
                            'selected_time', v_selected, 'offer_kind', v_offer_kind);
END;
$function$;

-- Cron expiry: zadrzati alternativa_offered_at kao marker "ponuda je
-- istekla" — bez njega se ne razlikuje od direktnog cron-odbijenja.
CREATE OR REPLACE FUNCTION public.expire_unanswered_alternativa_10m()
 RETURNS TABLE(expired_count integer, log_message text)
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_count integer := 0;
BEGIN
  UPDATE public.v3_zahtevi z
  SET
    status = 'odbijeno',
    alternativa_pre_at = NULL,
    alternativa_posle_at = NULL,
    updated_at = now(),
    updated_by = '4feffa3a-8b4d-4e28-9b8b-c0af3c48ea4e'::uuid
  WHERE z.status = 'alternativa'
    AND COALESCE(z.alternativa_offered_at, z.updated_at) <= now() - interval '10 minutes';

  GET DIAGNOSTICS v_count = ROW_COUNT;

  RETURN QUERY
  SELECT v_count, format('Alternativa timeout: zatvoreno %s zahteva.', v_count);
END;
$function$;
