begin;
set local lock_timeout = '3s';

-- One invitation holds a fixed number of seats until it is completed or withdrawn.
create table tlb.academy_registrations (
  id uuid primary key default gen_random_uuid(),
  batch_id uuid not null references tlb.academy_batches(id),
  student_count integer not null check (student_count between 1 and 100),
  plan text not null check (plan in ('deposit','full')),
  issued_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  revoked_at timestamptz,
  booking_id uuid unique references tlb.academy_bookings(id),
  submitted_at timestamptz,
  check ((submitted_at is null) = (booking_id is null)),
  check (revoked_at is null or submitted_at is null)
);
create index academy_registrations_batch on tlb.academy_registrations(batch_id);
create index academy_registrations_open on tlb.academy_registrations(batch_id,created_at desc)
  where revoked_at is null and booking_id is null;
alter table tlb.academy_registrations enable row level security;
revoke all on tlb.academy_registrations from public,anon,authenticated,service_role;

-- A parent typing an address into a guest form must confirm newsletter consent from that address.
alter table tlb.academy_bookings add column newsletter_email_confirmation_required boolean not null default false;

create function tlb.academy_registration_token(invitation uuid) returns text
language sql stable security invoker set search_path='' as $$
  select encode(extensions.hmac('academy-registration/v1/'||invitation::text,token_key,'sha256'),'hex') from tlb.secrets where id
$$;

create function tlb.academy_registration_seats(batch uuid) returns integer
language sql stable security invoker set search_path='' as $$
  select coalesce(sum(student_count),0)::integer from tlb.academy_registrations
  where batch_id=batch and revoked_at is null and booking_id is null
$$;

create or replace function tlb.academy_check_seats(batch tlb.academy_batches, new_seats integer, confirmed integer) returns void
language plpgsql security invoker set search_path='' as $$
declare reserved integer;
begin
  -- The caller holds the destination batch row lock through reservation or transfer.
  select coalesce(sum(jsonb_array_length(children)),0) into reserved from tlb.academy_bookings where batch_id=batch.id and not cancelled;
  reserved:=reserved+tlb.academy_registration_seats(batch.id);
  if reserved+new_seats>batch.capacity and confirmed is distinct from reserved then
    raise exception 'CAPACITY_CONFIRM|%|%|%',reserved,new_seats,batch.capacity using errcode='22023';
  end if;
end $$;

create or replace function tlb.academy_booking_analytics(from_day date,to_day date,batch_filter uuid) returns jsonb
language sql stable security invoker set search_path='' as $$
  select coalesce(jsonb_agg(to_jsonb(x) order by x.first_day,x.title,x.id),'[]') from (
    select a.id,a.title,a.class_dates as dates,a.class_dates[1] first_day,a.capacity,a.fee_cents,a.deposit_cents,
      coalesce(r.reserved,0)+tlb.academy_registration_seats(a.id) reserved,coalesce(r.booked,0) booked_cents,coalesce(r.outstanding,0) outstanding_cents,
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

create or replace function tlb.academy_apply_booking_consent(account uuid) returns void
language plpgsql security invoker set search_path='' as $$
declare address text; latest timestamptz;
begin
  select lower(btrim(email)) into address from auth.users where id=account and email_confirmed_at is not null;
  if address is null then return; end if;
  with claimed as (
    update tlb.academy_bookings set newsletter_applied_at=now()
    where email=address and newsletter_requested and newsletter_applied_at is null
      and not newsletter_email_confirmation_required returning created_at
  ) select max(created_at) into latest from claimed;
  select greatest(latest,(select consented_at from tlb.academy_booking_subscribers where email=address and unsubscribed_at is null)) into latest;
  if latest is not null then
    insert into tlb.academy_newsletter_preferences(user_id,academy) values(account,true)
    on conflict(user_id) do update set academy=true,updated_at=now()
      where tlb.academy_newsletter_preferences.updated_at<=latest;
  end if;
end $$;

create function tlb.academy_reserve_family(p jsonb, previously_reserved boolean) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  batch tlb.academy_batches; b tlb.academy_bookings; bid uuid; students jsonb; contacts jsonb; contact_type text;
  address text; verified_account uuid; settings jsonb;
begin
  select * into batch from tlb.academy_batches where id=(p->>'batch_id')::uuid for update;
  perform tlb.require(found,'Choose a class batch.');
  perform tlb.require(length(btrim(p->>'parent_name')) between 1 and 160,'Enter the parent or guardian name.');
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
  if not previously_reserved then
    perform tlb.academy_check_seats(batch,jsonb_array_length(students),(p->>'confirmed_reserved')::integer);
  end if;
  select data into settings from tlb.settings where id;
  bid:=gen_random_uuid();
  insert into tlb.academy_bookings(id,reference,batch_id,parent_name,contacts,email,newsletter_requested,newsletter_email_confirmation_required,children,plan,payment_details)
  values(bid,'AC-'||upper(substr(replace(bid::text,'-',''),1,12)),batch.id,btrim(p->>'parent_name'),contacts,address,
    coalesce((p->>'newsletter_requested')::boolean,false),previously_reserved and coalesce((p->>'newsletter_requested')::boolean,false),students,p->>'plan',jsonb_build_object(
      'payment_options',tlb.active_payment_options(settings->'payment_options'),'payment_note',settings->>'payment_note',
      'payment_instructions',settings->>'payment_instructions')) returning * into b;
  if b.newsletter_requested and not previously_reserved then
    select id into verified_account from auth.users where lower(email)=address and email_confirmed_at is not null limit 1;
    if verified_account is not null then perform tlb.academy_apply_booking_consent(verified_account); end if;
  end if;
  perform tlb.academy_queue_booking_email(bid,'request',bid);
  if not previously_reserved then
    perform tlb.academy_log('class_booking_reserved',bid,jsonb_build_object('batch_id',batch.id,'seats',jsonb_array_length(students)));
  end if;
  return jsonb_build_object('id',bid);
end $$;

create function tlb.academy_manage_registration(action text,p jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  invitation tlb.academy_registrations; batch tlb.academy_batches; seats integer; rows jsonb;
begin
  perform tlb.assert_staff(auth.uid(),true);
  if action='registration_links' then
    select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'token',tlb.academy_registration_token(i.id),
      'student_count',i.student_count,'plan',i.plan,'created_at',i.created_at)
      order by i.created_at desc,i.id),'[]') into rows
      from tlb.academy_registrations i where i.batch_id=(p->>'batch_id')::uuid and i.revoked_at is null and i.booking_id is null;
    return rows;
  end if;
  if action='create_registration' then
    perform tlb.require((p->>'student_count') ~ '^[1-9][0-9]{0,2}$','Choose between 1 and 100 students.');
    seats:=(p->>'student_count')::integer;
    perform tlb.require(seats between 1 and 100,'Choose between 1 and 100 students.');
    perform tlb.require(p->>'plan' in ('deposit','full'),'Choose the payment to request.');
    select * into batch from tlb.academy_batches where id=(p->>'batch_id')::uuid for update;
    perform tlb.require(found,'Choose a class batch.');
    perform tlb.academy_check_seats(batch,seats,(p->>'confirmed_reserved')::integer);
    insert into tlb.academy_registrations(batch_id,student_count,plan,issued_by)
      values(batch.id,seats,p->>'plan',auth.uid()) returning * into invitation;
    perform tlb.academy_log('class_registration_issued',invitation.id,jsonb_build_object('batch_id',batch.id,'seats',seats));
    return jsonb_build_object('id',invitation.id,'token',tlb.academy_registration_token(invitation.id),'student_count',seats);
  end if;
  perform tlb.require(action='revoke_registration','Unknown registration action.');
  select * into invitation from tlb.academy_registrations where id=(p->>'id')::uuid for update;
  perform tlb.require(found,'Registration link not found.');
  perform tlb.require(invitation.booking_id is null,'This family has registered. Open their booking to make changes.');
  if invitation.revoked_at is null then
    perform 1 from tlb.academy_batches where id=invitation.batch_id for update;
    update tlb.academy_registrations set revoked_at=now() where id=invitation.id;
    perform tlb.academy_log('class_registration_withdrawn',invitation.id,jsonb_build_object('batch_id',invitation.batch_id,'seats',invitation.student_count));
  end if;
  return jsonb_build_object('id',invitation.id);
end $$;

create function tlb.academy_parent_registration(action text,p jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  invitation tlb.academy_registrations; batch tlb.academy_batches;
  invitation_id uuid:=(p->>'id')::uuid; saved jsonb;
begin
  perform tlb.require((tlb.academy_registration_token(invitation_id)=p->>'token') is true,'This registration link is invalid.');
  if action='submit_registration' then
    select * into invitation from tlb.academy_registrations where id=invitation_id for update;
  else
    select * into invitation from tlb.academy_registrations where id=invitation_id;
  end if;
  perform tlb.require(found,'This registration link is invalid.');
  if invitation.revoked_at is not null then return jsonb_build_object('state','closed'); end if;
  if invitation.booking_id is null then
    select * into strict batch from tlb.academy_batches where id=invitation.batch_id;
    if action='registration' then
      return jsonb_build_object('state','open','title',batch.title,'dates',batch.class_dates,'student_count',invitation.student_count,
        'plan',invitation.plan,'fee_cents',batch.fee_cents,'deposit_cents',batch.deposit_cents);
    end if;
    perform tlb.require(action='submit_registration','Unknown registration action.');
    perform tlb.require(jsonb_typeof(p->'children')='array','Enter each student on this registration link.');
    perform tlb.require(jsonb_array_length(p->'children')=invitation.student_count,'Complete the details for exactly the number of reserved students.');
    -- The row lock makes repeat submissions resume the same family booking. Class, price,
    -- seat count and plan come from the owner-issued invitation. The hold already covers them.
    saved:=tlb.academy_reserve_family(jsonb_build_object(
      'batch_id',batch.id,'plan',invitation.plan,'parent_name',p->>'parent_name',
      'contacts',p->'contacts','email',p->>'email','newsletter_requested',p->'newsletter_requested','children',p->'children'),true);
    update tlb.academy_registrations set booking_id=(saved->>'id')::uuid,submitted_at=now()
      where id=invitation.id returning * into invitation;
  end if;
  return jsonb_build_object('state','submitted','booking',invitation.booking_id,'token',tlb.academy_family_token(invitation.booking_id));
end $$;

create or replace function tlb.academy_booking_write(action text, p jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare
  batch tlb.academy_batches; b tlb.academy_bookings; totals tlb.academy_booking_totals; proof tlb.academy_booking_proofs;
  receipt tlb.academy_booking_payments; dates date[];
  actor uuid:=auth.uid(); bid uuid:=nullif(p->>'id','')::uuid;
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
  if action='reserve' then return tlb.academy_reserve_family(p,false); end if;
  if action in ('create_registration','revoke_registration') then return tlb.academy_manage_registration(action,p); end if;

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

create or replace function public.academy_booking_api(p_action text,p_payload jsonb default '{}') returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  bid uuid; key uuid; hashed text; saved tlb.academy_booking_requests; result jsonb; written jsonb;
  from_day date; to_day date; family tlb.academy_bookings; verified_account uuid; newsletter_available boolean;
begin
  perform tlb.require(jsonb_typeof(p_payload)='object' and octet_length(p_payload::text)<=250000,'The booking form is too large.');
  if p_action in ('registration','submit_registration') then
    return tlb.academy_parent_registration(p_action,p_payload);
  end if;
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
    update tlb.academy_bookings set newsletter_email_confirmation_required=false where id=bid and newsletter_email_confirmation_required;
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
  if p_action='registration_links' then return tlb.academy_manage_registration(p_action,p_payload); end if;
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
  perform tlb.require(p_action in ('create_batch','reserve','record','approve','decline','set_plan','transfer','cancel','create_registration','revoke_registration'),'Unknown booking action.');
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

revoke all on function tlb.academy_registration_token(uuid),tlb.academy_registration_seats(uuid),
  tlb.academy_manage_registration(text,jsonb),tlb.academy_reserve_family(jsonb,boolean),
  tlb.academy_parent_registration(text,jsonb) from public,anon,authenticated,service_role;

commit;
