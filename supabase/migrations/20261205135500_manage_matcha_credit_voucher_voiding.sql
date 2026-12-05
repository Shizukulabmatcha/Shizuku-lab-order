-- Keep credit vouchers auditable when an unused voucher is cancelled.
alter table public.matcha_credit_vouchers
  add column if not exists voided_at timestamptz;

create table if not exists private.matcha_credit_voucher_void_audit (
  id bigint generated always as identity primary key,
  voucher_id bigint not null references public.matcha_credit_vouchers(id),
  code text not null,
  balance numeric(10,2) not null,
  claimed_phone text,
  changed_by uuid,
  reason text,
  created_at timestamptz not null default now()
);
revoke all on private.matcha_credit_voucher_void_audit from public,anon,authenticated;

-- Once voided, a voucher record is immutable and can never be redeemed again.
create or replace function private.prevent_matcha_credit_voucher_voided_update()
returns trigger language plpgsql set search_path = '' as $function$
begin
  if old.voided_at is not null then
    raise exception 'This credit voucher has been voided';
  end if;
  return new;
end;
$function$;
revoke all on function private.prevent_matcha_credit_voucher_voided_update() from public,anon,authenticated;
drop trigger if exists prevent_voided_matcha_credit_voucher_update on public.matcha_credit_vouchers;
create trigger prevent_voided_matcha_credit_voucher_update
  before update on public.matcha_credit_vouchers
  for each row execute function private.prevent_matcha_credit_voucher_voided_update();

create or replace function public.check_shizuku_matcha_credit_voucher(p_code text,p_phone text,p_market_code text)
returns jsonb language plpgsql security definer set search_path = '' as $function$
declare v_voucher public.matcha_credit_vouchers%rowtype;v_phone text:=private.shizuku_referral_phone(p_phone,p_market_code);
begin
  if auth.uid() is null then raise exception 'Sign in session required'; end if;
  if upper(coalesce(p_market_code,''))<>'SG' or v_phone is null then raise exception 'Enter a valid Singapore phone number'; end if;
  select * into v_voucher from public.matcha_credit_vouchers where code=upper(btrim(coalesce(p_code,''))) and market_code='SG';
  if not found or v_voucher.voided_at is not null or v_voucher.expires_at<=now() or v_voucher.balance<=0 then raise exception 'This credit voucher is unavailable or expired'; end if;
  if v_voucher.claimed_phone is not null and v_voucher.claimed_phone<>v_phone then raise exception 'This credit voucher is linked to another phone number'; end if;
  return jsonb_build_object('code',v_voucher.code,'balance',v_voucher.balance,'currency','SGD','expires_at',v_voucher.expires_at);
end;
$function$;
revoke all on function public.check_shizuku_matcha_credit_voucher(text,text,text) from public,anon;
grant execute on function public.check_shizuku_matcha_credit_voucher(text,text,text) to authenticated;

drop function if exists public.admin_list_shizuku_matcha_credit_vouchers();
create function public.admin_list_shizuku_matcha_credit_vouchers()
returns table(
  id bigint, code text, original_amount numeric, balance numeric, claimed_phone text,
  expires_at timestamptz, created_at timestamptz, total_redeemed numeric,
  redemptions jsonb, voided_at timestamptz
)
language plpgsql security definer set search_path = '' as $function$
begin
  if not public.is_shizuku_admin() then raise exception 'Admin access required'; end if;
  return query
    select v.id,v.code,v.original_amount,v.balance,v.claimed_phone,v.expires_at,v.created_at,
      (v.original_amount-v.balance)::numeric,
      coalesce((select jsonb_agg(jsonb_build_object(
        'order_id',r.order_id,'phone',r.phone,'amount',r.amount,'created_at',r.created_at
      ) order by r.created_at desc) from private.matcha_credit_voucher_redemptions r where r.voucher_id=v.id),'[]'::jsonb),
      v.voided_at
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
declare v public.matcha_credit_vouchers%rowtype;v_spent numeric;v_balance numeric;v_expiry timestamptz;
begin
  if not public.is_shizuku_admin() then raise exception 'Admin access required'; end if;
  if p_amount is null or p_amount<=0 or p_amount>1000 then raise exception 'Voucher amount must be above 0 and no more than 1,000'; end if;
  if p_expiry_date is null then raise exception 'Choose an expiry date'; end if;
  select * into v from public.matcha_credit_vouchers where id=p_voucher_id for update;
  if not found then raise exception 'Credit voucher not found'; end if;
  if v.voided_at is not null then raise exception 'This credit voucher has been voided'; end if;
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

create or replace function public.admin_void_shizuku_matcha_credit_voucher(p_voucher_id bigint,p_reason text default null)
returns jsonb language plpgsql security definer set search_path = '' as $function$
declare v public.matcha_credit_vouchers%rowtype;
begin
  if auth.uid() is null or not public.is_shizuku_admin() then raise exception 'Admin access required'; end if;
  select * into v from public.matcha_credit_vouchers where id=p_voucher_id for update;
  if not found then raise exception 'Credit voucher not found'; end if;
  if v.voided_at is not null then raise exception 'This credit voucher is already voided'; end if;
  if v.claimed_phone is not null or v.balance<>v.original_amount
     or exists(select 1 from private.matcha_credit_voucher_redemptions r where r.voucher_id=v.id) then
    raise exception 'Only an unclaimed, unused credit voucher can be voided';
  end if;
  update public.matcha_credit_vouchers set voided_at=now() where id=v.id;
  insert into private.matcha_credit_voucher_void_audit(voucher_id,code,balance,claimed_phone,changed_by,reason)
    values(v.id,v.code,v.balance,v.claimed_phone,auth.uid(),left(nullif(btrim(p_reason),''),300));
  return jsonb_build_object('id',v.id,'code',v.code,'status','voided');
end;
$function$;
revoke all on function public.admin_void_shizuku_matcha_credit_voucher(bigint,text) from public,anon;
grant execute on function public.admin_void_shizuku_matcha_credit_voucher(bigint,text) to authenticated;
