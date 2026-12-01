# CLAUDE.md

The rules for StellaXafe's hospital demos: a website and an app per hospital,
built by StellaXafe Technologies Limited for Anthony.

**The rules of the Rhema app apply here too, word for word:**
`billiondollarprof/rhema`, file `CLAUDE.md` (how to talk to Anthony, he is in
charge, one task at a time, nothing is done until it has been used,
screenshots at phone and desktop widths, light and dark, no em dashes).
These lines only add what is particular to the demos. `AGENTS.md` points
here.

**The humanizer runs on every line a person reads** (Anthony, 2026-11-27:
"the humanizer should be a standard... every agent knows that they have to
read that humanizer"). It lives in the Rhema repository at
`.claude/skills/humanizer`. His voice wins over it.

## The demos

- **One folder per demo** in `sites/`: `<hospital>-web` (the website) and,
  later, `<hospital>-app` (the app). Plain files, no build step.
- **One Cloudflare Worker serves them all** (`src/worker.js`), on the
  StellaXafe Cloudflare account. The address picks the folder:
  `mascap-web.stellaxafe.com` serves `sites/mascap-web/`. A new hospital is a
  new folder plus its address in `wrangler.jsonc`.
- **No database, no secret, no backend** (Anthony, 2026-11-27: "we don't
  need a back end for this thing. This is demo."). Made up data only.
- **Every page is noindex** and the Worker adds `X-Robots-Tag: noindex`.
  Demos are for the hospital we pitch, not for Google.
- **Say it is a demo.** The footer says "Concept demo prepared for ... Not the
  official website". Sample videos say so when played. Photos are samples.
- **Our footprint, small, at the bottom of everything** (Anthony,
  2026-11-27): a website says "Website designed by StellaXafe Technologies
  Limited"; an app says "Powered by StellaXafe Technologies Limited".
- **Real public facts only** for the hospital itself: its name, logo,
  addresses, phone numbers and its real public reviews, quoted as written.
  Never a real patient.

## The Google connector (not a demo)

`connect/` is the StellaXafe Google connector at connect.stellaxafe.com
(Anthony, 2026-12-01). It is NOT a demo: it carries real hospitals' Google
keys for their monthly Drive copy, so it stores nothing, logs nothing, and
sends a result only to an address listed in `ALLOWED_RETURNS`. Its two Google
secrets live in Cloudflare (Worker `stellaxafe-connect`), never in this repo.
Tests: `npm test`. To add a hospital, add its address to `ALLOWED_RETURNS`.
The demos above stay made up data only.

## Branches

`main` deploys (Cloudflare builds it on every push once the repository is
connected). Look at every change in a browser at phone and desktop widths,
and press every button, before it goes to `main`.

## Known red: the deploy's "Check the demo database answers" step

Do not fix this, and do not soften or remove the check without Anthony's word
(Anthony, 2026-11-29: "even if I do not change it, everything is still fine").

- **What it is.** After each deploy, GitHub's computer asks the app demo's
  address for data (`/rest/v1/...`). Cloudflare's bot protection answers
  GitHub's computers with a "Just a moment..." check (HTTP 403), so that step
  ends red. Real phones and browsers pass.
- **Why it is fine.** The "Neon demo database" job is green and proves the
  database holds the made up data, and browser tests on the live address pass
  (sign in, register, send to a room, lab request, payment). The deploy itself
  succeeds: only the last check shows red.
- **Why it is left.** These are demos, not the hospital's real system. When a
  hospital becomes a real client, its app moves to its own Cloudflare account
  and its own Supabase project, where this demo setup does not apply.
- **If Anthony ever wants it green:** in Cloudflare, domain stellaxafe.com,
  Security, Security rules, a custom rule with Hostname = mascap-app.stellaxafe.com
  and URI Path starts with /rest/v1, action Skip (the bot protections). The
  Cloudflare key in GitHub does not cover that setting, so he does it by hand.
- **Do not "fix" it by** making the step a warning, ending it with `exit 0`,
  or deleting it. A check that cannot fail is not a check.
