-- Let users delete their own notifications, and admins view and delete any user's.
-- Safe to re-run.
DROP POLICY IF EXISTS "notif_select_admin" ON public.notifications;
DROP POLICY IF EXISTS "notif_delete_own_or_admin" ON public.notifications;

CREATE POLICY "notif_select_admin" ON public.notifications
  FOR SELECT USING (public.is_admin());

CREATE POLICY "notif_delete_own_or_admin" ON public.notifications
  FOR DELETE USING (user_id = auth.uid() OR public.is_admin());
