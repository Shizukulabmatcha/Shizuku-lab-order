alter table public.store_settings
  add column if not exists matcha_credit_voucher_checkout_enabled boolean not null default true;

create table if not exists private.matcha_credit_voucher_delete_audit (
  id bigint generated always as identity primary key,
  voucher_id bigint not null,
  code text not null,
  original_amount numeric(10,2) not null,
  balance numeric(10,2) not null,
  claimed_phone text,
  expires_at timestamptz not null,
  voided_at timestamptz,
  deleted_by uuid,
  deleted_at timestamptz not null default now(),
  prior_admin_audit jsonb not null default '[]'::jsonb,
  prior_void_audit jsonb not null default '[]'::jsonb
);
revoke all on private.matcha_credit_voucher_delete_audit from public,anon,authenticated;

create or replace function public.lookup_shizuku_matcha_credit_voucher_balance(p_lookup text,p_market_code text)
returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  v_lookup text:=upper(btrim(coalesce(p_lookup,'')));
  v_digits text:=regexp_replace(coalesce(p_lookup,''),'\D','','g');
  v_phone text;
  v_type text;
  v_vouchers jsonb;
begin
  if upper(coalesce(p_market_code,''))<>'SG' then
    return jsonb_build_object('lookup_type','unavailable','vouchers','[]'::jsonb);
  end if;
  if v_lookup ~ '^MCV[A-F0-9]{10}$' then
    v_type:='voucher';
  else
    if length(v_digits)=10 and left(v_digits,2)='65' then v_digits:=right(v_digits,8); end if;
    if v_digits ~ '^[689][0-9]{7}$' then v_phone:=v_digits;v_type:='phone';
    else return jsonb_build_object('lookup_type','invalid','vouchers','[]'::jsonb); end if;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
      'code',case when v_type='phone' then left(v.code,3)||'••••••'||right(v.code,4) else v.code end,
      'balance',v.balance,
      'expiry_date',to_char(v.expires_at at time zone 'Asia/Singapore','DD Mon YYYY')
    ) order by v.expires_at,v.code),'[]'::jsonb)
    into v_vouchers
    from public.matcha_credit_vouchers v
    where v.market_code='SG' and v.balance>0 and v.voided_at is null and v.expires_at>now()
      and ((v_type='voucher' and v.code=v_lookup) or (v_type='phone' and v.claimed_phone=v_phone));
  return jsonb_build_object('lookup_type',v_type,'vouchers',v_vouchers);
end;
$function$;
revoke all on function public.lookup_shizuku_matcha_credit_voucher_balance(text,text) from public;
grant execute on function public.lookup_shizuku_matcha_credit_voucher_balance(text,text) to anon,authenticated;

create or replace function public.admin_delete_shizuku_matcha_credit_voucher(p_voucher_id bigint)
returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  v public.matcha_credit_vouchers%rowtype;
  v_admin jsonb;
  v_void jsonb;
begin
  if auth.uid() is null or not public.is_shizuku_admin() then raise exception 'Admin access required'; end if;
  select * into v from public.matcha_credit_vouchers where id=p_voucher_id for update;
  if not found then raise exception 'Credit voucher not found'; end if;
  if v.claimed_phone is not null or exists(select 1 from private.matcha_credit_voucher_redemptions r where r.voucher_id=v.id) then
    raise exception 'Only an unclaimed, unused credit voucher can be deleted';
  end if;

  select coalesce(jsonb_agg(to_jsonb(a) order by a.id),'[]'::jsonb) into v_admin
    from private.matcha_credit_voucher_admin_audit a where a.voucher_id=v.id;
  select coalesce(jsonb_agg(to_jsonb(a) order by a.id),'[]'::jsonb) into v_void
    from private.matcha_credit_voucher_void_audit a where a.voucher_id=v.id;
  insert into private.matcha_credit_voucher_delete_audit(
    voucher_id,code,original_amount,balance,claimed_phone,expires_at,voided_at,deleted_by,prior_admin_audit,prior_void_audit
  ) values(v.id,v.code,v.original_amount,v.balance,v.claimed_phone,v.expires_at,v.voided_at,auth.uid(),v_admin,v_void);
  delete from private.matcha_credit_voucher_admin_audit where voucher_id=v.id;
  delete from private.matcha_credit_voucher_void_audit where voucher_id=v.id;
  delete from public.matcha_credit_vouchers where id=v.id;
  return jsonb_build_object('id',v.id,'code',v.code,'status','deleted');
end;
$function$;
revoke all on function public.admin_delete_shizuku_matcha_credit_voucher(bigint) from public,anon;
grant execute on function public.admin_delete_shizuku_matcha_credit_voucher(bigint) to authenticated;

drop function if exists public.admin_void_shizuku_matcha_credit_voucher(bigint,text);
