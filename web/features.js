/* MatchRoom 1.4.0 features: notifications, undo, voice (WebRTC+Supabase
   signaling), auto-detect results (ADB wireless / Shizuku), settings. */
(function(){
'use strict';
const $=id=>document.getElementById(id);
const AB=()=>window.AndroidBridge||null;
function bridgeCall(names,...args){
  const b=AB(); if(!b) return undefined;
  for(const n of names){ if(typeof b[n]==='function'){ try{const r=b[n](...args); return r===undefined?null:r;}catch(e){return {error:String(e&&e.message||e)};} } }
  return undefined;
}
function pref(k,d){try{const v=localStorage.getItem(k);return v===null?d:v;}catch(e){return d;}}
function setPref(k,v){try{localStorage.setItem(k,v);}catch(e){}}
const notifyOn=()=>pref('mr_notify','on')==='on';
const ttsOn=()=>pref('mr_tts','on')==='on';
const queenVoiceOn=()=>pref('mr_queen_voice','off')==='on';
const autoDetectOn=()=>pref('mr_autodetect','off')==='on';
const autoSubmitOn=()=>pref('mr_autosubmit','on')==='on';
const detectMethod=()=>pref('mr_detect_method','adb'); // adb | shizuku

/* ---------- notifications ---------- */
function speakQueenMapName(name){
  const r=bridgeCall(['speak'],name,'queen');
  if(r!==undefined) return;
  try{const u=new SpeechSynthesisUtterance(name);u.pitch=0.68;u.rate=0.88;u.lang='zh-TW';speechSynthesis.speak(u);}catch(e){}
}

/* ---------- 女皇語音包熱更新 ----------
   語音包是獨立 JSON（整句音檔），App 檢查 manifest 有新版就下載存 localStorage，
   之後換聲音只更新語音包、不用重裝 App。內建 queen-voice.js 為離線備援。 */
const QUEEN_PACK_MANIFEST='https://raw.githubusercontent.com/ck11300189-crypto/MatchRoom-PWA/refs/heads/test/1.6.0-ui/voice-pack/queen-manifest.json';
// raw CDN 有數分鐘快取，剛發布新語音包時會先拿到舊 manifest；改走 GitHub API 直讀（無 CDN 快取），失敗再退回 raw。
const QUEEN_PACK_MANIFEST_API='https://api.github.com/repos/ck11300189-crypto/MatchRoom-PWA/contents/voice-pack/queen-manifest.json?ref=test%2F1.6.0-ui';
async function fetchQueenManifest(){
  try{
    const r=await fetch(QUEEN_PACK_MANIFEST_API,{cache:'no-store',headers:{'Accept':'application/vnd.github.raw+json'}});
    if(r.ok){const j=await r.json();if(j&&j.version)return j;if(j&&j.content)return JSON.parse(decodeURIComponent(escape(atob(j.content.replace(/\s/g,'')))));}
  }catch(e){}
  const r=await fetch(QUEEN_PACK_MANIFEST+'?t='+Date.now(),{cache:'no-store'});
  if(!r.ok)throw new Error('manifest '+r.status);
  return await r.json();
}
/* 內建女皇語音（236KB）改延遲載入：沒開女皇語音的人啟動不用解析它。 */
const QUEEN_BUILTIN_VER=6;
let queenPackVer=QUEEN_BUILTIN_VER, queenBuiltinLoading=null;
function ensureQueenBuiltin(){
  if(window.MRQueenVoice&&window.MRQueenVoice.test) return Promise.resolve();
  if(queenBuiltinLoading) return queenBuiltinLoading;
  queenBuiltinLoading=new Promise(res=>{
    const sc=document.createElement('script');sc.src='queen-voice.js';
    sc.onload=()=>res();sc.onerror=()=>res();document.head.appendChild(sc);
  });
  return queenBuiltinLoading;
}
try{
  const sv=parseInt(pref('mr_queen_pack_ver','0'),10)||0;
  if(sv>queenPackVer){
    const saved=JSON.parse(pref('mr_queen_pack','null'));
    if(saved&&saved.test){window.MRQueenVoice=saved;queenPackVer=sv;}
  }
}catch(e){}
function queenPackStatus(msg){const el=$('queenVoicePackStatus');if(el)el.textContent=msg||('目前語音包 v'+queenPackVer+'（之後換聲音下載語音包就好，不用重裝 App）');}
let queenPackChecking=false, queenPackLastCheck=0, queenPackRetried=false, queenPackRechecks=0;
async function checkQueenVoicePack(manual){
  if(queenPackChecking) return;
  const now=Date.now();
  if(!manual && now-queenPackLastCheck<5000) return; // 前景切回節流 5 秒，避免狂打又不擋更新
  queenPackChecking=true; queenPackLastCheck=now;
  if(manual)queenPackStatus('檢查語音包更新中…');
  try{
    const m=await fetchQueenManifest();
    if(!(m.version>queenPackVer)){
      queenPackStatus('目前語音包 v'+queenPackVer+'，已是最新（'+new Date().toLocaleTimeString()+' 檢查；之後換聲音下載語音包就好，不用重裝 App）');
      // 剛發布時 CDN/API 可能還沒傳播完，排程延遲重查，使用者不用手動按。
      if(queenPackRechecks<3){queenPackRechecks++;setTimeout(()=>{queenPackLastCheck=0;checkQueenVoicePack(false);},45000);}
      return;
    }
    queenPackStatus('下載女皇語音包 v'+m.version+' 中…');
    const pr=await fetch(m.url+'?t='+Date.now(),{cache:'no-store'});
    if(!pr.ok)throw new Error('pack '+pr.status);
    const p=await pr.json();
    const clips=p.clips||p;
    for(const k of ['test','pick','nextmap','start']){if(!clips[k]||String(clips[k]).indexOf('data:audio')!==0)throw new Error('pack clip '+k);}
    window.MRQueenVoice=clips; queenPackVer=m.version;
    try{setPref('mr_queen_pack',JSON.stringify(clips));setPref('mr_queen_pack_ver',String(m.version));}catch(e){}
    queenPackStatus('女皇語音包已更新到 v'+m.version+'，免重裝即生效。點試聽聽聽看。');
    if(window.MR&&MR.toast)MR.toast('女皇語音包已自動更新到 v'+m.version);
  }catch(e){
    // 不再靜默失敗：狀態列顯示原因，自動檢查失敗 8 秒後重試一次（冷啟動網路未就緒）
    queenPackStatus('語音包檢查失敗（'+e.message+'），先用目前 v'+queenPackVer+'。可按「檢查語音包更新」重試。');
    if(!manual&&!queenPackRetried){queenPackRetried=true;queenPackLastCheck=0;setTimeout(()=>checkQueenVoicePack(false),8000);}
  }finally{queenPackChecking=false;}
}

let queenAudio=null;
function playQueenClip(key,after){
  try{
    const src=window.MRQueenVoice&&MRQueenVoice[key];
    if(!src){ensureQueenBuiltin().then(()=>playQueenClip(key,after));return true;}
    if(queenAudio){queenAudio.pause();}
    queenAudio=new Audio(src);
    if(after) queenAudio.onended=after;
    queenAudio.play().catch(()=>{if(after)after();});
    return true;
  }catch(e){return false;}
}
function speak(text,forceQueen){
  if(!ttsOn()&&!forceQueen) return;
  const queen=forceQueen||queenVoiceOn();
  if(queen){
    // 預生成整句音檔優先：試聽／選圖／開打整句播放，不逐字跑 TTS
    if(/以冰雪之名/.test(text)&&playQueenClip('test')) return;
    if(/輪到你選圖/.test(text)&&playQueenClip('pick')) return;
    if(/對決開始/.test(text)&&playQueenClip('start')) return;
    const m=text.match(/下一張圖[:：]\s*(.+)/);
    if(m&&playQueenClip('nextmap',()=>speakQueenMapName(m[1]))) return;
  }
  const r=bridgeCall(['speak'],text,queen?'queen':'normal');
  if(r!==undefined) return;
  try{
    if(window.speechSynthesis){
      const u=new SpeechSynthesisUtterance(text);
      if(queen){u.pitch=0.68;u.rate=0.88;const vs=speechSynthesis.getVoices().filter(v=>/zh|cmn/i.test(v.lang));u.voice=vs.find(v=>/female|woman|mei|yating|hsiao|zira/i.test(v.name))||vs[0]||null;}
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
      new Notification(title,{body,tag:'matchroom-race',renotify:true});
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
let prevKey=null, prevMap=null, prevPhase=null, lastPending='', sessionStarted=false, watchKey=null, lastWatchArmAt=0, stoppedWatchKey=null, lastAnnouncedMapKey=null;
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
  const racing=['initial_maps','score_map_active','three_map_active','asia_map_active'].includes(phase);
  // Map announcement: speak as soon as the map is confirmed (pick done /
  // race start), deduped per round+map, so players in-game hear the next
  // map without switching out. Uses the existing TTS toggle.
  const mapKey=map?MR.round+'|'+map:null;
  if(prevMap!==null && map && map!==prevMap && mapKey!==lastAnnouncedMapKey){
    lastAnnouncedMapKey=mapKey;
    const title=(window.t?t('下一張圖'):'下一張圖')+': '+MR.mapLabel(map);
    const body=scoreLine()+' · '+(window.t?t('總比分'):'總比分')+' / '+(MR.me.name||'')+' '+myScore();
    systemNotify(title,body);
    speak(title);
  }
  const phaseChanged=prevPhase!==phase;
  prevKey=pickKey; prevMap=map; prevPhase=phase;
  if(MR.room&&!MR.me.spectator&&Voice.listen) Voice.listen();
  if(AB()&&MR.room&&!sessionStarted){sessionStarted=true;bridgeCall(['startMatchSession']);ensureDetectReady();}
  if(!MR.room){sessionStarted=false;watchKey=null;stoppedWatchKey=null;}
  if(!racing&&watchKey!==null){watchKey=null;stoppedWatchKey=null;bridgeCall(['stopScoreWatch']);}
  if(racing&&MR.raceTimes[MR.me.id]!==undefined&&watchKey!==null){
    watchKey=null;bridgeCall(['stopScoreWatch']);}
  const db=$('autoDetectBtn');
  if(db) db.style.display=(autoDetectOn()&&racing&&!MR.me.spectator)?'':'none';
  const wk=phase+'|'+(map||'')+'|'+MR.round;
  // Re-arm every 30s while racing: native ignores a duplicate start for
  // the same watchKey while its loop is alive, but if the loop died
  // (error break / timeout / FGS start blocked) this restarts it instead
  // of silently never detecting again this round. stoppedWatchKey is the
  // 5-minutes-not-in-game pause: do not restart that same round.
  if(autoDetectOn()&&racing&&!MR.me.spectator&&AB()&&wk!==stoppedWatchKey&&MR.raceTimes[MR.me.id]===undefined&&
     (wk!==watchKey||Date.now()-lastWatchArmAt>=30000)){
    watchKey=wk; lastWatchArmAt=Date.now();
    ensureDetectReady();
    const r=bridgeCall(['startScoreWatch'],JSON.stringify(detectConfig(wk)));
    if(r===undefined||(r&&r.error)) watchKey=null; // retry on next state poll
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

/* ---------- voice: WebRTC mesh + Supabase signaling ----------
   1.4.1 修復「開麥別人聽不到」：進房間後所有人自動聆聽 signaling
   （Voice.listen()，冪等、不需麥克風權限），以 recvonly 接 offer 播放；
   之後開麥才取得 stream，逐 peer 加 clone track 並重新協商
   （perfect negotiation 處理 glare）。整合者請在 onState 呼叫
   Voice.listen()；離房可呼叫 Voice.stop()。 */
const Voice={
  scope:'all', micOn:false, stream:null, peers:{}, peerMeta:{}, pendingIce:{},
  pollTimer:null, lastId:0, started:false, listening:false, roomCode:null,
  lastHelloAt:0, lastDiscoverAt:0, retryAfter:{}, polling:false, pollErrors:0,
  lastError:'', lastErrorAt:0, playBlocked:false, playRetryArmed:false,
  lastStatusText:'',
  audioCtx:null, micAnalyser:null, micLevel:0, remoteLevels:{},
  levelRaf:0, lastLevelAt:0,
  ICE_SERVERS:[
    {urls:['stun:stun.l.google.com:19302','stun:stun1.l.google.com:19302',
           'stun:stun.cloudflare.com:3478']},
    // 免費 TURN fallback（OpenRelay 公開帳密）：對稱 NAT / 嚴格防火牆時靠它中繼
    {urls:['turn:openrelay.metered.ca:80',
           'turn:openrelay.metered.ca:80?transport=tcp',
           'turn:openrelay.metered.ca:443',
           'turn:openrelay.metered.ca:443?transport=tcp',
           'turns:openrelay.metered.ca:443?transport=tcp'],
     username:'openrelayproject', credential:'openrelayproject'}
  ],
  async ensureStream(){
    const live=this.stream&&this.stream.getAudioTracks().some(tr=>tr.readyState==='live');
    if(live) return this.stream;
    if(!navigator.mediaDevices||!navigator.mediaDevices.getUserMedia)
      throw new Error('此環境不支援麥克風（需 HTTPS 或 Android App）');
    try{
      this.stream=await navigator.mediaDevices.getUserMedia(
        {audio:{echoCancellation:true,noiseSuppression:true},video:false});
    }catch(e){
      if(e&&e.name==='NotAllowedError') throw new Error('麥克風權限被拒絕');
      if(e&&e.name==='NotFoundError') throw new Error('找不到麥克風裝置');
      throw e;
    }
    // 原始 track 只跟 micOn 連動；逐 peer 的 clone 再依全麥/隊伍麥開關
    this.stream.getAudioTracks().forEach(tr=>tr.enabled=this.micOn);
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
  noteError(msg){
    this.lastError=msg; this.lastErrorAt=Date.now(); this.updateStatus();
  },
  updateStatus(){
    const st=$('micStatus'); if(!st) return;
    let connected=0,connecting=0;
    for(const id in this.peers){
      const cs=this.peers[id].connectionState;
      if(cs==='connected') connected++;
      else if(cs==='new'||cs==='connecting'||cs==='disconnected') connecting++;
    }
    const total=this.roomPlayers().length;
    let conn;
    if(!this.listening) conn='語音尚未啟動';
    else if(total===0) conn='房間尚無其他玩家';
    else if(connected>0) conn='已連線 '+connected+' 人'+(connecting?'，另 '+connecting+' 人連線中…':'');
    else if(connecting>0) conn='語音連線中…';
    else conn='語音待連線';
    let text=(this.micOn?('麥克風已開啟（'+(this.scope==='all'?'全麥':'隊伍麥')+'）'):'麥克風已關閉')
      +'，'+conn+'。';
    if(this.playBlocked) text+='聽不到聲音？請點一下畫面啟用播放。';
    else if(this.lastError&&Date.now()-this.lastErrorAt<20000) text+=this.lastError+'。';
    text+=this.micOn?'再次長按關麥。':'長按按鈕跑條跑滿開麥。';
    if(text!==this.lastStatusText){ this.lastStatusText=text; st.textContent=text; }
  },
  applySenders(){
    // 每 peer 一條 clone track，enabled 互不干擾（隊伍麥才不會被覆寫）
    for(const id in this.peers){
      const meta=this.peerMeta[id];
      if(meta&&meta.clone&&meta.clone.readyState==='live')
        meta.clone.enabled=this.audibleTo(id);
      else if(this.stream)
        this.attachToPeer(id).catch(()=>{});
    }
    if(this.stream) this.stream.getAudioTracks().forEach(tr=>tr.enabled=this.micOn);
    this.updateStatus();
  },
  async attachToPeer(id){
    const pc=this.peers[id], meta=this.peerMeta[id];
    if(!pc||!meta||!this.stream) return;
    if(meta.clone&&meta.clone.readyState==='live'){
      meta.clone.enabled=this.audibleTo(id); return;
    }
    const src=this.stream.getAudioTracks()[0];
    if(!src) return;
    const clone=src.clone();
    clone.enabled=this.audibleTo(id);
    meta.clone=clone;
    await meta.transceiver.sender.replaceTrack(clone);
    // recvonly -> sendrecv 觸發 onnegotiationneeded 重新協商；
    // 若協商進行中，瀏覽器會在回到 stable 後補發
    if(meta.transceiver.direction!=='sendrecv')
      meta.transceiver.direction='sendrecv';
  },
  async attachStreamToPeers(){
    await Promise.all(Object.keys(this.peers).map(id=>this.attachToPeer(id).catch(()=>{})));
  },
  async signal(to,kind,payload){
    const MR=window.MR;
    await MR.rpc('send_voice_signal',{p_code:MR.room.code,p_token:MR.me.token,p_to:to,p_kind:kind,p_payload:payload||{}});
  },
  async sendHello(force){
    const now=Date.now();
    if(!force&&now-this.lastHelloAt<25000) return;
    this.lastHelloAt=now;
    await this.signal('*','hello',{ts:now,mic:this.micOn});
  },
  armPlayRetry(){
    if(this.playRetryArmed) return;
    this.playRetryArmed=true;
    const retry=()=>{
      this.playRetryArmed=false;
      document.removeEventListener('pointerdown',retry);
      let ok=true;
      document.querySelectorAll('audio[data-voice]').forEach(el=>{
        el.muted=false; el.volume=1;
        const p=el.play&&el.play();
        if(p&&p.catch) p.catch(()=>{ ok=false; this.playBlocked=true; this.armPlayRetry(); this.updateStatus(); });
      });
      if(ok){ this.playBlocked=false; this.updateStatus(); }
    };
    document.addEventListener('pointerdown',retry);
  },
  playAudio(el){
    el.muted=false; el.volume=1;
    const p=el.play&&el.play();
    if(p&&p.catch) p.then(()=>{ if(this.playBlocked){this.playBlocked=false;this.updateStatus();} })
      .catch(()=>{ this.playBlocked=true; this.armPlayRetry(); this.updateStatus(); });
  },
  newPeer(id){
    const MR=window.MR;
    const pc=new RTCPeerConnection({iceServers:this.ICE_SERVERS,iceCandidatePoolSize:4});
    const meta={
      // deterministic initiator：id 較小者先 offer；glare 時較大者（polite）讓步 rollback
      polite:MR.me.id>id, makingOffer:false, ignoreOffer:false,
      iceBuffer:this.pendingIce[id]||[], clone:null, transceiver:null,
      createdAt:Date.now(), connectedOnce:false, iceRestartPending:false,
      disconnectTimer:null, restartTimer:null
    };
    delete this.pendingIce[id];
    this.peers[id]=pc; this.peerMeta[id]=meta;
    const src=this.stream&&this.stream.getAudioTracks()[0];
    if(src){
      meta.clone=src.clone();
      meta.clone.enabled=this.audibleTo(id);
      meta.transceiver=pc.addTransceiver(meta.clone,{direction:'sendrecv',streams:[this.stream]});
    }else{
      // 還沒開麥：recvonly 先接聽，開麥後 attachToPeer 換 sendrecv 重新協商
      meta.transceiver=pc.addTransceiver('audio',{direction:'recvonly'});
    }
    pc.onnegotiationneeded=async()=>{
      if(this.peers[id]!==pc) return;
      // answerer 建 peer 時排隊的事件可能在答完 offer 後才觸發；
      // 已協商且想送的聲音送得出去就不必再 offer（ICE restart 除外）
      const dir=meta.transceiver.direction, cur=meta.transceiver.currentDirection;
      const wantsSend=(dir==='sendrecv'||dir==='sendonly');
      const canSend=(cur==='sendrecv'||cur==='sendonly');
      if(cur&&!meta.iceRestartPending&&!(wantsSend&&!canSend)) return;
      try{
        meta.makingOffer=true;
        const offer=await pc.createOffer();
        if(this.peers[id]!==pc||pc.signalingState!=='stable') return;
        await pc.setLocalDescription(offer);
        await this.signal(id,'offer',{sdp:offer.sdp,type:offer.type,scope:this.scope,ts:Date.now()});
        meta.iceRestartPending=false;
      }catch(e){
        if(this.peers[id]===pc) this.noteError('語音協商失敗：'+(e&&e.message||e));
      }finally{ meta.makingOffer=false; }
    };
    pc.onicecandidate=e=>{
      if(e.candidate){
        const c=e.candidate.toJSON(); c.ts=Date.now();
        this.signal(id,'ice',c).catch(()=>{});
      }
    };
    pc.ontrack=e=>{
      let el=document.querySelector('audio[data-voice="'+id+'"]');
      if(!el){
        el=document.createElement('audio');
        el.autoplay=true; el.playsInline=true; el.dataset.voice=id;
        const box=$('voiceAudios'); if(box) box.appendChild(el);
      }
      const stream=e.streams&&e.streams[0];
      if(stream){ if(el.srcObject!==stream) el.srcObject=stream; }
      else if(e.track){
        if(!el.srcObject) el.srcObject=new MediaStream([e.track]);
        else if(!el.srcObject.getTracks().includes(e.track)) el.srcObject.addTrack(e.track);
      }
      if(e.track) e.track.onunmute=()=>this.playAudio(el);
      this.playAudio(el);
    };
    pc.onconnectionstatechange=()=>{
      if(this.peers[id]!==pc) return;
      const cs=pc.connectionState;
      if(cs==='connected'){
        meta.connectedOnce=true;
        clearTimeout(meta.disconnectTimer); meta.disconnectTimer=null;
        clearTimeout(meta.restartTimer); meta.restartTimer=null;
      }else if(cs==='disconnected'){
        // 短暫斷線先給寬限，逾時 ICE restart，再不行才拆掉重建
        if(!meta.disconnectTimer){
          meta.disconnectTimer=setTimeout(()=>{
            meta.disconnectTimer=null;
            if(this.peers[id]!==pc||pc.connectionState!=='disconnected') return;
            meta.iceRestartPending=true;
            try{ pc.restartIce(); }catch(e){ meta.iceRestartPending=false; }
            meta.restartTimer=setTimeout(()=>{
              meta.restartTimer=null;
              if(this.peers[id]===pc&&pc.connectionState!=='connected'){
                this.closePeer(id,3000); this.maybeReconnect(id);
              }
            },15000);
          },8000);
        }
      }else if(cs==='failed'){
        this.noteError('與一位玩家的語音連線失敗，正在重連');
        this.closePeer(id,3000); this.maybeReconnect(id);
      }else if(cs==='closed'){
        this.closePeer(id,0);
      }
      this.updateStatus();
    };
    this.updateStatus();
    return pc;
  },
  closePeer(id,retryDelayMs){
    const pc=this.peers[id], meta=this.peerMeta[id];
    if(meta){
      clearTimeout(meta.disconnectTimer); clearTimeout(meta.restartTimer);
      if(meta.clone){ try{meta.clone.stop();}catch(e){} }
    }
    if(pc){ try{pc.close();}catch(e){} }
    delete this.peers[id]; delete this.peerMeta[id]; delete this.pendingIce[id];
    const el=document.querySelector('audio[data-voice="'+id+'"]');
    if(el) el.srcObject=null;
    if(retryDelayMs) this.retryAfter[id]=Date.now()+retryDelayMs;
    this.updateStatus();
  },
  maybeReconnect(id){
    if(!this.listening) return;
    const MR=window.MR;
    setTimeout(()=>{
      if(!this.listening||this.peers[id]) return;
      if(!this.roomPlayers().some(p=>p.id===id)) return;
      if(MR&&MR.me.id<id) this.connectTo(id).catch(()=>{});
      else this.sendHello(true).catch(()=>{}); // 催 initiator 那邊重連
    },3500);
  },
  async connectTo(id){
    const MR=window.MR;
    if(!MR||id===MR.me.id||this.peers[id]) return;
    if(Date.now()<(this.retryAfter[id]||0)) return;
    this.newPeer(id); // addTransceiver 觸發 onnegotiationneeded 送 offer
  },
  discover(){
    // 新玩家加入：id 較小者主動連；較大者靠 hello 催對方（listen 定期重送）
    const MR=window.MR; if(!MR||!this.listening) return;
    this.roomPlayers().forEach(p=>{ if(MR.me.id<p.id) this.connectTo(p.id).catch(()=>{}); });
  },
  async flushIce(id){
    const pc=this.peers[id], meta=this.peerMeta[id];
    if(!pc||!meta) return;
    const buf=meta.iceBuffer.splice(0,meta.iceBuffer.length);
    for(const c of buf){
      try{ await pc.addIceCandidate(c); }catch(e){/* 過期 candidate 忽略 */}
    }
  },
  async handle(sig){
    const MR=window.MR, from=sig.from;
    if(!from||from===MR.me.id) return;
    const payload=sig.payload||{};
    // 剛進房 poll 會重播 10 分鐘內的舊訊號；帶 ts 的過期訊號直接丟棄
    if(payload.ts&&Date.now()-payload.ts>120000) return;
    if(sig.kind==='hello'){
      if(MR.me.id<from) this.connectTo(from).catch(()=>{});
      return;
    }
    if(sig.kind==='bye'){ this.closePeer(from,0); return; }
    if(sig.kind==='offer'){
      let pc=this.peers[from];
      if(!pc) pc=this.newPeer(from);
      const meta=this.peerMeta[from];
      const collision=meta.makingOffer||pc.signalingState!=='stable';
      if(collision&&!meta.polite){ meta.ignoreOffer=true; return; }
      try{
        if(collision) await pc.setLocalDescription({type:'rollback'});
        await pc.setRemoteDescription({type:'offer',sdp:payload.sdp});
        meta.ignoreOffer=false;
        await this.flushIce(from);
        const ans=await pc.createAnswer();
        await pc.setLocalDescription(ans);
        await this.signal(from,'answer',{sdp:ans.sdp,type:ans.type,ts:Date.now()});
        this.applySenders();
      }catch(e){
        this.noteError('接聽語音失敗：'+(e&&e.message||e));
      }
    }else if(sig.kind==='answer'){
      const pc=this.peers[from];
      if(!pc||pc.signalingState!=='have-local-offer') return; // 過期 answer
      try{
        await pc.setRemoteDescription({type:'answer',sdp:payload.sdp});
        this.peerMeta[from].ignoreOffer=false;
        await this.flushIce(from);
        this.applySenders();
      }catch(e){
        this.noteError('語音連線確認失敗：'+(e&&e.message||e));
      }
    }else if(sig.kind==='ice'){
      const cand={candidate:payload.candidate,sdpMid:payload.sdpMid,
        sdpMLineIndex:payload.sdpMLineIndex,usernameFragment:payload.usernameFragment};
      const pc=this.peers[from];
      if(!pc){
        // pc 還沒建（offer 未到）：先 buffer，newPeer 時接手
        const buf=this.pendingIce[from]||(this.pendingIce[from]=[]);
        if(buf.length<50) buf.push(cand);
        return;
      }
      const meta=this.peerMeta[from];
      if(meta.ignoreOffer) return; // 被忽略的 glare offer 的 candidate
      if(!pc.remoteDescription){
        if(meta.iceBuffer.length<50) meta.iceBuffer.push(cand);
        return;
      }
      try{ await pc.addIceCandidate(cand); }catch(e){/* 過期 candidate 忽略 */}
    }
  },
  async poll(){
    const MR=window.MR;
    if(!MR||!MR.room||!this.listening||this.polling) return;
    if(MR.room.code!==this.roomCode) return; // 換房由 listen() 重置
    this.polling=true;
    try{
      const rows=await MR.rpc('poll_voice_signals',{p_code:MR.room.code,p_token:MR.me.token,p_since_id:this.lastId});
      this.pollErrors=0;
      for(const r of (rows||[])){ this.lastId=Math.max(this.lastId,r.id); await this.handle(r); }
      // 定期 hello（節流 25 秒）：讓後加入/重連的玩家能被發現
      this.sendHello(false).catch(()=>{});
      const now=Date.now();
      if(now-this.lastDiscoverAt>4000){
        this.lastDiscoverAt=now;
        // 清掉已離開房間的 peer（自己還在玩家名單才清，避免名單暫時未同步誤殺）
        if(MR.players.some(p=>p.id===MR.me.id)){
          const ids=new Set(this.roomPlayers().map(p=>p.id));
          Object.keys(this.peers).forEach(id=>{ if(!ids.has(id)) this.closePeer(id,0); });
        }
        this.discover();
      }
      // watchdog：建立逾 30 秒還沒連上（對方沒在聆聽/舊版）拆掉，稍後重試
      Object.keys(this.peers).forEach(id=>{
        const meta=this.peerMeta[id], pc=this.peers[id];
        if(meta&&!meta.connectedOnce&&now-meta.createdAt>30000&&pc.connectionState!=='connected'){
          this.closePeer(id,5000); this.maybeReconnect(id);
        }
      });
    }catch(e){
      this.pollErrors++;
      if(this.pollErrors===5) this.noteError('語音訊號連線失敗，持續重試中');
    }finally{ this.polling=false; }
  },
  resetForRoom(code){
    Object.keys(this.peers).forEach(id=>this.closePeer(id,0));
    this.pendingIce={}; this.retryAfter={};
    this.lastId=0; this.lastHelloAt=0; this.lastDiscoverAt=0; this.pollErrors=0;
    this.roomCode=code;
  },
  async listen(){
    // 進房間就開始聆聽：poll signaling + recvonly 接 offer，不需要麥克風權限。
    // 冪等：onState 每次呼叫都安全（同房只做節流 hello + 新玩家發現）。
    const MR=window.MR;
    if(!MR||!MR.room||!MR.me||!MR.me.id) return false;
    if(MR.me.spectator){ // RPC 限制：觀眾不能送 signaling，聆聽也無法回 answer
      if(this.listening) this.stop();
      return false;
    }
    const code=MR.room.code;
    if(this.listening&&this.roomCode===code){
      this.discover();
      this.sendHello(false).catch(()=>{});
      return true;
    }
    if(this.roomCode!==code) this.resetForRoom(code);
    this.listening=true; this.started=true;
    if(!this.pollTimer) this.pollTimer=setInterval(()=>this.poll(),1000);
    this.updateStatus();
    await this.sendHello(true).catch(()=>{});
    this.discover();
    this.poll();
    return true;
  },
  stop(){
    if(this.listening&&window.MR&&window.MR.room)
      this.signal('*','bye',{ts:Date.now()}).catch(()=>{});
    this.listening=false; this.started=false; this.micOn=false;
    if(this.pollTimer){ clearInterval(this.pollTimer); this.pollTimer=null; }
    Object.keys(this.peers).forEach(id=>this.closePeer(id,0));
    if(this.stream){ this.stream.getTracks().forEach(tr=>tr.stop()); this.stream=null; }
    this.roomCode=null; this.lastId=0;
    this.updateStatus();
  },
  ensureAnalyser(){
    if(this.micAnalyser||!this.stream) return;
    try{
      const AC=window.AudioContext||window.webkitAudioContext;
      if(!AC) return;
      this.audioCtx=this.audioCtx||new AC();
      const src=this.audioCtx.createMediaStreamSource(this.stream);
      this.micAnalyser=this.audioCtx.createAnalyser();
      this.micAnalyser.fftSize=512;
      src.connect(this.micAnalyser);
    }catch(e){}
  },
  levelLoop(){
    // rAF throttled to ~15fps; drives mic button glow + speaking chips.
    if(this.levelRaf) return;
    const tick=()=>{
      this.levelRaf=requestAnimationFrame(tick);
      const now=Date.now();
      if(now-this.lastLevelAt<66) return;
      this.lastLevelAt=now;
      let level=0;
      if(this.micOn&&this.micAnalyser){
        const buf=new Uint8Array(this.micAnalyser.fftSize);
        this.micAnalyser.getByteTimeDomainData(buf);
        let sum=0;
        for(let i=0;i<buf.length;i++){const v=(buf[i]-128)/128;sum+=v*v;}
        level=Math.min(1,Math.sqrt(sum/buf.length)*4);
      }
      this.micLevel=level;
      const btn=$('micBtn');
      if(btn){
        const glow=Math.round(level*22);
        btn.style.boxShadow=this.micOn
          ?'0 0 '+(6+glow)+'px rgba(34,197,94,'+(0.35+level*0.6)+')':'';
        btn.style.transform=this.micOn?'scale('+(1+level*0.04)+')':'';
      }
      this.pollRemoteLevels();
      this.renderSpeaking();
    };
    tick();
  },
  async pollRemoteLevels(){
    // getStats audioLevel per peer, ~4x/sec via the level loop throttle.
    if(this._statsBusy) return;
    this._statsBusy=true;
    try{
      for(const id of Object.keys(this.peers)){
        try{
          const stats=await this.peers[id].getStats();
          let lvl=0;
          stats.forEach(r=>{
            if(r.type==='inbound-rtp'&&r.kind==='audio'&&typeof r.audioLevel==='number')
              lvl=Math.max(lvl,r.audioLevel);
          });
          this.remoteLevels[id]=Math.min(1,lvl*3);
        }catch(e){}
      }
    }finally{ this._statsBusy=false; }
  },
  renderSpeaking(){
    const box=$('speakingList'); if(!box) return;
    const MR=window.MR; if(!MR) return;
    const rows=[];
    if(this.micOn) rows.push({name:(MR.me.name||'我')+'（我）',level:this.micLevel});
    for(const id of Object.keys(this.peers)){
      const p=MR.players.find(x=>x.id===id);
      rows.push({name:p?p.name:'玩家',level:this.remoteLevels[id]||0});
    }
    window.__mrSpeaking=rows.filter(r=>r.level>0.08).map(r=>'🎤 '+r.name).join('  ');if(window.MRTemplates)MRTemplates.onState(MR.roomState);
    const key=rows.map(r=>r.name).join('|');
    if(box._key!==key){
      box._key=key;
      box.innerHTML=rows.map(r=>'<span class="speaking-chip"><span class="dot"></span>'+
        r.name.replace(/</g,'&lt;')+'</span>').join('');
    }
    [...box.children].forEach((chip,i)=>{
      const lvl=rows[i]?rows[i].level:0;
      const dot=chip.querySelector('.dot');
      if(dot){
        dot.style.transform='scale('+(1+lvl*1.6)+')';
        dot.style.background=lvl>0.08?'#22c55e':'#9aa3b2';
      }
      chip.style.boxShadow=lvl>0.08
        ?'0 0 '+Math.round(4+lvl*16)+'px rgba(34,197,94,'+(0.3+lvl*0.6)+')':'';
    });
  },
  async start(){
    // 相容舊介面：確保聆聽中 + 取得麥克風 stream 並接到既有 peer 重新協商
    const MR=window.MR;
    if(!MR||!MR.room) throw new Error('請先加入房間');
    if(MR.me.spectator) throw new Error('觀眾不能使用麥克風');
    await this.listen();
    await this.ensureStream();
    await this.attachStreamToPeers();
    this.discover();
    if(this.roomPlayers().some(p=>!this.peers[p.id]))
      await this.sendHello(true).catch(()=>{});
  },
  async setMic(on){
    if(on){
      try{ await this.start(); }
      catch(e){ this.noteError('麥克風無法開啟：'+(e&&e.message||e)); throw e; }
    }
    this.micOn=on;
    this.applySenders();
    if(on){ this.ensureAnalyser(); this.levelLoop(); }
    else { this.micLevel=0; const b=$('micBtn'); if(b){b.style.boxShadow='';b.style.transform='';} this.renderSpeaking(); }
    const lb=$('micLabel'); if(lb) lb.textContent=on?'麥克風開啟中（長按關閉）':'長按開麥';
    $('micBtn')&&$('micBtn').classList.toggle('on',on);
    this.updateStatus();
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
let lastEnsureAt=0, detectReadyState=null;
function renderDetectStatus(){
  const m=detectMethod(), st=detectReadyState;
  const adbEl=$('adbStatus'), szEl=$('shizukuStatus');
  if(!st){
    if(adbEl&&m==='adb'&&autoDetectOn()) adbEl.textContent='自動偵測已開啟，正在檢查連線…';
    if(szEl&&m==='shizuku'&&autoDetectOn()) szEl.textContent='自動偵測已開啟，正在檢查 Shizuku…';
    return;
  }
  // Detection itself uses whichever route is ready (auto): the selected
  // method only chooses which setup box is shown. Beta is a separate app,
  // so its Shizuku grant / ADB pairing / settings do not carry over from
  // production; saying which route is actually ready avoids silent waits.
  const readyText=st.ok?('自動偵測就緒（'+(st.method==='shizuku'?'Shizuku':'ADB')+' 路線）。'):null;
  if(adbEl) adbEl.textContent=readyText||('自動偵測未就緒：'+(st.error||'連不上')+'');
  if(szEl) szEl.textContent=readyText||('自動偵測未就緒：'+(st.error||'Shizuku 未就緒')+'');
}
/* Reconnect after app restart: pairing/permission survive, the live
   connection does not. Called on settings init, entering a room and at
   race start whenever auto-detect is on (deduped to once per 30s). */
function ensureDetectReady(force){
  if(!AB()||!autoDetectOn()) return;
  const now=Date.now();
  if(!force&&now-lastEnsureAt<30000) return;
  lastEnsureAt=now;
  renderDetectStatus();
  bridgeCall(['ensureDetectReady'],'auto');
}
function renderDetectDiag(){
  const el=$('detectDiag'); if(!el||!AB()) return;
  const r=bridgeCall(['getDetectDiag']);
  if(typeof r!=='string'||r.length<3){ el.textContent=''; return; }
  try{
    const d=JSON.parse(r);
    if(!d.updatedAt){ el.textContent=''; return; }
    const when=new Date(d.updatedAt).toLocaleTimeString();
    const best=d.bestMs>0?Math.round(d.bestMs/1000)+'秒':(d.bestMs===0?'無紀錄':'未讀到');
    el.textContent='上次偵測（'+when+'）：階段 '+d.phase+'，最佳成績 '+best+
      '，截圖 '+d.captures+' 次、辨識 '+d.ocrCalls+' 次，最後畫面 '+d.lastScreen+
      (d.fallback?'，已切換保守模式':'')+(d.error?'，錯誤：'+d.error:'');
  }catch(e){ el.textContent=''; }
}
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
function detectConfig(wk){
  const MR=window.MR;
  const gameNick=pref('mr_game_nickname','')||MR.me.name||'';
  const urlEl=$('supabaseUrl'),keyEl=$('supabaseKey');
  return {captureSource:'auto',preferredMethod:detectMethod(),watchKey:wk||'',selfNickname:gameNick,selfNicknames:[gameNick],
    autoSubmit:autoSubmitOn(),
    supabaseUrl:(urlEl&&urlEl.value.trim())||localStorage.getItem('mr_url')||'https://kmblmmwcdqckolgxksyv.supabase.co',
    supabaseKey:(keyEl&&keyEl.value.trim())||localStorage.getItem('mr_key')||'sb_publishable_YNewY1g0fki6-5Ha-N70aQ_1xLG9jg1',
    roomCode:MR.room?MR.room.code:'',playerToken:MR.me.token||'',
    players:[{id:MR.me.id,name:MR.me.name,team:(MR.players.find(p=>p.id===MR.me.id)||{}).team||null,
      gameNickname:gameNick,isSelf:true}],
    intervalMs:5000,slowIntervalMs:8000,fastIntervalMs:1200,timeoutMs:480000,ttsEnabled:ttsOn(),notifyOnResult:true};
}
function handleScoreResult(res){
  const MR=window.MR;
  if(res&&res.autoSubmitted){
    bridgeCall(['clearPendingScoreResult']); lastPending='';
    if(MR){MR.toast('成績已自動偵測並送出');MR.refreshRoom&&MR.refreshRoom();}
    return;
  }
  const rows=(res&&(res.rows||res.records||res.results))||[];
  const records=rows.map(r=>({name:r.nicknameRaw||r.name||'',isSelf:!!r.isSelf,
    timeText:r.fillText&&r.fillText!=='-1'?r.fillText:(r.timeText||''),
    timeMs:r.timeMs,dnf:!!r.dnf||r.timeMs===-1,matchedPlayerId:r.matchedPlayerId}));
  const matched=matchPlayers(records);
  records.forEach((r,i)=>{ if(r.matchedPlayerId) matched[i].playerId=r.matchedPlayerId; });
  // Only own score is detected/filled; other players handle their own.
  const mine=matched.filter((r,i)=>records[i].isSelf||r.playerId===MR.me.id);
  showDetectModal(mine.length?mine.slice(0,1):[]);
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
  else if(type==='adbConnectResult'){ const el=$('adbStatus'); if(el)el.textContent=data.ok?'ADB 連線成功，可以使用自動偵測。':'連線失敗：'+(data.error||'請確認無線偵錯已開啟'); if(data.ok){detectReadyState={ok:true,method:'adb'};watchKey=null;stoppedWatchKey=null;lastWatchArmAt=0;renderDetectStatus();} }
  else if(type==='shizukuPermissionResult'){ const el=$('shizukuStatus'); if(el)el.textContent=data.granted?'Shizuku 已授權，可以使用自動偵測。':'Shizuku 未授權，請在 Shizuku 裡允許 MatchRoom。'; if(data.granted){watchKey=null;stoppedWatchKey=null;lastWatchArmAt=0;ensureDetectReady(true);} }
  else if(type==='detectStopped'){ stoppedWatchKey=watchKey; watchKey=null; detectReadyState={ok:false,method:detectMethod(),error:data.message||'自動偵測已暫停'}; renderDetectStatus(); }
  else if(type==='scoreWatchTimeout'){ watchKey=null; lastWatchArmAt=0; }
  else if(type==='detectReadyResult'){ detectReadyState=data; renderDetectStatus();
    if(!data.ok&&autoDetectOn()&&MR) MR.toast('自動偵測未就緒：'+(data.error||'連不上')); }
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
  const qt=$('queenVoiceToggle'); if(qt){qt.checked=queenVoiceOn();qt.onchange=()=>{setPref('mr_queen_voice',qt.checked?'on':'off');if(qt.checked)checkQueenVoicePack(false);}; }
  const qtest=$('queenVoiceTest'); if(qtest)qtest.onclick=()=>speak('以冰雪之名，下一場對決，即將開始。',true);
  const qup=$('queenVoiceUpdate'); if(qup)qup.onclick=()=>checkQueenVoicePack(true);
  queenPackStatus();
  checkQueenVoicePack(false); // 打開 App 自動檢查語音包，不用先開女皇語音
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
    if(window.MR) MR.toast(adt.checked?'已開啟自動偵測（比賽中後台自動辨識送出）':'已關閉自動偵測，改手動輸入');
    if(adt.checked){watchKey=null;stoppedWatchKey=null;lastWatchArmAt=0;ensureDetectReady(true);} else renderDetectStatus();};}
  const ast=$('autoSubmitToggle');
  if(ast){ast.checked=autoSubmitOn();ast.onchange=()=>{setPref('mr_autosubmit',ast.checked?'on':'off');
    if(window.MR) MR.toast(ast.checked?'偵測到成績會自動送出':'偵測到成績會先通知你確認');};}
  const gn=$('gameNickname');
  if(gn){gn.value=pref('mr_game_nickname','');const saveGn=()=>setPref('mr_game_nickname',gn.value.trim());gn.oninput=saveGn;gn.onchange=saveGn;}
  const methodSel=$('detectMethod');
  if(methodSel){methodSel.value=detectMethod();
    methodSel.onchange=()=>{setPref('mr_detect_method',methodSel.value);refreshMethodBox();detectReadyState=null;ensureDetectReady(true);};}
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
    const r=bridgeCall(['connectAdb'],addr);
    if(r===undefined) setStatus('此版本未支援 ADB 連線，請用 Android 版 App。');
  };
  if($('adbConnAddr')){ $('adbConnAddr').value=pref('mr_adb_addr','');
    $('adbConnAddr').oninput=e=>setPref('mr_adb_addr',e.target.value.trim()); }
  if($('adbPairAddr')){ $('adbPairAddr').value=pref('mr_adb_pair_addr','');
    $('adbPairAddr').oninput=e=>setPref('mr_adb_pair_addr',e.target.value.trim()); }
  if($('shizukuBtn')) $('shizukuBtn').onclick=async()=>{
    const st=$('shizukuStatus');
    let r=bridgeCall(['requestShizukuPermission']);
    if(r===undefined){ if(st)st.textContent='此版本未內建 Shizuku 支援，請改用無線偵錯（ADB）。'; return; }
    if(r&&r.then) r=await r.catch(e=>({error:e.message}));
    if(st) st.textContent=r&&r.error?('Shizuku 授權失敗：'+r.error):'已向 Shizuku 請求授權，請在彈出視窗選「允許」。';
  };
  if($('undoRoundBtn')) $('undoRoundBtn').onclick=undoRound;
  // App (re)start: show real connection state and reconnect if needed,
  // instead of a blank status while the toggle still shows on.
  renderDetectStatus();
  renderDetectDiag();
  ensureDetectReady(true);
  if($('autoDetectBtn')) $('autoDetectBtn').onclick=runDetect;
  if($('detectCancel')) $('detectCancel').onclick=()=>{$('detectModal').style.display='none';};
  if($('detectApply')) $('detectApply').onclick=applyDetect;
}
/* ---------- update check (Android app; web auto-updates) ---------- */
const APP_VERSION='1.7.1-test';
function verCmp(a,b){const pa=String(a).split('.').map(Number),pb=String(b).split('.').map(Number);
  for(let i=0;i<3;i++){if((pa[i]||0)!==(pb[i]||0))return (pa[i]||0)-(pb[i]||0);}return 0;}
async function checkUpdate(){
  if(!AB()) return; // web version updates itself via service worker
  // Cold start only (called once from DOMContentLoaded): every app
  // restart with a newer version pops the prompt. No throttle, no
  // dismissed memory, and foreground switches do not re-trigger it.
  try{
    const r=await fetch('https://raw.githubusercontent.com/ck11300189-crypto/MatchRoom-PWA/main/version.json?t='+Date.now());
    if(!r.ok) return;
    const info=await r.json();
    if(!info.version||verCmp(info.version,APP_VERSION)<=0) return;
    systemNotify('MatchRoom 有新版 '+info.version, info.changelog||'點開下載新版');
    const go=window.MRDialog
      ? await window.MRDialog({badge:'v'+info.version,title:'MatchRoom 有新版',
          body:'目前版本 v'+APP_VERSION+'\n\n更新內容：'+(info.changelog||'')})
      : window.confirm('MatchRoom 有新版 '+info.version+'，前往下載？');
    if(go&&info.downloadUrl){
      if(window.AndroidAuth&&AndroidAuth.openUrl) AndroidAuth.openUrl(info.downloadUrl);
      else window.open(info.downloadUrl,'_blank');
    }
  }catch(e){}
}
document.addEventListener('DOMContentLoaded',()=>{initSettings();initMic();setTimeout(checkUpdate,3000);});
document.addEventListener('visibilitychange',()=>{
  if(document.visibilityState!=='visible')return;
  checkQueenVoicePack(false); // 切回前景自動檢查語音包（5 秒節流）
  if(!AB())return;
  // No update check here: prompt only on cold start (app restart),
  // not on foreground/background switches.
  const pending=bridgeCall(['getPendingScoreResult']);
  if(pending&&typeof pending==='string'&&pending.length>2&&pending!==lastPending){
    lastPending=pending; try{handleScoreResult(JSON.parse(pending));}catch(e){}
  }
});
window.MRFeatures={onState,undoRound,runDetect,Voice,systemNotify,speak,pickFloat};
})();
