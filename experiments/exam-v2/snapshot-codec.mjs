// Lossless JSON snapshot codec for an isolated migration experiment.
// Keep the dictionary and references on the authenticated server, never the public player.
const clone=value=>JSON.parse(JSON.stringify(value));
export function stable(value) {
 if(Array.isArray(value)) return '['+value.map(stable).join(',')+']';
 if(value!==null&&typeof value==='object') return '{'+Object.keys(value).sort().map(k=>JSON.stringify(k)+':'+stable(value[k])).join(',')+'}';
 return JSON.stringify(value);
}
export function createSnapshotCodec(){
 const dictionary=[], ids=new Map();
 function encode(sections){
  if(!Array.isArray(sections))throw new Error('Invalid sections');
  return sections.map(section=>{
   if(!Array.isArray(section.questions))throw new Error('Invalid questions');
   const {questions,...sectionFields}=section;
   const refs=questions.map(q=>{
    if(!q||!Array.isArray(q.options))throw new Error('Invalid options');
    const {options,correctIndex,...fields}=q;
    const sorted=options.map((value,index)=>({value,index,key:stable(value)})).sort((a,b)=>a.key<b.key?-1:a.key>b.key?1:a.index-b.index);
    const base={...fields,options:sorted.map(x=>x.value)}, key=stable(base);
    let id=ids.get(key);
    if(id===undefined){id=dictionary.length;ids.set(key,id);dictionary.push(JSON.parse(key));}
    const order=options.map((_,index)=>sorted.findIndex(x=>x.index===index));
    return {id,order,...(Object.hasOwn(q,'correctIndex')?{correctIndex}:{})};
   });
   return {...sectionFields,questions:refs};
  });
 }
 return {dictionary,encode,decode:sections=>decodeSnapshot(dictionary,sections)};
}
export function decodeSnapshot(dictionary,sections){
 return sections.map(section=>({...section,questions:section.questions.map(ref=>{
  const base=dictionary[ref.id];
  if(!base||!Array.isArray(ref.order)||ref.order.length!==base.options.length||new Set(ref.order).size!==base.options.length||ref.order.some(x=>!Number.isInteger(x)||x<0||x>=base.options.length))throw new Error('Invalid snapshot reference');
  return {...clone(base),options:ref.order.map(i=>clone(base.options[i])),...(Object.hasOwn(ref,'correctIndex')?{correctIndex:ref.correctIndex}:{})};
 })}));
}
