import {auth, ready} from './client.js?v=approved-20261002-1';
import {config} from './config.js';

async function request(path, body, guest = false) {
  const key = config.supabasePublishableKey;
  let bearer = key;
  if (!guest) {
    await ready;
    const session = await auth?.getSession();
    bearer = session?.data.session?.access_token;
    if (!bearer) throw new Error('Sign in to open Academy bookings.');
  }
  const headers = {apikey:key, Authorization:'Bearer '+bearer};
  const multipart = body instanceof FormData;
  if (!multipart) headers['Content-Type'] = 'application/json';
  const response = await fetch(config.supabaseUrl+path,{method:'POST',headers,cache:'no-store',
    body:multipart ? body : JSON.stringify(body)});
  const data = await response.json().catch(()=>null);
  if (!response.ok || data==null) throw Object.assign(new Error(data?.message || data?.error || 'Could not reach Academy bookings. Try again.'),{code:data?.code});
  return data;
}
export function academyBookingApi(action, payload={}) {
  return request('/rest/v1/rpc/academy_booking_api',{p_action:action,p_payload:payload},['family','confirm_newsletter','registration','submit_registration'].includes(action));
}
export async function academyBookingProof(file, access, reference) {
  const {prepareGalleryImage} = await import('./gallery-image.js?v=approved-20261002-1');
  const prepared = (await prepareGalleryImage(file)).file;
  if (prepared.size > 5*1024*1024) throw new Error('Choose a receipt image of 5 MB or smaller.');
  const body = new FormData();
  for (const [key,value] of Object.entries(access)) body.set(key,String(value));
  body.set('file',prepared); body.set('reference',reference);
  return request('/functions/v1/academy-payment-proof',body,true);
}
export async function academyBookingProofUrl(path) {
  const object = path.split('/').map(encodeURIComponent).join('/');
  const result = await request('/storage/v1/object/sign/academy-payment-proofs/'+object,{expiresIn:300});
  const signed = result.signedURL || result.signedUrl;
  if (!signed) throw new Error('Could not open the receipt.');
  const base = new URL(config.supabaseUrl);
  const url = new URL(signed.startsWith('/object/')?'/storage/v1'+signed:signed,base);
  if (url.origin!==base.origin) throw new Error('Invalid receipt address.');
  return url.href;
}
