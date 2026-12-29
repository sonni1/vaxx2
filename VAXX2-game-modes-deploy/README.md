# VAXX 2 — Game Modes Deployment

This package updates the current VAXX 2 deployment with three game modes while preserving the circular board, Supabase private rooms, and reconnect support.

## Game modes

- **Blitz:** 2 pieces per color; 4 pieces per player (8 total).
- **Intermediate:** 4 pieces per color; 8 pieces per player (16 total).
- **Classic:** 6 pieces per color; 12 pieces per player (24 total).

Choose a mode in the lobby before starting or creating a private room. For online matches, the host's selected mode is included in the saved game state and is applied to both players.

## Deploy update

Upload the contents of this folder to your existing static hosting deployment, replacing the previous files. Keep `index.html`, `manifest.webmanifest`, `sw.js`, and the `icons` folder together. The service-worker cache was bumped to `vaxx2-game-modes-v5` so installed browsers fetch the updated app.

## Supabase

No SQL migration is required for game modes. Existing VAXX2 Supabase functions save the game snapshot as JSONB and accept the new snapshot sizes. Keep your existing Supabase project URL and publishable key already embedded in `index.html`. The two included SQL files are provided for reference only; do not rerun them against an active database unless you are installing a fresh project.

## Testing

Both players must use this deployment. Select the mode before the host creates the private room. The guest automatically receives the host's mode. Test AI, same-device play, private room creation/joining, refresh recovery, and a temporary Wi-Fi interruption in each mode.
