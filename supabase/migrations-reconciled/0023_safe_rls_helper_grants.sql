
GRANT EXECUTE ON FUNCTION public.current_user_is_org_member(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.current_user_is_property_member(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.has_org_permission(uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.has_property_permission(uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_platform_admin() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_platform_super_admin() TO anon, authenticated;
