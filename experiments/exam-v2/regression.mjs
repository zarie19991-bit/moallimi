import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {stable,createSnapshotCodec} from './snapshot-codec.mjs';

const player=await readFile(new URL('../../e-player-demo-fix.js',import.meta.url),'utf8');
const start=player.indexOf('function pendingAnswerChanges(');
assert.ok(start>=0);
const end=player.indexOf('\n',start);
const pending=new Function(player.slice(start,end)+';return pendingAnswerChanges;')();
assert.deepEqual(pending({a:0,b:1},{a:0,b:1}),{});
assert.deepEqual(pending({a:0,b:2},{a:1,b:2}),{a:0});
assert.deepEqual(pending({a:0},{}),{a:0});
assert.deepEqual(pending({a:3,b:2},{a:0,b:2}),{a:3});
const fixtures=Array.from({length:500},(_,student)=>[
 {subject:'reading',duration_minutes:45,questions:Array.from({length:60},(_,i)=>{
  const options=['الأول','الثاني','الثالث','الرابع'],n=(student+i)%4;
  return {id:'q'+i,question:'السؤال '+i+' '+('محتوى سياق تعليمي '.repeat(15)),context:'نص قرائي '+('سياق '.repeat(40)),options:options.slice(n).concat(options.slice(0,n)),correctIndex:(4-n)%4,indicator:1,cognitive_level:'application',explanation:'شرح '+i};
 })}
]);
const codec=createSnapshotCodec(),encoded=fixtures.map(codec.encode);
for(let i=0;i<fixtures.length;i++)assert.equal(stable(codec.decode(encoded[i])),stable(fixtures[i]));
assert.equal(codec.dictionary.length,60);
const special=[{subject:'math',questions:[{id:'x',options:['a','a','b','c'],correctIndex:1},{id:'y',options:[{x:1},'b',null,0],correctIndex:3}]}];
assert.equal(stable(codec.decode(codec.encode(special))),stable(special));
console.log('PASS: lossless snapshot round trips for 500 synthetic attempts; answer delta checks. Not a network load test.');

// Execute the existing production grading and public-projection functions against restored snapshots.
const engine=await readFile(new URL('../../supabase/functions/nafes-exam/assessment-engine.ts',import.meta.url),'utf8');
const gradeStart=engine.indexOf('function gradeQuestions('),gradeEnd=engine.indexOf('export function permuteQuestion(',gradeStart);
assert.ok(gradeStart>=0&&gradeEnd>gradeStart);
const engineJs=engine.slice(gradeStart,gradeEnd).replaceAll('export ','').replaceAll(':Row[]','').replaceAll(':Row','');
const {gradeSections,publicSections}=new Function(engineJs+'return {gradeSections,publicSections}')();
for(let n=0;n<500;n++){
 const fixture=['science','math','reading'].map((subject,s)=>({subject,duration_minutes:30,questions:Array.from({length:20},(_,i)=>({id:subject+i,question:subject+' '+i,context:'سياق',options:['أ','ب','ج','د'].map((_,j)=>['أ','ب','ج','د'][(j+n+i)%4]),correctIndex:(4-(n+i)%4)%4,explanation:'شرح',indicator:s+1}))}));
 const answers={};for(const q of fixture.flatMap(s=>s.questions)){if((n+q.indicator)%7!==0)answers[q.id]=(n+q.id.length)%4;}
 const restored=codec.decode(codec.encode(fixture));
 assert.deepEqual(gradeSections(restored,answers),gradeSections(fixture,answers));
 for(const s of publicSections(restored))for(const q of s.questions){assert.ok(!Object.hasOwn(q,'correctIndex'));assert.ok(!Object.hasOwn(q,'explanation'));}
}
console.log('PASS: 500 three-subject grading and public projection regression cases.');
