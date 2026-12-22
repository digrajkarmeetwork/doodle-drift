import { useCallback, useEffect, useRef, useState } from 'react'
import { api, seats } from './api.js'
import { RACE_PACKS, deal } from './prompts.js'
import Sketchpad, { paintAll } from './Sketchpad.jsx'
import { Countdown, JoinForm, shareLink, useCountdown } from './shared.jsx'

const NO_STROKES = 2147483647 // the artist already has their own drawing
const TIMERS = [45, 60, 80, 120]

export default function Race({ code, go }) {
  const [seat, setSeat] = useState(() => seats.get(code))
  const [state, setState] = useState(null)
  const [mask, setMask] = useState(null)
  const [strokes, setStrokes] = useState([])
  const [err, setErr] = useState('')
  const [missing, setMissing] = useState(false)
  const offset = useRef(0)
  const sync = useRef({ version: null, rev: 0, turn: null, strokes: [], drawing: false })
  const poke = useRef(() => {})

  useEffect(() => {
    if (!seat) return
    let stop = false
    let busy = false
    let again = false
    let t
    sync.current = { version: null, rev: 0, turn: null, strokes: [], drawing: false }

    const tick = async () => {
      if (busy) { again = true; return }
      busy = true
      clearTimeout(t)
      const s = sync.current
      let wait = 1200
      try {
        const r = await api.racePoll(code, seat.token, s.version, s.drawing ? NO_STROKES : s.rev)
        if (stop) return
        offset.current = new Date(r.now).getTime() - Date.now()
        if (r.turn !== s.turn) { s.turn = r.turn; s.strokes = []; setStrokes(s.strokes) }
        if (!s.drawing) {
          s.rev = r.rev
          if (r.strokes || r.count !== s.strokes.length) {
            const next = s.strokes.slice(0, r.count)
            for (const [i, d] of r.strokes || []) next[i] = unpack(d)
            s.strokes = next
            setStrokes(next)
          }
        }
        setMask(r.mask)
        if (r.state) {
          s.version = r.version
          const drawing = r.state.phase === 'draw' && r.state.drawer === r.state.me
          if (s.drawing && !drawing) again = true // fetch our finished drawing right away
          s.drawing = drawing
          setState(r.state)
        }
        setErr('')
        if (r.mask) wait = 700
      } catch (e) {
        if (stop) return
        if (/No game/.test(e.message)) { setMissing(true); return }
        if (/Not in this game/.test(e.message)) { seats.remove(code); setState(null); setSeat(null); return }
        setErr('Connection trouble. Trying again…')
      } finally {
        busy = false
      }
      if (stop) return
      if (again) { again = false; tick() } else t = setTimeout(tick, document.hidden ? 5000 : wait)
    }
    poke.current = tick
    tick()
    const onVis = () => { if (!document.hidden) tick() }
    document.addEventListener('visibilitychange', onVis)
    return () => { stop = true; clearTimeout(t); document.removeEventListener('visibilitychange', onVis) }
  }, [code, seat])

  if (missing) {
    return (
      <main className="panel center-panel">
        <h2>No game with code {code}</h2>
        <p>Check the code with your friends, or start a new game.</p>
        <button className="btn btn-primary" onClick={() => go('/')}>Back to start</button>
      </main>
    )
  }
  if (!seat) return <JoinForm code={code} join={api.raceJoin} onJoined={(s) => { seats.set(code, s); setSeat(s) }} go={go} />
  if (!state) return <main className="panel center-panel"><p className="muted">{err || `Opening game ${code}…`}</p></main>

  const props = { state, seat, offset, refresh: () => poke.current() }
  const drawer = state.players.find((p) => p.id === state.drawer)
  const playing = ['pick', 'draw', 'turn_end'].includes(state.phase)
  return (
    <main className={'room' + (playing ? ' race' : '')}>
      <div className="statusbar">
        <div className="status-left">
          <span className="status-phase">Quick Draw</span>
          {playing && <span className="status-round">Round {state.round} of {state.settings.rounds}</span>}
        </div>
        <span className="status-code" title="Game code">{state.code}</span>
      </div>
      {err && <p className="error banner" role="alert">{err}</p>}
      {state.phase === 'lobby' && <Lobby {...props} />}
      {state.phase === 'final' && <Final {...props} />}
      {playing && (
        <div className="race-grid">
          <Turn key={state.turn} {...props} drawer={drawer} mask={mask} strokes={strokes} />
          <aside className="race-side">
            <Players state={state} />
          </aside>
        </div>
      )}
    </main>
  )
}

/* ---------------- Drawing over the wire ---------------- */

// A stroke travels as [color, size, x0, y0, x1, y1, …] with points at least 3px apart.
function pack({ color, size, points }) {
  const out = [color, size]
  let px, py
  points.forEach(([x, y], i) => {
    if (i && i < points.length - 1 && Math.hypot(x - px, y - py) < 3) return
    px = x; py = y
    out.push(Math.round(x), Math.round(y))
  })
  return out
}

// Never trust what arrives: a bad stroke should be skipped, not crash the page.
function unpack(d) {
  const points = []
  if (Array.isArray(d)) for (let i = 2; i + 1 < d.length; i += 2) points.push([Number(d[i]) || 0, Number(d[i + 1]) || 0])
  return { color: String(d?.[0]), size: Number(d?.[1]) || 4, points: points.length ? points : [[-99, -99]] }
}

function LiveDrawing({ strokes, label }) {
  const canvas = useRef(null)
  useEffect(() => { paintAll(canvas.current.getContext('2d'), strokes) }, [strokes])
  return <canvas ref={canvas} width={800} height={600} className="sketch-canvas is-view" role="img" aria-label={label} />
}

// Sends only the strokes that changed since the last successful send, one request at a time.
function usePublisher(code, token, turn, initial) {
  const ref = useRef(null)
  if (!ref.current) {
    const mark = (list) => list.map((s) => ({ s, n: s.points.length }))
    const p = { latest: initial, sent: mark(initial), timer: null, busy: false, live: true }
    const flush = async () => {
      p.timer = null
      if (p.busy || !p.live) return
      const now = mark(p.latest)
      let from = 0
      while (from < now.length && from < p.sent.length && now[from].s === p.sent[from].s && now[from].n === p.sent[from].n) from++
      if (from === now.length && from === p.sent.length) return
      const body = now.slice(from).map((m) => pack(m.s))
      p.busy = true
      let wait = 500
      try { await api.raceDraw(code, token, turn, from, body); p.sent = now } catch (e) {
        if (e.status) p.live = false // refused: the turn is over
        wait = 1000
      }
      p.busy = false
      if (p.live && !p.timer) p.timer = setTimeout(flush, wait)
    }
    p.push = (all) => { p.latest = [...all]; if (!p.timer && !p.busy) p.timer = setTimeout(flush, 250) }
    ref.current = p
  }
  useEffect(() => {
    const p = ref.current
    p.live = true
    return () => { p.live = false; clearTimeout(p.timer); p.timer = null }
  }, [])
  return ref.current.push
}

/* ---------------- Lobby ---------------- */

function Lobby({ state, seat, refresh }) {
  const [copied, setCopied] = useState(false)
  const host = state.players.find((p) => p.host)
  async function share() {
    if (await shareLink(`${window.location.origin}/q/${state.code}`, `Race me at Quick Draw! Code ${state.code}`)) {
      setCopied(true); setTimeout(() => setCopied(false), 1800)
    }
  }
  return (
    <>
      <section className="panel invite">
        <h2>Invite your friends</h2>
        <p className="muted">Up to 8 can play. Send the link, or have them enter this code on the home page.</p>
        <p className="big-code" aria-label={`Game code ${state.code.split('').join(' ')}`}>{state.code}</p>
        <button className="btn" onClick={share}>{copied ? 'Link copied' : 'Share invite link'}</button>
        <ul className="lobby-players" aria-label="Players here">
          {state.players.map((p) => (
            <li key={p.id} className={p.away ? 'is-away' : ''}>{p.name}{p.id === state.me ? ' (you)' : ''}</li>
          ))}
        </ul>
      </section>
      {state.is_host
        ? <Setup state={state} seat={seat} refresh={refresh} label="Start game" />
        : <p className="waiting-line center">Waiting for {host.name} to start</p>}
    </>
  )
}

function Setup({ state, seat, refresh, label }) {
  const [s, setS] = useState(state.settings)
  const [busy, setBusy] = useState(false)
  const [err, setErr] = useState('')
  const here = state.players.filter((p) => !p.away).length
  async function start() {
    setBusy(true); setErr('')
    try { await api.raceStart(state.code, seat.token, s); refresh() } catch (e) { setErr(e.message) } finally { setBusy(false) }
  }
  return (
    <section className="panel">
      <h2>Game settings</h2>
      <div className="setting">
        <span className="setting-label">Words</span>
        <div className="packs">
          {Object.entries(RACE_PACKS).map(([k, p]) => (
            <button key={k} type="button" className={'pack' + (s.pack === k ? ' is-on' : '')} aria-pressed={s.pack === k} onClick={() => setS({ ...s, pack: k })}>
              <span className="pack-name">{p.label}</span>
              <span className="pack-blurb">{p.blurb}</span>
            </button>
          ))}
        </div>
      </div>
      <div className="setting-row">
        <Choice label="Turns each" values={[1, 2, 3, 5]} value={s.rounds} onPick={(rounds) => setS({ ...s, rounds })} />
        <Choice label="Drawing time" values={TIMERS} value={s.timer} suffix="s" onPick={(timer) => setS({ ...s, timer })} />
      </div>
      <button className="btn btn-primary btn-wide" disabled={busy || here < 2} onClick={start}>
        {here < 2 ? 'Waiting for someone to join…' : label}
      </button>
      {err && <p className="error" role="alert">{err}</p>}
    </section>
  )
}

function Choice({ label, values, value, suffix = '', onPick }) {
  return (
    <div className="setting">
      <span className="setting-label">{label}</span>
      <div className="seg">
        {values.map((v) => (
          <button key={v} type="button" className={value === v ? 'is-on' : ''} aria-pressed={value === v} onClick={() => onPick(v)}>{v}{suffix}</button>
        ))}
      </div>
    </div>
  )
}

/* ---------------- A turn ---------------- */

function Turn({ state, seat, offset, refresh, drawer, mask, strokes }) {
  const mine = state.drawer === state.me
  const left = useCountdown(state.deadline, offset)

  if (state.phase === 'pick') {
    if (mine) return <Pick state={state} seat={seat} refresh={refresh} left={left} />
    return (
      <section className="panel center-panel">
        <p className="hand hand-xl">{drawer.name} is up</p>
        <p className="waiting-line">Choosing something to draw</p>
      </section>
    )
  }

  const over = state.phase === 'turn_end'
  const me = state.players.find((p) => p.id === state.me)
  const label = over ? 'The answer was' : mine ? 'Draw this' : me.guessed ? 'You got it' : `What is ${drawer.name} drawing?`
  return (
    <section className="panel draw-panel">
      <div className="task-head">
        <div>
          <p className="muted">{label}</p>
          {state.word
            ? <p className="hand hand-xl target">{state.word}</p>
            : <p className="blanks" aria-label={describe(mask)}>{mask}</p>}
        </div>
        {!over && <Countdown left={left} />}
      </div>
      {mine && !over
        ? <Artist state={state} seat={seat} />
        : <LiveDrawing strokes={strokes} label={`${drawer.name}'s drawing`} />}
      {over && <TurnResult state={state} drawer={drawer} />}
      <Guesses state={state} seat={seat} refresh={refresh} canGuess={!mine && !over && !me.guessed} />
    </section>
  )
}

function describe(mask) {
  if (!mask) return 'Hidden word'
  return mask.split(' ').map((w) => `${w.length} letters: ${w.replace(/_/g, 'blank ')}`).join(', ')
}

function Pick({ state, seat, refresh, left }) {
  const [options, setOptions] = useState(() => deal(state.settings.pack, 3, state.used || []))
  const [own, setOwn] = useState('')
  const [busy, setBusy] = useState(false)
  const [err, setErr] = useState('')
  const fired = useRef(false)
  const choose = useCallback(async (w) => {
    if (!w.trim()) return
    fired.current = true
    setBusy(true); setErr('')
    try { await api.racePick(state.code, seat.token, state.turn, w); refresh() } catch (e) { setErr(e.message); setBusy(false) }
  }, [state.code, state.turn, seat.token, refresh])
  useEffect(() => { if (left === 0 && !fired.current) choose(options[0]) }, [left, options, choose])

  return (
    <section className="panel">
      <div className="task-head">
        <div>
          <h2>Your turn to draw</h2>
          <p className="muted">Pick what everyone else has to guess.</p>
        </div>
        <Countdown left={left} />
      </div>
      <div className="options">
        {options.map((o) => <button key={o} className="option hand" disabled={busy} onClick={() => choose(o)}>{o}</button>)}
      </div>
      <button className="btn btn-ghost" disabled={busy} onClick={() => setOptions(deal(state.settings.pack, 3, [...options, ...(state.used || [])]))}>Show me different ones</button>
      <form className="own" onSubmit={(e) => { e.preventDefault(); choose(own) }}>
        <label className="field">
          <span>Or write your own</span>
          <input value={own} onChange={(e) => setOwn(e.target.value)} maxLength={40} placeholder="a word or short phrase" />
        </label>
        <button className="btn" disabled={busy || !own.trim()}>Use this</button>
      </form>
      {err && <p className="error" role="alert">{err}</p>}
    </section>
  )
}

function Artist({ state, seat }) {
  const [initial, setInitial] = useState(null)
  // After a reload mid-turn, pick up the drawing where it was left.
  useEffect(() => {
    let on = true
    let t
    const load = () => api.racePoll(state.code, seat.token, null, 0)
      .then((r) => { if (on) setInitial((r.strokes || []).map(([, d]) => unpack(d))) })
      .catch(() => { if (on) t = setTimeout(load, 1000) })
    load()
    return () => { on = false; clearTimeout(t) }
  }, [state.code, seat.token])
  if (!initial) return <LiveDrawing strokes={[]} label="Drawing area loading" />
  return <ArtistPad state={state} seat={seat} initial={initial} />
}

function ArtistPad({ state, seat, initial }) {
  const publish = usePublisher(state.code, seat.token, state.turn, initial)
  return (
    <>
      <Sketchpad initial={initial} onStrokes={publish} />
      <p className="muted small">No letters or numbers. Everyone can see you draw.</p>
    </>
  )
}

function Guesses({ state, seat, refresh, canGuess }) {
  const [guess, setGuess] = useState('')
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)
  const input = useRef(null)
  const names = Object.fromEntries(state.players.map((p) => [p.id, p.name]))

  async function submit(e) {
    e.preventDefault()
    const g = guess.trim()
    if (!g || busy) return
    setBusy(true); setNote('')
    try {
      const r = await api.raceGuess(state.code, seat.token, state.turn, g)
      setGuess('')
      setNote(r.result === 'close' ? `“${g}” is so close!` : r.result === 'late' ? 'Too late, time’s up.' : '')
      refresh()
    } catch (e2) { setNote(e2.message) } finally { setBusy(false); input.current?.focus() }
  }

  return (
    <div className="guesses">
      {canGuess && (
        <form onSubmit={submit} className="race-guess">
          <input ref={input} className="guess-input hand" value={guess} onChange={(e) => setGuess(e.target.value)} maxLength={60}
            placeholder="Type your guess" aria-label="Your guess" autoFocus autoComplete="off" autoCorrect="off" autoCapitalize="none" spellCheck="false" enterKeyHint="send" />
          <button className="btn btn-primary" disabled={!guess.trim()}>Guess</button>
        </form>
      )}
      {canGuess && <p className="close-note" role="status">{note}</p>}
      {state.guesses.length > 0 && (
        <ul className="guess-log" aria-label="Guesses, newest first" aria-live="polite">
          {[...state.guesses].reverse().map((g) => (
            <li key={g.id} className={g.correct ? 'is-correct' : ''}>
              <strong>{names[g.player] || 'Someone'}</strong> {g.correct ? 'got it!' : g.text}
            </li>
          ))}
        </ul>
      )}
    </div>
  )
}

function TurnResult({ state, drawer }) {
  const got = state.players.filter((p) => p.guessed).sort((a, b) => b.turn_points - a.turn_points)
  return (
    <div className="turn-result">
      <h3>{got.length ? 'Points this turn' : 'Nobody got it'}</h3>
      {got.length > 0 && (
        <ul>
          {got.map((p) => <li key={p.id}>{p.name} <strong>+{p.turn_points}</strong></li>)}
          <li>{drawer.name} (artist) <strong>+{drawer.turn_points}</strong></li>
        </ul>
      )}
    </div>
  )
}

/* ---------------- Scores ---------------- */

const ranked = (players) => [...players].sort((a, b) => b.score - a.score)

function Players({ state }) {
  return (
    <section className="panel">
      <h3>Scores</h3>
      <ol className="scores">
        {ranked(state.players).map((p) => (
          <li key={p.id} className={(p.guessed ? 'is-correct' : '') + (p.away ? ' is-away' : '')}>
            <span className="score-name">{p.name}{p.id === state.me ? ' (you)' : ''}</span>
            <span className="score-tag">{p.away ? 'away' : p.id === state.drawer ? 'drawing' : p.guessed ? 'got it' : ''}</span>
            <strong>{p.score}</strong>
          </li>
        ))}
      </ol>
    </section>
  )
}

function Final({ state, seat, refresh }) {
  const order = ranked(state.players)
  const top = order[0].score
  const winners = order.filter((p) => p.score === top).map((p) => p.name)
  const host = state.players.find((p) => p.host)
  return (
    <>
      <section className="panel scorecard">
        <p className="muted">Final scores</p>
        <p className="score-rating">{top === 0 ? 'Nobody scored. Rematch?' : winners.length > 1 ? `${winners.join(' and ')} tie!` : `${winners[0]} wins!`}</p>
        <ol className="scores is-final">
          {order.map((p) => (
            <li key={p.id}>
              <span className="score-name">{p.name}{p.id === state.me ? ' (you)' : ''}</span>
              <span className="score-tag" />
              <strong>{p.score}</strong>
            </li>
          ))}
        </ol>
      </section>
      {state.is_host
        ? <Setup state={state} seat={seat} refresh={refresh} label="Play again" />
        : <p className="waiting-line center">Waiting for {host.name} to start another game</p>}
    </>
  )
}
