# TIYAN-ECLIPSE 7 — Online Chase

Android-friendly Three.js chase game with three modes:

- **Solo Play:** local AI chase, no account required.
- **Two Player:** private room for 2 players.
- **Multiplayer:** squad room for up to 8 members.

## Online features

- Supabase email/password authentication.
- Persistent numeric 12-digit player UID.
- Search players by UID and send friend requests.
- Accept or decline friend requests.
- Friend online presence.
- Create/join room with a 6-character code.
- Runner / Hunter role selection, ready state, and friend room invites.
- Realtime player-position updates through Supabase Realtime.

## Backend and safety

The online game uses the existing Supabase project **Mechanical-PAHU-Hub** with additive `te7_`-prefixed tables. These tables remain in the shared `public` schema, so the boundary is a logical namespace—not a separate database/schema. The feature-branch migration `20261230150000_te7_auth_profile_isolation.sql` scopes automatic profile creation to TIYAN signups and adds an explicit profile bootstrap for users who sign into the game. That migration is not yet applied to the live project. No PAHU table or row was modified during the audit or branch preparation.

The frontend uses the Supabase publishable key. No service-role key or database password is stored in this repository.

## Run

Open `index.html` or `runner-vs-hunter.html` in a modern browser with internet access. Three.js and Supabase JS load from jsDelivr. Solo can be started without signing in. To use friends and online rooms, create an account and sign in. If email confirmation is enabled, verify the email first.

## Current testing boundary

Database migrations, table presence, RLS enablement, Realtime publication registration, and removal of anonymous EXECUTE grants were checked. A browser-based two-device end-to-end test still needs two signed-in devices/accounts; do not treat multiplayer as production-certified until that test passes.

## Controls

- Keyboard: WASD / arrow keys; Shift to dash.
- Touch: drag the movement pad; DASH and JUMP buttons.
