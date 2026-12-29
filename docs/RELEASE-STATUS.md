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

## Deployment status

- GitHub Pages is enabled in repository settings and a homepage URL is configured: https://projectmy929-commits.github.io/TIYAN-ECLIPSE-GAME/
- The current live page and actual gameplay have **not** been independently smoke-tested as part of this release check.
- The manual Cloudflare preview workflow is present in the repository, but no Cloudflare Worker + Pages preview deployment is confirmed here.
- Cloudflare account credentials, account ID, Worker subdomain, and required secrets still need to be configured through the authorized account/dashboard. **Do not paste secrets into chat or commit them to the repository.**

## Test status

**Evidence available:** repository/source-level checks and GitHub Actions static validation are recorded in the merged development work. These checks cover selected source structure, syntax, configuration, and integration markers only.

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
- The production Supabase project was previously found to be missing TE7 RPCs required by the current online flow. The relevant TE7 migrations have not been applied to production.
- The movement validator does not yet reproduce the entire scene obstacle geometry server-side; real-device tuning and anti-cheat review remain necessary.
- The Supabase project is shared with PAHU. Keep all PAHU tables, rows, policies, functions, and settings untouched. Any future database work must be limited to reviewed, TE7-specific changes and must not be applied to production without isolated validation and explicit authorization.
- No service-role key or database password belongs in client code, build output, or this repository.

## Release exit criteria

Change this status to **Ready for Release** only after deployment is verified, TE7 migrations have passed isolated validation and are explicitly approved for production, security checks are complete, and the Android plus separate-account multiplayer test matrix passes. Only after those checks pass should the project be considered **Ready-to-Play**.

---

**Current official project status: Development Complete — Deployment & Testing Pending.**
