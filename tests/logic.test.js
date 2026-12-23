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
