-- Changing how a snack sale was paid, when that sale sits on a finished
-- session's bill, now also corrects the session's own cash/online amounts.
-- Before, only the snack row changed and the session history kept the old split.
-- Rule: change the bill as little as needed so the snack part is paid the way
-- the owner said. The snack row keeps the label only (amounts stay null), so
-- the same money is never counted twice.
create or replace function public.gz_set_payment_split(p_sale_id text, p_session_id text, p_cash numeric, p_online numeric)
 returns integer language plpgsql security definer set search_path to 'public' as $function$
declare
  n integer := 0;
  cash numeric := round(coalesce(p_cash,0));
  onl  numeric := round(coalesce(p_online,0));
  label text;
  v_sess text; v_total numeric; h record; bill numeric;
  old_c numeric; old_o numeric; new_c numeric; new_o numeric; who text;
begin
  if auth.uid() is null or not is_staff() then raise exception 'not signed in'; end if;
  if not is_owner() then raise exception 'only an owner can change how a bill was paid'; end if;
  if cash < 0 or onl < 0 then raise exception 'an amount cannot be negative'; end if;
  label := case when cash = 0 and onl = 0 then null when onl = 0 then 'cash' when cash = 0 then 'online' else 'split' end;

  if p_sale_id is not null then
    select gz_session_id, round(coalesce(total,0)) into v_sess, v_total from sales where id = p_sale_id and voided = false;
    if v_sess is not null and (cash > 0 or onl > 0) then
      select * into h from gz_history where id = v_sess and voided = false for update;
      if found and h.pay_method is not null then
        if cash + onl <> v_total then raise exception 'the cash and online amounts must add up to the snack total'; end if;
        bill := round(coalesce(h.revenue,0) + coalesce((select sum(s.total) from sales s where s.gz_session_id = v_sess and s.voided = false), 0));
        if h.cash_amount is not null or h.online_amount is not null then
          old_c := coalesce(h.cash_amount,0); old_o := coalesce(h.online_amount,0);
        else
          old_c := case when h.pay_method = 'cash' then bill else 0 end;
          old_o := case when h.pay_method = 'online' then bill else 0 end;
        end if;
        new_c := greatest(cash, least(old_c, bill - onl));
        new_o := bill - new_c;
        if new_c is distinct from h.cash_amount or new_o is distinct from h.online_amount then
          select name into who from profiles where id = auth.uid();
          update gz_history set
            pay_method = case when new_o = 0 then 'cash' when new_c = 0 then 'online' else 'split' end,
            cash_amount = new_c, online_amount = new_o,
            edits = coalesce(edits, '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
              'at', floor(extract(epoch from now()) * 1000), 'by', coalesce(who, 'owner'),
              'changes', jsonb_build_array(
                jsonb_build_object('field', 'Cash taken',   'from', 'Rs. ' || old_c, 'to', 'Rs. ' || new_c),
                jsonb_build_object('field', 'Online taken', 'from', 'Rs. ' || old_o, 'to', 'Rs. ' || new_o || ' (snacks set to ' || label || ' on the Snacks page)'))))
          where id = v_sess;
        end if;
        update sales set pay_method = label, cash_amount = null, online_amount = null where id = p_sale_id and voided = false;
        get diagnostics n = row_count;
        return n;
      end if;
    end if;
    update sales set pay_method = label, cash_amount = cash, online_amount = onl where id = p_sale_id and voided = false;
    get diagnostics n = row_count;
    return n;
  end if;

  if p_session_id is not null then
    update gz_history set pay_method = label, cash_amount = cash, online_amount = onl where id = p_session_id and voided = false;
    get diagnostics n = row_count;
    -- The snacks on that customer's tab were settled with the same bill, so they
    -- carry the same label. Their AMOUNTS stay null on purpose: the session row
    -- already holds the whole bill.
    update sales set pay_method = label, cash_amount = null, online_amount = null where gz_session_id = p_session_id and voided = false;
    return n;
  end if;
  return 0;
end;
$function$;
