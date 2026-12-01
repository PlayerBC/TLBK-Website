begin;
set local lock_timeout = '3s';

create table tlb.academy_batches (
  id uuid primary key default gen_random_uuid(),
  title text not null check (length(title) between 1 and 160),
  class_dates date[] not null check (cardinality(class_dates) between 1 and 366),
  fee_cents integer not null check (fee_cents between 1 and 999999999),
  deposit_cents integer not null check (deposit_cents between 0 and fee_cents),
  capacity integer not null check (capacity > 0)
);
create index academy_batches_first_day on tlb.academy_batches ((class_dates[1]));

create table tlb.academy_bookings (
  id uuid primary key default gen_random_uuid(),
  reference text not null unique,
  batch_id uuid not null references tlb.academy_batches(id),
  parent_name text not null check (length(parent_name) between 1 and 160),
  contacts jsonb not null,
  email text,
  newsletter_requested boolean not null default false,
  newsletter_applied_at timestamptz,
  children jsonb not null check (jsonb_typeof(children)='array' and jsonb_array_length(children) between 1 and 100),
  plan text not null check (plan in ('deposit','full')),
  payment_details jsonb not null,
  cancelled boolean not null default false,
  revision integer not null default 1,
  created_at timestamptz not null default now()
);
create index academy_bookings_batch on tlb.academy_bookings (batch_id);
create index academy_bookings_unclaimed_consent on tlb.academy_bookings(email)
  where newsletter_requested and newsletter_applied_at is null;

-- Guest families can confirm Academy marketing from their email without creating an account.
create table tlb.academy_booking_subscribers (
  id uuid primary key default gen_random_uuid(),
  email text not null unique,
  consented_at timestamptz not null default now(),
  unsubscribed_at timestamptz,
  unsubscribe_token text not null unique default encode(extensions.gen_random_bytes(32),'hex')
);
alter table tlb.academy_booking_subscribers enable row level security;
revoke all on tlb.academy_booking_subscribers from public,anon,authenticated,service_role;

create table tlb.academy_booking_payments (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references tlb.academy_bookings(id),
  stage text not null check (stage in ('deposit','balance','full','refund')),
  amount_cents bigint not null check (amount_cents <> 0 and ((stage='refund')=(amount_cents<0))),
  received_on date not null,
  method text not null check (length(method) between 1 and 100),
  reference text not null default '',
  recorded_by uuid not null references auth.users(id),
  recorded_at timestamptz not null default now()
);
create index academy_booking_payments_booking on tlb.academy_booking_payments(booking_id);

create table tlb.academy_booking_proofs (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references tlb.academy_bookings(id),
  path text not null unique,
  stage text not null check (stage in ('deposit','balance','full')),
  amount_cents bigint not null check (amount_cents>0),
  reference text not null default '',
  status text not null default 'pending' check (status in ('pending','approved','declined','superseded')),
  submitted_at timestamptz not null default now(),
  payment_id uuid unique references tlb.academy_booking_payments(id)
);
create unique index academy_booking_pending on tlb.academy_booking_proofs(booking_id) where status='pending';
create index academy_booking_proofs_booking on tlb.academy_booking_proofs(booking_id);

create table tlb.academy_booking_requests (
  id uuid primary key,
  actor uuid not null,
  fingerprint text not null,
  result jsonb
);
alter table tlb.academy_batches enable row level security;
alter table tlb.academy_bookings enable row level security;
alter table tlb.academy_booking_payments enable row level security;
alter table tlb.academy_booking_proofs enable row level security;
alter table tlb.academy_booking_requests enable row level security;
revoke all on tlb.academy_batches, tlb.academy_bookings, tlb.academy_booking_payments,
  tlb.academy_booking_proofs, tlb.academy_booking_requests from public,anon,authenticated,service_role;

create function tlb.academy_family_token(booking uuid) returns text
language sql stable security invoker set search_path='' as $$
  select encode(extensions.hmac('academy-family/v1/'||booking::text,token_key,'sha256'),'hex') from tlb.secrets where id
$$;

create function tlb.academy_booking_news_token(booking uuid,address text) returns text
language sql stable security invoker set search_path='' as $$
  select encode(extensions.hmac('academy-newsletter/v1/'||booking::text||'/'||address,token_key,'sha256'),'hex') from tlb.secrets where id
$$;

-- Derive the amount requested and both reporting views from the same posted transactions.
create view tlb.academy_booking_totals with (security_invoker=true) as
select v.*, case when cancelled then 0 when paid_cents>0 then fee_total-paid_cents
                 when plan='deposit' and deposit_total>0 then deposit_total else fee_total end as due_now,
       case when paid_cents>0 then 'balance' when plan='deposit' and deposit_total between 1 and fee_total-1 then 'deposit' else 'full' end as stage
from (
  select b.id,b.batch_id,b.plan,b.cancelled,jsonb_array_length(b.children) seats,
         batch.fee_cents::bigint*jsonb_array_length(b.children) fee_total,
         batch.deposit_cents::bigint*jsonb_array_length(b.children) deposit_total,
         coalesce(pay.paid,0)::bigint paid_cents
  from tlb.academy_bookings b join tlb.academy_batches batch on batch.id=b.batch_id
  left join lateral (select sum(p.amount_cents) paid from tlb.academy_booking_payments p where p.booking_id=b.id) pay on true
) v;
revoke all on tlb.academy_booking_totals from public,anon,authenticated,service_role;

create function tlb.academy_booking_detail(booking uuid, owner_view boolean) returns jsonb
language sql stable security invoker set search_path='' as $$
  select jsonb_build_object('id',b.id,'reference',b.reference,'batch_id',b.batch_id,'title',batch.title,
    'dates',batch.class_dates,'fee_cents',batch.fee_cents,'total_cents',t.fee_total,'deposit_cents',t.deposit_total,
    'paid_cents',t.paid_cents,'balance_cents',case when b.cancelled then 0 else t.fee_total-t.paid_cents end,
    'due_now',t.due_now,'stage',t.stage,'plan',b.plan,'cancelled',b.cancelled,'revision',b.revision,
    'children',(select jsonb_agg(case when owner_view then c else jsonb_build_object('name',c->>'name') end order by n)
                from jsonb_array_elements(b.children) with ordinality as child(c,n)),
    'status',case when b.cancelled then case when exists(select 1 from tlb.academy_booking_payments p where p.booking_id=b.id and p.stage='refund') then 'Refunded' else 'Cancelled' end
                  when pending.id is not null then 'Proof under review' when t.paid_cents=t.fee_total then 'Paid in full'
                  when t.paid_cents>0 then 'Partially paid' else 'Awaiting payment' end,
    'proof_pending',pending.id is not null,
    'proof_declined',coalesce((select p.status='declined' from tlb.academy_booking_proofs p where p.booking_id=b.id order by p.submitted_at desc,p.id limit 1),false))
    || b.payment_details
    || case when owner_view then jsonb_build_object('parent_name',b.parent_name,'contacts',b.contacts,
       'email',b.email,'newsletter_requested',b.newsletter_requested,'token',tlb.academy_family_token(b.id),
       'payments',coalesce((select jsonb_agg(to_jsonb(p)-'recorded_by' order by p.recorded_at,p.id)
                             from tlb.academy_booking_payments p where p.booking_id=b.id),'[]'),
       'proofs',coalesce((select jsonb_agg(to_jsonb(p) order by p.submitted_at desc,p.id)
                           from tlb.academy_booking_proofs p where p.booking_id=b.id),'[]'))
       else '{}'::jsonb end
  from tlb.academy_bookings b join tlb.academy_batches batch on batch.id=b.batch_id
  join tlb.academy_booking_totals t on t.id=b.id
  left join tlb.academy_booking_proofs pending on pending.booking_id=b.id and pending.status='pending'
  where b.id=booking
$$;

create function tlb.academy_check_seats(batch tlb.academy_batches, new_seats integer, confirmed integer) returns void
language plpgsql security invoker set search_path='' as $$
declare reserved integer;
begin
  -- The caller holds the destination batch row lock through reservation or transfer.
  select coalesce(sum(jsonb_array_length(children)),0) into reserved from tlb.academy_bookings where batch_id=batch.id and not cancelled;
  if reserved+new_seats>batch.capacity and confirmed is distinct from reserved then
    raise exception 'CAPACITY_CONFIRM|%|%|%',reserved,new_seats,batch.capacity using errcode='22023';
  end if;
end $$;

create function tlb.academy_apply_booking_consent(account uuid) returns void
language plpgsql security invoker set search_path='' as $$
declare address text; latest timestamptz;
begin
  select lower(btrim(email)) into address from auth.users where id=account and email_confirmed_at is not null;
  if address is null then return; end if;
  with claimed as (
    update tlb.academy_bookings set newsletter_applied_at=now()
    where email=address and newsletter_requested and newsletter_applied_at is null returning created_at
  ) select max(created_at) into latest from claimed;
  select greatest(latest,(select consented_at from tlb.academy_booking_subscribers where email=address and unsubscribed_at is null)) into latest;
  if latest is not null then
    insert into tlb.academy_newsletter_preferences(user_id,academy) values(account,true)
    on conflict(user_id) do update set academy=true,updated_at=now()
      where tlb.academy_newsletter_preferences.updated_at<=latest;
  end if;
end $$;

create function tlb.academy_booking_analytics(from_day date,to_day date,batch_filter uuid) returns jsonb
language sql stable security invoker set search_path='' as $$
  select coalesce(jsonb_agg(to_jsonb(x) order by x.first_day,x.title,x.id),'[]') from (
    select a.id,a.title,a.class_dates as dates,a.class_dates[1] first_day,a.capacity,a.fee_cents,a.deposit_cents,
      coalesce(r.reserved,0) reserved,coalesce(r.booked,0) booked_cents,coalesce(r.outstanding,0) outstanding_cents,
      coalesce(p.deposits,0) deposits_cents,coalesce(p.balances,0) balances_cents,coalesce(p.full_payments,0) full_cents,
      coalesce(p.refunds,0) refunds_cents,coalesce(p.net,0) net_cents
    from tlb.academy_batches a
    left join lateral (
      select sum(t.seats) reserved,sum(t.fee_total) booked,sum(t.fee_total-t.paid_cents) outstanding
      from tlb.academy_booking_totals t where t.batch_id=a.id and not t.cancelled
    ) r on true
    left join lateral (
      select sum(amount_cents) filter(where stage='deposit') deposits,sum(amount_cents) filter(where stage='balance') balances,
        sum(amount_cents) filter(where stage='full') full_payments,-sum(amount_cents) filter(where stage='refund') refunds,sum(amount_cents) net
      from tlb.academy_booking_payments payment join tlb.academy_bookings b on b.id=payment.booking_id where b.batch_id=a.id
    ) p on true
    where (from_day is null or a.class_dates[1]>=from_day) and (to_day is null or a.class_dates[1]<=to_day)
      and (batch_filter is null or a.id=batch_filter)
  ) x
$$;


create function tlb.academy_queue_booking_email(booking uuid, event text, event_id uuid, payment uuid default null)
returns void language plpgsql security invoker set search_path='' as $$
declare b tlb.academy_bookings; batch tlb.academy_batches; totals tlb.academy_booking_totals;
        receipt tlb.academy_booking_payments; headline text;
begin
  select * into strict b from tlb.academy_bookings where id=booking;
  if b.email is null then return; end if;
  select * into strict batch from tlb.academy_batches where id=b.batch_id;
  select * into strict totals from tlb.academy_booking_totals where id=booking;
  if payment is not null then select * into strict receipt from tlb.academy_booking_payments where id=payment and booking_id=booking; end if;
  headline:=case event when 'request' then 'Payment request for your class slots'
    when 'transferred' then 'Your new class slots are confirmed' when 'cancelled' then 'Your class booking was cancelled'
    when 'refund' then 'Your class refund was recorded' when 'secured' then 'Payment received · Your class slots are confirmed'
    when 'payment' then 'Your class balance payment is confirmed' end;
  perform tlb.require(headline is not null,'Unknown class email.');
  insert into tlb.outbox(event_key,event_type,to_email,subject,payload)
  values('academy-booking:'||event||':'||event_id,'academy_booking',b.email,headline||' · '||batch.title,
    jsonb_build_object('event_type','academy_booking','booking_event',event,'title',headline,'class_name',batch.title,
      'booking_id',b.id,'account_name',b.parent_name,'reference',b.reference,'dates',batch.class_dates,'cancelled',b.cancelled,
      'students',(select jsonb_agg(c->>'name' order by n) from jsonb_array_elements(b.children) with ordinality child(c,n)),
      'amount_cents',abs(receipt.amount_cents),'payment_stage',receipt.stage,'received_on',receipt.received_on,
      'paid_cents',totals.paid_cents,'balance_cents',case when b.cancelled then 0 else totals.fee_total-totals.paid_cents end,
      'due_now',totals.due_now,'stage',totals.stage,'url','https://thelittlebakerkitchen.com/academy/payment/#booking='||b.id||'&token='||tlb.academy_family_token(b.id)
        ||case when b.newsletter_requested and b.newsletter_applied_at is null then '&newsletter='||tlb.academy_booking_news_token(b.id,b.email) else '' end))
  on conflict(event_key) do nothing;
end $$;

create function tlb.academy_booking_write(action text, p jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  batch tlb.academy_batches; b tlb.academy_bookings; totals tlb.academy_booking_totals; proof tlb.academy_booking_proofs;
  receipt tlb.academy_booking_payments; dates date[]; students jsonb; contacts jsonb; contact_type text;
  address text; actor uuid:=auth.uid(); verified_account uuid; settings jsonb; bid uuid:=nullif(p->>'id','')::uuid;
  transfer_credit bigint; amount bigint; payment_day date; method text; pay_stage text;
  today date:=(now() at time zone 'Asia/Manila')::date;
begin
  if action='create_batch' then
    perform tlb.require(jsonb_typeof(p->'dates')='array','Choose the class dates.');
    select array_agg(distinct d::date order by d::date) into dates from jsonb_array_elements_text(p->'dates') d;
    perform tlb.require(cardinality(dates) between 1 and 366 and array_position(dates,null) is null
      and not exists(select 1 from unnest(dates) d where not isfinite(d)),'Choose the class dates.');
    insert into tlb.academy_batches(title,class_dates,fee_cents,deposit_cents,capacity)
    values(btrim(p->>'title'),dates,(p->>'fee_cents')::integer,(p->>'deposit_cents')::integer,(p->>'capacity')::integer) returning * into batch;
    return jsonb_build_object('id',batch.id);
  end if;
  if action='reserve' then
    select * into batch from tlb.academy_batches where id=(p->>'batch_id')::uuid for update;
    perform tlb.require(found,'Choose a class batch.');
    perform tlb.require(jsonb_typeof(p->'children')='array','Add each student.');
    perform tlb.require(jsonb_array_length(p->'children') between 1 and 100,'Add each student.');
    perform tlb.require(not exists(select 1 from jsonb_array_elements(p->'children') c where
      coalesce(length(btrim(c->>'name')),0) not between 1 and 160 or
      not coalesce((c->>'age') ~ '^[0-9]{1,3}$',false) or
      coalesce(length(btrim(c->>'allergies')),0) not between 1 and 2000),'Enter a name, age and allergy information for each student.');
    perform tlb.require(not exists(select 1 from jsonb_array_elements(p->'children') c where (c->>'age')::integer>120),'Enter a valid age.');
    select jsonb_agg(jsonb_build_object('name',btrim(c->>'name'),'age',(c->>'age')::integer,'allergies',btrim(c->>'allergies')) order by n)
      into students from jsonb_array_elements(p->'children') with ordinality child(c,n);
    contacts:='{}';
    foreach contact_type in array array['mobile','messenger','viber','instagram'] loop
      if nullif(btrim(p->'contacts'->>contact_type),'') is not null then
        perform tlb.require(length(btrim(p->'contacts'->>contact_type))<=300,'A contact detail is too long.');
        contacts:=contacts||jsonb_build_object(contact_type,btrim(p->'contacts'->>contact_type));
      end if;
    end loop;
    address:=nullif(lower(btrim(p->>'email')),'');
    perform tlb.require(address is null or (length(address)<=254 and address ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'),'Enter a valid parent email.');
    perform tlb.require(contacts<>'{}' or address is not null,'Enter a way to reach the parent.');
    perform tlb.require(address is not null or not coalesce((p->>'newsletter_requested')::boolean,false),'Enter the parent email for their newsletter request.');
    perform tlb.academy_check_seats(batch,jsonb_array_length(students),(p->>'confirmed_reserved')::integer);
    select data into settings from tlb.settings where id;
    bid:=gen_random_uuid();
    insert into tlb.academy_bookings(id,reference,batch_id,parent_name,contacts,email,newsletter_requested,children,plan,payment_details)
    values(bid,'AC-'||upper(substr(replace(bid::text,'-',''),1,12)),batch.id,btrim(p->>'parent_name'),contacts,address,
      coalesce((p->>'newsletter_requested')::boolean,false),students,p->>'plan',jsonb_build_object(
        'payment_options',tlb.active_payment_options(settings->'payment_options'),'payment_note',settings->>'payment_note',
        'payment_instructions',settings->>'payment_instructions')) returning * into b;
    if b.newsletter_requested then
      select id into verified_account from auth.users where lower(email)=address and email_confirmed_at is not null limit 1;
      if verified_account is not null then perform tlb.academy_apply_booking_consent(verified_account); end if;
    end if;
    perform tlb.academy_queue_booking_email(bid,'request',bid);
    perform tlb.academy_log('class_booking_reserved',bid,jsonb_build_object('batch_id',batch.id,'seats',jsonb_array_length(students)));
    return jsonb_build_object('id',bid);
  end if;

  select * into b from tlb.academy_bookings where id=bid for update;
  perform tlb.require(found and not b.cancelled,'This booking is no longer active.');
  perform tlb.require(b.revision=(p->>'revision')::integer,'This booking changed. Reopen it to see the latest balance.');
  select * into strict totals from tlb.academy_booking_totals where id=bid;
  select * into proof from tlb.academy_booking_proofs where booking_id=bid and status='pending';
  if action in ('approve','decline') then
    perform tlb.require(proof.id=(p->>'proof_id')::uuid,'This proof has already been reviewed. Reopen the booking.');
  end if;

  if action='decline' then
    update tlb.academy_booking_proofs set status='declined' where id=proof.id;
  elsif action='set_plan' then
    perform tlb.require(totals.paid_cents=0 and proof.id is null,'The payment request can be changed before payment or proof submission.');
    if b.plan=p->>'plan' then return jsonb_build_object('id',bid); end if;
    update tlb.academy_bookings set plan=p->>'plan' where id=bid;
  elsif action in ('record','approve') then
    perform tlb.require(totals.due_now>0,'This booking is paid in full.');
    if action='record' then
      perform tlb.require(proof.id is null,'Review the submitted proof before recording another payment.');
    else
      perform tlb.require(proof.amount_cents=totals.due_now and proof.stage=totals.stage,'The amount due has changed. Reopen this booking.');
    end if;
    amount:=totals.due_now; pay_stage:=totals.stage;
  elsif action='transfer' then
    perform tlb.require(b.batch_id<>(p->>'batch_id')::uuid,'Choose a different batch.');
    -- Serialize capacity confirmations across both batches, including transfers in opposite directions.
    perform 1 from tlb.academy_batches where id in (b.batch_id,(p->>'batch_id')::uuid) order by id for update;
    select * into batch from tlb.academy_batches where id=(p->>'batch_id')::uuid;
    perform tlb.require(found,'Choose the new batch.');
    perform tlb.academy_check_seats(batch,totals.seats,(p->>'confirmed_reserved')::integer);
    transfer_credit:=totals.paid_cents-batch.fee_cents::bigint*totals.seats;
    if transfer_credit>0 then
      perform tlb.require(transfer_credit=(p->>'refunded_cents')::bigint,'Confirm that you have returned the excess payment to the family.');
      amount:=-transfer_credit; pay_stage:='refund';
    end if;
    update tlb.academy_bookings set batch_id=batch.id where id=bid;
  elsif action='cancel' then
    if totals.paid_cents>0 then
      perform tlb.require(totals.paid_cents=(p->>'refunded_cents')::bigint,'Record the money returned to the family before cancelling.');
      amount:=-totals.paid_cents; pay_stage:='refund';
    end if;
    update tlb.academy_bookings set cancelled=true where id=bid;
  else
    raise exception 'Unknown booking action.';
  end if;

  if amount is not null then
    payment_day:=(p->>'received_on')::date;
    method:=btrim(p->>'method');
    perform tlb.require(payment_day is not null and isfinite(payment_day) and payment_day<=today,'Enter the actual date the money was received or refunded.');
    perform tlb.require(length(method) between 1 and 100,'Choose the payment method.');
    insert into tlb.academy_booking_payments(booking_id,stage,amount_cents,received_on,method,reference,recorded_by)
    values(bid,pay_stage,amount,payment_day,method,left(coalesce(nullif(btrim(p->>'reference'),''),proof.reference,''),200),actor) returning * into receipt;
  end if;
  if action='approve' then
    update tlb.academy_booking_proofs set status='approved',payment_id=receipt.id where id=proof.id;
  elsif action in ('transfer','cancel') then
    update tlb.academy_booking_proofs set status='superseded' where id=proof.id;
  end if;
  update tlb.academy_bookings set revision=revision+1 where id=bid;
  if action in ('transfer','cancel','record','approve','set_plan') and b.email is not null then
    update tlb.outbox set status='skipped',last_error='A newer booking update replaces this payment request.'
    where event_type='academy_booking' and payload->>'booking_id'=bid::text and payload->>'booking_event'='request'
      and status='pending' and attempts=0;
  end if;
  if receipt.id is not null then
    perform tlb.academy_queue_booking_email(bid,case when pay_stage='refund' then 'refund'
      when totals.paid_cents=0 then 'secured' else 'payment' end,receipt.id,receipt.id);
  end if;
  if action in ('transfer','set_plan') or (action='cancel' and receipt.id is null) then
    perform tlb.academy_queue_booking_email(bid,case when action='cancel' then 'cancelled'
      when action='transfer' and totals.paid_cents>0 then 'transferred' else 'request' end,(p->>'request_id')::uuid);
  end if;
  perform tlb.academy_log('class_booking_'||action,bid,jsonb_strip_nulls(jsonb_build_object('from_batch',b.batch_id,'to_batch',batch.id,'payment_id',receipt.id)));
  return jsonb_build_object('id',bid);
end $$;


create function public.academy_booking_api(p_action text,p_payload jsonb default '{}') returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  bid uuid; key uuid; hashed text; saved tlb.academy_booking_requests; result jsonb; written jsonb;
  from_day date; to_day date; family tlb.academy_bookings; verified_account uuid; newsletter_available boolean;
begin
  perform tlb.require(jsonb_typeof(p_payload)='object' and octet_length(p_payload::text)<=250000,'The booking form is too large.');
  if p_action in ('family','confirm_newsletter') then
    bid:=(p_payload->>'id')::uuid;
    perform tlb.require(tlb.academy_family_token(bid)=p_payload->>'token','This family link is invalid.');
    result:=tlb.academy_booking_detail(bid,false);
    perform tlb.require(result is not null,'This family link is invalid.');
    if not p_payload ? 'newsletter' then
      perform tlb.require(p_action='family','Open the newsletter confirmation from your email.');
      return result;
    end if;
    if p_action='confirm_newsletter' then select * into family from tlb.academy_bookings where id=bid for update;
    else select * into family from tlb.academy_bookings where id=bid; end if;
    newsletter_available:=coalesce(family.newsletter_requested and family.newsletter_applied_at is null and
      tlb.academy_booking_news_token(bid,family.email)=p_payload->>'newsletter',false);
    if p_action='family' then return result||jsonb_build_object('newsletter_available',newsletter_available); end if;
    perform tlb.require(newsletter_available,'This newsletter request has ended. Refresh your family booking.');
    select id into verified_account from auth.users where lower(email)=family.email and email_confirmed_at is not null limit 1;
    if verified_account is not null then
      perform tlb.academy_apply_booking_consent(verified_account);
      perform tlb.require(exists(select 1 from tlb.academy_newsletter_preferences where user_id=verified_account and academy),
        'This signup predates an unsubscribe. Contact the Academy to request a fresh signup.');
    else
      insert into tlb.academy_booking_subscribers(email) values(family.email)
        on conflict(email) do update set consented_at=now(),unsubscribed_at=null
        where tlb.academy_booking_subscribers.unsubscribed_at is null or tlb.academy_booking_subscribers.unsubscribed_at<family.created_at;
      perform tlb.require(found,'This signup predates an unsubscribe. Contact the Academy to request a fresh signup.');
      update tlb.academy_bookings set newsletter_applied_at=now() where id=bid;
    end if;
    return jsonb_build_object('saved',true);
  end if;
  if p_action='claim_newsletter' then
    perform tlb.require(auth.uid() is not null,'Sign in to manage your newsletter preference.');
    perform tlb.academy_apply_booking_consent(auth.uid());
    return '{}'::jsonb;
  end if;
  perform tlb.assert_staff(auth.uid(),true);
  if p_action in ('batches','analytics') then
    from_day:=(p_payload->>'start')::date; to_day:=(p_payload->>'end')::date;
    perform tlb.require(from_day is null or to_day is null or from_day<=to_day,'Choose an end date on or after the start date.');
    return tlb.academy_booking_analytics(from_day,to_day,(p_payload->>'batch_id')::uuid);
  elsif p_action='roster' then
    select coalesce(jsonb_agg(jsonb_build_object('id',b.id,'parent_name',b.parent_name,'reference',b.reference,'cancelled',b.cancelled,
      'students',b.children,'paid_cents',t.paid_cents,'total_cents',t.fee_total,'pending',exists(
        select 1 from tlb.academy_booking_proofs pr where pr.booking_id=b.id and pr.status='pending'))
      order by b.cancelled,b.parent_name,b.created_at),'[]') into result from tlb.academy_bookings b
      join tlb.academy_booking_totals t on t.id=b.id where b.batch_id=(p_payload->>'batch_id')::uuid;
    return result;
  elsif p_action='detail' then
    result:=tlb.academy_booking_detail((p_payload->>'id')::uuid,true);
    perform tlb.require(result is not null,'Booking not found.'); return result;
  end if;
  perform tlb.require(p_action in ('create_batch','reserve','record','approve','decline','set_plan','transfer','cancel'),'Unknown booking action.');
  key:=(p_payload->>'request_id')::uuid;
  perform tlb.require(key is not null,'Reopen the booking form and try again.');
  hashed:=encode(extensions.digest(p_action||(p_payload-'confirmed_reserved')::text,'sha256'),'hex');
  insert into tlb.academy_booking_requests(id,actor,fingerprint) values(key,auth.uid(),hashed) on conflict(id) do nothing;
  select * into strict saved from tlb.academy_booking_requests where id=key for update;
  perform tlb.require(saved.actor=auth.uid() and saved.fingerprint=hashed,'This request was already used for a different change.');
  if saved.result is not null then return saved.result; end if;
  written:=tlb.academy_booking_write(p_action,p_payload);
  update tlb.academy_booking_requests set result=written where id=key;
  return written;
end $$;

-- The browser may read its family quote. Only the validating image-upload service can attach proof.
create function public.academy_booking_proof(p_action text,p_payload jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare b tlb.academy_bookings; totals tlb.academy_booking_totals; path text:=p_payload->>'path';
begin
  perform tlb.require(p_action in ('authorize','submit'),'Unknown proof action.');
  select * into b from tlb.academy_bookings where id=(p_payload->>'id')::uuid for update;
  perform tlb.require(b.id is not null and tlb.academy_family_token(b.id)=p_payload->>'token','This family link is invalid.');
  select * into strict totals from tlb.academy_booking_totals where id=b.id;
  perform tlb.require(not b.cancelled and totals.due_now>0 and b.revision=(p_payload->>'revision')::integer
    and not exists(select 1 from tlb.academy_booking_proofs where booking_id=b.id and status='pending'),
    'This payment request changed. Reload the family booking to see its current status.');
  if p_action='authorize' then return jsonb_build_object('allowed',true); end if;
  perform tlb.require(path ~ ('^'||b.id::text||'/[0-9a-f-]{36}\.(png|jpg|jpeg|webp|heic|heif)$')
    and exists(select 1 from storage.objects where bucket_id='academy-payment-proofs' and name=path),'The uploaded proof is unavailable.');
  insert into tlb.academy_booking_proofs(booking_id,path,stage,amount_cents,reference)
    values(b.id,path,totals.stage,totals.due_now,left(btrim(coalesce(p_payload->>'reference','')),200));
  update tlb.academy_bookings set revision=revision+1 where id=b.id;
  return tlb.academy_booking_detail(b.id,false);
end $$;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('academy-payment-proofs','academy-payment-proofs',false,5242880,array['image/png','image/jpeg','image/webp','image/heic','image/heif']);
create function public.academy_booking_proof_readable(object_name text) returns boolean
language sql stable security definer set search_path='' as $$
  select tlb.academy_owner() and exists(select 1 from tlb.academy_booking_proofs where path=object_name)
$$;
create policy academy_booking_proof_read on storage.objects for select to authenticated
using (bucket_id='academy-payment-proofs' and public.academy_booking_proof_readable(name));

alter function tlb.academy_recipients(jsonb) rename to academy_account_recipients;
create function tlb.academy_recipients(p jsonb) returns table(user_id uuid,email text,unsubscribe_token text)
language sql stable security invoker set search_path='' as $$
  select * from tlb.academy_account_recipients(p)
  union all
  select g.id,g.email,g.unsubscribe_token from tlb.academy_booking_subscribers g
  where p->>'kind'='marketing' and g.unsubscribed_at is null
    and (p->>'audience'='subscribers' or (p->>'audience'='selected'
      and (coalesce(p->'user_ids','[]') ? g.id::text or g.email in (
        select lower(btrim(value)) from jsonb_array_elements_text(coalesce(p->'emails','[]'))))))
    and not exists(select 1 from auth.users u join tlb.academy_newsletter_preferences n on n.user_id=u.id
      where lower(u.email)=g.email and u.email_confirmed_at is not null)
$$;
revoke all on function tlb.academy_recipients(jsonb) from public,anon,authenticated,service_role;
-- Count confirmed guest subscribers in the existing owner dashboard and recipient review.
do $migration$
declare definition text; anchor text; change record;
begin
  definition:=pg_get_functiondef('tlb.academy_portal_base(text,jsonb)'::regprocedure);
  anchor:='select count(*) from tlb.academy_newsletter_preferences where academy';
  perform tlb.require(strpos(definition,anchor)>0,'Review the Academy subscriber metric before applying the migration.');
  execute replace(definition,anchor,$q$select count(*) from tlb.academy_recipients('{"kind":"marketing","audience":"subscribers"}')$q$);
  -- Earlier portals use academy_recipients directly and have no detailed exclusion preview.
  definition:=pg_get_functiondef(to_regprocedure('tlb.academy_comparison_api(text,jsonb)'));
  if definition is null then return; end if;
  for change in select * from (values
    ($q$where p_payload->>'audience'='selected' and not exists(select 1 from auth.users au where lower(au.email)=lower(btrim(a.value)))$q$,'e.email=lower(btrim(a.value))'),
    ($q$where p_payload->>'audience'='selected' and not exists(select 1 from auth.users au where au.id=a.value::uuid)$q$,'e.user_id=a.value::uuid')
  ) edits(anchor,match) loop
    perform tlb.require(cardinality(string_to_array(definition,change.anchor))=2,'Review the Academy recipient preview before applying the migration.');
    definition:=replace(definition,change.anchor,change.anchor||' and not exists(select 1 from eligible e where '||change.match||')');
  end loop;
  execute definition;
end $migration$;
create or replace function public.academy_unsubscribe(p_token text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare guest_email text; account_email text;
begin
  perform tlb.require(p_token ~ '^[a-f0-9]{64}$','Invalid preference link.');
  update tlb.academy_booking_subscribers set unsubscribed_at=now() where unsubscribe_token=p_token returning email into guest_email;
  with changed as (
    update tlb.academy_newsletter_preferences n set academy=false,updated_at=now()
    where n.unsubscribe_token=p_token or n.user_id in(select id from auth.users where lower(email)=guest_email and email_confirmed_at is not null)
    returning user_id
  ) select lower(u.email) into account_email from auth.users u join changed on changed.user_id=u.id limit 1;
  if account_email is not null then update tlb.academy_booking_subscribers set unsubscribed_at=now() where email=account_email; end if;
  return jsonb_build_object('unsubscribed',true);
end $$;

-- An existing manually created category keeps its own identity and entries.
do $$
declare display_name text:='Academy class income'; suffix integer:=0;
begin
  while exists(select 1 from tlb.accounting_categories where merged_into is null and lower(btrim(name))=lower(display_name)) loop
    suffix:=suffix+1;
    display_name:='Academy class income (bookings'||case when suffix>1 then ' '||suffix else '' end||')';
  end loop;
  insert into tlb.accounting_categories(name,kind,system_key) values(display_name,'sale','academy_class_income');
end $$;

-- Keep the installed shop queries and the function identity used by report/export callers.
do $migration$
declare definition text; original text; academy_rows text:=$rows$
  union all
  select p.id,a.class_dates[1],c.id,p.amount_cents,
    a.title||' · '||b.reference||' · '||initcap(p.stage)||' · '||to_char(p.received_on,'YYYY-MM-DD'),
    'Academy',null::uuid,null::text,null::integer,'sale',b.parent_name,p.method
  from tlb.academy_booking_payments p join tlb.academy_bookings b on b.id=p.booking_id
    join tlb.academy_batches a on a.id=b.batch_id cross join tlb.accounting_categories c
  where c.system_key='academy_class_income' and a.class_dates[1] between p_start and p_end
$rows$;
begin
  select pg_get_functiondef(oid),prosrc into strict definition,original from pg_proc
    where oid='tlb.accounting_rows_v2(date,date)'::regprocedure;
  execute replace(definition,original,rtrim(original,E' \n\r\t;')||academy_rows);
end $migration$;
revoke all on function tlb.academy_family_token(uuid),tlb.academy_booking_news_token(uuid,text),tlb.academy_booking_detail(uuid,boolean),
  tlb.academy_check_seats(tlb.academy_batches,integer,integer),tlb.academy_apply_booking_consent(uuid),
  tlb.academy_booking_analytics(date,date,uuid),tlb.academy_queue_booking_email(uuid,text,uuid,uuid),
  tlb.academy_booking_write(text,jsonb),tlb.accounting_rows_v2(date,date) from public,anon,authenticated,service_role;
revoke all on function public.academy_booking_api(text,jsonb),public.academy_booking_proof(text,jsonb),
  public.academy_booking_proof_readable(text) from public,anon,authenticated,service_role;
grant execute on function public.academy_booking_api(text,jsonb) to anon,authenticated;
grant execute on function public.academy_booking_proof(text,jsonb) to service_role;
grant execute on function public.academy_booking_proof_readable(text) to authenticated;
-- Every existing event retains its original order-reference rule. Acquire the outbox lock last.
alter table tlb.outbox drop constraint outbox_order_reference,
  add constraint outbox_order_reference check ((order_id is null) = (event_type in (
    'newsletter_welcome','newsletter_campaign','newsletter_test','newsletter_voucher','operational_alert','recipe_access_invitation',
    'academy_notification','academy_broadcast','academy_invitation','academy_booking'))) not valid;
commit;

begin;
set local lock_timeout = '3s';
alter table tlb.outbox validate constraint outbox_order_reference;
commit;
