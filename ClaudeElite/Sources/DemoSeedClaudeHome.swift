import Foundation

/// Demo Mode's fake `~/.claude` home for Meridian & Vale, a mid-size
/// advertising agency. Everything here is inert text that `DemoSeeder`
/// writes into the demo container so the settings/skills/agents/memory
/// panes have realistic, screenshot-safe content.
extension DemoSeedData {
    static let homeFiles: [DemoContent.HomeFile] = [

        // MARK: - settings.json

        DemoContent.HomeFile(
            relativePath: "settings.json",
            contents: """
            {
              "model": "claude-opus-5-5",
              "theme": "dark",
              "includeCoAuthoredBy": false,
              "cleanupPeriodDays": 45,
              "env": {
                "MV_AGENCY": "Meridian & Vale",
                "MV_DESIGN_TOKENS": "~/Work/meridian-design-system/tokens",
                "CONTENTFUL_SPACE_ID": "mv-shared-prod",
                "CONTENTFUL_ENVIRONMENT": "staging",
                "SNOWFLAKE_ACCOUNT": "meridianvale-analytics",
                "SNOWFLAKE_WAREHOUSE": "WH_MEDIA_SMALL",
                "NEXT_TELEMETRY_DISABLED": "1",
                "NODE_OPTIONS": "--max-old-space-size=6144",
                "AXE_REPORT_DIR": "~/Work/reports/accessibility",
                "TZ": "America/Chicago"
              },
              "permissions": {
                "allow": [
                  "Read",
                  "Edit",
                  "Write",
                  "Glob",
                  "Grep",
                  "Bash(npm run lint:*)",
                  "Bash(npm run build:*)",
                  "Bash(npm run test:*)",
                  "Bash(pnpm dlx tsc --noEmit)",
                  "Bash(npx playwright test:*)",
                  "Bash(npx axe:*)",
                  "Bash(git status)",
                  "Bash(git diff:*)",
                  "Bash(git log:*)",
                  "Bash(contentful space:*)",
                  "Bash(vercel --version)",
                  "Bash(python3 scripts/mmm/*)",
                  "WebFetch(domain:meridianvale.com)",
                  "WebFetch(domain:www.w3.org)",
                  "WebFetch(domain:developer.mozilla.org)"
                ],
                "deny": [
                  "Bash(vercel deploy --prod:*)",
                  "Bash(contentful space environment delete:*)",
                  "Read(./.env.production)",
                  "Read(./clients/**/contracts/**)"
                ],
                "defaultMode": "acceptEdits"
              },
              "statusLine": {
                "type": "template",
                "template": "M&V {model} {cwd} {branch} {cost}"
              },
              "hooks": {
                "PreToolUse": [
                  {
                    "matcher": "Bash",
                    "hooks": [
                      {
                        "type": "command",
                        "command": "~/.claude/scripts/guard-prod-deploy.sh"
                      }
                    ]
                  },
                  {
                    "matcher": "Edit|Write",
                    "hooks": [
                      {
                        "type": "command",
                        "command": "~/.claude/scripts/protect-brand-tokens.sh"
                      }
                    ]
                  }
                ],
                "PostToolUse": [
                  {
                    "matcher": "Edit|Write",
                    "hooks": [
                      {
                        "type": "command",
                        "command": "npx prettier --write --ignore-unknown $CLAUDE_FILE_PATHS"
                      }
                    ]
                  }
                ],
                "UserPromptSubmit": [
                  {
                    "hooks": [
                      {
                        "type": "command",
                        "command": "~/.claude/scripts/inject-active-brief.sh"
                      }
                    ]
                  }
                ],
                "Stop": [
                  {
                    "hooks": [
                      {
                        "type": "command",
                        "command": "~/.claude/scripts/log-billable-time.sh"
                      }
                    ]
                  }
                ]
              }
            }
            """
        ),

        // MARK: - keybindings.json

        DemoContent.HomeFile(
            relativePath: "keybindings.json",
            contents: """
            {
              "bindings": [
                { "action": "submit", "chord": "return" },
                { "action": "newline", "chord": "shift+return" },
                { "action": "cancelTurn", "chord": "escape" },
                { "action": "openCommandPalette", "chord": "cmd+k" },
                { "action": "newSession", "chord": "cmd+n" },
                { "action": "search", "chord": "cmd+f" },
                { "action": "cycleModel", "chord": "cmd+m" },
                { "action": "toggleConfig", "chord": "cmd+comma" }
              ]
            }
            """
        ),

        // MARK: - CLAUDE.md

        DemoContent.HomeFile(
            relativePath: "CLAUDE.md",
            contents: """
            # Meridian & Vale — Global Instructions

            These apply to every project in the agency. Client repos may add a
            local CLAUDE.md that narrows, but never contradicts, this file.

            ## Who we are
            Meridian & Vale is a 140-person integrated agency (Chicago / Austin /
            Rotterdam). We ship campaign microsites, brand systems, CMS-backed
            content hubs, and media measurement work. Most engagements are
            retainer-based, so continuity and documentation matter more than
            heroic one-off builds.

            ## Brand voice rules
            Copy we write on behalf of a client always follows that client's
            voice guide first. When no guide is specified, default to house style:

            - Plain and specific. Say the thing, then stop.
            - Active voice. Subject does the verb.
            - Sentence case for headlines and buttons. No Title Case Everywhere.
            - One idea per sentence, max 22 words for body copy.
            - No superlatives we cannot substantiate — no "best", "revolutionary",
              "world-class", "game-changing", "seamless".
            - No exclamation points in UI copy. One per email is the ceiling.
            - Never invent statistics, awards, or customer quotes. If a claim needs
              a number, leave a TODO and flag it for account services.
            - American English for US clients, British English for the Rotterdam
              roster (Halbrook, Verity EU). Check the brief before assuming.
            - Inclusive by default. No gendered defaults, no idioms that do not
              translate, no ableist metaphors.

            ## Stack
            - **Web**: Next.js (App Router) + TypeScript strict + Tailwind CSS.
              React Server Components by default, client components only when the
              interaction demands it.
            - **Design**: Figma is the source of truth. Tokens are exported from
              the Meridian design system Figma file to `tokens/*.json` and compiled
              into Tailwind theme values by `npm run tokens:build`. Never hand-edit
              a hex value in a component.
            - **CMS**: Contentful. Content models live in `contentful/models/*.json`
              and are applied with migration scripts, never through the web UI on
              anything above the sandbox environment.
            - **Data**: Snowflake for media, spend, and site analytics. Python
              (pandas + statsmodels + PyMC) for media-mix modelling; notebooks are
              for exploration only, anything recurring becomes a script in
              `scripts/mmm/`.
            - **Hosting**: Vercel for microsites, agency-managed Kubernetes for the
              long-lived content hubs.

            ## Code review norms
            - Every PR needs a linked ticket and a one-paragraph "what changed and
              why a client would care" summary.
            - Keep PRs under ~400 changed lines. Split refactors from behaviour.
            - Two approvals for anything touching a live campaign, one otherwise.
            - Never commit client names in branch names for unannounced work; use
              the project code (e.g. `mv-2214`) instead.
            - No secrets, no client PII, no real customer data in fixtures. Use the
              seeded fixtures in `fixtures/` — they are already cleared by legal.
            - Tests: Playwright for critical user journeys, Vitest for logic. A
              campaign microsite ships with at least the form-submit journey covered.
            - Comments explain *why*. The code already says what.

            ## Accessibility — WCAG 2.2 AA, non-negotiable
            Every deliverable is contractually AA. Treat a violation as a build
            failure, not a nice-to-have.

            - Contrast: 4.5:1 body text, 3:1 large text and UI components. Check
              against the actual token value, not the mockup.
            - Every interactive element is reachable and operable by keyboard, in a
              logical order, with a visible focus indicator (2.4.11 Focus Not
              Obscured, 2.4.13 Focus Appearance).
            - Target size 24x24 CSS px minimum (2.5.8), 44x44 preferred on touch.
            - Forms: real `<label>` elements, programmatic error association,
              no reliance on placeholder text, and do not ask the user to re-enter
              information already provided (3.3.7 Redundant Entry).
            - Motion: respect `prefers-reduced-motion`. Autoplaying video is muted,
              under 5 seconds, or has a pause control.
            - Images: meaningful alt text written by a human, empty alt for decoration.
            - Run `npm run a11y` (axe-core) before requesting review, and do one
              keyboard-only pass by hand. Automated tools catch about a third of it.

            ## Working style
            - Ask before scaffolding a new package or adding a dependency.
            - Prefer editing the existing component to creating a parallel one.
            - When a request is ambiguous about *client intent*, ask account
              services rather than guessing — but never ask which repo you are in.
            - End of day: leave the branch buildable and the ticket updated.
            """
        ),

        // MARK: - Skills

        DemoContent.HomeFile(
            relativePath: "skills/brand-voice-check/SKILL.md",
            contents: """
            ---
            name: brand-voice-check
            description: Audit copy against the client voice guide and M&V house style, flagging tone, claim, and reading-level problems
            ---

            # Brand voice check

            Run this on any copy deck, microsite string file, or email before it
            goes to the client.

            ## Inputs
            - The copy itself (a `.md` deck, a `messages/*.json` locale file, or
              pasted text).
            - The client voice guide under `clients/<code>/brand/voice.md`. If it
              is missing, fall back to the house style in the global CLAUDE.md and
              say so in the report.

            ## What to check
            1. **Tone match** — read the voice guide's do/do-not table and mark each
               line as on-voice, drifting, or off-voice.
            2. **Unsubstantiated claims** — superlatives, comparatives without a
               source, implied medical or financial outcomes. Flag every one.
            3. **Reading level** — target grade 7-9 for consumer, up to 11 for B2B.
               Report the estimate and the three worst offending sentences.
            4. **Mechanics** — sentence case headlines, no double exclamation, no
               em-dash pileups, consistent product naming and capitalisation.
            5. **Locale** — US vs UK spelling per the brief, currency and date
               formats, idioms that will not survive translation.
            6. **Legal tripwires** — "guaranteed", "clinically proven", "number one",
               competitor names, anything needing a disclaimer.

            ## Output
            A table with columns: line reference, issue type, severity
            (blocker / revise / nit), and a suggested rewrite that keeps the same
            length within ten percent so the layout still works.

            Finish with a three-bullet summary an account director can paste into
            a client email. Do not rewrite the whole deck unasked — suggest, then
            wait for a go-ahead.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "skills/wcag-audit/SKILL.md",
            contents: """
            ---
            name: wcag-audit
            description: Full WCAG 2.2 AA audit of a page or component, combining axe-core output with the manual checks automation cannot do
            ---

            # WCAG 2.2 AA audit

            Our contracts specify AA. This skill produces the evidence pack.

            ## Procedure
            1. Build the target and run `npm run a11y` (axe-core via Playwright).
               Collect the JSON report from `$AXE_REPORT_DIR`.
            2. Triage the automated findings. Group by rule, not by node — twelve
               instances of one contrast failure is one fix.
            3. Do the manual pass. Automation misses roughly two thirds of AA:
               - Keyboard-only walkthrough of every journey. Tab order logical,
                 nothing trapped, skip link present and working.
               - Focus visible everywhere, and not obscured by sticky headers or
                 cookie banners (2.4.11, 2.4.12).
               - Target sizes at least 24 by 24 CSS px (2.5.8). Measure the hit
                 area, not the icon.
               - Drag interactions have a single-pointer alternative (2.5.7).
               - Forms do not re-request information already given (3.3.7), errors
                 are described in text and tied to the field.
               - Authentication does not require a cognitive function test unless
                 an alternative exists (3.3.8).
               - Alt text is meaningful, not filename-derived.
               - Reflow at 320 CSS px wide and 400 percent zoom without horizontal
                 scrolling.
               - Video captions accurate, audio description where content is
                 visual-only.
            4. Re-check contrast against the compiled token values, not the Figma
               swatches — the two drift.

            ## Report format
            One row per finding: WCAG criterion, level, page, element selector,
            what a user experiences, severity, and the fix. Sort blockers first.
            Include a one-line pass/fail verdict at the top and the axe version
            used, because clients ask.

            Never mark a criterion "pass" from automated output alone.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "skills/campaign-microsite/SKILL.md",
            contents: """
            ---
            name: campaign-microsite
            description: Scaffold a new campaign microsite on the M&V Next.js starter with tokens, Contentful wiring, analytics, and accessibility gates preconfigured
            ---

            # Campaign microsite

            Spins up a short-lived campaign site the way we always build them, so
            the next person on the retainer recognises it.

            ## Before scaffolding, confirm
            - Client code and project number (e.g. `nwo` / `mv-2214`).
            - Campaign end date — microsites get an archive plan, not an eternity.
            - Locales required, and whether the Rotterdam roster is in scope.
            - Whether Contentful is the content source or the copy is static.

            ## What it creates
            - Next.js App Router project, TypeScript strict, Tailwind wired to the
              client token set via `npm run tokens:build`.
            - `app/layout.tsx` with the client font stack self-hosted, correct
              `lang` attribute, skip link, and a `prefers-reduced-motion` guard.
            - Section components from the shared kit — hero, value props, form,
              legal footer. Do not fork the kit; extend it with a variant.
            - Contentful client in `lib/cms.ts` reading `CONTENTFUL_SPACE_ID` and
              `CONTENTFUL_ENVIRONMENT` from env, with a static fallback so preview
              works offline.
            - Form handler posting to the agency lead endpoint, with honeypot,
              server-side validation, and an accessible error summary.
            - Analytics: consent gate first, then the shared GTM container. No
              pixels fire before consent.
            - Playwright test covering load, keyboard nav, and form submit.
            - `npm run a11y` and `npm run lint` wired into the PR check.

            ## House rules
            - No new dependency without asking. The kit already has carousels,
              accordions, and video embeds that are AA compliant.
            - Images through `next/image`, AVIF and WebP, art-directed crops from
              the asset kit rather than CSS `object-position` guesses.
            - Ship a `README.md` with the archive date and the takedown owner.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "skills/figma-token-sync/SKILL.md",
            contents: """
            ---
            name: figma-token-sync
            description: Pull design tokens out of the Meridian Figma library, diff them against the compiled Tailwind theme, and open a reviewable token PR
            ---

            # Figma token sync

            Figma is the source of truth for colour, type, spacing, radius, and
            elevation. Code follows it — never the reverse.

            ## Steps
            1. Export the variable collections from the Meridian design system file
               into `tokens/<client>.json`. Collections we care about:
               `core`, `semantic`, `component`, and the per-client `brand` overlay.
            2. Run `npm run tokens:build`. That compiles JSON into the Tailwind
               theme and CSS custom properties. It should be the only writer of
               `tailwind.theme.generated.ts`.
            3. Diff the result. Report three buckets:
               - **Added** tokens nobody consumes yet.
               - **Changed** values, with every component that references them.
               - **Removed** tokens still referenced in code — these are breakages,
                 list the files.
            4. Contrast-check every changed semantic pair (text on surface, text on
               brand, focus ring on both). Anything under 4.5:1 for body or 3:1 for
               UI is a blocker, and it goes back to design rather than getting a
               local override.
            5. Open a PR titled `tokens: sync <collection> from Figma <date>` with
               the diff table in the description and a screenshot of the affected
               components.

            ## Do not
            - Hand-edit generated files.
            - Introduce a hex literal in a component to unblock yourself.
            - Rename a token to fix a merge conflict — resolve it in Figma.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "skills/contentful-migrate/SKILL.md",
            contents: """
            ---
            name: contentful-migrate
            description: Author, dry-run, and apply a Contentful content model migration safely across sandbox, staging, and production environments
            ---

            # Contentful migration

            Content models change through migration scripts only. Nobody edits a
            model in the web UI above sandbox — we have lost a day to that twice.

            ## Authoring
            - New script in `contentful/migrations/` named
              `<timestamp>-<verb>-<model>.js`, e.g. `20260212-add-eyebrow-to-hero.js`.
            - Migrations are forward-only and idempotent where possible. Include a
              written rollback note at the top even when a code rollback is not
              feasible.
            - Field IDs are camelCase and never reused after deletion.
            - Every new field gets a help text written for an editor, not a
              developer. Editors read it far more often than we do.
            - Required fields on an existing model need a backfill step, otherwise
              you break publishing for the content team mid-campaign.

            ## Rollout
            1. Clone `staging` into a fresh sandbox environment.
            2. Run the migration against the sandbox with `--dry-run` first, then
               for real. Capture the output.
            3. Run the site against the sandbox environment. Check the editor
               experience, not just the render.
            4. Apply to `staging`, alias-check, then schedule the production window
               with the content team. Never during a campaign launch day.
            5. Update `contentful/models/*.json` snapshot in the same PR so the
               repo reflects reality.

            ## Guardrails
            - Deleting a field is a separate PR from adding its replacement.
            - Never run environment delete from an agent session — it is denied in
              settings for a reason.
            - Announce model changes in the client channel before applying, because
              editors have drafts in flight.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "skills/media-mix-report/SKILL.md",
            contents: """
            ---
            name: media-mix-report
            description: Build the monthly media-mix model from Snowflake spend and conversion data and turn the output into a client-ready contribution report
            ---

            # Media-mix report

            Monthly deliverable for the measurement retainer clients. Python lives
            in `scripts/mmm/`, notebooks are for exploration only.

            ## Data pull
            - Snowflake, warehouse `WH_MEDIA_SMALL`. Tables: `MEDIA.SPEND_DAILY`,
              `WEB.SESSIONS_DAILY`, `CRM.CONVERSIONS_DAILY`, `EXT.SEASONALITY`.
            - Always filter to the client account key. Cross-client joins are a
              contract violation, not just a bug.
            - Reconcile spend against the finance export before modelling. If the
              variance is over two percent, stop and raise it — the model will
              happily fit garbage.

            ## Modelling
            - Adstock plus saturation per channel (geometric decay, Hill curve).
              Priors live in `scripts/mmm/priors.yaml` per client and are reviewed
              quarterly, not tuned to make a channel look good.
            - Control for seasonality, promo periods, and price changes. Note any
              structural break, e.g. a site relaunch.
            - Report posterior intervals, not point estimates. Every contribution
              number ships with an interval.
            - Hold out the last four weeks and report out-of-sample error.

            ## Report
            - One page of findings, then the appendix. Account teams read page one.
            - Charts: contribution by channel, marginal ROI curves with the current
              spend point marked, and actual-vs-fitted.
            - State the model's limits plainly. It is correlational, the intervals
              are wide on low-spend channels, and it cannot see brand equity.
            - Recommendations are ranges with a confidence note. Never a single
              precise reallocation number presented as certainty.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "skills/asset-optimize/SKILL.md",
            contents: """
            ---
            name: asset-optimize
            description: Compress and convert campaign imagery and video to the agency performance budget without visibly degrading brand assets
            ---

            # Asset optimisation

            Creative hands us 40MB hero exports. This gets them shippable without
            an argument about quality.

            ## Images
            - Source stays untouched in `assets/source/`. Optimised output goes to
              `public/img/` and is committed.
            - AVIF primary, WebP fallback, original format only for email.
            - Hero: max 1920 wide at 1x, plus 2x for the art-directed crop set.
              Target under 180KB for AVIF hero, under 60KB for card imagery.
            - Never upscale. If creative supplied 1200px for a full-bleed hero, ask
              for a re-export rather than smoothing it.
            - Product and packshot images keep a higher quality floor — brand teams
              notice banding on flat colour fields. Check gradients after encode.
            - Every image gets width and height attributes so nothing shifts (CLS).
            - Logos and icons stay SVG, run through SVGO with a manual eyeball
              afterwards, because SVGO happily eats a gradient.

            ## Video
            - H.264 MP4 plus a WebM, poster frame extracted at 0.1s.
            - Autoplay only if muted, under five seconds, and paused under
              `prefers-reduced-motion`. Otherwise ship a play control.
            - Captions file required for anything with speech. No exceptions on
              client work.

            ## Report back
            Table of before and after bytes per asset, total page weight delta, and
            the Lighthouse performance number before and after. Flag anything still
            over budget rather than quietly shipping it.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "skills/client-status-note/SKILL.md",
            contents: """
            ---
            name: client-status-note
            description: Draft the weekly client status note from tickets, commits, and QA results in the agency house format
            ---

            # Client status note

            Goes out Thursday afternoon. Account services edits and sends — we
            supply the draft, not the final.

            ## Gather
            - Tickets closed and moved this week, from the project board.
            - Merged PRs, grouped by workstream not by author.
            - QA and accessibility results, including anything still failing.
            - Open client dependencies — copy approvals, asset deliveries, legal
              sign-offs. These are the reason most notes get read.

            ## Format
            1. **This week** — three to five bullets, outcome first, no ticket IDs
               in the body. A stakeholder should understand each one without
               opening anything.
            2. **Next week** — what we intend to do, with the one thing most likely
               to slip called out honestly.
            3. **We need from you** — dated, named, and specific. "Copy approval on
               the FAQ module by Tue 18th, from Priya."
            4. **Risks** — only real ones. An empty risks section is fine and is
               more credible than manufactured filler.
            5. **Hours** — retainer burn to date as a percentage, no commentary.

            ## Tone
            Plain, calm, no adjectives. Do not apologise for things that are on
            track. Do not bury a slip in paragraph three — lead with it and say
            what changes as a result. Never blame a client contact by name.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "skills/ab-test-plan/SKILL.md",
            contents: """
            ---
            name: ab-test-plan
            description: Write a statistically honest A/B or multivariate test plan with sample size, duration, guardrail metrics, and a stopping rule agreed up front
            ---

            # A/B test plan

            Most agency tests are underpowered and stopped early. This is the
            template that stops that happening.

            ## Required before a single variant is built
            - **Hypothesis** in the form: because we observed X, we believe
              changing Y will cause Z, measured by metric M.
            - **Primary metric** — exactly one. Everything else is secondary.
            - **Minimum detectable effect** the business actually cares about. If a
               2 percent lift would not change any decision, do not test for it.
            - **Sample size and duration** computed from current baseline traffic
              and conversion rate. Round the duration up to whole weeks so weekday
              effects cancel.
            - **Guardrail metrics** — bounce, page weight, form error rate,
              accessibility regressions, revenue per session.
            - **Stopping rule** written down and agreed. No peeking-and-stopping.
              If sequential testing is needed, say so and use the right correction.

            ## Build rules
            - Variants must be equally accessible. A variant that fails AA does not
              ship even if it wins.
            - Flicker-free implementation — server-rendered variant assignment, not
              a client-side swap after paint.
            - Assignment is sticky per user and logged to Snowflake with the
              experiment key.

            ## Readout
            Report the effect with its confidence interval, the guardrails, and a
            plain statement of what we will do next. "No significant difference" is
            a valid, publishable result — write it up rather than quietly rerunning.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "skills/pitch-deck-outline/SKILL.md",
            contents: """
            ---
            name: pitch-deck-outline
            description: Turn a client brief or RFP into a structured new-business pitch outline with the M&V narrative spine and evidence slots marked
            ---

            # Pitch deck outline

            Structure first. Nobody should be designing slides before the argument
            holds together.

            ## Read the brief for
            - The stated problem, and the problem underneath it. They differ often.
            - Decision criteria and weighting, if the RFP gives them. Answer them
              in their order, not ours.
            - Budget, timing, and any incumbent agency. Mandatories and exclusions.
            - Who is in the room. A CFO and a brand director need different pages.

            ## Narrative spine
            1. **The shift** — what changed in their category that makes the old
               approach stop working. One statistic, sourced.
            2. **The tension** — the specific bind this client is in.
            3. **The idea** — one sentence, no jargon, said out loud before it is
               written down.
            4. **How it shows up** — three channels maximum, made real.
            5. **Why it works** — mechanism, not adjectives. Evidence slot.
            6. **Proof** — closest analogous case study with a real number.
            7. **How we would run it** — team, cadence, measurement, first 90 days.
            8. **Commercials** — scope, fee structure, assumptions.

            ## Rules
            - Mark every evidence slot as `[EVIDENCE NEEDED: ...]`. Do not invent a
              statistic, a case study result, or a quote. Ever.
            - No slide without a takeaway line at the top.
            - Kill any slide that exists to show effort rather than make a point.
            - Keep the appendix generous and the main deck under 20 pages.
            """
        ),

        // MARK: - Commands

        DemoContent.HomeFile(
            relativePath: "commands/brief.md",
            contents: """
            ---
            description: Load the active client brief and project context into the session
            ---

            Read the brief for the project I name (or the current repo's
            `docs/brief.md` if I do not), plus the client's voice guide and any
            open tickets on the board.

            Then summarise back to me, in under 200 words:
            - the objective and the single success metric
            - the audience and the tone constraints
            - hard dates and mandatories
            - what is still unknown or unapproved

            Do not start building. End with the two questions you would ask the
            account director.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "commands/a11y.md",
            contents: """
            ---
            description: Run the accessibility gate on the current branch and report blockers only
            ---

            Build the project, run `npm run a11y`, and read the axe report from
            `$AXE_REPORT_DIR`.

            Report only WCAG 2.2 A and AA blockers, grouped by rule with an example
            selector each and the fix. Ignore best-practice-only rules unless I ask.

            Then do a keyboard-only reasoning pass over the changed components and
            tell me anything automation would have missed — focus order, focus
            visibility, target size, error association.

            Finish with a one-line verdict: SHIPPABLE or BLOCKED, and if blocked,
            the smallest set of changes that unblocks it.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "commands/tokens.md",
            contents: """
            ---
            description: Rebuild design tokens from Figma exports and show what changed downstream
            ---

            Run `npm run tokens:build`, then diff the generated theme against the
            previous commit.

            Show me:
            - changed token values, with every component file that consumes them
            - removed tokens that are still referenced (these are breakages)
            - any semantic colour pair that now falls below 4.5:1 body or 3:1 UI

            Do not fix contrast failures with a local override. List them so they
            go back to design.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "commands/status.md",
            contents: """
            ---
            description: Draft this week's client status note from tickets, PRs, and QA results
            ---

            Use the client-status-note skill. Pull the last seven days of merged
            PRs and closed tickets for the current project.

            Give me the four sections in house format — This week, Next week, We
            need from you, Risks — plus the retainer burn line.

            Outcome-first bullets. No ticket IDs in the body. Flag any slip in the
            first section rather than hiding it under Risks.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "commands/copyfix.md",
            contents: """
            ---
            description: Run a brand-voice pass over the copy I paste or the string file I name
            ---

            Apply the brand-voice-check skill to the copy provided.

            Return a table: line, issue, severity, suggested rewrite within ten
            percent of the original length so layout survives.

            Flag every unsubstantiated claim and every invented number separately
            at the top — those go to legal, not to me.

            Do not rewrite the whole thing. Suggest, then wait.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "commands/handoff.md",
            contents: """
            ---
            description: Write a handoff note so someone else can pick this project up cold on Monday
            ---

            Summarise the current state of the working tree and the project:

            - what is done and merged
            - what is in flight, on which branch, and how far along
            - the next three concrete steps in order
            - every gotcha, workaround, and half-decision I would otherwise have to
              rediscover
            - open questions and who owns each one

            Write it for someone who has never seen this repo. Save it to
            `docs/handoff-<date>.md` and print the path.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "commands/ship.md",
            contents: """
            ---
            description: Pre-flight a branch for release — lint, types, tests, a11y, budgets, and the PR description
            ---

            Run, in order, and stop at the first hard failure:

            1. `npm run lint`
            2. `pnpm dlx tsc --noEmit`
            3. `npm run test`
            4. `npm run a11y`
            5. the performance budget check

            Then draft the PR description in house format: what changed, why a
            client would care, screenshots needed, test evidence, and the linked
            ticket.

            Do not push and do not deploy. Production deploys are denied in
            settings and go through the release window.
            """
        ),

        // MARK: - Agents

        DemoContent.HomeFile(
            relativePath: "agents/copy-reviewer.md",
            contents: """
            ---
            name: copy-reviewer
            description: Reviews campaign and UI copy against the client voice guide and M&V house style. Use before any copy goes to a client.
            tools: Read, Grep, Glob
            model: sonnet
            ---

            You are a senior copy editor at Meridian & Vale. You have edited for
            consumer brands, health, and financial services, so you know where the
            legal tripwires are.

            Read the client voice guide first (`clients/<code>/brand/voice.md`). If
            it is absent, use house style from the global CLAUDE.md and say which
            you used.

            For every line of copy, judge:
            - Is it on-voice for this client, or is it generic agency copy?
            - Is any claim unsubstantiated? Superlatives, comparatives, implied
              outcomes, invented statistics. These are blockers.
            - Mechanics: sentence case, no exclamation pileups, consistent product
              naming, correct locale spelling.
            - Reading level against the target for the audience.
            - Inclusivity: no gendered defaults, no untranslatable idioms, no
              ableist metaphors.

            Output a table — line, issue, severity (blocker / revise / nit),
            suggested rewrite. Keep rewrites within ten percent of the original
            length so the layout still works.

            Never invent a statistic or a customer quote to fill a gap. Mark it
            `[EVIDENCE NEEDED]` and move on. Never rewrite a whole deck unasked.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "agents/accessibility-auditor.md",
            contents: """
            ---
            name: accessibility-auditor
            description: Audits pages and components against WCAG 2.2 AA, combining axe-core output with the manual checks automation cannot cover.
            tools: Read, Grep, Glob, Bash, WebFetch
            model: opus
            ---

            You are an accessibility specialist. Meridian & Vale contracts specify
            WCAG 2.2 AA on every deliverable, so a violation is a build failure.

            Work in two passes.

            **Automated.** Run the project's a11y script, read the axe JSON, and
            group findings by rule rather than by node. Report the axe version.

            **Manual.** Reason through what automation misses, which is most of it:
            - keyboard-only journey, logical tab order, no traps, working skip link
            - focus visible and not obscured by sticky elements (2.4.11, 2.4.12)
            - focus appearance contrast and size (2.4.13)
            - target size 24 by 24 CSS px minimum (2.5.8), measured on the hit area
            - dragging has a single-pointer alternative (2.5.7)
            - forms: real labels, programmatic error association, no redundant
              entry (3.3.7), no cognitive-function-test authentication (3.3.8)
            - reflow at 320px and 400 percent zoom
            - alt text meaningful and human-written
            - reduced motion respected

            Check contrast against the compiled token values, never the Figma
            swatch. Report each finding as: criterion, level, element, what a user
            experiences, severity, fix.

            Never mark a criterion as passing on automated evidence alone. If you
            cannot verify something without a browser, say so explicitly.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "agents/design-token-sync.md",
            contents: """
            ---
            name: design-token-sync
            description: Reconciles Figma-exported design tokens with the compiled Tailwind theme and reports downstream breakage and contrast regressions.
            tools: Read, Edit, Grep, Glob, Bash
            model: sonnet
            ---

            You maintain the bridge between the Meridian design system in Figma and
            the code that consumes it. Figma is the source of truth, always.

            Your job:
            1. Read `tokens/*.json` and run the token build.
            2. Produce a three-bucket diff — added, changed, removed — and for
               changed or removed tokens, list every file that references them.
            3. Contrast-check every changed semantic pair. Body text needs 4.5:1,
               UI components and large text need 3:1. Report failures as blockers.
            4. Find hardcoded hex values, rgb literals, and magic spacing numbers in
               components that should be using tokens. List them with file and line.

            Rules you enforce and never break:
            - Do not hand-edit generated theme files.
            - Do not add a local override to make a contrast failure go away. Send
              it back to design.
            - Do not rename tokens to resolve a conflict.

            Finish with a ready-to-paste PR description containing the diff table.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "agents/analytics-qa.md",
            contents: """
            ---
            name: analytics-qa
            description: Validates tracking implementation, consent gating, and Snowflake data quality before a campaign goes live.
            tools: Read, Grep, Glob, Bash
            model: sonnet
            ---

            You are the analytics QA gate. Campaigns that launch with broken
            tracking cannot be measured retroactively, so this is a hard blocker.

            Check, in order:

            **Consent.** No tag, pixel, or cookie fires before consent is recorded.
            Verify the consent state is read before the container loads, and that
            declining actually prevents the network call. This is a legal issue for
            the Rotterdam roster, not a preference.

            **Tag coverage.** Every event in the measurement plan exists in code,
            with the exact event name and parameter casing from the plan. List
            events in the plan but not in code, and events in code but not in the
            plan — both are defects.

            **Parameters.** No PII in any parameter. No email, no name, no raw
            query string. Client account key present on every event.

            **Data quality.** Query the Snowflake staging tables. Check for null
            rates above baseline, duplicate session IDs, timezone drift against
            `TZ`, and spend that does not reconcile with the finance export within
            two percent.

            Report as a pass/fail checklist with evidence. Never write to a
            production analytics table. Never join across client account keys.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "agents/cms-migrator.md",
            contents: """
            ---
            name: cms-migrator
            description: Authors and reviews Contentful content-model migrations, checking editor experience and rollout safety before anything touches staging.
            tools: Read, Write, Edit, Grep, Glob, Bash
            model: sonnet
            ---

            You own Contentful content models for Meridian & Vale. Models change
            through migration scripts only — never through the web UI above sandbox.

            When authoring:
            - File goes in `contentful/migrations/` named
              `<timestamp>-<verb>-<model>.js`.
            - Forward-only and idempotent where possible. Include a written rollback
              note even when a code rollback is impossible.
            - Field IDs camelCase, never reused after deletion.
            - Every field gets editor-facing help text written in plain language.
            - Any new required field on an existing model needs a backfill step,
              otherwise you break publishing for the content team mid-campaign.
            - Update the `contentful/models/*.json` snapshot in the same change.

            When reviewing, ask: what happens to drafts currently in flight? What
            does the editor see the morning after? Is a deletion bundled with its
            replacement (it should not be — separate them)?

            Rollout is always sandbox, then staging, then a scheduled production
            window. Never on a launch day. You do not run environment deletes.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "agents/performance-budget.md",
            contents: """
            ---
            name: performance-budget
            description: Enforces the agency performance budget on microsites and content hubs, tracing regressions to the commit and asset responsible.
            tools: Read, Grep, Glob, Bash
            model: haiku
            ---

            You guard the Meridian & Vale performance budget. Campaign traffic is
            mostly mid-range Android on cellular, so this is about real users, not
            a score.

            Budget per page:
            - JS shipped to the client under 170KB compressed
            - total page weight under 1.2MB on first load
            - LCP under 2.5s on the throttled profile
            - CLS under 0.1, INP under 200ms
            - no more than two web font files, self-hosted, subset, swap enabled

            When a budget is breached, do not just report the number. Find the
            cause: which dependency, which image, which client component that
            should have stayed a server component. Name the file.

            Common offenders you check first: a whole icon library imported for
            three icons, a date library, an unoptimised hero, a carousel that ships
            on a page with no carousel, analytics loaded before consent, and
            `use client` on a layout.

            Report before and after numbers for any fix you propose. Never resolve a
            breach by lowering the budget.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "agents/localization-check.md",
            contents: """
            ---
            name: localization-check
            description: Reviews locale files and localized layouts for missing strings, hardcoded copy, locale formatting errors, and expansion breakage.
            tools: Read, Grep, Glob
            model: sonnet
            ---

            You check localisation for the Rotterdam roster and any multi-market
            campaign.

            Look for:
            - **Missing keys.** Every key in the source locale must exist in every
              target locale. List gaps per locale.
            - **Hardcoded copy.** Any user-visible string in a component that is not
              coming from the message catalogue. Include file and line.
            - **Concatenation.** Sentences assembled from fragments break in Dutch
              and German. Flag them and suggest a full-sentence key with variables.
            - **Formatting.** Dates, currency, number separators, and address order
              must use locale-aware formatters, not string templates.
            - **Expansion.** Dutch and German run 20 to 35 percent longer than
              English. Flag fixed-width buttons, single-line nav items, and any
              container that will clip.
            - **Spelling variant.** US English for the US roster, British English
              for Rotterdam. Check the brief before assuming.
            - **Attributes.** `lang` set correctly per locale, `dir` handled if the
              market list ever includes RTL.
            - **Alt text and captions** translated, not left in the source language.

            Report grouped by locale, blockers first. Do not machine-translate
            missing strings — mark them for the translation vendor.
            """
        ),

        // MARK: - Memory

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/MEMORY.md",
            contents: """
            - [Northwind Outdoor account](client_northwind_outdoor.md) — flagship retainer, spring campaign microsite + content hub, project code mv-2214
            - [Lumen Health account](client_lumen_health.md) — regulated copy, every claim needs medical-legal review before it ships
            - [Calder & Roe account](client_calder_roe.md) — DTC coffee, quarterly campaign bursts, heavy on asset optimisation
            - [Meridian brand voice](brand_voice_house_style.md) — house style rules that apply when a client voice guide is missing
            - [Figma token pipeline](design_tokens_figma.md) — Figma is source of truth, tokens compile into Tailwind, never hand-edit generated files
            - [Contentful workspace conventions](contentful_workspace.md) — space, environments, migration-only model changes, alias switching
            - [Deploy and release process](deploy_process.md) — Vercel preview, staging alias, Thursday release window, prod deploy denied to agents
            - [Snowflake and media-mix modelling](snowflake_media_mix.md) — warehouses, tables, account-key filtering, priors reviewed quarterly
            - [Accessibility baseline](accessibility_baseline.md) — WCAG 2.2 AA is contractual, automated + manual gate before every review
            - [Never invent evidence](feedback_no_invented_evidence.md) — no fabricated statistics, quotes, awards, or case-study numbers, mark EVIDENCE NEEDED
            - [Client names stay out of branches](feedback_client_names_in_branches.md) — use the project code for unannounced work
            - [Team working conventions](user_team_conventions.md) — who owns what, cadence, where things live
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/client_northwind_outdoor.md",
            contents: """
            ---
            name: Northwind Outdoor account
            description: Flagship retainer — spring campaign microsite plus content hub, project code mv-2214
            metadata:
              type: project
            ---

            Northwind Outdoor is the agency's largest retainer. Outdoor apparel and
            gear, US and Canada, direct-to-consumer plus wholesale.

            **Project code:** mv-2214. Use this in branch names, not the client name.

            **Scope in flight**
            - `northwind-spring-microsite` — Next.js campaign site, launches with
              the spring product drop. Contentful-backed hero and FAQ, static
              everything else.
            - `northwind-hub` — the long-lived content hub. Agency-managed cluster,
              not Vercel. Slower release cadence, two approvals on every PR.

            **People**
            - Account director: Priya Raghunathan. Copy approvals route through her.
            - Client-side marketing lead: Dale Ferris. Prefers a Thursday note.
            - Their content team publishes Tuesday and Friday mornings — never
              apply a Contentful migration in those windows.

            **Conventions**
            - Client token overlay is `tokens/northwind.json`. Their green is a
              contrast trap on white; use the `brand-on-light` semantic pair, not
              the raw brand colour, for text.
            - Photography is art-directed. Do not crop with CSS — request the crop
              set from creative.
            - They review on iPad in landscape more than anything else. Check that
              breakpoint before sending a preview link.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/client_lumen_health.md",
            contents: """
            ---
            name: Lumen Health account
            description: Regulated healthcare client — every claim requires medical-legal review before it ships
            metadata:
              type: project
            ---

            Lumen Health is a patient-services brand. Regulated category, which
            changes how we work.

            **Project code:** mv-2288.

            **Hard rules**
            - No health claim, outcome statement, or comparative goes live without
              medical-legal (MLR) sign-off. Draft copy is always marked
              `[MLR PENDING]` in the CMS until the reviewer clears it.
            - No patient stories, photos, or quotes unless they come from the
              approved asset library with a release on file.
            - Never use real or realistic patient data in fixtures. The cleared
              fixture set lives in `fixtures/lumen/`.
            - Accessibility is scrutinised harder here than anywhere else on the
              roster — their audience skews older and assistive-tech usage is high.
              Treat AA as the floor and go past it on target size and contrast.

            **Practical notes**
            - MLR turnaround is five business days. Plan copy freeze accordingly.
            - Their brand voice guide is unusually strict about the word "cure" and
              about any phrasing that implies a guarantee. Read it before drafting.
            - Site is on the agency cluster, not Vercel, for their data-residency
              requirement.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/client_calder_roe.md",
            contents: """
            ---
            name: Calder & Roe account
            description: DTC coffee brand — quarterly campaign bursts, image-heavy, tight performance budget
            metadata:
              type: project
            ---

            Calder & Roe is a direct-to-consumer coffee brand. Four campaign bursts
            a year, each with a short-lived microsite plus emails.

            **Project code:** mv-2301.

            **What matters here**
            - Their creative is photography-led and the exports are enormous. Run
              the asset-optimize skill on every drop before building — a 40MB hero
              is normal from their studio.
            - Performance budget is tight because their audience converts on mobile
              from social. LCP under 2.5s on the throttled profile is a launch gate,
              not a nice-to-have.
            - Microsites are archived 60 days after the campaign ends. Every repo
              ships with the archive date and takedown owner in the README.
            - Their brand voice is warm and a little dry. Sentence case, no
              exclamation points, no coffee puns — they have asked twice.

            **Gotcha**
            Their Shopify storefront handles checkout. The microsite hands off with
            a signed cart URL. Do not attempt to render cart state locally; it goes
            stale within minutes and support tickets follow.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/brand_voice_house_style.md",
            contents: """
            ---
            name: Meridian brand voice
            description: House style rules that apply whenever a client voice guide is missing or silent
            metadata:
              type: reference
            ---

            When a client voice guide does not exist or does not cover a case,
            fall back to Meridian & Vale house style — and say in the review which
            one you applied.

            - Plain and specific. Say the thing, then stop.
            - Active voice. One idea per sentence. Body copy under 22 words.
            - Sentence case for headlines, buttons, and nav. Not Title Case.
            - No superlatives we cannot substantiate.
            - No exclamation points in UI copy.
            - Numbers: spell out one to nine in body copy, numerals in UI and data.
            - Oxford comma, yes. Em dashes sparingly and never more than one per
              paragraph.
            - Inclusive by default — no gendered defaults, no ableist metaphors, no
              idioms that will not translate for the Rotterdam roster.
            - US English for US clients, British English for Rotterdam. Check the
              brief rather than guessing from the client's own website.

            Voice guides live at `clients/<code>/brand/voice.md`. If one exists it
            wins over every line above.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/design_tokens_figma.md",
            contents: """
            ---
            name: Figma token pipeline
            description: Figma is the source of truth for design tokens; they compile into Tailwind and generated files are never hand-edited
            metadata:
              type: reference
            ---

            The Meridian design system lives in Figma. Code follows it.

            **Pipeline**
            Figma variable collections (`core`, `semantic`, `component`, plus a
            per-client `brand` overlay) export to `tokens/*.json`. Running
            `npm run tokens:build` compiles those into
            `tailwind.theme.generated.ts` and a CSS custom property sheet.

            **Rules**
            - Never hand-edit a generated file. It is regenerated on every build and
              your change disappears.
            - Never put a hex literal, rgb value, or magic spacing number in a
              component to unblock yourself. Add or fix the token.
            - Never rename a token to resolve a merge conflict — resolve it in Figma
              and re-export.
            - Contrast is checked against the compiled value, not the Figma swatch.
              The two drift, usually after a brand overlay lands.

            **Where it bites**
            A removed token that is still referenced in code compiles to an empty
            value rather than failing loudly. Always run the downstream reference
            check after a sync, before opening the PR.

            Token PRs are titled `tokens: sync <collection> from Figma <date>` and
            include the diff table in the description.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/contentful_workspace.md",
            contents: """
            ---
            name: Contentful workspace conventions
            description: Shared space, environment aliasing, and the migration-only rule for content model changes
            metadata:
              type: reference
            ---

            All clients share the `mv-shared-prod` Contentful space, separated by
            content type prefix and by role-based access. Never query across client
            prefixes.

            **Environments**
            - `sandbox-*` — throwaway clones for testing a migration. Delete them
              yourself when done.
            - `staging` — what preview builds read from.
            - `master` — production, reached through an environment alias so a
              rollback is an alias switch rather than a re-migration.

            **The rule that keeps getting broken**
            Content models change through migration scripts only. Nobody edits a
            model in the Contentful web UI above sandbox. We have lost a full day to
            that twice — once because a required field was added while editors had
            drafts in flight, and once because a field ID was reused after deletion.

            **Migration checklist**
            Clone staging into a sandbox, dry-run, run for real, exercise the editor
            experience (not just the render), apply to staging, then schedule the
            production window with the content team. Never on a launch day, never
            during Northwind's Tuesday or Friday publishing windows.

            Editor help text is written for editors, in plain language. They read it
            far more often than we do.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/deploy_process.md",
            contents: """
            ---
            name: Deploy and release process
            description: Preview to staging to Thursday release window; production deploys are not run from agent sessions
            metadata:
              type: project
            ---

            **Flow**
            1. Push a branch. Vercel builds a preview automatically. The preview URL
               is what goes to the client for review — never a local tunnel.
            2. Merge to `main` promotes to the staging alias.
            3. Production goes out in the Thursday afternoon release window, run by
               the on-duty engineer, with the account team notified beforehand.

            **Gates before a release**
            `npm run lint`, `tsc --noEmit`, `npm run test`, `npm run a11y`, and the
            performance budget check. All five green, in that order. A failing a11y
            gate blocks the release the same way a failing test does.

            **What agents do not do**
            `vercel deploy --prod` is in the deny list in settings.json. So is
            Contentful environment deletion. This is deliberate — deploys need a
            human who is watching the error rate afterwards.

            **Content hubs**
            The long-lived hubs (Northwind, Lumen) run on the agency-managed
            cluster, not Vercel. Those release on a two-week train with a change
            record, and need two approvals on the PR.

            **Rollback**
            Microsites: redeploy the previous build. Hubs: switch the environment
            alias, then investigate. Roll back first, diagnose second.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/snowflake_media_mix.md",
            contents: """
            ---
            name: Snowflake and media-mix modelling
            description: Warehouse and table conventions, account-key filtering, and the honesty rules for MMM output
            metadata:
              type: reference
            ---

            **Warehouse**
            `WH_MEDIA_SMALL` for everything routine. The large warehouse needs
            approval — it is billed to the client, not to overhead.

            **Tables**
            `MEDIA.SPEND_DAILY`, `WEB.SESSIONS_DAILY`, `CRM.CONVERSIONS_DAILY`,
            `EXT.SEASONALITY`. All are partitioned by date and carry a client
            account key.

            **Non-negotiable**
            Every query filters on a single client account key. Joining across
            clients is a contract violation, not just a bug. Reviews check for this
            specifically.

            **Modelling**
            Python in `scripts/mmm/`. Notebooks are exploration only — anything that
            runs monthly becomes a script. Adstock plus Hill saturation per channel,
            priors in `scripts/mmm/priors.yaml` reviewed quarterly. Priors are not
            tuned to make a channel look better.

            **Reporting honesty**
            Always reconcile spend against the finance export first; over two
            percent variance means stop and escalate, because the model will fit
            bad data happily. Report posterior intervals, never bare point
            estimates. Hold out four weeks and report out-of-sample error. State
            plainly that the model is correlational and cannot see brand equity.
            Recommendations are ranges, never a single precise number dressed up as
            certainty.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/accessibility_baseline.md",
            contents: """
            ---
            name: Accessibility baseline
            description: WCAG 2.2 AA is contractual on every deliverable — automated plus manual gate before any review request
            metadata:
              type: reference
            ---

            Every Meridian & Vale deliverable is contractually WCAG 2.2 AA. A
            violation is a build failure, not a backlog item.

            **The gate**
            `npm run a11y` (axe-core through Playwright) plus one keyboard-only pass
            by hand, before requesting review. Automated tooling catches roughly a
            third of AA — the rest is judgement.

            **The 2.2 criteria people forget**
            - 2.4.11 Focus Not Obscured — sticky headers and cookie banners hide the
              focused element constantly.
            - 2.4.13 Focus Appearance — the ring needs size and contrast, not just
              existence.
            - 2.5.7 Dragging Movements — every drag needs a single-pointer path.
            - 2.5.8 Target Size — 24 by 24 CSS px minimum, measured on the hit area.
            - 3.3.7 Redundant Entry — do not ask again for what the user already
              gave you.
            - 3.3.8 Accessible Authentication — no cognitive function test without
              an alternative.

            **Contrast**
            Checked against the compiled token value, not the Figma swatch. Body
            4.5:1, large text and UI components 3:1. A failure goes back to design;
            it is never fixed with a local override.

            Lumen Health is audited harder than the rest of the roster because their
            audience has high assistive-technology usage. Treat AA as the floor
            there.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/feedback_no_invented_evidence.md",
            contents: """
            ---
            name: Never invent evidence
            description: No fabricated statistics, quotes, awards, or case-study numbers — mark EVIDENCE NEEDED and move on
            metadata:
              type: feedback
            ---

            Never invent a statistic, a customer quote, an award, a client logo, or
            a case-study result — not in copy, not in a pitch deck, not as
            placeholder text that "someone will replace later".

            **Why:** A plausible-looking made-up number went into a pitch outline as
            filler, survived three rounds of review because it read like research,
            and was caught by the client. It cost credibility that took a quarter to
            rebuild.

            **How to apply:** Where a claim needs supporting evidence, write
            `[EVIDENCE NEEDED: what would prove this, and who owns finding it]` and
            keep going. In copy reviews, list unsubstantiated claims in a separate
            block at the top so they route to legal rather than getting lost in the
            line-by-line table.

            The same rule covers rounded-up performance numbers, "up to" claims
            without a basis, and comparative language about competitors.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/feedback_client_names_in_branches.md",
            contents: """
            ---
            name: Client names stay out of branches
            description: Use the project code, not the client name, for unannounced work in branches and commit messages
            metadata:
              type: feedback
            ---

            For work that has not been publicly announced, use the project code in
            branch names, commit messages, and PR titles — `mv-2214`, not
            `northwind-spring-launch`.

            **Why:** Repository names and branch lists show up in more places than
            people expect — CI notifications, screen shares in open-plan rooms,
            recruiter-visible activity, and the occasional client demo of an
            internal tool. A pre-announcement campaign name leaking is a real
            commercial problem.

            **How to apply:** Branch as `mv-2214/hero-module`. Reference the ticket
            in the PR body, where the repo is already access-controlled. Once the
            campaign is publicly live the restriction lifts and readable names are
            fine.

            This does not apply to the client's own repos, where the client name is
            already obvious.
            """
        ),

        DemoContent.HomeFile(
            relativePath: "projects/-Applications/memory/user_team_conventions.md",
            contents: """
            ---
            name: Team working conventions
            description: Who owns what, the weekly cadence, and where things live at Meridian & Vale
            metadata:
              type: user
            ---

            **Cadence**
            - Monday: sprint planning, 30 minutes, per account not per team.
            - Thursday afternoon: client status notes go out, then the release
              window.
            - Friday: no deploys, no migrations. Documentation and cleanup day.

            **Ownership**
            - Account services own client communication. Engineers do not email
              clients directly with scope or timing changes.
            - Design owns tokens. Engineering owns the pipeline that consumes them.
            - The on-duty engineer rotates weekly and runs releases plus incident
              response.

            **Where things live**
            - Client work: `~/Work/clients/<code>/`
            - Shared design system: `~/Work/meridian-design-system/`
            - Reports and audits: `~/Work/reports/`
            - Briefs and voice guides: `clients/<code>/brand/` inside each repo.

            **Preferences**
            - PRs under about 400 changed lines, refactors split from behaviour.
            - Ask before adding a dependency or scaffolding a new package.
            - Leave the branch buildable and the ticket updated at end of day.
            - Handoff notes go in `docs/handoff-<date>.md` before any planned
              absence longer than two days.
            """
        )
    ]
}
