export async function deleteOpenAISession(sessions, sessionID) {
  try {
    const result = await sessions.delete(sessionID, { signal: AbortSignal.timeout(8_000) });
    if (result.deleted !== true) throw new Error("Unconfirmed session deletion");
  } catch (error) {
    if (error?.status === 404) return;
    if (error?.status && error.status < 500 && error.status !== 429) throw error;
    const result = await sessions.delete(sessionID, { signal: AbortSignal.timeout(5_000) });
    if (result.deleted !== true) throw new Error("Unconfirmed session deletion");
  }
}
