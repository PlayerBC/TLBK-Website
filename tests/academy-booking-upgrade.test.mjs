import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import test from 'node:test';
import {setup} from './academy-portal.mjs';
import {makeHarness} from './backend/helpers.mjs';

test('group bookings work on the deployed portal without the optional recipient comparison feature', async () => {
  const {db} = await setup({fixtures:false, excludeMigrations:[
    '_academy_visual_email_templates.sql',
    '_academy_approved_comparison_management.sql',
    '_academy_final_recipe_import.sql',
  ]});
  try {
    const h = await makeHarness(db);
    assert.equal(await h.scalar("select to_regprocedure('tlb.academy_comparison_api(text,jsonb)')"), null);
    const booking = (actor, action, payload) => h.as(actor, () =>
      h.scalar('select public.academy_booking_api($1,$2::jsonb)', [action, JSON.stringify(payload)]));
    const batch = await booking(h.ids.owner, 'create_batch', {
      request_id:randomUUID(), title:'Sample class', dates:[await h.day(7)], fee_cents:800000, deposit_cents:400000, capacity:2,
    });
    const invite = await booking(h.ids.owner, 'create_registration', {
      request_id:randomUUID(), batch_id:batch.id, student_count:1, plan:'deposit',
    });
    const registered = await booking(null, 'submit_registration', {
      id:invite.id, token:invite.token, parent_name:'Sample contact', contacts:{mobile:'Sample phone'},
      children:[{name:'Sample student', age:9, allergies:'None known'}],
    });
    const quote = await booking(null, 'family', {id:registered.booking, token:registered.token});
    assert.equal(quote.due_now, 400000);
    assert.equal(quote.total_cents, 800000);
    assert.equal(quote.status, 'Awaiting payment');
    await assert.rejects(booking(h.ids.customer, 'roster', {batch_id:batch.id}), /owner|staff|access/i);
  } finally {
    await db.close();
  }
});
