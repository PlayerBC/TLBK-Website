import {escapeHtml as esc, formatDate, money} from './client.js?v=approved-20261002-1';
import {academyBookingApi} from './academy-booking-client.js?v=group-guardians-1';
import {bindGuardianFields, familyClassUrl, parentFields, readFamily, studentFields} from './academy-registration-form.js?v=group-guardians-1';

export async function showParentRegistration(root, access, isCurrent) {
  const invitation = await academyBookingApi('registration',access);
  if (!isCurrent()) return;

  function resume(result) {
    if (result.state === 'submitted') {
      location.replace(familyClassUrl('booking',result.booking,result.token));
      return true;
    }
    if (result.state === 'closed') {
      root.innerHTML='<h1>Registration link closed</h1><p>This link has been withdrawn. Contact TLB Academy if you would like to register.</p>';
      root.removeAttribute('aria-busy');
      return true;
    }
    return false;
  }
  if (resume(invitation)) return;
  const count=invitation.student_count;
  const total=count*invitation.fee_cents;
  const deposit=invitation.plan==='deposit' && invitation.deposit_cents>0 && invitation.deposit_cents<invitation.fee_cents;
  const due=deposit ? count*invitation.deposit_cents : total;
  document.title='Group registration · '+invitation.title+' · TLB Academy';
  root.innerHTML=`<header class="ab-family-heading"><p class="ap-category">Group registration</p>
    <h1>${esc(invitation.title)}</h1><p>${esc(invitation.dates.map(formatDate).join(' · '))}</p></header>
    <section class="ab-panel"><h2>Registration for ${count} ${count===1?'student':'students'}</h2>
    <dl class="ab-amounts"><div><dt>Fee per student</dt><dd>${money(invitation.fee_cents)}</dd></div>
    <div><dt>Total class fees</dt><dd>${money(total)}</dd></div>
    <div><dt>${deposit?'Down payment':'Full payment'} to secure your slots</dt><dd>${money(due)}</dd></div></dl></section>
    <form class="ap-form ab-form ab-panel" id="family-registration"><h2>Group contact</h2>${parentFields(true)}
    ${Array.from({length:count},(_,index)=>studentFields(index+1)).join('')}
    <button type="submit" class="ap-button">Continue to payment</button><p role="alert" tabindex="-1" data-feedback hidden></p></form>`;
  root.removeAttribute('aria-busy');
  const form=root.querySelector('form');
  bindGuardianFields(form);
  const button=form.querySelector('[type=submit]'), feedback=form.querySelector('[data-feedback]');
  form.onsubmit=async event=>{
    event.preventDefault();
    if(button.disabled)return;
    button.disabled=true;
    feedback.hidden=true;
    try {
      const result=await academyBookingApi('submit_registration',{...access,...readFamily(form)});
      if(isCurrent())resume(result);
    } catch(error) {
      if(isCurrent()){
        feedback.textContent=error.message || 'Your details could not be saved. Try again.';
        feedback.hidden=false;feedback.focus();
      }
    } finally {button.disabled=false;}
  };
}
