import Foundation

extension DemoSeedData {

    /// Demo backlog for Meridian & Vale — a mid-size advertising agency.
    /// Kinds/statuses/priorities use TicketStore's raw values verbatim.
    static let tickets: [DemoContent.Ticket] = [

        // MARK: - Aurora Campaign Site

        DemoContent.Ticket(
            kind: "bug",
            title: "Hero video stalls on first paint in Safari 17",
            description: """
            The Halcyon Foods hero autoplays fine in Chrome and Firefox but freezes on frame one in Safari 17.4 until the user scrolls.

            Repro:
            1. Load the campaign homepage in Safari 17.4 with a cold cache
            2. Do not touch the scroll wheel
            3. Hero poster stays visible, video element reports readyState 1 indefinitely

            Suspect the IntersectionObserver threshold of 0.75 never fires because the hero is already fully in view at mount, so play() is never called. Chrome papers over it because our preload hint kicks off decode early. Fix should call play() directly when the observer entry is intersecting at registration time.
            """,
            status: "closed",
            priority: "high",
            createdDaysAgo: 41.6,
            projectName: "Aurora Campaign Site"
        ),
        DemoContent.Ticket(
            kind: "performance",
            title: "LCP over 4s on 3G for the Northwind landing page",
            description: """
            Lighthouse mobile run against the Northwind Bank landing page reports LCP of 4.3s on simulated Slow 4G. Budget in the SOW is 2.5s.

            Two contributors so far: the hero image ships as a 1.8 MB PNG with no AVIF/WebP alternative, and the type foundry stylesheet is render-blocking with no preconnect.

            Acceptance criteria:
            - LCP under 2.5s on the standard Lighthouse mobile profile, three consecutive runs
            - Hero served as AVIF with WebP and JPEG fallbacks through the picture element
            - Font CSS preconnected and subset to Latin, with font-display swap
            """,
            status: "in_progress",
            priority: "high",
            createdDaysAgo: 12.4,
            projectName: "Aurora Campaign Site"
        ),
        DemoContent.Ticket(
            kind: "feature",
            title: "Locale switcher for the EMEA rollout",
            description: """
            Aurora ships to UK, DE and FR in October. We need a locale switcher in the global nav that persists the choice and does not lose the current route.

            Acceptance criteria:
            - Switcher lists en-GB, de-DE, fr-FR with native language names
            - Selection stored in a first-party cookie for one year, honoured on next visit
            - Switching from /campaigns/spring lands on /de/campaigns/spring, not the locale home page
            - hreflang alternates emitted for every localized route
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 8.1,
            projectName: "Aurora Campaign Site"
        ),
        DemoContent.Ticket(
            kind: "bug",
            title: "Form submission double-fires when Enter is pressed twice quickly",
            description: """
            The Ceres Athletic signup form creates duplicate leads if the user hits Enter twice inside 300ms. We have 47 duplicate rows in the leads table from last week alone.

            The submit handler is not guarded while the fetch is in flight, and the button disable happens inside a state update that has not flushed by the time the second keydown lands. Guard on a ref rather than on component state, and add a unique constraint on (email, campaign_id) as a backstop.
            """,
            status: "closed",
            priority: "high",
            createdDaysAgo: 33.2,
            projectName: "Aurora Campaign Site"
        ),
        DemoContent.Ticket(
            kind: "improvement",
            title: "Scroll-linked parallax jitters on trackpads",
            description: """
            The parallax band on the mid-page testimonial section is computed in a scroll listener and repositions on every event, so momentum scrolling on a trackpad produces visible tearing.

            Move the transform into a requestAnimationFrame loop that reads scrollY once per frame, and gate the whole effect behind prefers-reduced-motion. Product is fine with the effect being static for reduced-motion users.
            """,
            status: "open",
            priority: "low",
            createdDaysAgo: 19.8,
            projectName: "Aurora Campaign Site"
        ),
        DemoContent.Ticket(
            kind: "incident",
            title: "Campaign site returned 503 for 11 minutes during the Halcyon launch",
            description: """
            At 09:14 the edge started returning 503 for roughly 11 minutes, right as the Halcyon Foods email blast went out. Peak was about 6x our normal concurrent sessions.

            Root cause: the origin lambda that renders the personalized hero has a concurrency reservation of 50 and we hit throttling immediately. The CDN was configured to bypass cache for any request carrying a utm_ query string, so essentially every campaign visitor went to origin.

            Follow-ups: normalize utm parameters out of the cache key, raise the reservation, and add a synthetic check that alerts on origin error rate above 1%.
            """,
            status: "closed",
            priority: "critical",
            createdDaysAgo: 27.9,
            projectName: "Aurora Campaign Site"
        ),
        DemoContent.Ticket(
            kind: "feature",
            title: "Add UTM-aware thank-you page routing",
            description: """
            Media wants the confirmation page to vary by acquisition channel so the follow-on offer matches the ad the visitor clicked.

            Acceptance criteria:
            - utm_source of paid_social routes to /thanks/social, search to /thanks/search, everything else to /thanks
            - Channel resolved server-side so the page is cacheable per variant
            - Unknown or missing source falls back to the default variant with no error
            - Variant recorded on the lead record for attribution
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 5.3,
            projectName: "Aurora Campaign Site"
        ),
        DemoContent.Ticket(
            kind: "chore",
            title: "Retire the legacy jQuery carousel bundle",
            description: """
            The old carousel is only used on two archived microsite routes but still ships 68 KB of jQuery plus the slick plugin to every page because it sits in the shared vendor chunk.

            Move both routes to the design system Carousel component, delete the vendor entry, and confirm the shared bundle drops below 180 KB gzipped.
            """,
            status: "in_progress",
            priority: "low",
            createdDaysAgo: 16.2,
            projectName: "Aurora Campaign Site"
        ),
        DemoContent.Ticket(
            kind: "bug",
            title: "Cookie banner traps keyboard focus behind the modal",
            description: """
            Tabbing after the consent banner appears moves focus into the page behind it instead of cycling inside the banner. Screen reader users can reach form fields they cannot see.

            Repro: load the site with a cleared cookie jar, press Tab six times, watch the focus ring disappear under the overlay. Needs a focus trap plus aria-modal on the container and inert on the main landmark while the banner is open.
            """,
            status: "open",
            priority: "high",
            createdDaysAgo: 3.7,
            projectName: "Aurora Campaign Site"
        ),

        // MARK: - Vale Design System

        DemoContent.Ticket(
            kind: "feature",
            title: "Ship the DataTable component with column sorting",
            description: """
            Three product teams have each built their own table. Consolidate into one DataTable in the design system.

            Acceptance criteria:
            - Sortable columns with an accessible aria-sort announcement
            - Sticky header that survives virtualized scrolling
            - Empty, loading and error states supplied by the component
            - Storybook coverage for every state plus a keyboard-only interaction test
            """,
            status: "in_progress",
            priority: "high",
            createdDaysAgo: 21.5,
            projectName: "Vale Design System"
        ),
        DemoContent.Ticket(
            kind: "bug",
            title: "Button focus ring is invisible on the ochre surface token",
            description: """
            On surface/accent-ochre the default focus ring resolves to a two-to-one contrast ratio against the background, which fails WCAG 2.2 non-text contrast.

            The ring colour is hardcoded to border/default instead of reading focus/ring, and focus/ring has no ochre override. Add the override and switch the component to the semantic token.
            """,
            status: "closed",
            priority: "med",
            createdDaysAgo: 38.4,
            projectName: "Vale Design System"
        ),
        DemoContent.Ticket(
            kind: "refactor",
            title: "Collapse the four spacing scales into one",
            description: """
            We have inherited spacing scales from three prior rebrands: a 4px grid in the marketing package, an 8px grid in the product package, a t-shirt scale in the legacy tokens file, and raw pixel values scattered through the email components.

            Consolidate onto the 4px base scale with named steps, ship a codemod for the mechanical replacements, and keep the old names as deprecated aliases for one minor version so consuming teams can migrate on their own cadence.
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 29.1,
            projectName: "Vale Design System"
        ),
        DemoContent.Ticket(
            kind: "docs",
            title: "Document the token naming convention",
            description: """
            New contributors keep inventing token names like colorButtonHoverDark that do not fit the system. Write the convention page: category, role, variant, state, in that order, all kebab-case.

            Include a decision table for when to add a new semantic token versus reaching for an existing primitive, and three worked examples from recent pull requests.
            """,
            status: "open",
            priority: "low",
            createdDaysAgo: 14.6,
            projectName: "Vale Design System"
        ),
        DemoContent.Ticket(
            kind: "improvement",
            title: "Dark mode audit for form controls",
            description: """
            Select, Checkbox, Radio and Switch were all built before dark mode landed and use light-only greys for their disabled and indeterminate states. In dark mode the disabled checkbox is nearly identical to the enabled one.

            Audit all four, map every hardcoded grey to a semantic token, and add a Storybook story that renders the full matrix of state by theme so regressions are obvious in visual diffs.
            """,
            status: "in_progress",
            priority: "med",
            createdDaysAgo: 9.9,
            projectName: "Vale Design System"
        ),
        DemoContent.Ticket(
            kind: "test",
            title: "Add visual regression coverage for the Toast stack",
            description: """
            Toast stacking regressed twice in the last quarter without any test catching it: once when the container gained a flex gap, once when the exit animation started reserving layout space.

            Add Chromatic snapshots for one, three and five stacked toasts, plus one story with a long message that wraps to three lines. Animations pinned to their end state so snapshots are deterministic.
            """,
            status: "closed",
            priority: "med",
            createdDaysAgo: 47.3,
            projectName: "Vale Design System"
        ),
        DemoContent.Ticket(
            kind: "bug",
            title: "Tooltip renders offscreen near the viewport right edge",
            description: """
            A tooltip anchored to an element within 120px of the right edge overflows instead of flipping. Reproducible at any viewport width by putting a trigger in the last table column.

            The positioning code applies the flip middleware only for the vertical axis. Enable shift with a viewport padding of 8px and add a Storybook story that parks a trigger in each of the four corners.
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 6.8,
            projectName: "Vale Design System"
        ),

        // MARK: - Asset Pipeline

        DemoContent.Ticket(
            kind: "bug",
            title: "CMYK TIFFs come out of the resizer with inverted colours",
            description: """
            Print assets uploaded as CMYK TIFF render inverted after the web derivative step — the Ceres Athletic pack came back looking like a photo negative.

            The resize worker assumes an RGB source and skips ICC profile handling entirely when the input has four channels. Detect the colour space up front, convert through the embedded profile to sRGB, and fail loudly rather than silently guessing when no profile is present.
            """,
            status: "closed",
            priority: "high",
            createdDaysAgo: 52.7,
            projectName: "Asset Pipeline"
        ),
        DemoContent.Ticket(
            kind: "performance",
            title: "Thumbnail job queue backs up during bulk shoot ingest",
            description: """
            When a photo shoot drops 4,000 raw files at once the thumbnail queue takes about nine hours to drain and blocks the review deadline.

            Profiling shows we spend most of the time re-decoding the full-resolution source for each of the five output sizes. Decode once, then derive all sizes from the largest intermediate. Also raise worker concurrency from 2 to 8, since the boxes are sitting at roughly 15% CPU.
            """,
            status: "in_progress",
            priority: "high",
            createdDaysAgo: 11.1,
            projectName: "Asset Pipeline"
        ),
        DemoContent.Ticket(
            kind: "feature",
            title: "Auto-extract dominant colour palette on upload",
            description: """
            Art directors want a five-swatch palette generated for every uploaded image so they can search the library by colour.

            Acceptance criteria:
            - Five swatches with hex values plus coverage percentage, stored on the asset record
            - Extraction runs in the existing ingest worker, adding under 400ms per image at p95
            - Palette exposed in the asset detail API and rendered as a swatch strip in the browser UI
            - Deterministic output: the same file uploaded twice yields the same palette
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 17.4,
            projectName: "Asset Pipeline"
        ),
        DemoContent.Ticket(
            kind: "security",
            title: "Signed asset URLs never expire",
            description: """
            The signing helper takes an expiry argument but the default call site omits it, so the generated links are valid indefinitely. Some of those URLs are pasted into client emails and shared externally.

            Make expiry a required parameter, default the CDN policy to 24 hours, and add a rotation job for the signing key. Existing links stay valid through a grace period so we do not break decks that are already in review.
            """,
            status: "closed",
            priority: "critical",
            createdDaysAgo: 44.8,
            projectName: "Asset Pipeline"
        ),
        DemoContent.Ticket(
            kind: "chore",
            title: "Purge orphaned derivatives older than 90 days",
            description: """
            The derivatives bucket holds about 2.4 TB, of which roughly 40% belongs to source assets that were deleted. Storage spend is up 30% quarter over quarter with no matching growth in the library.

            Write a reconciliation job that lists derivative keys, checks each prefix against the asset table, and deletes anything with no live parent and no access in 90 days. Dry-run mode first, with a report to the channel before anything is removed.
            """,
            status: "open",
            priority: "low",
            createdDaysAgo: 24.2,
            projectName: "Asset Pipeline"
        ),
        DemoContent.Ticket(
            kind: "bug",
            title: "EXIF orientation ignored for iPhone HEIC uploads",
            description: """
            Photos shot in portrait on an iPhone and uploaded as HEIC appear rotated 90 degrees counter-clockwise in the library grid.

            Repro: upload any HEIC with EXIF orientation 6, open the grid, compare to the source in Preview. The HEIC decode path returns raw pixel data and drops the orientation tag before the resize step reads it. Apply the rotation during decode and strip the tag afterwards so downstream viewers do not rotate a second time.
            """,
            status: "closed",
            priority: "med",
            createdDaysAgo: 61.5,
            projectName: "Asset Pipeline"
        ),

        // MARK: - Client Insights Dashboard

        DemoContent.Ticket(
            kind: "bug",
            title: "Week-over-week delta is off by one day for non-UTC accounts",
            description: """
            Northwind Bank is on America/Chicago and their week-over-week impressions delta disagrees with the platform export by roughly one day of volume.

            The aggregation buckets on UTC midnight but the UI labels buckets using the account timezone, so Sunday evening activity lands in the prior week. Bucket in the account timezone at query time and add a regression test with a fixture account in Asia/Tokyo, where the drift is largest.
            """,
            status: "in_progress",
            priority: "high",
            createdDaysAgo: 7.2,
            projectName: "Client Insights Dashboard"
        ),
        DemoContent.Ticket(
            kind: "feature",
            title: "Scheduled PDF export of the weekly client summary",
            description: """
            Account leads currently screenshot the dashboard into a deck every Monday morning. Automate it.

            Acceptance criteria:
            - Per-client schedule with a weekday and time in the client timezone
            - PDF matches the on-screen layout including charts, at print resolution
            - Delivered by email to a configurable recipient list, with a link to the live view
            - Failed runs retried twice, then surfaced in the admin activity log
            """,
            status: "open",
            priority: "high",
            createdDaysAgo: 13.8,
            projectName: "Client Insights Dashboard"
        ),
        DemoContent.Ticket(
            kind: "performance",
            title: "Cohort query times out for accounts over 18 months old",
            description: """
            The retention cohort view hits the 30s statement timeout for any account with more than about 500 million rows in events. Halcyon Foods and two others are affected.

            The query self-joins events to itself to find first-touch, with no index supporting the date range predicate. Precompute first-touch into a materialized table refreshed nightly, and add a covering index on (account_id, occurred_at).
            """,
            status: "open",
            priority: "high",
            createdDaysAgo: 20.6,
            projectName: "Client Insights Dashboard"
        ),
        DemoContent.Ticket(
            kind: "improvement",
            title: "Empty states should explain why a panel has no data",
            description: """
            Right now every empty panel says "No data". Users cannot tell the difference between a filter that excludes everything, a channel that has not been connected, and a genuine zero.

            Split into three states: no connection yet with a connect action, filters exclude all rows with a clear-filters action, and a true zero which shows the axis and a flat line. Copy reviewed with the strategy team before merge.
            """,
            status: "closed",
            priority: "med",
            createdDaysAgo: 35.9,
            projectName: "Client Insights Dashboard"
        ),
        DemoContent.Ticket(
            kind: "bug",
            title: "CSV export drops the leading zero on campaign codes",
            description: """
            Campaign codes like 004821 arrive in Excel as 4821. Finance reconciles on that column, so every export needs manual repair.

            We emit the raw digits and Excel coerces to a number. Quote the field and prefix with a tab-safe marker, or emit the column with an explicit text type in the accompanying schema. Verify in Excel for Mac, Excel for Windows and Google Sheets before closing.
            """,
            status: "closed",
            priority: "med",
            createdDaysAgo: 55.1,
            projectName: "Client Insights Dashboard"
        ),
        DemoContent.Ticket(
            kind: "spike",
            title: "Evaluate incremental refresh for the spend rollups",
            description: """
            The nightly rollup takes 3h40m and is creeping toward the 06:00 deadline for the London team. Timebox two days to compare three approaches.

            Options on the table: incremental merge keyed on a watermark column, a full rebuild on a partitioned table with partition swap, and a streaming aggregation off the change feed. Deliverable is a short recommendation with measured runtimes on a copy of production data, not a prototype.
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 4.4,
            projectName: "Client Insights Dashboard"
        ),

        // MARK: - Contentful Bridge

        DemoContent.Ticket(
            kind: "bug",
            title: "Webhook retries create duplicate entries on timeout",
            description: """
            When our sync endpoint takes longer than 30s the CMS retries the webhook, and we process the same payload twice, producing duplicate entries downstream.

            Repro: throttle the handler with a 35s sleep, publish an entry, observe two rows. Fix by acknowledging the webhook immediately and queueing the work, keyed on the delivery id so retries are idempotent.
            """,
            status: "closed",
            priority: "high",
            createdDaysAgo: 30.5,
            projectName: "Contentful Bridge"
        ),
        DemoContent.Ticket(
            kind: "feature",
            title: "Preview mode for unpublished drafts",
            description: """
            Copywriters want to see a draft in the real page layout before publishing, without a staging deploy.

            Acceptance criteria:
            - Signed preview URL valid for 30 minutes, tied to the entry id and the editor's account
            - Draft content fetched from the preview API, never cached at the edge
            - Visible banner marking the page as a preview, with the entry id and last-saved timestamp
            - Preview routes excluded from sitemap and robots
            """,
            status: "in_progress",
            priority: "med",
            createdDaysAgo: 10.7,
            projectName: "Contentful Bridge"
        ),
        DemoContent.Ticket(
            kind: "tech_debt",
            title: "Content model types are hand-written and drift constantly",
            description: """
            The TypeScript interfaces mirroring the content model are maintained by hand. Three fields were renamed in the CMS last sprint and nothing failed to compile, so the bug reached staging.

            Generate types from the content model during the build, fail the build when generated output differs from what is committed, and delete the hand-written file.
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 26.3,
            projectName: "Contentful Bridge"
        ),
        DemoContent.Ticket(
            kind: "bug",
            title: "Rich text embeds lose their alt text on round-trip",
            description: """
            Images embedded inside rich text fields come back with an empty alt attribute after the sync, even though the alt is present in the CMS asset record.

            The renderer reads alt from the embed node's own fields rather than resolving the linked asset out of the includes block. Resolve through includes, and fall back to the asset title only when alt is genuinely absent so the accessibility audit stops flagging these pages.
            """,
            status: "open",
            priority: "high",
            createdDaysAgo: 2.6,
            projectName: "Contentful Bridge"
        ),

        // MARK: - Pitch Deck Generator

        DemoContent.Ticket(
            kind: "feature",
            title: "Brand kit ingestion from a client style guide PDF",
            description: """
            New business wants to drop a client style guide in and get a themed deck template out.

            Acceptance criteria:
            - Extract logo marks, colour values and named typefaces from a PDF style guide
            - Present extracted values for human confirmation before anything is applied
            - Produce a deck theme that maps to our master slide layouts
            - Unrecognised typefaces fall back to the house stack with a visible warning
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 18.9,
            projectName: "Pitch Deck Generator"
        ),
        DemoContent.Ticket(
            kind: "bug",
            title: "Exported slides drop custom fonts on Windows PowerPoint",
            description: """
            Decks exported for the Northwind pitch open correctly in Keynote and Google Slides but substitute Calibri for our display face in PowerPoint on Windows.

            We reference fonts by PostScript name only and do not embed them. Embed the subset in the pptx package and verify against PowerPoint 2019 and Microsoft 365 on Windows 11. Legal has confirmed the licence permits embedding for client delivery.
            """,
            status: "in_progress",
            priority: "high",
            createdDaysAgo: 6.1,
            projectName: "Pitch Deck Generator"
        ),
        DemoContent.Ticket(
            kind: "improvement",
            title: "Speaker notes should carry through the template swap",
            description: """
            Switching a deck from one template to another rebuilds every slide and silently discards speaker notes. Two pitch teams have lost prep work this way.

            Preserve notes keyed by slide id across the swap, and warn before the swap if any target layout has no notes placeholder.
            """,
            status: "closed",
            priority: "med",
            createdDaysAgo: 39.7,
            projectName: "Pitch Deck Generator"
        ),

        // MARK: - Email Template Builder

        DemoContent.Ticket(
            kind: "bug",
            title: "Outlook 2019 collapses the two-column layout to full width",
            description: """
            The Halcyon Foods newsletter renders as intended in Apple Mail, Gmail web and iOS, but Outlook 2019 on Windows stacks the two columns and stretches each to 100% width.

            Word-based rendering ignores the max-width on our div-based columns. Wrap the columns in a ghost table conditional and set explicit widths on the cells. Verify across the standard client matrix before closing.
            """,
            status: "closed",
            priority: "high",
            createdDaysAgo: 48.2,
            projectName: "Email Template Builder"
        ),
        DemoContent.Ticket(
            kind: "feature",
            title: "Dark mode preview pane",
            description: """
            Roughly a third of opens are in dark mode and we have no way to check a template before send.

            Acceptance criteria:
            - Toggle between light and dark in the preview pane
            - Dark rendering applies the same colour inversion heuristics as Apple Mail and Gmail, side by side
            - Warn when a logo is a transparent PNG with dark ink, which disappears on dark backgrounds
            - Preview state is not persisted into the exported HTML
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 15.5,
            projectName: "Email Template Builder"
        ),
        DemoContent.Ticket(
            kind: "chore",
            title: "Update the client render matrix for 2026",
            description: """
            Our test matrix still includes Outlook 2013 and an ancient Android Gmail build, and is missing recent clients entirely. Pull the last 90 days of open data across all clients, cut anything under 0.5% share, and add whatever now clears that bar.
            """,
            status: "closed",
            priority: "low",
            createdDaysAgo: 58.4,
            projectName: "Email Template Builder"
        ),
        DemoContent.Ticket(
            kind: "improvement",
            title: "Warn when alt text is missing on a linked image",
            description: """
            Image-blocked inboxes see nothing where the main call to action should be. The builder currently allows an image link with an empty alt with no complaint.

            Add an inline warning in the editor and a blocking check in the pre-send validation for any image that is also a link. Plain decorative images stay allowed with an explicit empty alt.
            """,
            status: "in_progress",
            priority: "med",
            createdDaysAgo: 9.2,
            projectName: "Email Template Builder"
        ),

        // MARK: - Media Mix Model

        DemoContent.Ticket(
            kind: "bug",
            title: "Adstock decay parameter is silently clamped to 0.9",
            description: """
            Analysts entering a decay above 0.9 get results consistent with 0.9. The clamp was added during an early stability fix and never removed or surfaced in the UI.

            Either lift the clamp and handle the numerical instability properly, or keep it and show the effective value in the run summary. Silent coercion is the part that has to go — two client readouts were built on parameters that were never actually used.
            """,
            status: "open",
            priority: "high",
            createdDaysAgo: 5.8,
            projectName: "Media Mix Model"
        ),
        DemoContent.Ticket(
            kind: "feature",
            title: "Scenario comparison view for budget reallocation",
            description: """
            Planners want to compare up to four budget scenarios against the baseline in one view.

            Acceptance criteria:
            - Side-by-side predicted revenue with credible intervals per scenario
            - Delta versus baseline shown in both absolute and percentage terms
            - Channel-level breakdown expandable per scenario
            - Export the comparison as a single-page PDF for the client readout
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 22.7,
            projectName: "Media Mix Model"
        ),
        DemoContent.Ticket(
            kind: "docs",
            title: "Write the model assumptions appendix for client readouts",
            description: """
            Every readout gets the same three questions about what the model assumes. Write it down once: the saturation curve family and why, how seasonality is handled, the treatment of unmeasured channels, and the known limitations around short flight windows.

            Two pages maximum, written for a marketing audience rather than a statistical one, reviewed by the analytics lead before it goes into the deck template.
            """,
            status: "closed",
            priority: "low",
            createdDaysAgo: 66.3,
            projectName: "Media Mix Model"
        ),

        // MARK: - Accessibility Audit Kit

        DemoContent.Ticket(
            kind: "feature",
            title: "Batch audit runner across a list of client URLs",
            description: """
            Audits are run one URL at a time by hand. We need a runner that takes a list and produces one consolidated report.

            Acceptance criteria:
            - Accepts a newline-delimited URL list or a sitemap URL
            - Runs the axe ruleset per page with configurable concurrency
            - Consolidated report groups violations by rule, with affected URLs and node counts
            - Partial failures do not abort the run; unreachable URLs appear in a separate section
            """,
            status: "in_progress",
            priority: "med",
            createdDaysAgo: 8.6,
            projectName: "Accessibility Audit Kit"
        ),
        DemoContent.Ticket(
            kind: "question",
            title: "Which WCAG level do we commit to in new statements of work?",
            description: """
            The last three SOWs each promised something different: one said WCAG 2.1 AA, one said 2.2 AA, one just said "accessible". Legal and delivery need a single default.

            Need a decision on the target level, whether AAA items are ever in scope, and what we say about third-party embeds we do not control. Blocking the audit kit's default configuration until this is settled.
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 0.4,
            projectName: "Accessibility Audit Kit"
        ),

        // MARK: - Recent arrivals

        DemoContent.Ticket(
            kind: "bug",
            title: "Sidebar filter resets when the tab regains focus",
            description: """
            Set a project filter in the insights sidebar, switch to another browser tab, come back, and the filter is cleared back to All.

            The visibilitychange handler refetches the account bootstrap and replaces the whole UI state object rather than merging into it. Merge instead, and add a test that asserts filter state survives a simulated visibility change.
            """,
            status: "open",
            priority: "low",
            createdDaysAgo: 1.3,
            projectName: "Client Insights Dashboard"
        ),
        DemoContent.Ticket(
            kind: "task",
            title: "Prepare the Ceres Athletic handover package",
            description: """
            The Ceres Athletic engagement wraps at the end of the month. Assemble the handover: repository access list, environment variable inventory with owners, the runbook for the nightly sync, and a short architecture note covering the CMS-to-site data flow.

            Their incoming team is two engineers with no prior context, so assume nothing.
            """,
            status: "open",
            priority: "med",
            createdDaysAgo: 0.9,
            projectName: "Contentful Bridge"
        ),
        DemoContent.Ticket(
            kind: "improvement",
            title: "Surface build size deltas in pull requests",
            description: """
            Bundle size regressions are only noticed when someone happens to look at the dashboard, usually weeks later.

            Post a comment on every pull request with per-chunk gzipped size versus the base branch, and fail the check when the shared chunk grows by more than 5 KB without an explicit override label.
            """,
            status: "open",
            priority: "low",
            createdDaysAgo: 0.2,
            projectName: "Vale Design System"
        )
    ]
}
