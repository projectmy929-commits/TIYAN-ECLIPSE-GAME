# TIYAN-ECLIPSE 7 — Release Status

**Release status:** `Development Complete — Deployment & Testing Pending`  
**Status date:** 30 December 2026  
**Release decision:** **NOT READY-TO-PLAY / NOT PRODUCTION-CERTIFIED**

This records a development milestone, not a claim that the game has been deployed, tested end-to-end, or approved for production.

## Integrated development work

The following pull requests are merged into `main`:

- [#4 — Durable Object movement and room hardening](https://github.com/projectmy929-commits/TIYAN-ECLIPSE-GAME/pull/4)
- [#5 — Email confirmation redirect](https://github.com/projectmy929-commits/TIYAN-ECLIPSE-GAME/pull/5)
- [#6 — Guest Solo and verified-account frontend gates](https://github.com/projectmy929-commits/TIYAN-ECLIPSE-GAME/pull/6)

The merged source includes the Cloudflare Durable Object movement transport, room/social hardening, email-confirmation redirect handling, Guest Solo entry, and frontend checks that gate online room actions behind a verified account.

## Latest execution check — 30 December 2026

- The GitHub Pages URL returned the TIYAN-ECLIPSE 7 game page and visible game controls during a read-only page check. This confirms page response only; it does **not** confirm that gameplay controls, assets, save/load, or Android behavior work end-to-end.
- The Cloudflare preview workflow was corrected to run manually from `main` instead of a feature branch that is no longer present. The workflow file was re-read from GitHub to verify the new `main` guard and checkout. No deployment was triggered or confirmed.
- Supabase project status is `ACTIVE_HEALTHY`.
- Supabase migration history currently shows the initial TE7 multiplayer migrations, but does not show the five later TE7 migrations now present in the repository: `20261230120000`, `20261230143000`, `20261230150000`, `20261230170000`, and `20261230180000`. The related later schema objects are not all present in the live catalog. **Do not apply these directly to production.**
- Supabase advisors report TE7 security-definer RPC warnings and RLS performance warnings, plus leaked-password protection disabled. These require review; they are not evidence that a runtime exploit has been demonstrated.
- No isolated Supabase validation branch has been created. Supabase quoted a branch compute cost of **$0.01344 per hour**; creation is waiting for explicit cost approval.
- No Cloudflare Worker or Pages preview deployment, real Android device test, or separate-account multiplayer test has been completed.

## Deployment status

- GitHub Pages is enabled in repository settings and a homepage URL is configured: https://projectmy929-commits.github.io/TIYAN-ECLIPSE-GAME/
- The manual Cloudflare preview workflow is ready to be invoked from `main`, but requires Cloudflare account ID and API token secrets. Online preview additionally requires the Worker subdomain variable and the Supabase service-role key as a GitHub secret.
- Add credentials only through the authorized GitHub/Cloudflare secret managers. **Do not paste secrets into chat or commit them to the repository.**

## Test status

**Evidence available:** repository/source-level checks, GitHub Actions static validation recorded in earlier development work, read-only Supabase catalog/advisor inspection, a read-only GitHub Pages page-response check, and verification of the updated preview workflow source.

**Still pending before release:**

1. Validate all TE7 database migrations in order, including rollback, in an isolated/disposable database.
2. Review the TE7-specific RLS policies, grants, RPC authorization, JWT checks, and production schema prerequisites.
3. Deploy the Worker and a preview build in a controlled environment; verify health, WebSocket connection, reconnect, and room cleanup.
4. Run end-to-end tests with separate verified accounts for 1v1 and squad play.
5. Test on actual Android devices/browsers for touch controls, orientation, performance, background/resume, and network loss/recovery.
6. Run regression tests for Guest Solo, sign-up/sign-in, friends, room creation/joining, and match finalization.

## Known limitations and safeguards

- Guest Solo is local-only. It does not provide a cloud Player UID, friends, or multiplayer identity.
- The verified-email gate currently exists in the frontend. Database-side email-confirmation enforcement for every TE7 social/room RPC is not yet complete; do not describe this as complete server-enforced identity security.
- The movement validator does not yet reproduce the entire scene obstacle geometry server-side; real-device tuning and anti-cheat review remain necessary.
- The Supabase project is shared with PAHU. Keep all PAHU tables, rows, policies, functions, and settings untouched. Any future database work must be limited to reviewed, TE7-specific changes and must not be applied to production without isolated validation and explicit authorization.
- No service-role key or database password belongs in client code, build output, or this repository.

## Release exit criteria

Change this status to **Ready for Release** only after deployment is verified, TE7 migrations have passed isolated validation and are explicitly approved for production, security checks are complete, and the Android plus separate-account multiplayer test matrix passes. Only after those checks pass should the project be considered **Ready-to-Play**.

---

**Current official project status: Development Complete — Deployment & Testing Pending.**
