import {academyEmailUrl, escapeAcademyEmailText as esc} from './academy-email-layouts.js';

const php = new Intl.NumberFormat('en-PH', {style:'currency', currency:'PHP'});
const calendar = new Intl.DateTimeFormat('en-PH', {month:'long', day:'numeric', year:'numeric', timeZone:'Asia/Manila'});
const peso = cents => php.format(Number(cents) / 100);
const date = value => new Date(value + 'T12:00:00+08:00');
const logo = 'https://thelittlebakerkitchen.com/assets/img/brands/tlb-academy-logo.png';
const stages = {deposit:'Down payment', full:'Full payment', balance:'Balance payment'};

function classDates(values) {
  const ranges = [];
  for (const value of values) {
    const current = date(value);
    const last = ranges.at(-1);
    if (last && current.getTime() - last.end.getTime() === 86400000) last.end = current;
    else ranges.push({start:current, end:current});
  }
  return ranges.map(({start,end}) => start===end ? calendar.format(start) : calendar.formatRange(start,end)).join(' · ');
}

const colors = {
  rose: {background:'#f8e8df', ink:'#793e31', edge:'#d8a18f', check:'#edc7b6'},
  sage: {background:'#e8ecdf', ink:'#43583a', edge:'#a9b598', check:'#cdd6be'},
  oat:  {background:'#f1e9dd', ink:'#614d38', edge:'#c7b39b', check:'#e0d1ba'},
};

function eventDetails(booking) {
  const balance = peso(booking.balance_cents);
  switch (booking.booking_event) {
    case 'request': {
      const stage = stages[booking.stage] || 'Class payment';
      const amount = peso(booking.due_now);
      const alreadyConfirmed = booking.stage==='balance' || booking.paid_cents>0;
      return {
        theme:colors.rose, status:'Payment request', amountLabel:stage+' due', amount,
        preheader:`Your ${stage.toLowerCase()} is ${amount}.`,
        message:alreadyConfirmed
          ? 'Your class slots are confirmed. Use your group booking link to pay the remaining balance and upload your receipt.'
          : `To secure your class slots, send your ${stage.toLowerCase()} and upload your receipt. We’ll confirm your booking by email once we verify the payment.`,
        rows:[['Current balance',balance],['Balance after this payment',peso(booking.balance_cents-booking.due_now)]],
        action:'View payment details',
      };
    }
    case 'secured':
    case 'payment': {
      const first = booking.booking_event==='secured';
      const stage = stages[booking.payment_stage] || 'Class payment';
      const amount = peso(booking.amount_cents);
      const received = calendar.format(date(booking.received_on));
      return {
        theme:colors.sage, status:first?'Slots confirmed':'Payment receipt', amountLabel:stage+' received', amount,
        preheader:first?`Your slots are confirmed. Remaining balance: ${balance}.`:`Payment received. Your remaining balance is ${balance}.`,
        message:first?'Your class slots are confirmed for all the dates above. We look forward to baking together!'
          :booking.balance_cents===0?'Your balance payment has been verified. Your class booking is now paid in full.':'We’ve recorded your payment and updated your group booking.',
        receiptLine:`We received your ${stage.toLowerCase()} of ${amount} on ${received}.`,
        rows:[['Date received',received],['Remaining balance',balance]], action:'View group booking',
      };
    }
    case 'transferred':
      return {theme:colors.sage, status:'Transfer confirmed', amountLabel:'Payment carried over', amount:peso(booking.paid_cents),
        preheader:'Your new class dates are confirmed.', message:'Your students and their payments have moved to the batch above. Your group booking link has the updated details.',
        rows:[['Remaining balance',balance]], action:'View group booking'};
    case 'refund':
      return {theme:colors.oat, status:'Refund recorded', amountLabel:'Amount refunded', amount:peso(booking.amount_cents),
        preheader:`We recorded a refund of ${peso(booking.amount_cents)}.`,
        message:booking.cancelled?'Your refund has been recorded and your class booking has been cancelled.':'We’ve recorded your refund. Your group booking link shows the updated booking.',
        rows:[['Date refunded',calendar.format(date(booking.received_on))],['Remaining balance',balance]], action:'View group booking'};
    case 'cancelled':
      return {theme:colors.oat, status:'Booking cancelled', preheader:'Your class booking has been cancelled.',
        message:'Your group booking has been cancelled and the reserved seats have been released.',
        rows:[], action:'View group booking'};
    default: throw new Error('Unknown class booking message.');
  }
}

const sans = 'Arial,Helvetica,sans-serif';
const serif = "Georgia,'Times New Roman',serif";
const smallLabel = `font:700 11px/17px ${sans};letter-spacing:1.45px;text-transform:uppercase;`;
const table = 'role="presentation" border="0" cellpadding="0" cellspacing="0"';
const wrapText = 'overflow-wrap:anywhere;word-break:break-word;';

function gingham(theme) {
  const row = (first,second) => '<tr>'+Array.from({length:32},(_,i)=>
    `<td bgcolor="${i%2?second:first}" height="8" style="height:8px;font-size:0;line-height:0">&nbsp;</td>`).join('')+'</tr>';
  return `<table ${table} width="100%" aria-hidden="true" style="width:100%;table-layout:fixed;border-collapse:collapse">${row(theme.edge,theme.check)}${row(theme.check,theme.background)}</table>`;
}

function amountCard(event) {
  if (!event.amountLabel) return '';
  const rows = event.rows.map(([label,value],i)=>`<tr>
    <td valign="top" style="padding:${i?'5px':'0'} 10px 0 0;font:14px/21px ${sans};color:#615249">${esc(label)}</td>
    <td align="right" valign="top" style="padding:${i?'5px':'0'} 0 0;font:600 14px/21px ${sans};color:#372e28;${wrapText}">${esc(value)}</td>
  </tr>`).join('');
  return `<table ${table} width="100%" bgcolor="#fbf5e9" style="width:100%;background:#fbf5e9;border:1px solid #e5d7c3;border-radius:12px">
    <tr><td class="ab-amount" style="padding:17px 21px 13px"><h2 style="margin:0 0 3px;color:#70523b;${smallLabel}">${esc(event.amountLabel)}</h2>
      <p style="margin:0;font:normal 36px/1.15 ${serif};letter-spacing:-.7px;color:#462d20;${wrapText}">${esc(event.amount)}</p></td></tr>
    <tr><td class="ab-rows" style="padding:0 21px 16px"><table ${table} width="100%" style="width:100%;border-top:1px dashed #cbb9a2">
      <tr><td style="padding-top:11px"><table ${table} width="100%" style="width:100%">${rows}</table></td></tr></table></td></tr>
  </table>`;
}

function bookingBody(booking, event, dates, url) {
  const people = booking.students.map(student=>`<span style="display:block">${esc(student)}</span>`).join('');
  return `<table lang="en" dir="ltr" ${table} width="100%" bgcolor="#f3ede4" style="width:100%;background:#f3ede4">
    <tr><td align="center" class="ab-outer" style="padding:26px 12px">
    <!--[if mso]><table role="presentation" width="584" cellpadding="0" cellspacing="0" border="0"><tr><td><![endif]-->
    <table ${table} width="100%" align="center" bgcolor="#fffdf8" style="width:100%;max-width:584px;background:#fffdf8;border:1px solid #e0d4c3;border-radius:16px;overflow:hidden;border-spacing:0">
      <tr><td>${gingham(event.theme)}</td></tr>
      <tr><td bgcolor="${event.theme.background}" class="ab-hero" style="background:${event.theme.background};padding:24px 30px;border-bottom:1px solid ${event.theme.check}">
        <table ${table} width="100%" style="width:100%;table-layout:fixed"><tr>
          <td valign="middle" style="padding-right:12px;${wrapText}">
            <p style="margin:0 0 9px;color:${event.theme.ink};${smallLabel}"><span style="white-space:nowrap">TLB Academy</span> <span aria-hidden="true">·</span> <span style="white-space:nowrap">${esc(event.status)}</span></p>
            <h1 class="ab-title" style="margin:0 0 9px;font:normal 36px/1.07 ${serif};letter-spacing:-.8px;color:#392b23;${wrapText}">${esc(booking.class_name)}</h1>
            <p style="margin:0;font:15px/21px ${sans};color:#53483e">${esc(dates)}</p>
          </td>
          <td class="ab-mark" width="100" align="right" valign="middle" style="width:100px">
            <table ${table} bgcolor="#fffaf0" style="background:#fffaf0;border:1px solid ${event.theme.check};border-radius:50%"><tr><td align="center">
              <img class="ab-logo" src="${logo}" width="98" height="98" alt="TLB Academy" style="display:block;border:0;width:98px;height:98px;color:#372e28;font:15px ${sans}">
            </td></tr></table>
          </td>
        </tr></table>
      </td></tr>
      <tr><td class="ab-content" style="padding:24px 30px">
        ${booking.account_name?`<p style="margin:0 0 5px;font:600 16px/24px ${sans};color:#392b23;${wrapText}">Hi ${esc(booking.account_name)},</p>`:''}
        <p style="margin:0 0 18px;font:16px/24px ${sans};color:#51453d">${esc(event.message)}</p>
        ${amountCard(event)}
        <table ${table} class="ab-action" style="margin:${event.amountLabel?'18px':'0'} 0 0"><tr>
          <td bgcolor="#694329" align="center" style="background:#694329;border-radius:8px;mso-padding-alt:14px 23px">
            <a href="${esc(url)}" style="display:block;padding:14px 23px;border:1px solid #694329;border-radius:8px;color:#fffaf0;text-decoration:none;font:700 15px/20px ${sans};mso-padding-alt:0">${esc(event.action)}</a>
          </td></tr></table>
      </td></tr>
      <tr><td class="ab-details" style="padding:0 30px 22px">
        <table ${table} width="100%" style="width:100%;border-top:1px solid #e5dbce;table-layout:fixed"><tr>
          <td valign="top" width="54%" style="width:54%;padding:15px 10px 0 0;${wrapText}"><p style="margin:0 0 4px;color:#716052;${smallLabel}">${booking.students.length===1?'Student':'Students'}</p>
            <p style="margin:0;font:15px/21px ${sans};color:#392b23">${people}</p></td>
          <td valign="top" style="padding:15px 0 0;${wrapText}"><p style="margin:0 0 4px;color:#716052;${smallLabel}">Booking ref.</p>
            <p style="margin:0;font:14px/21px 'Courier New',monospace;color:#392b23">${esc(booking.reference)}</p></td>
        </tr></table>
      </td></tr>
      <tr><td align="center" bgcolor="#f6f0e5" style="background:#f6f0e5;border-top:1px solid #e5dbce;padding:13px 12px;border-radius:0 0 16px 16px">
        <p style="margin:0;font:normal 16px/22px ${serif};color:#5f4836">TLB Academy <span style="font:12px/18px ${sans};color:#705e4e">by TLB Kitchen</span></p>
      </td></tr>
    </table>
    <!--[if mso]></td></tr></table><![endif]-->
    </td></tr></table>`;
}

export function renderAcademyBookingEmail(booking) {
  const url = academyEmailUrl(booking.url);
  if (!url.startsWith('https://thelittlebakerkitchen.com/')) throw new Error('Invalid Academy email destination.');
  const event = eventDetails(booking), dates = classDates(booking.dates);
  const amounts = event.receiptLine
    ? [event.receiptLine, 'Remaining balance: '+peso(booking.balance_cents)]
    : [event.amountLabel && event.amountLabel+': '+event.amount, ...event.rows.map(([label,value])=>label+': '+value)];
  const text = ['TLB Academy by TLB Kitchen',booking.title,booking.class_name,dates,
    booking.account_name && 'Hi '+booking.account_name+',',event.message,...amounts,
    'Students: '+booking.students.join(', '),'Booking reference: '+booking.reference,event.action+': '+url].filter(Boolean).join('\n\n');
  const html = `<!doctype html><html lang="en" dir="ltr"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${esc(booking.title)}</title>
    <style>body,table,td,a{-webkit-text-size-adjust:100%;-ms-text-size-adjust:100%}table,td{mso-table-lspace:0;mso-table-rspace:0}
    @media(max-width:480px){.ab-outer{padding:12px 6px!important}.ab-hero{padding:19px 17px!important}.ab-title{font-size:29px!important}
    .ab-mark{width:78px!important}.ab-logo{width:76px!important;height:76px!important}.ab-content{padding:19px 17px!important}
    .ab-details{padding:0 17px 17px!important}.ab-amount{padding:15px 15px 11px!important}.ab-rows{padding:0 15px 14px!important}.ab-action{width:100%!important}}</style>
    </head><body style="margin:0;padding:0;background:#f3ede4">
    <div lang="en" dir="ltr" style="display:none;font-size:0;max-height:0;overflow:hidden;opacity:0;mso-hide:all">${esc(event.preheader)}</div>
    ${bookingBody(booking,event,dates,url)}</body></html>`;
  return {html,text};
}
