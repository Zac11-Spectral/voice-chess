/* Injected by the iPhone app before the page loads. It replaces the browser's speech
   recognition and speech synthesis with Apple's native ones, through window.webkit.messageHandlers.native.
   The page itself doesn't change: it sees normal SpeechRecognition / speechSynthesis objects. */
(function () {
  'use strict';
  var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.native;
  if (!h) return;
  var post = function (m) { h.postMessage(m); };
  var seq = 0, recs = {}, utts = {}, perms = {};

  // Words that help Apple's recognizer hear chess instead of English
  var HINTS = ['knight', 'bishop', 'rook', 'queen', 'king', 'pawn', 'takes', 'castle', 'kingside', 'queenside',
    'undo', 'repeat', 'hint', 'board', 'show board', 'hide board', 'new game', 'resign', 'echo', 'delta', 'bravo', 'charlie'];
  'abcdefgh'.split('').forEach(function (f) { for (var r = 1; r <= 8; r++) HINTS.push(f + r); });

  function mkResult(alts, isFinal) {
    var r = alts.map(function (t) { return { transcript: t, confidence: 1 }; });
    r.isFinal = isFinal;
    return r;
  }

  function NativeRecognition() {
    this.lang = 'en-US'; this.continuous = false; this.interimResults = true; this.maxAlternatives = 6;
    this.onstart = this.onresult = this.onerror = this.onend = null;
    this._id = null;
  }
  // Whisper reads this before listening: it makes chess words and the moves legal right now more likely
  function buildPrompt(lang) {
    var legal = '';
    try { if (window.VC && window.VC.chess) legal = window.VC.chess.moves().slice(0, 45).join(', '); } catch (e) {}
    if (String(lang).slice(0, 2) === 'fr')
      return "Partie d'échecs à l'aveugle. Je dis mon coup : e2 e4, cavalier f3, fou prend c6, dame d1 h5, petit roque, grand roque, annuler, répète." + (legal ? ' Coups possibles : ' + legal + '.' : '');
    return 'Blindfold chess. I say my move: e2 e4, knight f3, bishop takes c6, queen d1 to h5, castle kingside, castle queenside, undo, repeat.' + (legal ? ' Legal moves: ' + legal + '.' : '');
  }

  NativeRecognition.prototype.start = function () {
    this._id = 'r' + (++seq);
    recs[this._id] = this;
    post({ type: 'listen', id: this._id, lang: this.lang, hints: HINTS, prompt: buildPrompt(this.lang) });
  };
  NativeRecognition.prototype.stop = function () { if (this._id) post({ type: 'stop', id: this._id }); };
  NativeRecognition.prototype.abort = function () {
    if (!this._id) return;
    var id = this._id; this._id = null; delete recs[id];
    post({ type: 'abort', id: id });
    if (this.onend) this.onend();
  };
  window.SpeechRecognition = window.webkitSpeechRecognition = NativeRecognition;

  function Utterance(text) {
    this.text = text || ''; this.lang = ''; this.rate = 1; this.voice = null; this.onend = this.onerror = null;
  }
  var synth = {
    speaking: false, onvoiceschanged: null,
    getVoices: function () { return []; },
    speak: function (u) {
      var id = 'u' + (++seq); utts[id] = u;
      post({ type: 'speak', id: id, text: String(u.text), lang: u.lang || 'en-US', rate: +u.rate || 1 });
    },
    cancel: function () { post({ type: 'cancelSpeech' }); },
    pause: function () {}, resume: function () {}
  };
  window.SpeechSynthesisUtterance = Utterance;
  try { Object.defineProperty(window, 'speechSynthesis', { value: synth, configurable: true }); }
  catch (e) { window.speechSynthesis = synth; }

  // The page asks for the microphone once with getUserMedia: answer with the app's permissions
  try {
    if (!navigator.mediaDevices) Object.defineProperty(navigator, 'mediaDevices', { value: {}, configurable: true });
    navigator.mediaDevices.getUserMedia = function () {
      return new Promise(function (res, rej) {
        var id = 'p' + (++seq); perms[id] = { res: res, rej: rej };
        post({ type: 'perm', id: id });
      });
    };
  } catch (e) {}

  window.__native = {
    isApp: true,
    recv: function (m) {
      if (m.kind === 'rec') {
        var r = recs[m.id];
        if (!r) return;
        if (m.ev === 'start') { if (r.onstart) r.onstart(); }
        else if (m.ev === 'partial') { if (r.onresult) r.onresult({ resultIndex: 0, results: [mkResult(m.alts, false)] }); }
        else if (m.ev === 'final') { if (r.onresult) r.onresult({ resultIndex: 0, results: [mkResult(m.alts, true)] }); }
        else if (m.ev === 'error') { if (r.onerror) r.onerror({ error: m.error }); }
        else if (m.ev === 'end') { delete recs[m.id]; r._id = null; if (r.onend) r.onend(); }
      } else if (m.kind === 'tts') {
        var u = utts[m.id]; delete utts[m.id];
        if (u && u.onend) u.onend();
      } else if (m.kind === 'perm') {
        var p = perms[m.id]; delete perms[m.id];
        if (!p) return;
        if (m.ok) p.res({ getTracks: function () { return []; } });
        else p.rej(new Error('NotAllowedError'));
      }
    }
  };
})();
