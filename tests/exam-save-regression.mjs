// Run with Node.js >= 20: node tests/exam-save-regression.mjs
// Isolated regression tests using the actual saveState source and an in-memory DB mock.
// Does not hit Supabase, create students, or measure hosted load.
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
const full=readFileSync(new URL('../supabase/functions/nafes-exam/assessments.ts',import.meta.url),'utf8');
const source=full.slice(full.indexOf('export async function saveState('),full.indexOf('export function recoveryPatch(')).replace('export async function saveState(db:any,a:Row,body:Row)','async function saveState(db,a,body)');
const saveState=new Function('fail','finish','cleanAnswers','flat','must',source+'\nreturn saveState;')(
 (m,status)=>{throw Object.assign(new Error(m),{status});},
 async (_db,a,answers)=>({...a,answers:answers??a.answers,submitted_at:new Date().toISOString()}),
 (qs,raw)=>Object.fromEntries(Object.entries(raw||{}).filter(([k,v])=>qs.some(q=>q.id===k)&&Number.isInteger(v)&&v>=0&&v<4)),
 a=>a.rendered_sections.flatMap(s=>s.questions),r=>r.data
);
function makeAttempt(id='demo',age=1000,lease=44000,answers={}){
 const now=Date.now(),start=now-age;
 return {id,started_at:new Date(start).toISOString(),section_started_at:new Date(start).toISOString(),expires_at:new Date(start+60000).toISOString(),lease_until:new Date(now+lease).toISOString(),section_index:0,cursor:0,version:1,answers,config:{settings:{allow_back:true,break_minutes:0}},rendered_sections:[{duration_minutes:1,questions:[{id:'q'},{id:'r'}]}]};
}
function mock(){
 let writes=0;
 const db={from:()=>({update:(u)=>{writes++;return{eq:()=>({eq:()=>({is:()=>({select:()=>({maybeSingle:async()=>({data:{...u,submitted_at:null}})})})})})}}})};
 return {db,writes:()=>writes};
}
const body=(action,answers={},extra={})=>({action,answers,cursor:0,expected_section:0,...extra});
{
 const m=mock();await assert.rejects(saveState(m.db,makeAttempt(),body('assessment_finish')),e=>e.status===409);assert.equal(m.writes(),0);
 await assert.rejects(saveState(m.db,makeAttempt('timer',20000),body('assessment_finish',{q:1},{finish_reason:'timer'})),e=>e.status===409);
 assert.ok((await saveState(m.db,makeAttempt('normal',20000),body('assessment_finish',{q:1}))).submitted_at);
 assert.ok((await saveState(m.db,makeAttempt('expiry',70000),body('assessment_finish',{}, {finish_reason:'timer'}))).submitted_at);
}
{
 const m=mock();const a=makeAttempt();const saved=await saveState(m.db,a,body('assessment_save'));assert.equal(saved.version,1);assert.equal(m.writes(),0);
 await saveState(m.db,makeAttempt('lease',1000,1000),body('assessment_save'));assert.equal(m.writes(),1);
 await saveState(m.db,a,body('assessment_save',{q:1}));assert.equal(m.writes(),2);
 await saveState(m.db,makeAttempt('change',1000,44000,{q:1}),body('assessment_save',{q:0}));assert.equal(m.writes(),3);
 await saveState(m.db,a,body('assessment_save',{}, {cursor:1}));assert.equal(m.writes(),4);
 const stale=await saveState(m.db,a,body('assessment_save',{q:2},{expected_section:1}));assert.equal(stale,a);assert.equal(m.writes(),4);
}
const attempts=500;
const checks=await Promise.all(Array.from({length:attempts},async(_,i)=>{
 const m=mock(),a=makeAttempt('synthetic-'+i);
 const b=await saveState(m.db,a,body('assessment_save',{q:i%4}));
 const h=await saveState(m.db,b,body('assessment_save',{q:i%4}));
 assert.equal(h.id,a.id);assert.equal(h.answers.q,i%4);assert.equal(m.writes(),1);
 return h;
}));
assert.equal(new Set(checks.map(x=>x.id)).size,attempts);
console.log('PASS: saveState regression; 500 isolated synthetic attempts; 500 unchanged writes avoided. NOT a hosted load test.');
