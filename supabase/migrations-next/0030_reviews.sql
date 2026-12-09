-- ============================================================================
-- Netlodge 0030: Guest reviews and moderation
-- Purpose: one verified-stay review per booking, guest editing before publish,
--          operator replies, and platform-admin moderation.
-- Dependencies: bookings (checked_out is the terminal stay state), properties,
--               profiles/auth.users, is_active_account(), has_property_permission(),
--               is_platform_admin().
-- Assumptions: the live booking status constraint has no 'completed' state;
--              checked_out is therefore the sole review-eligible state.
-- Rollback: remove triggers/functions/table. Export review content beforehand.
-- ============================================================================

BEGIN;

CREATE TABLE public.reviews (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  property_id uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  booking_id uuid NOT NULL UNIQUE REFERENCES public.bookings(id) ON DELETE CASCADE,
  guest_user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  rating_overall smallint NOT NULL CHECK (rating_overall BETWEEN 1 AND 5),
  rating_cleanliness smallint CHECK (rating_cleanliness BETWEEN 1 AND 5),
  rating_location smallint CHECK (rating_location BETWEEN 1 AND 5),
  rating_service smallint CHECK (rating_service BETWEEN 1 AND 5),
  rating_value smallint CHECK (rating_value BETWEEN 1 AND 5),
  title text CHECK (title IS NULL OR char_length(title)<=160),
  body text CHECK (body IS NULL OR char_length(body)<=5000),
  is_published boolean NOT NULL DEFAULT false,
  published_at timestamptz,
  operator_reply text CHECK (operator_reply IS NULL OR char_length(operator_reply)<=5000),
  operator_replied_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT reviews_publish_consistency CHECK (
    (is_published AND published_at IS NOT NULL) OR (NOT is_published AND published_at IS NULL)
  ),
  CONSTRAINT reviews_reply_consistency CHECK (
    (operator_reply IS NULL AND operator_replied_at IS NULL)
    OR (operator_reply IS NOT NULL AND operator_replied_at IS NOT NULL)
  )
);

CREATE INDEX reviews_property_published_created_idx ON public.reviews(property_id,created_at DESC) WHERE is_published;
CREATE INDEX reviews_guest_created_idx ON public.reviews(guest_user_id,created_at DESC) WHERE guest_user_id IS NOT NULL;
CREATE INDEX reviews_org_idx ON public.reviews(organization_id,created_at DESC);

CREATE TRIGGER reviews_updated_at
BEFORE UPDATE ON public.reviews FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

ALTER TABLE public.reviews ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reviews FORCE ROW LEVEL SECURITY;

CREATE POLICY reviews_public_published_select
ON public.reviews FOR SELECT TO anon,authenticated USING (is_published=true);

CREATE POLICY reviews_guest_own_select
ON public.reviews FOR SELECT TO authenticated
USING (guest_user_id=(SELECT auth.uid()) AND public.is_active_account((SELECT auth.uid())));

CREATE POLICY reviews_staff_select
ON public.reviews FOR SELECT TO authenticated
USING (
  public.is_active_account((SELECT auth.uid()))
  AND (
    public.has_property_permission(property_id,'manage_property_settings')
    OR public.has_property_permission(property_id,'manage_reservations')
    OR public.is_platform_admin()
  )
);

REVOKE ALL ON TABLE public.reviews FROM PUBLIC,anon,authenticated;
GRANT SELECT (id,property_id,rating_overall,rating_cleanliness,rating_location,rating_service,rating_value,title,body,is_published,published_at,operator_reply,operator_replied_at,created_at,updated_at)
ON public.reviews TO anon,authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER ON public.reviews FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.create_review(
  p_booking_id uuid,p_rating_overall smallint,p_rating_cleanliness smallint DEFAULT NULL,
  p_rating_location smallint DEFAULT NULL,p_rating_service smallint DEFAULT NULL,
  p_rating_value smallint DEFAULT NULL,p_title text DEFAULT NULL,p_body text DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_uid uuid:=auth.uid(); v_booking public.bookings%ROWTYPE; v_review uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_account(v_uid) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_booking FROM public.bookings WHERE id=p_booking_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'booking not found'; END IF;
  IF v_booking.guest_user_id IS DISTINCT FROM v_uid THEN RAISE EXCEPTION 'only the booking guest can review' USING ERRCODE='42501'; END IF;
  IF v_booking.status<>'checked_out' THEN RAISE EXCEPTION 'reviews are available only after checkout' USING ERRCODE='23514'; END IF;
  IF v_booking.property_id IS NULL OR v_booking.organization_id IS NULL THEN RAISE EXCEPTION 'booking has no active property association'; END IF;
  INSERT INTO public.reviews(property_id,organization_id,booking_id,guest_user_id,rating_overall,rating_cleanliness,rating_location,rating_service,rating_value,title,body)
  VALUES(v_booking.property_id,v_booking.organization_id,v_booking.id,v_uid,p_rating_overall,p_rating_cleanliness,p_rating_location,p_rating_service,p_rating_value,p_title,p_body)
  RETURNING id INTO v_review;
  RETURN v_review;
END;
$$;

CREATE OR REPLACE FUNCTION public.edit_own_review(
  p_review_id uuid,p_rating_overall smallint,p_rating_cleanliness smallint DEFAULT NULL,
  p_rating_location smallint DEFAULT NULL,p_rating_service smallint DEFAULT NULL,
  p_rating_value smallint DEFAULT NULL,p_title text DEFAULT NULL,p_body text DEFAULT NULL
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_row public.reviews%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_row FROM public.reviews WHERE id=p_review_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'review not found'; END IF;
  IF v_row.guest_user_id IS DISTINCT FROM auth.uid() OR v_row.is_published THEN RAISE EXCEPTION 'only your unpublished review can be edited' USING ERRCODE='42501'; END IF;
  UPDATE public.reviews SET rating_overall=p_rating_overall,rating_cleanliness=p_rating_cleanliness,
    rating_location=p_rating_location,rating_service=p_rating_service,rating_value=p_rating_value,title=p_title,body=p_body
  WHERE id=p_review_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.publish_review(p_review_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_row public.reviews%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) OR NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'active platform administrator required' USING ERRCODE='42501';
  END IF;
  SELECT * INTO v_row FROM public.reviews WHERE id=p_review_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'review not found'; END IF;
  IF v_row.is_published THEN RETURN; END IF;
  UPDATE public.reviews SET is_published=true,published_at=now() WHERE id=p_review_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.unpublish_review(p_review_id uuid,p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_row public.reviews%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) OR NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'active platform administrator required' USING ERRCODE='42501';
  END IF;
  IF p_reason IS NULL OR char_length(trim(p_reason))<5 THEN RAISE EXCEPTION 'moderation reason is required' USING ERRCODE='22023'; END IF;
  SELECT * INTO v_row FROM public.reviews WHERE id=p_review_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'review not found'; END IF;
  IF NOT v_row.is_published THEN RETURN; END IF;
  UPDATE public.reviews SET is_published=false,published_at=NULL WHERE id=p_review_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.reply_to_review(p_review_id uuid,p_reply text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_row public.reviews%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  IF p_reply IS NULL OR char_length(trim(p_reply))<2 OR char_length(p_reply)>5000 THEN RAISE EXCEPTION 'reply must contain 2 to 5000 characters' USING ERRCODE='22023'; END IF;
  SELECT * INTO v_row FROM public.reviews WHERE id=p_review_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'review not found'; END IF;
  IF NOT (public.has_property_permission(v_row.property_id,'manage_property_settings')
       OR public.has_property_permission(v_row.property_id,'manage_reservations')) THEN
    RAISE EXCEPTION 'property management permission required' USING ERRCODE='42501';
  END IF;
  UPDATE public.reviews SET operator_reply=p_reply,operator_replied_at=now() WHERE id=p_review_id;
END;
$$;

REVOKE ALL ON FUNCTION public.create_review(uuid,smallint,smallint,smallint,smallint,smallint,text,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.edit_own_review(uuid,smallint,smallint,smallint,smallint,smallint,text,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.publish_review(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.unpublish_review(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.reply_to_review(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.create_review(uuid,smallint,smallint,smallint,smallint,smallint,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.edit_own_review(uuid,smallint,smallint,smallint,smallint,smallint,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.publish_review(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.unpublish_review(uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.reply_to_review(uuid,text) TO authenticated;

COMMIT;
