// JavaScript, который выполняется внутри окна Яндекс Музыки через Chrome DevTools Protocol.
// Находит объект плеера (через дерево React) и даёт простое API: state / playTrack / seek / resume / pause.
// Скрипт идемпотентный: его можно выполнять перед каждой командой, повторно он ничего не делает.

enum InjectJS {
    static let source = #"""
(function(){
if (window.__ymSync && window.__ymSync.v >= 4) return;
var isPlayer = function(o){
  try {
    return !!(o && typeof o === 'object' && typeof o.playContext === 'function' && o.playbackController &&
      o.state && o.state.queueState && o.state.playerState && o.state.playerState.progress);
  } catch (e) { return false; }
};
var scan = function(v){
  if (!v || typeof v !== 'object') return null;
  if (isPlayer(v)) return v;
  if (typeof Node !== 'undefined' && v instanceof Node) return null;
  var keys; try { keys = Object.keys(v); } catch (e) { return null; }
  if (keys.length > 300) return null;
  for (var i = 0; i < keys.length; i++) {
    var c; try { c = v[keys[i]]; } catch (e) { continue; }
    if (isPlayer(c)) return c;
  }
  return null;
};
var roots = function(){
  // Next.js монтирует React прямо на document; на всякий случай ищем и другие корни.
  var out = [], nodes = [document].concat(Array.prototype.slice.call(document.querySelectorAll('*')));
  for (var i = 0; i < nodes.length; i++) {
    var ks = Object.keys(nodes[i]);
    for (var j = 0; j < ks.length; j++) {
      if (ks[j].indexOf('__reactContainer$') === 0) {
        var r = nodes[i][ks[j]];
        if (r && r.stateNode && r.stateNode.current) r = r.stateNode.current;
        if (r) out.push(r);
      }
    }
  }
  return out;
};
var find = function(){
  var stack = roots(), n = 0;
  while (stack.length && n++ < 500000) {
    var f = stack.pop(), p = null, mp = f.memoizedProps;
    if (mp && typeof mp === 'object') p = scan(mp) || scan(mp.value);
    if (!p) {
      var h = f.memoizedState, g = 0;
      while (!p && h && typeof h === 'object' && g++ < 100) { p = scan(h.memoizedState); h = h.next; }
    }
    if (p) return p;
    if (f.sibling) stack.push(f.sibling);
    if (f.child) stack.push(f.child);
  }
  return null;
};
var PAUSED = { paused: 1, stopped: 1, ended: 1, idle: 1 };
var api = {
  v: 4,
  p: null,
  player: function(){
    if (!isPlayer(this.p)) {
      this.p = find();
      // Позиция в плеере обновляется раз в ~250 мс, поэтому запоминаем момент
      // последнего обновления и досчитываем текущую позицию сами.
      var self = this;
      if (this.p) try {
        this.p.state.playerState.progress.onChange(function(v){
          self.progPos = v && v.position; self.progAt = performance.now();
        });
      } catch (e) {}
    }
    return this.p;
  },
  must: function(){
    var p = this.player();
    if (!p) throw new Error('Mirror Music: плеер не найден');
    return p;
  },
  state: function(){
    var p = this.player();
    if (!p) return JSON.stringify({ ok: false });
    var s = p.state, ce = s.queueState.currentEntity.value, ent = ce && ce.entity;
    var meta = ent && ent.data && ent.data.meta;
    var pr = s.playerState.progress.value || {}, st = s.playerState.status.value;
    var pos = +pr.position || 0;
    if (st === 'playing' && this.progAt && this.progPos === pr.position) {
      var speed = (s.playerState.speed && +s.playerState.speed.value) || 1;
      pos += Math.min(1, (performance.now() - this.progAt) / 1000) * speed;
    }
    return JSON.stringify({
      ok: true,
      trackId: meta && meta.id != null ? String(meta.id) : null,
      title: meta && meta.title ? String(meta.title) : null,
      artist: meta && meta.artists ? meta.artists.map(function(a){ return a.name; }).join(', ') : null,
      position: pos,
      duration: +pr.duration || (meta && meta.durationMs ? meta.durationMs / 1000 : 0),
      playing: !!st && !PAUSED[st],
      status: st || null,
      volume: s.playerState.exponentVolume ? +s.playerState.exponentVolume.value : null,
      speed: s.playerState.speed ? +s.playerState.speed.value : null,
      eq: this.eqActive()
    });
  },
  playTrack: function(id, play){
    var p = this.must();
    id = String(id);
    var cc = p.state.currentContext && p.state.currentContext.value;
    var from = (cc && cc.data && cc.data.from) || 'desktop_mac';
    return Promise.resolve(p.playContext({
      contextData: { type: 'various', meta: { id: id }, from: from },
      queueParams: { index: 0, entityId: id },
      loadContextMeta: true,
      entitiesData: [{ type: 'unloaded', meta: { id: id } }]
    })).then(function(){
      if (!play) p.pause();
      return true;
    });
  },
  seek: function(sec){ this.must().setProgress(Math.max(0, sec)); return true; },
  resume: function(){ this.must().resume(); return true; },
  pause: function(){ this.must().pause(); return true; },
  setSpeed: function(v){ return Promise.resolve(this.must().setSpeed(Math.min(1.05, Math.max(0.95, v)))).then(function(){ return true; }); },
  setVolume: function(v){ this.must().setExponentVolume(Math.min(1, Math.max(0, v))); return true; },

  // Эквалайзер. У плеера свой эквалайзер на Web Audio (10 полос), его и используем:
  // web-аудио-плагин (wa) и хранилище собственных настроек эквалайзера Яндекса (eqStore).
  EQ_FREQS: [60, 170, 310, 600, 1000, 3000, 6000, 12000, 14000, 16000],
  eqFind: function(){
    if (this.wa && this.wa.equalizer) return;
    var self = this, seen = new WeakSet();
    var look = function(v, d){
      if (!v || typeof v !== 'object' || d > 3 || seen.has(v)) return;
      seen.add(v);
      if (typeof Node !== 'undefined' && v instanceof Node) return;
      try {
        if (!self.wa && typeof v.initializeEqualizer === 'function' && v.equalizer) self.wa = v;
        if (!self.eqStore && typeof v.loadPresets === 'function' && 'currentPreset' in v) self.eqStore = v;
      } catch (e) {}
      if (self.wa && self.eqStore) return;
      var ks; try { ks = Object.keys(v); } catch (e) { return; }
      if (ks.length > 300) return;
      for (var i = 0; i < ks.length; i++) { var c; try { c = v[ks[i]]; } catch (e) { continue; } look(c, d + 1); }
    };
    var stack = roots(), n = 0;
    while (stack.length && n++ < 500000 && !(self.wa && self.eqStore)) {
      var f = stack.pop();
      look(f.memoizedProps, 0);
      var h = f.memoizedState, g = 0;
      while (h && typeof h === 'object' && g++ < 100) { look(h.memoizedState, 0); h = h.next; }
      if (f.sibling) stack.push(f.sibling);
      if (f.child) stack.push(f.child);
    }
  },
  eqActive: function(){
    try {
      var e = this.wa && this.wa.equalizer && this.wa.equalizer.value;
      return e && this.eqPreset && e.preset === this.eqPreset && e.state === 'ENABLED' ? this.eqId : null;
    } catch (x) { return null; }
  },
  // gains — 10 значений в дБ или null (вернуть собственную настройку Яндекс Музыки).
  setEQ: function(id, gains){
    this.eqFind();
    var e = this.wa && this.wa.equalizer && this.wa.equalizer.value;
    if (!e) return false; // плеер ещё не создал звуковой тракт (до первого запуска трека)
    if (gains) {
      var mx = 0;
      for (var i = 0; i < gains.length; i++) mx = Math.max(mx, gains[i]);
      var f = this.EQ_FREQS;
      // Предусилитель опускаем на величину самого большого подъёма, чтобы не было перегруза.
      this.eqPreset = { id: 'MIRROR_' + id, preamp: Math.pow(10, -mx / 20),
        frequencies: f.map(function(k, i){ return { key: k, value: gains[i] || 0 }; }) };
      this.eqId = id;
      e.applyPreset(this.eqPreset);
      e.enable();
    } else {
      this.eqPreset = null; this.eqId = null;
      var s = this.eqStore;
      if (s && s.isEnabled && s.currentPreset) {
        e.applyPreset(JSON.parse(JSON.stringify(s.currentPreset)));
        e.enable();
      } else {
        e.disable();
      }
    }
    return true;
  }
};
window.__ymSync = api;
})();
"""#
}
