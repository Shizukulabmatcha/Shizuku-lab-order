-- Give admins durable visibility and editable face value/expiry for stored-value vouchers.
create table if not exists private.matcha_credit_voucher_admin_audit (
  id bigint generated always as identity primary key,
  voucher_id bigint not null references public.matcha_credit_vouchers(id),
  changed_by uuid,
  old_amount numeric(10,2) not null,
  new_amount numeric(10,2) not null,
  old_balance numeric(10,2) not null,
  new_balance numeric(10,2) not null,
  old_expires_at timestamptz not null,
  new_expires_at timestamptz not null,
  created_at timestamptz not null default now()
);
revoke all on private.matcha_credit_voucher_admin_audit from public,anon,authenticated;

create or replace function public.admin_list_shizuku_matcha_credit_vouchers()
returns table(
  id bigint,
  code text,
  original_amount numeric,
  balance numeric,
  claimed_phone text,
  expires_at timestamptz,
  created_at timestamptz,
  total_redeemed numeric,
  redemptions jsonb
)
language plpgsql security definer set search_path = '' as $function$
begin
  if not public.is_shizuku_admin() then raise exception 'Admin access required'; end if;
  return query
    select v.id,v.code,v.original_amount,v.balance,v.claimed_phone,v.expires_at,v.created_at,
      (v.original_amount-v.balance)::numeric,
      coalesce((select jsonb_agg(jsonb_build_object(
        'order_id',r.order_id,'phone',r.phone,'amount',r.amount,'created_at',r.created_at
      ) order by r.created_at desc) from private.matcha_credit_voucher_redemptions r where r.voucher_id=v.id),'[]'::jsonb)
    from public.matcha_credit_vouchers v
    order by v.created_at desc,v.id desc;
end;
$function$;
revoke all on function public.admin_list_shizuku_matcha_credit_vouchers() from public,anon;
grant execute on function public.admin_list_shizuku_matcha_credit_vouchers() to authenticated;

create or replace function public.admin_update_shizuku_matcha_credit_voucher(
  p_voucher_id bigint,p_amount numeric,p_expiry_date date
)
returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  v public.matcha_credit_vouchers%rowtype;
  v_spent numeric;
  v_balance numeric;
  v_expiry timestamptz;
begin
  if not public.is_shizuku_admin() then raise exception 'Admin access required'; end if;
  if p_amount is null or p_amount<=0 or p_amount>1000 then raise exception 'Voucher amount must be above 0 and no more than 1,000'; end if;
  if p_expiry_date is null then raise exception 'Choose an expiry date'; end if;
  select * into v from public.matcha_credit_vouchers where id=p_voucher_id for update;
  if not found then raise exception 'Credit voucher not found'; end if;
  v_spent:=v.original_amount-v.balance;
  if p_amount<v_spent then raise exception 'New amount cannot be lower than the credit already used (%).',to_char(v_spent,'FM999999990.00'); end if;
  v_balance:=p_amount-v_spent;
  v_expiry:=((p_expiry_date+1)::timestamp at time zone 'Asia/Singapore');
  update public.matcha_credit_vouchers
    set original_amount=p_amount,balance=v_balance,expires_at=v_expiry,
        redeemed_at=case when v_balance=0 then coalesce(redeemed_at,now()) else null end
    where id=p_voucher_id;
  insert into private.matcha_credit_voucher_admin_audit(
    voucher_id,changed_by,old_amount,new_amount,old_balance,new_balance,old_expires_at,new_expires_at
  ) values(p_voucher_id,auth.uid(),v.original_amount,p_amount,v.balance,v_balance,v.expires_at,v_expiry);
  return jsonb_build_object('id',p_voucher_id,'amount',p_amount,'balance',v_balance,'expires_at',v_expiry);
end;
$function$;
revoke all on function public.admin_update_shizuku_matcha_credit_voucher(bigint,numeric,date) from public,anon;
grant execute on function public.admin_update_shizuku_matcha_credit_voucher(bigint,numeric,date) to authenticated;
