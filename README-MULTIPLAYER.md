# TIYAN-ECLIPSE 7 Multiplayer setup

## Included
- `multiplayer.html`: UID profiles, friend requests/accept/decline, accepted-friend invite creation, 2-player and up-to-8-player rooms, ready state, room code join, live presence.
- `firestore.rules`: baseline Firestore rules.
- `database.rules.json`: Realtime Database presence/player-path rules.

## Firebase setup (required before real online use)
1. Create a Firebase project and register a Web App.
2. Enable Authentication -> Sign-in method -> Anonymous.
3. Create Firestore Database.
4. Create Realtime Database.
5. Copy the Firebase Web App config into the `firebaseConfig` object in `multiplayer.html`. Web app config is not an admin secret. Never put service-account JSON/private keys here.
6. Publish `firestore.rules` in Firestore Rules and import `database.rules.json` in Realtime Database Rules.
7. Serve the page from HTTPS (GitHub Pages is suitable).

## Honest scope / security
The page is a Firebase-connected lobby prototype, not a finished authoritative competitive game server. Friend invite records are created, but a complete invite inbox/acceptance workflow and server-enforced match simulation still need Cloud Functions or another trusted backend. Firestore client rules are baseline protections; review and test them before opening to public users. The host currently assigns Runner/Hunter roles. Realtime Database sync currently publishes player presence, role and readiness; position simulation is the next gameplay integration step.
