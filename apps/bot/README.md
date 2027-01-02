# Roamorrow for Telegram

The bot offers a private, chat-based preview of 20 Chiang Mai experiences. The
demo catalog in `src/demo-experiences.ts` has no live availability or routing
data. Suggested times are local visit windows. Walking times are estimates.

## Try the flow

1. Send `/start` in a private chat. A group command links to the bot privately.
2. Choose **Start in the Old City** to use a public pin, share a location or
   attach a map pin. Place-name lookup is unavailable.
3. Pick a prompt, type a request or send a 5–30 second voice note.
4. Open a suggestion for steps, local times, practical caveats and sources.
   **Show on map** sends the destination pin. **Skip** offers remaining ideas.
5. Send another request or use `/nearby` to reuse the starting point. Use
   `/reset` to clear the session, `/privacy` for data handling and `/optout`
   to disable product analytics for this account (saved on disk across restarts;
   `/optin` turns it back on).

## Development

Set `TELEGRAM_BOT_TOKEN` and `OPENAI_API_KEY` for Telegram and transcription.
Set `BOT_DATA_DIR` (or `BOT_OPT_OUT_FILE`) to a persistent, writable directory so
the analytics opt-out store survives restarts; the default is `.bot-data/` under
the working directory. Run one bot process per store.
For hosted ranking, set `ROAMORROW_MODEL_ORIGIN` to the HTTPS origin, set
`ROAMORROW_MODEL_SERVICE=bot` and supply `ROAMORROW_MODEL_TOKEN`. For local
DeepSeek development, leave all three unset and use `DEEPSEEK_API_KEY`.
Keep credentials outside the repository.

Run `pnpm --filter @solo-compass/bot test` for offline checks. The conversation
suite uses Telegraf middleware with a local transport and fake providers.
