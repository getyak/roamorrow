export async function deleteOpenAISession(sessions, sessionID) {
  const deadlines = [8000, 5000, 8000];
  for (const [attempt, ms] of deadlines.entries()) {
    try {
      const result = await sessions.delete(sessionID, { signal: AbortSignal.timeout(ms) });
      if (result.deleted !== true) throw new Error("Unconfirmed session deletion");
      return;
    } catch (error) {
      if (error?.status === 404) return;
      if (error?.status && error.status < 500 && error.status !== 429) throw error;
      if (attempt === deadlines.length - 1) throw error;
    }
  }
}

// A slow provider must not grow the set indefinitely. Once full, incoming
// model handlers retain their concurrency slot until their own cleanup ends.
export function createSessionCleanup(limit = 8) {
  const pending = new Set();
  return {
    async track(deletion) {
      if (pending.size >= limit) return deletion;
      pending.add(deletion);
      deletion.then(
        () => pending.delete(deletion),
        () => pending.delete(deletion),
      );
    },
    async drain() {
      while (pending.size) await Promise.allSettled([...pending]);
    },
  };
}
