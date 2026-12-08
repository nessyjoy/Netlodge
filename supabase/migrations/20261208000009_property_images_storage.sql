-- ============================================================================
-- Netlodge Migration 0009
-- Property images + storage buckets + storage access policies
-- ============================================================================
-- Purpose:
--   - property_images table (metadata for each image: path, caption, cover).
--   - 'property-images' storage bucket (PUBLIC) — marketplace listing images
--     served publicly to guests.
--   - 'property-documents' storage bucket (PRIVATE) — verification documents
--     (business licenses, tax certs, etc.) never publicly accessible; read
--     only via signed URLs.
--   - Storage policies that tie writes to property ownership via a path-based
--     helper, so only org members with manage_property_settings can upload.
--
--   Image storage path convention:
--     property-images/properties/<property_id>/<filename>
--     property-documents/properties/<property_id>/<filename>
--
-- Dependencies:
--   * 0005_properties_property_memberships.sql (has_org_permission,
--     current_user_property_org_id, current_user_is_org_member,
--     current_user_is_property_member)
--   * 0008_property_details_amenities_policies.sql (properties columns)
--
-- Rollback guidance:
--   DROP POLICY IF EXISTS property_images_select_visible ON public.property_images;
--   DROP POLICY IF EXISTS property_images_manage ON public.property_images;
--   DROP TABLE IF EXISTS public.property_images;
--   (Storage bucket + policies can be left; dropping them drops uploaded files.)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. property_images table
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.property_images (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  property_id  uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  storage_path text NOT NULL,
  caption      text,
  sort_order   int NOT NULL DEFAULT 0,
  is_cover     boolean NOT NULL DEFAULT false,
  uploaded_by  uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS property_images_property_idx
  ON public.property_images (property_id, sort_order);
CREATE UNIQUE INDEX IF NOT EXISTS property_images_cover_key
  ON public.property_images (property_id) WHERE is_cover;

DROP TRIGGER IF EXISTS property_images_set_updated_at ON public.property_images;
CREATE TRIGGER property_images_set_updated_at
  BEFORE UPDATE ON public.property_images
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. Storage buckets
-- ----------------------------------------------------------------------------
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES
  ('property-images', 'property-images', true, '10485760',
    ARRAY['image/jpeg','image/png','image/webp','image/avif'])
ON CONFLICT (id) DO NOTHING;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES
  ('property-documents', 'property-documents', false, '20971520',
    ARRAY['application/pdf','image/jpeg','image/png'])
ON CONFLICT (id) DO NOTHING;

-- ----------------------------------------------------------------------------
-- 3. Path-based ownership helper for storage policies
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.can_manage_property_storage_path(p_path text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
DECLARE
  v_property_id uuid;
  v_seg text[];
BEGIN
  IF auth.uid() IS NULL THEN RETURN FALSE; END IF;
  v_seg := string_to_array(p_path, '/');
  IF array_length(v_seg, 1) IS NULL OR array_length(v_seg, 1) < 2 THEN
    RETURN FALSE;
  END IF;
  IF v_seg[1] <> 'properties' THEN
    RETURN FALSE;
  END IF;
  BEGIN
    v_property_id := v_seg[2]::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RETURN FALSE;
  END;
  RETURN public.has_org_permission(
    public.current_user_property_org_id(v_property_id),
    'manage_property_settings'
  );
END;
$$;
REVOKE EXECUTE ON FUNCTION public.can_manage_property_storage_path(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.can_manage_property_storage_path(text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. Storage policies — property-images (public bucket)
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS "property-images public read" ON storage.objects;
CREATE POLICY "property-images public read"
  ON storage.objects FOR SELECT
  TO public
  USING (bucket_id = 'property-images');

DROP POLICY IF EXISTS "property-images managed write" ON storage.objects;
CREATE POLICY "property-images managed write"
  ON storage.objects FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'property-images'
    AND public.can_manage_property_storage_path(name)
  );

DROP POLICY IF EXISTS "property-images managed update" ON storage.objects;
CREATE POLICY "property-images managed update"
  ON storage.objects FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'property-images'
    AND public.can_manage_property_storage_path(name)
  )
  WITH CHECK (
    bucket_id = 'property-images'
    AND public.can_manage_property_storage_path(name)
  );

DROP POLICY IF EXISTS "property-images managed delete" ON storage.objects;
CREATE POLICY "property-images managed delete"
  ON storage.objects FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'property-images'
    AND public.can_manage_property_storage_path(name)
  );

-- ----------------------------------------------------------------------------
-- 5. Storage policies — property-documents (PRIVATE bucket)
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS "property-documents managed write" ON storage.objects;
CREATE POLICY "property-documents managed write"
  ON storage.objects FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'property-documents'
    AND public.can_manage_property_storage_path(name)
  );

DROP POLICY IF EXISTS "property-documents managed read" ON storage.objects;
CREATE POLICY "property-documents managed read"
  ON storage.objects FOR SELECT
  TO authenticated
  USING (
    bucket_id = 'property-documents'
    AND public.can_manage_property_storage_path(name)
  );

DROP POLICY IF EXISTS "property-documents managed delete" ON storage.objects;
CREATE POLICY "property-documents managed delete"
  ON storage.objects FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'property-documents'
    AND public.can_manage_property_storage_path(name)
  );

-- ----------------------------------------------------------------------------
-- 6. RLS — property_images
-- ----------------------------------------------------------------------------
ALTER TABLE public.property_images ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.property_images FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS property_images_select_visible ON public.property_images;
CREATE POLICY property_images_select_visible
  ON public.property_images
  FOR SELECT
  USING (
    public.current_user_is_org_member(public.current_user_property_org_id(property_id))
    OR public.current_user_is_property_member(property_id)
  );

DROP POLICY IF EXISTS property_images_manage ON public.property_images;
CREATE POLICY property_images_manage
  ON public.property_images
  FOR ALL
  USING (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'))
  WITH CHECK (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.property_images TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0009 property images + storage buckets + storage policies installed' AS migration;
