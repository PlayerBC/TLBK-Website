import {formatDate, manilaDate, money} from './client.js?v=approved-20261002-1';
import {academyBookingApi, academyBookingProofUrl} from './academy-booking-client.js?v=group-guardians-1';
import {bindGuardianFields, familyClassUrl, parentFields, readFamily, studentFields} from './academy-registration-form.js?v=group-guardians-1';
import {parseAccountingAmount} from './accounting.js?v=class-bookings-1';

const stages = {deposit:'Down payment', full:'Full payment', balance:'Balance payment', refund:'Refund'};
const methods = ['Bank transfer','GCash','Cash','Other'].map(label=>[label,label]);
const datesLabel = dates => dates.map(formatDate).join(' · ');
const publicLink = b => familyClassUrl('booking',b.id,b.token);

function classDates(form) {
  const dates = new Set();
  for (const row of form.querySelectorAll('[data-date-range]')) {
    const first = row.querySelector('[name=start]').value;
    const last = row.querySelector('[name=end]').value || first;
    if (!first || last < first) throw new Error('Each end date must be on or after its first date.');
    const end = Date.parse(last+'T00:00:00Z');
    for (let day = Date.parse(first+'T00:00:00Z'); day <= end; day += 86400000) {
      dates.add(new Date(day).toISOString().slice(0,10));
      if (dates.size > 366) throw new Error('Choose up to 366 class dates.');
    }
  }
  return [...dates].sort();
}

export async function mountClassBookings(ui, {view, id, draw, refresh}) {
  const {root, heading, link, button, empty, esc, field, select, dialog, formSubmit, notice} = ui;
  const api = async (action, payload={}) => {
    if (!ui.isCurrent()) throw Object.assign(new Error(''),{code:'ACADEMY_STALE'});
    const data = await academyBookingApi(action, payload);
    if (!ui.isCurrent()) throw Object.assign(new Error(''),{code:'ACADEMY_STALE'});
    return data;
  };
  const openForm = (title, fields, submit) => dialog(title,
    `<form class="ap-form ab-form">${fields}<button class="ap-button" type="submit">${esc(submit)}</button></form>`);
  const back = (label, href) => `<p class="ap-breadcrumb"><a href="${esc(href)}">← ${esc(label)}</a></p>`;
  const metric = (label, value) => `<div class="ab-metric"><span>${esc(label)}</span><strong>${esc(value)}</strong></div>`;
  const actions = html => `<div class="ap-actions">${html}</div>`;
  const planChoices = [['deposit','Down payment, then balance'],['full','Full payment']];
  const save = async (form, action, values) => {
    form.dataset.requestId ||= crypto.randomUUID();
    const payload = {...values, request_id:form.dataset.requestId};
    // Ask again if another reservation changes occupancy between the warning and confirmation.
    for (;;) {
      try { return await api(action,payload); }
      catch (error) {
        const match = /^CAPACITY_CONFIRM\|(\d+)\|(\d+)\|(\d+)$/.exec(error.message);
        if (!match) throw error;
        const [,reserved,adding,capacity] = match;
        const accepted = await new Promise(resolve => {
          const d = dialog('Reserve above capacity?',
            `<p>This batch has ${reserved} of ${capacity} seats reserved. Adding ${adding} would bring it to ${Number(reserved)+Number(adding)}.</p>
            ${actions(button('Reserve anyway','confirm')+button('Go back','back',true))}`);
          d.addEventListener('close',()=>resolve(d.returnValue==='confirmed'),{once:true});
          d.querySelector('[data-action=confirm]').onclick = () => d.close('confirmed');
          d.querySelector('[data-action=back]').onclick = () => d.close();
        });
        if (!accepted) return null;
        payload.confirmed_reserved = Number(reserved);
      }
    }
  };
  const finish = (d, hash) => {
    d.close();
    if (hash && location.hash !== hash) location.hash = hash;
    else return refresh();
  };
  const addRows = (container, render, addButton) => {
    const renumber = () => [...container.children].forEach((row,i) => {
      row.querySelector('[data-number]').textContent = i+1;
      row.querySelector('[data-remove]').hidden = container.children.length===1;
    });
    const add = () => {
      container.insertAdjacentHTML('beforeend',render());
      const row=container.lastElementChild;
      row.querySelector('[data-remove]').onclick = () => { row.remove(); renumber(); };
      renumber(); return row;
    };
    add(); addButton.onclick = () => add().querySelector('input').focus();
  };
  function newBatch() {
    const d = openForm('New class batch',field('Class name','title','','text',true)+
      `<div data-dates></div>${button('Add another date or range','add-date',true)}
      <div class="ab-fields"><label>Fee per student (₱)<input type="number" name="fee" step=".01" min=".01" required></label>
      <label>Down payment per student (₱)<input type="number" name="deposit" step=".01" min="0" required></label>
      <label>Maximum students<input type="number" name="capacity" step="1" min="1" required></label></div>`,'Create batch');
    addRows(d.querySelector('[data-dates]'),()=>`<fieldset data-date-range><legend>Class dates <span data-number></span></legend><div class="ab-fields">
      ${field('First date','start','','date',true)}${field('Through date (optional)','end','','date')}</div>
      <button type="button" class="ap-button secondary small" data-remove>Remove dates</button></fieldset>`,d.querySelector('[data-action=add-date]'));
    formSubmit(d.querySelector('form'),async (data,f) => {
      const fee = parseAccountingAmount(data.get('fee'));
      const deposit = Number(data.get('deposit'))===0 ? 0 : parseAccountingAmount(data.get('deposit'));
      if (deposit>fee) throw new Error('The down payment cannot exceed the class fee.');
      const result = await save(f,'create_batch',{title:data.get('title'),dates:classDates(f),fee_cents:fee,deposit_cents:deposit,capacity:Number(data.get('capacity'))});
      if (result) await finish(d,'#bookings/'+result.id);
    });
  }
  function reserve(batch) {
    const d = openForm('Reserve group seats',`<p>${esc(batch.title)} · ${esc(datesLabel(batch.dates))}<br>${money(batch.fee_cents)} per student</p>
      ${parentFields()}
      <div data-children></div>${button('Add another student','add-child',true)}
      ${select('Payment to request','plan',planChoices,batch.deposit_cents?'deposit':'full',true)}`,'Reserve seats');
    bindGuardianFields(d.querySelector('form'));
    addRows(d.querySelector('[data-children]'),()=>studentFields(1,true),d.querySelector('[data-action=add-child]'));
    formSubmit(d.querySelector('form'),async (data,f) => {
      const result = await save(f,'reserve',{batch_id:batch.id, ...readFamily(f), plan:data.get('plan')});
      if (result) await finish(d,'#booking/'+result.id);
    });
  }

  function showRegistrationLink(batch, invitation) {
    const url = familyClassUrl('registration',invitation.id,invitation.token);
    const students = invitation.student_count === 1 ? '1 student' : invitation.student_count+' students';
    const d = dialog('Share registration link',`<p>${esc(batch.title)} · ${students}. The group contact enters the students’ details and can add other guardians.</p>
      <label class="ab-link-label">Private registration link<input type="url" data-registration-url readonly value="${esc(url)}"></label>
      ${actions(button('Copy link','copy')+(navigator.share ? button('Share link','share',true) : '')+
        `<a class="ap-button secondary" href="${esc(url)}" target="_blank" rel="noopener noreferrer">Open registration form</a>`)}
      <p class="ap-small" role="status" data-link-feedback></p>`);
    const feedback=d.querySelector('[data-link-feedback]');
    const copy=async()=>{
      try { await navigator.clipboard.writeText(url); feedback.textContent='Registration link copied.'; }
      catch {const input=d.querySelector('[data-registration-url]');input.focus();input.select();feedback.textContent='The link is selected. Choose Copy to share it.';}
    };
    d.querySelector('[data-action=copy]').onclick=copy;
    const share=d.querySelector('[data-action=share]');
    if(share)share.onclick=async()=>{
      try {await navigator.share({title:batch.title+' · TLB Academy',text:'Class registration for '+students,url});}
      catch(error){if(error.name!=='AbortError')await copy();}
    };
  }
  function createRegistration(batch) {
    const choices=batch.deposit_cents>0 && batch.deposit_cents<batch.fee_cents ? planChoices : [['full','Full payment']];
    const d=openForm('Send registration link',`<p>${esc(batch.title)} · ${esc(datesLabel(batch.dates))}</p>
      <label>Number of students<input type="number" name="student_count" value="1" min="1" max="100" step="1" inputmode="numeric" required></label>
      ${select('Payment to request','plan',choices,choices[0][0],true)}
      <p class="ap-small ap-muted">Creating the link reserves these seats. The group contact completes one form for the whole group.</p>`,'Create registration link');
    formSubmit(d.querySelector('form'),async(data,form)=>{
      const invitation=await save(form,'create_registration',{batch_id:batch.id,student_count:Number(data.get('student_count')),plan:data.get('plan')});
      if(!invitation)return;
      d.close();
      const route=location.hash;
      await refresh();
      if(location.hash===route)showRegistrationLink(batch,invitation);
    });
  }
  function withdrawRegistration(batch, invitation) {
    const d=openForm('Withdraw registration link?',`<p>This closes the link and releases ${invitation.student_count} reserved seat(s) in ${esc(batch.title)}.</p>`,'Withdraw link');
    formSubmit(d.querySelector('form'),async(_,form)=>{
      const result=await save(form,'revoke_registration',{id:invitation.id});
      if(result)await finish(d);
    });
  }
  function pendingRegistrations(rows) {
    if(!rows.length)return '';
    return `<section class="ab-pending"><h3>Awaiting registration details</h3><div class="ab-list">${rows.map(i=>`<article class="ab-panel">
      <div class="ab-row"><div><strong>${i.student_count} ${i.student_count===1?'student':'students'}</strong>
      <p>REG-${esc(i.id.slice(0,8).toUpperCase())} · ${esc(formatDate(i.created_at))} · ${i.plan==='deposit'?'Down payment':'Full payment'}</p></div>
      <div class="ap-actions"><button type="button" class="ap-button" data-share-registration="${esc(i.id)}">Share link</button>
      <button type="button" class="ap-button secondary" data-withdraw-registration="${esc(i.id)}">Withdraw</button></div></div></article>`).join('')}</div></section>`;
  }

  function batchCard(b) {
    return `<article class="ab-panel"><h3><a href="#bookings/${esc(b.id)}">${esc(b.title)}</a></h3>
      <p>${esc(datesLabel(b.dates))}</p><p><strong>${b.reserved} / ${b.capacity}</strong> seats reserved · ${money(b.fee_cents)} per student</p>
      ${link('Open roster','#bookings/'+b.id,true)}</article>`;
  }
  async function roster(b) {
    const [families,invitations]=await Promise.all([api('roster',{batch_id:b.id}),api('registration_links',{batch_id:b.id})]);
    draw(back('All batches','#bookings')+heading(b.title,datesLabel(b.dates),actions(button('Send registration link','registration')+button('Reserve group seats','reserve',true)))+
      `<div class="ab-metrics">${metric('Reserved seats',b.reserved+' / '+b.capacity)}${metric('Fee per student',money(b.fee_cents))}${metric('Down payment per student',money(b.deposit_cents))}</div>
      ${pendingRegistrations(invitations)}<h3>Group bookings</h3><div class="ab-list">${families.map(f=>`<article class="ab-panel"><div class="ab-row"><div>
        <h3><a href="#booking/${esc(f.id)}">${esc(f.parent_name)}</a></h3><p>${esc(f.reference)} · ${f.cancelled?'Cancelled':f.pending?'Proof under review':f.paid_cents>0?'Slots confirmed':'Reserved · Awaiting payment'}</p></div>
        ${link('Open booking','#booking/'+f.id,true)}</div>
        <ul>${f.students.map(c=>`<li><strong>${esc(c.name)}</strong> · Age ${esc(c.age)} · Allergies: ${esc(c.allergies)}</li>`).join('')}</ul></article>`).join('')||empty('No group bookings yet.')}</div>`);
    root.querySelector('[data-action=reserve]').onclick = () => reserve(b);
    root.querySelector('[data-action=registration]').onclick = () => createRegistration(b);
    for (const el of root.querySelectorAll('[data-share-registration]')) el.onclick=()=>showRegistrationLink(b,invitations.find(i=>i.id===el.dataset.shareRegistration));
    for (const el of root.querySelectorAll('[data-withdraw-registration]')) el.onclick=()=>withdrawRegistration(b,invitations.find(i=>i.id===el.dataset.withdrawRegistration));
  }

  const paymentFields = mode => `<div class="ab-fields"><label>${mode==='refund'?'Date refunded':'Date received'}<input type="date" name="received_on" max="${manilaDate()}" value="${manilaDate()}" required></label>${select('Payment method','method',methods,'Bank transfer',true)}</div>
    ${field('Transaction reference (optional)','reference')}`;
  function changeBooking(b, title, action, fields, submit, payload=()=>({})) {
    const d = openForm(title,fields,submit);
    formSubmit(d.querySelector('form'),async (data,f) => {
      const result = await save(f,action,{id:b.id,revision:b.revision,...Object.fromEntries(data),...payload(data)});
      if (result) await finish(d);
    });
    return d;
  }
  const refundFields = amount => `<p>Money to return: <strong>${money(amount)}</strong></p>
    <label class="ap-check"><input type="checkbox" required>I have returned ${money(amount)} to the group</label>${paymentFields('refund')}`;
  function transfer(b, batches) {
    const choices = batches.filter(row=>row.id!==b.batch_id);
    const d = changeBooking(b,'Transfer group to another batch','transfer',
      `<p>All ${b.children.length} student(s) and ${money(b.paid_cents)} in payments move together. The receipt dates stay on file.</p>
      ${select('New class batch','batch_id',[['','Choose a batch'],...choices.map(row=>[row.id,row.title+' · '+datesLabel(row.dates)])],'',true)}<div data-transfer-price></div>`,
      'Transfer booking',data=>{
        const next=choices.find(row=>row.id===data.get('batch_id'));
        return {refunded_cents:Math.max(0,b.paid_cents-next.fee_cents*b.children.length)};
      });
    d.querySelector('[name=batch_id]').onchange = event => {
      const next=choices.find(row=>row.id===event.target.value), host=d.querySelector('[data-transfer-price]');
      if(!next){host.innerHTML='';return;}
      const total=next.fee_cents*b.children.length, excess=b.paid_cents-total;
      host.innerHTML=`<p>New class fees: ${money(total)} · Balance due: ${money(Math.max(0,-excess))}</p>${excess>0?refundFields(excess):''}`;
    };
  }

  function contactSummary(contact) {
    const methods=[['mobile','Mobile'],['messenger','Messenger'],['viber','Viber'],['instagram','Instagram'],['email','Email']];
    return methods.filter(([key])=>contact[key]).map(([key,label])=>esc(label)+': '+esc(contact[key])).join(' · ');
  }
  function bookingContacts(b) {
    const primary=contactSummary({...b.contacts,email:b.email});
    const guardians=b.guardians||[];
    return `<div class="ab-booking-contacts"><h4>Primary contact</h4><strong>${esc(b.parent_name)}</strong>${primary?`<p>${primary}</p>`:''}
      ${guardians.length?`<h4>Additional guardians</h4><ul>${guardians.map(g=>{
        const reach=contactSummary(g);
        return `<li><strong>${esc(g.name)}</strong>${reach?`<p>${reach}</p>`:''}</li>`;
      }).join('')}</ul>`:''}</div>`;
  }

  async function showBooking() {
    const b=await api('detail',{id}), batches=await api('batches');
    const pending=b.proofs.find(p=>p.status==='pending');
    const tools=[];
    if(!b.cancelled && !pending && !b.paid_cents) tools.push(button('Change payment request','plan',true));
    if(!b.cancelled && b.due_now && !pending) tools.push(button('Record '+stages[b.stage].toLowerCase(),'record'));
    if(!b.cancelled && batches.length>1) tools.push(button('Transfer batch','transfer',true));
    if(!b.cancelled) tools.push(button(b.paid_cents?'Refund and cancel':'Cancel booking','cancel',true));
    draw(back('Batch roster','#bookings/'+b.batch_id)+heading(b.parent_name,b.title+' · '+b.reference)+
      `<p>${esc(datesLabel(b.dates))}</p><strong class="ap-pill">${esc(b.status)}</strong>
      ${b.cancelled?'':`<p>${b.children.length} ${b.children.length===1?'seat':'seats'} ${b.paid_cents?'confirmed for all class dates.':'reserved while payment is pending.'}</p>`}
      <div class="ab-metrics">${metric('Class fees',money(b.total_cents))}${metric('Paid',money(b.paid_cents))}${metric('Balance due',money(b.balance_cents))}</div>
      <div class="ab-list"><section class="ab-panel"><h3>Group payment link</h3><div class="ab-copy"><input aria-label="Private group payment link" readonly value="${esc(publicLink(b))}">${button('Copy link','copy',true)}</div>
      <p class="ap-small">${b.email?'Class emails go to '+esc(b.email)+'.':'Share this link with the primary contact to collect payment.'}</p></section>
      <section class="ab-panel"><h3>Students & contacts</h3><ul>${b.children.map(c=>`<li><strong>${esc(c.name)}</strong> · Age ${esc(c.age)} · Allergies: ${esc(c.allergies)}</li>`).join('')}</ul>
      ${bookingContacts(b)}</section>
      ${b.proofs.length?`<section class="ab-panel"><h3>Payment proofs</h3>${b.proofs.map(p=>`<div class="ab-proof"><p>${stages[p.stage]} · ${money(p.amount_cents)} · ${esc(p.status)}${p.reference?' · '+esc(p.reference):''}</p>
        ${actions(`<button class="ap-button secondary" data-proof="${esc(p.id)}">View receipt</button>`+(p.status==='pending'?button('Approve payment','approve')+button('Decline proof','decline',true):''))}</div>`).join('')}</section>`:''}
      <section class="ab-panel"><h3>Payment history</h3>${b.payments.length?`<ul>${b.payments.map(p=>`<li><strong>${money(p.amount_cents)}</strong> · ${stages[p.stage]} · ${esc(formatDate(p.received_on))} · ${esc(p.method)} ${esc(p.reference)}</li>`).join('')}</ul>`:'<p>No payments recorded.</p>'}
      ${actions(tools.join(''))}</section></div>`);
    const bind=(action,fn)=>{const el=root.querySelector(`[data-action="${action}"]`);if(el)el.onclick=fn;};
    bind('copy',async()=>{
      const input=root.querySelector('.ab-copy input');
      try {await navigator.clipboard.writeText(input.value);notice('Group link copied.');}
      catch {input.focus();input.select();notice('The group link is selected. Choose Copy to share it.');}
    });
    for (const el of root.querySelectorAll('[data-proof]')) el.onclick=async()=>{
      const d=dialog('Payment receipt','<p role="status">Loading receipt…</p>');
      try {
        const url=await academyBookingProofUrl(b.proofs.find(p=>p.id===el.dataset.proof).path);
        if(d.isConnected)d.querySelector('p').outerHTML=`<img class="ab-receipt" alt="Group payment receipt" src="${esc(url)}"><p><a href="${esc(url)}" target="_blank" rel="noopener noreferrer">Open original receipt</a></p>`;
      } catch(error){if(d.isConnected)d.querySelector('p').textContent=error.message;}
    };
    bind('record',()=>changeBooking(b,'Record '+stages[b.stage].toLowerCase(),'record',`<p>Amount received: <strong>${money(b.due_now)}</strong></p>`+paymentFields(),'Record payment'));
    bind('approve',()=>changeBooking(b,'Approve group payment','approve',`<p>Verify the ${money(b.due_now)} payment against your records.</p>`+paymentFields(),'Approve payment',()=>({proof_id:pending.id})));
    bind('decline',()=>changeBooking(b,'Decline this proof?','decline','<p>The group can upload a replacement using the same link.</p>','Decline proof',()=>({proof_id:pending.id})));
    bind('plan',()=>changeBooking(b,'Change payment request','set_plan',select('Payment to request','plan',planChoices,b.plan,true),'Update payment request'));
    bind('transfer',()=>transfer(b,batches));
    bind('cancel',()=>changeBooking(b,b.paid_cents?'Refund and cancel booking':'Cancel this booking?','cancel',
      `<p>This releases ${b.children.length} reserved seat(s).</p>${b.paid_cents?refundFields(b.paid_cents):''}`,'Cancel booking',()=>({refunded_cents:b.paid_cents})));
  }

  if(view==='booking') return showBooking();
  const batches=await api('batches');
  if(view==='class-analytics'){
    const measures=[['booked_cents','Booked fees'],['deposits_cents','Down payments'],['balances_cents','Balance payments'],['full_cents','Paid up front'],
      ['refunds_cents','Refunds'],['net_cents','Net collected'],['outstanding_cents','Still to collect']];
    draw(heading('Class analytics','Payments are shown on the first class date of each batch.')+
      `<form class="ap-form ab-panel ab-filter">${select('Class batch','batch',[['','All batches'],...batches.map(b=>[b.id,b.title+' · '+formatDate(b.first_day)])])}
      ${field('From','start','','date')}${field('Through','end','','date')}<button type="submit" class="ap-button">Apply filters</button></form><div data-report></div>`);
    const report=root.querySelector('[data-report]');
    const display=rows=>{
      const sum=key=>rows.reduce((n,r)=>n+Number(r[key]),0);
      report.innerHTML=`<div class="ab-metrics">${metric('Seats reserved',sum('reserved')+' / '+sum('capacity'))}${measures.map(([key,label])=>metric(label,money(sum(key)))).join('')}</div>
        <h3>By batch</h3><div class="ab-list">${rows.map(b=>`<article class="ab-panel"><h3><a href="#bookings/${b.id}">${esc(b.title)}</a></h3><p>${esc(datesLabel(b.dates))} · ${b.reserved} / ${b.capacity} seats</p>
        <dl class="ab-amounts">${measures.map(([key,label])=>`<div><dt>${label}</dt><dd>${money(b[key])}</dd></div>`).join('')}</dl></article>`).join('')||empty('No batches in this timeframe.')}</div>`;
    };
    display(batches);
    formSubmit(root.querySelector('.ab-filter'),async data=>display(await api('analytics',{batch_id:data.get('batch')||null,start:data.get('start')||null,end:data.get('end')||null})));
    return;
  }
  if(id){const b=batches.find(batch=>batch.id===id);if(b)return roster(b);draw(empty('This class batch could not be found.'));return;}
  draw(heading('Bookings & payments','Reserve seats for a group and review its class payments.',button('New class batch','new-batch'))+
    `<div class="ab-list ab-batches">${batches.map(batchCard).join('')||empty('No class batches yet.','Create a batch with its dates, fees and maximum seats.')}</div>`);
  root.querySelector('[data-action=new-batch]').onclick=newBatch;
}
