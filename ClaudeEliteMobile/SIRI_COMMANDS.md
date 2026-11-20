# ClaudeElite — Siri & Shortcuts Command Reference

Everything you can say to Siri (or run from the Shortcuts app) to control
ClaudeElite on your Mac from your iPhone.

> **Last updated:** 2026-06-30 · **Intents:** 13 · **Canned Siri phrases:** 10 shortcuts
>
> ⚠️ **Maintainers:** this file is the human-facing contract for the App Intents
> layer. When you add, rename, or change an intent or its phrases, update this
> file in the same change. See [Maintenance](#maintenance) at the bottom.

---

## How it works

- **Say the app name.** Siri hears the app as **“ClaudeElite”** (it also tends to
  accept “Claude Elite” with a space). Every built-in phrase below includes it.
- **Pairing required.** The iPhone must already be paired with the Mac (scan the
  QR in the Mac app once). Commands read the stored credentials from the
  Keychain — no need to open the app first.
- **Works at home and away.** Commands reach the Mac over Wi-Fi (LAN) when home
  and over the pushed WAN endpoint when on cellular, automatically.
- **Two kinds of command:**
  - **Background** — Siri answers by voice without opening the app (e.g. “how
    many open tickets?”). Great hands-free / while driving.
  - **Opens the app** — for anything you’ll want to see or keep typing in (start
    / open a session).
- **Three ways to trigger any command:** Siri voice, the **Shortcuts app**
  (build automations, tap tiles), or attach one to the **Action Button** /
  an **Apple Watch** face.

---

## Quick reference

| Say to Siri | What it does | Behaviour |
|---|---|---|
| “Start a ClaudeElite session” | Pick an existing project → dictate first message → starts + opens it | Opens app |
| “Start a new ClaudeElite project” | Names a project, **creates the folder on the Mac**, starts a session | Opens app |
| “Tell ClaudeElite …” | Sends a message to your active session | Background |
| “Is ClaudeElite done?” | Says whether Claude is still working or finished | Background |
| “What did Claude say in ClaudeElite?” | Reads out Claude’s last reply | Background |
| “Open a ClaudeElite session” | Picks a session and opens it | Opens app |
| “Create a ClaudeElite ticket” | Files a ticket by voice | Background |
| “Close a ClaudeElite ticket” | Closes a ticket you pick | Background |
| “How many open tickets in ClaudeElite?” | Speaks open/closed-today counts | Background |
| “Any ClaudeElite updates?” | Speaks new model / Claude Code / API news | Background |
| *(Shortcuts only)* Search Sessions | Full-text search across sessions | Background |
| *(Shortcuts only)* Send to a Session | Message a specific session | Background |
| *(Shortcuts only)* Open ClaudeElite | Just launches the app | Opens app |

---

## Sessions

### ▶︎ Start a Session
Start Claude in one of your **existing** projects.

**Say:**
- “Start a session in ClaudeElite”
- “Start a ClaudeElite session”
- “New ClaudeElite session in *coin listings*”
- “Start a ClaudeElite session in *coin listings*”

**Flow:** If you didn’t name a project, Siri shows a **project picker** — each
project with its **Finder icon**, sorted by **most-recent chat activity** (same
order as the Mac sidebar / History). Then Siri asks *“What should I tell Claude
to start with?”* — you dictate the first message. The session is created on the
Mac, focused, made the voice target, and the app opens on the **Voice** tab.

**Parameters:** *Project* (required — picker) · *Message* (required — dictated)

---

### ▶︎ Start a New Project
Create a brand-new project **folder on your Mac** and start a session in it.

**Say:**
- “Start a new ClaudeElite project”
- “Create a new ClaudeElite project”
- “Create a ClaudeElite project folder”
- “Start a new project in ClaudeElite”

**Flow:** Siri asks *“What should I name the new project?”* → then *“What should
I tell Claude to start with?”*. The Mac creates the folder (default under
`~/Documents/ClaudeElite Projects/<name>`), registers it as a project (with a
folder icon), starts the session, and opens it.

**Parameters:** *Project Name* (required — dictated) · *Message* (required — dictated)

> **Change where new folders go** (on the Mac):
> `defaults write <ClaudeElite domain> remote.newProjectBaseDir "/path/you/want"`

---

### ▶︎ Send a Message to Claude
Send a message into whatever session is currently your **active / voice target**
— fully hands-free, no app launch.

**Say:**
- “Tell ClaudeElite …”
- “Send a message with ClaudeElite”
- “Message Claude in ClaudeElite”

**Flow:** Siri asks *“What do you want to tell Claude?”*, you dictate, it sends.
If Claude is mid-reply it **queues** your message (so it doesn’t interrupt) and
tells you the queue position. Set **Interrupt if busy** (in Shortcuts) to stop
the current turn and send now instead.

**Parameters:** *Message* (required — dictated) · *Interrupt if busy* (default off)

---

### ▶︎ Send a Message to a Session *(Shortcuts app)*
Like the above, but you pick **which** session to message. No canned Siri phrase;
add one yourself in Shortcuts if you want.

**Parameters:** *Session* (picker) · *Message* · *Interrupt if busy* (default off)

---

### ▶︎ Check Session Status
Ask whether Claude is still working.

**Say:**
- “Is ClaudeElite done?”
- “Check my ClaudeElite session”
- “Is Claude still working in ClaudeElite?”

**Answers:** “Claude is still working in *coin listings*.” / “Claude has finished
in *coin listings*.”

---

### ▶︎ Read Claude’s Last Reply
Reads out Claude’s most recent reply from the active session — ideal while
driving.

**Say:**
- “What did Claude say in ClaudeElite?”
- “Read Claude’s reply in ClaudeElite”
- “Read my ClaudeElite reply”

**Returns:** the reply text (spoken; also usable as a value in Shortcuts).

---

### ▶︎ Open a Session
Bring a session on-screen (and focus it on the Mac).

**Say:**
- “Open *coin listings* in ClaudeElite”
- “Open a ClaudeElite session”

**Parameters:** *Session* (picker) — opens the app on the Voice tab.

---

## Tickets

### ▶︎ Create a Ticket
File a task/bug/feature by voice the moment you think of it.

**Say:**
- “Create a ClaudeElite ticket”
- “File a ClaudeElite ticket”
- “Add a ticket in ClaudeElite”

**Flow:** Siri asks *“What’s the ticket about?”*. In Shortcuts you can also set
kind, priority, project, and details.

**Parameters:** *Title* (required) · *Kind* (Task/Bug/Feature/Improvement/Chore/
Security, default Task) · *Priority* (Critical/High/Medium/Low, default Medium) ·
*Details* (optional) · *Project* (optional)

---

### ▶︎ Close a Ticket
**Say:**
- “Close a ClaudeElite ticket”
- “Close *<ticket>* in ClaudeElite”

**Parameters:** *Ticket* (picker of open tickets).

---

### ▶︎ Ticket Summary
**Say:**
- “How many open tickets in ClaudeElite?”
- “ClaudeElite ticket summary”

**Answers:** “You have 208 open tickets. 3 closed today.”

---

## Info & Navigation

### ▶︎ Check for Updates
**Say:**
- “Any ClaudeElite updates?”
- “Check ClaudeElite updates”

**Answers:** “You have 3 new updates. The latest: *Sonnet 5 released*.”

---

### ▶︎ Search Sessions *(Shortcuts app)*
Full-text search across every session’s content. No canned Siri phrase; returns
a list of matching sessions (chainable in Shortcuts) and speaks a count.

**Parameters:** *Search Text* (required).

---

### ▶︎ Open ClaudeElite *(Shortcuts app)*
Plain launcher. No canned phrase — add one in Shortcuts if you want “Open
ClaudeElite” to be a Siri command.

---

## Pickers & how names resolve

- **Projects** — the “which project?” picker shows every project’s **Finder
  icon** and is **sorted by most-recent chat activity**, mirroring the Mac
  sidebar. Say a name to filter (“coin listings”) or tap one.
- **Sessions** — resolved by title; say part of a title to narrow the list.
- **Tickets** — resolved by title (open tickets by default).

---

## Power usage

- **Shortcuts automations** — trigger any command by time or location, e.g.
  *“When I arrive at the office → Start a session in daily-review.”*
- **Chaining** — *Read Claude’s Last Reply* and *Search Sessions* return values,
  so you can pipe them into other Shortcuts actions (e.g. read a reply, then
  send a follow-up).
- **Action Button / Apple Watch** — attach *Send a Message to Claude* or *Check
  Session Status* for one-press hands-free use.
- **Interrupt vs queue** — by default a message you send while Claude is working
  is queued; turn on *Interrupt if busy* to cut in.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| “This iPhone isn’t paired…” | Open the Mac app, scan the pairing QR once. |
| “I couldn’t reach your Mac.” | Make sure ClaudeElite is running on the Mac; check Wi-Fi / that push has taught the phone the WAN address. |
| “There’s no active session…” | Start or open a session first, then use *Tell / Status / Read reply*. |
| Siri doesn’t recognize a phrase | Say the app name clearly (“ClaudeElite”); or run it once from the Shortcuts app so Siri learns it. Newly-installed phrases can take a moment to register. |
| Picker shows no icons | The icon is fetched from the Mac live; if offline it falls back to a plain folder glyph. |

---

## Maintenance

**This document must be kept in sync with the App Intents layer.** When intents
change, update the tables and sections above and bump *Last updated* / counts.

**Source of truth (iOS — `ClaudeEliteMobile/Intents/`):**
- `ClaudeEliteAppShortcuts.swift` — the canned Siri phrases (the ≤10 cap lives here).
- `SessionIntents.swift`, `TicketIntents.swift`, `InfoIntents.swift` — the intents, their parameters, and `requestValueDialog` prompts.
- `IntentEntities.swift` — Project/Session/Ticket entities and their queries.
- `IntentLink.swift` — the network client the intents call.

**Mac side (`Documents/dev/apps/swift/ClaudeElite/Sources/`):**
- `TicketAPIServer.swift` — the HTTP endpoints the intents hit (e.g.
  `/v1/session/new`, `/v1/projects/new`, `/v1/voice/*`, `/v1/tickets`, `/v1/updates`).

**Checklist when adding an intent:**
1. Add the intent + parameters (with `requestValueDialog` for spoken prompts).
2. If it needs a Siri phrase, add an `AppShortcut` (keep the provider ≤ 10;
   note in this doc anything left as Shortcuts-only).
3. Wire any new `IntentLink` method / Mac endpoint.
4. **Update this file** — quick-reference row + a detailed section.
5. Rebuild + reinstall so the `Metadata.appintents` bundle regenerates.
