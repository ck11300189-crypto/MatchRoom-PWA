// Mirror of migration_1.4.0.sql rules for local verification.
const assert=require('assert');
// scoring: fastest 11, others 10-floor((gap-1)/1000) min 0, DNF 0
function points(times){ // {id:ms|-1}
  const valid=Object.values(times).filter(v=>v>=0);
  const best=valid.length?Math.min(...valid):null;
  const out={};
  for(const [id,v] of Object.entries(times)){
    if(v<0||best===null) out[id]=0;
    else if(v===best) out[id]=11;
    else out[id]=Math.max(0,10-Math.floor((v-best-1)/1000));
  }
  return out;
}
assert.deepStrictEqual(points({a:60000,b:61500,c:-1}),{a:11,b:9,c:0});
assert.deepStrictEqual(points({a:-1,b:-1}),{a:0,b:0});
assert.deepStrictEqual(points({a:60000,b:60000}),{a:11,b:11});
// second place: total desc, last-round points desc; A=C tie & B diff -> C
function secondPlace(totals,last){
  const {A,B,C}=totals;
  if(A===C&&B!==A) return 'C';
  const ranked=['A','B','C'].sort((x,y)=>
    totals[y]-totals[x]|| (last[y]||0)-(last[x]||0) ||
    ({C:3,B:2,A:1}[y]-{C:3,B:2,A:1}[x]));
  return ranked[1];
}
assert.strictEqual(secondPlace({A:30,B:20,C:10},{}),'B');
assert.strictEqual(secondPlace({A:10,B:20,C:30},{}),'B');
assert.strictEqual(secondPlace({A:20,B:30,C:20},{}),'C'); // 1,3 tie -> 3 picks
assert.strictEqual(secondPlace({A:20,B:20,C:10},{A:5,B:9,C:0}),'A'); // tie total, B better last round -> A second
assert.strictEqual(secondPlace({A:20,B:20,C:10},{A:9,B:5,C:0}),'B');
assert.strictEqual(secondPlace({A:20,B:10,C:20},{}),'C');
// chat visibility
function visible(msg,viewerTeam,isOwner){
  const scope=msg.scope||'team';
  if(isOwner) return true;
  if(scope==='all') return true;
  return msg.team===viewerTeam;
}
assert.strictEqual(visible({scope:'all',team:'A'},'B',false),true);
assert.strictEqual(visible({scope:'team',team:'A'},'B',false),false);
assert.strictEqual(visible({scope:'team',team:'C'},'C',false),true);
assert.strictEqual(visible({team:'A'},'B',false),false); // legacy
assert.strictEqual(visible({scope:'team',team:'A'},null,true),true);
// undo: history pop restores scores/phase
function undo(state){
  const h=state.roundHistory[state.roundHistory.length-1];
  if(!h) throw new Error('no history');
  if(Object.keys(state.raceTimes).length) throw new Error('next round started');
  return {...state,scores:h.scoresBefore,round:h.round,matchPhase:h.phase,
    currentMap:h.map,raceTimes:h.times,nextPickTeam:h.nextPickTeamBefore||null,
    scoreMapPicks:state.scoreMapPicks.slice(0,h.scoreMapPicksLength),
    roundHistory:state.roundHistory.slice(0,-1),status:'active',winner:null};
}
const st={scores:{p1:20},round:3,matchPhase:'three_pick',currentMap:null,raceTimes:{},
  scoreMapPicks:[{map:'x'},{map:'y'}],status:'active',
  roundHistory:[{round:2,map:'y',phase:'three_map_active',times:{p1:60000},
    scoresBefore:{p1:9},scoreMapPicksLength:2,nextPickTeamBefore:'B'}]};
const back=undo(st);
assert.strictEqual(back.scores.p1,9); assert.strictEqual(back.round,2);
assert.strictEqual(back.currentMap,'y'); assert.strictEqual(back.roundHistory.length,0);
assert.throws(()=>undo({...st,raceTimes:{p1:1}}));
console.log('ALL LOGIC TESTS PASSED');

// 1.7.0 modes mirror: Bo3 wins, king bonus, car class grouping
function bo3Finish(wins,completed){return Math.max(wins.A,wins.B)>=2||completed>=5}
assert.strictEqual(bo3Finish({A:2,B:0},2),true);
assert.strictEqual(bo3Finish({A:1,B:1},2),false);
assert.strictEqual(bo3Finish({A:1,B:1},5),true);
function kingBonus(mode,phase,last){if(mode!=='points4_king'||phase!=='initial_maps')return null;
  return last.A>last.B?'A':last.B>last.A?'B':null}
assert.strictEqual(kingBonus('points4_king','initial_maps',{A:20,B:18}),'A');
assert.strictEqual(kingBonus('points4_king','score_map_active',{A:20,B:18}),null);
assert.strictEqual(kingBonus('points4_king','initial_maps',{A:19,B:19}),null);
function carInClass(c,cls){const n=String(c.name||"");if(cls==="Y")return c.car_class==="Y"||n.includes("年限");
  if(cls==="S")return c.car_class==="S"||/^L[-－]/.test(n)||n.includes("L系列");return c.car_class===cls}
assert.strictEqual(carInClass({name:'L-星艦',car_class:'A'},'S'),true);
assert.strictEqual(carInClass({name:'年限-榮耀',car_class:'T'},'Y'),true);
assert.strictEqual(carInClass({name:'普通車',car_class:'A'},'S'),false);
console.log('1.7.0 MODE TESTS PASSED');

// 1.7.1 clarified spec mirrors
function soloPicker(wins,roundWinner){return wins.A<wins.B?'A':wins.B<wins.A?'B':roundWinner}
assert.strictEqual(soloPicker({A:3,B:5},'A'),'A');
assert.strictEqual(soloPicker({A:4,B:4},'B'),'B'); // 追平者選
function asiaKingPoints(isKing,isBest){return isBest?(isKing?12:11):null}
assert.strictEqual(asiaKingPoints(true,true),12);
assert.strictEqual(asiaKingPoints(false,true),11);
function bo3Set3Win(wa,wb){const hi=Math.max(wa,wb),lo=Math.min(wa,wb);return (hi>=5&&lo<4)||(hi>=5&&hi-lo>=2&&lo>=4)||hi>=8}
assert.strictEqual(bo3Set3Win(5,3),true);
assert.strictEqual(bo3Set3Win(5,4),false);
assert.strictEqual(bo3Set3Win(6,4),true);
assert.strictEqual(bo3Set3Win(8,7),true);
const ANNUAL=["浴火嘯天","天蓬","神風玉堂","御炎神兵","奔雷聖衛","裂地玄甲","星海幻翼","炎君","蒼瑞","玄月","幻金龍影","燼蛇"];
assert.strictEqual(ANNUAL.length,12);
function aiLocal(t){return {winnerBy:/慢/.test(t)?'slower':'faster',mult:/兩倍/.test(t)?2:1}}
assert.deepStrictEqual(aiLocal('比誰更慢，成績變兩倍'),{winnerBy:'slower',mult:2});
console.log('1.7.1 SPEC TESTS PASSED');

// 1.7.2 known-format lookup mirror (templates.js KNOWN_FORMATS order)
const KNOWN=[["亞洲盃","asia"],["單挑","solo"],["搶七","solo"],["全速對決","speed2v"],["四人積分","points4_king"],["王圖","king2v"],["轉盤滴血",null]];
function knownFormat(t){const f=KNOWN.find(([k])=>t.includes(k));return f?f[1]:"none"}
assert.strictEqual(knownFormat("亞洲盃"),"asia"); // 不可再被猜成計時搶七
assert.strictEqual(knownFormat("亞洲盃賽制"),"asia");
assert.strictEqual(knownFormat("單挑搶七"),"solo");
assert.strictEqual(knownFormat("比誰更慢"),"none");
console.log('1.7.2 KNOWN-FORMAT TESTS PASSED');
