/* MatchRoom 1.4.0 features: notifications, undo, voice (WebRTC+Supabase
   signaling), auto-detect results (ADB wireless / Shizuku), settings. */
(function(){
'use strict';
const $=id=>document.getElementById(id);
const AB=()=>window.AndroidBridge||null;
function bridgeCall(names,...args){
  const b=AB(); if(!b) return undefined;
  for(const n of names){ if(typeof b[n]==='function'){ try{return b[n](...args);}catch(e){return {error:String(e&&e.message||e)};} } }
  return undefined;
}
function pref(k,d){try{const v=localStorage.getItem(k);return v===null?d:v;}catch(e){return d;}}
function setPref(k,v){try{localStorage.setItem(k,v);}catch(e){}}
const notifyOn=()=>pref('mr_notify','on')==='on';
const ttsOn=()=>pref('mr_tts','on')==='on';
const autoDetectOn=()=>pref('mr_autodetect','off')==='on';
const detectMethod=()=>pref('mr_detect_method','adb'); // adb | shizuku

/* ---------- notifications ---------- */
function speak(text){
  if(!ttsOn()) return;
  const r=bridgeCall(['speak'],text);
  if(r!==undefined) return;
  try{
    if(window.speechSynthesis){
      const u=new SpeechSynthesisUtterance(text);
      u.lang={en:'en-US',vi:'vi-VN','zh-Hans':'zh-CN','zh-Hant':'zh-TW'}[window.MRI18n?MRI18n.lang:'zh-Hant']||'zh-TW';
      speechSynthesis.cancel(); speechSynthesis.speak(u);
    }
  }catch(e){}
}
function systemNotify(title,body){
  if(!notifyOn()) return;
  const r=bridgeCall(['notifyNextRace'],JSON.stringify({title,body,speakText:'',ttsEnabled:false}));
  if(r!==undefined) return;
  try{
    if(window.Notification && Notification.permission==='granted'){
      new Notification(title,{body});
    }
  }catch(e){}
}
let floatTimer=null;
function pickFloat(){
  const el=$('pickFloat'); if(!el) return;
  el.textContent=window.t?t('輪到你選圖'):'輪到你選圖';
  el.style.display=''; el.classList.remove('show'); void el.offsetWidth; el.classList.add('show');
  clearTimeout(floatTimer);
  floatTimer=setTimeout(()=>{el.style.display='none';el.classList.remove('show');},2600);
}
function scoreLine(){
  const MR=window.MR; if(!MR) return '';
  return MR.teamList().map(x=>x+' '+MR.teamTotal(x)).join(' : ');
}
function myScore(){
  const MR=window.MR; if(!MR) return 0;
  return MR.scores[MR.me.id]||0;
}

/* state transition detection */
let prevKey=null, prevMap=null, prevPhase=null, lastPending='', sessionStarted=false;
function myPickTurn(){
  const MR=window.MR; if(!MR||!MR.room) return false;
  const mine=MR.players.find(p=>p.id===MR.me.id); if(!mine) return false;
  const phase=MR.matchPhase;
  if(phase==='three_pick'){
    if(MR.scoreMapPicks.length===0) return !!mine.owner;
    return mine.team===MR.nextPickTeam && !!mine.captain;
  }
  if(phase==='draft'){
    const turn=window.currentMapDraftTurn;
    return !!turn && mine.team===turn.team && !!mine.captain;
  }
  if(phase==='score_pick'){
    const turn=window.currentMapDraftTurn;
    return !!turn && mine.team===turn.team && !!mine.captain;
  }
  return false;
}
function onState(s){
  const MR=window.MR; if(!MR) return;
  const phase=s.matchPhase||MR.matchPhase, map=s.currentMap||null;
  const pickKey=phase+'|'+(MR.scoreMapPicks.length)+'|'+(MR.mapPicks.length)+'|'+(MR.nextPickTeam||'');
  if(prevKey!==null && pickKey!==prevKey && myPickTurn()){
    pickFloat();
    systemNotify('MatchRoom', (window.t?t('輪到你選圖'):'輪到你選圖')+' · '+scoreLine());
    speak(window.t?t('輪到你選圖'):'輪到你選圖');
  }
  const racing=['initial_maps','score_map_active','three_map_active'].includes(phase);
  if(prevMap!==null && racing && map && map!==prevMap){
    const title=(window.t?t('下一張圖'):'下一張圖')+': '+MR.mapLabel(map);
    const body=scoreLine()+' · '+(window.t?t('總比分'):'總比分')+' / '+(MR.me.name||'')+' '+myScore();
    systemNotify(title,body);
    speak(title+'. '+scoreLine());
  }
  prevKey=pickKey; prevMap=map; prevPhase=phase;
  if(AB()&&MR.room&&!sessionStarted){sessionStarted=true;bridgeCall(['startMatchSession']);}
  const db=$('autoDetectBtn');
  if(db) db.style.display=(autoDetectOn()&&racing&&!MR.me.spectator)?'':'none';
  if(autoDetectOn()&&racing&&!MR.me.spectator&&AB()&&prevPhase!==phase){
    bridgeCall(['startScoreWatch'],JSON.stringify(detectConfig()));
  }
  if(AB()){
    const pending=bridgeCall(['getPendingScoreResult']);
    if(pending&&typeof pending==='string'&&pending.length>2&&pending!==lastPending){
      lastPending=pending;
      try{handleScoreResult(JSON.parse(pending));}catch(e){}
    }
  }
}

/* ---------- undo ---------- */
async function undoRound(){
  const MR=window.MR; if(!MR||!MR.room) return;
  if(!window.confirm('確定要回上一步嗎？上一回合的分數會退回，成績可重新修改後再提交。')) return;
  try{
    const s=await MR.rpc('revert_last_round',{p_code:MR.room.code,p_token:MR.me.token});
    MR.applyState(s); MR.renderMapPicker(); MR.buildResults(false);
    MR.toast('已退回上一回合，請修正成績後重新提交');
  }catch(e){ MR.toast('回上一步失敗：'+e.message); }
}

/* ---------- voice: WebRTC mesh + Supabase signaling ---------- */
const Voice={
  scope:'all', micOn:false, stream:null, peers:{}, pollTimer:null, lastId:0, started:false,
  async ensureStream(){
    if(this.stream) return this.stream;
    if(!navigator.mediaDevices||!navigator.mediaDevices.getUserMedia)
      throw new Error('此環境不支援麥克風（需 HTTPS 或 Android App）');
    this.stream=await navigator.mediaDevices.getUserMedia({audio:{echoCancellation:true,noiseSuppression:true},video:false});
    this.stream.getAudioTracks().forEach(tr=>tr.enabled=false);
    return this.stream;
  },
  roomPlayers(){
    const MR=window.MR; return MR?MR.players.filter(p=>p.id!==MR.me.id):[];
  },
  audibleTo(peer){
    const MR=window.MR; if(!MR||!this.micOn) return false;
    if(this.scope==='all') return true;
    const mine=MR.players.find(p=>p.id===MR.me.id);
    const other=MR.players.find(p=>p.id===peer);
    return !!mine&&!!other&&mine.team&&mine.team===other.team;
  },
  applySenders(){
    for(const id in this.peers){
      const pc=this.peers[id];
      pc.getSenders().forEach(sd=>{
        if(sd.track&&sd.track.kind==='audio') sd.track.enabled=this.audibleTo(id);
      });
    }
    if(this.stream) this.stream.getAudioTracks().forEach(tr=>tr.enabled=this.micOn);
  },
  async signal(to,kind,payload){
    const MR=window.MR;
    await MR.rpc('send_voice_signal',{p_code:MR.room.code,p_token:MR.me.token,p_to:to,p_kind:kind,p_payload:payload||{}});
  },
  newPeer(id){
    const MR=window.MR;
    const pc=new RTCPeerConnection({iceServers:[{urls:'stun:stun.l.google.com:19302'}]});
    this.peers[id]=pc;
    if(this.stream) this.stream.getTracks().forEach(tr=>pc.addTrack(tr,this.stream));
    pc.onicecandidate=e=>{ if(e.candidate) this.signal(id,'ice',e.candidate.toJSON()).catch(()=>{}); };
    pc.ontrack=e=>{
      let el=document.querySelector('audio[data-voice="'+id+'"]');
      if(!el){ el=document.createElement('audio'); el.autoplay=true; el.dataset.voice=id; $('voiceAudios').appendChild(el); }
      el.srcObject=e.streams[0];
      el.play&&el.play().catch(()=>{});
    };
    pc.onconnectionstatechange=()=>{
      if(['failed','closed','disconnected'].includes(pc.connectionState)){
        try{pc.close();}catch(e){}
        delete this.peers[id];
      }
    };
    return pc;
  },
  async connectTo(id){
    if(this.peers[id]) return;
    const pc=this.newPeer(id);
    const offer=await pc.createOffer();
    await pc.setLocalDescription(offer);
    await this.signal(id,'offer',{sdp:offer.sdp,type:offer.type,scope:this.scope});
  },
  async handle(sig){
    const MR=window.MR, from=sig.from;
    if(sig.kind==='hello'){
      // deterministic initiator: smaller id offers
      if(MR.me.id<from) this.connectTo(from).catch(()=>{});
      return;
    }
    if(sig.kind==='bye'){
      if(this.peers[from]){try{this.peers[from].close();}catch(e){}delete this.peers[from];}
      return;
    }
    let pc=this.peers[from];
    if(sig.kind==='offer'){
      if(!pc) pc=this.newPeer(from);
      await pc.setRemoteDescription(new RTCSessionDescription(sig.payload));
      const ans=await pc.createAnswer();
      await pc.setLocalDescription(ans);
      await this.signal(from,'answer',{sdp:ans.sdp,type:ans.type});
      this.applySenders();
    }else if(sig.kind==='answer'&&pc){
      await pc.setRemoteDescription(new RTCSessionDescription(sig.payload));
      this.applySenders();
    }else if(sig.kind==='ice'&&pc){
      try{await pc.addIceCandidate(new RTCIceCandidate(sig.payload));}catch(e){}
    }
  },
  async poll(){
    const MR=window.MR; if(!MR||!MR.room) return;
    try{
      const rows=await MR.rpc('poll_voice_signals',{p_code:MR.room.code,p_token:MR.me.token,p_since_id:this.lastId});
      for(const r of (rows||[])){ this.lastId=Math.max(this.lastId,r.id); await this.handle(r); }
    }catch(e){/* keep polling */}
  },
  async start(){
    if(this.started) return;
    const MR=window.MR;
    if(!MR||!MR.room) throw new Error('請先加入房間');
    if(MR.me.spectator) throw new Error('觀眾不能使用麥克風');
    await this.ensureStream();
    this.started=true;
    await this.signal('*','hello',{});
    this.roomPlayers().forEach(p=>{ if(MR.me.id<p.id) this.connectTo(p.id).catch(()=>{}); });
    this.pollTimer=setInterval(()=>this.poll(),1000);
    this.poll();
  },
  async setMic(on){
    if(on) await this.start();
    this.micOn=on;
    this.applySenders();
    const st=$('micStatus');
    if(st) st.textContent=on?('麥克風已開啟（'+(this.scope==='all'?'全麥':'隊伍麥')+'）。再次長按關麥。'):'麥克風已關閉。長按按鈕跑條跑滿開麥。';
    const lb=$('micLabel'); if(lb) lb.textContent=on?'麥克風開啟中（長按關閉）':'長按開麥';
    $('micBtn')&&$('micBtn').classList.toggle('on',on);
  }
};
function initMic(){
  const btn=$('micBtn'); if(!btn) return;
  const scopeBtn=$('micScopeBtn');
  if(scopeBtn) scopeBtn.onclick=()=>{
    Voice.scope=Voice.scope==='all'?'team':'all';
    scopeBtn.textContent=Voice.scope==='all'?'全麥':'隊伍麥';
    Voice.applySenders();
    if(window.MR) MR.toast(Voice.scope==='all'?'全麥：所有人聽得到':'隊伍麥：只有自己隊伍聽得到');
  };
  let timer=null,startAt=0;
  const HOLD=700;
  const begin=e=>{
    e.preventDefault();
    startAt=Date.now();
    const bar=$('micProgress');
    const tick=()=>{
      const p=Math.min(1,(Date.now()-startAt)/HOLD);
      if(bar) bar.style.width=(p*100)+'%';
      if(p<1) timer=requestAnimationFrame(tick);
    };
    tick();
    timer=setTimeout(async()=>{
      cancelAnimationFrame(timer);
      if(bar) bar.style.width='0%';
      try{ await Voice.setMic(!Voice.micOn); }
      catch(err){
        const st=$('micStatus');
        if(st) st.textContent='麥克風無法開啟：'+err.message+'。請確認已允許麥克風權限（設定 → 應用程式 → MatchRoom → 權限），或此環境不支援。';
        if(window.MR) MR.toast('麥克風無法開啟：'+err.message);
      }
    },HOLD);
  };
  const cancel=()=>{
    clearTimeout(timer); cancelAnimationFrame(timer);
    const bar=$('micProgress'); if(bar) bar.style.width='0%';
  };
  btn.addEventListener('pointerdown',begin);
  btn.addEventListener('pointerup',cancel);
  btn.addEventListener('pointerleave',cancel);
  btn.addEventListener('pointercancel',cancel);
}

/* ---------- auto-detect ---------- */
let detectRows=[];
function showDetectModal(rows){
  detectRows=rows;
  const MR=window.MR;
  const wrap=$('detectRows');
  wrap.innerHTML=rows.map((r,i)=>{
    const opts=MR.players.map(p=>'<option value="'+p.id+'"'+(p.id===r.playerId?' selected':'')+'>'+
      p.name.replace(/</g,'&lt;')+' ('+(p.team||'-')+')</option>').join('');
    return '<div class="detect-row"><select data-detect-player="'+i+'">'+opts+'</select>'+
      '<input data-detect-time="'+i+'" value="'+(r.dnf?'':(r.timeText||''))+'" placeholder="01:35:04" '+(r.dnf?'disabled':'')+'>'+
      '<label class="checkrow"><input type="checkbox" data-detect-dnf="'+i+'"'+(r.dnf?' checked':'')+'> 未完成</label></div>';
  }).join('')||'<p class="muted">沒有辨識到成績，請確認結算畫面後再試，或手動輸入。</p>';
  wrap.querySelectorAll('[data-detect-dnf]').forEach(cb=>cb.onchange=()=>{
    const inp=wrap.querySelector('[data-detect-time="'+cb.dataset.detectDnf+'"]');
    if(inp) inp.disabled=cb.checked;
  });
  $('detectModal').style.display='';
}
function matchPlayers(records){
  const MR=window.MR;
  const norm=s=>String(s||'').replace(/\s+/g,'').toLowerCase();
  return records.map(r=>{
    let best=null,bestScore=0;
    for(const p of MR.players){
      const a=norm(r.name),b=norm(p.name);
      let score=0;
      if(a&&a===b) score=3;
      else if(a&&b&&(a.includes(b)||b.includes(a))) score=2;
      else if(r.isSelf&&p.id===MR.me.id) score=1;
      if(score>bestScore){bestScore=score;best=p;}
    }
    return {name:r.name||'',playerId:best?best.id:MR.me.id,
      timeText:r.timeText||(r.timeMs?MR.formatTime(r.timeMs):''),
      dnf:!!r.dnf||r.timeMs===-1};
  });
}
function detectConfig(){
  const MR=window.MR;
  const gameNick=pref('mr_game_nickname','')||MR.me.name||'';
  return {captureSource:detectMethod(),selfNickname:gameNick,selfNicknames:[gameNick],
    players:MR.players.map(p=>({id:p.id,name:p.name,team:p.team,
      gameNickname:p.id===MR.me.id?gameNick:p.name,isSelf:p.id===MR.me.id})),
    intervalMs:3000,timeoutMs:480000,ttsEnabled:ttsOn(),notifyOnResult:true};
}
function handleScoreResult(res){
  const rows=(res&&(res.rows||res.records||res.results))||[];
  const records=rows.map(r=>({name:r.nicknameRaw||r.name||'',isSelf:!!r.isSelf,
    timeText:r.fillText&&r.fillText!=='-1'?r.fillText:(r.timeText||''),
    timeMs:r.timeMs,dnf:!!r.dnf||r.timeMs===-1,matchedPlayerId:r.matchedPlayerId}));
  const matched=matchPlayers(records);
  records.forEach((r,i)=>{ if(r.matchedPlayerId) matched[i].playerId=r.matchedPlayerId; });
  showDetectModal(matched);
}
async function runDetect(){
  const MR=window.MR;
  if(!AB()){ MR.toast('自動偵測需 Android 版 App，網頁版請手動輸入'); return; }
  MR.toast('正在截圖辨識…');
  const r=bridgeCall(['captureAndRecognize'],JSON.stringify(detectConfig()));
  if(r===undefined) MR.toast('此版本未支援自動偵測，請手動輸入');
}
/* native callback entry */
window.__mrDetectResult=function(json){
  try{ handleScoreResult(typeof json==='string'?JSON.parse(json):json); }
  catch(e){ if(window.MR) MR.toast('辨識結果解析失敗'); }
};
window.MRNative={onEvent:function(type,json){
  let data={}; try{data=typeof json==='string'?JSON.parse(json):json;}catch(e){}
  const MR=window.MR;
  if(type==='scoreResult'){ lastPending=typeof json==='string'?json:JSON.stringify(data); handleScoreResult(data); }
  else if(type==='scoreWatchError'){ if(MR)MR.toast(data.error==='needs_pairing'?'自動偵測需要重新配對（設定 → 自動偵測）':'自動偵測錯誤：'+(data.error||'')); }
  else if(type==='adbPairResult'){ const el=$('adbStatus'); if(el)el.textContent=data.ok?'配對成功！接著按「連線」。':'配對失敗：'+(data.error||'請確認配對碼未過期、同一 Wi-Fi'); }
  else if(type==='adbConnectResult'){ const el=$('adbStatus'); if(el)el.textContent=data.ok?'ADB 連線成功，可以使用自動偵測。':'連線失敗：'+(data.error||'請確認無線偵錯已開啟'); }
  else if(type==='shizukuPermissionResult'){ const el=$('shizukuStatus'); if(el)el.textContent=data.granted?'Shizuku 已授權，可以使用自動偵測。':'Shizuku 未授權，請在 Shizuku 裡允許 MatchRoom。'; }
}};
function applyDetect(){
  const MR=window.MR, wrap=$('detectRows');
  const mine=wrap.querySelectorAll('[data-detect-player]');
  let applied=0;
  mine.forEach(sel=>{
    const i=sel.dataset.detectPlayer;
    if(sel.value!==MR.me.id) return;
    const dnf=wrap.querySelector('[data-detect-dnf="'+i+'"]').checked;
    const time=wrap.querySelector('[data-detect-time="'+i+'"]').value;
    const input=document.querySelector('[data-my-time]');
    const dnfBox=document.querySelector('[data-my-dnf]');
    if(dnfBox) dnfBox.checked=dnf;
    if(input){ input.value=dnf?'':time; input.disabled=dnf; input.dispatchEvent(new Event('input')); }
    applied++;
  });
  $('detectModal').style.display='none';
  bridgeCall(['clearPendingScoreResult']); lastPending='';
  MR.toast(applied?'已填入你的成績，確認後按「提交我的成績」':'辨識結果中沒有對應到你，請手動輸入');
}

/* ---------- settings ---------- */
function initSettings(){
  const langSel=$('langSelect');
  if(langSel){
    langSel.value=pref('mr-lang','auto');
    langSel.onchange=()=>window.MRI18n&&MRI18n.setLang(langSel.value);
  }
  const nt=$('notifyToggle'),tt=$('ttsToggle');
  if(nt){nt.checked=notifyOn();nt.onchange=()=>setPref('mr_notify',nt.checked?'on':'off');}
  if(tt){tt.checked=ttsOn();tt.onchange=()=>setPref('mr_tts',tt.checked?'on':'off');}
  const permBtn=$('notifyPermBtn'),hint=$('notifyHint');
  function refreshPermHint(){
    if(!hint) return;
    let state='unknown';
    const r=bridgeCall(['getNotificationPermissionState']);
    if(typeof r==='string'){ try{const j=JSON.parse(r); state=j.granted?'granted':(j.shouldShowRationale?'prompt':'denied'); if(!j.runtimePermissionRequired)state=j.notificationsEnabled?'granted':'denied';}catch(e){state=r;} }
    else if(window.Notification) state=Notification.permission;
    if(state==='granted') hint.textContent='通知權限已開啟：輪到選圖與開打時會跳系統通知。';
    else if(state==='denied') hint.textContent='通知權限已被拒絕，遊戲中將收不到選圖／開打提醒。可按下方按鈕重新開啟，或到系統設定 → 應用程式 → MatchRoom → 通知開啟。';
    else hint.textContent='開啟通知後，輪到你選圖、以及選圖完成要開打時，會跳系統通知播報地圖與各隊成績，遊戲中也看得到。';
    if(permBtn) permBtn.textContent=state==='granted'?'通知已開啟（開啟系統設定）':'允許通知權限';
  }
  if(permBtn) permBtn.onclick=async()=>{
    // explain first, then ask (never jump straight to the system dialog)
    if(!window.confirm('MatchRoom 想傳送通知給你：\n・輪到你選圖時提醒你\n・選圖完成要開打時，播報下一張地圖與各隊成績\n這樣在遊戲中也看得到。\n\n按「確定」後會跳出系統權限詢問，請選「允許」。')) return;
    const r=bridgeCall(['requestNotificationPermission']);
    if(r===undefined&&window.Notification){
      try{ await Notification.requestPermission(); }catch(e){}
    }
    setTimeout(refreshPermHint,600);
  };
  refreshPermHint();

  const adt=$('autoDetectToggle');
  if(adt){adt.checked=autoDetectOn();adt.onchange=()=>{setPref('mr_autodetect',adt.checked?'on':'off');
    if(window.MR) MR.toast(adt.checked?'已開啟自動偵測（比賽畫面會出現偵測按鈕）':'已關閉自動偵測，改手動輸入');};}
  const gn=$('gameNickname');
  if(gn){gn.value=pref('mr_game_nickname','');gn.onchange=()=>setPref('mr_game_nickname',gn.value.trim());}
  const methodSel=$('detectMethod');
  if(methodSel){methodSel.value=detectMethod();
    methodSel.onchange=()=>{setPref('mr_detect_method',methodSel.value);refreshMethodBox();};}
  function refreshMethodBox(){
    const m=detectMethod();
    if($('adbPairBox')) $('adbPairBox').style.display=m==='adb'?'':'none';
    if($('shizukuBox')) $('shizukuBox').style.display=m==='shizuku'?'':'none';
  }
  refreshMethodBox();

  const status=$('adbStatus');
  const setStatus=s=>{if(status)status.textContent=s;};
  if($('adbPairBtn')) $('adbPairBtn').onclick=async()=>{
    const addr=($('adbPairAddr').value||'').trim(),code=($('adbPairCode').value||'').trim();
    if(!addr||code.length!==6) return setStatus('請填配對 IP:連接埠與 6 位配對碼（手機「使用配對碼配對裝置」畫面顯示）。');
    setStatus('配對中…');
    const parts=addr.split(':');
    const r=bridgeCall(['pairManual'],parts[0],parseInt(parts[1]||'0',10),code);
    if(r===undefined) setStatus('此版本未支援 ADB 配對，請用 Android 版 App。');
  };
  if($('adbConnBtn')) $('adbConnBtn').onclick=async()=>{
    const addr=($('adbConnAddr').value||'').trim();
    if(!addr) return setStatus('請填無線偵錯主畫面的 IP:連接埠。');
    setPref('mr_adb_addr',addr);
    setStatus('連線中…');
    const r=bridgeCall(['connectAdb']);
    if(r===undefined) setStatus('此版本未支援 ADB 連線，請用 Android 版 App。');
  };
  if($('adbConnAddr')) $('adbConnAddr').value=pref('mr_adb_addr','');
  if($('shizukuBtn')) $('shizukuBtn').onclick=async()=>{
    const st=$('shizukuStatus');
    let r=bridgeCall(['requestShizukuPermission']);
    if(r===undefined){ if(st)st.textContent='此版本未內建 Shizuku 支援，請改用無線偵錯（ADB）。'; return; }
    if(r&&r.then) r=await r.catch(e=>({error:e.message}));
    if(st) st.textContent=r&&r.error?('Shizuku 授權失敗：'+r.error):'已向 Shizuku 請求授權，請在彈出視窗選「允許」。';
  };
  if($('undoRoundBtn')) $('undoRoundBtn').onclick=undoRound;
  if($('autoDetectBtn')) $('autoDetectBtn').onclick=runDetect;
  if($('detectCancel')) $('detectCancel').onclick=()=>{$('detectModal').style.display='none';};
  if($('detectApply')) $('detectApply').onclick=applyDetect;
}
document.addEventListener('DOMContentLoaded',()=>{initSettings();initMic();});
document.addEventListener('visibilitychange',()=>{
  if(document.visibilityState!=='visible'||!AB())return;
  const pending=bridgeCall(['getPendingScoreResult']);
  if(pending&&typeof pending==='string'&&pending.length>2&&pending!==lastPending){
    lastPending=pending; try{handleScoreResult(JSON.parse(pending));}catch(e){}
  }
});
window.MRFeatures={onState,undoRound,runDetect,Voice,systemNotify,speak,pickFloat};
})();
