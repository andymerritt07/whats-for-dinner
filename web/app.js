"use strict";
/* What's for Dinner — app logic. Recipe data lives in recipes.js (TAGS, PROTEINS, RULES, AISLES, R). */

const DAYS=["Mon","Tue","Wed","Thu","Fri","Sat","Sun"];
const DAYFULL=["Monday","Tuesday","Wednesday","Thursday","Friday","Saturday","Sunday"];
const $=id=>document.getElementById(id);
const esc=s=>String(s).replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));

/* ---------- native bridge (Mac app) ---------- */
const NATIVE=!!(window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.native);
/* Opened from a phone's browser: the Mac app serves this page and answers the same commands over Wi-Fi. */
let REMOTE=!NATIVE&&/^https?:$/.test(location.protocol);
const HAS=()=>NATIVE||REMOTE;
async function native(cmd,args={}){
  let res;
  if(NATIVE){
    const raw=await window.webkit.messageHandlers.native.postMessage({cmd,args:JSON.stringify(args)});
    res=JSON.parse(raw||"null");
  }else if(REMOTE){
    if(cmd==="open"){window.open(args.url,"_blank","noopener");return {ok:true};}
    let r;
    try{r=await fetch("/api/"+cmd,{method:"POST",headers:{"Content-Type":"application/json","X-WFD":"1"},body:JSON.stringify(args),cache:"no-store"});}
    catch(e){throw new Error("Can't reach the Mac. Make sure What's for Dinner is open on it and you're on the same Wi-Fi.");}
    res=await r.json().catch(()=>null);
    if(!r.ok&&!(res&&res.error))throw new Error(`The Mac didn't answer (${r.status}).`);
  }else throw new Error("This only works in the Mac app.");
  if(res&&typeof res==="object"&&!Array.isArray(res)&&res.error)throw new Error(res.error);
  return res;
}

/* ---------- dates ---------- */
const iso=d=>`${d.getFullYear()}-${String(d.getMonth()+1).padStart(2,"0")}-${String(d.getDate()).padStart(2,"0")}`;
const parseD=s=>{const [y,m,d]=s.split("-").map(Number);return new Date(y,m-1,d);};
const addDays=(s,n)=>{const d=parseD(s);d.setDate(d.getDate()+n);return iso(d);};
const today=()=>iso(new Date());
const monday=s=>addDays(s,-((parseD(s).getDay()+6)%7));
const daysBetween=(a,b)=>Math.round((parseD(b)-parseD(a))/864e5);
const fmtDate=s=>parseD(s).toLocaleDateString(undefined,{weekday:"short",month:"short",day:"numeric"});
const shortDate=s=>parseD(s).toLocaleDateString(undefined,{month:"short",day:"numeric"});

/* ---------- state ---------- */
const KEY="whats-for-dinner-v2";
const blankKroger=()=>({locationId:"",locationName:"",modality:"PICKUP",picks:{}});
const blank=()=>({v:2,plan:null,checked:{},extras:[],shopScope:"week",protein:null,tags:[],current:null,
  avoid:[],words:[],hidden:[],people:[],ratings:[],skipped:{},dismissed:[],kroger:blankKroger()});
let S=blank();
const okId=i=>Number.isInteger(i)&&i>=0&&i<R.length;

function sanitize(){
  const b=blank();
  for(const k of Object.keys(b))if(S[k]===undefined||S[k]===null&&b[k]!==null)S[k]=b[k];
  if(!Array.isArray(S.tags))S.tags=[];
  S.tags=S.tags.filter(t=>TAGS[t]);
  if(S.protein&&!PROTEINS.includes(S.protein))S.protein=null;
  S.avoid=Array.isArray(S.avoid)?S.avoid.filter(k=>RULES[k]&&k!=="veg"):[];
  S.words=Array.isArray(S.words)?S.words.filter(w=>typeof w==="string"&&w):[];
  S.hidden=Array.isArray(S.hidden)?S.hidden.filter(okId):[];
  S.people=Array.isArray(S.people)?S.people.filter(p=>typeof p==="string"&&p):[];
  S.ratings=Array.isArray(S.ratings)?S.ratings.filter(x=>x&&okId(x.id)&&typeof x.d==="string"&&[-1,0,1].includes(x.r)):[];
  S.dismissed=Array.isArray(S.dismissed)?S.dismissed:[];
  S.extras=Array.isArray(S.extras)?S.extras.filter(x=>x&&typeof x.t==="string"):[];
  if(!S.checked||typeof S.checked!=="object")S.checked={};
  if(!S.skipped||typeof S.skipped!=="object")S.skipped={};
  S.kroger=Object.assign(blankKroger(),S.kroger||{});
  if(!S.kroger.picks||typeof S.kroger.picks!=="object")S.kroger.picks={};
  if(!S.plan||typeof S.plan.start!=="string"||!Array.isArray(S.plan.days)||S.plan.days.length!==7||!S.plan.days.every(okId))S.plan=null;
}
let rev=null,dirty=false,saving=0;
async function loadState(){
  let raw=null;
  if(HAS()){
    try{const r=await native("load");raw=r.data;rev=r.rev??null;}
    catch(e){if(REMOTE&&/didn't answer|Not allowed/.test(e.message))REMOTE=false;else if(REMOTE)throw e;}
  }
  if(!HAS())try{raw=localStorage.getItem(KEY);}catch(e){}
  S=blank();
  try{const o=JSON.parse(raw||"null");if(o&&typeof o==="object")S=Object.assign(blank(),o);}catch(e){}
  sanitize();
}
let saveT;
function save(){dirty=true;clearTimeout(saveT);saveT=setTimeout(flush,250);}
function flush(){
  clearTimeout(saveT);dirty=false;
  const s=JSON.stringify(S);
  if(HAS()){saving++;native("save",{data:s}).then(r=>{if(r&&r.rev!=null)rev=r.rev;})
    .catch(e=>toast("Couldn't save: "+e.message)).finally(()=>saving--);}
  else try{localStorage.setItem(KEY,s);}catch(e){}
}
window.flushNow=flush;
window.addEventListener("beforeunload",flush);
window.addEventListener("pagehide",flush);

/* Pick up changes made on the other device (the Mac window or a phone). */
let syncing=false;
async function syncCheck(){
  if(!HAS()||syncing||dirty||saving||document.hidden)return;
  if($("rate").open||document.activeElement&&/^(INPUT|SELECT|TEXTAREA)$/.test(document.activeElement.tagName))return;
  syncing=true;
  try{
    const r=await native("rev");
    if(rev!==null&&r.rev!==rev&&!dirty&&!saving){
      const keepRows=KS.rows;
      await loadState();
      if(!S.plan)newPlan(monday(today()));
      fixWeek();relearn();KS.rows=keepRows;refresh();if(KS.rows)kSync();
    }
  }catch(e){}
  syncing=false;
}

/* ---------- text helpers ---------- */
function wpick(ids){
  const ws=ids.map(weight),t=ws.reduce((a,b)=>a+b,0);let x=Math.random()*t;
  for(let i=0;i<ids.length;i++){x-=ws[i];if(x<=0)return ids[i];}
  return ids[ids.length-1];
}
function fmt(n){const w=Math.floor(n+1e-9),f=n-w;if(f>=.9)return String(w+1);
  const g=f<.05?"":f<.3?"¼":f<.4?"⅓":f<.6?"½":f<.7?"⅔":"¾";return ((w?w:"")+g)||"0";}
const PLURAL=["cup","can","jar","bag","pkg","slice"];
function unit(u,n){if(!u)return"";if(n>1){if(u==="box")return"boxes";if(PLURAL.includes(u))return u+"s";}return u;}
function qty(n,u){return n?fmt(n)+(u?" "+unit(u,n):""):"";}
const cap=s=>s.charAt(0).toUpperCase()+s.slice(1);
function one(item){return item.replace(/(\w+)(?=( \(.*\))?$)/,w=>w==="loaves"?"loaf":w.endsWith("oes")?w.slice(0,-2):w.endsWith("ies")?w.slice(0,-3)+"y":w.endsWith("s")?w.slice(0,-1):w);}
const nm=(n,u,item)=>(!u&&n>0&&n<=1)?one(item):item;
let toastT;
function toast(msg,action){
  const t=$("toast");t.textContent="";
  const s=document.createElement("span");s.textContent=msg;t.appendChild(s);
  if(action){const b=document.createElement("button");b.type="button";b.textContent=action.label;
    b.onclick=()=>{t.classList.remove("show");action.fn();};t.appendChild(b);}
  t.classList.add("show");clearTimeout(toastT);toastT=setTimeout(()=>t.classList.remove("show"),action?6000:2600);
}

/* ---------- ingredient names (for learning) ---------- */
const DESCR=/^(frozen|fresh|shredded|grated|refrigerated|large|small|baby|boneless|sliced deli|sliced|diced|peeled raw|extra-firm|thick-sliced|shelf-stable|cocktail|smoked|condensed|instant|canned)\s+/;
function ingName(item){let s=item.toLowerCase().replace(/\s*\(.*?\)/g,"").trim(),p;do{p=s;s=s.replace(DESCR,"");}while(s!==p);return s;}
const isOpt=item=>/\(optional\)/.test(item);
const mainKeys=r=>[...new Set(r.i.filter(x=>!isOpt(x[2])).map(x=>ingName(x[2])))];
const allKeys=r=>[...new Set(r.i.map(x=>ingName(x[2])))];

/* ---------- restrictions ---------- */
const clean=s=>s.toLowerCase().replace(/peanut butter/g,"peanut_b").replace(/coconut milk/g,"coconut_m");
function wordHit(s){return S.words.some(w=>s.includes(w)||(w.length>3&&w.endsWith("s")&&s.includes(w.slice(0,-1))));}
function hits(text){const s=clean(text);return wordHit(s)||S.avoid.some(k=>RULES[k].re.some(re=>re.test(s)));}
function allowed(i){const r=R[i];
  if(r.p==="Meatless"||S.hidden.includes(i))return false;
  if(wordHit(r.n.toLowerCase()))return false;
  return !r.i.some(x=>!isOpt(x[2])&&hits(x[2]));}
function soft(r){return r.i.filter(x=>isOpt(x[2])).map(x=>x[2].replace(/ \(optional\)/,"")).concat(r.st.split(", ").filter(Boolean)).filter(hits);}
/* Meatless dinners stay in recipes.js (IDs are positions) but are never offered. */
const POOL=R.map((_,i)=>i).filter(i=>R[i].p!=="Meatless");
const allowedIds=()=>POOL.filter(allowed);

/* ---------- learning ----------
   Every rating nudges scores. A thumbs up adds 1 to the dinner and to each of its main
   ingredients; a thumbs down subtracts 1. Saying "nobody liked the X" subtracts 3 from X.
   Ingredients that keep showing up in flops (and never in hits) become suggestions to avoid,
   and every pick is weighted by these scores, so favorites come back and flops fade. */
let LC=null;
const relearn=()=>{LC=null;};
function learn(){
  if(LC)return LC;
  const ing={},rec={};
  const g=k=>ing[k]||(ing[k]={k,score:0,up:0,down:0,flags:0,who:{},from:[]});
  S.ratings.forEach(x=>{
    const r=R[x.id];
    const o=rec[x.id]||(rec[x.id]={score:0,n:0,ups:0,downs:0,last:""});
    o.score+=x.r;o.n++;if(x.r>0)o.ups++;if(x.r<0)o.downs++;if(x.d>o.last)o.last=x.d;
    const downers=x.who?Object.keys(x.who).filter(p=>x.who[p]<0):[];
    mainKeys(r).forEach(k=>{const e=g(k);
      if(x.r>0){e.score+=1;e.up++;}
      else if(x.r<0){e.score-=1;e.down++;e.from.push(x.id);downers.forEach(p=>e.who[p]=(e.who[p]||0)+1);}});
    (x.nope||[]).forEach(k=>{const e=g(k);e.score-=3;e.flags++;if(!e.from.includes(x.id))e.from.push(x.id);
      downers.forEach(p=>e.who[p]=(e.who[p]||0)+1);});
  });
  const avoided=k=>S.words.some(w=>k.includes(w)||w.includes(k));
  const sug=Object.values(ing).filter(e=>!avoided(e.k)&&!S.dismissed.includes(e.k)&&(e.flags>=1||(e.down>=2&&e.up===0)))
    .sort((a,b)=>a.score-b.score);
  return LC={ing,rec,sug};
}
function weight(id){
  const L=learn();let w=1;const o=L.rec[id];
  if(o){
    w*=o.score>0?1+0.6*Math.min(o.score,5):Math.pow(0.35,Math.min(-o.score,4));
    const ago=daysBetween(o.last,today());
    if(ago<10)w*=0.2;else if(ago<21)w*=0.6;
  }
  mainKeys(R[id]).forEach(k=>{const e=L.ing[k];if(e&&e.score<0)w*=Math.pow(0.7,Math.min(-e.score,5));});
  if(R[id].g.includes("s"))w*=2; // simple meat-and-veggie plates are the family's default
  return Math.max(w,0.001);
}
function sugWhy(e){
  const names=Object.keys(e.who).filter(p=>S.people.includes(p)).sort((a,b)=>e.who[b]-e.who[a]);
  const dinners=[...new Set(e.from)].slice(0,2).map(id=>R[id].n);
  let s=e.flags?`You said nobody liked it in ${dinners.join(" and ")}.`
    :`It was in ${e.down} dinners you rated down, and none you liked.`;
  if(names.length&&names.length<S.people.length)s+=` Mostly ${names.slice(0,2).join(" and ")}.`;
  return s;
}
function recBadge(id){
  const o=learn().rec[id];if(!o)return"";
  if(o.score>0)return `<span class="tag love">Liked ${o.ups}×</span>`;
  if(o.score<0)return `<span class="tag meh">Rated down</span>`;
  return `<span class="tag">Made it</span>`;
}
function whyLine(id){
  const L=learn(),o=L.rec[id],bits=[];
  if(!o)bits.push("New to you.");
  else{
    if(o.score>0)bits.push(`A family favorite: liked ${o.ups} time${o.ups>1?"s":""}.`);
    else if(o.score<0)bits.push("Rated down before, so it comes up less often.");
    bits.push(`Last had ${shortDate(o.last)}.`);
  }
  const bad=mainKeys(R[id]).filter(k=>L.ing[k]&&L.ing[k].score<=-2);
  if(bad.length)bits.push(`Has ${bad.join(", ")}, which hasn't gone over well.`);
  return bits.join(" ");
}

/* ---------- plan ---------- */
function fillDays(fixed){
  const ok=allowedIds();if(!ok.length)return fixed.map(x=>x??0);
  const out=fixed.slice(),cnt={};
  out.forEach(id=>{if(id!=null)cnt[R[id].p]=(cnt[R[id].p]||0)+1;});
  for(let d=0;d<7;d++){
    if(out[d]!=null)continue;
    const unused=ok.filter(i=>!out.includes(i)),base=unused.length?unused:ok;
    const prev=d&&out[d-1]!=null?R[out[d-1]].p:null;
    const pref=base.filter(i=>R[i].p!==prev&&(cnt[R[i].p]||0)<2);
    const id=wpick(pref.length?pref:base);out[d]=id;cnt[R[id].p]=(cnt[R[id].p]||0)+1;
  }
  return out;
}
function newPlan(start){S.plan={start,days:fillDays([null,null,null,null,null,null,null])};S.checked={};kReset();}
const dayDate=i=>addDays(S.plan.start,i);
const planEnded=()=>today()>dayDate(6);
function fixWeek(){
  let n=0;const t=today();
  S.plan.days.forEach((id,d)=>{if(allowed(id)||dayDate(d)<t)return;
    const ok=allowedIds();if(!ok.length)return;
    const fresh=ok.filter(i=>!S.plan.days.includes(i));
    S.plan.days[d]=wpick(fresh.length?fresh:ok);n++;});
  return n;
}
function pending(){
  if(!S.plan)return[];
  const t=today(),late=new Date().getHours()>=19,out=[];
  for(let i=0;i<7;i++){const d=dayDate(i),id=S.plan.days[i];
    if(d>t||(d===t&&!late))continue;
    if(S.skipped[d]||S.ratings.some(x=>x.d===d))continue;
    out.push({d,id});}
  return out;
}
const ratingFor=(id,d)=>S.ratings.find(x=>x.id===id&&x.d===d);

/* ---------- recipe markup ---------- */
function recipeBody(r){
  const L=learn();
  const ing=r.i.map(x=>{const e=L.ing[ingName(x[2])],flag=e&&e.score<=-2;
    return `<li${flag?' class="flag" title="Hasn\'t gone over well"':""}><b>${qty(x[0],x[1])||"&nbsp;"}</b><span>${esc(x[0]?nm(x[0],x[1],x[2]):cap(x[2]))}</span></li>`;}).join("");
  const sw=soft(r);
  return (sw.length?`<p class="warn"><b>On your avoid list:</b> ${esc(sw.join(", "))}. Leave out or swap.</p>`:"")+
    `<div class="rbody"><div><h4>Ingredients</h4><ul class="ing">${ing}</ul>`+
    (r.st?`<p class="cup">From the cupboard: ${esc(r.st)}.</p>`:"")+`</div>`+
    `<div><h4>Steps</h4><ol class="steps">${r.s.map(s=>`<li>${esc(s)}</li>`).join("")}</ol>`+
    `<p class="tip"><b>For the picky eater</b>${esc(r.tip)}</p></div></div>`;
}
const tagRow=id=>`<div class="tags">${recBadge(id)}${[...R[id].g].map(c=>`<span class="tag">${TAGS[c]}</span>`).join("")}</div>`;
const no=id=>"No. "+String(id+1).padStart(2,"0");

/* ---------- tonight ---------- */
function matches(){return allowedIds().filter(i=>{const r=R[i];
  return (!S.protein||r.p===S.protein)&&S.tags.every(t=>t==="q"?r.t<=20:r.g.includes(t));});}
function renderFilters(){
  const fp=$("f-protein"),ft=$("f-tags");
  fp.querySelectorAll("button").forEach(b=>b.remove());ft.querySelectorAll("button").forEach(b=>b.remove());
  PROTEINS.forEach(p=>{const b=document.createElement("button");b.type="button";b.className="chip";b.textContent=p;
    b.setAttribute("aria-pressed",S.protein===p);b.onclick=()=>{S.protein=S.protein===p?null:p;save();renderFilters();};fp.appendChild(b);});
  Object.keys(TAGS).forEach(t=>{const b=document.createElement("button");b.type="button";b.className="chip";b.textContent=TAGS[t];
    b.setAttribute("aria-pressed",S.tags.includes(t));b.onclick=()=>{S.tags=S.tags.includes(t)?S.tags.filter(x=>x!==t):S.tags.concat(t);save();renderFilters();};ft.appendChild(b);});
  const m=matches().length,off=POOL.length-allowedIds().length;
  $("matchcount").textContent=(m?`${m} of ${POOL.length} dinners match. Favorites come up more often.`:"No dinners match those filters. Turn one off and try again.")+(off?` ${off} are off because of your tastes.`:"");
}
function pick(){
  const m=matches();if(!m.length){renderFilters();return;}
  const pool=m.length>1?m.filter(i=>i!==S.current):m;
  S.current=wpick(pool);save();renderTonight();
}
function renderAsks(){
  const p=pending(),sug=learn().sug.slice(0,2);
  $("asks").innerHTML=p.slice(-3).map(x=>`<div class="ask"><div><p class="ask-k">${esc(fmtDate(x.d))}</p><p class="nm">How was ${esc(R[x.id].n)}?</p></div>
      <div class="bar"><button class="btn primary" type="button" data-rate="${x.id}" data-d="${x.d}">Rate it</button><button class="quiet" type="button" data-skip="${x.d}">We didn't make it</button></div></div>`).join("")+
    sug.map(e=>`<div class="ask learn"><div><p class="ask-k">Learning</p><p class="nm">Skip ${esc(e.k)} from now on?</p><p class="why">${esc(sugWhy(e))}</p></div>
      <div class="bar"><button class="btn primary" type="button" data-avoid="${esc(e.k)}">Avoid ${esc(e.k)}</button><button class="quiet" type="button" data-keep="${esc(e.k)}">It's fine</button></div></div>`).join("");
}
function renderTonight(){
  renderAsks();
  if(!okId(S.current)||!allowed(S.current)){
    const ok=allowedIds();
    if(!ok.length){$("tonight-card").innerHTML=`<p class="check">No dinners fit your tastes settings. Loosen something on the Tastes page.</p>`;return;}
    S.current=wpick(ok);
  }
  const id=S.current,r=R[id],t=today();
  $("tonight-card").innerHTML=`<article class="check">
    <div class="meta"><span class="no">${no(id)}</span><span>${r.p} · ${r.t} min</span></div>
    <h3>${esc(r.n)}</h3>${tagRow(id)}<p class="why-line">${esc(whyLine(id))}</p>${recipeBody(r)}
    <div class="actions"><h4>Put it on this week's plan</h4>
      <div class="days">${DAYS.map((d,i)=>`<button type="button" data-day="${i}" aria-label="Put on ${DAYFULL[i]}" class="${S.plan.days[i]===id?"on":""}${dayDate(i)<t?" past":""}">${d}</button>`).join("")}</div>
      <div class="bar"><button class="btn" type="button" data-rate="${id}" data-d="${t}">We made this: rate it</button>
      <button class="quiet" type="button" data-hide="${id}">Don't suggest this again</button></div>
    </div></article>`;
}
$("tonight-card").addEventListener("click",e=>{const b=e.target.closest("[data-day]");if(!b)return;
  const d=+b.dataset.day;S.plan.days[d]=S.current;kReset();save();renderTonight();renderWeek();renderShop();toast(`${R[S.current].n} is on ${DAYFULL[d]}.`);});
$("pick").onclick=pick;

/* ---------- week ---------- */
function renderWeek(){
  const t=today();
  $("week-range").textContent=`${fmtDate(dayDate(0))} to ${fmtDate(dayDate(6))}`;
  $("week-banner").innerHTML=planEnded()?`<div class="ask"><div><p class="nm">This plan is over.</p><p class="why">Rate what you made, then plan the new week.</p></div><button class="btn primary" type="button" id="plan-now">Plan this week</button></div>`:"";
  $("nextweek").hidden=planEnded();
  $("reshuffle").hidden=planEnded();
  $("week-list").innerHTML=S.plan.days.map((id,d)=>{
    const r=R[id],dt=dayDate(d),past=dt<t,rt=ratingFor(id,dt);
    const face=rt?(rt.r>0?"👍":rt.r<0?"👎":"😐"):"";
    const side=past||dt===t
      ?(S.skipped[dt]?`<span class="badge note">Skipped</span>`:rt?`<button class="quiet" type="button" data-rate="${id}" data-d="${dt}" aria-label="Change rating">${face} Rated</button>`:`<button class="btn" type="button" data-rate="${id}" data-d="${dt}">Rate</button>`)
      :`<button class="btn" type="button" data-swap="${d}" aria-label="Swap ${DAYFULL[d]}'s dinner">Swap</button>`;
    return `<div class="day"><details${dt===t?' class="today"':""}><summary><span class="dow">${dt===t?"Today":DAYS[d]+" "+parseD(dt).getDate()}</span><span class="nm">${esc(r.n)}</span><span class="min">${r.t} min</span></summary>
      <div class="in">${tagRow(id)}<p class="why-line">${esc(whyLine(id))}</p>${recipeBody(r)}</div></details>
      <div class="day-side">${side}</div></div>`;}).join("");
}
$("week-list").addEventListener("click",e=>{const b=e.target.closest("[data-swap]");if(!b)return;
  const d=+b.dataset.swap,c=allowedIds().filter(i=>!S.plan.days.includes(i));
  if(!c.length){toast("No other dinners fit your tastes settings.");return;}
  S.plan.days[d]=wpick(c);kReset();save();renderWeek();renderShop();renderTonight();});
$("week-banner").addEventListener("click",e=>{if(e.target.id!=="plan-now")return;newPlan(monday(today()));save();refresh();toast("New week planned. Shopping list reset.");});
$("reshuffle").onclick=()=>{const t=today();
  S.plan.days=fillDays(S.plan.days.map((id,d)=>dayDate(d)<t?id:null));kReset();save();refresh();toast("Rest of the week reshuffled.");};
$("nextweek").onclick=()=>{
  if(!confirm("Plan next week? This replaces the current plan and resets the shopping list."))return;
  newPlan(addDays(S.plan.start,7));save();refresh();toast("Next week is planned.");};

/* ---------- rating dialog ---------- */
let RT=null;
function openRate(id,d){
  const prev=ratingFor(id,d);
  RT={id,d,r:prev?prev.r:null,who:Object.assign({},prev&&prev.who||{}),nope:(prev&&prev.nope||[]).slice(),hide:false};
  drawRate();$("rate").showModal();
}
const FACES=[[1,"👍","Loved it"],[0,"😐","It was OK"],[-1,"👎","Didn't like it"]];
function rateValue(){
  if(!S.people.length)return RT.r;
  const v=Object.values(RT.who).filter(x=>x===1||x===0||x===-1);if(!v.length)return null;
  const a=v.reduce((s,x)=>s+x,0)/v.length;return a>0.3?1:a<-0.3?-1:0;
}
function drawRate(){
  const r=R[RT.id],v=rateValue();
  const facesFor=(sel,p)=>`<div class="faces">${FACES.map(([n,e,l])=>`<button type="button" class="face" data-face="${n}"${p!=null?` data-person="${p}"`:""} aria-pressed="${sel===n}"><span>${e}</span>${l}</button>`).join("")}</div>`;
  const who=S.people.length
    ?S.people.map((p,i)=>`<div class="who"><b>${esc(p)}</b>${facesFor(RT.who[p],i)}</div>`).join("")
    :facesFor(RT.r,null);
  const showNope=v!==null&&(v<1||Object.values(RT.who).some(x=>x<0));
  $("rate").innerHTML=`<form method="dialog" class="dlg" id="rate-form">
    <div><p class="ask-k">${esc(fmtDate(RT.d))}</p><h2 id="rate-title">How was ${esc(r.n)}?</h2></div>
    <div class="stack tight">${who}</div>
    ${S.people.length?"":`<p class="note">Add family members in Settings to rate for each person.</p>`}
    ${showNope?`<div class="stack tight"><h4>Anything nobody liked?</h4><div class="frow">${allKeys(r).map(k=>`<button type="button" class="chip" data-nope="${esc(k)}" aria-pressed="${RT.nope.includes(k)}">${esc(k)}</button>`).join("")}</div></div>`:""}
    ${v===-1?`<label class="check-line"><input type="checkbox" id="rate-hide"${RT.hide?" checked":""}> Never suggest this dinner again</label>`:""}
    <div class="dlg-foot"><button class="quiet" type="button" id="rate-cancel">Cancel</button><button class="btn primary" type="button" id="rate-save"${v===null?" disabled":""}>Save</button></div>
  </form>`;
}
$("rate").addEventListener("click",e=>{
  const f=e.target.closest("[data-face]"),n=e.target.closest("[data-nope]");
  if(f){const val=+f.dataset.face;
    if(f.dataset.person!=null){const p=S.people[+f.dataset.person];RT.who[p]=RT.who[p]===val?undefined:val;}
    else RT.r=RT.r===val?null:val;
    drawRate();return;}
  if(n){const k=n.dataset.nope;RT.nope=RT.nope.includes(k)?RT.nope.filter(x=>x!==k):RT.nope.concat(k);drawRate();return;}
  if(e.target.id==="rate-hide"){RT.hide=e.target.checked;return;}
  if(e.target.id==="rate-cancel"){$("rate").close();return;}
  if(e.target.id==="rate-save")saveRate();
});
function saveRate(){
  const v=rateValue();if(v===null)return;
  const before=new Set(learn().sug.map(x=>x.k));
  const who={};Object.keys(RT.who).forEach(p=>{if([1,0,-1].includes(RT.who[p]))who[p]=RT.who[p];});
  S.ratings=S.ratings.filter(x=>!(x.id===RT.id&&x.d===RT.d));
  const entry={d:RT.d,id:RT.id,r:v};
  if(Object.keys(who).length)entry.who=who;
  if(v<1&&RT.nope.length)entry.nope=RT.nope;
  S.ratings.push(entry);
  delete S.skipped[RT.d];
  if(RT.hide&&v===-1&&!S.hidden.includes(RT.id)){S.hidden.push(RT.id);fixWeek();}
  relearn();save();$("rate").close();refresh();
  const fresh=learn().sug.filter(x=>!before.has(x.k));
  if(fresh.length)toast(`Noticed something: maybe skip ${fresh[0].k}?`,{label:"See it",fn:()=>go("tonight")});
  else toast(v>0?"Saved. It'll come up more often.":v<0?"Saved. It'll come up less often.":"Saved.");
}

/* ---------- global actions ---------- */
function go(v){location.hash=v;window.scrollTo(0,0);}
function hide(id){if(!S.hidden.includes(id))S.hidden.push(id);fixWeek();kReset();save();refresh();
  toast(`${R[id].n} is turned off.`,{label:"Undo",fn:()=>{S.hidden=S.hidden.filter(x=>x!==id);save();refresh();}});}
function refresh(){renderSide();renderFilters();renderTonight();renderWeek();renderShop();renderAll();renderTastes();renderSettings();}
function avoidChanged(){relearn();const n=fixWeek();kReset();save();refresh();
  if(n)toast(`Swapped ${n} upcoming dinner${n>1?"s":""} that no longer fit.`);}
document.addEventListener("click",e=>{
  const t=e.target.closest("[data-rate],[data-skip],[data-avoid],[data-keep],[data-hide],[data-open],[data-unhide],[data-unrate],[data-go]");
  if(!t)return;const ds=t.dataset;
  if(ds.rate!=null)openRate(+ds.rate,ds.d);
  else if(ds.skip!=null){S.skipped[ds.skip]=1;save();refresh();}
  else if(ds.avoid!=null){if(!S.words.includes(ds.avoid))S.words.push(ds.avoid);avoidChanged();toast(`Got it. No more ${ds.avoid}.`);}
  else if(ds.keep!=null){S.dismissed.push(ds.keep);relearn();save();refresh();}
  else if(ds.hide!=null)hide(+ds.hide);
  else if(ds.open!=null){S.current=+ds.open;save();renderTonight();go("tonight");}
  else if(ds.unhide!=null){S.hidden=S.hidden.filter(x=>x!==+ds.unhide);save();refresh();}
  else if(ds.unrate!=null){S.ratings.splice(+ds.unrate,1);relearn();save();refresh();}
  else if(ds.go!=null)go(ds.go);
});

/* ---------- shopping ---------- */
function shopDays(){const t=today();return S.plan.days.filter((_,d)=>S.shopScope==="week"||dayDate(d)>=t);}
function groceries(){
  const map={};
  shopDays().forEach(id=>{const r=R[id];
    r.i.forEach(([n,u,item,a])=>{const k=item+"|"+u;(map[k]=map[k]||{n:0,u,item,a}).n+=n;});
    r.st.split(", ").filter(Boolean).forEach(item=>{map[item+"|S"]=map[item+"|S"]||{n:0,u:"",item,a:"S"};});
  });
  const out={};Object.keys(AISLES).forEach(a=>out[a]=[]);
  Object.entries(map).forEach(([k,v])=>out[v.a].push(Object.assign({k},v)));
  Object.values(out).forEach(l=>l.sort((x,y)=>x.item.localeCompare(y.item)));
  return out;
}
const line=g=>g.n?`${qty(g.n,g.u)} ${nm(g.n,g.u,g.item)}`:cap(g.item);
function renderShop(){
  const g=groceries();let count=0,left=0;
  $("glist").innerHTML=Object.keys(AISLES).filter(a=>g[a].length).map(a=>{
    if(a!=="S"){count+=g[a].length;left+=g[a].filter(x=>!S.checked[x.k]).length;}
    return `<div class="aisle"><h3>${AISLES[a]}</h3>${g[a].map((x,i)=>`<label for="g-${a}-${i}"><input type="checkbox" id="g-${a}-${i}" data-k="${esc(x.k)}"${S.checked[x.k]?" checked":""}><span>${esc(line(x))}</span></label>`).join("")}</div>`;}).join("");
  const nights=shopDays().length;
  $("gsum").textContent=`${count} things for ${nights} dinner${nights===1?"":"s"}, grouped by aisle. Check off what you already have or have bought. ${left} left to get.`;
  const sc=$("shop-scope");sc.innerHTML="";
  [["week","Whole week"],["rest","From today on"]].forEach(([k,l])=>{const b=document.createElement("button");b.type="button";b.className="chip";b.textContent=l;
    b.setAttribute("aria-pressed",S.shopScope===k);b.onclick=()=>{S.shopScope=k;kReset();save();renderShop();};sc.appendChild(b);});
  $("x-list").innerHTML=S.extras.map((x,i)=>`<div class="xrow"><input type="checkbox" id="x-${i}" data-x="${i}"${x.done?" checked":""}><span><label for="x-${i}">${esc(x.t)}</label></span><button type="button" data-xdel="${i}" aria-label="Remove ${esc(x.t)}">×</button></div>`).join("");
  renderK();
}
$("glist").addEventListener("change",e=>{const k=e.target.dataset.k;if(k==null)return;
  if(e.target.checked)S.checked[k]=1;else delete S.checked[k];save();kSync();});
$("x-form").addEventListener("submit",e=>{e.preventDefault();const v=$("x-input").value.trim();if(!v)return;
  v.split(",").map(s=>s.trim()).filter(Boolean).forEach(t=>S.extras.push({t,done:false}));$("x-input").value="";kReset();save();renderShop();});
$("x-list").addEventListener("change",e=>{const i=e.target.dataset.x;if(i==null)return;S.extras[+i].done=e.target.checked;save();kSync();});
$("x-list").addEventListener("click",e=>{const b=e.target.closest("[data-xdel]");if(!b)return;S.extras.splice(+b.dataset.xdel,1);kReset();save();renderShop();});
$("uncheck").onclick=()=>{S.checked={};S.extras.forEach(x=>x.done=false);save();kReset();renderShop();};
$("copy").onclick=()=>{
  const g=groceries();
  let text=Object.keys(AISLES).filter(a=>g[a].length).map(a=>AISLES[a].toUpperCase()+"\n"+g[a].filter(x=>!S.checked[x.k]).map(x=>"- "+line(x)).join("\n")).join("\n\n");
  const ex=S.extras.filter(x=>!x.done);if(ex.length)text+="\n\nEXTRAS\n"+ex.map(x=>"- "+x.t).join("\n");
  navigator.clipboard.writeText(text).then(()=>toast("Shopping list copied."),()=>toast("Copy was blocked."));
};

/* ---------- Kroger ---------- */
let KS={status:null,rows:null,busy:false,sending:false,open:-1};
const TERMS={"blueberries or strawberries":"strawberries","flank or sirloin steak":"sirloin steak","Swiss or cheddar cheese":"sliced cheddar cheese",
  "thick-sliced bread (Texas toast or brioche)":"texas toast bread","frozen garlic bread loaves":"frozen garlic bread","Hawaiian sweet rolls (12)":"hawaiian sweet rolls",
  "garlic cloves":"garlic","romaine hearts":"romaine hearts","broccoli crowns":"broccoli crowns","sliced deli ham":"deli ham","sliced deli turkey":"deli turkey",
  "refrigerated pulled pork":"pulled pork","cocktail sausages (12 oz)":"cocktail smoked sausages","refrigerated crescent dough":"crescent rolls",
  "large flour tortillas":"burrito flour tortillas","small flour tortillas":"flour tortillas","peeled raw shrimp":"raw shrimp peeled","pkg":""};
const termFor=item=>TERMS[item]||item.replace(/\s*\(.*?\)/g,"").trim();
const EACH=/^(apples|avocados|bell peppers|cucumbers|lemons|limes|tomatoes|russet potatoes|sweet potatoes|yellow onions|broccoli crowns|rotisserie chicken|French bread loaves|romaine hearts|carrots)$/;
function defQty(x){
  if(["can","jar","bag","pkg","box"].includes(x.u))return Math.max(1,Math.ceil(x.n));
  if(!x.u&&x.item==="eggs")return Math.max(1,Math.ceil(x.n/12));
  if(!x.u&&EACH.test(x.item))return Math.max(1,Math.ceil(x.n));
  return 1;
}
function shopItems(){
  const g=groceries(),out=[],seen=new Set();
  Object.keys(AISLES).filter(a=>a!=="S").forEach(a=>g[a].forEach(x=>{
    if(S.checked[x.k])return;const key=ingName(x.item);if(seen.has(key))return;seen.add(key);
    out.push({key,gk:x.k,label:line(x),term:termFor(x.item),qty:defQty(x)});}));
  S.extras.filter(x=>!x.done).forEach(x=>{const key="+"+x.t.toLowerCase();if(seen.has(key))return;seen.add(key);
    out.push({key,label:x.t,term:x.t,qty:1});});
  return out;
}
function kReset(){KS.rows=null;KS.open=-1;}
function kSync(){ // drop rows for items checked off since matching
  if(!KS.rows){renderK();return;}
  const keep=new Set(shopItems().map(x=>x.key));KS.rows=KS.rows.filter(r=>keep.has(r.key));renderShop();
}
async function kStatus(){
  if(!HAS()){KS.status={native:false};return;}
  try{KS.status=Object.assign({native:true,remote:!NATIVE},await native("kroger.status"));}catch(e){KS.status={native:true,remote:!NATIVE,error:e.message};}
}
const money=n=>n==null?"":"$"+n.toFixed(2);
function mapProduct(p){
  const it=(p.items||[])[0]||{},pr=it.price||{};
  const img=(p.images||[]).find(i=>i.perspective==="front")||(p.images||[])[0];
  const sz=img&&((img.sizes||[]).find(s=>s.size==="thumbnail")||(img.sizes||[])[0]);
  return {upc:p.upc,desc:p.description||"",brand:p.brand||"",size:it.size||"",price:pr.promo>0?pr.promo:(pr.regular||null),
    was:pr.promo>0?pr.regular:null,img:sz?sz.url:"",stock:(it.inventory&&it.inventory.stockLevel)||""};
}
async function kSearch(term){
  const raw=await native("kroger.search",{term,locationId:S.kroger.locationId});
  return (raw&&raw.data||[]).map(mapProduct).filter(p=>p.upc);
}
const kReady=()=>KS.status&&KS.status.configured&&KS.status.connected&&S.kroger.locationId;
async function kMatch(){
  KS.busy=true;KS.open=-1;
  KS.rows=shopItems().map(it=>Object.assign(it,{pick:S.kroger.picks[it.key]||null,options:null,on:true,err:""}));
  renderK();
  const todo=KS.rows.filter(r=>!r.pick);let i=0;
  const worker=async()=>{while(i<todo.length){const r=todo[i++];
    try{r.options=await kSearch(r.term);r.pick=r.options[0]||null;if(!r.pick){r.err="No match found. Use Change to search.";r.on=false;}}
    catch(e){r.err=e.message;r.on=false;}
    renderK();}};
  await Promise.all([worker(),worker(),worker()]);
  KS.busy=false;renderK();
}
function kImg(p){return p&&p.img?`<img src="${esc(p.img)}" alt="" loading="lazy">`:`<div class="noimg"></div>`;}
function renderK(){
  const el=$("kpanel"),st=KS.status;
  if(!st){el.innerHTML="";return;}
  if(!st.native){el.innerHTML=`<div class="kroger"><div class="khead"><h3>Kroger</h3></div><p class="note">Sending this list to your Kroger cart works in the Mac app.</p></div>`;return;}
  if(!kReady()){
    el.innerHTML=`<div class="kroger"><div class="khead"><h3>Send to Kroger</h3><button class="btn" type="button" data-go="settings">Set up Kroger</button></div>
      <p class="note">Match this list to Kroger products, check prices at your store, and add it all to your Kroger cart for pickup or delivery.</p>
      <ol class="steps-list"><li>${st.configured?'<span class="ok">Done:</span> ':""}Add your Kroger developer keys</li><li>${st.connected?'<span class="ok">Done:</span> ':""}Sign in to your Kroger account</li><li>${S.kroger.locationId?'<span class="ok">Done:</span> ':""}Choose your store</li></ol></div>`;
    return;
  }
  const head=`<div class="khead"><div><h3>Send to Kroger</h3><p class="note">${esc(S.kroger.locationName)} · ${S.kroger.modality==="DELIVERY"?"Delivery":"Pickup"}</p></div>`;
  if(!KS.rows){
    const n=shopItems().length;
    el.innerHTML=`<div class="kroger">${head}<button class="btn primary" type="button" id="k-match"${n?"":" disabled"}>Match ${n} item${n===1?"":"s"}</button></div>
      <p class="note">Products you pick are remembered for next time. Items you've checked off are left out.</p></div>`;
    return;
  }
  const rows=KS.rows.map((r,i)=>{
    const p=r.pick,opts=KS.open===i;
    return `<div class="krow"><input type="checkbox" data-kon="${i}"${r.on?" checked":""}${p?"":" disabled"} aria-label="Include ${esc(r.label)}">
      ${kImg(p)}
      <div><p class="need">${esc(r.label)}</p>${p?`<p class="pd">${esc(p.desc)}</p><p class="ps">${esc([p.size,p.stock==="TEMPORARILY_OUT_OF_STOCK"?"Out of stock":p.stock==="LOW"?"Low stock":""].filter(Boolean).join(" · "))}</p>`:r.err?`<p class="err">${esc(r.err)}</p>`:`<p class="ps">Searching…</p>`}
        <button class="link" type="button" data-kchg="${i}">${opts?"Close":"Change"}</button></div>
      <div class="kright"><span class="price">${p?money(p.price*r.qty):""}</span>
        <div class="qty"><button type="button" data-kq="${i}" data-dq="-1" aria-label="Fewer">−</button><span>${r.qty}</span><button type="button" data-kq="${i}" data-dq="1" aria-label="More">+</button></div></div>
      ${opts?`<div class="opts"><form class="field" data-ksearch="${i}"><input type="search" value="${esc(r.term)}" aria-label="Search Kroger"><button class="btn" type="submit">Search</button></form>
        ${r.options==null?`<p class="note">Searching…</p>`:r.options.length?r.options.map((o,j)=>`<button type="button" class="opt" data-kpick="${i}" data-j="${j}">${kImg(o)}<span><b>${esc(o.desc)}</b><br><span class="ps">${esc(o.size)}</span></span><span class="price">${money(o.price)}</span></button>`).join(""):`<p class="note">Nothing found. Try different words.</p>`}</div>`:""}
    </div>`;}).join("");
  const sel=KS.rows.filter(r=>r.on&&r.pick),total=sel.reduce((s,r)=>s+(r.pick.price||0)*r.qty,0);
  el.innerHTML=`<div class="kroger">${head}<button class="quiet" type="button" id="k-rematch"${KS.busy?" disabled":""}>Start over</button></div>
    <div>${rows||'<p class="note">Everything is checked off.</p>'}</div>
    <div class="ktotal"><span>About <b>${money(total)}</b> for ${sel.length} item${sel.length===1?"":"s"}</span>
    <button class="btn primary" type="button" id="k-send"${KS.busy||KS.sending||!sel.length?" disabled":""}>${KS.sending?"Adding…":KS.busy?"Matching…":`Add ${sel.length} to Kroger cart`}</button></div></div>`;
}
$("kpanel").addEventListener("click",async e=>{
  const t=e.target;
  if(t.id==="k-match"||t.id==="k-rematch"){kMatch();return;}
  if(t.id==="k-send"){kSend();return;}
  const q=t.closest("[data-kq]");if(q){const r=KS.rows[+q.dataset.kq];r.qty=Math.max(1,Math.min(24,r.qty+ +q.dataset.dq));renderK();return;}
  const c=t.closest("[data-kchg]");if(c){const i=+c.dataset.kchg;KS.open=KS.open===i?-1:i;renderK();
    const r=KS.rows[i];if(KS.open===i&&r.options==null){try{r.options=await kSearch(r.term);}catch(err){r.options=[];toast(err.message);}renderK();}return;}
  const p=t.closest("[data-kpick]");if(p){const r=KS.rows[+p.dataset.kpick];r.pick=r.options[+p.dataset.j];r.on=true;r.err="";
    S.kroger.picks[r.key]=r.pick;save();KS.open=-1;renderK();}
});
$("kpanel").addEventListener("change",e=>{const i=e.target.dataset.kon;if(i==null)return;KS.rows[+i].on=e.target.checked;renderK();});
$("kpanel").addEventListener("submit",async e=>{const f=e.target.closest("[data-ksearch]");if(!f)return;e.preventDefault();
  const r=KS.rows[+f.dataset.ksearch],term=f.querySelector("input").value.trim();if(!term)return;
  r.term=term;r.options=null;renderK();try{r.options=await kSearch(term);}catch(err){r.options=[];toast(err.message);}renderK();});
async function kSend(){
  const sel=KS.rows.filter(r=>r.on&&r.pick);if(!sel.length)return;
  KS.sending=true;renderK();
  try{
    for(let i=0;i<sel.length;i+=25){
      await native("kroger.cart",{modality:S.kroger.modality,items:sel.slice(i,i+25).map(r=>({upc:r.pick.upc,quantity:r.qty}))});
    }
    sel.forEach(r=>{S.kroger.picks[r.key]=r.pick;if(r.gk)S.checked[r.gk]=1;else{const x=S.extras.find(x=>"+"+x.t.toLowerCase()===r.key);if(x)x.done=true;}});
    save();kReset();
    toast(`Added ${sel.length} item${sel.length===1?"":"s"} to your Kroger cart and checked them off.`,{label:"Open cart",fn:()=>native("open",{url:"https://www.kroger.com/cart"})});
  }catch(e){toast(e.message);}
  KS.sending=false;renderShop();
}

/* ---------- recipes ---------- */
function renderAll(){
  const q=$("q").value.trim().toLowerCase(),L=learn(),ok=allowedIds();
  let list=ok.filter(id=>!q||(R[id].n+" "+R[id].p+" "+R[id].i.map(x=>x[2]).join(" ")).toLowerCase().includes(q));
  const sc=id=>L.rec[id]?L.rec[id].score:0,sort=$("sort").value;
  if(sort==="fav")list.sort((a,b)=>sc(b)-sc(a)||R[a].n.localeCompare(R[b].n));
  else if(sort==="new")list.sort((a,b)=>(L.rec[a]?1:0)-(L.rec[b]?1:0)||R[a].n.localeCompare(R[b].n));
  else if(sort==="quick")list.sort((a,b)=>R[a].t-R[b].t||R[a].n.localeCompare(R[b].n));
  else list.sort((a,b)=>R[a].n.localeCompare(R[b].n));
  const off=POOL.length-ok.length;
  $("allcount").textContent=`Showing ${list.length} of ${POOL.length}.`+(off?` ${off} are off because of your tastes.`:"");
  const t=today();
  $("all-list").innerHTML=list.map(id=>{const r=R[id],o=L.rec[id];
    const badge=o?(o.score>0?`<span class="badge ok">👍 ${o.ups}</span>`:o.score<0?`<span class="badge no">👎</span>`:`<span class="badge">😐</span>`):`<span class="min">${r.t} min</span>`;
    return `<details><summary><span class="dow">${r.p}</span><span class="nm">${esc(r.n)}</span>${badge}</summary>
    <div class="in">${tagRow(id)}<p class="why-line">${r.t} minutes. ${esc(whyLine(id))}</p>${recipeBody(r)}
    <div class="bar"><button class="btn" type="button" data-open="${id}">Make it tonight</button><button class="btn" type="button" data-rate="${id}" data-d="${t}">We made this: rate it</button><button class="quiet" type="button" data-hide="${id}">Don't suggest this again</button></div></div></details>`;}).join("");
}
$("q").addEventListener("input",renderAll);
$("sort").addEventListener("change",renderAll);

/* ---------- tastes ---------- */
function renderTastes(){
  const L=learn();
  $("t-sug").innerHTML=L.sug.length?L.sug.map(e=>`<div class="row"><div class="grow"><p class="nm">${esc(cap(e.k))}</p><p class="note">${esc(sugWhy(e))}</p></div>
      <div class="bar"><button class="btn primary" type="button" data-avoid="${esc(e.k)}">Avoid</button><button class="quiet" type="button" data-keep="${esc(e.k)}">It's fine</button></div></div>`).join("")
    :`<p class="note">${S.ratings.length?"Nothing new yet. Keep rating dinners and it'll spot patterns, like an ingredient that keeps coming back untouched.":"Nothing yet. After dinner, tap Rate. When a food keeps flopping, it shows up here."}</p>`;
  const recs=Object.entries(L.rec).map(([id,o])=>({id:+id,o}));
  const fav=recs.filter(x=>x.o.score>0).sort((a,b)=>b.o.score-a.o.score).slice(0,10);
  const less=recs.filter(x=>x.o.score<0).sort((a,b)=>a.o.score-b.o.score).slice(0,10);
  $("t-fav").innerHTML=fav.length?fav.map(x=>`<div class="row"><span class="grow">${esc(R[x.id].n)}</span><span class="badge ok">👍 ${x.o.ups}</span></div>`).join(""):`<p class="note">Dinners you love show up here and get picked more often.</p>`;
  $("t-less").innerHTML=less.length?less.map(x=>`<div class="row"><span class="grow">${esc(R[x.id].n)}</span><button class="quiet" type="button" data-hide="${x.id}">Turn off</button></div>`).join(""):`<p class="note">Dinners rated down show up here and get picked less.</p>`;
  const ws=$("a-words");ws.textContent="";
  S.words.forEach(w=>{const b=document.createElement("button");b.type="button";b.className="chip";b.setAttribute("aria-pressed","true");
    b.setAttribute("aria-label","Remove "+w);b.textContent=w+"  ×";
    b.onclick=()=>{S.words=S.words.filter(x=>x!==w);avoidChanged();};ws.appendChild(b);});
  if(!S.words.length)ws.innerHTML=`<p class="note">None yet.</p>`;
  const pr=$("a-presets");pr.textContent="";
  Object.keys(RULES).filter(k=>k!=="veg").forEach(k=>{const b=document.createElement("button");b.type="button";b.className="chip";b.textContent=RULES[k].label;
    b.setAttribute("aria-pressed",S.avoid.includes(k));
    b.onclick=()=>{S.avoid=S.avoid.includes(k)?S.avoid.filter(x=>x!==k):S.avoid.concat(k);avoidChanged();};pr.appendChild(b);});
  $("a-hidden").innerHTML=S.hidden.length?S.hidden.map(id=>`<div class="row"><span class="grow">${esc(R[id].n)}</span><button class="btn" type="button" data-unhide="${id}">Bring back</button></div>`).join("")
    :`<p class="note">None. Use "Don't suggest this again" on any recipe.</p>`;
  const hist=S.ratings.map((x,i)=>({x,i})).sort((a,b)=>b.x.d.localeCompare(a.x.d)).slice(0,25);
  $("t-hist").innerHTML=hist.length?hist.map(({x,i})=>{
    const f=x.r>0?"👍":x.r<0?"👎":"😐";
    const who=x.who?Object.entries(x.who).map(([p,v])=>`${p} ${v>0?"👍":v<0?"👎":"😐"}`).join(", "):"";
    return `<div class="row"><div class="grow"><p><b>${f}</b> ${esc(R[x.id].n)}</p><p class="note">${esc([shortDate(x.d),who,x.nope?"didn't like "+x.nope.join(", "):""].filter(Boolean).join(" · "))}</p></div>
      <button class="quiet" type="button" data-unrate="${i}" aria-label="Delete this rating">Delete</button></div>`;}).join("")
    :`<p class="note">No ratings yet.</p>`;
}
$("a-form").addEventListener("submit",e=>{e.preventDefault();const inp=$("a-input");
  inp.value.split(",").map(s=>s.trim().toLowerCase()).filter(Boolean).forEach(w=>{if(!S.words.includes(w))S.words.push(w);});
  inp.value="";avoidChanged();});

/* ---------- settings ---------- */
let locResults=null,kBusy="";
function renderSettings(){
  const pl=$("p-list");pl.textContent="";
  S.people.forEach(p=>{const b=document.createElement("button");b.type="button";b.className="chip";b.setAttribute("aria-pressed","true");
    b.setAttribute("aria-label","Remove "+p);b.textContent=p+"  ×";
    b.onclick=()=>{if(confirm(`Remove ${p}? Their past ratings stay.`)){S.people=S.people.filter(x=>x!==p);save();refresh();}};pl.appendChild(b);});
  if(!S.people.length)pl.innerHTML=`<p class="note">No one added. Ratings count for the whole family.</p>`;
  $("backup-note").textContent=NATIVE?"Your data saves automatically on this Mac, with a daily copy kept for two weeks. Export a backup to move it to another computer."
    :REMOTE?"Your data lives on the Mac and is shared with every device that opens this page.":"Running in a browser, so data is saved in this browser only.";
  renderKSettings();renderLan();
}
function renderKSettings(){
  const el=$("kset"),st=KS.status;
  if(!st)return;
  if(!st.native){el.innerHTML=`<h3>Kroger</h3><p class="note">Kroger cart integration works in the Mac app.</p>`;return;}
  if(st.remote){
    el.innerHTML=`<h3>Kroger</h3>${st.error?`<p class="warn">${esc(st.error)}</p>`:""}
      <p class="note">${st.configured&&st.connected?`Connected through the Mac${S.kroger.locationName?` · ${esc(S.kroger.locationName)}`:""}. You can send the shopping list to your cart from the Shopping tab.`
        :"Kroger keys and sign-in are set up in Settings on the Mac. Once that's done, you can send the list to your cart from here."}</p>`;
    return;
  }
  const redirect=st.redirectUri||"http://localhost:8723/callback";
  el.innerHTML=`<h3>Kroger</h3>
    ${st.error?`<p class="warn">${esc(st.error)}</p>`:""}
    <p class="note">Send your shopping list straight to your Kroger cart (works with Kroger family stores like Ralphs, Fred Meyer, King Soopers, Fry's and Smith's). Kroger needs you to register a free developer app once.</p>
    <details${st.configured?"":" open"}><summary style="grid-template-columns:1fr"><span class="nm">1. Kroger developer keys ${st.configured?'<span class="ok">· saved</span>':""}</span></summary><div class="in">
      <ol class="steps-list">
        <li>Go to <a href="https://developer.kroger.com" target="_blank" rel="noopener">developer.kroger.com</a>, sign in with your Kroger account, and create an application.</li>
        <li>Choose the <b>Production</b> environment and turn on the <b>Cart</b>, <b>Products</b>, <b>Locations</b> and <b>Identity</b> APIs.</li>
        <li>Set the redirect URI to <code>${esc(redirect)}</code></li>
        <li>Paste the client ID and client secret below.</li>
      </ol>
      <form class="stack tight" id="k-creds">
        <div class="grid2"><label class="lbl">Client ID<input type="text" id="k-id" value="${esc(st.clientId||"")}" autocomplete="off" spellcheck="false"></label>
        <label class="lbl">Client secret<input type="password" id="k-secret" placeholder="${st.configured?"Saved. Leave blank to keep it.":""}" autocomplete="off"></label></div>
        <label class="lbl">Redirect URI<input type="text" id="k-redirect" value="${esc(redirect)}" spellcheck="false"></label>
        <div class="bar"><button class="btn primary" type="submit">Save keys</button>${st.configured?`<button class="quiet" type="button" id="k-forget">Remove keys</button>`:""}</div>
      </form></div></details>
    <details${st.configured&&!st.connected?" open":""}><summary style="grid-template-columns:1fr"><span class="nm">2. Your Kroger account ${st.connected?'<span class="ok">· connected</span>':""}</span></summary><div class="in">
      <p class="note">Opens Kroger's sign-in page in your web browser. When it says you're connected, come back here.</p>
      <div class="bar">${st.connected?`<button class="btn" type="button" id="k-connect">Reconnect</button><button class="quiet" type="button" id="k-disconnect">Disconnect</button>`:`<button class="btn primary" type="button" id="k-connect"${st.configured?"":" disabled"}>${kBusy==="connect"?"Waiting for Kroger…":"Connect Kroger account"}</button>`}</div>
    </div></details>
    <details${st.configured&&!S.kroger.locationId?" open":""}><summary style="grid-template-columns:1fr"><span class="nm">3. Your store ${S.kroger.locationId?`<span class="ok">· ${esc(S.kroger.locationName)}</span>`:""}</span></summary><div class="in">
      <form class="field" id="k-zip"><input type="text" id="k-zipin" inputmode="numeric" maxlength="5" placeholder="ZIP code" aria-label="ZIP code"><button class="btn" type="submit"${st.configured?"":" disabled"}>${kBusy==="loc"?"Searching…":"Find stores"}</button></form>
      <div>${(locResults||[]).map((l,i)=>`<div class="loc"><div><p class="nm">${esc(l.name)}</p><p class="note">${esc(l.addr)}</p></div><button class="btn" type="button" data-loc="${i}">${S.kroger.locationId===l.id?"Chosen":"Choose"}</button></div>`).join("")}</div>
      <div class="frow"><span class="flabel">Order type</span>${["PICKUP","DELIVERY"].map(m=>`<button type="button" class="chip" data-mod="${m}" aria-pressed="${S.kroger.modality===m}">${m==="PICKUP"?"Pickup":"Delivery"}</button>`).join("")}</div>
    </div></details>`;
}
let lanInfo=null;
async function renderLan(){
  const el=$("lanset");
  if(REMOTE){el.innerHTML=`<h3>On your phone</h3><p class="note">This page is coming from the Mac over your home Wi-Fi, so everything you change here shows up there too. To keep it on your home screen, tap Share, then Add to Home Screen.</p>`;return;}
  if(!NATIVE){el.hidden=true;return;}
  if(!lanInfo){try{lanInfo=await native("server.info");}catch(e){lanInfo={error:e.message};}}
  const i=lanInfo,urls=i.urls||[];
  el.innerHTML=`<h3>Use it on your phone</h3>
    ${i.error?`<p class="warn">${esc(i.error)}</p>`:""}
    <p class="note">Any phone or tablet on your home Wi-Fi can open the app in its web browser. It shares the same plan, shopping list and ratings with this Mac. It works while this app is open and the Mac is awake.</p>
    ${urls.length?`<div class="lan">${i.qr?`<img src="${i.qr}" alt="QR code for ${esc(urls[0])}" width="148" height="148">`:""}
      <div class="stack tight"><p>Point your phone's camera at the code, or type:</p>${urls.map(u=>`<code>${esc(u)}</code>`).join("")}
      <p class="note">On iPhone, tap Share, then Add to Home Screen, to give it an icon.</p></div></div>`
      :`<p class="note">This Mac isn't on a network right now.</p>`}`;
}

$("kset").addEventListener("submit",async e=>{
  e.preventDefault();
  if(e.target.id==="k-creds"){
    try{KS.status=Object.assign({native:true},await native("kroger.setCreds",{clientId:$("k-id").value,clientSecret:$("k-secret").value,redirectUri:$("k-redirect").value}));toast("Kroger keys saved.");}
    catch(err){toast(err.message);}
    renderKSettings();renderK();
  }
  if(e.target.id==="k-zip"){
    kBusy="loc";renderKSettings();const zip=$("k-zipin")?.value||"";
    try{const res=await native("kroger.locations",{zip});
      locResults=(res.data||[]).map(l=>({id:l.locationId,name:`${l.chain?cap(l.chain.toLowerCase())+" · ":""}${l.name||"Kroger"}`,
        addr:l.address?[l.address.addressLine1,l.address.city,l.address.state].filter(Boolean).join(", "):""}));
      if(!locResults.length)toast("No Kroger stores found near that ZIP.");}
    catch(err){toast(err.message);}
    kBusy="";renderKSettings();
  }
});
$("kset").addEventListener("click",async e=>{
  const t=e.target;
  if(t.id==="k-connect"){kBusy="connect";renderKSettings();
    try{KS.status=Object.assign({native:true},await native("kroger.connect"));toast("Kroger account connected.");}
    catch(err){toast(err.message);}
    kBusy="";renderKSettings();renderK();}
  if(t.id==="k-disconnect"){KS.status=Object.assign({native:true},await native("kroger.disconnect"));renderKSettings();renderK();}
  if(t.id==="k-forget"&&confirm("Remove your Kroger keys and sign-in from this Mac?")){KS.status=Object.assign({native:true},await native("kroger.forget"));renderKSettings();renderK();}
  const l=t.closest("[data-loc]");if(l){const x=locResults[+l.dataset.loc];S.kroger.locationId=x.id;S.kroger.locationName=x.name;S.kroger.picks={};kReset();save();renderKSettings();renderK();toast(`Store set to ${x.name}.`);}
  const m=t.closest("[data-mod]");if(m){S.kroger.modality=m.dataset.mod;save();renderKSettings();renderK();}
});
$("p-form").addEventListener("submit",e=>{e.preventDefault();const v=$("p-input").value.trim();
  if(v&&!S.people.includes(v))S.people.push(v.slice(0,30));$("p-input").value="";save();refresh();});
$("export").onclick=async()=>{
  const data=JSON.stringify(S,null,1);
  if(NATIVE){try{const r=await native("export",{data});if(r.saved)toast("Backup saved.");}catch(e){toast(e.message);}return;}
  const a=document.createElement("a");a.href=URL.createObjectURL(new Blob([data],{type:"application/json"}));a.download="whats-for-dinner-backup.json";a.click();
};
$("import").onclick=async()=>{
  const apply=text=>{try{const o=JSON.parse(text);if(!o||typeof o!=="object"||!("ratings" in o||"plan" in o))throw 0;
      if(!confirm("Replace everything in the app with this backup?"))return;
      S=Object.assign(blank(),o);sanitize();if(!S.plan)newPlan(monday(today()));relearn();kReset();flush();refresh();toast("Backup restored.");}
    catch(e){toast("That file isn't a What's for Dinner backup.");}};
  if(NATIVE){try{const r=await native("import");if(r.data)apply(r.data);}catch(e){toast(e.message);}return;}
  const inp=document.createElement("input");inp.type="file";inp.accept="application/json";
  inp.onchange=()=>{const f=inp.files[0];if(f)f.text().then(apply);};inp.click();
};

/* ---------- sidebar + routing ---------- */
function renderSide(){
  const n=S.people.length;
  $("sub").textContent=(n?`Table for ${n} · `:"")+"30 minutes or less";
  const r=S.ratings.length,a=S.words.length;
  $("sidefoot").textContent=r?`Learned from ${r} rating${r>1?"s":""}. Avoiding ${a} food${a===1?"":"s"}.`:"Rate dinners and the app learns what your family likes.";
  const badge=pending().length+learn().sug.length;
  const link=document.querySelector('nav a[data-v="tonight"]');
  link.innerHTML="Tonight"+(badge?`<span class="dot" aria-label="${badge} to review">${badge}</span>`:"");
}
const VIEWS=["tonight","week","shop","recipes","tastes","settings"];
function route(){
  const h=location.hash.slice(1),v=VIEWS.includes(h)?h:"tonight";
  VIEWS.forEach(x=>{$("view-"+x).hidden=x!==v;});
  document.querySelectorAll("nav a").forEach(a=>{if(a.dataset.v===v)a.setAttribute("aria-current","page");else a.removeAttribute("aria-current");});
}
window.addEventListener("hashchange",()=>{route();window.scrollTo(0,0);});

/* ---------- start ---------- */
(async()=>{
  try{await loadState();}
  catch(e){document.querySelector("main").innerHTML=`<section><div class="panel"><h3>Can't reach the Mac</h3><p class="note">${esc(e.message)}</p><div class="bar"><button class="btn primary" type="button" onclick="location.reload()">Try again</button></div></div></section>`;return;}
  if(!S.plan)newPlan(monday(today()));
  fixWeek();
  await kStatus();
  refresh();route();save();
  setInterval(syncCheck,4000);
  document.addEventListener("visibilitychange",()=>{if(!document.hidden)syncCheck();});
  window.addEventListener("focus",syncCheck);
  // Refresh "today" when the app has been open overnight.
  let day=today();
  setInterval(()=>{if(today()!==day){day=today();refresh();}},60000);
})();
