import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createServer} from 'node:http';
import {extname} from 'node:path';
import {auditHarness} from './academy-audit-harness.mjs';
import {renderEmail} from '../../supabase/functions/_shared/emails.ts';

const mobile=process.env.PLAYWRIGHT_CHANNEL==='webkit';
const s=await auditHarness(mobile?'webkit':'chrome');
const {db,h,origin}=s;
const source=await readFile('assets/ordering/client.js','utf8');
function clientTransform(stub){
  for(const name of ['money','manilaDate','formatDate']){
    const start=source.indexOf('export function '+name+'('),end=source.indexOf('\n}',start)+2;
    stub=stub.replace('export const '+name+'=async()=>({});',()=>source.slice(start,end));
  }
  return stub;
}
const device=mobile?{isMobile:true,hasTouch:true,deviceScaleFactor:3}:{};
const bookings=(actor,a,p)=>s.serial(()=>h.as(actor,()=>h.scalar('select public.academy_booking_api($1,$2::jsonb)',[a,JSON.stringify(p)])));
const files=new Map();
const mockHost='https://academy-db.test';
let handler;
globalThis.Deno={env:{get:k=>({SUPABASE_URL:mockHost,SUPABASE_SERVICE_ROLE_KEY:'fixture-only',ALLOWED_ORIGINS:origin})[k]},serve:fn=>handler=fn};
await import('../../supabase/functions/academy-payment-proof/index.ts');
const originalFetch=globalThis.fetch;
globalThis.fetch=async(input,init={})=>{
  const url=new URL(input);
  assert.equal(url.origin,mockHost);
  if(url.pathname==='/rest/v1/rpc/academy_booking_proof'){
    const {p_action,p_payload}=JSON.parse(init.body);
    try{return Response.json(await s.serial(()=>h.as(null,()=>h.scalar('select public.academy_booking_proof($1,$2::jsonb)',[p_action,JSON.stringify(p_payload)]),'service_role')));}
    catch(e){return Response.json({message:e.message},{status:400});}
  }
  const prefix='/storage/v1/object/academy-payment-proofs/';
  if(init.method==='POST'&&url.pathname.startsWith(prefix)){
    const path=url.pathname.slice(prefix.length);files.set(path,Buffer.from(init.body));
    await s.serial(()=>db.query("insert into storage.objects(bucket_id,name) values('academy-payment-proofs',$1)",[path]));
    return Response.json({Key:path});
  }
  throw Error('Unexpected local fixture endpoint '+url.pathname);
};

async function pageFor(actor){
  const {page,context}=await s.pageFor(actor,mobile?430:1280,{height:mobile?932:900,clientTransform,...device});
  await page.route('**/rest/v1/rpc/academy_booking_api',async route=>{
    const {p_action,p_payload}=route.request().postDataJSON();
    try{await route.fulfill({json:await bookings(actor,p_action,p_payload)});}
    catch(e){await route.fulfill({status:400,json:{message:e.message,code:e.code}});}
  });
  await page.route('**/storage/v1/object/sign/academy-payment-proofs/**',async route=>{
    const path=route.request().url().split('/academy-payment-proofs/')[1];
    const allowed=await s.serial(()=>h.as(actor,()=>h.scalar('select public.academy_booking_proof_readable($1)',[path])));
    await route.fulfill({status:allowed?200:403,json:allowed?{signedURL:'/object/sign/academy-payment-proofs/'+path+'?token=fixture'}:{message:'denied'}});
  });
  await page.route('**/storage/v1/object/sign/academy-payment-proofs/*/*?token=fixture',async route=>{
    const path=new URL(route.request().url()).pathname.split('/academy-payment-proofs/')[1];
    await route.fulfill({body:files.get(path),contentType:'image/webp'});
  });
  return {page,context};
}
// A real loopback HTTP upload preserves native WebKit multipart file bodies.
const server=createServer(async(req,res)=>{
  try {
    const path=new URL(req.url,'http://localhost').pathname;
    if(req.method==='POST'){
      const chunks=[];for await(const chunk of req)chunks.push(chunk);
      const bytes=Buffer.concat(chunks);
      if(path==='/rest/v1/rpc/academy_booking_api'){
        const {p_action,p_payload}=JSON.parse(bytes);res.setHeader('Content-Type','application/json');
        res.end(JSON.stringify(await bookings(null,p_action,p_payload)));return;
      }
      assert.equal(path,'/functions/v1/academy-payment-proof');
      const reply=await handler(new Request(mockHost+path,{method:'POST',headers:{'content-type':req.headers['content-type'],origin},body:bytes}));
      res.writeHead(reply.status,{'Content-Type':'application/json'});res.end(await reply.text());return;
    }
    const file=path==='/academy/payment/'?'academy/payment/index.html':path.slice(1);
    if(!/^(academy\/payment\/index\.html|assets\/[\w./-]+)$/.test(file)||file.includes('..')){res.writeHead(404).end();return;}
    res.setHeader('Content-Type',({'.js':'text/javascript','.css':'text/css','.html':'text/html','.png':'image/png'})[extname(file)]||'application/octet-stream');
    if(file==='assets/ordering/config.js'){res.end("export const config={supabaseUrl:location.origin,supabasePublishableKey:'local-test'};");return;}
    if(file==='assets/ordering/client.js'){res.end(source.slice(source.indexOf('export function money('),source.indexOf('export function toast('))+'\nexport const ready=Promise.resolve(),auth=null;');return;}
    res.end(await readFile(file));
  }catch(e){res.writeHead(400,{'Content-Type':'application/json'}).end(JSON.stringify({message:e.message}));}
});
await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
try{
  const {page:admin}=await pageFor(h.ids.owner);
  await admin.goto(origin+'/academy/admin#bookings');
  const click=(page,name)=>page.getByRole('button',{name,exact:true}).click();
  await click(admin,'New class batch');
  await admin.getByLabel('Class name',{exact:true}).fill('Example baking camp');
  const first=await h.day(65), last=await h.day(67);
  await admin.getByLabel('First date').fill(first);await admin.getByLabel('Through date').fill(last);
  await admin.getByLabel('Fee per student').fill('8000');await admin.getByLabel('Down payment per student').fill('4000');
  await admin.getByLabel('Maximum students').fill('1');await click(admin,'Create batch');await click(admin,'Reserve group seats');
  await admin.getByLabel('Primary contact name').fill('Sample family');await admin.getByLabel('Mobile number').fill('5550100');
  await admin.getByLabel('Primary contact email').fill('parent@example.test');
  await click(admin,'Add guardian');
  await admin.getByLabel('Guardian name',{exact:true}).fill('Owner-entered guardian');
  if(mobile)await admin.getByLabel('The primary contact also asked to receive the Academy newsletter').check();
  await admin.getByLabel('Student name').fill('Ada');await admin.getByLabel('Age',{exact:true}).fill('9');
  await admin.getByLabel('Food allergies').fill('Example allergy');await click(admin,'Add another student');
  await admin.getByLabel('Student name').nth(1).fill('Bea');await admin.getByLabel('Age',{exact:true}).nth(1).fill('11');
  await admin.getByLabel('Food allergies').nth(1).fill('None known');
  await click(admin,'Reserve seats');
  await admin.getByRole('heading',{name:'Reserve above capacity?'}).waitFor();
  await click(admin,'Reserve anyway');
  await admin.getByText('Owner-entered guardian',{exact:true}).waitFor();
  const link=await admin.getByLabel('Private group payment link').inputValue();
  const id=new URLSearchParams(new URL(link).hash.slice(1)).get('booking');
  await admin.getByText('Awaiting payment',{exact:true}).waitFor();
  const familyContext=await s.browser.newContext({viewport:{width:mobile?430:1280,height:mobile?932:900},...device});
  const parent=await familyContext.newPage();parent.on('pageerror',e=>s.errors.push(e.message));
  const localFamily='http://127.0.0.1:'+server.address().port+'/academy/payment/';
  await parent.goto(localFamily+new URL(link).hash);
  await parent.getByText(/secure your class slots/).waitFor();
  assert.equal(await parent.getByRole('button',{name:'Confirm newsletter signup'}).count(),0);
  if(mobile){
    const emailedLink=await h.scalar("select payload->>'url' from tlb.outbox where payload->>'booking_id'=$1",[id]);
    await parent.goto(localFamily+new URL(emailedLink).hash);
    await click(parent,'Confirm newsletter signup');await parent.getByText('Your Academy newsletter subscription is confirmed.').waitFor();
    await parent.getByText(/secure your class slots/).waitFor();
  }
  assert.ok(!(await parent.locator('body').innerText()).includes('Example allergy'));
  assert.ok((await parent.locator('.ab-students').innerText()).includes('Bea'));
  assert.equal(await parent.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),true);
  const png=await parent.evaluate(()=>{const c=document.createElement('canvas');c.width=50;c.height=32;return c.toDataURL('image/png').split(',')[1];});
  await parent.getByLabel('Payment receipt').setInputFiles({name:'receipt.png',mimeType:'image/png',buffer:Buffer.from(png,'base64')});
  await click(parent,'Submit payment proof');
  try {await parent.getByText('Proof under review',{exact:true}).waitFor({timeout:12000});}
  catch(error){throw Error('Family upload status: '+await parent.locator('[data-feedback]').textContent(),{cause:error});}
  await admin.reload();await click(admin,'View receipt');await admin.getByRole('img',{name:'Group payment receipt'}).waitFor();
  await click(admin,'Close');await click(admin,'Approve payment');await admin.getByRole('dialog').getByRole('button',{name:'Approve payment'}).click();
  await admin.getByText('Partially paid',{exact:true}).waitFor();
  await click(parent,'Refresh booking status');await parent.getByText(/Your class slots are confirmed/).waitFor();
  await click(admin,'Record balance payment');await click(admin,'Record payment');await admin.getByText('Paid in full',{exact:true}).waitFor();
  await admin.reload();await admin.getByText('Paid in full',{exact:true}).waitFor();
  const rows=(await db.query("select payload from tlb.outbox where payload->>'booking_id'=$1 order by created_at",[id])).rows;
  assert.deepEqual(rows.map(r=>r.payload.booking_event),['request','secured','payment']);
  assert.match(renderEmail(rows[0].payload).text,/secure your class slots/);
  assert.match(renderEmail(rows[1].payload).text,/Remaining balance: ₱8,000.00/);
  assert.match(renderEmail(rows[2].payload).text,/Remaining balance: ₱0.00/);
  await admin.goto(origin+'/academy/admin#class-analytics');
  await admin.getByRole('heading',{name:'Class analytics'}).waitFor();
  await admin.getByLabel('From',{exact:true}).fill(first);await admin.getByLabel('Through',{exact:true}).fill(first);
  await click(admin,'Apply filters');assert.ok((await admin.locator('[data-report]').innerText()).includes('₱16,000.00'));
  await admin.locator('[data-report]').getByRole('link',{name:'Example baking camp',exact:true}).click();
  await click(admin,'Send registration link');
  assert.equal(await admin.getByRole('dialog').getByLabel('Primary contact name').count(),0);
  await admin.getByLabel('Number of students').fill('2');
  await click(admin,'Create registration link');
  await click(admin,'Reserve anyway');
  const addLink=await admin.getByLabel('Private registration link').inputValue();
  await click(admin,'Close');
  await admin.getByRole('heading',{name:'Awaiting registration details'}).waitFor();
  const otherDevice=await s.browser.newContext({viewport:{width:mobile?430:1280,height:mobile?932:900},...device});
  try {
    const guest=await otherDevice.newPage();guest.on('pageerror',e=>s.errors.push(e.message));
    const signup=localFamily+new URL(addLink).hash;
    await guest.goto(signup);
    await guest.getByRole('heading',{name:'Registration for 2 students'}).waitFor();
    assert.equal(await guest.getByLabel('Student name').count(),2);
    assert.equal(await guest.getByRole('button',{name:/add another|remove student/i}).count(),0);
    await guest.getByLabel('Primary contact name').fill('Parent registration sample');
    await guest.getByLabel('Viber',{exact:true}).fill('Demo Viber contact');
    assert.match(await guest.title(),/Group registration/);
    for(const name of ['Second contact','Removed guardian','Third contact']){
      await click(guest,'Add guardian');
      await guest.locator('[data-guardian]').last().getByLabel('Guardian name',{exact:true}).fill(name);
    }
    await guest.locator('[data-guardian]').nth(1).getByRole('button',{name:'Remove guardian'}).click();
    const additional=guest.locator('[data-guardian]');
    assert.equal(await additional.count(),2);
    assert.equal(await additional.nth(1).locator('legend').innerText(),'Additional guardian 2');
    await additional.first().getByText('More contact options',{exact:true}).click();
    await additional.first().getByLabel('Guardian email').fill('extra@example.test');
    await additional.nth(1).getByLabel('Mobile number').fill('Sample guardian phone');
    for (const [i,name] of ['Riley','Alex'].entries()) {
      await guest.getByLabel('Student name').nth(i).fill(name);
      await guest.getByLabel('Age',{exact:true}).nth(i).fill(String(9+i));
      await guest.getByLabel('Food allergies').nth(i).fill(i?'None known':'Sesame');
    }
    assert.equal(await guest.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),true);
    await click(guest,'Continue to payment');
    await guest.getByRole('heading',{name:'Down payment · ₱8,000.00'}).waitFor();
    await guest.waitForURL(url=>url.hash.startsWith('#booking='));
    const paymentHash=new URL(guest.url()).hash;
    await guest.goto(signup);
    await guest.waitForURL(url=>url.hash===paymentHash);
    await guest.getByRole('heading',{name:'Down payment · ₱8,000.00'}).waitFor();
    assert.equal(new URL(guest.url()).hash,paymentHash);
    assert.doesNotMatch(await guest.locator('body').innerText(),/Sesame|Second contact|Third contact|extra@example\.test/);
    await admin.reload();
    await admin.getByRole('link',{name:'Parent registration sample'}).waitFor();
    assert.equal(await admin.getByRole('heading',{name:'Awaiting registration details'}).count(),0);
    assert.equal(await admin.getByText('4 / 1',{exact:true}).count(),1);
    await admin.getByRole('link',{name:'Parent registration sample'}).click();
    await admin.getByText(/Viber: Demo Viber contact/).waitFor();
    await admin.getByText(/Allergies: Sesame/).waitFor();
    await admin.reload();
    await admin.getByRole('heading',{name:'Additional guardians'}).waitFor();
    await admin.getByText('Second contact',{exact:true}).waitFor();
    await admin.getByText('Third contact',{exact:true}).waitFor();
    await admin.getByText('Email: extra@example.test',{exact:true}).waitFor();
    assert.equal(await admin.getByText('Removed guardian',{exact:true}).count(),0);
  } finally {await otherDevice.close();}
  assert.deepEqual(s.errors,[]);
  console.log('PASS '+(mobile?'iPhone-size WebKit':'desktop Chrome')+' group booking, guardian contacts, private proof upload, approval, payment emails and class analytics');
} finally {globalThis.fetch=originalFetch;await s.close();server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
