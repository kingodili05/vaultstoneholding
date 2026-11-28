-- Charge the transfer processing fee for real (0.1% on transfers >= $10,000).
-- Fee is set by a BEFORE INSERT trigger (client value ignored) and deducted in approve_transfer.
-- Already-pending transfers keep fee = 0. Safe to re-run. Run in Supabase SQL Editor.

ALTER TABLE public.transfers ADD COLUMN IF NOT EXISTS fee NUMERIC(15,2) NOT NULL DEFAULT 0 CHECK (fee >= 0);

-- Processing fee: 0.1% on transfers of $10,000 or more (keep in sync with dashboard.js)
CREATE OR REPLACE FUNCTION public.transfer_fee(p_amount NUMERIC)
RETURNS NUMERIC LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN p_amount >= 10000 THEN ROUND(p_amount * 0.001, 2) ELSE 0 END;
$$;

-- The fee is always computed server-side; a client-supplied value is ignored
CREATE OR REPLACE FUNCTION public.set_transfer_fee()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  NEW.fee := public.transfer_fee(NEW.amount);
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_transfers_set_fee ON public.transfers;
CREATE TRIGGER trg_transfers_set_fee
  BEFORE INSERT ON public.transfers
  FOR EACH ROW EXECUTE FUNCTION public.set_transfer_fee();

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

  IF v_sender_bal < v_t.amount + v_t.fee THEN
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

  -- Deduct amount + processing fee from sender
  UPDATE public.accounts
  SET balance = balance - (v_t.amount + v_t.fee)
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
    v_t.from_user_id, 'debit', v_t.amount, v_sender_bal + v_t.fee,
    'Transfer to ' || v_t.to_name,
    'Transfer', v_t.to_name, 'completed', p_transfer_id
  );

  -- Separate debit for the processing fee
  IF v_t.fee > 0 THEN
    INSERT INTO public.transactions
      (user_id, type, amount, balance_after, description, category, merchant, status, transfer_id)
    VALUES (
      v_t.from_user_id, 'debit', v_t.fee, v_sender_bal,
      'Processing fee: transfer to ' || v_t.to_name,
      'Fees', 'Vaultstone Bank', 'completed', p_transfer_id
    );
  END IF;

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
