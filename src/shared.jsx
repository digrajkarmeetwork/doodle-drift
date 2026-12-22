import { useEffect, useState } from 'react'
import { seats } from './api.js'

export function useCountdown(deadline, offset) {
  const [left, setLeft] = useState(null)
  useEffect(() => {
    if (!deadline) { setLeft(null); return }
    const end = new Date(deadline).getTime()
    const tick = () => setLeft(Math.max(0, Math.ceil((end - (Date.now() + offset.current)) / 1000)))
    tick()
    const id = setInterval(tick, 250)
    return () => clearInterval(id)
  }, [deadline, offset])
  return left
}

export function Countdown({ left }) {
  if (left == null) return null
  return <span className={'countdown' + (left <= 10 ? ' is-low' : '')} aria-live={left <= 10 ? 'polite' : 'off'}>{left}s</span>
}

export function JoinForm({ code, join, onJoined, go }) {
  const [name, setName] = useState(seats.name())
  const [busy, setBusy] = useState(false)
  const [err, setErr] = useState('')
  async function submit(e) {
    e.preventDefault()
    if (!name.trim()) return setErr('Enter your name to join.')
    setBusy(true); setErr('')
    try {
      seats.setName(name.trim())
      onJoined(await join(code, name.trim()))
    } catch (e2) { setErr(e2.message) } finally { setBusy(false) }
  }
  return (
    <main className="panel center-panel">
      <p className="muted">You’re invited to game</p>
      <p className="big-code">{code}</p>
      <form onSubmit={submit} className="stack">
        <label className="field">
          <span>Your name</span>
          <input value={name} onChange={(e) => setName(e.target.value)} maxLength={20} autoFocus autoComplete="nickname" />
        </label>
        <button className="btn btn-primary" disabled={busy}>{busy ? 'Joining…' : 'Join game'}</button>
      </form>
      {err && <p className="error" role="alert">{err}</p>}
      {/two players|is full|No game/.test(err) && <button className="btn btn-ghost" onClick={() => go('/')}>Start your own game</button>}
    </main>
  )
}

export async function shareLink(link, text) {
  if (navigator.share) {
    try { await navigator.share({ title: 'Doodle Drift', text, url: link }); return false } catch { /* fall through */ }
  }
  try { await navigator.clipboard.writeText(link); return true } catch { return false }
}
