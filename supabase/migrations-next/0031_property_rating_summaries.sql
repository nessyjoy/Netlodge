-- ============================================================================
-- Netlodge 0031: Public property rating summaries
-- Purpose: maintain a denormalized aggregate of published reviews only.
-- Dependencies: reviews (0030), properties, set_updated_at().
-- Security: public may read aggregate scores; only the trigger owner can write.
-- Rollback: drop trigger/functions/table. Rebuild is possible from published
--           reviews, but the denormalized table will be lost.
-- ============================================================================

BEGIN;

CREATE TABLE public.property_rating_summaries (
  property_id uuid PRIMARY KEY REFERENCES public.properties(id) ON DELETE CASCADE,
  total_reviews integer NOT NULL DEFAULT 0 CHECK (total_reviews>=0),
  average_overall numeric(3,2),
  average_cleanliness numeric(3,2),
  average_location numeric(3,2),
  average_service numeric(3,2),
  average_value numeric(3,2),
  last_review_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT property_rating_summary_ranges CHECK (
    (average_overall IS NULL OR average_overall BETWEEN 1 AND 5)
    AND (average_cleanliness IS NULL OR average_cleanliness BETWEEN 1 AND 5)
    AND (average_location IS NULL OR average_location BETWEEN 1 AND 5)
    AND (average_service IS NULL OR average_service BETWEEN 1 AND 5)
    AND (average_value IS NULL OR average_value BETWEEN 1 AND 5)
  )
);

ALTER TABLE public.property_rating_summaries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.property_rating_summaries FORCE ROW LEVEL SECURITY;

CREATE POLICY property_rating_summaries_public_read
ON public.property_rating_summaries FOR SELECT TO anon,authenticated USING (true);

GRANT SELECT ON public.property_rating_summaries TO anon,authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER ON public.property_rating_summaries FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.refresh_property_rating_summary(p_property_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
BEGIN
  -- During a property cascade-delete the parent row is already gone; allow
  -- the summary's own ON DELETE CASCADE to remove the aggregate naturally.
  IF NOT EXISTS (SELECT 1 FROM public.properties WHERE id=p_property_id) THEN
    RETURN;
  END IF;

  INSERT INTO public.property_rating_summaries(
    property_id,total_reviews,average_overall,average_cleanliness,
    average_location,average_service,average_value,last_review_at,updated_at
  )
  SELECT p_property_id,count(*)::integer,round(avg(rating_overall)::numeric,2),
    round(avg(rating_cleanliness)::numeric,2),round(avg(rating_location)::numeric,2),
    round(avg(rating_service)::numeric,2),round(avg(rating_value)::numeric,2),
    max(created_at),now()
  FROM public.reviews
  WHERE property_id=p_property_id AND is_published
  HAVING count(*)>0
  ON CONFLICT(property_id) DO UPDATE SET
    total_reviews=EXCLUDED.total_reviews,
    average_overall=EXCLUDED.average_overall,
    average_cleanliness=EXCLUDED.average_cleanliness,
    average_location=EXCLUDED.average_location,
    average_service=EXCLUDED.average_service,
    average_value=EXCLUDED.average_value,
    last_review_at=EXCLUDED.last_review_at,
    updated_at=now();

  IF NOT EXISTS(SELECT 1 FROM public.reviews WHERE property_id=p_property_id AND is_published) THEN
    DELETE FROM public.property_rating_summaries WHERE property_id=p_property_id;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.sync_property_rating_summary_trigger()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    PERFORM public.refresh_property_rating_summary(OLD.property_id);
    RETURN OLD;
  ELSIF TG_OP='UPDATE' THEN
    IF OLD.property_id IS DISTINCT FROM NEW.property_id THEN
      PERFORM public.refresh_property_rating_summary(OLD.property_id);
    END IF;
    PERFORM public.refresh_property_rating_summary(NEW.property_id);
    RETURN NEW;
  ELSE
    PERFORM public.refresh_property_rating_summary(NEW.property_id);
    RETURN NEW;
  END IF;
END;
$$;

CREATE TRIGGER reviews_sync_property_rating_summary
AFTER INSERT OR UPDATE OF is_published,rating_overall,rating_cleanliness,rating_location,rating_service,rating_value,created_at OR DELETE
ON public.reviews FOR EACH ROW
EXECUTE FUNCTION public.sync_property_rating_summary_trigger();

-- Backfill from existing published reviews (safe on an empty new table).
INSERT INTO public.property_rating_summaries(
  property_id,total_reviews,average_overall,average_cleanliness,
  average_location,average_service,average_value,last_review_at
)
SELECT property_id,count(*)::integer,round(avg(rating_overall)::numeric,2),
  round(avg(rating_cleanliness)::numeric,2),round(avg(rating_location)::numeric,2),
  round(avg(rating_service)::numeric,2),round(avg(rating_value)::numeric,2),max(created_at)
FROM public.reviews WHERE is_published GROUP BY property_id
ON CONFLICT(property_id) DO UPDATE SET
  total_reviews=EXCLUDED.total_reviews,average_overall=EXCLUDED.average_overall,
  average_cleanliness=EXCLUDED.average_cleanliness,average_location=EXCLUDED.average_location,
  average_service=EXCLUDED.average_service,average_value=EXCLUDED.average_value,
  last_review_at=EXCLUDED.last_review_at,updated_at=now();

REVOKE ALL ON FUNCTION public.refresh_property_rating_summary(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.sync_property_rating_summary_trigger() FROM PUBLIC,anon,authenticated,service_role;

COMMIT;
