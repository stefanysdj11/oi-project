
CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon;
GRANT USAGE ON SCHEMA private TO authenticated, service_role;

ALTER FUNCTION public.has_role(uuid, public.app_role) SET SCHEMA private;
ALTER FUNCTION public.current_teacher_id() SET SCHEMA private;
ALTER FUNCTION public.current_student_id() SET SCHEMA private;
ALTER FUNCTION public.is_my_student(uuid) SET SCHEMA private;
ALTER FUNCTION public.profiles_linked(uuid, uuid) SET SCHEMA private;
ALTER FUNCTION public.can_manage_plan(uuid) SET SCHEMA private;
ALTER FUNCTION public.can_view_plan(uuid) SET SCHEMA private;
ALTER FUNCTION public.day_plan(uuid) SET SCHEMA private;
ALTER FUNCTION public.session_student(uuid) SET SCHEMA private;

-- functions' bodies use unqualified names; search_path must include private
ALTER FUNCTION private.has_role(uuid, public.app_role) SET search_path = public, private;
ALTER FUNCTION private.current_teacher_id() SET search_path = public, private;
ALTER FUNCTION private.current_student_id() SET search_path = public, private;
ALTER FUNCTION private.is_my_student(uuid) SET search_path = public, private;
ALTER FUNCTION private.profiles_linked(uuid, uuid) SET search_path = public, private;
ALTER FUNCTION private.can_manage_plan(uuid) SET search_path = public, private;
ALTER FUNCTION private.can_view_plan(uuid) SET search_path = public, private;
ALTER FUNCTION private.day_plan(uuid) SET search_path = public, private;
ALTER FUNCTION private.session_student(uuid) SET search_path = public, private;
ALTER FUNCTION public.admin_set_role(uuid, public.app_role, boolean) SET search_path = public, private;
ALTER FUNCTION public.admin_list_users() SET search_path = public, private;

-- Bodies referencing public.<helper> explicitly must be redefined
CREATE OR REPLACE FUNCTION private.current_teacher_id()
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, private AS $$
  SELECT t.id FROM public.teachers t
  WHERE t.profile_id = auth.uid() AND t.active AND private.has_role(auth.uid(), 'teacher')
$$;
CREATE OR REPLACE FUNCTION private.is_my_student(_student_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, private AS $$
  SELECT EXISTS (SELECT 1 FROM public.teacher_students ts
    WHERE ts.student_id = _student_id AND ts.status = 'active'
      AND ts.teacher_id = private.current_teacher_id())
$$;
CREATE OR REPLACE FUNCTION private.can_manage_plan(_plan_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, private AS $$
  SELECT EXISTS (SELECT 1 FROM public.workout_plans p WHERE p.id = _plan_id
    AND (private.has_role(auth.uid(),'admin')
         OR (p.teacher_id = private.current_teacher_id() AND private.is_my_student(p.student_id))))
$$;
CREATE OR REPLACE FUNCTION private.can_view_plan(_plan_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, private AS $$
  SELECT private.can_manage_plan(_plan_id) OR EXISTS (SELECT 1 FROM public.workout_plans p
    WHERE p.id = _plan_id AND p.status = 'published' AND p.student_id = private.current_student_id())
$$;
CREATE OR REPLACE FUNCTION public.admin_set_role(_user_id uuid, _role public.app_role, _grant boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $$
BEGIN
  IF NOT private.has_role(auth.uid(), 'admin') THEN
    RAISE EXCEPTION 'not authorized' USING ERRCODE = '42501';
  END IF;
  IF _grant THEN
    INSERT INTO public.user_roles (user_id, role) VALUES (_user_id, _role) ON CONFLICT DO NOTHING;
    IF _role = 'teacher' THEN
      INSERT INTO public.teachers (profile_id) VALUES (_user_id)
      ON CONFLICT (profile_id) DO UPDATE SET active = true;
    END IF;
  ELSE
    IF _role = 'admin' AND _user_id = auth.uid() THEN
      RAISE EXCEPTION 'cannot remove your own admin role';
    END IF;
    DELETE FROM public.user_roles WHERE user_id = _user_id AND role = _role;
    IF _role = 'teacher' THEN
      UPDATE public.teachers SET active = false WHERE profile_id = _user_id;
    END IF;
  END IF;
END; $$;
CREATE OR REPLACE FUNCTION public.admin_list_users()
RETURNS TABLE (id uuid, full_name text, email text, roles public.app_role[], created_at timestamptz, deletion_requested_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, private AS $$
BEGIN
  IF NOT private.has_role(auth.uid(), 'admin') THEN
    RAISE EXCEPTION 'not authorized' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT p.id, p.full_name, u.email::text,
         coalesce(array_agg(r.role) FILTER (WHERE r.role IS NOT NULL), '{}'),
         p.created_at, p.deletion_requested_at
  FROM public.profiles p JOIN auth.users u ON u.id = p.id
  LEFT JOIN public.user_roles r ON r.user_id = p.id
  GROUP BY p.id, u.email ORDER BY p.created_at DESC;
END; $$;

-- Read-only helper the app needs to know its own roles (no SECURITY DEFINER)
-- (app reads public.user_roles directly; RLS restricts to own rows)

-- ============ STORAGE POLICIES ============
CREATE POLICY "pp_obj_owner_select" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'progress-photos' AND (storage.foldername(name))[1] = auth.uid()::text);
CREATE POLICY "pp_obj_owner_insert" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'progress-photos' AND (storage.foldername(name))[1] = auth.uid()::text
    AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = auth.uid() AND p.photos_consent_at IS NOT NULL));
CREATE POLICY "pp_obj_owner_delete" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'progress-photos' AND (storage.foldername(name))[1] = auth.uid()::text);
CREATE POLICY "pp_obj_teacher_select" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'progress-photos' AND EXISTS (
    SELECT 1 FROM public.progress_photos ph
    WHERE ph.storage_path = storage.objects.name AND ph.shared_with_teacher
      AND private.is_my_student(ph.student_id)));

CREATE POLICY "pf_obj_owner_select" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'private-files' AND (storage.foldername(name))[1] = auth.uid()::text);
CREATE POLICY "pf_obj_owner_insert" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'private-files' AND (storage.foldername(name))[1] = auth.uid()::text);
CREATE POLICY "pf_obj_owner_update" ON storage.objects FOR UPDATE TO authenticated
  USING (bucket_id = 'private-files' AND (storage.foldername(name))[1] = auth.uid()::text)
  WITH CHECK (bucket_id = 'private-files' AND (storage.foldername(name))[1] = auth.uid()::text);
CREATE POLICY "pf_obj_owner_delete" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'private-files' AND (storage.foldername(name))[1] = auth.uid()::text);
