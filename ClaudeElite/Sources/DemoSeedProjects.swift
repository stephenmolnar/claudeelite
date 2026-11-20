import Foundation

extension DemoSeedData {
    static let projects: [DemoContent.Project] = [

        // MARK: - Halcyon Foods campaign microsite

        DemoContent.Project(
            name: "halcyon-microsite",
            colorHex: "#E07A5F",
            path: "/Users/avery/Work/meridian/halcyon-microsite",
            sessions: [
                DemoContent.Session(
                    title: "Fix hydration mismatch on campaign hero",
                    daysAgo: 0.3,
                    turns: [
                        DemoContent.Turn(
                            user: "The Halcyon hero section throws a hydration mismatch warning on first paint in production but never locally. Any idea why?",
                            assistant: """
                            The mismatch comes from `HeroCountdown` in `src/components/hero/HeroCountdown.tsx` — it calls `new Date()` during render, so the server HTML is stamped with the build-time clock and the client re-renders with the browser clock. Locally you never see it because the dev server renders on every request, so the two timestamps land in the same second.

                            The fix is to render a stable placeholder on the server and only start the countdown after mount:

                            ```tsx
                            const [now, setNow] = useState<number | null>(null)

                            useEffect(() => {
                              setNow(Date.now())
                              const id = setInterval(() => setNow(Date.now()), 1000)
                              return () => clearInterval(id)
                            }, [])

                            if (now === null) return <CountdownSkeleton />
                            ```

                            That keeps the server output deterministic and removes the warning without a client-only wrapper around the whole hero.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/components/hero/HeroCountdown.tsx", output: "68 lines"),
                                DemoContent.ToolCall(name: "Grep", input: "new Date() in src/components", output: "4 matches across 3 files")
                            ],
                            costUsd: 0.34,
                            inputTokens: 19400,
                            outputTokens: 980,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Makes sense. There are three other components using new Date() during render — should I do the same thing everywhere?",
                            assistant: """
                            Only two of them actually need it. `PromoBanner.tsx` compares against a campaign end date that is baked into `campaign.config.ts`, so it can stay server-rendered — the comparison is deterministic for a given build. `RecipeCard.tsx` and `StoreLocatorHours.tsx` both format relative times ("posted 2 hours ago", "open until 9"), and those will drift.

                            Rather than repeating the effect three times I would pull it into `src/hooks/useClientClock.ts` and have both call it. Three call sites is where a hook starts paying for itself, and it gives us one place to change the tick interval later.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/components/promo/PromoBanner.tsx", output: "41 lines"),
                                DemoContent.ToolCall(name: "Read", input: "src/config/campaign.config.ts", output: "23 lines")
                            ],
                            costUsd: 0.21,
                            inputTokens: 22800,
                            outputTokens: 610,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Do it, and add a test that fails if a component calls Date.now during render.",
                            assistant: """
                            Added `src/hooks/useClientClock.ts` and converted `RecipeCard` and `StoreLocatorHours` to use it. For the guard I went with a lint rule rather than a runtime test — `eslint-plugin-react-hooks` cannot see this, but a small local rule in `eslint-rules/no-render-clock.js` can flag `Date.now()` and `new Date()` outside of `useEffect`, `useCallback` and event handlers.

                            It is wired into `.eslintrc.cjs` as a warning for now so the existing `PromoBanner` usage does not break CI. Once you confirm the banner is intentionally build-time I will add an inline disable comment there and promote the rule to error.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "src/hooks/useClientClock.ts", output: "created, 24 lines"),
                                DemoContent.ToolCall(name: "Edit", input: "src/components/recipe/RecipeCard.tsx", output: "2 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm lint --max-warnings=99", output: "1 warning, 0 errors")
                            ],
                            costUsd: 0.47,
                            inputTokens: 31200,
                            outputTokens: 1740,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Ship it. Anything else in the hero worth cleaning up while we are in there?",
                            assistant: """
                            One thing: the hero background loads `halcyon-hero@2x.jpg` at 1.8MB with no `sizes` attribute, so mobile devices download the full desktop crop. Adding `sizes=\"(max-width: 768px) 100vw, 1440px\"` to the `next/image` call cuts the mobile payload to about 240KB.

                            I left it alone because it changes the LCP element and you probably want that measured before and after rather than bundled into a hydration fix.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "du -h public/images/halcyon-hero@2x.jpg", output: "1.8M")
                            ],
                            costUsd: 0.12,
                            inputTokens: 14600,
                            outputTokens: 380,
                            model: "claude-haiku-4-5-20251001"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Lazy-load the recipe carousel below the fold",
                    daysAgo: 1.4,
                    turns: [
                        DemoContent.Turn(
                            user: "Lighthouse says the recipe carousel is 190KB of JS and it is entirely below the fold. Can we defer it?",
                            assistant: """
                            Yes — the carousel pulls in `embla-carousel-react` plus the autoplay and wheel-gestures plugins, and all of it is in the main chunk because `RecipeCarousel` is imported directly by `app/page.tsx`.

                            Swapping to a dynamic import with `ssr: false` moves the whole subtree into its own chunk:

                            ```tsx
                            const RecipeCarousel = dynamic(
                              () => import('@/components/recipe/RecipeCarousel'),
                              { ssr: false, loading: () => <CarouselSkeleton count={3} /> }
                            )
                            ```

                            The skeleton keeps the layout height stable so this does not cost us CLS. Server rendering the cards is not worth it here since the recipe copy is already in the JSON-LD block for SEO.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "pnpm build && pnpm analyze", output: "main chunk 412KB, carousel 190KB"),
                                DemoContent.ToolCall(name: "Read", input: "app/page.tsx", output: "94 lines")
                            ],
                            costUsd: 0.38,
                            inputTokens: 24100,
                            outputTokens: 1120,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Will the skeleton flash on fast connections?",
                            assistant: """
                            Briefly, yes — roughly 80 to 150ms on a warm cache. You can hide most of that by only mounting the dynamic component once it is near the viewport, using an IntersectionObserver with a generous root margin.

                            I added `useNearViewport(ref, { rootMargin: '400px' })` in `src/hooks/useNearViewport.ts` and gated the carousel on it. On a fast connection the chunk is usually fetched and executed before the user scrolls far enough to see the placeholder at all.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "src/hooks/useNearViewport.ts", output: "created, 31 lines")
                            ],
                            costUsd: 0.19,
                            inputTokens: 17300,
                            outputTokens: 540,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Rerun the build and tell me the new numbers.",
                            assistant: """
                            Main chunk is down from 412KB to 228KB gzipped, and the carousel is a separate 187KB chunk that is only requested on scroll. Lighthouse mobile TBT went from 610ms to 240ms on the throttled run; LCP is unchanged at 2.1s since that is still the hero image.

                            The remaining big item in the main chunk is `date-fns` at 44KB — almost all of it is locale data we do not use. Worth a follow-up.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "pnpm build", output: "Route / 228 kB First Load JS"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm lighthouse:mobile", output: "Perf 91, TBT 240ms, LCP 2.1s")
                            ],
                            costUsd: 0.26,
                            inputTokens: 20900,
                            outputTokens: 700,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Preview builds are 404ing on nested routes",
                    daysAgo: 4.2,
                    turns: [
                        DemoContent.Turn(
                            user: "Preview deploys 404 on /recipes/anything but the same URL works locally and in production. Started sometime this week.",
                            assistant: """
                            The preview environment is missing `STELLAR_CMS_PREVIEW_TOKEN`, so `generateStaticParams` in `app/recipes/[slug]/page.tsx` gets an empty array back from the CMS and Next.js emits zero static paths. With `dynamicParams` left at its default the route still should fall back to on-demand rendering — but `next.config.mjs` sets `output: 'export'` for preview builds, which turns that off.

                            So the empty params list becomes a literal absence of HTML files. Production works because the token is set there and every slug is prerendered.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "app/recipes/[slug]/page.tsx", output: "112 lines"),
                                DemoContent.ToolCall(name: "Read", input: "next.config.mjs", output: "48 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "vercel env ls preview", output: "12 vars, no STELLAR_CMS_PREVIEW_TOKEN")
                            ],
                            costUsd: 0.44,
                            inputTokens: 27600,
                            outputTokens: 1010,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Why would output: export be conditional on preview at all?",
                            assistant: """
                            Git blame points at the static-hosting spike from March — the team wanted a preview artifact they could hand to the client as a zip. The condition is `process.env.VERCEL_ENV === 'preview'` in `next.config.mjs` line 22.

                            It has outlived its purpose now that previews are shared as URLs. I would remove the branch entirely rather than patch around it; keeping preview and production on different rendering modes means preview stops being a real rehearsal for prod, which is exactly the failure we just hit.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "git log -S \"output: 'export'\" --oneline -- next.config.mjs", output: "a4f19c2 spike: static preview artifact")
                            ],
                            costUsd: 0.15,
                            inputTokens: 16200,
                            outputTokens: 460,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Agreed, remove it. Add the missing token too.",
                            assistant: """
                            Removed the preview branch from `next.config.mjs` so all environments render the same way, and added `STELLAR_CMS_PREVIEW_TOKEN` to the preview scope. I also added a startup assertion in `src/lib/cms/client.ts` that throws a readable error when the token is absent instead of silently returning an empty collection:

                            ```ts
                            if (!token) {
                              throw new Error(
                                'STELLAR_CMS_PREVIEW_TOKEN missing — recipe routes will build empty'
                              )
                            }
                            ```

                            A failed build is much easier to diagnose than a green build that produces a 404.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "next.config.mjs", output: "1 edit applied"),
                                DemoContent.ToolCall(name: "Edit", input: "src/lib/cms/client.ts", output: "1 edit applied"),
                                DemoContent.ToolCall(name: "Bash", input: "vercel env add STELLAR_CMS_PREVIEW_TOKEN preview", output: "Added")
                            ],
                            costUsd: 0.36,
                            inputTokens: 25400,
                            outputTokens: 1290,
                            model: "claude-opus-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Add locale switcher for CA and FR markets",
                    daysAgo: 9.6,
                    turns: [
                        DemoContent.Turn(
                            user: "Halcyon wants the microsite in en-CA and fr-CA. What is the least invasive way to add locales given we are on the app router?",
                            assistant: """
                            Put the locale in the path segment: move everything under `app/[locale]/` and add a middleware that resolves the segment from the `Accept-Language` header and a `NEXT_LOCALE` cookie. That keeps every page statically renderable — you just get two prerendered variants instead of one.

                            For the copy itself I would avoid a heavy i18n runtime. The microsite has maybe 140 strings; a plain `src/messages/en-CA.json` and `fr-CA.json` loaded server-side and passed through a small `t()` helper is enough, and it means zero translation bundle on the client.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "find app -name 'page.tsx' | wc -l", output: "11"),
                                DemoContent.ToolCall(name: "Grep", input: "hardcoded copy strings in app/", output: "137 candidate strings")
                            ],
                            costUsd: 0.41,
                            inputTokens: 23800,
                            outputTokens: 1180,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "How do we handle the recipe slugs? They are English in the CMS.",
                            assistant: """
                            Stellar already stores a `slugFr` field on the recipe model — it is just unused. I would key the route on the localized slug and keep a reverse map so the switcher can move between them without losing the page:

                            ```ts
                            export async function slugFor(id: string, locale: Locale) {
                              const r = await cms.recipe(id)
                              return locale === 'fr-CA' ? r.slugFr ?? r.slug : r.slug
                            }
                            ```

                            Roughly 30 of the 84 recipes have no `slugFr` yet, so the fallback keeps them reachable in French with an English URL. I would flag those for the content team rather than machine-translating slugs.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "node scripts/cms-audit.mjs --field slugFr", output: "84 recipes, 54 with slugFr, 30 empty")
                            ],
                            costUsd: 0.29,
                            inputTokens: 21100,
                            outputTokens: 830,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Good. Build the switcher component and wire the middleware.",
                            assistant: """
                            Added `middleware.ts` at the repo root (matcher excludes `/_next`, `/api` and static assets) and `src/components/nav/LocaleSwitcher.tsx`. The switcher is a plain form posting to `/api/locale` so it works without JavaScript, and it sets `NEXT_LOCALE` with a one-year max-age before redirecting to the localized equivalent of the current path.

                            One detail worth knowing: I did not use `router.push` for the swap because the localized slug lookup is server-side. The form post gives us that for free and avoids shipping the slug map to the browser.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "middleware.ts", output: "created, 44 lines"),
                                DemoContent.ToolCall(name: "Write", input: "src/components/nav/LocaleSwitcher.tsx", output: "created, 62 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test -- locale", output: "9 passed"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm build", output: "22 routes prerendered (11 x 2 locales)")
                            ],
                            costUsd: 0.68,
                            inputTokens: 34900,
                            outputTokens: 2410,
                            model: "claude-opus-5-5"
                        )
                    ]
                )
            ]
        ),

        // MARK: - Shared design system

        DemoContent.Project(
            name: "vale-design-system",
            colorHex: "#3D8FD1",
            path: "/Users/avery/Work/meridian/vale-design-system",
            sessions: [
                DemoContent.Session(
                    title: "Migrate tokens to CSS custom properties",
                    daysAgo: 0.8,
                    turns: [
                        DemoContent.Turn(
                            user: "Our design tokens are compiled into every component as literal values. I want them as CSS custom properties so client themes can override at runtime. Where do I start?",
                            assistant: """
                            Start at `tokens/source/*.json` — that is the single source of truth, and `scripts/build-tokens.mjs` currently emits a TypeScript object that components import. Add a second output format that writes a stylesheet of custom properties, then change components to reference `var(--vale-*)` instead of the imported constants.

                            The generated stylesheet would look like this:

                            ```css
                            :root {
                              --vale-color-surface: #FFFFFF;
                              --vale-color-ink: #14181D;
                              --vale-space-3: 0.75rem;
                              --vale-radius-md: 6px;
                            }
                            ```

                            Keeping the TS export alongside it is worth doing — Storybook controls and the Figma sync script both read the object form, and losing that would cost more than the duplication saves.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "scripts/build-tokens.mjs", output: "88 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "ls tokens/source", output: "color.json  space.json  type.json  radius.json  motion.json")
                            ],
                            costUsd: 0.39,
                            inputTokens: 22400,
                            outputTokens: 1090,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "How do we handle the dark theme? Right now it is a whole second token file.",
                            assistant: """
                            With custom properties you only need to redeclare the values that actually change — about 22 of the 140 tokens. I would emit `[data-theme='dark']` overrides rather than a media query so a client can pin a theme per page region, which the Ceres Athletic microsite already asked for.

                            The build script diffs `color.dark.json` against `color.json` and only writes the deltas, so the dark block stays small and it is obvious at review time when someone adds a token that diverges.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "node -e \"const a=require('./tokens/source/color.json'),b=require('./tokens/source/color.dark.json');console.log(Object.keys(b).filter(k=>a[k]!==b[k]).length)\"", output: "22")
                            ],
                            costUsd: 0.22,
                            inputTokens: 18700,
                            outputTokens: 640,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Do the migration for the Button, Card and Field components as a proof of concept.",
                            assistant: """
                            Done — `src/components/Button/Button.module.css`, `Card.module.css` and `Field.module.css` now reference custom properties, and the token imports are gone from all three. The generated `dist/tokens.css` is 4.1KB uncompressed, 1.2KB gzipped.

                            Visual regression caught one real difference: `Field` was using a hardcoded `#D8DEE6` border that was never a token at all, just something close to `--vale-color-border-subtle`. I mapped it to the token, which shifts it by about 3% luminance. That is the only intentional pixel change in the run.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/components/Button/Button.module.css", output: "14 edits applied"),
                                DemoContent.ToolCall(name: "Edit", input: "src/components/Field/Field.module.css", output: "9 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm chromatic --exit-zero-on-changes", output: "1 change, 214 snapshots")
                            ],
                            costUsd: 0.72,
                            inputTokens: 36800,
                            outputTokens: 2680,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Nice catch on the border. Migrate the rest and open a PR.",
                            assistant: """
                            All 31 components migrated. Three more hardcoded values turned up: a shadow on `Popover`, a `2px` focus width on `Tabs`, and a magic `280px` sidebar width in `Shell`. The first two mapped cleanly to existing tokens; the sidebar width I left literal since it is layout, not a design decision the tokens cover.

                            PR is open as `feat: css custom properties for all tokens` with the Chromatic run linked and the four pixel deltas annotated.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "pnpm build && pnpm test", output: "31 packages built, 412 tests passed"),
                                DemoContent.ToolCall(name: "Bash", input: "gh pr create --title 'feat: css custom properties for all tokens'", output: "https://github.com/meridian-vale/vale-design-system/pull/318")
                            ],
                            costUsd: 0.81,
                            inputTokens: 41200,
                            outputTokens: 2940,
                            model: "claude-opus-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Button focus ring fails contrast on tinted surfaces",
                    daysAgo: 3.1,
                    turns: [
                        DemoContent.Turn(
                            user: "Accessibility review flagged our focus ring against the warm tinted surfaces. It passes on white but not on --vale-color-surface-warm.",
                            assistant: """
                            The ring is a fixed `--vale-color-accent` at 2px, which gives 3.9:1 against the warm surface — under the 3:1 minimum only because the warm surface itself is close in hue to the accent. Rather than picking a new accent I would use the two-tone ring pattern: an inner ring in the surface color and an outer ring in the ink color.

                            ```css
                            .button:focus-visible {
                              outline: 2px solid var(--vale-color-ink);
                              outline-offset: 2px;
                              box-shadow: 0 0 0 2px var(--vale-color-surface);
                            }
                            ```

                            That guarantees contrast against any background, because one of the two rings is always the inverse of what is behind it.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/components/Button/Button.module.css", output: "146 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "node scripts/contrast.mjs --pair accent surface-warm", output: "3.91:1 (needs 3:1 non-text, 4.5:1 text)")
                            ],
                            costUsd: 0.31,
                            inputTokens: 20600,
                            outputTokens: 950,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Will that look heavy on the small icon buttons?",
                            assistant: """
                            A little — at 28px the double ring reads as a 4px halo, which is visually loud next to a 16px icon. I would drop the outer ring to 1.5px for the `size='sm'` variant and keep the offset at 2px; contrast still passes because the inner ring is doing the separating, not the thickness.

                            I mocked both in Storybook under `Button/Focus States` so you can compare them side by side before we commit to a number.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/components/Button/Button.stories.tsx", output: "1 story added"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm storybook:build", output: "built in 24.1s")
                            ],
                            costUsd: 0.18,
                            inputTokens: 17800,
                            outputTokens: 520,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Go with 1.5 on small. Apply the same pattern anywhere else that has a focus ring.",
                            assistant: """
                            Extracted the pattern into `src/styles/focus-ring.css` as a `.vale-focus-ring` utility and applied it to Button, Tab, Chip, MenuItem, Switch and the calendar day cells in DatePicker — six components, all of which had their own slightly different ring.

                            Two of them were using `outline: none` with a box-shadow only, which meant they disappeared entirely in Windows high contrast mode. That is fixed as a side effect since we now always draw a real outline.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Grep", input: "focus-visible across src/components", output: "11 matches in 9 files"),
                                DemoContent.ToolCall(name: "Write", input: "src/styles/focus-ring.css", output: "created, 28 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test:a11y", output: "0 violations across 214 stories")
                            ],
                            costUsd: 0.55,
                            inputTokens: 29400,
                            outputTokens: 1980,
                            model: "claude-opus-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Publish v4 with a codemod for renamed props",
                    daysAgo: 7.5,
                    turns: [
                        DemoContent.Turn(
                            user: "v4 renames intent to tone and kind to variant across nine components. Four product teams consume this. Can we ship a codemod?",
                            assistant: """
                            Yes, and jscodeshift is the right tool since all nine are JSX props with no computed usage. I checked — there are no spread-only call sites, so a purely syntactic transform covers everything.

                            The transform walks `JSXOpeningElement`, matches the element name against a rename table, and renames matching attributes. String literal values also change on two components (`intent='danger'` becomes `tone='critical'`), so the table maps values as well as names.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Grep", input: "intent= across ../ product repos", output: "412 occurrences in 4 repos"),
                                DemoContent.ToolCall(name: "Grep", input: "spread props onto vale components", output: "0 matches")
                            ],
                            costUsd: 0.43,
                            inputTokens: 26100,
                            outputTokens: 1230,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Write it.",
                            assistant: """
                            `codemods/v3-to-v4.ts` is in place. Core of the transform:

                            ```ts
                            root.findJSXElements().forEach((path) => {
                              const name = path.node.openingElement.name
                              if (name.type !== 'JSXIdentifier') return
                              const table = RENAMES[name.name]
                              if (!table) return
                              path.node.openingElement.attributes.forEach((attr) => {
                                if (attr.type !== 'JSXAttribute') return
                                const next = table[attr.name.name as string]
                                if (next) attr.name.name = next.prop
                                if (next?.values) remapValue(attr, next.values)
                              })
                            })
                            ```

                            Run it with `npx jscodeshift -t codemods/v3-to-v4.ts src --parser=tsx`. I dry-ran it against the Northwind dashboard: 118 files changed, and a manual read of a 20-file sample showed no false positives.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "codemods/v3-to-v4.ts", output: "created, 96 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "npx jscodeshift -t codemods/v3-to-v4.ts ../northwind-analytics/src --dry --parser=tsx", output: "118 changed, 0 errors")
                            ],
                            costUsd: 0.64,
                            inputTokens: 33500,
                            outputTokens: 2350,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Also add deprecation warnings in v3.9 so teams see it before upgrading.",
                            assistant: """
                            Added a `useDeprecatedProp` hook that fires a single `console.warn` per prop per session in development and is compiled out of production builds via a `process.env.NODE_ENV` check. The message names the component, the old prop, the new prop, and the codemod command so the fix is copy-pasteable.

                            It is deliberately not an error and not a runtime cost in prod — a design system that breaks a client demo to make a point about naming is not doing its job.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "src/internal/useDeprecatedProp.ts", output: "created, 34 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm build && grep -c useDeprecatedProp dist/index.js", output: "0")
                            ],
                            costUsd: 0.28,
                            inputTokens: 21900,
                            outputTokens: 870,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Cut the release.",
                            assistant: """
                            Published `@meridian/vale@3.9.0` with the deprecation warnings and `@meridian/vale@4.0.0-rc.1` on the `next` tag. The v4 changelog lists all nine components, the prop table, and the codemod invocation at the top rather than buried under the feature list.

                            I did not promote 4.0.0 to `latest` — the four consumer repos should land the codemod first so nobody picks it up accidentally.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "pnpm changeset version && pnpm publish -r --tag next", output: "2 packages published")
                            ],
                            costUsd: 0.14,
                            inputTokens: 15400,
                            outputTokens: 420,
                            model: "claude-haiku-4-5-20251001"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Storybook a11y addon flags every icon button",
                    daysAgo: 12.2,
                    turns: [
                        DemoContent.Turn(
                            user: "The a11y addon reports button-name violations on all 40 icon button stories, but the component does take an ariaLabel prop. What is going on?",
                            assistant: """
                            The prop exists but `IconButton.tsx` spreads it into the wrapper `span`, not the `button` — line 47 destructures `ariaLabel` and never forwards it. So every story renders an accessible-name-less button and the addon is correct.

                            Separately the stories themselves do not pass the prop at all, so even after fixing the forwarding you would get 40 violations for a different reason. Both need to change.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/components/IconButton/IconButton.tsx", output: "78 lines"),
                                DemoContent.ToolCall(name: "Grep", input: "ariaLabel in IconButton.stories.tsx", output: "0 matches")
                            ],
                            costUsd: 0.24,
                            inputTokens: 18900,
                            outputTokens: 610,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Fix the forwarding and make the prop required so this cannot regress.",
                            assistant: """
                            Forwarded to the `button` element as `aria-label` and made the prop required in the type. That surfaced 63 call sites across the monorepo that omit it — I did not want to break them silently, so the runtime still renders without a label and logs a development warning while the type error guides people to fix it.

                            For the 40 stories I wrote labels derived from the icon name rather than a generic placeholder, since `aria-label='button'` would pass the automated check while being useless to an actual screen reader user.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/components/IconButton/IconButton.tsx", output: "3 edits applied"),
                                DemoContent.ToolCall(name: "Edit", input: "src/components/IconButton/IconButton.stories.tsx", output: "40 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test:a11y -- IconButton", output: "0 violations across 40 stories")
                            ],
                            costUsd: 0.51,
                            inputTokens: 28700,
                            outputTokens: 1810,
                            model: "claude-opus-5-5"
                        )
                    ]
                )
            ]
        ),

        // MARK: - Digital asset pipeline

        DemoContent.Project(
            name: "asset-forge",
            colorHex: "#6C8E68",
            path: "/Users/avery/Work/meridian/asset-forge",
            sessions: [
                DemoContent.Session(
                    title: "Dedupe ingested assets by perceptual hash",
                    daysAgo: 2.2,
                    turns: [
                        DemoContent.Turn(
                            user: "Producers keep re-uploading the same photo at different sizes and the DAM treats each as a new asset. Can we dedupe on ingest?",
                            assistant: """
                            Content hashing will not help here since a resize changes every byte. Perceptual hashing will — a 64-bit dHash of a downscaled grayscale copy is stable across resizes, mild compression and small crops, and comparing by Hamming distance catches near-duplicates too.

                            The natural place is `internal/ingest/pipeline.go`, right after `decodeImage` and before the derivative fan-out. Storing the hash on the asset row lets us answer "is this already here" with an index lookup instead of a scan.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "internal/ingest/pipeline.go", output: "241 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "psql -c 'select count(*) from assets'", output: "184203")
                            ],
                            costUsd: 0.37,
                            inputTokens: 23100,
                            outputTokens: 1040,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "How do we do the Hamming lookup efficiently at 184k assets and growing?",
                            assistant: """
                            Split the 64-bit hash into four 16-bit bands and index each band separately. Two hashes within Hamming distance 3 must agree exactly on at least one band by pigeonhole, so a candidate set is four equality lookups, and you only compute the real distance on the handful that come back.

                            ```sql
                            CREATE INDEX assets_phash_b0 ON assets ((phash >> 48));
                            CREATE INDEX assets_phash_b1 ON assets (((phash >> 32) & 65535));
                            CREATE INDEX assets_phash_b2 ON assets (((phash >> 16) & 65535));
                            CREATE INDEX assets_phash_b3 ON assets ((phash & 65535));
                            ```

                            At this table size that is sub-millisecond, and it stays sub-millisecond into the low millions. A pgvector index would also work but it is a heavier dependency for a 64-bit integer problem.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "migrations/0042_phash_bands.sql", output: "created, 18 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "psql -f migrations/0042_phash_bands.sql", output: "CREATE INDEX x4 in 11.2s")
                            ],
                            costUsd: 0.49,
                            inputTokens: 27300,
                            outputTokens: 1560,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Implement it and backfill. What threshold?",
                            assistant: """
                            Implemented in `internal/ingest/phash.go` with the band lookup in `internal/store/assets.go`. I ran a calibration over 5,000 known pairs from the Ceres Athletic shoot: distance 0 to 4 caught every true duplicate with two false positives, both of which were genuinely near-identical frames from a burst.

                            I set the auto-merge threshold at 2 and the "flag for review" band at 3 to 6. Anything past that is treated as distinct. The backfill ran over the whole table in about nine minutes and found 11,402 duplicate groups, which is roughly 6% of the library.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "internal/ingest/phash.go", output: "created, 112 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "go test ./internal/ingest/... -run Phash", output: "ok 1.842s"),
                                DemoContent.ToolCall(name: "Bash", input: "go run ./cmd/backfill-phash --workers 8", output: "184203 assets, 11402 dup groups, 9m14s")
                            ],
                            costUsd: 0.77,
                            inputTokens: 38400,
                            outputTokens: 2720,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Do not auto-merge anything yet — just surface the groups in the review queue.",
                            assistant: """
                            Understood. I changed the ingest path to always write the group id and never merge, and added the groups to the existing review queue under a new `duplicate_candidates` source so producers can approve or reject in the UI they already use.

                            Nothing is destructive: rejecting a group writes a `not_duplicate` pair record that the matcher consults on future ingests, so a rejected pair stays rejected even if both files are re-uploaded.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "internal/ingest/pipeline.go", output: "2 edits applied"),
                                DemoContent.ToolCall(name: "Edit", input: "internal/review/queue.go", output: "1 edit applied")
                            ],
                            costUsd: 0.33,
                            inputTokens: 24800,
                            outputTokens: 1120,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Multipart uploads stall past 2GB",
                    daysAgo: 5.6,
                    turns: [
                        DemoContent.Turn(
                            user: "Video uploads over about 2GB hang forever with no error. Smaller files are fine.",
                            assistant: """
                            `internal/storage/multipart.go` computes the part count as `int32(size / partSize)` with a 5MB part size. At 2GB that is 400 parts, which is fine — but the progress accumulator on line 88 is also an `int32` counting bytes, and it overflows just past 2.1GB. The upload loop waits on `bytesSent >= total`, which becomes unreachable once the counter wraps negative.

                            So the transfer actually completes; the coordinator just never notices. That matches the symptom of a hang with no error and a fully populated bucket.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "internal/storage/multipart.go", output: "196 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "aws s3 ls s3://meridian-dam-ingest/staging/ --human-readable | tail -5", output: "4 objects, largest 3.4 GiB")
                            ],
                            costUsd: 0.42,
                            inputTokens: 25600,
                            outputTokens: 1180,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Change it to int64 and scale the part size so we do not hit the 10k part limit either.",
                            assistant: """
                            Both done. The counter is `atomic.Int64` now, and part size is derived rather than fixed:

                            ```go
                            func partSizeFor(total int64) int64 {
                                const minPart = 5 << 20
                                const maxParts = 10000
                                size := minPart
                                for total/size > maxParts {
                                    size *= 2
                                }
                                return size
                            }
                            ```

                            A 3.4GB file now uses 5MB parts and 680 of them; a 200GB master would step up to 40MB parts and stay under the limit. I also added a stall detector that fails the upload if no part completes within 90 seconds, so the next bug in this area produces an error instead of silence.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "internal/storage/multipart.go", output: "6 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "go test ./internal/storage/... -run Multipart -v", output: "ok 4.1s, 14 tests")
                            ],
                            costUsd: 0.58,
                            inputTokens: 30200,
                            outputTokens: 2040,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Can you add a test that would have caught the overflow without uploading 2GB?",
                            assistant: """
                            Added `TestProgressCounterLargeTotal` which drives the accumulator directly with synthetic part completions summing to 5GB and asserts the reported progress matches. It runs in 3ms and never touches the network.

                            The general lesson is that the counter was only ever exercised through a real upload, so its arithmetic was untested. Splitting `progressTracker` out of the uploader made it testable in isolation, which is most of the value here.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "internal/storage/progress_test.go", output: "created, 58 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "go test ./internal/storage/ -run Progress -count=1", output: "ok 0.003s")
                            ],
                            costUsd: 0.23,
                            inputTokens: 19400,
                            outputTokens: 720,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Generate AVIF derivatives alongside WebP",
                    daysAgo: 11.3,
                    turns: [
                        DemoContent.Turn(
                            user: "Client sites want AVIF. What does adding it cost us in the derivative pipeline?",
                            assistant: """
                            Encode time, mostly. On a sample of 200 assets, libaom at speed 6 averages 1.9s per 2000px derivative versus 0.21s for WebP — about nine times slower. With four derivative sizes per asset that turns a 1-second job into an 8-second one, and the ingest queue currently assumes sub-second work per item.

                            File size is the payoff: median 38% smaller than the equivalent WebP at matched SSIM. For a campaign site serving a few hundred images that is a real bandwidth and LCP win.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "go run ./cmd/bench-encode --format avif,webp --n 200", output: "avif 1.91s avg, webp 0.21s avg, avif -38% bytes")
                            ],
                            costUsd: 0.35,
                            inputTokens: 22700,
                            outputTokens: 890,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Then do not block ingest on it. Can we generate AVIF lazily?",
                            assistant: """
                            That is the right call. I split the derivative work into two queues: `derivatives.fast` produces JPEG and WebP synchronously on ingest, and `derivatives.slow` picks up AVIF out of band. The delivery handler in `internal/http/assets.go` falls back to WebP when the AVIF variant is not ready yet, so a page never waits on the slow queue.

                            The content negotiation stays honest — we only advertise AVIF in the `Accept` match if the row exists. No 404s, no half-rendered pictures.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "internal/queue/topics.go", output: "1 edit applied"),
                                DemoContent.ToolCall(name: "Edit", input: "internal/http/assets.go", output: "3 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "go build ./... && go vet ./...", output: "clean")
                            ],
                            costUsd: 0.61,
                            inputTokens: 31800,
                            outputTokens: 2180,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "What speed setting should the slow queue use?",
                            assistant: """
                            Speed 4. Going from 6 to 4 costs about 2.4x encode time but picks up another 9% size reduction, and since nothing is waiting on the result the only cost is worker hours. Below speed 4 the returns fall off sharply — speed 2 was 6x slower for another 2%.

                            I set it in `internal/derive/avif.go` as a named constant with the benchmark numbers in a comment above it, so the next person to touch it knows why it is 4 and not 6.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "go run ./cmd/bench-encode --format avif --speeds 2,4,6,8", output: "s8 0.9s/-24%  s6 1.9s/-38%  s4 4.6s/-47%  s2 27s/-49%")
                            ],
                            costUsd: 0.19,
                            inputTokens: 17600,
                            outputTokens: 560,
                            model: "claude-haiku-4-5-20251001"
                        )
                    ]
                )
            ]
        ),

        // MARK: - Client analytics dashboard

        DemoContent.Project(
            name: "northwind-analytics",
            colorHex: "#8B6BB1",
            path: "/Users/avery/Work/meridian/northwind-analytics",
            sessions: [
                DemoContent.Session(
                    title: "Campaign rollup times out on 90-day windows",
                    daysAgo: 1.1,
                    turns: [
                        DemoContent.Turn(
                            user: "The Northwind Bank campaign rollup times out at 30s whenever someone picks a 90-day range. 30-day is instant.",
                            assistant: """
                            The query in `src/server/queries/campaignRollup.sql` joins `impressions` to `creatives` and then aggregates, so it materializes one row per impression before grouping — about 240 million rows at 90 days. Postgres switches from an index scan to a sequential scan somewhere past 45 days, which is where the cliff is.

                            The join is only there to pull `creative_name`, which is one string per creative. Aggregating first and joining the 340-row creative table afterwards changes the shape of the problem entirely.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/server/queries/campaignRollup.sql", output: "44 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "psql -c 'explain analyze ...campaignRollup 90d'", output: "Seq Scan on impressions, 241M rows, aborted at 30s")
                            ],
                            costUsd: 0.46,
                            inputTokens: 26900,
                            outputTokens: 1290,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Rewrite it.",
                            assistant: """
                            Restructured as aggregate-then-join:

                            ```sql
                            WITH agg AS (
                              SELECT creative_id,
                                     date_trunc('day', occurred_at) AS day,
                                     count(*) AS impressions,
                                     count(*) FILTER (WHERE clicked) AS clicks,
                                     sum(cost_micros) AS cost_micros
                              FROM impressions
                              WHERE campaign_id = $1
                                AND occurred_at >= $2 AND occurred_at < $3
                              GROUP BY 1, 2
                            )
                            SELECT c.name AS creative_name, agg.*
                            FROM agg JOIN creatives c ON c.id = agg.creative_id
                            ORDER BY agg.day, c.name;
                            ```

                            90 days now runs in 1.4s cold and 320ms warm. The planner keeps the index scan because the filter is entirely on `impressions` before anything else happens.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/server/queries/campaignRollup.sql", output: "rewritten, 31 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "psql -c 'explain analyze ...campaignRollup 90d'", output: "Index Scan, 1.41s total")
                            ],
                            costUsd: 0.59,
                            inputTokens: 29800,
                            outputTokens: 2110,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Is 1.4s cold going to be a problem when they pull a full year for the annual review?",
                            assistant: """
                            Probably, yes — it scales close to linearly, so 365 days lands around 5 to 6 seconds. The fix is a daily rollup table rather than a faster query: `impressions_daily` keyed on (campaign_id, creative_id, day) refreshed by the existing nightly job.

                            That turns any window into a scan of at most a few hundred thousand rows. I would keep the live query for today-and-yesterday and read the rollup for anything older, which is a small union in the same file.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "psql -c 'select pg_size_pretty(pg_total_relation_size(...))'", output: "impressions 412 GB"),
                                DemoContent.ToolCall(name: "Grep", input: "nightly rollup job definition", output: "src/jobs/nightly.ts:18")
                            ],
                            costUsd: 0.27,
                            inputTokens: 21400,
                            outputTokens: 760,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Build the rollup table and the union. Annual review is in two weeks.",
                            assistant: """
                            Added `migrations/0031_impressions_daily.sql`, the refresh step in `src/jobs/nightly.ts`, and the union in `campaignRollup.sql` with a `LIVE_WINDOW_DAYS = 2` boundary constant shared between the SQL builder and the job so the two can never disagree about the seam.

                            Backfilled 18 months in 41 minutes. A full-year query is now 210ms warm. One caveat: late-arriving impressions older than two days will not be reflected until the next nightly run, so I added a `refreshDay(day)` helper the ops team can call for corrections.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "migrations/0031_impressions_daily.sql", output: "created, 36 lines"),
                                DemoContent.ToolCall(name: "Edit", input: "src/jobs/nightly.ts", output: "2 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm tsx scripts/backfill-daily.ts --from 2025-03-01", output: "548 days, 41m12s"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test -- rollup", output: "23 passed")
                            ],
                            costUsd: 0.88,
                            inputTokens: 43600,
                            outputTokens: 3140,
                            model: "claude-opus-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Add cohort retention chart",
                    daysAgo: 6.8,
                    turns: [
                        DemoContent.Turn(
                            user: "Northwind wants a cohort retention triangle for people who came in through the campaign. What data do we already have?",
                            assistant: """
                            Enough. `visitors` has `first_seen_at` and `acquisition_campaign_id`, and `sessions` has `visitor_id` and `started_at`, which is all a weekly cohort triangle needs. There is no purchase event in our warehouse, so retention here means "returned to the site", not "still a customer" — worth labeling clearly on the chart so the client does not read it as revenue retention.

                            Cohorts by week rather than month: the campaign only ran nine weeks, so monthly buckets would give you three rows and hide everything interesting.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "psql -c '\\d visitors'", output: "12 columns incl. first_seen_at, acquisition_campaign_id"),
                                DemoContent.ToolCall(name: "Bash", input: "psql -c 'select min(started_at), max(started_at) from sessions'", output: "2025-06-02 .. 2026-08-31")
                            ],
                            costUsd: 0.32,
                            inputTokens: 22300,
                            outputTokens: 940,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Write the query.",
                            assistant: """
                            ```sql
                            WITH cohorts AS (
                              SELECT id AS visitor_id,
                                     date_trunc('week', first_seen_at) AS cohort_week
                              FROM visitors
                              WHERE acquisition_campaign_id = $1
                            ),
                            activity AS (
                              SELECT c.cohort_week,
                                     floor(extract(epoch FROM s.started_at - c.cohort_week) / 604800)::int AS week_offset,
                                     count(DISTINCT s.visitor_id) AS actives
                              FROM cohorts c
                              JOIN sessions s ON s.visitor_id = c.visitor_id
                              GROUP BY 1, 2
                            )
                            SELECT cohort_week, week_offset, actives,
                                   actives::float / first_value(actives)
                                     OVER (PARTITION BY cohort_week ORDER BY week_offset) AS retention
                            FROM activity ORDER BY 1, 2;
                            ```

                            The window function gives you the ratio without a self-join. It runs in 640ms over the campaign's 84,000 visitors.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "src/server/queries/cohortRetention.sql", output: "created, 27 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "psql -f src/server/queries/cohortRetention.sql -v campaign=nw-2026-spring", output: "9 cohorts x up to 14 offsets, 640ms")
                            ],
                            costUsd: 0.57,
                            inputTokens: 28100,
                            outputTokens: 2260,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "For the chart, is a heatmap triangle the right form or should it be lines?",
                            assistant: """
                            Triangle heatmap for the dashboard, lines for the deck. The heatmap makes the "which cohort was better" comparison immediate and handles the ragged right edge naturally, since later cohorts genuinely have fewer observed weeks.

                            One thing to get right: use a single-hue sequential ramp, not a red-to-green diverging one. Retention has no meaningful midpoint, and diverging palettes invent a "good versus bad" threshold that is not in the data. I used the `--vale-color-accent` ramp so it matches the rest of the dashboard.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "src/components/charts/CohortTriangle.tsx", output: "created, 148 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test -- CohortTriangle", output: "11 passed")
                            ],
                            costUsd: 0.64,
                            inputTokens: 33200,
                            outputTokens: 2380,
                            model: "claude-opus-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Timezone drift in daily spend aggregates",
                    daysAgo: 14.5,
                    turns: [
                        DemoContent.Turn(
                            user: "Daily spend in our dashboard is consistently off by a few percent from what the media team reports. Always slightly low on Mondays.",
                            assistant: """
                            We bucket by UTC day, the media platform reports in the account timezone, which for Northwind is America/Toronto. That shifts the boundary by 4 or 5 hours depending on daylight saving, so late-evening Sunday spend lands in our Monday and vice versa.

                            The Monday-specific pattern fits: weekend evening delivery is heavier, so the misattributed slice is larger at that boundary. The totals over a full week should match, which is a quick way to confirm.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Grep", input: "date_trunc('day' across src/server/queries", output: "14 matches in 8 files"),
                                DemoContent.ToolCall(name: "Bash", input: "psql -c 'select sum(cost_micros) from impressions where occurred_at >= ...' # weekly", output: "matches platform report to 0.02%")
                            ],
                            costUsd: 0.29,
                            inputTokens: 20800,
                            outputTokens: 810,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Confirmed, weekly matches. Fix it properly — other clients are in other timezones.",
                            assistant: """
                            Added `reporting_timezone` to the `accounts` table and threaded it through the query builder so every `date_trunc` becomes `date_trunc('day', occurred_at AT TIME ZONE tz)`. All 14 call sites now go through `src/server/db/dayBucket.ts` rather than writing the expression inline, which is what let them drift apart in the first place.

                            Daylight saving is handled by Postgres correctly as long as we pass an IANA name and not a fixed offset, so I added a check constraint rejecting anything that does not look like `Region/City`.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "migrations/0029_reporting_timezone.sql", output: "created, 14 lines"),
                                DemoContent.ToolCall(name: "Write", input: "src/server/db/dayBucket.ts", output: "created, 22 lines"),
                                DemoContent.ToolCall(name: "Edit", input: "src/server/queries/*.sql", output: "14 edits across 8 files"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test -- timezone", output: "31 passed incl. DST boundary cases")
                            ],
                            costUsd: 0.74,
                            inputTokens: 37100,
                            outputTokens: 2650,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Add a DST test around the November transition specifically.",
                            assistant: """
                            Added two cases in `src/server/db/dayBucket.test.ts`: the November fall-back day, which has 25 hours in Toronto, and the March spring-forward day, which has 23. Both assert the bucket boundaries land on local midnight and that no impression is double-counted or dropped.

                            The 25-hour day was the one worth writing — a naive implementation that adds a fixed offset silently assigns one hour of spend to two different days.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test -- dayBucket", output: "8 passed, 0 failed")
                            ],
                            costUsd: 0.16,
                            inputTokens: 16800,
                            outputTokens: 490,
                            model: "claude-haiku-4-5-20251001"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "CSV export for the media planner view",
                    daysAgo: 21.0,
                    turns: [
                        DemoContent.Turn(
                            user: "Planners want to export the media plan grid to CSV. It can be 40k rows. What is the least awful way to do this?",
                            assistant: """
                            Stream it. Building a 40k-row string in memory and returning it works but spikes the Node heap and blocks the event loop for a second or two. A `ReadableStream` that yields rows as the cursor produces them keeps memory flat and starts the download immediately.

                            In `src/server/routes/export.ts` I would use a Postgres cursor with `pg-query-stream`, pipe it through a small CSV transform, and set `Content-Disposition: attachment`. The browser shows progress rather than hanging on a blank tab.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/server/routes/export.ts", output: "31 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "psql -c 'select count(*) from media_plan_lines where account_id = 7'", output: "38914")
                            ],
                            costUsd: 0.33,
                            inputTokens: 21600,
                            outputTokens: 900,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Do that. Watch out for commas in creative names.",
                            assistant: """
                            Handled — the transform quotes any field containing a comma, a double quote, or a newline, and doubles embedded quotes per RFC 4180. I did not hand-roll it; `csv-stringify` is already a transitive dependency and it gets the edge cases right.

                            One extra thing worth doing: I prefixed a UTF-8 BOM. Without it Excel on Windows mangles the accented creative names from the French market, which is exactly the kind of thing that comes back as a bug report from the client rather than from us.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/server/routes/export.ts", output: "rewritten, 74 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "curl -s localhost:3000/api/export/plan/7 | wc -l", output: "38915"),
                                DemoContent.ToolCall(name: "Bash", input: "curl -s localhost:3000/api/export/plan/7 | head -3", output: "id,flight,creative_name,...")
                            ],
                            costUsd: 0.41,
                            inputTokens: 25300,
                            outputTokens: 1420,
                            model: "claude-opus-5-5"
                        )
                    ]
                )
            ]
        ),

        // MARK: - CMS integration layer

        DemoContent.Project(
            name: "stellar-cms-bridge",
            colorHex: "#C9A227",
            path: "/Users/avery/Work/meridian/stellar-cms-bridge",
            sessions: [
                DemoContent.Session(
                    title: "Webhook replays creating duplicate entries",
                    daysAgo: 2.9,
                    turns: [
                        DemoContent.Turn(
                            user: "Stellar retries webhooks and we end up with duplicate content rows. We have an idempotency key but it does not seem to work.",
                            assistant: """
                            The key is there but the check is not atomic. `src/webhooks/handler.ts` does a `SELECT` for the delivery id, then an `INSERT` if nothing came back. Two retries arriving within the same second both see an empty result and both insert.

                            Stellar's retry policy is 1s, 5s, 25s, so the first two are well inside the race window. That is consistent with the duplicates you are seeing clustering in pairs rather than triples.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/webhooks/handler.ts", output: "134 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "psql -c 'select delivery_id, count(*) from webhook_log group by 1 having count(*) > 1 limit 5'", output: "23 rows, all count=2")
                            ],
                            costUsd: 0.36,
                            inputTokens: 23400,
                            outputTokens: 1050,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Fix with a unique constraint?",
                            assistant: """
                            Yes — a unique index on `delivery_id` plus an `INSERT ... ON CONFLICT DO NOTHING RETURNING id`. If nothing is returned, the delivery is a duplicate and we ack without processing:

                            ```ts
                            const { rows } = await db.query(
                              `INSERT INTO webhook_log (delivery_id, topic, payload)
                               VALUES ($1, $2, $3)
                               ON CONFLICT (delivery_id) DO NOTHING
                               RETURNING id`,
                              [deliveryId, topic, payload]
                            )
                            if (rows.length === 0) return reply.code(200).send({ deduped: true })
                            ```

                            The database is the only thing that can arbitrate this correctly, so pushing the decision down to it is both simpler and right. I also cleaned the 23 existing dupes, keeping the earliest row of each pair.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "migrations/0017_webhook_delivery_unique.sql", output: "created, 11 lines"),
                                DemoContent.ToolCall(name: "Edit", input: "src/webhooks/handler.ts", output: "2 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "psql -f migrations/0017_webhook_delivery_unique.sql", output: "CREATE UNIQUE INDEX, 23 rows deleted")
                            ],
                            costUsd: 0.53,
                            inputTokens: 28900,
                            outputTokens: 1870,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Add a load test so we know it holds.",
                            assistant: """
                            `test/load/webhook-replay.ts` fires 500 concurrent copies of the same delivery id through the real handler against a test database and asserts exactly one row lands and exactly one downstream job is enqueued.

                            It passes at 500 and at 2000. Before the fix it produced 47 duplicates at 500 concurrency, so the test genuinely reproduces the original bug — I checked by reverting the handler locally.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "test/load/webhook-replay.ts", output: "created, 66 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm tsx test/load/webhook-replay.ts --concurrency 2000", output: "1 row, 1 job, 0 duplicates")
                            ],
                            costUsd: 0.44,
                            inputTokens: 26200,
                            outputTokens: 1480,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Type-generate the content model from the CMS schema",
                    daysAgo: 8.4,
                    turns: [
                        DemoContent.Turn(
                            user: "Our content types are hand-written in TypeScript and constantly drift from what Stellar actually returns. Can we generate them?",
                            assistant: """
                            Stellar exposes the content model at `/v2/spaces/{id}/content_types`, which gives field ids, types, required flags and validations. That is enough to emit accurate interfaces, including the reference fields as discriminated unions.

                            I would generate into `src/generated/content.ts` with a header banning manual edits, and add a CI check that regenerates and fails if the file is dirty. Generation without that check just moves the drift somewhere less visible.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "curl -s $STELLAR_API/v2/spaces/$SPACE/content_types | jq '.items | length'", output: "24"),
                                DemoContent.ToolCall(name: "Read", input: "src/types/content.ts", output: "318 lines, hand-written")
                            ],
                            costUsd: 0.38,
                            inputTokens: 24700,
                            outputTokens: 1130,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Generate it and show me what the diff looks like against the hand-written types.",
                            assistant: """
                            Generated 24 interfaces. The diff found six real discrepancies:

                            - `Recipe.prepMinutes` is optional in Stellar, required in our types — this is the source of the undefined-is-not-a-number crash from last week.
                            - `Article.hero` can be an Image or a Video reference; we typed it as Image only.
                            - `Author.bio` is rich text, we had it as string.
                            - Three fields we still declare were deleted from the model in June.

                            The last group is why the build never caught the others — dead fields kept the file looking maintained.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "scripts/gen-content-types.ts", output: "created, 187 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm tsx scripts/gen-content-types.ts", output: "wrote src/generated/content.ts, 24 interfaces"),
                                DemoContent.ToolCall(name: "Bash", input: "diff <(...) src/types/content.ts | head -40", output: "6 semantic differences")
                            ],
                            costUsd: 0.69,
                            inputTokens: 35400,
                            outputTokens: 2510,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Switch everything over and fix the fallout.",
                            assistant: """
                            Switched the imports and TypeScript surfaced 41 errors, all of which were real. The bulk were unguarded `prepMinutes` reads, which I fixed with a `?? null` and an explicit "time not specified" render rather than defaulting to zero — a recipe that claims 0 minutes prep is worse than one that says nothing.

                            The `Article.hero` union needed a narrow at three render sites. I added a `isImageRef` type guard in `src/lib/content/guards.ts` instead of casting, so a future third variant produces an error rather than a silently wrong render.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "pnpm tsc --noEmit", output: "41 errors"),
                                DemoContent.ToolCall(name: "Edit", input: "src/lib/content/guards.ts", output: "created, 26 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm tsc --noEmit", output: "0 errors"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test", output: "186 passed")
                            ],
                            costUsd: 0.91,
                            inputTokens: 46200,
                            outputTokens: 3320,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Wire the CI check.",
                            assistant: """
                            Added a `content-types` job in `.github/workflows/ci.yml` that regenerates against the production space and runs `git diff --exit-code src/generated`. It uses a read-only Stellar token stored as a repo secret.

                            The failure message tells you to run `pnpm gen:content` and commit, rather than just reporting a dirty tree, because the person hitting this will usually be a front-end dev who has never run the generator.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: ".github/workflows/ci.yml", output: "1 job added"),
                                DemoContent.ToolCall(name: "Bash", input: "gh workflow run ci.yml --ref feat/gen-content-types", output: "queued")
                            ],
                            costUsd: 0.21,
                            inputTokens: 18300,
                            outputTokens: 640,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Draft previews leaking into the production cache",
                    daysAgo: 17.7,
                    turns: [
                        DemoContent.Turn(
                            user: "An unpublished draft showed up on the live Ceres Athletic site for about ten minutes. How is that even possible?",
                            assistant: """
                            The preview request path and the production path share the ISR cache. `src/lib/cms/fetch.ts` selects the draft API host when `?preview=1` is present, but the Next.js cache key is derived from the pathname only — so the first preview request populated the shared entry and every subsequent visitor got the draft until revalidation.

                            Ten minutes matches the `revalidate: 600` on that route exactly, which is the strongest evidence for this being the mechanism.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/lib/cms/fetch.ts", output: "97 lines"),
                                DemoContent.ToolCall(name: "Grep", input: "revalidate: in app/", output: "8 matches, one at 600")
                            ],
                            costUsd: 0.47,
                            inputTokens: 27800,
                            outputTokens: 1340,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "That is bad. What is the correct fix?",
                            assistant: """
                            Preview must never touch the shared cache at all. Two changes: set `cache: 'no-store'` on any fetch made in preview mode, and gate preview on Next's draft mode cookie rather than a query parameter, so it cannot be triggered by a shared URL.

                            ```ts
                            const preview = (await draftMode()).isEnabled
                            const res = await fetch(preview ? DRAFT_HOST + path : CDN_HOST + path, {
                              cache: preview ? 'no-store' : 'force-cache',
                              next: preview ? undefined : { revalidate: 600, tags: [tag] },
                            })
                            ```

                            The cookie also fixes a second problem you did not ask about: `?preview=1` was not authenticated, so anyone who guessed the parameter could read unpublished content.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/lib/cms/fetch.ts", output: "4 edits applied"),
                                DemoContent.ToolCall(name: "Write", input: "app/api/preview/route.ts", output: "created, 38 lines")
                            ],
                            costUsd: 0.66,
                            inputTokens: 32900,
                            outputTokens: 2280,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Add a regression test and purge the cache now.",
                            assistant: """
                            Purged all tags for the Ceres space and confirmed the live page is serving published content again. The test in `test/preview-isolation.test.ts` asserts that a preview fetch never sets a cache tag and that a subsequent anonymous request gets the published body.

                            I also added a runtime assertion that throws if a request carrying draft-mode credentials is about to be cached. It is redundant with the test, but this is a client-visible failure mode and one guard in each layer is proportionate here.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "curl -X POST $SITE/api/revalidate --data 'tag=ceres:*'", output: "purged 412 entries"),
                                DemoContent.ToolCall(name: "Write", input: "test/preview-isolation.test.ts", output: "created, 71 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test -- preview", output: "6 passed")
                            ],
                            costUsd: 0.49,
                            inputTokens: 27100,
                            outputTokens: 1610,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                )
            ]
        ),

        // MARK: - Pitch deck generator

        DemoContent.Project(
            name: "pitchsmith",
            colorHex: "#D4636F",
            path: "/Users/avery/Work/meridian/pitchsmith",
            sessions: [
                DemoContent.Session(
                    title: "Deck export drops custom fonts in PDF",
                    daysAgo: 3.7,
                    turns: [
                        DemoContent.Turn(
                            user: "PDF exports fall back to Helvetica for our brand fonts. On screen the deck looks right.",
                            assistant: """
                            The renderer loads fonts with a CSS `@font-face` pointing at a relative URL. Puppeteer's `page.pdf()` runs after `networkidle0`, but web fonts requested from within a stylesheet can still be in flight, and if they lose the race the layout falls back and gets frozen into the PDF.

                            Waiting on `document.fonts.ready` before calling `page.pdf()` is the reliable fix. `src/export/pdf.ts` currently waits on network idle only.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/export/pdf.ts", output: "121 lines"),
                                DemoContent.ToolCall(name: "Grep", input: "font-face in src/render/theme.css", output: "6 matches")
                            ],
                            costUsd: 0.31,
                            inputTokens: 21900,
                            outputTokens: 870,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Add the wait. Also can we embed the fonts as base64 so there is no network at all?",
                            assistant: """
                            Both done. `src/export/fonts.ts` inlines the six WOFF2 files as data URIs at build time, so the render page has zero font requests, and `pdf.ts` now awaits `document.fonts.ready` as a belt-and-braces guarantee:

                            ```ts
                            await page.evaluate(() => document.fonts.ready)
                            const buf = await page.pdf({ printBackground: true, preferCSSPageSize: true })
                            ```

                            The inlined CSS is 384KB, which is irrelevant for a headless render but would be a bad idea in the browser editor — so the inlining only applies to the export bundle, not the app bundle.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "src/export/fonts.ts", output: "created, 44 lines"),
                                DemoContent.ToolCall(name: "Edit", input: "src/export/pdf.ts", output: "3 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm tsx scripts/export-sample.ts && pdffonts out/sample.pdf", output: "6 embedded subsets, no Helvetica")
                            ],
                            costUsd: 0.58,
                            inputTokens: 30600,
                            outputTokens: 2090,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Are the fonts subsetted? Legal cares about what we redistribute.",
                            assistant: """
                            They are now — `pdffonts` shows six subsets rather than full faces, because Puppeteer subsets to used glyphs automatically when embedding. A 40-slide deck ends up around 180KB of font data instead of 1.4MB.

                            Worth flagging to legal anyway: subsetting reduces exposure but does not by itself grant redistribution rights. The licence file in `assets/fonts/LICENSE.txt` should be the thing they read, not my summary of it.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "pdffonts out/sample.pdf", output: "6 fonts, all Type 0 (subset)"),
                                DemoContent.ToolCall(name: "Bash", input: "ls -la assets/fonts/", output: "6 woff2, LICENSE.txt")
                            ],
                            costUsd: 0.13,
                            inputTokens: 15100,
                            outputTokens: 410,
                            model: "claude-haiku-4-5-20251001"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Auto-layout for three-up case study slides",
                    daysAgo: 10.1,
                    turns: [
                        DemoContent.Turn(
                            user: "Case study slides have three cards with wildly different copy lengths and they look ragged. Can the layout engine balance them?",
                            assistant: """
                            The cards are already flex children with `align-items: stretch`, so heights match — the raggedness is inside them, where a 30-word card and a 90-word card use the same type scale and leave very different amounts of white space.

                            Better approach: pick one type size for all three based on the longest card, then vertically center the shorter ones. `src/layout/fitText.ts` already has a binary-search fitter for headlines; extending it to solve across a group is a small change and gives you a consistent visual rhythm.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/layout/fitText.ts", output: "89 lines"),
                                DemoContent.ToolCall(name: "Read", input: "src/slides/CaseStudyThreeUp.tsx", output: "112 lines")
                            ],
                            costUsd: 0.35,
                            inputTokens: 23200,
                            outputTokens: 1010,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Implement the group fit.",
                            assistant: """
                            Added `fitTextGroup(elements, box)` which binary-searches a single font size such that every element fits, returning the largest size that satisfies all of them:

                            ```ts
                            export function fitTextGroup(els: HTMLElement[], max: number, min = 11) {
                              let lo = min, hi = max
                              while (hi - lo > 0.5) {
                                const mid = (lo + hi) / 2
                                els.forEach((el) => (el.style.fontSize = mid + 'px'))
                                const fits = els.every((el) => el.scrollHeight <= el.clientHeight)
                                fits ? (lo = mid) : (hi = mid)
                              }
                              els.forEach((el) => (el.style.fontSize = lo + 'px'))
                              return lo
                            }
                            ```

                            It converges in about 8 iterations. I capped the minimum at 11px so an overlong card produces a visible overflow the author must fix rather than silently shrinking to unreadable text.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/layout/fitText.ts", output: "1 function added"),
                                DemoContent.ToolCall(name: "Edit", input: "src/slides/CaseStudyThreeUp.tsx", output: "2 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test -- fitText", output: "17 passed")
                            ],
                            costUsd: 0.62,
                            inputTokens: 31400,
                            outputTokens: 2240,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Does this reflow cause layout thrash with 40 slides?",
                            assistant: """
                            It did — the fitter reads `scrollHeight` and writes `fontSize` in the same loop, which forces a synchronous reflow per iteration, times three cards, times the number of three-up slides. On a 40-slide deck that was 340ms of layout.

                            Batching the writes before the reads within each iteration cuts it to 90ms, and running the fit inside a `requestIdleCallback` when the editor is idle means the user never sees it. In the export path it stays synchronous, which is correct — there is nothing to be responsive to in a headless render.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "pnpm tsx scripts/profile-layout.ts --slides 40", output: "before 340ms, after 90ms")
                            ],
                            costUsd: 0.26,
                            inputTokens: 20400,
                            outputTokens: 780,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Pull a brand palette from an uploaded logo",
                    daysAgo: 19.4,
                    turns: [
                        DemoContent.Turn(
                            user: "New business wants to drop a prospect logo in and get a deck themed to it. How do we extract a usable palette?",
                            assistant: """
                            K-means in LAB space over the logo pixels, with two adjustments that matter more than the clustering itself. First, drop near-white and near-transparent pixels or every logo returns white as its dominant color. Second, weight by saturation so a large flat background does not outrank a small vivid mark.

                            Then map the clusters to roles rather than just dumping five swatches: the most saturated becomes accent, the darkest becomes ink, and we synthesize surfaces from the accent hue at low chroma so the deck stays readable regardless of what the logo contains.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/theme/extract.ts", output: "18 lines, stub"),
                                DemoContent.ToolCall(name: "Bash", input: "ls fixtures/logos/", output: "24 png/svg samples")
                            ],
                            costUsd: 0.4,
                            inputTokens: 24900,
                            outputTokens: 1190,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Build it and run it over the fixtures so I can eyeball the results.",
                            assistant: """
                            Implemented in `src/theme/extract.ts` and generated a contact sheet at `out/palette-sheet.html` showing each logo next to its derived palette and a sample slide.

                            21 of the 24 look right. The three failures are all monochrome logos where there is no accent to find — the extractor currently returns a gray accent, which produces a lifeless deck. For those I would fall back to the Meridian house accent and let the user override, rather than inventing a color the brand does not own.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "src/theme/extract.ts", output: "rewritten, 164 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm tsx scripts/palette-sheet.ts fixtures/logos/*", output: "24 palettes, wrote out/palette-sheet.html"),
                                DemoContent.ToolCall(name: "Bash", input: "open out/palette-sheet.html", output: "")
                            ],
                            costUsd: 0.79,
                            inputTokens: 38900,
                            outputTokens: 2830,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Agreed on the fallback. Also make sure the generated palette always passes contrast on body text.",
                            assistant: """
                            Added a post-processing pass that checks ink-on-surface and accent-on-surface, and darkens or lightens in LAB until both clear 4.5:1 for text and 3:1 for large text and UI. The adjustment moves lightness only, so the hue the client recognizes is preserved.

                            Across the 24 fixtures, 9 palettes needed an adjustment and the largest shift was 12 lightness units, which is not noticeable side by side. The extractor now returns the contrast ratios alongside the colors so the UI can show a small compliance badge in the theme picker.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/theme/extract.ts", output: "1 function added"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm tsx scripts/palette-sheet.ts --report-contrast", output: "24/24 pass, 9 adjusted"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test -- theme", output: "34 passed")
                            ],
                            costUsd: 0.56,
                            inputTokens: 29700,
                            outputTokens: 1930,
                            model: "claude-opus-5-5"
                        )
                    ]
                )
            ]
        ),

        // MARK: - Email template builder

        DemoContent.Project(
            name: "envelope-studio",
            colorHex: "#4FA3A5",
            path: "/Users/avery/Work/meridian/envelope-studio",
            sessions: [
                DemoContent.Session(
                    title: "Outlook 2016 collapses the two-column layout",
                    daysAgo: 4.9,
                    turns: [
                        DemoContent.Turn(
                            user: "The Halcyon newsletter stacks correctly everywhere except Outlook 2016 desktop, where the two columns overlap. Litmus screenshots attached in the ticket.",
                            assistant: """
                            Outlook 2007 through 2019 use the Word rendering engine, which ignores `max-width` on table cells and does not support `display: inline-block` for the column pattern we emit in `src/blocks/TwoColumn.tsx`.

                            The reliable pattern is a ghost table wrapped in MSO conditional comments: real `td` elements for Word, and the fluid divs for everyone else. Both are in the markup; each client only ever sees one of them.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/blocks/TwoColumn.tsx", output: "96 lines"),
                                DemoContent.ToolCall(name: "Grep", input: "mso conditional in src/blocks", output: "2 matches in 1 file")
                            ],
                            costUsd: 0.33,
                            inputTokens: 22600,
                            outputTokens: 950,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Add the ghost table. Keep the fluid behaviour on real clients.",
                            assistant: """
                            Done. The block now emits this around the columns:

                            ```html
                            <!--[if mso]><table role="presentation" width="600"><tr><td width="290" valign="top"><![endif]-->
                            <div class="col">...</div>
                            <!--[if mso]></td><td width="290" valign="top"><![endif]-->
                            <div class="col">...</div>
                            <!--[if mso]></td></tr></table><![endif]-->
                            ```

                            The `.col` rule keeps `display: inline-block; width: 100%; max-width: 290px` so modern clients still reflow to a single column under 600px. Outlook never sees that rule because Word ignores the embedded stylesheet for layout anyway.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/blocks/TwoColumn.tsx", output: "4 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm build:templates && pnpm litmus:submit halcyon-newsletter", output: "submitted, 42 clients")
                            ],
                            costUsd: 0.51,
                            inputTokens: 28400,
                            outputTokens: 1720,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Litmus is back — 41 of 42 pass. Gmail on Android shows a 2px gap between columns.",
                            assistant: """
                            That is the whitespace between the two `div` elements being rendered as a text space, since `inline-block` respects inter-element whitespace. The classic fixes are removing the newline between them or setting `font-size: 0` on the container.

                            I used `font-size: 0` on the wrapper and reset it to `16px` on `.col`, because the emitter formats the HTML and stripping newlines would fight the formatter forever. Resubmitted and all 42 pass.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/blocks/TwoColumn.tsx", output: "2 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm litmus:submit halcyon-newsletter", output: "42/42 pass")
                            ],
                            costUsd: 0.24,
                            inputTokens: 19800,
                            outputTokens: 690,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Great. Add the ghost table pattern to the three-column and sidebar blocks too.",
                            assistant: """
                            Applied to `ThreeColumn.tsx` and `SidebarLeft.tsx`. Both had the same latent bug; nobody had reported it because those blocks are newer and had not shipped to an Outlook-heavy list yet.

                            I pulled the conditional markup into `src/blocks/mso.ts` as `msoOpen(widths)` and `msoClose()` helpers — three call sites with fiddly, easy-to-mistype comment syntax is past the point where duplication is the safer option.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "src/blocks/mso.ts", output: "created, 31 lines"),
                                DemoContent.ToolCall(name: "Edit", input: "src/blocks/ThreeColumn.tsx", output: "3 edits applied"),
                                DemoContent.ToolCall(name: "Edit", input: "src/blocks/SidebarLeft.tsx", output: "3 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test -- blocks", output: "58 passed")
                            ],
                            costUsd: 0.6,
                            inputTokens: 31900,
                            outputTokens: 2160,
                            model: "claude-opus-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Inline critical CSS at build time",
                    daysAgo: 13.0,
                    turns: [
                        DemoContent.Turn(
                            user: "We hand-write inline styles on every element. Can we author in a stylesheet and inline at build?",
                            assistant: """
                            Yes — `juice` does exactly this and it is the tool the ecosystem has settled on. You author normal CSS in `src/styles/email.css`, and the build step walks the emitted HTML, resolves specificity, and writes the computed declarations onto each element's `style` attribute.

                            Two things it will not inline, correctly: media queries and pseudo-classes. Those need to stay in a `<style>` block in the head, which `juice` leaves alone via `preserveMediaQueries`. Clients that strip the head lose responsive behaviour, which is the accepted tradeoff.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Grep", input: "style= across src/blocks", output: "284 matches in 19 files"),
                                DemoContent.ToolCall(name: "Bash", input: "cat package.json | jq .dependencies", output: "juice not present")
                            ],
                            costUsd: 0.3,
                            inputTokens: 21300,
                            outputTokens: 880,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Set it up and migrate the button and hero blocks as a trial.",
                            assistant: """
                            Added the inline step to `scripts/build-templates.ts` and moved the button and hero styles into `email.css` under `.es-button` and `.es-hero` classes. Output diff is byte-identical for the hero and differs on the button only in declaration order, which no client cares about.

                            One gotcha found in passing: `juice` drops `!important` from inlined declarations by default, and the button relied on it to beat a Gmail link-color override. I enabled `preserveImportant` and added a test asserting the rendered button keeps its color under a simulated Gmail restyle.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "scripts/build-templates.ts", output: "2 edits applied"),
                                DemoContent.ToolCall(name: "Write", input: "src/styles/email.css", output: "created, 118 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm build:templates && node scripts/diff-output.mjs", output: "hero identical, button reordered only")
                            ],
                            costUsd: 0.54,
                            inputTokens: 29200,
                            outputTokens: 1840,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Migrate the remaining 17 blocks.",
                            assistant: """
                            All migrated. `src/blocks` went from 284 inline style attributes to 11 — the survivors are all dynamic, driven by template variables like a per-campaign background color, and those genuinely belong inline.

                            The stylesheet is 118 lines and readable, which is the real win: changing the brand link color used to be a 19-file search and replace and is now one declaration. Litmus run is clean across all 42 clients.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "grep -rc 'style=' src/blocks | awk -F: '{s+=$2} END {print s}'", output: "11"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm litmus:submit --all", output: "6 templates, 42 clients, 0 failures")
                            ],
                            costUsd: 0.71,
                            inputTokens: 36400,
                            outputTokens: 2470,
                            model: "claude-opus-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Dark mode color swaps for Apple Mail",
                    daysAgo: 23.6,
                    turns: [
                        DemoContent.Turn(
                            user: "Apple Mail dark mode inverts our light backgrounds and the logo ends up unreadable. Can we control that?",
                            assistant: """
                            Partially. Apple Mail and iOS Mail respect `prefers-color-scheme` if you declare `color-scheme: light dark` in a `<style>` block, so you can supply intentional dark values rather than accepting the automatic inversion. Outlook.com and Gmail do their own thing regardless.

                            For the logo the answer is not CSS — supply a light-on-dark variant and swap it with a media query, falling back to a version that reads on both backgrounds. Transparency alone does not help because the mark itself is dark ink.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/styles/email.css", output: "118 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "ls assets/logo/", output: "meridian-mark.png  meridian-mark@2x.png")
                            ],
                            costUsd: 0.28,
                            inputTokens: 20700,
                            outputTokens: 830,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Do it. Dark palette should be the Vale dark tokens, not something invented.",
                            assistant: """
                            Pulled the 22 dark overrides from `@meridian/vale` at build time so the email dark palette cannot drift from the product one. The generated block looks like this:

                            ```css
                            :root { color-scheme: light dark; supported-color-schemes: light dark; }

                            @media (prefers-color-scheme: dark) {
                              .es-surface { background-color: #14181D !important; }
                              .es-ink     { color: #E8ECF1 !important; }
                              .es-logo-light { display: none !important; }
                              .es-logo-dark  { display: block !important; }
                            }
                            ```

                            The logo swap uses two `img` elements rather than a background image, because Gmail strips background images on `div` elements and you would get no mark at all there.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "scripts/build-templates.ts", output: "1 edit applied"),
                                DemoContent.ToolCall(name: "Write", input: "assets/logo/meridian-mark-dark.png", output: "created"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm build:templates", output: "6 templates, dark block 41 lines")
                            ],
                            costUsd: 0.63,
                            inputTokens: 32800,
                            outputTokens: 2210,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "How do we test this without owning every device?",
                            assistant: """
                            Litmus has dark-mode variants for Apple Mail macOS, iOS Mail, Outlook.com and Gmail Android, which covers the clients where dark mode actually changes rendering. I added `--dark` to the submit script so every run captures both.

                            Beyond that I added a purely local check: `scripts/check-dark-contrast.mjs` parses the built HTML, resolves the dark overrides, and asserts every text-on-surface pair clears 4.5:1. It will not catch a client doing something exotic, but it catches the mistake we are actually likely to make, which is adding a light-mode color and forgetting the dark counterpart.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "scripts/check-dark-contrast.mjs", output: "created, 84 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "node scripts/check-dark-contrast.mjs dist/*.html", output: "6 templates, 38 pairs, 0 failures"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm litmus:submit --all --dark", output: "12 runs queued")
                            ],
                            costUsd: 0.45,
                            inputTokens: 26800,
                            outputTokens: 1560,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                )
            ]
        ),

        // MARK: - Media mix model

        DemoContent.Project(
            name: "mediamix",
            colorHex: "#A0572E",
            path: "/Users/avery/Work/meridian/mediamix",
            sessions: [
                DemoContent.Session(
                    title: "Adstock decay is overfitting Q4",
                    daysAgo: 5.1,
                    turns: [
                        DemoContent.Turn(
                            user: "The model gives TV an adstock half-life of 11 weeks, which nobody believes. It looks like it is absorbing the Q4 seasonal lift.",
                            assistant: """
                            Almost certainly. In `mmm/transforms.py` the geometric adstock decay is a free parameter with a uniform prior over [0, 1), and there is no seasonality term in the design matrix. A long decay is the cheapest way for the model to explain a smooth Q4 hump, so it takes it.

                            Two fixes, and I would do both: add Fourier seasonality terms so the seasonal shape has somewhere legitimate to live, and put an informative Beta prior on the decay reflecting what we actually believe about TV carryover, which is 2 to 4 weeks.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "mmm/transforms.py", output: "142 lines"),
                                DemoContent.ToolCall(name: "Read", input: "mmm/model.py", output: "218 lines"),
                                DemoContent.ToolCall(name: "Grep", input: "fourier|seasonal in mmm/", output: "0 matches")
                            ],
                            costUsd: 0.52,
                            inputTokens: 29600,
                            outputTokens: 1470,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Add both and refit.",
                            assistant: """
                            Added annual and semiannual Fourier pairs (4 terms) and switched the decay prior:

                            ```python
                            decay = numpyro.sample(
                                "decay",
                                dist.Beta(concentration1=2.0, concentration0=5.0).expand([n_channels]),
                            )
                            seasonality = fourier_terms(week_of_year, n_harmonics=2)
                            mu = intercept + adstocked @ beta + seasonality @ gamma
                            ```

                            After refit, TV half-life comes down to 3.2 weeks with an 80% interval of 2.1 to 4.6, and the seasonal term picks up the Q4 lift. Out-of-sample MAPE on the held-out 2025 Q4 improved from 14.1% to 8.7%, so this is not just a more plausible story — it predicts better.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "mmm/transforms.py", output: "2 edits applied"),
                                DemoContent.ToolCall(name: "Edit", input: "mmm/model.py", output: "3 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "python -m mmm.fit --config configs/halcyon.yaml", output: "1000 warmup, 1000 samples, 6m41s"),
                                DemoContent.ToolCall(name: "Bash", input: "python -m mmm.evaluate --holdout 2025Q4", output: "MAPE 8.7% (was 14.1%)")
                            ],
                            costUsd: 0.86,
                            inputTokens: 41800,
                            outputTokens: 3040,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "What do the diagnostics look like? I do not want to present something that has not converged.",
                            assistant: """
                            Clean. All r-hat values are at or below 1.01, minimum bulk ESS is 1,840 across 2,000 draws, and there are zero divergent transitions. The trace plots for the decay parameters mix well and the four chains sit on top of each other.

                            One thing to mention in the readout: the paid search and organic search coefficients are correlated at 0.62 in the posterior, which is expected given they move together, but it means the split between them is less certain than either total. I would present their combined contribution as the headline and the split as a secondary chart with intervals shown.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "python -m mmm.diagnostics --run latest", output: "max r-hat 1.01, min ESS 1840, 0 divergences"),
                                DemoContent.ToolCall(name: "Bash", input: "python -m mmm.plots --trace --out out/trace.png", output: "wrote out/trace.png")
                            ],
                            costUsd: 0.38,
                            inputTokens: 25100,
                            outputTokens: 1180,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Speed up the Bayesian fit",
                    daysAgo: 15.8,
                    turns: [
                        DemoContent.Turn(
                            user: "A full fit takes 40 minutes which makes iterating painful. Where is the time going?",
                            assistant: """
                            Almost all of it is in the adstock transform. `mmm/transforms.py` implements the geometric decay as a Python loop over 156 weeks, which JAX has to unroll into 156 sequential operations per channel per sample — that is the whole cost.

                            Rewriting it as a `lax.scan` collapses it into one traced loop and lets XLA fuse it. That change alone should account for most of the 40 minutes.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "python -m mmm.fit --profile --config configs/halcyon.yaml", output: "adstock 87% of trace time"),
                                DemoContent.ToolCall(name: "Read", input: "mmm/transforms.py", output: "142 lines")
                            ],
                            costUsd: 0.34,
                            inputTokens: 22900,
                            outputTokens: 940,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Rewrite it with scan.",
                            assistant: """
                            ```python
                            def geometric_adstock(x, decay, max_lag=12):
                                def step(carry, x_t):
                                    carry = x_t + decay * carry
                                    return carry, carry
                                _, out = lax.scan(step, jnp.zeros(x.shape[1:]), x)
                                return out
                            ```

                            Fit time drops from 40 minutes to 4 minutes 10 seconds on the same hardware, and the posterior means agree with the old implementation to five decimal places — I asserted that in `tests/test_transforms.py` against the loop version, which I kept as a reference implementation rather than deleting.

                            Keeping the slow version as a test oracle is worth the 20 lines. It is the only way to know a future optimization did not change the math.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "mmm/transforms.py", output: "rewritten, 61 lines"),
                                DemoContent.ToolCall(name: "Write", input: "tests/test_transforms.py", output: "created, 48 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pytest tests/test_transforms.py -q", output: "7 passed in 3.1s"),
                                DemoContent.ToolCall(name: "Bash", input: "python -m mmm.fit --config configs/halcyon.yaml", output: "4m10s")
                            ],
                            costUsd: 0.83,
                            inputTokens: 39400,
                            outputTokens: 2910,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Can we go further with GPU?",
                            assistant: """
                            You could, but I would not bother. At 4 minutes the bottleneck is now you reading the output, not the machine, and the model is small enough that GPU transfer overhead eats a chunk of the win — I would guess 90 seconds at best.

                            The better next investment is caching. `mmm/cache.py` could key fits on a hash of the config and the input data so re-running an unchanged config is instant, which is what actually happens most of the time when you are iterating on charts rather than on the model.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "python -c 'import jax; print(jax.devices())'", output: "[CpuDevice(id=0)]")
                            ],
                            costUsd: 0.17,
                            inputTokens: 17200,
                            outputTokens: 530,
                            model: "claude-haiku-4-5-20251001"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Backfill 2024 spend from the finance export",
                    daysAgo: 26.2,
                    turns: [
                        DemoContent.Turn(
                            user: "Finance sent 2024 spend as a 900-row XLSX with merged cells and a header row per quarter. Can you get it into the model input format?",
                            assistant: """
                            Yes, but I want to be explicit about the judgement calls before writing anything to the warehouse. The file has four repeated header rows, merged cells for the channel name spanning each channel's rows, and 31 cells containing text like "see note 4" where a number belongs.

                            My plan: drop repeated headers by matching the header signature, forward-fill the merged channel column, and route the 31 non-numeric cells to a rejects CSV rather than coercing them to zero. Silently zeroing spend would bias every coefficient downward and nobody would ever notice.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "python -c \"import pandas as pd; d=pd.read_excel('data/finance-2024.xlsx'); print(d.shape)\"", output: "(904, 9)"),
                                DemoContent.ToolCall(name: "Bash", input: "python scripts/profile_xlsx.py data/finance-2024.xlsx", output: "4 header rows, 12 merged ranges, 31 non-numeric in spend")
                            ],
                            costUsd: 0.42,
                            inputTokens: 26400,
                            outputTokens: 1310,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "That is right. Write the importer.",
                            assistant: """
                            `scripts/import_finance.py` is in place. It produced 869 clean rows, 31 rejects and 4 dropped headers, which accounts for all 904.

                            The rejects file has the original row, the sheet coordinates, and the offending text so finance can resolve them directly. I did not attempt to interpret "see note 4" — the notes tab is free text and guessing at it would be worse than asking.

                            Channel names also needed mapping: finance uses "Television" and "Paid Social", the model uses "tv" and "social". That map lives in `configs/channel_aliases.yaml` rather than in the script, since it will need editing every time finance renames something.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "scripts/import_finance.py", output: "created, 128 lines"),
                                DemoContent.ToolCall(name: "Write", input: "configs/channel_aliases.yaml", output: "created, 14 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "python scripts/import_finance.py data/finance-2024.xlsx", output: "869 rows, 31 rejects, wrote out/spend_2024.parquet")
                            ],
                            costUsd: 0.68,
                            inputTokens: 34100,
                            outputTokens: 2380,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Sanity check the totals against what finance reported.",
                            assistant: """
                            Total imported spend is 12,418,220 against a reported 12,704,900 — a gap of 286,680, which is 2.3%. The 31 rejected cells are almost certainly the whole difference; their surrounding rows suggest they are production and talent fees rather than media.

                            I would not refit until those are resolved, because the gap is concentrated in Q3 rather than spread evenly, and that would distort the seasonal term specifically. I have written the reconciliation to `out/reconcile_2024.csv` broken out by quarter and channel.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "python scripts/reconcile.py --against data/finance-2024-summary.csv", output: "delta 286,680 (2.3%), 79% in Q3")
                            ],
                            costUsd: 0.25,
                            inputTokens: 20100,
                            outputTokens: 720,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                )
            ]
        ),

        // MARK: - Accessibility audit tool

        DemoContent.Project(
            name: "axe-sweep",
            colorHex: "#5B7DB1",
            path: "/Users/avery/Work/meridian/axe-sweep",
            sessions: [
                DemoContent.Session(
                    title: "Crawl authenticated pages with a stored session",
                    daysAgo: 6.1,
                    turns: [
                        DemoContent.Turn(
                            user: "The crawler only audits public pages. Half the Northwind dashboard is behind login. How do we get in without storing a password in the config?",
                            assistant: """
                            Playwright's storage state is the clean answer. You log in once interactively with `npx playwright codegen --save-storage=auth.json`, and the crawler loads that file to start every context already authenticated. No credentials in the repo, and the file is a cookie jar that expires on its own.

                            In `src/crawl/browser.ts` that is a single option on `browser.newContext({ storageState })`. The bigger design question is refresh — the session will expire and the crawl will silently start auditing the login page instead.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/crawl/browser.ts", output: "84 lines"),
                                DemoContent.ToolCall(name: "Read", input: "src/crawl/config.ts", output: "52 lines")
                            ],
                            costUsd: 0.36,
                            inputTokens: 23700,
                            outputTokens: 1040,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Good catch. How do we detect that?",
                            assistant: """
                            An assertion page. Before the crawl starts, hit one known authenticated URL and check for a selector that only exists when logged in — for Northwind that is `[data-testid='account-menu']`. If it is absent, fail the whole run with a clear message rather than producing a report full of login-page violations.

                            I put the selector in the site config rather than hardcoding it, since every client app is different. It defaults to failing loudly if unset, which is the right default for a tool whose output people act on.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/crawl/config.ts", output: "1 edit applied"),
                                DemoContent.ToolCall(name: "Edit", input: "src/crawl/run.ts", output: "2 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm sweep --site northwind --dry", output: "auth check passed, 214 URLs discovered")
                            ],
                            costUsd: 0.47,
                            inputTokens: 27400,
                            outputTokens: 1590,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Run the full sweep on Northwind.",
                            assistant: """
                            214 pages, 6 minutes 40 seconds, 1,284 violations across 41 distinct rules. The distribution is very lopsided: `color-contrast` accounts for 612 of them and almost all trace to two token values used in the muted text and the disabled button states.

                            Fixing those two tokens would close about 48% of the total findings. That is worth leading with, because a 1,284-item report handed to a product team gets ignored and a two-line fix does not.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "pnpm sweep --site northwind --out reports/northwind-2026-08-27.json", output: "214 pages, 1284 violations, 6m40s"),
                                DemoContent.ToolCall(name: "Bash", input: "jq '.violations | group_by(.id) | map({id: .[0].id, n: length}) | sort_by(-.n) | .[0:5]' reports/northwind-2026-08-27.json", output: "color-contrast 612, link-name 141, aria-required-attr 96, ...")
                            ],
                            costUsd: 0.55,
                            inputTokens: 30800,
                            outputTokens: 1780,
                            model: "claude-opus-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Roll up violations by WCAG criterion",
                    daysAgo: 18.3,
                    turns: [
                        DemoContent.Turn(
                            user: "Clients ask which WCAG criteria we fail, not which axe rules. Can we map between them?",
                            assistant: """
                            axe-core already tags every rule with its criteria — the `tags` array contains entries like `wcag143` and `wcag2aa`. So the mapping exists in the result payload; we just discard it in `src/report/aggregate.ts`.

                            Parsing those tags into a criterion number and level gives you the rollup directly. The only wrinkle is that some rules map to multiple criteria and some to none, so the totals across criteria will not equal the total violation count. That needs to be stated on the report or it reads as a bug.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Read", input: "src/report/aggregate.ts", output: "106 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "jq '[.violations[].tags] | flatten | unique' reports/northwind-2026-08-27.json", output: "31 tags incl. wcag143, wcag412, best-practice")
                            ],
                            costUsd: 0.32,
                            inputTokens: 22100,
                            outputTokens: 900,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Build the rollup with criterion names, not just numbers.",
                            assistant: """
                            Added `src/report/wcag.ts` with the 2.2 success criteria table — number, name, level and a one-line plain-language description for each. The aggregator now emits a `byCriterion` section alongside the existing `byRule`.

                            For Northwind that produces 14 failed criteria: 4 at level A, 8 at AA, 2 at AAA. Framing it that way changes the conversation, because "we fail four Level A criteria" is something a client legal team understands and "612 color-contrast violations" is not.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "src/report/wcag.ts", output: "created, 212 lines"),
                                DemoContent.ToolCall(name: "Edit", input: "src/report/aggregate.ts", output: "2 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm report reports/northwind-2026-08-27.json", output: "14 criteria failed: 4 A, 8 AA, 2 AAA")
                            ],
                            costUsd: 0.73,
                            inputTokens: 36900,
                            outputTokens: 2620,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Make the HTML report show that as the top-level summary.",
                            assistant: """
                            Restructured `src/report/html.ts` so the page opens with a criterion grid — one tile per failed criterion, sorted by level then by instance count, each linking down to the affected pages. Rule-level detail is still there, one level down.

                            I kept the palette to a single hue with varying lightness rather than red-amber-green. Conformance level is not a severity ordering, and coloring Level A red implies AAA failures do not matter, which is not the message we want in front of a client.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Edit", input: "src/report/html.ts", output: "rewritten, 248 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm report --html reports/northwind-2026-08-27.json", output: "wrote reports/northwind-2026-08-27.html"),
                                DemoContent.ToolCall(name: "Bash", input: "open reports/northwind-2026-08-27.html", output: "")
                            ],
                            costUsd: 0.6,
                            inputTokens: 31600,
                            outputTokens: 2140,
                            model: "claude-opus-5-5"
                        )
                    ]
                ),
                DemoContent.Session(
                    title: "Ship a GitHub Action wrapper",
                    daysAgo: 28.7,
                    turns: [
                        DemoContent.Turn(
                            user: "I want product teams to run this on every PR against their preview URL. What is the smallest thing that works?",
                            assistant: """
                            A composite action in `action.yml` that takes a URL and a config path, runs the existing CLI, and writes a job summary. Composite rather than a Docker action — the CLI is Node, and a Docker build would add a minute of pull time per run for no benefit.

                            The important design decision is the failure condition. Failing the build on any violation means teams disable the action within a week. Failing only on new violations relative to the base branch is the version people keep.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Bash", input: "ls .github/", output: "workflows/"),
                                DemoContent.ToolCall(name: "Read", input: "src/cli.ts", output: "144 lines")
                            ],
                            costUsd: 0.29,
                            inputTokens: 21400,
                            outputTokens: 860,
                            model: "claude-sonnet-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Do the baseline comparison. How do you match violations across runs so a reordered page does not look like a new failure?",
                            assistant: """
                            Fingerprint each violation as a hash of rule id plus a normalized CSS selector plus the failure summary, deliberately excluding the page URL's query string and any numeric indices in the selector. That way `nth-child(3)` becoming `nth-child(4)` after a list reorder does not register as new.

                            ```ts
                            const fingerprint = (v: Violation, node: Node) =>
                              createHash('sha1')
                                .update([v.id, normalizeSelector(node.target.join(' ')), v.help].join('|'))
                                .digest('hex')
                                .slice(0, 12)
                            ```

                            Tested against two consecutive Northwind crawls with a deliberate DOM shuffle in between: 1,284 violations both times, 0 false new. Without the normalization the same test reported 214 spurious new findings.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "src/report/fingerprint.ts", output: "created, 67 lines"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm test -- fingerprint", output: "19 passed"),
                                DemoContent.ToolCall(name: "Bash", input: "pnpm sweep --compare reports/baseline.json", output: "0 new, 0 fixed, 1284 unchanged")
                            ],
                            costUsd: 0.78,
                            inputTokens: 38200,
                            outputTokens: 2760,
                            model: "claude-opus-5-5"
                        ),
                        DemoContent.Turn(
                            user: "Publish it and write the README example.",
                            assistant: """
                            Tagged `v1.0.0` and pushed the major-version alias tag so consumers can pin `@v1`. The README leads with a nine-line workflow example, the baseline behaviour, and one paragraph on why it does not fail on pre-existing violations — that question comes up immediately and answering it in the README saves four Slack threads.

                            I also added a `comment: true` input that posts the delta as a PR comment and updates the same comment on subsequent pushes instead of stacking new ones.
                            """,
                            tools: [
                                DemoContent.ToolCall(name: "Write", input: "action.yml", output: "created, 58 lines"),
                                DemoContent.ToolCall(name: "Edit", input: "README.md", output: "3 edits applied"),
                                DemoContent.ToolCall(name: "Bash", input: "git tag v1.0.0 && git tag -f v1 && git push --tags --force", output: "pushed v1.0.0, v1")
                            ],
                            costUsd: 0.37,
                            inputTokens: 24600,
                            outputTokens: 1320,
                            model: "claude-sonnet-5-5"
                        )
                    ]
                )
            ]
        )
    ]
}
