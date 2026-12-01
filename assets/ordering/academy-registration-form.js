import {escapeHtml as esc} from './client.js?v=approved-20261002-1';

export function familyClassUrl(kind, id, token) {
  const url = new URL('/academy/payment/', location.origin);
  url.hash = new URLSearchParams({[kind]:id, token}).toString();
  return url.href;
}

const channels = [['mobile','Mobile number'],['messenger','Messenger'],['viber','Viber'],['instagram','Instagram']];

const input = (label,name,type='text',attrs='') =>
  `<label>${label}<input type="${type}" name="${name}" ${attrs}></label>`;

export function parentFields(selfRegistration = false) {
  return `${input('Primary contact name','parent_name','text','required maxlength="160" autocomplete="section-primary name"')}
    <div class="ab-fields">${channels.map(([key,label])=>input(label,key,key==='mobile'?'tel':'text',
      key==='mobile'?'maxlength="300" autocomplete="section-primary tel"':'maxlength="300"')).join('')}</div>
    ${input('Primary contact email (optional)','email','email','maxlength="254" autocomplete="section-primary email"')}
    <p class="ap-small ap-muted">${selfRegistration
      ? 'Include at least one way to reach you. Add your email to receive the payment request and slot confirmation.'
      : 'Include at least one way to reach the primary contact. Add their email for payment requests and slot confirmations.'}</p>
    <label class="ap-check"><input type="checkbox" name="newsletter_requested">${selfRegistration
      ? 'I would also like the TLB Academy newsletter.' : 'The primary contact also asked to receive the Academy newsletter'}</label>
    <div class="ab-guardians"><div data-guardian-rows></div><button class="ap-button secondary ab-add-guardian" type="button" data-add-guardian>
      <span aria-hidden="true">+</span> Add guardian</button></div>`;
}

export function bindGuardianFields(form) {
  const rows=form.querySelector('[data-guardian-rows]'), add=form.querySelector('[data-add-guardian]');
  let sequence=0;
  add.onclick=()=>{
    const section='section-guardian'+(++sequence);
    rows.insertAdjacentHTML('beforeend',`<fieldset data-guardian><legend>Additional guardian <span data-guardian-number>${rows.childElementCount+1}</span></legend>
      <div class="ab-fields">${input('Guardian name','guardian_name','text',`required maxlength="160" autocomplete="${section} name"`)}
      ${input('Mobile number (optional)','guardian_mobile','tel',`maxlength="300" autocomplete="${section} tel"`)}</div>
      <details><summary>More contact options</summary><div class="ab-fields">
      ${channels.slice(1).map(([key,label])=>input(label,'guardian_'+key,'text','maxlength="300"')).join('')}
      ${input('Guardian email (optional)','guardian_email','email',`maxlength="254" autocomplete="${section} email"`)}</div></details>
      <button type="button" class="ap-button secondary small" data-remove-guardian>Remove guardian</button></fieldset>`);
    const row=rows.lastElementChild;
    row.querySelector('[name=guardian_name]').focus();
    row.addEventListener('invalid',event=>{const details=event.target.closest('details');if(details)details.open=true;},true);
    row.querySelector('[data-remove-guardian]').onclick=()=>{
      const next=row.nextElementSibling?.querySelector('[name=guardian_name]')||add;
      row.remove();
      [...rows.children].forEach((item,index)=>item.querySelector('[data-guardian-number]').textContent=index+1);
      next.focus();
    };
  };
}

export function studentFields(number, removable = false) {
  return `<fieldset data-child><legend>Student <span data-number>${esc(number)}</span></legend>
    <div class="ab-fields"><label>Student name<input type="text" name="student_name" maxlength="160" required></label>
    <label>Age<input type="number" name="age" min="0" max="120" step="1" inputmode="numeric" required></label></div>
    <label>Food allergies<textarea name="allergies" placeholder="Enter allergies or “None known”" maxlength="2000" required></textarea></label>
    ${removable ? '<button type="button" class="ap-button secondary small" data-remove>Remove student</button>' : ''}</fieldset>`;
}

export function readFamily(form) {
  const data = new FormData(form);
  const contacts = Object.fromEntries(channels.map(([key])=>[key, data.get(key).trim()]));
  const email = data.get('email').trim();
  if (!email && !Object.values(contacts).some(Boolean)) throw new Error('Enter at least one way to reach the primary contact.');
  if (data.has('newsletter_requested') && !email) throw new Error('Enter the primary contact email for the Academy newsletter.');
  const children = [...form.querySelectorAll('[data-child]')].map(row=>({
    name:row.querySelector('[name=student_name]').value.trim(), age:Number(row.querySelector('[name=age]').value),
    allergies:row.querySelector('[name=allergies]').value.trim()
  }));
  const guardians=[...form.querySelectorAll('[data-guardian]')].map(row=>{
    const name=row.querySelector('[name=guardian_name]').value.trim();
    if(!name)throw new Error('Enter a name for each additional guardian or remove their entry.');
    const guardian={name};
    for(const key of ['email',...channels.map(([key])=>key)]){
      const value=row.querySelector(`[name=guardian_${key}]`).value.trim();
      if(value)guardian[key]=value;
    }
    return guardian;
  });
  return {parent_name:data.get('parent_name').trim(), contacts, email, newsletter_requested:data.has('newsletter_requested'), children, guardians};
}
