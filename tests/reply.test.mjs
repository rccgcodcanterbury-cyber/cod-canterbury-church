import test from 'node:test';
import assert from 'node:assert/strict';
import {handler} from '../netlify/functions/reply.mjs';

const id='11111111-1111-4111-8111-111111111111';
const key='22222222-2222-4222-8222-222222222222';
const env={RESEND_API_KEY:'test-key',RESEND_FROM:'City of David <noreply@rccgcodcanterbury.com>'};
const event=(body={})=>({httpMethod:'POST',rawUrl:'https://admin.rccgcodcanterbury.com/api/reply',
 headers:{authorization:'Bearer staff-token','content-type':'application/json'},
 body:JSON.stringify({kind:'prayer',record_id:id,reply_key:key,body:'We are praying with you this week.',...body})});
const read=response=>JSON.parse(Buffer.from(response.body,'base64').toString());

function provider({visible=true}={}){
 const calls=[];
 const fetcher=async(url,options={})=>{
  calls.push({url:String(url),options});
  if(String(url).endsWith('/auth/v1/user'))return Response.json({id:'staff-uuid',email:'office@example.test'});
  if(String(url).includes('/rest/v1/contact_enquiries'))return Response.json(visible?[{id,full_name:'Grace Adeyemi',email:'grace@example.test'}]:[]);
  if(String(url).includes('/rest/v1/intake_replies'))return new Response(null,{status:201});
  if(String(url)==='https://api.resend.com/emails')return Response.json({id:'email'});
  throw new Error(`Unexpected request ${url}`);
 };
 return {fetcher,calls};
}
const setEnv=values=>{Object.assign(process.env,values);return()=>{for(const k of Object.keys(values))delete process.env[k]}};

test('a reply emails the person and is recorded against the submission',async t=>{
 const {fetcher,calls}=provider();
 t.mock.method(globalThis,'fetch',fetcher);
 t.after(setEnv(env));
 const response=await handler(event());
 assert.equal(response.statusCode,200);
 assert.deepEqual(read(response),{ok:true,recorded:true});
 const email=calls.find(c=>c.url==='https://api.resend.com/emails');
 const sent=JSON.parse(email.options.body);
 assert.deepEqual(sent.to,['grace@example.test']);
 assert.equal(sent.reply_to,'rccgcodcanterbury@gmail.com');
 assert.match(sent.subject,/prayer request/);
 assert.match(sent.text,/Grace Adeyemi/);
 assert.match(sent.text,/praying with you/);
 assert.equal(email.options.headers['Idempotency-Key'],`cod-reply-${key}`);
 const saved=JSON.parse(calls.find(c=>c.url.includes('/intake_replies')).options.body);
 assert.equal(saved.record_kind,'prayer');
 assert.equal(saved.sent_by,'staff-uuid');
});

test('staff cannot reply to a submission their role hides',async t=>{
 const {fetcher,calls}=provider({visible:false});
 t.mock.method(globalThis,'fetch',fetcher);
 t.after(setEnv(env));
 const response=await handler(event());
 assert.equal(response.statusCode,403);
 assert.ok(!calls.some(c=>c.url==='https://api.resend.com/emails'),'no email may be sent');
});

test('invalid replies and missing email settings never send',async t=>{
 const {fetcher,calls}=provider();
 t.mock.method(globalThis,'fetch',fetcher);
 const clear=setEnv(env);
 for(const bad of [{kind:'staff_only'},{record_id:'not-a-uuid'},{body:''},{body:'a'.repeat(5001)},{reply_key:'nope'}]){
  assert.equal((await handler(event(bad))).statusCode,400,JSON.stringify(bad));
 }
 clear();
 const response=await handler(event());
 assert.equal(response.statusCode,503);
 assert.match(read(response).error,/not switched on/);
 assert.ok(!calls.some(c=>c.url==='https://api.resend.com/emails'));
});
