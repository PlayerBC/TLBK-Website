import {escapeHtml as esc, formatDate, money} from './client.js?v=approved-20261002-1';
import {academyBookingApi, academyBookingProof} from './academy-booking-client.js?v=group-guardians-1';
import {renderPaymentOptions, bindPaymentOptions} from './payment-options.js?v=class-bookings-1';

const root = document.getElementById('family-booking');
const stages = {deposit:'Down payment', full:'Full payment', balance:'Remaining balance'};
let generation = 0;

function display(booking, access, version) {
  document.title = 'Group class booking · TLB Academy';
  const canPay = !booking.cancelled && !booking.proof_pending && booking.due_now > 0;
  const quote = {...booking, total_cents:booking.due_now};
  const guidance = booking.cancelled ? 'This booking is closed.' : booking.paid_cents > 0
    ? 'Your class slots are confirmed for all the dates below.'
    : booking.proof_pending ? 'We’ll confirm your slots once we verify your payment.'
    : 'Send your payment and upload a receipt to secure your class slots.';
  root.innerHTML = `<div class="ab-family-heading"><p class="ap-category">Group booking · ${esc(booking.reference)}</p>
    <h1>${esc(booking.title)}</h1><p>${esc(booking.dates.map(formatDate).join(' · '))}</p>
    <strong class="ap-pill">${esc(booking.status)}</strong><p>${guidance}</p></div>
    <section class="ab-panel"><h2>Students</h2><ul class="ab-students">${booking.children.map(child=>`<li><span>${esc(child.name)}</span><span>${money(booking.fee_cents)}</span></li>`).join('')}</ul>
    <dl class="ab-amounts"><div><dt>Class fees</dt><dd>${money(booking.total_cents)}</dd></div>
    <div><dt>Paid</dt><dd>${money(booking.paid_cents)}</dd></div><div><dt>Remaining balance</dt><dd>${money(booking.balance_cents)}</dd></div></dl></section>
    ${canPay ? `<section class="ab-panel"><h2>${stages[booking.stage]} · ${money(booking.due_now)}</h2>
      ${booking.proof_declined?'<p role="status">We couldn’t verify the previous receipt. Check the payment details and upload a new one.</p>':''}
      ${renderPaymentOptions(quote)}<form class="ap-form" id="family-proof">
      <label>Payment receipt<input type="file" name="proof" accept="image/jpeg,image/png,image/webp,image/heic,image/heif,.heic,.heif" required></label>
      <label>Payment reference (optional)<input name="reference" maxlength="200"></label>
      <button class="ap-button" type="submit">Submit payment proof</button><p role="status" data-feedback></p></form></section>` : ''}
    ${booking.newsletter_available ? `<section class="ab-panel"><h2>Academy newsletter</h2><p>You asked for Academy class news. Confirm your email to subscribe. You can unsubscribe in any newsletter.</p><button type="button" class="ap-button secondary" data-newsletter>Confirm newsletter signup</button><p data-consent-status role="status"></p></section>` : ''}
    <button class="ap-button secondary" type="button" data-refresh>Refresh booking status</button>`;
  root.removeAttribute('aria-busy');
  root.querySelector('[data-refresh]').onclick = load;
  const subscribe = root.querySelector('[data-newsletter]');
  if (subscribe) subscribe.onclick = async () => {
    subscribe.disabled = true;
    const feedback = root.querySelector('[data-consent-status]');
    try { await academyBookingApi('confirm_newsletter',access); booking.newsletter_available=false; feedback.textContent='Your Academy newsletter subscription is confirmed.'; subscribe.hidden=true; }
    catch (error) { feedback.textContent=error.message; subscribe.disabled=false; }
  };
  if (!canPay) return;
  bindPaymentOptions(root, quote);
  const form = root.querySelector('#family-proof');
  form.onsubmit = async event => {
    event.preventDefault();
    const button = form.querySelector('button[type=submit]'), feedback = form.querySelector('[data-feedback]');
    if (button.disabled) return;
    button.disabled = true; feedback.textContent = 'Submitting your receipt…';
    try {
      const submitted=await academyBookingProof(form.elements.proof.files[0], {id:access.id,token:access.token,revision:booking.revision}, form.elements.reference.value.trim());
      if(version!==generation)return;
      display({...submitted,newsletter_available:booking.newsletter_available},access,version);
      root.querySelector('h1').scrollIntoView({block:'start'});
    } catch (error) {
      feedback.textContent = error.message || 'Your receipt could not be submitted. Refresh the booking to check its status.';
    } finally { button.disabled = false; }
  };
}
async function load() {
  const version = ++generation, fragment = new URLSearchParams(location.hash.slice(1));
  const access = {id:fragment.get('booking'), token:fragment.get('token')};
  if (fragment.has('newsletter')) access.newsletter = fragment.get('newsletter');
  root.setAttribute('aria-busy', 'true');
  try {
    if (fragment.has('registration') && access.token) {
      const {showParentRegistration}=await import('./academy-parent-registration.js?v=group-guardians-1');
      if(version===generation)await showParentRegistration(root,{id:fragment.get('registration'),token:access.token},()=>version===generation);
      return;
    }
    if (!access.id || !access.token) throw new Error('Open the complete private link from TLB Academy.');
    const booking=await academyBookingApi('family', access);
    if(version===generation)display(booking,access,version);
  } catch (error) {
    if(version!==generation)return;
    root.removeAttribute('aria-busy');
    root.innerHTML = `<h1>Group class booking</h1><p role="alert">${esc(error.message || 'This booking could not be opened.')}</p><button class="ap-button" data-retry>Try again</button>`;
    root.querySelector('[data-retry]').onclick = load;
  }
}
window.addEventListener('hashchange',()=>{root.textContent='Opening your booking…';load();});
load();
