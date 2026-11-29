
-- ============ ENUMS ============
CREATE TYPE public.app_role AS ENUM ('admin','teacher','student');
CREATE TYPE public.plan_status AS ENUM ('draft','published','archived');
CREATE TYPE public.link_status AS ENUM ('active','paused','ended');

-- ============ updated_at helper ============
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END; $$;

-- ============ PROFILES ============
CREATE TABLE public.profiles (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  full_name text NOT NULL DEFAULT '' CHECK (char_length(full_name) <= 120),
  phone text CHECK (char_length(phone) <= 30),
  avatar_path text,
  birth_date date,
  terms_accepted_at timestamptz,
  photos_consent_at timestamptz,
  deletion_requested_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, UPDATE ON public.profiles TO authenticated;
GRANT ALL ON public.profiles TO service_role;
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_profiles_updated BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ============ USER ROLES ============
CREATE TABLE public.user_roles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role public.app_role NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, role)
);
CREATE INDEX user_roles_user_idx ON public.user_roles(user_id);
GRANT SELECT ON public.user_roles TO authenticated;
GRANT ALL ON public.user_roles TO service_role;
ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;

-- ============ TEACHERS / STUDENTS ============
CREATE TABLE public.teachers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id uuid NOT NULL UNIQUE REFERENCES public.profiles(id) ON DELETE CASCADE,
  bio text,
  cref text,
  specialties text[] NOT NULL DEFAULT '{}',
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, UPDATE ON public.teachers TO authenticated;
GRANT ALL ON public.teachers TO service_role;
ALTER TABLE public.teachers ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_teachers_updated BEFORE UPDATE ON public.teachers FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE public.students (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id uuid NOT NULL UNIQUE REFERENCES public.profiles(id) ON DELETE CASCADE,
  goal text,
  height_cm numeric(5,1) CHECK (height_cm IS NULL OR height_cm BETWEEN 50 AND 260),
  health_notes text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, UPDATE ON public.students TO authenticated;
GRANT ALL ON public.students TO service_role;
ALTER TABLE public.students ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_students_updated BEFORE UPDATE ON public.students FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE public.teacher_students (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  teacher_id uuid NOT NULL REFERENCES public.teachers(id) ON DELETE CASCADE,
  student_id uuid NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
  status public.link_status NOT NULL DEFAULT 'active',
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (teacher_id, student_id)
);
CREATE INDEX ts_teacher_idx ON public.teacher_students(teacher_id);
CREATE INDEX ts_student_idx ON public.teacher_students(student_id);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.teacher_students TO authenticated;
GRANT ALL ON public.teacher_students TO service_role;
ALTER TABLE public.teacher_students ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_ts_updated BEFORE UPDATE ON public.teacher_students FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ============ SECURITY DEFINER HELPERS ============
CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role public.app_role)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role)
$$;

CREATE OR REPLACE FUNCTION public.current_teacher_id()
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT t.id FROM public.teachers t
  WHERE t.profile_id = auth.uid() AND t.active
    AND public.has_role(auth.uid(), 'teacher')
$$;

CREATE OR REPLACE FUNCTION public.current_student_id()
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT s.id FROM public.students s WHERE s.profile_id = auth.uid()
$$;

CREATE OR REPLACE FUNCTION public.is_my_student(_student_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.teacher_students ts
    WHERE ts.student_id = _student_id AND ts.status = 'active'
      AND ts.teacher_id = public.current_teacher_id()
  )
$$;

-- are two profiles linked as teacher<->student (active)?
CREATE OR REPLACE FUNCTION public.profiles_linked(_a uuid, _b uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.teacher_students ts
    JOIN public.teachers t ON t.id = ts.teacher_id
    JOIN public.students s ON s.id = ts.student_id
    WHERE ts.status = 'active'
      AND ((t.profile_id = _a AND s.profile_id = _b) OR (t.profile_id = _b AND s.profile_id = _a))
  )
$$;

REVOKE EXECUTE ON FUNCTION public.has_role(uuid, public.app_role) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.current_teacher_id() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.current_student_id() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.is_my_student(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.profiles_linked(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_role(uuid, public.app_role) TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_teacher_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_student_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_my_student(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.profiles_linked(uuid, uuid) TO authenticated;

-- ============ POLICIES: profiles / roles / teachers / students / links ============
CREATE POLICY "profiles_select" ON public.profiles FOR SELECT TO authenticated
  USING (id = auth.uid() OR public.has_role(auth.uid(),'admin') OR public.profiles_linked(auth.uid(), id));
CREATE POLICY "profiles_update_own" ON public.profiles FOR UPDATE TO authenticated
  USING (id = auth.uid()) WITH CHECK (id = auth.uid());

CREATE POLICY "roles_select" ON public.user_roles FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.has_role(auth.uid(),'admin'));
-- no insert/update/delete policies: changes only via admin_set_role()

CREATE POLICY "teachers_select" ON public.teachers FOR SELECT TO authenticated
  USING (profile_id = auth.uid() OR public.has_role(auth.uid(),'admin') OR public.profiles_linked(auth.uid(), profile_id));
CREATE POLICY "teachers_update" ON public.teachers FOR UPDATE TO authenticated
  USING (profile_id = auth.uid() OR public.has_role(auth.uid(),'admin'))
  WITH CHECK (profile_id = auth.uid() OR public.has_role(auth.uid(),'admin'));

CREATE POLICY "students_select" ON public.students FOR SELECT TO authenticated
  USING (profile_id = auth.uid() OR public.has_role(auth.uid(),'admin') OR public.is_my_student(id));
CREATE POLICY "students_update" ON public.students FOR UPDATE TO authenticated
  USING (profile_id = auth.uid() OR public.has_role(auth.uid(),'admin'))
  WITH CHECK (profile_id = auth.uid() OR public.has_role(auth.uid(),'admin'));

CREATE POLICY "links_select" ON public.teacher_students FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(),'admin') OR teacher_id = public.current_teacher_id() OR student_id = public.current_student_id());
CREATE POLICY "links_admin_insert" ON public.teacher_students FOR INSERT TO authenticated
  WITH CHECK (public.has_role(auth.uid(),'admin'));
CREATE POLICY "links_admin_update" ON public.teacher_students FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(),'admin')) WITH CHECK (public.has_role(auth.uid(),'admin'));
CREATE POLICY "links_admin_delete" ON public.teacher_students FOR DELETE TO authenticated
  USING (public.has_role(auth.uid(),'admin'));

-- ============ SIGNUP TRIGGER (always student) ============
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, terms_accepted_at)
  VALUES (
    NEW.id,
    left(coalesce(NEW.raw_user_meta_data->>'full_name', ''), 120),
    CASE WHEN (NEW.raw_user_meta_data->>'accepted_terms') = 'true' THEN now() ELSE NULL END
  );
  INSERT INTO public.user_roles (user_id, role) VALUES (NEW.id, 'student');
  INSERT INTO public.students (profile_id) VALUES (NEW.id);
  RETURN NEW;
END; $$;
REVOKE EXECUTE ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER on_auth_user_created AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- ============ ADMIN RPCs ============
CREATE OR REPLACE FUNCTION public.admin_set_role(_user_id uuid, _role public.app_role, _grant boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin') THEN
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
REVOKE EXECUTE ON FUNCTION public.admin_set_role(uuid, public.app_role, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_set_role(uuid, public.app_role, boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_list_users()
RETURNS TABLE (id uuid, full_name text, email text, roles public.app_role[], created_at timestamptz, deletion_requested_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin') THEN
    RAISE EXCEPTION 'not authorized' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT p.id, p.full_name, u.email::text,
         coalesce(array_agg(r.role) FILTER (WHERE r.role IS NOT NULL), '{}'),
         p.created_at, p.deletion_requested_at
  FROM public.profiles p
  JOIN auth.users u ON u.id = p.id
  LEFT JOIN public.user_roles r ON r.user_id = p.id
  GROUP BY p.id, u.email
  ORDER BY p.created_at DESC;
END; $$;
REVOKE EXECUTE ON FUNCTION public.admin_list_users() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_list_users() TO authenticated;

-- ============ EXERCISES ============
CREATE TABLE public.exercise_categories (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL UNIQUE CHECK (char_length(name) BETWEEN 1 AND 60),
  description text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.exercise_categories TO authenticated;
GRANT ALL ON public.exercise_categories TO service_role;
ALTER TABLE public.exercise_categories ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_ec_updated BEFORE UPDATE ON public.exercise_categories FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE POLICY "ec_read" ON public.exercise_categories FOR SELECT TO authenticated USING (true);
CREATE POLICY "ec_admin_write" ON public.exercise_categories FOR ALL TO authenticated
  USING (public.has_role(auth.uid(),'admin')) WITH CHECK (public.has_role(auth.uid(),'admin'));

CREATE TABLE public.exercises (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  category_id uuid REFERENCES public.exercise_categories(id) ON DELETE SET NULL,
  created_by uuid REFERENCES public.teachers(id) ON DELETE SET NULL,
  name text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 120),
  description text,
  video_url text,
  equipment text,
  muscle_groups text[] NOT NULL DEFAULT '{}',
  is_public boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX exercises_category_idx ON public.exercises(category_id);
CREATE INDEX exercises_created_by_idx ON public.exercises(created_by);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.exercises TO authenticated;
GRANT ALL ON public.exercises TO service_role;
ALTER TABLE public.exercises ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_ex_updated BEFORE UPDATE ON public.exercises FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ============ WORKOUTS ============
CREATE TABLE public.workout_plans (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  teacher_id uuid NOT NULL REFERENCES public.teachers(id) ON DELETE CASCADE,
  student_id uuid NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
  name text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 120),
  goal text,
  status public.plan_status NOT NULL DEFAULT 'draft',
  starts_on date,
  ends_on date,
  published_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (ends_on IS NULL OR starts_on IS NULL OR ends_on >= starts_on)
);
CREATE INDEX wp_teacher_idx ON public.workout_plans(teacher_id);
CREATE INDEX wp_student_idx ON public.workout_plans(student_id, status);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.workout_plans TO authenticated;
GRANT ALL ON public.workout_plans TO service_role;
ALTER TABLE public.workout_plans ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_wp_updated BEFORE UPDATE ON public.workout_plans FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE public.workout_days (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  plan_id uuid NOT NULL REFERENCES public.workout_plans(id) ON DELETE CASCADE,
  day_order smallint NOT NULL CHECK (day_order BETWEEN 1 AND 14),
  name text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 80),
  notes text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (plan_id, day_order)
);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.workout_days TO authenticated;
GRANT ALL ON public.workout_days TO service_role;
ALTER TABLE public.workout_days ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_wd_updated BEFORE UPDATE ON public.workout_days FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE public.workout_exercises (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  day_id uuid NOT NULL REFERENCES public.workout_days(id) ON DELETE CASCADE,
  exercise_id uuid NOT NULL REFERENCES public.exercises(id) ON DELETE RESTRICT,
  position smallint NOT NULL CHECK (position >= 1),
  sets smallint NOT NULL DEFAULT 3 CHECK (sets BETWEEN 1 AND 20),
  reps text NOT NULL DEFAULT '10',
  load text,
  rest_seconds integer CHECK (rest_seconds IS NULL OR rest_seconds BETWEEN 0 AND 900),
  notes text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (day_id, position)
);
CREATE INDEX we_exercise_idx ON public.workout_exercises(exercise_id);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.workout_exercises TO authenticated;
GRANT ALL ON public.workout_exercises TO service_role;
ALTER TABLE public.workout_exercises ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_we_updated BEFORE UPDATE ON public.workout_exercises FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- plan access helpers
CREATE OR REPLACE FUNCTION public.can_manage_plan(_plan_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.workout_plans p
    WHERE p.id = _plan_id
      AND (public.has_role(auth.uid(),'admin')
           OR (p.teacher_id = public.current_teacher_id() AND public.is_my_student(p.student_id)))
  )
$$;
CREATE OR REPLACE FUNCTION public.can_view_plan(_plan_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT public.can_manage_plan(_plan_id) OR EXISTS (
    SELECT 1 FROM public.workout_plans p
    WHERE p.id = _plan_id AND p.status = 'published' AND p.student_id = public.current_student_id()
  )
$$;
CREATE OR REPLACE FUNCTION public.day_plan(_day_id uuid)
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT plan_id FROM public.workout_days WHERE id = _day_id
$$;
REVOKE EXECUTE ON FUNCTION public.can_manage_plan(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.can_view_plan(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.day_plan(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_plan(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.can_view_plan(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.day_plan(uuid) TO authenticated;

CREATE POLICY "wp_select" ON public.workout_plans FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(),'admin')
      OR (teacher_id = public.current_teacher_id() AND public.is_my_student(student_id))
      OR (status = 'published' AND student_id = public.current_student_id()));
CREATE POLICY "wp_insert" ON public.workout_plans FOR INSERT TO authenticated
  WITH CHECK (public.has_role(auth.uid(),'admin')
      OR (teacher_id = public.current_teacher_id() AND public.is_my_student(student_id)));
CREATE POLICY "wp_update" ON public.workout_plans FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(),'admin') OR (teacher_id = public.current_teacher_id() AND public.is_my_student(student_id)))
  WITH CHECK (public.has_role(auth.uid(),'admin') OR (teacher_id = public.current_teacher_id() AND public.is_my_student(student_id)));
CREATE POLICY "wp_delete" ON public.workout_plans FOR DELETE TO authenticated
  USING (public.has_role(auth.uid(),'admin') OR (teacher_id = public.current_teacher_id() AND public.is_my_student(student_id)));

CREATE POLICY "wd_select" ON public.workout_days FOR SELECT TO authenticated USING (public.can_view_plan(plan_id));
CREATE POLICY "wd_write" ON public.workout_days FOR ALL TO authenticated
  USING (public.can_manage_plan(plan_id)) WITH CHECK (public.can_manage_plan(plan_id));

CREATE POLICY "we_select" ON public.workout_exercises FOR SELECT TO authenticated USING (public.can_view_plan(public.day_plan(day_id)));
CREATE POLICY "we_write" ON public.workout_exercises FOR ALL TO authenticated
  USING (public.can_manage_plan(public.day_plan(day_id))) WITH CHECK (public.can_manage_plan(public.day_plan(day_id)));

-- exercise visibility (public, own, or used in a plan I can view)
CREATE POLICY "ex_select" ON public.exercises FOR SELECT TO authenticated
  USING (is_public OR created_by = public.current_teacher_id() OR public.has_role(auth.uid(),'admin')
         OR EXISTS (SELECT 1 FROM public.workout_exercises we WHERE we.exercise_id = exercises.id));
CREATE POLICY "ex_insert" ON public.exercises FOR INSERT TO authenticated
  WITH CHECK (public.has_role(auth.uid(),'admin') OR (created_by = public.current_teacher_id() AND NOT is_public));
CREATE POLICY "ex_update" ON public.exercises FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(),'admin') OR created_by = public.current_teacher_id())
  WITH CHECK (public.has_role(auth.uid(),'admin') OR (created_by = public.current_teacher_id() AND NOT is_public));
CREATE POLICY "ex_delete" ON public.exercises FOR DELETE TO authenticated
  USING (public.has_role(auth.uid(),'admin') OR created_by = public.current_teacher_id());

-- ============ SESSIONS / SETS ============
CREATE TABLE public.workout_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  student_id uuid NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
  plan_id uuid REFERENCES public.workout_plans(id) ON DELETE SET NULL,
  day_id uuid REFERENCES public.workout_days(id) ON DELETE SET NULL,
  started_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  perceived_effort smallint CHECK (perceived_effort IS NULL OR perceived_effort BETWEEN 1 AND 10),
  notes text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (finished_at IS NULL OR finished_at >= started_at)
);
CREATE INDEX wss_student_idx ON public.workout_sessions(student_id, started_at DESC);
CREATE INDEX wss_plan_idx ON public.workout_sessions(plan_id);
CREATE INDEX wss_day_idx ON public.workout_sessions(day_id);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.workout_sessions TO authenticated;
GRANT ALL ON public.workout_sessions TO service_role;
ALTER TABLE public.workout_sessions ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_wss_updated BEFORE UPDATE ON public.workout_sessions FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE POLICY "wss_select" ON public.workout_sessions FOR SELECT TO authenticated
  USING (student_id = public.current_student_id() OR public.is_my_student(student_id) OR public.has_role(auth.uid(),'admin'));
CREATE POLICY "wss_student_write" ON public.workout_sessions FOR ALL TO authenticated
  USING (student_id = public.current_student_id())
  WITH CHECK (student_id = public.current_student_id() AND (plan_id IS NULL OR public.can_view_plan(plan_id)));

CREATE TABLE public.workout_sets (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES public.workout_sessions(id) ON DELETE CASCADE,
  workout_exercise_id uuid REFERENCES public.workout_exercises(id) ON DELETE SET NULL,
  exercise_id uuid NOT NULL REFERENCES public.exercises(id) ON DELETE RESTRICT,
  set_number smallint NOT NULL CHECK (set_number BETWEEN 1 AND 50),
  reps smallint CHECK (reps IS NULL OR reps BETWEEN 0 AND 500),
  load_kg numeric(6,2) CHECK (load_kg IS NULL OR load_kg >= 0),
  completed boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX wset_session_idx ON public.workout_sets(session_id);
CREATE INDEX wset_we_idx ON public.workout_sets(workout_exercise_id);
CREATE INDEX wset_ex_idx ON public.workout_sets(exercise_id);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.workout_sets TO authenticated;
GRANT ALL ON public.workout_sets TO service_role;
ALTER TABLE public.workout_sets ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_wset_updated BEFORE UPDATE ON public.workout_sets FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE OR REPLACE FUNCTION public.session_student(_session_id uuid)
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT student_id FROM public.workout_sessions WHERE id = _session_id
$$;
REVOKE EXECUTE ON FUNCTION public.session_student(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.session_student(uuid) TO authenticated;
CREATE POLICY "wset_select" ON public.workout_sets FOR SELECT TO authenticated
  USING (public.session_student(session_id) = public.current_student_id()
      OR public.is_my_student(public.session_student(session_id))
      OR public.has_role(auth.uid(),'admin'));
CREATE POLICY "wset_student_write" ON public.workout_sets FOR ALL TO authenticated
  USING (public.session_student(session_id) = public.current_student_id())
  WITH CHECK (public.session_student(session_id) = public.current_student_id());

-- ============ BODY / PHOTOS ============
CREATE TABLE public.body_measurements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  student_id uuid NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
  recorded_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  measured_at date NOT NULL DEFAULT current_date,
  weight_kg numeric(5,2) CHECK (weight_kg IS NULL OR weight_kg BETWEEN 20 AND 400),
  body_fat_pct numeric(4,1) CHECK (body_fat_pct IS NULL OR body_fat_pct BETWEEN 1 AND 75),
  chest_cm numeric(5,1), waist_cm numeric(5,1), hip_cm numeric(5,1),
  arm_cm numeric(5,1), thigh_cm numeric(5,1),
  notes text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX bm_student_idx ON public.body_measurements(student_id, measured_at DESC);
CREATE INDEX bm_recorded_by_idx ON public.body_measurements(recorded_by);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.body_measurements TO authenticated;
GRANT ALL ON public.body_measurements TO service_role;
ALTER TABLE public.body_measurements ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_bm_updated BEFORE UPDATE ON public.body_measurements FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE POLICY "bm_select" ON public.body_measurements FOR SELECT TO authenticated
  USING (student_id = public.current_student_id() OR public.is_my_student(student_id));
CREATE POLICY "bm_write" ON public.body_measurements FOR ALL TO authenticated
  USING (student_id = public.current_student_id() OR public.is_my_student(student_id))
  WITH CHECK ((student_id = public.current_student_id() OR public.is_my_student(student_id)) AND recorded_by = auth.uid());

CREATE TABLE public.progress_photos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  student_id uuid NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
  storage_path text NOT NULL UNIQUE,
  pose text CHECK (pose IS NULL OR pose IN ('front','back','side_left','side_right','other')),
  taken_at date NOT NULL DEFAULT current_date,
  shared_with_teacher boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX pp_student_idx ON public.progress_photos(student_id, taken_at DESC);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.progress_photos TO authenticated;
GRANT ALL ON public.progress_photos TO service_role;
ALTER TABLE public.progress_photos ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_pp_updated BEFORE UPDATE ON public.progress_photos FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE POLICY "pp_select" ON public.progress_photos FOR SELECT TO authenticated
  USING (student_id = public.current_student_id() OR (shared_with_teacher AND public.is_my_student(student_id)));
CREATE POLICY "pp_student_write" ON public.progress_photos FOR ALL TO authenticated
  USING (student_id = public.current_student_id())
  WITH CHECK (student_id = public.current_student_id()
    AND split_part(storage_path, '/', 1) = auth.uid()::text
    AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = auth.uid() AND p.photos_consent_at IS NOT NULL));

-- ============ MESSAGES / NOTIFICATIONS ============
CREATE TABLE public.messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sender_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  recipient_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  body text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 4000),
  read_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (sender_id <> recipient_id)
);
CREATE INDEX msg_sender_idx ON public.messages(sender_id, created_at DESC);
CREATE INDEX msg_recipient_idx ON public.messages(recipient_id, created_at DESC);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.messages TO authenticated;
GRANT ALL ON public.messages TO service_role;
ALTER TABLE public.messages ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_msg_updated BEFORE UPDATE ON public.messages FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE POLICY "msg_select" ON public.messages FOR SELECT TO authenticated
  USING (sender_id = auth.uid() OR recipient_id = auth.uid());
CREATE POLICY "msg_insert" ON public.messages FOR INSERT TO authenticated
  WITH CHECK (sender_id = auth.uid() AND read_at IS NULL
    AND (public.profiles_linked(auth.uid(), recipient_id) OR public.has_role(auth.uid(),'admin')));
CREATE POLICY "msg_mark_read" ON public.messages FOR UPDATE TO authenticated
  USING (recipient_id = auth.uid()) WITH CHECK (recipient_id = auth.uid());
CREATE POLICY "msg_delete_own" ON public.messages FOR DELETE TO authenticated
  USING (sender_id = auth.uid());

CREATE TABLE public.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  type text NOT NULL DEFAULT 'info',
  title text NOT NULL CHECK (char_length(title) BETWEEN 1 AND 140),
  body text,
  link text,
  read_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX notif_user_idx ON public.notifications(user_id, created_at DESC);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.notifications TO authenticated;
GRANT ALL ON public.notifications TO service_role;
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_notif_updated BEFORE UPDATE ON public.notifications FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE POLICY "notif_select_own" ON public.notifications FOR SELECT TO authenticated USING (user_id = auth.uid());
CREATE POLICY "notif_update_own" ON public.notifications FOR UPDATE TO authenticated
  USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());
CREATE POLICY "notif_delete_own" ON public.notifications FOR DELETE TO authenticated USING (user_id = auth.uid());
CREATE POLICY "notif_admin_insert" ON public.notifications FOR INSERT TO authenticated
  WITH CHECK (public.has_role(auth.uid(),'admin'));

-- ============ ATTENDANCE ============
CREATE TABLE public.attendance (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  student_id uuid NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
  teacher_id uuid REFERENCES public.teachers(id) ON DELETE SET NULL,
  attended_on date NOT NULL DEFAULT current_date,
  check_in_at timestamptz NOT NULL DEFAULT now(),
  source text NOT NULL DEFAULT 'manual' CHECK (source IN ('manual','teacher','qr','integration')),
  notes text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (student_id, attended_on)
);
CREATE INDEX att_teacher_idx ON public.attendance(teacher_id);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.attendance TO authenticated;
GRANT ALL ON public.attendance TO service_role;
ALTER TABLE public.attendance ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_att_updated BEFORE UPDATE ON public.attendance FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE POLICY "att_select" ON public.attendance FOR SELECT TO authenticated
  USING (student_id = public.current_student_id() OR public.is_my_student(student_id) OR public.has_role(auth.uid(),'admin'));
CREATE POLICY "att_student_checkin" ON public.attendance FOR INSERT TO authenticated
  WITH CHECK (student_id = public.current_student_id() AND source = 'manual' AND teacher_id IS NULL);
CREATE POLICY "att_teacher_write" ON public.attendance FOR ALL TO authenticated
  USING (public.is_my_student(student_id))
  WITH CHECK (public.is_my_student(student_id) AND teacher_id = public.current_teacher_id());

-- ============ SUBSCRIPTIONS (prepared, no payments yet) ============
CREATE TABLE public.subscriptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  student_id uuid NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
  plan_name text NOT NULL,
  status text NOT NULL DEFAULT 'inactive' CHECK (status IN ('inactive','trialing','active','past_due','canceled')),
  provider text,
  provider_ref text,
  current_period_end timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX sub_student_idx ON public.subscriptions(student_id);
GRANT SELECT ON public.subscriptions TO authenticated;
GRANT ALL ON public.subscriptions TO service_role;
ALTER TABLE public.subscriptions ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_sub_updated BEFORE UPDATE ON public.subscriptions FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE POLICY "sub_select" ON public.subscriptions FOR SELECT TO authenticated
  USING (student_id = public.current_student_id() OR public.has_role(auth.uid(),'admin'));
-- writes only via service_role (future payment webhook)

-- ============ SYSTEM SETTINGS ============
CREATE TABLE public.system_settings (
  key text PRIMARY KEY CHECK (key ~ '^[a-z0-9_.]{1,80}$'),
  value jsonb NOT NULL DEFAULT '{}'::jsonb,
  description text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.system_settings TO authenticated;
GRANT ALL ON public.system_settings TO service_role;
ALTER TABLE public.system_settings ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_ss_updated BEFORE UPDATE ON public.system_settings FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE POLICY "ss_admin_all" ON public.system_settings FOR ALL TO authenticated
  USING (public.has_role(auth.uid(),'admin')) WITH CHECK (public.has_role(auth.uid(),'admin'));

-- ============ REFERENCE DATA ============
INSERT INTO public.exercise_categories (name) VALUES
  ('Peito'),('Costas'),('Ombros'),('Bíceps'),('Tríceps'),('Pernas'),('Glúteos'),('Abdômen'),('Cardio'),('Mobilidade');
