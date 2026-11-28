-- Transfer security hardening. Safe to re-run. Run in Supabase SQL Editor.
-- 1) approve/reject RPCs now require an admin (or service role)
-- 2) anon can no longer execute them
-- 3) only admins may UPDATE transfer rows directly
-- 4) external transfer bank details columns

ALTER TABLE public.transfers ADD COLUMN IF NOT EXISTS to_routing_number TEXT NOT NULL DEFAULT '';
ALTER TABLE public.transfers ADD COLUMN IF NOT EXISTS to_account_type   TEXT NOT NULL DEFAULT '';

-- True for a signed-in admin, or for the service role (server-side scripts)
CREATE OR REPLACE FUNCTION public.is_admin_or_service()
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER STABLE SET search_path = public AS $$
  SELECT COALESCE(auth.role(), '') = 'service_role' OR public.is_admin();
$$;

-- Approve a pending transfer atomically
CREATE OR REPLACE FUNCTION public.approve_transfer(
  p_transfer_id UUID,
  p_admin_id    UUID
)
RETURNS JSON LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_t           public.transfers%ROWTYPE;
  v_sender_bal  NUMERIC;
  v_recip_bal   NUMERIC;
BEGIN
  -- Only admins (or the service role, e.g. seed scripts) may approve
  IF NOT public.is_admin_or_service() THEN
    RETURN json_build_object('ok', false, 'error', 'Forbidden: admin access required.');
  END IF;
  p_admin_id := COALESCE(auth.uid(), p_admin_id);

  -- Lock and load the transfer row
  SELECT * INTO v_t
  FROM public.transfers
  WHERE id = p_transfer_id AND status = 'pending'
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('ok', false, 'error', 'Transfer not found or already processed.');
  END IF;

  -- Check sender's checking balance
  SELECT balance INTO v_sender_bal
  FROM public.accounts
  WHERE user_id = v_t.from_user_id AND type = 'checking'
  FOR UPDATE;

  IF v_sender_bal < v_t.amount THEN
    UPDATE public.transfers
    SET status = 'rejected',
        rejection_reason = 'Insufficient funds at time of processing.',
        processed_at = NOW(),
        approved_by  = p_admin_id
    WHERE id = p_transfer_id;

    INSERT INTO public.notifications (user_id, type, title, message) VALUES (
      v_t.from_user_id, 'error', 'Transfer Failed',
      'Your transfer of $' || v_t.amount || ' to ' || v_t.to_name ||
      ' was rejected: insufficient funds.'
    );
    RETURN json_build_object('ok', false, 'error', 'Insufficient funds.');
  END IF;

  -- Deduct from sender
  UPDATE public.accounts
  SET balance = balance - v_t.amount
  WHERE user_id = v_t.from_user_id AND type = 'checking'
  RETURNING balance INTO v_sender_bal;

  -- Credit recipient (internal transfers only)
  IF v_t.to_user_id IS NOT NULL THEN
    UPDATE public.accounts
    SET balance = balance + v_t.amount
    WHERE user_id = v_t.to_user_id AND type = 'checking'
    RETURNING balance INTO v_recip_bal;
  END IF;

  -- Mark approved
  UPDATE public.transfers
  SET status       = 'approved',
      processed_at = NOW(),
      approved_by  = p_admin_id
  WHERE id = p_transfer_id;

  -- Debit transaction for sender
  INSERT INTO public.transactions
    (user_id, type, amount, balance_after, description, category, merchant, status, transfer_id)
  VALUES (
    v_t.from_user_id, 'debit', v_t.amount, v_sender_bal,
    'Transfer to ' || v_t.to_name,
    'Transfer', v_t.to_name, 'completed', p_transfer_id
  );

  -- Credit transaction for recipient
  IF v_t.to_user_id IS NOT NULL THEN
    INSERT INTO public.transactions
      (user_id, type, amount, balance_after, description, category, merchant, status, transfer_id)
    VALUES (
      v_t.to_user_id, 'credit', v_t.amount, v_recip_bal,
      'Transfer from ' || v_t.from_name,
      'Transfer', v_t.from_name, 'completed', p_transfer_id
    );
  END IF;

  -- Notify sender
  INSERT INTO public.notifications (user_id, type, title, message) VALUES (
    v_t.from_user_id, 'success', 'Transfer Approved',
    'Your transfer of $' || v_t.amount || ' to ' || v_t.to_name || ' has been approved.'
  );

  -- Notify recipient
  IF v_t.to_user_id IS NOT NULL THEN
    INSERT INTO public.notifications (user_id, type, title, message) VALUES (
      v_t.to_user_id, 'success', 'Funds Received',
      'You received $' || v_t.amount || ' from ' || v_t.from_name || '.'
    );
  END IF;

  RETURN json_build_object('ok', true);
END;
$$;

-- Reject a pending transfer
CREATE OR REPLACE FUNCTION public.reject_transfer(
  p_transfer_id UUID,
  p_admin_id    UUID,
  p_reason      TEXT DEFAULT 'Transfer rejected by compliance.'
)
RETURNS JSON LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_t public.transfers%ROWTYPE;
BEGIN
  -- Only admins (or the service role) may reject
  IF NOT public.is_admin_or_service() THEN
    RETURN json_build_object('ok', false, 'error', 'Forbidden: admin access required.');
  END IF;
  p_admin_id := COALESCE(auth.uid(), p_admin_id);

  SELECT * INTO v_t
  FROM public.transfers
  WHERE id = p_transfer_id AND status = 'pending'
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('ok', false, 'error', 'Transfer not found or already processed.');
  END IF;

  UPDATE public.transfers
  SET status           = 'rejected',
      rejection_reason = p_reason,
      processed_at     = NOW(),
      approved_by      = p_admin_id
  WHERE id = p_transfer_id;

  INSERT INTO public.notifications (user_id, type, title, message) VALUES (
    v_t.from_user_id, 'error', 'Transfer Rejected',
    'Your transfer of $' || v_t.amount || ' to ' || v_t.to_name ||
    ' was rejected. Reason: ' || p_reason
  );

  RETURN json_build_object('ok', true);
END;
$$;

-- Anonymous callers must never reach the transfer RPCs
REVOKE EXECUTE ON FUNCTION public.approve_transfer(UUID, UUID) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.reject_transfer(UUID, UUID, TEXT) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.approve_transfer(UUID, UUID) TO authenticated, service_role;
GRANT  EXECUTE ON FUNCTION public.reject_transfer(UUID, UUID, TEXT) TO authenticated, service_role;

DROP POLICY IF EXISTS "transfers_update_system" ON public.transfers;
DROP POLICY IF EXISTS "transfers_update_admin"  ON public.transfers;
CREATE POLICY "transfers_update_admin" ON public.transfers
  FOR UPDATE USING (public.is_admin());
