import connection from '../../content/connection.json' with {type:'json'};
const json=(status,body)=>Response.json(body,{status,headers:{'cache-control':'no-store'}});
const tables={contact:'contact_enquiries',prayer:'contact_enquiries',first_time_visitor:'first_time_visitors',testimony:'testimonies'};
const subjects={
 contact:'Re: your message to City of David Canterbury',
 prayer:'Re: your prayer request',
 first_time_visitor:'Re: your visit to City of David Canterbury',
 testimony:'Re: your testimony'
};

// A staff reply sent to the person who filled in a form. The record is read with the
// staff member's own token, so row-level security decides what they may reply to.
export async function onRequest({request,env},fetcher=fetch){
 if(request.method!=='POST')return json(405,{error:'Method not allowed'});
 const token=(request.headers.get('authorization')||'').replace(/^Bearer\s+/i,'');
 const key=connection.publishableKey,url=connection.url;
 if(!token||!key||!url)return json(401,{error:'Sign in to the church office first.'});
 if(Number(request.headers.get('content-length'))>12000)return json(413,{error:'That reply is too long.'});
 let input;
 try{input=JSON.parse(await request.text())}catch{return json(400,{error:'Invalid reply.'})}
 const kind=String(input.kind||''),body=String(input.body||'').trim();
 const uuid=/^[0-9a-f-]{36}$/i;
 if(!tables[kind]||!uuid.test(input.record_id||'')||!uuid.test(input.reply_key||'')||!body||body.length>5000)
  return json(400,{error:'Check the reply and try again.'});

 const headers={apikey:key,authorization:`Bearer ${token}`,'content-type':'application/json'};
 let user;
 try{
  const response=await fetcher(`${url}/auth/v1/user`,{headers});
  if(!response.ok)return json(401,{error:'Your sign-in has expired. Sign in again.'});
  user=await response.json();
 }catch{return json(503,{error:'Could not verify your church office sign-in.'})}

 let record;
 try{
  // Enquiries carry the website they came from, so a ministry reply stays with that site.
  const columns=tables[kind]==='contact_enquiries'?'id,full_name,email,source':'id,full_name,email';
  const response=await fetcher(`${url}/rest/v1/${tables[kind]}?id=eq.${encodeURIComponent(input.record_id)}&select=${columns}`,{headers});
  record=(await response.json())?.[0];
 }catch{return json(503,{error:'Could not open that submission.'})}
 if(!record?.email)return json(403,{error:'You do not have access to that submission.'});

 const resendKey=env?.RESEND_API_KEY,from=env?.RESEND_FROM;
 if(!resendKey||!from)return json(503,{error:'Email sending is not switched on yet. Ask the administrator to add the Resend settings.'});
 const replyTo=env?.RESEND_REPLY_TO||'rccgcodcanterbury@gmail.com';
 const text=`Hello ${record.full_name},\n\n${body}\n\n—\nRCCG City of David Canterbury\nYou can reply to this email and it will reach the church team.`;
 try{
  const response=await fetcher('https://api.resend.com/emails',{method:'POST',
   headers:{authorization:`Bearer ${resendKey}`,'content-type':'application/json','Idempotency-Key':`cod-reply-${input.reply_key}`},
   body:JSON.stringify({from,to:[record.email],reply_to:replyTo,subject:subjects[kind],text})});
  if(!response.ok)return json(502,{error:'The email could not be sent. Please try again.'});
 }catch{return json(503,{error:'The email could not be sent. Please try again.'})}

 // The reply is on its way; record it so the team can see what was said.
 let recorded=false;
 try{
  const response=await fetcher(`${url}/rest/v1/intake_replies?on_conflict=reply_key`,{method:'POST',
   headers:{...headers,prefer:'resolution=ignore-duplicates,return=minimal'},
   body:JSON.stringify({reply_key:input.reply_key,record_kind:kind,record_id:input.record_id,sent_by:user.id,sent_by_email:user.email,body,source:record.source??null})});
  recorded=response.ok;
 }catch{/* The email was sent; only the saved copy is missing. */}
 return json(200,{ok:true,recorded});
}
